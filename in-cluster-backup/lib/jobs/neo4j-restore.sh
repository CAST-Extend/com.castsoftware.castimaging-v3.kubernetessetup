#!/bin/bash
# =========================================================================
# Verification / offline restore of the Neo4j backup (viewer-neo4j-core must be
# stopped), run by a Job on the Neo4j image of the instance.
# MODE=verify : checks only (VERIFY_LEVEL light or full, see verify_backup), nothing is modified
# MODE=restore: every database is loaded with neo4j-admin database load
#               (--overwrite-destination), system database included; databases
#               that did not exist at backup time are removed from the store. The
#               checksum of every dump is verified in the same pass as its load.
# Env: EXPECTED_BACKUP_ID MODE FORCE VERIFY_LEVEL
# =========================================================================
set -euo pipefail
COMPONENT=neo4j
. /scripts/common.sh
. /scripts/neo4j-env.sh

if [ "${MODE:-verify}" = "restore" ]; then verify_backup light; else verify_backup "${VERIFY_LEVEL:-light}"; fi
BACKUP_VERSION=$(manifest_value neo4j_version)
if [ "$BACKUP_VERSION" != "$NEO4J_VERSION" ]; then
    MSG="backup made with Neo4j $BACKUP_VERSION, the instance runs $NEO4J_VERSION (roll the Helm release back to the version of the backup first)"
    if [ "${FORCE:-false}" = "true" ]; then log "WARNING: $MSG"; else fail "$MSG"; fi
fi
log "Neo4j version $NEO4J_VERSION matches the backup"
[ "${MODE:-verify}" = "restore" ] || { log "VERIFY COMPLETED"; exit 0; }
setup_neo4j_conf

DBS=$(cd "$BACKUP_DATA" && ls -1 *.dump | sed 's/\.dump$//' | sort)
[ -n "$DBS" ] || fail "no dump in the backup"
log "Databases to restore: $(echo $DBS)"

for db in $DBS; do
    log "Loading database $db..."
    START=$(date +%s)
    # The dump is read once, for both the load and its checksum
    stream_restore "$db.dump" neo4j-admin database load --from-stdin --overwrite-destination=true "$db" \
        || fail "load of $db failed (is viewer-neo4j-core really stopped?)"
    log "  $db done in $(( $(date +%s) - START ))s"
done

# The restored system database allocates every database to the server id of the
# backed-up instance: an instance created from scratch has another one, and its
# databases would stay unavailable ("Server is unavailable"). Put the backup's back.
if [ -f "$BACKUP_DATA/server_id" ]; then
    EXPECTED=$(expected_sum server_id)
    if [ -n "$EXPECTED" ] && [ "$(sha256sum < "$BACKUP_DATA/server_id" | cut -d' ' -f1)" != "$EXPECTED" ]; then
        fail "checksum of server_id differs from the one recorded at backup time: the backup is corrupted"
    fi
    BACKUP_SID=$(server_id_uuid "$BACKUP_DATA/server_id")
    CURRENT_SID=$( [ -f "$NEO4J_DATA/server_id" ] && server_id_uuid "$NEO4J_DATA/server_id" || echo none)
    if [ "$BACKUP_SID" = "$CURRENT_SID" ]; then
        log "Server id $CURRENT_SID unchanged (same instance as the backup)"
    else
        [ -f "$NEO4J_DATA/server_id" ] && cat "$NEO4J_DATA/server_id" > "$NEO4J_DATA/server_id.before-restore"
        # cat: keeps the owner and mode of the existing file
        cat "$BACKUP_DATA/server_id" > "$NEO4J_DATA/server_id"
        log "Server id set to $BACKUP_SID, the one of the backed-up instance (was $CURRENT_SID, kept in server_id.before-restore)"
    fi
else
    log "WARNING: no server_id in the backup (made by an older version of the scripts): if this instance is not"
    log "  the backed-up one (created from scratch), its databases will stay unavailable after the restore."
    log "  Fix: see 'Restore on an instance created from scratch' in in-cluster-backup/README.md"
fi

# Databases created after the backup are no longer known to the restored system
# database: remove their files so that they do not take space for nothing
for db in $(list_store_databases); do
    if ! echo "$DBS" | grep -qx "$db"; then
        log "Removing database $db, not part of the backup..."
        rm -rf "${NEO4J_DATA:?}/databases/$db" "${NEO4J_DATA:?}/transactions/$db"
    fi
done
log "RESTORE COMPLETED"
