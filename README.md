# GPU Node Provisioning Suite

Script-driven tooling for provisioning, validating, and operating GPU compute nodes on Ubuntu 22.04, 24.04, and 26.04.

This repo is aimed at bare-metal and hosted GPU nodes where the main job is:

- install the GPU software stack
- install Docker and the container runtime layout
- validate the machine before it enters service
- keep a set of operational utilities nearby for inventory, network checks, power policy, and monitoring

## What This Repo Covers

There are two primary provisioning paths:

- NVIDIA/CUDA nodes
- AMD/ROCm nodes

The current NVIDIA path can be run either:

- as a single orchestrated workflow with automatic reboot resume
- as individual scripts run manually

The AMD path can now be run either:

- as a dedicated orchestrated workflow with automatic reboot resume
- as individual scripts run manually

Current platform status:

- NVIDIA: orchestrated + manual
- AMD: orchestrated + manual
- Ubuntu 26.04 is currently supported as a preview/experimental lane for the AMD stack.

## Repo Layout

```text
.
├── install/
│   ├── provision.sh            # NVIDIA orchestration across reboots
│   ├── provision-amd.sh        # AMD orchestration across reboots
│   ├── base-install.sh         # NVIDIA driver + CUDA + supporting packages
│   ├── docker-install.sh       # Docker CE + NVIDIA toolkit + runtime storage
│   ├── amd-base-install.sh     # AMDGPU + ROCm base installer
│   ├── amd-stack-pin.sh        # Inspect / reset the AMD ROCm apt pin
│   ├── gpu-power-limit.sh      # Persistent NVIDIA power-limit service installer with per-GPU overrides
│   ├── pearl-5090-tune.sh      # Runtime Pearl RTX 5090 power/clock tuning profile
│   ├── gpu-setting-reset.sh    # Reset NVIDIA runtime graphics/memory clock locks
│   ├── manage-gpu.sh           # Bind selected NVIDIA GPU slots to vfio-pci at boot
│   ├── nvidia-stack-hold.sh    # Freeze / unfreeze validated NVIDIA/CUDA packages
│   ├── install-raid.sh         # Optional RAID / ESP redundancy installer
│   ├── install-p2p-driver.sh   # Experimental Tinygrad P2P driver flow
│   └── backup/                 # Legacy / archived helper scripts
├── test/
│   ├── fulltest.sh             # NVIDIA multi-GPU acceptance test
│   ├── gpu-bin.sh              # Unattended power-limit ladder + GPU binning across power cycles
│   ├── code.sh                 # CUDA int32 stress wrapper for code.cu
│   ├── disktest.sh             # Disk validation and fio-based health/perf suite
│   ├── cpu-test.sh             # CPU socket or per-thread stress tester with crash-state checkpoints
│   ├── cpu-ram-stress.sh       # CPU + RAM isolation stress using stress-ng
│   ├── ramtest.sh              # System RAM burn-in using stressapptest
│   ├── vllm-benchmark-test.sh  # vLLM + Harbor model/agent evaluation
│   └── network-test.sh         # Network connectivity and throughput test
├── gpucheck/                   # Inventory / hardware inspection scripts
├── bmc-fan/                    # Out-of-band & in-band BMC fan duty control (ASRock Rack)
├── bmc-ntp/                    # BMC clock / NTP setup (ASRock Rack)
├── monitor/                    # Monitoring helpers, including IPMI watcher
├── network/                    # Simple network utility scripts and IP lists
├── docs/                       # Detailed script reference guides
└── drivers/                    # Driver-related assets
```

## Canonical Workflows

### NVIDIA: Orchestrated Provisioning

This is the main end-to-end path for NVIDIA nodes.

Scripts involved:

- [install/provision.sh](install/provision.sh)
- [install/base-install.sh](install/base-install.sh)
- [install/docker-install.sh](install/docker-install.sh)
- [test/fulltest.sh](test/fulltest.sh)

How it works:

1. `provision.sh` installs a `provision-resume.service`.
2. Stage 1 runs `base-install.sh`.
3. The machine reboots if the NVIDIA driver must be loaded by the kernel.
4. The resume service calls `provision.sh --resume` after boot.
5. Stage 2 runs `docker-install.sh`.
6. The machine may reboot again if Nouveau blacklisting needs a reboot to take effect.
7. Stage 3 runs `fulltest.sh`.
8. On success, the resume service is disabled and the run is marked complete.

Shared runtime location used by the orchestrator:

```text
/opt/provision/
├── base-install.sh
├── docker-install.sh
├── fulltest.sh
├── code.sh
├── code.cu
├── provision.sh
├── state/
│   ├── provision.state
│   ├── provision.config
│   ├── docker-install.state
│   └── .provision_complete
└── logs/
    ├── provision.log
    ├── provision.jsonl
    ├── docker-install.log
    └── docker-install.jsonl
```

### NVIDIA: Manual Provisioning

If you want more control, run the stages directly:

1. [install/base-install.sh](install/base-install.sh)
2. reboot if required
3. [install/docker-install.sh](install/docker-install.sh)
4. reboot if required
5. [test/fulltest.sh](test/fulltest.sh)

### NVIDIA: Disable Selected GPUs At Boot

Use [install/manage-gpu.sh](install/manage-gpu.sh) to select NVIDIA PCI slots that should bind to `vfio-pci` in initramfs instead of the NVIDIA driver.

```bash
sudo install/manage-gpu.sh              # interactive toggle menu
sudo install/manage-gpu.sh --disable 25:00
sudo install/manage-gpu.sh --enable 25:00
```

Each selected slot is applied as a `.0` and `.1` pair, and the script runs `update-initramfs -u`. Reboot for changes to take effect. See [docs/manage-gpu.md](docs/manage-gpu.md).

### AMD: Orchestrated Provisioning

This is the main end-to-end path for AMD nodes.

Scripts involved:

- [install/provision-amd.sh](install/provision-amd.sh)
- [install/amd-base-install.sh](install/amd-base-install.sh)
- [install/docker-install.sh](install/docker-install.sh)

How it works:

1. `provision-amd.sh` installs a `provision-amd-resume.service`.
2. Stage 1 runs `amd-base-install.sh`.
3. The machine reboots if the AMDGPU kernel module still needs to be loaded.
4. The resume service calls `provision-amd.sh --resume` after boot.
5. Stage 2 runs `docker-install.sh` in AMD mode, skipping NVIDIA-only phases.
6. Stage 3 validates `rocm-smi`, `rocminfo`, and Docker.
7. On success, the resume service is disabled and the run is marked complete.

AMD container note:

- this path does not install an AMD equivalent to `nvidia-container-toolkit`
- it uses standard Docker plus ROCm on the host
- AMD GPU containers are expected to access GPUs through device passthrough such as:
  - `/dev/kfd`
  - `/dev/dri`

Shared runtime location used by the AMD orchestrator:

```text
/opt/provision-amd/
├── amd-base-install.sh
├── docker-install.sh
├── provision-amd.sh
├── state/
│   ├── provision.state
│   ├── provision.config
│   ├── docker-install.state
│   └── .provision_complete
└── logs/
    ├── provision.log
    ├── provision.jsonl
    ├── docker-install.log
    └── docker-install.jsonl
```

### AMD: Manual Provisioning

The AMD manual path starts with:

- [install/amd-base-install.sh](install/amd-base-install.sh)

This installs the AMDGPU DKMS driver, ROCm stack, and post-install environment setup. It is documented in:

- [docs/amd-base-install.md](docs/amd-base-install.md)

## Quick Start

The NVIDIA and AMD base-install scripts also install a small operator tool bundle for day-to-day shell work: `fzf`, `jq`, `ripgrep`, `yq`, `fd`, `bat`, `usbutils`, `ethtool`, and `iperf3` (with compatibility symlinks where Ubuntu packages expose `fdfind` / `batcat`; `yq` is installed from the official GitHub release binary, not apt).
The NVIDIA base installer seeds the default English (UK) keyboard/console debconf answers before package installation and keeps apt noninteractive, so a host with incomplete debconf state does not stop at the `keyboard-configuration` screen.
On the NVIDIA path, `base-install.sh` currently supports drivers 575, 580, 595, 615, and 620, with CUDA toolkit options 12.9, 13.0, and 13.4. Interactive prompts and `--yes` default to driver **620** and CUDA **13.4**.
If you only want the host tooling and not the NVIDIA stack yet, `base-install.sh --no-gpu-stack` skips the driver, CUDA toolkit, DCGM, and gpu-burn steps.
Both `base-install.sh` and `amd-base-install.sh` also install a managed boot-policy GRUB drop-in that appends `pcie_aspm=off`, `pci=noaer`, `pci=realloc=on`, `pcie_aspm.policy=performance`, and `nvme_core.default_ps_max_latency_us=0`.
If you need to inspect or toggle that policy later, use [install/pcie-aspm.sh](install/pcie-aspm.sh).

## Operator Entry Matrix

Use this as the shortest path from intent to script:

