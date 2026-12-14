#!/bin/bash
# =========================================================================
# Imaging Kubernetes in-cluster restore
# =========================================================================
# Restores the backup made by InClusterBackup.sh into the same instance,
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

usage() {
    cat <<USAGE
Usage: $0 <namespace> [options]
       $0 <namespace> --resume       Finish a restore interrupted on the client side
       $0 <namespace> --scale-up     Abandon an interrupted restore and restart the instance as is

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
  --log-dir DIR             Folder for the Job logs (default: <user temp folder>/imaging-cluster-restore-<namespace>-<date>)
  --argocd-sync-disabled    Confirms that YOU have already disabled, yourself, the automated sync of the
                            ArgoCD application managing the instance (the script never accesses ArgoCD).
                            Without it, an instance managed by ArgoCD makes the script pause and ask for
                            this confirmation; with --yes or without a terminal, it stops instead.
  --context NAME            kubectl context of the cluster (default: the current context at launch). The
                            context is kept for the whole run, even if the current context changes meanwhile
  --yes                     Do not ask for confirmation
USAGE
    exit 1
}

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
. "$SCRIPT_DIR/lib/lib.sh"
set -o pipefail

[ $# -ge 1 ] && [[ "$1" != -* ]] || usage
NAMESPACE=$1; shift
JOB_TIMEOUT=""
ONLY=""; VERIFY_ONLY=false; VERIFY=false; FORCE=false; PG_JOBS=2; PG_COMPRESS=""
LOG_DIR=""; ASSUME_YES=false; SCALE_UP_ONLY=false; RESUME=false; SHARED_EXCLUDES=""; CASTDIR_EXCLUDES=""
while [ $# -gt 0 ]; do
    case $1 in
    --components) ONLY=$(echo "$2" | tr ',' ' '); shift ;;
    --verify-only) VERIFY_ONLY=true ;;
    --verify) VERIFY=true ;;
    --force) FORCE=true ;;
    --pg-jobs) PG_JOBS=$2; shift ;;
    --init-util-image) INIT_UTIL_IMAGE=$2; shift ;;
    --pg-image) PG_IMAGE=$2; shift ;;
    --job-timeout) JOB_TIMEOUT=$2; shift ;;
    --log-dir) LOG_DIR=$2; shift ;;
    --argocd-sync-disabled) ARGOCD_SYNC_DISABLED=true ;;
    --context) KUBE_CONTEXT=$2; shift ;;
    --yes) ASSUME_YES=true ;;
    --scale-up) SCALE_UP_ONLY=true ;;
    --resume) RESUME=true ;;
    *) usage ;;
    esac
    shift
done
[ -n "$JOB_TIMEOUT" ] && set_job_timeout "$JOB_TIMEOUT"

pin_context
$KC get namespace "$NAMESPACE" >/dev/null || die "namespace $NAMESPACE not found (or no access to the cluster)"
# From here on, a lost connection to the cluster is waited for (see cluster_call)
RECONNECT=1
detect_kruise

if [ "$SCALE_UP_ONLY" = "true" ]; then
    scale_up_only
    exit 0
fi

run_phase() {
    local phase=$1 c jobs=()
    for c in "${COMPONENTS[@]}"; do
        define_job "$phase" "$c"
        # Before the stop: the postgres dump of a logical backup is always fully verified
        # (pg_restore reads its own files, they cannot be hashed while restored); the
        # others with --verify only
        if [ "$phase" = "verify" ] && { { [ "$c" = "postgres" ] && [ "$DB_MODE" = "logical" ]; } || [ "$VERIFY" = "true" ]; }; then J_VERIFY_LEVEL=full; fi
        start_job
        jobs+=("$J_NAME")
    done
    wait_jobs "${jobs[@]}"
}

