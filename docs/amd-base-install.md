# amd-base-install.sh — AMD GPU Node Installation Guide


For the complete staged workflow, deployment bundle, saved options, and reboot recovery, see [provision.md](provision.md).
**Version:** 2.0 (2026-03-15)  
**Supported GPUs:** Any ROCm-compatible AMD GPU  
**Supported OS:** Ubuntu 22.04 LTS, Ubuntu 24.04 LTS, Ubuntu 26.04 LTS preview lane (x86_64)

---

## Overview

`amd-base-install.sh` provisions a bare Ubuntu server with the full AMD GPU software stack needed for compute and AI/ML workloads. It installs the AMDGPU DKMS kernel driver, the ROCm software stack, auto-detects the installed GPU architecture to configure the PyTorch environment, and clones the `joeasycompute/infra` repo. It also mirrors the NVIDIA base-install operator-tool baseline so day-to-day inventory, storage, and network checks use the same local CLI toolkit.

The script is GPU-agnostic — it works for any ROCm-supported AMD GPU including consumer Radeon (RX 7000/9000 series), professional Radeon PRO/AI PRO, and Instinct data centre cards. Common examples:

| GPU | Architecture |
|-----|-------------|
| Radeon AI Pro R9700 | gfx1201 (RDNA4) |
| Radeon RX 9070 XT | gfx1201 (RDNA4) |
| Radeon RX 7900 XTX | gfx1100 (RDNA3) |
| Radeon PRO W7900 | gfx1100 (RDNA3) |
| Instinct MI300X | gfx942 (CDNA3) |
| Instinct MI250X | gfx90a (CDNA2) |

This script is the AMD counterpart to `base-install.sh` (NVIDIA/CUDA). The design patterns are identical — same logging, preflight checks, interactive/non-interactive modes, structured sections, and full uninstall capability.

It also writes a managed GRUB drop-in that appends `pcie_aspm=off`, `pci=noaer`, `pci=realloc=on`, `pcie_aspm.policy=performance`, and `nvme_core.default_ps_max_latency_us=0`. The drop-in is removed again during uninstall.

Ubuntu 26.04 is treated as an experimental ROCm 7.13 preview lane. The script uses AMD's 31.30 preview driver repository plus the `amdrocm7.13` package family for that OS, while 22.04 and 24.04 stay on the current production ROCm flow.

### What it installs

| Component | AMD | NVIDIA equivalent |
|-----------|-----|-------------------|
| Kernel driver | `amdgpu-dkms` | `nvidia-dkms-*-open` |
| Compute stack | `rocm` meta-package | `cuda-toolkit` + `cudnn` |
| GPU status tool | `rocm-smi` | `nvidia-smi` |
| GPU topology | `rocminfo` | `nvidia-smi -q` |
| GPU process monitor | `nvtop` | `nvtop` |
| Bandwidth test | `rocm-bandwidth-test` | `nvbandwidth` |
| ML arch targeting | `PYTORCH_ROCM_ARCH` (auto-detected) | auto via CUDA |

The `rocm` meta-package pulls in: HIP runtime, OpenCL, rocBLAS, rocFFT, MIOpen (≈ cuDNN), hipBLASLt, rocm-smi, rocminfo, and profiling tools. There is no AMD equivalent of DCGM.

### What it does NOT install

PyTorch is intentionally not pip-installed by this script. The correct ROCm wheel index URL changes per release, most production workloads use per-project venvs or Docker (`rocm/pytorch` images), and the driver must be loaded (post-reboot) before `torch.cuda` is useful. The script prints the exact install commands to run post-reboot.

### PCIe / NVMe boot policy

The installer also writes `/etc/default/grub.d/99-infra-pcie-aspm.cfg` so the next boot appends the managed PCIe / NVMe boot policy args. Uninstall removes the drop-in and regenerates grub configuration.

Use `install/pcie-aspm.sh` later if you need to inspect, enable, or disable the same boot policy by hand. The operator reference lives in [docs/pcie-aspm.md](pcie-aspm.md).

---

## Requirements

