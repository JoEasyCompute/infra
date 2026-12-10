#!/usr/bin/env bash
# RunPod Ubuntu 22.04.5 installation procedure (two-stage around HWE kernel reboot)
# Usage:
#   bash "install/runpod install.sh"           # Stage 1: repos, keyring, HWE kernel
#   bash "install/runpod install.sh" --stage2  # Stage 2 (after reboot): GCC 12, driver, provision
set -euo pipefail

STAGE="stage1"
case "${1:-}" in
    ""|--stage1) STAGE="stage1" ;;
    --stage2)    STAGE="stage2" ;;
    -h|--help)
        echo "Usage: bash \"$0\" [--stage1|--stage2]"
        exit 0
        ;;
    *)
        echo "[ERROR] Unknown argument: $1" >&2
        echo "Usage: bash \"$0\" [--stage1|--stage2]" >&2
        exit 1
        ;;
esac

if [[ "$STAGE" == "stage1" ]]; then
    sudo add-apt-repository -y ppa:graphics-drivers/ppa
    sudo apt-get update
    sudo apt-get install -y git apt-transport-https ca-certificates curl software-properties-common cmake build-essential dkms

    # remove old nvidia drivers if any
    # sudo apt-get purge -y '^nvidia.*' '^libnvidia.*' '^cuda.*'
    # sudo apt-get autoremove -y
    # sudo apt-get autoclean

    # install nvidia keyring
    tmp_keyring="$(mktemp --suffix=.deb)"
    trap 'rm -f "$tmp_keyring"' EXIT
    curl -fsSL https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64/cuda-keyring_1.1-1_all.deb -o "$tmp_keyring"
    sudo dpkg -i "$tmp_keyring"
    sudo apt-get update

    # install kernel 6.8 (HWE)
    sudo apt-get install -y --install-recommends linux-generic-hwe-22.04

    echo "[INFO] Stage 1 complete. Reboot into the new HWE kernel, then re-run with --stage2:"
    echo "       sudo reboot"
    echo "       bash \"$0\" --stage2"
    exit 0
fi

# Stage 2 (post-reboot)
sudo apt-get update
sudo apt-get install -y gcc-12 g++-12
if [[ -x /usr/bin/gcc-11 ]]; then
    sudo update-alternatives --install /usr/bin/gcc gcc /usr/bin/gcc-11 11
fi
if [[ -x /usr/bin/g++-11 ]]; then
    sudo update-alternatives --install /usr/bin/g++ g++ /usr/bin/g++-11 11
fi
sudo update-alternatives --install /usr/bin/gcc gcc /usr/bin/gcc-12 12
sudo update-alternatives --install /usr/bin/g++ g++ /usr/bin/g++-12 12

sudo update-alternatives --set gcc /usr/bin/gcc-12
sudo update-alternatives --set g++ /usr/bin/g++-12

# install nvidia driver 575
# sudo apt-get -V -y install nvidia-driver-580-open nvidia-dkms-580-open nvidia-utils-580
sudo apt-get -V -y install libnvidia-compute-575 nvidia-dkms-575-open nvidia-utils-575
# sudo apt-get -V -y install libnvidia-compute-580 nvidia-dkms-580-open nvidia-utils-580

# update all packages
sudo apt-get update && sudo apt-get upgrade -y
if [[ ! -d infra ]]; then
    git clone https://github.com/joeasycompute/infra.git
fi
sudo bash infra/install/provision.sh --runpod-storage-layout

echo "[INFO] Stage 2 complete. Reboot when ready to verify the NVIDIA driver and RunPod storage layout."

# For shrinking an oversized root LV or converting a loop-image layout to RunPod
# docker-lv, NEVER run online resize2fs/lvreduce. Boot an independent rescue OS
# and use:
#   sudo bash install/runpod-storage-rescue-convert.sh --root-lv /dev/VG/ubuntu-lv --check
#   sudo bash install/runpod-storage-rescue-convert.sh --root-lv /dev/VG/ubuntu-lv --backup-dir /mnt/ext --apply
