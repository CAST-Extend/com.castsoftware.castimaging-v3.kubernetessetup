#!/bin/bash
# =========================================================================
# Backup of a file volume (analysis node shared directory or CAST directory),
# run by a Job on init-util: uncompressed tar archives, written in parallel, of the
# volume mounted read-only at /source, written to the backup volume:
#   data/dirs.tar          the directories (modes, times, empty ones)
#   data/files-NN.tar      the other entries, dealt round-robin between TAR_PARTS archives
#   data/excludes.txt      the excluded paths
# Env: BACKUP_ID COMPONENT EXCLUDES (one path relative to the volume root per line) TAR_PARTS
# =========================================================================
set -euo pipefail
. /scripts/common.sh
SOURCE=/source
[ -d "$SOURCE" ] || fail "$SOURCE is not mounted"

# lost+found is never backed up; other exclusions come from EXCLUDES (find expression)
PRUNE=(-path ./lost+found)
while IFS= read -r p; do
    p=${p#./}; p=${p#/}; p=${p%/}
    [ -n "$p" ] && PRUNE+=(-o -path "./$p")
done <<< "${EXCLUDES:-}"
log "Excluded: ${PRUNE[*]}"

prepare_backup_dir
printf '%s\n' "${EXCLUDES:-}" | sed '/^$/d' > "$BACKUP_DATA/excludes.txt"
# Size estimate, exclusions not deducted. The space used on the source file system (df) is
# instant; du walks every file, which can take hours with millions of files on a network
# file system, while the instance is stopped. du is only run when the df figure does not fit:
# it can be far above the volume content when the file system is shared (EFS, NFS export...)
if [ "${SKIP_SPACE_CHECK:-false}" = "true" ]; then
    log "Space check skipped (--skip-space-check)"
else
    EST=$(df -B1 --output=used "$SOURCE" | tail -1 | tr -d ' ')
    if [ "$EST" -gt "$(backup_avail)" ]; then
        log "Space used on the source file system ($(human "$EST")) exceeds the free space of the backup volume: measuring the volume content (du), this can take long with many files..."
        EST=$(du -sbx "$SOURCE" | cut -f1)
    fi
    check_space "$EST"
fi

# The files are split between TAR_PARTS archives (default 16) written in parallel: on a network
# file system (NFS, EFS, Azure Files), reading each file costs round trips to the server, so
# the time is spent waiting on latency, which parallel tar processes overlap. The restore
# extracts the archives in parallel too. The files are dealt round-robin between the archives
# (balanced whatever the tree); the directories (modes, times, empty ones) go to dirs.tar.
# The entries of the volume root are archived, not the root itself ("."): it belongs to
# root, and restoring its mode or times would fail when running as non-root.
# Each archive is hashed while it is written (tee): no second read of the data.
PARTS=${TAR_PARTS:-16}
{ [[ "$PARTS" =~ ^[0-9]+$ ]] && [ "$PARTS" -ge 1 ] && [ "$PARTS" -le 64 ]; } || fail "invalid TAR_PARTS '$PARTS' (1 to 64)"

log "Listing the content of $SOURCE..."
START=$(date +%s)
L=/tmp/list; rm -rf "$L"; mkdir -p "$L"
cd "$SOURCE"
# One walk: directories to dirs, everything else to all; lost+found and exclusions pruned
find . -mindepth 1 \( "${PRUNE[@]}" \) -prune -o -type d -fprint0 "$L/dirs" -o -print0 > "$L/all"
split -n "r/$PARTS" -t '\0' -d -a 2 "$L/all" "$L/part."
NAMES=(dirs.tar)
for i in $(seq 0 $(( PARTS - 1 ))); do
    n=$(printf '%02d' "$i"); [ -f "$L/part.$n" ] || : > "$L/part.$n"
    NAMES+=("files-$n.tar")
done
ENTRIES=$(( $(tr -cd '\0' < "$L/all" | wc -c) + $(tr -cd '\0' < "$L/dirs" | wc -c) ))
log "  $ENTRIES entries listed in $(( $(date +%s) - START ))s"

# archive_part <NUL-separated list> <archive name>: --hard-dereference stores hard links as
# plain files, a link and its target possibly landing in different archives
archive_part() {
    set +e
    tar -cpf - --numeric-owner --hard-dereference --no-recursion --null -T "$1" 2> "$L/$2.err" \
        | tee "$BACKUP_DATA/$2" | sha256sum > "$L/$2.sum"
    local ps=("${PIPESTATUS[@]}")
    echo "${ps[0]} ${ps[1]}" > "$L/$2.rc"
}

log "Archiving $SOURCE into $PARTS archives in parallel..."
START=$(date +%s)
archive_part "$L/dirs" dirs.tar &
for i in $(seq 0 $(( PARTS - 1 ))); do
    n=$(printf '%02d' "$i")
    archive_part "$L/part.$n" "files-$n.tar" &
done
wait
cd /
for a in "${NAMES[@]}"; do
    [ -f "$L/$a.rc" ] || fail "archiving of $a did not complete"
    read -r rc trc < "$L/$a.rc"
    [ "$trc" -eq 0 ] || fail "cannot write $a (tee failed with code $trc: volume full?)"
    # 1 = some files changed while being read: not expected, the instance is stopped
    if [ "$rc" -eq 1 ]; then
        log "WARNING: tar reported files changed during the backup ($a)"
    elif [ "$rc" -ne 0 ]; then
        cat "$L/$a.err"
        fail "tar failed with code $rc ($a)"
    fi
    add_sum "$a" "$(cut -d' ' -f1 "$L/$a.sum")"
done
log "Archive done in $(( $(date +%s) - START ))s, $(du -sh "$BACKUP_DATA" | cut -f1)"
sum_small_file excludes.txt

MANIFEST_EXTRA="archives=$PARTS
entries=$ENTRIES"
finish_backup
