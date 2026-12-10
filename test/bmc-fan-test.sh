#!/usr/bin/env bash
# Isolated regression tests for bmc-fan/ scripts using mocked ipmitool.
# Compatible with bash 3.2 (macOS) and modern bash (Linux).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

MOCK_BIN="$TEST_TMP/bin"
STATE_DIR="$TEST_TMP/state"
mkdir -p "$MOCK_BIN" "$STATE_DIR"

# Mock ipmitool supporting both -I lanplus and -I open for raw 0x3a 0xd8/0xd6/0xda.
cat > "$MOCK_BIN/ipmitool" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
host="local"
args=()
while [ $# -gt 0 ]; do
    case "$1" in
        -H) host="$2"; shift 2 ;;
        -I|-U|-N|-R) shift 2 ;;
        -E) shift ;;
        *) args+=("$1"); shift ;;
    esac
done

case "${args[0]:-}:${args[1]:-}:${args[2]:-}" in
    raw:0x3a:0xd8)
        [ "$host" != "unreachable.example" ] || exit 1
        # Simulate a busy BMC rejecting the first 0xd8 mode write (e.g. fw 1.39).
        if [ "$host" = "mode-retry.example" ] && [ ! -f "$MOCK_STATE/$host.mode_retried" ]; then
            touch "$MOCK_STATE/$host.mode_retried"
            exit 1
        fi
        printf '%s\n' "${args[3]:-}" > "$MOCK_STATE/$host.mode"
        ;;
    raw:0x3a:0xd6)
        # Simulate one host dropping its first duty write to exercise retry.
        if [ "$host" = "retry.example" ] && [ ! -f "$MOCK_STATE/$host.retried" ]; then
            touch "$MOCK_STATE/$host.retried"
            exit 0
        fi
        printf '%s\n' "${args[3]:-}" > "$MOCK_STATE/$host.duty"
        ;;
    raw:0x3a:0xda)
        case "$host" in
            truncated.example)
                echo " 64 64"
                exit 0
                ;;
            corrupt.example)
                echo " 64 zz 64 64 64 64 64 64"
                exit 0
                ;;
        esac
        duty="28"
        if [ -f "$MOCK_STATE/$host.mode" ] && [ "$(cat "$MOCK_STATE/$host.mode")" = "0x01" ] && [ -f "$MOCK_STATE/$host.duty" ]; then
            duty="$(cat "$MOCK_STATE/$host.duty")"
            duty="${duty#0x}"
        fi
        printf ' %s %s %s %s %s %s %s %s 00 00 00 00 00 00 00 00\n' \
            "$duty" "$duty" "$duty" "$duty" "$duty" "$duty" "$duty" "$duty"
        ;;
    *)
        echo "unexpected ipmitool call: ${args[*]}" >&2
        exit 1
        ;;
esac
EOF
chmod +x "$MOCK_BIN/ipmitool"

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_contains() {
    local haystack="$1" needle="$2" label="$3"
    printf '%s\n' "$haystack" | grep -Fq -- "$needle" || fail "$label (missing '$needle' in: $haystack)"
}

export PATH="$MOCK_BIN:$PATH"
export MOCK_STATE="$STATE_DIR"

# 1. Leading-zero --duty must NOT be parsed as octal (080 -> 0x50, 050 -> 0x32).
out=$(/bin/bash "$ROOT_DIR/bmc-fan/bmc-fan-max.sh" --dry-run -d 080 192.0.2.1 2>&1)
assert_contains "$out" "raw 0x3a 0xd6 0x50 0x50" "bmc-fan-max --duty 080 converts to decimal 0x50"
out=$(/bin/bash "$ROOT_DIR/bmc-fan/bmc-fan-max.sh" --dry-run -d 050 192.0.2.1 2>&1)
assert_contains "$out" "raw 0x3a 0xd6 0x32 0x32" "bmc-fan-max --duty 050 converts to decimal 0x32"
out=$(/bin/bash "$ROOT_DIR/bmc-fan/bmc-fan-local.sh" --dry-run -d 080 max 2>&1)
assert_contains "$out" "raw 0x3a 0xd6 0x50 0x50" "bmc-fan-local --duty 080 converts to decimal 0x50"

