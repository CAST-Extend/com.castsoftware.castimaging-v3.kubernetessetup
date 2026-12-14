#!/bin/bash
# =========================================================================
# Imaging Kubernetes in-cluster backup: report
# =========================================================================
# Describes the backup made by InClusterBackup.sh in a namespace, without
# modifying anything (the instance keeps running):
#   - the backup: id, dates, status, components, Helm / ArgoCD revision, images
#   - whether it can be restored as is, or after a rollback (images compared
#     with the ones of the instance)
#   - runs in progress or interrupted, Jobs left in the namespace
#   - the backup volumes: size, storage class, disk, reclaim policy, zone,
#     volumes not part of the backup, disks left without a claim
#   - the content of every backup volume, read by a small read-only Job per
#     volume: completeness, backup id, size, files, manifest, largest entries,
#     and with --verify the checksums of every file
# Exit code: 0 when the backup is complete and consistent, 1 otherwise.
# See README.md
# =========================================================================

usage() {
    cat <<USAGE
Usage: $0 <namespace> [options]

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
USAGE
    exit 1
}

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
. "$SCRIPT_DIR/lib/lib.sh"
set -o pipefail

[ $# -ge 1 ] && [[ "$1" != -* ]] || usage
NAMESPACE=$1; shift
JOB_TIMEOUT=""
VERIFY=false; NO_CONTENT=false; LOG_DIR=""; KEEP_LOGS=false
while [ $# -gt 0 ]; do
    case $1 in
    --verify) VERIFY=true ;;
    --no-content) NO_CONTENT=true ;;
    --init-util-image) INIT_UTIL_IMAGE=$2; shift ;;
    --job-timeout) JOB_TIMEOUT=$2; shift ;;
    --log-dir) LOG_DIR=$2; KEEP_LOGS=true; shift ;;
    --context) KUBE_CONTEXT=$2; shift ;;
    *) usage ;;
    esac
    shift
done
[ -n "$JOB_TIMEOUT" ] && set_job_timeout "$JOB_TIMEOUT"

pin_context quiet
$KC get namespace "$NAMESPACE" >/dev/null || die "namespace $NAMESPACE not found (or no access to the cluster)"
# From here on, a lost connection to the cluster is waited for (see cluster_call)
RECONNECT=1
SEL=app.kubernetes.io/part-of=$PART_OF
PROBLEMS=()
problem() { PROBLEMS+=("$*"); }

# Human-readable size of a number of bytes
hb() {
    [ -n "$1" ] || { echo "?"; return; }
    awk -v b="$1" 'BEGIN { split("B KiB MiB GiB TiB PiB", u, " "); i = 1
        while (b >= 1024 && i < 6) { b /= 1024; i++ }
        printf (i == 1 ? "%d %s" : "%.1f %s"), b, u[i] }'
}
field() { printf "  %-22s %s\n" "$1" "$2"; }

banner "Imaging in-cluster backup report"
field "Namespace" "$NAMESPACE"
field "Cluster" "$KUBE_CONTEXT"
field "Report date" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# ---------------------------------------------------------------- backup
banner "Backup"
BACKUP_ID=""; COMPONENTS=""; STATUS=""
if exists configmap "$INFO_CM"; then
    BACKUP_ID=$(info_value backup_id); STATUS=$(info_value status); COMPONENTS=$(info_value components)
    field "Backup id" "$BACKUP_ID"
    field "Status" "$STATUS"
    field "Started" "$(info_value started)"
    field "Last update" "$(info_value updated)"
    field "Components" "$COMPONENTS"
    case $(info_value db_mode) in
    physical) field "Databases" "physical backup (cold copy of their data files)" ;;
    *) field "Databases" "logical backup (pg_dump, neo4j-admin database dump)" ;;
    esac
    if [ -n "$(info_value helm_release)" ]; then
        field "Helm release" "$(info_value helm_release), revision $(info_value helm_revision) ($(info_value helm_chart))"
    fi
    [ -n "$(info_value argocd_app)" ] && field "ArgoCD application" "$(info_value argocd_app)"
    if exists secret "$HELM_SECRET"; then field "Helm values" "saved (secret $HELM_SECRET)"
    else field "Helm values" "not saved"; fi
    case $STATUS in
    verified) field "Checked after backup" "yes, $(info_value verified): every file read back and matching its checksum" ;;
    complete) field "Checked after backup" "no (--no-verify, or interrupted): use --verify" ;;
    check_failed) problem "the check of the backup after its creation failed (status check_failed)" ;;
    *) problem "the backup is not complete (status: ${STATUS:-unknown})" ;;
    esac
