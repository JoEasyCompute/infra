# shellcheck shell=bash
# Shared helpers for bmc-fan-max.sh / bmc-fan-auto.sh.
#
# Target: ASRock Rack ROME2D32GM-2T (4U8G-ROME2-2T) BMC, firmware 1.40.
# OEM raw commands (netfn 0x3a) observed on this firmware:
#   0xda                 read fan duty, 16 bytes, hex percent (0x64 = 100%);
#                        only the first 8 are real headers (FAN1-FAN8), the
#                        rest read 0
#   0xd8 <16 bytes>      fan mode per header: 0x01 = manual, 0x00 = auto
#   0xd6 <16 bytes>      manual duty per header, hex percent
# 0xd6 only sticks once the headers are in manual mode, so always send 0xd8
# first. Manual mode survives OS reboots; it may not survive a BMC power loss.
#
# Compatible with bash 3.2 (macOS /bin/bash). Requires ipmitool.
# The password is read from IPMI_PASSWORD via `ipmitool -E` and is never
# printed or passed on the command line.

IPMI_USER=${IPMI_USER:-admin}
IPMI_TIMEOUT=${IPMI_TIMEOUT:-5}   # seconds per attempt (ipmitool -N)
IPMI_RETRIES=${IPMI_RETRIES:-2}   # attempts (ipmitool -R)
MODE_RETRY_DELAY=${MODE_RETRY_DELAY:-3}  # pause before re-sending a rejected fan-mode command
JOBS=${JOBS:-8}
FAN_HEADERS=${FAN_HEADERS:-8}     # physical fan headers reported by 0xda
ASSUME_YES=0
DRY_RUN=0
HOSTS_FILE=""
TARGETS=()

die() { echo "error: $*" >&2; exit 2; }

# repeat VALUE COUNT -> "VALUE VALUE ..."
repeat() { local i out=""; for ((i = 0; i < $2; i++)); do out="$out $1"; done; echo "${out# }"; }

ipmi() {
  local host=$1; shift
  ipmitool -I lanplus -H "$host" -U "$IPMI_USER" -E \
    -N "$IPMI_TIMEOUT" -R "$IPMI_RETRIES" "$@"
}

# set_mode HOST BYTES... : send the 0xd8 fan-mode command, retrying once after
# a short pause (a busy BMC occasionally rejects it; seen on fw 1.39).
set_mode() {
  local host=$1; shift
  ipmi "$host" raw 0x3a 0xd8 "$@" >/dev/null 2>&1 && return 0
  sleep "$MODE_RETRY_DELAY"
  ipmi "$host" raw 0x3a 0xd8 "$@" >/dev/null 2>&1
}

# read_duty HOST -> "100 100 ..." (decimal percent of the first FAN_HEADERS
# headers), non-zero on failure
read_duty() {
  local raw b out="" i=0
  raw=$(ipmi "$1" raw 0x3a 0xda 2>/dev/null) || return 1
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

# all_equal "a b c" VALUE -> true if every word equals VALUE
all_equal() { local w; for w in $1; do [ "$w" = "$2" ] || return 1; done; [ -n "$1" ]; }

# Parse common flags; leaves positional hosts in TARGETS.
# Extra script-specific flags are handled by the caller via parse_extra().
parse_common() {
  while [ $# -gt 0 ]; do
    case $1 in
      -f|--hosts-file) [ $# -ge 2 ] || die "$1 needs a file"; HOSTS_FILE=$2; shift 2 ;;
      -j|--jobs)       [ $# -ge 2 ] || die "$1 needs a number"; JOBS=$2; shift 2 ;;
      -u|--user)       [ $# -ge 2 ] || die "$1 needs a user"; IPMI_USER=$2; shift 2 ;;
      -y|--yes)        ASSUME_YES=1; shift ;;
      -n|--dry-run)    DRY_RUN=1; shift ;;
      -h|--help)       usage; exit 0 ;;
      --)              shift; [ $# -gt 0 ] && TARGETS+=("$@"); break ;;
      -*)
        if declare -F parse_extra >/dev/null && parse_extra "$@"; then
          shift "$EXTRA_SHIFT"
        else
          die "unknown option $1 (see --help)"
        fi ;;
      *)               TARGETS+=("$1"); shift ;;
    esac
  done
}

