#!/usr/bin/env bash
# =============================================================================
# provision.sh
# Top-level provisioning orchestrator for GPU nodes
#
# Orchestrates three stages across reboots:
#   stage1: base-install.sh  (NVIDIA driver install)         → reboot
#   stage2: docker-install.sh (Docker + toolkit)             → reboot if needed
#   stage3: fulltest.sh       (GPU validation suite)         → done
#
# Layout:
#   Scripts:    /opt/provision/
#   State:      /opt/provision/state/provision.state
#   Logs:       /opt/provision/logs/provision.log
#               /opt/provision/logs/provision.jsonl
#
# Usage:
#   sudo /opt/provision/provision.sh [OPTIONS]
#
# On first run, installs a systemd one-shot service
# (provision-resume.service) that auto-resumes after each reboot.
# The service disables itself once stage3 completes.
# =============================================================================

set -euo pipefail

# -----------------------------------------------------------------------------
# Paths
# -----------------------------------------------------------------------------
PROVISION_DIR="/opt/provision"
STATE_DIR="${PROVISION_DIR}/state"
LOG_DIR="${PROVISION_DIR}/logs"
LOG_FILE="${LOG_DIR}/provision.log"
JSONL_FILE="${LOG_DIR}/provision.jsonl"
STATE_FILE="${STATE_DIR}/provision.state"
CONFIG_FILE="${STATE_DIR}/provision.config"
LOG_MAX_RUNS=5

SCRIPT_BASE_INSTALL="${PROVISION_DIR}/base-install.sh"
SCRIPT_DOCKER_INSTALL="${PROVISION_DIR}/docker-install.sh"
SCRIPT_FULLTEST="${PROVISION_DIR}/fulltest.sh"
SCRIPT_CUDA_TEST="${PROVISION_DIR}/code.sh"
SOURCE_CUDA_TEST="${PROVISION_DIR}/code.cu"

RESUME_SERVICE="provision-resume"
RESUME_SERVICE_FILE="/etc/systemd/system/${RESUME_SERVICE}.service"

# -----------------------------------------------------------------------------
# Colours & helpers
# -----------------------------------------------------------------------------
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

_jlog() {
    local level="$1" stage="$2" msg="$3"
    local ts; ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    printf '{"ts":"%s","level":"%s","stage":"%s","host":"%s","msg":"%s"}\n' \
        "$ts" "$level" "$stage" "$(hostname -s)" "$msg" \
        >> "${JSONL_FILE}" 2>/dev/null || true
}

CURRENT_STAGE="INIT"

info()    { echo -e "${CYAN}[INFO]${RESET}  $*"  | tee -a "${LOG_FILE}"; _jlog "info"    "$CURRENT_STAGE" "$*"; }
success() { echo -e "${GREEN}[OK]${RESET}    $*"  | tee -a "${LOG_FILE}"; _jlog "success" "$CURRENT_STAGE" "$*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET}  $*" | tee -a "${LOG_FILE}"; _jlog "warn"    "$CURRENT_STAGE" "$*"; }
error()   { echo -e "${RED}[ERROR]${RESET} $*"   | tee -a "${LOG_FILE}" >&2; _jlog "error" "$CURRENT_STAGE" "$*"; }
header()  { echo -e "\n${BOLD}${CYAN}==> $*${RESET}" | tee -a "${LOG_FILE}"; _jlog "info" "$CURRENT_STAGE" "==> $*"; }

# -----------------------------------------------------------------------------
# Argument parsing
# -----------------------------------------------------------------------------
NON_INTERACTIVE=false
WITH_COMPOSE=false
FORCE_VG=""
FORCE_DISK=""
FREEZE_GPU_STACK=false
UNFREEZE_GPU_STACK=false
RUNPOD_STORAGE_LAYOUT=false
RESET_STATE=false
RESUME=false        # set internally by the systemd resume service

