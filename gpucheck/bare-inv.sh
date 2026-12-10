#!/usr/bin/env bash
# NVIDIA-only GPU ↔ PCIe Slot inventory (no NVIDIA tools). Upstream-aware, aligned output.
# Deps: bash, lspci (pciutils), awk, sed, grep, cut, tr, column, readlink
set -euo pipefail

# Optional CSV output file
csv_file="${1:-}"
remark_file=$(mktemp)
slot_file=$(mktemp)
trap 'rm -f "$remark_file" "$slot_file"' EXIT

have(){ command -v "$1" >/dev/null 2>&1; }
require(){ for c in "$@"; do have "$c" || { echo "ERROR: missing dependency: $c" >&2; exit 1; }; done; }
require lspci awk sed grep cut tr column readlink

DEBUG="${DEBUG:-0}"; [[ "${2:-}" == "--debug" || "${1:-}" == "--debug" ]] && DEBUG=1
logd(){ [[ "$DEBUG" == "1" ]] && echo "[DEBUG] $*" >&2 || true; }

trim(){ local s="${1:-}"; s="${s#"${s%%[![:space:]]*}"}"; echo "${s%"${s##*[![:space:]]}"}"; }
read_attr(){ [[ -r "$1" ]] && tr -d '\n' < "$1" || true; }
clip(){ local s="$1" w="$2"; local l="${#s}"; (( l<=w )) && { echo -n "$s"; } || echo -n "${s:0:w-1}…"; }

# --- lspci helpers ---
lspci_vmm_field(){ local addr="$1" key="$2"; lspci -vmm -s "$addr" 2>/dev/null | sed -n "s/^${key}:[[:space:]]*//p" | head -n1; }

# --- Model (SVendor+SDevice → Subsystem → Vendor+Device) ---
get_model(){
  local addr="$1" sv sd vv dd subsys
  sv="$(trim "$(lspci_vmm_field "$addr" SVendor || true)")"
  sd="$(trim "$(lspci_vmm_field "$addr" SDevice || true)")"
  [[ -n "$sv" && -n "$sd" ]] && { echo "$sv $sd"; return; }
  subsys="$(lspci -s "$addr" -vv 2>/dev/null | sed -n 's/^[[:space:]]*Subsystem:[[:space:]]*//p' | head -n1)"
  subsys="$(trim "$subsys")"; [[ -n "$subsys" ]] && { echo "$subsys"; return; }
  vv="$(trim "$(lspci_vmm_field "$addr" Vendor || true)")"
  dd="$(trim "$(lspci_vmm_field "$addr" Device || true)")"
  [[ -n "$vv" && -n "$dd" ]] && { echo "$vv $dd"; return; }
  echo "-"
}

# --- Class / IDs / NUMA ---
get_class(){ case "$(cat "/sys/bus/pci/devices/$1/class" 2>/dev/null || echo "")" in
  0x030000) echo "VGA";; 0x030200) echo "3D";; *) echo "?";; esac; }
get_ids(){ echo "$(cat "/sys/bus/pci/devices/$1/vendor" 2>/dev/null || echo "")/$(cat "/sys/bus/pci/devices/$1/device" 2>/dev/null || echo "")"; }

cpu_to_node(){
  local cpu="$1" p="/sys/devices/system/cpu/cpu${cpu}" n resolved
  for n in "$p"/node*; do
    [[ -e "$n" ]] || continue
    resolved="$(readlink -e "$n" 2>/dev/null || echo "$n")"
    basename "$resolved" | sed 's/^node//'
    return
  done
  echo "-1"
}
get_numa(){
  local addr="$1" n
  n="$(cat "/sys/bus/pci/devices/$addr/numa_node" 2>/dev/null || echo "-1")"
  [[ "$n" != "-1" ]] && { echo "$n"; return; }
  local cpus; cpus="$(cat "/sys/bus/pci/devices/$addr/local_cpulist" 2>/dev/null || echo "")"
  if [[ -n "$cpus" ]]; then local first="${cpus%%,*}"; first="${first%%-*}"; local node; node="$(cpu_to_node "$first")"; [[ "$node" != "-1" ]] && { echo "$node"; return; }; fi
  echo "-"
}

get_iommu_group(){
  local addr="$1" grp
  [[ -e "/sys/bus/pci/devices/$addr/iommu_group" ]] || { echo "-"; return; }
  grp="$(readlink -f "/sys/bus/pci/devices/$addr/iommu_group" 2>/dev/null || true)"
  [[ -n "$grp" ]] || { echo "-"; return; }
  basename "$grp"
}

