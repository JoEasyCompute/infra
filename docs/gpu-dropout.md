# GPU dropout diagnostics

Use this tool on a systemd Linux host with NVIDIA GPUs. Python 3, systemd's journal tools and `nvidia-smi` provide the main diagnostic sources. A local BMC and `ipmitool` provide optional event evidence.

## Install

From the checkout, run the following on the target host.

```sh
sudo install -d /usr/local/lib/gpu-dropout
sudo install -m 0755 gpucheck/gpu-dropout /usr/local/lib/gpu-dropout/
sudo install -m 0644 gpucheck/gpu_dropout_{collect,grub}.py /usr/local/lib/gpu-dropout/
sudo ln -s /usr/local/lib/gpu-dropout/gpu-dropout /usr/local/bin/gpu-dropout
sudo install -m 0644 gpucheck/gpu-dropout.service /etc/systemd/system/
sudo systemctl daemon-reload
```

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

## AER for the next boot

```sh
sudo gpu-dropout record --aer-next-boot
sudo gpu-dropout status
sudo gpu-dropout cancel-aer-trial
```

The setup command starts the recorder and stages a one-shot entry on supported GRUB hosts with a verified default and writable environment. Reboot at the scheduled maintenance time. Run status again after reboot to check effective native AER coverage. Normally GRUB consumes the selection during the trial boot and the original default applies on the following boot. The cancellation command clears this tool's selection and removes its trial entry.

If staging is unavailable, the recorder can still run. For a manual trial, edit the normal GRUB entry at the boot menu and remove only the `noaer` option from `pci=`. Keep all other options and boot the edited entry. Native AER availability depends on kernel support and firmware ownership. Verify coverage with status after boot.
