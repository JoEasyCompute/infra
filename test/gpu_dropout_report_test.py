"""Fixture checks for incident correlation and inventory loss."""
import contextlib
import io
import json
from pathlib import Path
import runpy
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

GPUCHECK = Path(__file__).resolve().parents[1] / "gpucheck"
sys.path.insert(0, str(GPUCHECK))
CLI = runpy.run_path(str(GPUCHECK / "gpu-dropout"))
import gpu_dropout_collect as collect
GPU = "0000:01:00.0"
PORT = "0000:00:01.0"
OTHER = "0000:00:02.0"


def sample(**overrides):
    return {
        "boot": "one", "time": "2026-12-05T06:00:00+00:00",
        "gpus": {GPU: {"uuid": "GPU-fixture"}}, "driver_status": "ok",
        "pci": {GPU: {"path": [PORT]}, PORT: {"aer": {"fatal": 0}}},
    } | overrides


class ReportTest(unittest.TestCase):
    def test_inventory_loss_uses_pci_when_driver_times_out(self):
        self.assertEqual(CLI["changes"](sample(), sample(pci={}, gpus={}, driver_status="timeout")),
                         {GPU: "PCI function absent"})
        self.assertEqual(CLI["changes"](sample(), sample(gpus={}, driver_status="timeout")), {})
        self.assertEqual(CLI["changes"](sample(), sample(gpus={}, pci={GPU: {"driver": "vfio-pci"}})), {})

    def test_path_correlation_and_historical_identity(self):
        events = [
            {"boot": "one", "time": "2026-12-05T06:00:01+00:00",
             "message": f"{port}: AER: Uncorrectable (Fatal)"}
            for port in (PORT, OTHER)
        ]
        events.append({"boot": "one", "time": "2026-12-05T06:00:02+00:00",
                       "message": "NVRM: Xid (PCI:0000:01:00): 79, GPU has fallen off the bus"})
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            CLI["report"]({"boot": "one", "samples": [sample(), sample(boot="two")],
                           "baseline": sample(), "journal": {"status": "ok", "events": events}})
        findings = output.getvalue().split("Timeline")[0]
        self.assertIn("GPU-fixture", findings)
        self.assertIn(PORT, findings)
        self.assertNotIn(OTHER, findings)

    def test_counter_decrease_starts_new_baseline(self):
        samples = [sample(pci={PORT: {"aer": {"fatal": count}}}) for count in (10, 12, 1, 4)]
        self.assertEqual(CLI["counter_growth"](samples, {PORT}), [(PORT, "fatal", 5)])


    def test_xid_79_not_confused_with_bus_79(self):
        loss = CLI["loss_event"]
        self.assertTrue(loss({"message": "NVRM: Xid (PCI:0000:01:00): 79, pid=1, GPU has fallen off the bus."}))
        self.assertFalse(loss({"message": "NVRM: Xid (PCI:0000:79:00): 13, pid=1, Graphics Exception"}))
        self.assertFalse(loss({"message": "NVRM: Xid (PCI:0000:79:00): 79", "unit": "other.service"}))

    def test_gpu_missing_after_reboot(self):
        before = sample(gpus={GPU: {"uuid": "GPU-a"}, OTHER: {"uuid": "GPU-b"}},
                        pci={GPU: {}, OTHER: {}})
        moved = sample(boot="two", gpus={"0000:41:00.0": {"uuid": "GPU-a"}, OTHER: {"uuid": "GPU-b"}})
        self.assertEqual(CLI["changes"](before, moved), {})
        gone = sample(boot="two", gpus={OTHER: {"uuid": "GPU-b"}}, pci={OTHER: {}})
        self.assertEqual(CLI["changes"](before, gone), {GPU: "GPU not enumerated after reboot"})
        unbound = sample(boot="two", gpus={OTHER: {"uuid": "GPU-b"}}, pci={GPU: {"driver": "vfio-pci"}})
        self.assertEqual(CLI["changes"](before, unbound), {})
        failed = sample(boot="two", gpus={}, driver_status="error", coverage={OTHER: {}})
        self.assertEqual(CLI["changes"](before, failed), {GPU: "GPU not enumerated after reboot"})
        enumerated = sample(boot="two", gpus={}, driver_status="error", coverage={GPU: {}, OTHER: {}})
        self.assertEqual(CLI["changes"](before, enumerated), {})

    def test_cross_boot_report_keeps_identity(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            CLI["report"]({"boot": "two", "samples": [sample(boot="two", gpus={})], "baseline": sample(),
                           "lost": {GPU: "GPU not enumerated after reboot"},
                           "journal": {"status": "ok", "events": []}})
        text = output.getvalue()
        self.assertIn("GPU-fixture", text)
        self.assertIn("(previous boot)", text)
        self.assertIn("accept-inventory", text)

    def test_corrupt_state_file_uses_default(self):
        with TemporaryDirectory() as directory, contextlib.redirect_stderr(io.StringIO()):
            path = Path(directory) / "rolling.json"
            path.write_text('[{"boot": ')
            self.assertEqual(CLI["read"](path, []), [])

    def test_journal_time_accepted_by_older_systemd(self):
        self.assertEqual(collect.journal_time("2026-12-05T06:00:00.500000+00:00"), "2026-12-05 06:00:00 UTC")
        self.assertEqual(collect.journal_time("2026-12-05T08:00:00.500000+02:00", round_up=True),
                         "2026-12-05 06:00:01 UTC")
        for value in ("-2h", "2026-12-05 06:00:00 UTC", "2026-12-05 06:00:00"):
            self.assertEqual(collect.journal_time(value), value)

    def test_aer_blockers(self):
        self.assertEqual(collect.aer_blockers("ro pcie_aspm=off pci=realloc=on pcie_aspm.policy=performance"),
                         ["pcie_aspm=off"])
        self.assertEqual(collect.aer_blockers("ro pci=realloc=on,noaer pcie_aspm=off"),
                         ["pci=noaer", "pcie_aspm=off"])
        self.assertEqual(collect.aer_blockers("ro pcie_aspm.policy=performance"), [])
        self.assertEqual(collect.aer_blockers(None), [])

    def test_osc_summary_from_provisioned_hosts(self):
        # Trial boot on a 7V13 host: Linux asked, firmware refused AER/DPC.
        trial = "\n".join([
            "acpi PNP0A08:00: _OSC: OS supports [ExtendedConfig ASPM ClockPM Segments MSI EDR HPX-Type3]",
            "acpi PNP0A08:00: _OSC: platform does not support [AER LTR DPC]",
            "acpi PNP0A08:00: _OSC: OS now controls [PCIeHotplug SHPCHotplug PME PCIeCapability]",
            "acpi PNP0A08:01: _OSC: platform does not support [AER LTR DPC]",
        ])
        osc = collect.osc_summary(trial)
        self.assertEqual(osc["refused"], ["AER", "DPC", "LTR"])
        self.assertIn("PME", osc["granted"])
        self.assertEqual(collect.unbound_reason(osc)[0], "firmware")
        # Normal boot with pcie_aspm=off: Linux never asked.
        blocked = collect.osc_summary(
            "acpi PNP0A08:00: _OSC: not requesting OS control; OS requires [ExtendedConfig ASPM ClockPM MSI]")
        self.assertEqual(blocked["notes"], ["Linux did not request control"])
        self.assertIn("did not request", collect.unbound_reason(blocked)[1])
        self.assertIsNone(collect.osc_summary("unrelated kernel line"))
        self.assertEqual(collect.unbound_reason(None)[0], "unknown")

    def test_firmware_pcie_record_on_gpu_path(self):
        def record(sequence, device, severity, second):
            lines = [
                "Hardware error from APEI Generic Hardware Error Source: 1",
                f"event severity: {severity}",
                f" Error 0, type: {severity}",
                "  section_type: PCIe error",
                "  port_type: 4, root port",
                f"  device_id: {device}",
                "  vendor_id: 0x1022, device_id: 0x1483",
            ]
            return [{"boot": "one", "time": f"2026-12-05T06:00:0{second}+00:00",
                     "message": f"{{{sequence}}}[Hardware Error]: {line}"} for line in lines]

        events = record(1, PORT, "recoverable", 1) + record(2, OTHER, "fatal", 1)
        grouped = CLI["hardware_errors"](events)
        self.assertEqual([item["devices"] for item in grouped], [[PORT], [OTHER]])
        self.assertEqual(grouped[0]["severity"], "recoverable")
        events.append({"boot": "one", "time": "2026-12-05T06:00:02+00:00",
                       "message": "NVRM: Xid (PCI:0000:01:00): 79, pid=1, GPU has fallen off the bus."})
        events += record(3, PORT, "fatal", 3)  # After the loss: not evidence.
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            CLI["report"]({"boot": "one", "samples": [sample()], "baseline": sample(),
                           "journal": {"status": "ok", "events": events}})
        findings = output.getvalue().split("Timeline")[0]
        self.assertIn("Firmware [Hardware Error] records 3 | PCIe 3", findings)
        self.assertIn(f"Firmware PCIe error 2026-12-05T06:00:01+00:00 recoverable on {PORT}", findings)
        self.assertNotIn(f"on {OTHER}", findings)
        self.assertNotIn("06:00:03", findings)
        self.assertIn("Investigate the affected PCIe path", findings)

    def test_coverage_lines(self):
        lines = CLI["coverage_lines"]({GPU: {"status": "active", "evidence": "bound"}})
        self.assertEqual(lines, [f"  {GPU} active: bound"])

    def test_probe_tempfile_error_not_treated_as_missing(self):
        with patch.object(collect.tempfile, "TemporaryFile", side_effect=FileNotFoundError("/tmp read-only")):
            status, detail = collect.probe(["echo", "hi"])
        self.assertEqual(status, "error")
        self.assertIn("/tmp read-only", detail)
        with patch.object(collect.subprocess, "run", side_effect=FileNotFoundError("no such binary")):
            status, detail = collect.probe(["__nonexistent_gpu_dropout_probe_cmd__"])
        self.assertEqual(status, "missing")
        self.assertEqual(detail, "")

    def test_osc_state_grep_fallback_and_truncated_cache(self):
        collect._OSC_CACHE.clear()
        calls = []

        def fake_probe(args, timeout=8, limit=2 * 1024 * 1024):
            calls.append(args)
            if "--grep=_OSC" in args:
                return "error", "journalctl: unrecognized option '--grep'"
            return "truncated", "no osc lines here"

        with patch.object(collect, "probe", fake_probe), \
                patch.object(collect, "read", return_value="btime 1700000000\n"):
            self.assertIsNone(collect.osc_state("boot-trunc"))
            self.assertNotIn("boot-trunc", collect._OSC_CACHE)
            self.assertTrue(any("--grep=_OSC" in cmd for cmd in calls))
            self.assertTrue(any("--until" in cmd for cmd in calls))

        def ok_probe(args, timeout=8, limit=2 * 1024 * 1024):
            return "ok", "acpi PNP0A08:00: _OSC: OS now controls [AER PME]"

        with patch.object(collect, "probe", ok_probe):
            res = collect.osc_state("boot-trunc")
            self.assertEqual(res["granted"], ["AER", "PME"])
            self.assertIn("boot-trunc", collect._OSC_CACHE)

    def test_device_info_resolves_physical_slot_from_pci_slots(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            dev = root / "devices" / GPU
            dev.mkdir(parents=True)
            slots = root / "slots"
            (slots / "SLOT_4").mkdir(parents=True)
            (slots / "SLOT_4" / "address").write_text("0000:01:00\n")
            with patch.object(collect, "PCI_SLOTS", slots):
                info = collect.device_info(dev)
            self.assertEqual(info["slot"], "SLOT_4")

            # Fallback to device/physical_slot when /sys/bus/pci/slots has no match
            (slots / "SLOT_4" / "address").write_text("0000:99:00\n")
            (dev / "physical_slot").write_text("FALLBACK_SLOT\n")
            with patch.object(collect, "PCI_SLOTS", slots):
                info = collect.device_info(dev)
            self.assertEqual(info["slot"], "FALLBACK_SLOT")

    def test_counter_growth_preserves_delta_across_driver_timeout(self):
        samples = [
            sample(gpus={GPU: {"uuid": "GPU-fixture", "replay": 10}}),
            sample(gpus={}, driver_status="timeout"),
            sample(gpus={GPU: {"uuid": "GPU-fixture", "replay": 15}}),
        ]
        self.assertEqual(CLI["counter_growth"](samples, {GPU}), [(GPU, "NVIDIA replay", 5)])

    def test_save_is_atomic_and_leaves_no_tmp_files(self):
        with TemporaryDirectory() as directory:
            target = Path(directory) / "baseline.json"
            CLI["save"](target, {"ok": True})
            self.assertEqual(json.loads(target.read_text()), {"ok": True})
            self.assertEqual(list(Path(directory).glob("*.tmp")), [])

    def test_diagnose_ignores_corrupt_archived_incidents(self):
        boot_id = "a" * 32
        with TemporaryDirectory() as directory:
            state = Path(directory)
            (state / f"incident-{boot_id}-1.json").write_text("{corrupt")
            (state / f"incident-{boot_id}-2.json").write_text(json.dumps({"version": 1}))
            (state / f"incident-{boot_id}-3.json").write_text(json.dumps({
                "version": 1,
                "boot": boot_id,
                "journal": {"status": "ok", "events": [
                    {"boot": boot_id, "time": "2026-12-05T06:00:02+00:00",
                     "message": "NVRM: Xid (PCI:0000:01:00): 79, GPU has fallen off the bus"}
                ]},
                "samples": [sample(boot=boot_id)],
                "baseline": sample(boot=boot_id),
                "bmc": {"status": "missing", "entries": []},
            }))
            cli = runpy.run_path(str(GPUCHECK / "gpu-dropout"))
            output = io.StringIO()
            with patch.dict(cli["main"].__globals__, {
                "snapshot": lambda: sample(boot=boot_id, coverage={}),
                "journal": lambda *args, **kwargs: {"status": "ok", "events": [], "boot": boot_id},
                "bmc": lambda: {"status": "missing", "entries": []},
            }), patch.object(sys, "argv", ["gpu-dropout", "--state-dir", str(state), "diagnose"]), \
                    contextlib.redirect_stdout(output), contextlib.redirect_stderr(io.StringIO()):
                cli["main"]()
            self.assertIn("NVIDIA reported loss of PCIe access", output.getvalue())

    def test_record_clears_lost_on_recovery_and_scopes_across_boots(self):
        class StopLoop(Exception):
            pass

        with TemporaryDirectory() as directory:
            state = Path(directory)
            boot1 = "b" * 32
            boot2 = "c" * 32
            base = sample(boot=boot1, time="2026-12-05T06:00:00+00:00")
            CLI["save"](state / "baseline.json", base)

            # Sequence:
            # 1) boot1 dropout (creates incident 1)
            # 2) boot1 recovery after active window expired (clears active["lost"])
            # 3) boot1 second dropout (must create incident 2)
            # 4) boot2 persistent missing GPU after reboot (must create boot2 incident & shutdown check)
            snaps = iter([
                sample(boot=boot1, time="2026-12-05T06:01:00+00:00", pci={}, gpus={}),
                sample(boot=boot1, time="2026-12-05T06:05:00+00:00"),
                sample(boot=boot1, time="2026-12-05T06:10:00+00:00", pci={}, gpus={}),
                sample(boot=boot2, time="2026-12-05T06:15:00+00:00", pci={}, gpus={}),
            ])
            times = iter([1000, 1000, 1000, 1500, 1500, 1500, 2000, 2000, 2000, 2500, 2500, 2500])
            step = {"n": 0}
            shutdown_since_seen = []

            def fake_snapshot():
                return next(snaps)

            def fake_journal(boot, since=None, until=None):
                if boot == boot1 and step["n"] == 3:
                    shutdown_since_seen.append(since)
                    return {
                        "status": "ok",
                        "boot": boot1,
                        "events": [{
                            "boot": boot1,
                            "time": "2026-12-05T06:11:00+00:00",
                            "message": "NVRM: Xid (PCI:0000:01:00): 79, GPU has fallen off the bus",
                        }],
                    }
                return {"status": "ok", "boot": boot, "events": []}

            def fake_sleep(_):
                step["n"] += 1
                if step["n"] >= 4:
                    raise StopLoop()

            cli = runpy.run_path(str(GPUCHECK / "gpu-dropout"))
            with patch.dict(cli["record"].__globals__, {
                "snapshot": fake_snapshot,
                "journal": fake_journal,
                "bmc": lambda: {"status": "missing", "entries": []},
            }), patch.object(cli["record"].__globals__["time"], "sleep", fake_sleep), \
                    patch.object(cli["record"].__globals__["time"], "time", side_effect=lambda: next(times, 3000)):
                with self.assertRaises(StopLoop):
                    cli["record"](state, 30, 16 * 1024 * 1024)

            boot1_incidents = sorted(state.glob(f"incident-{boot1}-*.json"))
            boot2_incidents = sorted(state.glob(f"incident-{boot2}-*.json"))
            # 2 runtime incidents + 1 shutdown incident on boot1
            self.assertEqual(len(boot1_incidents), 3)
            self.assertTrue((state / f"incident-{boot1}-shutdown.json").exists())
            # Shutdown query used earlier history window (history[-3]), not just history[-1]
            self.assertEqual(shutdown_since_seen, ["2026-12-05T06:01:00+00:00"])
            # boot2 persistent missing GPU was not suppressed by boot1's active["lost"]
            self.assertEqual(len(boot2_incidents), 1)


if __name__ == "__main__":
    unittest.main()
