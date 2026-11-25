#!/usr/bin/env bash
set -euo pipefail

case "$#:${1:-}" in
    1:-h|1:--help)
        cat <<'EOF'
Usage: iommu-check.sh [--verbose]

Check the running Linux kernel for populated IOMMU groups.
--verbose  Show IOMMU boot options and GPU group types from sysfs.
Exit codes: 0 = groups found, 1 = no groups found, 2 = check unavailable or invalid arguments.
EOF
        exit 0
        ;;
    0:|1:--verbose) ;;
    *)
        echo "Usage: iommu-check.sh [--verbose|--help]" >&2
        exit 2
        ;;
esac

SYSFS=/sys
CMDLINE=/proc/cmdline
GROUPS_DIR="$SYSFS/kernel/iommu_groups"

show_boot_options() {
    local option
    local -a options=()
    if ! read -r -a options 2>/dev/null < "$CMDLINE"; then
        echo "IOMMU boot options: unavailable"
        return
    fi

    echo "IOMMU boot options:"
    local found=false
    for option in "${options[@]}"; do
        case "$option" in
            iommu=pt|iommu.passthrough=1)
                printf '  %s (requests passthrough by default)\n' "$option"
                ;;
            iommu=*|iommu.*=*|intel_iommu=*|amd_iommu=*)
                printf '  %s\n' "$option"
                ;;
            *) continue ;;
        esac
        found=true
    done
    "$found" || echo "  none specified"
}

show_gpu_groups() {
    local device class vendor group type
    echo "GPU IOMMU groups:"
    local found=false
    for device in "$SYSFS"/bus/pci/devices/*; do
        read -r class 2>/dev/null < "$device/class" || continue
        read -r vendor 2>/dev/null < "$device/vendor" || continue
        case "$class:$vendor" in
            0x03*:*|0x12*:0x10de|0x12*:0x1002) ;;
            *) continue ;;
        esac

        found=true
        if group=$(readlink "$device/iommu_group" 2>/dev/null); then
            if ! read -r type 2>/dev/null < "$device/iommu_group/type" || [[ -z "$type" ]]; then
                type=unknown
            fi
            printf '  %s group=%s type=%s\n' "${device##*/}" "${group##*/}" "$type"
        else
            printf '  %s group=none\n' "${device##*/}"
        fi
    done
    "$found" || echo "  no GPU PCI functions found"
}

if [[ ! -d "$SYSFS/devices" || ! -r "$SYSFS/kernel" || ! -x "$SYSFS/kernel" ]] ||
   [[ -e "$GROUPS_DIR" && ( ! -r "$GROUPS_DIR" || ! -x "$GROUPS_DIR" ) ]]; then
    echo "IOMMU: UNKNOWN (Linux IOMMU sysfs data is unavailable)" >&2
    exit 2
fi

shopt -s nullglob
count=0
for group in "$GROUPS_DIR"/[0-9]*; do
    devices=("$group"/devices/*)
    if (( ${#devices[@]} > 0 )); then
        count=$((count + 1))
    fi
done

if (( count > 0 )); then
    echo "IOMMU: ENABLED ($count populated group(s))"
else
    echo "IOMMU: NO ACTIVE GROUPS (none found in $GROUPS_DIR)"
fi

if [[ "${1:-}" == --verbose ]]; then
    show_boot_options
    show_gpu_groups
fi

(( count > 0 ))