usage() {
    local rc="${1:-0}"
    cat <<EOF
Usage: sudo $0 [OPTIONS]

Orchestrates full GPU node provisioning across reboots.

Options:
  --non-interactive     Pass through to sub-scripts; no prompts
  --with-compose        Install Docker Compose (passed to docker-install.sh)
  --vg <vgname>         Pass VG selection to docker-install.sh
  --disk /dev/sdX       Pass disk selection to docker-install.sh
  --runpod-storage-layout
                        Pass RunPod-compatible /var/lib/docker mount layout
                        to docker-install.sh
  --freeze-gpu-stack    Hold the validated NVIDIA/CUDA stack after stage1
  --unfreeze-gpu-stack  Temporarily unhold NVIDIA/CUDA packages before stage1, then re-hold after validation
  --reset-state         Wipe provision state and restart from stage1
  --resume              Internal: called by provision-resume.service on boot
  --status              Show current provisioning state and exit
  -h, --help            Show this help

Examples:
  sudo $0                           # interactive full provision
  sudo $0 --non-interactive         # automated (cloud-init / Ansible)
  sudo $0 --non-interactive --with-compose --vg ubuntu-vg
  sudo $0 --non-interactive --runpod-storage-layout
  sudo $0 --freeze-gpu-stack        # freeze validated NVIDIA packages after stage1
  sudo $0 --unfreeze-gpu-stack      # temporarily unfreeze, update, then re-freeze
  sudo $0 --status                  # check progress
  sudo $0 --reset-state             # start over
EOF
    exit "${rc}"
}

SHOW_STATUS=false

# Saved configuration is data only: never source or evaluate it as shell code.
CONFIG_KEYS=(NON_INTERACTIVE WITH_COMPOSE FORCE_VG FORCE_DISK FREEZE_GPU_STACK UNFREEZE_GPU_STACK RUNPOD_STORAGE_LAYOUT)

validate_config_value() {
    local key="$1" value="$2"
    case "$key" in
        NON_INTERACTIVE|WITH_COMPOSE|FREEZE_GPU_STACK|UNFREEZE_GPU_STACK|RUNPOD_STORAGE_LAYOUT)
            [[ "$value" == true || "$value" == false ]] ;;
        FORCE_VG)
            [[ -z "$value" || ( "$value" =~ ^[a-zA-Z0-9+_.][a-zA-Z0-9+_.-]*$ && "$value" != . && "$value" != .. ) ]] ;;
        FORCE_DISK)
            [[ -z "$value" || "$value" =~ ^/dev/[a-zA-Z0-9_./+-]+$ ]] ;;
        *) return 1 ;;
    esac
}

load_config() {
    local key value seen=" " count=0
    if [[ ! -e "$CONFIG_FILE" && ! -L "$CONFIG_FILE" ]]; then
        if [[ "$RESUME" == true || -f "$STATE_FILE" ]]; then
            warn "No saved provisioning config; using defaults and current flags. Re-supply original storage/stack options for legacy runs."
        fi
        return 0
    fi
    if [[ -L "$CONFIG_FILE" || ! -f "$CONFIG_FILE" || "$(stat -c '%u:%a' "$CONFIG_FILE")" != 0:600 ]]; then
        error "Saved config must be a root-owned regular file with mode 600: ${CONFIG_FILE}"
        exit 1
    fi
    while IFS='=' read -r key value || [[ -n "$key$value" ]]; do
        if [[ "$seen" == *" $key "* ]] || ! validate_config_value "$key" "$value"; then
            error "Invalid or duplicate saved config key/value: ${key}"
            exit 1
        fi
        printf -v "$key" '%s' "$value"
        seen+="$key "
        count=$((count + 1))
    done < "$CONFIG_FILE"
    if (( count != ${#CONFIG_KEYS[@]} )); then
        error "Incomplete saved provisioning config: ${CONFIG_FILE}"
        exit 1
    fi
    if [[ "$FREEZE_GPU_STACK" == true && "$UNFREEZE_GPU_STACK" == true ]]; then
        error "Saved config has conflicting freeze/unfreeze options"
        exit 1
    fi
    if [[ -n "$FORCE_VG" && -n "$FORCE_DISK" ]]; then
        error "Saved config has conflicting --vg and --disk options"
        exit 1
    fi
}

save_config() {
    local key temporary
    temporary=$(mktemp "${CONFIG_FILE}.XXXXXX")
    chmod 600 "$temporary"
    for key in "${CONFIG_KEYS[@]}"; do
        printf '%s=%s\n' "$key" "${!key}" >> "$temporary"
    done
    mv -f "$temporary" "$CONFIG_FILE"
}

parse_args() {
    local freeze_arg=false unfreeze_arg=false vg_arg=false disk_arg=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --non-interactive) NON_INTERACTIVE=true ;;
            --with-compose)    WITH_COMPOSE=true ;;
            --vg)
                [[ $# -ge 2 ]] && validate_config_value FORCE_VG "$2" && [[ -n "$2" ]] || { echo "Invalid or missing --vg value" >&2; exit 1; }
                FORCE_VG="$2"; FORCE_DISK=""; vg_arg=true; shift ;;
            --disk)
                [[ $# -ge 2 ]] && validate_config_value FORCE_DISK "$2" && [[ -n "$2" ]] || { echo "Invalid or missing --disk value" >&2; exit 1; }
                FORCE_DISK="$2"; FORCE_VG=""; disk_arg=true; shift ;;
            --runpod-storage-layout) RUNPOD_STORAGE_LAYOUT=true ;;
            --freeze-gpu-stack) FREEZE_GPU_STACK=true; UNFREEZE_GPU_STACK=false; freeze_arg=true ;;
            --unfreeze-gpu-stack) UNFREEZE_GPU_STACK=true; FREEZE_GPU_STACK=false; unfreeze_arg=true ;;
            --reset-state)     RESET_STATE=true ;;
            --resume)          RESUME=true ;;
            --status)          SHOW_STATUS=true ;;
            -h|--help) usage 0 ;;
            *) echo -e "${RED}[ERROR]${RESET} Unknown argument: $1" >&2; usage 1 ;;
        esac
        shift
    done

    if [[ "$freeze_arg" == true && "$unfreeze_arg" == true ]]; then
        echo -e "${RED}[ERROR]${RESET} --freeze-gpu-stack and --unfreeze-gpu-stack are mutually exclusive" >&2
        exit 1
    fi
    if [[ "$vg_arg" == true && "$disk_arg" == true ]]; then
        echo -e "${RED}[ERROR]${RESET} --vg and --disk are mutually exclusive" >&2
        exit 1
    fi
}

