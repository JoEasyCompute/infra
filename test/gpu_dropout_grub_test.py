"""Verify AER trial entry generation against generated GRUB layouts."""

from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "gpucheck"))
import gpu_dropout_grub as grub
from gpu_dropout_grub import native_aer_args, trial_entry


# Header, entry and 41_custom text as generated on Ubuntu 22.04 and 24.04.
CONFIG = '''if [ -s $prefix/grubenv ]; then
  set have_grubenv=true
  load_env
fi
if [ "${next_entry}" ] ; then
   set default="${next_entry}"
   set next_entry=
   save_env next_entry
   set boot_once=true
else
   set default="0"
fi
menuentry 'Normal' --id normal {
   linux /vmlinuz root=UUID=abc pci=noaer pci=noaer,realloc=on ro $vt_handoff
   initrd /initrd.img
}
if [ -f  ${config_directory}/custom.cfg ]; then
  source ${config_directory}/custom.cfg
elif [ -z "${config_directory}" -a -f  $prefix/custom.cfg ]; then
  source $prefix/custom.cfg
fi
'''


class TrialEntryTest(unittest.TestCase):
    def test_preserves_kernel_initrd_and_other_options(self):
        entry = trial_entry(CONFIG, {})
        self.assertIn("linux /vmlinuz root=UUID=abc", entry)
        self.assertIn("pci=realloc=on ro $vt_handoff", entry)
        self.assertIn("initrd /initrd.img", entry)
        self.assertNotIn("noaer", entry)

    def test_drops_pcie_aspm_off_and_keeps_policy(self):
        # Boot line from a provisioned host with no pci=noaer.
        args = ("root=/dev/mapper/ubuntu--vg-ubuntu--lv ro pcie_aspm=off pci=realloc=on "
                "pcie_aspm.policy=performance nvme_core.default_ps_max_latency_us=0")
        self.assertEqual(native_aer_args(args),
                         "root=/dev/mapper/ubuntu--vg-ubuntu--lv ro pci=realloc=on "
                         "pcie_aspm.policy=performance nvme_core.default_ps_max_latency_us=0")
        entry = trial_entry(CONFIG.replace("pci=noaer pci=noaer,realloc=on",
                                           "pcie_aspm=off pci=realloc=on"), {})
        self.assertNotIn("pcie_aspm=off", entry)
        self.assertEqual(entry.count("pcie_aspm.policy=performance"), 1)

    def test_adds_performance_policy_when_absent(self):
        self.assertEqual(native_aer_args("ro pcie_aspm=off pci=noaer quiet"),
                         "ro quiet pcie_aspm.policy=performance")
        self.assertEqual(native_aer_args("ro pcie_aspm.policy=powersave pcie_aspm=off"),
                         "ro pcie_aspm.policy=powersave")
        self.assertIsNone(native_aer_args("ro pci=realloc=on pcie_aspm.policy=performance"))

    def test_accepts_quoted_custom_source(self):
        quoted = CONFIG.replace("source ${config_directory}/custom.cfg",
                                'source "${config_directory}/custom.cfg"').replace(
            "source $prefix/custom.cfg", 'source "$prefix/custom.cfg"')
        self.assertIsNotNone(trial_entry(quoted, {}))

    def test_rejects_missing_custom_source(self):
        missing = "\n".join(line for line in CONFIG.splitlines() if "source" not in line)
        with self.assertRaisesRegex(RuntimeError, "custom.cfg"):
            trial_entry(missing, {})

    def test_rejects_layout_without_consumption(self):
        with self.assertRaisesRegex(RuntimeError, "consumption"):
            trial_entry(CONFIG.replace("save_env next_entry", "echo next_entry"), {})

    def test_rejects_nonzero_default(self):
        with self.assertRaisesRegex(RuntimeError, "default"):
            trial_entry(CONFIG.replace('default="0"', 'default="1"'), {})

    def test_native_aer_already_permitted(self):
        self.assertIsNone(trial_entry(CONFIG.replace("pci=noaer ", "").replace("noaer,", ""), {}))

    def test_trial_lifecycle_preserves_other_selection(self):
        with TemporaryDirectory() as directory:
            path = Path(directory)
            (path / "grub.cfg").write_text(CONFIG)
            (path / "grubenv").touch()
            env = {}
            read_text = Path.read_text

            def read(file, *args, **kwargs):
                if file == Path("/etc/default/grub"):
                    return "GRUB_DEFAULT=0\n"
                return read_text(file, *args, **kwargs)

            def command(*args):
                if args[0] == "grub-probe":
                    return "ext2" if "--target=fs" in args else ""
                if args[0] == "grub-editenv":
                    if args[2] == "set":
                        env["next_entry"] = args[3].split("=", 1)[1]
                    elif args[2] == "unset":
                        del env["next_entry"]
                return ""

            with patch.object(grub, "GRUB", path), patch.object(grub, "run", command), \
                    patch.object(grub, "pending", lambda: env.copy()), patch.object(Path, "read_text", read):
                self.assertIn("staged", grub.arm(path))
                self.assertEqual((path / "custom.cfg").stat().st_mode & 0o777, 0o644)
                self.assertIn("already pending", grub.arm(path))
                self.assertIn("pending", grub.status(path))
                self.assertIn("removed", grub.cancel(path))
                self.assertEqual(env, {})
                grub.arm(path)
                env["next_entry"] = "admin-selection"
                grub.cancel(path)
                self.assertEqual(env["next_entry"], "admin-selection")
                with self.assertRaisesRegex(RuntimeError, "already has"):
                    grub.arm(path)

    def test_accepts_quoted_grub_default_and_trailing_comment(self):
        for line in ('GRUB_DEFAULT="0"\n', "GRUB_DEFAULT='0'\n", 'GRUB_DEFAULT="0" # default\n'):
            with TemporaryDirectory() as directory:
                path = Path(directory)
                (path / "grub.cfg").write_text(CONFIG)
                (path / "grubenv").touch()
                env = {}
                read_text = Path.read_text

                def read(file, *args, _line=line, **kwargs):
                    if file == Path("/etc/default/grub"):
                        return _line
                    return read_text(file, *args, **kwargs)

                def command(*args):
                    if args[0] == "grub-probe":
                        return "ext2" if "--target=fs" in args else ""
                    if args[0] == "grub-editenv" and args[2] == "set":
                        env["next_entry"] = args[3].split("=", 1)[1]
                    return ""

                with patch.object(grub, "GRUB", path), patch.object(grub, "run", command), \
                        patch.object(grub, "pending", lambda: env.copy()), patch.object(Path, "read_text", read):
                    self.assertIn("staged", grub.arm(path))
                    self.assertEqual(env.get("next_entry"), grub.ENTRY)

    def test_cancel_unsets_next_entry_when_custom_cfg_missing(self):
        with TemporaryDirectory() as directory:
            path = Path(directory)
            (path / "grubenv").touch()
            env = {"next_entry": grub.ENTRY}

            def command(*args):
                if args[0] == "grub-editenv" and args[2] == "unset":
                    env.pop("next_entry", None)
                return ""

            with patch.object(grub, "GRUB", path), patch.object(grub, "run", command), \
                    patch.object(grub, "pending", lambda: env.copy()):
                self.assertIn("removed", grub.cancel(path))
                self.assertEqual(env, {})

    def test_arm_rollback_unlinks_custom_cfg_when_grub_editenv_fails(self):
        with TemporaryDirectory() as directory:
            path = Path(directory)
            (path / "grub.cfg").write_text(CONFIG)
            (path / "grubenv").touch()
            read_text = Path.read_text
            pending_calls = {"count": 0}

            def read(file, *args, **kwargs):
                if file == Path("/etc/default/grub"):
                    return "GRUB_DEFAULT=0\n"
                return read_text(file, *args, **kwargs)

            def flaky_pending():
                pending_calls["count"] += 1
                if pending_calls["count"] >= 3:
                    raise RuntimeError("grub-editenv failed during rollback")
                return {}

            def command(*args):
                if args[0] == "grub-probe":
                    return "ext2" if "--target=fs" in args else ""
                if args[0] == "grub-editenv" and args[2] == "set":
                    raise RuntimeError("grub-editenv set failed")
                return ""

            with patch.object(grub, "GRUB", path), patch.object(grub, "run", command), \
                    patch.object(grub, "pending", flaky_pending), patch.object(Path, "read_text", read):
                with self.assertRaisesRegex(RuntimeError, "grub-editenv set failed"):
                    grub.arm(path)
                self.assertFalse((path / "custom.cfg").exists())


if __name__ == "__main__":
    unittest.main()
