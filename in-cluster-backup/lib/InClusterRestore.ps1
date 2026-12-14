# =========================================================================
# Imaging Kubernetes in-cluster restore - Windows version of
# InClusterRestore.sh, started by InClusterRestore.bat
# =========================================================================
# Restores the backup made by InClusterBackup into the same instance,
# typically after a failed upgrade, once the Helm release has been rolled back
# to the revision of the backup (helm rollback).
#   1. Verification Jobs, while the instance keeps running: completeness (marker,
#      backup id, every file present with its size); for a logical backup, Neo4j version
#      and checksums of the postgres dump. With --verify, checksums of every file (reads
#      the whole backup).
#   2. The instance is stopped (databases included; for a logical backup, except the
#      embedded postgres, which pg_restore goes through)
#   3. One restore Job per component, in parallel. The checksums of the archives (and of
#      the Neo4j dumps of a logical backup) are verified in the same pass as their restore.
#   4. The instance is restarted
# A run interrupted on this side (lost connection) is finished with --resume.
# See README.md
# =========================================================================

. (Join-Path $PSScriptRoot 'lib.ps1')

$USAGE = @'
Usage: InClusterRestore.bat <namespace> [options]
       InClusterRestore.bat <namespace> --resume     Finish a restore interrupted on the client side
       InClusterRestore.bat <namespace> --scale-up   Abandon an interrupted restore and restart the instance as is