ORIGINAL_ARGS=("$@")
parse_args "${ORIGINAL_ARGS[@]}"

confirm() {
    local prompt="${1:-Continue?}"
    if [[ "$NON_INTERACTIVE" == true ]] || [[ "$RESUME" == true ]]; then
        info "(auto) Confirming: ${prompt}"
        return 0
    fi
    read -rp "$(echo -e "${YELLOW}${prompt} [y/N] ${RESET}")" answer
    [[ "${answer,,}" == "y" ]]
}

# -----------------------------------------------------------------------------
# ERR trap
# -----------------------------------------------------------------------------
trap 'error "provision.sh failed at line ${LINENO} — stage=${CURRENT_STAGE}"' ERR

# -----------------------------------------------------------------------------
# Root check & init
# -----------------------------------------------------------------------------
if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}[ERROR]${RESET} Must be run as root: sudo $0" >&2
    exit 1
fi

# -----------------------------------------------------------------------------
# State helpers
# -----------------------------------------------------------------------------
STAGES=(stage1_driver stage2_docker stage3_validation)

state_get() {
    grep "^${1}=" "${STATE_FILE}" 2>/dev/null | cut -d= -f2 || echo ""
}

state_set() {
    [[ -f "$STATE_FILE" ]] && sed -i "/^${1}=/d" "$STATE_FILE"
    echo "${1}=${2}" >> "$STATE_FILE"
    _jlog "info" "$1" "state=${2}"
}

stage_done() { [[ "$(state_get "$1")" == "complete" ]]; }

# -----------------------------------------------------------------------------
# --status mode (read-only: before log rotation or appending run headers)
# -----------------------------------------------------------------------------
if [[ "$SHOW_STATUS" == true ]]; then
    echo -e "\n${BOLD}${CYAN}==> Provisioning Status${RESET}"
    echo -e "${BOLD}Host:${RESET}  $(hostname -s)"
    echo -e "${BOLD}Date:${RESET}  $(date)"
    echo
    for stage in "${STAGES[@]}"; do
        local_status=$(state_get "$stage")
        case "$local_status" in
            complete) echo -e "  ${GREEN}✓${RESET} ${stage}: complete" ;;
            running)  echo -e "  ${YELLOW}~${RESET} ${stage}: running" ;;
            failed)   echo -e "  ${RED}✗${RESET} ${stage}: FAILED" ;;
            *)        echo -e "  ${CYAN}-${RESET} ${stage}: not started" ;;
        esac
    done
    echo
    # Docker install sub-state
    if [[ -f "${STATE_DIR}/docker-install.state" ]]; then
        echo -e "${BOLD}Docker install phases:${RESET}"
        while IFS='=' read -r k v; do
            case "$v" in
                complete) echo -e "  ${GREEN}✓${RESET} ${k}" ;;
                failed)   echo -e "  ${RED}✗${RESET} ${k}: FAILED" ;;
                running)  echo -e "  ${YELLOW}~${RESET} ${k}: running" ;;
                *)        echo -e "  ${CYAN}-${RESET} ${k}" ;;
            esac
        done < "${STATE_DIR}/docker-install.state"
    fi
    echo
    echo -e "${CYAN}[INFO]${RESET}  Log:      ${LOG_FILE}"
    echo -e "${CYAN}[INFO]${RESET}  JSON log: ${JSONL_FILE}"
    exit 0
