#!/bin/bash
# =========================================================================
# Offline backup of Neo4j (viewer-neo4j-core must be stopped), run by a Job on
# the Neo4j image of the instance: one neo4j-admin dump per database, system
# database included (users, roles, privileges and the list of databases).
# Env: BACKUP_ID
# =========================================================================
set -euo pipefail
COMPONENT=neo4j
. /scripts/common.sh
. /scripts/neo4j-env.sh

setup_neo4j_conf
DBS=$(list_store_databases)
[ -n "$DBS" ] || fail "no database in the store"
log "Databases: $(echo $DBS)"

prepare_backup_dir
# The store size (transaction logs excluded) is an upper bound of the dump size
check_space "$(du -sb "$NEO4J_DATA/databases" | cut -f1)"

for db in $DBS; do
    log "Dumping database $db..."
    START=$(date +%s)
    # The dump is hashed while it is written (tee): no second read of the data.
    # neo4j-admin messages go to stderr, the archive to stdout.
    set +e
    neo4j-admin database dump --to-stdout "$db" 2> /tmp/dump.err \
        | tee "$BACKUP_DATA/$db.dump" | sha256sum > /tmp/dump.sum
    PS=("${PIPESTATUS[@]}")
    set -e
    if [ "${PS[0]}" -ne 0 ]; then
        cat /tmp/dump.err
        fail "dump of $db failed (is viewer-neo4j-core really stopped?)"
    fi
    [ "${PS[1]}" -eq 0 ] || fail "cannot write $db.dump (tee failed with code ${PS[1]}: volume full?)"
    [ -s "$BACKUP_DATA/$db.dump" ] || fail "$db.dump was not created"
    add_sum "$db.dump" "$(cut -d' ' -f1 /tmp/dump.sum)"
    log "  $db done in $(( $(date +%s) - START ))s, $(du -sh "$BACKUP_DATA/$db.dump" | cut -f1)"
done

# Server id of the instance: the system database allocates every database to it, so
# the restore must put it back on an instance created from scratch (new server id),
# otherwise the restored databases stay allocated to an unknown server and unavailable
SERVER_ID=
if [ -f "$NEO4J_DATA/server_id" ]; then
    cat "$NEO4J_DATA/server_id" > "$BACKUP_DATA/server_id"
    sum_small_file server_id
    SERVER_ID=$(server_id_uuid "$BACKUP_DATA/server_id")
    log "Server id: $SERVER_ID"
else
    log "WARNING: $NEO4J_DATA/server_id not found: server id not saved"
fi

MANIFEST_EXTRA="neo4j_version=$NEO4J_VERSION
neo4j_server_id=$SERVER_ID
databases=$(echo $DBS)"
finish_backup
