#!/usr/bin/env bash

# Install, update, inspect or remove the gpu-dropout recorder on a GPU host.
# Safe to re-run: an update replaces the program files and restarts the recorder.

set -euo pipefail

ORIGINAL_ARGS=("$@")

RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
info()    { echo -e "${CYAN}[INFO]${NC}    $*"; }
success() { echo -e "${GREEN}[OK]${NC}      $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}    $*"; }
error()   { echo -e "${RED}[ERROR]${NC}   $*"; exit 1; }
section() { echo -e "\n${BOLD}${CYAN}-- $* --${NC}"; }

LIB_DIR="/usr/local/lib/gpu-dropout"
BIN_LINK="/usr/local/bin/gpu-dropout"
UNIT="gpu-dropout.service"
UNIT_FILE="/etc/systemd/system/${UNIT}"
STATE_DIR="/var/lib/gpu-dropout"
PROGRAM_FILES=(gpu-dropout gpu_dropout_collect.py gpu_dropout_grub.py)

ACTION="install"
SOURCE_DIR=""
PURGE=false
NO_START=false

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  (no option)            Install or update gpu-dropout and start the recorder
  --source DIR           Directory holding gpu-dropout and its .py/.service files
                         (default: the repo's gpucheck/ next to this script)
  --no-start             Install and enable the recorder without starting it now
  --status               Show installed files, recorder state and AER coverage
  --uninstall            Cancel any staged AER trial, stop the recorder, remove files
  --purge                With --uninstall, also delete ${STATE_DIR} (incident files)
  -h, --help             Show this help

Examples:
  sudo $(basename "$0")
  sudo $(basename "$0") --status
  sudo $(basename "$0") --uninstall
EOF
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --source) [[ $# -ge 2 ]] || error "--source needs a directory"; SOURCE_DIR="$2"; shift 2 ;;
        --no-start) NO_START=true; shift ;;
        --status) ACTION="status"; shift ;;
        --uninstall) ACTION="uninstall"; shift ;;
        --purge) PURGE=true; shift ;;
        -h|--help) usage ;;
        *) error "Unknown option: $1. Use --help for usage." ;;
    esac
done

if [[ "${PURGE}" == true && "${ACTION}" != "uninstall" ]]; then
    error "--purge only applies with --uninstall"
fi

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    exec sudo -E "$0" "${ORIGINAL_ARGS[@]}"
fi

find_source() {
    local script_dir candidate
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    local candidates=()
    if [[ -n "${SOURCE_DIR}" ]]; then
        candidates=("${SOURCE_DIR}")
    else
        # Repo checkout first, then a flat copy such as /opt/provision.
        candidates=("${script_dir}/../gpucheck" "${script_dir}" "${script_dir}/gpucheck")
    fi
    for candidate in "${candidates[@]}"; do
        if [[ -f "${candidate}/gpu-dropout" && -f "${candidate}/gpu_dropout_collect.py" \
              && -f "${candidate}/gpu_dropout_grub.py" && -f "${candidate}/${UNIT}" ]]; then
            (cd "${candidate}" && pwd)
            return 0
        fi
    done
    return 1
}

check_requirements() {
    section "Requirements"
    command -v systemctl >/dev/null 2>&1 || error "systemd is required"
    command -v python3 >/dev/null 2>&1 || error "python3 is required"
    python3 -c 'import sys; sys.exit(sys.version_info < (3, 8))' \
        || error "Python 3.8 or later is required (found $(python3 --version 2>&1))"
    success "python3: $(python3 --version 2>&1)"
    command -v journalctl >/dev/null 2>&1 || error "journalctl is required"

    if command -v nvidia-smi >/dev/null 2>&1; then
        success "nvidia-smi: present"
    else
        warn "nvidia-smi not found; the recorder will rely on PCI evidence until the driver is installed"
    fi
    if command -v ipmitool >/dev/null 2>&1; then
        success "ipmitool: present (BMC event log evidence enabled)"
    else
        warn "ipmitool not found; BMC event log evidence will be unavailable"
    fi
    if [[ -d /var/log/journal ]]; then
        success "Persistent journal: /var/log/journal"
    else
        warn "Journal is not persistent; kernel evidence is lost on reboot. Enable with:"
        warn "  sudo mkdir -p /var/log/journal && sudo systemd-tmpfiles --create --prefix /var/log/journal && sudo systemctl restart systemd-journald"
    fi
}