fi

mkdir -p "${LOG_DIR}" "${STATE_DIR}"
if [[ -L "$STATE_DIR" || "$(stat -c '%u:%a' "$STATE_DIR")" != 0:* ]]; then
    echo "State directory must be root-owned and not a symlink: ${STATE_DIR}" >&2
    exit 1
fi
chmod 700 "$STATE_DIR"

# Log rotation
_rotate_log() {
    local logfile="$1" max_runs="$2"
    [[ -f "$logfile" ]] || return 0
    local delimiter="===== provision.sh started"
    local run_count
    run_count=$(grep -c "^${delimiter}" "$logfile" 2>/dev/null) || run_count=0
    if (( run_count >= max_runs )); then
        python3 - "$logfile" "$((max_runs - 1))" "$delimiter" <<'PYEOF'
import sys
path, keep_str, delim = sys.argv[1], sys.argv[2], sys.argv[3]
keep = int(keep_str)
with open(path) as f:
    content = f.read()
blocks = content.split(delim)
runs = blocks[1:]
kept = runs[-keep:] if len(runs) >= keep else runs
result = delim.join([""] + kept) if kept else ""
with open(path, "w") as f:
    f.write(result.lstrip("\n"))
PYEOF
    fi
}

_rotate_log "$LOG_FILE" "$LOG_MAX_RUNS"
echo "===== provision.sh started at $(date) =====" >> "$LOG_FILE"
_jlog "info" "INIT" "provision.sh started (resume=${RESUME})"

if [[ "$RESET_STATE" == true ]]; then
    rm -f "$CONFIG_FILE"
    rm -f "$STATE_FILE"
    rm -f "${STATE_DIR}/docker-install.state"
    # Remove the completion sentinel so the resume service will re-arm correctly
    rm -f "${STATE_DIR}/.provision_complete"
    # Re-enable the resume service if it was disabled after a previous full run
    if [[ -f "${RESUME_SERVICE_FILE}" ]]; then
        systemctl enable "${RESUME_SERVICE}.service" 2>/dev/null || true
    fi
    info "All state cleared — provisioning will restart from stage1"
fi

# -----------------------------------------------------------------------------
# Script existence checks
# -----------------------------------------------------------------------------
# Restore saved choices for automatic and manual continuations; explicit flags win.
# Reset has removed the old config, leaving defaults plus this invocation's flags.
load_config
parse_args "${ORIGINAL_ARGS[@]}"

header "Preflight checks"
CURRENT_STAGE="PREFLIGHT"

missing=0
for script in "$SCRIPT_BASE_INSTALL" "$SCRIPT_DOCKER_INSTALL" "$SCRIPT_FULLTEST" "$SCRIPT_CUDA_TEST"; do
    if [[ ! -f "$script" ]]; then
        error "Script not found: $script"
        missing=$((missing + 1))
    elif [[ ! -x "$script" ]]; then
        error "Script not executable: $script (run: chmod +x $script)"
        missing=$((missing + 1))
    else
        success "Found: $script"
    fi
done
if [[ ! -f "$SOURCE_CUDA_TEST" || ! -r "$SOURCE_CUDA_TEST" ]]; then
    error "CUDA source not found or unreadable: ${SOURCE_CUDA_TEST}"
    missing=$((missing + 1))
fi
(( missing > 0 )) && {
    error "${missing} script(s) missing from ${PROVISION_DIR}"
    error "Copy all scripts to ${PROVISION_DIR} and chmod +x them before running"
    exit 1
}

