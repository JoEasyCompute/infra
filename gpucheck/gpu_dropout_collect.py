"""Read-only Linux evidence collection for GPU dropout diagnostics."""

import csv
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import re
import subprocess
import tempfile


PCI = Path("/sys/bus/pci/devices")
PCI_SLOTS = Path("/sys/bus/pci/slots")
BDF = re.compile(r"^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$")
GPU_FIELDS = (
    ("uuid", "uuid"), ("pci.bus_id", "bdf"), ("name", "model"),
    ("driver_version", "driver_version"), ("temperature.gpu", "temperature"),
    ("utilization.gpu", "utilization"), ("power.draw", "power_draw"),
    ("power.limit", "power_limit"), ("pcie.replay_counter", "replay"),
)
THROTTLE_FIELDS = (
    "hw_slowdown", "hw_thermal_slowdown", "hw_power_brake_slowdown",
    "sw_thermal_slowdown", "sw_power_cap",
)
EVENT = re.compile(
    r"NVRM:|Xid|fallen off the bus|PCIe Bus Error|\bAER:|\bDPC:|"
    r"\bGHES\b|Hardware Error|gpu-watchdog|out of memory|thermal|"
    r"API mismatch|nvidia.*(?:failed|error)|amdgpu.*(?:failed|error)|"
    r"^Kernel command line:", re.I
)
OSC = re.compile(
    r"_OSC: (OS now controls|OS assumes control of|platform does not support|"
    r"not requesting control; platform does not support|not requesting OS control; OS requires|"
    r"platform retains control of PCIe features)\s*[\[(]([^\])]*)"
)
_OSC_CACHE = {}


def utc(timestamp=None):
    if timestamp is None:
        return datetime.now(timezone.utc).isoformat()
    return datetime.fromtimestamp(timestamp, timezone.utc).isoformat()


def journal_time(value, round_up=False):
    """Rewrite offset-aware ISO 8601 times in a form systemd 245 and later accept."""
    try:
        moment = datetime.fromisoformat(str(value))
    except ValueError:
        return str(value)
    if moment.tzinfo is None:
        return str(value)
    moment = moment.astimezone(timezone.utc)
    if round_up and moment.microsecond:
        moment += timedelta(seconds=1)
    return moment.strftime("%Y-%m-%d %H:%M:%S UTC")


def read(path):
    try:
        return path.read_text().strip()
    except OSError:
        return None


def probe(args, timeout=8, limit=2 * 1024 * 1024):
    """Cap retained output and use a deadline for each external command."""
    try:
        with tempfile.TemporaryFile() as output:
            try:
                result = subprocess.run(
                    args, stdout=output, stderr=subprocess.STDOUT, timeout=timeout,
                    stdin=subprocess.DEVNULL, check=False,
                )
            except FileNotFoundError:
                return "missing", ""
            except subprocess.TimeoutExpired:
                return "timeout", ""
            truncated = output.tell() > limit
            if truncated:
                output.seek(-limit, 2)
                output.readline()
            else:
                output.seek(0)
            data = output.read(limit).decode(errors="replace")
    except OSError as exc:
        return "error", str(exc)
    if result.returncode:
        return "error", data
    return ("truncated" if truncated else "ok"), data


def normalize_bdf(value):
    value = value.lower()
    if value.count(":") == 2 and len(value.split(":")[0]) == 8 and value.startswith("0000"):
        value = value[4:]
    return value if BDF.fullmatch(value) else None


def metric(value):
    try:
        return int(value)
    except ValueError:
        try:
            return float(value)
        except ValueError:
            return None


def driver_inventory():
    base_fields = [field for field, _ in GPU_FIELDS]
    queries = [
        base_fields + [f"clocks_event_reasons.{name}" for name in THROTTLE_FIELDS],
        base_fields + [f"clocks_throttle_reasons.{name}" for name in THROTTLE_FIELDS],
        base_fields,
        base_fields[:-1],
    ]
    for fields in queries:
        status, output = probe([
            "nvidia-smi", "--query-gpu=" + ",".join(fields), "--format=csv,noheader,nounits",
        ], timeout=15)  # Hosts without persistence mode can take seconds to initialize.
        if status != "error" or "not a valid field" not in output.lower():
            break
    gpus = {}
    if status != "ok":
        return status, gpus
    for row in csv.reader(output.splitlines(), skipinitialspace=True):
        if len(row) != len(fields):
            continue
        gpu = dict(zip((name for _, name in GPU_FIELDS), (value.strip() for value in row)))
        bdf = normalize_bdf(gpu.pop("bdf"))
        if not bdf:
            continue
        for name in ("temperature", "utilization", "power_draw", "power_limit", "replay"):
            gpu[name] = metric(gpu.get(name, ""))
        gpu["throttle"] = dict(zip(THROTTLE_FIELDS, (value.strip() for value in row[len(GPU_FIELDS):])))
        gpus[bdf] = gpu
    return status if gpus else "unparsed", gpus


