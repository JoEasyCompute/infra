# bmc-ntp.sh: BMC clock / NTP setup (ASRock Rack)

`bmc-ntp/bmc-ntp.sh` checks or enables NTP time sync on ASRock Rack BMCs
(AMI MegaRAC SP-X, as on the `ROME2D32GM-2T` 7V13 nodes). Run it as part of
new-server setup, and any time a BMC clock looks wrong.

## Why it matters

Out of the box these BMCs have NTP **disabled**, point at `pool.ntp.org` /
`time.nist.gov`, and have **no DNS servers**, so those names could never
resolve anyway. After any BMC reset the clock falls back to 1970. The result:
SEL entries, DCMI readings and audit logs carry 1970 timestamps, which makes
reset/outage forensics very hard. (This turned up on 7v13046-hostedai-12h on
2026-12-11. Every Warehouse 7V13 BMC was on 1970 time.)

The script sets the servers as **IP addresses** (Cloudflare anycast NTP
`162.159.200.1` / `162.159.200.123` by default) and turns NTP on.

It uses the BMC web API (`/api/settings/date-time`, the call the web UI's
Date & Time page makes). A Redfish `PATCH` of
`/redfish/v1/Managers/Self/NetworkProtocol` returns `204` on this firmware
but changes nothing, and Redfish keeps showing the stale NTP config even after
the web API has applied it. Trust `check`, not Redfish.

## Usage

```bash
export IPMI_PASSWORD=...          # BMC admin password (already in ~/.zshrc)

bmc-ntp/bmc-ntp.sh check 10.10.20.227                 # read-only status
bmc-ntp/bmc-ntp.sh apply 10.10.20.227                 # enable NTP (asks first)
bmc-ntp/bmc-ntp.sh apply -y -f bmc-ntp/warehouse.hosts
bmc-ntp/bmc-ntp.sh apply -n -f bmc-ntp/warehouse.hosts  # dry run
```

New server: `apply --clear-sel` also saves the SEL to `$SEL_BACKUP_DIR`
(default `./sel-backups/`) and then clears it, so a factory/burn-in SEL can't
fill up and silently stop logging (7v13046's SEL had been full since August).

```bash
bmc-ntp/bmc-ntp.sh apply --clear-sel <bmc-ip>
```

Output is one line per BMC:

```
OK   7v13046-hostedai-12h (10.10.20.227): ntp on [162.159.200.1 162.159.200.123], clock 2026-12-11T09:28:14Z (off 0s)
OFF  10.10.20.214 (10.10.20.214): ntp_auto=0 [pool.ntp.org time.nist.gov], clock 1970-01-22T14:41:45Z (off -20776d)
FAIL 7v13058-hostedai-12b (10.10.20.109): web login failed (unreachable, wrong password, or session limit)
```

`apply` leaves hosts that are already correct alone and is safe to re-run.
After enabling NTP it waits up to `SYNC_WAIT` seconds (default 60) for the
clock to come within `MAX_SKEW` seconds (default 10) of the local clock. In
practice these BMCs sync within a second.

## Options

| Option | Meaning |
|---|---|
| `check` / `apply` | first argument; `check` is the default and read-only |
| `-f, --hosts-file FILE` | `HOST [label]` per line; `#` comments, CRLF, BOM tolerated |
| `--ntp1 IP`, `--ntp2 IP` | NTP servers (default Cloudflare anycast IPs) |
| `--clear-sel` | `apply` only: back up then clear the SEL (needs `ipmitool`) |
| `-j, --jobs N` | parallel BMCs (default 8) |
| `-u, --user USER` | BMC user (default `admin`) |
| `-y, --yes` | skip the confirmation prompt |
| `-n, --dry-run` | show what `apply` would change |

Environment: `IPMI_PASSWORD` (required), `IPMI_USER`, `NTP1`, `NTP2`,
`MAX_SKEW`, `SYNC_WAIT`, `HTTP_TIMEOUT`, `SEL_BACKUP_DIR`, `JOBS`.
Requires `curl` and `python3`. The password is sent to curl on stdin, never
on a command line, and each web session is logged out (the BMCs only allow a
few at a time).

Exit status: `0` all OK, `1` any host failed or (for `check`) is not set up,
`2` usage error.

## Hosts files

Same format as `bmc-fan/` (`*.hosts` is gitignored because it contains real
IPs). BMC IPs are also in the GPUStatusCheck database
(`machine_network_snapshots.bmc_ip_address`).

## Troubleshooting

- `web login failed` but `ipmitool ... mc info` works: the BMC's web server
  is down (ports 80/443 closed). A BMC cold reset (`ipmitool ... mc reset
  cold`) usually brings it back. This restarts only the BMC, not the host.
  Seen on 7v13042-clore-16f and 7v13058-hostedai-12b (2026-12-11).
- `ntp enabled but clock still ...`: the BMC's management network can't reach
  the NTP server on udp/123. Use `--ntp1/--ntp2` with a reachable server.

## Tests

```bash
bash test/bmc-ntp-test.sh
```

Uses mocked `curl` and `ipmitool`; no BMC is contacted.