# -----------------------------------------------------------------------------
# Resume service installer
# Installs a systemd one-shot that re-calls provision.sh --resume on boot
# The service is enabled now and disables itself after stage3 completes
# -----------------------------------------------------------------------------
install_resume_service() {
    cat > "${RESUME_SERVICE_FILE}" <<UNIT
[Unit]
Description=GPU Node Provisioning Resume
After=network-online.target
Wants=network-online.target
# Only run if provisioning is not yet complete
ConditionPathExists=!/opt/provision/state/.provision_complete

[Service]
Type=oneshot
ExecStart=/opt/provision/provision.sh --resume --non-interactive
StandardOutput=journal
StandardError=journal
TimeoutStartSec=3600
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
    systemctl enable "${RESUME_SERVICE}.service"
    success "Resume service installed and enabled (${RESUME_SERVICE_FILE})"
}

mark_provision_complete() {
    touch "${STATE_DIR}/.provision_complete"
    systemctl disable "${RESUME_SERVICE}.service" 2>/dev/null || true
    rm -f "${RESUME_SERVICE_FILE}"
    systemctl daemon-reload
    success "Provisioning complete — resume service disabled"
}

# Install resume service on first run (not on --resume calls)
save_config

if [[ "$RESUME" == false ]] && [[ ! -f "${RESUME_SERVICE_FILE}" ]]; then
    install_resume_service
fi

# -----------------------------------------------------------------------------
# Build sub-script argument strings
# -----------------------------------------------------------------------------
DOCKER_ARGS="--called-by-provision"
[[ "$NON_INTERACTIVE" == true ]] && DOCKER_ARGS="--non-interactive ${DOCKER_ARGS}"
[[ "$WITH_COMPOSE" == true ]] && DOCKER_ARGS+=" --with-compose"
[[ -n "$FORCE_VG" ]]          && DOCKER_ARGS+=" --vg ${FORCE_VG}"
[[ -n "$FORCE_DISK" ]]        && DOCKER_ARGS+=" --disk ${FORCE_DISK}"
[[ "$RUNPOD_STORAGE_LAYOUT" == true ]] && DOCKER_ARGS+=" --runpod-storage-layout"

BASE_ARGS=""
[[ "$NON_INTERACTIVE" == true ]] && BASE_ARGS+=" --yes"
[[ "$FREEZE_GPU_STACK" == true ]] && BASE_ARGS+=" --freeze-gpu-stack"
[[ "$UNFREEZE_GPU_STACK" == true ]] && BASE_ARGS+=" --unfreeze-gpu-stack"

FULLTEST_ARGS=""

# Helper: run a stage with state tracking
run_stage() {
    local stage="$1" desc="$2" script="$3" args="$4"
    CURRENT_STAGE="$stage"

    if stage_done "$stage"; then
        info "Stage ${stage} already complete — skipping"
        return 0
    fi

    header "Stage: ${desc}"
    state_set "$stage" "running"

    # shellcheck disable=SC2086
    if bash "$script" $args; then
        state_set "$stage" "complete"
        success "Stage ${stage} complete"
    else
        state_set "$stage" "failed"
        error "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        error "Stage ${stage} FAILED"
        error "Fix the issue, then resume with:"
        error "  sudo ${PROVISION_DIR}/provision.sh --resume"
        error "Or start over with:"
        error "  sudo ${PROVISION_DIR}/provision.sh --reset-state"
        error "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        exit 1
    fi
}

# -----------------------------------------------------------------------------
# Reboot helper — schedules reboot and exits cleanly
# The resume service will re-enter provision.sh after boot
# -----------------------------------------------------------------------------
do_reboot() {
    local reason="$1"
    warn "Reboot required: ${reason}"
    warn "The provision-resume service will continue automatically after reboot"
    _jlog "warn" "$CURRENT_STAGE" "rebooting: ${reason}"

    if [[ "$NON_INTERACTIVE" == false ]] && [[ "$RESUME" == false ]]; then
        confirm "Reboot now?" || {
            warn "Reboot deferred — run 'sudo reboot' then re-run provision.sh to continue"
            exit 0
        }
    fi

    info "Rebooting in 5 seconds..."
    sleep 5
    reboot
    exit 0
}

