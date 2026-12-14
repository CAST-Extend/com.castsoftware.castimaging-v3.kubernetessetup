# shellcheck shell=bash
# =========================================================================
# Functions shared by the backup / restore Jobs (sourced, not executed)
# =========================================================================
# Layout of every backup volume (one per component):
#   /backup/data/        backup files of the component
#   /backup/FILES        size and path of every file of data/ (cheap completeness check)
#   /backup/SHA256SUMS   checksums of every file of data/. Computed while the files are
#                        written (neo4j, files), or by the post-backup check (postgres)
#   /backup/MANIFEST     description of the backup (id, date, image, size...)
#   /backup/COMPLETE     backup id, written last: a backup without it is unusable
#   /backup/VERIFIED     backup id and date, written by the post-backup check once every
#                        file has been read back and matches its checksum
#   /backup/IN_PROGRESS  present while a backup is being written
# Each volume holds a single backup: a new backup replaces the previous one.
#
# Checksums are never computed nor verified by re-reading the data while the
# instance is stopped: they are computed in the same pass as the writing, and
# verified in the same pass as the restore (except postgres, whose dump is
# verified before the instance is stopped).
# =========================================================================

# Same sort order and messages in every image (init-util, postgres, neo4j)
export LC_ALL=C

BACKUP_ROOT=/backup
BACKUP_DATA=$BACKUP_ROOT/data
SUMS_TMP=/tmp/SHA256SUMS

log()  { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] [$COMPONENT] $*"; }
fail() { log "ERROR: $*"; exit 1; }

human() {
    numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"
}

require_env() {
    local v
    for v in "$@"; do
        [ -n "${!v:-}" ] || fail "environment variable $v is not set"
    done
}

# Removes the previous backup of the volume and prepares an empty data directory
prepare_backup_dir() {
    require_env BACKUP_ID COMPONENT
    log "Backup id: $BACKUP_ID"
    rm -f "$BACKUP_ROOT/COMPLETE" "$BACKUP_ROOT/VERIFIED"
    echo "$BACKUP_ID" > "$BACKUP_ROOT/IN_PROGRESS"
    if [ -e "$BACKUP_DATA" ]; then
        log "Removing the previous backup of the volume..."
        rm -rf "$BACKUP_DATA"
    fi
    rm -f "$BACKUP_ROOT/SHA256SUMS" "$BACKUP_ROOT/MANIFEST" "$BACKUP_ROOT/FILES" "$SUMS_TMP"
    mkdir -p "$BACKUP_DATA"
}

# check_space <bytes needed>: fails before writing anything if the backup volume is too small
backup_avail() { df -B1 --output=avail "$BACKUP_ROOT" | tail -1 | tr -d ' '; }
check_space() {
    local needed=$1 avail
    avail=$(backup_avail)
    log "Estimated size: $(human "$needed"), available on the backup volume: $(human "$avail")"
    if [ "${SKIP_SPACE_CHECK:-false}" != "true" ] && [ "$avail" -lt "$needed" ]; then
        fail "not enough space on the backup volume (increase its size, or use --skip-space-check if the estimate is known to be too high)"
    fi
}

# add_sum <path relative to data/> <sha256>: records the checksum of a file hashed while written
add_sum() { echo "$2  ./$1" >> "$SUMS_TMP"; }

# sum_small_file <path relative to data/>: checksum of a small file (re-reading it is negligible)
sum_small_file() { add_sum "$1" "$(sha256sum < "$BACKUP_DATA/$1" | cut -d' ' -f1)"; }

# Writes the file list, the checksums computed while writing (if any), the manifest
# and the COMPLETE marker. Without checksums (postgres), they are computed by the
# post-backup check, once the instance has been restarted.
finish_backup() {
    local size files sums
    list_files > "$BACKUP_ROOT/FILES"
    size=$(du -sb "$BACKUP_DATA" | cut -f1)
    files=$(wc -l < "$BACKUP_ROOT/FILES")
    if [ -f "$SUMS_TMP" ]; then
        sort -k2 "$SUMS_TMP" > "$BACKUP_ROOT/SHA256SUMS"
        [ "$(wc -l < "$BACKUP_ROOT/SHA256SUMS")" -eq "$files" ] || fail "checksums recorded for $(wc -l < "$BACKUP_ROOT/SHA256SUMS") file(s), $files file(s) written"
        sums=computed_while_writing
    else
        sums=computed_by_post_backup_check
    fi
    {
        echo "backup_id=$BACKUP_ID"
        echo "component=$COMPONENT"
        echo "date=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "image=${IMAGE:-}"
        echo "size_bytes=$size"
        echo "files=$files"
        echo "checksums=$sums"
        [ -n "${MANIFEST_EXTRA:-}" ] && echo "$MANIFEST_EXTRA"
    } > "$BACKUP_ROOT/MANIFEST"
    rm -f "$BACKUP_ROOT/IN_PROGRESS"
    sync
    echo "$BACKUP_ID" > "$BACKUP_ROOT/COMPLETE"
    sync
    log "Backup size: $(human "$size") in $files file(s)"
    log "BACKUP COMPLETED"
}