| Intent | Primary script(s) | Notes |
|---|---|---|
| Fresh NVIDIA node | [install/provision.sh](install/provision.sh) | Orchestrated across reboots; best default for full NVIDIA provisioning |
| Fresh AMD node | [install/provision-amd.sh](install/provision-amd.sh) | Orchestrated across reboots; best default for full AMD provisioning |
| Host tooling only | [install/base-install.sh](install/base-install.sh) `--no-gpu-stack` | Installs the shared operator toolkit, recovery policy, aliases, and helper tooling without NVIDIA drivers or CUDA |
| Bootstrap a local user | [install/user-bootstrap.sh](install/user-bootstrap.sh) | Creates or updates a user, adds sudo-group access, installs SSH authorized keys from a named repo key, file, or inline text, and writes a passwordless sudoers drop-in |
| Refresh access on an existing user | [install/user-access-setup.sh](install/user-access-setup.sh) | Installs the repo-managed SSH key, passwordless sudo, and shell aliases without rerunning the base installer; defaults to the invoking sudo user |
| Manage graphical autologin | [install/autologin.sh](install/autologin.sh) | Enables or disables desktop autologin for the current sudo user on GDM3, LightDM, or SDDM |
| Manage console autologin | [install/console-autologin.sh](install/console-autologin.sh) | Enables or disables tty1 autologin for the current sudo user |
| Manage PCIe boot policy | [install/pcie-aspm.sh](install/pcie-aspm.sh) | Shows the current boot policy and writes or removes the managed GRUB drop-in for PCIe AER, ASPM, and NVMe latency tuning |
| Apply Pearl RTX 5090 runtime tuning | [install/pearl-5090-tune.sh](install/pearl-5090-tune.sh) | Sets persistence mode, 400W power cap, and Pearl clock locks for RTX 5090 nodes; see [docs/gpu-runtime-tuning.md](docs/gpu-runtime-tuning.md) |
| Reset NVIDIA runtime clock locks | [install/gpu-setting-reset.sh](install/gpu-setting-reset.sh) | Clears graphics and memory clock locks set through `nvidia-smi`; see [docs/gpu-runtime-tuning.md](docs/gpu-runtime-tuning.md) |
| Validate NVIDIA node | [test/fulltest.sh](test/fulltest.sh) | Stable production validation path |
| Validate experimental NVIDIA flow | [test/gpu-fulltest-v2.sh](test/gpu-fulltest-v2.sh) | Prepare-then-run experimental lane for NVIDIA validation changes |
| Evaluate a model through vLLM | [test/vllm-benchmark-test.sh](test/vllm-benchmark-test.sh) | Opt-in NVIDIA or AMD Harbor evaluation after the matching base install and Docker setup; not part of `fulltest.sh` |
| Rebuild live root | [install/rebuild-gpu-livefs.sh](install/rebuild-gpu-livefs.sh) | Copies a mounted USB root filesystem and regenerates the `gpu-test` live tree |
| Build bootable live ISO | [install/build-gpu-liveiso.sh](install/build-gpu-liveiso.sh) | Standalone helper that builds a bootable ISO directly from a mounted USB root filesystem |
| Reboot a wedged host | [install/force-reboot.sh](install/force-reboot.sh) | In-band SysRq last resort from the host console |
| Power-cycle a dead host | [install/ipmi-power-cycle.sh](install/ipmi-power-cycle.sh) | Out-of-band BMC/IPMI recovery when the host OS cannot complete a reboot |
| Control BMC chassis fans | [bmc-fan/bmc-fan-max.sh](bmc-fan/bmc-fan-max.sh), [bmc-fan/bmc-fan-auto.sh](bmc-fan/bmc-fan-auto.sh), [bmc-fan/bmc-fan-local.sh](bmc-fan/bmc-fan-local.sh) | Set manual fan duty or restore BMC auto mode on ASRock Rack `ROME2D32GM-2T` nodes; see [docs/bmc-fan.md](docs/bmc-fan.md) |
| Set BMC clock via NTP | [bmc-ntp/bmc-ntp.sh](bmc-ntp/bmc-ntp.sh) | Check or enable NTP on ASRock Rack BMCs (they ship with NTP off and no DNS, so clocks sit at 1970); optional SEL backup + clear for new servers; see [docs/bmc-ntp.md](docs/bmc-ntp.md) |

The GPU test scripts accept repeated `-test` / `--exclude <test>` flags, so you can drop multiple lanes in one run without editing the test list.

### NVIDIA Orchestrated: Automated

```bash
sudo mkdir -p /opt/provision
sudo cp install/base-install.sh install/docker-install.sh install/provision.sh install/nvidia-stack-hold.sh test/fulltest.sh test/code.sh test/code.cu /opt/provision/
sudo chmod +x /opt/provision/*.sh

sudo /opt/provision/provision.sh --non-interactive --with-compose
sudo /opt/provision/provision.sh --status
```

