#!/usr/bin/env bash
# =============================================================================
# disktest.sh — Comprehensive Disk Test Suite
# Modeled after GPU fulltest.sh patterns: discovery → health → perf → stress
# =============================================================================

set -euo pipefail

# ─── Color / formatting ──────────────────────────────────────────────────────
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

# ─── Defaults ─────────────────────────────────────────────────────────────────
MODE="full"           # quick | full | stress | health
TARGET_DEVS=()        # empty = all block devices
OUTPUT_JSON=false
BASELINE_FILE=""
SAVE_BASELINE=false
INTERACTIVE=true
INTERACTIVE_EXPLICIT=false
MODE_EXPLICIT=false
TARGETS_EXPLICIT=false
DRY_RUN=false         # show plan without running any I/O
FORCE=false           # bypass in-use / RAID safety checks
RUNTIME_SHORT=30      # seconds per fio job in quick mode
RUNTIME_FULL=60       # seconds per fio job in full mode
RUNTIME_STRESS=300    # seconds for stress test
LOG_DIR="/tmp/disktest_$(date +%Y%m%d_%H%M%S)"
REPORT_DIR=""
RESULTS=()
FAILED_TESTS=()
WARNED_TESTS=()
CURRENT_DEVICE=""
FIO_ENGINE="libaio"

# Per-device safety verdicts (populated by check_device_safety)
declare -A DEV_SAFE       # true | false
declare -A DEV_SAFE_MSG   # reason if unsafe
declare -A DEVICE_RESULT_LINES

# ─── Thresholds ───────────────────────────────────────────────────────────────
MIN_SEQ_READ_MB=200       # MB/s minimum sequential read
MIN_SEQ_WRITE_MB=100      # MB/s minimum sequential write
MIN_RAND_READ_IOPS=1000   # IOPS minimum random 4K read
MAX_LATENCY_US=5000       # µs max acceptable p99 latency
SMART_REALLOCATED_MAX=10  # max reallocated sectors before warning

# =============================================================================
# UTILITY FUNCTIONS
# =============================================================================

log()   { echo -e "${CYAN}[$(date +%H:%M:%S)]${RESET} $*"; }
append_device_result() {
    local level="$1"
    local message="$2"
    [[ -n "${CURRENT_DEVICE:-}" ]] || return 0

    local existing="${DEVICE_RESULT_LINES[$CURRENT_DEVICE]:-}"
    if [[ -n "$existing" ]]; then
        DEVICE_RESULT_LINES["$CURRENT_DEVICE"]="${existing}"$'\n'"${level}: ${message}"
    else
        DEVICE_RESULT_LINES["$CURRENT_DEVICE"]="${level}: ${message}"
    fi
}
pass()  { echo -e "${GREEN}[PASS]${RESET} $*"; RESULTS+=("PASS: $*"); append_device_result "PASS" "$*"; }
fail()  { echo -e "${RED}[FAIL]${RESET} $*"; RESULTS+=("FAIL: $*"); FAILED_TESTS+=("$*"); append_device_result "FAIL" "$*"; }
warn()  { echo -e "${YELLOW}[WARN]${RESET} $*"; RESULTS+=("WARN: $*"); WARNED_TESTS+=("$*"); append_device_result "WARN" "$*"; }
info()  { echo -e "       $*"; }
header(){ echo -e "\n${BOLD}${CYAN}━━━ $* ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"; }
die()   { echo -e "${RED}FATAL: $*${RESET}" >&2; exit 1; }

usage() {
    cat <<EOF
${BOLD}disktest.sh${RESET} — Comprehensive Disk Test Suite

${BOLD}USAGE:${RESET}
  ./disktest.sh [OPTIONS]

${BOLD}MODES:${RESET}
  --quick           SMART health + sequential I/O only (~3 min per disk)
  --full            All tests: health, sequential, random, latency (~15 min) [default]
  --stress          Extended endurance + thermal test (~30+ min)
  --health          SMART/NVMe health checks only (no I/O tests)
  --interactive     Prompt for mode/disk selection / confirmation in TTY mode [default]
  --non-interactive Disable prompts and run directly
  --dry-run         Show exactly what would run without touching any disk

${BOLD}TARGETING:${RESET}
  --device DEV      Test only this device (repeatable; accepts comma-separated list)
  --exclude DEV     Skip this device (repeatable)
  --force           Skip in-use / RAID / LVM safety checks (dangerous!)

${BOLD}OUTPUT:${RESET}
  --json            Machine-readable JSON summary to stdout
  --log-dir DIR     Directory for detailed fio/smartctl logs [default: /tmp/disktest_*]
  --save-baseline   Save results as baseline for future comparison
  --compare FILE    Compare results against a saved baseline

${BOLD}EXAMPLES:${RESET}
  sudo ./disktest.sh                            # guided interactive flow (default on TTY)
  sudo ./disktest.sh --full
  sudo ./disktest.sh --dry-run                      # preview plan, no I/O
  sudo ./disktest.sh --non-interactive --health --json
  sudo ./disktest.sh --quick --device /dev/nvme0n1
  sudo ./disktest.sh --full --device /dev/nvme0n1 --device /dev/nvme1n1
  sudo ./disktest.sh --stress --device /dev/sda --json
  sudo ./disktest.sh --full --save-baseline
  sudo ./disktest.sh --quick --compare /tmp/disktest_baseline.json
EOF
    exit 0
}

# =============================================================================
# ARGUMENT PARSING
# =============================================================================

