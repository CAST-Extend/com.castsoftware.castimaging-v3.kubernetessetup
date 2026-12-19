#!/bin/bash
# =========================================================================
# Imaging Kubernetes in-cluster backup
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

usage() {
    cat <<USAGE
Usage: $0 <namespace> [options]
       $0 <namespace> --resume       Finish a backup interrupted on the client side
       $0 <namespace> --scale-up     Abandon an interrupted backup and restart the instance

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
  --log-dir DIR             Folder for the Job logs (default: <user temp folder>/imaging-cluster-backup-<namespace>-<id>)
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
BACKUP_CASTDIR=false; BACKUP_POSTGRES=true; SHARED_EXCLUDES=""; CASTDIR_EXCLUDES=""; DB_MODE=logical
STORAGE_CLASS=""; PG_JOBS=2; PG_COMPRESS=gzip:1; SKIP_SPACE_CHECK=false
LEAVE_STOPPED=false; NO_VERIFY=false; LOG_DIR=""; ASSUME_YES=false; OVERWRITE=false; SCALE_UP_ONLY=false; RESUME=false
declare -A SIZES=()
while [ $# -gt 0 ]; do
    case $1 in
    --castdir) BACKUP_CASTDIR=true ;;
    --no-postgres) BACKUP_POSTGRES=false ;;
    --logical) DB_MODE=logical ;;
    --physical) DB_MODE=physical ;;
    --exclude) SHARED_EXCLUDES+="$2"$'\n'; shift ;;
    --castdir-exclude) CASTDIR_EXCLUDES+="$2"$'\n'; shift ;;
    --storage-class) STORAGE_CLASS=$2; shift ;;
    --size) [[ "$2" == *=* ]] || usage; SIZES[${2%%=*}]=${2#*=}; shift ;;
    --pg-jobs) PG_JOBS=$2; shift ;;
    --pg-compress) PG_COMPRESS=$2; shift ;;
    --init-util-image) INIT_UTIL_IMAGE=$2; shift ;;
    --pg-image) PG_IMAGE=$2; shift ;;
    --skip-space-check) SKIP_SPACE_CHECK=true ;;
    --overwrite) OVERWRITE=true ;;
    --leave-stopped) LEAVE_STOPPED=true ;;
    --no-verify) NO_VERIFY=true ;;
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

# Patches the status of the backup in INFO_CM
set_info_status() {
    k patch configmap "$INFO_CM" --type merge \
        -p "{\"data\":{\"status\":\"$1\",\"updated\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}}" >/dev/null \
        || warn "cannot record status $1 in configmap $INFO_CM"
}

if [ "$RESUME" = "true" ]; then
    # ------------------------------------------------------------ resume
    exists configmap "$RUN_CM" || die "no interrupted run to resume in namespace $NAMESPACE of context '$KUBE_CONTEXT' (a run started on another cluster is resumed with --context <its context>)"
    [ "$(run_get operation)" = "backup" ] || die "the interrupted run is a $(run_get operation): resume it with $(run_script "$(run_get operation)") $NAMESPACE$(ctx_opt) --resume"
    RUN_ID=$(run_get run_id); BACKUP_ID=$RUN_ID; STEP=$(run_get step); RUN_OP=backup
    read -r -a COMPONENTS <<< "$(run_get components)"
    LEAVE_STOPPED=$(run_get leave_stopped); KEEP=$(run_get keep); NO_VERIFY=$(run_get no_verify)
    PG_JOBS=$(run_get pg_jobs); PG_COMPRESS=$(run_get pg_compress); SKIP_SPACE_CHECK=$(run_get skip_space_check)
    SHARED_EXCLUDES=$(run_get shared_excludes); CASTDIR_EXCLUDES=$(run_get castdir_excludes)
    INIT_UTIL_IMAGE=$(run_get init_util_image); PG_IMAGE=$(run_get pg_image); NEO4J_IMAGE=$(run_get neo4j_image)
    DB_MODE=$(run_get db_mode); DB_MODE=${DB_MODE:-logical}   # runs started before db_mode existed were logical
    [ -n "$JOB_TIMEOUT" ] || JOB_DEADLINE=$(run_get job_deadline); JOB_DEADLINE=${JOB_DEADLINE:-172800}
    HELM_RELEASE=$(info_value helm_release); HELM_REVISION=$(info_value helm_revision)
    LOG_DIR=${LOG_DIR:-$LOG_BASE/imaging-cluster-backup-$NAMESPACE-$BACKUP_ID}
    mkdir -p "$LOG_DIR" || die "cannot create $LOG_DIR"
    detect_argocd
    banner "Resuming backup $BACKUP_ID (step: $STEP)"
    echo "Components : ${COMPONENTS[*]}"
    echo "Logs       : $LOG_DIR"
    [ -n "$ARGOCD_APP" ] && echo "ArgoCD     : the automated sync of '$ARGOCD_APP' must still be disabled"