if [ "$RESUME" = "true" ]; then
    # ------------------------------------------------------------ resume
    exists configmap "$RUN_CM" || die "no interrupted run to resume in namespace $NAMESPACE of context '$KUBE_CONTEXT' (a run started on another cluster is resumed with --context <its context>)"
    [ "$(run_get operation)" = "restore" ] || die "the interrupted run is a $(run_get operation): resume it with $(run_script "$(run_get operation)") $NAMESPACE$(ctx_opt) --resume"
    RUN_ID=$(run_get run_id); BACKUP_ID=$(run_get backup_id); STEP=$(run_get step); RUN_OP=restore
    read -r -a COMPONENTS <<< "$(run_get components)"
    KEEP=$(run_get keep); PG_JOBS=$(run_get pg_jobs); FORCE=$(run_get force)
    INIT_UTIL_IMAGE=$(run_get init_util_image); PG_IMAGE=$(run_get pg_image); NEO4J_IMAGE=$(run_get neo4j_image)
    DB_MODE=$(run_get db_mode); DB_MODE=${DB_MODE:-logical}   # runs started before db_mode existed were logical
    [ -n "$JOB_TIMEOUT" ] || JOB_DEADLINE=$(run_get job_deadline); JOB_DEADLINE=${JOB_DEADLINE:-172800}
    LOG_DIR=${LOG_DIR:-$LOG_BASE/imaging-cluster-restore-$NAMESPACE-$RUN_ID}
    mkdir -p "$LOG_DIR" || die "cannot create $LOG_DIR"
    detect_argocd
    banner "Resuming the restore of backup $BACKUP_ID (step: $STEP)"
    echo "Components : ${COMPONENTS[*]}"
    echo "Logs       : $LOG_DIR"
    [ -n "$ARGOCD_APP" ] && echo "ArgoCD     : the automated sync of '$ARGOCD_APP' must still be disabled"
