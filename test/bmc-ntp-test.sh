#!/usr/bin/env bash
# Isolated regression tests for bmc-ntp/bmc-ntp.sh using mocked curl/ipmitool.
# Compatible with bash 3.2 (macOS) and modern bash (Linux).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

MOCK_BIN="$TEST_TMP/bin"
STATE_DIR="$TEST_TMP/state"
mkdir -p "$MOCK_BIN" "$STATE_DIR"
PW='s3cret &pw=1'

# Mock curl emulating the AMI MegaRAC web API used by bmc-ntp.sh.
#   off.example     1970 clock, NTP off with the factory hostnames
#   good.example    already synced to the default servers
#   nosync.example  accepts the update but the clock never syncs
#   down.example    unreachable
#   hourahead.example  clock ~1 h fast (skew formatting)
cat > "$MOCK_BIN/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$MOCK_STATE/curl.argv"
method=GET; body=""; url=""; pw_from_stdin=0
while [ $# -gt 0 ]; do
    case "$1" in
        -X) method="$2"; shift 2 ;;
        -d) body="$2"; shift 2 ;;
        -m|-b|-c|-H) shift 2 ;;
        --data-urlencode)
            [ "$2" = "password@-" ] && pw_from_stdin=1
            shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
rest=${url#https://}; host=${rest%%/*}; path=/${rest#*/}
[ "$host" != "down.example" ] || exit 7
st="$MOCK_STATE/$host"
[ -f "$st.auto" ] || { echo 0 > "$st.auto"; echo pool.ntp.org > "$st.n1"; echo time.nist.gov > "$st.n2"; }
if [ "$host" = "good.example" ] && [ ! -f "$st.init" ]; then
    touch "$st.init"; echo 1 > "$st.auto"; echo 162.159.200.1 > "$st.n1"; echo 162.159.200.123 > "$st.n2"
fi
case "$method:$path" in
    POST:/api/session)
        pw=""; [ "$pw_from_stdin" = 1 ] && pw=$(cat)
        if [ "$pw" = "$MOCK_PW" ]; then echo '{ "ok": 0, "privilege": 4, "CSRFToken": "tok123" }'
        else echo '{ "error": "Invalid Authentication", "code": 15000 }'; fi ;;
    DELETE:/api/session)
        touch "$st.logout"; echo '{ "ok": 0 }' ;;
    GET:/api/settings/date-time)
        if [ "$host" = "blankntp.example" ]; then
            printf '{ "id": 1, "primary_ntp": "162.159.200.1", "secondary_ntp": " ", "ntp_auto_date": 1, "utc_minutes": 0, "timestamp": %s, "timezone": "Etc\\/GMT" }\n' "$(date +%s)"
            exit 0
        fi
        if [ "$host" = "badts.example" ]; then
            echo '{ "id": 1, "primary_ntp": "162.159.200.1", "secondary_ntp": "162.159.200.123", "ntp_auto_date": 1, "timestamp": 99999999999999999 }'
            exit 0
        fi
        if [ "$host" = "goneafterput.example" ] && [ -f "$st.put" ]; then
            exit 52
        fi
        ts=1867019
        if [ "$(cat "$st.auto")" = 1 ] && [ "$host" != "nosync.example" ]; then ts=$(date +%s); fi
        [ "$host" = "hourahead.example" ] && ts=$(( $(date +%s) + 3599 ))
        printf '{ "id": 1, "primary_ntp": "%s", "secondary_ntp": "%s", "ntp_auto_date": %s, "utc_minutes": 0, "timestamp": %s, "timezone": "Etc\\/GMT" }\n' \
            "$(cat "$st.n1")" "$(cat "$st.n2")" "$(cat "$st.auto")" "$ts" ;;
    PUT:/api/settings/date-time)
        if [ "$host" = "errput.example" ]; then
            echo '{ "error": "Busy", "ntp_auto_date": 1 }'
            exit 0
        fi
        touch "$st.put"
        printf '%s' "$body" | python3 -c '
import json, sys
j = json.load(sys.stdin); st = sys.argv[1]
open(st + ".auto", "w").write(str(j["ntp_auto_date"]) + "\n")
open(st + ".n1", "w").write(j["primary_ntp"] + "\n")
open(st + ".n2", "w").write(j["secondary_ntp"] + "\n")
print(json.dumps(j, indent=1))' "$st" ;;
    *) echo '{ "error": "Invalid API Call", "code": 1010 }' ;;
esac
EOF

cat > "$MOCK_BIN/ipmitool" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
host=""; args=()
while [ $# -gt 0 ]; do
    case "$1" in
        -H) host="$2"; shift 2 ;;
        -I|-U|-N|-R) shift 2 ;;
        -E) shift ;;
        *) args+=("$1"); shift ;;
    esac