else
    # ------------------------------------------------------------ what to back up
    check_no_interrupted_run
    ACTIVE=$(k get jobs -l app.kubernetes.io/part-of=$PART_OF -o jsonpath='{range .items[?(@.status.active)]}{.metadata.name} {end}')
    [ -z "$ACTIVE" ] || die "backup/restore Jobs still running: $ACTIVE"

    detect_images
    COMPONENTS=()
    # The embedded postgres is backed up whenever it is deployed (CastStorageService.enable),
    # even if it is stopped (it is then started for the backup only); with an external
    # postgres (CustomPostgres), console-postgres does not exist and postgres is skipped
    if ! exists statefulsets.apps $POSTGRES_STS; then
        warn "no embedded postgres ($POSTGRES_STS not deployed): postgres is not backed up. An external postgres instance must be backed up with its own tools"
    elif [ "$BACKUP_POSTGRES" = "true" ]; then
        COMPONENTS+=(postgres)
    else
        warn "postgres is not backed up (--no-postgres)"
    fi
    if exists statefulsets.apps $NEO4J_STS && exists pvc "$(source_pvc neo4j)"; then
        COMPONENTS+=(neo4j)
    else
        log "No Neo4j database ($NEO4J_STS not deployed, e.g. Viewer.enable=false): neo4j is not backed up"
    fi
    exists pvc $SHARED_PVC && COMPONENTS+=(shared)
    if [ "$BACKUP_CASTDIR" = "true" ]; then
        for o in $(castdir_ordinals); do COMPONENTS+=("castdir-$o"); done
    fi
    [ ${#COMPONENTS[@]} -gt 0 ] || die "nothing to back up in namespace $NAMESPACE"
    for c in "${COMPONENTS[@]}"; do
        case $c in
        postgres|neo4j)
            if [ "$DB_MODE" = "logical" ]; then
                [ "$c" = "neo4j" ] || [ -n "${PG_IMAGE:-$POSTGRES_IMAGE}" ] || die "postgres image not found: use --pg-image"
            else
                [ -n "$INIT_UTIL_IMAGE" ] || die "init-util image not found in the instance: use --init-util-image"
            fi ;;
        *) [ -n "$INIT_UTIL_IMAGE" ] || die "init-util image not found in the instance: use --init-util-image" ;;
        esac
    done
    PG_IMAGE=${PG_IMAGE:-$POSTGRES_IMAGE}
    # A logical backup dumps postgres through its server, which keeps running; a physical
    # backup copies its data files, the server being stopped like the rest of the instance
    KEEP=""
    [ "$DB_MODE" = "logical" ] && [[ " ${COMPONENTS[*]} " == *" postgres "* ]] && KEEP=$POSTGRES_STS

    if [ -z "$STORAGE_CLASS" ]; then
        STORAGE_CLASS=$(k get pvc db-data -o jsonpath='{.spec.storageClassName}' 2>/dev/null)
        [ -n "$STORAGE_CLASS" ] || STORAGE_CLASS=$(k get pvc "$(source_pvc neo4j)" -o jsonpath='{.spec.storageClassName}' 2>/dev/null)
    fi

    BACKUP_ID=$(date -u +%Y%m%d-%H%M%S)
    RUN_ID=$BACKUP_ID
    LOG_DIR=${LOG_DIR:-$LOG_BASE/imaging-cluster-backup-$NAMESPACE-$BACKUP_ID}

    HELM_RELEASE=""; HELM_REVISION=""; HELM_CHART=""
    if command -v helm >/dev/null 2>&1; then
        HELM_RELEASE=$($HELM list -n "$NAMESPACE" -q 2>/dev/null | head -1)
        if [ -n "$HELM_RELEASE" ]; then
            HELM_LIST=$($HELM list -n "$NAMESPACE" --filter "^$HELM_RELEASE\$" -o yaml 2>/dev/null)
            HELM_REVISION=$(echo "$HELM_LIST" | sed -n 's/^ *-\{0,1\} *revision: *"\{0,1\}\([0-9]*\)"\{0,1\}/\1/p' | head -1)
            HELM_CHART=$(echo "$HELM_LIST" | sed -n 's/^ *-\{0,1\} *chart: *//p' | head -1)
        fi
    fi

    # ------------------------------------------------------------ summary
    banner "Imaging in-cluster backup"
    echo "Namespace     : $NAMESPACE"
    echo "Backup id     : $BACKUP_ID"
    [ -n "$HELM_RELEASE" ] && echo "Helm release  : $HELM_RELEASE, revision $HELM_REVISION ($HELM_CHART)"
    echo "Storage class : ${STORAGE_CLASS:-<cluster default>}"
    if [ "$DB_MODE" = "logical" ]; then echo "Databases     : logical backup (pg_dump, neo4j-admin database dump)"
    else echo "Databases     : physical backup (cold copy of their data files)"; fi
    echo "Logs          : $LOG_DIR"
    echo
    printf "%-12s %-40s %-28s %s\n" COMPONENT "VOLUME BACKED UP" "BACKUP VOLUME" SIZE
    for c in "${!SIZES[@]}"; do
        [ "$(to_bytes "${SIZES[$c]}")" -gt 0 ] || die "invalid size for $c: ${SIZES[$c]} (e.g. 300Gi)"
    done
    RESIZE=()       # components whose existing backup volume is expanded
    NOTES=()
    for c in "${COMPONENTS[@]}"; do
        src=$(source_pvc "$c")
        bk="imaging-backup-$c"
        if exists pvc "$bk"; then
            cur=$(k get pvc "$bk" -o jsonpath='{.status.capacity.storage}')
            size="$cur (existing)"
            if [ -n "${SIZES[$c]:-}" ]; then
                if [ "$(to_bytes "${SIZES[$c]}")" -gt "$(to_bytes "$cur")" ]; then
                    sc=$(k get pvc "$bk" -o jsonpath='{.spec.storageClassName}')
                    # Storage classes are cluster-wide: with the rights of the namespace only,
                    # they cannot be read and the expansion is simply attempted (the cluster
                    # refuses it if the storage class does not allow it)
                    if [ -n "$sc" ] && ! can_i get storageclasses.storage.k8s.io; then
                        NOTES+=("storage class $sc not readable (no cluster-wide rights): the expansion of $bk is attempted, it fails if the storage class does not allow volume expansion")
                    else
                        [ "$($KC get storageclass "$sc" -o jsonpath='{.allowVolumeExpansion}' 2>/dev/null)" = "true" ] \
                            || die "$bk cannot be expanded to ${SIZES[$c]}: its storage class ${sc:-<none>} does not allow volume expansion. Delete the backup volumes with InClusterBackupCleanup, then run the backup again: they are created with the requested size. Nothing has been modified."
                    fi
                    size="$cur -> ${SIZES[$c]} (existing, expanded)"
                    RESIZE+=("$c")
                else
                    NOTES+=("--size $c=${SIZES[$c]} ignored: $bk already has $cur (a volume cannot be shrunk)")
                fi
            fi
            if [ -n "$STORAGE_CLASS" ] && [ "$STORAGE_CLASS" != "$(k get pvc "$bk" -o jsonpath='{.spec.storageClassName}')" ]; then
                NOTES+=("--storage-class ignored for $bk, which already exists (storage class $(k get pvc "$bk" -o jsonpath='{.spec.storageClassName}'))")
            fi
        else
            size=${SIZES[$c]:-$(k get pvc "$src" -o jsonpath='{.spec.resources.requests.storage}')}
        fi
        printf "%-12s %-40s %-28s %s\n" "$c" "$src" "$bk" "$size"
    done
    for n in "${NOTES[@]}"; do echo "Note: $n"; done
    [ -n "$SHARED_EXCLUDES" ] && echo "Excluded from the shared directory: $(echo $SHARED_EXCLUDES)"
    [ -n "$CASTDIR_EXCLUDES" ] && echo "Excluded from the CAST directories: $(echo $CASTDIR_EXCLUDES)"
    PREVIOUS=$(info_value backup_id)
    PREVIOUS_STATUS=$(info_value status)
    echo
    if [ -n "$PREVIOUS" ] && { [ "$PREVIOUS_STATUS" = "complete" ] || [ "$PREVIOUS_STATUS" = "verified" ]; } && [ "$OVERWRITE" != "true" ]; then
        desc="taken $(info_value started)"
        [ -n "$(info_value helm_revision)" ] && desc+=", helm revision $(info_value helm_revision) ($(info_value helm_chart))"
        [ -n "$(info_value argocd_app)" ] && desc+=", ArgoCD application $(info_value argocd_app)"
        echo "A complete backup is already present: $PREVIOUS ($desc)."
        echo "A new backup DELETES it before writing the new one: if the new backup fails, no backup is left."
        echo "Make sure it is not the backup you need (e.g. the one taken before an upgrade that failed), then either:"
        echo "  - run the backup again with --overwrite, or"
        echo "  - delete it first with InClusterBackupCleanup.sh $NAMESPACE"
        die "a complete backup ($PREVIOUS) is already present: use --overwrite to replace it. Nothing has been modified."
    fi
    [ -n "$PREVIOUS" ] && echo "The previous backup ($PREVIOUS, $PREVIOUS_STATUS) will be REPLACED."
    echo "The instance is STOPPED during the backup$( [ -n "$KEEP" ] && echo " (except the embedded postgres)")$( [ "$LEAVE_STOPPED" = "true" ] && echo " and stays stopped at the end")."
    retain_check
    if [ "$ASSUME_YES" != "true" ]; then
        read -r -p "Continue? (y/N) " ANSWER
        [[ "$ANSWER" =~ ^[yY] ]] || { echo "Cancelled."; exit 0; }
    fi
    argocd_check backup
    mkdir -p "$LOG_DIR" || die "cannot create $LOG_DIR"

    # ------------------------------------------------------------ backup volumes
    banner "Preparing the backup volumes"
    create_scripts_cm "$SCRIPT_DIR/lib/jobs"
    for c in "${COMPONENTS[@]}"; do
        pvc="imaging-backup-$c"
        if exists pvc "$pvc"; then
            if [[ " ${RESIZE[*]} " == *" $c "* ]]; then expand_pvc "$pvc" "${SIZES[$c]}"
            else log "$pvc exists, reused"; fi
            continue
        fi
        size=${SIZES[$c]:-$(k get pvc "$(source_pvc "$c")" -o jsonpath='{.spec.resources.requests.storage}')}
        cat <<PVC | k apply -f - >/dev/null || die "cannot create $pvc"
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $pvc
  labels:
    app.kubernetes.io/part-of: $PART_OF
    imaging-backup/component: $c