Options:
  --components LIST         Comma-separated components to restore (default: all the components of the backup)
                            Components: postgres, neo4j, shared, castdir-<n>
  --verify                  Also verify the checksum of every file before stopping the instance (reads
                            the whole backup: takes as long as reading it once). Without it, only the
                            postgres dump of a logical backup is fully verified beforehand; everything
                            else is verified in the same pass as its restore
  --verify-only             Only verify the backup (checksums of every file, versions) and exit;
                            the instance keeps running
  --force                   Restore even if the images of the instance differ from the ones of the backup
  --pg-jobs N               Logical backup: parallel jobs of pg_restore (default: 2)
  --init-util-image IMAGE   Image used for the file Jobs (default: the init-util image of the instance)
  --pg-image IMAGE          Logical backup: image of the postgres Job (default: the image of console-postgres)
  --job-timeout DURATION    Maximum duration of each Job, e.g. 72h, 3d (default: 48h). Raise it for multi-terabyte
                            volumes on slow storage: a Job still running at the deadline is stopped
  --log-dir DIR             Folder for the Job logs (default: <user temp folder>\imaging-cluster-restore-<namespace>-<date>)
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
$ONLY = @(); $VERIFY_ONLY = $false; $VERIFY = $false; $FORCE = $false; $PG_JOBS = '2'; $PG_COMPRESS = ''
$LOG_DIR = ''; $ASSUME_YES = $false; $SCALE_UP_ONLY = $false; $RESUME = $false; $SHARED_EXCLUDES = ''; $CASTDIR_EXCLUDES = ''
$ARGOCD_SYNC_DISABLED = $false; $SKIP_SPACE_CHECK = $false
$INIT_UTIL_IMAGE = ''; $PG_IMAGE = ''
$i = 1
function Next-Arg { $script:i++; if ($script:i -ge $args_.Count) { Write-Host $USAGE; exit 1 }; return "$($args_[$script:i])" }
$args_ = $args
while ($i -lt $args_.Count) {
    switch -CaseSensitive ("$($args_[$i])") {
        '--components'           { $ONLY = @((Next-Arg) -split ',' | Where-Object { $_ }) }
        '--verify-only'          { $VERIFY_ONLY = $true }
        '--verify'               { $VERIFY = $true }
        '--force'                { $FORCE = $true }
        '--pg-jobs'              { $PG_JOBS = Next-Arg }
        '--init-util-image'      { $INIT_UTIL_IMAGE = Next-Arg }
        '--pg-image'             { $PG_IMAGE = Next-Arg }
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

function Run-Phase([string]$phase) {
    $jobs = @()
    foreach ($c in $COMPONENTS) {
        Define-Job $phase $c
        # Before the stop: the postgres dump of a logical backup is always fully verified
        # (pg_restore reads its own files, they cannot be hashed while restored); the
        # others with --verify only
        if ($phase -eq 'verify' -and (($c -eq 'postgres' -and $DB_MODE -eq 'logical') -or $VERIFY)) { $J.VerifyLevel = 'full' }
        Start-ComponentJob
        $jobs += $J.Name
    }
    return (Wait-Jobs $jobs)
}

if ($RESUME) {
    # ------------------------------------------------------------ resume
    if (-not (Exists configmap $RUN_CM)) { Die "no interrupted run to resume in namespace $NAMESPACE of context '$($script:KUBE_CONTEXT)' (a run started on another cluster is resumed with --context <its context>)" }
    $op = Run-Get operation
    if ($op -ne 'restore') { Die "the interrupted run is a ${op}: resume it with $(Run-Script $op) $NAMESPACE$(Ctx-Opt) --resume" }
    $script:RUN_ID = Run-Get run_id; $BACKUP_ID = Run-Get backup_id; $STEP = Run-Get step; $script:RUN_OP = 'restore'
    $COMPONENTS = @((Run-Get components) -split '\s+' | Where-Object { $_ })
    $KEEP = Run-Get keep; $PG_JOBS = Run-Get pg_jobs; $FORCE = ((Run-Get force) -eq 'true')
    $INIT_UTIL_IMAGE = Run-Get init_util_image; $PG_IMAGE = Run-Get pg_image; $NEO4J_IMAGE = Run-Get neo4j_image
    $DB_MODE = Run-Get db_mode; if (-not $DB_MODE) { $DB_MODE = 'logical' }   # runs started before db_mode existed were logical
    if (-not $JOB_TIMEOUT) { $d = Run-Get job_deadline; $script:JOB_DEADLINE = if ($d) { [long]$d } else { 172800 } }
    if (-not $LOG_DIR) { $LOG_DIR = "$LOG_BASE\imaging-cluster-restore-$NAMESPACE-$($script:RUN_ID)" }
    New-Item -ItemType Directory -Force -Path $LOG_DIR -ErrorAction SilentlyContinue | Out-Null
    if (-not (Test-Path $LOG_DIR)) { Die "cannot create $LOG_DIR" }
    Detect-ArgoCD
    Banner "Resuming the restore of backup $BACKUP_ID (step: $STEP)"
    Write-Host "Components : $($COMPONENTS -join ' ')"
    Write-Host "Logs       : $LOG_DIR"
    if ($script:ARGOCD_APP) { Write-Host "ArgoCD     : the automated sync of '$($script:ARGOCD_APP)' must still be disabled" }
} else {
    # ------------------------------------------------------------ backup to restore
    Check-NoInterruptedRun
    $active = Active-Jobs
    if ($active) { Die "backup/restore Jobs still running: $active" }

    if (-not (Exists configmap $INFO_CM)) { Die "no backup found in namespace $NAMESPACE (configmap $INFO_CM)" }
    $BACKUP_ID = Info-Value backup_id
    # Backups made before db_mode existed are logical
    $DB_MODE = Info-Value db_mode; if (-not $DB_MODE) { $DB_MODE = 'logical' }
    switch (Info-Value status) {
        'verified' { }
        'complete' { Warn "backup $BACKUP_ID was not checked after its creation (--no-verify): only cheap checks are done before the instance is stopped. Use --verify to verify every checksum first" }
        'check_failed' { if (-not $FORCE) { Die "the check of backup $BACKUP_ID after its creation failed: it is not usable (use --force to restore it anyway)" } }
        default { Die "the last backup ($BACKUP_ID) is not complete (status: $(Info-Value status))" }
    }
    $backupComponents = @((Info-Value components) -split '\s+' | Where-Object { $_ })
    $COMPONENTS = @()
    foreach ($c in $backupComponents) {
        if ($ONLY.Count -gt 0 -and $ONLY -notcontains $c) { continue }
        if (-not (Exists pvc "imaging-backup-$c")) { Die "backup volume imaging-backup-$c not found" }
        if (-not (Exists pvc (Source-Pvc $c))) { Die "volume $(Source-Pvc $c) to restore not found" }
        $COMPONENTS += $c
    }
    if ($COMPONENTS.Count -eq 0) { Die 'no component to restore' }
    foreach ($c in $ONLY) { if ($backupComponents -notcontains $c) { Die "component $c is not part of backup $BACKUP_ID" } }

    # The backup must be restored with the versions it was made with: Neo4j stores
    # and schemas migrated by the upgrade are not readable by the previous version
    Detect-Images
    if (-not $PG_IMAGE) { $PG_IMAGE = $POSTGRES_IMAGE }
    $MISMATCH = @()
    function Check-Image([string]$what, [string]$now, [string]$then) {
        if ($then -and $now -ne $then) { $script:MISMATCH += "    ${what}: backup $then, instance $now" }
    }
    Check-Image neo4j $NEO4J_IMAGE (Info-Value image_neo4j)
    Check-Image postgres $POSTGRES_IMAGE (Info-Value image_postgres)
    Check-Image analysis-node $ANALYSIS_IMAGE (Info-Value image_analysis)
    Check-Image init-util $INIT_UTIL_IMAGE (Info-Value image_init_util)
    $HELM_RELEASE = Info-Value helm_release; $HELM_REVISION = Info-Value helm_revision

    $script:RUN_ID = "restore-$(Id-Utc)"
    if (-not $LOG_DIR) { $LOG_DIR = "$LOG_BASE\imaging-cluster-restore-$NAMESPACE-$($script:RUN_ID)" }

    Banner 'Imaging in-cluster restore'
    Write-Host "Namespace  : $NAMESPACE"
    Write-Host "Backup id  : $BACKUP_ID (started $(Info-Value started))"
    if ($HELM_RELEASE) { Write-Host "Backup made at Helm release $HELM_RELEASE revision $HELM_REVISION ($(Info-Value helm_chart))" }
    if (Info-Value argocd_app) { Write-Host "Backup made with ArgoCD application $(Info-Value argocd_app)" }
    Write-Host "Components : $($COMPONENTS -join ' ')"
    if ($DB_MODE -eq 'logical') { Write-Host 'Databases  : logical backup (restored with pg_restore / neo4j-admin database load)' }
    else { Write-Host 'Databases  : physical backup (data files copied back as they were)' }
    Write-Host "Logs       : $LOG_DIR"
    if ($MISMATCH.Count -gt 0) {
        Write-Host ''
        Write-Host 'The images of the instance differ from the ones of the backup:'
        $MISMATCH | ForEach-Object { Write-Host $_ }
        if ($HELM_RELEASE) { Write-Host "Roll the release back first: helm rollback $HELM_RELEASE $HELM_REVISION -n $NAMESPACE" }
        if (Info-Value argocd_app) { Write-Host 'With ArgoCD, set the application back to the revision of the backup and sync it first' }
        if ($DB_MODE -eq 'physical') { Write-Host 'Physical backup: data files are only readable by the same major version of postgres / Neo4j: with another version, the database does not start after the restore.' }
        if (-not $FORCE -and -not $VERIFY_ONLY) { Die 'restore refused (use --force to restore anyway)' }
    }
    New-Item -ItemType Directory -Force -Path $LOG_DIR -ErrorAction SilentlyContinue | Out-Null
    if (-not (Test-Path $LOG_DIR)) { Die "cannot create $LOG_DIR" }
    Create-ScriptsCm (Join-Path $PSScriptRoot 'jobs')

    # -------------------------------------------------------- verification
    if ($VERIFY_ONLY) { $VERIFY = $true }
    if ($VERIFY) { Banner 'Verifying the backup: every checksum (the instance keeps running)' }
    else { Banner 'Verifying the backup (the instance keeps running)' }
    if (-not (Run-Phase verify)) { Die 'verification failed: nothing has been modified' }
    Log "Backup $BACKUP_ID verified"
    if ($VERIFY_ONLY) { exit 0 }

    Write-Host ''
    Write-Host "ALL THE DATA OF THE COMPONENTS ABOVE WILL BE REPLACED by backup $BACKUP_ID; the instance is stopped during the restore."
    if ($DB_MODE -eq 'physical' -and $COMPONENTS -contains 'postgres') { Write-Host 'postgres: its whole data directory is replaced, databases created after the backup included.' }
    if (-not $ASSUME_YES) {
        $answer = Read-Host 'Type YES to continue'
        if ($answer -cne 'YES') { Write-Host 'Cancelled.'; exit 0 }
    }
    ArgoCD-Check restore

    # pg_restore goes through the postgres server, which keeps running; the data files of a
    # physical backup are copied back with the server stopped like the rest of the instance
    $KEEP = if ($DB_MODE -eq 'logical' -and (Exists statefulsets.apps $POSTGRES_STS) -and ($COMPONENTS -contains 'postgres')) { $POSTGRES_STS } else { '' }
    # From here on, the run can be finished with --resume
    Run-Start restore @{
        backup_id = $BACKUP_ID; components = ($COMPONENTS -join ' '); db_mode = $DB_MODE; keep = $KEEP
        pg_jobs = $PG_JOBS; force = $(if ($FORCE) { 'true' } else { 'false' }); job_deadline = "$JOB_DEADLINE"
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

    # ------------------------------------------------------------ restore
    if ($STEP -eq 'jobs') {
        Banner 'Restoring (one Job per component, in parallel)'
        $START = Get-Date
        if (-not (Run-Phase restore)) {
            # The run is over: the instance stays stopped (replicas kept in configmap STATE_CM)
            Run-End
            $DONE = $true
            Banner 'RESTORE FAILED'
            Write-Host "The instance is left STOPPED: check the Job logs in $LOG_DIR, fix the cause and run the restore again."
            Write-Host "To restart it as is: InClusterRestore.bat $NAMESPACE$(Ctx-Opt) --scale-up"
            exit 1
        }
        Log "Duration: $([int]((Get-Date) - $START).TotalMinutes) min"
        Run-Set step finishing
        $STEP = 'finishing'
    }

    # ------------------------------------------------------------ restart
    Banner 'Restarting the instance'
    Scale-UpRecorded
    Run-End
    $DONE = $true
} finally {
    # Ctrl+C or closed window: the Jobs keep running in the cluster
    if (-not $DONE -and -not $script:EXITING) {
        Write-Host ''
        Warn "interrupted: the Jobs keep running in the cluster and the instance is stopped. Finish the restore with: InClusterRestore.bat $NAMESPACE$(Ctx-Opt) --resume"
    }
}

Banner 'RESTORE COMPLETED'
Write-Host "Backup $BACKUP_ID restored. Job logs: $LOG_DIR"
Write-Host 'Check the instance in Console once all the pods are ready.'
ArgoCD-Reminder
exit 0