# check_sums_parallel: verifies SHA256SUMS against data/, the files being split
# between the CPUs; prints the failed files, returns 1 on any failure
check_sums_parallel() {
    local n part rc=0 pids=()
    n=$(nproc); [ "$n" -ge 1 ] || n=1
    rm -f /tmp/sums.part.*
    split -n "l/$n" "$BACKUP_ROOT/SHA256SUMS" /tmp/sums.part.
    for part in /tmp/sums.part.*; do
        [ -s "$part" ] || continue
        (cd "$BACKUP_DATA" && sha256sum --quiet --strict -c "$part") > "$part.out" 2>&1 &
        pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p" || rc=1; done
    cat /tmp/sums.part.*.out 2>/dev/null | grep -v '^sha256sum: WARNING' || true
    rm -f /tmp/sums.part.*
    return $rc
}

# list_files: size and path of every file of data/, as recorded in FILES
list_files() { (cd "$BACKUP_DATA" && find . -type f -printf '%s %P\n' | sort -k2); }

# files_match: true when data/ holds exactly the files of FILES, with their size
# (no cmp / diff in the images: compared as strings)
files_match() { [ "$(list_files)" = "$(cat "$BACKUP_ROOT/FILES")" ]; }

# verify_backup [light|full]: checks that the volume holds the complete backup EXPECTED_BACKUP_ID
#   light: COMPLETE marker, backup id, every file present with its size (seconds)
#   full : light + checksum of every file (reads the whole backup)
verify_backup() {
    local level=${1:-light} found
    require_env EXPECTED_BACKUP_ID COMPONENT
    [ -f "$BACKUP_ROOT/COMPLETE" ] || fail "no complete backup on the volume (COMPLETE marker missing)"
    found=$(cat "$BACKUP_ROOT/COMPLETE")
    [ "$found" = "$EXPECTED_BACKUP_ID" ] || fail "the volume holds backup $found, expected $EXPECTED_BACKUP_ID"
    if [ -f "$BACKUP_ROOT/FILES" ]; then
        if ! files_match; then
            log "Files on the volume: $(list_files | wc -l), in the backup list: $(wc -l < "$BACKUP_ROOT/FILES")"
            fail "files missing, added or of a different size: the backup is corrupted"
        fi
        log "All the $(wc -l < "$BACKUP_ROOT/FILES") file(s) of backup $found are present with their size"
    fi
    if [ "${CHECKING_AFTER_BACKUP:-false}" = "true" ]; then :
    elif [ -f "$BACKUP_ROOT/VERIFIED" ]; then
        log "Backup verified after its creation: $(cat "$BACKUP_ROOT/VERIFIED")"
    else
        log "WARNING: the backup was not verified after its creation"
    fi
    [ "$level" = "full" ] || return 0
    if [ ! -f "$BACKUP_ROOT/SHA256SUMS" ]; then
        log "WARNING: no checksums (the post-backup check did not run): checksums not verified"
        return 0
    fi
    log "Verifying the checksums of backup $found ($(human "$(du -sb "$BACKUP_DATA" | cut -f1)"))..."
    local start=$SECONDS
    check_sums_parallel || fail "checksum verification failed: the backup is corrupted"
    log "Checksums OK ($(wc -l < "$BACKUP_ROOT/SHA256SUMS") file(s), $(( SECONDS - start ))s)"
}

# expected_sum <path relative to data/>: checksum recorded for a file, empty if none
expected_sum() {
    [ -f "$BACKUP_ROOT/SHA256SUMS" ] || return 0
    local h p   # no awk in the Neo4j image
    while read -r h p; do
        [ "$p" = "./$1" ] && { echo "$h"; return 0; }
    done < "$BACKUP_ROOT/SHA256SUMS"
    return 0
}

# stream_restore <path relative to data/> <command reading the file on its standard input>...
# Runs the command on the file while computing its checksum in the same pass, and fails
# if the checksum differs from the recorded one: the data is read once, for both.
stream_restore() {
    local file=$1 expected got rc=0; shift
    # one FIFO per file: several archives can be restored in parallel
    local fifo="/tmp/stream.${file//\//_}.fifo"
    expected=$(expected_sum "$file")
    rm -f "$fifo"; mkfifo "$fifo"
    "$@" < "$fifo" &
    local pid=$!
    # tee -p: keeps hashing to the end even if the command stops reading early
    got=$(tee -p "$fifo" < "$BACKUP_DATA/$file" | sha256sum | cut -d' ' -f1)
    wait "$pid" || rc=$?
    rm -f "$fifo"
    if [ -z "$expected" ]; then
        log "WARNING: no checksum recorded for $file: not verified"
    elif [ "$got" != "$expected" ]; then
        fail "checksum of $file differs from the one recorded at backup time: the backup is corrupted (the volume is partially restored)"
    fi
    return $rc
}

manifest_value() {
    grep -m1 "^$1=" "$BACKUP_ROOT/MANIFEST" 2>/dev/null | cut -d= -f2-
}