spec:
  accessModes: [ReadWriteOnce]
$( [ -n "$STORAGE_CLASS" ] && echo "  storageClassName: $STORAGE_CLASS")
  resources:
    requests:
      storage: $size
PVC
        log "$pvc created ($size)"
    done

    TMP_INFO=$(mktemp)
    cat > "$TMP_INFO" <<INFO
backup_id=$BACKUP_ID
status=running
started=$(date -u +%Y-%m-%dT%H:%M:%SZ)
updated=$(date -u +%Y-%m-%dT%H:%M:%SZ)
components=${COMPONENTS[*]}
db_mode=$DB_MODE
image_neo4j=$NEO4J_IMAGE
image_postgres=$POSTGRES_IMAGE
image_analysis=$ANALYSIS_IMAGE
image_init_util=$INIT_UTIL_IMAGE
helm_release=$HELM_RELEASE
helm_revision=$HELM_REVISION
helm_chart=$HELM_CHART
argocd_app=$ARGOCD_APP
INFO
    k create configmap "$INFO_CM" --from-env-file="$TMP_INFO" --dry-run=client -o yaml | k apply -f - >/dev/null \
        || die "cannot write configmap $INFO_CM"
    k label configmap "$INFO_CM" app.kubernetes.io/part-of=$PART_OF --overwrite >/dev/null
    rm -f "$TMP_INFO"
    if [ -n "$HELM_RELEASE" ]; then
        TMP_VALUES=$(mktemp)
        if $HELM get values "$HELM_RELEASE" -n "$NAMESPACE" -o yaml > "$TMP_VALUES" 2>/dev/null; then
            k create secret generic "$HELM_SECRET" --from-file=values.yaml="$TMP_VALUES" --dry-run=client -o yaml | k apply -f - >/dev/null
            k label secret "$HELM_SECRET" app.kubernetes.io/part-of=$PART_OF --overwrite >/dev/null
            log "Helm values of revision $HELM_REVISION saved in secret $HELM_SECRET"
        fi
        rm -f "$TMP_VALUES"
    fi

    # From here on, the run can be finished with --resume
    run_start backup "components=${COMPONENTS[*]}" "db_mode=$DB_MODE" "leave_stopped=$LEAVE_STOPPED" "keep=$KEEP" "no_verify=$NO_VERIFY" \
        "pg_jobs=$PG_JOBS" "pg_compress=$PG_COMPRESS" "skip_space_check=$SKIP_SPACE_CHECK" "job_deadline=$JOB_DEADLINE" \
        "shared_excludes=$SHARED_EXCLUDES" "castdir_excludes=$CASTDIR_EXCLUDES" \
        "init_util_image=$INIT_UTIL_IMAGE" "pg_image=$PG_IMAGE" "neo4j_image=$NEO4J_IMAGE"
    STEP=stopping
