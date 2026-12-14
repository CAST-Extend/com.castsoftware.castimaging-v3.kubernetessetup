#!/bin/bash
# =========================================================================
# Verification / restore of a file volume backup, run by a Job on init-util.
# MODE=verify : checks only (VERIFY_LEVEL light or full, see verify_backup), nothing is modified
# MODE=restore: the content of the volume mounted at /target is removed (except
#               lost+found and the paths excluded from the backup, which are
#               kept as they are), then the archives are extracted in parallel, their
#               checksums being verified in the same pass. Backups made before the
#               archives were split (single files.tar) are restored too.
# Env: EXPECTED_BACKUP_ID COMPONENT MODE VERIFY_LEVEL
# =========================================================================
set -euo pipefail
. /scripts/common.sh
TARGET=/target

if [ "${MODE:-verify}" != "restore" ]; then
    verify_backup "${VERIFY_LEVEL:-light}"
    log "VERIFY COMPLETED"
    exit 0
fi
verify_backup light
[ -d "$TARGET" ] || fail "$TARGET is not mounted"

# find expression matching lost+found and the excluded paths, which are left untouched
PRUNE=(-path "$TARGET/lost+found")
while IFS= read -r p; do
    p=${p#./}; p=${p#/}; p=${p%/}
    [ -n "$p" ] && PRUNE+=(-o -path "$TARGET/$p")
done < "$BACKUP_DATA/excludes.txt"

log "Removing the current content of the volume..."
START=$(date +%s)
# Files are deleted by parallel rm processes (RM_PARALLEL, default 16): on a network file
# system (NFS, EFS, Azure Files), each deletion is a round trip to the server, so the time
# is spent waiting on latency, which parallel requests overlap
find "$TARGET" -mindepth 1 \( "${PRUNE[@]}" \) -prune -o ! -type d -print0 \
    | xargs -0 -r -P "${RM_PARALLEL:-16}" -n 500 rm -f
# Directories deepest first; the parents of a kept path are not empty and stay
find "$TARGET" -mindepth 1 \( "${PRUNE[@]}" \) -prune -o -type d -print0 | sort -rz \
    | xargs -0 -r rmdir --ignore-fail-on-non-empty
log "  done in $(( $(date +%s) - START ))s"

# tar_errors <stderr file> <tolerated pattern>: the error lines not matching the pattern
tar_errors() { grep -vE "$2|^tar: Exiting with failure status due to previous errors" "$1" || true; }

if [ -f "$BACKUP_DATA/files.tar" ]; then
    # Backup made before the archives were split: a single archive
    log "Extracting the archive (its checksum is verified in the same pass)..."
    START=$(date +%s)
    # --no-overwrite-dir: keeps the ownership and mode of the kept directories
    set +e
    stream_restore files.tar tar -C "$TARGET" -xpf - --no-same-owner --no-overwrite-dir 2> /tmp/tar.err
    RC=$?
    set -e
    if [ $RC -ne 0 ]; then
        # Archives that contain the volume root (".") cannot restore its mode/times as
        # non-root: harmless, the root keeps its current attributes
        if tar_errors /tmp/tar.err '^tar: \.: Cannot (change mode|utime|change ownership)' | grep -q .; then
            cat /tmp/tar.err
            fail "tar failed with code $RC"
        fi
        log "  (attributes of the volume root left unchanged)"
    fi
    log "  done in $(( $(date +%s) - START ))s"
    log "RESTORE COMPLETED"
    exit 0
fi

mapfile -t PARTS < <(cd "$BACKUP_DATA" && ls files-*.tar 2>/dev/null)
[ "${#PARTS[@]}" -gt 0 ] && [ -f "$BACKUP_DATA/dirs.tar" ] || fail "no archive in the backup (files-NN.tar, dirs.tar)"
X=/tmp/extract; rm -rf "$X"; mkdir -p "$X"

# The archives of the files are extracted in parallel: on a network file system, each file
# created costs round trips to the server, which parallel tar processes overlap. tar creates
# the missing parent directories; their modes and times are set afterwards from dirs.tar.
log "Extracting the ${#PARTS[@]} archives in parallel (their checksums are verified in the same pass)..."
START=$(date +%s)
for a in "${PARTS[@]}"; do
    # No .rc file afterwards = the checksum differs (stream_restore exits, after logging it)
    ( rc=0
      stream_restore "$a" tar -C "$TARGET" -xpf - --no-same-owner --no-overwrite-dir 2> "$X/$a.err" || rc=$?
      echo "$rc" > "$X/$a.rc" ) &
done
FAILED=0
wait || true
for a in "${PARTS[@]}"; do
    if [ ! -f "$X/$a.rc" ]; then
        FAILED=1
    elif [ "$(cat "$X/$a.rc")" -ne 0 ]; then
        log "tar failed with code $(cat "$X/$a.rc") on $a:"; cat "$X/$a.err"; FAILED=1
    fi
done
[ $FAILED -eq 0 ] || fail "extraction failed (the volume is partially restored)"
log "  done in $(( $(date +%s) - START ))s"

log "Restoring the directories (modes, times, empty directories)..."
START=$(date +%s)
# Without --no-overwrite-dir: sets the attributes of the directories created by the
# extractions above. A directory kept from the volume (parent of an excluded path) and not
# owned by the Job's user keeps its own attributes: harmless
set +e
stream_restore dirs.tar tar -C "$TARGET" -xpf - --no-same-owner 2> "$X/dirs.err"
RC=$?
set -e
if [ $RC -ne 0 ]; then
    OTHER=$(tar_errors "$X/dirs.err" ': Cannot (change mode|utime|change ownership)')
    if [ -n "$OTHER" ]; then
        cat "$X/dirs.err"
        fail "tar failed with code $RC (dirs.tar)"
    fi
    log "  $(grep -cE ': Cannot (change mode|utime|change ownership)' "$X/dirs.err") directory attribute(s) left unchanged (directories not owned by the Job's user)"
fi
log "  done in $(( $(date +%s) - START ))s"
log "RESTORE COMPLETED"