install_tool() {
    local src
    src="$(find_source)" \
        || error "gpu-dropout files not found. Run from a repo checkout or pass --source DIR"
    info "Source: ${src}"
    check_requirements

    section "Installing gpu-dropout"
    install -d -m 0755 "${LIB_DIR}"
    install -m 0755 "${src}/gpu-dropout" "${LIB_DIR}/gpu-dropout"
    install -m 0644 "${src}/gpu_dropout_collect.py" "${src}/gpu_dropout_grub.py" "${LIB_DIR}/"
    rm -rf "${LIB_DIR}/__pycache__"
    ln -sfn "${LIB_DIR}/gpu-dropout" "${BIN_LINK}"
    install -m 0644 "${src}/${UNIT}" "${UNIT_FILE}"
    systemctl daemon-reload
    success "Installed ${LIB_DIR} and ${BIN_LINK}"

    section "Recorder"
    systemctl enable "${UNIT}" >/dev/null 2>&1 || error "Failed to enable ${UNIT}"
    if [[ "${NO_START}" == true ]]; then
        success "Recorder enabled; it starts on the next boot (--no-start)"
        return 0
    fi
    if systemctl is-active --quiet "${UNIT}"; then
        systemctl restart "${UNIT}" || error "Failed to restart ${UNIT}"
        info "Restarted ${UNIT} to load the updated program"
    else
        systemctl start "${UNIT}" || error "Failed to start ${UNIT}"
    fi
    sleep 2
    if systemctl is-active --quiet "${UNIT}"; then
        success "Recorder running (${UNIT})"
    else
        error "Recorder is not running. Check: journalctl -u ${UNIT} -n 50"
    fi
}

show_status() {
    section "gpu-dropout installation"
    if [[ ! -x "${LIB_DIR}/gpu-dropout" ]]; then
        warn "Not installed (${LIB_DIR}/gpu-dropout missing)"
        return 0
    fi
    local src file state="current"
    if src="$(find_source)"; then
        for file in "${PROGRAM_FILES[@]}"; do
            cmp -s "${src}/${file}" "${LIB_DIR}/${file}" || state="outdated"
        done
        cmp -s "${src}/${UNIT}" "${UNIT_FILE}" || state="outdated"
        if [[ "${state}" == "current" ]]; then
            success "Installed files match ${src}"
        else
            warn "Installed files differ from ${src}; re-run this script to update"
        fi
    else
        info "No source checkout found to compare against"
    fi
    info "Recorder enabled: $(systemctl is-enabled "${UNIT}" 2>/dev/null || true)"
    "${BIN_LINK}" status || warn "gpu-dropout status reported an error"
}

uninstall_tool() {
    section "Removing gpu-dropout"
    if [[ -x "${LIB_DIR}/gpu-dropout" ]]; then
        "${LIB_DIR}/gpu-dropout" cancel-aer-trial || warn "Could not cancel a staged AER trial; check /boot/grub/custom.cfg"
    fi
    if systemctl list-unit-files "${UNIT}" >/dev/null 2>&1; then
        systemctl disable --now "${UNIT}" >/dev/null 2>&1 || true
    fi
    rm -f "${UNIT_FILE}" "${BIN_LINK}"
    rm -rf "${LIB_DIR}"
    systemctl daemon-reload
    success "Removed program files and ${UNIT}"
    if [[ "${PURGE}" == true ]]; then
        rm -rf "${STATE_DIR}"
        success "Removed ${STATE_DIR}"
    elif [[ -d "${STATE_DIR}" ]]; then
        info "Kept recorded evidence in ${STATE_DIR} (use --purge to delete)"
    fi
}

case "${ACTION}" in
    install) install_tool ;;
    status) show_status ;;
    uninstall) uninstall_tool ;;
esac