# 2. --jobs 00, FAN_HEADERS 0/17, and missing hosts must exit 2 cleanly (no hang).
rc=0; /bin/bash "$ROOT_DIR/bmc-fan/bmc-fan-max.sh" --dry-run -j 00 192.0.2.1 >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "expected exit 2 for -j 00, got $rc"
rc=0; FAN_HEADERS=0 /bin/bash "$ROOT_DIR/bmc-fan/bmc-fan-max.sh" --dry-run 192.0.2.1 >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "expected exit 2 for FAN_HEADERS=0, got $rc"
rc=0; FAN_HEADERS=17 /bin/bash "$ROOT_DIR/bmc-fan/bmc-fan-local.sh" --dry-run status >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "expected exit 2 for FAN_HEADERS=17, got $rc"
rc=0; MODE_RETRY_DELAY=abc /bin/bash "$ROOT_DIR/bmc-fan/bmc-fan-max.sh" --dry-run 192.0.2.1 >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "expected exit 2 for MODE_RETRY_DELAY=abc in bmc-fan-max, got $rc"
rc=0; MODE_RETRY_DELAY=abc /bin/bash "$ROOT_DIR/bmc-fan/bmc-fan-local.sh" --dry-run max >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "expected exit 2 for MODE_RETRY_DELAY=abc in bmc-fan-local, got $rc"
rc=0; /bin/bash "$ROOT_DIR/bmc-fan/bmc-fan-max.sh" --dry-run -- >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "expected exit 2 for empty -- target list, got $rc"

# 3. Hosts file with UTF-8 BOM, CRLF line endings, comments, and trailing blank line.
hosts_file="$TEST_TMP/sample.hosts"
printf '\xef\xbb\xbf# comment\r\n192.0.2.10 node-a\r\n192.0.2.11 node-b # inline comment\r\n\r\n' > "$hosts_file"
out=$(/bin/bash "$ROOT_DIR/bmc-fan/bmc-fan-max.sh" --dry-run -f "$hosts_file" 2>&1)
assert_contains "$out" "DRY  node-a (192.0.2.10):" "BOM + CRLF host 1 parsed cleanly"
assert_contains "$out" "DRY  node-b (192.0.2.11):" "inline comment + CRLF host 2 parsed cleanly"
assert_contains "$out" "--- 2 ok, 0 failed (of 2)" "exact host count after blank/comment lines"
printf '%s' "$out" | grep -q $'\r' && fail "CRLF leaked into output"

# 4. End-to-end mocked apply_max with mode retry, duty retry, and failure checks.
out=$(IPMI_PASSWORD=testpass MODE_RETRY_DELAY=00 /bin/bash "$ROOT_DIR/bmc-fan/bmc-fan-max.sh" -y -d 080 192.0.2.20 retry.example mode-retry.example 2>&1)
assert_contains "$out" "OK   192.0.2.20 (192.0.2.20): duty 80 80 80 80 80 80 80 80" "bmc-fan-max applies and verifies 80%"
assert_contains "$out" "OK   retry.example (retry.example): duty 80 80 80 80 80 80 80 80" "bmc-fan-max retries first duty write"
assert_contains "$out" "OK   mode-retry.example (mode-retry.example): duty 80 80 80 80 80 80 80 80" "bmc-fan-max retries first rejected mode write"
assert_contains "$out" "--- 3 ok, 0 failed (of 3)" "all 3 mocked hosts succeeded"

rc=0
out=$(IPMI_PASSWORD=testpass MODE_RETRY_DELAY=0 /bin/bash "$ROOT_DIR/bmc-fan/bmc-fan-max.sh" -y truncated.example corrupt.example unreachable.example 2>&1) || rc=$?
[ "$rc" -eq 1 ] || fail "expected exit 1 when hosts fail verification, got $rc"
assert_contains "$out" "FAIL truncated.example (truncated.example): duty reads 'unreadable'" "truncated 0xda rejected"
assert_contains "$out" "FAIL corrupt.example (corrupt.example): duty reads 'unreadable'" "non-hex 0xda rejected"
assert_contains "$out" "FAIL unreachable.example (unreachable.example): could not set manual mode after retry" "unreachable host fails after retry"
assert_contains "$out" "--- 0 ok, 3 failed (of 3)" "all 3 failure modes counted"

# 5. bmc-fan-auto.sh with --settle 00 (leading zero) and mode retry succeeds cleanly.
rm -f "$STATE_DIR/mode-retry.example.mode_retried"
out=$(IPMI_PASSWORD=testpass MODE_RETRY_DELAY=0 /bin/bash "$ROOT_DIR/bmc-fan/bmc-fan-auto.sh" -y -s 00 192.0.2.20 mode-retry.example 2>&1)
assert_contains "$out" "OK   192.0.2.20 (192.0.2.20): auto mode, duty now 40 40 40 40 40 40 40 40" "bmc-fan-auto restores auto mode"
assert_contains "$out" "OK   mode-retry.example (mode-retry.example): auto mode, duty now 40 40 40 40 40 40 40 40" "bmc-fan-auto retries first rejected mode write"
assert_contains "$out" "--- 2 ok, 0 failed (of 2)" "both auto hosts succeeded"

echo "PASS: bmc-fan regression tests"
