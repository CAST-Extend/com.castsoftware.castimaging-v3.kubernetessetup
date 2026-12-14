# =========================================================================
# Imaging Kubernetes in-cluster backup: report - Windows version of
# InClusterBackupReport.sh, started by InClusterBackupReport.bat
# =========================================================================
# Describes the backup made by InClusterBackup in a namespace, without
# modifying anything (the instance keeps running): backup, compatibility with
# the instance, runs and Jobs, backup volumes, and the content of every backup
# volume, read by a small read-only Job per volume (checksums with --verify).
# Exit code: 0 when the backup is complete and consistent, 1 otherwise.
# See README.md
# =========================================================================

. (Join-Path $PSScriptRoot 'lib.ps1')

$USAGE = @'
Usage: InClusterBackupReport.bat <namespace> [options]

Options:
  --verify                  Also verify the checksums of every file (reads the whole backup:
                            takes about as long as reading the data once)
  --no-content              Do not read the backup volumes (no Job is started): Kubernetes
                            objects only
  --init-util-image IMAGE   Image of the Jobs reading the volumes (default: the init-util image
                            of the instance, or the one recorded by the backup)
  --job-timeout DURATION    Maximum duration of each Job, e.g. 72h, 3d (default: 48h). Raise it for multi-terabyte
                            volumes on slow storage: a Job still running at the deadline is stopped
  --log-dir DIR             Keep the logs of the Jobs in DIR
  --context NAME            kubectl context of the cluster (default: the current context)
'@

$args_ = @($args)
if ($args_.Count -lt 1 -or "$($args_[0])".StartsWith('-')) { Write-Host $USAGE; exit 1 }
$NAMESPACE = "$($args_[0])"
$JOB_TIMEOUT = ''
$VERIFY = $false; $NO_CONTENT = $false; $LOG_DIR = ''; $KEEP_LOGS = $false; $INIT_UTIL_IMAGE = ''
for ($i = 1; $i -lt $args_.Count; $i++) {
    switch -CaseSensitive ("$($args_[$i])") {
        '--verify'          { $VERIFY = $true }
        '--no-content'      { $NO_CONTENT = $true }
        '--init-util-image' { $i++; $INIT_UTIL_IMAGE = "$($args_[$i])" }
        '--job-timeout'     { $i++; $JOB_TIMEOUT = "$($args_[$i])" }
        '--log-dir'         { $i++; $LOG_DIR = "$($args_[$i])"; $KEEP_LOGS = $true }
        '--context'         { $i++; $script:KUBE_CONTEXT = "$($args_[$i])" }
        default             { Write-Host "Unknown option: $($args_[$i])"; Write-Host $USAGE; exit 1 }
    }
}

if ($JOB_TIMEOUT) { Set-JobTimeout $JOB_TIMEOUT }
Pin-Context -Quiet
& $KC get namespace $NAMESPACE -o name 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) { Die "namespace $NAMESPACE not found (or no access to the cluster)" }
# From here on, a lost connection to the cluster is waited for (see Invoke-Cluster)
$script:RECONNECT = $true
$SEL = "app.kubernetes.io/part-of=$PART_OF"
$PROBLEMS = New-Object System.Collections.ArrayList
function Problem([string]$m) { [void]$script:PROBLEMS.Add($m) }