Use this when you want the provisioning flow to resume automatically across reboots. Both provisioners save selected options in `state/provision.config`, so storage selection, Compose, and RunPod layout survive a reboot. See [docs/provision.md](docs/provision.md) for resume, overrides, and reset behavior.

NVIDIA deployment requires `code.sh` and its source `code.cu` beside `fulltest.sh`; provisioning checks the complete bundle before installing drivers.
On Ubuntu 26.04, `base-install.sh` automatically uses the `ubuntu2604` CUDA repo codename.
Stage 1 also applies the managed GPU fallback policy in `/etc/systemd/system.conf` and `/etc/sysctl.d/99-gpu-fallback.conf`.
That policy shortens systemd stop/abort timeouts and makes kernel oops or hung-task conditions trigger panic/reboot recovery, so it is best suited to unattended compute nodes rather than live-debug hosts.
If you later want to freeze the validated NVIDIA stack, run `install/nvidia-stack-hold.sh --hold` after validation.
The orchestrator also passes through `--freeze-gpu-stack` and `--unfreeze-gpu-stack` to stage 1 if you want to freeze or refresh the NVIDIA stack during provisioning.

### NVIDIA Orchestrated: Interactive

```bash
sudo mkdir -p /opt/provision
sudo cp install/base-install.sh install/docker-install.sh install/provision.sh install/nvidia-stack-hold.sh test/fulltest.sh test/code.sh test/code.cu /opt/provision/
sudo chmod +x /opt/provision/*.sh

sudo /opt/provision/provision.sh --with-compose
```

Interactive mode allows prompts in the underlying scripts where applicable.

### NVIDIA Manual

```bash
chmod +x install/base-install.sh install/docker-install.sh install/nvidia-stack-hold.sh test/fulltest.sh test/code.sh

sudo ./install/base-install.sh
sudo reboot

sudo ./install/docker-install.sh --with-compose
sudo reboot

./test/fulltest.sh
./test/code.sh 15

# Optional model/agent evaluation after Docker validation
./test/vllm-benchmark-test.sh --smoke --gpus 0,1 --tp-size 2
```

### AMD Manual

```bash
chmod +x install/amd-base-install.sh install/amd-stack-pin.sh install/docker-install.sh
sudo ./install/amd-base-install.sh --rocm 7.13
sudo reboot
sudo ./install/docker-install.sh --skip-nvidia-toolkit --skip-nouveau-blacklist
sudo reboot

# Inspect or reset the AMD ROCm apt pin
sudo ./install/amd-stack-pin.sh --status
sudo ./install/amd-stack-pin.sh --reset

# Optional R9700S model/agent evaluation
./test/vllm-benchmark-test.sh \
    --backend amd \
    --smoke \
    --gpus 0,1,2,3 \
    --tp-size 4
```

### AMD Orchestrated

```bash
sudo mkdir -p /opt/provision-amd
sudo cp install/amd-base-install.sh install/amd-stack-pin.sh install/docker-install.sh install/provision-amd.sh /opt/provision-amd/
sudo chmod +x /opt/provision-amd/*.sh

sudo /opt/provision-amd/provision-amd.sh --non-interactive --with-compose
sudo /opt/provision-amd/provision-amd.sh --status
```

On Ubuntu 26.04, `amd-base-install.sh` automatically switches to the AMD 31.30 preview lane and `amdrocm7.13`.
The AMD provisioner also accepts `--freeze-gpu-stack` / `--unfreeze-gpu-stack` for CLI symmetry, but AMD package control still uses repo pinning rather than apt holds.
Use `amd-stack-pin.sh --status` to inspect the active pin and `amd-stack-pin.sh --reset` if you need to restore the expected ROCm priority file.

## Major Scripts