# -----------------------------------------------------------------------------
# STAGE 1 — Driver install (base-install.sh)
# -----------------------------------------------------------------------------
CURRENT_STAGE="stage1_driver"
if ! stage_done "stage1_driver"; then
    run_stage "stage1_driver" "NVIDIA Driver Install" \
        "$SCRIPT_BASE_INSTALL" "$BASE_ARGS"

    # After driver install, a reboot is required to load the driver
    do_reboot "NVIDIA driver installed — must reboot to load kernel module"
    # execution stops here; resume service picks up after reboot
fi

verify_bind_mount() {
    local target="$1" expected="$2"
    local target_id expected_id
    target_id=$(stat -c '%d:%i' "$target" 2>/dev/null) || return 1
    expected_id=$(stat -c '%d:%i' "$expected" 2>/dev/null) || return 1
    [[ -n "$target_id" && "$target_id" == "$expected_id" ]]
}

# -----------------------------------------------------------------------------
# STAGE 2 — Docker + NVIDIA toolkit (docker-install.sh)
# -----------------------------------------------------------------------------
CURRENT_STAGE="stage2_docker"
if ! stage_done "stage2_docker"; then
    # Verify driver loaded before proceeding
    if ! command -v nvidia-smi &>/dev/null || ! nvidia-smi &>/dev/null; then
        error "NVIDIA driver not loaded — did stage1 reboot complete?"
        error "If you rebooted manually, re-run: sudo ${PROVISION_DIR}/provision.sh --resume"
        exit 1
    fi
    success "NVIDIA driver loaded: $(nvidia-smi --query-gpu=driver_version \
        --format=csv,noheader | head -1)"

    run_stage "stage2_docker" "Docker + NVIDIA Toolkit Install" \
        "$SCRIPT_DOCKER_INSTALL" "$DOCKER_ARGS"

    # Verify the container runtime volume is correctly mounted before continuing.
    # If DISK_SETUP fell back to root this will be a no-op check, but if a dedicated
    # volume was provisioned and the mount silently failed we must catch it here
    # rather than letting fulltest run against root.
    if [[ "$RUNPOD_STORAGE_LAYOUT" == true ]]; then
        if ! mountpoint -q /var/lib/docker 2>/dev/null; then
            state_set "stage2_docker" "failed"
            error "  /var/lib/docker is not a mountpoint — RunPod storage layout failed"
            error "  Reset and re-run: sudo ${PROVISION_DIR}/provision.sh --reset-state --runpod-storage-layout"
            exit 1
        fi
        success "Container runtime volume mounted: $(df -h /var/lib/docker | awk 'NR==2{print $2" total, "$4" free"}')"

        if ! mountpoint -q /var/lib/containerd 2>/dev/null; then
            state_set "stage2_docker" "failed"
            error "  /var/lib/containerd is not a mountpoint — RunPod storage layout failed"
            error "  Reset and re-run: sudo ${PROVISION_DIR}/provision.sh --reset-state --runpod-storage-layout"
            exit 1
        fi

        expected="/var/lib/docker/containerd"
        if ! verify_bind_mount /var/lib/containerd "$expected"; then
            src=$(findmnt -n -o SOURCE --target /var/lib/containerd 2>/dev/null || true)
            state_set "stage2_docker" "failed"
            error "  /var/lib/containerd source mismatch — expected bind mount of ${expected}, got ${src:-'(unknown)'}"
            error "  Reset and re-run: sudo ${PROVISION_DIR}/provision.sh --reset-state --runpod-storage-layout"
            exit 1
        fi
        success "  /var/lib/docker mounted as runtime volume"
        success "  /var/lib/containerd bind-mounted from ${expected}"
    elif ! mountpoint -q /data/container-runtime 2>/dev/null; then
        warn "No dedicated volume at /data/container-runtime — container runtime is on root"
        warn "This is expected only if no free disk or LVM space was available"
    else
        success "Container runtime volume mounted: $(df -h /data/container-runtime | awk 'NR==2{print $2" total, "$4" free"}')"
        # Verify both bind mounts are active and sourced from the runtime volume.
        for link in /var/lib/docker /var/lib/containerd; do
            if ! mountpoint -q "$link" 2>/dev/null; then
                state_set "stage2_docker" "failed"
                error "  ${link} is not a mountpoint — DISK_SETUP may have failed mid-run"
                error "  Reset and re-run: sudo ${PROVISION_DIR}/provision.sh --reset-state"
                exit 1
            fi

            case "$link" in
                /var/lib/docker)
                    expected="/data/container-runtime/docker"
                    ;;
                /var/lib/containerd)
                    expected="/data/container-runtime/containerd"
                    ;;
            esac

            if ! verify_bind_mount "$link" "$expected"; then
                src=$(findmnt -n -o SOURCE --target "$link" 2>/dev/null || true)
                state_set "stage2_docker" "failed"
                error "  ${link} source mismatch — expected bind mount of ${expected}, got ${src:-'(unknown)'}"
                error "  Reset and re-run: sudo ${PROVISION_DIR}/provision.sh --reset-state"
                exit 1
            fi

            success "  ${link} bind-mounted from ${expected}"
        done
    fi

    # Reboot if nouveau was blacklisted (initramfs updated)
    if grep -q "blacklist nouveau" /etc/modprobe.d/blacklist-nouveau.conf 2>/dev/null \
       && lsmod | grep -q "^nouveau " 2>/dev/null; then
        do_reboot "nouveau blacklisted — must reboot to apply"
    fi