fi

trap 'echo; warn "interrupted: the Jobs keep running in the cluster. Finish the backup with: $0 $NAMESPACE$(ctx_opt) --resume"; exit 130' INT TERM

# ---------------------------------------------------------------- stop
if [ "$STEP" = "stopping" ]; then
    banner "Stopping the instance"
    record_replicas
    scale_down $KEEP
    [ -n "$KEEP" ] && ensure_postgres_running
    run_step jobs
    STEP=jobs
fi

# ---------------------------------------------------------------- back up
if [ "$STEP" = "jobs" ]; then
    banner "Backing up (one Job per component, in parallel)"
    JOBS=()
    for c in "${COMPONENTS[@]}"; do
        define_job backup "$c"
        start_job
        JOBS+=("$J_NAME")
    done
    START=$(date +%s)
    if wait_jobs "${JOBS[@]}"; then RESULT=complete; else RESULT=failed; fi
    log "Duration: $(( ($(date +%s) - START) / 60 )) min"
    for c in "${COMPONENTS[@]}"; do retain_pv "imaging-backup-$c"; done
    set_info_status $RESULT
    k patch configmap "$RUN_CM" --type merge -p "{\"data\":{\"result\":\"$RESULT\"}}" >/dev/null
    run_step finishing
    STEP=finishing
