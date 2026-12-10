#!/bin/bash
# =============================================================================
# fulltest.sh — Multi-GPU test suite
# Supports: RTX 4090/5090, A4000, A100, H100 on Ubuntu 22.04/24.04
# Usage:  ./fulltest.sh [test...] [-test...] [--burn-duration <s>] [--node-stress-minutes <m>] [--clean] [--list] [--help]
#   Tests: preflight, ecc, pcie, clocks, nccl, cuda-samples, nvbandwidth,
#          dcgm, pytorch, code, memtest, stress, node-stress,
#          post-stress-recovery, gpu-policy, pcie-errors, memory-health,
#          fabric-health, numerics, load-cycles, nccl-extended
#   If no tests specified, DEFAULT_TESTS runs; deep diagnostics remain opt-in.
# =============================================================================

set -o pipefail

# ─────────────────────────────────────────────────────────────────────────────
# Constants and globals
# ─────────────────────────────────────────────────────────────────────────────

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly BUILD_DIR="$SCRIPT_DIR/build"
readonly LOG_FILE="$SCRIPT_DIR/fulltest_$(date +%Y%m%d_%H%M%S).log"

CLEAN_BUILD=false
BURN_DURATION=300   # seconds; override with --burn-duration <seconds>
NODE_STRESS_MINUTES=5   # minutes; override with --node-stress-minutes <minutes>
FIX_USER=$(id -un 2>/dev/null || true)
[ -n "$FIX_USER" ] || FIX_USER=$(id -u 2>/dev/null || echo unknown)
FIX_GROUP=$(id -gn 2>/dev/null || true)
[ -n "$FIX_GROUP" ] || FIX_GROUP=$(id -g 2>/dev/null || echo unknown)

if [ -e "$BUILD_DIR" ]; then
    if [ ! -w "$BUILD_DIR" ] || [ ! -x "$BUILD_DIR" ]; then
        echo "WARNING: Existing build directory '$BUILD_DIR' is not writable." >&2
        echo "         Rebuilds and clean operations may fail until ownership is fixed." >&2
        echo "         Common fix: sudo chown -R \"$FIX_USER\":\"$FIX_GROUP\" '$BUILD_DIR'" >&2
    fi
else
    build_parent="$(dirname "$BUILD_DIR")"
    if [ ! -w "$build_parent" ] || [ ! -x "$build_parent" ]; then
        echo "WARNING: Build directory parent '$build_parent' is not writable." >&2
        echo "         New clones/builds may fail until ownership is fixed." >&2
        echo "         Common fix: sudo chown -R \"$FIX_USER\":\"$FIX_GROUP\" '$build_parent'" >&2
    fi
fi

mkdir -p "$BUILD_DIR" 2>/dev/null || {
    echo "ERROR: Cannot create build directory: $BUILD_DIR" >&2
    echo "       Check ownership/permissions for: $SCRIPT_DIR" >&2
    echo "       This often happens when a previous run created root-owned artifacts." >&2
    exit 1
}

# Write identification header to log immediately
{
    echo "============================================================"
    echo "  fulltest.sh — GPU Test Suite"
    echo "  Date     : $(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo "  Hostname : $(hostname -f 2>/dev/null || hostname)"
    echo "  IP(s)    : $(hostname -I 2>/dev/null | tr ' ' ',' | sed 's/,$//' || echo 'unknown')"
    echo "  User     : $(whoami)"
    echo "  Script   : $SCRIPT_DIR/fulltest.sh"
    echo "============================================================"
} | tee "$LOG_FILE"

RESULTS_PASS=()
RESULTS_PARTIAL=()
RESULT_PARTIAL_DETAIL=""
RESULTS_FAIL=()
RESULTS_SKIP=()
RESULTS_NOT_RUN=()
RESULTS_REMARK=()

GPU_TARGET=""   # set by --gpu <idx[,idx...]>; empty means all GPUs
SMI_FILTER=""   # set to "-i <idx[,idx...]>" in detect_system when GPU_TARGET is set

# Populated during system detection
NUM_GPUS=""
GPU_NAMES=""
CUDA_VERSION=""
CUDA_MAJOR=""
CUDA_MINOR=""
CUDA_HOME_DIR=""
NVCC_PATH=""
CUDA_ARCH_LIST=""
TORCH_CUDA=""
PIP_EXTRA=""
UBUNTU_MAJOR=""
RESULTS_STRESS_LABEL="Sustained Compute Stress"
GPU_STRESS_BACKEND=""
TEST_WHOLE_NOT_RUN=false
PYTORCH_RUNTIME_WARNED=false
PYTORCH_RUNTIME_READY=false
PYTORCH_RUNTIME_SKIP_REASON=""
PYTORCH_PYTHON=""
PYTORCH_VENV="$BUILD_DIR/pytorch-venv"
TORCHRUN_BIN=""
STRESS_ACTIVITY_START_TS=""
CUDA_CODE_SECONDS="${CUDA_CODE_SECONDS:-15}"
MEMORY_HEALTH_APPLICABLE=false
NVLINK_STATUS_APPLICABLE=false
CUDA_SAMPLE_BIN=""

# ─────────────────────────────────────────────────────────────────────────────
# Utilities
# ─────────────────────────────────────────────────────────────────────────────

log() { echo "$@" | tee -a "$LOG_FILE"; }
# log_run: execute a function, letting it write to stdout (and log via log()/tee calls
# inside it). We do NOT wrap with tee here — test functions handle their own output.
# This prevents double-writing when a function uses log() or explicit tee -a internally.
log_run() { "$@"; return $?; }

# Run a command inside a directory in a subshell — no cd leakage on failure
in_dir() {
    local dir="$1"; shift
    (cd "$dir" && "$@")
}

find_benchmark_python() {
    local candidate

    if [ -n "${INFRA_PYTHON_BENCH:-}" ] && [ -x "${INFRA_PYTHON_BENCH}" ]; then
        if "${INFRA_PYTHON_BENCH}" -c 'import sys; raise SystemExit(0 if sys.version_info[:2] == (3, 11) else 1)' \
            >/dev/null 2>&1; then
            echo "${INFRA_PYTHON_BENCH}"
            return 0
        fi
    fi

    for candidate in \
        /opt/infra/python/*/bin/python3.11 \
        /opt/infra/python/*/bin/python \
        /opt/infra/python/3.11/bin/python \
        /usr/bin/python3.11; do
        if [ -x "${candidate}" ] && "${candidate}" -c 'import sys; raise SystemExit(0 if sys.version_info[:2] == (3, 11) else 1)' \
            >/dev/null 2>&1; then
            echo "${candidate}"
            return 0
        fi
    done

    if command -v python3.11 >/dev/null 2>&1; then
        candidate="$(command -v python3.11)"
        if [ -x "${candidate}" ] && "${candidate}" -c 'import sys; raise SystemExit(0 if sys.version_info[:2] == (3, 11) else 1)' \
            >/dev/null 2>&1; then
            echo "${candidate}"
            return 0
        fi
    fi

    if command -v python3 >/dev/null 2>&1; then
        if python3 -c 'import sys; raise SystemExit(0 if (3, 10) <= sys.version_info[:2] <= (3, 12) else 1)' \
            >/dev/null 2>&1; then
            command -v python3
            return 0
        fi
    fi

    return 1
}

pytorch_venv_matches_python() {
    local py_bin="$1"
    local venv_dir="$2"

    [ -x "${venv_dir}/bin/python" ] || return 1

    "${venv_dir}/bin/python" -c '
import os
import sys

selected = os.path.realpath(sys.argv[1])
base = getattr(sys, "_base_executable", "") or sys.executable
try:
    same_python = os.path.samefile(base, selected)
except OSError:
    same_python = os.path.realpath(base) == selected

supported = (3, 10) <= sys.version_info[:2] <= (3, 12)
raise SystemExit(0 if same_python and supported else 1)
' "${py_bin}" >/dev/null 2>&1
}

ensure_pytorch_venv() {
    local py_bin="$1"
    local venv_dir="$2"

    if [ -x "${venv_dir}/bin/python" ] && ! pytorch_venv_matches_python "$py_bin" "$venv_dir"; then
        log "  Rebuilding PyTorch venv: existing venv was created from a different Python runtime."
        rm -rf "${venv_dir}" || return 1
    fi

    if [ ! -x "${venv_dir}/bin/python" ]; then
        "${py_bin}" -m venv "${venv_dir}" || return 1
    fi

    pytorch_venv_matches_python "$py_bin" "$venv_dir" || {
        log "ERROR: PyTorch venv runtime does not match selected Python: $py_bin"
        return 1
    }

    "${venv_dir}/bin/python" -m pip install --upgrade pip --quiet \
        2>&1 | tee -a "$LOG_FILE" || return 1
}

warn_pytorch_python_runtime() {
    $PYTORCH_RUNTIME_WARNED && return 0

    local py_version py_path benchmark_python=""
    py_version=$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}")' 2>/dev/null || echo "unknown")
    py_path=$(command -v python3 2>/dev/null || echo "python3")
    log "  System python3     : python3 $py_version ($py_path)"

    if benchmark_python=$(find_benchmark_python 2>/dev/null); then
        log "  PyTorch python     : $benchmark_python"
    else
        log "  PyTorch python     : missing (supported Python 3.10-3.12 runtime required)"
    fi

    if python3 -c 'import sys; raise SystemExit(0 if sys.version_info[:2] >= (3, 12) else 1)' 2>/dev/null; then
        if [ -z "${benchmark_python}" ]; then
            log "  NOTE: no benchmark Python 3.11 runtime found; PyTorch helpers will use the supported system python3 fallback if available."
        else
            log "  NOTE: system python3 is 3.12+, but PyTorch helpers will use the runtime above."
        fi
    fi

    PYTORCH_RUNTIME_WARNED=true
}

describe_path_permissions() {
    local path="$1"
    if command -v stat >/dev/null 2>&1; then
        stat -c '%U:%G %A' "$path" 2>/dev/null && return 0
        stat -f '%Su:%Sg %Sp' "$path" 2>/dev/null && return 0
    fi
    ls -ld "$path" 2>/dev/null | awk '{print $1, $3 ":" $4}'
}

log_permission_advice() {
    local path="$1"
    local action="$2"
    local perms=""
    perms=$(describe_path_permissions "$path" 2>/dev/null || true)

    log "ERROR: Cannot ${action} because write permission is missing: $path"
    [ -n "$perms" ] && log "       Current owner/perms: $perms"
    log "       This often happens after a previous build created root-owned artifacts."
    log "       Fix ownership, for example:"
    log "         sudo chown -R $FIX_USER:$FIX_GROUP '$BUILD_DIR'"
    log "       Then rerun the test or clean stale artifacts in the affected tree."
}

require_writable_existing_dir() {
    local dir="$1"
    local action="$2"
    [ ! -e "$dir" ] && return 0
    [ -d "$dir" ] || {
        log "ERROR: Expected a directory for ${action}, but found: $dir"
        return 1
    }
    [ -r "$dir" ] && [ -w "$dir" ] && [ -x "$dir" ] && return 0
    log_permission_advice "$dir" "$action"
    return 1
}

require_writable_parent_dir() {
    local target="$1"
    local action="$2"
    local parent
    parent=$(dirname "$target")
    [ -d "$parent" ] || mkdir -p "$parent" 2>/dev/null || true
    [ -d "$parent" ] || {
        log "ERROR: Parent directory does not exist for ${action}: $parent"
        return 1
    }
    [ -w "$parent" ] && [ -x "$parent" ] && return 0
    log_permission_advice "$parent" "$action"
    return 1
}

ensure_repo_clone_allowed() {
    local repo_dir="$1"
    local label="$2"
    if [ -d "$repo_dir" ]; then
        require_writable_existing_dir "$repo_dir" "reuse/build ${label}" || return 1
    else
        require_writable_parent_dir "$repo_dir" "clone ${label}" || return 1
    fi
}

ensure_repo_rebuild_allowed() {
    local repo_dir="$1"
    local label="$2"
    local build_subdir="${3:-$repo_dir/build}"
    require_writable_existing_dir "$repo_dir" "rebuild ${label}" || return 1
    require_writable_existing_dir "$build_subdir" "rewrite ${label} build directory" || return 1
}

ensure_build_dir_writable() {
    local purpose="$1"
    require_writable_existing_dir "$BUILD_DIR" "$purpose for $BUILD_DIR"
}

ensure_writable_or_parent() {
    local path="$1"
    local action="$2"
    if [ -d "$path" ]; then
        require_writable_existing_dir "$path" "$action" || return 1
    else
        require_writable_parent_dir "$path" "$action" || return 1
    fi
}

# Idempotent apt package install
apt_install() {
    for pkg in "$@"; do
        if ! dpkg -l "$pkg" 2>/dev/null | grep -q "^ii"; then
            log "  apt: installing $pkg"
            sudo apt-get install -y "$pkg" 2>&1 | tee -a "$LOG_FILE"
        fi
    done
}

ensure_cmake() {
    command -v cmake &>/dev/null && return 0
    log "  cmake not found — installing..."
    if command -v apt-get &>/dev/null; then
        apt_install cmake
    elif command -v dnf &>/dev/null; then
        sudo dnf install -y cmake
    else
        log "ERROR: Cannot install cmake — unknown package manager."
        return 1
    fi
}

# cmake_build <src_dir> <binary_name>
# Out-of-source build; patches sm_110 out of cuda-samples CMakeLists first.
cmake_build() {
    local src="$1" bin="$2"

    [ -f "$src/build/$bin" ] && { log "  Already built: $bin"; return 0; }
    ensure_cmake || return 1
    ensure_repo_rebuild_allowed "$src" "$bin" "$src/build" || return 1

    log "  Building $bin..."

    # sm_110 was removed from CUDA 12.9 but hardcoded in cuda-samples CMakeLists
    find "$src" -name "CMakeLists.txt" -exec grep -l 'set(CMAKE_CUDA_ARCHITECTURES' {} \; \
    | while read -r f; do
        sed -i 's/\b110\b//g; s/  */ /g' "$f"
    done

    local archs_cmake
    archs_cmake=$(echo "$CUDA_ARCH_LIST" | tr ' ' ';')

    in_dir "$src" bash -c "
        set -euo pipefail
        rm -rf build && mkdir build && cd build
        cmake .. \
            -DCMAKE_CUDA_COMPILER='$NVCC_PATH' \
            -DCMAKE_CUDA_ARCHITECTURES='$archs_cmake'
        make -j$(nproc)
    " 2>&1 | tee -a "$LOG_FILE"
}

find_binary() {
    find "$1" -type f -name "$2" ! -name "*.cmake" ! -name "*.cpp" 2>/dev/null | head -1
}

find_cuda_sample_source() {
    local sample_name="$1"
    local root candidate

    for candidate in \
        "$BUILD_DIR/cuda-samples/cpp/1_Utilities/${sample_name}" \
        "$BUILD_DIR/cuda-samples/cpp/0_Introduction/${sample_name}" \
        "$BUILD_DIR/cuda-samples/Samples/1_Utilities/${sample_name}" \
        "$BUILD_DIR/cuda-samples/Samples/0_Introduction/${sample_name}"
    do
        if [ -d "$candidate" ]; then
            echo "$candidate"
            return 0
        fi
    done

    for root in "$BUILD_DIR/cuda-samples/cpp" "$BUILD_DIR/cuda-samples/Samples"; do
        [ -d "$root" ] || continue
        candidate=$(find "$root" -maxdepth 6 -type d -name "$sample_name" 2>/dev/null | head -1)
        if [ -n "$candidate" ]; then
            echo "$candidate"
            return 0
        fi
    done

    return 1
}

prepare_cuda_sample_binary() {
    local sample_name="$1"
    local source_dir

    CUDA_SAMPLE_BIN=""
    ensure_repo_clone_allowed "$BUILD_DIR/cuda-samples" "cuda-samples" || return 1
    [ -d "$BUILD_DIR/cuda-samples" ] || \
        git clone https://github.com/NVIDIA/cuda-samples.git "$BUILD_DIR/cuda-samples" || return 1

    source_dir=$(find_cuda_sample_source "$sample_name")
    [ -n "$source_dir" ] || return 1

    CUDA_SAMPLE_BIN=$(find_binary "$BUILD_DIR/cuda-samples" "$sample_name")
    if [ -z "$CUDA_SAMPLE_BIN" ]; then
        cmake_build "$source_dir" "$sample_name" || return 1
        CUDA_SAMPLE_BIN=$(find_binary "$BUILD_DIR/cuda-samples" "$sample_name")
    fi

    [ -n "$CUDA_SAMPLE_BIN" ] && [ -x "$CUDA_SAMPLE_BIN" ]
}

scoped_gpu_inventory() {
    nvidia-smi $SMI_FILTER --query-gpu=index,name --format=csv,noheader 2>/dev/null \
        | tr -d '\r'
}

capture_pcie_replay_snapshot() {
    local output_file="$1"
    local replay_lines
    local found=false

    : > "$output_file"
    if ! replay_lines=$(nvidia-smi $SMI_FILTER \
        --query-gpu=index,pcie.replay_counter \
        --format=csv,noheader,nounits 2>&1); then
            log "  NOTE: PCIe replay query unavailable: $replay_lines"
        return 2
    fi

    local gpu_idx replay_counter
    while IFS=, read -r gpu_idx replay_counter; do
        gpu_idx=$(echo "$gpu_idx" | xargs)
        replay_counter=$(echo "$replay_counter" | xargs)
        if [[ "$gpu_idx" =~ ^[0-9]+$ ]] && [[ "$replay_counter" =~ ^[0-9]+$ ]]; then
            echo "gpu=$gpu_idx|pcie.replay_counter=$replay_counter" >> "$output_file"
            found=true
        else
            log "  NOTE: PCIe replay counter unavailable or invalid: $gpu_idx, $replay_counter"
            return 2
        fi
    done <<< "$replay_lines"

    $found || return 2
}

capture_pcie_aer_snapshot() {
    local output_file="$1"
    local bus_lines gpu_idx bus_id bdf path kind total value found=false
    : > "$output_file"
    bus_lines=$(nvidia-smi $SMI_FILTER --query-gpu=index,pci.bus_id --format=csv,noheader 2>/dev/null) || return 2
    while IFS=, read -r gpu_idx bus_id; do
        gpu_idx=$(echo "$gpu_idx" | xargs)
        bus_id=$(echo "$bus_id" | xargs | tr 'A-F' 'a-f')
        bdf=$(printf '%s\n' "$bus_id" | sed -E 's/^0*([0-9a-f]{4}:)/\1/')
        path="/sys/bus/pci/devices/${bdf}"
        for kind in aer_dev_correctable aer_dev_nonfatal aer_dev_fatal; do
            [ -r "$path/$kind" ] || continue
            total=$(awk '
                /^TOTAL_ERR_/ { total = $NF; has_total = 1; next }
                { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+$/) sum += $i }
                END { print (has_total ? total + 0 : sum + 0) }
            ' "$path/$kind")
            value="${total:-0}"
            echo "gpu=$gpu_idx|$kind=$value" >> "$output_file"
            found=true
        done
    done <<< "$bus_lines"
    $found || return 2
}

scan_pcie_kernel_errors() {
    local kernel_log=""

    if grep -Fqw 'pci=noaer' /proc/cmdline 2>/dev/null; then
        record_remark "PCIe Error Delta: pci=noaer limits native AER reporting; firmware-reported errors may still appear in the journal."
        log "  NOTE: pci=noaer is active; kernel AER events may not be available."
    fi

    if ! command -v journalctl >/dev/null 2>&1; then
        record_remark "PCIe Error Delta: bounded kernel log scan unavailable (journalctl missing)."
        log "  NOTE: Bounded kernel log scan unavailable (journalctl missing)."
        return 2
    fi
    # Include all events since the current boot, excluding previous boots.
    if ! kernel_log=$(journalctl -k -b 0 --no-pager 2>/dev/null); then
        record_remark "PCIe Error Delta: bounded kernel log scan unavailable (journal access failed)."
        log "  NOTE: Bounded kernel log scan unavailable (journal access failed)."
        return 2
    fi

    local fatal_lines
    fatal_lines=$(echo "$kernel_log" \
        | grep -Ei 'PCIe Bus Error.*severity=(Uncorrected|Fatal)|AER:.*(Uncorrected|Fatal)|AER:.*(Physical Layer|Receiver Error)|Hardware Error.*PCIe|DPC:.*containment|uncorrectable.*PCIe|fatal.*PCIe' \
        | tail -40 || true)
    if [ -n "$fatal_lines" ]; then
        log "  ERROR: Current-boot kernel log contains matching PCIe/AER hardware errors:"
        log "$fatal_lines"
        return 1
    fi

    log "  No matching PCIe/AER hardware errors found in the available current-boot kernel log."
}

capture_nvlink_error_snapshot() {
    local output_file="$1"
    local tmp_dir="$2"
    local found=false
    local gpu_idx gpu_name report_file

    : > "$output_file"
    while IFS=, read -r gpu_idx gpu_name; do
        gpu_idx=$(echo "$gpu_idx" | xargs)
        [ -n "$gpu_idx" ] || continue
        report_file="$tmp_dir/nvlink-errors-gpu-${gpu_idx}.txt"
        if dcgmi nvlink -e -g "$gpu_idx" > "$report_file" 2>/dev/null; then
            extract_nvlink_error_metrics "$gpu_idx" "$report_file" >> "$output_file"
        fi
    done < <(scoped_gpu_inventory)

    [ -s "$output_file" ] && found=true
    $found
}