done
case "${args[0]:-}:${args[1]:-}" in
    sel:elist) printf '   1 | 08/27/26 | 09:55:36 BST | Critical Interrupt | PCI PERR | Asserted\n   2 | 08/27/26 | 09:56:00 BST | Critical Interrupt | PCI PERR | Asserted\n' ;;
    sel:clear) touch "$MOCK_STATE/$host.selclear"; echo "Clearing SEL." ;;
    *) echo "unexpected ipmitool call: ${args[*]}" >&2; exit 1 ;;
esac
EOF
chmod +x "$MOCK_BIN/curl" "$MOCK_BIN/ipmitool"

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_contains() {
    printf '%s\n' "$1" | grep -Fq -- "$2" || fail "$3 (missing '$2' in: $1)"
}

export PATH="$MOCK_BIN:$PATH" MOCK_STATE="$STATE_DIR" MOCK_PW="$PW" IPMI_PASSWORD="$PW"
export SYNC_WAIT=0 TMPDIR="$TEST_TMP"
S="$ROOT_DIR/bmc-ntp/bmc-ntp.sh"

# check is read-only and reports both states; exit 1 when any host is off.
set +e
out=$("$S" check off.example good.example 2>&1); rc=$?
set -e
[ "$rc" = 1 ] || fail "check with an unsynced host should exit 1 (got $rc)"
assert_contains "$out" "OFF  off.example" "check reports unsynced BMC"
assert_contains "$out" "1970-01-22T14:36:59Z" "check shows the bad clock"
assert_contains "$out" "OK   good.example" "check reports synced BMC"
[ ! -f "$STATE_DIR/off.example.put" ] || fail "check must not write"
[ -f "$STATE_DIR/off.example.logout" ] || fail "check must log out of the web session"

# dry run changes nothing.
out=$("$S" apply -n off.example 2>&1)
assert_contains "$out" "would set ntp_auto 1 [162.159.200.1 162.159.200.123]" "dry run describes change"
[ ! -f "$STATE_DIR/off.example.put" ] || fail "dry run must not write"

# apply without -y and without a terminal refuses.
set +e
out=$("$S" apply off.example </dev/null 2>&1); rc=$?
set -e
[ "$rc" = 2 ] || fail "non-interactive apply without --yes should exit 2 (got $rc)"

# apply fixes the host, leaves an already-good host untouched.
out=$("$S" apply -y off.example good.example 2>&1)
assert_contains "$out" "OK   off.example (off.example): ntp on [162.159.200.1 162.159.200.123]" "apply enables NTP"
assert_contains "$out" "2 ok, 0 failed" "apply summary"
[ ! -f "$STATE_DIR/good.example.put" ] || fail "apply must skip hosts that are already correct"
"$S" check off.example >/dev/null || fail "check after apply should pass"

# custom servers via flags.
out=$("$S" apply -y --ntp1 10.0.0.1 --ntp2 10.0.0.2 good.example 2>&1)
assert_contains "$out" "ntp on [10.0.0.1 10.0.0.2]" "custom NTP servers applied"
# hosts on other servers count as "not configured" and get moved back.
out=$("$S" apply -y good.example 2>&1)
assert_contains "$out" "ntp on [162.159.200.1 162.159.200.123]" "re-apply restores default servers"

# a clock that never syncs and an unreachable BMC both fail with exit 1.
set +e
out=$("$S" apply -y nosync.example down.example 2>&1); rc=$?
set -e
[ "$rc" = 1 ] || fail "apply with failures should exit 1 (got $rc)"
assert_contains "$out" "FAIL nosync.example" "unsynced clock is a failure"
assert_contains "$out" "udp/123" "sync failure hints at NTP reachability"
assert_contains "$out" "FAIL down.example (down.example): web login failed" "unreachable BMC fails"

# an hour-ish error is shown in minutes, not rounded down to "0h".
set +e
out=$("$S" check hourahead.example 2>&1)
set -e
assert_contains "$out" "(off 59m)" "skew under 2h shown in minutes"

# wrong password fails cleanly.
set +e
out=$(IPMI_PASSWORD=wrong "$S" check good.example 2>&1); rc=$?
set -e
[ "$rc" = 1 ] || fail "wrong password should exit 1"
assert_contains "$out" "web login failed" "wrong password reported"

# --clear-sel saves the SEL before clearing it.
out=$(SEL_BACKUP_DIR="$TEST_TMP/selbk" "$S" apply -y --clear-sel "sel.example" 2>&1)
assert_contains "$out" "SEL cleared (2 entries saved to" "SEL cleared after backup"
[ -f "$STATE_DIR/sel.example.selclear" ] || fail "sel clear not sent"
ls "$TEST_TMP"/selbk/sel.example-*.sel.txt >/dev/null 2>&1 || fail "SEL backup file missing"
set +e
"$S" check --clear-sel good.example >/dev/null 2>&1; rc=$?
set -e
[ "$rc" = 2 ] || fail "--clear-sel with check should be a usage error"

