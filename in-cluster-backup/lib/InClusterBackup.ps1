# =========================================================================
# Imaging Kubernetes in-cluster backup - Windows version of
# InClusterBackup.sh, started by InClusterBackup.bat
# =========================================================================
# Cold backup of an Imaging instance, typically before an upgrade. Everything
# runs inside the cluster: the instance is stopped, then one Job per data volume
# copies it to a dedicated backup volume (imaging-backup-<component>), and the
# instance is restarted. The databases are dumped (pg_dump, neo4j-admin), the
# embedded postgres staying up during the backup; with --physical, their data files
# are copied instead, the databases being stopped like the rest of the instance.
# No data goes through the API server or the machine running this script:
# only kubectl is needed here. A run interrupted on this side (lost
# connection) is finished with --resume.
# See README.md
# =========================================================================

. (Join-Path $PSScriptRoot 'lib.ps1')

$USAGE = @'
Usage: InClusterBackup.bat <namespace> [options]
       InClusterBackup.bat <namespace> --resume     Finish a backup interrupted on the client side
       InClusterBackup.bat <namespace> --scale-up   Abandon an interrupted backup and restart the instance

Options:
  --castdir                 Also back up the CAST directory of each analysis node (castdir-* volumes)
  --no-postgres             Do not back up the embedded postgres
  --physical                Copy the data files of the databases (cold copy, databases stopped) instead of
                            dumping them (the default, see --logical). Much faster
                            restore of large postgres databases (no index to rebuild), but a bigger backup
                            (every byte of the volume, indexes included), slower to write, only restorable
                            in the same versions
  --logical                 Dump the databases with pg_dump and neo4j-admin database dump (default)
  --exclude PATH            Path of the shared directory not to back up, relative to its root
                            (e.g. common-data/job-logs). Repeatable.
  --castdir-exclude PATH    Same for the CAST directories. Repeatable.
  --storage-class NAME      Storage class of the backup volumes (default: the one of db-data)
  --size COMPONENT=SIZE     Size of a backup volume (default: size of the volume backed up). An existing
                            backup volume is expanded to this size if needed (its storage class must
                            allow volume expansion). Components: postgres, neo4j, shared, castdir-<n>. Repeatable.
  --overwrite               Replace the complete backup already present in the namespace. It is deleted
                            BEFORE the new backup is written: if the new backup fails, no backup is left.
  --pg-jobs N               Logical mode: parallel jobs of pg_dump (default: 2)
  --pg-compress SPEC        Logical mode: pg_dump compression (default: gzip:1)
  --init-util-image IMAGE   Image used for the file Jobs (default: the init-util image of the instance)
  --pg-image IMAGE          Logical mode: image of the postgres Job (default: the image of console-postgres)
  --skip-space-check        Do not check the free space of the backup volumes
  --leave-stopped           Do not restart the instance at the end (e.g. to run helm upgrade right after)
  --no-verify               Do not check the backup once written. By default, once the instance has
                            been restarted, every file is read back from the backup volumes and
                            compared with its checksum (the instance keeps running meanwhile)
  --job-timeout DURATION    Maximum duration of each Job, e.g. 72h, 3d (default: 48h). Raise it for multi-terabyte
                            volumes on slow storage: a Job still running at the deadline is stopped
  --log-dir DIR             Folder for the Job logs (default: <user temp folder>\imaging-cluster-backup-<namespace>-<id>)
  --argocd-sync-disabled    Confirms that YOU have already disabled, yourself, the automated sync of the
                            ArgoCD application managing the instance (the script never accesses ArgoCD).
                            Without it, an instance managed by ArgoCD makes the script pause and ask for
                            this confirmation; with --yes or without a terminal, it stops instead.
  --context NAME            kubectl context of the cluster (default: the current context at launch). The
                            context is kept for the whole run, even if the current context changes meanwhile
  --yes                     Do not ask for confirmation
'@