else
    # ------------------------------------------------------------ backup to restore
    check_no_interrupted_run
    ACTIVE=$(k get jobs -l app.kubernetes.io/part-of=$PART_OF -o jsonpath='{range .items[?(@.status.active)]}{.metadata.name} {end}')
    [ -z "$ACTIVE" ] || die "backup/restore Jobs still running: $ACTIVE"

    exists configmap "$INFO_CM" || die "no backup found in namespace $NAMESPACE (configmap $INFO_CM)"
    BACKUP_ID=$(info_value backup_id)
    # Backups made before db_mode existed are logical
    DB_MODE=$(info_value db_mode); DB_MODE=${DB_MODE:-logical}
    case $(info_value status) in
    verified) ;;
    complete) warn "backup $BACKUP_ID was not checked after its creation (--no-verify): only cheap checks are done before the instance is stopped. Use --verify to verify every checksum first" ;;
    check_failed) [ "$FORCE" = "true" ] || die "the check of backup $BACKUP_ID after its creation failed: it is not usable (use --force to restore it anyway)" ;;
    *) die "the last backup ($BACKUP_ID) is not complete (status: $(info_value status))" ;;
    esac
    COMPONENTS=()
    for c in $(info_value components); do
        [ -z "$ONLY" ] || [[ " $ONLY " == *" $c "* ]] || continue
        exists pvc "imaging-backup-$c" || die "backup volume imaging-backup-$c not found"
        exists pvc "$(source_pvc "$c")" || die "volume $(source_pvc "$c") to restore not found"
        COMPONENTS+=("$c")
    done
    [ ${#COMPONENTS[@]} -gt 0 ] || die "no component to restore"
    for c in $ONLY; do [[ " $(info_value components) " == *" $c "* ]] || die "component $c is not part of backup $BACKUP_ID"; done

    # The backup must be restored with the versions it was made with: Neo4j stores
    # and schemas migrated by the upgrade are not readable by the previous version
    detect_images
    PG_IMAGE=${PG_IMAGE:-$POSTGRES_IMAGE}
    MISMATCH=""
    check_image() {
        local what=$1 now=$2 then=$3
        [ -z "$then" ] || [ "$now" = "$then" ] || MISMATCH+="    $what: backup $then, instance $now"$'\n'
    }
    check_image neo4j "$NEO4J_IMAGE" "$(info_value image_neo4j)"
    check_image postgres "$POSTGRES_IMAGE" "$(info_value image_postgres)"
    check_image analysis-node "$ANALYSIS_IMAGE" "$(info_value image_analysis)"
    check_image init-util "$INIT_UTIL_IMAGE" "$(info_value image_init_util)"
    HELM_RELEASE=$(info_value helm_release); HELM_REVISION=$(info_value helm_revision)

    RUN_ID=restore-$(date -u +%Y%m%d-%H%M%S)
    LOG_DIR=${LOG_DIR:-$LOG_BASE/imaging-cluster-restore-$NAMESPACE-$RUN_ID}

    banner "Imaging in-cluster restore"
    echo "Namespace  : $NAMESPACE"
    echo "Backup id  : $BACKUP_ID (started $(info_value started))"
    [ -n "$HELM_RELEASE" ] && echo "Backup made at Helm release $HELM_RELEASE revision $HELM_REVISION ($(info_value helm_chart))"
    [ -n "$(info_value argocd_app)" ] && echo "Backup made with ArgoCD application $(info_value argocd_app)"
    echo "Components : ${COMPONENTS[*]}"
    if [ "$DB_MODE" = "logical" ]; then echo "Databases  : logical backup (restored with pg_restore / neo4j-admin database load)"
    else echo "Databases  : physical backup (data files copied back as they were)"; fi
    echo "Logs       : $LOG_DIR"
    if [ -n "$MISMATCH" ]; then
        echo
        echo "The images of the instance differ from the ones of the backup:"
        printf '%s' "$MISMATCH"
        [ -n "$HELM_RELEASE" ] && echo "Roll the release back first: helm rollback $HELM_RELEASE $HELM_REVISION -n $NAMESPACE"
        [ -n "$(info_value argocd_app)" ] && echo "With ArgoCD, set the application back to the revision of the backup and sync it first"
        [ "$DB_MODE" = "physical" ] && echo "Physical backup: data files are only readable by the same major version of postgres / Neo4j: with another version, the database does not start after the restore."
        [ "$FORCE" = "true" ] || [ "$VERIFY_ONLY" = "true" ] || die "restore refused (use --force to restore anyway)"
    fi
    mkdir -p "$LOG_DIR" || die "cannot create $LOG_DIR"
    create_scripts_cm "$SCRIPT_DIR/lib/jobs"

    # -------------------------------------------------------- verification
    [ "$VERIFY_ONLY" = "true" ] && VERIFY=true
    if [ "$VERIFY" = "true" ]; then
        banner "Verifying the backup: every checksum (the instance keeps running)"
    else
        banner "Verifying the backup (the instance keeps running)"
    fi
    run_phase verify || die "verification failed: nothing has been modified"
    log "Backup $BACKUP_ID verified"
    [ "$VERIFY_ONLY" = "true" ] && exit 0

    echo
    echo "ALL THE DATA OF THE COMPONENTS ABOVE WILL BE REPLACED by backup $BACKUP_ID; the instance is stopped during the restore."
    [ "$DB_MODE" = "physical" ] && [[ " ${COMPONENTS[*]} " == *" postgres "* ]] && echo "postgres: its whole data directory is replaced, databases created after the backup included."
    if [ "$ASSUME_YES" != "true" ]; then
        read -r -p "Type YES to continue: " ANSWER
        [ "$ANSWER" = "YES" ] || { echo "Cancelled."; exit 0; }
    fi
    argocd_check restore

    # pg_restore goes through the postgres server, which keeps running; the data files of a
    # physical backup are copied back with the server stopped like the rest of the instance
    KEEP=""
    [ "$DB_MODE" = "logical" ] && exists statefulsets.apps $POSTGRES_STS && [[ " ${COMPONENTS[*]} " == *" postgres "* ]] && KEEP=$POSTGRES_STS
    # From here on, the run can be finished with --resume
    run_start restore "backup_id=$BACKUP_ID" "components=${COMPONENTS[*]}" "db_mode=$DB_MODE" "keep=$KEEP" \
        "pg_jobs=$PG_JOBS" "force=$FORCE" "job_deadline=$JOB_DEADLINE" \
        "init_util_image=$INIT_UTIL_IMAGE" "pg_image=$PG_IMAGE" "neo4j_image=$NEO4J_IMAGE"
    STEP=stopping
fi

trap 'echo; warn "interrupted: the Jobs keep running in the cluster and the instance is stopped. Finish the restore with: $0 $NAMESPACE$(ctx_opt) --resume"; exit 130' INT TERM

# ---------------------------------------------------------------- stop
if [ "$STEP" = "stopping" ]; then
    banner "Stopping the instance"
    record_replicas
    scale_down $KEEP
    [ -n "$KEEP" ] && ensure_postgres_running
    run_step jobs
    STEP=jobs
fi

# ---------------------------------------------------------------- restore
if [ "$STEP" = "jobs" ]; then
    banner "Restoring (one Job per component, in parallel)"
    START=$(date +%s)
    if ! run_phase restore; then
        # The run is over: the instance stays stopped (replicas kept in configmap STATE_CM)
        run_end
        trap - INT TERM
        banner "RESTORE FAILED"
        echo "The instance is left STOPPED: check the Job logs in $LOG_DIR, fix the cause and run the restore again."
        echo "To restart it as is: $0 $NAMESPACE$(ctx_opt) --scale-up"
        exit 1
    fi
    log "Duration: $(( ($(date +%s) - START) / 60 )) min"
    run_step finishing
    STEP=finishing
fi

# ---------------------------------------------------------------- restart
banner "Restarting the instance"
scale_up_recorded
run_end
trap - INT TERM

banner "RESTORE COMPLETED"
echo "Backup $BACKUP_ID restored. Job logs: $LOG_DIR"
echo "Check the instance in Console once all the pods are ready."
argocd_reminder
