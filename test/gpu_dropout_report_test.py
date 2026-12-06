"""Fixture checks for incident correlation and inventory loss."""
import contextlib
import io
from pathlib import Path
import runpy
import sys
from tempfile import TemporaryDirectory
import unittest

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


if __name__ == "__main__":
    unittest.main()
