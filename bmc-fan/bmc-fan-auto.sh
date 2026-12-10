#!/usr/bin/env bash
# Return BMC fans to automatic (BMC-controlled) mode.
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/bmc-fan-common.sh"

SETTLE=${SETTLE:-10}

usage() {
  cat <<EOF
Usage: $(basename "$0") [options] [BMC_HOST ...]

Put every fan header on the given ASRock Rack BMCs back into automatic mode,
then report the duty the BMC has chosen after a short settle time.

WARNING: in auto mode the BMC only follows CPU/DIMM/PSU sensors, not GPU
temperatures; on loaded GPU nodes it settles around 30-40% duty.

Options:
  -f, --hosts-file FILE  read BMC hosts from FILE ("HOST [label]" per line)
  -s, --settle SECONDS   wait before reading duty back (default $SETTLE)
  -j, --jobs N           BMCs to talk to in parallel (default $JOBS)
  -u, --user USER        IPMI user (default \$IPMI_USER or admin)
  -y, --yes              do not ask for confirmation
  -n, --dry-run          print what would be sent, touch nothing
  -h, --help             show this help

Environment: IPMI_PASSWORD (required), IPMI_USER, IPMI_TIMEOUT, IPMI_RETRIES, MODE_RETRY_DELAY, JOBS, SETTLE, FAN_HEADERS
Exit status: 0 all hosts accepted the command, 1 some host failed, 2 usage error.
EOF
}

EXTRA_SHIFT=0
parse_extra() {
  case $1 in
    -s|--settle) [ $# -ge 2 ] || die "$1 needs seconds"; SETTLE=$2; EXTRA_SHIFT=2 ;;
    *) return 1 ;;
  esac
}

parse_common "$@"
case $SETTLE in ''|*[!0-9]*) die "--settle must be an integer" ;; esac
SETTLE=$((10#$SETTLE))
preflight

MODE_AUTO=$(repeat 0x00 16)
CONFIRM_MSG="Return fans to BMC auto mode (ignores GPU temps)"

apply_auto() {
  local host=$1 label=$2 now
  if [ "$DRY_RUN" = 1 ]; then
    echo "DRY  $label ($host): raw 0x3a 0xd8 $MODE_AUTO"
    return 0
  fi
  if ! set_mode "$host" $MODE_AUTO; then
    echo "FAIL $label ($host): could not set auto mode after retry (unreachable or auth?)"
    return 1
  fi
  sleep "$SETTLE"
  now=$(read_duty "$host")
  echo "OK   $label ($host): auto mode, duty now ${now:-unreadable}"
}

run_all apply_auto