# Build the list of "HOST LABEL" lines from -f and positional args.
# Hosts file format: one host per line, first field = BMC address, the rest
# is an optional label (e.g. machine name). Blank lines and '#' comments ignored.
collect_targets() {
  local line host label
  if [ -n "$HOSTS_FILE" ]; then
    [ -r "$HOSTS_FILE" ] || die "cannot read $HOSTS_FILE"
    while IFS= read -r line || [ -n "$line" ]; do
      line=${line#$'\xef\xbb\xbf'}
      line=${line%$'\r'}
      line=${line%%#*}
      read -r host label <<<"$line"
      [ -n "$host" ] && echo "$host ${label:-$host}"
    done <"$HOSTS_FILE"
  fi
  for host in ${TARGETS[@]+"${TARGETS[@]}"}; do echo "$host $host"; done
}

preflight() {
  command -v ipmitool >/dev/null || die "ipmitool not found"
  [ "$DRY_RUN" = 1 ] || [ -n "${IPMI_PASSWORD:-}" ] || die "IPMI_PASSWORD is not set"
  case $JOBS in ''|*[!0-9]*) die "--jobs must be a positive integer" ;; esac
  JOBS=$((10#$JOBS))
  [ "$JOBS" -ge 1 ] || die "--jobs must be a positive integer"
  case $FAN_HEADERS in ''|*[!0-9]*) die "FAN_HEADERS must be an integer between 1 and 16" ;; esac
  FAN_HEADERS=$((10#$FAN_HEADERS))
  [ "$FAN_HEADERS" -ge 1 ] && [ "$FAN_HEADERS" -le 16 ] || die "FAN_HEADERS must be between 1 and 16"
  case $IPMI_TIMEOUT in ''|*[!0-9]*) die "IPMI_TIMEOUT must be a positive integer" ;; esac
  IPMI_TIMEOUT=$((10#$IPMI_TIMEOUT))
  [ "$IPMI_TIMEOUT" -ge 1 ] || die "IPMI_TIMEOUT must be a positive integer"
  case $IPMI_RETRIES in ''|*[!0-9]*) die "IPMI_RETRIES must be a positive integer" ;; esac
  IPMI_RETRIES=$((10#$IPMI_RETRIES))
  [ "$IPMI_RETRIES" -ge 1 ] || die "IPMI_RETRIES must be a positive integer"
  case $MODE_RETRY_DELAY in ''|*[!0-9]*) die "MODE_RETRY_DELAY must be an integer" ;; esac
  MODE_RETRY_DELAY=$((10#$MODE_RETRY_DELAY))
}

# confirm "message" COUNT
confirm() {
  [ "$ASSUME_YES" = 1 ] || [ "$DRY_RUN" = 1 ] && return 0
  [ -t 0 ] || die "refusing to run non-interactively without --yes"
  local ans
  printf '%s on %d BMC(s). Continue? [y/N] ' "$1" "$2" >&2
  read -r ans
  case $ans in y|Y|yes|YES) return 0 ;; *) echo "aborted" >&2; exit 1 ;; esac
}

# run_all WORKER_FUNCTION : runs WORKER "host" "label" for every target with
# up to $JOBS in parallel, prints one result line per host, and returns
# non-zero if any host failed.
run_all() {
  local worker=$1 targets n host label rc=0 j
  targets=$(collect_targets) || exit $?
  [ -n "$targets" ] || die "no hosts given (pass hosts as arguments or use -f FILE)"
  n=$(printf '%s\n' "$targets" | wc -l | tr -d ' ')
  confirm "$CONFIRM_MSG" "$n"

  BMC_FAN_TMP=$(mktemp -d "${TMPDIR:-/tmp}/bmc-fan.XXXXXX") || die "mktemp failed"
  _bmc_fan_cleanup() { rm -rf "${BMC_FAN_TMP:-}"; }
  _bmc_fan_abort() {
    local sig_rc=$1 pids
    pids=$(jobs -rp 2>/dev/null || true)
    if [ -n "$pids" ]; then
      kill $pids 2>/dev/null || true
      wait $pids 2>/dev/null || true
    fi
    exit "$sig_rc"
  }
  trap '_bmc_fan_cleanup' EXIT
  trap '_bmc_fan_abort 130' INT
  trap '_bmc_fan_abort 143' TERM
  local tmp=$BMC_FAN_TMP

  local i=0
  while read -r host label; do
    i=$((i + 1))
    while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do sleep 0.2; done
    ( "$worker" "$host" "$label" >"$tmp/$i.out" 2>&1; echo $? >"$tmp/$i.rc"; cat "$tmp/$i.out" ) &
  done <<<"$targets"
  wait

  local ok=0 bad=0
  for ((j = 1; j <= i; j++)); do
    if [ -f "$tmp/$j.rc" ] && [ "$(cat "$tmp/$j.rc")" = 0 ]; then
      ok=$((ok + 1))
    else
      bad=$((bad + 1)); rc=1
    fi
  done
  echo "--- $ok ok, $bad failed (of $n)"
  return $rc
}
