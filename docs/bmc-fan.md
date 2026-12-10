# BMC Fan Control (`bmc-fan/`)

Out-of-band and in-band IPMI fan-duty scripts for **ASRock Rack `ROME2D32GM-2T` (`4U8G-ROME2-2T`)** GPU servers (observed on BMC firmware `1.39` / `1.40`).

On these boards, the BMC's automatic fan curve only tracks CPU, DIMM, and PSU sensors — **not GPU temperatures** — so under heavy GPU load the chassis fans settle around 30–40% duty. These scripts let operators lock all fan headers to a verified fixed duty (default 100%) across a fleet or locally on a host, and return them to automatic control when needed.

---

## Scripts

| File | Transport | Purpose |
|---|---|---|
| [bmc-fan/bmc-fan-max.sh](../bmc-fan/bmc-fan-max.sh) | Remote (`ipmitool -I lanplus`) | Set manual fan mode and fixed duty (30–100%, default 100%) on one or more BMCs in parallel, then verify readback |
| [bmc-fan/bmc-fan-auto.sh](../bmc-fan/bmc-fan-auto.sh) | Remote (`ipmitool -I lanplus`) | Return one or more BMCs to automatic BMC-controlled fan mode and report settled duty |
| [bmc-fan/bmc-fan-common.sh](../bmc-fan/bmc-fan-common.sh) | *(library)* | Shared flag parsing, hosts-file loader, parallel worker runner, and readback helpers for the remote scripts |
| [bmc-fan/bmc-fan-local.sh](../bmc-fan/bmc-fan-local.sh) | Local (`ipmitool -I open`) | Standalone in-band host script (`max`, `auto`, `status`) using `/dev/ipmi0` — requires root, no BMC password needed |

---

## OEM Raw IPMI Protocol (`netfn 0x3a`)

Observed on ASRock Rack `ROME2D32GM-2T` firmware `1.40`:

| Command | Payload | Meaning |
|---|---|---|
| `raw 0x3a 0xda` | *(none)* | Read current fan duty: returns 16 hex percent bytes (`0x64` = 100%). The first 8 bytes (`FAN_HEADERS=8`) are physical headers (`FAN1`–`FAN8`); the remaining 8 read `0x00`. |
| `raw 0x3a 0xd8` | 16 bytes | Set fan mode per header: `0x01` = manual, `0x00` = auto. |
| `raw 0x3a 0xd6` | 16 bytes | Set manual duty per header in hex percent (`0x1e`–`0x64` for 30–100%). |

> **Ordering, retries & persistence:**
> - **Mode retry (`0xd8`)**: Busy BMCs occasionally reject the first `0xd8` mode switch (observed on firmware `1.39`). All write paths (`bmc-fan-max.sh`, `bmc-fan-auto.sh`, and `bmc-fan-local.sh max|auto`) automatically retry `0xd8` once after `MODE_RETRY_DELAY` seconds (default `3` s) before reporting failure.
> - **Duty write & verification (`0xd6` / `0xda`)**: `0xd6` only sticks after the headers are in manual mode, so `bmc-fan-max.sh` and `bmc-fan-local.sh max` always send `0xd8` first, wait 1 s, send `0xd6`, verify all `FAN_HEADERS` bytes via `0xda`, and retry `0xd6` once if readback does not yet match.
> - **Persistence**: Manual mode survives OS reboots, but may reset to auto after a BMC cold reset or AC power loss.

---

## Remote Fleet Usage (`bmc-fan-max.sh` / `bmc-fan-auto.sh`)

### Prerequisites

- `ipmitool` installed on the operator workstation or jump host
- Bash 3.2+ (compatible with macOS `/bin/bash` and Ubuntu `bash`)
- `IPMI_PASSWORD` exported in the environment (passed via `ipmitool -E`; never printed or placed on the command line)

### Hosts File Format

Store real BMC inventories in `bmc-fan/*.hosts` — [bmc-fan/.gitignore](../bmc-fan/.gitignore) ignores `*.hosts` so live BMC IPs stay out of git.

```text
# Format: <bmc-ip-or-host> [optional label]
# Blank lines, '#' comments, UTF-8 BOM, and CRLF line endings are handled automatically.
192.0.2.10 rack1-node01
192.0.2.11 rack1-node02
```

### Examples

```bash
# Read the BMC password without echoing it to the terminal or shell history
read -rs -p "BMC password: " IPMI_PASSWORD; echo
export IPMI_PASSWORD

# Preview raw commands without contacting any BMC (no password required)
./bmc-fan/bmc-fan-max.sh --dry-run -f bmc-fan/myrack.hosts

# Set all hosts in a hosts file to 100% manual fan duty (asks for confirmation)
./bmc-fan/bmc-fan-max.sh -f bmc-fan/myrack.hosts

# Set a specific duty (e.g. 80%) on individual BMCs non-interactively
./bmc-fan/bmc-fan-max.sh -y -d 80 192.0.2.10 192.0.2.11

# Return BMCs to automatic mode and check duty after 15 seconds
./bmc-fan/bmc-fan-auto.sh -f bmc-fan/myrack.hosts -s 15
```