| Script | Role | Detailed Doc |
|---|---|---|
| `install/provision.sh` | Orchestrates NVIDIA provisioning across reboots | Covered here |
| `install/provision-amd.sh` | Orchestrates AMD provisioning across reboots | Covered here |
| `install/base-install.sh` | NVIDIA driver, CUDA, cuDNN, DCGM, and base tooling | [docs/base-install.md](docs/base-install.md) |
| `install/nvidia-stack-hold.sh` | Freeze or unfreeze the validated NVIDIA/CUDA stack | Covered here |
| `install/docker-install.sh` | Docker CE, NVIDIA Container Toolkit, and runtime storage layout | [docs/docker-install.md](docs/docker-install.md) |
| `test/fulltest.sh` | NVIDIA GPU acceptance and health validation | [docs/fulltest.md](docs/fulltest.md) |
| `test/gpu-bin.sh` | Unattended power-limit ladder and GPU binning: climbs every card through its model's band edges in parallel, re-tests shared failures alone, power-cycles itself via in-band IPMI and resumes, writes per-server/per-run results in tracker columns | [docs/gpu-bin.md](docs/gpu-bin.md) |
| `test/gpu-fulltest-v2.sh` | Experimental prepare-then-run variant of the NVIDIA GPU validation flow | [docs/gpu-fulltest-v2.md](docs/gpu-fulltest-v2.md) |
| `test/vllm-benchmark-test.sh` | Pinned vLLM server smoke test and Harbor model/agent evaluation | [docs/vllm-benchmark-test.md](docs/vllm-benchmark-test.md) |
| `test/code.sh` | Tiny nvcc wrapper that compiles and runs `test/code.cu` across the selected GPU(s) | Covered here |
| `docs/test-triage.md` | Generic failure decision path for isolating software vs hardware vs environment issues | [docs/test-triage.md](docs/test-triage.md) |
| `install/amd-base-install.sh` | AMDGPU + ROCm base install | [docs/amd-base-install.md](docs/amd-base-install.md) |
| `install/amd-stack-pin.sh` | Inspect or reset the AMD ROCm apt pin | Covered here |
| `test/disktest.sh` | Disk health, throughput, and stress validation with guided interactive mode and per-disk reports | [docs/disktest.md](docs/disktest.md) |
| `test/cpu-test.sh` | CPU socket or per-thread stress tester with crash-state checkpoints, default `/var/tmp/cpu-test` state, `--status`, `--reset-status`, and optional temperature logging | [docs/cpu-test.md](docs/cpu-test.md) |
| `test/cpu-ram-stress.sh` | CPU + RAM isolation stress using stress-ng | [docs/cpu-ram-stress.md](docs/cpu-ram-stress.md) |
| `test/ramtest.sh` | System RAM burn-in and ECC-aware memory validation | [docs/ramtest.md](docs/ramtest.md) |
| `test/network-test.sh` | Network connectivity, latency, MTU, and bandwidth validation | [docs/network-test.md](docs/network-test.md) |
| `test/network-batch.sh` | SSH-based orchestration helper for chain, pair, rotate, grouped, and plan-export network validation | [docs/network-batch.md](docs/network-batch.md) |
| `install/gpu-power-limit.sh` | Installs a persistent NVIDIA power-limit policy service with global or per-GPU caps | [docs/gpu-power-limit.md](docs/gpu-power-limit.md) |
| Combined acceptance workflow | Client-facing 60-node validation kit combining GPU, network, disk, burn, reboot, and variance checks | [docs/client-acceptance-test-kit.md](docs/client-acceptance-test-kit.md) |

## Provisioning Details

### `install/provision.sh`

Current top-level behavior:

- validates executable `base-install.sh`, `docker-install.sh`, `fulltest.sh`, and `code.sh`, plus readable `code.cu`, under `/opt/provision`
- installs a one-shot `provision-resume.service`
- tracks stage state in `/opt/provision/state/provision.state` and saves selected options in `/opt/provision/state/provision.config`
- supports:
  - `--non-interactive`
  - `--with-compose`
  - `--vg <vgname>`
  - `--disk /dev/sdX`
  - `--reset-state`
  - `--resume`
  - `--status`
- verifies the NVIDIA driver is loaded before stage 2
- verifies Docker is active before stage 3

Stage names:

- `stage1_driver`
- `stage2_docker`
- `stage3_validation`

### `install/docker-install.sh`

Current storage model:

- prefers a dedicated disk when one is available
- otherwise can consume free LVM space
- otherwise can fall back to a loopback image on root
- mounts the shared runtime at `/data/container-runtime`
- uses bind mounts for:
  - `/var/lib/docker`
  - `/var/lib/containerd`

Current tracked phases:

- `DISK_SETUP`
- `DOCKER_INSTALL`
- `DAEMON_CONFIG`
- `COMPOSE_INSTALL`
- `NVIDIA_TOOLKIT`
- `NOUVEAU_BLACKLIST`

It can also be reused on AMD hosts with:

- `--skip-nvidia-toolkit`
- `--skip-nouveau-blacklist`

On AMD hosts, this means:

- `docker-install.sh` still installs Docker CE, containerd, storage layout, and optional Compose
- it does not install an AMD-specific Docker runtime/toolkit equivalent
- AMD GPU containers are expected to use standard Docker device passthrough for ROCm, typically exposing:
  - `/dev/kfd`
  - `/dev/dri`

### `install/provision-amd.sh`