# --- Link info (handles "16GT/s" and "16.0 GT/s PCIe") ---
extract_gts(){ echo "${1:-}" | sed -n 's/.*Speed[[:space:]]*\([0-9.][0-9.]*\)[[:space:]]*GT\/s.*/\1/p'; }
normalize_speed(){ local n="$1"; [[ -n "$n" ]] && echo "${n} GT/s" || echo ""; }
speed_to_gen(){ case "$1" in
  2.5\ GT/s) echo "Gen1";; 5.0\ GT/s|5\ GT/s) echo "Gen2";; 8.0\ GT/s|8\ GT/s) echo "Gen3";;
  16.0\ GT/s|16\ GT/s) echo "Gen4";; 32.0\ GT/s|32\ GT/s) echo "Gen5";; 64.0\ GT/s|64\ GT/s) echo "Gen6";; *) echo "";; esac; }

read_link_sysfs(){
  local addr="$1" dev="/sys/bus/pci/devices/$addr" cw mw cs ms cg="" mg="" sp=""
  cw="$(read_attr "$dev/current_link_width")"
  mw="$(read_attr "$dev/max_link_width")"
  cs="$(normalize_speed "$(extract_gts "Speed $(read_attr "$dev/current_link_speed")")")"
  ms="$(normalize_speed "$(extract_gts "Speed $(read_attr "$dev/max_link_speed")")")"
  [[ -n "$cs" ]] && cg="$(speed_to_gen "$cs")" && sp="$cs"
  [[ -n "$ms" ]] && mg="$(speed_to_gen "$ms")"
  printf '%s\t%s\t%s\t%s\t%s\n' "${cg:-?}" "${cw:-?}" "${mg:-?}" "${mw:-?}" "${sp:-?}"
}
read_link_lspci(){
  local addr="$1" vv cap sta cw="" mw="" cg="" mg="" sp=""
  vv="$(lspci -s "$addr" -vv 2>/dev/null || true)"
  sta="$(grep -m1 -E "LnkSta:.*Speed[[:space:]]*[0-9.]*[[:space:]]*GT/s,.*Width x[0-9]+" <<<"$vv" || true)"
  cap="$(grep -m1 -E "LnkCap:.*Speed[[:space:]]*[0-9.]*[[:space:]]*GT/s,.*Width x[0-9]+" <<<"$vv" || true)"
  [[ -n "$sta" ]] && { sp="$(normalize_speed "$(extract_gts "$sta")")"; cw="$(sed -n 's/.*Width x\([0-9]\+\).*/\1/p' <<<"$sta")"; cg="$(speed_to_gen "$sp")"; }
  [[ -n "$cap" ]] && { mw="$(sed -n 's/.*Width x\([0-9]\+\).*/\1/p' <<<"$cap")"; local cps; cps="$(normalize_speed "$(extract_gts "$cap")")"; mg="$(speed_to_gen "$cps")"; }
  printf '%s\t%s\t%s\t%s\t%s\n' "${cg:-?}" "${cw:-?}" "${mg:-?}" "${mw:-?}" "${sp:-?}"
}
link_ok(){ local cg="$1" cw="$2" sp="$5"; [[ ( "$cg" != "?" && -n "$cg" ) || ( "$cw" != "?" && -n "$cw" ) || ( "$sp" != "?" && -n "$sp" ) ]] && [[ "$sp" != "0 GT/s" ]]; }

get_link_info(){
  local addr="$1" path p cg cw mg mw sp
  path="$(readlink -f "/sys/bus/pci/devices/$addr")" || { printf '?\t?\t?\t?\t?\n'; return; }
  while :; do
    p="$(basename "$path")"
    if [[ "$p" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]]; then
      IFS=$'\t' read -r cg cw mg mw sp <<<"$(read_link_sysfs "$p")"
      if link_ok "$cg" "$cw" "$mg" "$mw" "$sp"; then printf '%s\t%s\t%s\t%s\t%s\n' "${cg:-?}" "${cw:-?}" "${mg:-?}" "${mw:-?}" "${sp:-?}"; return; fi
      IFS=$'\t' read -r cg cw mg mw sp <<<"$(read_link_lspci "$p")"
      if link_ok "$cg" "$cw" "$mg" "$mw" "$sp"; then printf '%s\t%s\t%s\t%s\t%s\n' "${cg:-?}" "${cw:-?}" "${mg:-?}" "${mw:-?}" "${sp:-?}"; return; fi
    fi
    local next; next="$(readlink -f "$path/..")" || break
    [[ "$next" == "$path" ]] && break
    path="$next"
  done
  printf '?\t?\t?\t?\t?\n'
}

# --- Physical Slot fallback ---
get_physical_slot_via_lspci(){ lspci -s "$1" -vv 2>/dev/null | sed -n 's/.*Physical Slot:[[:space:]]*//p' | head -n1; }