else
    echo "  No backup in this namespace (configmap $INFO_CM not found)."
    problem "no backup description (configmap $INFO_CM)"
fi

# ---------------------------------------------------------------- runs
banner "Runs and Jobs"
RUN_BUSY=false
if exists configmap "$RUN_CM"; then
    RUN_BUSY=true
    echo "  INTERRUPTED $(run_get operation): $(run_get run_id), step $(run_get step), started $(run_get started)"
    echo "    finish it with: $(run_script "$(run_get operation)") $NAMESPACE$(ctx_opt) --resume (or abandon it with --scale-up)"
    [ "$(run_get operation)" = "backup" ] && problem "the backup was interrupted ($(run_get run_id))"
fi
if exists configmap "$STATE_CM"; then
    echo "  The instance is STOPPED by a backup/restore run (replicas recorded in configmap $STATE_CM)"
fi
ACTIVE=$(k get jobs -l $SEL -o jsonpath='{range .items[?(@.status.active)]}{.metadata.name} {end}')
[ -n "$ACTIVE" ] && { RUN_BUSY=true; echo "  Jobs RUNNING: $ACTIVE"; }
JOBS=$(k get jobs -l "$SEL" -o jsonpath='{range .items[*]}{.metadata.name}|{.status.succeeded}|{.status.failed}|{.status.completionTime}|{.metadata.labels.imaging-backup/run-id}{"\n"}{end}' | grep -v '^imaging-report-')
if [ -n "$JOBS" ]; then
    printf "  %-34s %-10s %-22s %s\n" JOB STATUS COMPLETED RUN
    while IFS='|' read -r n ok ko done run; do
        [ -n "$n" ] || continue
        st=running; [ "${ok:-0}" -gt 0 ] && st=succeeded; [ "${ko:-0}" -gt 0 ] && st=FAILED
        printf "  %-34s %-10s %-22s %s\n" "$n" "$st" "${done:--}" "$run"
    done <<< "$JOBS"
    echo "  (finished Jobs are deleted with: InClusterBackupCleanup.sh $NAMESPACE --jobs-only)"
elif ! exists configmap "$RUN_CM" && ! exists configmap "$STATE_CM"; then
    echo "  No run in progress, no Job"
fi

# ---------------------------------------------------------------- compatibility
if [ -n "$BACKUP_ID" ]; then
    banner "Compatibility with the instance"
    detect_kruise
    detect_images
    MISMATCH=false
    cmp_image() {
        local what=$1 now=$2 then=$3 st
        [ -n "$then" ] || return 0
        if [ -z "$now" ]; then st="not deployed now"
        elif [ "$now" = "$then" ]; then st="same"
        else st="DIFFERENT, instance: $now"; MISMATCH=true; fi
        printf "  %-14s %-52s %s\n" "$what" "$then" "$st"
    }
    printf "  %-14s %-52s %s\n" IMAGE "AT BACKUP TIME" "NOW"
    cmp_image neo4j "$NEO4J_IMAGE" "$(info_value image_neo4j)"
    cmp_image postgres "$POSTGRES_IMAGE" "$(info_value image_postgres)"
    cmp_image analysis-node "$ANALYSIS_IMAGE" "$(info_value image_analysis)"
    cmp_image init-util "$INIT_UTIL_IMAGE" "$(info_value image_init_util)"
    echo
    if [ "$MISMATCH" = "true" ]; then
        echo "  The instance no longer runs the versions of the backup (upgraded since?): the restore requires"
        [ -n "$(info_value helm_release)" ] && echo "  to roll back first: helm rollback $(info_value helm_release) $(info_value helm_revision) -n $NAMESPACE"
        [ -n "$(info_value argocd_app)" ] && echo "  to set the ArgoCD application back to the revision of the backup and sync it first"
    else
        echo "  The instance runs the versions of the backup: it can be restored as is"
    fi
fi

