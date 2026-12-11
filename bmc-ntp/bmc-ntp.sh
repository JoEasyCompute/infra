#!/usr/bin/env bash
# Check or set NTP time sync on ASRock Rack BMCs (AMI MegaRAC SP-X).
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# Hosts file parsing, parallel runner, confirm prompt, -f/-j/-u/-y/-n flags.
. "$HERE/../bmc-fan/bmc-fan-common.sh"

# Why the web API and not Redfish: on these BMCs (fw 1.26-1.40) a Redfish
# PATCH of /Managers/Self/NetworkProtocol NTP returns 204 and changes nothing.
# The BMC web UI's own endpoint (/api/settings/date-time) works.
# Why IP addresses: the BMCs ship with no DNS servers, so the factory
# defaults (pool.ntp.org, time.nist.gov) never resolve and the clock drifts
# back to 1970 after every BMC reset. Cloudflare's anycast NTP IPs work.
NTP1=${NTP1:-162.159.200.1}
NTP2=${NTP2:-162.159.200.123}
MAX_SKEW=${MAX_SKEW:-10}          # seconds of clock error still counted as OK
SYNC_WAIT=${SYNC_WAIT:-60}        # seconds to wait for the first NTP sync
HTTP_TIMEOUT=${HTTP_TIMEOUT:-20}
ACTION=""
CLEAR_SEL=0
SEL_BACKUP_DIR=${SEL_BACKUP_DIR:-$PWD/sel-backups}

usage() {
  cat <<EOF
Usage: $(basename "$0") [check|apply] [options] [BMC_HOST ...]

  check   (default) read-only: report each BMC's clock error and NTP settings
  apply   enable NTP with servers \$NTP1/\$NTP2, wait for the clock to sync,
          verify; safe to re-run (hosts already correct are left alone)

Options:
  -f, --hosts-file FILE  read BMC hosts from FILE ("HOST [label]" per line)
      --ntp1 IP          primary NTP server   (default $NTP1)
      --ntp2 IP          secondary NTP server (default $NTP2)
      --clear-sel        apply only: save the SEL to \$SEL_BACKUP_DIR, then
                         clear it (use on new servers; a full SEL stops logging)
  -j, --jobs N           BMCs to talk to in parallel (default $JOBS)
  -u, --user USER        BMC user (default \$IPMI_USER or admin)
  -y, --yes              do not ask for confirmation
  -n, --dry-run          show what apply would change, touch nothing
  -h, --help             show this help

Environment: IPMI_PASSWORD (required), IPMI_USER, NTP1, NTP2, MAX_SKEW,
SYNC_WAIT, HTTP_TIMEOUT, SEL_BACKUP_DIR, JOBS
Needs: curl, python3 (JSON parsing), ipmitool (only for --clear-sel).
The password is sent to curl on stdin, never on a command line.
Exit status: 0 all hosts OK, 1 some host failed or is off, 2 usage error.
EOF
}

EXTRA_SHIFT=0
parse_extra() {
  case $1 in
    --ntp1) [ $# -ge 2 ] || die "$1 needs an address"; NTP1=$2; EXTRA_SHIFT=2 ;;
    --ntp2) [ $# -ge 2 ] || die "$1 needs an address"; NTP2=$2; EXTRA_SHIFT=2 ;;
    --clear-sel) CLEAR_SEL=1; EXTRA_SHIFT=1 ;;
    *) return 1 ;;
  esac
}

case ${1:-} in
  check|apply) ACTION=$1; shift ;;
esac
parse_common "$@"
if [ -z "$ACTION" ] && [ "${#TARGETS[@]}" -gt 0 ]; then
  case ${TARGETS[0]} in
    check|apply)
      ACTION=${TARGETS[0]}
      if [ "${#TARGETS[@]}" -gt 1 ]; then
        TARGETS=("${TARGETS[@]:1}")
      else
        TARGETS=()
      fi ;;
  esac
fi
ACTION=${ACTION:-check}
for t in ${TARGETS[@]+"${TARGETS[@]}"}; do
  case $t in
    check|apply) die "unexpected '$t' among hosts (pass check|apply once before host arguments)" ;;
  esac
done

command -v curl >/dev/null || die "curl not found"
command -v python3 >/dev/null || die "python3 not found"
[ -n "${IPMI_PASSWORD:-}" ] || die "IPMI_PASSWORD is not set"
for v in MAX_SKEW SYNC_WAIT HTTP_TIMEOUT JOBS; do
  eval "x=\$$v"; case $x in ''|*[!0-9]*) die "$v must be a non-negative integer" ;; esac
  eval "$v=\$((10#$x))"
done
[ "$JOBS" -ge 1 ] || die "--jobs must be at least 1"
[ "$HTTP_TIMEOUT" -ge 1 ] || die "HTTP_TIMEOUT must be at least 1"
for s in "$NTP1" "$NTP2"; do
  case $s in *[!A-Za-z0-9.:-]*|'') die "bad NTP server '$s'" ;; esac
