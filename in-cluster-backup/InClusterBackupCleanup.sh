#!/bin/bash
# =========================================================================
# Imaging Kubernetes in-cluster backup: cleanup
# =========================================================================
# Removes what InClusterBackup.sh / InClusterRestore.sh created in
# the namespace (label app.kubernetes.io/part-of=imaging-cluster-backup), to
# get back to the initial situation once the upgrade is validated:
#   - the Jobs (and their pods)
#   - the backup volumes AND THEIR DISKS (the PersistentVolumes set to Retain
#     by the backup are switched back to Delete before their claim is deleted)
#   - the configmaps and the secret describing the backup
# With --jobs-only, only the finished Jobs are deleted and the backup is kept.
# See README.md
# =========================================================================

usage() {
    cat <<USAGE
Usage: $0 <namespace> [options]

Options:
  --jobs-only     Only delete the finished Jobs (and their pods); the backup is kept
  --keep-disks    Delete the backup volumes from the namespace but keep their disks
                  (PersistentVolumes left Released, with reclaimPolicy Retain)
  --context NAME  kubectl context of the cluster (default: the current context at launch)
  --yes           Do not ask for confirmation
USAGE
    exit 1
}

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
. "$SCRIPT_DIR/lib/lib.sh"
set -o pipefail

[ $# -ge 1 ] && [[ "$1" != -* ]] || usage
NAMESPACE=$1; shift
JOBS_ONLY=false; KEEP_DISKS=false; ASSUME_YES=false
while [ $# -gt 0 ]; do
    case $1 in
    --jobs-only) JOBS_ONLY=true ;;
    --keep-disks) KEEP_DISKS=true ;;
    --context) KUBE_CONTEXT=$2; shift ;;
    --yes) ASSUME_YES=true ;;
    *) usage ;;
    esac
    shift
done

pin_context
$KC get namespace "$NAMESPACE" >/dev/null || die "namespace $NAMESPACE not found (or no access to the cluster)"
# From here on, a lost connection to the cluster is waited for (see cluster_call)
RECONNECT=1
SEL=app.kubernetes.io/part-of=$PART_OF

# Nothing is deleted while a run is in progress, interrupted, or keeps the instance stopped
ACTIVE=$(k get jobs -l $SEL -o jsonpath='{range .items[?(@.status.active)]}{.metadata.name} {end}')
[ -z "$ACTIVE" ] || die "backup/restore Jobs still running: $ACTIVE"
exists configmap "$RUN_CM" && die "an interrupted $(run_get operation) ($(run_get run_id)) is recorded: finish it with --resume, or abandon it with --scale-up, first"
exists configmap "$STATE_CM" && die "the instance is stopped by a backup/restore run (configmap $STATE_CM): restart it with InClusterBackup.sh $NAMESPACE$(ctx_opt) --scale-up first"

JOBS=$(k get jobs -l $SEL -o name)
if [ "$JOBS_ONLY" = "true" ]; then
    [ -n "$JOBS" ] || { log "No backup/restore Job in namespace $NAMESPACE"; exit 0; }
    banner "Deleting the finished backup/restore Jobs of namespace $NAMESPACE"
    echo "$JOBS" | sed 's/^/  /'
    if [ "$ASSUME_YES" != "true" ]; then
        read -r -p "Continue? (y/N) " ANSWER
        [[ "$ANSWER" =~ ^[yY] ]] || { echo "Cancelled."; exit 0; }
    fi
    k delete jobs -l $SEL --wait=true >/dev/null || die "cannot delete the Jobs"
    log "Jobs deleted"
    exit 0
fi

PVCS=$(k get pvc -l $SEL -o name)
OTHERS=$(k get configmaps,secrets -l $SEL -o name)
[ -n "$JOBS$PVCS$OTHERS" ] || { log "Nothing to clean up in namespace $NAMESPACE"; exit 0; }

banner "Cleaning up the in-cluster backup of namespace $NAMESPACE"
[ -n "$(info_value backup_id)" ] && echo "Backup: $(info_value backup_id) ($(info_value status), started $(info_value started))"
echo
[ -n "$JOBS" ] && { echo "Jobs:"; echo "$JOBS" | sed 's/^/  /'; }
if [ -n "$PVCS" ]; then
    echo "Backup volumes:"
    for p in $PVCS; do
        pv=$(k get "$p" -o jsonpath='{.spec.volumeName}')
        echo "  ${p#*/} ($(k get "$p" -o jsonpath='{.status.capacity.storage}'), volume ${pv:-none})"
    done
fi
[ -n "$OTHERS" ] && { echo "Configmaps / secrets:"; echo "$OTHERS" | sed 's/^/  /'; }
echo
if [ -n "$PVCS" ]; then
    if [ "$KEEP_DISKS" = "true" ]; then
        echo "The disks of the backup volumes are KEPT (PersistentVolumes left Released): delete them yourself when no longer needed."
    else
        echo "THE BACKUP IS DELETED, DISKS INCLUDED: it can no longer be restored."
    fi
fi
if [ "$ASSUME_YES" != "true" ]; then
    read -r -p "Type DELETE to continue: " ANSWER
    [ "$ANSWER" = "DELETE" ] || { echo "Cancelled."; exit 0; }
fi

banner "Deleting"
if [ -n "$JOBS" ]; then
    k delete jobs -l $SEL --wait=true >/dev/null || die "cannot delete the Jobs"
    log "Jobs deleted"
fi
PVS=""
for p in $PVCS; do
    pv=$(k get "$p" -o jsonpath='{.spec.volumeName}')
    if [ -n "$pv" ] && [ "$KEEP_DISKS" != "true" ]; then
        # The provisioner deletes the disk with the volume only with reclaimPolicy Delete
        $KC patch pv "$pv" -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}' >/dev/null \
            || warn "cannot set reclaimPolicy=Delete on $pv: its disk will be kept"
        PVS+="$pv "
    fi
    k delete "$p" --wait=true >/dev/null || die "cannot delete $p"
    log "${p#*/} deleted"
done
# Wait for the provisioner to delete the volumes (and their disks)
deadline=$(( $(date +%s) + 300 ))
for pv in $PVS; do
    while $KC get pv "$pv" >/dev/null 2>&1; do
        if [ "$(date +%s)" -ge "$deadline" ]; then
            warn "volume $pv still present ($($KC get pv "$pv" -o jsonpath='{.status.phase}')): check it and its disk with 'kubectl describe pv $pv'"
            break
        fi
        sleep 5
    done
done
[ -n "$PVS" ] && log "Volumes and disks deleted"
if [ -n "$OTHERS" ]; then
    k delete configmaps,secrets -l $SEL >/dev/null || die "cannot delete the configmaps / secrets"
    log "Configmaps / secrets deleted"
fi
banner "CLEANUP COMPLETED"
