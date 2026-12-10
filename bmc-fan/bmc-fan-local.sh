#!/usr/bin/env bash
# Control this host's own BMC fans in-band (ipmitool -I open, /dev/ipmi0).
# No BMC username/password needed; must run as root.
#
# Target: ASRock Rack ROME2D32GM-2T (4U8G-ROME2-2T) BMC, firmware 1.40.
# OEM raw commands (netfn 0x3a) observed on this firmware:
#   0xda                 read fan duty, 16 bytes, hex percent (0x64 = 100%);
#                        only the first 8 are real headers (FAN1-FAN8)
#   0xd8 <16 bytes>      fan mode per header: 0x01 = manual, 0x00 = auto
#   0xd6 <16 bytes>      manual duty per header, hex percent
# 0xd6 only sticks once the headers are in manual mode, so 0xd8 goes first.
# Standalone on purpose (no other files needed) so it can be shipped to hosts.
set -uo pipefail

FAN_HEADERS=${FAN_HEADERS:-8}
SETTLE=${SETTLE:-10}
MODE_RETRY_DELAY=${MODE_RETRY_DELAY:-3}
EXPECTED_BOARD=${EXPECTED_BOARD:-ROME2D32GM}
DUTY=100
FORCE=0
DRY_RUN=0
QUIET=0
CMD=""

usage() {
  cat <<EOF
Usage: sudo $(basename "$0") <max|auto|status> [options]

  max      put all fan headers in manual mode at a fixed duty (default 100%)
           and verify by reading it back
  auto     hand fan control back to the BMC (it ignores GPU temperatures and
           settles around 30-40% on loaded GPU nodes)
  status   print the current duty of each fan header

Options:
  -d, --duty PERCENT   duty for 'max', 30-100 (default 100)
  -s, --settle SEC     wait before reading back after 'auto' (default $SETTLE)
  -n, --dry-run        print the raw commands, send nothing
  -q, --quiet          only print on failure (for cron/systemd)
  --force              skip the motherboard model check ($EXPECTED_BOARD)
  -h, --help           show this help

Environment: FAN_HEADERS, SETTLE, EXPECTED_BOARD, MODE_RETRY_DELAY
Exit status: 0 ok, 1 BMC command or verification failed, 2 usage/setup error.
Actions are also logged to syslog with tag 'bmc-fan'.
EOF
}

die() { echo "bmc-fan: error: $*" >&2; exit 2; }
say() { [ "$QUIET" = 1 ] || echo "$*"; }
log() { command -v logger >/dev/null && logger -t bmc-fan -- "$*"; return 0; }
fail() { echo "bmc-fan: FAIL: $*" >&2; log "FAIL: $*"; exit 1; }

repeat() { local i out=""; for ((i = 0; i < $2; i++)); do out="$out $1"; done; echo "${out# }"; }
ipmi() { ipmitool -I open "$@"; }

read_duty() {
  local raw b out="" i=0
  raw=$(ipmi raw 0x3a 0xda 2>/dev/null) || return 1
  for b in $raw; do
    [ "$i" -ge "$FAN_HEADERS" ] && break
    case $b in
      [0-9a-fA-F]|[0-9a-fA-F][0-9a-fA-F]) ;;
      *) return 1 ;;
    esac
    out="$out $((16#$b))"; i=$((i + 1))
  done
  [ "$i" -eq "$FAN_HEADERS" ] || return 1
  echo "${out# }"
}

all_equal() { local w; for w in $1; do [ "$w" = "$2" ] || return 1; done; [ -n "$1" ]; }

# set_mode BYTES... : send the 0xd8 fan-mode command, retrying once after a
# short pause (a busy BMC occasionally rejects it; seen on fw 1.39).
set_mode() {
  ipmi raw 0x3a 0xd8 "$@" >/dev/null 2>&1 && return 0
  log "fan mode command rejected, retrying in ${MODE_RETRY_DELAY}s"
  sleep "$MODE_RETRY_DELAY"
  ipmi raw 0x3a 0xd8 "$@" >/dev/null 2>&1
}

# --- arguments ---------------------------------------------------------------
while [ $# -gt 0 ]; do
  case $1 in
    max|auto|status) [ -z "$CMD" ] || die "only one command allowed"; CMD=$1; shift ;;
    -d|--duty)   [ $# -ge 2 ] || die "$1 needs a percent"; DUTY=$2; shift 2 ;;
    -s|--settle) [ $# -ge 2 ] || die "$1 needs seconds"; SETTLE=$2; shift 2 ;;
    -n|--dry-run) DRY_RUN=1; shift ;;
    -q|--quiet)  QUIET=1; shift ;;
    --force)     FORCE=1; shift ;;
    -h|--help)   usage; exit 0 ;;
    *)           die "unknown argument $1 (see --help)" ;;
  esac