- Ubuntu 22.04.5 or 24.04.3 (x86_64); Ubuntu 26.04 preview builds supported on the experimental lane
- Supported kernel — see [Kernel Requirements](#kernel-requirements)
- 15 GB+ free on `/usr` (ROCm stack is ~8–10 GB)
- Network access to `repo.radeon.com` and `github.com`
- Secure Boot disabled in BIOS
- `sudo` access without password prompt

---

## Kernel Requirements

This is the most common source of `amdgpu-dkms` build failures. AMD's DKMS driver ships with backport shims only up to a certain kernel API level. **The failure mode is kernels that are too new, not too old.**

| Ubuntu | Supported kernels | Unsupported (DKMS build fails) |
|--------|-------------------|-------------------------------|
| 22.04 | 5.15.x (GA) ✅  6.8.x (HWE) ✅ | 6.11+ ❌ |
| 24.04 | 6.8.x (GA); ROCm 7.2.4 also supports 6.17.x HWE on 24.04.4 | Other kernels outside the selected release’s qualified set |
| 26.04 | Preview lane: follow AMD 31.30 guidance | Preview kernels outside the documented lane |

For the 7.2.4 option, see [AMD’s versioned system requirements](https://rocm.docs.amd.com/projects/install-on-linux/en/docs-7.2.4/reference/system-requirements.html): Ubuntu 22.04.5 or 24.04.4.

The script checks your running kernel in preflight and warns with the exact fix command if you are outside the supported range.

**Ubuntu 22.04 on 5.15 (stock LTS) or 6.8 HWE:** no action needed.

**Ubuntu 22.04 on 6.11+ HWE:** revert before running the script:
```bash
sudo apt install linux-generic-hwe-22.04
sudo reboot
# select 6.8 kernel in GRUB, then re-run the script
```

**Ubuntu 24.04 on an unqualified HWE kernel:** pin back to GA kernel:
```bash
sudo apt install linux-image-6.8.0-generic linux-headers-6.8.0-generic
sudo reboot
# select 6.8 in GRUB, then re-run the script
```

**Ubuntu 26.04:** follow the current AMD 31.30 preview driver guidance if DKMS reports a mismatch. The installer intentionally warns rather than hard-fails on this preview lane so operators can validate on real hardware.

---

## Usage

As the final configuration step before the reboot prompt, the installer adds the
same managed SSH public key used by the NVIDIA installer to the invoking user's
`authorized_keys`, then disables SSH password and keyboard-interactive login.
Run via `sudo` from the intended non-root login account. Key and effective SSH
configuration checks must pass before `ssh` is reloaded; a failed application
restores the previous configuration. Existing SSH sessions remain open. A GPU
cleanup-only run exits before this final step.

The policy is a managed block at the beginning of `/etc/ssh/sshd_config`:
`PubkeyAuthentication yes`, `PasswordAuthentication no`, and
`KbdInteractiveAuthentication no`. Existing authorized keys are preserved.
Conflicting effective SSH settings stop the change. After installation, connect
from your workstation using the corresponding private key, for example:

```bash
ssh -i ~/.ssh/EZC-HydraHost ezc@SERVER_IP
```

### Updating an existing installation

Run with the desired `--rocm` version. The installer reports installed GPU
packages and updates compatible APT installations in place. Held AMD packages
must be explicitly unheld. Remove runfile/manual installations with their
original uninstaller before switching to this APT installer.

Moving between legacy ROCm and the new `amdrocm` package family (for example,
7.2 to 10.0.0) requires cleanup and a reboot before installation. The interactive
installer shows an APT removal simulation and asks before removing GPU packages.
APT can also remove dependent packages; review the displayed plan. This does not
invoke the full host `--uninstall` flow.

For an explicitly authorized non-interactive replacement:

```bash
sudo bash install/amd-base-install.sh --rocm 10.0.0 --replace-gpu-stack --yes
sudo reboot
# After reconnecting, from the repository root:
sudo bash install/amd-base-install.sh --rocm 10.0.0 --yes
```

The cleanup run stops and prints reboot/rerun instructions. A saved boot ID blocks
reinstallation on the same boot. `--yes` alone does not authorize migration
cleanup. Stop GPU jobs and containers before updating. Reboot after a driver
update even if `rocm-smi` still works: the loaded module can be the previous one.
Rerun with the same `--rocm` selection after reboot if validation or ML setup was
deferred.

```bash
# Interactive install (prompts for ROCm version)
sudo bash install/amd-base-install.sh

# Current production release (Ubuntu 22.04 / 24.04)
sudo bash install/amd-base-install.sh --rocm 10.0.0 --yes

# Older verified production release (Ubuntu 22.04 / 24.04)
sudo bash install/amd-base-install.sh --rocm 7.2.4 --yes

# Explicit ROCm version
sudo bash install/amd-base-install.sh --rocm 7.2

# Non-interactive / CI (defaults: ROCm 7.2)
sudo bash install/amd-base-install.sh --yes

# Full uninstall (interactive)
sudo bash install/amd-base-install.sh --uninstall

# Full uninstall (non-interactive)
sudo bash install/amd-base-install.sh --uninstall --yes

# Inspect or reset the ROCm apt pin
sudo bash install/amd-stack-pin.sh --status
sudo bash install/amd-stack-pin.sh --reset
```

### ROCm version selection

| Option | ROCm | AMDGPU driver build | Notes |
|--------|------|---------------------|-------|
| `--rocm 10.0.0` | 10.0.0 | 31.50 | Current production pair; Ubuntu 22.04/24.04, menu choice 4 |
| `--rocm 7.2.4` | 7.2.4 | 30.30.4 | Previous verified production update; menu choice 3 |
| `--rocm 7.2` | 7.2 | 30.30 | Default production lane |
| `--rocm 7.1` | 7.1 | 30.20.1 | Previous stable |
| `--rocm 7.13` | 7.13 | 31.30 | Ubuntu 26.04 preview lane |

ROCm 10.0.0 and AMDGPU 31.50 are AMD’s current package-manager production pair. The installer uses AMD’s `stable.repo.amd.com` repository and `amdrocm10.0` package for this option. Existing defaults and the Ubuntu 26.04 preview lane are unchanged.

**Important — two separate versioning schemes:** The `amdgpu` driver repo uses a build number (e.g. `30.30`) that does not match the ROCm version string. The script maps these automatically. When a new ROCm release comes out, check `https://repo.radeon.com/amdgpu/` for the correct build number and update the mapping table in `install_rocm_repos()`.

---

## Install Steps

### Step 1 — Detect OS
Reads `/etc/os-release`, confirms Ubuntu, maps version to apt codename (`jammy` / `noble` / `resolute`). Errors on unsupported versions.

### Step 2 — Pre-flight Checks
Runs after version selection so kernel checks use the selected release. Checks in order: sudo access, x86_64 architecture, 15 GB+ free on `/usr`, HTTPS connectivity to `repo.radeon.com` (hard fail) and `github.com` (soft warn), Secure Boot state, existing conflicting AMDGPU/ROCm packages, **kernel version** (see above), kernel headers availability in apt cache, AMD GPU presence in `lspci`.

The GPU not appearing in `lspci` is a warning, not a hard failure — the driver will install fine without the card physically present and will bind to it after reboot.

### Step 3 — ROCm Version Selection
Interactive menu or `--rocm` argument. Menu choice 4 selects ROCm 10.0.0 on Ubuntu 22.04/24.04. Defaults to 7.2 in non-interactive mode on 22.04/24.04 and 7.13 preview on 26.04.

If you are running Ubuntu 26.04, the installer auto-selects the preview lane even when you do not pass `--rocm`.

### Step 4 — Confirm
Prints the full install summary: Ubuntu version, AMDGPU driver build number, ROCm version, GPU arch detection note, and log file path. Prompts for confirmation unless `--yes`.

### Step 5 — Base System Packages
Installs: `apt-transport-https`, `ca-certificates`, `curl`, `gnupg`, `wget`, `debconf-utils`, `linux-headers-$(uname -r)`, **`linux-modules-extra-$(uname -r)`** (required for `amdgpu-dkms`, not needed for NVIDIA), `linux-headers-generic`, `git`, `cmake`, `build-essential`, `dkms`, `gcc-11`, `gcc-12`, `g++-11`, `g++-12`, `python3`, `python3-pip`, `python3-venv`, `python3-setuptools`, `python3-wheel`, `chrony`, `smartmontools`, `stress-ng`, `fio`, `lm-sensors`, `ethtool`, `iperf3`, `rsync`, `xorriso`, `squashfs-tools`, `grub-common`, `grub-pc-bin`, `grub-efi-amd64-bin`, `lvm2`, `mdadm`, `lsof`, `ioping`, `pciutils`, `usbutils`, `nvme-cli`, `ipmitool`, `jq`, `fzf`, `ripgrep`, `fd-find`, `bat`, `dmidecode`, `lshw`, `bpytop`, `mokutil`, plus `yq` via the official GitHub release binary and `uv` via Astral's standalone installer to `/usr/local/bin`. The installer also preseeds `iperf3` to start its daemon automatically so apt does not prompt during install, and it creates `fd` and `bat` compatibility symlinks when the Ubuntu package names expose `fdfind` and `batcat`.

### Step 6 — GCC Alternatives
Registers gcc-11 and gcc-12 with `update-alternatives`. Active compiler defaults to gcc-12.

### Step 7 — AMD ROCm Repository & Signing Key

**Stale repo cleanup:** Before writing any repo files, removes any existing `amdgpu.list`, `rocm.list`, and `rocm-pin-600` left by a previous run (failed or otherwise), then flushes the apt cache. This means the script is always safe to re-run after a failure.

For Ubuntu 26.04, the installer uses AMD's 31.30 preview driver repository and the `repo.amd.com` ROCm package layout with the `amdrocm7.13` package family.

**Repo setup:**

```
/etc/apt/sources.list.d/amdgpu.list
  → https://repo.radeon.com/amdgpu/{BUILD_NUMBER}/ubuntu {codename} main
  → Uses the AMDGPU build number (e.g. 30.30) — NOT the ROCm version string

/etc/apt/sources.list.d/rocm.list
  → https://repo.radeon.com/rocm/apt/{ROCM_VERSION} {codename} main
  → https://repo.radeon.com/graphics/{ROCM_VERSION}/ubuntu {codename} main
  → Uses the ROCm version string (e.g. 7.2)

/etc/apt/preferences.d/rocm-pin-600
  → Pins repo.radeon.com packages to priority 600
  → Prevents Ubuntu defaults from overriding AMD packages
```

GPG key stored at `/etc/apt/keyrings/rocm.gpg`.

If you need to inspect or restore that pin outside the installer, use `install/amd-stack-pin.sh`:

```bash
sudo bash install/amd-stack-pin.sh --status
sudo bash install/amd-stack-pin.sh --reset
```

### Step 8 — AMDGPU Driver + ROCm Stack
Installs `amdgpu-dkms` (kernel module, DKMS-managed), then the `rocm` meta-package (full userspace stack). Adds the current user to the `render` and `video` groups — required for GPU device access on all AMD GPUs. Group membership takes effect on next login.

### Step 9 — ROCm PATH Configuration
Writes `/etc/profile.d/rocm.sh`:
```bash
export PATH="/opt/rocm/bin:${PATH}"
export LD_LIBRARY_PATH="/opt/rocm/lib:${LD_LIBRARY_PATH:-}"
```
Also exports into the current shell session so `rocm-smi` and `rocminfo` are available immediately for the validation step.

### Step 9.5 — AI/ML Environment Configuration

This step auto-detects the installed GPU architecture using `rocminfo` and writes `PYTORCH_ROCM_ARCH` to `/etc/profile.d/rocm.sh`. The behaviour depends on whether the `amdgpu` kernel module is loaded at the time the script runs:

**Module loaded (second run after reboot, or GPU already active):**
```bash
# rocminfo is queried, arch(es) extracted and written automatically
export PYTORCH_ROCM_ARCH="gfx1201"           # single GPU
export PYTORCH_ROCM_ARCH="gfx1100;gfx1201"  # mixed multi-GPU node
```

**Module not loaded (first run on fresh install — normal):**
A placeholder is written with clear instructions. The user is prompted to either re-run the script after rebooting (at which point it will auto-detect and replace the placeholder), or set it manually:

```bash
# After reboot, detect your GPU arch:
rocminfo | grep -oP 'gfx[0-9a-f]+' | sort -u

# Then update the placeholder:
sudo sed -i 's/PYTORCH_ROCM_ARCH=.*/PYTORCH_ROCM_ARCH="gfx1201"/' /etc/profile.d/rocm.sh
# Or just re-run the script -- it will auto-detect and set the correct value.
```

**Why `PYTORCH_ROCM_ARCH` matters:** The standard `pip install torch` gives a CUDA build. The ROCm PyTorch wheel compiles JIT kernels at runtime, and `PYTORCH_ROCM_ARCH` tells it which architecture(s) to target. Without this set correctly, PyTorch will either fail to find the GPU or produce slow/broken kernels.

**Other env vars written (commented out as reference):**

`HIP_VISIBLE_DEVICES` — restricts which GPUs a process can see. Unset means all GPUs visible. Override per-job at runtime: `HIP_VISIBLE_DEVICES=0,1 python train.py`.

`HSA_OVERRIDE_GFX_VERSION` — only needed if ROCm does not natively recognize your GPU (rare with ROCm 7.x on supported hardware). Uncomment and set to your GPU's gfx version string if required.

The step also prints post-reboot install commands for PyTorch, vLLM, and llama.cpp.

### Step 10 — rocm-bandwidth-test
Verifies `rocm-bandwidth-test` is present (included in the `rocm` meta-package). Primary post-install bandwidth validation tool, analogous to `nvbandwidth` on NVIDIA nodes.

### Step 11 — Repos
Clones or pulls `https://github.com/joeasycompute/infra.git` to `~/infra`.

### Step 12 — Post-install Validation
Checks: `rocm-smi` GPU count and product name, `rocminfo` detected GPU arch(es) (printed without asserting a specific expected arch), `amdgpu` DKMS build status, `render` group membership, `chrony` service state, `infra` repo presence. Most checks will be pending before the first reboot.

### Step 13 — Reboot Prompt
Offers reboot to load the `amdgpu` kernel module. In non-interactive mode, prints a reminder to reboot manually.

---

## Post-Reboot: Validation

```bash
# Confirm GPU(s) recognized
rocm-smi
rocminfo | grep "Marketing Name"

# Confirm arch detected (use this output to verify PYTORCH_ROCM_ARCH)
rocminfo | grep -oP 'gfx[0-9a-f]+' | sort -u

# Confirm DKMS module loaded
dkms status | grep amdgpu
lsmod | grep amdgpu

# Bandwidth test
rocm-bandwidth-test -a
```

If `PYTORCH_ROCM_ARCH` was set to `PLACEHOLDER` during install (first run before reboot), update it now:
```bash
# Get your arch
ARCH=$(rocminfo | grep -oP 'gfx[0-9a-f]+' | sort -u | tr '\n' ';' | sed 's/;$//')
echo "Detected: $ARCH"

# Update the profile
sudo sed -i "s/PYTORCH_ROCM_ARCH=.*/PYTORCH_ROCM_ARCH=\"${ARCH}\"/" /etc/profile.d/rocm.sh
source /etc/profile.d/rocm.sh

# Or simply re-run the script -- it will auto-detect and replace the placeholder
sudo bash ~/infra/install/amd-base-install.sh --rocm 7.2
```

---

## Post-Reboot: PyTorch Setup

```bash
# Option A: pip (system Python or venv)
pip install torch torchvision torchaudio \
    --index-url https://download.pytorch.org/whl/rocm7.2

# Option B: AMD official Docker image (recommended for production)
UBUNTU_TAG=ubuntu24.04   # use ubuntu26.04 on the preview lane
docker pull "rocm/pytorch:rocm7.2_${UBUNTU_TAG}_py3.10_pytorch_release_2.8.0"

# Verify — ROCm intentionally surfaces AMD GPUs through torch.cuda
python3 -c "import torch; print(torch.cuda.is_available(), torch.cuda.get_device_name(0))"
```

For Ubuntu 26.04, substitute `rocm7.13` in the pip index URL and `ubuntu26.04` in the container tag shown above.

### Other ROCm-native tools

```bash
# vLLM — picks up ROCm automatically when PYTORCH_ROCM_ARCH is set
pip install vllm

# llama.cpp — HIP backend (arch auto-detected from rocminfo)
ARCH=$(rocminfo | grep -oP 'gfx[0-9a-f]+' | sort -u | tr '\n' ',' | sed 's/,$//')
cmake -B build -DGGML_HIP=ON -DAMDGPU_TARGETS="${ARCH}" ..
cmake --build build --config Release

# Ollama (ROCm-enabled build)
# Follow https://github.com/ollama/ollama — ROCm support is built-in
```

---

## Uninstall

The `--uninstall` path performs a full clean removal and restores the system to its pre-install state:

- Purges all `amdgpu`, `rocm`, `hip-*`, `hsa-*`, `miopen`, `rocblas`, and related packages
- Removes `amdgpu` DKMS entries and out-of-tree `.ko` files under `updates/dkms` and `extra` (preserving stock Ubuntu inbox `amdgpu.ko` modules), then rebuilds the module map
- Removes `/opt/rocm`
- Removes `/etc/profile.d/rocm.sh` (PATH, LD_LIBRARY_PATH, PYTORCH_ROCM_ARCH, etc.)
- Removes `/etc/apt/sources.list.d/amdgpu.list`, `rocm.list`
- Removes `/etc/apt/preferences.d/rocm-pin-600`
- Removes `/etc/apt/keyrings/rocm.gpg`
- Removes GCC `update-alternatives` entries
- Optionally removes `~/infra`
- Runs `apt autoremove` to clean orphaned dependencies
- Prompts for reboot to fully unload the kernel module

---

## File Locations

| Path | Purpose |
|------|---------|
| `/var/log/amd-node-install/install-*.log` | Per-run install log |
| `/etc/profile.d/rocm.sh` | PATH, LD_LIBRARY_PATH, PYTORCH_ROCM_ARCH |
| `/etc/apt/sources.list.d/amdgpu.list` | AMDGPU driver repo (build number URL) |
| `/etc/apt/sources.list.d/rocm.list` | ROCm software repo (version string URL) |
| `/etc/apt/preferences.d/rocm-pin-600` | AMD repo priority pin |
| `/etc/apt/keyrings/rocm.gpg` (and `amdrocm.gpg` on Ubuntu 26.04 / ROCm 10.0.0) | AMD GPG signing key(s) |
| `/opt/rocm/` (or `/opt/rocm/core-10.0/` for ROCm 10.0.0) | ROCm installation root |
| `/opt/rocm/bin/rocm-smi` | GPU status tool |
| `/opt/rocm/bin/rocminfo` | GPU topology and arch info |
| `/opt/rocm/bin/rocm-bandwidth-test` | Bandwidth test |
| `~/infra/` | joeasycompute/infra repo |

---

## Key Differences from base-install.sh (NVIDIA)

| Aspect | AMD (`amd-base-install.sh`) | NVIDIA (`base-install.sh`) |
|--------|----------------------------|-----------------------------|
| Driver package | `amdgpu-dkms` | `nvidia-dkms-{ver}-open` |
| Extra kernel pkg | `linux-modules-extra-$(uname -r)` required | Not required |
| Compute stack | `rocm` (single meta-package) | `cuda-toolkit` + `cudnn9` + `libnvidia-compute` |
| User groups | `render`, `video` required | Not required |
| PATH config | `/etc/profile.d/rocm.sh` | `/etc/profile.d/cuda.sh` |
| Install root | `/opt/rocm/` | `/usr/local/cuda/` |
| Version selector | `--rocm <10.0.0\|7.2.4\|7.2\|7.1\|7.13>` | `--driver <575\|580\|595\|615\|620>` + `--cuda <12-9\|13\|13.4>` (defaults: 620 + 13.4) |
| Repo URL scheme | Two separate schemes (ROCm version + AMDGPU build number) | Single CUDA keyring |
| Monitoring | `rocm-smi`, `rocminfo` | `nvidia-smi`, DCGM |
| Bandwidth test | `rocm-bandwidth-test` | `nvbandwidth` |
| ML arch env var | `PYTORCH_ROCM_ARCH` (auto-detected) | Not needed (CUDA auto-detects) |
| Kernel compatibility | Release-specific; 7.2.4 includes 6.17 HWE on Ubuntu 24.04.4 | No upper bound |

---

## Changelog

| Version | Date | Changes |
|---------|------|---------|
| 1.0 | 2026-03-03 | Initial release (R9700-specific) |
| 1.1 | 2026-03-13 | Fixed `amdgpu.list` URL: AMDGPU build number (30.30) != ROCm version string (7.2) |
| 1.2 | 2026-03-14 | Stale repo cleanup on retry; kernel version check in preflight with per-distro fix guidance |
| 1.3 | 2026-03-14 | Added Step 9.5: ML environment config — `PYTORCH_ROCM_ARCH`, `HIP_VISIBLE_DEVICES`, `HSA_OVERRIDE_GFX_VERSION` reference, post-reboot PyTorch/vLLM/llama.cpp install commands |
| 2.0 | 2026-03-15 | Made script fully GPU-agnostic: removed all R9700/gfx1201 hardcoding; `PYTORCH_ROCM_ARCH` now auto-detected from `rocminfo` at install time, falls back to placeholder with clear update instructions when module not yet loaded |