if ($args.Count -lt 1 -or "$($args[0])".StartsWith('-')) { Write-Host $USAGE; exit 1 }
$NAMESPACE = "$($args[0])"
$JOB_TIMEOUT = ''
$BACKUP_CASTDIR = $false; $BACKUP_POSTGRES = $true; $SHARED_EXCLUDES = ''; $CASTDIR_EXCLUDES = ''; $DB_MODE = 'logical'
$STORAGE_CLASS = ''; $PG_JOBS = '2'; $PG_COMPRESS = 'gzip:1'; $SKIP_SPACE_CHECK = $false
$LEAVE_STOPPED = $false; $NO_VERIFY = $false; $LOG_DIR = ''; $ASSUME_YES = $false; $OVERWRITE = $false; $SCALE_UP_ONLY = $false; $RESUME = $false
$ARGOCD_SYNC_DISABLED = $false; $FORCE = $false
$INIT_UTIL_IMAGE = ''; $PG_IMAGE = ''
$SIZES = @{}
$i = 1
function Next-Arg { $script:i++; if ($script:i -ge $args_.Count) { Write-Host $USAGE; exit 1 }; return "$($args_[$script:i])" }
$args_ = $args
while ($i -lt $args_.Count) {
    switch -CaseSensitive ("$($args_[$i])") {
        '--castdir'              { $BACKUP_CASTDIR = $true }
        '--no-postgres'          { $BACKUP_POSTGRES = $false }
        '--logical'              { $DB_MODE = 'logical' }
        '--physical'             { $DB_MODE = 'physical' }
        '--exclude'              { $SHARED_EXCLUDES += (Next-Arg) + "`n" }
        '--castdir-exclude'      { $CASTDIR_EXCLUDES += (Next-Arg) + "`n" }
        '--storage-class'        { $STORAGE_CLASS = Next-Arg }
        '--size'                 { $v = Next-Arg; if ($v -notmatch '^([^=]+)=(.+)$') { Write-Host $USAGE; exit 1 }; $SIZES[$Matches[1]] = $Matches[2] }
        '--pg-jobs'              { $PG_JOBS = Next-Arg }
        '--pg-compress'          { $PG_COMPRESS = Next-Arg }
        '--init-util-image'      { $INIT_UTIL_IMAGE = Next-Arg }
        '--pg-image'             { $PG_IMAGE = Next-Arg }
        '--skip-space-check'     { $SKIP_SPACE_CHECK = $true }
        '--overwrite'            { $OVERWRITE = $true }
        '--leave-stopped'        { $LEAVE_STOPPED = $true }
        '--no-verify'            { $NO_VERIFY = $true }
        '--job-timeout'          { $JOB_TIMEOUT = Next-Arg }
        '--log-dir'              { $LOG_DIR = Next-Arg }
        '--argocd-sync-disabled' { $ARGOCD_SYNC_DISABLED = $true }
        '--context'              { $script:KUBE_CONTEXT = Next-Arg }
        '--yes'                  { $ASSUME_YES = $true }
        '--scale-up'             { $SCALE_UP_ONLY = $true }
        '--resume'               { $RESUME = $true }
        default                  { Write-Host "Unknown option: $_"; Write-Host $USAGE; exit 1 }
    }
    $i++
}

if ($JOB_TIMEOUT) { Set-JobTimeout $JOB_TIMEOUT }
Pin-Context
& $KC get namespace $NAMESPACE -o name 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) { Die "namespace $NAMESPACE not found (or no access to the cluster)" }
# From here on, a lost connection to the cluster is waited for (see Invoke-Cluster)
$script:RECONNECT = $true
Detect-Kruise

if ($SCALE_UP_ONLY) { ScaleUp-Only; exit 0 }

# Patches the status of the backup in INFO_CM
function Set-InfoStatus([string]$status) {
    if (-not (K-Patch configmap $INFO_CM "{`"data`":{`"status`":`"$status`",`"updated`":`"$(Now-Utc)`"}}")) {
        Warn "cannot record status $status in configmap $INFO_CM"
    }
}

