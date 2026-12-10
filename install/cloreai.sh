#!/usr/bin/env bash
set -euo pipefail

sudo add-apt-repository -y ppa:graphics-drivers/ppa
sudo apt-get update
sudo apt-get install -y git apt-transport-https ca-certificates curl software-properties-common cmake build-essential dkms alsa-utils gcc-12 g++-12 gnupg lsb-release ipmitool jq pciutils iproute2 util-linux dmidecode lshw coreutils chrony bpytop
sudo systemctl enable chrony --now
sudo apt-get install -y python3 python3-pip python3-venv

# install gcc and g++ alternatives to enable nvidia driver installation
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

tmp_keyring="$(mktemp --suffix=.deb)"
trap 'rm -f "$tmp_keyring"' EXIT
curl -fsSL https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64/cuda-keyring_1.1-1_all.deb -o "$tmp_keyring"
sudo dpkg -i "$tmp_keyring"
sudo apt-get update && sudo apt-get upgrade -y
sudo apt-get -V -y install cuda-toolkit-12-9 libnvidia-compute-580 nvidia-dkms-580-open nvidia-utils-580 cudnn9-cuda-12
sudo apt-get -V -y install nvtop

export PATH="/usr/local/cuda-12.9/bin:/usr/local/cuda/bin:${PATH}"
if [[ -d gpu-burn/.git ]]; then
    git -C gpu-burn pull --ff-only
elif [[ ! -e gpu-burn ]]; then
    git clone https://github.com/wilicc/gpu-burn.git
fi
# git clone https://github.com/jjziets/pytorch-benchmark-volta.git
(cd gpu-burn && make)

# enable sudo without password for user ezc (validated via visudo without truncating existing entries)
sudo install -d -m 0750 /etc/sudoers.d
sudoers_file="/etc/sudoers.d/ezc"
sudoers_entry="ezc ALL=(ALL) NOPASSWD:ALL"
if ! sudo test -f "$sudoers_file" || ! sudo grep -Fxq "$sudoers_entry" "$sudoers_file"; then
    tmp_sudoers="$(mktemp)"
    if sudo test -f "$sudoers_file"; then
        sudo cat "$sudoers_file" > "$tmp_sudoers"
        if [[ -s "$tmp_sudoers" && "$(tail -c 1 "$tmp_sudoers" | wc -l)" -eq 0 ]]; then
            printf '\n' >> "$tmp_sudoers"
        fi
    fi
    printf '%s\n' "$sudoers_entry" >> "$tmp_sudoers"
    if ! sudo visudo -cf "$tmp_sudoers"; then
        rm -f "$tmp_sudoers"
        echo "Failed to validate sudoers entry" >&2
        exit 1
    fi
    sudo install -m 0440 "$tmp_sudoers" "$sudoers_file"
    rm -f "$tmp_sudoers"
fi

sudo tee /usr/local/sbin/nvidia-runtime-policy.sh > /dev/null <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

NVIDIA_SMI="/usr/bin/nvidia-smi"
POWER_LIMIT="540"
WAIT_SECONDS=300
POLL_INTERVAL=2

for ((elapsed=0; elapsed<WAIT_SECONDS; elapsed+=POLL_INTERVAL)); do
  if [[ -e /dev/nvidiactl ]] && "$NVIDIA_SMI" -L >/dev/null 2>&1; then
    break
  fi
  sleep "$POLL_INTERVAL"
done

if ! [[ -e /dev/nvidiactl ]] || ! "$NVIDIA_SMI" -L >/dev/null 2>&1; then
  echo "[ERROR] NVIDIA devices were not ready within ${WAIT_SECONDS}s; power limit not applied." >&2
  exit 1
fi

"$NVIDIA_SMI" -pm 1
"$NVIDIA_SMI" -pl "$POWER_LIMIT"
EOF
sudo chmod 0755 /usr/local/sbin/nvidia-runtime-policy.sh

sudo tee /etc/systemd/system/nvidia-runtime-policy.service > /dev/null <<'EOF'
[Unit]
Description=NVIDIA runtime policy (persistence + power cap)
After=systemd-udev-settle.service
Wants=systemd-udev-settle.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/nvidia-runtime-policy.sh
TimeoutStartSec=360
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable nvidia-runtime-policy.service
if [[ -e /dev/nvidiactl ]]; then
    sudo systemctl restart nvidia-runtime-policy.service
else
    echo "[INFO] /dev/nvidiactl not present yet; reboot to load the NVIDIA driver and apply nvidia-runtime-policy.service automatically."
fi
