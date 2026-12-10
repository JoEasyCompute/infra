#!/bin/bash
# inv.sh - GPU to PCIe Slot inventory with extended metrics
# Usage: ./inv.sh [--csv out.csv] [--json out.json] [--help]

# Default outputs
csv_file=""
json_file=""
DEBUG=0

# --- Argument Parsing ---
while [[ $# -gt 0 ]]; do
    case "$1" in
        --csv)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "Error: --csv requires an output file argument." >&2
                exit 1
            fi
            csv_file="$2"
            shift 2
            ;;
        --json)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "Error: --json requires an output file argument." >&2
                exit 1
            fi
            json_file="$2"
            shift 2
            ;;
        --debug)
            DEBUG=1
            shift
            ;;
        -h|--help)
            echo "Usage: $0 [--csv output.csv] [--json output.json] [--debug]"
            exit 0
            ;;
        *)
            # Backward compatibility: treat first arg as csv file if no flag
            if [[ -z "$csv_file" && "$1" != -* ]]; then
                csv_file="$1"
                shift
            else
                echo "Unknown argument: $1" >&2
                exit 1
            fi
            ;;
    esac
done

# Terminal color codes
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
NC='\033[0m' # No Color
logd() { [[ "$DEBUG" -eq 1 ]] && echo "[DEBUG] $*" >&2 || true; }

# Check for required commands
for cmd in dmidecode nvidia-smi lspci jq; do
    if ! command -v $cmd &> /dev/null; then
        echo "Error: $cmd is not installed." >&2
        # jq is optional but highly recommended for JSON; pure bash JSON is painful
        if [[ "$cmd" == "jq" && -z "$json_file" ]]; then
            : # Skip warning if not asking for JSON
        else
             exit 1
        fi
    fi
done

# Check for root privileges (needed for dmidecode and lspci -vv)
if [[ $EUID -ne 0 ]]; then
   echo "This script must be run as root (or with sudo) to access hardware details." >&2
   exit 1
fi

# Cleanup trap
slot_file=$(mktemp)
lines_file=$(mktemp)
remark_file=$(mktemp)
note_file=$(mktemp)
smi_out_file=$(mktemp)
smi_err_file=$(mktemp)
gpu_raw_file=$(mktemp)
trap 'rm -f "$slot_file" "$lines_file" "$remark_file" "$note_file" "$smi_out_file" "$smi_err_file" "$gpu_raw_file"' EXIT

declare -A SLOT_BY_UPSTREAM

echo -e "=== PCIe Slot ↔ GPU Mapping ==="
echo ""
# Header for console
printf "%-4s %-20s %-14s %-25s %-16s %-10s %-10s %-10s %-12s %-10s %-8s %-8s %-10s %-8s\n" \
    "Idx" "Slot" "PCI Addr" "GPU Name" "Serial" "Gen(C/M)" "Wdth(C/M)" "Lnk(Sp/W)" "Temp" "Pwr(Draw/Lim)" "NUMA" "IOMMU" "Driver" "Status"
echo "-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------"