fi

# ---------------------------------------------------------------- restart
RESULT=${RESULT:-$(run_get result)}
if [ "$STEP" = "finishing" ]; then
    if [ "$LEAVE_STOPPED" = "true" ] && [ "$RESULT" = "complete" ]; then
        banner "The instance is left stopped"
    else
        banner "Restarting the instance"
        scale_up_recorded
    fi
    run_step checking
    STEP=checking
fi

# ---------------------------------------------------------------- post-backup check
# Every file is read back from the backup volumes and compared with its checksum
# (computed while writing; for a logical postgres dump, computed here). The instance is already
# running: this takes no downtime, and a restore then only needs cheap checks.
if [ "$STEP" = "checking" ] && [ "$RESULT" = "complete" ]; then
    if [ "$NO_VERIFY" = "true" ]; then
        warn "the backup is not checked (--no-verify): check it later with InClusterBackupReport.sh $NAMESPACE --verify"
    else
        banner "Checking the backup ($( [ "$LEAVE_STOPPED" = "true" ] && echo "the instance is left stopped" || echo "the instance has been restarted: it takes a few minutes before it is available"))"
        JOBS=()
        for c in "${COMPONENTS[@]}"; do
            define_job check "$c"
            start_job
            JOBS+=("$J_NAME")
        done
        START=$(date +%s)
        if wait_jobs "${JOBS[@]}"; then RESULT=verified; else RESULT=check_failed; fi
        log "Duration: $(( ($(date +%s) - START) / 60 )) min"
        set_info_status $RESULT
        k patch configmap "$INFO_CM" --type merge -p "{\"data\":{\"verified\":\"$( [ "$RESULT" = "verified" ] && date -u +%Y-%m-%dT%H:%M:%SZ)\"}}" >/dev/null
    fi
fi
run_end
trap - INT TERM

case $RESULT in
verified) banner "BACKUP COMPLETE AND VERIFIED" ;;
complete) banner "BACKUP COMPLETE (not verified)" ;;
check_failed) banner "BACKUP CHECK FAILED: the backup is not usable (see the logs of the imaging-check-* Jobs)" ;;
*) banner "BACKUP $(echo "$RESULT" | tr a-z A-Z)" ;;
esac
echo "Backup id: $BACKUP_ID   Job logs: $LOG_DIR"
if [ "$LEAVE_STOPPED" = "true" ] && [ "$RESULT" = "check_failed" ]; then
    echo "The instance is left stopped: do NOT upgrade it without a usable backup. Restart it with: $0 $NAMESPACE$(ctx_opt) --scale-up"
elif [ "$LEAVE_STOPPED" = "true" ] && [ "$RESULT" != "failed" ]; then
    echo "The instance is left stopped: upgrade it now (helm upgrade restarts it), or restart it with: $0 $NAMESPACE$(ctx_opt) --scale-up"
else
    echo "The instance has been restarted: it is available once all its pods are ready (a few minutes)."
fi
[ -n "$HELM_RELEASE" ] && echo "Helm release $HELM_RELEASE at revision $HELM_REVISION: after a failed upgrade, run 'helm rollback $HELM_RELEASE $HELM_REVISION -n $NAMESPACE' then InClusterRestore.sh"
argocd_reminder
retain_reminder
[ "$RESULT" = "complete" ] || [ "$RESULT" = "verified" ] || exit 1
