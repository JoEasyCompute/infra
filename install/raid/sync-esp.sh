#!/usr/bin/env bash
# /usr/local/sbin/sync-esp.sh
#
# Replicate the currently-mounted EFI System Partition to all other ESPs
# on the system. Idempotent and safe to run frequently. Logs to syslog
# under the tag "sync-esp" (view with: journalctl -t sync-esp).
#
# Detects ESPs by partition type GUID, so it works regardless of how
# many drives you have or what they're named (nvme*, sd*, etc.).

set -euo pipefail

ESP_MOUNT="/boot/efi"
ESP_TYPE_GUID="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
TMP_MOUNT_BASE="/run/sync-esp"
LOCK_FILE="/run/sync-esp.lock"

log()  { logger -t sync-esp -- "$*"; printf '%s\n' "$*"; }
warn() { logger -t sync-esp -p user.warn -- "$*"; printf 'WARN: %s\n' "$*" >&2; }
die()  { logger -t sync-esp -p user.err  -- "$*"; printf 'ERROR: %s\n' "$*" >&2; exit 1; }

cleanup() {
  if [[ -d "$TMP_MOUNT_BASE" ]]; then
    local m
    for m in "$TMP_MOUNT_BASE"/*; do
      [[ -d "$m" ]] || continue
      if mountpoint -q "$m" 2>/dev/null; then
        umount "$m" 2>/dev/null || true
      fi
      if ! mountpoint -q "$m" 2>/dev/null; then
        rmdir "$m" 2>/dev/null || true
      fi
    done
    rmdir "$TMP_MOUNT_BASE" 2>/dev/null || true
  fi
}

# Single-instance lock so dpkg + timer can't collide
exec 9>"$LOCK_FILE"
flock -n 9 || { log "another instance running, exiting"; exit 0; }
trap cleanup EXIT

ACTIVE_ESP="$(findmnt -no SOURCE -t vfat -M "$ESP_MOUNT" | tail -n1)"
[[ -n "$ACTIVE_ESP" && -b "$ACTIVE_ESP" ]] \
  || die "$ESP_MOUNT is not mounted on a vfat block device (got: '${ACTIVE_ESP:-none}')"
ACTIVE_ESP="$(readlink -f "$ACTIVE_ESP")"

mapfile -t ALL_ESPS < <(
  lsblk -rno NAME,PARTTYPE | \
    awk -v t="$ESP_TYPE_GUID" 'tolower($2)==t {print "/dev/"$1}'
)

(( ${#ALL_ESPS[@]} > 1 )) \
  || die "only ${#ALL_ESPS[@]} ESP found, nothing to sync"

log "active=$ACTIVE_ESP, total ESPs=${#ALL_ESPS[@]}"
mkdir -p "$TMP_MOUNT_BASE"

rc=0
for esp in "${ALL_ESPS[@]}"; do
  esp_real="$(readlink -f "$esp")"
  [[ "$esp_real" == "$ACTIVE_ESP" ]] && continue

  mnt="$TMP_MOUNT_BASE/$(basename "$esp_real")"
  mkdir -p "$mnt"

  if ! mount -t vfat -o rw "$esp_real" "$mnt" 2>/dev/null; then
    warn "could not mount $esp_real, skipping"
    rc=1
    continue
  fi

  if rsync -rt --delete --modify-window=1 "$ESP_MOUNT/" "$mnt/"; then
    log "synced -> $esp_real"
  else
    warn "rsync to $esp_real returned non-zero"
    rc=1
  fi

  if ! umount "$mnt"; then
    warn "could not unmount $mnt ($esp_real)"
    rc=1
  fi
done

exit "$rc"
