# `install/rebuild-gpu-livefs.sh`

Rebuilds the `gpu-test` live image from an already-installed USB root filesystem.

This is a host-side image build helper, not an in-place repair tool:

- it copies a mounted root filesystem from a USB root into `/srv/live-build/gpu-test-rootfs`
- it refreshes the live boot stack inside an isolated chroot (tmpfs `/run` + temporary `policy-rc.d`)
- it generalizes host-specific state (machine-id, SSH host keys, apt archives, logs, and shell history) after chroot package installation
- it builds a SquashFS image under `/srv/netboot/gpu-test/casper/filesystem.squashfs`
- it copies the selected kernel and initrd into `/srv/netboot/gpu-test/`

## Usage

```bash
sudo ./install/rebuild-gpu-livefs.sh /mnt/usbroot
```

If no argument is given, the script defaults to `/mnt/usbroot`.

You can also choose the SquashFS compressor:

```bash
sudo COMPRESSOR=xz ./install/rebuild-gpu-livefs.sh /mnt/usbroot
```

Supported compressors:

- `zstd` (default)
- `xz`

## Prerequisites

Run this as root on the build host.

The script expects:

- a mounted source root filesystem with `etc/` and `boot/`
- `rsync`
- `mksquashfs`
- `chroot`

## Output

The script writes:

- rootfs workspace: `/srv/live-build/gpu-test-rootfs`
- netboot artifacts: `/srv/netboot/gpu-test/`
- SquashFS: `/srv/netboot/gpu-test/casper/filesystem.squashfs`
- metadata: `/srv/netboot/gpu-test/build-info.txt`

It also prints an example iPXE stanza that boots the generated image.

If you want a bootable ISO from the same source rootfs, run `install/build-gpu-liveiso.sh` directly on the mounted USB root.

## Operational Notes

- The generated live image installs `casper`, `initramfs-tools`, `network-manager`, and `openssh-server` inside the chroot before rebuilding initramfs, then removes regenerated SSH host keys and apt caches before packing SquashFS.
- The script preserves the kernel/initrd pair from the source rootfs, selecting the newest `vmlinuz-*` (excluding `*.efi.signed`/`*.old`) that has a matching `initrd.img-*`.
- Before cleaning `/srv/live-build/gpu-test-rootfs`, the script verifies no chroot bind mounts remain attached.
- If the source rootfs is not a valid installed system, the script stops before any image output is created.
- The live image name is currently fixed as `gpu-test`.