# Human-readable size of a number of bytes
function Hb([string]$b) {
    if (-not $b) { return '?' }
    $v = [double]$b; $u = 'B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB'; $i = 0
    while ($v -ge 1024 -and $i -lt 5) { $v /= 1024; $i++ }
    if ($i -eq 0) { return ('{0} {1}' -f [int64]$v, $u[$i]) }
    return ([string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:0.0} {1}', $v, $u[$i]))
}
function Field([string]$k, [string]$v) { Write-Host ('  {0,-22} {1}' -f $k, $v) }
function Line([string]$k, [string]$v) { Write-Host ('    {0,-14} {1}' -f $k, $v) }
function Has([string]$list, [string]$item) { return ((" $list ").Contains(" $item ")) }

Banner 'Imaging in-cluster backup report'
Field 'Namespace' $NAMESPACE
Field 'Cluster' $script:KUBE_CONTEXT
Field 'Report date' (Now-Utc)

# ---------------------------------------------------------------- backup
Banner 'Backup'
$BACKUP_ID = ''; $COMPONENTS = ''; $STATUS = ''
if (Exists configmap $INFO_CM) {
    $BACKUP_ID = Info-Value backup_id; $STATUS = Info-Value status; $COMPONENTS = Info-Value components
    Field 'Backup id' $BACKUP_ID
    Field 'Status' $STATUS
    Field 'Started' (Info-Value started)
    Field 'Last update' (Info-Value updated)
    Field 'Components' $COMPONENTS
    if ((Info-Value db_mode) -eq 'physical') { Field 'Databases' 'physical backup (cold copy of their data files)' }
    else { Field 'Databases' 'logical backup (pg_dump, neo4j-admin database dump)' }
    if (Info-Value helm_release) { Field 'Helm release' "$(Info-Value helm_release), revision $(Info-Value helm_revision) ($(Info-Value helm_chart))" }
    if (Info-Value argocd_app) { Field 'ArgoCD application' (Info-Value argocd_app) }
    if (Exists secret $HELM_SECRET) { Field 'Helm values' "saved (secret $HELM_SECRET)" } else { Field 'Helm values' 'not saved' }
    switch ($STATUS) {
        'verified' { Field 'Checked after backup' "yes, $(Info-Value verified): every file read back and matching its checksum" }
        'complete' { Field 'Checked after backup' 'no (--no-verify, or interrupted): use --verify' }
        'check_failed' { Problem 'the check of the backup after its creation failed (status check_failed)' }
        default { Problem "the backup is not complete (status: $(if ($STATUS) { $STATUS } else { 'unknown' }))" }
    }
} else {
    Write-Host "  No backup in this namespace (configmap $INFO_CM not found)."
    Problem "no backup description (configmap $INFO_CM)"
}

# ---------------------------------------------------------------- runs
Banner 'Runs and Jobs'
$RUN_BUSY = $false
if (Exists configmap $RUN_CM) {
    $RUN_BUSY = $true
    $op = Run-Get operation
    Write-Host "  INTERRUPTED ${op}: $(Run-Get run_id), step $(Run-Get step), started $(Run-Get started)"
    Write-Host "    finish it with: $(Run-Script $op) $NAMESPACE$(Ctx-Opt) --resume (or abandon it with --scale-up)"
    if ($op -eq 'backup') { Problem "the backup was interrupted ($(Run-Get run_id))" }
}
if (Exists configmap $STATE_CM) { Write-Host "  The instance is STOPPED by a backup/restore run (replicas recorded in configmap $STATE_CM)" }
$active = Active-Jobs
if ($active) { $RUN_BUSY = $true; Write-Host "  Jobs RUNNING: $active" }
$jobs = @((K get jobs -l $SEL -o 'jsonpath={range .items[*]}{.metadata.name}|{.status.succeeded}|{.status.failed}|{.status.completionTime}|{.metadata.labels.imaging-backup/run-id}#{end}') -split '#' |
    Where-Object { $_ -and $_ -notlike 'imaging-report-*' })
if ($jobs.Count -gt 0) {
    Write-Host ('  {0,-34} {1,-10} {2,-22} {3}' -f 'JOB', 'STATUS', 'COMPLETED', 'RUN')
    foreach ($l in $jobs) {
        $p = $l -split '\|'
        $st = 'running'; if ($p[1] -and [int]$p[1] -gt 0) { $st = 'succeeded' }; if ($p[2] -and [int]$p[2] -gt 0) { $st = 'FAILED' }
        Write-Host ('  {0,-34} {1,-10} {2,-22} {3}' -f $p[0], $st, $(if ($p[3]) { $p[3] } else { '-' }), $p[4])
    }
    Write-Host "  (finished Jobs are deleted with: InClusterBackupCleanup.bat $NAMESPACE --jobs-only)"
} elseif (-not (Exists configmap $RUN_CM) -and -not (Exists configmap $STATE_CM)) {
    Write-Host '  No run in progress, no Job'
}

# ---------------------------------------------------------------- compatibility
Detect-Kruise
Detect-Images
if ($BACKUP_ID) {
    Banner 'Compatibility with the instance'
    $mismatch = $false
    Write-Host ('  {0,-14} {1,-52} {2}' -f 'IMAGE', 'AT BACKUP TIME', 'NOW')
    foreach ($c in @(@('neo4j', $NEO4J_IMAGE, 'image_neo4j'), @('postgres', $POSTGRES_IMAGE, 'image_postgres'),
                     @('analysis-node', $ANALYSIS_IMAGE, 'image_analysis'), @('init-util', $INIT_UTIL_IMAGE, 'image_init_util'))) {
        $then = Info-Value $c[2]; $now = $c[1]
        if (-not $then) { continue }
        if (-not $now) { $st = 'not deployed now' }
        elseif ($now -eq $then) { $st = 'same' }
        else { $st = "DIFFERENT, instance: $now"; $mismatch = $true }
        Write-Host ('  {0,-14} {1,-52} {2}' -f $c[0], $then, $st)
    }
    Write-Host ''
    if ($mismatch) {
        Write-Host '  The instance no longer runs the versions of the backup (upgraded since?): the restore requires'
        if (Info-Value helm_release) { Write-Host "  to roll back first: helm rollback $(Info-Value helm_release) $(Info-Value helm_revision) -n $NAMESPACE" }
        if (Info-Value argocd_app) { Write-Host '  to set the ArgoCD application back to the revision of the backup and sync it first' }
    } else {
        Write-Host '  The instance runs the versions of the backup: it can be restored as is'
    }
}

# ---------------------------------------------------------------- volumes
Banner 'Backup volumes'
$PVCS = @((K get pvc -o name) -split "`n" | ForEach-Object { $_ -replace '^persistentvolumeclaim/', '' } | Where-Object { $_ -like 'imaging-backup-*' })
if ($PVCS.Count -gt 0) {
    Write-Host ('  {0,-28} {1,-8} {2,-9} {3,-22} {4,-42} {5,-8} {6}' -f 'VOLUME', 'STATUS', 'SIZE', 'STORAGE CLASS', 'DISK (PV)', 'RECLAIM', 'IN BACKUP')
    foreach ($p in $PVCS) {
        $v = (K get pvc $p -o 'jsonpath={.status.phase}|{.status.capacity.storage}|{.spec.storageClassName}|{.spec.volumeName}') -split '\|'
        $rec = if ($v[3]) { & $KC get pv $v[3] -o 'jsonpath={.spec.persistentVolumeReclaimPolicy}' 2>$null } else { '' }
        $c = $p -replace '^imaging-backup-', ''
        $inb = if (Has $COMPONENTS $c) { 'yes' } else { 'no (old content, never restored)' }
        Write-Host ('  {0,-28} {1,-8} {2,-9} {3,-22} {4,-42} {5,-8} {6}' -f $p, $v[0], $v[1], $v[2], $v[3], $(if ($rec) { $rec } else { '?' }), $inb)
        if ($rec -ne 'Retain' -and $inb -eq 'yes') { Write-Host "    WARNING: reclaimPolicy ${rec}: the disk is deleted with the claim" }
    }
} else {
    Write-Host '  No backup volume'
}
foreach ($c in @($COMPONENTS -split ' ' | Where-Object { $_ })) {
    if (-not (Exists pvc "imaging-backup-$c")) { Problem "the backup volume of $c (imaging-backup-$c) is missing" }
}
# Disks of backup volumes whose claim was deleted (cleanup --keep-disks, or claim deleted by hand)
$orphans = @((& $KC get pv -o 'jsonpath={range .items[*]}{.metadata.name}|{.status.phase}|{.spec.claimRef.namespace}|{.spec.claimRef.name}|{.spec.capacity.storage}#{end}' 2>$null) -split '#' |
    Where-Object { $f = $_ -split '\|'; $f.Count -ge 5 -and $f[1] -ne 'Bound' -and $f[2] -eq $NAMESPACE -and $f[3] -like 'imaging-backup-*' })
if ($orphans.Count -gt 0) {
    Write-Host ''
    Write-Host '  Disks of former backup volumes, without a claim (they still use storage):'
    foreach ($o in $orphans) { $f = $o -split '\|'; Write-Host "    $($f[0])  $($f[1])  $($f[4])  (was $($f[3]))" }
}

# ---------------------------------------------------------------- content
if ($PVCS.Count -gt 0) {
    Banner 'Content of the backup volumes'
    if ($NO_CONTENT) { Write-Host '  Not read (--no-content)' }
    elseif ($RUN_BUSY) { Write-Host '  Not read: a run is in progress or interrupted, its Jobs may use the volumes' }
    else {
        if (-not $INIT_UTIL_IMAGE) { $INIT_UTIL_IMAGE = Info-Value image_init_util }
        if (-not $INIT_UTIL_IMAGE) { Die 'init-util image not found: use --init-util-image' }
        $PG_JOBS = '1'; $SHARED_EXCLUDES = ''; $CASTDIR_EXCLUDES = ''; $PG_COMPRESS = ''
        # The Jobs read each volume with the identity of the mode that wrote it
        $script:DB_MODE = Info-Value db_mode; if (-not $script:DB_MODE) { $script:DB_MODE = 'logical' }   # backups made before db_mode existed were logical
        if (-not $LOG_DIR) { $LOG_DIR = Join-Path ([IO.Path]::GetTempPath()) ("imaging-report-" + [guid]::NewGuid()) }
        New-Item -ItemType Directory -Force -Path $LOG_DIR -ErrorAction SilentlyContinue | Out-Null
        if (-not (Test-Path $LOG_DIR)) { Die "cannot create $LOG_DIR" }
        Create-ScriptsCm (Join-Path $PSScriptRoot 'jobs')
        $rjobs = @()
        foreach ($p in $PVCS) {
            Define-Job report ($p -replace '^imaging-backup-', '')
            Create-Job
            $rjobs += $J.Name
        }
        Log "Reading the backup volumes$(if ($VERIFY) { ', checksums included' }) (one read-only Job per volume)..."
        Wait-Jobs $rjobs 6>$null | Out-Null
        foreach ($p in $PVCS) {
            $c = $p -replace '^imaging-backup-', ''
            $f = Join-Path $LOG_DIR "imaging-report-$c.log"
            $lines = if (Test-Path $f) { @(Get-Content $f) } else { @() }
            function Report-Value([string]$k) { $l = $lines | Where-Object { $_.StartsWith("R $k=") } | Select-Object -First 1; if ($l) { return $l.Substring($k.Length + 3) } return '' }
            function Manifest-Value([string]$k) { $l = $lines | Where-Object { $_.StartsWith("M $k=") } | Select-Object -First 1; if ($l) { return $l.Substring($k.Length + 3) } return '' }
            Write-Host ''
            Write-Host "  $p"
            $inb = Has $COMPONENTS $c
            if (-not ($lines | Where-Object { $_.StartsWith('R marker=') })) {
                Write-Host "    NOT READ: the Job failed, see $f"
                $lines | Select-Object -Last 5 | ForEach-Object { Write-Host "      $_" }
                if ($inb) { Problem "the volume of $c could not be read" }
                continue
            }
            $marker = Report-Value marker; $id = Report-Value backup_id
            switch ($marker) {
                'complete' {
                    if ($id -eq $BACKUP_ID -or -not $inb) { $state = "complete, backup $id" }
                    else { $state = "complete, backup $id (NOT the backup described in ${INFO_CM}: $BACKUP_ID)"; Problem "${c}: the volume holds backup $id, not $BACKUP_ID" }
                }
                'in_progress' { $state = "INCOMPLETE: backup $id was being written (interrupted or failed)"; if ($inb) { Problem "${c}: backup incomplete" } }
                'none' { $state = 'INCOMPLETE: no COMPLETE marker'; if ($inb) { Problem "${c}: backup incomplete" } }
                default { $state = 'EMPTY'; if ($inb) { Problem "${c}: empty backup volume" } }
            }
            if (-not $inb) { $state += ': NOT part of the current backup, never restored (old content)' }
            Line 'State' $state
            if (Manifest-Value date) { Line 'Written' (Manifest-Value date) }
            if (Manifest-Value image) { Line 'Made with' (Manifest-Value image) }
            if (Report-Value verified) { Line 'Checked' "after backup, $(Report-Value verified)" }
            elseif ($marker -eq 'complete') { Line 'Checked' 'no (not read back after the backup)' }
            $fc = Report-Value files_check
            if ($fc -eq 'ok') { Line 'Files' 'all present with their size' }
            elseif ($fc) { Line 'Files' $fc; if ($inb) { Problem "${c}: files missing or of a different size" } }
            if (Report-Value data_bytes) { Line 'Backup size' "$(Hb (Report-Value data_bytes)) in $(Report-Value data_files) file(s)" }
            $vol = Report-Value volume_bytes; $used = Report-Value used_bytes
            if ($vol) { Line 'Volume' "$(Hb $used) used of $(Hb $vol) ($([math]::Floor([double]$used * 100 / [math]::Max([double]$vol, 1)))%), $(Hb (Report-Value avail_bytes)) free" }
            foreach ($l in $lines | Where-Object { $_.StartsWith('M ') }) {
                $kv = $l.Substring(2) -split '=', 2
                if ($kv[0] -notin 'backup_id', 'component', 'date', 'image', 'size_bytes', 'files', 'checksums') { Line $kv[0] $kv[1] }
            }
            $cks = Report-Value checksums
            switch ($cks) {
                'ok' { Line 'Checksums' "OK, $(Report-Value checksum_files) file(s) verified in $(Report-Value verify_seconds)s" }
                'not_verified' { Line 'Checksums' "$(Report-Value checksum_files) file(s) listed, not verified (use --verify)" }
                'missing' { Line 'Checksums' 'not computed (postgres: computed by the check after the backup, which did not run)' }
                default {
                    Line 'Checksums' $cks
                    $lines | Where-Object { $_.StartsWith('E ') } | ForEach-Object { Write-Host "      $($_.Substring(2))" }
                    if ($inb) { Problem "${c}: checksum verification failed" }
                }
            }
            $entries = @($lines | Where-Object { $_.StartsWith('L ') })
            if ($entries.Count -gt 0) {
                Line 'Content' ''
                foreach ($e in ($entries | Select-Object -First 10)) {
                    $sn = $e.Substring(2) -split ' ', 2
                    Write-Host ('      {0,10}  {1}' -f (Hb $sn[0]), $sn[1])
                }
                if ($entries.Count -gt 10) { Write-Host '      ...' }
            }
        }
        & $KC -n $NAMESPACE delete job $rjobs --ignore-not-found --wait=false 2>$null | Out-Null
        if ($KEEP_LOGS) { Write-Host ''; Log "Job logs kept in $LOG_DIR" } else { Remove-Item $LOG_DIR -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# ---------------------------------------------------------------- verdict
Banner 'Verdict'
if ($PROBLEMS.Count -eq 0) {
    if ($NO_CONTENT -or $RUN_BUSY) { Write-Host "  Backup ${BACKUP_ID}: complete according to $INFO_CM (volume content not read)" }
    elseif ($VERIFY) { Write-Host "  Backup ${BACKUP_ID}: VALID (complete, every file verified now)" }
    elseif ($STATUS -eq 'verified') { Write-Host "  Backup ${BACKUP_ID}: VALID (complete, every file present; checked after the backup on $(Info-Value verified); --verify to check every file again)" }
    else { Write-Host "  Backup ${BACKUP_ID}: VALID (complete, every file present; checksums never verified: --verify to check every file)" }
    exit 0
}
Write-Host "  Backup $(if ($BACKUP_ID) { $BACKUP_ID } else { '<none>' }): NOT USABLE"
foreach ($p in $PROBLEMS) { Write-Host "    - $p" }
exit 1