### Remote Options & Environment

| Flag | Applies to | Description |
|---|---|---|
| `-f, --hosts-file FILE` | `max`, `auto` | Read `HOST [label]` lines from `FILE` (combinable with positional hosts) |
| `-d, --duty PERCENT` | `max` | Target duty `30`–`100` (default `100`) |
| `-s, --settle SECONDS` | `auto` | Wait before reading back settled duty (default `10`) |
| `-j, --jobs N` | `max`, `auto` | Parallel BMC workers (default `8`, must be `>= 1`) |
| `-u, --user USER` | `max`, `auto` | IPMI username (default `$IPMI_USER` or `admin`) |
| `-y, --yes` | `max`, `auto` | Skip interactive confirmation (required when stdin is not a TTY) |
| `-n, --dry-run` | `max`, `auto` | Print raw commands without sending them |
| `-h, --help` | `max`, `auto` | Print usage |

Environment overrides: `IPMI_PASSWORD` (required unless `--dry-run`), `IPMI_USER` (`admin`), `IPMI_TIMEOUT` (`5` s per attempt), `IPMI_RETRIES` (`2`), `MODE_RETRY_DELAY` (`3` s pause before retrying a rejected `0xd8` mode command), `JOBS` (`8`), `SETTLE` (`10`), `FAN_HEADERS` (`8`, valid range `1`–`16`).

---

## Local In-Band Usage (`bmc-fan-local.sh`)

`bmc-fan/bmc-fan-local.sh` is intentionally standalone (no dependency on `bmc-fan-common.sh`) so it can be copied directly to `/usr/local/sbin/bmc-fan-local.sh` on GPU hosts. It talks to the local BMC through `/dev/ipmi0` (`ipmitool -I open`), loads `ipmi_devintf`/`ipmi_si` if needed, logs actions to syslog (`tag: bmc-fan`), and checks the DMI motherboard model against `EXPECTED_BOARD` (`ROME2D32GM`) before sending write commands (`max`/`auto`).

### Examples

```bash
# Check current fan duty on all 8 headers
sudo ./bmc-fan/bmc-fan-local.sh status

# Set fans to 100% manual duty and verify
sudo ./bmc-fan/bmc-fan-local.sh max

# Set fans to 80% quietly (for cron or systemd)
sudo ./bmc-fan/bmc-fan-local.sh max -d 80 -q

# Return to BMC auto mode
sudo ./bmc-fan/bmc-fan-local.sh auto

# Dry-run without root or BMC hardware
./bmc-fan/bmc-fan-local.sh --dry-run -d 85 max
```

### Local Options & Environment

| Flag | Description |
|---|---|
| `max \| auto \| status` | Required action |
| `-d, --duty PERCENT` | Target duty for `max`, `30`–`100` (default `100`) |
| `-s, --settle SEC` | Wait before readback after `auto` (default `10`) |
| `-n, --dry-run` | Print raw commands and exit without touching the BMC |
| `-q, --quiet` | Suppress normal output; print only on failure (suitable for cron/systemd) |
| `--force` | Bypass the DMI motherboard model check (`EXPECTED_BOARD`) |
| `-h, --help` | Print usage |

Environment overrides: `FAN_HEADERS` (`8`, range `1`–`16`), `SETTLE` (`10`), `MODE_RETRY_DELAY` (`3` s pause before retrying a rejected `0xd8` mode command), `EXPECTED_BOARD` (`ROME2D32GM`, cannot be empty unless `--force` is passed).

### Persisting Across AC Power Loss (Optional systemd Unit)

Because manual fan mode may reset after a full BMC power loss, install `bmc-fan-local.sh` to `/usr/local/sbin/` and run it at boot via a `oneshot` systemd unit:

```bash
sudo install -m 0755 bmc-fan/bmc-fan-local.sh /usr/local/sbin/bmc-fan-local.sh
```

```ini
# /etc/systemd/system/bmc-fan-max.service
[Unit]
Description=Set ASRock Rack BMC fans to manual duty
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/bmc-fan-local.sh max -q
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
```

---

## Exit Codes

| Code | Meaning |
|---|---|
| `0` | All targets succeeded and verified (`status` / `max` / `auto`) |
| `1` | One or more BMCs failed command execution or readback verification, or interactive confirmation was aborted |
| `2` | Usage, validation, or prerequisite error (`ipmitool` missing, invalid range, wrong motherboard without `--force`, missing `IPMI_PASSWORD`) |

---

## Development Verification

Run the isolated mocked regression test suite (works on macOS Bash 3.2 and Linux without real BMCs):

```bash
bash test/bmc-fan-test.sh
```