fi

# -----------------------------------------------------------------------------
# STAGE 3 — GPU validation (fulltest.sh)
# -----------------------------------------------------------------------------
CURRENT_STAGE="stage3_validation"
if ! stage_done "stage3_validation"; then
    # Verify Docker is running before validation
    if ! systemctl is-active --quiet docker; then
        error "Docker is not running — stage2 may not have completed correctly"
        exit 1
    fi

    run_stage "stage3_validation" "GPU Validation Suite" \
        "$SCRIPT_FULLTEST" "$FULLTEST_ARGS"
fi

# -----------------------------------------------------------------------------
# ALL STAGES COMPLETE
# -----------------------------------------------------------------------------
CURRENT_STAGE="COMPLETE"
header "Provisioning Complete"

mark_provision_complete

echo
echo -e "${BOLD}${GREEN}All stages complete on $(hostname -s)${RESET}"
echo
echo -e "${BOLD}Stage summary:${RESET}"
for stage in "${STAGES[@]}"; do
    echo -e "  ${GREEN}✓${RESET} ${stage}: $(state_get "$stage")"
done

echo
echo -e "${BOLD}System:${RESET}"
if command -v nvidia-smi &>/dev/null; then
    nvidia-smi --query-gpu=name,driver_version,memory.total \
        --format=csv,noheader | sed 's/^/  GPU: /'
fi
docker version --format \
    '  Docker: Client={{.Client.Version}} Server={{.Server.Engine.Version}}' \
    2>/dev/null || true
[[ "$WITH_COMPOSE" == true ]] && \
    docker compose version 2>/dev/null | sed 's/^/  /' || true

echo
echo -e "${BOLD}Storage:${RESET}"
if [[ "$RUNPOD_STORAGE_LAYOUT" == true ]] && mountpoint -q /var/lib/docker 2>/dev/null; then
    df -h /var/lib/docker | awk 'NR==2{printf "  /var/lib/docker  %s total  %s used  %s free\n", $2, $3, $4}'
    echo "  /var/lib/containerd ← $(findmnt -n -o SOURCE --target /var/lib/containerd 2>/dev/null || echo '(not mounted)')"
    xfs_info /var/lib/docker 2>/dev/null | grep -E 'reflink|ftype' | sed 's/^/  xfs: /' || true
elif mountpoint -q /data/container-runtime 2>/dev/null; then
    df -h /data/container-runtime | awk 'NR==2{printf "  /data/container-runtime  %s total  %s used  %s free\n", $2, $3, $4}'
    echo "  /var/lib/docker     ← $(findmnt -n -o SOURCE --target /var/lib/docker 2>/dev/null || echo '(not mounted)')"
    echo "  /var/lib/containerd ← $(findmnt -n -o SOURCE --target /var/lib/containerd 2>/dev/null || echo '(not mounted)')"
    xfs_info /data/container-runtime 2>/dev/null | grep -E 'reflink|ftype' | sed 's/^/  xfs: /' || true
else
    df -h / | awk 'NR==2{printf "  / (root)  %s total  %s used  %s free\n", $2, $3, $4}'
    warn "  No dedicated container runtime volume — running on root"
fi

echo
info "Provision log:  ${LOG_FILE}"
info "JSON log:       ${JSONL_FILE}"
info "Full test logs: ${PROVISION_DIR}/fulltest_*.log"

_jlog "success" "COMPLETE" "all stages complete"
