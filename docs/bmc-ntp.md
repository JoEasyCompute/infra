# bmc-ntp.sh: BMC clock / NTP setup (ASRock Rack)

`bmc-ntp/bmc-ntp.sh` checks or enables NTP time sync on ASRock Rack BMCs
(AMI MegaRAC SP-X, as on the `ROME2D32GM-2T` 7V13 nodes). Run it as part of
new-server setup, and any time a BMC clock looks wrong.

## Why it matters

Out of the box these BMCs have NTP **disabled**, point at `pool.ntp.org` /
`time.nist.gov`, and have **no DNS servers**, so those names could never
resolve anyway. After any BMC reset the clock falls back to 1970. The result:
SEL entries, DCMI readings and audit logs carry 1970 timestamps, which makes
reset/outage forensics very hard.

The script sets the servers as **IP addresses** (Cloudflare anycast NTP
`162.159.200.1` / `162.159.200.123` by default) and turns NTP on.

It uses the BMC web API (`/api/settings/date-time`, the call the web UI's
Date & Time page makes). A Redfish `PATCH` of
`/redfish/v1/Managers/Self/NetworkProtocol` returns `204` on this firmware
but changes nothing, and Redfish keeps showing the stale NTP config even after
the web API has applied it. Trust `check`, not Redfish.

## Usage

```bash
export IPMI_PASSWORD=...          # BMC admin password

bmc-ntp/bmc-ntp.sh check 192.0.2.10                   # read-only status
bmc-ntp/bmc-ntp.sh apply 192.0.2.10                   # enable NTP (asks first)
bmc-ntp/bmc-ntp.sh apply -y -f bmc-ntp/site.hosts
bmc-ntp/bmc-ntp.sh apply -n -f bmc-ntp/site.hosts     # dry run
```

New server: `apply --clear-sel` also saves the SEL to `$SEL_BACKUP_DIR`
(default `./sel-backups/`) and then clears it, so a factory/burn-in SEL can't
fill up and silently stop logging.

```bash
bmc-ntp/bmc-ntp.sh apply --clear-sel <bmc-ip>
```

Output is one line per BMC:

```
OK   rack1-node01 (192.0.2.10): ntp on [162.159.200.1 162.159.200.123], clock 2026-12-11T09:28:14Z (off 0s)
OFF  192.0.2.11 (192.0.2.11): ntp_auto=0 [pool.ntp.org time.nist.gov], clock 1970-01-22T14:41:45Z (off -20776d)
FAIL rack1-node03 (192.0.2.12): web login failed (unreachable, wrong password, or session limit)
```

`apply` leaves hosts that are already correct alone and is safe to re-run.
After enabling NTP it waits up to `SYNC_WAIT` seconds (default 60) for the
clock to come within `MAX_SKEW` seconds (default 10) of the local clock. In
practice these BMCs sync within a second.

## Options

| Option | Meaning |
|---|---|
| `check` / `apply` | action (`check` is the default and read-only); accepted before or after flags |
| `-f, --hosts-file FILE` | `HOST [label]` per line; `#` comments, CRLF, BOM tolerated |
| `--ntp1 IP`, `--ntp2 IP` | NTP servers (default Cloudflare anycast IPs) |
| `--clear-sel` | `apply` only: back up then clear the SEL (needs `ipmitool`) |
| `-j, --jobs N` | parallel BMCs (default 8) |
| `-u, --user USER` | BMC user (default `admin`) |
| `-y, --yes` | skip the confirmation prompt |
| `-n, --dry-run` | show what `apply` would change |

Environment: `IPMI_PASSWORD` (required), `IPMI_USER`, `NTP1`, `NTP2`,
`MAX_SKEW`, `SYNC_WAIT`, `HTTP_TIMEOUT` (`>= 1`, default `20`),
`SEL_BACKUP_DIR`, `JOBS` (`>= 1`), plus `IPMI_TIMEOUT`/`IPMI_RETRIES` when
`--clear-sel` is used.
Requires `curl` and `python3`. The password is sent to curl on stdin, never
on a command line, and each web session is logged out on normal exit or
`INT`/`TERM` (the BMCs only allow a few concurrent sessions).

Exit status: `0` all OK, `1` any host failed or (for `check`) is not set up,
`2` usage error.

## Hosts files

Same format as `bmc-fan/` (`*.hosts` and `sel-backups/` are gitignored to keep
real BMC IPs and SEL dumps out of git). Store one ASRock Rack BMC list per site
next to the script (exclude non-ASRock/Supermicro nodes) and connect to the
matching site WireGuard/management VPN before running `check` or `apply`.

## Troubleshooting

- `web login failed` but `ipmitool ... mc info` works: the BMC's web server
  is down (ports 80/443 closed). A BMC cold reset (`ipmitool ... mc reset
  cold`) usually brings it back. This restarts only the BMC, not the host.
- `ntp enabled but clock still ...`: the BMC's management network can't reach
  the NTP server on udp/123. Use `--ntp1/--ntp2` with a reachable server.
  On some firmware `1.26` nodes where NTP showed enabled but the clock stayed
  ~59 min fast, toggling NTP off and back on in the web UI (Settings → Date &
  Time) kicked sync; re-run `check` later to confirm it holds sync.

## Tests

```bash
bash test/bmc-ntp-test.sh
```

Uses mocked `curl` and `ipmitool`; no BMC is contacted.
