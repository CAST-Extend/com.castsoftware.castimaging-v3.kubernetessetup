#!/bin/bash
# =========================================================================
# Post-backup check of a backup volume, run by a Job on init-util once the
# instance has been restarted (it only uses the backup volume): every file is
# read back from the disk and compared with its checksum. The checksums of the
# postgres dump, which cannot be computed while pg_dump writes it, are computed
# here. On success, the VERIFIED marker is written: a restore then only needs
# cheap checks before stopping the instance.
# Env: COMPONENT EXPECTED_BACKUP_ID
# =========================================================================
set -euo pipefail
. /scripts/common.sh

require_env EXPECTED_BACKUP_ID
[ -f "$BACKUP_ROOT/COMPLETE" ] || fail "no complete backup on the volume (COMPLETE marker missing)"
[ "$(cat "$BACKUP_ROOT/COMPLETE")" = "$EXPECTED_BACKUP_ID" ] || fail "the volume holds backup $(cat "$BACKUP_ROOT/COMPLETE"), expected $EXPECTED_BACKUP_ID"
rm -f "$BACKUP_ROOT/VERIFIED"
SIZE=$(du -sb "$BACKUP_DATA" | cut -f1)
START=$SECONDS

if [ ! -f "$BACKUP_ROOT/SHA256SUMS" ]; then
    # postgres: many files, hashed in parallel
    log "Computing the checksums of backup $EXPECTED_BACKUP_ID ($(human "$SIZE"))..."
    (cd "$BACKUP_DATA" && find . -type f -print0 | sort -z | xargs -0 -r -n 64 -P "$(nproc)" sha256sum) \
        | sort -k2 > /tmp/SHA256SUMS.new
    [ "$(wc -l < /tmp/SHA256SUMS.new)" -eq "$(wc -l < "$BACKUP_ROOT/FILES")" ] || fail "file count differs from the file list of the backup"
    cp /tmp/SHA256SUMS.new "$BACKUP_ROOT/SHA256SUMS"
    sed -i 's/^checksums=.*/checksums=computed_by_post_backup_check/' "$BACKUP_ROOT/MANIFEST"
    log "Checksums computed ($(wc -l < "$BACKUP_ROOT/SHA256SUMS") file(s))"
    COMPUTED=true   # this read of the files from the disk is the read-back
fi

# Light checks (marker, id, every file present with its size)
CHECKING_AFTER_BACKUP=true verify_backup light
if [ "${COMPUTED:-false}" != "true" ]; then
    # Checksums computed while writing: every file is read back from the disk
    log "Reading back every file of backup $EXPECTED_BACKUP_ID ($(human "$SIZE"))..."
    check_sums_parallel || fail "checksum verification failed: the backup written on the disk is corrupted"
fi
SECS=$(( SECONDS - START ))
echo "$EXPECTED_BACKUP_ID $(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$BACKUP_ROOT/VERIFIED"
sync
log "Checksums OK ($(wc -l < "$BACKUP_ROOT/SHA256SUMS") file(s), ${SECS}s)"
log "CHECK COMPLETED"
