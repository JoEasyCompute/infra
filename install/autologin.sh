#!/usr/bin/env bash

set -euo pipefail

ORIGINAL_ARGS=("$@")

RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
info()    { echo -e "${CYAN}[INFO]${NC}    $*"; }
success() { echo -e "${GREEN}[OK]${NC}      $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}    $*"; }
error()   { echo -e "${RED}[ERROR]${NC}   $*"; exit 1; }
section() { echo -e "\n${BOLD}${CYAN}-- $* --${NC}"; }

ACTION=""
TARGET_USER=""
TARGET_DM="auto"
TARGET_SESSION=""
TARGET_HOME=""

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  --enable               Enable autologin for the target user
  --disable              Disable autologin for the target user
  --status               Show the current autologin state
  --user <name>          Target user (default: invoking sudo user)
  --dm <auto|gdm3|lightdm|sddm>
                         Display manager to manage (default: auto-detect)
  --session <name>       Desktop session name for SDDM (default: auto-detect)
  -h, --help             Show this help

Examples:
  sudo $(basename "$0") --enable
  sudo $(basename "$0") --disable
  sudo $(basename "$0") --status
  sudo $(basename "$0") --enable --user ezc
EOF
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --enable) ACTION="enable"; shift ;;
        --disable) ACTION="disable"; shift ;;
        --status) ACTION="status"; shift ;;
        --user)
            TARGET_USER="${2:-}"
            [[ -n "${TARGET_USER}" ]] || error "--user requires a value"
            shift 2
            ;;
        --dm)
            TARGET_DM="${2:-}"
            [[ -n "${TARGET_DM}" ]] || error "--dm requires a value"
            shift 2
            ;;
        --session)
            TARGET_SESSION="${2:-}"
            [[ -n "${TARGET_SESSION}" ]] || error "--session requires a value"
            shift 2
            ;;
        -h|--help) usage ;;
        *) error "Unknown option: $1" ;;
    esac
done

[[ -n "${ACTION}" ]] || error "Specify --enable, --disable, or --status"

if [[ "${ACTION}" != "status" && "${EUID:-$(id -u)}" -ne 0 ]]; then
    exec sudo -E "$0" "${ORIGINAL_ARGS[@]}"
fi

if [[ -z "${TARGET_USER}" ]]; then
    TARGET_USER="${SUDO_USER:-}"
    if [[ -z "${TARGET_USER}" || "${TARGET_USER}" == "root" ]]; then
        TARGET_USER="$(logname 2>/dev/null || true)"
        [[ "${TARGET_USER}" == "root" ]] && TARGET_USER=""
    fi
fi

if [[ "${ACTION}" == "enable" ]]; then
    [[ -n "${TARGET_USER}" ]] || error "Unable to determine target user. Re-run with --user <name>."
    [[ "${TARGET_USER}" != "root" ]] || error "Autologin for root is not supported."
    PASSWD_ENTRY="$(getent passwd "${TARGET_USER}" || true)"
    [[ -n "${PASSWD_ENTRY}" ]] || error "User not found: ${TARGET_USER}"
    TARGET_HOME="$(awk -F: '{print $6}' <<< "${PASSWD_ENTRY}")"
    [[ -n "${TARGET_HOME}" ]] || error "Unable to determine home directory for ${TARGET_USER}"
elif [[ -n "${TARGET_USER}" ]]; then
    PASSWD_ENTRY="$(getent passwd "${TARGET_USER}" || true)"
    if [[ -n "${PASSWD_ENTRY}" ]]; then
        TARGET_HOME="$(awk -F: '{print $6}' <<< "${PASSWD_ENTRY}")"
    fi
fi

GDM_CONF="/etc/gdm3/custom.conf"
LIGHTDM_CONF="/etc/lightdm/lightdm.conf.d/99-infra-autologin.conf"
SDDM_CONF="/etc/sddm.conf.d/99-infra-autologin.conf"
MANAGED_BEGIN="# >>> infra autologin >>>"
MANAGED_END="# <<< infra autologin <<<"

