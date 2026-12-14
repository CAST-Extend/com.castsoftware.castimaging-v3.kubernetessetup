#!/bin/bash
# =========================================================================
# Verification / restore of the embedded postgres backup, run by a Job on init-util
# MODE=verify : checks only (VERIFY_LEVEL light or full, see verify_backup), nothing is
#               modified. The restore runs it in full while the instance is still up:
#               pg_restore reads its own files, so they cannot be hashed while restored.
# MODE=restore: roles, then each database is dropped and re-created from its archive
#               (light check only: the checksums were verified before the instance was
#               stopped, and every compressed file also carries a gzip CRC)
# Env: PGHOST PGPORT PGUSER PGPASSWORD EXPECTED_BACKUP_ID PG_JOBS MODE VERIFY_LEVEL
# =========================================================================
set -euo pipefail
COMPONENT=postgres
. /scripts/common.sh

if [ "${MODE:-verify}" != "restore" ]; then
    verify_backup "${VERIFY_LEVEL:-light}"
    log "VERIFY COMPLETED"
    exit 0
fi
verify_backup light

PGBIN=$(ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -V | tail -1 || true)   # Debian images (RHEL images: /usr/bin)
[ -n "$PGBIN" ] && export PATH="$PGBIN:$PATH"
require_env PGHOST PGPORT PGUSER
PG_JOBS=${PG_JOBS:-2}
export PGCONNECT_TIMEOUT=10
# The Job runs with the UID of console-postgres, which may not own the home directory
# of the image (OpenShift: arbitrary UID, HOME=/var/lib/pgsql). libpq then fails to
# read ~/.postgresql/postgresql.crt (Permission denied) and gives up SSL, which the
# server may require (hostssl). No client certificate is used: point libpq to files
# that do not exist, which it accepts; SSL itself stays negotiated (sslmode=prefer).
export HOME=/tmp
export PGSSLCERT=/tmp/no-client-cert.crt PGSSLKEY=/tmp/no-client-cert.key

log "Waiting for postgres at $PGHOST:$PGPORT..."
for _ in $(seq 1 60); do pg_isready -q && break; sleep 5; done
pg_isready -q || fail "postgres is not reachable"
log "Server $(psql -XAtd postgres -c 'show server_version'), client $(pg_restore --version)"
log "Backup made from server $(manifest_value server_version) with $(manifest_value client_version)"

# Errors that a pg_dump newer than the server can produce and that are harmless
BENIGN='transaction_timeout|already exists'

# check_errors <log file> <what>: fails on any error that is not in BENIGN
check_errors() {
    local errors
    errors=$(grep -E '(ERROR|error):' "$1" | grep -vE "$BENIGN" || true)
    if [ -n "$errors" ]; then
        echo "$errors" | head -50
        fail "$2 failed (full log above)"
    fi
}

terminate_sessions() {
    psql -XAtq -d template1 -c "select count(pg_terminate_backend(pid)) from pg_stat_activity where datname = '$1' and pid <> pg_backend_pid()" >/dev/null
}

log "Restoring roles..."
psql -X -d template1 -f "$BACKUP_DATA/globals.sql" > /tmp/globals.log 2>&1 || true
# "role ... already exists" is expected: the roles of the instance are still there
check_errors /tmp/globals.log "restore of the roles"

while read -r db; do
    [ -n "$db" ] || continue
    log "Restoring database $db (jobs=$PG_JOBS)..."
    START=$(date +%s)
    terminate_sessions "$db"
    # --clean --create: the database is dropped and re-created with its original owner and settings
    set +e
    pg_restore --clean --if-exists --create -j "$PG_JOBS" -d template1 "$BACKUP_DATA/db-$db" > "/tmp/restore-$db.log" 2>&1
    RC=$?
    set -e
    cat "/tmp/restore-$db.log"
    check_errors "/tmp/restore-$db.log" "restore of $db"
    [ $RC -eq 0 ] || log "pg_restore ended with code $RC, only harmless errors were reported"
    log "  $db restored in $(( $(date +%s) - START ))s"
done < "$BACKUP_DATA/databases.txt"

log "Updating planner statistics (ANALYZE)..."
vacuumdb --all --analyze-only -j "$PG_JOBS" --maintenance-db=template1
log "RESTORE COMPLETED"
