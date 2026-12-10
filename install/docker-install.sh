#!/usr/bin/env bash
# =============================================================================
# docker-install.sh
# Installs Docker CE + NVIDIA Container Toolkit on Ubuntu
# Handles automatic disk/LVM detection for container runtime storage
#
# Storage layout:
# Default:
#   /data/container-runtime/          ← XFS volume (shared, mounted with prjquota)
#   /data/container-runtime/docker/   ← Docker data root
#   /data/container-runtime/containerd/ ← containerd data root
#   /var/lib/docker    → bind mount → /data/container-runtime/docker
#   /var/lib/containerd → bind mount → /data/container-runtime/containerd
#
# RunPod-compatible layout (--runpod-storage-layout):
#   /var/lib/docker                ← XFS volume (mounted with prjquota)
#   /var/lib/docker/containerd     ← containerd data root
#   /var/lib/containerd            → bind mount → /var/lib/docker/containerd
#
# Part of the /opt/provision provisioning suite.
# State file: /opt/provision/state/docker-install.state
# Log:        /opt/provision/logs/docker-install.log
# JSON log:   /opt/provision/logs/docker-install.jsonl
# =============================================================================

set -euo pipefail

# -----------------------------------------------------------------------------
# Paths & constants
# -----------------------------------------------------------------------------
PROVISION_DIR="/opt/provision"
STATE_DIR="${PROVISION_DIR}/state"
LOG_DIR="${PROVISION_DIR}/logs"
LOG_FILE="${LOG_DIR}/docker-install.log"
JSONL_FILE="${LOG_DIR}/docker-install.jsonl"
STATE_FILE="${STATE_DIR}/docker-install.state"
LOG_MAX_RUNS=3                 # keep last N run blocks in the human log

# Container runtime storage layout
CONTAINER_RUNTIME_MOUNT="/data/container-runtime"   # XFS volume mountpoint
DOCKER_DATA_DIR="${CONTAINER_RUNTIME_MOUNT}/docker"
CONTAINERD_DATA_DIR="${CONTAINER_RUNTIME_MOUNT}/containerd"
DOCKER_MOUNTPOINT="/var/lib/docker"                 # bind-mounted from DOCKER_DATA_DIR
CONTAINERD_MOUNTPOINT="/var/lib/containerd"         # bind-mounted from CONTAINERD_DATA_DIR

# Loopback image — used when no dedicated disk or LVM space is available
LOOPBACK_IMG="/var/lib/container-runtime.img"       # fully allocated XFS image on root
LOOPBACK_IMG_PCT=80                                  # % of root free space to allocate

LVM_USE_PCT=80
MIN_ROOT_FREE_GB=20         # higher threshold when creating a loopback image
MIN_CONTAINER_VOL_GB=100    # shared volume — higher minimum than docker-only
DAEMON_JSON="/etc/docker/daemon.json"

# Known-good GPG fingerprints
DOCKER_GPG_FP="9DC858229FC7DD38854AE2D88D81803C0EBFCD88"
NVIDIA_GPG_FP="EB693B3035CD5710E2317D3F04025462 7A305A5C"  # spaces OK for display

# -----------------------------------------------------------------------------
# Colours & helpers
# -----------------------------------------------------------------------------
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

# JSON log helper — writes a structured line to the .jsonl file
_jlog() {
    local level="$1"; local phase="$2"; local msg="$3"
    local ts; ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    printf '{"ts":"%s","level":"%s","phase":"%s","host":"%s","msg":"%s"}\n' \
        "$ts" "$level" "$phase" "$(hostname -s)" "$msg" \
        >> "${JSONL_FILE}" 2>/dev/null || true
}

CURRENT_PHASE="INIT"

info()    {
    echo -e "${CYAN}[INFO]${RESET}  $*"  | tee -a "${LOG_FILE}"
    _jlog "info"    "$CURRENT_PHASE" "$*"
}
success() {
    echo -e "${GREEN}[OK]${RESET}    $*"  | tee -a "${LOG_FILE}"
    _jlog "success" "$CURRENT_PHASE" "$*"
}
warn()    {
    echo -e "${YELLOW}[WARN]${RESET}  $*" | tee -a "${LOG_FILE}"
    _jlog "warn"    "$CURRENT_PHASE" "$*"
}
error()   {
    echo -e "${RED}[ERROR]${RESET} $*"   | tee -a "${LOG_FILE}" >&2
    _jlog "error"   "$CURRENT_PHASE" "$*"
}
header()  {
    echo -e "\n${BOLD}${CYAN}==> $*${RESET}" | tee -a "${LOG_FILE}"
    _jlog "info"    "$CURRENT_PHASE" "==> $*"
}

# -----------------------------------------------------------------------------
# Argument parsing
# -----------------------------------------------------------------------------
NON_INTERACTIVE=false
FORCE_DISK=""
FORCE_VG=""
UNINSTALL=false
WITH_COMPOSE=false
RESET_STATE=false
CALLED_BY_PROVISION=false   # set by provision.sh to suppress reboot prompt
SKIP_NVIDIA_TOOLKIT=false
SKIP_NOUVEAU_BLACKLIST=false
RUNPOD_STORAGE_LAYOUT=false
RUNPOD_STAGED_DOCKER_DIR=""
ACTIVE_PHASE=""

usage() {
    local rc="${1:-0}"
    cat <<EOF
Usage: sudo $0 [OPTIONS]

Options:
  --non-interactive     No prompts; auto-select the largest eligible blank disk,
                        then largest free VG, then fall back to a root image
  --disk /dev/sdX       Use only this blank, unused whole disk (exclusive with --vg)
  --vg <vgname>         Use only this VG with free space (exclusive with --disk)
  --with-compose        Also install Docker Compose v2 (latest stable)
  --uninstall           Remove Docker, NVIDIA toolkit, Compose and undo mounts
  --reset-state         Clear phase state file and re-run all phases from scratch
  --skip-nvidia-toolkit Skip NVIDIA Container Toolkit install
  --skip-nouveau-blacklist Skip Nouveau blacklist step
  --runpod-storage-layout
                        Grow ext4 ubuntu-lv to 500 GiB; use root VG remaining space
                        for XFS docker-lv at /var/lib/docker (UUID, no loop fallback);
                        bind-mount /var/lib/docker/containerd to /var/lib/containerd
  --called-by-provision Internal flag set by provision.sh
  -h, --help            Show this help

Examples:
  sudo $0                                   # interactive install
  sudo $0 --non-interactive                 # fully automated
  sudo $0 --non-interactive --vg ubuntu-vg  # automated, pin VG
  sudo $0 --with-compose                    # install with Compose
  sudo $0 --uninstall                       # clean removal
  sudo $0 --reset-state                     # force full re-run
  sudo $0 --skip-nvidia-toolkit --skip-nouveau-blacklist
  sudo $0 --runpod-storage-layout --non-interactive
EOF
    exit "$rc"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --non-interactive)    NON_INTERACTIVE=true ;;
        --disk|--vg)
            if [[ $# -lt 2 || -z "$2" || "$2" == --* ]]; then
                echo "[ERROR] $1 requires a value" >&2
                exit 1
            fi
            if [[ "$1" == --disk ]]; then FORCE_DISK="$2"; else FORCE_VG="$2"; fi
            shift
            ;;
        --with-compose)       WITH_COMPOSE=true ;;
        --uninstall)          UNINSTALL=true ;;
        --reset-state)        RESET_STATE=true ;;
        --skip-nvidia-toolkit) SKIP_NVIDIA_TOOLKIT=true ;;
        --skip-nouveau-blacklist) SKIP_NOUVEAU_BLACKLIST=true ;;
        --runpod-storage-layout) RUNPOD_STORAGE_LAYOUT=true ;;
        --called-by-provision) CALLED_BY_PROVISION=true ;;
        -h|--help) usage 0 ;;
        *) echo -e "${RED}[ERROR]${RESET} Unknown argument: $1" >&2; usage 1 ;;
    esac
    shift
done

if [[ -n "$FORCE_DISK" && -n "$FORCE_VG" ]]; then
    echo "[ERROR] --disk and --vg are mutually exclusive" >&2
    exit 1
fi

if [[ "$RUNPOD_STORAGE_LAYOUT" == true ]]; then
    CONTAINER_RUNTIME_MOUNT="${DOCKER_MOUNTPOINT}"
    DOCKER_DATA_DIR="${DOCKER_MOUNTPOINT}"
    CONTAINERD_DATA_DIR="${DOCKER_MOUNTPOINT}/containerd"
fi

# confirm() respects --non-interactive
confirm() {
    local prompt="${1:-Continue?}"
    if [[ "$NON_INTERACTIVE" == true ]]; then
        info "(non-interactive) Auto-confirming: ${prompt}"
        return 0
    fi
    read -rp "$(echo -e "${YELLOW}${prompt} [y/N] ${RESET}")" answer
    [[ "${answer,,}" == "y" ]]
}

# -----------------------------------------------------------------------------
# ERR trap
# -----------------------------------------------------------------------------
set -E
_on_err() {
    local rc=$? line="$1"
    if [[ -n "${ACTIVE_PHASE:-}" ]]; then
        local failed_phase="$ACTIVE_PHASE"
        ACTIVE_PHASE=""
        state_set "$failed_phase" "failed"
        error "Phase ${failed_phase} failed at line ${line} (exit ${rc}) — fix the issue and re-run to resume (check ${LOG_FILE})"
    else
        error "Script failed at line ${line} — phase=${CURRENT_PHASE} — check ${LOG_FILE}"
    fi
}
trap '_on_err "${LINENO}"' ERR

