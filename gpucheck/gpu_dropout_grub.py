"""Stage a consumable native AER trial on supported Debian-style GRUB installations."""

import fcntl
import os
from pathlib import Path
import re
import subprocess
import tempfile

GRUB = Path("/boot/grub")
ENTRY = "gpu-dropout-aer-trial"
MARKER = "# gpu-dropout managed AER trial\n"


def run(*args):
    try:
        result = subprocess.run(args, capture_output=True, text=True, timeout=20, check=True)
        return result.stdout
    except (OSError, subprocess.SubprocessError) as exc:
        raise RuntimeError(f"{args[0]} failed: {exc}") from exc


def pending():
    output = run("grub-editenv", str(GRUB / "grubenv"), "list")
    return dict(line.split("=", 1) for line in output.splitlines() if "=" in line)


def trial_entry(config, env):
    # Only support generated layouts with the normal default at index zero.
    defaults = re.findall(r'^\s*set default="([^"]+)"\s*$', config, re.M)
    if set(defaults) != {"0", "${next_entry}"} or env.get("saved_entry"):
        raise RuntimeError("GRUB's normal default entry could not be verified")
    consume = re.search(
        r'if \[ "\${next_entry}" \] ; then\s+set default="\${next_entry}"'
        r'\s+set next_entry=\s+save_env next_entry', config
    )
    if not consume or not re.search(r'^\s*load_env\s*$', config[:consume.start()], re.M):
        raise RuntimeError("GRUB one-shot consumption could not be verified")
    # Ubuntu's 41_custom emits the path unquoted; newer upstream GRUB quotes it.
    if not re.search(r'^\s*source ("?)\$(?:\{config_directory\}|\{prefix\}|prefix)/custom\.cfg\1\s*$',
                     config, re.M):
        raise RuntimeError("GRUB custom.cfg loading could not be verified")
    menu = re.search(r'^menuentry [^\n]+\{\n([\s\S]*?)^\}', config, re.M)
    if not menu or re.search(r'^submenu ', config[:menu.start()], re.M):
        raise RuntimeError("The first GRUB entry could not be verified")
    body = menu.group(1)
    linux = list(re.finditer(r'^([ \t]*linux(?:efi)?[ \t]+)([^\n]+)$', body, re.M))
    initrd = list(re.finditer(r'^[ \t]*initrd(?:efi)?[ \t]+[^\n]+$', body, re.M))
    if len(linux) != 1 or len(initrd) != 1 or re.search(r'\bsavedefault\b', body):
        raise RuntimeError("The normal GRUB entry uses an unsupported layout")
    args = linux[0].group(2)
    if re.search(r'''[\\'"#;$]''', args):
        # The generated Debian entry may use the standard GRUB graphics variable.
        if re.search(r'''[\\'"#;$]''', args.replace("$vt_handoff", "")):
            raise RuntimeError("The kernel arguments use unsupported GRUB syntax")

    updated = native_aer_args(args)
    if updated is None:
        return None
    start, end = linux[0].span(2)
    return MARKER + f"menuentry 'GPU dropout AER trial' --id {ENTRY} {{\n" + body[:start] + updated + body[end:] + "}\n"


def native_aer_args(args):
    """Drop the options that block native AER, keeping ASPM disabled by policy.

    pci=noaer disables AER directly. pcie_aspm=off removes ASPM from the _OSC
    support Linux advertises, so the kernel never requests PCIe error control.
    """
    def strip_noaer(match):
        remaining = [item for item in match.group(1).split(",") if item != "noaer"]
        return "pci=" + ",".join(remaining) if remaining else ""

    updated = re.sub(r'(?<!\S)pci=(\S+)', strip_noaer, args)
    updated = re.sub(r'(?<!\S)pcie_aspm=off(?!\S)', "", updated)
    updated = " ".join(updated.split())
    if updated.split() == args.split():
        return None
    if not re.search(r'(?<!\S)pcie_aspm\.policy=', updated):
        updated += " pcie_aspm.policy=performance"
    return updated


def status(state):
    if not (GRUB / "grubenv").is_file():
        return "No supported GRUB environment found."
    value = pending().get("next_entry")
    return "AER trial pending for next boot." if value == ENTRY else "No AER trial pending."


def arm(state):
    with (state / "aer-trial.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        return _arm()


def _arm():
    env = pending()
    current = env.get("next_entry")
    custom = GRUB / "custom.cfg"
    if current == ENTRY and custom.is_file() and custom.read_text().startswith(MARKER):
        return "AER trial already pending for next boot."
    if current:
        raise RuntimeError("GRUB already has a pending one-shot selection")
    if custom.is_symlink() or (custom.exists() and not custom.read_text().startswith(MARKER)):
        raise RuntimeError("GRUB custom.cfg is already in use")
    entry = trial_entry((GRUB / "grub.cfg").read_text(), env)
    if entry is None:
        return "The default boot entry already permits native AER."
    if not re.search(r'''(?m)^GRUB_DEFAULT=(?:0|"0"|'0')[ \t]*(?:#.*)?$''', Path("/etc/default/grub").read_text()):
        raise RuntimeError("Expected GRUB_DEFAULT=0 in /etc/default/grub")
    if (run("grub-probe", "--target=fs", str(GRUB)).strip() != "ext2"
            or run("grub-probe", "--target=abstraction", str(GRUB)).strip()):
        raise RuntimeError("One-shot trials require a plain ext-family GRUB environment")
    with tempfile.NamedTemporaryFile(mode="w", dir=GRUB, prefix=".gpu-dropout-", delete=False) as stream:
        staged = Path(stream.name)
        stream.write(entry)
    # Match the rest of /boot/grub so operators can inspect the entry without root.
    os.chmod(staged, 0o644)
    try:
        run("grub-script-check", str(staged))
        if pending().get("next_entry"):
            raise RuntimeError("GRUB gained another pending one-shot selection")
        os.replace(staged, custom)
        try:
            run("grub-editenv", str(GRUB / "grubenv"), "set", f"next_entry={ENTRY}")
            if pending().get("next_entry") != ENTRY:
                raise RuntimeError("Could not verify the pending trial selection")
        except BaseException:
            try:
                if pending().get("next_entry") == ENTRY:
                    run("grub-editenv", str(GRUB / "grubenv"), "unset", "next_entry")
            except RuntimeError:
                pass
            finally:
                custom.unlink(missing_ok=True)
            raise
    finally:
        staged.unlink(missing_ok=True)
    return "AER trial staged for the next boot. Reboot at the scheduled time."


def cancel(state):
    with (state / "aer-trial.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        removed = False
        if (GRUB / "grubenv").is_file() and pending().get("next_entry") == ENTRY:
            run("grub-editenv", str(GRUB / "grubenv"), "unset", "next_entry")
            if pending().get("next_entry") == ENTRY:
                raise RuntimeError("Could not verify cancellation of the pending trial")
            removed = True
        custom = GRUB / "custom.cfg"
        if not custom.is_symlink() and custom.is_file() and custom.read_text().startswith(MARKER):
            custom.unlink()
            removed = True
        if not removed:
            return "No tool-owned AER trial found."
    return "Tool-owned AER trial removed."