# decode_throttle <hex_bitmask>
# Translates nvidia-smi clocks_throttle_reasons.active hex bitmask into
# human-readable labels, returning only the bits that represent real problems.
#
# Bitmask reference (NVML nvmlClocksThrottleReason*):
#   0x001  gpu_idle                  — normal idle clock-down, ignore
#   0x002  applications_clocks       — app clock setting, ignore
#   0x004  sw_power_cap              — driver idle power saving, ignore
#   0x008  hw_slowdown               — REAL: HW thermal or power event
#   0x010  sync_boost                — normal multi-GPU sync, ignore
#   0x020  sw_thermal_slowdown       — REAL: SW thermal limit hit
#   0x040  hw_thermal_slowdown       — REAL: HW thermal limit hit
#   0x080  hw_power_brake_slowdown   — REAL: external power brake signal
#   0x100  display_clocks            — normal display setting, ignore
#
# Prints "Not Active" if no problem bits set, or a comma-separated list of
# problem names. Exits 1 if any problem bits are set.
decode_throttle() {
    local raw="$1"
    # Strip leading 0x and parse as hex
    local val
    val=$(printf '%d' "$raw" 2>/dev/null) || { echo "unknown"; return 0; }

    local problems=()
    (( val & 0x008 )) && problems+=("HW_Slowdown")
    (( val & 0x020 )) && problems+=("SW_Thermal")
    (( val & 0x040 )) && problems+=("HW_Thermal")
    (( val & 0x080 )) && problems+=("HW_PowerBrake")

    if [ "${#problems[@]}" -eq 0 ]; then
        echo "Not Active"
        return 0
    else
        local IFS=','
        echo "${problems[*]}"
        return 1
    fi
}

compare_metric_snapshots() {
    local before_file="$1"
    local after_file="$2"

    awk '
function split_metric(line, values,    pos) {
    pos = match(line, /=[^=]*$/)
    if (!pos) {
        return 0
    }
    values["key"] = substr(line, 1, pos - 1)
    values["value"] = substr(line, pos + 1)
    return values["value"] ~ /^[-+]?[0-9]+([.][0-9]+)?([eE][-+]?[0-9]+)?$/
}
NR == FNR {
    delete metric
    if (split_metric($0, metric)) {
        before[metric["key"]] = metric["value"]
    }
    next
}
{
    delete metric
    if (!split_metric($0, metric) || !(metric["key"] in before)) {
        next
    }
    if ((metric["value"] + 0) > (before[metric["key"]] + 0)) {
        printf "%s: %s -> %s\n", metric["key"], before[metric["key"]], metric["value"]
        increased = 1
    }
}
END {
    exit increased ? 1 : 0
}
' "$before_file" "$after_file"
}

extract_memory_health_metrics() {
    local report_file="$1"

    awk '
function trim(value) {
    sub(/^[[:space:]]+/, "", value)
    sub(/[[:space:]]+$/, "", value)
    return value
}
function emit(key, line,    pos, value) {
    pos = index(line, ":")
    if (!pos) {
        return
    }
    value = trim(substr(line, pos + 1))
    sub(/[[:space:]].*$/, "", value)
    print key "=" value
}
{
    line = $0
    text = trim(line)

    if (text == "ECC Errors") {
        section = "ecc"
        scope = ""
        bit = ""
        next
    }
    if (text == "Retired Pages") {
        section = "retired"
        next
    }
    if (text == "Remapped Rows" || text == "Row Remapper") {
        section = "remapped"
        histogram = 0
        next
    }

    if (section == "ecc") {
        if (text == "Volatile") {
            scope = "volatile"
            next
        }
        if (text == "Aggregate") {
            scope = "aggregate"
            next
        }
        if (text == "Single Bit") {
            bit = "corrected"
            next
        }
        if (text == "Double Bit") {
            bit = "uncorrected"
            next
        }
        if (text ~ /^(SRAM|DRAM)[[:space:]]+(Correctable|Uncorrectable)/) {
            label = text
            sub(/[[:space:]]*:.*/, "", label)
            label = tolower(label)
            gsub(/[^a-z0-9]+/, "_", label)
            emit("ecc_" (scope == "" ? "current" : scope) "_" label, line)
            next
        }
        if (text ~ /^(Channel Repair Pending|TPC Repair Pending)[[:space:]]*:/) {
            label = tolower(text)
            sub(/[[:space:]]*:.*/, "", label)
            gsub(/[^a-z0-9]+/, "_", label)
            emit(label, line)
            next
        }
        if (text ~ /^Unrepairable Memory[[:space:]]*:/) {
            emit("unrepairable_memory", line)
            next
        }
        if (text ~ /^Total[[:space:]]*:/ && scope != "" && bit != "") {
            emit("ecc_" scope "_" bit, line)
        }
        next
    }

    if (section == "retired") {
        if (text ~ /^Single Bit ECC[[:space:]]*:/) {
            emit("retired_corrected", line)
        } else if (text ~ /^Double Bit ECC[[:space:]]*:/) {
            emit("retired_uncorrected", line)
        } else if (text ~ /^(Pending|Pending Page Blacklist)[[:space:]]*:/) {
            emit("retired_pending", line)
        }
        next
    }

    if (section == "remapped") {
        if (text == "Bank Remap Availability Histogram") {
            histogram = 1
            next
        }
        if (histogram && text ~ /^None[[:space:]]*:/) {
            emit("remap_none_banks", line)
        } else if (text ~ /^Correctable Error[[:space:]]*:/) {
            emit("remap_corrected", line)
        } else if (text ~ /^Uncorrectable Error[[:space:]]*:/) {
            emit("remap_uncorrected", line)
        } else if (text ~ /^Pending[[:space:]]*:/) {
            emit("remap_pending", line)
        } else if (text ~ /^Remapping Failure Occurred[[:space:]]*:/) {
            emit("remap_failure", line)
        }
    }
}
' "$report_file"
}

assess_memory_health_report() {
    local gpu_idx="$1"
    local gpu_name="$2"
    local report_file="$3"
    local rc=0
    local report_applicable=false
    local key value
    local -a historical=()

    while IFS='=' read -r key value; do
        [ -n "$key" ] || continue
        case "$value" in
            N/A|"[N/A]"|"") continue ;;
        esac
        MEMORY_HEALTH_APPLICABLE=true
        report_applicable=true

        case "$key" in
            ecc_volatile_uncorrected|ecc_aggregate_uncorrected|ecc_*_uncorrectable*)
                if [ "$value" -gt 0 ] 2>/dev/null; then
                    log "  ERROR: GPU $gpu_idx ($gpu_name): $key=$value"
                    rc=1
                fi
                ;;
            retired_pending|remap_pending|remap_failure|channel_repair_pending|tpc_repair_pending|unrepairable_memory)
                if [ "$value" = "Yes" ]; then
                    log "  ERROR: GPU $gpu_idx ($gpu_name): $key=$value"
                    rc=1
                fi
                ;;
            remap_uncorrected|remap_none_banks)
                if [ "$value" -gt 0 ] 2>/dev/null; then
                    log "  ERROR: GPU $gpu_idx ($gpu_name): $key=$value"
                    rc=1
                fi
                ;;
            ecc_volatile_corrected|ecc_aggregate_corrected|ecc_*_correctable|retired_corrected|retired_uncorrected|remap_corrected)
                if [ "$value" -gt 0 ] 2>/dev/null; then
                    historical+=("$key=$value")
                fi
                ;;
        esac
    done < <(extract_memory_health_metrics "$report_file")

    if [ "${#historical[@]}" -gt 0 ]; then
        local historical_text="${historical[*]}"
        log "  WARN: GPU $gpu_idx ($gpu_name): historical memory events: $historical_text"
        record_remark "Memory Health: GPU $gpu_idx ($gpu_name) historical events — $historical_text"
    elif [ "$report_applicable" = true ] && [ "$rc" -eq 0 ]; then
        log "  GPU $gpu_idx ($gpu_name): memory health counters clean"
    fi

    return "$rc"
}

assess_nvlink_status() {
    local status_file="$1"
    local states
    local rc=0

    NVLINK_STATUS_APPLICABLE=false
    states=$(awk '
        /^[[:space:]]*[Kk]ey[[:space:]]*:/ { next }
        {
            pos = index($0, ":")
            if (!pos) next
            rest = substr($0, pos + 1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", rest)
            if (rest ~ /^[UDX_][UDX_[:space:]]*$/) {
                gsub(/[[:space:]]+/, "", rest)
                print rest
            }
        }
    ' "$status_file")
    [ -n "$states" ] || return 0

    if echo "$states" | grep -q '[UDX]'; then
        NVLINK_STATUS_APPLICABLE=true
    fi
    if echo "$states" | grep -q 'D'; then
        log "  ERROR: One or more supported NVLink/NVSwitch ports are down."
        rc=1
    fi
    if echo "$states" | grep -q 'X'; then
        log "  WARN: One or more supported NVLink/NVSwitch ports are disabled; verify platform topology."
        record_remark "Fabric Health: one or more supported NVLink/NVSwitch ports are disabled."
    fi

    return "$rc"
}

extract_nvlink_error_metrics() {
    local gpu_idx="$1"
    local report_file="$2"

    awk -v gpu="$gpu_idx" '
function trim(value) {
    sub(/^[[:space:]]+/, "", value)
    sub(/[[:space:]]+$/, "", value)
    return value
}
{
    line = $0
    text = trim(line)
    if (text ~ /^Link[[:space:]]+[0-9]+/) {
        split(text, parts, /[[:space:]]+/)
        link = parts[2]
        gsub(/[^0-9]/, "", link)
        next
    }

    pos = index(line, ":")
    if (!pos) {
        next
    }
    label = trim(substr(line, 1, pos - 1))
    value = trim(substr(line, pos + 1))
    split(value, value_parts, /[[:space:]]+/)
    value = value_parts[1]
    lower = tolower(label)
    if (lower !~ /(error|ber|discard|integrity|overrun|malformed)/) {
        next
    }
    if (value !~ /^[-+]?[0-9]+([.][0-9]+)?([eE][-+]?[0-9]+)?$/) {
        next
    }

    key = label
    gsub(/[^A-Za-z0-9]+/, "_", key)
    gsub(/^_+|_+$/, "", key)
    printf "gpu=%s|link=%s|%s=%s\n", gpu, (link == "" ? "gpu" : link), key, value
}
' "$report_file"
}

# ─────────────────────────────────────────────────────────────────────────────
# Result tracking
# ─────────────────────────────────────────────────────────────────────────────

run_test() {
    local name="$1"; shift
    RESULT_PARTIAL_DETAIL=""
    TEST_WHOLE_NOT_RUN=false
    log ""
    log "========================================"
    log "Running: $name"
    log "========================================"
    local rc=0
    log_run "$@" || rc=$?
    if [ "$rc" -eq 78 ]; then
        log "[ PARTIAL PASS ] $name — coverage incomplete"
        [ -z "$RESULT_PARTIAL_DETAIL" ] || log "$RESULT_PARTIAL_DETAIL"
        RESULTS_PARTIAL+=("$name — coverage incomplete
$RESULT_PARTIAL_DETAIL")
    elif [ "$rc" -eq 77 ] || { [ "$rc" -eq 0 ] && [ "$TEST_WHOLE_NOT_RUN" = true ]; }; then
        # Test already recorded why it could not run.
        log "[ NOT RUN ] $name"
    elif [ "$rc" -eq 0 ]; then
        log "[ PASS ] $name"
        RESULTS_PASS+=("$name")
    else
        log "[ FAIL ] $name (exit code $rc)"
        RESULTS_FAIL+=("$name")
    fi
}

skip_test() {
    log "========================================"
    log "SKIPPED: $1"
    log "Reason : $2"
    log "========================================"
    RESULTS_SKIP+=("$1 — $2")
}

record_not_run() {
    local name="$1"
    local reason="$2"
    log "  NOT BEING RUN: ${name} — ${reason}"
    RESULTS_NOT_RUN+=("${name} — ${reason}")
}

record_remark() {
    RESULTS_REMARK+=("$1")
}

record_stress_activity_start() {
    [ -n "$STRESS_ACTIVITY_START_TS" ] || STRESS_ACTIVITY_START_TS=$(date +%s)
}

# ─────────────────────────────────────────────────────────────────────────────
# System detection
# ─────────────────────────────────────────────────────────────────────────────

detect_system() {
    log "========================================"
    log "System Detection"
    log "========================================"

    local ubuntu_ver os_id
    ubuntu_ver=$(lsb_release -rs 2>/dev/null || echo "0")
    UBUNTU_MAJOR=$(echo "$ubuntu_ver" | cut -d. -f1)
    os_id=$(lsb_release -is 2>/dev/null || echo "Unknown")
    log "  OS                  : $os_id $ubuntu_ver"

    # Validate --gpu target before anything else
    local total_gpus
    total_gpus=$(nvidia-smi -L 2>/dev/null | grep -c '^GPU' || true)
    if [ -z "$total_gpus" ] || [ "$total_gpus" -eq 0 ]; then
        log "ERROR: No NVIDIA GPUs detected. Aborting."
        exit 1
    fi

    # CUDA numbers GPUs "fastest first" by default; nvidia-smi numbers them by PCI bus.
    # On a mixed node those orders can differ, so --gpu N (and every CUDA tool) would
    # run on a different card from the one nvidia-smi -i N reports and limits.
    export CUDA_DEVICE_ORDER=PCI_BUS_ID

    if [ -n "$GPU_TARGET" ]; then
        # Validate each index in the comma-separated list
        local bad_indices=()
        local gpu_count=0
        local idx
        IFS=',' read -ra indices <<< "$GPU_TARGET"
        for idx in "${indices[@]}"; do
            idx=$(echo "$idx" | xargs)  # trim whitespace
            if ! [[ "$idx" =~ ^[0-9]+$ ]] || [ "$idx" -ge "$total_gpus" ]; then
                bad_indices+=("$idx")
            fi
            gpu_count=$((gpu_count + 1))
        done
        if [ "${#bad_indices[@]}" -gt 0 ]; then
            log "ERROR: --gpu invalid index(es): ${bad_indices[*]}. System has GPUs 0-$((total_gpus - 1))."
            exit 1
        fi
        # Normalise: rebuild as clean comma-separated string (no spaces)
        GPU_TARGET=$(IFS=','; echo "${indices[*]}" | tr -d ' ')
        export CUDA_VISIBLE_DEVICES="$GPU_TARGET"
        NUM_GPUS=$gpu_count
        if [ "$gpu_count" -eq 1 ]; then
            log "  GPU target          : GPU $GPU_TARGET (CUDA_VISIBLE_DEVICES=$GPU_TARGET)"
            log "  NOTE: Single-GPU mode — NCCL/PyTorch run with 1 process."
        else
            log "  GPU target          : GPUs $GPU_TARGET (CUDA_VISIBLE_DEVICES=$GPU_TARGET)"
            log "  NOTE: $gpu_count-GPU subset mode — NCCL/PyTorch run across these $gpu_count GPUs."
        fi
    else
        NUM_GPUS=$total_gpus
    fi
    log "  GPUs in scope       : $NUM_GPUS"

    # nvidia-smi queries — scoped to target GPU if set, otherwise all
    [ -n "$GPU_TARGET" ] && SMI_FILTER="-i $GPU_TARGET" || SMI_FILTER=""

    GPU_NAMES=$(nvidia-smi $SMI_FILTER --query-gpu=name --format=csv,noheader \
        | tr -d '\r' | sort -u | tr '\n' ',' | sed 's/,$//')
    log "  GPU model(s)        : $GPU_NAMES"

    # Find nvcc
    for candidate in "$(command -v nvcc 2>/dev/null)" \
                     /usr/local/cuda/bin/nvcc \
                     /usr/bin/nvcc; do
        [ -x "$candidate" ] && { NVCC_PATH="$candidate"; break; }
    done
    if [ -z "$NVCC_PATH" ]; then
        log "ERROR: nvcc not found. Install CUDA toolkit or add nvcc to PATH."
        exit 1
    fi

    CUDA_HOME_DIR=$(dirname "$(dirname "$NVCC_PATH")")
    CUDA_VERSION=$("$NVCC_PATH" --version | grep -oP 'release \K[0-9]+\.[0-9]+')
    CUDA_MAJOR=$(echo "$CUDA_VERSION" | cut -d. -f1)
    CUDA_MINOR=$(echo "$CUDA_VERSION" | cut -d. -f2)
    log "  nvcc                : $NVCC_PATH"
    log "  CUDA                : $CUDA_VERSION (home: $CUDA_HOME_DIR)"

    # Strip \r — nvidia-smi can emit Windows-style line endings
    CUDA_ARCH_LIST=$(
        nvidia-smi $SMI_FILTER --query-gpu=compute_cap --format=csv,noheader \
        | tr -d '\r' | tr -d '.' | sort -u | tr '\n' ' ' | xargs
    )
    log "  Architecture(s)     : $CUDA_ARCH_LIST"

    # PyTorch wheel suffix
    case "$CUDA_MAJOR" in
        11) TORCH_CUDA="cu118" ;;
        12)
            if   [ "$CUDA_MINOR" -le 1 ]; then TORCH_CUDA="cu121"
            elif [ "$CUDA_MINOR" -le 4 ]; then TORCH_CUDA="cu124"
            else TORCH_CUDA="cu128"
            fi
            ;;
        13)
            # PyTorch publishes cu132 as the latest CUDA 13 wheel family.
            if [ "$CUDA_MINOR" -ge 2 ]; then TORCH_CUDA="cu132"
            else TORCH_CUDA="cu130"
            fi
            ;;
        *)  TORCH_CUDA="cu128" ;;
    esac
    log "  PyTorch wheel       : https://download.pytorch.org/whl/$TORCH_CUDA"

    # pip flag for Ubuntu 24.04+ (PEP 668)
    [ "$UBUNTU_MAJOR" -ge 24 ] 2>/dev/null && PIP_EXTRA="--break-system-packages" || PIP_EXTRA=""

    [ "$NUM_GPUS" -eq 1 ] && log "  NOTE: Single GPU — multi-GPU tests run in single-GPU mode."
    log ""
}

# ─────────────────────────────────────────────────────────────────────────────
# Test: preflight — idle thermal baseline + persistence mode + driver state
# Run first so we have a clean-state snapshot before anything loads the GPUs.
# ─────────────────────────────────────────────────────────────────────────────

test_preflight() {
    local rc=0

    log "--- Persistence mode ---"
    # Persistence mode keeps the driver loaded between jobs, avoiding multi-second
    # cold-start latency. Should be enabled on any multi-GPU production system.
    local gpu_idx persist_mode
    while IFS=, read -r gpu_idx persist_mode; do
        persist_mode=$(echo "$persist_mode" | xargs)
        if [ "$persist_mode" = "Enabled" ]; then
            log "  GPU $gpu_idx: persistence mode Enabled — OK"
        else
            log "  GPU $gpu_idx: persistence mode Disabled — recommend: sudo nvidia-smi -pm 1"
            # Warning only, not a failure — not all environments need it
        fi
    done < <(nvidia-smi $SMI_FILTER \
        --query-gpu=index,persistence_mode \
        --format=csv,noheader | tr -d '\r')

    log ""
    log "--- Idle thermal baseline ---"
    # Snapshot temp, power, clocks, fan at idle before any test loads the GPUs.
    # If a GPU is already throttling here, something is wrong (fan failure, blocked airflow).
    local gpu_name temp power clk_sm clk_mem fan throttle
    local any_hot=false
    printf "  %-4s %-25s %6s %7s %7s %7s %5s  %s\n" \
        "GPU" "Name" "Temp°C" "Power W" "SM MHz" "Mem MHz" "Fan%" "Throttle" \
        | tee -a "$LOG_FILE"
    while IFS=, read -r gpu_idx gpu_name temp power clk_sm clk_mem fan throttle; do
        gpu_name=$(echo "$gpu_name" | xargs)
        temp=$(echo "$temp"     | xargs)
        power=$(echo "$power"   | xargs)
        clk_sm=$(echo "$clk_sm" | xargs)
        clk_mem=$(echo "$clk_mem" | xargs)
        fan=$(echo "$fan"       | xargs)
        throttle=$(echo "$throttle" | xargs)
        # Decode raw hex bitmask — only flag bits that represent real problems
        # (0x4 sw_power_cap at idle is normal clock-down, not a fault)
        local throttle_decoded
        throttle_decoded=$(decode_throttle "$throttle")
        printf "  %-4s %-25s %6s %7s %7s %7s %5s  %s\n" \
            "$gpu_idx" "$gpu_name" "$temp" "$power" "$clk_sm" "$clk_mem" "$fan" "$throttle_decoded" \
            | tee -a "$LOG_FILE"
        # Warn if idle temp is already above 60°C — suggests cooling problem
        local temp_val="${temp//[^0-9]/}"
        if [ -n "$temp_val" ] && [ "$temp_val" -gt 60 ]; then
            log "  WARNING: GPU $gpu_idx idle temp ${temp}°C is high — check cooling"
            any_hot=true
        fi
        # Only flag throttle reasons that indicate real hardware problems
        if [ "$throttle_decoded" != "Not Active" ] && [ "$throttle_decoded" != "unknown" ]; then
            log "  WARNING: GPU $gpu_idx has active throttle at idle: $throttle_decoded"
            rc=1
        fi
    done < <(nvidia-smi $SMI_FILTER \
        --query-gpu=index,name,temperature.gpu,power.draw,clocks.sm,clocks.mem,fan.speed,clocks_throttle_reasons.active \
        --format=csv,noheader | tr -d '\r')

    log ""
    log "--- Driver version ---"
    nvidia-smi $SMI_FILTER --query-gpu=index,driver_version \
        --format=csv,noheader | tr -d '\r' \
        | while IFS=, read -r idx drv; do
            log "  GPU $idx: driver $drv"
          done

    return $rc
}