done
if [ "$CLEAR_SEL" = 1 ]; then
  [ "$ACTION" = apply ] || die "--clear-sel only works with apply"
  command -v ipmitool >/dev/null || die "ipmitool not found (needed for --clear-sel)"
  for v in IPMI_TIMEOUT IPMI_RETRIES; do
    eval "x=\$$v"; case $x in ''|*[!0-9]*) die "$v must be a positive integer" ;; esac
    eval "$v=\$((10#$x))"
    eval "[ \"\$$v\" -ge 1 ]" || die "$v must be a positive integer"
  done
fi

# --- BMC web session -------------------------------------------------------
# Each worker runs in its own subshell, so these globals are per host.
WS_DIR="" ; WS_TOKEN="" ; WS_HOST="" ; WS_URL_HOST=""

ws_url_host() {
  case $1 in
    *:*\[*\]*) echo "$1" ;;
    *:*)       echo "[$1]" ;;
    *)         echo "$1" ;;
  esac
}

ws_login() {
  WS_HOST=$1
  WS_URL_HOST=$(ws_url_host "$WS_HOST")
  WS_DIR=$(mktemp -d "${TMPDIR:-/tmp}/bmc-ntp.XXXXXX") || return 1
  chmod 700 "$WS_DIR"
  local resp
  # Password goes in on stdin (password@-), so it never shows up in `ps`.
  resp=$(printf '%s' "$IPMI_PASSWORD" | curl -sk -m "$HTTP_TIMEOUT" \
    -c "$WS_DIR/cookies" -X POST "https://$WS_URL_HOST/api/session" \
    --data-urlencode "username=$IPMI_USER" --data-urlencode "password@-") || return 1
  WS_TOKEN=$(printf '%s' "$resp" | python3 -c \
    'import json,sys
try:
    j = json.load(sys.stdin)
    print(j.get("CSRFToken","") if isinstance(j, dict) else "")
except Exception:
    print("")')
  [ -n "$WS_TOKEN" ]
}

ws_logout() {
  # BMCs allow only a few web sessions at once: always log out.
  if [ -n "$WS_TOKEN" ]; then
    curl -sk -m "$HTTP_TIMEOUT" -b "$WS_DIR/cookies" -H "X-CSRFTOKEN: $WS_TOKEN" \
      -X DELETE "https://$WS_URL_HOST/api/session" >/dev/null 2>&1
  fi
  [ -n "$WS_DIR" ] && rm -rf "$WS_DIR"
  WS_TOKEN="" ; WS_DIR=""
}

# ws METHOD PATH [JSON_BODY]
ws() {
  local args=(-sk -m "$HTTP_TIMEOUT" -b "$WS_DIR/cookies" -H "X-CSRFTOKEN: $WS_TOKEN" -X "$1")
  [ $# -ge 3 ] && args+=(-H "Content-Type: application/json" -d "$3")
  curl "${args[@]}" "https://$WS_URL_HOST$2"
}

# read_dt -> "auto\tntp1\tntp2\tskew_seconds\tbmc_iso" (skew = bmc - local clock)
read_dt() {
  ws GET /api/settings/date-time | python3 -c '
import json, sys, time, datetime
try:
    j = json.load(sys.stdin)
    if not isinstance(j, dict):
        sys.exit(1)
    ts = int(j["timestamp"])
    iso = datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
except Exception:
    sys.exit(1)
def clean(v, default):
    s = "" if v is None else str(v).strip()
    s = "_".join(s.split())
    return s or default
print("%s\t%s\t%s\t%d\t%s" % (
    clean(j.get("ntp_auto_date"), "?"),
    clean(j.get("primary_ntp"), "-"),
    clean(j.get("secondary_ntp"), "-"),
    ts - int(time.time()),
    iso,
))'
}

abs() { local n=$1; [ "$n" -lt 0 ] && n=$((-n)); echo "$n"; }

# fmt_skew SECONDS -> human readable
fmt_skew() {
  local s; s=$(abs "$1")
  if [ "$s" -lt 120 ]; then echo "${1}s"
  elif [ "$s" -lt 7200 ]; then echo "$(($1 / 60))m"
  elif [ "$s" -lt 172800 ]; then echo "$(($1 / 3600))h"
  else echo "$(($1 / 86400))d"; fi
}

is_good() { # auto ntp1 ntp2 skew
  [ "$1" = 1 ] && [ "$2" = "$NTP1" ] && [ "$3" = "$NTP2" ] && [ "$(abs "$4")" -le "$MAX_SKEW" ]
}

clear_sel() {
  local host=$1 label=$2 safe_label safe_host prefix f
  mkdir -p "$SEL_BACKUP_DIR" || return 1
  safe_label=$(printf '%s' "$label" | tr -c 'A-Za-z0-9._-' _)
  safe_host=$(printf '%s' "$host" | tr -c 'A-Za-z0-9._-' _)
  prefix=${safe_label:-$safe_host}
  if [ "$label" != "$host" ] && [ -n "$safe_host" ] && [ "$prefix" != "$safe_host" ]; then
    prefix="${prefix}_${safe_host}"
  fi
  f="$SEL_BACKUP_DIR/${prefix}-$(date -u +%Y%m%dT%H%M%SZ).sel.txt"
  # A full SEL (3600+ entries) takes minutes to read on these BMCs.
  if ! ipmi "$host" sel elist >"$f" 2>&1; then
    echo "SEL backup failed: $f"; return 1
  fi
  ipmi "$host" sel clear >/dev/null 2>&1 || { echo "sel clear failed (backup: $f)"; return 1; }
  echo "SEL cleared ($(wc -l <"$f" | tr -d ' ') entries saved to $f)"
}

worker() {
  local host=$1 label=$2 st auto n1 n2 skew iso waited read_ok body put_resp selmsg=""
  trap 'ws_logout' EXIT
  trap 'ws_logout; exit 130' INT
  trap 'ws_logout; exit 143' TERM
  if ! ws_login "$host"; then
    echo "FAIL $label ($host): web login failed (unreachable, wrong password, or session limit)"
    return 1
  fi
  if ! st=$(read_dt); then
    echo "FAIL $label ($host): /api/settings/date-time not readable (unsupported firmware?)"
    return 1
  fi
  IFS=$'\t' read -r auto n1 n2 skew iso <<<"$st"

  if [ "$ACTION" = check ]; then
    if is_good "$auto" "$n1" "$n2" "$skew"; then
      echo "OK   $label ($host): ntp on [$n1 $n2], clock $iso (off $(fmt_skew "$skew"))"
      return 0
    fi
    echo "OFF  $label ($host): ntp_auto=$auto [$n1 $n2], clock $iso (off $(fmt_skew "$skew"))"
    return 1
  fi

  if [ "$DRY_RUN" = 1 ]; then
    if is_good "$auto" "$n1" "$n2" "$skew"; then
      echo "DRY  $label ($host): already OK, nothing to change"
    else
      echo "DRY  $label ($host): would set ntp_auto 1 [$NTP1 $NTP2] (now: ntp_auto=$auto [$n1 $n2], off $(fmt_skew "$skew"))"
    fi
    [ "$CLEAR_SEL" = 1 ] && echo "DRY  $label ($host): would save SEL to $SEL_BACKUP_DIR and clear it"
    return 0
  fi

  if ! is_good "$auto" "$n1" "$n2" "$skew"; then
    body=$(printf '{"id":1,"primary_ntp":"%s","secondary_ntp":"%s","ntp_auto_date":1,"utc_minutes":0,"timezone":"Etc/GMT"}' "$NTP1" "$NTP2")
    if ! put_resp=$(ws PUT /api/settings/date-time "$body") || ! printf '%s' "$put_resp" | python3 -c '
import json, sys
try:
    j = json.load(sys.stdin)
except Exception:
    sys.exit(1)
if not isinstance(j, dict) or j.get("error"):
    sys.exit(1)
sys.exit(0 if str(j.get("ntp_auto_date", "")) == "1" else 1)'; then
      echo "FAIL $label ($host): BMC rejected the date-time update"
      return 1
    fi
    waited=0
    read_ok=0
    while :; do
      if st=$(read_dt); then
        IFS=$'\t' read -r auto n1 n2 skew iso <<<"$st"
        read_ok=1
        is_good "$auto" "$n1" "$n2" "$skew" && break
      fi
      [ "$waited" -ge "$SYNC_WAIT" ] && break
      sleep 5; waited=$((waited + 5))
    done
    if [ "$read_ok" != 1 ]; then
      echo "FAIL $label ($host): ntp enabled but /api/settings/date-time became unreadable during sync wait"
      return 1
    fi
    if ! is_good "$auto" "$n1" "$n2" "$skew"; then
      echo "FAIL $label ($host): ntp enabled but clock still $iso (off $(fmt_skew "$skew")) after ${SYNC_WAIT}s - can this BMC reach $NTP1 on udp/123?"
      return 1
    fi
  fi

  if [ "$CLEAR_SEL" = 1 ]; then
    selmsg=$(clear_sel "$host" "$label") || { echo "FAIL $label ($host): NTP OK but $selmsg"; return 1; }
    selmsg="; $selmsg"
  fi
  echo "OK   $label ($host): ntp on [$NTP1 $NTP2], clock $iso (off $(fmt_skew "$skew"))$selmsg"
}

if [ "$ACTION" = check ]; then
  ASSUME_YES=1   # read-only: no prompt
  CONFIRM_MSG="Check NTP"
else
  CONFIRM_MSG="Enable NTP [$NTP1 $NTP2]"
  [ "$CLEAR_SEL" = 1 ] && CONFIRM_MSG="$CONFIRM_MSG and save+clear the SEL"
fi
run_all worker