if ($RESUME) {
    # ------------------------------------------------------------ resume
    if (-not (Exists configmap $RUN_CM)) { Die "no interrupted run to resume in namespace $NAMESPACE of context '$($script:KUBE_CONTEXT)' (a run started on another cluster is resumed with --context <its context>)" }
    $op = Run-Get operation
    if ($op -ne 'backup') { Die "the interrupted run is a ${op}: resume it with $(Run-Script $op) $NAMESPACE$(Ctx-Opt) --resume" }
    $RUN_ID = Run-Get run_id; $script:RUN_ID = $RUN_ID; $BACKUP_ID = $RUN_ID; $STEP = Run-Get step; $script:RUN_OP = 'backup'
    $COMPONENTS = @((Run-Get components) -split '\s+' | Where-Object { $_ })
    $LEAVE_STOPPED = ((Run-Get leave_stopped) -eq 'true'); $KEEP = Run-Get keep; $NO_VERIFY = ((Run-Get no_verify) -eq 'true')
    $PG_JOBS = Run-Get pg_jobs; $PG_COMPRESS = Run-Get pg_compress; $SKIP_SPACE_CHECK = ((Run-Get skip_space_check) -eq 'true')
    $SHARED_EXCLUDES = Run-Get shared_excludes; $CASTDIR_EXCLUDES = Run-Get castdir_excludes
    $INIT_UTIL_IMAGE = Run-Get init_util_image; $PG_IMAGE = Run-Get pg_image; $NEO4J_IMAGE = Run-Get neo4j_image
    $DB_MODE = Run-Get db_mode; if (-not $DB_MODE) { $DB_MODE = 'logical' }   # runs started before db_mode existed were logical
    if (-not $JOB_TIMEOUT) { $d = Run-Get job_deadline; $script:JOB_DEADLINE = if ($d) { [long]$d } else { 172800 } }
    $HELM_RELEASE = Info-Value helm_release; $HELM_REVISION = Info-Value helm_revision
    if (-not $LOG_DIR) { $LOG_DIR = "$LOG_BASE\imaging-cluster-backup-$NAMESPACE-$BACKUP_ID" }
    New-Item -ItemType Directory -Force -Path $LOG_DIR -ErrorAction SilentlyContinue | Out-Null
    if (-not (Test-Path $LOG_DIR)) { Die "cannot create $LOG_DIR" }
    Detect-ArgoCD
    Banner "Resuming backup $BACKUP_ID (step: $STEP)"
    Write-Host "Components : $($COMPONENTS -join ' ')"
    Write-Host "Logs       : $LOG_DIR"
    if ($script:ARGOCD_APP) { Write-Host "ArgoCD     : the automated sync of '$($script:ARGOCD_APP)' must still be disabled" }
} else {
    # ------------------------------------------------------------ what to back up
    Check-NoInterruptedRun
    $active = Active-Jobs
    if ($active) { Die "backup/restore Jobs still running: $active" }

    Detect-Images
    $COMPONENTS = @()
    # The embedded postgres is backed up whenever it is deployed (CastStorageService.enable),
    # even if it is stopped (it is then started for the backup only); with an external
    # postgres (CustomPostgres), console-postgres does not exist and postgres is skipped
    if (-not (Exists statefulsets.apps $POSTGRES_STS)) {
        Warn "no embedded postgres ($POSTGRES_STS not deployed): postgres is not backed up. An external postgres instance must be backed up with its own tools"
    } elseif ($BACKUP_POSTGRES) {
        $COMPONENTS += 'postgres'
    } else {
        Warn 'postgres is not backed up (--no-postgres)'
    }
    if ((Exists statefulsets.apps $NEO4J_STS) -and (Exists pvc (Source-Pvc neo4j))) { $COMPONENTS += 'neo4j' }
    else { Log "No Neo4j database ($NEO4J_STS not deployed, e.g. Viewer.enable=false): neo4j is not backed up" }
    if (Exists pvc $SHARED_PVC) { $COMPONENTS += 'shared' }
    if ($BACKUP_CASTDIR) { foreach ($o in Castdir-Ordinals) { $COMPONENTS += "castdir-$o" } }
    if ($COMPONENTS.Count -eq 0) { Die "nothing to back up in namespace $NAMESPACE" }
    if (-not $PG_IMAGE) { $PG_IMAGE = $POSTGRES_IMAGE }
    foreach ($c in $COMPONENTS) {
        if ($DB_MODE -eq 'logical' -and $c -eq 'postgres') { if (-not $PG_IMAGE) { Die 'postgres image not found: use --pg-image' } }
        elseif ($DB_MODE -eq 'logical' -and $c -eq 'neo4j') { }
        elseif (-not $INIT_UTIL_IMAGE) { Die 'init-util image not found in the instance: use --init-util-image' }
    }
    # A logical backup dumps postgres through its server, which keeps running; a physical
    # backup copies its data files, the server being stopped like the rest of the instance
    $KEEP = if ($DB_MODE -eq 'logical' -and $COMPONENTS -contains 'postgres') { $POSTGRES_STS } else { '' }

    if (-not $STORAGE_CLASS) {
        $STORAGE_CLASS = K get pvc db-data -o 'jsonpath={.spec.storageClassName}'
        if (-not $STORAGE_CLASS) { $STORAGE_CLASS = K get pvc (Source-Pvc neo4j) -o 'jsonpath={.spec.storageClassName}' }
    }

    $BACKUP_ID = Id-Utc
    $script:RUN_ID = $BACKUP_ID
    if (-not $LOG_DIR) { $LOG_DIR = "$LOG_BASE\imaging-cluster-backup-$NAMESPACE-$BACKUP_ID" }

    $HELM_RELEASE = ''; $HELM_REVISION = ''; $HELM_CHART = ''
    if (Get-Command helm -ErrorAction SilentlyContinue) {
        $HELM_RELEASE = @(& $HELM list -n $NAMESPACE -q 2>$null)[0]
        if ($HELM_RELEASE) {
            $h = (& $HELM list -n $NAMESPACE --filter "^$HELM_RELEASE`$" -o json 2>$null) -join '' | ConvertFrom-Json
            if ($h) { $HELM_REVISION = "$($h[0].revision)"; $HELM_CHART = "$($h[0].chart)" }
        } else { $HELM_RELEASE = '' }
    }

    # ------------------------------------------------------------ summary
    Banner 'Imaging in-cluster backup'
    Write-Host "Namespace     : $NAMESPACE"
    Write-Host "Backup id     : $BACKUP_ID"
    if ($HELM_RELEASE) { Write-Host "Helm release  : $HELM_RELEASE, revision $HELM_REVISION ($HELM_CHART)" }
    Write-Host "Storage class : $(if ($STORAGE_CLASS) { $STORAGE_CLASS } else { '<cluster default>' })"
    if ($DB_MODE -eq 'logical') { Write-Host 'Databases     : logical backup (pg_dump, neo4j-admin database dump)' }
    else { Write-Host 'Databases     : physical backup (cold copy of their data files)' }
    Write-Host "Logs          : $LOG_DIR"
    Write-Host ''
    Write-Host ('{0,-12} {1,-40} {2,-28} {3}' -f 'COMPONENT', 'VOLUME BACKED UP', 'BACKUP VOLUME', 'SIZE')
    foreach ($c in @($SIZES.Keys)) {
        if ((To-Bytes $SIZES[$c]) -le 0) { Die "invalid size for ${c}: $($SIZES[$c]) (e.g. 300Gi)" }
    }
    $RESIZE = @()      # components whose existing backup volume is expanded
    $NOTES = @()
    foreach ($c in $COMPONENTS) {
        $src = Source-Pvc $c
        $bk = "imaging-backup-$c"
        if (Exists pvc $bk) {
            $cur = K get pvc $bk -o 'jsonpath={.status.capacity.storage}'
            $bkSc = K get pvc $bk -o 'jsonpath={.spec.storageClassName}'
            $size = "$cur (existing)"
            if ($SIZES.ContainsKey($c)) {
                if ((To-Bytes $SIZES[$c]) -gt (To-Bytes $cur)) {
                    # Storage classes are cluster-wide: with the rights of the namespace only,
                    # they cannot be read and the expansion is simply attempted (the cluster
                    # refuses it if the storage class does not allow it)
                    if ($bkSc -and -not (Can-I get storageclasses.storage.k8s.io)) {
                        $NOTES += "storage class $bkSc not readable (no cluster-wide rights): the expansion of $bk is attempted, it fails if the storage class does not allow volume expansion"
                    } else {
                        $exp = if ($bkSc) { & $KC get storageclass $bkSc -o 'jsonpath={.allowVolumeExpansion}' 2>$null } else { '' }
                        if ("$exp" -ne 'true') {
                            Die "$bk cannot be expanded to $($SIZES[$c]): its storage class $(if ($bkSc) { $bkSc } else { '<none>' }) does not allow volume expansion. Delete the backup volumes with InClusterBackupCleanup, then run the backup again: they are created with the requested size. Nothing has been modified."
                        }
                    }
                    $size = "$cur -> $($SIZES[$c]) (existing, expanded)"
                    $RESIZE += $c
                } else {
                    $NOTES += "--size $c=$($SIZES[$c]) ignored: $bk already has $cur (a volume cannot be shrunk)"
                }
            }
            if ($STORAGE_CLASS -and $STORAGE_CLASS -ne $bkSc) {
                $NOTES += "--storage-class ignored for $bk, which already exists (storage class $bkSc)"
            }
        }
        elseif ($SIZES.ContainsKey($c)) { $size = $SIZES[$c] }
        else { $size = K get pvc $src -o 'jsonpath={.spec.resources.requests.storage}' }
        Write-Host ('{0,-12} {1,-40} {2,-28} {3}' -f $c, $src, $bk, $size)
    }
    foreach ($n in $NOTES) { Write-Host "Note: $n" }
    if ($SHARED_EXCLUDES) { Write-Host "Excluded from the shared directory: $(($SHARED_EXCLUDES -split "`n" | Where-Object { $_ }) -join ' ')" }
    if ($CASTDIR_EXCLUDES) { Write-Host "Excluded from the CAST directories: $(($CASTDIR_EXCLUDES -split "`n" | Where-Object { $_ }) -join ' ')" }
    $PREVIOUS = Info-Value backup_id
    $PREVIOUS_STATUS = Info-Value status
    Write-Host ''
    if ($PREVIOUS -and ($PREVIOUS_STATUS -eq 'complete' -or $PREVIOUS_STATUS -eq 'verified') -and -not $OVERWRITE) {
        $desc = "taken $(Info-Value started)"
        if (Info-Value helm_revision) { $desc += ", helm revision $(Info-Value helm_revision) ($(Info-Value helm_chart))" }
        if (Info-Value argocd_app) { $desc += ", ArgoCD application $(Info-Value argocd_app)" }
        Write-Host "A complete backup is already present: $PREVIOUS ($desc)."
        Write-Host 'A new backup DELETES it before writing the new one: if the new backup fails, no backup is left.'
        Write-Host 'Make sure it is not the backup you need (e.g. the one taken before an upgrade that failed), then either:'
        Write-Host '  - run the backup again with --overwrite, or'
        Write-Host "  - delete it first with InClusterBackupCleanup.bat $NAMESPACE"
        Die "a complete backup ($PREVIOUS) is already present: use --overwrite to replace it. Nothing has been modified."
    }
    if ($PREVIOUS) { Write-Host "The previous backup ($PREVIOUS, $PREVIOUS_STATUS) will be REPLACED." }
    Write-Host "The instance is STOPPED during the backup$(if ($KEEP) { ' (except the embedded postgres)' })$(if ($LEAVE_STOPPED) { ' and stays stopped at the end' })."
    Retain-Check
    if (-not $ASSUME_YES) {
        $answer = Read-Host 'Continue? (y/N)'
        if ($answer -notmatch '^[yY]') { Write-Host 'Cancelled.'; exit 0 }
    }
    ArgoCD-Check backup
    New-Item -ItemType Directory -Force -Path $LOG_DIR -ErrorAction SilentlyContinue | Out-Null
    if (-not (Test-Path $LOG_DIR)) { Die "cannot create $LOG_DIR" }

    # ------------------------------------------------------------ backup volumes
    Banner 'Preparing the backup volumes'
    Create-ScriptsCm (Join-Path $PSScriptRoot 'jobs')
    foreach ($c in $COMPONENTS) {
        $pvc = "imaging-backup-$c"
        if (Exists pvc $pvc) {
            if ($RESIZE -contains $c) { Expand-Pvc $pvc $SIZES[$c] } else { Log "$pvc exists, reused" }
            continue
        }
        $size = if ($SIZES.ContainsKey($c)) { $SIZES[$c] } else { K get pvc (Source-Pvc $c) -o 'jsonpath={.spec.resources.requests.storage}' }
        $sc = if ($STORAGE_CLASS) { "  storageClassName: $STORAGE_CLASS" } else { '' }
        $yaml = @"
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $pvc
  labels:
    app.kubernetes.io/part-of: $PART_OF
    imaging-backup/component: $c
spec:
  accessModes: [ReadWriteOnce]
$sc
  resources:
    requests:
      storage: $size
"@
        if (-not (K-Apply $yaml)) { Die "cannot create $pvc" }
        Log "$pvc created ($size)"
    }

    $info = @"
backup_id=$BACKUP_ID
status=running
started=$(Now-Utc)
updated=$(Now-Utc)
components=$($COMPONENTS -join ' ')
db_mode=$DB_MODE
image_neo4j=$NEO4J_IMAGE
image_postgres=$POSTGRES_IMAGE
image_analysis=$ANALYSIS_IMAGE
image_init_util=$INIT_UTIL_IMAGE
helm_release=$HELM_RELEASE
helm_revision=$HELM_REVISION
helm_chart=$HELM_CHART
argocd_app=$($script:ARGOCD_APP)
"@
    $f = New-TempFile ($info -replace "`r", '')
    $yaml = & $KC -n $NAMESPACE create configmap $INFO_CM "--from-env-file=$f" --dry-run=client -o yaml 2>$null
    Remove-Item $f
    if (-not (K-Apply (($yaml | ForEach-Object { "$_" }) -join "`n"))) { Die "cannot write configmap $INFO_CM" }
    K label configmap $INFO_CM "app.kubernetes.io/part-of=$PART_OF" --overwrite | Out-Null
    if ($HELM_RELEASE) {
        $values = & $HELM get values $HELM_RELEASE -n $NAMESPACE -o yaml 2>$null
        if ($LASTEXITCODE -eq 0) {
            $f = New-TempFile ((($values | ForEach-Object { "$_" }) -join "`n") + "`n")
            $yaml = & $KC -n $NAMESPACE create secret generic $HELM_SECRET "--from-file=values.yaml=$f" --dry-run=client -o yaml 2>$null
            Remove-Item $f
            if (K-Apply (($yaml | ForEach-Object { "$_" }) -join "`n")) {
                K label secret $HELM_SECRET "app.kubernetes.io/part-of=$PART_OF" --overwrite | Out-Null
                Log "Helm values of revision $HELM_REVISION saved in secret $HELM_SECRET"
            }
        }
    }

    # From here on, the run can be finished with --resume
    Run-Start backup @{
        components = ($COMPONENTS -join ' '); db_mode = $DB_MODE; leave_stopped = $(if ($LEAVE_STOPPED) { 'true' } else { 'false' }); keep = $KEEP; no_verify = $(if ($NO_VERIFY) { 'true' } else { 'false' })
        pg_jobs = $PG_JOBS; pg_compress = $PG_COMPRESS; skip_space_check = $(if ($SKIP_SPACE_CHECK) { 'true' } else { 'false' }); job_deadline = "$JOB_DEADLINE"
        shared_excludes = $SHARED_EXCLUDES; castdir_excludes = $CASTDIR_EXCLUDES
        init_util_image = $INIT_UTIL_IMAGE; pg_image = $PG_IMAGE; neo4j_image = $NEO4J_IMAGE
    }
    $STEP = 'stopping'
}