# -----------------------------------------------------------------------------
# Root check & log/state init (must come before any helper calls)
# -----------------------------------------------------------------------------
if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}[ERROR]${RESET} Must be run as root: sudo $0" >&2
    exit 1
fi

mkdir -p "${LOG_DIR}" "${STATE_DIR}"

# -----------------------------------------------------------------------------
# Log rotation — keep last LOG_MAX_RUNS run blocks
# -----------------------------------------------------------------------------
_rotate_log() {
    local logfile="$1"
    [[ -f "$logfile" ]] || return 0
    local delimiter="===== docker-install.sh started"
    local run_count
    run_count=$(grep -c "^${delimiter}" "$logfile" 2>/dev/null) || run_count=0
    if (( run_count >= LOG_MAX_RUNS )); then
        # Split on delimiter and keep only the last (LOG_MAX_RUNS - 1) run blocks
        python3 - "$logfile" "$((LOG_MAX_RUNS - 1))" "$delimiter" <<'PYEOF'
import sys
path, keep_str, delim = sys.argv[1], sys.argv[2], sys.argv[3]
keep = int(keep_str)
with open(path) as f:
    content = f.read()
blocks = content.split(delim)
# blocks[0] is empty or pre-amble, blocks[1:] are actual run blocks
runs = blocks[1:]
kept = runs[-keep:] if len(runs) >= keep else runs
result = delim.join([""] + kept) if kept else ""
with open(path, "w") as f:
    f.write(result.lstrip("\n"))
PYEOF
    fi
}

_rotate_log "$LOG_FILE"
echo "===== docker-install.sh started at $(date) =====" >> "$LOG_FILE"
[[ "$NON_INTERACTIVE" == true ]] && info "Running in non-interactive mode"

# Also rotate the JSONL — keep last LOG_MAX_RUNS*100 lines as a rough bound
if [[ -f "$JSONL_FILE" ]]; then
    local_lines=$(wc -l < "$JSONL_FILE" 2>/dev/null || echo 0)
    max_lines=$(( LOG_MAX_RUNS * 150 ))
    if (( local_lines > max_lines )); then
        tail -n "$max_lines" "$JSONL_FILE" > "${JSONL_FILE}.tmp" \
            && mv "${JSONL_FILE}.tmp" "$JSONL_FILE"
    fi
fi
_jlog "info" "INIT" "docker-install.sh started"

# -----------------------------------------------------------------------------
# State file helpers
# -----------------------------------------------------------------------------
# Phases in execution order
PHASES=(
    DISK_SETUP
    DOCKER_INSTALL
    DAEMON_CONFIG
    COMPOSE_INSTALL
    NVIDIA_TOOLKIT
    NOUVEAU_BLACKLIST
)

state_get() {
    local phase="$1"
    grep "^${phase}=" "${STATE_FILE}" 2>/dev/null | cut -d= -f2 || echo ""
}

state_set() {
    local phase="$1" status="$2"
    # Remove existing entry then append
    if [[ -f "$STATE_FILE" ]]; then
        sed -i "/^${phase}=/d" "$STATE_FILE"
    fi
    echo "${phase}=${status}" >> "$STATE_FILE"
    _jlog "info" "$phase" "state=${status}"
}

phase_done() {
    [[ "$(state_get "$1")" == "complete" ]]
}

phase_healthy() {
    local phase="$1"
    case "$phase" in
        DISK_SETUP)
            if [[ "${RUNPOD_STORAGE_LAYOUT:-false}" == true ]]; then
                mountpoint -q "${DOCKER_MOUNTPOINT}" 2>/dev/null || return 1
                mountpoint -q "${CONTAINERD_MOUNTPOINT}" 2>/dev/null || return 1
                _runpod_root_vg 2>/dev/null || return 1
                local docker_lv="/dev/${RUNPOD_VG}/docker-lv"
                lvs "$docker_lv" &>/dev/null || return 1
                _runpod_verify_volume "$docker_lv" true 2>/dev/null
            else
                return 0
            fi
            ;;
        DOCKER_INSTALL)
            command -v docker &>/dev/null && dpkg-query -W docker-ce docker-ce-cli containerd.io &>/dev/null
            ;;
        DAEMON_CONFIG)
            [[ -s "${DAEMON_JSON}" ]] || return 1
            python3 -c "import json; json.load(open('${DAEMON_JSON}'))" &>/dev/null || return 1
            systemctl is-active --quiet docker.service 2>/dev/null || return 1
            docker info &>/dev/null
            ;;
        NVIDIA_TOOLKIT)
            [[ "$SKIP_NVIDIA_TOOLKIT" == true ]] && return 0
            command -v nvidia-ctk &>/dev/null || return 1
            [[ -s "${DAEMON_JSON}" ]] || return 1
            python3 -c "import json; cfg=json.load(open('${DAEMON_JSON}')); assert cfg.get('default-runtime') == 'nvidia'; assert 'nvidia' in cfg.get('runtimes', {})" \
                &>/dev/null
            ;;
        *)
            return 0
            ;;
    esac
}

# Exact-field fstab entry removal helpers (never substring-match unrelated entries)
_remove_fstab_mountpoint() {
    local target="$1"
    [[ -f /etc/fstab ]] || return 0
    local tmp
    tmp=$(mktemp)
    awk -v target="$target" '
        /^[[:space:]]*#/ || NF < 2 || $2 != target { print }
    ' /etc/fstab > "$tmp"
    cat "$tmp" > /etc/fstab
    rm -f "$tmp"
}

_remove_fstab_source() {
    local source="$1"
    [[ -f /etc/fstab ]] || return 0
    local tmp
    tmp=$(mktemp)
    awk -v source="$source" '
        /^[[:space:]]*#/ || NF < 2 || $1 != source { print }
    ' /etc/fstab > "$tmp"
    cat "$tmp" > /etc/fstab
    rm -f "$tmp"
}

# --reset-state wipes the state file
if [[ "$RESET_STATE" == true ]]; then
    rm -f "$STATE_FILE"
    info "State file cleared — all phases will re-run"
fi

# Helper: wrap a phase with state tracking
# Runs $fn directly (NOT inside `if "$fn"`) so `set -e` remains active
# throughout every phase function; the ERR trap marks the phase failed on error.
# Usage: run_phase PHASE_NAME "Description" <function_name>
run_phase() {
    local phase="$1" desc="$2" fn="$3"
    CURRENT_PHASE="$phase"
    if phase_done "$phase"; then
        if phase_healthy "$phase"; then
            info "Phase ${phase} already complete — skipping (use --reset-state to re-run)"
            return 0
        fi
        warn "Phase ${phase} was marked complete but failed health checks — re-running"
    fi
    header "${desc}"
    state_set "$phase" "running"
    ACTIVE_PHASE="$phase"
    "$fn"
    ACTIVE_PHASE=""
    state_set "$phase" "complete"
    _jlog "success" "$phase" "phase complete"
}

# -----------------------------------------------------------------------------
# UNINSTALL MODE
# -----------------------------------------------------------------------------
if [[ "$UNINSTALL" == true ]]; then
    CURRENT_PHASE="UNINSTALL"
    header "Uninstall mode"
    warn "This will remove Docker CE, NVIDIA Container Toolkit, Docker Compose,"
    warn "and the container runtime volume at ${CONTAINER_RUNTIME_MOUNT}."
    warn "All container images, volumes, and data will be DESTROYED."
    confirm "Proceed with full uninstall?" || { info "Aborted."; exit 0; }

    for svc in docker.socket docker containerd; do
        if systemctl is-active --quiet "$svc" 2>/dev/null || systemctl is-enabled --quiet "$svc" 2>/dev/null; then
            info "Stopping ${svc}..."
            systemctl stop "$svc" 2>/dev/null || true
            systemctl disable "$svc" 2>/dev/null || true
        fi
    done

    info "Removing Docker packages..."
    apt-get purge -y docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin 2>/dev/null || true

    info "Removing NVIDIA Container Toolkit..."
    apt-get purge -y nvidia-container-toolkit nvidia-container-runtime \
        nvidia-docker2 2>/dev/null || true

    apt-get autoremove -y 2>/dev/null || true

    rm -f /etc/apt/sources.list.d/docker.list \
          /etc/apt/sources.list.d/nvidia-container-toolkit.list \
          /etc/apt/keyrings/docker.gpg \
          /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
    apt-get update -qq

    rm -f "${DAEMON_JSON}"
    rm -f /usr/local/lib/docker/cli-plugins/docker-compose

    # Remove bind mounts and their fstab entries (unmount containerd BEFORE docker)
    info "Removing /var/lib mounts..."
    for tgt in "${CONTAINERD_MOUNTPOINT}" "${DOCKER_MOUNTPOINT}"; do
        if mountpoint -q "${tgt}" 2>/dev/null; then
            if ! umount "${tgt}"; then
                error "Failed to unmount ${tgt} — refusing to delete mounted directory"
                exit 1
            fi
        fi
        if mountpoint -q "${tgt}" 2>/dev/null; then
            error "${tgt} is still mounted — refusing to delete"
            exit 1
        fi
        # Remove fstab entry (exact field-2 mountpoint match)
        _remove_fstab_mountpoint "${tgt}"
        # Remove the now-unmounted mountpoint directory
        if [[ -L "${tgt}" ]]; then
            rm -f "${tgt}"
        elif [[ -d "${tgt}" ]]; then
            rm -rf "${tgt}"
        fi
    done

    if [[ "${CONTAINER_RUNTIME_MOUNT}" != "${DOCKER_MOUNTPOINT}" ]]; then
        if mountpoint -q "${CONTAINER_RUNTIME_MOUNT}" 2>/dev/null; then
            warn "Unmounting ${CONTAINER_RUNTIME_MOUNT}..."
            if ! umount "${CONTAINER_RUNTIME_MOUNT}"; then
                error "Failed to unmount ${CONTAINER_RUNTIME_MOUNT} — refusing to delete mounted directory"
                exit 1
            fi
            info "Unmounted ${CONTAINER_RUNTIME_MOUNT}"
        fi
        if mountpoint -q "${CONTAINER_RUNTIME_MOUNT}" 2>/dev/null; then
            error "${CONTAINER_RUNTIME_MOUNT} is still mounted — refusing to delete"
            exit 1
        fi
        _remove_fstab_mountpoint "${CONTAINER_RUNTIME_MOUNT}"
        if [[ -L "${CONTAINER_RUNTIME_MOUNT}" ]]; then
            rm -f "${CONTAINER_RUNTIME_MOUNT}"
        elif [[ -d "${CONTAINER_RUNTIME_MOUNT}" ]]; then
            rm -rf "${CONTAINER_RUNTIME_MOUNT}"
        fi
    fi
    info "Removed runtime mount fstab entries — underlying disk/LV NOT wiped (manual step)"

    # Remove loopback image and its fstab entry if present
    if [[ -f "${LOOPBACK_IMG}" ]]; then
        warn "Removing loopback image ${LOOPBACK_IMG} — all container data will be LOST"
        rm -f "${LOOPBACK_IMG}"
        info "Removed loopback image"
    fi
    _remove_fstab_source "${LOOPBACK_IMG}"
    info "Removed loopback image fstab entries"

    systemctl daemon-reload 2>/dev/null || true

    # Remove any leftover Docker config
    rm -rf /etc/docker
    rm -f /etc/modprobe.d/blacklist-nouveau.conf
    update-initramfs -u 2>/dev/null || true
    rm -f "$STATE_FILE"

    success "Uninstall complete — reboot recommended"
    exit 0