detect_display_manager() {
    case "${TARGET_DM}" in
        auto)
            local dm_unit dm_name
            dm_unit="$(readlink -f /etc/systemd/system/display-manager.service 2>/dev/null || true)"
            dm_name="$(basename "${dm_unit}")"
            case "${dm_name}" in
                gdm.service|gdm3.service) TARGET_DM="gdm3" ;;
                lightdm.service) TARGET_DM="lightdm" ;;
                sddm.service) TARGET_DM="sddm" ;;
            esac
            if [[ "${TARGET_DM}" == "auto" ]]; then
                if systemctl is-active --quiet gdm3.service 2>/dev/null; then
                    TARGET_DM="gdm3"
                elif systemctl is-active --quiet lightdm.service 2>/dev/null; then
                    TARGET_DM="lightdm"
                elif systemctl is-active --quiet sddm.service 2>/dev/null; then
                    TARGET_DM="sddm"
                elif [[ -f "${GDM_CONF}" ]] || dpkg -s gdm3 &>/dev/null; then
                    TARGET_DM="gdm3"
                elif [[ -d /etc/lightdm ]] || dpkg -s lightdm &>/dev/null; then
                    TARGET_DM="lightdm"
                elif [[ -d /etc/sddm.conf.d ]] || dpkg -s sddm &>/dev/null; then
                    TARGET_DM="sddm"
                else
                    error "No supported display manager detected (gdm3, lightdm, or sddm)"
                fi
            fi
            ;;
        gdm3|lightdm|sddm)
            ;;
        *)
            error "Invalid --dm value: ${TARGET_DM}"
            ;;
    esac
}

strip_managed_block() {
    local src="$1" dst="$2"
    if [[ -f "${src}" ]]; then
        awk -v begin="${MANAGED_BEGIN}" -v end="${MANAGED_END}" '
            BEGIN { skip = 0 }
            $0 == begin { skip = 1; next }
            $0 == end { skip = 0; next }
            skip == 0 { print }
        ' "${src}" > "${dst}"
    else
        : > "${dst}"
    fi
}

status_gdm() {
    if [[ ! -f "${GDM_CONF}" ]]; then
        echo "GDM: disabled (config file not present)"
        return
    fi
    local configured_user=""
    if grep -Eqi "^[[:space:]]*AutomaticLoginEnable[[:space:]]*=[[:space:]]*true[[:space:]]*$" "${GDM_CONF}"; then
        configured_user="$(sed -nE 's/^[[:space:]]*AutomaticLogin[[:space:]]*=[[:space:]]*([^[:space:]]+)[[:space:]]*$/\1/p' "${GDM_CONF}" | tail -n1)"
    fi
    if [[ -n "${configured_user}" ]]; then
        if [[ -z "${TARGET_USER}" || "${configured_user}" == "${TARGET_USER}" ]]; then
            echo "GDM: enabled for ${configured_user}"
        else
            echo "GDM: enabled for ${configured_user} (target user: ${TARGET_USER})"
        fi
    else
        echo "GDM: disabled"
    fi
}

enable_gdm() {
    local tmp tmp_out
    tmp="$(mktemp)"
    tmp_out="$(mktemp)"
    install -d -m 0755 /etc/gdm3
    strip_managed_block "${GDM_CONF}" "${tmp}"
    if grep -Eq '^[[:space:]]*\[daemon\][[:space:]]*$' "${tmp}"; then
        awk -v begin="${MANAGED_BEGIN}" -v end="${MANAGED_END}" -v user="${TARGET_USER}" '
            BEGIN { in_daemon = 0; inserted = 0 }
            /^[[:space:]]*\[.*\][[:space:]]*$/ {
                in_daemon = ($0 ~ /^[[:space:]]*\[daemon\][[:space:]]*$/)
                print
                if (in_daemon && !inserted) {
                    print begin
                    print "AutomaticLoginEnable=true"
                    print "AutomaticLogin=" user
                    print end
                    inserted = 1
                }
                next
            }
            in_daemon && /^[[:space:]]*(AutomaticLoginEnable|AutomaticLogin)[[:space:]]*=/ {
                next
            }
            { print }
        ' "${tmp}" > "${tmp_out}"
    else
        cp "${tmp}" "${tmp_out}"
        {
            printf '\n%s\n' "${MANAGED_BEGIN}"
            printf '[daemon]\n'
            printf 'AutomaticLoginEnable=true\n'
            printf 'AutomaticLogin=%s\n' "${TARGET_USER}"
            printf '%s\n' "${MANAGED_END}"
        } >> "${tmp_out}"
    fi
    install -m 0644 -o root -g root "${tmp_out}" "${GDM_CONF}"
    rm -f "${tmp}" "${tmp_out}"
    success "Enabled GDM autologin for ${TARGET_USER}"
}

disable_gdm() {
    [[ -f "${GDM_CONF}" ]] || { info "GDM config not present"; return; }
    local tmp
    tmp="$(mktemp)"
    strip_managed_block "${GDM_CONF}" "${tmp}"
    if cmp -s "${GDM_CONF}" "${tmp}"; then
        info "No managed GDM autologin block present"
    elif [[ ! -s "${tmp}" ]]; then
        rm -f "${GDM_CONF}"
        success "Disabled managed GDM autologin settings"
    else
        install -m 0644 -o root -g root "${tmp}" "${GDM_CONF}"
        success "Disabled managed GDM autologin settings"
    fi
    rm -f "${tmp}"
}