$DONE = $false
try {
    # ------------------------------------------------------------ stop
    if ($STEP -eq 'stopping') {
        Banner 'Stopping the instance'
        Record-Replicas
        Scale-Down $KEEP
        if ($KEEP) { Ensure-PostgresRunning }
        Run-Set step jobs
        $STEP = 'jobs'
    }

    # ------------------------------------------------------------ back up
    $RESULT = ''
    if ($STEP -eq 'jobs') {
        Banner 'Backing up (one Job per component, in parallel)'
        $JOBS = @()
        foreach ($c in $COMPONENTS) {
            Define-Job backup $c
            Start-ComponentJob
            $JOBS += $J.Name
        }
        $START = Get-Date
        $RESULT = if (Wait-Jobs $JOBS) { 'complete' } else { 'failed' }
        Log "Duration: $([int]((Get-Date) - $START).TotalMinutes) min"
        foreach ($c in $COMPONENTS) { Retain-Pv "imaging-backup-$c" }
        Set-InfoStatus $RESULT
        Run-Set result $RESULT
        Run-Set step finishing
        $STEP = 'finishing'
    }

    # ------------------------------------------------------------ restart
    if (-not $RESULT) { $RESULT = Run-Get result }
    if ($STEP -eq 'finishing') {
        if ($LEAVE_STOPPED -and $RESULT -eq 'complete') {
            Banner 'The instance is left stopped'
        } else {
            Banner 'Restarting the instance'
            Scale-UpRecorded
        }
        Run-Set step checking
        $STEP = 'checking'
    }

    # ------------------------------------------------------------ post-backup check
    # Every file is read back from the backup volumes and compared with its checksum
    # (computed while writing; for a logical postgres dump, computed here). The instance is already
    # running: this takes no downtime, and a restore then only needs cheap checks.
    if ($STEP -eq 'checking' -and $RESULT -eq 'complete') {
        if ($NO_VERIFY) {
            Warn "the backup is not checked (--no-verify): check it later with InClusterBackupReport.bat $NAMESPACE --verify"
        } else {
            Banner "Checking the backup ($(if ($LEAVE_STOPPED) { 'the instance is left stopped' } else { 'the instance has been restarted: it takes a few minutes before it is available' }))"
            $JOBS = @()
            foreach ($c in $COMPONENTS) {
                Define-Job check $c
                Start-ComponentJob
                $JOBS += $J.Name
            }
            $START = Get-Date
            $RESULT = if (Wait-Jobs $JOBS) { 'verified' } else { 'check_failed' }
            Log "Duration: $([int]((Get-Date) - $START).TotalMinutes) min"
            Set-InfoStatus $RESULT
            $vdate = if ($RESULT -eq 'verified') { Now-Utc } else { '' }
            K-Patch configmap $INFO_CM "{`"data`":{`"verified`":`"$vdate`"}}" | Out-Null
        }
    }
    Run-End
    $DONE = $true
} finally {
    # Ctrl+C or closed window: the Jobs keep running in the cluster
    if (-not $DONE -and -not $script:EXITING) {
        Write-Host ''
        Warn "interrupted: the Jobs keep running in the cluster. Finish the backup with: InClusterBackup.bat $NAMESPACE$(Ctx-Opt) --resume"
    }
}