Current top-level behavior:

- validates that `amd-base-install.sh` and `docker-install.sh` exist under `/opt/provision-amd`
- installs a one-shot `provision-amd-resume.service`
- tracks stage state in `/opt/provision-amd/state/provision.state` and saves selected options in `/opt/provision-amd/state/provision.config`
- supports:
  - `--non-interactive`
  - `--with-compose`
  - `--vg <vgname>`
  - `--disk /dev/sdX`
  - `--reset-state`
  - `--resume`
  - `--status`
- verifies `rocm-smi` is operational before stage 2
- reuses `docker-install.sh` while skipping NVIDIA-only phases
- validates `rocm-smi`, `rocminfo`, and Docker in stage 3
- does not configure a separate AMD Docker runtime; AMD GPU container access is expected via ROCm device passthrough

### `test/fulltest.sh`

This is the main NVIDIA validation suite. It covers:

- preflight checks
- ECC inspection
- PCIe link checks
- clock/throttle behavior under load
- NCCL validation
- CUDA sample builds
- nvbandwidth
- DCGM diagnostics
- PyTorch FP32 training with backward/optimiser steps and rank consistency checks
- FP32/FP16/native BF16 numerical correctness against CPU float64 references
- VRAM memtest
- sustained compute stress
- 12V-2x6 / 12VHPWR connector early-warning detection during sustained stress
- opt-in PCIe replay-delta, persistent memory-health, and NVLink/NVSwitch
  fabric-health diagnostics

The deeper counter-based checks remain opt-in:

```bash
./test/fulltest.sh pcie-errors memory-health fabric-health
```

Training and numerical correctness run by default. Idle-to-load cycling and
additional NCCL collectives are opt-in, using the same selected GPU scope:

```bash
./test/fulltest.sh --gpu 0,1 pytorch numerics
./test/fulltest.sh --gpu 0,1 load-cycles nccl-extended
```

The extended checks run directly on the host; no Docker test is added. See
[docs/fulltest.md](docs/fulltest.md) for timings, tolerances, and prerequisites.

For the stable `test/fulltest.sh` path, PyTorch checks prefer the
`base-install.sh` managed Python 3.11 runtime and rebuild stale
`build/pytorch-venv` environments when their base interpreter no longer
matches. If `base-install.sh` has not run, `fulltest.sh` can still create an
isolated PyTorch venv from a supported system Python 3.10-3.12. The shared
runtime installs only CUDA-enabled `torch`; unrelated optional packages such
as `torchvision`, `torchaudio`, and `accelerate` do not gate PCIe, clock,
stress, or DDP validation.

The experimental `test/gpu-fulltest-v2.sh` mirrors the same sustained-stress remarks, including the 12V-2x6 / 12VHPWR early-warning detector with remark-only default behavior.

Future improvements for that detector are tracked in `docs/project-decisions.md`; the current plan is to keep the stable behavior conservative while adding replay analysis and late-onset detection only after more fleet data is available.

It writes timestamped logs in the same directory where `fulltest.sh` is run.

Several single-GPU `fulltest.sh --gpu N` processes can run in parallel (this is how `test/gpu-bin.sh` uses it): each GPU target has its own burn telemetry file, and the stress crash check only matches real kernel Xid lines. Because the 12V-2x6 detector compares a card with its peers, it only means something when several GPUs run in one process.

### `test/vllm-benchmark-test.sh`

This is an optional NVIDIA or AMD model and agent evaluation after the
matching base install and `docker-install.sh`. It runs vLLM in a pinned
backend-specific Docker image, checks the local OpenAI-compatible API, and
runs pinned Harbor through an isolated uv-managed Python 3.12 environment. It
does not install vLLM into the host Python runtime. The default
`--backend auto` selects NVIDIA when `nvidia-smi` reports GPUs or AMD when
`rocminfo` plus `/dev/kfd` and `/dev/dri` report a usable ROCm path. Mixed
hosts must select a backend explicitly.

```bash
# NVIDIA
./test/vllm-benchmark-test.sh --backend nvidia --dry-run --gpus 0,1 --tp-size 2
./test/vllm-benchmark-test.sh --smoke --gpus 0,1 --tp-size 2
./test/vllm-benchmark-test.sh --gpus 0,1,2,3 --tp-size 4

# Published-settings Ornith 397B profile; size the GPU topology explicitly
./test/vllm-benchmark-test.sh \
    --profile ornith-397b-published \
    --gpus 0,1,2,3,4,5,6,7 \
    --tp-size 8

# Experimental community MXFP4 397B / 128K profile for eight NVIDIA GPUs
./test/vllm-benchmark-test.sh \
    --profile ornith-397b-mxfp4-128k \
    --backend nvidia \
    --gpus 0,1,2,3,4,5,6,7 \
    --tp-size 8

# AMD Radeon AI PRO R9700S / gfx1201
./test/vllm-benchmark-test.sh --backend amd --dry-run --gpus 0,1,2,3 --tp-size 4
./test/vllm-benchmark-test.sh --backend amd --smoke --gpus 0,1,2,3 --tp-size 4
./test/vllm-benchmark-test.sh --backend amd --gpus 0,1,2,3 --tp-size 4
```

