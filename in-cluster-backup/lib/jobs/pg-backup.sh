#!/bin/bash
# =========================================================================
# Backup of the embedded postgres (console-postgres), run by a Job on init-util
# (checksums are computed by the post-backup check, once the instance has restarted:
# pg_dump writes its own files, they cannot be hashed while written)
# One pg_dump directory-format archive per database (parallel, compressed),
# plus roles (pg_dumpall --globals-only).
# Env: PGHOST PGPORT PGUSER PGPASSWORD BACKUP_ID PG_JOBS PG_COMPRESS
# =========================================================================
set -euo pipefail
COMPONENT=postgres
. /scripts/common.sh

PGBIN=$(ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -V | tail -1 || true)   # Debian images (RHEL images: /usr/bin)
[ -n "$PGBIN" ] && export PATH="$PGBIN:$PATH"
command -v pg_dump >/dev/null || fail "pg_dump not found in the image"
require_env PGHOST PGPORT PGUSER BACKUP_ID
PG_JOBS=${PG_JOBS:-2}
PG_COMPRESS=${PG_COMPRESS:-gzip:1}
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

DBS=$(psql -XAtd postgres -c "select datname from pg_database where not datistemplate and datallowconn order by 1")
[ -n "$DBS" ] || fail "no database found"
NEEDED=$(psql -XAtd postgres -c "select coalesce(sum(pg_database_size(datname)),0) from pg_database where not datistemplate and datallowconn")
SERVER_VERSION=$(psql -XAtd postgres -c "show server_version")
log "Server $SERVER_VERSION, client $(pg_dump --version), databases: $(echo $DBS)"

# --compress=METHOD[:LEVEL] needs pg_dump 16 or newer: before, only a gzip level (0-9)
PG_MAJOR=$(pg_dump --version | sed -n 's/.* \([0-9][0-9]*\)\..*/\1/p')
COMPRESS_ARG=$PG_COMPRESS
if [ "${PG_MAJOR:-16}" -lt 16 ]; then
    case $PG_COMPRESS in
    none) COMPRESS_ARG=0 ;;
    gzip) COMPRESS_ARG=6 ;;
    gzip:[0-9]) COMPRESS_ARG=${PG_COMPRESS#gzip:} ;;
    [0-9]) ;;
    *) fail "compression $PG_COMPRESS needs pg_dump 16 or newer (pg_dump $PG_MAJOR here): use gzip:N or none" ;;
    esac
fi

prepare_backup_dir
# The size of the databases (indexes included, uncompressed) is an upper bound of the dump size
check_space "$NEEDED"

log "Dumping roles..."
pg_dumpall --globals-only -f "$BACKUP_DATA/globals.sql"

for db in $DBS; do
    log "Dumping database $db (jobs=$PG_JOBS, compression=$PG_COMPRESS)..."
    START=$(date +%s)
    pg_dump -Fd -j "$PG_JOBS" --compress="$COMPRESS_ARG" -f "$BACKUP_DATA/db-$db" "$db"
    pg_restore --list "$BACKUP_DATA/db-$db" > /dev/null || fail "the archive of $db cannot be read"
    log "  $db done in $(( $(date +%s) - START ))s, $(du -sh "$BACKUP_DATA/db-$db" | cut -f1)"
    echo "$db" >> "$BACKUP_DATA/databases.txt"
done

MANIFEST_EXTRA="server_version=$SERVER_VERSION
client_version=$(pg_dump --version)
databases=$(echo $DBS)"
finish_backup