switch ($RESULT) {
    'verified' { Banner 'BACKUP COMPLETE AND VERIFIED' }
    'complete' { Banner 'BACKUP COMPLETE (not verified)' }
    'check_failed' { Banner 'BACKUP CHECK FAILED: the backup is not usable (see the logs of the imaging-check-* Jobs)' }
    default { Banner "BACKUP $($RESULT.ToUpper())" }
}
Write-Host "Backup id: $BACKUP_ID   Job logs: $LOG_DIR"
if ($LEAVE_STOPPED -and $RESULT -eq 'check_failed') {
    Write-Host "The instance is left stopped: do NOT upgrade it without a usable backup. Restart it with: InClusterBackup.bat $NAMESPACE$(Ctx-Opt) --scale-up"
} elseif ($LEAVE_STOPPED -and $RESULT -ne 'failed') {
    Write-Host "The instance is left stopped: upgrade it now (helm upgrade restarts it), or restart it with: InClusterBackup.bat $NAMESPACE$(Ctx-Opt) --scale-up"
} else {
    Write-Host "The instance has been restarted: it is available once all its pods are ready (a few minutes)."
}
if ($HELM_RELEASE) { Write-Host "Helm release $HELM_RELEASE at revision ${HELM_REVISION}: after a failed upgrade, run 'helm rollback $HELM_RELEASE $HELM_REVISION -n $NAMESPACE' then InClusterRestore.bat" }
ArgoCD-Reminder
Retain-Reminder
if ($RESULT -ne 'complete' -and $RESULT -ne 'verified') { exit 1 }
exit 0