find_upstream_bridge_bdf(){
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

format_slim_pair_label(){
  local label="$1"
  if [[ "$label" =~ ^(SLIM[0-9]+)_([0-9]+)$ ]]; then
    local prefix="${BASH_REMATCH[1]}"
    local port="${BASH_REMATCH[2]}"
    echo "${prefix}_${port} + ${prefix}_$((port + 1))"
  else
    echo "$label"
  fi
}

get_slim_pair_for_root(){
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
  local joined="" pair
  for pair in "${pair_labels[@]}"; do
    [[ -n "$joined" ]] && joined+=", "
    joined+="$pair"
  done
  echo "$joined"
}

# --- SMBIOS upstream map (addr → slot) ---
declare -A SLOT_BY_UPSTREAM
if have dmidecode; then
  if [[ "$(id -u)" -ne 0 ]]; then
     echo "NOTE: Run as root (sudo) to enable SMBIOS slot mapping." >&2
  else
      while IFS= read -r line; do
        addr="${line%% *}"; slot="${line#* }"; addr="$(echo "$addr" | tr 'A-Z' 'a-z')"
        if [[ "$addr" =~ ^0000([0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7])$ ]]; then
          addr="${BASH_REMATCH[1]}"
        elif [[ "$addr" =~ ^ffff:([0-9a-f]{2}:[0-9a-f]{2}\.[0-7])$ ]]; then
          addr="0000:${BASH_REMATCH[1]}"
        elif [[ "$addr" =~ ^[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]]; then
          addr="0000:$addr"
        fi
        if [[ "$addr" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ && -n "$slot" ]]; then
          SLOT_BY_UPSTREAM["$addr"]="$slot"
          printf "%s|%s\n" "$addr" "$slot" >> "$slot_file"
          logd "SMBIOS map: $addr -> $slot"
        fi
      done < <( dmidecode -t slot 2>/dev/null | awk '
          BEGIN{ slot=""; addr="" }
          function emit(){ if(slot!="" && addr!=""){ printf "%s %s\n", tolower(addr), slot } slot=""; addr="" }
          {
            if ($0 ~ /^$/){ emit(); next }
            if ($0 ~ /Designation:/){ sub(/^[[:space:]]*Designation:[[:space:]]*/,""); slot=$0 }
            else if ($0 ~ /Bus Address:/){ sub(/^[[:space:]]*Bus Address:[[:space:]]*/,""); addr=$0 }
          }
          END{ emit() }' )
  fi
fi
nearest_slot_for(){
  local addr="$1" path p
  path="$(readlink -f "/sys/bus/pci/devices/$addr")" || { echo ""; return; }
  while :; do
    p="$(basename "$path")"
    if [[ "$p" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]] && [[ -n "${SLOT_BY_UPSTREAM[$p]:-}" ]]; then echo "${SLOT_BY_UPSTREAM[$p]}"; return; fi
    local next; next="$(readlink -f "$path/..")" || break
    [[ "$next" == "$path" ]] && break
    path="$next"
  done
  echo ""
}

# --- Enumerate NVIDIA GPUs only (class 0300/0302 AND vendor 0x10de) ---
gpu_addrs=()
for d in /sys/bus/pci/devices/*; do
  [[ -e "$d/class" && -e "$d/vendor" ]] || continue
  cls="$(cat "$d/class")"; ven="$(cat "$d/vendor")"
  [[ ( "$cls" == "0x030000" || "$cls" == "0x030200" ) && "$ven" == "0x10de" ]] && gpu_addrs+=("$(basename "$d")")
done
[[ ${#gpu_addrs[@]} -eq 0 ]] && { echo "No NVIDIA GPU-class PCI devices found." >&2; exit 0; }

# --- Output (fixed widths; model clipped) ---
if [[ -n "$csv_file" && "$csv_file" != "--debug" ]]; then
    echo "Idx,Slot,PCI Address,Model,PCI IDs,Class,Gen(Current),Width(Current),Gen(Max),Width(Max),Speed,Numa,IOMMU,Status" > "$csv_file"
fi

printf "%-5s %-20s %-12s %-46s %-14s %-6s %-9s %-9s %-10s %-4s %-6s\n" \
  "IDX" "SLOT" "PCI-ADDR" "MODEL" "PCI-IDS" "CLASS" "CUR_GEN/x" "MAX_GEN/x" "CUR_SPEED" "NUMA" "IOMMU"
printf "%s\n" "--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------"

# Buffer rows as tab-separated for robust sorting/rehydration
rows=()
for addr in "${gpu_addrs[@]}"; do
  model="$(get_model "$addr")"; [[ -z "$model" ]] && model="-"
  class="$(get_class "$addr")"
  ids="$(get_ids "$addr")"
  IFS=$'\t' read -r cur_gen cur_w max_gen max_w speed_gts <<<"$(get_link_info "$addr")"
  numa="$(get_numa "$addr")"
  iommu="$(get_iommu_group "$addr")"

  slot=""; [[ "${#SLOT_BY_UPSTREAM[@]}" -gt 0 ]] && slot="$(nearest_slot_for "$addr" || true)"
  [[ -z "$slot" ]] && slot="$(get_physical_slot_via_lspci "$addr")"
  if [[ -z "$slot" || "$slot" == "-" ]]; then
    upstream_bridge="$(find_upstream_bridge_bdf "$addr")"
    if [[ -n "$upstream_bridge" ]]; then
      slim_pair="$(get_slim_pair_for_root "$upstream_bridge")"
      [[ -n "$slim_pair" ]] && slot="$slim_pair"
    fi
  fi
  [[ -z "$slot" ]] && slot="-"

  degrade=""
  status="OK"
  lspci_output="$(lspci -s "$addr" -vv 2>/dev/null || true)"
  if [[ -z "$lspci_output" ]]; then
    status="BusLost"
  fi
  if [[ "$cur_w" =~ ^[0-9]+$ && "$max_w" =~ ^[0-9]+$ && "$cur_w" -lt "$max_w" ]]; then degrade="(WIDTH↓)"; status="Degraded"; fi
  if [[ "$cur_gen" =~ ^Gen([0-9]+)$ && "$max_gen" =~ ^Gen([0-9]+)$ && "${cur_gen#Gen}" -lt "${max_gen#Gen}" ]]; then degrade="${degrade:+$degrade }(GEN↓)"; status="Degraded"; fi

  # Store as TSV: SLOT, ADDR, MODEL, IDS, CLASS, CUR_GEN, CUR_W, MAX_GEN, MAX_W, SPEED, NUMA, IOMMU, DEGRADE_MARKER, STATUS
  rows+=("$slot"$'\t'"$addr"$'\t'"$(clip "$model" 46)"$'\t'"$ids"$'\t'"$class"$'\t'"${cur_gen:-?}"$'\t'"${cur_w:-?}"$'\t'"${max_gen:-?}"$'\t'"${max_w:-?}"$'\t'"${speed_gts:-?}"$'\t'"${numa:-?}"$'\t'"${iommu:-?}"$'\t'"$degrade"$'\t'"$status")
done

# Sort by first integer found in SLOT label; unknown/no-integer slots go last
# Then reassign index sequentially during final print for stable, post-sort IDX.
if ((${#rows[@]} > 0)); then
  printf "%s\n" "${rows[@]}" | \
    awk -F'\t' -v OFS='\t' '
      function firstnum(s,    r){ if (match(s, /[0-9]+/)) return substr(s, RSTART, RLENGTH); else return 2147483647 }  # push "-" or non-numeric to end
      { print firstnum($1), $0 }
    ' | sort -t$'\t' -k1,1n -k2,2 | cut -f2- | \
    awk -F'\t' -v OFS='\t' -v csv="${csv_file:-}" -v remark_file="$remark_file" '
      BEGIN{ idx=0 }
      { 
        idx++; 
        # Table Output
        # Fields: 1=SLOT 2=ADDR 3=MODEL 4=IDS 5=CLASS 6=CGEN 7=CW 8=MGEN 9=MW 10=SPEED 11=NUMA 12=IOMMU 13=DEGRADE 14=STATUS
        cur_field=$6 "/" $7 $13
        max_field=$8 "/" $9
        printf "%-5s %-20s %-12s %-46s %-14s %-6s %-9s %-9s %-10s %-4s %-6s\n", \
          idx, $1, $2, $3, $4, $5, cur_field, max_field, $10, $11, $12
        
        # CSV Output
        if (csv != "" && csv != "--debug") {
             # Idx,Slot,PCI Address,Model,PCI IDs,Class,Gen(Current),Width(Current),Gen(Max),Width(Max),Speed,Numa,IOMMU,Status
             printf "\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\"\n", \
             idx, $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $14 >> csv
        }

        if ($14 == "BusLost") {
             printf "GPU %s in slot %s (%s, %s): %s %s\n", idx, $1, $2, $3, $14, ($13 != "" ? $13 : "") >> remark_file
        }
      }'
fi

if [[ -s "$remark_file" ]]; then
  echo
  echo "=== Remark: GPUs that appear to have fallen off the bus ==="
  cat "$remark_file"
fi

if [[ "$DEBUG" == "1" ]]; then
  echo -e "\n[DEBUG] First GPU chain (endpoint → root):" >&2
  p="$(readlink -f "/sys/bus/pci/devices/${gpu_addrs[0]}")"; while :; do b="$(basename "$p")"; echo "  $b"; n="$(readlink -f "$p/..")" || break; [[ "$n" == "$p" ]] && break; p="$n"; done >&2
fi
