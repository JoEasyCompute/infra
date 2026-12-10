# `install/build-gpu-liveiso.sh`

Builds a bootable live ISO directly from a mounted USB root filesystem.

This helper is standalone and does not require `install/rebuild-gpu-livefs.sh` first:

- it copies the mounted root filesystem from a USB root into `/srv/live-build/gpu-test-rootfs`
- it refreshes the live boot stack (`casper`, `initramfs-tools`, `network-manager`, `openssh-server`) inside an isolated chroot (tmpfs `/run` + temporary `policy-rc.d`)
- it generalizes host-specific state (machine-id, SSH host keys, apt archives, logs, and shell history) after chroot package installation
- it builds a SquashFS payload and stages a GRUB live layout
- it emits a bootable ISO under `/srv/iso/gpu-test.iso`

## Usage

```bash
sudo ./install/build-gpu-liveiso.sh /mnt/usbroot
```

If no argument is given, the script defaults to `/mnt/usbroot`.

You can also choose the SquashFS compressor or output path:

```bash
sudo COMPRESSOR=xz ./install/build-gpu-liveiso.sh /mnt/usbroot
sudo ./install/build-gpu-liveiso.sh --output /srv/iso/gpu-test.iso /mnt/usbroot
```

## Prerequisites

Run this as root on the build host.

The script expects:

- a mounted source root filesystem with `etc/` and `boot/`
- `grub-mkrescue`
- `xorriso`
- `rsync`
- `mksquashfs`
- `chroot`

## Output

The default ISO path is:

```text
/srv/iso/gpu-test.iso
```

The script also writes a small metadata file beside the ISO:

```text
/srv/iso/gpu-test.iso.build-info.txt
```

## Operational Notes

- The generated live ISO boots via `casper` (without conflicting Debian `live-boot`/`live-config` packages).
- Before wiping `/srv/live-build/gpu-test-rootfs`, the script verifies no chroot mounts remain attached.
- The helper stages a minimal GRUB live layout under `/srv/live-build/gpu-test-iso-staging`.
- The resulting image is meant for bootable media, not for modifying the source USB root.