# ---------------------------------------------------------------- volumes
banner "Backup volumes"
PVCS=$(k get pvc -o name | sed -n 's#^persistentvolumeclaim/\(imaging-backup-.*\)#\1#p')
if [ -n "$PVCS" ]; then
    printf "  %-28s %-8s %-9s %-22s %-42s %-8s %s\n" VOLUME STATUS SIZE "STORAGE CLASS" "DISK (PV)" RECLAIM "IN BACKUP"
    for p in $PVCS; do
        IFS='|' read -r st cap sc pv <<< "$(k get pvc "$p" -o jsonpath='{.status.phase}|{.status.capacity.storage}|{.spec.storageClassName}|{.spec.volumeName}')"
        rec=$($KC get pv "$pv" -o jsonpath='{.spec.persistentVolumeReclaimPolicy}' 2>/dev/null)
        c=${p#imaging-backup-}
        if [[ " $COMPONENTS " == *" $c "* ]]; then inb=yes; else inb="no (old content, never restored)"; fi
        printf "  %-28s %-8s %-9s %-22s %-42s %-8s %s\n" "$p" "$st" "$cap" "$sc" "$pv" "${rec:-?}" "$inb"
        [ "$rec" = "Retain" ] || [ "$inb" != "yes" ] || echo "    WARNING: reclaimPolicy ${rec:-?}: the disk is deleted with the claim"
    done
else
    echo "  No backup volume"
fi
for c in $COMPONENTS; do
    exists pvc "imaging-backup-$c" || problem "the backup volume of $c (imaging-backup-$c) is missing"
done
# Disks of backup volumes whose claim was deleted (cleanup --keep-disks, or claim deleted by hand)
ORPHANS=$($KC get pv -o jsonpath='{range .items[*]}{.metadata.name}|{.status.phase}|{.spec.claimRef.namespace}|{.spec.claimRef.name}|{.spec.capacity.storage}{"\n"}{end}' 2>/dev/null \
    | awk -F'|' -v ns="$NAMESPACE" '$2 != "Bound" && $3 == ns && $4 ~ /^imaging-backup-/')
if [ -n "$ORPHANS" ]; then
    echo
    echo "  Disks of former backup volumes, without a claim (they still use storage):"
    while IFS='|' read -r pv ph _ cl cap; do echo "    $pv  $ph  $cap  (was $cl)"; done <<< "$ORPHANS"
fi

# ---------------------------------------------------------------- content
if [ -n "$PVCS" ]; then
    banner "Content of the backup volumes"
    if [ "$NO_CONTENT" = "true" ]; then
        echo "  Not read (--no-content)"
    elif [ "$RUN_BUSY" = "true" ]; then
        echo "  Not read: a run is in progress or interrupted, its Jobs may use the volumes"
    else
        detect_kruise
        detect_images
        INIT_UTIL_IMAGE=${INIT_UTIL_IMAGE:-$(info_value image_init_util)}
        [ -n "$INIT_UTIL_IMAGE" ] || die "init-util image not found: use --init-util-image"
        PG_JOBS=1
        # The Jobs read each volume with the identity of the mode that wrote it
        DB_MODE=$(info_value db_mode); DB_MODE=${DB_MODE:-logical}   # backups made before db_mode existed were logical
        LOG_DIR=${LOG_DIR:-$(mktemp -d)}
        mkdir -p "$LOG_DIR" || die "cannot create $LOG_DIR"
        create_scripts_cm "$SCRIPT_DIR/lib/jobs"
        rv() { sed -n "s/^R $1=//p" "$f" | head -1; }
        mf() { sed -n "s/^M $1=//p" "$f" | head -1; }
        RJOBS=()
        for p in $PVCS; do
            define_job report "${p#imaging-backup-}"
            create_job
            RJOBS+=("$J_NAME")
        done
        log "Reading the backup volumes$( [ "$VERIFY" = "true" ] && echo ", checksums included") (one read-only Job per volume)..."
        wait_jobs "${RJOBS[@]}" >/dev/null 2>&1
        for p in $PVCS; do
            c=${p#imaging-backup-}; f="$LOG_DIR/imaging-report-$c.log"
            echo
            echo "  $p"
            if ! grep -q '^R marker=' "$f" 2>/dev/null; then
                echo "    NOT READ: the Job failed, see $f"
                tail -5 "$f" 2>/dev/null | sed 's/^/      /'
                [[ " $COMPONENTS " == *" $c "* ]] && problem "the volume of $c could not be read"
                continue
            fi
            inb=true; [[ " $COMPONENTS " == *" $c "* ]] || inb=false
            marker=$(rv marker); id=$(rv backup_id)
            case $marker in
            complete)
                if [ "$id" = "$BACKUP_ID" ] || [ "$inb" = "false" ]; then state="complete, backup $id"
                else state="complete, backup $id (NOT the backup described in $INFO_CM: $BACKUP_ID)"
                     [ "$inb" = "true" ] && problem "$c: the volume holds backup $id, not $BACKUP_ID"; fi ;;
            in_progress) state="INCOMPLETE: backup $id was being written (interrupted or failed)"
                         [ "$inb" = "true" ] && problem "$c: backup incomplete" ;;
            none) state="INCOMPLETE: no COMPLETE marker"; [ "$inb" = "true" ] && problem "$c: backup incomplete" ;;
            empty) state="EMPTY"; [ "$inb" = "true" ] && problem "$c: empty backup volume" ;;
            esac
            [ "$inb" = "true" ] || state="$state: NOT part of the current backup, never restored (old content)"
            printf "    %-14s %s\n" "State" "$state"
            [ -n "$(mf date)" ] && printf "    %-14s %s\n" "Written" "$(mf date)"
            [ -n "$(mf image)" ] && printf "    %-14s %s\n" "Made with" "$(mf image)"
            if [ -n "$(rv verified)" ]; then printf "    %-14s %s\n" "Checked" "after backup, $(rv verified)"
            elif [ "$marker" = "complete" ]; then printf "    %-14s %s\n" "Checked" "no (not read back after the backup)"; fi
            fc=$(rv files_check)
            if [ "$fc" = "ok" ]; then printf "    %-14s %s\n" "Files" "all present with their size"
            elif [ -n "$fc" ]; then printf "    %-14s %s\n" "Files" "$fc"; [ "$inb" = "true" ] && problem "$c: files missing or of a different size"; fi
            [ -n "$(rv data_bytes)" ] && printf "    %-14s %s\n" "Backup size" "$(hb "$(rv data_bytes)") in $(rv data_files) file(s)"
            vol=$(rv volume_bytes); used=$(rv used_bytes)
            [ -n "$vol" ] && printf "    %-14s %s\n" "Volume" "$(hb "$used") used of $(hb "$vol") ($(( used * 100 / (vol > 0 ? vol : 1) ))%), $(hb "$(rv avail_bytes)") free"
            # Component specific information of the manifest
            sed -n 's/^M //p' "$f" | grep -Ev '^(backup_id|component|date|image|size_bytes|files|checksums)=' \
                | while IFS='=' read -r k2 v2; do printf "    %-14s %s\n" "$k2" "$v2"; done
            cks=$(rv checksums)
            case $cks in
            ok) printf "    %-14s %s\n" "Checksums" "OK, $(rv checksum_files) file(s) verified in $(rv verify_seconds)s" ;;
            not_verified) printf "    %-14s %s\n" "Checksums" "$(rv checksum_files) file(s) listed, not verified (use --verify)" ;;
            missing) printf "    %-14s %s\n" "Checksums" "not computed (postgres: computed by the check after the backup, which did not run)" ;;
            *) printf "    %-14s %s\n" "Checksums" "$cks"; sed -n 's/^E /      /p' "$f"; [ "$inb" = "true" ] && problem "$c: checksum verification failed" ;;
            esac
            if grep -q '^L ' "$f"; then
                printf "    %-14s\n" "Content"
                sed -n 's/^L //p' "$f" | head -10 | while read -r s n; do printf "      %10s  %s\n" "$(hb "$s")" "$n"; done
                [ "$(grep -c '^L ' "$f")" -gt 10 ] && echo "      ..."
            fi
        done
        k delete job "${RJOBS[@]}" --ignore-not-found --wait=false >/dev/null 2>&1
        [ "$KEEP_LOGS" = "true" ] && echo && log "Job logs kept in $LOG_DIR" || rm -rf "$LOG_DIR"
    fi
fi

# ---------------------------------------------------------------- verdict
banner "Verdict"
if [ ${#PROBLEMS[@]} -eq 0 ]; then
    if [ "$NO_CONTENT" = "true" ] || [ "$RUN_BUSY" = "true" ]; then
        echo "  Backup $BACKUP_ID: complete according to $INFO_CM (volume content not read)"
    elif [ "$VERIFY" = "true" ]; then
        echo "  Backup $BACKUP_ID: VALID (complete, every file verified now)"
    elif [ "$STATUS" = "verified" ]; then
        echo "  Backup $BACKUP_ID: VALID (complete, every file present; checked after the backup on $(info_value verified); --verify to check every file again)"
    else
        echo "  Backup $BACKUP_ID: VALID (complete, every file present; checksums never verified: --verify to check every file)"
    fi
    exit 0
fi
echo "  Backup ${BACKUP_ID:-<none>}: NOT USABLE"
for p in "${PROBLEMS[@]}"; do echo "    - $p"; done
exit 1