# hosts file with labels, comments and CRLF.
printf '# comment\r\noff.example  rack-a1 \r\n\r\ngood.example rack-a2\n' > "$TEST_TMP/t.hosts"
out=$("$S" check -f "$TEST_TMP/t.hosts" 2>&1)
assert_contains "$out" "OK   rack-a1 (off.example)" "hosts-file label used"
assert_contains "$out" "2 ok, 0 failed (of 2)" "hosts-file parsed"

# flags placed before check|apply still work and do not treat "apply" as a host.
out=$("$S" -n apply off.example 2>&1)
assert_contains "$out" "DRY  off.example (off.example): already OK" "flags before apply parsed cleanly"
assert_contains "$out" "1 ok, 0 failed (of 1)" "apply not treated as host"
set +e
"$S" check apply good.example >/dev/null 2>&1; rc=$?
set -e
[ "$rc" = 2 ] || fail "duplicate action should exit 2 (got $rc)"

# numeric bounds: HTTP_TIMEOUT=0 and invalid IPMI_TIMEOUT with --clear-sel exit 2;
# leading zeros like MAX_SKEW=08 normalize cleanly.
set +e
HTTP_TIMEOUT=0 "$S" check good.example >/dev/null 2>&1; rc=$?
set -e
[ "$rc" = 2 ] || fail "HTTP_TIMEOUT=0 should exit 2 (got $rc)"
set +e
IPMI_TIMEOUT=0 "$S" apply -y --clear-sel good.example >/dev/null 2>&1; rc=$?
set -e
[ "$rc" = 2 ] || fail "IPMI_TIMEOUT=0 with --clear-sel should exit 2 (got $rc)"
MAX_SKEW=08 SYNC_WAIT=00 HTTP_TIMEOUT=05 JOBS=02 "$S" check good.example >/dev/null 2>&1 \
    || fail "leading-zero numeric env vars should normalize in base 10"

# whitespace-only secondary_ntp does not shift read_dt columns or crash abs/fmt_skew.
set +e
out=$("$S" check blankntp.example 2>&1); rc=$?
set -e
[ "$rc" = 1 ] || fail "blankntp.example should exit 1 (got $rc)"
assert_contains "$out" "OFF  blankntp.example (blankntp.example): ntp_auto=1 [162.159.200.1 -]" "whitespace secondary_ntp normalized to '-'"

# out-of-range BMC timestamp fails cleanly without a Python traceback.
set +e
out=$("$S" check badts.example 2>&1); rc=$?
set -e
[ "$rc" = 1 ] || fail "badts.example should exit 1 (got $rc)"
assert_contains "$out" "/api/settings/date-time not readable" "bad timestamp handled cleanly"
if printf '%s\n' "$out" | grep -Fq "Traceback"; then fail "bad timestamp leaked Python traceback"; fi

# PUT response containing an error key is rejected even if ntp_auto_date is echoed.
set +e
out=$("$S" apply -y errput.example 2>&1); rc=$?
set -e
[ "$rc" = 1 ] || fail "error PUT response should fail (got $rc)"
assert_contains "$out" "BMC rejected the date-time update" "error PUT response rejected"

# read_dt failure during sync wait reports unreadable endpoint instead of stale 1970 clock.
set +e
out=$("$S" apply -y goneafterput.example 2>&1); rc=$?
set -e
[ "$rc" = 1 ] || fail "goneafterput.example should fail (got $rc)"
assert_contains "$out" "/api/settings/date-time became unreadable during sync wait" "unreadable sync poll reported accurately"

# duplicate labels with --clear-sel do not collide on backup filenames.
printf 'sel1.example dup-label\nsel2.example dup-label\n' > "$TEST_TMP/dupsel.hosts"
out=$(SEL_BACKUP_DIR="$TEST_TMP/dupselbk" "$S" apply -y --clear-sel -f "$TEST_TMP/dupsel.hosts" 2>&1)
assert_contains "$out" "2 ok, 0 failed (of 2)" "duplicate-label SEL clear succeeded"
[ "$(ls "$TEST_TMP"/dupselbk/*.sel.txt | wc -l | tr -d ' ')" = "2" ] || fail "duplicate-label SEL backups collided"

# literal IPv6 host is bracketed in curl URL.
out=$("$S" check 2001:db8::10 2>&1) || true
assert_contains "$(cat "$STATE_DIR/curl.argv")" "https://[2001:db8::10]/api/session" "IPv6 host bracketed in URL"

# the password never appears on a curl command line.
if grep -Fq -- "$PW" "$STATE_DIR/curl.argv"; then fail "password leaked onto curl argv"; fi
# no session files left behind.
if ls "$TEST_TMP"/bmc-ntp.* >/dev/null 2>&1; then fail "session temp dirs not cleaned up"; fi

echo "bmc-ntp tests passed"
