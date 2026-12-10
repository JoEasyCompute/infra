#!/usr/bin/env bash
# Verify package selection without running installer startup or APT.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
for fn in apt_get_noninteractive legacy_nvidia_package_removals prepare_nvidia_driver_transition select_driver_version install_nvidia_stack; do
    eval "$(awk -v name="$fn" '$0 == name "() {" {copy=1} copy {print} copy && /^}$/ {exit}' "${ROOT_DIR}/install/base-install.sh")"
done
info() { :; }; section() { :; }; success() { :; }; warn() { :; }
error() { echo "$*" >&2; exit 1; }
check_nvidia_reboot() { :; }
KEYRING_CALLED=false
install_cuda_keyring() { KEYRING_CALLED=true; }
CUDA_TOOLKIT_VERSION=13-4 CUDA_DISPLAY_VERSION=13.4 CUDA_CUDNN_SUFFIX=13-4
MOCK_INSTALLED_NVIDIA=$'installed libnvidia-cfg1-580:amd64 580.178.04-1ubuntu1\ninstalled libnvidia-compute-580 580.178.04-1ubuntu1\nunpacked nvidia-dkms-580-open 580.178.04-1ubuntu1\nunpacked nvidia-kernel-common-580 580.173.02-1ubuntu1\nconfig-files nvidia-dkms-575-open 575.1\ninstalled unrelated-package 1'
dpkg-query() { printf '%s\n' "$MOCK_INSTALLED_NVIDIA"; }
apt-cache() {
    if [[ $* == 'madison cudnn9-cuda-13-4' ]]; then
        echo 'cudnn9-cuda-13-4 | 9.27.0.42-1 | repo'; return
    fi
    printf '%s\n' 'libnvidia-compute | 620.70.06-1ubuntu1 | repo' 'libnvidia-compute | 615.71.09-1ubuntu1 | repo' 'libnvidia-compute | 615.71.09-2ubuntu1 | repo' 'libnvidia-compute | 595.91.07-1ubuntu1 | repo'
}
PIN_INSTALLED=false
APT_CALLS=''
sudo() {
    APT_CALLS+="$*"$'\n'
    printf 'APT %s\n' "$*"
    if [[ $1 == dpkg ]]; then
        echo 'FAIL: dpkg removal before APT has resolved the transaction' >&2
        return 1
    fi
    # Ubuntu CUDA 11.5 packages require a CUDA/NVML provider throughout the transition.
    if [[ "$*" == *'libnvidia-compute-580-'* && "$*" != *"libnvidia-compute=${DRIVER_VERSION}."* ]]; then
        echo 'FAIL: removing the 580 compute provider without its replacement' >&2
        return 1
    fi
    if [[ "$*" == *cuda-toolkit* && "${DRIVER_VERSION}" == 595 && "$PIN_INSTALLED" != true ]]; then
        echo 'FAIL: 595 dependencies resolved before branch pin was installed' >&2
        return 1
    fi
    if [[ "$*" == *"apt-get install -V -y nvidia-driver-pinning-${DRIVER_VERSION}"* ]]; then
        PIN_INSTALLED=true
    fi
}
SKIP_GPU_STACK=true
DRIVER_VERSION=bogus
GPU_STACK_INSTALLED_EARLY=false
KEYRING_CALLED=false
prepare_nvidia_driver_transition >/dev/null
[[ $KEYRING_CALLED == false && $GPU_STACK_INSTALLED_EARLY == false ]] || { echo 'FAIL: --no-gpu-stack triggered driver transition'; exit 1; }
SKIP_GPU_STACK=false
DRIVER_VERSION=615
GPU_STACK_INSTALLED_EARLY=false
KEYRING_CALLED=false
prepare_nvidia_driver_transition >/dev/null
[[ $KEYRING_CALLED == true && $GPU_STACK_INSTALLED_EARLY == true ]] || { echo 'FAIL: driver transition skipped before bootstrap'; exit 1; }
[[ $APT_CALLS == *'--simulate install cuda-toolkit'*'install -V -y cuda-toolkit'*'DPkg::Pre-Invoke::=dpkg --remove --force-depends libnvidia-cfg1-580:amd64'* ]] || { echo 'FAIL: cfg1 replacement order'; exit 1; }
output=$(install_nvidia_stack)
[[ $output == *'libnvidia-compute=615.71.09-2ubuntu1'* && $output == *'nvidia-dkms-open=615.71.09-2ubuntu1'* ]] || { echo 'FAIL: modern driver package names/version'; exit 1; }
[[ $output == *'libnvidia-compute-580-'* && $output == *'nvidia-dkms-580-open-'* && $output == *'nvidia-kernel-common-580-'* ]] || { echo 'FAIL: old driver packages not removed in apt transactions'; exit 1; }
[[ $output == *'nvidia-driver-pinning-615'* && $output != *'nvidia-utils-615'* ]]
[[ $output == *'cuda-toolkit-13-4'* && $output == *'cudnn9-cuda-13-4'* ]]
DRIVER_VERSION='' NON_INTERACTIVE=false BOLD='' NC=''
read() { driver_choice=4; }
select_driver_version >/dev/null
unset -f read
[[ $DRIVER_VERSION == 620 ]] || { echo 'FAIL: latest interactive driver is not 620'; exit 1; }
DRIVER_VERSION=620
select_driver_version >/dev/null
output=$(install_nvidia_stack)
[[ $output == *'nvidia-driver-pinning-620'* && $output == *'libnvidia-compute=620.70.06-1ubuntu1'* && $output == *'nvidia-dkms-open=620.70.06-1ubuntu1'* ]] || { echo 'FAIL: 620 driver selection'; exit 1; }
for package in cudnn9-cuda-13-4 libcudnn9-static-cuda-13 libcudnn9-dev-cuda-13 libcudnn9-cuda-13 libcudnn9-headers-cuda-13; do
    [[ $output == *"${package}=9.27.0.42-1"* ]] || { echo "FAIL: matching cuDNN version missing for $package"; exit 1; }
done
DRIVER_VERSION=595
PIN_INSTALLED=false
output=$(install_nvidia_stack)
[[ $output == *'libnvidia-compute=595.91.07-1ubuntu1'* && $output != *'=615.'* ]]
DRIVER_VERSION=580
output=$(install_nvidia_stack)
[[ $output == *'libnvidia-compute-580'* && $output == *'nvidia-dkms-580-open'* && $output == *'nvidia-utils-580'* ]]
# A failed stack simulation may leave the pin installed, but must not install drivers.
DRIVER_VERSION=595
sudo() {
    printf 'APT %s\n' "$*"
    if [[ "$*" == *--simulate* && "$*" == *cuda-toolkit* ]]; then return 1; fi
    if [[ "$*" != *--simulate* && "$*" == *cuda-toolkit* ]]; then
        echo 'DRIVER INSTALL CALLED'
    fi
}
if output=$(install_nvidia_stack 2>&1); then echo 'FAIL: unresolved stack accepted'; exit 1; fi
[[ $output == *'apt-get install -V -y nvidia-driver-pinning-595'* ]]
[[ $output != *'DRIVER INSTALL CALLED'* && $output != *'dpkg --remove'* ]]
# Repair an interrupted transition and inventory the restored cfg1 before pinning.
sudo() {
    printf 'APT %s\n' "$*"
    case "$*" in
        *'apt-get check '*) return 1 ;;
        *'apt-get --no-remove --fix-broken install -y'*) MOCK_INSTALLED_NVIDIA+=$'\ninstalled libnvidia-cfg1-580:amd64 580.1' ;;
    esac
}
MOCK_INSTALLED_NVIDIA='installed libnvidia-compute-580 580.1'
output=$(install_nvidia_stack)
[[ $output == *'--simulate --no-remove --fix-broken install'*'--no-remove --fix-broken install -y'*'nvidia-driver-pinning-595'*'DPkg::Pre-Invoke::=dpkg --remove --force-depends libnvidia-cfg1-580:amd64'* ]]
DRIVER_VERSION=615
apt-cache() {
    if [[ $* == 'madison cudnn9-cuda-13-4' ]]; then
        echo 'cudnn9-cuda-13-4 | 9.27.0.42-1 | repo'
    fi
}
if output=$(install_nvidia_stack 2>&1); then echo 'FAIL: missing branch accepted'; exit 1; fi
[[ $output != *'APT '* ]]
apt-cache() { :; }
if output=$(install_nvidia_stack 2>&1); then echo 'FAIL: missing cuDNN accepted'; exit 1; fi
[[ $output != *'APT '* ]]
echo 'NVIDIA package selection checks passed'
