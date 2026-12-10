#!/usr/bin/env bash
# /usr/local/sbin/setup-esp-redundancy.sh
#
# ONE-TIME setup script. Run after a fresh install where only one ESP
# is populated. Does two things:
#   1. rsyncs /boot/efi to every other ESP partition on the system
#   2. Adds UEFI boot entries (efibootmgr) for each standby ESP so the
#      firmware can fall back to them if the primary drive dies.
#
# Safe to re-run: rsync is idempotent, and efibootmgr entries are
# skipped if a matching label already exists.

set -euo pipefail

ESP_MOUNT="/boot/efi"
ESP_TYPE_GUID="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
EFI_LOADER='\EFI\ubuntu\shimx64.efi'
TMP_MOUNT_BASE="/run/setup-esp"

command -v efibootmgr >/dev/null \
  || { echo "efibootmgr not installed (apt install efibootmgr)"; exit 1; }
[[ -d /sys/firmware/efi ]] \
  || { echo "system is not booted via UEFI; aborting"; exit 1; }

ACTIVE_ESP="$(findmnt -no SOURCE -t vfat -M "$ESP_MOUNT" | tail -n1)"
if [[ -z "$ACTIVE_ESP" || ! -b "$ACTIVE_ESP" ]]; then
  echo "$ESP_MOUNT is not mounted on a vfat block device (got: '${ACTIVE_ESP:-none}')" >&2
  exit 1
fi
ACTIVE_ESP="$(readlink -f "$ACTIVE_ESP")"

mapfile -t ALL_ESPS < <(
  lsblk -rno NAME,PARTTYPE | \
    awk -v t="$ESP_TYPE_GUID" 'tolower($2)==t {print "/dev/"$1}'
)

echo "Active ESP : $ACTIVE_ESP"
echo "All ESPs   : ${ALL_ESPS[*]}"
echo

cleanup() {
  if [[ -d "$TMP_MOUNT_BASE" ]]; then
    local m
    for m in "$TMP_MOUNT_BASE"/*; do
      [[ -d "$m" ]] || continue
      if mountpoint -q "$m" 2>/dev/null; then
        umount "$m" 2>/dev/null || echo "WARN: failed to unmount $m" >&2
      fi
      if ! mountpoint -q "$m" 2>/dev/null; then
        rmdir "$m" 2>/dev/null || true
      fi
    done
    rmdir "$TMP_MOUNT_BASE" 2>/dev/null || true
  fi
}

mkdir -p "$TMP_MOUNT_BASE"
trap cleanup EXIT

i=2
for esp in "${ALL_ESPS[@]}"; do
  esp_real="$(readlink -f "$esp")"
  [[ "$esp_real" == "$ACTIVE_ESP" ]] && continue

  base="$(basename "$esp_real")"
  parent="/dev/$(lsblk -no PKNAME "$esp_real")"
  partnum="$(cat "/sys/class/block/${base}/partition")"
  label="ubuntu-disk${i}"

  # 1. Mount and replicate
  mnt="$TMP_MOUNT_BASE/$base"
  mkdir -p "$mnt"
  mount -t vfat -o rw "$esp_real" "$mnt"

  echo "==> Replicating to $esp_real"
  rsync -rt --delete --modify-window=1 "$ESP_MOUNT/" "$mnt/"

  umount "$mnt"

  # 2. Add UEFI boot entry if missing (check PARTUUID first so replacement drives get registered)
  efiboot_out="$(efibootmgr -v)"
  partuuid="$(blkid -s PARTUUID -o value "$esp_real" 2>/dev/null || lsblk -no PARTUUID "$esp_real" 2>/dev/null || true)"
  partuuid="${partuuid//[[:space:]]/}"
  if [[ -n "$partuuid" ]]; then
    if grep -qiF "$partuuid" <<< "$efiboot_out"; then
      echo "    boot entry for $esp_real (PARTUUID=$partuuid) already present, skipping"
    else
      if grep -qE "^Boot[0-9A-Fa-f]{4}\*?[[:space:]]+${label}([[:space:]]|$)" <<< "$efiboot_out"; then
        echo "    existing '$label' entry points to a different partition; adding entry for $esp_real (PARTUUID=$partuuid)"
      fi
      echo "    adding boot entry '$label' -> $parent partition $partnum"
      efibootmgr -c -d "$parent" -p "$partnum" \
                 -L "$label" -l "$EFI_LOADER" >/dev/null
    fi
  elif grep -qE "^Boot[0-9A-Fa-f]{4}\*?[[:space:]]+${label}([[:space:]]|$)" <<< "$efiboot_out"; then
    echo "    boot entry '$label' already present, skipping"
  else
    echo "    adding boot entry '$label' -> $parent partition $partnum"
    efibootmgr -c -d "$parent" -p "$partnum" \
               -L "$label" -l "$EFI_LOADER" >/dev/null
  fi

  i=$((i+1))
  echo
done

echo "Done. Current boot order:"
efibootmgr | grep -E '^(BootOrder|Boot[0-9A-Fa-f]{4}\*)'
echo
echo "Tip: use 'efibootmgr -o XXXX,YYYY,ZZZZ,WWWW' to set fallback order."
