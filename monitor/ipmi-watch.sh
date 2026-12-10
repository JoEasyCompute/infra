#!/usr/bin/env bash
set -euo pipefail

### CONFIG ############################################################

BASE_DIR="/opt/ipmi-watch"
CSV_FILE="$BASE_DIR/targets.csv"
LEGACY_CSV_FILE="$BASE_DIR/target.csv"
STATE_FILE="$BASE_DIR/state.json"
LOCK_FILE="/var/lock/ipmi-watch.lock"

IPMI_USER="${IPMI_USER:-ADMIN}"
# The BMC password is never stored in this script or the repo. In order:
#   1. IPMI_PASS or IPMI_PASSWORD in the environment
#   2. $CRED_FILE, root-only (0600), with lines:  IPMI_USER=ADMIN  and  IPMI_PASS=...
# It is handed to ipmitool through the environment (-E), not -P, so it never
# shows up in `ps` output.
CRED_FILE="${IPMI_WATCH_CRED_FILE:-/etc/ipmi-watch/credentials}"
MAIL_TO="${IPMI_WATCH_MAIL_TO:-you@example.com}"
MAIL_SUBJECT_PREFIX="IPMI DOWN"

IPMITOOL_TIMEOUT=8   # seconds

# Prometheus textfile collector (node_exporter)
PROM_DIR="/var/lib/node_exporter/textfile_collector"
PROM_FILE="$PROM_DIR/ipmi_watch.prom"

########################################################################

NOW_ISO="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
NOW_EPOCH="$(date -u +%s)"

# ─── Credentials ─────────────────────────────────────────────────────────
load_credentials() {
  local line key val mode owner
  IPMI_PASS="${IPMI_PASS:-${IPMI_PASSWORD:-}}"
  if [[ -z "$IPMI_PASS" && -f "$CRED_FILE" ]]; then
    mode="$(stat -c '%a' "$CRED_FILE")"; owner="$(stat -c '%u' "$CRED_FILE")"
    if [[ "$owner" != "$(id -u)" || "$mode" =~ [1-7][0-9]$|[1-7]$ ]]; then
      echo "ipmi-watch: $CRED_FILE must be owned by $(id -un) and not readable by others (chmod 600)" >&2
      exit 2
    fi
    # Parsed as data, never sourced
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line%$'\r'}"
      line="${line#"${line%%[![:space:]]*}"}"
      [[ "$line" =~ ^IPMI_(USER|PASS|PASSWORD)= ]] || continue
      key="${line%%=*}"
      val="${line#*=}"
      if [[ "$val" =~ ^\'(.*)\'$ ]]; then
        val="${BASH_REMATCH[1]}"
      elif [[ "$val" =~ ^\"(.*)\"$ ]]; then
        val="${BASH_REMATCH[1]}"
      fi
      case "$key" in
        IPMI_USER) IPMI_USER="$val" ;;
        IPMI_PASS|IPMI_PASSWORD) IPMI_PASS="$val" ;;
      esac
    done < "$CRED_FILE"
  fi
  if [[ -z "$IPMI_PASS" ]]; then
    echo "ipmi-watch: no BMC password. Set IPMI_PASS, or create $CRED_FILE (0600) with IPMI_PASS=..." >&2
    exit 2
  fi
  export IPMI_PASSWORD="$IPMI_PASS"   # read by ipmitool -E
  unset IPMI_PASS
}
load_credentials

exec 9>"$LOCK_FILE"
flock -n 9 || exit 0

mkdir -p "$BASE_DIR"

if [[ ! -f "$CSV_FILE" ]] && [[ -f "$LEGACY_CSV_FILE" ]]; then
  CSV_FILE="$LEGACY_CSV_FILE"
fi

# Initialise state file if missing
if [[ ! -f "$STATE_FILE" ]]; then
  jq -n \
    --arg now "$NOW_ISO" \
    '{
      version: 1,
      updated_at: $now,
      hosts: {}
    }' > "$STATE_FILE"
fi

STATE="$(cat "$STATE_FILE")"
ALERTS=()
ALERT_IPS=()

# Helper: run ipmitool check
check_ipmi() {
  local ip="$1"
  local out rc

  out="$(
    timeout "$IPMITOOL_TIMEOUT" \
      ipmitool -I lanplus -H "$ip" -U "$IPMI_USER" -E \
      chassis power status 2>&1
  )" || rc=$?

  rc="${rc:-0}"

  if [[ "$rc" -eq 0 ]]; then
    echo "UP|$out"
  else
    echo "DOWN|$out"
  fi
}