EXCLUDE_DEVS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --quick)    MODE="quick"; MODE_EXPLICIT=true ;;
        --full)     MODE="full"; MODE_EXPLICIT=true ;;
        --stress)   MODE="stress"; MODE_EXPLICIT=true ;;
        --health)   MODE="health"; MODE_EXPLICIT=true ;;
        --interactive) INTERACTIVE=true; INTERACTIVE_EXPLICIT=true ;;
        --non-interactive) INTERACTIVE=false ;;
        --dry-run)  DRY_RUN=true ;;
        --force)    FORCE=true ;;
        --device)
            [[ $# -ge 2 ]] || die "--device requires an argument"
            TARGETS_EXPLICIT=true
            IFS=',' read -r -a _device_args <<< "$2"
            for _device in "${_device_args[@]}"; do
                [[ -n "$_device" ]] && TARGET_DEVS+=("$_device")
            done
            shift
            ;;
        --exclude)
            [[ $# -ge 2 ]] || die "--exclude requires an argument"
            EXCLUDE_DEVS+=("$2")
            shift
            ;;
        --json)     OUTPUT_JSON=true ;;
        --log-dir)
            [[ $# -ge 2 ]] || die "--log-dir requires an argument"
            LOG_DIR="$2"
            shift
            ;;
        --save-baseline) SAVE_BASELINE=true ;;
        --compare)
            [[ $# -ge 2 ]] || die "--compare requires an argument"
            BASELINE_FILE="$2"
            shift
            ;;
        --help|-h)  usage ;;
        *) die "Unknown option: $1" ;;
    esac
    shift
done

# =============================================================================
# PREREQUISITES
# =============================================================================

check_prereqs() {
    header "Checking Prerequisites"

    # ── Root check ────────────────────────────────────────────────────────────
    if [[ $EUID -ne 0 ]]; then
        warn "Not running as root — SMART data and raw device tests may be limited"
        warn "Re-run with: sudo ./disktest.sh"
    fi

    # ── Detect package manager ────────────────────────────────────────────────
    local PKG_MGR=""
    local PKG_UPDATE=""
    if command -v apt-get &>/dev/null; then
        PKG_MGR="apt-get install -y"
        PKG_UPDATE="apt-get update -qq"
    elif command -v dnf &>/dev/null; then
        PKG_MGR="dnf install -y"
        PKG_UPDATE="true"
    elif command -v yum &>/dev/null; then
        PKG_MGR="yum install -y"
        PKG_UPDATE="true"
    elif command -v zypper &>/dev/null; then
        PKG_MGR="zypper install -y"
        PKG_UPDATE="true"
    elif command -v pacman &>/dev/null; then
        PKG_MGR="pacman -S --noconfirm"
        PKG_UPDATE="pacman -Sy"
    else
        warn "No supported package manager found — cannot auto-install dependencies"
        PKG_MGR=""
    fi

    # ── Package name mappings per distro ──────────────────────────────────────
    # Format: "command:apt_pkg:dnf_pkg:pacman_pkg"
    # Required tools
    declare -A REQUIRED=(
        [fio]="fio:fio:fio"
        [smartctl]="smartmontools:smartmontools:smartmontools"
        [lsblk]="util-linux:util-linux:util-linux"
        [blockdev]="util-linux:util-linux:util-linux"
        [python3]="python3:python3:python3"
    )
    # Optional tools (degraded mode if missing)
    declare -A OPTIONAL=(
        [nvme]="nvme-cli:nvme-cli:nvme-cli"
        [ioping]="ioping:ioping:ioping"
        [lspci]="pciutils:pciutils:pciutils"
    )

    _pkg_name() {
        # Extract package name for current package manager
        local entry="$1"
        local parts
        IFS=':' read -ra parts <<< "$entry"
        if command -v apt-get &>/dev/null;   then echo "${parts[0]}";
        elif command -v dnf &>/dev/null || command -v yum &>/dev/null; then echo "${parts[1]}";
        elif command -v pacman &>/dev/null;  then echo "${parts[2]}";
        else echo "${parts[0]}"; fi
    }

    _try_install() {
        local pkg="$1"
        if [[ -z "$PKG_MGR" ]]; then
            warn "Cannot install '$pkg' — no package manager available"
            return 1
        fi
        if [[ $EUID -ne 0 ]]; then
            warn "Cannot install '$pkg' — re-run as root to enable auto-install"
            return 1
        fi
        log "Installing '$pkg'..."
        if [[ -n "$PKG_UPDATE" ]] && ! $PKG_UPDATE_DONE; then
            log "Updating package index..."
            eval "$PKG_UPDATE" > /dev/null 2>&1 || true
            PKG_UPDATE_DONE=true
        fi
        if eval "$PKG_MGR $pkg" > /dev/null 2>&1; then
            pass "Installed: $pkg"
            return 0
        else
            fail "Failed to install: $pkg"
            return 1
        fi
    }

    PKG_UPDATE_DONE=false

    # ── Check & install required tools ────────────────────────────────────────
    local any_missing=false
    for cmd in "${!REQUIRED[@]}"; do
        if command -v "$cmd" &>/dev/null; then
            info "$(command -v "$cmd")  ✓  ($cmd)"
        else
            warn "$cmd not found"
            local pkg
            pkg=$(_pkg_name "${REQUIRED[$cmd]}")
            if _try_install "$pkg"; then
                # Verify it's now available
                if ! command -v "$cmd" &>/dev/null; then
                    fail "$cmd still not found after installing $pkg"
                    any_missing=true
                fi
            else
                any_missing=true
            fi
        fi
    done

    $any_missing && die "Required dependencies could not be satisfied — aborting"

    # ── Check & install optional tools ────────────────────────────────────────
    for cmd in "${!OPTIONAL[@]}"; do
        if command -v "$cmd" &>/dev/null; then
            info "$(command -v "$cmd")  ✓  ($cmd)"
        else
            warn "$cmd not found (optional)"
            local pkg
            pkg=$(_pkg_name "${OPTIONAL[$cmd]}")
            _try_install "$pkg" || true   # non-fatal
        fi
    done

    # ── Final feature flags based on what's available ─────────────────────────
    HAS_NVME=$(command -v nvme &>/dev/null && echo true || echo false)
    HAS_IOPING=$(command -v ioping &>/dev/null && echo true || echo false)
    HAS_LSPCI=$(command -v lspci &>/dev/null && echo true || echo false)

    $HAS_NVME   || warn "nvme-cli unavailable — NVMe-specific health checks disabled"
    $HAS_IOPING || info "ioping unavailable — latency checks will use fio only"
    $HAS_LSPCI  || info "lspci unavailable — PCIe topology info will be skipped"

    # Select best fio ioengine available on this host
    local fio_engines
    fio_engines=$(fio --enghelp 2>/dev/null || true)
    if echo "$fio_engines" | grep -qw "io_uring"; then
        FIO_ENGINE="io_uring"
    elif echo "$fio_engines" | grep -qw "libaio"; then
        FIO_ENGINE="libaio"
    elif echo "$fio_engines" | grep -qw "psync"; then
        FIO_ENGINE="psync"
        warn "fio 'io_uring/libaio' not available — falling back to psync engine"
    else
        FIO_ENGINE="sync"
        warn "fio async ioengines unavailable — falling back to sync engine"
    fi
    log "fio ioengine selected: $FIO_ENGINE"

    mkdir -p "$LOG_DIR"
    REPORT_DIR="$LOG_DIR/reports"
    mkdir -p "$REPORT_DIR"
    log "Log directory: $LOG_DIR"
    log "Per-disk reports: $REPORT_DIR"
}

# =============================================================================
# DEVICE DISCOVERY
# =============================================================================

declare -A DEV_TYPE   # ssd | hdd | nvme | unknown
declare -A DEV_SIZE   # human-readable
declare -A DEV_MODEL

canonicalize_device() {
    local dev="$1"
    local resolved
    resolved=$(readlink -f "$dev" 2>/dev/null || true)
    if [[ -n "$resolved" ]]; then
        printf '%s\n' "$resolved"
    else
        printf '%s\n' "$dev"
    fi
}

discover_devices() {
    header "Device Discovery"

    local devices=()
    local -A seen=()

    if [[ ${#TARGET_DEVS[@]} -gt 0 ]]; then
        for dev in "${TARGET_DEVS[@]}"; do
            [[ -b "$dev" ]] || die "Device not found: $dev"
            local canon
            canon=$(canonicalize_device "$dev")
            [[ -b "$canon" ]] || die "Resolved device not found: $canon (from $dev)"
            [[ -n "${seen[$canon]:-}" ]] && continue
            seen["$canon"]=1
            devices+=("$canon")
        done
    else
        # Enumerate non-partition block devices
        while IFS= read -r dev; do
            local candidate
            candidate=$(canonicalize_device "/dev/$dev")
            [[ -n "${seen[$candidate]:-}" ]] && continue
            seen["$candidate"]=1
            devices+=("$candidate")
        done < <(lsblk -d -n -o NAME,TYPE | awk '$2=="disk"{print $1}')
    fi

    if [[ ${#EXCLUDE_DEVS[@]} -gt 0 ]]; then
        local filtered=()
        local -a canon_excludes=()
        for excl in "${EXCLUDE_DEVS[@]}"; do
            canon_excludes+=("$(canonicalize_device "$excl")")
        done
        for dev in "${devices[@]}"; do
            local skip=false
            for excl in "${canon_excludes[@]}"; do
                [[ "$dev" == "$excl" ]] && skip=true && break
            done
            $skip || filtered+=("$dev")
        done
        devices=("${filtered[@]}")
    fi

    [[ ${#devices[@]} -eq 0 ]] && die "No block devices found"

    log "Found ${#devices[@]} disk(s):"
    for dev in "${devices[@]}"; do
        local name type size model rotational
        name=$(basename "$dev")
        size=$(lsblk -d -n -o SIZE "$dev" 2>/dev/null || echo "?")
        model=$(lsblk -d -n -o MODEL "$dev" 2>/dev/null | xargs || echo "unknown")
        rotational=$(cat "/sys/block/${name}/queue/rotational" 2>/dev/null || echo "?")

        if [[ "$dev" == *nvme* ]]; then
            type="nvme"
        elif [[ "$rotational" == "0" ]]; then
            type="ssd"
        elif [[ "$rotational" == "1" ]]; then
            type="hdd"
        else
            type="unknown"
        fi

        DEV_TYPE["$dev"]="$type"
        DEV_SIZE["$dev"]="$size"
        DEV_MODEL["$dev"]="$model"

        info "  ${BOLD}$dev${RESET} [$type] $size — $model"
    done

    DEVICES=("${devices[@]}")
}

normalize_interactive_mode() {
    $INTERACTIVE || return 0

    if [[ ! -t 0 || ! -t 1 ]]; then
        if $INTERACTIVE_EXPLICIT; then
            die "--interactive requires a TTY"
        fi
        INTERACTIVE=false
    fi
}

interactive_select_mode() {
    $INTERACTIVE || return 0
    $MODE_EXPLICIT && return 0

    header "Interactive Mode Selection"
    if [[ $EUID -ne 0 ]]; then
        warn "Raw fio I/O tests require sudo/root (quick/full/stress)."
        info "  Health mode can run without root, but SMART visibility may still be limited."
    fi
    info "  [1] health  — SMART / NVMe health only"
    info "  [2] quick   — health + sequential read/write"
    info "  [3] full    — standard validation suite"
    info "  [4] stress  — full suite + sustained stress"
    info "Press Enter to accept the default: full. Type 'q' to cancel."

    while true; do
        local reply
        printf "Mode [3]: "
        read -r reply || die "Interactive mode selection cancelled"

        case "${reply,,}" in
            ""|3|full)
                MODE="full"
                ;;
            1|health)
                MODE="health"
                ;;
            2|quick)
                MODE="quick"
                ;;
            4|stress)
                MODE="stress"
                ;;
            q|quit)
                die "Interactive mode selection cancelled"
                ;;
            *)
                warn "Invalid mode selection: ${reply:-<empty>}"
                continue
                ;;
        esac

        if [[ $EUID -ne 0 && "$MODE" != "health" ]]; then
            warn "Selected mode '$MODE' needs raw device access."
            info "  Re-run with: sudo ./test/disktest.sh --$MODE"
        fi

        log "Interactive mode: $MODE"
        return 0
    done
}

warn_noninteractive_permissions() {
    $INTERACTIVE && return 0
    [[ $EUID -eq 0 ]] && return 0
    [[ "$MODE" == "health" ]] && return 0

    warn "Non-interactive run in '$MODE' mode without root/sudo."
    warn "Raw fio I/O tests require read+write access to block devices."
    info "  Re-run with: sudo ./test/disktest.sh --$MODE --non-interactive"
}

interactive_select_devices() {
    $INTERACTIVE || return 0
    $TARGETS_EXPLICIT && return 0
    [[ ${#DEVICES[@]} -gt 0 ]] || return 0

    header "Interactive Disk Selection"

    local total=${#DEVICES[@]}
    local current=0
    local menu_lines=$(( total + 4 ))
    local redrawn=false
    local status_message="All disks start selected."
    local -a selected_flags=()
    local -a selected=()
    local i

    for ((i=0; i<total; i++)); do
        selected_flags[i]=1
    done

    _interactive_disk_cleanup() {
        printf '\033[?25h'
    }

    _interactive_disk_selected_count() {
        local count=0
        local idx
        for ((idx=0; idx<total; idx++)); do
            count=$(( count + selected_flags[idx] ))
        done
        echo "$count"
    }

    _interactive_disk_render() {
        local idx marker cursor selected_count
        selected_count=$(_interactive_disk_selected_count)

        if $redrawn; then
            printf '\033[%dA' "$menu_lines"
        fi

        printf '\r\033[2KUse ↑/↓ to move, Space to check/uncheck, Enter to confirm.\n'
        printf '\r\033[2KPress a to toggle all disks, q to cancel.\n'
        printf '\r\033[2KSelected: %d of %d\n' "$selected_count" "$total"
        printf '\r\033[2K%s\n' "$status_message"

        for ((idx=0; idx<total; idx++)); do
            if (( selected_flags[idx] )); then
                marker='x'
            else
                marker=' '
            fi

            if (( idx == current )); then
                cursor='>'
            else
                cursor=' '
            fi

            printf '\r\033[2K%s [%s] [%d] %s [%s] %s — %s\n' \
                "$cursor" "$marker" "$((idx+1))" "${DEVICES[idx]}" \
                "${DEV_TYPE[${DEVICES[idx]}]}" "${DEV_SIZE[${DEVICES[idx]}]}" "${DEV_MODEL[${DEVICES[idx]}]}"
        done

        redrawn=true
    }

    trap '_interactive_disk_cleanup' EXIT
    trap '_interactive_disk_cleanup; exit 130' INT
    trap '_interactive_disk_cleanup; exit 143' TERM
    printf '\033[?25l'

    while true; do
        _interactive_disk_render

        local key=""
        local key2=""
        local key3=""
        IFS= read -rsn1 key || { _interactive_disk_cleanup; trap - EXIT INT TERM; die "Interactive selection cancelled"; }

        case "$key" in
            "")
                selected=()
                for ((i=0; i<total; i++)); do
                    if (( selected_flags[i] )); then
                        selected+=("${DEVICES[i]}")
                    fi
                done

                if [[ ${#selected[@]} -eq 0 ]]; then
                    status_message="Select at least one disk before continuing."
                    continue
                fi

                DEVICES=("${selected[@]}")
                _interactive_disk_cleanup
                trap - EXIT INT TERM
                log "Interactive selection: ${#DEVICES[@]} disk(s)"
                for dev in "${DEVICES[@]}"; do
                    info "  ${BOLD}$dev${RESET} [${DEV_TYPE[$dev]}] ${DEV_SIZE[$dev]} — ${DEV_MODEL[$dev]}"
                done
                return 0
                ;;
            " ")
                if (( selected_flags[current] )); then
                    selected_flags[current]=0
                else
                    selected_flags[current]=1
                fi
                status_message="Toggled ${DEVICES[current]}"
                ;;
            [Aa])
                local selected_count
                selected_count=$(_interactive_disk_selected_count)
                if (( selected_count == total )); then
                    for ((i=0; i<total; i++)); do selected_flags[i]=0; done
                    status_message="Deselected all disks."
                else
                    for ((i=0; i<total; i++)); do selected_flags[i]=1; done
                    status_message="Selected all disks."
                fi
                ;;
            [Qq])
                _interactive_disk_cleanup
                trap - EXIT INT TERM
                die "Interactive selection cancelled"
                ;;
            $'\x1b')
                read -rsn1 -t 0.1 key2 || true
                if [[ "$key2" == "[" ]]; then
                    read -rsn1 -t 0.1 key3 || true
                    case "$key3" in
                        A)
                            current=$(( (current - 1 + total) % total ))
                            status_message="Focused ${DEVICES[current]}"
                            ;;
                        B)
                            current=$(( (current + 1) % total ))
                            status_message="Focused ${DEVICES[current]}"
                            ;;
                    esac
                fi
                ;;
        esac
    done
}

# =============================================================================
# #2 — DEVICE SAFETY CHECK
# Detects mounted partitions, RAID members, LVM PVs, ZFS vdevs
# Populates DEV_SAFE[] and DEV_SAFE_MSG[] for every device
# =============================================================================

check_device_safety() {
    header "Safety Checks"

    local any_unsafe=false

    for dev in "${DEVICES[@]}"; do
        CURRENT_DEVICE="$dev"
        local safe=true
        local reasons=()
        local name
        local real_dev
        real_dev=$(canonicalize_device "$dev")
        name=$(basename "$real_dev")

        # ── 1. Mounted partitions (direct or child) ───────────────────────────
        local mounts
        mounts=$(lsblk -n -o MOUNTPOINT "$real_dev" 2>/dev/null | grep -v '^$' || true)
        if [[ -n "$mounts" ]]; then
            safe=false
            # Flag root/boot specially
            if echo "$mounts" | grep -qE '^/$|^/boot'; then
                reasons+=("has MOUNTED ROOT/BOOT partition — raw I/O would corrupt live system!")
            else
                local mlist
                mlist=$(echo "$mounts" | tr '\n' ' ' | xargs)
                reasons+=("has mounted partitions: $mlist")
            fi
        fi

        # ── 1b. Storage-stack / multi-device filesystem signatures ────────────
        local fstypes
        fstypes=$(lsblk -n -o FSTYPE "$real_dev" 2>/dev/null \
            | grep -Eio '^(zfs_member|linux_raid_member|LVM2_member|crypto_LUKS|bcache|btrfs)$' \
            | sort -u | tr '\n' ' ' | xargs || true)
        if [[ -n "$fstypes" ]]; then
            safe=false
            reasons+=("contains protected filesystem/stack signature(s): $fstypes")
        fi

        # ── 2. mdadm RAID member ──────────────────────────────────────────────
        local md_array=""
        local slave_path slave_name
        for slave_path in /sys/block/md*/slaves/*; do
            [[ -e "$slave_path" ]] || continue
            slave_name=$(basename "$slave_path")
            if [[ "$slave_name" == "$name" || "$slave_name" =~ ^${name}p?[0-9]+$ ]]; then
                md_array=$(basename "$(dirname "$(dirname "$slave_path")")")
                break
            fi
        done
        if [[ -n "$md_array" ]]; then
            safe=false
            reasons+=("is member of software RAID: $md_array")
        elif [[ -f /proc/mdstat ]] && grep -Eq "(^|[^[:alnum:]_])${name}(p?[0-9]+)?(\[[0-9]+\])?([^[:alnum:]_]|$)" /proc/mdstat 2>/dev/null; then
            safe=false
            reasons+=("is member of software RAID: md array")
        fi

        # ── 3. LVM Physical Volume ────────────────────────────────────────────
        if command -v pvs &>/dev/null; then
            local pv_match=false
            local vg=""
            local pv_path pv_vg pv_real
            while read -r pv_path pv_vg _; do
                [[ -n "$pv_path" ]] || continue
                pv_real=$(canonicalize_device "$pv_path")
                if [[ "$pv_real" == "$real_dev" || "$pv_real" =~ ^${real_dev}p?[0-9]+$ ]]; then
                    pv_match=true
                    vg="${pv_vg:-unknown VG}"
                    break
                fi
            done < <(pvs --noheadings -o pv_name,vg_name 2>/dev/null || true)
            if $pv_match || pvs "$real_dev" &>/dev/null 2>&1; then
                safe=false
                [[ -z "$vg" ]] && vg=$(pvs --noheadings -o vg_name "$real_dev" 2>/dev/null | xargs || echo "unknown VG")
                reasons+=("is an LVM Physical Volume (VG: $vg)")
            fi
        else
            # Fallback: check for LVM signature via lsblk TYPE
            if lsblk -n -o TYPE "$real_dev" 2>/dev/null | grep -qw "lvm"; then
                safe=false
                reasons+=("appears to be an LVM PV (pvs not available for details)")
            fi
        fi

        # ── 4. ZFS vdev ───────────────────────────────────────────────────────
        if command -v zpool &>/dev/null; then
            local zp=""
            local cur_pool="" zline ztok zreal
            while IFS= read -r zline; do
                if [[ "$zline" =~ ^[[:space:]]*pool:[[:space:]]*([^[:space:]]+) ]]; then
                    cur_pool="${BASH_REMATCH[1]}"
                    continue
                fi
                read -r ztok _ <<< "$zline" || true
                [[ -n "$ztok" ]] || continue
                if [[ "$ztok" == /dev/* ]]; then
                    zreal=$(canonicalize_device "$ztok")
                    if [[ "$zreal" == "$real_dev" || "$zreal" =~ ^${real_dev}p?[0-9]+$ ]]; then
                        zp="${cur_pool:-unknown pool}"
                        break
                    fi
                elif [[ "$ztok" == "$name" || "$ztok" =~ ^${name}p?[0-9]+$ ]]; then
                    zp="${cur_pool:-unknown pool}"
                    break
                fi
            done < <(zpool status -P 2>/dev/null || zpool status 2>/dev/null || true)
            if [[ -n "$zp" ]]; then
                safe=false
                reasons+=("is a ZFS vdev in pool: $zp")
            fi
        fi

        # ── 5. Device is currently open by another process ───────────────────
        if command -v lsof &>/dev/null; then
            local openers
            openers=$(lsof "$dev" 2>/dev/null | awk 'NR>1 {print $1}' | sort -u | head -3 || true)
            if [[ -n "$openers" ]]; then
                # Warn but don't block — kernel itself opens block devs
                warn "$dev — currently open by: $openers"
            fi
        fi

        # ── 6. Raw device read/write permission for fio I/O paths ────────────
        if [[ "$MODE" != "health" ]]; then
            if [[ ! -r "$dev" || ! -w "$dev" ]]; then
                safe=false
                reasons+=("insufficient raw device permissions (need read+write on $dev; try sudo)")
            fi
        fi

        # ── Record verdict ────────────────────────────────────────────────────
        if $safe; then
            DEV_SAFE["$dev"]=true
            DEV_SAFE_MSG["$dev"]=""
            pass "$dev — safety check: clear for raw I/O"
        else
            DEV_SAFE["$dev"]=false
            DEV_SAFE_MSG["$dev"]="${reasons[*]}"
            any_unsafe=true
            local msg
            msg=$(IFS='; '; echo "${reasons[*]}")

            if $FORCE; then
                warn "$dev — UNSAFE but --force specified: $msg"
                warn "$dev — Proceeding with raw I/O — DATA LOSS POSSIBLE"
                DEV_SAFE["$dev"]=true   # override
            else
                fail "$dev — UNSAFE for raw I/O: $msg"
                warn "$dev — Raw I/O tests will be SKIPPED (use --force to override)"
            fi
        fi
    done

    CURRENT_DEVICE=""

    if $any_unsafe && ! $FORCE; then
        echo ""
        echo -e "${YELLOW}${BOLD}NOTE:${RESET} Unsafe devices will have raw I/O tests skipped."
        echo -e "      SMART/health checks will still run."
        echo -e "      Use ${BOLD}--force${RESET} to override (dangerous on live systems)."
    fi
}

# =============================================================================
# #4 — RUNTIME ESTIMATE
# Print a time estimate before any I/O begins
# =============================================================================

print_runtime_estimate() {
    header "Test Plan & Time Estimate"

    local safe_devs=0
    for dev in "${DEVICES[@]}"; do
        ${DEV_SAFE[$dev]:-false} && (( safe_devs++ )) || true
    done
    local total_devs=${#DEVICES[@]}

    # Seconds per device by mode
    local secs_per_dev=0
    case "$MODE" in
        health) secs_per_dev=10 ;;
        quick)  secs_per_dev=$(( RUNTIME_SHORT * 2 + 15 )) ;;
        full)   secs_per_dev=$(( RUNTIME_FULL * 8 + 60 )) ;;
        stress) secs_per_dev=$(( RUNTIME_STRESS * 3 + RUNTIME_FULL * 8 + 60 )) ;;
    esac

    # Parallel test extra time
    local parallel_secs=0
    if [[ "$MODE" != "health" && "$MODE" != "quick" && $safe_devs -gt 1 ]]; then
        parallel_secs=$RUNTIME_FULL
    fi

    local total_secs=$(( secs_per_dev * safe_devs + parallel_secs ))
    local total_mins=$(( total_secs / 60 ))
    local total_secs_rem=$(( total_secs % 60 ))

    echo -e "  Mode:            ${BOLD}$MODE${RESET}"
    echo -e "  Total devices:   $total_devs  (${safe_devs} safe for I/O)"
    echo -e "  Tests per disk:"

    case "$MODE" in
        health)
            echo    "    • SMART / NVMe health"
            ;;
        quick)
            echo    "    • SMART / NVMe health"
            echo    "    • Sequential read + write  (${RUNTIME_SHORT}s each)"
            ;;
        full)
            echo    "    • SMART / NVMe health"
            echo    "    • Sequential read + write  (${RUNTIME_FULL}s each)"
            echo    "    • Random 4K read  ×4 queue depths  (${RUNTIME_FULL}s each)"
            echo    "    • Random 4K mixed 70/30  (${RUNTIME_FULL}s)"
            echo    "    • QD1 latency profile  (${RUNTIME_FULL}s)"
            echo    "    • Filesystem fsync latency  (30s)"
            [[ $safe_devs -gt 1 ]] && echo "    • Multi-disk parallel  (${RUNTIME_FULL}s)"
            ;;
        stress)
            echo    "    • SMART / NVMe health"
            echo    "    • Sequential read + write  (${RUNTIME_FULL}s each)"
            echo    "    • Random 4K  ×4 QD + mixed  (${RUNTIME_FULL}s each)"
            echo    "    • QD1 latency profile  (${RUNTIME_FULL}s)"
            echo    "    • Filesystem fsync latency  (30s)"
            echo    "    • Stress: sustained write  (${RUNTIME_STRESS}s)"
            echo    "    • Stress: mixed load  (${RUNTIME_STRESS}s)"
            [[ $safe_devs -gt 1 ]] && echo "    • Multi-disk parallel  (${RUNTIME_FULL}s)"
            ;;
    esac

    echo ""
    if [[ $total_mins -gt 0 ]]; then
        echo -e "  ${BOLD}Estimated time:  ~${total_mins}m ${total_secs_rem}s${RESET}"
    else
        echo -e "  ${BOLD}Estimated time:  ~${total_secs}s${RESET}"
    fi
    echo -e "  Log directory:   ${CYAN}$LOG_DIR${RESET}"

    if $DRY_RUN; then
        echo ""
        echo -e "${YELLOW}${BOLD}DRY RUN — no I/O will be performed. Exiting.${RESET}"
        exit 0
    fi

    # Give user 3 seconds to abort on full/stress runs against multiple disks
    if ! $INTERACTIVE && [[ "$MODE" != "health" && $safe_devs -gt 1 && $total_mins -gt 5 ]]; then
        echo ""
        echo -ne "${YELLOW}Starting in 3 seconds — Ctrl+C to abort...${RESET}"
        sleep 1; echo -ne " 2..."
        sleep 1; echo -ne " 1..."
        sleep 1; echo ""
    fi
}

interactive_confirm_run() {
    $INTERACTIVE || return 0

    echo ""
    printf "Proceed with %s disk(s) in %s mode? [y/N]: " "${#DEVICES[@]}" "$MODE"
    local reply
    read -r reply || die "Interactive confirmation cancelled"
    case "${reply,,}" in
        y|yes) ;;
        *) die "Run cancelled by user" ;;
    esac
}

# =============================================================================
# #6 — I/O SCHEDULER ADVISOR
# Recommends and optionally applies optimal scheduler per device type
# =============================================================================

advise_schedulers() {
    local apply_changes="${1:-false}"
    header "I/O Scheduler Recommendations"

    local changed=false

    for dev in "${DEVICES[@]}"; do
        CURRENT_DEVICE="$dev"
        local name
        name=$(basename "$dev")
        local type="${DEV_TYPE[$dev]:-unknown}"
        local sched_file="/sys/block/${name}/queue/scheduler"

        if [[ ! -f "$sched_file" ]]; then
            info "  $dev — scheduler sysfs not available"
            continue
        fi

        local current_raw
        current_raw=$(cat "$sched_file" 2>/dev/null || echo "unknown")
        # Extract active scheduler (wrapped in [brackets])
        local current
        current=$(echo "$current_raw" | grep -oP '\[\K[^\]]+' || echo "$current_raw")
        local available
        available=$(echo "$current_raw" | tr -d '[]' | xargs)

        # Determine optimal scheduler
        local optimal reason
        case "$type" in
            nvme)
                optimal="none"
                reason="NVMe has internal command queuing; kernel scheduler adds overhead"
                # mq-deadline is acceptable fallback
                if ! echo "$available" | grep -qw "none"; then
                    optimal="mq-deadline"
                    reason="'none' unavailable; mq-deadline is best for NVMe on this kernel"
                fi
                ;;
            ssd)
                optimal="mq-deadline"
                reason="low-latency deadline prevents starvation on SSD"
                if echo "$available" | grep -qw "none"; then
                    optimal="none"
                    reason="SSD with 'none' available avoids scheduler overhead entirely"
                fi
                ;;
            hdd)
                optimal="bfq"
                reason="BFQ provides fair bandwidth allocation for spinning media"
                if ! echo "$available" | grep -qw "bfq"; then
                    optimal="mq-deadline"
                    reason="BFQ unavailable; mq-deadline is best available for HDD"
                fi
                ;;
            *)
                optimal="mq-deadline"
                reason="unknown device type; mq-deadline is safe default"
                ;;
        esac

        if [[ "$current" == "$optimal" ]]; then
            pass "$dev [$type] — scheduler '$current' is optimal"
        else
            warn "$dev [$type] — scheduler '$current' → recommend '$optimal' ($reason)"
            warn "$dev — Available: $available"

            if [[ "$apply_changes" == "true" && $EUID -eq 0 && "$DRY_RUN" == "false" && "$MODE" != "health" ]] \
                && ${DEV_SAFE[$dev]:-false} \
                && echo "$available" | grep -qw "$optimal"; then
                echo "$optimal" > "$sched_file" 2>/dev/null && {
                    info "  Applied '$optimal' to $dev"
                    changed=true
                } || warn "  Failed to apply '$optimal' to $dev"
            else
                info "  To apply: echo '$optimal' | sudo tee $sched_file"
            fi
        fi
    done

    CURRENT_DEVICE=""

    $changed && info "Scheduler changes are runtime-only and will reset on reboot."
    info "To persist, add udev rules or configure in /etc/udev/rules.d/"
}

# =============================================================================
# #12 — PER-TEST TIMEOUT WRAPPER
# Wraps fio calls so a hung/dying drive can't stall the entire test suite
# =============================================================================

TIMEOUT_SECS=0   # set per-test before calling run_fio_safe
FIO_BW_READ=0
FIO_BW_WRITE=0
FIO_IOPS_READ=0
FIO_IOPS_WRITE=0
FIO_LAT_P99_US=0
FIO_LAST_ERROR=""

run_fio_safe() {
    # Identical signature to run_fio but respects TIMEOUT_SECS
    # Falls back to zeroed results on timeout rather than hanging
    local dev="$1"; shift
    local label="$1"; shift
    local timeout_val=$(( TIMEOUT_SECS > 0 ? TIMEOUT_SECS : 120 ))

    local rc=0
    FIO_TIMEOUT="$timeout_val" run_fio "$dev" "$label" "$@" || rc=$?

    if [[ "$rc" -eq 124 || "$rc" -eq 137 ]]; then
        warn "$dev — fio job '$label' timed out after ${timeout_val}s (drive may be degraded)"
        FIO_BW_READ=0; FIO_BW_WRITE=0
        FIO_IOPS_READ=0; FIO_IOPS_WRITE=0
        FIO_LAT_P99_US=0
        return 1
    elif [[ "$rc" -ne 0 ]]; then
        local detail=""
        [[ -n "${FIO_LAST_ERROR:-}" ]] && detail=": ${FIO_LAST_ERROR}"
        warn "$dev — fio job '$label' exited with code $rc${detail}; recording zeroed metrics"
        FIO_BW_READ=0; FIO_BW_WRITE=0
        FIO_IOPS_READ=0; FIO_IOPS_WRITE=0
        FIO_LAT_P99_US=0
        return "$rc"
    fi
}

# =============================================================================
# SMART / HEALTH CHECKS
# =============================================================================

get_smart_temperature() {
    local dev="$1"
    local smartlog="${2:-}"
    local temp=""

    # Prefer smartctl JSON output (clean across ATA, SCSI, and NVMe)
    if command -v smartctl &>/dev/null; then
        temp=$(smartctl -j -A "$dev" 2>/dev/null | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
val = None
if isinstance(d.get('temperature'), dict):
    val = d['temperature'].get('current')
if val is None and isinstance(d.get('nvme_smart_health_information_log'), dict):
    val = d['nvme_smart_health_information_log'].get('temperature')
if isinstance(val, (int, float)) and -20 <= val <= 150:
    print(int(round(val)))
" 2>/dev/null || true)
    fi

    if [[ -n "$temp" ]]; then
        printf '%s\n' "$temp"
        return 0
    fi

    # Text fallback: NVMe/SCSI "Temperature: NN Celsius" or ATA column 10 raw value
    local raw_text=""
    if [[ -n "$smartlog" && -f "$smartlog" ]]; then
        raw_text=$(cat "$smartlog" 2>/dev/null || true)
    elif command -v smartctl &>/dev/null; then
        raw_text=$(smartctl -A "$dev" 2>/dev/null || true)
    fi

    if [[ -n "$raw_text" ]]; then
        temp=$(printf '%s\n' "$raw_text" | awk '
            /^[[:space:]]*Temperature:[[:space:]]*[0-9]+/ {
                for (i = 2; i <= NF; i++) {
                    if ($i ~ /^[0-9]+$/) { print $i; exit }
                }
            }
            /Temperature_Celsius|Airflow_Temperature_Cel/ {
                if (NF >= 10) {
                    val = $10
                    sub(/[^0-9].*/, "", val)
                    if (val ~ /^[0-9]+$/) { print val; exit }
                }
            }
        ' || true)
    fi

    if [[ "$temp" =~ ^[0-9]+$ ]] && (( temp <= 150 )); then
        printf '%s\n' "$temp"
    fi
}

check_smart() {
    local dev="$1"
    local devname
    devname=$(basename "$dev")
    local type="${DEV_TYPE[$dev]:-unknown}"

    log "SMART health: $dev"

    # ── Overall SMART status ──────────────────────────────────────────────
    local smart_status
    smart_status=$(smartctl -H "$dev" 2>/dev/null | grep -i "overall-health\|result:" || true)

    if echo "$smart_status" | grep -qi "PASSED\|OK"; then
        pass "$dev — SMART overall health: PASSED"
    elif echo "$smart_status" | grep -qi "FAILED"; then
        fail "$dev — SMART overall health: FAILED — drive may be failing!"
    else
        warn "$dev — SMART status unclear (may need root or supported device)"
    fi

    # ── Key SMART attributes ──────────────────────────────────────────────
    local smartlog="$LOG_DIR/smart_${devname}.txt"
    smartctl -a "$dev" > "$smartlog" 2>&1 || true

    # Reallocated sectors
    local realloc
    realloc=$(grep -i "Reallocated_Sector_Ct\|Reallocated Sectors" "$smartlog" 2>/dev/null \
        | awk '{print $NF}' | head -1 || echo "0")
    realloc=$(echo "$realloc" | tr -cd '0-9')
    realloc=${realloc:-0}

    if [[ "$realloc" -gt "$SMART_REALLOCATED_MAX" ]]; then
        warn "$dev — Reallocated sectors: $realloc (threshold: $SMART_REALLOCATED_MAX)"
    elif [[ "$realloc" -gt 0 ]]; then
        warn "$dev — Reallocated sectors: $realloc (non-zero, monitor closely)"
    else
        pass "$dev — Reallocated sectors: 0"
    fi

    # Pending / uncorrectable
    for attr in "Current_Pending_Sector" "Offline_Uncorrectable"; do
        local val
        val=$(grep "$attr" "$smartlog" 2>/dev/null | awk '{print $NF}' | head -1 | tr -cd '0-9' || echo "0")
        val=${val:-0}
        if [[ "$val" -gt 0 ]]; then
            fail "$dev — $attr: $val — immediate attention required!"
        fi
    done

    # Temperature
    local temp
    temp=$(get_smart_temperature "$dev" "$smartlog")
    if [[ -n "$temp" ]]; then
        if [[ "$temp" -gt 70 ]]; then
            warn "$dev — Temperature: ${temp}°C (HIGH)"
        elif [[ "$temp" -gt 55 ]]; then
            warn "$dev — Temperature: ${temp}°C (elevated)"
        else
            pass "$dev — Temperature: ${temp}°C"
        fi
    fi

    # ── NVMe-specific ─────────────────────────────────────────────────────
    if [[ "$type" == "nvme" ]] && ${HAS_NVME:-false}; then
        local nvmelog="$LOG_DIR/nvme_${devname}.txt"
        nvme smart-log "$dev" > "$nvmelog" 2>&1 || true

        local wear
        wear=$(grep "percentage_used\|Percentage Used" "$nvmelog" 2>/dev/null \
            | grep -oP '\d+' | head -1 || echo "")
        if [[ -n "$wear" ]]; then
            if [[ "$wear" -gt 90 ]]; then
                fail "$dev — NVMe wear: ${wear}% (drive near end of life!)"
            elif [[ "$wear" -gt 70 ]]; then
                warn "$dev — NVMe wear: ${wear}%"
            else
                pass "$dev — NVMe wear: ${wear}%"
            fi
        fi

        local spare
        spare=$(grep "available_spare\b\|Available Spare:" "$nvmelog" 2>/dev/null \
            | grep -oP '\d+' | head -1 || echo "")
        if [[ -n "$spare" ]]; then
            if [[ "$spare" -lt 10 ]]; then
                fail "$dev — NVMe available spare: ${spare}%"
            else
                pass "$dev — NVMe available spare: ${spare}%"
            fi
        fi
    fi
}

# =============================================================================
# FIO HELPER — run a job and extract bandwidth/IOPS/latency
# =============================================================================

# Returns: sets FIO_BW_READ, FIO_BW_WRITE, FIO_IOPS_READ, FIO_IOPS_WRITE,
#          FIO_LAT_P99_US (read p99 µs)
run_fio() {
    local dev="$1"; shift
    local label="$1"; shift
    local extra_args=("$@")
    local devname
    devname=$(basename "$dev")
    local outfile="$LOG_DIR/fio_${devname}_${label}.json"
    local errfile="$LOG_DIR/fio_${devname}_${label}.stderr.log"
    FIO_LAST_ERROR=""

    local -a fio_cmd=(
        fio
        --filename="$dev"
        --direct=1
        --ioengine="$FIO_ENGINE"
        --group_reporting
        --output-format=json
        --output="$outfile"
        --name="$label"
        "${extra_args[@]}"
    )

    local fio_rc=0
    if [[ -n "${FIO_TIMEOUT:-}" ]] && command -v timeout &>/dev/null; then
        timeout "$FIO_TIMEOUT" "${fio_cmd[@]}" > /dev/null 2>"$errfile" || fio_rc=$?
    else
        "${fio_cmd[@]}" > /dev/null 2>"$errfile" || fio_rc=$?
    fi

    if [[ "$fio_rc" -ne 0 ]]; then
        if [[ -s "$errfile" ]]; then
            FIO_LAST_ERROR=$(tail -n 1 "$errfile" | tr -d '\r')
        fi
        FIO_BW_READ=0; FIO_BW_WRITE=0
        FIO_IOPS_READ=0; FIO_IOPS_WRITE=0
        FIO_LAT_P99_US=0
        return "$fio_rc"
    fi

    # Parse JSON results
    if [[ -f "$outfile" ]]; then
        FIO_BW_READ=$(python3 -c "
import json,sys
d=json.load(open('$outfile'))
j=d['jobs'][0]
bw=j['read']['bw']  # KB/s
print(round(bw/1024,1))
" 2>/dev/null || echo "0")

        FIO_BW_WRITE=$(python3 -c "
import json,sys
d=json.load(open('$outfile'))
j=d['jobs'][0]
bw=j['write']['bw']
print(round(bw/1024,1))
" 2>/dev/null || echo "0")

        FIO_IOPS_READ=$(python3 -c "
import json,sys
d=json.load(open('$outfile'))
j=d['jobs'][0]
print(round(j['read']['iops']))
" 2>/dev/null || echo "0")

        FIO_IOPS_WRITE=$(python3 -c "
import json,sys
d=json.load(open('$outfile'))
j=d['jobs'][0]
print(round(j['write']['iops']))
" 2>/dev/null || echo "0")

        FIO_LAT_P99_US=$(python3 -c "
import json, sys
d = json.load(open('$outfile'))
j = d['jobs'][0]
def get_p99(section):
    if not isinstance(section, dict):
        return 0
    for key in ('clat_ns', 'lat_ns'):
        val = section.get(key, {}).get('percentile', {}).get('99.000000', 0)
        if val:
            return val
    return 0
lat = 0
if j.get('read', {}).get('total_ios', 0) > 0 or j.get('read', {}).get('io_bytes', 0) > 0:
    lat = get_p99(j.get('read'))
if lat == 0 and j.get('sync', {}).get('total_ios', 0) > 0:
    lat = get_p99(j.get('sync'))
if lat == 0 and (j.get('write', {}).get('total_ios', 0) > 0 or j.get('write', {}).get('io_bytes', 0) > 0):
    lat = get_p99(j.get('write'))
print(round(lat / 1000, 1))
" 2>/dev/null || echo "0")
    else
        FIO_BW_READ=0; FIO_BW_WRITE=0
        FIO_IOPS_READ=0; FIO_IOPS_WRITE=0
        FIO_LAT_P99_US=0
        return 1
    fi
}

# =============================================================================
# SEQUENTIAL I/O TEST
# =============================================================================

test_sequential() {
    local dev="$1"
    local runtime="${2:-$RUNTIME_FULL}"

    if ! ${DEV_SAFE[$dev]:-false}; then
        warn "$dev — Skipping sequential I/O (device not safe for raw writes)"
        return
    fi

    log "Sequential I/O: $dev"
    TIMEOUT_SECS=$(( runtime * 2 + 60 ))

    # Sequential READ
    local rc=0
    run_fio_safe "$dev" "seq_read" \
        --rw=read --bs=1M --iodepth=32 \
        --numjobs=1 --runtime="$runtime" --time_based || rc=$?

    local read_mb="$FIO_BW_READ"
    info "  Sequential read:  ${read_mb} MB/s"
    if [[ "$rc" -ne 0 ]]; then
        fail "$dev — Sequential read failed (fio exit $rc)"
    elif python3 -c "exit(0 if float('${read_mb}') >= $MIN_SEQ_READ_MB else 1)" 2>/dev/null; then
        pass "$dev — Sequential read: ${read_mb} MB/s (threshold: ${MIN_SEQ_READ_MB} MB/s)"
    else
        fail "$dev — Sequential read: ${read_mb} MB/s (below threshold: ${MIN_SEQ_READ_MB} MB/s)"
    fi

    # Sequential WRITE
    rc=0
    run_fio_safe "$dev" "seq_write" \
        --rw=write --bs=1M --iodepth=32 \
        --numjobs=1 --runtime="$runtime" --time_based || rc=$?

    local write_mb="$FIO_BW_WRITE"
    info "  Sequential write: ${write_mb} MB/s"
    if [[ "$rc" -ne 0 ]]; then
        fail "$dev — Sequential write failed (fio exit $rc)"
    elif python3 -c "exit(0 if float('${write_mb}') >= $MIN_SEQ_WRITE_MB else 1)" 2>/dev/null; then
        pass "$dev — Sequential write: ${write_mb} MB/s (threshold: ${MIN_SEQ_WRITE_MB} MB/s)"
    else
        fail "$dev — Sequential write: ${write_mb} MB/s (below threshold: ${MIN_SEQ_WRITE_MB} MB/s)"
    fi
}

# =============================================================================
# RANDOM I/O TEST  (4K, multiple queue depths)
# =============================================================================

test_random_io() {
    local dev="$1"
    local runtime="${2:-$RUNTIME_FULL}"

    if ! ${DEV_SAFE[$dev]:-false}; then
        warn "$dev — Skipping random I/O (device not safe for raw writes)"
        return
    fi

    log "Random 4K I/O: $dev"
    TIMEOUT_SECS=$(( runtime + 30 ))

    # Queue depth sweep
    local qd32_rc=0
    for qd in 1 4 16 32; do
        local qd_rc=0
        run_fio_safe "$dev" "rand_read_qd${qd}" \
            --rw=randread --bs=4k --iodepth="$qd" \
            --numjobs=1 --runtime="$runtime" --time_based || qd_rc=$?

        if [[ "$qd_rc" -ne 0 ]]; then
            fail "$dev — Random 4K read QD${qd} failed (fio exit $qd_rc)"
        fi
        [[ "$qd" -eq 32 ]] && qd32_rc="$qd_rc"
        info "  randread  QD${qd}: ${FIO_IOPS_READ} IOPS  (p99 lat: ${FIO_LAT_P99_US} µs)"
    done

    # Save QD32 read IOPS as the headline number
    local headline_iops="$FIO_IOPS_READ"
    if [[ "$qd32_rc" -eq 0 ]]; then
        if python3 -c "exit(0 if int('${headline_iops}') >= $MIN_RAND_READ_IOPS else 1)" 2>/dev/null; then
            pass "$dev — Random 4K read QD32: ${headline_iops} IOPS"
        else
            fail "$dev — Random 4K read QD32: ${headline_iops} IOPS (threshold: ${MIN_RAND_READ_IOPS})"
        fi
    fi

    # Mixed 70/30 read/write
    local mix_rc=0
    run_fio_safe "$dev" "randrw_7030" \
        --rw=randrw --rwmixread=70 --bs=4k --iodepth=16 \
        --numjobs=1 --runtime="$runtime" --time_based || mix_rc=$?

    if [[ "$mix_rc" -ne 0 ]]; then
        fail "$dev — Random 4K mixed 70/30 QD16 failed (fio exit $mix_rc)"
    fi
    info "  mixed 70/30 QD16: read=${FIO_IOPS_READ} IOPS  write=${FIO_IOPS_WRITE} IOPS"
}

# =============================================================================
# LATENCY TEST  (QD1 — most sensitive to drive health)
# =============================================================================

test_latency() {
    local dev="$1"
    local runtime="${2:-$RUNTIME_FULL}"

    if ! ${DEV_SAFE[$dev]:-false}; then
        warn "$dev — Skipping latency test (device not safe for raw reads on live system)"
        return
    fi

    log "Latency profile (QD1): $dev"
    TIMEOUT_SECS=$(( runtime + 30 ))

    local lat_rc=0
    run_fio_safe "$dev" "lat_qd1" \
        --rw=randread --bs=4k --iodepth=1 \
        --numjobs=1 --runtime="$runtime" --time_based \
        --percentile_list=50:95:99:99.9 || lat_rc=$?

    local p99="$FIO_LAT_P99_US"
    info "  QD1 random read p99 latency: ${p99} µs"

    if [[ "$lat_rc" -ne 0 ]]; then
        fail "$dev — QD1 latency test failed (fio exit $lat_rc)"
    elif python3 -c "exit(0 if float('${p99}') <= $MAX_LATENCY_US and float('${p99}') > 0 else 1)" 2>/dev/null; then
        pass "$dev — QD1 p99 latency: ${p99} µs (threshold: ${MAX_LATENCY_US} µs)"
    else
        warn "$dev — QD1 p99 latency: ${p99} µs (threshold: ${MAX_LATENCY_US} µs)"
    fi

    # ioping for raw latency feel if available
    if ${HAS_IOPING:-false}; then
        local iop_out
        iop_out=$(timeout 30 ioping -c 20 "$dev" 2>&1 | tail -3 || true)
        info "  ioping: $iop_out"
    fi
}

# =============================================================================
# STRESS / ENDURANCE TEST
# =============================================================================

test_stress() {
    local dev="$1"
    local runtime="${2:-$RUNTIME_STRESS}"

    if ! ${DEV_SAFE[$dev]:-false}; then
        warn "$dev — Skipping stress test (device not safe for raw writes)"
        return
    fi

    log "Stress test (${runtime}s): $dev — monitoring for thermal throttle & SLC cache exhaustion"
    TIMEOUT_SECS=$(( runtime * 2 + 120 ))

    local stress_failed=false

    # Sustained sequential write — will expose SLC cache cliff on TLC/QLC drives
    local rc_write=0
    run_fio_safe "$dev" "stress_seq_write" \
        --rw=write --bs=128k --iodepth=32 \
        --numjobs=2 --runtime="$runtime" --time_based || rc_write=$?

    info "  Sustained write avg: ${FIO_BW_WRITE} MB/s over ${runtime}s"
    if [[ "$rc_write" -ne 0 ]]; then
        fail "$dev — Stress sustained write failed (fio exit $rc_write)"
        stress_failed=true
    fi

    # Mixed stress
    local rc_mixed=0
    run_fio_safe "$dev" "stress_mixed" \
        --rw=randrw --rwmixread=50 --bs=4k --iodepth=32 \
        --numjobs=4 --runtime="$runtime" --time_based || rc_mixed=$?

    info "  Mixed stress avg:  read=${FIO_IOPS_READ} IOPS  write=${FIO_IOPS_WRITE} IOPS"
    if [[ "$rc_mixed" -ne 0 ]]; then
        fail "$dev — Stress mixed load failed (fio exit $rc_mixed)"
        stress_failed=true
    fi

    if ! $stress_failed; then
        pass "$dev — Stress test completed (${runtime}s)"
    fi

    # Re-check temperature after stress
    local temp
    temp=$(get_smart_temperature "$dev")
    if [[ -n "$temp" ]]; then
        if [[ "$temp" -gt 70 ]]; then
            fail "$dev — Post-stress temperature: ${temp}°C (CRITICAL)"
        elif [[ "$temp" -gt 60 ]]; then
            warn "$dev — Post-stress temperature: ${temp}°C"
        else
            info "  Post-stress temperature: ${temp}°C"
        fi
    fi
}

# =============================================================================
# MULTI-DISK PARALLEL TEST  (detect shared controller bottleneck)
# =============================================================================

test_parallel() {
    local -a devs=("$@")
    [[ ${#devs[@]} -lt 2 ]] && return

    header "Multi-Disk Parallel I/O  (${#devs[@]} disks)"
    log "Testing aggregate bandwidth — will expose shared PCIe/controller bottlenecks"

    # Build fio config with one job per disk
    local fio_cfg="$LOG_DIR/fio_parallel.ini"
    {
        echo "[global]"
        echo "direct=1"
        echo "ioengine=$FIO_ENGINE"
        echo "rw=read"
        echo "bs=1M"
        echo "iodepth=16"
        echo "runtime=$RUNTIME_FULL"
        echo "time_based=1"
        echo "group_reporting=0"
        echo "output-format=json"
        for dev in "${devs[@]}"; do
            local name
            name=$(basename "$dev")
            echo ""
            echo "[job_${name}]"
            echo "filename=$dev"
        done
    } > "$fio_cfg"

    local parallel_out="$LOG_DIR/fio_parallel_result.json"
    local parallel_err="$LOG_DIR/fio_parallel.stderr.log"
    local fio_rc=0
    fio "$fio_cfg" --output="$parallel_out" --output-format=json > /dev/null 2>"$parallel_err" || fio_rc=$?

    if [[ "$fio_rc" -ne 0 || ! -s "$parallel_out" ]]; then
        local err_detail=""
        [[ -s "$parallel_err" ]] && err_detail=": $(tail -n 1 "$parallel_err" | tr -d '\r')"
        fail "Multi-disk parallel test failed (fio exit $fio_rc)${err_detail}"
        return 0
    fi

    local agg_bw
    agg_bw=$(python3 -c "
import json
d=json.load(open('$parallel_out'))
total=sum(j['read']['bw'] for j in d['jobs'])
print(round(total/1024,1))
" 2>/dev/null || echo "")
    if [[ -z "$agg_bw" ]]; then
        fail "Multi-disk parallel test produced unreadable fio JSON output"
        return 0
    fi
    info "  Aggregate sequential read: ${agg_bw} MB/s across ${#devs[@]} disks"

    # Per-disk numbers
    python3 - "$parallel_out" "${devs[@]}" <<'PYEOF' 2>/dev/null || true
import json, sys
data = json.load(open(sys.argv[1]))
devs = sys.argv[2:]
for job in data['jobs']:
    bw = round(job['read']['bw']/1024, 1)
    print(f"  {job['jobname']}: {bw} MB/s")
PYEOF
    pass "Multi-disk parallel test completed — see log for per-disk breakdown"
}

# =============================================================================
# FILESYSTEM LAYER TEST  (catches overlayfs/XFS-style stalls)
# =============================================================================

test_filesystem() {
    local dev="$1"
    local devname
    devname=$(basename "$dev")

    if ! ${DEV_SAFE[$dev]:-false}; then
        warn "$dev — Skipping filesystem layer test (device not safe)"
        return
    fi

    # Find a safe, writable mounted filesystem on this device or its partitions
    local mount_point="" mp
    while IFS= read -r mp; do
        [[ -n "$mp" ]] || continue
        [[ "$mp" == "[SWAP]" ]] && continue
        case "$mp" in
            /|/boot|/boot/*|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*) continue ;;
        esac
        [[ -d "$mp" && -w "$mp" ]] || continue
        mount_point="$mp"
        break
    done < <(lsblk -n -o MOUNTPOINT "$dev" 2>/dev/null || true)

    if [[ -z "$mount_point" ]]; then
        info "  No safe writable mounted filesystem found on $dev — skipping FS layer test"
        return
    fi

    log "Filesystem layer test: $mount_point (on $dev)"

    local fstype
    fstype=$(findmnt -n -o FSTYPE "$mount_point" 2>/dev/null || echo "unknown")
    info "  Filesystem: $fstype at $mount_point"

    local testfile="${mount_point%/}/.disktest_$$_${RANDOM}"
    TIMEOUT_SECS=90

    # fsync latency test (critical for Docker/overlay workloads)
    local fs_rc=0
    run_fio_safe "$testfile" "fs_fsync" \
        --ioengine=sync --rw=write --bs=4k --iodepth=1 \
        --size=64M --fsync=1 --numjobs=1 --runtime=30 --time_based \
        --fallocate=none || fs_rc=$?

    rm -f "$testfile" 2>/dev/null || true

    info "  fsync write: ${FIO_BW_WRITE} MB/s  (p99 lat: ${FIO_LAT_P99_US} µs)"
    if [[ "$fs_rc" -ne 0 ]]; then
        fail "$dev — FS fsync test failed (fio exit $fs_rc)"
    elif python3 -c "exit(0 if float('${FIO_LAT_P99_US}') <= 50000 and float('${FIO_LAT_P99_US}') > 0 else 1)" 2>/dev/null; then
        pass "$dev — FS fsync p99 latency: ${FIO_LAT_P99_US} µs"
    else
        warn "$dev — FS fsync p99 latency: ${FIO_LAT_P99_US} µs (may indicate FS stalls)"
    fi
}

# =============================================================================
# TOPOLOGY / CONTROLLER INFO
# =============================================================================

show_topology() {
    header "Disk Topology"

    log "Block device tree:"
    lsblk -o NAME,TYPE,SIZE,ROTA,SCHED,MODEL,TRAN 2>/dev/null || lsblk

    # PCIe info for NVMe drives
    if ${HAS_LSPCI:-false}; then
        local nvme_controllers
        nvme_controllers=$(lspci 2>/dev/null | grep -i "Non-Volatile\|NVMe\|AHCI\|SATA" || true)
        if [[ -n "$nvme_controllers" ]]; then
            echo ""
            log "Storage controllers (lspci):"
            echo "$nvme_controllers" | while IFS= read -r line; do
                info "  $line"
            done
        fi
    fi

    # RAID / LVM / ZFS summary
    if [[ -f /proc/mdstat ]]; then
        local md_summary
        md_summary=$(grep -v "^$\|Personalities\|unused" /proc/mdstat 2>/dev/null || true)
        if [[ -n "$md_summary" ]]; then
            echo ""
            log "Software RAID (mdstat):"
            echo "$md_summary" | while IFS= read -r line; do info "  $line"; done
        fi
    fi

    if command -v pvs &>/dev/null; then
        local lvm_summary
        lvm_summary=$(pvs 2>/dev/null || true)
        if [[ -n "$lvm_summary" ]]; then
            echo ""
            log "LVM Physical Volumes:"
            echo "$lvm_summary" | while IFS= read -r line; do info "  $line"; done
        fi
    fi

    if command -v zpool &>/dev/null; then
        local zfs_summary
        zfs_summary=$(zpool list 2>/dev/null || true)
        if [[ -n "$zfs_summary" ]] && ! echo "$zfs_summary" | grep -q "no pools"; then
            echo ""
            log "ZFS Pools:"
            echo "$zfs_summary" | while IFS= read -r line; do info "  $line"; done
        fi
    fi
}

emit_json() {
    local json_file="$LOG_DIR/disktest_results.json"
    local results_file="$LOG_DIR/disktest_results.lines"
    printf '%s\n' "${RESULTS[@]:-}" > "$results_file"

    python3 - "$json_file" "$results_file" "$REPORT_DIR" "$MODE" "${DEVICES[@]}" <<'PYEOF'
import datetime
import glob
import json
import socket
import sys

json_file = sys.argv[1]
results_file = sys.argv[2]
report_dir = sys.argv[3]
mode = sys.argv[4]
devices = sys.argv[5:]
timestamp = datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z")

with open(results_file, "r", encoding="utf-8") as fh:
    all_results = [line.rstrip("\n") for line in fh if line.strip()]
results = {
    "timestamp": timestamp,
    "host": socket.gethostname(),
    "mode": mode,
    "devices": devices,
    "report_dir": report_dir,
    "disk_reports": sorted(glob.glob(f"{report_dir}/*_report.json")),
    "summary": {
        "passed": len([r for r in all_results if r.startswith("PASS:")]),
        "failed": len([r for r in all_results if r.startswith("FAIL:")]),
        "warned": len([r for r in all_results if r.startswith("WARN:")]),
    },
    "all_results": all_results,
}

with open(json_file, "w", encoding="utf-8") as f:
    json.dump(results, f, indent=2)

print(json.dumps(results, indent=2))
PYEOF

    rm -f "$results_file"
}

write_device_report() {
    local dev="$1"
    local devname
    devname=$(basename "$dev")

    local json_file="$REPORT_DIR/${devname}_report.json"
    local text_file="$REPORT_DIR/${devname}_report.txt"

    DISKTEST_DEVICE_RESULTS="${DEVICE_RESULT_LINES[$dev]:-}" python3 - \
        "$json_file" "$text_file" "$dev" "$devname" "$MODE" \
        "${DEV_TYPE[$dev]:-unknown}" "${DEV_SIZE[$dev]:-?}" "${DEV_MODEL[$dev]:-unknown}" \
        "${DEV_SAFE[$dev]:-false}" "${DEV_SAFE_MSG[$dev]:-}" "$LOG_DIR" <<'PYEOF'
import datetime
import glob
import json
import os
import socket
import sys

json_path, text_path, dev, devname, mode, dev_type, size, model, safe, safe_msg, log_dir = sys.argv[1:12]
timestamp = datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z")
lines = [line for line in os.environ.get("DISKTEST_DEVICE_RESULTS", "").splitlines() if line]
passed = sum(1 for line in lines if line.startswith("PASS:"))
failed = sum(1 for line in lines if line.startswith("FAIL:"))
warned = sum(1 for line in lines if line.startswith("WARN:"))
overall = "fail" if failed else "pass_with_warnings" if warned else "pass"

artifact_patterns = [
    f"smart_{devname}.txt",
    f"nvme_{devname}.txt",
    f"fio_{devname}_*.json",
    f"fio_{devname}_*.stderr.log",
]
artifacts = []
for pattern in artifact_patterns:
    artifacts.extend(glob.glob(os.path.join(log_dir, pattern)))
artifacts = sorted({os.path.abspath(path) for path in artifacts})

report = {
    "timestamp": timestamp,
    "host": socket.gethostname(),
    "mode": mode,
    "device": dev,
    "device_name": devname,
    "device_type": dev_type,
    "size": size,
    "model": model,
    "safe_for_raw_io": safe.lower() == "true",
    "safety_reason": safe_msg,
    "summary": {
        "passed": passed,
        "failed": failed,
        "warned": warned,
        "overall": overall,
    },
    "results": lines,
    "artifacts": artifacts,
}

with open(json_path, "w", encoding="utf-8") as fh:
    json.dump(report, fh, indent=2)

with open(text_path, "w", encoding="utf-8") as fh:
    fh.write("Disk Test Report\n")
    fh.write(f"Generated: {report['timestamp']}\n")
    fh.write(f"Host: {report['host']}\n")
    fh.write(f"Mode: {mode}\n")
    fh.write(f"Device: {dev} ({dev_type}, {size}, {model})\n")
    fh.write(f"Safe for raw I/O: {'yes' if report['safe_for_raw_io'] else 'no'}\n")
    if safe_msg:
        fh.write(f"Safety reason: {safe_msg}\n")
    fh.write(f"Overall: {overall}\n")
    fh.write(f"Pass/Warn/Fail: {passed}/{warned}/{failed}\n\n")
    fh.write("Results:\n")
    if lines:
        for line in lines:
            fh.write(f"- {line}\n")
    else:
        fh.write("- No device-scoped results recorded\n")
    fh.write("\nArtifacts:\n")
    if artifacts:
        for path in artifacts:
            fh.write(f"- {path}\n")
    else:
        fh.write("- None\n")
PYEOF

    info "  Per-disk reports: $json_file, $text_file"
}

# =============================================================================
# FINAL SUMMARY
# =============================================================================

print_summary() {
    header "Test Summary"

    local total=${#RESULTS[@]}
    local passed failed warned
    passed=$(printf '%s\n' "${RESULTS[@]:-}" | grep -c "^PASS:" || true)
    failed=$(printf '%s\n' "${RESULTS[@]:-}" | grep -c "^FAIL:" || true)
    warned=$(printf '%s\n' "${RESULTS[@]:-}" | grep -c "^WARN:" || true)

    echo -e "  Total:   ${BOLD}$total${RESET}"
    echo -e "  ${GREEN}Passed:  $passed${RESET}"
    echo -e "  ${YELLOW}Warned:  $warned${RESET}"
    echo -e "  ${RED}Failed:  $failed${RESET}"
    echo ""

    if [[ ${#FAILED_TESTS[@]} -gt 0 ]]; then
        echo -e "${RED}${BOLD}FAILURES:${RESET}"
        for f in "${FAILED_TESTS[@]}"; do
            echo -e "  ${RED}✗${RESET} $f"
        done
        echo ""
    fi

    if [[ ${#WARNED_TESTS[@]} -gt 0 ]]; then
        echo -e "${YELLOW}${BOLD}WARNINGS:${RESET}"
        for w in "${WARNED_TESTS[@]}"; do
            echo -e "  ${YELLOW}⚠${RESET} $w"
        done
        echo ""
    fi

    echo -e "Detailed logs: ${CYAN}$LOG_DIR/${RESET}"
    echo -e "Per-disk reports: ${CYAN}$REPORT_DIR/${RESET}"

    if [[ "$failed" -gt 0 ]]; then
        echo -e "\n${RED}${BOLD}OVERALL: FAIL${RESET}"
        return 1
    elif [[ "$warned" -gt 0 ]]; then
        echo -e "\n${YELLOW}${BOLD}OVERALL: PASS WITH WARNINGS${RESET}"
    else
        echo -e "\n${GREEN}${BOLD}OVERALL: PASS${RESET}"
    fi
}

compare_baseline() {
    local baseline_file="$1"
    local current_json="$LOG_DIR/disktest_results.json"

    header "Baseline Comparison"
    if [[ ! -f "$baseline_file" ]]; then
        warn "Baseline file not found: $baseline_file"
        return 0
    fi
    if [[ ! -f "$current_json" ]]; then
        emit_json > /dev/null 2>&1 || true
    fi
    if [[ ! -f "$current_json" ]]; then
        warn "Current results JSON unavailable for baseline comparison"
        return 0
    fi

    python3 - "$baseline_file" "$current_json" <<'PYEOF' || warn "Failed to compare against baseline: $baseline_file"
import json, sys
base_path, cur_path = sys.argv[1], sys.argv[2]
with open(base_path, encoding="utf-8") as fh:
    base = json.load(fh)
with open(cur_path, encoding="utf-8") as fh:
    cur = json.load(fh)
bs = base.get("summary", {})
cs = cur.get("summary", {})
print(f"  Baseline ({base.get('timestamp', 'unknown')}): "
      f"pass={bs.get('passed', 0)} warn={bs.get('warned', 0)} fail={bs.get('failed', 0)}")
print(f"  Current  ({cur.get('timestamp', 'unknown')}): "
      f"pass={cs.get('passed', 0)} warn={cs.get('warned', 0)} fail={cs.get('failed', 0)}")
base_fails = {r for r in base.get("all_results", []) if r.startswith("FAIL:")}
cur_fails = {r for r in cur.get("all_results", []) if r.startswith("FAIL:")}
new_fails = sorted(cur_fails - base_fails)
resolved_fails = sorted(base_fails - cur_fails)
if new_fails:
    print("  New failures vs baseline:")
    for item in new_fails:
        print(f"    + {item}")
if resolved_fails:
    print("  Resolved failures vs baseline:")
    for item in resolved_fails:
        print(f"    - {item}")
if not new_fails and not resolved_fails:
    print("  Failure set unchanged vs baseline.")
PYEOF
}

# =============================================================================
# MAIN
# =============================================================================

main() {
    normalize_interactive_mode
    interactive_select_mode
    warn_noninteractive_permissions

    echo -e "${BOLD}${CYAN}"
    echo "╔══════════════════════════════════════════════════════╗"
    echo "║              disktest.sh — Disk Test Suite           ║"
    echo "║         Mode: $(printf '%-40s' "$MODE")║"
    echo "╚══════════════════════════════════════════════════════╝"
    echo -e "${RESET}"

    check_prereqs
    discover_devices
    interactive_select_devices
    show_topology

    # Safety checks before any I/O (populates DEV_SAFE[])
    check_device_safety

    # Advisory-only scheduler check before confirmation/dry-run exit
    if $DRY_RUN || [[ "$MODE" == "health" ]]; then
        advise_schedulers false
    fi

    # Print estimated runtime and abort if --dry-run
    print_runtime_estimate
    interactive_confirm_run

    # Apply scheduler recommendations only after confirmation and only on safe non-health runs
    if [[ "$MODE" != "health" ]]; then
        advise_schedulers true
    fi

    local runtime
    case "$MODE" in
        quick)  runtime="$RUNTIME_SHORT" ;;
        *)      runtime="$RUNTIME_FULL" ;;
    esac

    for dev in "${DEVICES[@]}"; do
        CURRENT_DEVICE="$dev"
        header "Testing: $dev [${DEV_TYPE[$dev]}] ${DEV_SIZE[$dev]} — ${DEV_MODEL[$dev]}"

        if ! ${DEV_SAFE[$dev]:-false}; then
            warn "$dev — Raw I/O tests SKIPPED: ${DEV_SAFE_MSG[$dev]:-unsafe device}"
            warn "$dev — Running health checks only for this device"
        fi

        # Health checks — always
        check_smart "$dev"

        if [[ "$MODE" == "health" ]]; then
            write_device_report "$dev"
            CURRENT_DEVICE=""
            continue
        fi

        # Sequential — all non-health modes (guarded internally)
        test_sequential "$dev" "$runtime"

        if [[ "$MODE" == "quick" ]]; then
            write_device_report "$dev"
            CURRENT_DEVICE=""
            continue
        fi

        # Full / stress: add random, latency, filesystem
        test_random_io  "$dev" "$runtime"
        test_latency    "$dev" "$runtime"
        test_filesystem "$dev"

        if [[ "$MODE" == "stress" ]]; then
            test_stress "$dev" "$RUNTIME_STRESS"
        fi

        write_device_report "$dev"
        CURRENT_DEVICE=""
    done

    # Multi-disk parallel test (full/stress with 2+ safe disks)
    local safe_devs=()
    for dev in "${DEVICES[@]}"; do
        ${DEV_SAFE[$dev]:-false} && safe_devs+=("$dev") || true
    done

    if [[ "$MODE" != "health" && "$MODE" != "quick" && ${#safe_devs[@]} -gt 1 ]]; then
        test_parallel "${safe_devs[@]}"
    fi

    if $OUTPUT_JSON; then
        emit_json
    fi

    if $SAVE_BASELINE; then
        local baseline="$LOG_DIR/disktest_baseline.json"
        emit_json > /dev/null 2>&1 || true
        cp "$LOG_DIR/disktest_results.json" "$baseline" 2>/dev/null || true
        log "Baseline saved: $baseline"
    fi

    if [[ -n "$BASELINE_FILE" ]]; then
        compare_baseline "$BASELINE_FILE"
    fi

    print_summary
}

main "$@"