fi

# -----------------------------------------------------------------------------
# PREFLIGHT
# -----------------------------------------------------------------------------
CURRENT_PHASE="PREFLIGHT"
header "Preflight checks"

if ! grep -qi ubuntu /etc/os-release 2>/dev/null; then
    warn "This script targets Ubuntu. Detected OS:"
    grep PRETTY_NAME /etc/os-release || true
    confirm "Continue anyway?" || exit 1
fi

UBUNTU_CODENAME=$(lsb_release -cs 2>/dev/null || echo "unknown")
success "OS: Ubuntu ${UBUNTU_CODENAME}"

for cmd in curl gpg lsblk blkid wipefs findmnt df awk sed python3; do
    if ! command -v "$cmd" &>/dev/null; then
        error "Required tool not found: $cmd"
        exit 1
    fi
done
# rsync preferred for data migration but not hard-required (falls back to cp -ax)
command -v rsync &>/dev/null || warn "rsync not found — will use cp for data migration (slower)"
# xfsprogs auto-installed in DISK_SETUP phase if missing
success "Required tools present"

if command -v docker &>/dev/null && [[ "$(state_get DOCKER_INSTALL)" != "complete" ]]; then
    warn "Docker is already installed: $(docker --version)"
    confirm "Re-run installation anyway?" || exit 0
fi

# -----------------------------------------------------------------------------
# HELPERS
# -----------------------------------------------------------------------------
free_gb_on_mount() {
    df -BG "$1" 2>/dev/null | awk 'NR==2{gsub(/G/,"",$4); print $4}' || echo 0
}
lvm_gib_to_int() {
    # vgs --units g returns values like "3626.98g" — strip the unit and floor to int
    echo "$1" | awk '{gsub(/[gG]/,""); printf "%d", $1}'
}

# Accept only positively inspected, unused whole disks. lsblk's dependency
# tree includes both partitions and holders (for example RAID/LVM/crypt devices).
# Probe signatures directly, bypassing blkid's cache, and fail closed on errors.
disk_is_unused() {
    local disk="$1" disk_type topology mounts signatures probe_status
    test -b "$disk" || return 1
    disk_type=$(lsblk -dnro TYPE -- "$disk") || return 1
    [[ "$disk_type" == disk ]] || return 1
    topology=$(lsblk -nro NAME -- "$disk") || return 1
    [[ -n "$topology" && "$topology" != *$'\n'* ]] || return 1
    mounts=$(lsblk -nro MOUNTPOINT -- "$disk") || return 1
    [[ -z "$mounts" ]] || return 1
    signatures=$(wipefs --no-act --noheadings --output TYPE -- "$disk") || return 1
    [[ -z "$signatures" ]] || return 1
    if signatures=$(blkid -p -- "$disk"); then
        return 1
    else
        probe_status=$?
    fi
    [[ "$probe_status" -eq 2 && -z "$signatures" ]]
}