# ─────────────────────────────────────────────────────────────────────────────
# Test: ecc — ECC error check (DC GPUs only; skip/warn gracefully on GeForce)
# ─────────────────────────────────────────────────────────────────────────────

test_ecc() {
    local rc=0 any_dc=false

    log "  Checking ECC status per GPU..."
    log ""
    printf "  %-4s %-25s %-10s %-12s %s\n" \
        "GPU" "Name" "ECC Mode" "Uncorr.Errs" "Notes" | tee -a "$LOG_FILE"

    local gpu_idx gpu_name ecc_mode uncorr_errs
    while IFS=, read -r gpu_idx gpu_name ecc_mode uncorr_errs; do
        gpu_idx=$(echo "$gpu_idx"     | xargs)
        gpu_name=$(echo "$gpu_name"   | xargs)
        ecc_mode=$(echo "$ecc_mode"   | xargs)
        uncorr_errs=$(echo "$uncorr_errs" | xargs)

        local note=""
        case "$ecc_mode" in
            Enabled)
                any_dc=true
                if [ "$uncorr_errs" = "[N/A]" ] || [ -z "$uncorr_errs" ]; then
                    note="ECC on, no error count available"
                elif [ "$uncorr_errs" -gt 0 ] 2>/dev/null; then
                    note="*** UNCORRECTED ERRORS — replace GPU ***"
                    rc=1
                else
                    note="OK — 0 uncorrected errors"
                fi
                ;;
            Disabled)
                any_dc=true
                note="ECC supported but disabled — enable with: sudo nvidia-smi -e 1 && reboot"
                ;;
            "[N/A]"|"N/A"|"")
                note="ECC not supported (GeForce/consumer GPU — expected)"
                ;;
            *)
                note="Unknown ECC state: $ecc_mode"
                ;;
        esac

        printf "  %-4s %-25s %-10s %-12s %s\n" \
            "$gpu_idx" "$gpu_name" "$ecc_mode" "$uncorr_errs" "$note" \
            | tee -a "$LOG_FILE"
    done < <(nvidia-smi $SMI_FILTER \
        --query-gpu=index,name,ecc.mode.current,ecc.errors.uncorrected.volatile.total \
        --format=csv,noheader | tr -d '\r')

    log ""
    if [ "$any_dc" = false ]; then
        log "  All GPUs are consumer grade — ECC not applicable. (PASS)"
    fi

    return $rc
}

# ─────────────────────────────────────────────────────────────────────────────
# Test: pcie — PCIe link width and generation check
# A GPU silently degraded to x1 or Gen2 passes every other test at low BW.
# ─────────────────────────────────────────────────────────────────────────────

test_pcie() {
    local rc=0

    # PCIe Active State Power Management (ASPM) legitimately drops the link from
    # Gen3/Gen4 down to Gen1 at idle to save power — this is correct behaviour,
    # not a fault. nvidia-smi pcie.link.gen.current is an instantaneous read, so
    # sampling at idle gives a false Gen1 result on any system with ASPM enabled.
    #
    # Strategy: always spin up a brief GPU load first to force all links to full
    # speed, then sample. Width mismatches (x8 vs x16) are hard failures because
    # lane width never power-gates. Gen mismatches are warnings only, because even
    # under load some platforms briefly drop before re-negotiating.

    local aspm_policy managed_boot_policy managed_boot_policy_complete=true boot_arg
    aspm_policy=$(cat /sys/module/pcie_aspm/parameters/policy 2>/dev/null || echo "unknown")
    for boot_arg in pcie_aspm=off pci=noaer pci=realloc=on pcie_aspm.policy=performance nvme_core.default_ps_max_latency_us=0; do
        if ! grep -Fqw "${boot_arg}" /proc/cmdline 2>/dev/null; then
            managed_boot_policy_complete=false
        fi
    done
    log "  PCIe ASPM policy : $aspm_policy"
    managed_boot_policy="pcie_aspm=off=$(grep -Fqw 'pcie_aspm=off' /proc/cmdline 2>/dev/null && echo yes || echo no), pci=noaer=$(grep -Fqw 'pci=noaer' /proc/cmdline 2>/dev/null && echo yes || echo no), pci=realloc=on=$(grep -Fqw 'pci=realloc=on' /proc/cmdline 2>/dev/null && echo yes || echo no), pcie_aspm.policy=performance=$(grep -Fqw 'pcie_aspm.policy=performance' /proc/cmdline 2>/dev/null && echo yes || echo no), nvme_core.default_ps_max_latency_us=0=$(grep -Fqw 'nvme_core.default_ps_max_latency_us=0' /proc/cmdline 2>/dev/null && echo yes || echo no)"
    log "  Managed boot policy: $managed_boot_policy"
    log "  Spinning up GPU load to force links to full speed before sampling..."

    local prepare_rc=0
    prepare_pytorch_runtime || prepare_rc=$?
    if [ "$prepare_rc" -eq 2 ]; then
        log "ERROR: Cannot run PCIe load helper: $PYTORCH_RUNTIME_SKIP_REASON"
        return 1
    fi
    if [ "$prepare_rc" -ne 0 ]; then
        return "$prepare_rc"
    fi

    # Run load on all GPUs for 10 seconds, sample in the middle while it's active
    "$PYTORCH_VENV/bin/python" - << 'PYEOF' &
import torch, time
gpus = list(range(torch.cuda.device_count()))
if not gpus:
    import sys; sys.exit(0)
m = [torch.randn(4096, 4096, device=f"cuda:{g}") for g in gpus]
end = time.time() + 15
while time.time() < end:
    for g, a in enumerate(m):
        with torch.cuda.device(g): torch.mm(a, a)
    for g in gpus: torch.cuda.synchronize(g)
PYEOF
    local load_pid=$!
    sleep 5   # let links negotiate up

    log ""
    log "  PCIe link width and generation per GPU (sampled under load):"
    printf "  %-4s %-25s %8s %8s %8s %8s  %s\n" \
        "GPU" "Name" "CurGen" "MaxGen" "CurWidth" "MaxWidth" "Status" \
        | tee -a "$LOG_FILE"

    local any_gen_warn=false any_width_warn=false any_width_fail=false
    local gpu_idx gpu_name cur_gen max_gen cur_width max_width
    while IFS=, read -r gpu_idx gpu_name cur_gen max_gen cur_width max_width; do
        gpu_idx=$(echo "$gpu_idx"     | xargs)
        gpu_name=$(echo "$gpu_name"   | xargs)
        cur_gen=$(echo "$cur_gen"     | xargs)
        max_gen=$(echo "$max_gen"     | xargs)
        cur_width=$(echo "$cur_width" | xargs)
        max_width=$(echo "$max_width" | xargs)

        local status="OK"

        # Gen mismatch: warning only — ASPM or platform policy can legitimately
        # keep links at Gen1/Gen2 even under load on some motherboards.
        if [ "$cur_gen" != "$max_gen" ] && \
           [ "$cur_gen" != "[N/A]" ] && [ "$max_gen" != "[N/A]" ]; then
            status="WARN: Gen${cur_gen} < Gen${max_gen} (may be BIOS/ASPM — see below)"
            any_gen_warn=true
            # Warning, not a hard failure
        fi

        # Width mismatch: x8 physical slots are a valid server configuration
        # (bifurcated CPU lanes, half-width risers).  Only x4 or below is a
        # hard failure — that is never intentional and indicates a damaged
        # riser or failed PCIe negotiation.
        if [ "$cur_width" != "$max_width" ] && \
           [ "$cur_width" != "[N/A]" ] && [ "$max_width" != "[N/A]" ]; then
            if [ "$cur_width" -le 4 ] 2>/dev/null; then
                status="FAIL: x${cur_width} < x${max_width} (critically narrow — damaged riser?)"
                any_width_fail=true
                rc=1
            else
                status="WARN: x${cur_width} < x${max_width} (physical slot — verify intentional)"
                any_width_warn=true
            fi
        fi

        printf "  %-4s %-25s %8s %8s %8s %8s  %s\n" \
            "$gpu_idx" "$gpu_name" \
            "Gen$cur_gen" "Gen$max_gen" "x$cur_width" "x$max_width" \
            "$status" | tee -a "$LOG_FILE"
    done < <(nvidia-smi $SMI_FILTER \
        --query-gpu=index,name,pcie.link.gen.current,pcie.link.gen.max,pcie.link.width.current,pcie.link.width.max \
        --format=csv,noheader | tr -d '\r')

    # Stop background load
    kill "$load_pid" 2>/dev/null; wait "$load_pid" 2>/dev/null || true

    log ""
    if [ "$any_gen_warn" = true ]; then
        log "  NOTE: Generation mismatch detected (warning only — not a failure)."
        log "  Gen speed can legitimately stay low due to:"
        if [ "${managed_boot_policy_complete}" = true ]; then
            log "    • Managed boot policy is already present; look at BIOS PCIe speed caps, lane bifurcation, or riser issues."
        else
            log "    • Managed boot policy is not present; run install/pcie-aspm.sh --enable and reboot to rule it out."
        fi
        log "    • BIOS PCIe speed forced to Gen1/Gen2 — set to Auto or Gen3/Gen4"
        log "    • 'Above 4G Decoding' disabled in BIOS (required for 8-GPU systems)"
        log "  If NVBandwidth host<->device numbers look normal, this is not a real issue."
    fi
    if [ "$any_width_warn" = true ]; then
        log "  NOTE: Width mismatch on one or more GPUs (warning only — not a failure)."
        log "  x8 physical slots are valid in bifurcated or half-width riser configurations."
        log "  Confirm intentional — NVBandwidth h2d/d2h numbers should still look normal."
    fi
    if [ "$any_width_fail" = true ]; then
        log "  FAIL: Critically narrow lane width detected (x4 or below)."
        log "  Likely causes: damaged riser, failed slot, or PCIe negotiation fault."
    fi
    if [ "$rc" -eq 0 ] && [ "$any_gen_warn" = false ]; then
        log "  All PCIe links running at full width and generation."
    fi

    return $rc
}

# ─────────────────────────────────────────────────────────────────────────────
# Test: PCIe replay-counter delta + kernel AER scan
# ─────────────────────────────────────────────────────────────────────────────

filter_pcie_traffic_console() {
    awk '
        /^Device=[0-9]+ CANNOT Access Peer Device=[0-9]+$/ {
            if (!noted++) print "  NOTE: Direct GPU peer access unavailable for some pairs; using fallback memory copies."
            next
        }
        { print }
    '
}

describe_pcie_partial_result() {
    local traffic="$1" journal_rc="$2" replay="$3" aer="$4"
    local journal="unavailable" replay_text="unavailable" aer_text="unavailable"
    [ "$journal_rc" -ne 0 ] || journal="no matching PCIe/AER errors found"
    [ "$replay" != true ] || replay_text="checked; no increase"
    [ "$aer" != true ] || aer_text="checked; no increase"
    RESULT_PARTIAL_DETAIL="  Traffic test: $traffic
  Current-boot journal: $journal
  Replay counters: $replay_text
  Linux AER counters: $aer_text"
}

test_pcie_errors() {
    local tmp_dir
    tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/fulltest-pcie-errors.XXXXXX") || return 1
    # Clear the RETURN trap before leaving so later functions cannot inherit it.
    trap 'rm -rf "$tmp_dir"; trap - RETURN' RETURN

    local before_file="$tmp_dir/before.metrics"
    local after_file="$tmp_dir/after.metrics"
    local aer_before="$tmp_dir/aer-before.metrics"
    local aer_after="$tmp_dir/aer-after.metrics"
    local capture_rc=0
    local rc=0

    capture_pcie_replay_snapshot "$before_file" || capture_rc=$?
    local have_replay=true have_aer=true
    if [ "$capture_rc" -eq 2 ]; then have_replay=false; fi
    if [ "$capture_rc" -ne 0 ]; then
        have_replay=false
    fi
    if $have_replay; then
        log "  Baseline PCIe replay counters:"; sed 's/^/    /' "$before_file" | tee -a "$LOG_FILE"
    fi
    capture_pcie_aer_snapshot "$aer_before" || have_aer=false
    $have_aer && { log "  Baseline Linux PCIe AER counters:"; sed 's/^/    /' "$aer_before" | tee -a "$LOG_FILE"; }
    if ! $have_replay && ! $have_aer; then
        record_remark "PCIe Error Delta: replay and Linux AER counters unavailable; current-boot kernel log scan will still run."
        log "  NOTE: PCIe replay and Linux AER counters unavailable; continuing with current-boot kernel log scan."
    fi

    if ! prepare_cuda_sample_binary "p2pBandwidthLatencyTest"; then
        record_remark "PCIe Error Delta: CUDA traffic test could not be prepared; counter deltas were not tested."
        local journal_rc=0
        scan_pcie_kernel_errors || journal_rc=$?
        [ "$journal_rc" -eq 1 ] && return 1
        if [ "$journal_rc" -eq 2 ]; then
            record_not_run "PCIe Error Delta" "traffic test and current-boot journal unavailable"
            return 77
        fi
        describe_pcie_partial_result "unavailable" "$journal_rc" false false
        return 78
    fi
    log "  Running CUDA p2pBandwidthLatencyTest to exercise PCIe traffic..."
    if ! "$CUDA_SAMPLE_BIN" 2>&1 | tee -a "$LOG_FILE" | filter_pcie_traffic_console; then
        log "ERROR: CUDA p2pBandwidthLatencyTest failed during PCIe error-delta test."
        scan_pcie_kernel_errors || true
        return 1
    fi

    if $have_replay; then
        capture_pcie_replay_snapshot "$after_file" || { log "ERROR: Failed to capture post-traffic PCIe replay counters."; rc=1; }
        if [ -s "$after_file" ]; then
            local delta_output delta_rc=0
            delta_output=$(compare_metric_snapshots "$before_file" "$after_file") || delta_rc=$?
            if [ "$delta_rc" -ne 0 ]; then log "  ERROR: PCIe replay counters increased during the traffic interval:"; log "$delta_output"; rc=1; else log "  PCIe replay counters did not increase."; fi
        fi
    fi
    if $have_aer; then
        capture_pcie_aer_snapshot "$aer_after" || { log "ERROR: Failed to capture post-traffic Linux PCIe AER counters."; rc=1; }
        if [ -s "$aer_after" ]; then
            local aer_delta aer_rc=0
            aer_delta=$(compare_metric_snapshots "$aer_before" "$aer_after") || aer_rc=$?
            if [ "$aer_rc" -ne 0 ]; then log "  ERROR: Linux PCIe AER counters increased during the traffic interval:"; log "$aer_delta"; rc=1; else log "  Linux PCIe AER counters did not increase."; fi
        fi
    fi

    local journal_rc=0
    scan_pcie_kernel_errors || journal_rc=$?
    [ "$journal_rc" -eq 1 ] && rc=1
    if [ "$rc" -eq 0 ] && { ! $have_replay || ! $have_aer || [ "$journal_rc" -eq 2 ]; }; then
        describe_pcie_partial_result "completed" "$journal_rc" "$have_replay" "$have_aer"
        return 78
    fi
    return "$rc"
}

# ─────────────────────────────────────────────────────────────────────────────
# Optional test: ECC, retired-page, and row-remapper health
# ─────────────────────────────────────────────────────────────────────────────

test_memory_health() {
    local tmp_dir
    tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/fulltest-memory-health.XXXXXX") || return 1
    cleanup_memory_health() {
        rm -rf "$tmp_dir"
    }
    trap cleanup_memory_health RETURN

    local rc=0
    local gpu_idx gpu_name report_file
    local inventory_found=false

    MEMORY_HEALTH_APPLICABLE=false
    while IFS=, read -r gpu_idx gpu_name; do
        gpu_idx=$(echo "$gpu_idx" | xargs)
        gpu_name=$(echo "$gpu_name" | xargs)
        [ -n "$gpu_idx" ] || continue
        inventory_found=true

        report_file="$tmp_dir/gpu-${gpu_idx}.txt"
        if ! nvidia-smi -i "$gpu_idx" -q \
            -d ECC,PAGE_RETIREMENT,ROW_REMAPPER > "$report_file" 2>/dev/null; then
            record_not_run "Memory Health / GPU $gpu_idx" \
                "ECC, page-retirement, and row-remapper query unavailable"
            continue
        fi

        if ! extract_memory_health_metrics "$report_file" \
            | grep -Eq '=([0-9]+|Yes|No)$'; then
            record_not_run "Memory Health / GPU $gpu_idx" \
                "GPU does not expose ECC, retired-page, or row-remapper health fields"
            continue
        fi

        assess_memory_health_report "$gpu_idx" "$gpu_name" "$report_file" || rc=1
    done < <(scoped_gpu_inventory)

    if [ "$inventory_found" = false ]; then
        log "ERROR: Could not enumerate scoped GPUs for memory-health checks."
        return 1
    fi
    if [ "$MEMORY_HEALTH_APPLICABLE" = false ]; then
        record_not_run "Memory Health" \
            "no scoped GPU exposes ECC, retired-page, or row-remapper health fields"
        [ "$rc" -eq 0 ] && return 77
    fi

    return "$rc"
}

# ─────────────────────────────────────────────────────────────────────────────
# Optional test: NVLink/NVSwitch link state + error-counter delta
# ─────────────────────────────────────────────────────────────────────────────