# Build slot-to-address map
current_slot=""
while IFS= read -r line; do
    if [[ $line =~ Designation:\ (.+) ]]; then
        current_slot="${BASH_REMATCH[1]}"
    elif [[ $line =~ Bus\ Address:\ (.+) ]]; then
        pci_addr="${BASH_REMATCH[1]}"
        pci_addr=$(echo "$pci_addr" | tr '[:upper:]' '[:lower:]')
        # Normalize SMBIOS placeholder domain ffff: to 0000:, preserving non-zero domains.
        if [[ "$pci_addr" =~ ^0000([0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7])$ ]]; then
            pci_addr="${BASH_REMATCH[1]}"
        elif [[ "$pci_addr" =~ ^ffff:([0-9a-f]{2}:[0-9a-f]{2}\.[0-7])$ ]]; then
            pci_addr="0000:${BASH_REMATCH[1]}"
        elif [[ "$pci_addr" =~ ^[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]]; then
            pci_addr="0000:$pci_addr"
        fi
        # Store the full canonical BDF so upstream bridge lookups can match it.
        pci_trimmed="$pci_addr"
        echo "$pci_trimmed|$current_slot" >> "$slot_file"
    fi
done < <(dmidecode -t slot)

normalize_pci_addr() {
    local addr="${1,,}"
    if [[ "$addr" =~ ^0000([0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7])$ ]]; then
        echo "${BASH_REMATCH[1]}"
    elif [[ "$addr" =~ ^ffff:([0-9a-f]{2}:[0-9a-f]{2}\.[0-7])$ ]]; then
        echo "0000:${BASH_REMATCH[1]}"
    elif [[ "$addr" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]]; then
        echo "$addr"
    elif [[ "$addr" =~ ^[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]]; then
        echo "0000:$addr"
    else
        echo "$addr"
    fi
}

build_smbios_slotmap() {
    local addr slot
    while IFS=$'\t' read -r addr slot; do
        [[ -n "$addr" && -n "$slot" ]] || continue
        SLOT_BY_UPSTREAM["$addr"]="$slot"
        logd "SMBIOS slot map: $addr -> $slot"
    done < <(
        dmidecode -t slot 2>/dev/null | awk '
            BEGIN { RS="\n\n"; FS="\n" }
            /System Slot Information/ {
                slot=""; bus="";
                for (i = 1; i <= NF; i++) {
                    if ($i ~ /Designation:/) {
                        sub(/^[[:space:]]*Designation:[[:space:]]*/, "", $i)
                        slot=$i
                    } else if ($i ~ /Bus Address:/) {
                        sub(/^[[:space:]]*Bus Address:[[:space:]]*/, "", $i)
                        bus=$i
                    }
                }
                gsub(/[[:space:]]/, "", bus)
                bus = tolower(bus)
                if (bus != "" && slot != "") {
                    if (bus ~ /^0000[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$/) {
                        sub(/^0000/, "", bus)
                    } else if (bus ~ /^ffff:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$/) {
                        sub(/^ffff:/, "0000:", bus)
                    } else if (bus ~ /^[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$/) {
                        bus="0000:" bus
                    }
                    printf "%s\t%s\n", bus, slot
                }
            }'
    )
}

nearest_slot_for_bdf() {
    local bdf="$1" path p next
    path="$(readlink -f "/sys/bus/pci/devices/$bdf")" || { echo ""; return; }
    while :; do
        p="$(basename "$path")"
        if [[ "$p" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]] && [[ -n "${SLOT_BY_UPSTREAM[$p]:-}" ]]; then
            echo "${SLOT_BY_UPSTREAM[$p]}"
            return
        fi
        next="$(readlink -f "$path/..")" || break
        [[ "$next" == "$path" ]] && break
        path="$next"
    done
    echo ""
}

get_physical_slot_via_lspci() {
    lspci -s "$1" -vv 2>/dev/null | sed -n 's/.*Physical Slot:[[:space:]]*//p' | head -n1
}

find_upstream_bridge_bdf() {
    local bdf="$1" path p next
    path="$(readlink -f "/sys/bus/pci/devices/$bdf")" || { echo ""; return; }
    while :; do
        next="$(readlink -f "$path/..")" || break
        [[ "$next" == "$path" ]] && break
        p="$(basename "$next")"
        if [[ "$p" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]]; then
            echo "$p"
            return
        fi
        path="$next"
    done
    echo ""
}

find_upstream_physical_slot() {
    local bdf="$1" path p next slot
    path="$(readlink -f "/sys/bus/pci/devices/$bdf")" || { echo ""; return; }
    while :; do
        p="$(basename "$path")"
        if [[ "$p" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]]; then
            slot="$(get_physical_slot_via_lspci "$p")"
            if [[ -n "$slot" ]]; then
                echo "$slot"
                return
            fi
        fi
        next="$(readlink -f "$path/..")" || break
        [[ "$next" == "$path" ]] && break
        path="$next"
    done
    echo ""
}

get_iommu_group() {
    local bdf="$1" group_path
    [[ -e "/sys/bus/pci/devices/$bdf/iommu_group" ]] || { echo "-"; return; }
    group_path="$(readlink -f "/sys/bus/pci/devices/$bdf/iommu_group" 2>/dev/null || true)"
    [[ -n "$group_path" ]] || { echo "-"; return; }
    basename "$group_path"
}

format_slim_pair_label() {
    local label="$1"
    if [[ "$label" =~ ^(SLIM[0-9]+)_([0-9]+)$ ]]; then
        local prefix="${BASH_REMATCH[1]}"
        local port="${BASH_REMATCH[2]}"
        echo "${prefix}_${port} + ${prefix}_$((port + 1))"
    else
        echo "$label"
    fi
}

get_slim_pair_for_root() {
    local bdf="$1" dom root_seg
    dom="${bdf%%:*}"
    root_seg="${bdf#*:}"
    root_seg="${root_seg%%:*}"
    local pair_labels=()
    while IFS= read -r group; do
        [[ -n "$group" ]] || continue
        pair_labels+=("$(format_slim_pair_label "$group")")
    done < <(
        awk -F'|' -v dom="$dom" -v root="$root_seg" '
        $1 ~ "^" dom ":" root ":" && $2 ~ /^SLIM/ {
            group=$2
            sub(/-[^-]+$/, "", group)
            print group
        }
        ' "$slot_file" | sort -u
    )
    local joined=""
    local pair
    for pair in "${pair_labels[@]}"; do
        [[ -n "$joined" ]] && joined+=", "
        joined+="$pair"
    done
    echo "$joined"
}

build_smbios_slotmap

speed_to_gen() {
    case "$1" in
        *"2.5GT/s"*) echo "1" ;;
        *"5.0GT/s"*|*"5GT/s"*) echo "2" ;;
        *"8.0GT/s"*|*"8GT/s"*) echo "3" ;;
        *"16.0GT/s"*|*"16GT/s"*) echo "4" ;;
        *"32.0GT/s"*|*"32GT/s"*) echo "5" ;;
        *"64.0GT/s"*|*"64GT/s"*) echo "6" ;;
        *"128.0GT/s"*|*"128GT/s"*) echo "7" ;;
        *) echo "N/A" ;;
    esac
}