status_lightdm() {
    local configured_user=""
    if [[ -f "${LIGHTDM_CONF}" ]]; then
        configured_user="$(sed -nE 's/^[[:space:]]*autologin-user[[:space:]]*=[[:space:]]*([^[:space:]]+)[[:space:]]*$/\1/p' "${LIGHTDM_CONF}" | tail -n1)"
    fi
    if [[ -n "${configured_user}" ]]; then
        if [[ -z "${TARGET_USER}" || "${configured_user}" == "${TARGET_USER}" ]]; then
            echo "LightDM: enabled for ${configured_user}"
        else
            echo "LightDM: enabled for ${configured_user} (target user: ${TARGET_USER})"
        fi
    else
        echo "LightDM: disabled"
    fi
}

enable_lightdm() {
    install -d -m 0755 /etc/lightdm/lightdm.conf.d
    local tmp
    tmp="$(mktemp)"
    cat > "${tmp}" <<EOF
[Seat:*]
autologin-user=${TARGET_USER}
autologin-user-timeout=0
EOF
    install -m 0644 -o root -g root "${tmp}" "${LIGHTDM_CONF}"
    rm -f "${tmp}"
    success "Enabled LightDM autologin for ${TARGET_USER}"
}

disable_lightdm() {
    if [[ -f "${LIGHTDM_CONF}" ]]; then
        rm -f "${LIGHTDM_CONF}"
        success "Disabled LightDM autologin"
    else
        info "LightDM autologin config not present"
    fi
}

status_sddm() {
    local configured_user=""
    if [[ -f "${SDDM_CONF}" ]]; then
        configured_user="$(sed -nE 's/^[[:space:]]*User[[:space:]]*=[[:space:]]*([^[:space:]]+)[[:space:]]*$/\1/p' "${SDDM_CONF}" | tail -n1)"
    fi
    if [[ -n "${configured_user}" ]]; then
        if [[ -z "${TARGET_USER}" || "${configured_user}" == "${TARGET_USER}" ]]; then
            echo "SDDM: enabled for ${configured_user}"
        else
            echo "SDDM: enabled for ${configured_user} (target user: ${TARGET_USER})"
        fi
    else
        echo "SDDM: disabled"
    fi
}

detect_sddm_session() {
    if [[ -n "${TARGET_SESSION}" ]]; then
        printf '%s\n' "${TARGET_SESSION%.desktop}"
        return 0
    fi
    local dir f
    for dir in /usr/share/wayland-sessions /usr/share/xsessions; do
        [[ -d "${dir}" ]] || continue
        for f in "${dir}"/*.desktop; do
            [[ -f "${f}" ]] || continue
            basename "${f}" .desktop
            return 0
        done
    done
    return 0
}

enable_sddm() {
    install -d -m 0755 /etc/sddm.conf.d
    local tmp session
    tmp="$(mktemp)"
    session="$(detect_sddm_session)"
    {
        printf '[Autologin]\n'
        printf 'User=%s\n' "${TARGET_USER}"
        if [[ -n "${session}" ]]; then
            printf 'Session=%s\n' "${session}"
        else
            warn "No desktop session found in /usr/share/wayland-sessions or /usr/share/xsessions; pass --session <name> if SDDM requires Session="
        fi
        printf 'Relogin=false\n'
    } > "${tmp}"
    install -m 0644 -o root -g root "${tmp}" "${SDDM_CONF}"
    rm -f "${tmp}"
    success "Enabled SDDM autologin for ${TARGET_USER}"
}

disable_sddm() {
    if [[ -f "${SDDM_CONF}" ]]; then
        rm -f "${SDDM_CONF}"
        success "Disabled SDDM autologin"
    else
        info "SDDM autologin config not present"
    fi
}

detect_display_manager

section "Desktop Autologin"
if [[ -n "${TARGET_USER}" ]]; then
    info "Target user: ${TARGET_USER}"
fi
info "Display manager: ${TARGET_DM}"
if [[ -n "${TARGET_HOME}" ]]; then
    info "Home directory: ${TARGET_HOME}"
fi

case "${ACTION}" in
    status)
        case "${TARGET_DM}" in
            gdm3) status_gdm ;;
            lightdm) status_lightdm ;;
            sddm) status_sddm ;;
        esac
        ;;
    enable)
        case "${TARGET_DM}" in
            gdm3) enable_gdm ;;
            lightdm) enable_lightdm ;;
            sddm) enable_sddm ;;
        esac
        warn "Changes take effect on the next graphical login or after a reboot"
        ;;
    disable)
        case "${TARGET_DM}" in
            gdm3) disable_gdm ;;
            lightdm) disable_lightdm ;;
            sddm) disable_sddm ;;
        esac
        warn "Changes take effect on the next graphical login or after a reboot"
        ;;
esac