while IFS=, read -r ipmi_ip hostname server_ip || [[ -n "${ipmi_ip:-}" ]]; do
  ipmi_ip="${ipmi_ip#$'\xef\xbb\xbf'}"
  ipmi_ip="${ipmi_ip%$'\r'}"
  hostname="${hostname:-}"
  hostname="${hostname%$'\r'}"
  server_ip="${server_ip:-}"
  server_ip="${server_ip%$'\r'}"
  ipmi_ip="${ipmi_ip#"${ipmi_ip%%[![:space:]]*}"}"
  ipmi_ip="${ipmi_ip%"${ipmi_ip##*[![:space:]]}"}"
  hostname="${hostname#"${hostname%%[![:space:]]*}"}"
  hostname="${hostname%"${hostname##*[![:space:]]}"}"
  server_ip="${server_ip#"${server_ip%%[![:space:]]*}"}"
  server_ip="${server_ip%"${server_ip##*[![:space:]]}"}"

  [[ -z "$ipmi_ip" ]] && continue
  [[ "$ipmi_ip" =~ ^# ]] && continue
  [[ "${ipmi_ip,,}" == "ipmi_ip" ]] && continue

  RESULT="$(check_ipmi "$ipmi_ip")"
  STATUS="${RESULT%%|*}"
  REASON="${RESULT#*|}"
  REASON="$(echo "$REASON" | head -n1 | tr -s ' ')"

  HOST_EXISTS="$(jq -r --arg ip "$ipmi_ip" '.hosts[$ip] != null' <<<"$STATE")"

  if [[ "$HOST_EXISTS" != "true" ]]; then
    STATE="$(jq \
      --arg ip "$ipmi_ip" \
      --arg hn "$hostname" \
      --arg sip "$server_ip" \
      '.hosts[$ip] = {
        hostname: $hn,
        server_ip: $sip,
        status: "UNKNOWN",
        down_since: null,
        alert_count: 0,
        last_alert_ts: null,
        last_error: null,
        last_ok_ts: null,
        last_check_epoch: null
      }' <<<"$STATE")"
  fi

  PREV_STATUS="$(jq -r --arg ip "$ipmi_ip" '.hosts[$ip].status' <<<"$STATE")"
  ALERT_COUNT="$(jq -r --arg ip "$ipmi_ip" '.hosts[$ip].alert_count' <<<"$STATE")"

  # Always refresh metadata and per-host check timestamp from CSV
  STATE="$(jq \
    --arg ip "$ipmi_ip" \
    --arg hn "$hostname" \
    --arg sip "$server_ip" \
    --argjson now_epoch "$NOW_EPOCH" \
    '
    .hosts[$ip].hostname = $hn |
    .hosts[$ip].server_ip = $sip |
    .hosts[$ip].last_check_epoch = $now_epoch
    ' <<<"$STATE")"

  if [[ "$STATUS" == "UP" ]]; then
    if [[ "$PREV_STATUS" == "DOWN" ]]; then
      STATE="$(jq \
        --arg ip "$ipmi_ip" \
        --arg now "$NOW_ISO" \
        '
        .hosts[$ip].status = "UP" |
        .hosts[$ip].down_since = null |
        .hosts[$ip].alert_count = 0 |
        .hosts[$ip].last_alert_ts = null |
        .hosts[$ip].last_error = null |
        .hosts[$ip].last_ok_ts = $now
        ' <<<"$STATE")"
    else
      STATE="$(jq \
        --arg ip "$ipmi_ip" \
        --arg now "$NOW_ISO" \
        '.hosts[$ip].status = "UP" | .hosts[$ip].last_ok_ts = $now' <<<"$STATE")"
    fi
    continue
  fi

  # STATUS == DOWN
  if [[ "$PREV_STATUS" != "DOWN" ]]; then
    STATE="$(jq \
      --arg ip "$ipmi_ip" \
      --arg now "$NOW_ISO" \
      '
      .hosts[$ip].status = "DOWN" |
      .hosts[$ip].down_since = $now |
      .hosts[$ip].alert_count = 0
      ' <<<"$STATE")"
    ALERT_COUNT=0
  fi

  STATE="$(jq \
    --arg ip "$ipmi_ip" \
    --arg err "$REASON" \
    '.hosts[$ip].last_error = $err' <<<"$STATE")"

  if (( ALERT_COUNT < 2 )); then
    ALERTS+=(
      "$(printf "%s | %s | %s | down since %s | alert %d/2 | %s" \
        "$hostname" "$server_ip" "$ipmi_ip" \
        "$(jq -r --arg ip "$ipmi_ip" '.hosts[$ip].down_since' <<<"$STATE")" \
        "$((ALERT_COUNT + 1))" "$REASON")"
    )
    ALERT_IPS+=("$ipmi_ip")
  fi

done < "$CSV_FILE"

# Send email before incrementing/persisting alert_count so failed mail delivery retries next run
if (( ${#ALERTS[@]} > 0 )); then
  if {
    echo "The following IPMI endpoints are unreachable:"
    echo
    printf '%s\n' "${ALERTS[@]}"
    echo
    echo "This alert will be sent at most twice per outage."
  } | mail -s "$MAIL_SUBJECT_PREFIX (${#ALERTS[@]})" "$MAIL_TO"; then
    for alert_ip in "${ALERT_IPS[@]}"; do
      STATE="$(jq \
        --arg ip "$alert_ip" \
        --arg now "$NOW_ISO" \
        '
        .hosts[$ip].alert_count += 1 |
        .hosts[$ip].last_alert_ts = $now
        ' <<<"$STATE")"
    done
  else
    echo "ipmi-watch: failed to send alert email to $MAIL_TO" >&2
  fi
fi

STATE="$(jq --arg now "$NOW_ISO" '.updated_at = $now' <<<"$STATE")"

# Persist state atomically
TMP_STATE="${STATE_FILE}.tmp"
echo "$STATE" > "$TMP_STATE"
mv "$TMP_STATE" "$STATE_FILE"

# --- Prometheus textfile export (node_exporter textfile collector) ---
mkdir -p "$PROM_DIR"
PROM_TMP="${PROM_FILE}.tmp"

jq -r '
  def prom_escape:
    tostring | gsub("\\\\"; "\\\\") | gsub("\""; "\\\"") | gsub("\n"; "\\n");
  def labels:
    "{ipmi_ip=\"" + (.ipmi|prom_escape) + "\",hostname=\"" + (.hn|prom_escape) + "\",server_ip=\"" + (.sip|prom_escape) + "\"}";
  [
    .hosts
    | to_entries[]
    | {
        ipmi: .key,
        hn: (.value.hostname // ""),
        sip: (.value.server_ip // ""),
        up: (if .value.status == "UP" then 1 else 0 end),
        ac: (.value.alert_count // 0),
        lce: (.value.last_check_epoch // 0),
        ds: (if (.value.down_since // "") == "" then "0" else (try ((.value.down_since|fromdateiso8601)|tostring) catch "0") end),
        ok: (if (.value.last_ok_ts // "") == "" then "0" else (try ((.value.last_ok_ts|fromdateiso8601)|tostring) catch "0") end)
      }
  ] as $rows
  | (
      "# HELP ipmi_watch_up IPMI reachability via ipmitool (1=up, 0=down/unknown)",
      "# TYPE ipmi_watch_up gauge",
      ($rows[] | "ipmi_watch_up" + labels + " " + (.up|tostring)),
      "# HELP ipmi_watch_alert_count Number of alerts sent in the current outage (0..2)",
      "# TYPE ipmi_watch_alert_count gauge",
      ($rows[] | "ipmi_watch_alert_count" + labels + " " + (.ac|tostring)),
      "# HELP ipmi_watch_last_check_epoch Last time the check ran for this target (unix epoch)",
      "# TYPE ipmi_watch_last_check_epoch gauge",
      ($rows[] | "ipmi_watch_last_check_epoch" + labels + " " + (.lce|tostring)),
      "# HELP ipmi_watch_down_since_epoch Outage start time if down, else 0 (unix epoch)",
      "# TYPE ipmi_watch_down_since_epoch gauge",
      ($rows[] | "ipmi_watch_down_since_epoch" + labels + " " + .ds),
      "# HELP ipmi_watch_last_ok_epoch Last successful check time, else 0 (unix epoch)",
      "# TYPE ipmi_watch_last_ok_epoch gauge",
      ($rows[] | "ipmi_watch_last_ok_epoch" + labels + " " + .ok)
    )
' "$STATE_FILE" > "$PROM_TMP"

mv "$PROM_TMP" "$PROM_FILE"
# --- end Prometheus export ---