The default `ornith-35b-practical` profile runs `terminal-bench@2.0` at 16K
context and measures agent task success, not vLLM token throughput. The
optional `ornith-397b-published` profile pins the disclosed 397B model,
Terminal-Bench 2.1 snapshot, 128K context, parser, sampling, and task-resource
settings, but requires an exceptionally large multi-GPU memory pool. It does
not automatically choose a backend, GPUs, or tensor parallelism.

The experimental `ornith-397b-mxfp4-128k` profile pins the community
`olka-fi/Ornith-1.0-397B-MXFP4` conversion and attempts to retain 128K context
on eight 32 GB NVIDIA GPUs. It uses TP8/DCP4, FP8 KV cache, one vLLM sequence,
eager execution, and Harbor concurrency one. The checkpoint is approximately
226 GB and the profile requires at least 300 GB free under the Docker root.
It is NVIDIA-only, is not directly comparable with the publisher's BF16
result, and remains experimental until it passes a real eight-RTX-5090 smoke
test.

The public result does not disclose the exact Harbor patch, dataset snapshot,
or absolute four-hour timeout override, so this profile must not be treated as
a bit-for-bit reproduction of the reported score. Results are written under
`test/logs/vllm-benchmark/`.

Default dry-runs perform read-only backend detection. Use an explicit
`--backend nvidia` or `--backend amd` when rendering commands on a non-GPU
development machine.
See [docs/vllm-benchmark-test.md](docs/vllm-benchmark-test.md) for pinned
versions, artifacts, comparison constraints, and troubleshooting.

## Operational Utility Scripts

### Inventory / Hardware

Important scripts under [gpucheck/](gpucheck):

- [gpucheck/inv.sh](gpucheck/inv.sh): GPU to PCIe slot mapping, link details, power, temperature, NUMA, IOMMU group, CSV/JSON output
- [gpucheck/bare-inv.sh](gpucheck/bare-inv.sh): NVIDIA-only inventory helper with the same slot, NUMA, and IOMMU grouping, plus bus-loss remarks
- `srv-inv.sh`, `srv-inv-lite.sh`, `modinv.sh`, `dimm-inv.sh`: broader host inventory helpers
- `gpucheck/inv.sh` and `gpucheck/bare-inv.sh` print a final remark section naming any GPU that appears to have fallen off the bus and its associated slot; ordinary below-max or degraded link states are not remarked
- `gpu-watchdog.sh` plus matching `.service` and `.timer`: watchdog support

### Login / Recovery

Important login, access, and recovery helpers under [install/](install):

- [install/autologin.sh](install/autologin.sh): enables or disables graphical autologin for the current sudo user on supported desktop managers
- [install/console-autologin.sh](install/console-autologin.sh): enables or disables tty1 console autologin for the current sudo user
- [install/user-bootstrap.sh](install/user-bootstrap.sh): creates or updates a user, installs a named repo SSH key from `keys/bootstrap/`, or accepts a file / pasted key, then grants passwordless sudo
- [install/force-reboot.sh](install/force-reboot.sh): last-resort in-band SysRq reboot helper from the host console
- [install/ipmi-power-cycle.sh](install/ipmi-power-cycle.sh): out-of-band BMC/IPMI chassis power-cycle helper for hosts that cannot complete an in-band reboot
- [install/rebuild-gpu-livefs.sh](install/rebuild-gpu-livefs.sh): rebuilds the `gpu-test` live image from a mounted USB root filesystem
- [install/build-gpu-liveiso.sh](install/build-gpu-liveiso.sh): standalone helper that builds a bootable live ISO directly from a mounted USB root filesystem

Graphical autologin usage details: [docs/autologin.md](docs/autologin.md)
Console autologin usage details: [docs/console-autologin.md](docs/console-autologin.md)
User bootstrap usage details: [docs/user-bootstrap.md](docs/user-bootstrap.md)

### Monitoring

Important files under [monitor/](monitor):