def aer_counters(device):
    counters = {}
    for name in (
        "aer_dev_correctable", "aer_dev_nonfatal", "aer_dev_fatal",
        "aer_rootport_total_err_cor", "aer_rootport_total_err_nonfatal",
        "aer_rootport_total_err_fatal",
    ):
        data = read(device / name)
        if data is None:
            continue
        if data.isdecimal():
            counters[name] = int(data)
        else:
            for line in data.splitlines():
                fields = line.split()
                if len(fields) == 2 and fields[1].isdecimal():
                    counters[f"{name}/{fields[0]}"] = int(fields[1])
    return counters


def physical_slot(device):
    target = device.name.rsplit(".", 1)[0].lower()
    if PCI_SLOTS.is_dir():
        try:
            for entry in sorted(PCI_SLOTS.iterdir()):
                address = read(entry / "address")
                if address and address.lower() == target:
                    return entry.name
        except OSError:
            pass
    return read(device / "physical_slot")


def device_info(device):
    driver = device / "driver"
    service = Path("/sys/bus/pci_express/drivers/aer") / f"{device.name}:pcie002"
    return {
        "driver": driver.resolve().name if driver.is_symlink() else None,
        "path": [part for part in reversed(device.resolve().parts[:-1]) if BDF.fullmatch(part)],
        "aer": aer_counters(device),
        "aer_service": service.is_symlink(),
        "link_speed": read(device / "current_link_speed"),
        "link_width": read(device / "current_link_width"),
        "slot": physical_slot(device),
    }


def aer_blockers(cmdline):
    """Boot options that stop Linux from owning PCIe error reporting."""
    blockers = []
    for arg in (cmdline or "").split():
        if arg == "pcie_aspm=off":
            # Without ASPM support, _OSC never requests AER/DPC control.
            blockers.append(arg)
        elif arg.startswith("pci=") and "noaer" in arg[4:].split(","):
            blockers.append("pci=noaer")
    return sorted(set(blockers))


def osc_summary(text):
    """Summarize PCIe feature control negotiated through _OSC across root complexes."""
    granted, refused, notes = set(), set(), set()
    for line in text.splitlines():
        if "not requesting _OSC control" in line:
            notes.add("PCIe port services disabled")
        match = OSC.search(line)
        if not match:
            continue
        kind, items = match.groups()
        names = set(items.split())
        if kind in ("OS now controls", "OS assumes control of"):
            granted |= names
        elif kind.endswith("platform does not support"):
            refused |= names
        elif kind.startswith("not requesting OS control"):
            notes.add("Linux did not request control")
        else:
            notes.add("firmware retained control")
    if not (granted or refused or notes):
        return None
    # Only report a refusal that no root complex granted.
    return {"granted": sorted(granted), "refused": sorted(refused - granted), "notes": sorted(notes)}


def osc_state(boot):
    """Read this boot's _OSC lines once; they are logged in the first seconds of boot."""
    if boot in _OSC_CACHE:
        return _OSC_CACHE[boot]
    status, output = probe(
        ["journalctl", "-k", "-b", "0", "--no-pager", "-o", "cat", "--grep=_OSC"],
        timeout=12,
    )
    if status == "error" and ("--grep" in output or "pcre" in output.lower() or "unrecognized" in output.lower()):
        args = ["journalctl", "-k", "-b", "0", "--no-pager", "-o", "cat"]
        stat = read(Path("/proc/stat")) or ""
        started = next((int(line.split()[1]) for line in stat.splitlines() if line.startswith("btime ")), None)
        if started is not None:
            args += ["--until", journal_time(utc(started + 300), round_up=True)]
        status, output = probe(args, timeout=12)
    if status not in ("ok", "truncated"):
        return None
    summary = osc_summary(output)
    if summary is not None or status == "ok":
        _OSC_CACHE[boot] = summary
    return summary