# GPG fingerprint verification helper
verify_gpg_key() {
    local keyfile="$1" expected_fp="$2" label="$3"
    local actual_fps expected_norm
    expected_norm=$(printf '%s' "$expected_fp" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')
    actual_fps=$(gpg --batch --show-keys --with-colons "$keyfile" 2>/dev/null \
        | awk -F: '$1 == "fpr" { print toupper($10) }') || true
    if [[ -z "$actual_fps" ]]; then
        error "Could not read fingerprint from ${label} GPG key (${keyfile})"
        return 1
    fi
    if ! grep -Fxq "$expected_norm" <<< "$actual_fps"; then
        error "${label} GPG key fingerprint mismatch!"
        error "  Expected: ${expected_norm}"
        error "  Got:      $(tr '\n' ' ' <<< "$actual_fps")"
        return 1
    fi
    success "${label} GPG key fingerprint verified"
}

# Compose latest version resolver
get_compose_version() {
    local ver
    ver=$(curl -fsSL --max-time 10 \
        "https://api.github.com/repos/docker/compose/releases/latest" \
        2>/dev/null | grep '"tag_name"' | cut -d'"' -f4) || true
    if [[ -z "$ver" ]]; then
        warn "Could not fetch latest Compose version from GitHub API — falling back to v2.27.1"
        ver="v2.27.1"
    fi
    echo "$ver"
}

# =============================================================================
# PHASE FUNCTIONS
# =============================================================================

# RunPod requires a real LV in the root VG. Root may grow online to 500 GiB;
# shrinking root or converting loop/bind layouts requires offline maintenance.
_runpod_root_vg() {
    local root_device root_type root_name root_size
    root_device=$(findmnt -n -o SOURCE -M /) || return 1
    root_type=$(findmnt -n -o FSTYPE -M /) || return 1
    root_name=$(lvs --noheadings -o lv_name "$root_device") || return 1
    root_name=${root_name//[[:space:]]/}
    root_size=$(lvs --noheadings --units b --nosuffix -o lv_size "$root_device") || return 1
    if [[ "$root_type" != ext4 || "$root_name" != ubuntu-lv ]] ||
        ! awk 'NF {if (NF != 1 || $1 !~ /^[0-9]+([.][0-9]+)?$/ || $1 <= 0 || $1 > 536870912000) exit 1; n++} END {if (n != 1) exit 1}' <<< "$root_size"; then
        error "RunPod requires ext4 ubuntu-lv at /, no larger than 500 GiB. Larger roots need offline rescue shrinking or re-imaging; root will never be shrunk here."
        return 1
    fi
    RUNPOD_ROOT_DEVICE="$root_device"
    RUNPOD_ROOT_BYTES=$(awk '{printf "%.0f", $1}' <<< "$root_size")
    RUNPOD_VG=$(lvs --noheadings -o vg_name "$root_device") || return 1
    RUNPOD_VG=${RUNPOD_VG//[[:space:]]/}
    [[ -n "$RUNPOD_VG" ]] || return 1
    if [[ -n "$FORCE_DISK" || ( -n "$FORCE_VG" && "$FORCE_VG" != "$RUNPOD_VG" ) ]]; then
        error "RunPod requires docker-lv in root VG ${RUNPOD_VG}; --disk and other VGs are unsupported"
        return 1
    fi
}

_runpod_grow_root() {
    local existing_docker_lv="$1" target=536870912000 extent_bytes free_extents inspection
    inspection=$(vgs --noheadings --units b --nosuffix -o vg_extent_size,vg_free_count "$RUNPOD_VG") || return 1
    if ! awk 'NF {if (NF != 2 || $1 !~ /^[0-9]+([.][0-9]+)?$/ || $1 <= 0 || $2 !~ /^[0-9]+$/) exit 1; n++} END {if (n != 1) exit 1}' <<< "$inspection"; then
        error "Cannot verify VG extent size and available space; refusing root growth"
        return 1
    fi
    read -r extent_bytes free_extents <<< "$(awk '{printf "%.0f %s", $1, $2}' <<< "$inspection")"
    if (( target % extent_bytes != 0 )); then
        error "VG extent size cannot represent exactly 500 GiB; manual storage planning required"
        return 1
    fi
    local required_bytes=$(( target - RUNPOD_ROOT_BYTES )) reserve_bytes=0
    if [[ "$existing_docker_lv" != true ]]; then
        reserve_bytes=$(( MIN_CONTAINER_VOL_GB * 1024 * 1024 * 1024 ))
    fi
    if (( free_extents * extent_bytes < required_bytes + reserve_bytes )); then
        error "Not enough free VG space to grow root to 500 GiB and reserve ${MIN_CONTAINER_VOL_GB} GiB for a new docker-lv; no storage changes made"
        return 1
    fi
    local tool
    for tool in lvextend resize2fs; do
        command -v "$tool" &>/dev/null || { error "Required tool missing: ${tool}"; return 1; }
    done
    if (( required_bytes > 0 )); then
        info "Growing ${RUNPOD_ROOT_DEVICE} to 500 GiB using free space in ${RUNPOD_VG}"
        lvextend -L 500G "$RUNPOD_ROOT_DEVICE" || return 1
    fi
    # Also repair a previous run that extended the LV but failed to grow ext4.
    resize2fs "$RUNPOD_ROOT_DEVICE" || return 1
}

_runpod_verify_volume() {
    local device="$1" require_mounted="${2:-false}" uuid actual options
    [[ "$(blkid -s TYPE -o value "$device")" == xfs ]] || {
        error "${device} must already be XFS; refusing to reformat existing data"
        return 1
    }
    xfs_info "$device" | grep -Eq 'ftype=1([[:space:]]|$)' || {
        error "${device} requires XFS ftype=1"
        return 1
    }
    uuid=$(blkid -s UUID -o value "$device") || return 1
    [[ -n "$uuid" ]] || return 1
    if mountpoint -q "$DOCKER_MOUNTPOINT"; then
        actual=$(findmnt -n -o UUID -M "$DOCKER_MOUNTPOINT") || return 1
        [[ "$actual" == "$uuid" && "$(findmnt -n -o FSROOT -M "$DOCKER_MOUNTPOINT")" == / ]] || {
            error "Existing Docker mount is not the root of ${device}; migrate offline first"
            return 1
        }
        options=$(findmnt -n -o OPTIONS -M "$DOCKER_MOUNTPOINT") || return 1
        if [[ ",$options," != *,prjquota,* && ",$options," != *,pquota,* ]]; then
            error "Docker XFS mount needs prjquota; unmount/remount during maintenance first"
            return 1
        fi
    elif [[ "$require_mounted" == true ]]; then
        error "${DOCKER_MOUNTPOINT} is not mounted"
        return 1
    fi
}

_runpod_disk_setup() {
    _runpod_root_vg || return 1
    local device="/dev/${RUNPOD_VG}/docker-lv" uuid free_extents
    # Reject old loop and bind layouts before creating or formatting anything.
    if mountpoint -q "$DOCKER_MOUNTPOINT"; then
        if [[ "$(lsblk -dn -o TYPE "$(findmnt -n -o SOURCE -M "$DOCKER_MOUNTPOINT")")" != lvm ]]; then
            error "RunPod rejects the existing loop/bind layout. Back up and migrate offline or re-image; existing image is preserved."
            return 1
        fi
    fi
    local existing_docker_lv=false
    if lvs "$device" &>/dev/null; then
        _runpod_verify_volume "$device" || return 1
        existing_docker_lv=true
    elif mountpoint -q "$DOCKER_MOUNTPOINT"; then
        error "Docker is mounted from another device; migrate offline first"
        return 1
    fi
    _runpod_grow_root "$existing_docker_lv" || return 1
    if ! lvs "$device" &>/dev/null; then
        free_extents=$(vgs --noheadings -o vg_free_count "$RUNPOD_VG") || return 1
        if ! [[ "$free_extents" =~ ^[[:space:]]*[0-9]+[[:space:]]*$ ]] || (( free_extents < 1 )); then
            error "No free extents in ${RUNPOD_VG}; re-image or shrink root offline in rescue mode"
            return 1
        fi
        command -v mkfs.xfs &>/dev/null || apt-get install -y xfsprogs
        lvcreate -l 100%FREE -n docker-lv "$RUNPOD_VG" || return 1
        mkfs.xfs -n ftype=1 "$device" || return 1
    fi
    _runpod_verify_volume "$device" || return 1
    uuid=$(blkid -s UUID -o value "$device") || return 1
    _prepare_runpod_direct_mount_target
    mkdir -p "$DOCKER_MOUNTPOINT"
    cp -a /etc/fstab "/etc/fstab.runpod.$(date +%Y%m%d%H%M%S).bak"
    sed -i "\|[[:space:]]${DOCKER_MOUNTPOINT}[[:space:]]|d" /etc/fstab
    echo "UUID=${uuid}  ${DOCKER_MOUNTPOINT}  xfs  defaults,noatime,prjquota,nofail  0  0" >> /etc/fstab
    systemctl daemon-reload
    mountpoint -q "$DOCKER_MOUNTPOINT" || mount "$DOCKER_MOUNTPOINT" || return 1
    _runpod_verify_volume "$device" true || return 1
    _migrate_runpod_staged_docker_data || return 1
    _migrate_existing_data || return 1
    _ensure_subdirs_and_bind_mounts || return 1
    success "RunPod docker-lv mounted by UUID at ${DOCKER_MOUNTPOINT}; containerd bind retained"
}

# -----------------------------------------------------------------------------
phase_disk_setup() {
# -----------------------------------------------------------------------------
    CURRENT_PHASE="DISK_SETUP"

    if [[ "${RUNPOD_STORAGE_LAYOUT:-false}" == true ]]; then
        _runpod_disk_setup
        return $?
    fi

    # If the shared volume is already mounted at our target path, migrate any
    # pre-existing root data and verify subdirs and bind mounts before returning
    if mountpoint -q "${CONTAINER_RUNTIME_MOUNT}" 2>/dev/null; then
        success "${CONTAINER_RUNTIME_MOUNT} already mounted — verifying layout..."
        _migrate_existing_data || return 1
        _ensure_subdirs_and_bind_mounts || return 1
        return 0
    fi

    # Check xfsprogs is available for mkfs.xfs
    if ! command -v mkfs.xfs &>/dev/null; then
        info "Installing xfsprogs..."
        apt-get install -y xfsprogs
    fi

    local setup_method="none"
    local selected_disk="" selected_vg=""
    local free_disks=() free_vgs=()

    # Explicit choices are validated before discovery and never fall back.
    if [[ -n "$FORCE_DISK" && -n "$FORCE_VG" ]]; then
        error "--disk and --vg are mutually exclusive"
        return 1
    fi
    if [[ -n "$FORCE_DISK" ]]; then
        if ! disk_is_unused "$FORCE_DISK"; then
            error "Refusing --disk ${FORCE_DISK}: not a verified blank, unused whole disk"
            return 1
        fi
        selected_disk="$FORCE_DISK"
        setup_method="disk"
    elif [[ -n "$FORCE_VG" ]]; then
        local vg_free
        if ! vg_free=$(vgs --noheadings --units g --nosuffix -o vg_free -- "$FORCE_VG"); then
            error "Cannot inspect requested VG ${FORCE_VG}"
            return 1
        fi
        if ! awk 'NF { if (NF != 1 || $1 !~ /^[0-9]+([.][0-9]+)?$/ || $1 < 1) exit 1; rows++ } END { if (rows != 1) exit 1 }' <<< "$vg_free"; then
            error "Requested VG ${FORCE_VG} has no usable free space or invalid inspection output"
            return 1
        fi
        selected_vg="$FORCE_VG"
        setup_method="lvm"
    else
        local disk_listing disk size size_gb
        info "Scanning for blank, unused whole disks..."
        if ! disk_listing=$(lsblk -dno NAME,TYPE); then
            error "Cannot inspect block devices; refusing automatic storage selection"
            return 1
        fi
        while IFS= read -r disk; do
            [[ -n "$disk" ]] || continue
            if disk_is_unused "/dev/${disk}"; then
                size=$(lsblk -bdno SIZE "/dev/${disk}") || continue
                [[ "$size" =~ ^[0-9]+$ ]] || continue
                size_gb=$(( size / 1024 / 1024 / 1024 ))
                (( size_gb > 0 )) || continue
                free_disks+=("/dev/${disk}:${size_gb}GB")
                info "  Blank disk: /dev/${disk} (${size_gb} GB)"
            fi
        done < <(awk '$2=="disk"{print $1}' <<< "$disk_listing")

        if command -v vgs &>/dev/null; then
            local vg_listing line vg_name free_str free_gb
            info "Scanning LVM VGs for free space..."
            if ! vg_listing=$(vgs --noheadings --units g -o vg_name,vg_free); then
                error "Cannot inspect LVM free space; refusing automatic storage selection"
                return 1
            fi
            while read -r vg_name free_str; do
                [[ -n "$vg_name" ]] || continue
                [[ "$free_str" =~ ^[0-9]+([.][0-9]+)?[gG]?$ ]] || continue
                free_gb=$(lvm_gib_to_int "$free_str")
                if (( free_gb > 0 )); then
                    free_vgs+=("${vg_name}:${free_gb}GB")
                    info "  VG '${vg_name}': ~${free_gb} GB free"
                fi
            done <<< "$vg_listing"
        fi
    fi

    # --- Disk selection ---
    if [[ "$setup_method" == "none" && ${#free_disks[@]} -gt 0 ]]; then
        if [[ "$NON_INTERACTIVE" == true ]] || [[ -n "$FORCE_DISK" ]]; then
            if [[ -n "$FORCE_DISK" ]]; then
                selected_disk="$FORCE_DISK"
            else
                local largest=0
                for entry in "${free_disks[@]}"; do
                    local dev sz sz_num
                    dev="${entry%%:*}"; sz="${entry##*:}"; sz_num="${sz//GB/}"
                    if (( sz_num > largest )); then largest=$sz_num; selected_disk="$dev"; fi
                done
                info "(auto) Selected largest free disk: ${selected_disk} (${largest} GB)"
            fi
            setup_method="disk"
        else
            echo
            echo -e "${BOLD}Free disks available:${RESET}"
            local idx=1
            declare -A disk_map
            for entry in "${free_disks[@]}"; do
                local dev sz; dev="${entry%%:*}"; sz="${entry##*:}"
                echo "  $idx) $dev  ($sz)"
                disk_map[$idx]="$dev"; (( idx++ ))
            done
            echo "  $idx) Skip — use LVM or root instead"
            while true; do
                read -rp "$(echo -e "${YELLOW}Select disk for container runtime [1-${idx}]: ${RESET}")" choice
                [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= idx )) && break
                warn "Enter a number between 1 and ${idx}"
            done
            if (( choice < idx )); then
                selected_disk="${disk_map[$choice]}"; setup_method="disk"
            fi
        fi
    fi

    # --- LVM VG selection ---
    if [[ "$setup_method" == "none" ]] && [[ ${#free_vgs[@]} -gt 0 ]]; then
        if [[ "$NON_INTERACTIVE" == true ]] || [[ -n "$FORCE_VG" ]]; then
            if [[ -n "$FORCE_VG" ]]; then
                selected_vg="$FORCE_VG"
            else
                local largest=0
                for entry in "${free_vgs[@]}"; do
                    local vg sz sz_num
                    vg="${entry%%:*}"; sz="${entry##*:}"; sz_num="${sz//GB/}"
                    if (( sz_num > largest )); then largest=$sz_num; selected_vg="$vg"; fi
                done
                info "(auto) Selected VG with most free space: ${selected_vg} (${largest} GB)"
            fi
            setup_method="lvm"
        else
            echo
            echo -e "${BOLD}LVM VGs with free space:${RESET}"
            local idx=1
            declare -A vg_map
            for entry in "${free_vgs[@]}"; do
                local vg sz alloc_gb
                vg="${entry%%:*}"; sz="${entry##*:}"
                alloc_gb=$(( ${sz//GB/} * LVM_USE_PCT / 100 ))
                echo "  $idx) $vg  (free: $sz → allocate ~${alloc_gb} GB at ${LVM_USE_PCT}%)"
                vg_map[$idx]="$vg"; (( idx++ ))
            done
            echo "  $idx) Skip — install on root"
            while true; do
                read -rp "$(echo -e "${YELLOW}Select VG for container runtime [1-${idx}]: ${RESET}")" choice
                [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= idx )) && break
                warn "Enter a number between 1 and ${idx}"
            done
            if (( choice < idx )); then
                selected_vg="${vg_map[$choice]}"; setup_method="lvm"
            fi
        fi
    fi

    # --- Scenario D: loopback image on root ─────────────────────────────────
    # No dedicated disk or LVM space found. Create a fully pre-allocated XFS
    # image file on root, attach it via loop device, and mount it at
    # CONTAINER_RUNTIME_MOUNT. This provides the same XFS features (reflink,
    # prjquota) and bind-mount layout as a real block device while keeping
    # container data isolated from root.
    if [[ "$setup_method" == "none" ]]; then
        warn "No free disks or LVM space found — will create a loopback image on root"
        df -h /
        local root_free; root_free=$(free_gb_on_mount /)
        if (( root_free < MIN_ROOT_FREE_GB )); then
            error "Root only has ${root_free} GB free — need at least ${MIN_ROOT_FREE_GB} GB to create a loopback image"
            exit 1
        fi
        local img_size_gb
        img_size_gb=$(( root_free * LOOPBACK_IMG_PCT / 100 ))
        warn "Loopback image: ${LOOPBACK_IMG} (${img_size_gb} GB — ${LOOPBACK_IMG_PCT}% of ${root_free} GB free)"
        warn "This is NOT recommended for production GPU/ML workloads — use a dedicated disk when possible"
        confirm "Create ${img_size_gb} GB loopback image on root?" || { info "Aborted."; exit 0; }
        _provision_loopback_image "${img_size_gb}"
        return 0
    fi

    # --- Format and mount the shared XFS volume ---
    local device
    if [[ "$setup_method" == "disk" ]]; then
        # Recheck immediately before formatting in case device state changed.
        if ! disk_is_unused "$selected_disk"; then
            error "Refusing to format ${selected_disk}: disk is in use, has signatures, or inspection failed"
            return 1
        fi
        info "Formatting ${selected_disk} as XFS (reflink=1, ftype=1)..."
        mkfs.xfs \
            -L container_rt \
            -m reflink=1 \
            -i maxpct=25 \
            "${selected_disk}"
        device="${selected_disk}"

    elif [[ "$setup_method" == "lvm" ]]; then
        local lv_name="container_rt"
        local lv_path="/dev/${selected_vg}/${lv_name}"
        if lvdisplay "${lv_path}" &>/dev/null; then
            error "LV ${lv_path} already exists; refusing to reformat. Inspect and recover its existing filesystem manually."
            return 1
        else
            info "Creating LV using ${LVM_USE_PCT}% of free space in ${selected_vg}..."
            lvcreate -l "${LVM_USE_PCT}%FREE" -n "${lv_name}" "${selected_vg}" || return 1
        fi
        info "Formatting ${lv_path} as XFS (reflink=1, ftype=1)..."
        mkfs.xfs \
            -L container_rt \
            -m reflink=1 \
            -i maxpct=25 \
            "${lv_path}"
        device="${lv_path}"
    fi

    local uuid
    uuid=$(blkid -s UUID -o value "${device}")
    info "Volume UUID: ${uuid}"

    # Create mountpoint and add fstab entry
    # noatime:  skip access time updates — improves I/O performance
    # nofail:   don't halt boot if volume is missing
    # prjquota: enable project quota support (required by vast.ai / Docker quota features)
    _prepare_runpod_direct_mount_target
    mkdir -p "${CONTAINER_RUNTIME_MOUNT}"
    if ! grep -q "UUID=${uuid}" /etc/fstab; then
        if [[ "$RUNPOD_STORAGE_LAYOUT" == true ]]; then
            sed -i "\|[[:space:]]${DOCKER_MOUNTPOINT}[[:space:]]|d" /etc/fstab
            sed -i "\|[[:space:]]${CONTAINERD_MOUNTPOINT}[[:space:]]|d" /etc/fstab
            echo "UUID=${uuid}  ${DOCKER_MOUNTPOINT}  xfs  defaults,noatime,nofail,prjquota  0  2" \
                >> /etc/fstab
        else
            echo "UUID=${uuid}  ${CONTAINER_RUNTIME_MOUNT}  xfs  defaults,noatime,nofail,prjquota  0  2" \
                >> /etc/fstab
        fi
        info "Added fstab entry for UUID=${uuid} (with prjquota)"
    else
        # Ensure prjquota is present on any existing entry for this UUID
        if ! grep -q "UUID=${uuid}.*prjquota" /etc/fstab; then
            sed -i "s|UUID=${uuid}\(.*xfs.*\)defaults\(.*\)|UUID=${uuid}\1defaults,prjquota\2|" /etc/fstab
            warn "Updated existing fstab entry to add prjquota for UUID=${uuid}"
        else
            info "fstab entry for UUID=${uuid} already present with prjquota"
        fi
    fi

    # Mount now
    mount -a
    success "Mounted ${device} → ${CONTAINER_RUNTIME_MOUNT} (XFS, reflink enabled, prjquota)"

    # Verify volume size
    local vol_free; vol_free=$(free_gb_on_mount "${CONTAINER_RUNTIME_MOUNT}")
    if (( vol_free < MIN_CONTAINER_VOL_GB )); then
        warn "Volume only ${vol_free} GB free — recommend at least ${MIN_CONTAINER_VOL_GB} GB for GPU workloads"
    fi

    # Migrate any existing data from root, then create subdirs and bind mounts
    _migrate_runpod_staged_docker_data
    _migrate_existing_data
    _ensure_subdirs_and_bind_mounts

    success "Container runtime volume ready: ${vol_free} GB at ${CONTAINER_RUNTIME_MOUNT}"
    if [[ "$RUNPOD_STORAGE_LAYOUT" == true ]]; then
        info "  Docker data:     ${DOCKER_DATA_DIR}  (XFS mountpoint)"
        info "  containerd data: ${CONTAINERD_DATA_DIR}  (← bind mount at ${CONTAINERD_MOUNTPOINT})"
    else
        info "  Docker data:     ${DOCKER_DATA_DIR}  (← bind mount at ${DOCKER_MOUNTPOINT})"
        info "  containerd data: ${CONTAINERD_DATA_DIR}  (← bind mount at ${CONTAINERD_MOUNTPOINT})"
    fi
}

# -----------------------------------------------------------------------------
# Helper: provision a fully pre-allocated XFS loopback image on the root
# filesystem and register it in /etc/fstab for automatic mounting at boot.
#
# fstab handles the full mount chain natively:
#   1. loop mount  — kernel calls losetup itself when it sees the loop option
#   2. bind mounts — processed after the loop mount, in fstab order
# No systemd service or helper scripts are required.
# -----------------------------------------------------------------------------
_provision_loopback_image() {
    local img_size_gb="$1"
    local img_path="${LOOPBACK_IMG}"

    # Idempotent: if already mounted, just verify the bind mounts are in place
    if mountpoint -q "${CONTAINER_RUNTIME_MOUNT}" 2>/dev/null; then
        success "${CONTAINER_RUNTIME_MOUNT} already mounted from loopback — verifying layout..."
        _migrate_existing_data
        _ensure_subdirs_and_bind_mounts
        return 0
    fi

    # Create the image file — fully pre-allocated (not sparse) so XFS gets
    # contiguous space and prjquota accounting is accurate from the start.
    # fallocate is instant; falls back to dd if the fs doesn't support it.
    if [[ -f "${img_path}" ]]; then
        warn "Loopback image already exists at ${img_path}"
        confirm "Delete and recreate existing loopback image? ALL DATA IN IMAGE LOST." || exit 1
        rm -f "${img_path}"
    fi

    info "Pre-allocating ${img_size_gb} GB image at ${img_path}..."
    if fallocate -l "${img_size_gb}G" "${img_path}" 2>/dev/null; then
        success "Image pre-allocated with fallocate (${img_size_gb} GB)"
    else
        warn "fallocate not supported — falling back to dd (this will take a while)..."
        dd if=/dev/zero of="${img_path}" bs=1G count="${img_size_gb}" status=progress
        success "Image created with dd (${img_size_gb} GB)"
    fi
    chmod 600 "${img_path}"

    # Format as XFS — same flags as a real block device
    info "Formatting loopback image as XFS (reflink=1, ftype=1, prjquota)..."
    mkfs.xfs -f \
        -L container_rt \
        -m reflink=1 \
        -i maxpct=25 \
        "${img_path}"
    success "XFS formatted: ${img_path}"

    # Mount now for this session (fstab will handle subsequent boots)
    _prepare_runpod_direct_mount_target
    mkdir -p "${CONTAINER_RUNTIME_MOUNT}"
    mount -o loop,noatime,prjquota "${img_path}" "${CONTAINER_RUNTIME_MOUNT}"
    success "Mounted ${img_path} → ${CONTAINER_RUNTIME_MOUNT} (XFS loopback, prjquota)"

    # Register the loop mount in fstab.
    # The kernel's loop option handles losetup automatically — no helper needed.
    # nofail: don't block boot if the image file is somehow missing.
    if ! grep -q "${img_path}" /etc/fstab; then
        if [[ "$RUNPOD_STORAGE_LAYOUT" == true ]]; then
            sed -i "\|[[:space:]]${DOCKER_MOUNTPOINT}[[:space:]]|d" /etc/fstab
        fi
        echo "${img_path}  ${CONTAINER_RUNTIME_MOUNT}  xfs  loop,noatime,prjquota,nofail  0  0" \
            >> /etc/fstab
        info "Added fstab loop mount: ${img_path} → ${CONTAINER_RUNTIME_MOUNT}"
    else
        info "fstab loop entry already present for ${img_path}"
    fi

    # Verify size
    local vol_free; vol_free=$(free_gb_on_mount "${CONTAINER_RUNTIME_MOUNT}")
    if (( vol_free < MIN_CONTAINER_VOL_GB )); then
        warn "Loopback volume only ${vol_free} GB — recommend at least ${MIN_CONTAINER_VOL_GB} GB for GPU workloads"
    fi

    # Migrate existing data then set up bind mounts + fstab entries.
    # _ensure_subdirs_and_bind_mounts appends the two bind entries after the
    # loop mount entry already written above, so fstab ordering is guaranteed:
    #   line N:   image → /data/container-runtime  (loop)
    #   line N+1: /data/container-runtime/docker    → /var/lib/docker   (bind)
    #   line N+2: /data/container-runtime/containerd → /var/lib/containerd (bind)
    _migrate_runpod_staged_docker_data
    _migrate_existing_data
    _ensure_subdirs_and_bind_mounts

    success "Loopback container runtime ready: ${vol_free} GB at ${CONTAINER_RUNTIME_MOUNT}"
    info "  Image:           ${img_path} (${img_size_gb} GB, fully allocated)"
    if [[ "$RUNPOD_STORAGE_LAYOUT" == true ]]; then
        info "  Docker data:     ${DOCKER_DATA_DIR}  (loop-backed XFS mountpoint)"
        info "  containerd data: ${CONTAINERD_DATA_DIR}  (← bind mount at ${CONTAINERD_MOUNTPOINT})"
        info "  fstab entries:   loop mount + containerd bind mount — active on every boot"
    else
        info "  Docker data:     ${DOCKER_DATA_DIR}  (← bind mount at ${DOCKER_MOUNTPOINT})"
        info "  containerd data: ${CONTAINERD_DATA_DIR}  (← bind mount at ${CONTAINERD_MOUNTPOINT})"
        info "  fstab entries:   loop mount + 2 bind mounts — active on every boot"
    fi
}

# -----------------------------------------------------------------------------
# Helper: when the RunPod-compatible layout is requested, /var/lib/docker itself
# becomes the XFS mountpoint. Existing Docker data must be staged before the
# mount hides that directory, then copied back after the new volume is mounted.
# -----------------------------------------------------------------------------
_prepare_runpod_direct_mount_target() {
    [[ "$RUNPOD_STORAGE_LAYOUT" == true ]] || return 0
    RUNPOD_STAGED_DOCKER_DIR=""

    if mountpoint -q "${DOCKER_MOUNTPOINT}" 2>/dev/null; then
        return 0
    fi

    if [[ -L "${DOCKER_MOUNTPOINT}" ]]; then
        warn "${DOCKER_MOUNTPOINT} is a symlink — removing before direct mount"
        rm -f "${DOCKER_MOUNTPOINT}"
    elif [[ -d "${DOCKER_MOUNTPOINT}" ]]; then
        local item_count
        item_count=$(find "${DOCKER_MOUNTPOINT}" -maxdepth 1 -mindepth 1 2>/dev/null | wc -l)
        if (( item_count > 0 )); then
            for svc in docker.socket docker containerd; do
                if systemctl is-active --quiet "$svc" 2>/dev/null; then
                    info "Stopping ${svc} before staging ${DOCKER_MOUNTPOINT}..."
                    systemctl stop "$svc"
                fi
            done
            local staged_dir="${DOCKER_MOUNTPOINT}.pre-migration.$(date +%Y%m%d%H%M%S).$$.bak"
            warn "Existing data found in ${DOCKER_MOUNTPOINT} (${item_count} items) — staging to ${staged_dir} before direct mount"
            mv "${DOCKER_MOUNTPOINT}" "${staged_dir}"
            RUNPOD_STAGED_DOCKER_DIR="${staged_dir}"
        else
            rm -rf "${DOCKER_MOUNTPOINT}"
            info "${DOCKER_MOUNTPOINT} was empty — removed before direct mount"
        fi
    fi

    mkdir -p "${DOCKER_MOUNTPOINT}"
}

_migrate_runpod_staged_docker_data() {
    [[ "$RUNPOD_STORAGE_LAYOUT" == true ]] || return 0

    local backup="${RUNPOD_STAGED_DOCKER_DIR:-}"
    [[ -n "${backup}" && -d "${backup}" ]] || return 0

    local item_count
    item_count=$(find "${backup}" -maxdepth 1 -mindepth 1 2>/dev/null | wc -l)
    (( item_count > 0 )) || { RUNPOD_STAGED_DOCKER_DIR=""; return 0; }

    warn "Migrating staged Docker data from ${backup} to ${DOCKER_DATA_DIR}..."
    if command -v rsync &>/dev/null; then
        rsync -aHSx "${backup}/" "${DOCKER_DATA_DIR}/"
    else
        cp -ax "${backup}/." "${DOCKER_DATA_DIR}/"
    fi
    local migrated_backup="${backup}.migrated"
    mv "${backup}" "${migrated_backup}"
    RUNPOD_STAGED_DOCKER_DIR=""
    success "Migrated ${backup} → ${DOCKER_DATA_DIR} (archived at ${migrated_backup})"
}

# -----------------------------------------------------------------------------
# Helper: migrate existing /var/lib/docker and /var/lib/containerd data
# to the new volume before bind-mounting. Called only when the volume is freshly
# mounted and the source paths are real directories (not yet bind mountpoints).
# -----------------------------------------------------------------------------
_migrate_existing_data() {
    for src_path in "${DOCKER_MOUNTPOINT}" "${CONTAINERD_MOUNTPOINT}"; do
        # Only migrate if the path exists, is a real directory (not a symlink),
        # and has actual content
        if mountpoint -q "${src_path}" 2>/dev/null; then
            info "${src_path} is already a mountpoint — skipping migration"
        elif [[ -d "${src_path}" ]] && [[ ! -L "${src_path}" ]]; then
            local item_count
            item_count=$(find "${src_path}" -maxdepth 1 -mindepth 1 2>/dev/null | wc -l)
            if (( item_count > 0 )); then
                local dest
                if [[ "${src_path}" == "${DOCKER_MOUNTPOINT}" ]]; then
                    dest="${DOCKER_DATA_DIR}"
                else
                    dest="${CONTAINERD_DATA_DIR}"
                fi
                warn "Existing data found in ${src_path} (${item_count} items) — migrating to ${dest}..."

                # Stop services before touching their data
                for svc in docker.socket docker containerd; do
                    if systemctl is-active --quiet "$svc" 2>/dev/null; then
                        info "Stopping ${svc} for migration..."
                        systemctl stop "$svc"
                    fi
                done

                mkdir -p "${dest}"
                # rsync: archive mode, hard-link preservation, sparse file support
                if command -v rsync &>/dev/null; then
                    rsync -aHSx "${src_path}/" "${dest}/"
                else
                    cp -ax "${src_path}/." "${dest}/"
                fi

                # Rename the original to a unique backup rather than deleting immediately
                local backup_dir="${src_path}.pre-migration.$(date +%Y%m%d%H%M%S).$$.bak"
                mv "${src_path}" "${backup_dir}"
                success "Migrated ${src_path} → ${dest} (backup: ${backup_dir})"
            else
                # Empty directory — just remove it so we can create the bind mount cleanly
                rm -rf "${src_path}"
                info "${src_path} was empty — removed"
            fi
        elif [[ -L "${src_path}" ]]; then
            info "${src_path} is already a symlink — it will be replaced with a bind mount"
        fi
    done
}

# -----------------------------------------------------------------------------
# Helper: create subdirectories on the volume and bind-mount them at the
# canonical /var/lib paths. Bind mounts are registered in /etc/fstab so they
# survive reboots — this applies to both real block/LVM devices and loopback
# mounts (the loopback image fstab entry is written first in
# _provision_loopback_image, so fstab ordering is: loop → bind → bind).
# Idempotent — safe to call on re-runs.
# -----------------------------------------------------------------------------
_ensure_subdirs_and_bind_mounts() {
    # Create subdirs on the volume with correct ownership
    mkdir -p "${DOCKER_DATA_DIR}" "${CONTAINERD_DATA_DIR}"
    chmod 710 "${DOCKER_DATA_DIR}"
    chmod 710 "${CONTAINERD_DATA_DIR}"

    if [[ "$RUNPOD_STORAGE_LAYOUT" == true ]]; then
        if mountpoint -q "${DOCKER_MOUNTPOINT}" 2>/dev/null; then
            info "${DOCKER_MOUNTPOINT} already mounted as runtime volume"
        else
            error "${DOCKER_MOUNTPOINT} is not mounted — RunPod storage layout is incomplete"
            return 1
        fi

        sed -i "\|[[:space:]]${CONTAINERD_MOUNTPOINT}[[:space:]]|d" /etc/fstab
        if ! grep -q "^${CONTAINERD_DATA_DIR}[[:space:]]" /etc/fstab; then
            echo "${CONTAINERD_DATA_DIR}  ${CONTAINERD_MOUNTPOINT}  none  bind,nofail  0  0" >> /etc/fstab
            info "Added fstab bind mount: ${CONTAINERD_DATA_DIR} → ${CONTAINERD_MOUNTPOINT}"
        else
            info "fstab bind mount already present: ${CONTAINERD_DATA_DIR} → ${CONTAINERD_MOUNTPOINT}"
        fi

        if mountpoint -q "${CONTAINERD_MOUNTPOINT}" 2>/dev/null; then
            info "${CONTAINERD_MOUNTPOINT} already mounted"
        else
            if [[ -L "${CONTAINERD_MOUNTPOINT}" ]]; then
                rm -f "${CONTAINERD_MOUNTPOINT}"
            fi
            [[ -d "${CONTAINERD_MOUNTPOINT}" ]] || mkdir -p "${CONTAINERD_MOUNTPOINT}"
            mount --bind "${CONTAINERD_DATA_DIR}" "${CONTAINERD_MOUNTPOINT}"
            success "Bind-mounted: ${CONTAINERD_DATA_DIR} → ${CONTAINERD_MOUNTPOINT}"
        fi
        return 0
    fi

    # Helper: set up one bind mount entry
    # Usage: _setup_bind_mount <source> <target>
    _setup_bind_mount() {
        local src="$1" tgt="$2"

        # Remove any existing symlink at the target path
        if [[ -L "${tgt}" ]]; then
            warn "${tgt} is a symlink — removing and replacing with bind mount"
            rm -f "${tgt}"
        fi

        # Ensure the target mountpoint directory exists
        if [[ ! -d "${tgt}" ]]; then
            mkdir -p "${tgt}"
            info "Created mountpoint directory: ${tgt}"
        fi

        # Register in fstab if not already present (idempotent)
        if ! grep -q "^${src}[[:space:]]" /etc/fstab; then
            echo "${src}  ${tgt}  none  bind,nofail  0  0" >> /etc/fstab
            info "Added fstab bind mount: ${src} → ${tgt}"
        else
            info "fstab bind mount already present: ${src} → ${tgt}"
        fi

        # Mount now if not already mounted
        if mountpoint -q "${tgt}" 2>/dev/null; then
            info "${tgt} already mounted"
        else
            mount --bind "${src}" "${tgt}"
            success "Bind-mounted: ${src} → ${tgt}"
        fi
    }

    _setup_bind_mount "${DOCKER_DATA_DIR}"    "${DOCKER_MOUNTPOINT}"
    _setup_bind_mount "${CONTAINERD_DATA_DIR}" "${CONTAINERD_MOUNTPOINT}"
}

# -----------------------------------------------------------------------------
phase_docker_install() {
# -----------------------------------------------------------------------------
    CURRENT_PHASE="DOCKER_INSTALL"

    info "Adding Docker APT repository..."
    mkdir -p /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
        | gpg --batch --yes --dearmor -o /etc/apt/keyrings/docker.gpg
    chmod a+r /etc/apt/keyrings/docker.gpg

    # Verify Docker GPG key fingerprint
    verify_gpg_key "/etc/apt/keyrings/docker.gpg" "$DOCKER_GPG_FP" "Docker"

    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
https://download.docker.com/linux/ubuntu ${UBUNTU_CODENAME} stable" \
        | tee /etc/apt/sources.list.d/docker.list > /dev/null

    apt-get update -qq
    info "Installing docker-ce, docker-ce-cli, containerd.io..."
    apt-get install -y docker-ce docker-ce-cli containerd.io

    systemctl enable --now docker.service
    systemctl enable --now containerd.service
    success "Docker installed: $(docker --version)"

    TARGET_USER="${SUDO_USER:-}"
    if [[ -n "$TARGET_USER" ]]; then
        usermod -aG docker "$TARGET_USER"
        success "Added '${TARGET_USER}' to docker group (re-login required)"
    else
        warn "Could not determine non-root user — run: sudo usermod -aG docker \$USER"
    fi
}

# -----------------------------------------------------------------------------
phase_daemon_config() {
# -----------------------------------------------------------------------------
    CURRENT_PHASE="DAEMON_CONFIG"

    local storage_driver="overlay2"
    if mountpoint -q "${CONTAINER_RUNTIME_MOUNT}" 2>/dev/null; then
        local fs_type
        fs_type=$(df -T "${CONTAINER_RUNTIME_MOUNT}" | awk 'NR==2{print $2}')
        case "$fs_type" in
            xfs)   storage_driver="overlay2" ;;  # overlay2 on XFS requires ftype=1 (set at format time)
            btrfs) storage_driver="btrfs" ;;
            zfs)   storage_driver="zfs" ;;
            *)     storage_driver="overlay2" ;;
        esac
        info "Volume filesystem: ${fs_type} → storage driver: ${storage_driver}"
    else
        info "No dedicated volume — storage driver: ${storage_driver} (root)"
    fi

    mkdir -p /etc/docker
    if [[ -f "${DAEMON_JSON}" ]]; then
        warn "${DAEMON_JSON} already exists — backing up to ${DAEMON_JSON}.bak"
        cp "${DAEMON_JSON}" "${DAEMON_JSON}.bak"
    fi

    # data-root points to the docker subdir on the shared XFS volume
    python3 - <<PYEOF
import json
cfg = {
    "log-driver": "json-file",
    "log-opts": {"max-size": "100m", "max-file": "3"},
    "storage-driver": "${storage_driver}",
    "data-root": "${DOCKER_DATA_DIR}"
}
with open("${DAEMON_JSON}", "w") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
PYEOF

    # Validate
    if python3 -c "import json; json.load(open('${DAEMON_JSON}'))"; then
        success "daemon.json valid"
    else
        error "daemon.json JSON validation failed"
        return 1
    fi

    systemctl restart docker
    success "Daemon configured: data-root=${DOCKER_DATA_DIR}, log-rotation=100m×3, storage=${storage_driver}"
}

# -----------------------------------------------------------------------------
phase_compose_install() {
# -----------------------------------------------------------------------------
    CURRENT_PHASE="COMPOSE_INSTALL"
    [[ "$WITH_COMPOSE" == true ]] || { info "Compose not requested — skipping"; return 0; }

    local compose_version
    compose_version=$(get_compose_version)
    info "Installing Docker Compose ${compose_version}..."

    local compose_arch
    compose_arch=$(dpkg --print-architecture)
    case "$compose_arch" in
        amd64) compose_arch="x86_64" ;;
        arm64) compose_arch="aarch64" ;;
        armhf) compose_arch="armv7" ;;
    esac

    local compose_dir="/usr/local/lib/docker/cli-plugins"
    local compose_bin="${compose_dir}/docker-compose"
    local base_url="https://github.com/docker/compose/releases/download/${compose_version}"
    local compose_url="${base_url}/docker-compose-linux-${compose_arch}"
    local checksum_url="${base_url}/docker-compose-linux-${compose_arch}.sha256"

    mkdir -p "${compose_dir}"
    local tmp_bin; tmp_bin=$(mktemp)
    local tmp_sum; tmp_sum=$(mktemp)

    info "Downloading Docker Compose binary..."
    curl -fsSL "${compose_url}"  -o "${tmp_bin}"
    info "Downloading SHA256 checksum..."
    curl -fsSL "${checksum_url}" -o "${tmp_sum}"

    # Verify checksum
    local expected_sum actual_sum
    expected_sum=$(awk '{print $1}' "${tmp_sum}")
    actual_sum=$(sha256sum "${tmp_bin}" | awk '{print $1}')
    if [[ "$expected_sum" != "$actual_sum" ]]; then
        rm -f "$tmp_bin" "$tmp_sum"
        error "Docker Compose checksum mismatch!"
        error "  Expected: ${expected_sum}"
        error "  Got:      ${actual_sum}"
        return 1
    fi
    success "Docker Compose checksum verified"

    mv "${tmp_bin}" "${compose_bin}"
    chmod +x "${compose_bin}"
    rm -f "$tmp_sum"

    if docker compose version &>/dev/null; then
        success "Docker Compose installed: $(docker compose version)"
    else
        warn "Binary installed but 'docker compose version' failed — check ${compose_bin}"
    fi
}

# -----------------------------------------------------------------------------
phase_nvidia_toolkit() {
# -----------------------------------------------------------------------------
    CURRENT_PHASE="NVIDIA_TOOLKIT"

    if [[ "$SKIP_NVIDIA_TOOLKIT" == true ]]; then
        info "Skipping NVIDIA Container Toolkit by request"
        return 0
    fi

    if command -v nvidia-smi &>/dev/null && nvidia-smi &>/dev/null; then
        success "NVIDIA driver: $(nvidia-smi --query-gpu=driver_version \
            --format=csv,noheader | head -1)"
    else
        warn "NVIDIA driver not detected — toolkit will install but GPU containers"
        warn "will not work until driver is installed and host is rebooted"
        if [[ "$NON_INTERACTIVE" == false ]]; then
            confirm "Continue installing NVIDIA Container Toolkit anyway?" || {
                info "Skipping NVIDIA Container Toolkit"
                SKIP_NVIDIA_TOOLKIT=true
                return 0
            }
        fi
    fi

    info "Adding NVIDIA APT repository..."
    curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
        | gpg --batch --yes --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg

    verify_gpg_key \
        "/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg" \
        "$NVIDIA_GPG_FP" "NVIDIA"

    local host_arch tmp_nvidia_list
    host_arch=$(dpkg --print-architecture)
    tmp_nvidia_list=$(mktemp)
    if ! curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
        | sed -e 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
              -e "s/\$(ARCH)/${host_arch}/g" > "$tmp_nvidia_list"; then
        rm -f "$tmp_nvidia_list"
        error "Failed to download NVIDIA Container Toolkit APT repository list"
        return 1
    fi
    if [[ ! -s "$tmp_nvidia_list" ]]; then
        rm -f "$tmp_nvidia_list"
        error "Downloaded NVIDIA Container Toolkit APT repository list is empty"
        return 1
    fi
    install -m 0644 "$tmp_nvidia_list" /etc/apt/sources.list.d/nvidia-container-toolkit.list
    rm -f "$tmp_nvidia_list"

    apt-get update -qq
    apt-get install -y nvidia-container-toolkit

    info "Configuring NVIDIA runtime..."
    nvidia-ctk runtime configure --runtime=docker

    # Patch daemon.json to set default-runtime=nvidia
    if [[ -f "${DAEMON_JSON}" ]]; then
        python3 - <<'PYEOF'
import json
with open('/etc/docker/daemon.json') as f:
    cfg = json.load(f)
cfg['default-runtime'] = 'nvidia'
with open('/etc/docker/daemon.json', 'w') as f:
    json.dump(cfg, f, indent=2)
    f.write('\n')
PYEOF
        info "Set default-runtime=nvidia in ${DAEMON_JSON}"
    fi

    systemctl restart docker
    success "NVIDIA Container Toolkit installed"
}

# -----------------------------------------------------------------------------
phase_nouveau_blacklist() {
# -----------------------------------------------------------------------------
    CURRENT_PHASE="NOUVEAU_BLACKLIST"

    if [[ "$SKIP_NOUVEAU_BLACKLIST" == true ]]; then
        info "Skipping Nouveau blacklist by request"
        return 0
    fi

    local blacklist_file="/etc/modprobe.d/blacklist-nouveau.conf"
    if grep -q "blacklist nouveau" "$blacklist_file" 2>/dev/null; then
        info "Nouveau already blacklisted — skipping"
        return 0
    fi
    echo "blacklist nouveau"        >> "$blacklist_file"
    echo "options nouveau modeset=0" >> "$blacklist_file"
    update-initramfs -u
    success "Nouveau blacklisted — reboot required to take effect"
}

# =============================================================================
# MAIN — run phases
# =============================================================================
run_phase "DISK_SETUP"        "Disk & volume setup"              phase_disk_setup
run_phase "DOCKER_INSTALL"    "Installing Docker CE"             phase_docker_install
run_phase "DAEMON_CONFIG"     "Configuring Docker daemon"        phase_daemon_config
run_phase "COMPOSE_INSTALL"   "Installing Docker Compose"        phase_compose_install
run_phase "NVIDIA_TOOLKIT"    "Installing NVIDIA Container Toolkit" phase_nvidia_toolkit
run_phase "NOUVEAU_BLACKLIST" "Blacklisting Nouveau driver"      phase_nouveau_blacklist

# =============================================================================
# POST-INSTALL VALIDATION
# =============================================================================
CURRENT_PHASE="VALIDATION"
header "Post-install validation"

info "Checking Docker daemon..."
if docker info &>/dev/null; then
    success "Docker daemon reachable"
else
    error "Docker daemon is not reachable"
    error "Check: systemctl status docker --no-pager -l"
    error "Check: journalctl -u docker -n 100 --no-pager"
    exit 1
fi

info "Running hello-world container..."
if docker run --rm hello-world &>/dev/null; then
    success "docker run hello-world — OK"
else
    warn "hello-world failed — check: journalctl -u docker"
fi

if nvidia-ctk --version &>/dev/null; then
    success "nvidia-ctk: $(nvidia-ctk --version 2>&1 | head -1)"
else
    if [[ "$SKIP_NVIDIA_TOOLKIT" == true ]]; then
        warn "nvidia-ctk not in PATH — skipped by request"
    else
        error "nvidia-ctk not in PATH after NVIDIA_TOOLKIT phase"
        exit 1
    fi
fi

if [[ "$WITH_COMPOSE" == true ]] && docker compose version &>/dev/null; then
    success "docker compose: $(docker compose version)"
fi

# =============================================================================
# SUMMARY
# =============================================================================
CURRENT_PHASE="SUMMARY"
header "Installation Summary"

echo
echo -e "${BOLD}Docker:${RESET}"
docker version --format \
    '  Client: {{.Client.Version}}  |  Server: {{.Server.Engine.Version}}' \
    2>/dev/null || true

[[ "$WITH_COMPOSE" == true ]] && {
    echo -e "${BOLD}Docker Compose:${RESET}"
    docker compose version 2>/dev/null | sed 's/^/  /' || echo "  (not available)"
}

echo -e "${BOLD}Daemon config:${RESET}"
sed 's/^/  /' "${DAEMON_JSON}" 2>/dev/null || echo "  (not found)"

echo -e "${BOLD}Storage layout:${RESET}"
if mountpoint -q "${CONTAINER_RUNTIME_MOUNT}" 2>/dev/null; then
    df -h "${CONTAINER_RUNTIME_MOUNT}" | awk 'NR==1{print "  "$0} NR==2{print "  "$0}'
    # Show whether this is a loopback or block device mount
    rt_source=""
    rt_source=$(findmnt -n -o SOURCE "${CONTAINER_RUNTIME_MOUNT}" 2>/dev/null || echo "?")
    if [[ -f "${LOOPBACK_IMG}" ]]; then
        img_size=""
        img_size=$(du -sh "${LOOPBACK_IMG}" 2>/dev/null | cut -f1 || echo "?")
        echo -e "  Source: loopback image ${LOOPBACK_IMG} (${img_size}, via ${rt_source})"
        echo -e "  Boot persistence: fstab loop mount + bind mounts"
    else
        echo -e "  Source: ${rt_source} (block device)"
    fi
    for tgt in "${DOCKER_MOUNTPOINT}" "${CONTAINERD_MOUNTPOINT}"; do
        if mountpoint -q "${tgt}" 2>/dev/null; then
            src=""
            src=$(findmnt -n -o SOURCE "${tgt}" 2>/dev/null || echo "?")
            if [[ "$RUNPOD_STORAGE_LAYOUT" == true && "${tgt}" == "${DOCKER_MOUNTPOINT}" ]]; then
                echo -e "    ${tgt} → runtime volume from ${src}"
            else
                echo -e "    ${tgt} → bind mount from ${src}"
            fi
        else
            echo -e "    ${tgt} → (not mounted)"
        fi
    done
else
    df -h / | awk 'NR==1{print "  "$0} NR==2{print "  "$0}'
    warn "  No dedicated volume — container runtime on root partition"
fi

echo -e "${BOLD}Phase state:${RESET}"
for phase in "${PHASES[@]}"; do
    local_status=$(state_get "$phase")
    echo "  ${phase}: ${local_status:-not run}"
done

echo
TARGET_USER="${SUDO_USER:-}"
[[ -n "$TARGET_USER" ]] && \
    warn "ACTION: Re-login as '${TARGET_USER}' to use Docker without sudo"

if [[ ! -d /sys/module/nvidia ]]; then
    warn "ACTION: Reboot required to load NVIDIA driver / apply nouveau blacklist"
fi

echo
success "docker-install.sh complete"
info "Log:       ${LOG_FILE}"
info "JSON log:  ${JSONL_FILE}"
info "State:     ${STATE_FILE}"

_jlog "success" "SUMMARY" "docker-install.sh complete"
