#!/usr/bin/env bash
# Force BMC fans into manual mode at a fixed duty (default 100%).
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/bmc-fan-common.sh"

DUTY=100

usage() {
  cat <<EOF
Usage: $(basename "$0") [options] [BMC_HOST ...]

Put every fan header on the given ASRock Rack BMCs into manual mode and set
a fixed duty, then read it back to verify. Safe to re-run (idempotent).

Options:
  -f, --hosts-file FILE  read BMC hosts from FILE ("HOST [label]" per line)
  -d, --duty PERCENT     duty to set, 30-100 (default 100)
  -j, --jobs N           BMCs to talk to in parallel (default $JOBS)
  -u, --user USER        IPMI user (default \$IPMI_USER or admin)
  -y, --yes              do not ask for confirmation
  -n, --dry-run          print what would be sent, touch nothing
  -h, --help             show this help

Environment: IPMI_PASSWORD (required), IPMI_USER, IPMI_TIMEOUT, IPMI_RETRIES, MODE_RETRY_DELAY, JOBS, FAN_HEADERS
Exit status: 0 all hosts verified, 1 some host failed, 2 usage error.
EOF
}

EXTRA_SHIFT=0
parse_extra() {
  case $1 in
    -d|--duty) [ $# -ge 2 ] || die "$1 needs a percent"; DUTY=$2; EXTRA_SHIFT=2 ;;
    *) return 1 ;;
  esac
}

parse_common "$@"
case $DUTY in ''|*[!0-9]*) die "--duty must be an integer" ;; esac
DUTY=$((10#$DUTY))
[ "$DUTY" -ge 30 ] && [ "$DUTY" -le 100 ] || die "--duty must be between 30 and 100"
preflight

MODE_MANUAL=$(repeat 0x01 16)
DUTY_BYTES=$(repeat "$(printf '0x%02x' "$DUTY")" 16)
CONFIRM_MSG="Set fans to manual ${DUTY}%"

apply_max() {
  local host=$1 label=$2 now
  if [ "$DRY_RUN" = 1 ]; then
    echo "DRY  $label ($host): raw 0x3a 0xd8 $MODE_MANUAL ; raw 0x3a 0xd6 $DUTY_BYTES"
    return 0
  fi
  # Mode first, then duty: duty sent while in auto mode does not stick.
  if ! set_mode "$host" $MODE_MANUAL; then
    echo "FAIL $label ($host): could not set manual mode after retry (unreachable or auth?)"
    return 1
  fi
  sleep 1
  ipmi "$host" raw 0x3a 0xd6 $DUTY_BYTES >/dev/null 2>&1
  sleep 2
  now=$(read_duty "$host")
  if ! all_equal "$now" "$DUTY"; then
    # One retry: occasionally the first duty write lands before the mode switch.
    ipmi "$host" raw 0x3a 0xd6 $DUTY_BYTES >/dev/null 2>&1
    sleep 2
    now=$(read_duty "$host")
  fi
  if all_equal "$now" "$DUTY"; then
    echo "OK   $label ($host): duty ${now:-?}"
  else
    echo "FAIL $label ($host): duty reads '${now:-unreadable}', wanted $DUTY"
    return 1
  fi
}

run_all apply_max