done
[ -n "$CMD" ] || { usage >&2; exit 2; }
case $DUTY in ''|*[!0-9]*) die "--duty must be an integer" ;; esac
DUTY=$((10#$DUTY))
[ "$DUTY" -ge 30 ] && [ "$DUTY" -le 100 ] || die "--duty must be between 30 and 100"
case $SETTLE in ''|*[!0-9]*) die "--settle must be an integer" ;; esac
SETTLE=$((10#$SETTLE))
case $MODE_RETRY_DELAY in ''|*[!0-9]*) die "MODE_RETRY_DELAY must be an integer" ;; esac
MODE_RETRY_DELAY=$((10#$MODE_RETRY_DELAY))
case $FAN_HEADERS in ''|*[!0-9]*) die "FAN_HEADERS must be an integer between 1 and 16" ;; esac
FAN_HEADERS=$((10#$FAN_HEADERS))
[ "$FAN_HEADERS" -ge 1 ] && [ "$FAN_HEADERS" -le 16 ] || die "FAN_HEADERS must be between 1 and 16"

MODE_MANUAL=$(repeat 0x01 16)
MODE_AUTO=$(repeat 0x00 16)
DUTY_BYTES=$(repeat "$(printf '0x%02x' "$DUTY")" 16)

if [ "$DRY_RUN" = 1 ]; then
  case $CMD in
    max)    echo "ipmitool -I open raw 0x3a 0xd8 $MODE_MANUAL"
            echo "ipmitool -I open raw 0x3a 0xd6 $DUTY_BYTES" ;;
    auto)   echo "ipmitool -I open raw 0x3a 0xd8 $MODE_AUTO" ;;
    status) echo "ipmitool -I open raw 0x3a 0xda" ;;
  esac
  exit 0
fi

# --- preflight ---------------------------------------------------------------
[ "$(id -u)" = 0 ] || die "must run as root (try: sudo $0 $CMD)"
command -v ipmitool >/dev/null || die "ipmitool not installed"
if ! ls /dev/ipmi* >/dev/null 2>&1; then
  modprobe ipmi_devintf 2>/dev/null; modprobe ipmi_si 2>/dev/null
  ls /dev/ipmi* >/dev/null 2>&1 || { udevadm settle --timeout=3 2>/dev/null || sleep 1; }
  ls /dev/ipmi* >/dev/null 2>&1 || die "no /dev/ipmi* device (ipmi_devintf/ipmi_si not available)"
fi
if [ "$FORCE" = 0 ] && [ "$CMD" != status ]; then
  [ -n "$EXPECTED_BOARD" ] || die "EXPECTED_BOARD must not be empty (use --force to override)"
  board=$(cat /sys/class/dmi/id/board_name 2>/dev/null || true)
  [ -n "$board" ] || board=$(dmidecode -s baseboard-product-name 2>/dev/null || true)
  case $board in
    *"$EXPECTED_BOARD"*) ;;
    *) die "motherboard '${board:-unknown}' is not $EXPECTED_BOARD; these OEM raw commands are board-specific (use --force to override)" ;;
  esac
fi

# --- commands ----------------------------------------------------------------
case $CMD in
  status)
    now=$(read_duty) || fail "could not read fan duty from BMC"
    say "duty: $now"
    ;;

  max)
    set_mode $MODE_MANUAL || fail "could not set manual fan mode (after retry)"
    sleep 1
    ipmi raw 0x3a 0xd6 $DUTY_BYTES >/dev/null 2>&1
    sleep 2
    now=$(read_duty)
    if ! all_equal "$now" "$DUTY"; then
      ipmi raw 0x3a 0xd6 $DUTY_BYTES >/dev/null 2>&1
      sleep 2
      now=$(read_duty)
    fi
    all_equal "$now" "$DUTY" || fail "duty reads '${now:-unreadable}', wanted $DUTY"
    log "fans set to manual ${DUTY}% (duty: $now)"
    say "OK manual ${DUTY}%: duty $now"
    ;;

  auto)
    set_mode $MODE_AUTO || fail "could not set auto fan mode (after retry)"
    sleep "$SETTLE"
    now=$(read_duty)
    log "fans returned to BMC auto mode (duty after ${SETTLE}s: ${now:-unreadable})"
    say "OK auto mode: duty now ${now:-unreadable}"
    ;;
esac
