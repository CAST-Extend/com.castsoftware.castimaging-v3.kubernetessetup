#!/bin/bash
# =========================================================================
# Report on the content of a backup volume, run by InClusterBackupReport.
# The volume is mounted read-only: nothing is modified.
# Prints "R key=value" lines (state of the volume), "M key=value" lines
# (MANIFEST) and "L size name" lines (largest entries of data/), parsed by
# the client. With VERIFY=true, the checksums of every file are verified
# (reads the whole backup).
# Env: COMPONENT EXPECTED_BACKUP_ID VERIFY
# =========================================================================
set -uo pipefail
. /scripts/common.sh

r() { echo "R $1=$2"; }

r component "$COMPONENT"
if [ -f "$BACKUP_ROOT/COMPLETE" ]; then
    r marker complete; r backup_id "$(cat "$BACKUP_ROOT/COMPLETE")"
elif [ -f "$BACKUP_ROOT/IN_PROGRESS" ]; then
    r marker in_progress; r backup_id "$(cat "$BACKUP_ROOT/IN_PROGRESS")"
elif [ -d "$BACKUP_DATA" ]; then
    r marker none; r backup_id ""
else
    r marker empty; r backup_id ""
fi

read -r total used avail < <(df -B1 --output=size,used,avail "$BACKUP_ROOT" | tail -1)
r volume_bytes "$total"; r used_bytes "$used"; r avail_bytes "$avail"

if [ -d "$BACKUP_DATA" ]; then
    r data_bytes "$(du -sb "$BACKUP_DATA" 2>/dev/null | cut -f1)"
    r data_files "$(find "$BACKUP_DATA" -type f 2>/dev/null | wc -l)"
    # Largest entries of data/ (one per database, or the archive of a file volume)
    (cd "$BACKUP_DATA" && du -sb -- * 2>/dev/null) | sort -rn | head -20 | while read -r s n; do echo "L $s $n"; done
fi

[ -f "$BACKUP_ROOT/VERIFIED" ] && r verified "$(cut -d' ' -f2 "$BACKUP_ROOT/VERIFIED")"
# Completeness: every file of the list present with its size (cheap)
if [ -f "$BACKUP_ROOT/FILES" ] && [ -d "$BACKUP_DATA" ]; then
    if files_match; then
        r files_check ok
    else
        r files_check "FAILED (files missing, added or of a different size)"
    fi
fi

if [ -f "$BACKUP_ROOT/MANIFEST" ]; then
    sed 's/^/M /' "$BACKUP_ROOT/MANIFEST"
fi

if [ -f "$BACKUP_ROOT/SHA256SUMS" ]; then
    r checksum_files "$(wc -l < "$BACKUP_ROOT/SHA256SUMS")"
    if [ "${VERIFY:-false}" = "true" ]; then
        if [ -d "$BACKUP_DATA" ]; then
            START=$(date +%s)
            if out=$(check_sums_parallel 2>&1); then
                r checksums ok
            else
                r checksums "FAILED ($(echo "$out" | grep -c 'FAILED') file(s) corrupted or missing)"
                echo "$out" | grep 'FAILED' | head -10 | sed 's/^/E /'
            fi
            r verify_seconds "$(( $(date +%s) - START ))"
        fi
    else
        r checksums not_verified
    fi
else
    r checksums missing   # postgres backup not checked after its creation (--no-verify, or check failed)
fi
log "Report: $(cat "$BACKUP_ROOT/COMPLETE" 2>/dev/null || echo "no complete backup")"