clip() {
    local s="$1" w="$2"
    if [[ ${#s} -le $w ]]; then
        echo -n "$s"
    else
        echo -n "${s:0:w-1}…"
    fi
}

get_pci_model() {
    local addr="$1" sv sd vv dd subsys
    sv=$(lspci -vmm -s "$addr" 2>/dev/null | sed -n 's/^SVendor:[[:space:]]*//p' | head -n1)
    sd=$(lspci -vmm -s "$addr" 2>/dev/null | sed -n 's/^SDevice:[[:space:]]*//p' | head -n1)
    [[ -n "$sv" && -n "$sd" ]] && { echo "$sv $sd"; return; }
    subsys=$(lspci -s "$addr" -vv 2>/dev/null | sed -n 's/^[[:space:]]*Subsystem:[[:space:]]*//p' | head -n1)
    [[ -n "$subsys" ]] && { echo "$subsys"; return; }
    vv=$(lspci -vmm -s "$addr" 2>/dev/null | sed -n 's/^Vendor:[[:space:]]*//p' | head -n1)
    dd=$(lspci -vmm -s "$addr" 2>/dev/null | sed -n 's/^Device:[[:space:]]*//p' | head -n1)
    [[ -n "$vv" && -n "$dd" ]] && { echo "$vv $dd"; return; }
    echo "-"
}

# Process GPUs
# Fast path: use the plain `nvidia-smi` table output, which still reports the
# PCI address for the broken GPU on stderr without querying the missing device.
nvidia-smi >"$smi_out_file" 2>"$smi_err_file" || true

# Pull the driver version from the banner.
driver_version=$(sed -n 's/.*Driver Version:[[:space:]]*\([^[:space:]]*\).*/\1/p' "$smi_out_file" | head -n1)
driver_version="${driver_version:-N/A}"

awk '
function trim(s) {
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
    return s
}
BEGIN {
    pending = 0
}
{
    if ($0 ~ /^\|[[:space:]]+[0-9]+[[:space:]]+/ && $0 ~ /\|[[:space:]]+[0-9A-Fa-f]{8}:[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}\.[0-9][[:space:]]+/) {
        split($0, a, "|")
        left = trim(a[2])
        right = trim(a[3])
        if (left ~ /^[0-9]+[[:space:]]+.+[[:space:]]+(On|Off)$/) {
            idx = left
            sub(/[[:space:]].*$/, "", idx)
            name = left
            sub(/^[0-9]+[[:space:]]+/, "", name)
            sub(/[[:space:]]+(On|Off)$/, "", name)
            name = trim(name)
        } else {
            next
        }
        split(right, b, /[[:space:]]+/)
        pci = tolower(b[1])
        pending_idx = idx
        pending_pci = pci
        pending_name = name
        pending = 1
        next
    }
    if (pending && $0 ~ /^\|/) {
        split($0, a, "|")
        metrics = trim(a[2])
        fan = "N/A"
        temp = "N/A"
        power_draw = "N/A"
        power_limit = "N/A"
        if (match(metrics, /^[0-9]+%/)) {
            fan = substr(metrics, RSTART, RLENGTH - 1)
        } else if (metrics ~ /^N\/A([[:space:]]|$)/) {
            fan = "N/A"
        }
        if (match(metrics, /[[:space:]]+[0-9]+C([[:space:]]|$)/)) {
            temp = trim(substr(metrics, RSTART, RLENGTH))
            sub(/C$/, "", temp)
        }
        if (match(metrics, /[[:space:]]+[0-9]+(\.[0-9]+)?W[[:space:]]*\/[[:space:]]*[0-9]+(\.[0-9]+)?W/)) {
            pwr = trim(substr(metrics, RSTART, RLENGTH))
            split(pwr, pw, /[[:space:]]*\/[[:space:]]*/)
            power_draw = pw[1]
            sub(/W$/, "", power_draw)
            power_limit = pw[2]
            sub(/W$/, "", power_limit)
        }
        print pending_idx "|" pending_pci "|" pending_name "|" fan "|" temp "|" power_draw "|" power_limit
        pending = 0
        next
    }
    pending = 0
}
' "$smi_out_file" > "$gpu_raw_file"

declare -A bus_lost_by_pci
while IFS= read -r err_line; do
    if [[ $err_line =~ Unable\ to\ determine\ the\ device\ handle\ for\ GPU[0-9]+:\ ([0-9A-Fa-f:.]+):\ Unknown\ Error ]]; then
        bus_lost_by_pci["$(normalize_pci_addr "${BASH_REMATCH[1]}")"]=1
    fi
done < "$smi_err_file"

while IFS='|' read -r gpu_idx pci gpu_name fan temp power_draw power_limit; do
    [[ -z "$gpu_idx" || -z "$pci" ]] && continue

    pci=$(echo "$pci" | xargs)
    gpu_name=$(echo "$gpu_name" | xargs)
    fan=$(echo "$fan" | xargs)
    temp=$(echo "$temp" | xargs)
    power_draw=$(echo "$power_draw" | xargs)
    power_limit=$(echo "$power_limit" | xargs)

    pci_lower=$(echo "$pci" | tr '[:upper:]' '[:lower:]')
    pci_norm=$(normalize_pci_addr "$pci_lower")
    [[ -z "$pci_norm" ]] && continue
    pci_trimmed=$(echo "$pci_norm" | cut -d':' -f2-)

    # Match slot, preferring the upstream SMBIOS slot designation so boards
    # with SLIMSAS/backplane wiring still resolve to the physical bay label.
    slot_name=""
    if [[ ${#SLOT_BY_UPSTREAM[@]} -gt 0 ]]; then
        slot_name=$(nearest_slot_for_bdf "$pci_norm")
    fi
    if [[ -z "$slot_name" ]]; then
        match=$(awk -F'|' -v key="$pci_norm" '$1 == key { print $2; exit }' "$slot_file")
        if [[ -z "$match" ]]; then
            match=$(awk -F'|' -v key="$pci_trimmed" '$1 == key { print $2; exit }' "$slot_file")
        fi
        if [[ -n "$match" ]]; then
            slot_name="$match"
        fi
    fi
    if [[ -z "$slot_name" ]]; then
        slot_name=$(find_upstream_physical_slot "$pci_norm")
    fi
    if [[ -z "$slot_name" ]]; then
        upstream_bridge=$(find_upstream_bridge_bdf "$pci_norm")
        if [[ -n "$upstream_bridge" ]]; then
            slim_pair=$(get_slim_pair_for_root "$upstream_bridge")
            if [[ -n "$slim_pair" ]]; then
                slot_name="$slim_pair"
                printf "GPU %s upstream bridge %s; SLIM pair: %s\n" \
                    "$gpu_idx" "${upstream_bridge#0000:}" "$slim_pair" >> "$note_file"
            else
                slot_name="UPSTREAM ${upstream_bridge#0000:}"
            fi
        else
            slot_name="(Unknown)"
        fi
    fi

    # Read LnkSta/LnkCap and NUMA via lspci
    link_speed="N/A"
    link_width="N/A"
    cap_speed="N/A"
    cap_width="N/A"
    numa_node="?"
    negotiated_below_max=0
    bus_lost=0

    lspci_output=$(lspci -s "$pci_norm" -vv 2>/dev/null)
    if [[ -n "$lspci_output" ]]; then
        cap_line=$(echo "$lspci_output" | grep -i "LnkCap:" | head -n1)
        link_line=$(echo "$lspci_output" | grep -i "LnkSta:" | head -n1)
        if [[ -n "$cap_line" ]]; then
            cap_speed=$(echo "$cap_line" | sed -n 's/.*Speed \([^,]*\).*/\1/p')
            cap_width=$(echo "$cap_line" | sed -n 's/.*Width \([^,]*\).*/\1/p')
        fi
        if [[ -n "$link_line" ]]; then
            link_speed=$(echo "$link_line" | sed -n 's/.*Speed \([^,]*\).*/\1/p')
            link_width=$(echo "$link_line" | sed -n 's/.*Width \([^,]*\).*/\1/p')
        fi

        numa_line=$(echo "$lspci_output" | grep -i "NUMA node:")
        if [[ -n "$numa_line" ]]; then
            numa_node=$(echo "$numa_line" | awk '{print $NF}')
        else
            if [[ -r "/sys/bus/pci/devices/$pci_norm/numa_node" ]]; then
                numa_node=$(cat "/sys/bus/pci/devices/$pci_norm/numa_node")
                [[ "$numa_node" == "-1" ]] && numa_node="0"
            fi
        fi
    else
        bus_lost=1
    fi

    if [[ -n "${bus_lost_by_pci[$pci_norm]:-}" ]]; then
        bus_lost=1
    fi

    gen_cur=$(speed_to_gen "$link_speed")
    gen_max=$(speed_to_gen "$cap_speed")
    width_cur="${link_width#x}"
    width_max="${cap_width#x}"
    [[ "$width_cur" == "$link_width" ]] && width_cur="$link_width"
    [[ "$width_max" == "$cap_width" ]] && width_max="$cap_width"
    width_cur="${width_cur%% *}"
    width_max="${width_max%% *}"

    if [[ "$gen_cur" =~ ^[0-9]+$ && "$gen_max" =~ ^[0-9]+$ && "$gen_cur" -lt "$gen_max" ]] || \
       [[ "$width_cur" =~ ^[0-9]+$ && "$width_max" =~ ^[0-9]+$ && "$width_cur" -lt "$width_max" ]]; then
        negotiated_below_max=1
    fi

    gen_fmt="${gen_cur}/${gen_max}"
    width_fmt="${width_cur}/${width_max}"
    link_fmt="${link_speed}/${link_width}"
    power_fmt="${power_draw}/${power_limit}W"
    iommu_group=$(get_iommu_group "$pci_norm")
    serial="N/A"

    if [[ "$bus_lost" -eq 1 ]]; then
        status_text="BusLost"
        status_color="${RED}BusLost${NC}"
    elif [[ "$negotiated_below_max" -eq 1 ]]; then
        status_text="BelowMax"
        status_color="${YELLOW}BelowMax${NC}"
    else
        status_text="OK"
        status_color="${GREEN}OK${NC}"
    fi

    echo "$gpu_idx|$slot_name|$pci|$gpu_name|$serial|$gen_cur|$gen_max|$width_cur|$width_max|$link_speed|$link_width|$temp|$power_draw|$power_limit|$numa_node|$iommu_group|$driver_version|$status_text|$status_color" >> "$lines_file"
done < "$gpu_raw_file"

# Sort by SLOT (best effort)
sort -t'|' -k2,2V "$lines_file" -o "$lines_file"

# --- Output Generation ---

# 1. Console Output
while IFS='|' read -r gpu_idx slot pci name serial gc gm wc wm ls lw temp pd pl numa iommu drv st_txt st_col; do
    gen_fmt="${gc}/${gm}"
    width_fmt="${wc}/${wm}"
    link_speed_short="${ls%% *}"
    link_speed_short="${link_speed_short%%GT/s}"
    link_fmt="${link_speed_short}/${lw}"
    power_fmt="${pd}/${pl}W"
    slot_disp="$(clip "$slot" 20)"
    pci_disp="$(clip "$pci" 14)"
    name_disp="$(clip "$name" 25)"
    serial_disp="$(clip "$serial" 16)"
    gen_disp="$(clip "$gen_fmt" 10)"
    width_disp="$(clip "$width_fmt" 10)"
    link_disp="$(clip "$link_fmt" 10)"
    temp_disp="$(clip "${temp}C" 12)"
    power_disp="$(clip "$power_fmt" 10)"
    numa_disp="$(clip "$numa" 8)"
    iommu_disp="$(clip "$iommu" 8)"
    drv_disp="$(clip "$drv" 10)"
    status_disp="$(clip "$st_txt" 8)"

    printf "%-4s %-20s %-14s %-25s %-16s %-10s %-10s %-10s %-12s %-10s %-8s %-8s %-10s %-8b\n" \
        "$gpu_idx" "$slot_disp" "$pci_disp" "$name_disp" "$serial_disp" "$gen_disp" "$width_disp" "$link_disp" "$temp_disp" "$power_disp" "$numa_disp" "$iommu_disp" "$drv_disp" "$status_disp"

    if [[ "$st_txt" == "BusLost" ]]; then
        printf "GPU %s in slot %s (%s): %s\n" "$gpu_idx" "$slot" "$pci" "$st_txt" >> "$remark_file"
    fi
done < "$lines_file"

for pci_lost in "${!bus_lost_by_pci[@]}"; do
    pci_norm=$(normalize_pci_addr "$pci_lost")
    pci_trimmed=$(echo "$pci_norm" | cut -d':' -f2-)
    slot_name=""
    if [[ ${#SLOT_BY_UPSTREAM[@]} -gt 0 ]]; then
        slot_name=$(nearest_slot_for_bdf "$pci_norm")
    fi
    if [[ -z "$slot_name" ]]; then
        match=$(awk -F'|' -v key="$pci_norm" '$1 == key { print $2; exit }' "$slot_file")
        if [[ -z "$match" ]]; then
            match=$(awk -F'|' -v key="$pci_trimmed" '$1 == key { print $2; exit }' "$slot_file")
        fi
        if [[ -n "$match" ]]; then
            slot_name="$match"
        fi
    fi
    [[ -z "$slot_name" ]] && slot_name="(Unknown)"
    model=$(get_pci_model "$pci_norm")
    printf "PCI %s in slot %s (%s): BusLost (nvidia-smi reported device handle error)\n" "$pci_norm" "$slot_name" "$model" >> "$remark_file"
done

if [[ -s "$remark_file" ]]; then
    echo
    echo "=== Remark: GPUs that appear to have fallen off the bus ==="
    cat "$remark_file"
fi

if [[ -s "$note_file" ]]; then
    echo
    echo "=== Slot Mapping Notes ==="
    cat "$note_file"
fi

# 2. CSV Output
if [[ -n "$csv_file" ]]; then
    echo "Idx,Slot,PCI,Name,Serial,GenCurrent,GenMax,WidthCurrent,WidthMax,LinkSpeed,LinkWidth,TempC,PowerDrawW,PowerLimitW,NUMA,IOMMU,Driver,Status" > "$csv_file"
    while IFS='|' read -r gpu_idx slot pci name serial gc gm wc wm ls lw temp pd pl numa iommu drv st_txt st_col; do
        echo "$gpu_idx,\"$slot\",\"$pci\",\"$name\",\"$serial\",$gc,$gm,$wc,$wm,\"$ls\",\"$lw\",$temp,$pd,$pl,$numa,\"$iommu\",\"$drv\",\"$st_txt\"" >> "$csv_file"
    done < "$lines_file"
    echo "CSV written to $csv_file"
fi

# 3. JSON Output
if [[ -n "$json_file" ]]; then
    jq -nR '
        [inputs
        | split("|")
        | {
            gpu_index: .[0],
            slot: .[1],
            pci_address: .[2],
            name: .[3],
            serial: .[4],
            pcie: {
                gen: {current: .[5], max: .[6]},
                width: {current: .[7], max: .[8]},
                link: {speed: .[9], width: .[10]}
            },
            thermals: {temp_c: .[11]},
            power: {draw_w: .[12], limit_w: .[13]},
            system: {numa_node: .[14], iommu_group: .[15], driver: .[16]},
            status: .[17]
          }
        ] | to_entries | map(.value + {index: .key})
    ' "$lines_file" > "$json_file"
    echo "JSON written to $json_file"
fi