- [monitor/ipmi-watch.sh](monitor/ipmi-watch.sh): IPMI reachability checks, outage tracking, Prometheus textfile export, email alerting ([docs](docs/ipmi-watch.md); credentials from the environment or a root-only file, never the repo)
- [monitor/calc_ipmi_energy.py](monitor/calc_ipmi_energy.py): IPMI energy-related helper

### Network

Important files under [network/](network):

- [network/iptest.sh](network/iptest.sh): CSV-driven ping sweep for unresponsive IPs
- `iplist.csv`, `iplist_clean.csv`, `googledns-ipv6.txt`: network input/reference data

## Logs, State, and Generated Files

What this repo will generate locally:

- `test/build/`
- `test/fulltest_*.log`
- `test/logs/`

These are ignored in [.gitignore](.gitignore).

When using the orchestrated `/opt/provision` flow, expect:

- orchestrator logs under `/opt/provision/logs/`
- stage state under `/opt/provision/state/`
- `fulltest` logs in `/opt/provision/` itself because the script writes beside its own path

When using `test/gpu-bin.sh`, expect:

- one folder per server and run under `/opt/gpu-bin/<server-serial>/<yyyy-mm-dd-hh-mm>/` (state, logs, results CSV, apply-on-host script)
- every finished row also appended to `/opt/gpu-bin/all-results.csv`
- `gpu-bin-resume.service` installed only while a run is active

When using the orchestrated `/opt/provision-amd` flow, expect:

- orchestrator logs under `/opt/provision-amd/logs/`
- stage state under `/opt/provision-amd/state/`

## Safe Development Checks

Run these checks from the repository root before deploying changes:

```bash
bash test/docker-storage-safety-test.sh
bash test/docker-storage-convert-test.sh
bash test/provision-resume-test.sh
bash test/network-result-test.sh
bash test/code-wrapper-test.sh
bash test/docker-storage-layout-static.sh
bash test/docker-storage-layout-convert-static.sh
bash test/fulltest-python-runtime-test.sh
bash test/fulltest-hardware-health-test.sh
bash test/fulltest-training-test.sh
bash test/fulltest-numerics-test.sh
bash test/fulltest-load-cycles-test.sh
bash test/fulltest-extended-test.sh
bash test/gpu-bin-test.sh
bash test/vllm-benchmark-static-test.sh
bash test/bmc-fan-test.sh
bash test/bmc-ntp-test.sh
python3 test/network-batch.sh --help
```

These regression suites use temporary fixtures and mocked host commands. They do not replace Ubuntu installation, reboot, storage-mount, or GPU acceptance checks on a suitable host.

## Detailed Documentation

Script reference guides now live under [docs/](docs):

- [docs/provision.md](docs/provision.md)
- [docs/base-install.md](docs/base-install.md)
- [docs/docker-install.md](docs/docker-install.md)
- [docs/fulltest.md](docs/fulltest.md)
- [docs/gpu-bin.md](docs/gpu-bin.md)
- [docs/test-triage.md](docs/test-triage.md)
- [docs/ipmi-watch.md](docs/ipmi-watch.md)
- [docs/gpu-fulltest-v2.md](docs/gpu-fulltest-v2.md)
- [docs/vllm-benchmark-test.md](docs/vllm-benchmark-test.md)
- [docs/disktest.md](docs/disktest.md)
- [docs/ramtest.md](docs/ramtest.md)
- [docs/network-test.md](docs/network-test.md)
- [docs/network-batch.md](docs/network-batch.md)
- [docs/client-acceptance-test-kit.md](docs/client-acceptance-test-kit.md)
- [docs/gpu-power-limit.md](docs/gpu-power-limit.md)
- [docs/bmc-fan.md](docs/bmc-fan.md)
- [docs/bmc-ntp.md](docs/bmc-ntp.md)
- [docs/rebuild-gpu-livefs.md](docs/rebuild-gpu-livefs.md)
- [docs/build-gpu-liveiso.md](docs/build-gpu-liveiso.md)
- [docs/amd-base-install.md](docs/amd-base-install.md)

The root README is intended to answer:

- what this repo is for
- which script to run first
- which workflow is current
- where state and logs go

The `docs/` files are intended to answer:

- exact script options
- deep implementation details
- platform-specific notes
- troubleshooting at the individual script level

For repo-level decision history and current stable/experimental lanes, see [docs/project-decisions.md](docs/project-decisions.md).

## Legacy Material

[install/backup/](install/backup) contains archived or older helper scripts.

Treat that directory as reference material, not the primary supported workflow.

## Suggested Next Improvements

Documentation work that would still add value:

- add a short troubleshooting section for common provisioning failures
- add a dedicated docs page for `gpucheck/` inventory scripts
- add a docs page for `monitor/` usage and deployment