test_fabric_health() {
    if ! command -v dcgmi >/dev/null 2>&1; then
        record_not_run "Fabric Health" "dcgmi is not installed"
        return 77
    fi

    local tmp_dir
    tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/fulltest-fabric-health.XXXXXX") || return 1
    cleanup_fabric_health() {
        rm -rf "$tmp_dir"
    }
    trap cleanup_fabric_health RETURN

    local status_before="$tmp_dir/status-before.txt"
    local status_after="$tmp_dir/status-after.txt"
    local errors_before="$tmp_dir/errors-before.metrics"
    local errors_after="$tmp_dir/errors-after.metrics"
    local rc=0

    if ! dcgmi nvlink -s > "$status_before" 2>&1; then
        log "ERROR: dcgmi could not query NVLink/NVSwitch link status."
        cat "$status_before" | tee -a "$LOG_FILE"
        return 1
    fi
    cat "$status_before" | tee -a "$LOG_FILE"
    assess_nvlink_status "$status_before" || rc=1
    if [ "$NVLINK_STATUS_APPLICABLE" = false ]; then
        record_not_run "Fabric Health" \
            "no supported NVLink or NVSwitch ports were discovered"
        return 77
    fi

    local have_error_metrics=false
    if capture_nvlink_error_snapshot "$errors_before" "$tmp_dir"; then
        have_error_metrics=true
        log "  Baseline NVLink/NVSwitch error counters captured."
    else
        record_not_run "Fabric Health / error-delta" \
            "generation-specific DCGM error counters unavailable"
    fi

    if ! prepare_cuda_sample_binary "p2pBandwidthLatencyTest"; then
        record_not_run "Fabric Health / error-delta" \
            "CUDA p2pBandwidthLatencyTest could not be prepared"
        return "$rc"
    fi

    log "  Running CUDA p2pBandwidthLatencyTest to exercise the GPU fabric..."
    if ! "$CUDA_SAMPLE_BIN" 2>&1 | tee -a "$LOG_FILE"; then
        log "ERROR: CUDA p2pBandwidthLatencyTest failed during fabric-health test."
        rc=1
    fi

    if ! dcgmi nvlink -s > "$status_after" 2>&1; then
        log "ERROR: dcgmi could not query post-traffic NVLink/NVSwitch status."
        return 1
    fi
    cat "$status_after" | tee -a "$LOG_FILE"
    assess_nvlink_status "$status_after" || rc=1

    if $have_error_metrics; then
        if ! capture_nvlink_error_snapshot "$errors_after" "$tmp_dir"; then
            log "ERROR: Failed to capture post-traffic fabric error counters."
            return 1
        fi

        local delta_output delta_rc=0
        delta_output=$(compare_metric_snapshots "$errors_before" "$errors_after") || delta_rc=$?
        if [ "$delta_rc" -ne 0 ]; then
            log "  ERROR: Fabric error counters increased during the traffic interval:"
            log "$delta_output"
            rc=1
        else
            log "  Fabric error counters did not increase."
        fi
    fi

    return "$rc"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test: clocks — clock speed verification under load
# Runs a brief 30s GEMM load and samples SM/memory clocks + throttle reasons.
# Distinguishes thermal throttle vs power throttle vs SW throttle.
# ─────────────────────────────────────────────────────────────────────────────

test_clocks() {
    local rc=0

    # Check max boost clocks at idle first
    log "  Max advertised boost clocks (idle):"
    printf "  %-4s %-25s %10s %10s\n" "GPU" "Name" "MaxSM MHz" "MaxMem MHz" \
        | tee -a "$LOG_FILE"
    local gpu_idx gpu_name max_sm max_mem
    while IFS=, read -r gpu_idx gpu_name max_sm max_mem; do
        printf "  %-4s %-25s %10s %10s\n" \
            "$(echo "$gpu_idx" | xargs)" \
            "$(echo "$gpu_name" | xargs)" \
            "$(echo "$max_sm" | xargs)" \
            "$(echo "$max_mem" | xargs)" | tee -a "$LOG_FILE"
    done < <(nvidia-smi $SMI_FILTER \
        --query-gpu=index,name,clocks.max.sm,clocks.max.mem \
        --format=csv,noheader | tr -d '\r')

    log ""
    log "  Running 30s load to measure sustained clocks..."

    local prepare_rc=0
    prepare_pytorch_runtime || prepare_rc=$?
    if [ "$prepare_rc" -eq 2 ]; then
        log "ERROR: Cannot run clock load helper: $PYTORCH_RUNTIME_SKIP_REASON"
        return 1
    fi
    if [ "$prepare_rc" -ne 0 ]; then
        return "$prepare_rc"
    fi

    # Kick off a background GEMM load on all GPUs via Python
    local load_script="$BUILD_DIR/_clock_load.py"
    ensure_build_dir_writable "writing clock-load helper" || return 1
    cat > "$load_script" << 'PYEOF'
import torch, time, sys
gpus = list(range(torch.cuda.device_count()))
SIZE = 4096
matrices = [
    (torch.randn(SIZE, SIZE, dtype=torch.float16, device=f"cuda:{g}"),
     torch.randn(SIZE, SIZE, dtype=torch.float16, device=f"cuda:{g}"))
    for g in gpus
]
end = time.time() + 30
while time.time() < end:
    for g, (a, b) in enumerate(matrices):
        with torch.cuda.device(g): torch.mm(a, b)
    for g in gpus: torch.cuda.synchronize(g)
PYEOF

    "$PYTORCH_VENV/bin/python" "$load_script" &
    local load_pid=$!

    # Sample clocks and throttle reasons every 3 seconds for 30 seconds
    log "  Sampling clocks under load (every 3s for 30s):"
    printf "  %-6s %-4s %-10s %-10s %s\n" \
        "Time" "GPU" "SM MHz" "Mem MHz" "ThrottleReasons" | tee -a "$LOG_FILE"

    local sample=0 any_throttle=false
    while [ "$sample" -lt 10 ]; do
        sleep 3
        local elapsed=$(( (sample + 1) * 3 ))
        local gpu_idx clk_sm clk_mem throttle
        while IFS=, read -r gpu_idx clk_sm clk_mem throttle; do
            gpu_idx=$(echo "$gpu_idx" | xargs)
            clk_sm=$(echo "$clk_sm"   | xargs)
            clk_mem=$(echo "$clk_mem" | xargs)
            throttle=$(echo "$throttle" | xargs)
            local throttle_decoded
            throttle_decoded=$(decode_throttle "$throttle")
            printf "  %-6s %-4s %-10s %-10s %s\n" \
                "${elapsed}s" "$gpu_idx" "$clk_sm" "$clk_mem" "$throttle_decoded" \
                | tee -a "$LOG_FILE"
            if [ "$throttle_decoded" != "Not Active" ] && [ "$throttle_decoded" != "unknown" ]; then
                any_throttle=true
            fi
        done < <(nvidia-smi $SMI_FILTER \
            --query-gpu=index,clocks.sm,clocks.mem,clocks_throttle_reasons.active \
            --format=csv,noheader | tr -d '\r')
        sample=$((sample + 1))
    done

    wait "$load_pid" 2>/dev/null || true
    rm -f "$load_script"

    log ""
    if [ "$any_throttle" = true ]; then
        log "  WARNING: Clock throttling detected under load."
        log "  Common causes:"
        log "    SW_Power_Cap  → power limit set below TDP (nvidia-smi -pl to check)"
        log "    HW_Thermal    → GPU overheating — check fans, airflow, thermal paste"
        log "    HW_Power      → PSU or power connector insufficient for load"
        rc=1
    else
        log "  No throttling detected — clocks sustained at full speed."
    fi

    return $rc
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 1: NCCL
# ─────────────────────────────────────────────────────────────────────────────

install_nccl_lib() {
    command -v dpkg &>/dev/null || return 0   # non-Debian: skip version check

    local installed_nccl installed_cuda_major
    installed_nccl=$(dpkg -l 2>/dev/null | awk '/^ii  libnccl2 /{print $3}' | head -1)

    if [ -n "$installed_nccl" ]; then
        installed_cuda_major=$(echo "$installed_nccl" | grep -oP '\+cuda\K[0-9]+')
        if [ "$installed_cuda_major" = "$CUDA_MAJOR" ]; then
            log "  libnccl2 $installed_nccl matches CUDA ${CUDA_MAJOR}.x — OK."
            return 0
        fi
        log "  WARNING: libnccl2 $installed_nccl is +cuda${installed_cuda_major} but toolkit is CUDA $CUDA_VERSION"
        log "           Removing and reinstalling to match toolkit..."
        sudo apt-get remove -y libnccl2 libnccl-dev 2>&1 | tee -a "$LOG_FILE"
    fi

    log "  Installing libnccl2/libnccl-dev for CUDA ${CUDA_MAJOR}.x..."
    sudo apt-get update -qq

    # Prefer exact version (e.g. +cuda12.9), fall back to highest +cuda12.x
    local target_ver
    target_ver=$(
        apt-cache madison libnccl2 2>/dev/null \
        | grep "+cuda${CUDA_VERSION}" | head -1 | awk '{print $3}'
    )
    if [ -z "$target_ver" ]; then
        target_ver=$(
            apt-cache madison libnccl2 2>/dev/null \
            | grep "+cuda${CUDA_MAJOR}\." | sort -t. -k2 -rn | head -1 | awk '{print $3}'
        )
    fi

    if [ -n "$target_ver" ]; then
        log "  Pinning to libnccl2=$target_ver"
        sudo apt-get install -y "libnccl2=$target_ver" "libnccl-dev=$target_ver" \
            2>&1 | tee -a "$LOG_FILE"
    else
        log "  WARNING: No cuda${CUDA_MAJOR}.x NCCL build found — installing latest (may mismatch)."
        sudo apt-get install -y libnccl2 libnccl-dev 2>&1 | tee -a "$LOG_FILE"
    fi
}

install_nccl_tests_bin() {
    local perf="$BUILD_DIR/nccl-tests/build/all_reduce_perf"
    ensure_repo_clone_allowed "$BUILD_DIR/nccl-tests" "nccl-tests" || return 1
    [ ! -d "$BUILD_DIR/nccl-tests" ] && \
        git clone https://github.com/NVIDIA/nccl-tests.git "$BUILD_DIR/nccl-tests"

    if [ -f "$perf" ]; then
        local linked_nccl system_nccl
        linked_nccl=$(ldd "$perf" 2>/dev/null | awk '/libnccl/{print $3}')
        system_nccl=$(ldconfig -p 2>/dev/null | awk '/libnccl\.so\.2 /{print $NF}' | head -1)
        if [ -n "$linked_nccl" ] && [ "$linked_nccl" != "$system_nccl" ]; then
            log "  nccl-tests links $linked_nccl but system has $system_nccl — rebuilding..."
        else
            log "  nccl-tests already built."
            return 0
        fi
    fi

    ensure_repo_rebuild_allowed "$BUILD_DIR/nccl-tests" "nccl-tests" "$BUILD_DIR/nccl-tests/build" || return 1
    log "  Building nccl-tests..."
    in_dir "$BUILD_DIR/nccl-tests" bash -c "
        set -euo pipefail
        make clean 2>/dev/null || true
        make -j$(nproc) CUDA_HOME='$CUDA_HOME_DIR'
    " 2>&1 | tee -a "$LOG_FILE"
}

test_nccl() {
    install_nccl_lib
    install_nccl_tests_bin

    local perf="$BUILD_DIR/nccl-tests/build/all_reduce_perf"
    [ -f "$perf" ] || { log "ERROR: nccl-tests binary not found."; return 1; }

    # For single-node PCIe-only systems: disable IB/RoCE so NCCL doesn't try
    # to route intra-node traffic over any RDMA NIC (e.g. irdma0/RoCE).
    # NCCL_NET_GDR_LEVEL=0 and NCCL_NVLS_ENABLE=0 are also safe no-ops on
    # systems without NVLink/NVSwitch/GPUDirect.
    local nccl_env=(
        NCCL_IB_DISABLE=1
        NCCL_NET_GDR_LEVEL=0
        NCCL_NVLS_ENABLE=0
    )

    local nccl_diag
    nccl_diag=$(mktemp "${TMPDIR:-/tmp}/fulltest-nccl.XXXXXX")
    cleanup_nccl_diag() {
        rm -f "$nccl_diag"
    }
    trap cleanup_nccl_diag RETURN

    if env "${nccl_env[@]}" "$perf" -b 8 -e 1G -f 2 -g "$NUM_GPUS" 2>&1 | tee -a "$LOG_FILE"; then
        return 0
    fi

    nccl_peer_mapping_hint() {
        local diag_file="$1"
        if grep -qF "peer mapping resources exhausted" "$diag_file"; then
            log "  NCCL hint: the NVIDIA driver ran out of peer-mapping resources."
            log "  Reboot the host first to clear peer-ID / mapping state, then rerun NCCL."
            log "  If it returns immediately after reboot, treat it as a driver or PCIe topology resource-exhaustion issue."
            return 0
        fi
        return 1
    }

    # Re-run with debug output to capture the actual NCCL error
    log ""
    log "  NCCL failed — re-running with NCCL_DEBUG=INFO for diagnostics:"
    env "${nccl_env[@]}" NCCL_DEBUG=INFO "$perf" -b 8 -e 32M -f 2 -g "$NUM_GPUS" >"$nccl_diag" 2>&1 || true
    nccl_peer_mapping_hint "$nccl_diag" || true
    grep -E "NCCL|WARN|error|Error|fatal" "$nccl_diag" | head -60 | tee -a "$LOG_FILE"
    return 1
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 2: CUDA Samples
# ─────────────────────────────────────────────────────────────────────────────

test_nccl_extended() {
    if [ "$NUM_GPUS" -lt 2 ]; then
        record_not_run "Extended NCCL Collectives" "requires at least two selected GPUs"
        TEST_WHOLE_NOT_RUN=true
        return 0
    fi
    command -v timeout >/dev/null 2>&1 || {
        log "ERROR: timeout is required for bounded NCCL tests (GNU coreutils)."
        return 1
    }
    install_nccl_lib || return 1
    install_nccl_tests_bin || return 1
    local name perf rc=0
    # Older cached builds may contain all_reduce_perf only.
    if [ ! -x "$BUILD_DIR/nccl-tests/build/all_gather_perf" ] || \
       [ ! -x "$BUILD_DIR/nccl-tests/build/reduce_scatter_perf" ]; then
        ensure_repo_rebuild_allowed "$BUILD_DIR/nccl-tests" "nccl-tests" "$BUILD_DIR/nccl-tests/build" || return 1
        in_dir "$BUILD_DIR/nccl-tests" make -j"$(nproc)" "CUDA_HOME=$CUDA_HOME_DIR" \
            2>&1 | tee -a "$LOG_FILE" || return 1
    fi
    for name in all_gather reduce_scatter; do
        perf="$BUILD_DIR/nccl-tests/build/${name}_perf"
        [ -x "$perf" ] || { log "ERROR: Missing executable: $perf"; return 1; }
        log "  NCCL $name: selected GPUs=$NUM_GPUS, sizes=8B..64MiB, correctness enabled"
        timeout --kill-after=10s 180s env NCCL_IB_DISABLE=1 NCCL_NET_GDR_LEVEL=0 \
            NCCL_NVLS_ENABLE=0 "$perf" -b 8 -e 64M -f 2 -g "$NUM_GPUS" -n 10 -w 2 -c 1 \
            2>&1 | tee -a "$LOG_FILE"
        rc=${PIPESTATUS[0]}
        if [ "$rc" -ne 0 ]; then
            log "ERROR: NCCL $name failed (exit $rc; 124 indicates watchdog timeout)."
            return "$rc"
        fi
    done
    return 0
}

test_cuda_samples() {
    ensure_repo_clone_allowed "$BUILD_DIR/cuda-samples" "cuda-samples" || return 1
    [ ! -d "$BUILD_DIR/cuda-samples" ] && \
        git clone https://github.com/NVIDIA/cuda-samples.git "$BUILD_DIR/cuda-samples"

    local rc=0
    local device_query_src device_query_bin device_query_not_run=false
    device_query_src=$(find_cuda_sample_source "deviceQuery")
    if [ -n "$device_query_src" ]; then
        log "  deviceQuery source: $device_query_src"
        device_query_bin=$(find_binary "$BUILD_DIR/cuda-samples" "deviceQuery")
        if [ -z "$device_query_bin" ]; then
            if ! cmake_build "$device_query_src" "deviceQuery"; then
                record_not_run "CUDA Samples / deviceQuery" "source/build layout issue or build failure"
                device_query_not_run=true
            fi
        fi
    else
        record_not_run "CUDA Samples / deviceQuery" "source directory unavailable under cpp/ or Samples/"
        device_query_not_run=true
    fi

    local p2p_src p2p_not_run=false
    p2p_src=$(find_cuda_sample_source "p2pBandwidthLatencyTest")
    if [ -n "$p2p_src" ]; then
        local p2p_bin
        log "  p2pBandwidthLatencyTest source: $p2p_src"
        p2p_bin=$(find_binary "$BUILD_DIR/cuda-samples" "p2pBandwidthLatencyTest")
        if [ -z "$p2p_bin" ]; then
            if ! cmake_build "$p2p_src" "p2pBandwidthLatencyTest"; then
                record_not_run "CUDA Samples / p2pBandwidthLatencyTest" "source/build layout issue or build failure"
                p2p_not_run=true
            fi
        fi
    else
        record_not_run "CUDA Samples / p2pBandwidthLatencyTest" "source directory unavailable under cpp/ or Samples/"
        p2p_not_run=true
    fi

    local ran_count=0
    log "--- deviceQuery ---"
    local dq_bin
    dq_bin=$(find_binary "$BUILD_DIR/cuda-samples" "deviceQuery")
    if [ -n "$dq_bin" ]; then
        ran_count=$((ran_count + 1))
        "$dq_bin" 2>&1 | tee -a "$LOG_FILE" || rc=1
    elif [ "$device_query_not_run" = false ]; then
        record_not_run "CUDA Samples / deviceQuery" "binary unavailable after build"
    fi

    log "--- p2pBandwidthLatencyTest ---"
    local p2p_bin
    p2p_bin=$(find_binary "$BUILD_DIR/cuda-samples" "p2pBandwidthLatencyTest")
    if [ -n "$p2p_bin" ]; then
        ran_count=$((ran_count + 1))
        "$p2p_bin" 2>&1 | tee -a "$LOG_FILE" || rc=1
    elif [ "$p2p_not_run" = false ]; then
        record_not_run "CUDA Samples / p2pBandwidthLatencyTest" "binary unavailable after build"
    fi

    if [ "$ran_count" -eq 0 ] && [ "$rc" -eq 0 ]; then
        return 77
    fi

    return $rc
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 3: NVBandwidth
# ─────────────────────────────────────────────────────────────────────────────

test_nvbandwidth() {
    ensure_cmake || return 1
    ensure_repo_clone_allowed "$BUILD_DIR/nvbandwidth" "nvbandwidth" || return 1

    if command -v apt-get &>/dev/null; then
        sudo apt-get update -qq
        apt_install libboost-program-options-dev
    elif command -v dnf &>/dev/null; then
        rpm -q boost-program-options &>/dev/null || sudo dnf install -y boost-program-options
    fi

    [ ! -d "$BUILD_DIR/nvbandwidth" ] && \
        git clone https://github.com/NVIDIA/nvbandwidth.git "$BUILD_DIR/nvbandwidth"

    local nvb_bin
    nvb_bin=$(find_binary "$BUILD_DIR/nvbandwidth" "nvbandwidth")

    if [ -z "$nvb_bin" ]; then
        ensure_repo_rebuild_allowed "$BUILD_DIR/nvbandwidth" "nvbandwidth" "$BUILD_DIR/nvbandwidth/build" || return 1
        log "  Building nvbandwidth..."
        in_dir "$BUILD_DIR/nvbandwidth" bash -c "
            set -euo pipefail
            cmake . -DCMAKE_CUDA_COMPILER='$NVCC_PATH'
            make -j$(nproc)
        " 2>&1 | tee -a "$LOG_FILE"
        nvb_bin=$(find_binary "$BUILD_DIR/nvbandwidth" "nvbandwidth")
    else
        log "  nvbandwidth already built: $nvb_bin"
    fi

    [ -n "$nvb_bin" ] && [ -x "$nvb_bin" ] || \
        { log "ERROR: nvbandwidth binary not found after build."; return 1; }

    # Cap buffer size to avoid OOM on multi-GPU systems with large VRAM.
    # nvbandwidth default (~1-2 GB) * num_gpus * concurrent testcases can
    # exhaust VRAM on 4x RTX 5090 when device buffers stack up across tests.
    local vram_mb gpu_count_local buf_mb
    vram_mb=$(nvidia-smi $SMI_FILTER --query-gpu=memory.total --format=csv,noheader,nounits \
        | tr -d '\r ' | sort -n | head -1)
    gpu_count_local=$(nvidia-smi $SMI_FILTER --query-gpu=uuid --format=csv,noheader \
        | tr -d '\r' | grep -c '^GPU-' || true)
    [ -n "$gpu_count_local" ] && [ "$gpu_count_local" -gt 0 ] || gpu_count_local="$NUM_GPUS"
    # Use at most 25% of single-GPU VRAM, capped at 512 MB
    if [[ "$vram_mb" =~ ^[0-9]+$ ]] && [ "$vram_mb" -gt 0 ]; then
        buf_mb=$(( vram_mb / 4 ))
        [ "$buf_mb" -lt 1 ] && buf_mb=1
    else
        buf_mb=256
    fi
    [ "$buf_mb" -gt 512 ] && buf_mb=512
    log "  Using buffer size: ${buf_mb} MB (GPU VRAM: ${vram_mb} MB x ${gpu_count_local} GPUs)"

    local nvb_out nvb_rc
    # On systems with >8 GPUs the full P2P mesh (N*(N-1) peer mappings) exceeds
    # the kernel's peer mapping resource limit, causing CUDA_ERROR_TOO_MANY_PEERS.
    # Skip device-to-device tests in that case — h2d/d2h results are still valid.
    local d2d_tests=()
    if [ "$gpu_count_local" -le 8 ]; then
        d2d_tests=(
            device_to_device_memcpy_read_ce
            device_to_device_memcpy_write_ce
            device_to_device_bidirectional_memcpy_read_ce
        )
    else
        log "  NOTE: Skipping device-to-device tests — $gpu_count_local GPUs exceeds peer" \
            "mapping limit. Run on a ≤8-GPU subset to test d2d bandwidth."
    fi

    nvb_out=$("$nvb_bin" \
        --bufferSize "$buf_mb" \
        -t host_to_device_memcpy_ce \
           device_to_host_memcpy_ce \
           "${d2d_tests[@]}" \
        2>&1)
    nvb_rc=$?
    echo "$nvb_out" | tee -a "$LOG_FILE"

    # OOM and TOO_MANY_PEERS are both non-fatal — partial results are still useful
    if echo "$nvb_out" | grep -qE "CUDA_ERROR_OUT_OF_MEMORY|CUDA_ERROR_TOO_MANY_PEERS"; then
        log "  WARNING: nvbandwidth hit a resource limit (OOM or peer mapping exhaustion)."
        log "  Partial results above are still valid."
        return 0
    fi

    return "$nvb_rc"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 4: DCGM (optional)
# ─────────────────────────────────────────────────────────────────────────────

test_dcgm() {
    local rc=0
    dcgmi discovery -l 2>&1 | tee -a "$LOG_FILE" || rc=1
    local diag_args=(-r 3)
    [ -n "$GPU_TARGET" ] && diag_args+=(-i "$GPU_TARGET")
    dcgmi diag "${diag_args[@]}" 2>&1 | tee -a "$LOG_FILE" || rc=1
    # Fields: 203=GPU util, 252=mem util, 150=temp, 155=power draw
    # Hardware/stress subtests are skipped on GeForce GPUs — expected behaviour.
    log "--- dmon (GPU util / mem util / temp / power) ---"
    local dmon_args=(-e 203,252,150,155 -c 10)
    [ -n "$GPU_TARGET" ] && dmon_args+=(-i "$GPU_TARGET")
    dcgmi dmon "${dmon_args[@]}" 2>&1 | tee -a "$LOG_FILE" || rc=1
    return "$rc"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 5: PyTorch multi-GPU DDP
# ─────────────────────────────────────────────────────────────────────────────

install_pytorch() {
    [ -n "${PYTORCH_PYTHON:-}" ] || return 1
    ensure_pytorch_venv "$PYTORCH_PYTHON" "$PYTORCH_VENV" || return 1
    "${PYTORCH_VENV}/bin/python" -m pip install torch \
        --index-url "https://download.pytorch.org/whl/${TORCH_CUDA}" \
        --upgrade --force-reinstall --no-cache-dir --quiet 2>&1 | tee -a "$LOG_FILE" || return 1
}

find_torchrun() {
    if [ -x "$PYTORCH_VENV/bin/torchrun" ]; then
        echo "$PYTORCH_VENV/bin/torchrun"
        return 0
    fi
    return 1
}

prepare_pytorch_runtime() {
    if $PYTORCH_RUNTIME_READY; then
        return 0
    fi

    warn_pytorch_python_runtime

    if ! PYTORCH_PYTHON=$(find_benchmark_python); then
        PYTORCH_RUNTIME_SKIP_REASON="supported Python runtime missing — run base-install.sh for managed Python 3.11 or install Python 3.10-3.12"
        return 2
    fi

    install_pytorch || return 1

    if ! "${PYTORCH_VENV}/bin/python" -c \
        'import torch; raise SystemExit(0 if torch.cuda.is_available() and torch.cuda.device_count() > 0 else 1)' \
        2>&1 | tee -a "$LOG_FILE"; then
        log "ERROR: PyTorch is installed but cannot access any CUDA GPU from the selected venv."
        return 1
    fi

    TORCHRUN_BIN=$(find_torchrun) || {
        log "ERROR: torchrun not found in PyTorch venv after installing PyTorch."
        return 1
    }

    log "  Using PyTorch python: $PYTORCH_VENV/bin/python"
    log "  Using torchrun      : $TORCHRUN_BIN"
    PYTORCH_RUNTIME_READY=true
}

summarize_pytorch_failure() {
    local output_file="$1"
    local script_path="$2"
    local torchrun_path="$3"

    log "  PyTorch DDP diagnostic summary:"

    local failed_rank
    failed_rank=$(grep -oP 'local_rank: \K[0-9]+' "$output_file" 2>/dev/null | tail -1 || true)
    if [ -n "$failed_rank" ]; then
        log "    First reported failing local_rank: $failed_rank"
    fi

    if grep -q 'exitcode: -11' "$output_file" 2>/dev/null; then
        log "    Detected exitcode -11 (SIGSEGV) in a torchrun child rank."
        log "    This usually points to a native CUDA/NCCL/driver or GPU-specific crash, not a normal Python exception."
    fi

    local matched=false
    while IFS= read -r line; do
        matched=true
        log "    $line"
    done < <(grep -E 'ChildFailedError|failed \(exitcode:|local_rank:|Traceback|RuntimeError|CUDA error|NCCL|ProcessGroup|Segmentation fault' "$output_file" | tail -n 25 || true)

    $matched || log "    No condensed error lines matched; inspect the full log for details."

    log "    Repro script kept at: $script_path"
    log "    Repro command: $torchrun_path --nproc_per_node $NUM_GPUS $script_path"
    log "    For deeper logs, rerun with:"
    log "      NCCL_DEBUG=INFO TORCH_DISTRIBUTED_DEBUG=DETAIL PYTHONFAULTHANDLER=1 \\"
    log "      $torchrun_path --nproc_per_node $NUM_GPUS $script_path"

    if [ -n "$failed_rank" ]; then
        log "    Suggested isolation: ./test/fulltest.sh --gpu $failed_rank pytorch"
    fi
    log "    Cross-check the transport stack with: ./test/fulltest.sh nccl"
}

test_pytorch() {
    local prepare_rc=0
    prepare_pytorch_runtime || prepare_rc=$?
    if [ "$prepare_rc" -eq 2 ]; then
        record_not_run "PyTorch Distributed Training Correctness" \
            "$PYTORCH_RUNTIME_SKIP_REASON"
        return 77
    fi
    if [ "$prepare_rc" -ne 0 ]; then
        return "$prepare_rc"
    fi

    local torchrun="$TORCHRUN_BIN"

    # Write to /tmp to avoid any permission issues with BUILD_DIR
    local script
    script=$(mktemp /tmp/_pytorch_ddp_test_XXXXXX.py) || {
        log "ERROR: Cannot create temp file for DDP test script"
        return 1
    }
    cat > "$script" << 'PYEOF'
import os
from datetime import timedelta
import torch
import torch.nn as nn
import torch.distributed as dist
from torch.nn.parallel import DistributedDataParallel as DDP

local_rank = int(os.environ["LOCAL_RANK"])
torch.cuda.set_device(local_rank)
device = torch.device(f"cuda:{local_rank}")
dist.init_process_group(backend="nccl", timeout=timedelta(seconds=120))
rank = dist.get_rank()


def require_all(condition, message):
    # Every rank reaches the same collective before any rank raises.
    valid = torch.tensor(int(bool(condition)), device=device, dtype=torch.int32)
    dist.all_reduce(valid, op=dist.ReduceOp.MIN)
    if valid.item() != 1:
        raise RuntimeError(f"DDP training validation failed on rank {rank}: {message}")


def require_rank_agreement(values, message):
    flat = torch.cat([value.detach().reshape(-1) for value in values])
    reference = flat.clone()
    dist.broadcast(reference, src=0)
    require_all(torch.allclose(flat, reference, rtol=1e-5, atol=1e-6), message)


try:
    torch.manual_seed(2026)
    model = nn.Sequential(nn.Linear(128, 64), nn.ReLU(), nn.Linear(64, 16)).to(
        device=device, dtype=torch.float32
    )
    model = DDP(model, device_ids=[local_rank])
    optimizer = torch.optim.SGD(model.parameters(), lr=0.01)
    criterion = nn.MSELoss()
    # Different rank inputs make gradient synchronization observable.
    torch.manual_seed(2027 + rank)
    x = torch.randn(32, 128, device=device, dtype=torch.float32)
    target = torch.randn(32, 16, device=device, dtype=torch.float32)
    initial = [parameter.detach().clone() for parameter in model.parameters()]

    for step in range(5):
        optimizer.zero_grad(set_to_none=True)
        loss = criterion(model(x), target)
        require_all(torch.isfinite(loss).item(), f"step {step}: non-finite loss")
        loss.backward()
        gradients_valid = True
        for parameter in model.parameters():
            if parameter.grad is None or not torch.isfinite(parameter.grad).all().item():
                gradients_valid = False
        require_all(gradients_valid, f"step {step}: missing or non-finite gradients")
        require_rank_agreement(
            [parameter.grad for parameter in model.parameters()],
            f"step {step}: gradients differ from rank 0",
        )
        optimizer.step()
        require_all(
            all(torch.isfinite(parameter).all().item() for parameter in model.parameters()),
            f"step {step}: non-finite parameters",
        )
        require_rank_agreement(list(model.parameters()), f"step {step}: parameters differ from rank 0")

    require_all(
        any(not torch.equal(before, after) for before, after in zip(initial, model.parameters())),
        "parameters did not update",
    )
    torch.cuda.synchronize()
    dist.barrier()
    if rank == 0:
        print(f"PyTorch multi-GPU DDP FP32 training completed on {dist.get_world_size()} GPU(s): "
              "5 optimizer steps; finite loss/gradients/parameters; synchronized gradients and parameters.")
finally:
    dist.destroy_process_group()
PYEOF

    if [ ! -f "$script" ] || [ ! -s "$script" ]; then
        log "ERROR: Failed to write DDP test script to $script"
        rm -f "$script"
        return 1
    fi

    local run_log
    run_log=$(mktemp /tmp/_pytorch_ddp_run_XXXXXX.log) || {
        log "ERROR: Cannot create temp log for DDP test output"
        rm -f "$script"
        return 1
    }

    local -a torch_env=(
        PYTHONFAULTHANDLER=1
        TORCH_SHOW_CPP_STACKTRACES=1
        TORCH_NCCL_ASYNC_ERROR_HANDLING=1
    )

    env "${torch_env[@]}" "$torchrun" --nproc_per_node "$NUM_GPUS" "$script" 2>&1 \
        | tee "$run_log" | tee -a "$LOG_FILE"
    local rc=${PIPESTATUS[0]}

    if [ "$rc" -ne 0 ]; then
        summarize_pytorch_failure "$run_log" "$script" "$torchrun"
        rm -f "$run_log"
        return "$rc"
    fi

    rm -f "$run_log" "$script"
    return $rc
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 6: CUDA int32 stress
# ─────────────────────────────────────────────────────────────────────────────

test_numerics() {
    local prepare_rc=0
    prepare_pytorch_runtime || prepare_rc=$?
    if [ "$prepare_rc" -eq 2 ]; then
        record_not_run "GPU Numerical Correctness" "$PYTORCH_RUNTIME_SKIP_REASON"
        TEST_WHOLE_NOT_RUN=true
        return 0
    fi
    [ "$prepare_rc" -eq 0 ] || return "$prepare_rc"

    local script
    script=$(mktemp /tmp/_gpu_numerics_XXXXXX.py) || return 1
    cat > "$script" << 'PYEOF'
import math
import torch


def validate_values(actual, reference, atol, rtol):
    """Mixed absolute/relative error stays bounded around a zero reference."""
    max_abs = max_normalized = 0.0
    for observed, expected in zip(actual, reference):
        if not math.isfinite(observed) or not math.isfinite(expected):
            return math.inf, math.inf, False
        error = abs(observed - expected)
        max_abs = max(max_abs, error)
        max_normalized = max(max_normalized, error / (atol + rtol * abs(expected)))
    return max_abs, max_normalized, max_normalized <= 1.0


def main():
    if not torch.cuda.is_available() or torch.cuda.device_count() == 0:
        raise RuntimeError("No selected CUDA GPUs available for numerical validation")
    torch.set_num_threads(1)
    # Keep FP32 reference comparison meaningful, even on TF32-capable hardware.
    torch.backends.cuda.matmul.allow_tf32 = False
    torch.backends.cudnn.allow_tf32 = False
    torch.backends.cuda.matmul.allow_fp16_reduced_precision_reduction = False
    torch.backends.cuda.matmul.allow_bf16_reduced_precision_reduction = False
    generator = torch.Generator(device="cpu").manual_seed(20260909)
    size = 128
    a = torch.randn(size, size, generator=generator, dtype=torch.float64) / 4
    b = torch.randn(size, size, generator=generator, dtype=torch.float64) / 4
    half = torch.randn(size, size // 2, generator=generator, dtype=torch.float64) / 4
    paired = torch.randn(size // 2, size, generator=generator, dtype=torch.float64) / 4
    patterns = [
        ("random", a, b),
        ("identity", a, torch.eye(size, dtype=torch.float64)),
        ("cancellation", torch.cat((half, half), dim=1), torch.cat((paired, -paired), dim=0)),
        ("scaled", a * 16, b / 16),
    ]
    failed = False
    for gpu in range(torch.cuda.device_count()):
        torch.cuda.set_device(gpu)
        print(f"GPU logical={gpu} name={torch.cuda.get_device_name(gpu)}", flush=True)
        dtypes = [("FP32", torch.float32, 2e-5, 2e-5),
                  ("FP16", torch.float16, 2e-3, 2e-3)]
        try:
            native_bf16 = torch.cuda.is_bf16_supported(including_emulation=False)
        except TypeError:
            # Older PyTorch lacks the keyword; NVIDIA native BF16 starts at SM80.
            native_bf16 = torch.cuda.get_device_capability(gpu)[0] >= 8
        if native_bf16:
            dtypes.append(("BF16", torch.bfloat16, 2e-2, 2e-2))
        else:
            print(f"GPU logical={gpu} BF16 SKIP: native BF16 unsupported", flush=True)
        for name, dtype, atol, rtol in dtypes:
            for pattern, left, right in patterns:
                # Quantize once on CPU; both implementations receive identical inputs.
                left_q, right_q = left.to(dtype), right.to(dtype)
                reference = left_q.to(torch.float64) @ right_q.to(torch.float64)
                actual = (left_q.to(f"cuda:{gpu}") @ right_q.to(f"cuda:{gpu}")).to(device="cpu", dtype=torch.float64)
                max_abs, normalized, passed = validate_values(
                    actual.flatten().tolist(), reference.flatten().tolist(), atol, rtol)
                print(f"GPU logical={gpu} {name} {pattern}: {'PASS' if passed else 'FAIL'} "
                      f"max_abs={max_abs:.6g} max_normalized={normalized:.6g} "
                      f"atol={atol:g} rtol={rtol:g} normalized_limit=1", flush=True)
                failed |= not passed
    if failed:
        raise RuntimeError("GPU numerical correctness disagreement or non-finite result")


if __name__ == "__main__":
    main()
PYEOF
    local rc=0
    "${PYTORCH_VENV}/bin/python" "$script" 2>&1 | tee -a "$LOG_FILE"
    rc=${PIPESTATUS[0]}
    rm -f "$script"
    return "$rc"
}

test_cuda_code() {
    local code_script="$SCRIPT_DIR/code.sh"
    local gpu_rows=()
    local failed=0
    local gpu_count=0
    local seconds="$CUDA_CODE_SECONDS"

    if [ ! -x "$code_script" ]; then
        log "ERROR: CUDA int32 stress wrapper not found or not executable: $code_script"
        return 1
    fi

    if [ -z "${NVCC_PATH:-}" ] || [ ! -x "$NVCC_PATH" ]; then
        record_not_run "CUDA int32 stress" "nvcc not found — install the CUDA toolkit or add nvcc to PATH"
        return 77
    fi

    if ! [[ "$seconds" =~ ^[0-9]+$ ]] || [ "$seconds" -lt 1 ]; then
        log "ERROR: CUDA_CODE_SECONDS must be a positive integer (got: $seconds)"
        return 1
    fi

    mapfile -t gpu_rows < <(nvidia-smi $SMI_FILTER --query-gpu=index,name --format=csv,noheader | tr -d '\r')
    gpu_count="${#gpu_rows[@]}"
    if [ "$gpu_count" -le 0 ]; then
        record_not_run "CUDA int32 stress" "no visible GPUs found"
        return 77
    fi

    log "  CUDA int32 stress duration: ${seconds}s per visible GPU"
    log "  Wrapper                  : $code_script"

    local logical_idx row physical_idx gpu_name
    for logical_idx in $(seq 0 $((gpu_count - 1))); do
        row="${gpu_rows[$logical_idx]}"
        physical_idx="${row%%,*}"
        gpu_name="${row#*,}"
        physical_idx="$(echo "$physical_idx" | xargs)"
        gpu_name="$(echo "$gpu_name" | xargs)"

        log "  Running CUDA int32 stress on visible GPU ${logical_idx} (physical GPU ${physical_idx}: ${gpu_name})"
        if ! "$code_script" "$seconds" "$logical_idx" 2>&1 | tee -a "$LOG_FILE"; then
            log "  WARNING: CUDA int32 stress failed on visible GPU ${logical_idx} (physical GPU ${physical_idx})"
            failed=1
        else
            log "  CUDA int32 stress passed on visible GPU ${logical_idx} (physical GPU ${physical_idx})"
        fi
    done

    return "$failed"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 7: cuda_memtest
# ─────────────────────────────────────────────────────────────────────────────

test_memtest() {
    local bin="$BUILD_DIR/cuda_memtest/build/cuda_memtest"
    ensure_repo_clone_allowed "$BUILD_DIR/cuda_memtest" "cuda_memtest" || return 1

    if [ ! -d "$BUILD_DIR/cuda_memtest" ]; then
        git clone https://github.com/ComputationalRadiationPhysics/cuda_memtest.git \
            "$BUILD_DIR/cuda_memtest"
    fi

    if [ ! -f "$bin" ]; then
        ensure_cmake || return 1
        ensure_repo_rebuild_allowed "$BUILD_DIR/cuda_memtest" "cuda_memtest" "$BUILD_DIR/cuda_memtest/build" || return 1
        log "  Building cuda_memtest..."
        local archs_cmake
        archs_cmake=$(echo "$CUDA_ARCH_LIST" | tr ' ' ';')
        in_dir "$BUILD_DIR/cuda_memtest" bash -c "
            set -euo pipefail
            rm -rf build && mkdir build && cd build
            cmake .. \
                -DCMAKE_CUDA_COMPILER='$NVCC_PATH' \
                -DCMAKE_CUDA_ARCHITECTURES='$archs_cmake'
            make -j$(nproc)
        " 2>&1 | tee -a "$LOG_FILE"
    else
        log "  cuda_memtest already built."
    fi

    [ -f "$bin" ] || { log "ERROR: cuda_memtest binary not found after build."; return 1; }

    # Run one process per GPU in parallel; collect all exit codes
    # Capture output per GPU to distinguish real errors from OOM-on-stress-test
    local pids=() tmpfiles=() failed=0 oom_only=0
    for i in $(seq 0 $((NUM_GPUS - 1))); do
        local tmp
        tmp=$(mktemp /tmp/_memtest_gpu${i}_XXXXXX.log)
        tmpfiles+=("$tmp")
        "$bin" --stress --num_passes 10 --device "$i" 2>&1 | tee -a "$LOG_FILE" > "$tmp" &
        pids+=($!)
    done
    for idx in "${!pids[@]}"; do
        local rc=0
        wait "${pids[$idx]}" || rc=1
        if [ "$rc" -ne 0 ]; then
            local tmp="${tmpfiles[$idx]}"
            # If the only CUDA error is OOM (error 2) with no actual memory mismatches,
            # treat it as a non-fatal memory fragmentation artifact of the stress test.
            local real_errors
            real_errors=$(grep -c "MEMORY_ERROR\|mismatch\|error at address\|Error Code [^2]" "$tmp" 2>/dev/null || true)
            if [ "$real_errors" -eq 0 ] && grep -q "CUDA Runtime API error 2: out of memory" "$tmp" 2>/dev/null; then
                oom_only=$((oom_only + 1))
            else
                failed=$((failed + 1))
            fi
        fi
        rm -f "${tmpfiles[$idx]}"
    done

    if [ "$oom_only" -gt 0 ] && [ "$failed" -eq 0 ]; then
        log "  NOTE: $oom_only GPU(s) hit OOM during Test10 (memory stress double-alloc)."
        log "  This is a known cuda_memtest fragmentation artifact, not a hardware error."
        log "  No actual memory mismatches detected — VRAM integrity OK."
    fi
    [ "$failed" -eq 0 ] || { log "ERROR: cuda_memtest found real memory errors on $failed GPU(s)"; return 1; }
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 7: Sustained stress
#   Hierarchy: gpu-fryer (Rust, no CUDA compile) → gpu-burn → PyTorch fallback
# ─────────────────────────────────────────────────────────────────────────────

build_gpu_fryer() {
    local bin="$BUILD_DIR/gpu-fryer/gpu-fryer"
    [ -f "$bin" ] && { log "  gpu-fryer already built."; return 0; }
    ensure_repo_clone_allowed "$BUILD_DIR/gpu-fryer" "gpu-fryer" || return 1

    if ! command -v cargo &>/dev/null; then
        log "  cargo not found — installing Rust toolchain..."
        curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --no-modify-path
        # shellcheck source=/dev/null
        source "$HOME/.cargo/env"
    fi
    command -v cargo &>/dev/null || { log "  WARNING: cargo unavailable."; return 1; }

    [ ! -d "$BUILD_DIR/gpu-fryer" ] && \
        git clone https://github.com/huggingface/gpu-fryer.git "$BUILD_DIR/gpu-fryer"

    ensure_repo_rebuild_allowed "$BUILD_DIR/gpu-fryer" "gpu-fryer" "$BUILD_DIR/gpu-fryer/target" || return 1
    LIBRARY_PATH="$CUDA_HOME_DIR/lib64:${LIBRARY_PATH:-}" \
        in_dir "$BUILD_DIR/gpu-fryer" bash -c "
            set -euo pipefail
            cargo build --release
            cp target/release/gpu-fryer .
        " 2>&1 | tee -a "$LOG_FILE"
}

build_gpu_burn() {
    local bin="$BUILD_DIR/gpu-burn/gpu-burn"
    [ -f "$bin" ] && { log "  gpu-burn already built."; return 0; }
    ensure_repo_clone_allowed "$BUILD_DIR/gpu-burn" "gpu-burn" || return 1

    [ ! -d "$BUILD_DIR/gpu-burn" ] && \
        git clone https://github.com/wilicc/gpu-burn.git "$BUILD_DIR/gpu-burn"

    # COMPUTE must be "X.Y" — Makefile does -arch=compute_$(subst .,,${COMPUTE})
    local compute_cap
    compute_cap=$(nvidia-smi $SMI_FILTER --query-gpu=compute_cap --format=csv,noheader \
        | tr -d '\r' | sort -u | head -1)

    ensure_repo_rebuild_allowed "$BUILD_DIR/gpu-burn" "gpu-burn" "$BUILD_DIR/gpu-burn" || return 1
    in_dir "$BUILD_DIR/gpu-burn" bash -c "
        set -euo pipefail
        make clean 2>/dev/null || true
        make -j$(nproc) COMPUTE='$compute_cap' CUDAPATH='$CUDA_HOME_DIR'
    " 2>&1 | tee -a "$LOG_FILE"
}

run_pytorch_stress() {
    run_pytorch_stress_for_duration "$BURN_DURATION"
}

write_pytorch_stress_script() {
    local duration_s="$1"
    local script="$2"
    cat > "$script" << PYEOF
import torch, time, sys

DURATION = ${duration_s}
SIZE = 8192
gpus = list(range(torch.cuda.device_count()))
if not gpus:
    print("ERROR: No CUDA GPUs found"); sys.exit(1)

print(f"Stressing {len(gpus)} GPU(s) for {DURATION}s with {SIZE}x{SIZE} BF16 GEMM...")
matrices = [
    (torch.randn(SIZE, SIZE, dtype=torch.bfloat16, device=f"cuda:{g}"),
     torch.randn(SIZE, SIZE, dtype=torch.bfloat16, device=f"cuda:{g}"))
    for g in gpus
]
start = time.time()
iters = 0
while time.time() - start < DURATION:
    for g, (a, b) in enumerate(matrices):
        with torch.cuda.device(g):
            torch.mm(a, b)
    for g in gpus:
        torch.cuda.synchronize(g)
    iters += 1
    if iters % 50 == 0:
        print(f"  {time.time()-start:.0f}s, {iters} iterations")
print(f"Stress complete: {iters} iterations — no errors.")
PYEOF
}

run_pytorch_stress_for_duration() {
    local duration_s="$1"
    local prepare_rc=0

    prepare_pytorch_runtime || prepare_rc=$?
    if [ "$prepare_rc" -eq 2 ]; then
        record_not_run "${RESULTS_STRESS_LABEL:-PyTorch fallback}" "$PYTORCH_RUNTIME_SKIP_REASON"
        log "  NOTE: PyTorch runtime unavailable — fallback stress is not being run."
        return 77
    fi
    if [ "$prepare_rc" -ne 0 ]; then
        return "$prepare_rc"
    fi

    if ! "$PYTORCH_VENV/bin/python" - <<'PY' >/dev/null 2>&1
import sys
import torch
sys.exit(0 if torch.cuda.is_available() and torch.cuda.device_count() > 0 else 1)
PY
    then
        record_not_run "${RESULTS_STRESS_LABEL:-PyTorch fallback}" "PyTorch CUDA runtime unavailable"
        log "  NOTE: CUDA-enabled PyTorch not available — fallback stress is not being run."
        return 77
    fi

    local script
    script=$(mktemp "${TMPDIR:-/tmp}/fulltest-gpu-stress.XXXXXX.py") || return 1
    write_pytorch_stress_script "$duration_s" "$script"
    local rc=0
    "$PYTORCH_VENV/bin/python" "$script" 2>&1 | tee -a "$LOG_FILE" || rc=$?
    rm -f "$script"
    return $rc
}

start_gpu_stress_backend() {
    local label="$1"
    local duration_s="$2"
    GPU_STRESS_BACKEND=""
    GPU_STRESS_PID=""

    if build_gpu_fryer && [ -f "$BUILD_DIR/gpu-fryer/gpu-fryer" ]; then
        log "  Using gpu-fryer (BF16, $((duration_s / 60)) min)"
        RESULTS_STRESS_LABEL="$label / gpu-fryer"
        GPU_STRESS_BACKEND="gpu-fryer"
        "$BUILD_DIR/gpu-fryer/gpu-fryer" --use-bf16 "$duration_s" \
            > >(tee -a "$LOG_FILE") 2>&1 &
        GPU_STRESS_PID=$!
        return 0
    fi
    record_not_run "${label} / gpu-fryer" "build unavailable; using fallback if available"

    if build_gpu_burn && [ -f "$BUILD_DIR/gpu-burn/gpu-burn" ]; then
        log "  Using gpu-burn (FP64, $((duration_s / 60)) min)"
        RESULTS_STRESS_LABEL="$label / gpu-burn"
        GPU_STRESS_BACKEND="gpu-burn"
        "$BUILD_DIR/gpu-burn/gpu-burn" -d -tc "$duration_s" \
            > >(tee -a "$LOG_FILE") 2>&1 &
        GPU_STRESS_PID=$!
        return 0
    fi
    record_not_run "${label} / gpu-burn" "build unavailable; using fallback if available"

    log "  gpu-fryer and gpu-burn unavailable — using PyTorch cuBLAS fallback."
    RESULTS_STRESS_LABEL="$label / PyTorch fallback"
    local prepare_rc=0
    prepare_pytorch_runtime || prepare_rc=$?
    if [ "$prepare_rc" -eq 2 ]; then
        record_not_run "$RESULTS_STRESS_LABEL" "$PYTORCH_RUNTIME_SKIP_REASON"
        log "  NOTE: PyTorch runtime unavailable — fallback stress is not being run."
        return 77
    fi
    if [ "$prepare_rc" -ne 0 ]; then
        return "$prepare_rc"
    fi
    if ! "$PYTORCH_VENV/bin/python" - <<'PY' >/dev/null 2>&1
import sys
import torch
sys.exit(0 if torch.cuda.is_available() and torch.cuda.device_count() > 0 else 1)
PY
    then
        record_not_run "$RESULTS_STRESS_LABEL" "PyTorch CUDA runtime unavailable"
        log "  NOTE: CUDA-enabled PyTorch not available — fallback stress is not being run."
        return 77
    fi

    local script
    script=$(mktemp "${TMPDIR:-/tmp}/fulltest-gpu-stress.XXXXXX.py") || return 1
    write_pytorch_stress_script "$duration_s" "$script"
    GPU_STRESS_BACKEND="pytorch"
    (
        "$PYTORCH_VENV/bin/python" "$script"
        rc=$?
        rm -f "$script"
        exit "$rc"
    ) > >(tee -a "$LOG_FILE") 2>&1 &
    GPU_STRESS_PID=$!
    return 0
}

calculate_stress_ng_vm_bytes() {
    local mem_total_kb vm_target_kb vm_per_worker_kb
    mem_total_kb=$(awk '/MemTotal:/ {print $2}' /proc/meminfo)
    vm_target_kb=$(( mem_total_kb * 70 / 100 ))
    vm_per_worker_kb=$(( vm_target_kb / 2 ))

    # Keep the memory pressure substantial but avoid a tiny default on small nodes.
    if [ "$vm_per_worker_kb" -lt 262144 ]; then
        vm_per_worker_kb=262144
    fi

    printf '%sK' "$vm_per_worker_kb"
}

start_cpu_ram_stress() {
    local duration_min="$1"
    local vm_bytes
    vm_bytes=$(calculate_stress_ng_vm_bytes)

    command -v stress-ng >/dev/null 2>&1 \
        || { log "  ERROR: stress-ng not found on PATH"; return 1; }

    log "  stress-ng profile: cpu=all cores, vm=2 workers, vm-bytes=${vm_bytes} each, timeout=${duration_min}m"
    stress-ng \
        --cpu 0 \
        --cpu-method all \
        --vm 2 \
        --vm-bytes "$vm_bytes" \
        --vm-method all \
        --vm-keep \
        --timeout "${duration_min}m" \
        --metrics-brief \
        > >(tee -a "$LOG_FILE") 2>&1 &
    CPU_RAM_STRESS_PID=$!
    return 0
}

log_sensor_snapshot() {
    local title="$1"
    command -v sensors >/dev/null 2>&1 || return 0

    log ""
    log "  ${title}"
    sensors 2>&1 | tee -a "$LOG_FILE"
    log ""
}

# Thresholds for thermal flagging during burn
readonly TEMP_WARN=87      # °C — flag as potential issue
readonly FAN_WARN=100      # % — flag as maxed out

# ─── Power anomaly detection (12V-2x6 connector early-warning) ──────────────
# Detects a GPU that is self-throttling against high power-input contact
# resistance: drawing significantly less power than its peers while its fan
# is at or near max, and its die paradoxically runs cooler than peers under
# the same workload. The driver does NOT report this as throttling, but it
# is a documented precursor to Xid 79 → Xid 154 → node reboot required,
# particularly under workloads with high transient current (integer/bitwise
# compute such as ECDSA/hashing).
#
# All thresholds overridable via environment.
readonly POWER_ANOMALY_DELTA_W="${POWER_ANOMALY_DELTA_W:-25}"     # W below peer median floor to flag a sample
readonly POWER_ANOMALY_DELTA_PCT="${POWER_ANOMALY_DELTA_PCT:-6}"   # % of peer median floor to flag a sample
readonly POWER_ANOMALY_FAN_PCT="${POWER_ANOMALY_FAN_PCT:-85}"     # fan % at/above to count toward anomaly
readonly POWER_ANOMALY_FRAC_PCT="${POWER_ANOMALY_FRAC_PCT:-50}"   # % of post-warmup samples that must be anomalous
readonly POWER_ANOMALY_WARMUP_S="${POWER_ANOMALY_WARMUP_S:-30}"   # ignore first N seconds of burn (ramp/startup)
readonly POWER_ANOMALY_AS_REMARK="${POWER_ANOMALY_AS_REMARK:-1}"  # 1 = record as remark only, 0 = fail the test

BURN_POWER_ANOMALY_RC=0
BURN_POWER_ANOMALY_FLAGGED_GPUS=""
BURN_TELEMETRY_FILE=""
STRESS_FAILURE_SCAN_START_LINE=1

# Match real kernel Xid lines only ("NVRM: Xid (PCI:...)"), not the word Xid in
# this script's own explanatory text (e.g. the power-anomaly advice).
stress_hard_failure_detected() {
    local start_line="${STRESS_FAILURE_SCAN_START_LINE:-1}"
    sed -n "${start_line},\$p" "$LOG_FILE" | grep -qiE \
        'Throttling HW: true|Thermal HW: true|HW_Slowdown|HW_Thermal|HW_PowerBrake|FAULTY|errors: [1-9]|CUDA error|cuBLAS|illegal memory access|device-side assert|segmentation fault|SIGSEGV|NVRM: Xid|Xid \(PCI:|fallen off the bus|panic|core dumped|fatal error|Traceback \(most recent call last\)|ModuleNotFoundError|RuntimeError|OutOfMemoryError|error while loading shared libraries|cannot open shared object' \
        || return 1
    return 0
}

stress_is_soft_gpu_fryer_warning() {
    [ "${GPU_STRESS_BACKEND:-}" = "gpu-fryer" ] || return 1
    ! stress_hard_failure_detected || return 1
    local start_line="${STRESS_FAILURE_SCAN_START_LINE:-1}"
    sed -n "${start_line},\$p" "$LOG_FILE" | grep -qiE \
        'gflops|tflops|flops|tdp|throttl|thermal|slowdown'
}

begin_stress_failure_scan() {
    local current_lines
    current_lines=$(wc -l < "$LOG_FILE" 2>/dev/null || echo 0)
    STRESS_FAILURE_SCAN_START_LINE=$((current_lines + 1))
}

# run_burn_monitor <burn_pid>
# Polls nvidia-smi every 5s while the burn PID is alive.
# Tracks per-GPU peak temp, peak fan, throttle events.
# Writes a formatted summary and sets BURN_THERMAL_RC=1 if any threshold crossed.
BURN_THERMAL_RC=0
run_burn_monitor() {
    local burn_pid="$1"
    local sample_interval=5
    # Per-target file: parallel single-GPU runs (gpu-bin.sh) must not share telemetry,
    # or the power-anomaly peer comparison mixes cards from other processes.
    local telemetry_file="$BUILD_DIR/_burn_telemetry${GPU_TARGET:+_gpu${GPU_TARGET//,/-}}.csv"
    ensure_build_dir_writable "writing burn telemetry" || return 1

    # Reset telemetry file for this run; analyse_power_anomalies will read it
    # at the end of the monitor. BURN_TELEMETRY_FILE is exported so other
    # functions can find it if needed.
    BURN_TELEMETRY_FILE="$telemetry_file"
    BURN_THERMAL_RC=0
    BURN_POWER_ANOMALY_RC=0
    BURN_POWER_ANOMALY_FLAGGED_GPUS=""
    : > "$telemetry_file" 2>/dev/null || {
        log "  WARN: cannot truncate $telemetry_file — power anomaly analysis may be skipped"
    }
    echo "elapsed_s,gpu_idx,temp_c,power_w,fan_pct,clk_sm_mhz" >> "$telemetry_file"

    # Header for the live telemetry log
    log ""
    log "  Thermal monitor (sample every ${sample_interval}s):"
    printf "  %-8s %-4s %-6s %-8s %-7s %-8s %s\n" \
        "Elapsed" "GPU" "Temp°C" "Power W" "Fan %" "SM MHz" "Throttle" \
        | tee -a "$LOG_FILE"

    # Per-GPU tracking arrays (indexed by GPU index)
    declare -A peak_temp peak_fan peak_power throttle_seen
    local gpu_idx
    for gpu_idx in $(nvidia-smi $SMI_FILTER --query-gpu=index --format=csv,noheader | tr -d '\r'); do
        peak_temp[$gpu_idx]=0
        peak_fan[$gpu_idx]=0
        peak_power[$gpu_idx]=0
        throttle_seen[$gpu_idx]="None"
    done

    local start_time
    start_time=$(date +%s)

    while kill -0 "$burn_pid" 2>/dev/null; do
        local now elapsed
        now=$(date +%s)
        elapsed=$(( now - start_time ))

        while IFS=, read -r gpu_idx temp power fan clk_sm throttle; do
            gpu_idx=$(echo "$gpu_idx" | xargs)
            temp=$(echo "$temp"       | xargs)
            power=$(echo "$power"     | xargs)
            fan=$(echo "$fan"         | xargs)
            clk_sm=$(echo "$clk_sm"   | xargs)
            throttle=$(echo "$throttle" | xargs)
            local throttle_decoded
            throttle_decoded=$(decode_throttle "$throttle")

            printf "  %-8s %-4s %-6s %-8s %-7s %-8s %s\n" \
                "${elapsed}s" "$gpu_idx" "$temp" "$power" "$fan" "$clk_sm" "$throttle_decoded" \
                | tee -a "$LOG_FILE"

            # Track peaks — strip units (°C, W, %) for numeric comparison
            local temp_val power_val fan_val clk_val
            temp_val="${temp//[^0-9]/}"
            power_val="${power//[^0-9.]/}"
            fan_val="${fan//[^0-9]/}"
            clk_val="${clk_sm//[^0-9]/}"

            # Append normalized numeric sample to CSV for post-burn analysis
            printf "%s,%s,%s,%s,%s,%s\n" \
                "$elapsed" "$gpu_idx" "${temp_val:-0}" "${power_val:-0}" "${fan_val:-0}" "${clk_val:-0}" \
                >> "$telemetry_file" 2>/dev/null || true

            if [ -n "$temp_val" ] && [ "$temp_val" -gt "${peak_temp[$gpu_idx]:-0}" ] 2>/dev/null; then
                peak_temp[$gpu_idx]=$temp_val
            fi
            if [ -n "$fan_val" ] && [ "$fan_val" -gt "${peak_fan[$gpu_idx]:-0}" ] 2>/dev/null; then
                peak_fan[$gpu_idx]=$fan_val
            fi
            if [ "$throttle_decoded" != "Not Active" ] && [ "$throttle_decoded" != "unknown" ]; then
                throttle_seen[$gpu_idx]="$throttle_decoded"
            fi
        done < <(nvidia-smi $SMI_FILTER \
            --query-gpu=index,temperature.gpu,power.draw,fan.speed,clocks.sm,clocks_throttle_reasons.active \
            --format=csv,noheader | tr -d '\r')

        sleep "$sample_interval"
    done

    # Print per-GPU peak summary
    log ""
    log "  ── Burn thermal summary ──────────────────────────────────────────"
    printf "  %-4s %-25s %8s %8s %s\n" \
        "GPU" "Name" "PeakTemp" "PeakFan" "Issues" | tee -a "$LOG_FILE"

    local gpu_name issues
    while IFS=, read -r gpu_idx gpu_name; do
        gpu_idx=$(echo "$gpu_idx"   | xargs)
        gpu_name=$(echo "$gpu_name" | xargs)
        issues=""

        local pt="${peak_temp[$gpu_idx]:-0}"
        local pf="${peak_fan[$gpu_idx]:-0}"
        local ts="${throttle_seen[$gpu_idx]:-None}"

        [ "$pt" -ge "$TEMP_WARN" ] 2>/dev/null && \
            issues+="TEMP ${pt}°C >= ${TEMP_WARN}°C (check thermal paste/airflow)  "
        [ "$pf" -ge "$FAN_WARN" ] 2>/dev/null && \
            issues+="FAN at ${pf}% (cooling at limit)  "
        [ "$ts" != "None" ] && \
            issues+="THROTTLE: $ts"

        [ -z "$issues" ] && issues="OK"

        printf "  %-4s %-25s %8s %8s %s\n" \
            "$gpu_idx" "$gpu_name" "${pt}°C" "${pf}%" "$issues" | tee -a "$LOG_FILE"

        # Set thermal RC if any GPU crossed a threshold
        if [[ "$issues" != "OK" ]]; then
            BURN_THERMAL_RC=1
        fi
    done < <(nvidia-smi $SMI_FILTER --query-gpu=index,name --format=csv,noheader | tr -d '\r')

    log "  ─────────────────────────────────────────────────────────────────"
    if [ "$BURN_THERMAL_RC" -eq 1 ]; then
        log "  WARNING: One or more GPUs exceeded thermal thresholds during burn."
        log "           Temp flag: >= ${TEMP_WARN}°C   Fan flag: >= ${FAN_WARN}%"
        log "           System passed compute test but cooling should be investigated."
    else
        log "  All GPUs within thermal limits during burn."
    fi
    log ""

    analyse_power_anomalies "$telemetry_file"
}

# ─────────────────────────────────────────────────────────────────────────────
# analyse_power_anomalies <telemetry_csv>
#
# Reads the per-sample telemetry CSV written by run_burn_monitor and detects
# GPUs whose sustained behaviour matches the connector-self-throttle signature:
#   1. power draw consistently >= POWER_ANOMALY_DELTA_W below the per-sample
#      median across all GPUs,
#   2. fan speed at or above POWER_ANOMALY_FAN_PCT in the same samples,
#   3. for at least POWER_ANOMALY_FRAC_PCT% of post-warmup samples.
#
# The driver does NOT report this as throttling, so it is invisible to
# clocks_throttle_reasons.active. This check is an early-warning signal for
# the 12V-2x6 / 12VHPWR connector failure mode that can precede Xid 79.
#
# Sets BURN_POWER_ANOMALY_RC=1 if any GPU is flagged.
# ─────────────────────────────────────────────────────────────────────────────
analyse_power_anomalies() {
    local csv_file="$1"
    BURN_POWER_ANOMALY_RC=0
    BURN_POWER_ANOMALY_FLAGGED_GPUS=""

    if [ ! -s "$csv_file" ]; then
        log "  Power anomaly check: skipped (no telemetry data)"
        return 0
    fi

    local sample_count gpu_count
    sample_count=$(($(wc -l < "$csv_file") - 1))
    gpu_count=$(awk -F, 'NR>1 { g[$2]=1 } END { n=0; for (k in g) n++; print n }' "$csv_file")

    if [ "$sample_count" -le 0 ] || [ "$gpu_count" -lt 3 ]; then
        log "  Power anomaly check: skipped (need >=3 GPUs and samples; have ${gpu_count} GPUs, ${sample_count} samples)"
        return 0
    fi

    local nonzero_fan_count
    nonzero_fan_count=$(awk -F, 'NR>1 && $5+0 > 0 { n++ } END { print n+0 }' "$csv_file")
    if [ "$nonzero_fan_count" -eq 0 ]; then
        log "  Power anomaly check: skipped (no fan telemetry — chassis-managed cooling or unavailable fan sensors)"
        return 0
    fi

    log ""
    log "  ── Power anomaly check (12V-2x6 connector early-warning) ────────"
    log "    Thresholds: power >= max(${POWER_ANOMALY_DELTA_W}W, ${POWER_ANOMALY_DELTA_PCT}% of peer median) below peer median,"
    log "                fan >= ${POWER_ANOMALY_FAN_PCT}%, sustained in >= ${POWER_ANOMALY_FRAC_PCT}% of samples,"
    log "                ignoring first ${POWER_ANOMALY_WARMUP_S}s of burn."

    local awk_out
    awk_out=$(LC_NUMERIC=C awk \
        -v delta_w="$POWER_ANOMALY_DELTA_W" \
        -v delta_pct="$POWER_ANOMALY_DELTA_PCT" \
        -v fan_pct="$POWER_ANOMALY_FAN_PCT" \
        -v frac_pct="$POWER_ANOMALY_FRAC_PCT" \
        -v warmup_s="$POWER_ANOMALY_WARMUP_S" \
        -F, '
        NR == 1 { next }
        {
            t = $1 + 0
            g = $2 + 0
            p = $4 + 0
            f = $5 + 0
            if (t < warmup_s) next
            powers[t SUBSEP g] = p
            fans[t SUBSEP g]   = f
            times[t] = 1
            gpus[g]  = 1
            sum_p[g] += p
            sum_f[g] += f
            n_g[g]++
        }
        END {
            for (g in gpus) { anom[g] = 0; tot[g] = 0; sum_delta[g] = 0 }
            for (t in times) {
                n = 0
                delete ps
                for (g in gpus) {
                    key = t SUBSEP g
                    if (key in powers) ps[++n] = powers[key]
                }
                if (n < 3) continue
                for (i = 2; i <= n; i++) {
                    v = ps[i]; j = i
                    while (j > 1 && ps[j-1] > v) { ps[j] = ps[j-1]; j-- }
                    ps[j] = v
                }
                if (n % 2 == 1) median = ps[(n+1)/2]
                else            median = (ps[n/2] + ps[n/2+1]) / 2
                threshold = delta_w
                pct_threshold = median * delta_pct / 100.0
                if (pct_threshold > threshold) threshold = pct_threshold

                for (g in gpus) {
                    key = t SUBSEP g
                    if (!(key in powers)) continue
                    tot[g]++
                    d = median - powers[key]
                    sum_delta[g] += d
                    if (d >= threshold && fans[key] >= fan_pct) anom[g]++
                }
            }

            flagged = 0
            flagged_list = ""
            n_keys = 0
            for (g in gpus) sorted[++n_keys] = g
            for (i = 2; i <= n_keys; i++) {
                v = sorted[i]; j = i
                while (j > 1 && sorted[j-1]+0 > v+0) { sorted[j] = sorted[j-1]; j-- }
                sorted[j] = v
            }
            for (i = 1; i <= n_keys; i++) {
                g = sorted[i]
                if (tot[g] == 0) continue
                pct  = (anom[g] * 100.0) / tot[g]
                avgp = sum_p[g] / n_g[g]
                avgf = sum_f[g] / n_g[g]
                avgd = sum_delta[g] / tot[g]
                status = "ok"
                if (pct >= frac_pct) { status = "FLAG"; flagged++; flagged_list = flagged_list (flagged_list ? "," : "") g }
                else if (anom[g] > 0) status = "transient"
                printf "GPU=%d status=%s anom=%d/%d pct=%.1f avg_power=%.1fW avg_fan=%.1f%% avg_delta_from_median=%.1fW\n", \
                    g, status, anom[g], tot[g], pct, avgp, avgf, avgd
            }
            print "TOTAL_FLAGGED=" flagged
            print "FLAGGED_GPUS=" flagged_list
        }
    ' "$csv_file")

    if [ -z "$awk_out" ]; then
        log "  Power anomaly check: no output from analyzer (skipped)"
        return 0
    fi

    local flagged=0
    local flagged_list=""
    printf "  %-4s %-10s %12s %14s %14s %18s\n" \
        "GPU" "Status" "Anom/Total" "AvgPower" "AvgFan" "AvgΔ-from-median" \
        | tee -a "$LOG_FILE"
    local line
    while IFS= read -r line; do
        case "$line" in
            GPU=*)
                local g s at pct avgp avgf avgd
                g=$(  echo "$line" | sed -n 's/.*GPU=\([0-9]*\).*/\1/p')
                s=$(  echo "$line" | sed -n 's/.*status=\([A-Za-z]*\).*/\1/p')
                at=$( echo "$line" | sed -n 's/.*anom=\([0-9]*\/[0-9]*\).*/\1/p')
                pct=$(echo "$line" | sed -n 's/.*pct=\([0-9.]*\).*/\1/p')
                avgp=$(echo "$line" | sed -n 's/.*avg_power=\([0-9.]*\)W.*/\1/p')
                avgf=$(echo "$line" | sed -n 's/.*avg_fan=\([0-9.]*\)%.*/\1/p')
                avgd=$(echo "$line" | sed -n 's/.*avg_delta_from_median=\([-0-9.]*\)W.*/\1/p')
                printf "  %-4s %-10s %12s %12sW %13s%% %16sW\n" \
                    "$g" "$s" "$at (${pct}%)" "$avgp" "$avgf" "$avgd" \
                    | tee -a "$LOG_FILE"
                ;;
            TOTAL_FLAGGED=*)
                flagged="${line#TOTAL_FLAGGED=}"
                ;;
            FLAGGED_GPUS=*)
                flagged_list="${line#FLAGGED_GPUS=}"
                ;;
        esac
    done <<< "$awk_out"
    BURN_POWER_ANOMALY_FLAGGED_GPUS="$flagged_list"

    log "  ─────────────────────────────────────────────────────────────────"
    if [ "$flagged" -gt 0 ]; then
        BURN_POWER_ANOMALY_RC=1
        log "  POWER ANOMALY DETECTED: ${flagged} GPU(s) showed the connector-self-throttle signature."
        [ -n "$flagged_list" ] && log "  Flagged GPU(s): ${flagged_list}"
        log ""
        log "  This signature (low power + high fan + cool die, sustained, no driver-reported throttle)"
        log "  is a documented precursor to Xid 79 GPU fall-off under production load. Most common"
        log "  cause is elevated contact resistance in the 12V-2x6 / 12VHPWR cable feeding the GPU."
        log ""
        log "  Recommended actions for any flagged GPU:"
        log "    1. Replace the 12V-2x6 power cable from PSU to that GPU position."
        log "    2. If multi-PSU, also move that GPU's input to a different PSU output."
        log "    3. Visually inspect the OLD cable's connectors at BOTH ends for:"
        log "       discolouration, recessed pins, partial melting, deformed plastic."
        log "    4. Re-run this test after the swap — anomaly should clear."
        log "    5. If anomaly persists after cable+PSU swap, the GPU-side connector"
        log "       socket may be damaged — RMA / retire that card."
        log ""
    else
        log "  Power balance OK across GPUs (no connector-self-throttle signature detected)."
    fi
    log ""
}

test_stress() {
    local label="Sustained Compute Stress"
    local duration_min burn_rc=0
    duration_min=$(echo "scale=1; $BURN_DURATION / 60" | bc)
    record_stress_activity_start
    begin_stress_failure_scan

    # Launch the burn tool in the background, monitor thermals alongside it,
    # then wait for it to finish and collect both the compute RC and thermal RC.
    local start_rc=0
    start_gpu_stress_backend "$label" "$BURN_DURATION" || start_rc=$?
    if [ "$start_rc" -ne 0 ]; then
        return "$start_rc"
    fi
    local burn_pid="$GPU_STRESS_PID"

    # Run thermal monitor alongside the burn; it exits when burn_pid dies
    run_burn_monitor "$burn_pid"

    # Collect burn tool exit code
    wait "$burn_pid" 2>/dev/null || burn_rc=$?

    # Only downgrade non-zero exit when gpu-fryer hits its known TDP/Gflops
    # performance warning with no hard errors or HW throttling.
    if [ "$burn_rc" -ne 0 ]; then
        if stress_is_soft_gpu_fryer_warning; then
            log "  WARN: gpu-fryer exited with code $burn_rc due to a TDP/Gflops performance warning."
            log "  No hardware-crash or HW-throttle indicators detected — treating as remark only."
            record_remark "Sustained Compute Stress: gpu-fryer TDP/Gflops performance warning only; treated as a remark."
        else
            log "  ERROR: Burn tool (${GPU_STRESS_BACKEND:-unknown}) exited with code $burn_rc"
            return 1
        fi
    fi
    if [ "$BURN_THERMAL_RC" -ne 0 ]; then
        log "  Compute: PASS  |  Thermals: WARNING (see summary above)"
        record_remark "Sustained Compute Stress: thermals crossed the warning threshold (temp >= ${TEMP_WARN}°C and/or fan >= ${FAN_WARN}%). Treated as a remark only."
    fi
    if [ "$BURN_POWER_ANOMALY_RC" -ne 0 ]; then
        if [ "$POWER_ANOMALY_AS_REMARK" = "1" ]; then
            log "  Compute: PASS  |  Power balance: ANOMALY (see summary above; recorded as remark per POWER_ANOMALY_AS_REMARK=1)"
        else
            log "  Compute: PASS  |  Power balance: FAIL (connector-self-throttle signature; see analysis above)"
        fi
        record_remark "Sustained Compute Stress: power anomaly on GPU(s) ${BURN_POWER_ANOMALY_FLAGGED_GPUS:-unknown} (connector-self-throttle signature) — see analysis above. Replace 12V-2x6 cable for affected GPU(s) before production."
        if [ "$POWER_ANOMALY_AS_REMARK" != "1" ]; then
            return 1
        fi
    fi
    return 0
}

test_node_stress() {
    local label="Node Stress (CPU + RAM + GPU)"
    local duration_min burn_rc=0 cpu_ram_rc=0
    local duration_s
    duration_min="$NODE_STRESS_MINUTES"
    duration_s=$(( duration_min * 60 ))
    record_stress_activity_start
    begin_stress_failure_scan

    log "  Running full-node stress for ${duration_min} minute(s)"
    log_sensor_snapshot "Initial sensors snapshot (if available):"

    if ! command -v stress-ng >/dev/null 2>&1; then
        record_not_run "$label" "stress-ng binary unavailable"
        log "  NOTE: stress-ng not found — node-wide stress is not being run."
        return 77
    fi

    start_cpu_ram_stress "$duration_min" || return 1
    local cpu_ram_pid="$CPU_RAM_STRESS_PID"

    local start_rc=0
    start_gpu_stress_backend "$label" "$duration_s" || start_rc=$?
    if [ "$start_rc" -ne 0 ]; then
        kill "$cpu_ram_pid" 2>/dev/null || true
        wait "$cpu_ram_pid" 2>/dev/null || true
        return "$start_rc"
    fi
    local burn_pid="$GPU_STRESS_PID"

    # Monitor the GPU burn while CPU/RAM stress runs in parallel.
    run_burn_monitor "$burn_pid"

    # Collect exit codes from both concurrent workloads.
    wait "$burn_pid" 2>/dev/null || burn_rc=$?
    wait "$cpu_ram_pid" 2>/dev/null || cpu_ram_rc=$?

    log_sensor_snapshot "Final sensors snapshot (if available):"

    if [ "$burn_rc" -ne 0 ]; then
        if stress_is_soft_gpu_fryer_warning; then
            log "  WARN: gpu-fryer exited with code $burn_rc due to a TDP/Gflops performance warning."
            log "  No hardware-crash or HW-throttle indicators detected — treating as remark only."
            record_remark "Node Stress: gpu-fryer TDP/Gflops performance warning only; treated as a remark."
        else
            log "  ERROR: GPU stress backend (${GPU_STRESS_BACKEND:-unknown}) exited with code $burn_rc"
            return 1
        fi
    fi

    if [ "$cpu_ram_rc" -ne 0 ]; then
        log "  ERROR: stress-ng exited with code $cpu_ram_rc"
        return 1
    fi

    if [ "$BURN_THERMAL_RC" -ne 0 ]; then
        log "  Compute: PASS  |  Thermals: WARNING (see summary above)"
        record_remark "Node Stress: thermals crossed the warning threshold (temp >= ${TEMP_WARN}°C and/or fan >= ${FAN_WARN}%). Treated as a remark only."
    fi
    if [ "$BURN_POWER_ANOMALY_RC" -ne 0 ]; then
        if [ "$POWER_ANOMALY_AS_REMARK" = "1" ]; then
            log "  Compute: PASS  |  Power balance: ANOMALY (see summary above; recorded as remark per POWER_ANOMALY_AS_REMARK=1)"
        else
            log "  Compute: PASS  |  Power balance: FAIL (connector-self-throttle signature; see analysis above)"
        fi
        record_remark "Node Stress: power anomaly on GPU(s) ${BURN_POWER_ANOMALY_FLAGGED_GPUS:-unknown} (connector-self-throttle signature) — see analysis above. Replace 12V-2x6 cable for affected GPU(s) before production."
        if [ "$POWER_ANOMALY_AS_REMARK" != "1" ]; then
            return 1
        fi
    fi

    return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# Summary
# ─────────────────────────────────────────────────────────────────────────────

test_post_stress_recovery() {
    local label="Post-Stress Recovery"
    local cooldown_s="${POST_STRESS_RECOVERY_COOLDOWN_SECONDS:-20}"
    local since_ts="${STRESS_ACTIVITY_START_TS:-}"
    local rc=0

    log "  Cooling down for ${cooldown_s} second(s) before recovery check"
    sleep "$cooldown_s"

    if [ -n "$since_ts" ]; then
        log "  Stress window start : $(date -u -d "@$since_ts" '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null || echo "$since_ts")"
    else
        log "  NOTE: No prior stress timestamp recorded; kernel-log scan is limited to the current runtime."
        record_remark "$label: no prior stress timestamp recorded; kernel-log scan limited to the current runtime."
    fi

    local gpu_count
    gpu_count=$(nvidia-smi $SMI_FILTER --query-gpu=uuid --format=csv,noheader 2>/dev/null | tr -d '\r' | grep -c '^GPU-' || true)
    if [ -z "$gpu_count" ] || [ "$gpu_count" -eq 0 ]; then
        log "  ERROR: nvidia-smi could not enumerate GPUs during recovery."
        return 1
    fi
    if [ "$gpu_count" -ne "$NUM_GPUS" ]; then
        log "  ERROR: GPU count changed after stress (expected $NUM_GPUS, found $gpu_count)."
        return 1
    fi

    if [ -n "$since_ts" ]; then
        if command -v journalctl >/dev/null 2>&1; then
            local journal_cmd=(journalctl -k --no-pager --since "@$since_ts")
            local kernel_errors
            kernel_errors=$("${journal_cmd[@]}" 2>/dev/null \
                | grep -Ei 'NVRM: Xid|Xid \(PCI:|fallen off the bus|GPU has fallen off the bus|PCIe Bus Error|nvrm.*error|nvidia.*error|segfault|fatal error|panic' \
                | tail -40)
            if [ -n "$kernel_errors" ]; then
                log "  ERROR: Kernel log showed recovery-window GPU errors:"
                log "$kernel_errors"
                return 1
            fi
        else
            record_remark "$label: kernel-log recovery scan unavailable (journalctl missing)."
        fi
    fi

    local recovery_lines
    if ! recovery_lines=$(nvidia-smi $SMI_FILTER \
        --query-gpu=index,name,temperature.gpu,power.draw,fan.speed,clocks.sm,clocks_throttle_reasons.active \
        --format=csv,noheader,nounits 2>/dev/null); then
        log "  ERROR: nvidia-smi recovery snapshot failed."
        return 1
    fi

    log "  Recovery snapshot:"
    while IFS=, read -r gpu_idx gpu_name temp power fan clk_sm throttle; do
        [ -n "$gpu_idx" ] || continue

        gpu_idx=$(echo "$gpu_idx" | xargs)
        gpu_name=$(echo "$gpu_name" | xargs)
        temp=$(echo "$temp" | xargs)
        power=$(echo "$power" | xargs)
        fan=$(echo "$fan" | xargs)
        clk_sm=$(echo "$clk_sm" | xargs)
        throttle=$(echo "$throttle" | xargs)
        local throttle_decoded
        throttle_decoded=$(decode_throttle "$throttle")

        local temp_val fan_val
        temp_val="${temp//[^0-9]/}"
        fan_val="${fan//[^0-9]/}"

        local issues=()
        local hard_issue=false
        if [ "$throttle_decoded" != "Not Active" ] && [ "$throttle_decoded" != "unknown" ]; then
            if echo "$throttle_decoded" | grep -q 'SW_Thermal'; then
                issues+=("soft thermal throttle still active (${throttle_decoded})")
            fi
            if echo "$throttle_decoded" | grep -Eq 'HW_Slowdown|HW_Thermal|HW_PowerBrake'; then
                issues+=("hard throttle still active (${throttle_decoded})")
                hard_issue=true
            fi
        fi
        if [ -n "$temp_val" ] && [ "$temp_val" -ge "$TEMP_WARN" ] 2>/dev/null; then
            issues+=("temp ${temp_val}°C >= ${TEMP_WARN}°C")
        fi
        if [ -n "$fan_val" ] && [ "$fan_val" -ge "$FAN_WARN" ] 2>/dev/null; then
            issues+=("fan ${fan_val}% >= ${FAN_WARN}%")
        fi

        if [ "${#issues[@]}" -eq 0 ]; then
            log "  GPU $gpu_idx ($gpu_name): OK — ${temp}°C, ${fan}, ${clk_sm} MHz, ${throttle_decoded}"
            continue
        fi

        local issue_text="${issues[*]}"
        if [ "$hard_issue" = true ]; then
            log "  ERROR: GPU $gpu_idx ($gpu_name): $issue_text"
            rc=1
        else
            log "  WARN: GPU $gpu_idx ($gpu_name): $issue_text"
            record_remark "$label: GPU $gpu_idx ($gpu_name) — $issue_text"
        fi
    done <<< "$recovery_lines"

    if [ "$rc" -eq 0 ]; then
        log "  Recovery check completed."
    fi
    return "$rc"
}

test_load_cycles() {
    local cycles="${GPU_LOAD_CYCLES:-5}" idle="${GPU_LOAD_IDLE_SECONDS:-5}" load="${GPU_LOAD_SECONDS:-10}"
    local value rc=0 script output budget
    for value in "$cycles" "$idle" "$load"; do
        if [[ ! "$value" =~ ^[1-9][0-9]{0,2}$ ]]; then
            log "  ERROR: GPU_LOAD_CYCLES / GPU_LOAD_IDLE_SECONDS / GPU_LOAD_SECONDS must be positive integers."
            return 1
        fi
    done
    if (( cycles > 100 || idle > 300 || load > 300 )); then
        log "  ERROR: Load-cycle limits are 100 cycles and 300 seconds per stage."
        return 1
    fi
    command -v timeout >/dev/null 2>&1 || { log "  ERROR: GNU timeout is required for load cycles."; return 1; }
    prepare_pytorch_runtime || rc=$?
    if [ "$rc" -eq 2 ]; then
        record_not_run "GPU Load Cycles" "$PYTORCH_RUNTIME_SKIP_REASON"
        TEST_WHOLE_NOT_RUN=true
        return 0
    fi
    [ "$rc" -eq 0 ] || return "$rc"
    script=$(mktemp "${TMPDIR:-/tmp}/fulltest-load-cycles.XXXXXX") || return 1
    output=$(mktemp "${TMPDIR:-/tmp}/fulltest-load-cycles-output.XXXXXX") || { rm -f "$script"; return 1; }
    cat > "$script" <<'PYLOAD'
import re
import shlex
import subprocess
import sys
import time

cycles, idle, load = map(int, sys.argv[1:4])
smi_args = shlex.split(sys.argv[4])
started = time.time()

def snapshot(stage, expected=None):
    result = subprocess.run(['nvidia-smi', *smi_args, '--query-gpu=uuid',
                             '--format=csv,noheader'], check=True,
                            capture_output=True, text=True, timeout=10)
    ids = sorted(line.strip() for line in result.stdout.splitlines() if line.strip())
    if not ids or len(set(ids)) != len(ids) or any(not x.startswith('GPU-') for x in ids):
        raise RuntimeError(f'{stage}: invalid or empty selected GPU inventory: {ids}')
    if expected is not None and ids != expected:
        raise RuntimeError(f'{stage}: selected GPU inventory changed: {expected} -> {ids}')
    print(f'{stage}: selected UUIDs {ids}', flush=True)
    return ids

def pci_addresses(text):
    # NVIDIA uses eight-digit domains; journal messages commonly use four.
    # Xid messages omit the function, so compare domain/bus/device triples.
    return {tuple(int(part, 16) for part in match)
            for match in re.findall(r'\b([0-9a-fA-F]{4,8}):([0-9a-fA-F]{2}):([0-9a-fA-F]{2})(?:\.[0-7])?\b', text)}

def kernel_scan():
    try:
        result = subprocess.run(['journalctl', '-k', '--since', f'@{int(started)}',
                                 '--no-pager', '-o', 'short-iso'],
                                capture_output=True, text=True, timeout=15)
        if result.returncode or re.search(r'permission|not seeing|no journal files', result.stderr, re.I):
            print('REMARK: load-cycle kernel scan unavailable: ' + result.stderr.strip(), flush=True)
            return
        errors = []
        for line in result.stdout.splitlines():
            gpu_error = re.search(r'\bXid\b|fallen off the bus', line, re.I)
            fatal_pcie = re.search(r'(?:PCIe|PCI|AER).*\bfatal\b',
                                   re.sub(r'\bnon[\s-]*fatal\b', '', line, flags=re.I), re.I)
            if not (gpu_error or fatal_pcie):
                continue
            addresses = pci_addresses(line)
            uuids = set(re.findall(r'GPU-[A-Za-z0-9-]+', line, re.I))
            if addresses & selected_bdfs or {x.lower() for x in uuids} & {x.lower() for x in expected}:
                errors.append(line)
            elif not addresses and not uuids:
                print('REMARK: unattributed load-cycle GPU/PCIe event; inspect kernel log: ' + line, flush=True)
        if errors:
            raise RuntimeError('New kernel GPU/PCIe errors:\n' + '\n'.join(errors[-40:]))
    except (FileNotFoundError, subprocess.TimeoutExpired) as exc:
        print(f'REMARK: load-cycle kernel scan unavailable: {exc}', flush=True)

try:
    expected = snapshot('initial')
    pci_result = subprocess.run(['nvidia-smi', *smi_args, '--query-gpu=pci.bus_id',
                                 '--format=csv,noheader'], check=True,
                                capture_output=True, text=True, timeout=10)
    selected_bdfs = pci_addresses(pci_result.stdout)
    if len(selected_bdfs) != len(expected):
        raise RuntimeError('Cannot identify PCI addresses of all selected GPUs')
    import torch
    if not torch.cuda.is_available() or torch.cuda.device_count() != len(expected):
        raise RuntimeError('PyTorch selected GPU count does not match nvidia-smi')
    torch.backends.cuda.matmul.allow_tf32 = False
    buffers = []
    for index in range(len(expected)):
        with torch.cuda.device(index):
            a = torch.full((1024, 1024), 0.01, device=f'cuda:{index}', dtype=torch.float32)
            buffers.append((a, a.clone(), torch.empty_like(a)))
    for index in range(len(expected)):
        torch.cuda.synchronize(index)
    for cycle in range(1, cycles + 1):
        snapshot(f'cycle {cycle} before idle', expected)
        time.sleep(idle)
        snapshot(f'cycle {cycle} before load', expected)
        deadline = time.monotonic() + load
        iterations = 0
        while iterations == 0 or time.monotonic() < deadline:
            # Launch every selected GPU before waiting on any device.
            for index, (a, b, out) in enumerate(buffers):
                with torch.cuda.device(index):
                    torch.mm(a, b, out=out)
            for index in range(len(expected)):
                torch.cuda.synchronize(index)
            iterations += 1
        for index, (_, _, out) in enumerate(buffers):
            if not torch.isfinite(out).all().item():
                raise RuntimeError(f'cycle {cycle}: non-finite GPU {index} output')
        snapshot(f'cycle {cycle} after load', expected)
        kernel_scan()
    snapshot('final', expected)
    kernel_scan()
    print(f'Completed {cycles} idle/load cycles with finite FP32 outputs.', flush=True)
except Exception as exc:
    print(f'ERROR: load cycles: {exc}', flush=True)
    sys.exit(1)
PYLOAD
    budget=$((cycles * (idle + load) + 120))
    log "  Running $cycles GPU idle/load cycles (${idle}s idle / ${load}s load; ${budget}s timeout)."
    timeout --kill-after=10 "${budget}s" "$PYTORCH_VENV/bin/python" -u "$script" \
        "$cycles" "$idle" "$load" "$SMI_FILTER" > "$output" 2>&1 || rc=$?
    cat "$output" | tee -a "$LOG_FILE"
    while IFS= read -r value; do
        [[ "$value" == REMARK:* ]] && record_remark "GPU Load Cycles: ${value#REMARK: }"
    done < "$output"
    rm -f "$script" "$output"
    if [ "$rc" -ne 0 ]; then
        log "  ERROR: GPU load cycles failed (exit $rc; 124/137 indicates timeout/forced termination)."
    fi
    return "$rc"
}

test_gpu_policy() {
    local label="GPU Policy"
    local strict="${GPU_POLICY_STRICT:-0}"
    local require_persistence="${GPU_POLICY_REQUIRE_PERSISTENCE:-0}"
    local max_idle_temp="${GPU_POLICY_MAX_IDLE_TEMP:-}"
    local min_power_limit="${GPU_POLICY_MIN_POWER_LIMIT_W:-}"
    local max_power_limit="${GPU_POLICY_MAX_POWER_LIMIT_W:-}"
    local configured=false
    local rc=0

    [ "$require_persistence" = 1 ] && configured=true
    [ -n "$max_idle_temp" ] && configured=true
    [ -n "$min_power_limit" ] && configured=true
    [ -n "$max_power_limit" ] && configured=true

    if [ "$configured" = false ]; then
        record_not_run "$label" "no GPU_POLICY_* thresholds configured"
        log "  NOTE: Set GPU_POLICY_REQUIRE_PERSISTENCE=1 and/or GPU_POLICY_MAX_IDLE_TEMP / GPU_POLICY_*_POWER_LIMIT_W to enable this test."
        return 77
    fi

    log "  Policy mode        : $([ "$strict" = 1 ] && echo strict || echo advisory)"
    log "  Persistence required: $([ "$require_persistence" = 1 ] && echo yes || echo no)"
    [ -n "$max_idle_temp" ] && log "  Max idle temp      : ${max_idle_temp}°C"
    [ -n "$min_power_limit" ] && log "  Min power limit    : ${min_power_limit}W"
    [ -n "$max_power_limit" ] && log "  Max power limit    : ${max_power_limit}W"

    local policy_lines
    if ! policy_lines=$(nvidia-smi $SMI_FILTER \
        --query-gpu=index,name,temperature.gpu,power.limit,persistence_mode,clocks_throttle_reasons.active \
        --format=csv,noheader,nounits 2>/dev/null); then
        log "  ERROR: nvidia-smi policy snapshot failed."
        return 1
    fi

    while IFS=, read -r gpu_idx gpu_name temp power_limit persistence throttle; do
        [ -n "$gpu_idx" ] || continue

        gpu_idx=$(echo "$gpu_idx" | xargs)
        gpu_name=$(echo "$gpu_name" | xargs)
        temp=$(echo "$temp" | xargs)
        power_limit=$(echo "$power_limit" | xargs)
        persistence=$(echo "$persistence" | xargs)
        throttle=$(echo "$throttle" | xargs)
        local throttle_decoded
        throttle_decoded=$(decode_throttle "$throttle")

        local issues=()
        if [ "$require_persistence" = 1 ] && [ "$persistence" != "Enabled" ]; then
            issues+=("persistence mode is ${persistence}")
        fi
        if [ -n "$max_idle_temp" ] && [[ "$temp" =~ ^[0-9]+([.][0-9]+)?$ ]] && awk -v val="$temp" -v max="$max_idle_temp" 'BEGIN { exit !(val + 0 > max + 0) }'; then
            issues+=("idle temp ${temp}°C > ${max_idle_temp}°C")
        fi
        if [ -n "$min_power_limit" ] && [[ "$power_limit" =~ ^[0-9]+([.][0-9]+)?$ ]] && awk -v val="$power_limit" -v min="$min_power_limit" 'BEGIN { exit !(val + 0 < min + 0) }'; then
            issues+=("power limit ${power_limit}W < ${min_power_limit}W")
        fi
        if [ -n "$max_power_limit" ] && [[ "$power_limit" =~ ^[0-9]+([.][0-9]+)?$ ]] && awk -v val="$power_limit" -v max="$max_power_limit" 'BEGIN { exit !(val + 0 > max + 0) }'; then
            issues+=("power limit ${power_limit}W > ${max_power_limit}W")
        fi
        if [ "$throttle_decoded" != "Not Active" ] && [ "$throttle_decoded" != "unknown" ]; then
            if echo "$throttle_decoded" | grep -Eq 'HW_Slowdown|HW_Thermal|HW_PowerBrake'; then
                issues+=("hard throttle active (${throttle_decoded})")
            elif echo "$throttle_decoded" | grep -q 'SW_Thermal'; then
                issues+=("soft thermal throttle active (${throttle_decoded})")
            else
                issues+=("throttle active (${throttle_decoded})")
            fi
        fi

        if [ "${#issues[@]}" -eq 0 ]; then
            log "  GPU $gpu_idx ($gpu_name): OK — temp ${temp}°C, power limit ${power_limit}W, persistence ${persistence}"
            continue
        fi

        local issue_text="${issues[*]}"
        if [ "$strict" = 1 ]; then
            log "  ERROR: GPU $gpu_idx ($gpu_name): $issue_text"
            rc=1
        else
            log "  WARN: GPU $gpu_idx ($gpu_name): $issue_text"
            record_remark "$label: GPU $gpu_idx ($gpu_name) — $issue_text"
        fi
    done <<< "$policy_lines"

    return "$rc"
}

print_summary() {
    log ""
    log "========================================"
    log "TEST SUMMARY"
    log "========================================"
    log "  Host     : $(hostname -f 2>/dev/null || hostname)"
    log "  IP(s)    : $(hostname -I 2>/dev/null | tr ' ' ',' | sed 's/,$//' || echo 'unknown')"
    log "  GPUs     : $GPU_NAMES"
    log "  Arch(es) : $CUDA_ARCH_LIST"
    log "  CUDA     : $CUDA_VERSION"
    log "  Log file : $LOG_FILE"
    log ""

    local pass_count=${#RESULTS_PASS[@]}
    local fail_count=${#RESULTS_FAIL[@]}
    local skip_count=${#RESULTS_SKIP[@]}
    local not_run_count=${#RESULTS_NOT_RUN[@]}
    local remark_count=${#RESULTS_REMARK[@]}
    local partial_count=${#RESULTS_PARTIAL[@]}

    if [ "$partial_count" -gt 0 ]; then
        log "  PARTIAL PASS / INCOMPLETE COVERAGE ($partial_count):"
        for r in "${RESULTS_PARTIAL[@]}"; do log "    !  $r"; done
        log ""
    fi

    if [ "$pass_count" -gt 0 ]; then
        log "  PASSED ($pass_count):"
        for r in "${RESULTS_PASS[@]}"; do log "    ✓  $r"; done
        log ""
    fi
    if [ "$skip_count" -gt 0 ]; then
        log "  SKIPPED ($skip_count):"
        for r in "${RESULTS_SKIP[@]}"; do log "    -  $r"; done
        log ""
    fi
    if [ "$not_run_count" -gt 0 ]; then
        log "  NOT BEING RUN ($not_run_count):"
        for r in "${RESULTS_NOT_RUN[@]}"; do log "    !  $r"; done
        log ""
    fi
    if [ "$fail_count" -gt 0 ]; then
        log "  FAILED ($fail_count):"
        for r in "${RESULTS_FAIL[@]}"; do log "    ✗  $r"; done
        log ""
        log "========================================"
        log "  RESULT: $fail_count test(s) FAILED"
        log "========================================"
    elif [ "$partial_count" -gt 0 ]; then
        log "========================================"
        log "  RESULT: NO FAILURES DETECTED; $partial_count test(s) WITH PARTIAL COVERAGE; $not_run_count test(s) NOT BEING RUN"
        log "========================================"
    elif [ "$not_run_count" -gt 0 ]; then
        log "========================================"
        log "  RESULT: $pass_count test(s) PASSED; $not_run_count test(s) NOT BEING RUN"
        log "========================================"
    else
        log "========================================"
        log "  RESULT: ALL $pass_count TESTS PASSED"
        log "========================================"
    fi

    if [ "$remark_count" -gt 0 ]; then
        log ""
        log "  REMARKS ($remark_count):"
        for r in "${RESULTS_REMARK[@]}"; do log "    -  $r"; done
    fi

    [ "$fail_count" -eq 0 ]
}

# ─────────────────────────────────────────────────────────────────────────────
# Argument parsing
# ─────────────────────────────────────────────────────────────────────────────

usage() {
    cat << EOF
Usage: $(basename "$0") [test...] [--burn-duration <s>] [--node-stress-minutes <m>] [--clean] [--list] [--help]

Available tests (default suite excludes tests marked optional or opt-in):
  preflight     Idle thermal baseline, persistence mode, driver state
  ecc           ECC error check (DC GPUs: fail on errors; GeForce: skip gracefully)
  pcie          PCIe link width/gen check — detects silent link degradation
  clocks        Clock speed under 30s load — detects thermal/power throttling
  nccl          NCCL all-reduce communication test
  cuda-samples  deviceQuery + p2pBandwidthLatencyTest
  nvbandwidth   Host<->device and device<->device memory bandwidth
  dcgm          DCGM diagnostics (skipped if dcgmi not installed)
  pytorch       FP32 DDP training: backward, optimizer, gradient/parameter agreement
  numerics      FP32/FP16/native BF16 correctness against CPU float64 reference
  code          CUDA int32 compute stress (code.cu) — loops across all visible GPUs
  memtest       cuda_memtest VRAM integrity (10 passes per GPU)
  stress        Sustained compute stress: gpu-fryer / gpu-burn / PyTorch
  node-stress   Node-wide stress: stress-ng CPU + RAM plus GPU burn
  post-stress-recovery  GPU recheck after stress: recovery, logs, throttle clear
  gpu-policy    Optional policy check: persistence / power limit / idle temp
  pcie-errors   PCIe replay-counter delta and kernel AER check (last in default suite)
  memory-health Opt-in ECC, retired-page, and row-remapper health check
  fabric-health Opt-in NVLink/NVSwitch state and error-counter delta check
  load-cycles   Opt-in idle/load cycling with GPU identity and new-error checks
  nccl-extended Opt-in all-gather/reduce-scatter correctness (2+ selected GPUs)

Options:
  --gpu <index[,index...]>   Target specific GPU(s) by index — single (3) or comma-separated (2,4,5)
  -<test>                    Exclude a named test from the run (for example: -code, -memtest, -stress)
  --exclude <test>           Exclude a named test from the run
  --burn-duration <seconds>  Duration for stress test (default: 300 = 5 min)
  --node-stress-minutes <m>  Duration for node-wide stress test (default: 5)
  --clean                    Delete all build artifacts and exit
  --list                     List available test names and exit
  --help, -h                 Show this help

Examples:
  ./fulltest.sh                              # run default tests on all GPUs
  ./fulltest.sh --gpu 3                      # run all tests on GPU 3 only
  ./fulltest.sh --gpu 2,4,5                  # run all tests on GPUs 2, 4, and 5
  ./fulltest.sh --gpu 2,4,5 memtest stress   # memtest + stress on GPUs 2, 4, 5
  ./fulltest.sh --gpu 3 memtest stress       # memtest + stress on GPU 3 only
  ./fulltest.sh code                         # CUDA int32 stress across all visible GPUs
  ./fulltest.sh -code                        # All default tests except code.cu
  ./fulltest.sh nccl pytorch -code           # Explicit tests without code.cu
  ./fulltest.sh node-stress                  # CPU + RAM + GPU stress, default 5 min
  ./fulltest.sh node-stress --node-stress-minutes 15
  ./fulltest.sh preflight ecc pcie clocks    # hardware health checks only
  ./fulltest.sh nccl pytorch                 # communication + framework only
  ./fulltest.sh stress --burn-duration 3600  # 1 hour stress test
  ./fulltest.sh post-stress-recovery          # recovery check after stress
  GPU_POLICY_REQUIRE_PERSISTENCE=1 ./fulltest.sh gpu-policy
  ./fulltest.sh pcie-errors memory-health fabric-health
  ./fulltest.sh --gpu 0,1 pytorch numerics    # training and numerical correctness
  ./fulltest.sh load-cycles nccl-extended    # opt-in transition and collective checks
  ./fulltest.sh --clean                      # wipe build/ and exit
  ./fulltest.sh --clean nccl                 # clean then run nccl
EOF
}

ALL_TESTS=(preflight ecc pcie clocks nccl cuda-samples nvbandwidth dcgm pytorch numerics code memtest stress node-stress post-stress-recovery gpu-policy pcie-errors memory-health fabric-health load-cycles nccl-extended)
DEFAULT_TESTS=(preflight ecc pcie clocks nccl cuda-samples nvbandwidth dcgm pytorch numerics code memtest stress node-stress post-stress-recovery pcie-errors)
SELECTED_TESTS=()
EXCLUDED_TESTS=()

is_valid_test_name() {
    local candidate="$1"
    local test_name
    for test_name in "${ALL_TESTS[@]}"; do
        [ "$test_name" = "$candidate" ] && return 0
    done
    return 1
}

apply_exclusions() {
    local filtered=()
    local test_name excluded_name skip

    for test_name in "${SELECTED_TESTS[@]}"; do
        skip=false
        for excluded_name in "${EXCLUDED_TESTS[@]}"; do
            if [ "$test_name" = "$excluded_name" ]; then
                skip=true
                break
            fi
        done
        [ "$skip" = true ] || filtered+=("$test_name")
    done

    SELECTED_TESTS=("${filtered[@]}")
}

# Two-pass parse: first pass handles --help/--list which exit immediately,
# second pass (index-based) handles --burn-duration which needs a lookahead value.
for arg in "$@"; do
    case "$arg" in
        --help|-h) usage; exit 0 ;;
        --list) echo "Available tests: ${ALL_TESTS[*]}"; exit 0 ;;
    esac
done

args=("$@")
i=0
while [ "$i" -lt "${#args[@]}" ]; do
    arg="${args[$i]}"
    case "$arg" in
        --help|-h)    usage; exit 0 ;;
        --list)       echo "Available tests: ${ALL_TESTS[*]}"; exit 0 ;;
        --clean)      CLEAN_BUILD=true ;;
        --gpu)
            i=$((i + 1))
            val="${args[$i]:-}"
            # Accept: single index (3), comma-separated (2,4,5), or spaced list quoted ("2 4 5")
            # Normalise spaces to commas
            val=$(echo "$val" | tr ' ' ',')
            if ! [[ "$val" =~ ^[0-9]+(,[0-9]+)*$ ]]; then
                echo "ERROR: --gpu requires one or more GPU indices (e.g. --gpu 3 or --gpu 2,4,5)" >&2
                exit 1
            fi
            GPU_TARGET="$val"
            ;;
        --exclude)
            i=$((i + 1))
            val="${args[$i]:-}"
            if [ -z "$val" ]; then
                echo "ERROR: --exclude requires a test name" >&2
                exit 1
            fi
            if ! is_valid_test_name "$val"; then
                echo "ERROR: --exclude unknown test: $val" >&2
                exit 1
            fi
            EXCLUDED_TESTS+=("$val")
            ;;
        --burn-duration)
            i=$((i + 1))
            val="${args[$i]:-}"
            if [[ ! "$val" =~ ^[0-9]+$ ]] || [ "$val" -lt 1 ]; then
                echo "ERROR: --burn-duration requires a positive integer (seconds)" >&2
                exit 1
            fi
            BURN_DURATION="$val"
            ;;
        --node-stress-minutes)
            i=$((i + 1))
            val="${args[$i]:-}"
            if [[ ! "$val" =~ ^[0-9]+$ ]] || [ "$val" -lt 1 ]; then
                echo "ERROR: --node-stress-minutes requires a positive integer (minutes)" >&2
                exit 1
            fi
            NODE_STRESS_MINUTES="$val"
            ;;
        preflight|ecc|pcie|clocks|nccl|cuda-samples|nvbandwidth|dcgm|pytorch|numerics|code|memtest|stress|node-stress|post-stress-recovery|gpu-policy|pcie-errors|memory-health|fabric-health|load-cycles|nccl-extended)
            SELECTED_TESTS+=("$arg") ;;
        -*)
            excluded="${arg#-}"
            if [ -z "$excluded" ]; then
                echo "Unknown argument: $arg" >&2; usage >&2; exit 1
            fi
            if ! is_valid_test_name "$excluded"; then
                echo "Unknown argument: $arg" >&2; usage >&2; exit 1
            fi
            EXCLUDED_TESTS+=("$excluded")
            ;;
        *)
            echo "Unknown argument: $arg" >&2; usage >&2; exit 1 ;;
    esac
    i=$((i + 1))
done

# Handle --clean
if [ "$CLEAN_BUILD" = true ]; then
    echo "Cleaning build directory: $BUILD_DIR"
    ensure_build_dir_writable "cleaning build artifacts" || exit 1
    rm -rf "$BUILD_DIR"
    mkdir -p "$BUILD_DIR"
    echo "Done."
    [ "${#SELECTED_TESTS[@]}" -eq 0 ] && exit 0
    echo "Proceeding with tests: ${SELECTED_TESTS[*]}"
    echo ""
fi

[ "${#SELECTED_TESTS[@]}" -eq 0 ] && SELECTED_TESTS=("${DEFAULT_TESTS[@]}")
if [ "${#EXCLUDED_TESTS[@]}" -gt 0 ]; then
    apply_exclusions
    echo "Excluding tests: ${EXCLUDED_TESTS[*]}"
    echo ""
fi

if [ "${#SELECTED_TESTS[@]}" -eq 0 ]; then
    echo "No tests remain after applying exclusions."
    exit 0
fi

# ─── Run ─────────────────────────────────────────────────────────────────────

detect_system

for test in "${SELECTED_TESTS[@]}"; do
    case "$test" in
        preflight)    run_test "Preflight (Thermal Baseline / Persistence / Driver)"  test_preflight   ;;
        ecc)          run_test "ECC Error Check"                                       test_ecc         ;;
        pcie)         run_test "PCIe Link Width / Generation"                          test_pcie        ;;
        clocks)       run_test "Clock Speed Under Load"                                test_clocks      ;;
        nccl)         run_test "NCCL All-Reduce Test"                                  test_nccl        ;;
        cuda-samples) run_test "CUDA Samples (deviceQuery / p2pBandwidthLatencyTest)"  test_cuda_samples ;;
        nvbandwidth)  run_test "NVBandwidth (GPU Memory Bandwidth)"                    test_nvbandwidth ;;
        dcgm)
            if command -v dcgmi &>/dev/null; then
                run_test "DCGM Diagnostics" test_dcgm
            else
                skip_test "DCGM Diagnostics" "dcgmi not found — install DCGM if needed (https://developer.nvidia.com/dcgm)"
            fi
            ;;
        pytorch)      run_test "PyTorch Distributed Training Correctness"             test_pytorch     ;;
        numerics)     run_test "GPU Numerical Correctness"                          test_numerics    ;;
        nccl-extended) run_test "Extended NCCL Collectives"                         test_nccl_extended ;;
        load-cycles)  run_test "GPU Idle-to-Load Cycles"                            test_load_cycles ;;
        code)         run_test "CUDA Int32 Compute Stress (code.cu)"                   test_cuda_code   ;;
        memtest)      run_test "cuda_memtest (GPU Memory Stress)"                      test_memtest     ;;
        stress)
            stress_min=$(echo "scale=1; $BURN_DURATION / 60" | bc)
            run_test "$RESULTS_STRESS_LABEL (${stress_min} min)"                       test_stress
            ;;
        node-stress)
            run_test "Node Stress (CPU + RAM + GPU) (${NODE_STRESS_MINUTES} min)"      test_node_stress
            ;;
        post-stress-recovery)
            run_test "Post-Stress Recovery"                                             test_post_stress_recovery
            ;;
        gpu-policy)
            run_test "GPU Policy"                                                        test_gpu_policy
            ;;
        pcie-errors)
            run_test "PCIe Error Delta"                                                  test_pcie_errors
            ;;
        memory-health)
            run_test "GPU Memory Health"                                                 test_memory_health
            ;;
        fabric-health)
            run_test "NVLink / NVSwitch Fabric Health"                                  test_fabric_health
            ;;
    esac
done

print_summary
