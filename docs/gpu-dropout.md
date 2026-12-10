# GPU dropout diagnostics

Use this tool on a systemd Linux host with NVIDIA GPUs. Python 3, systemd's journal tools and `nvidia-smi` provide the main diagnostic sources. A local BMC and `ipmitool` provide optional event evidence.

## Install

New hosts get the tool from `install/base-install.sh`, which installs it and starts the recorder. On a host provisioned earlier, update the checkout and run the installer:

```sh
cd ~/infra && git pull
sudo bash install/gpu-dropout-install.sh            # install or update, then start the recorder
sudo bash install/gpu-dropout-install.sh --status   # installed vs checkout, recorder state, AER coverage
sudo bash install/gpu-dropout-install.sh --uninstall   # add --purge to also delete /var/lib/gpu-dropout
```

Re-run the installer after each `git pull` to update; it replaces the program files and restarts the recorder. It also works from a flat copy such as `/opt/provision` when the `gpucheck/gpu-dropout*` files sit next to it, or with `--source DIR`. It warns when `nvidia-smi` or `ipmitool` is missing or the journal is not persistent.

## Investigate and record

```sh
sudo gpu-dropout diagnose --since=-4h --output /var/tmp/gpu-incident.json
sudo gpu-dropout diagnose --boot=-1 --since '2026-12-05 06:00:00 UTC'
gpu-dropout report ./gpu-incident.json
sudo systemctl enable --now gpu-dropout.service
sudo gpu-dropout status
```

The default journal window is two hours. Use `--since` and `--until` to target an older incident. The recorder samples at 30-second intervals by default and saves recent history and incident files in `/var/lib/gpu-dropout`. The configurable `--max-mib` budget controls rolling sample and incident retention. The recorder also compares the GPU set with the last known inventory after each reboot. It matches GPUs by UUID, or by PCI function count when the NVIDIA query fails. A GPU that does not return is recorded as an incident, and the last known inventory is held until the GPU returns. After an intended removal or replacement, accept the current set with `sudo gpu-dropout accept-inventory`. Disable the service with `sudo systemctl disable --now gpu-dropout.service`. Retain any incident files you need before changing retention or removing the installation.

Compare the first Xid with the PCI address, upstream bridge, driver visibility and pre-event counters. For a suspected shared power event, compare the local BMC clock with the host clock and verify the timing and affected power domain. A fatal error on a shared bridge identifies a branch for investigation. Isolate individual cards, slots and risers during maintenance. Journal retention and the sampling interval limit visibility after sudden power loss. Keep bundles private and redact identifiers before sharing.

## Native AER

Coverage in `gpu-dropout status` reads `disabled` when the boot line blocks native AER. Two provisioning options do that:

- `pci=noaer` disables AER directly.
- `pcie_aspm=off` removes ASPM from the PCIe features Linux reports to firmware (`_OSC`). The kernel then never requests PCIe error control, so the AER and DPC services do not attach. The kernel log shows `_OSC: not requesting OS control; OS requires [ExtendedConfig ASPM ClockPM MSI]`.

`firmware` means Linux asked but firmware refused AER control (`_OSC: platform does not support [AER ...]`). Status prints the negotiated `_OSC` result on its own line. Native AER then needs a BIOS change, usually an AMD CBS/NBIO option that switches PCIe error reporting from Firmware First to OS First. `unknown` means the tool could not explain the missing AER service.

### Firmware-first evidence

When firmware owns PCIe errors, it reports them to Linux as multi-line `[Hardware Error]` records. The report counts them and lists PCIe records whose `device_id` sits on an affected GPU's path before the first loss. The kernel prints at most two records every five seconds, and firmware may filter correctable errors, so a quiet log does not prove a clean link. Check the BMC event log as well. To see whether firmware forwards anything at all:

```sh
sudo journalctl -k --since -30d --no-pager | grep -c 'Hardware Error'
```

### One-boot trial

```sh
sudo gpu-dropout record --aer-next-boot
sudo gpu-dropout status
sudo gpu-dropout cancel-aer-trial
```

The setup command starts the recorder and stages a one-shot GRUB entry on supported hosts with a verified default (`GRUB_DEFAULT=0` or quoted `"0"`/`'0'`) and a writable environment. The trial entry is the normal entry without `pci=noaer` and `pcie_aspm=off`. It keeps every other option and adds `pcie_aspm.policy=performance` when absent, so ASPM stays off. Reboot at the scheduled maintenance time. GRUB consumes the selection during the trial boot, and the original default applies on the following boot. The cancellation command clears this tool's `grubenv` `next_entry` selection (even if `custom.cfg` was already removed) and removes its trial entry before the reboot. `gpu-dropout.service` runs with `ProtectSystem=strict` and `PrivateTmp=yes` so probe temp files remain writable.

After the trial boot, run status again. `active` on every GPU means Linux owns AER on those paths. Native AER changes error handling: a fatal error can trigger a kernel link reset or DPC containment, and a noisy link can flood the kernel log with correctable errors. Watch the log during the trial.

If staging is unavailable, the recorder can still run. For a manual trial, edit the normal GRUB entry at the boot menu, remove `pcie_aspm=off` and the `noaer` option from `pci=`, and boot the edited entry.

### Keep native AER on a host

When the trial looks clean, switch the host to native AER permanently and reboot:

```sh
sudo bash install/pcie-aspm.sh --enable --native-aer
sudo bash install/pcie-aspm.sh --status
```

Re-running `base-install.sh` keeps this mode. Revert with `sudo bash install/pcie-aspm.sh --enable`. The provisioning default still blocks native AER until it has been validated on more hosts.
