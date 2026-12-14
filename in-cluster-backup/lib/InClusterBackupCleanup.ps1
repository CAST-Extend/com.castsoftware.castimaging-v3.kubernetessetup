# =========================================================================
# Imaging Kubernetes in-cluster backup: cleanup - Windows version of
# InClusterBackupCleanup.sh, started by InClusterBackupCleanup.bat
# =========================================================================
# Removes what InClusterBackup / InClusterRestore created in the
# namespace (label app.kubernetes.io/part-of=imaging-cluster-backup), to get
# back to the initial situation once the upgrade is validated:
#   - the Jobs (and their pods)
#   - the backup volumes AND THEIR DISKS (the PersistentVolumes set to Retain
#     by the backup are switched back to Delete before their claim is deleted)
#   - the configmaps and the secret describing the backup
# With --jobs-only, only the finished Jobs are deleted and the backup is kept.
# See README.md
# =========================================================================

. (Join-Path $PSScriptRoot 'lib.ps1')

$USAGE = @'
Usage: InClusterBackupCleanup.bat <namespace> [options]

Options:
  --jobs-only     Only delete the finished Jobs (and their pods); the backup is kept
  --keep-disks    Delete the backup volumes from the namespace but keep their disks
                  (PersistentVolumes left Released, with reclaimPolicy Retain)
  --context NAME  kubectl context of the cluster (default: the current context at launch)
  --yes           Do not ask for confirmation
'@

if ($args.Count -lt 1 -or "$($args[0])".StartsWith('-')) { Write-Host $USAGE; exit 1 }
$NAMESPACE = "$($args[0])"
$JOBS_ONLY = $false; $KEEP_DISKS = $false; $ASSUME_YES = $false
$cargs = @($args | Select-Object -Skip 1)
for ($i = 0; $i -lt $cargs.Count; $i++) {
    $a = $cargs[$i]
    switch -CaseSensitive ("$a") {
        '--jobs-only'  { $JOBS_ONLY = $true }
        '--keep-disks' { $KEEP_DISKS = $true }
        '--context'    { $i++; if ($i -ge $cargs.Count) { Write-Host $USAGE; exit 1 }; $script:KUBE_CONTEXT = "$($cargs[$i])" }
        '--yes'        { $ASSUME_YES = $true }
        default        { Write-Host "Unknown option: $a"; Write-Host $USAGE; exit 1 }
    }
}

Pin-Context
& $KC get namespace $NAMESPACE -o name 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) { Die "namespace $NAMESPACE not found (or no access to the cluster)" }
# From here on, a lost connection to the cluster is waited for (see Invoke-Cluster)
$script:RECONNECT = $true
$SEL = "app.kubernetes.io/part-of=$PART_OF"
function Names([string]$text) { return @($text -split "`n" | Where-Object { $_ }) }

# Nothing is deleted while a run is in progress, interrupted, or keeps the instance stopped
$active = Active-Jobs
if ($active) { Die "backup/restore Jobs still running: $active" }
if (Exists configmap $RUN_CM) { Die "an interrupted $(Run-Get operation) ($(Run-Get run_id)) is recorded: finish it with --resume, or abandon it with --scale-up, first" }
if (Exists configmap $STATE_CM) { Die "the instance is stopped by a backup/restore run (configmap $STATE_CM): restart it with InClusterBackup.bat $NAMESPACE$(Ctx-Opt) --scale-up first" }

$JOBS = Names (K get jobs -l $SEL -o name)
if ($JOBS_ONLY) {
    if ($JOBS.Count -eq 0) { Log "No backup/restore Job in namespace $NAMESPACE"; exit 0 }
    Banner "Deleting the finished backup/restore Jobs of namespace $NAMESPACE"
    $JOBS | ForEach-Object { Write-Host "  $_" }
    if (-not $ASSUME_YES) {
        $answer = Read-Host 'Continue? (y/N)'
        if ($answer -notmatch '^[yY]') { Write-Host 'Cancelled.'; exit 0 }
    }
    if (-not (K-Ok delete jobs -l $SEL --wait=true)) { Die 'cannot delete the Jobs' }
    Log 'Jobs deleted'
    exit 0
}

$PVCS = Names (K get pvc -l $SEL -o name)
$OTHERS = Names (K get 'configmaps,secrets' -l $SEL -o name)
if ($JOBS.Count + $PVCS.Count + $OTHERS.Count -eq 0) { Log "Nothing to clean up in namespace $NAMESPACE"; exit 0 }

Banner "Cleaning up the in-cluster backup of namespace $NAMESPACE"
if (Info-Value backup_id) { Write-Host "Backup: $(Info-Value backup_id) ($(Info-Value status), started $(Info-Value started))" }
Write-Host ''
if ($JOBS.Count) { Write-Host 'Jobs:'; $JOBS | ForEach-Object { Write-Host "  $_" } }
if ($PVCS.Count) {
    Write-Host 'Backup volumes:'
    foreach ($p in $PVCS) {
        $pv = K get $p -o 'jsonpath={.spec.volumeName}'
        Write-Host "  $($p.Substring($p.IndexOf('/') + 1)) ($(K get $p -o 'jsonpath={.status.capacity.storage}'), volume $(if ($pv) { $pv } else { 'none' }))"
    }
}
if ($OTHERS.Count) { Write-Host 'Configmaps / secrets:'; $OTHERS | ForEach-Object { Write-Host "  $_" } }
Write-Host ''
if ($PVCS.Count) {
    if ($KEEP_DISKS) { Write-Host 'The disks of the backup volumes are KEPT (PersistentVolumes left Released): delete them yourself when no longer needed.' }
    else { Write-Host 'THE BACKUP IS DELETED, DISKS INCLUDED: it can no longer be restored.' }
}
if (-not $ASSUME_YES) {
    $answer = Read-Host 'Type DELETE to continue'
    if ($answer -cne 'DELETE') { Write-Host 'Cancelled.'; exit 0 }
}

Banner 'Deleting'
if ($JOBS.Count) {
    if (-not (K-Ok delete jobs -l $SEL --wait=true)) { Die 'cannot delete the Jobs' }
    Log 'Jobs deleted'
}
$PVS = @()
foreach ($p in $PVCS) {
    $pv = K get $p -o 'jsonpath={.spec.volumeName}'
    if ($pv -and -not $KEEP_DISKS) {
        # The provisioner deletes the disk with the volume only with reclaimPolicy Delete
        if (-not (K-Patch pv $pv '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}' -Cluster)) { Warn "cannot set reclaimPolicy=Delete on ${pv}: its disk will be kept" }
        $PVS += $pv
    }
    if (-not (K-Ok delete $p --wait=true)) { Die "cannot delete $p" }
    Log "$($p.Substring($p.IndexOf('/') + 1)) deleted"
}
# Wait for the provisioner to delete the volumes (and their disks)
$deadline = (Get-Date).AddMinutes(5)
foreach ($pv in $PVS) {
    while ($true) {
        & $KC get pv $pv -o name 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { break }
        if ((Get-Date) -gt $deadline) {
            Warn "volume $pv still present ($(& $KC get pv $pv -o 'jsonpath={.status.phase}' 2>$null)): check it and its disk with 'kubectl describe pv $pv'"
            break
        }
        Start-Sleep -Seconds 5
    }
}
if ($PVS.Count) { Log 'Volumes and disks deleted' }
if ($OTHERS.Count) {
    if (-not (K-Ok delete 'configmaps,secrets' -l $SEL)) { Die 'cannot delete the configmaps / secrets' }
    Log 'Configmaps / secrets deleted'
}
Banner 'CLEANUP COMPLETED'
exit 0