def unbound_reason(osc):
    """Explain a GPU path with no Linux AER service, using the _OSC outcome when known."""
    if osc and "AER" in osc["refused"]:
        return "firmware", ("Firmware refused AER control (_OSC: platform does not support AER); "
                            "PCIe errors reach Linux only as firmware [Hardware Error] records")
    if osc and "firmware retained control" in osc["notes"]:
        return "firmware", "Firmware retained PCIe control (_OSC failed)"
    if osc and "AER" in osc["granted"]:
        return "unknown", "Linux owns AER per _OSC but no AER service is bound on this GPU path"
    if osc and "Linux did not request control" in osc["notes"]:
        return "unknown", "Linux did not request PCIe control through _OSC"
    return "unknown", ("No Linux AER service on this GPU path; firmware may have kept PCIe "
                       "error control (check _OSC in the kernel log)")


def snapshot():
    boot = read(Path("/proc/sys/kernel/random/boot_id"))
    if boot:
        boot = boot.replace("-", "")
    cmdline = read(Path("/proc/cmdline"))
    blockers = aer_blockers(cmdline)
    osc = osc_state(boot) if boot else None
    pci = {}
    coverage = {}
    gpu_devices = []
    if PCI.is_dir():
        for device in PCI.iterdir():
            vendor = read(device / "vendor")
            kind = read(device / "class")
            if vendor == "0x10de" and kind and kind.startswith("0x03"):
                gpu_devices.append(device)
        for device in gpu_devices:
            info = pci.setdefault(device.name, device_info(device))
            for port in info["path"]:
                if port not in pci:
                    pci[port] = device_info(PCI / port)
            active = [port for port in info["path"] if pci[port]["aer_service"]]
            status, reason = unbound_reason(osc)
            if active:
                status, reason = "active", "Linux AER service bound on " + ", ".join(active)
            elif blockers:
                status, reason = "disabled", ", ".join(blockers) + " on the command line blocks native AER"
            coverage[device.name] = {"status": status, "evidence": reason, "ports": info["path"]}
    driver_status, gpus = driver_inventory()
    return {
        "boot": boot, "time": utc(), "cmdline": cmdline, "pci": pci, "gpus": gpus,
        "driver_status": driver_status, "coverage": coverage, "osc": osc,
        "pci_status": "ok" if PCI.is_dir() else "unavailable",
    }


def journal(boot, since=None, until=None):
    args = ["journalctl", "--no-pager", "-o", "json", "--output-fields=MESSAGE,_SYSTEMD_UNIT",
            "-b", str(boot)]
    if since:
        args += ["--since", journal_time(since)]
    if until:
        args += ["--until", journal_time(until, round_up=True)]
    args += ["_TRANSPORT=kernel", "+", "_SYSTEMD_UNIT=gpu-watchdog.service",
             "+", "SYSLOG_IDENTIFIER=gpu-watchdog"]
    status, output = probe(args, timeout=12)
    events = []
    boot_id = None
    if status in ("ok", "truncated"):
        for line in output.splitlines():
            try:
                entry = json.loads(line)
                if not isinstance(entry, dict):
                    continue
                boot_id = entry.get("_BOOT_ID") or boot_id
                message = entry.get("MESSAGE")
                if not isinstance(message, str):
                    continue
                unit = entry.get("_SYSTEMD_UNIT")
                if unit == "gpu-watchdog.service" or EVENT.search(message):
                    events.append({
                        "time": utc(int(entry["__REALTIME_TIMESTAMP"]) / 1_000_000),
                        "boot": entry.get("_BOOT_ID"), "message": message,
                        "cursor": entry.get("__CURSOR"), "unit": unit,
                    })
            except (ValueError, TypeError, KeyError, OSError, OverflowError):
                continue
    return {"status": status, "events": events, "boot": boot_id,
            "detail": output[:500] if status == "error" else ""}


def bmc():
    clock_status, clock = probe(["ipmitool", "-I", "open", "sel", "time", "get"], timeout=4)
    captured = utc()
    if clock_status == "missing":
        return {"status": "missing", "entries": [], "clock": None}
    listing = "elist"
    status, entries = probe(["ipmitool", "-I", "open", "sel", "elist", "last", "100"], timeout=10)
    if status == "timeout":
        # elist resolves sensor names through the SDR, which is slow on some BMCs.
        listing = "list"
        status, entries = probe(["ipmitool", "-I", "open", "sel", "list", "last", "100"], timeout=8)
    return {"status": status, "listing": listing, "entries": entries.splitlines() if status in ("ok", "truncated") else [],
            "clock": clock.strip() if clock_status == "ok" else None,
            "clock_status": clock_status, "clock_observed_at": captured,
            "clock_alignment": "unknown"}
