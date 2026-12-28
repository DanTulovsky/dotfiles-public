#!/bin/bash
#
# test_fedora_vm.sh
#
# Spins up a disposable Fedora 45 ARM64 KVM VM using QEMU (no libvirt needed)
# to test setup_fedora.sh end-to-end, including a second run for idempotency.
#
# Usage:
#   ./test_fedora_vm.sh [options]
#   ./test_fedora_vm.sh --reuse [--keep]           # Re-upload & re-run on existing VM/overlay
#   ./test_fedora_vm.sh --checkpoint [NAME]        # Save existing overlay as a reusable checkpoint
#   ./test_fedora_vm.sh --from-checkpoint [NAME]   # Boot a disposable overlay from a checkpoint
#   ./test_fedora_vm.sh --list-checkpoints         # List saved checkpoints
#   ./test_fedora_vm.sh --shell                    # SSH into running test VM
#   ./test_fedora_vm.sh --stop                     # Stop running test VM
#   ./test_fedora_vm.sh --clean                    # Stop VM & remove overlay/temp files (keeps base + checkpoints)
#   ./test_fedora_vm.sh --purge                    # Remove cached image, checkpoints, and run files
#
# Options:
#   --mode aurora|fedora       Simulate Aurora Fedora Remix (default) or stock Fedora
#   --with-kde                 Install kconfig/kwin/flatpak in VM before testing
#   --reuse                    Keep existing VM/overlay instead of recreating from base image
#   --save-checkpoint [NAME]   Save overlay as checkpoint NAME (default: default) after tests pass
#   --from-checkpoint [NAME]   Start a fresh disposable overlay backed by checkpoint NAME (default: default)
#   --keep                     Leave VM running after tests finish
#   --ram MB                   VM RAM in MiB (default: 4096)
#   --cpus N                   VM vCPU count (default: 4)
#   --port PORT                Host localhost SSH port (default: 2222)
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/dotfiles-fedora-vm"
RUN_DIR="${CACHE_DIR}/run"
CHECKPOINTS_DIR="${CACHE_DIR}/checkpoints"
IMAGE_NAME="Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2"
IMAGE_URL="https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/aarch64/images/${IMAGE_NAME}"
BASE_IMAGE="${CACHE_DIR}/${IMAGE_NAME}"
OVERLAY_IMAGE="${RUN_DIR}/overlay.qcow2"
VARS_IMAGE="${RUN_DIR}/QEMU_VARS.fd"
SEED_ISO="${RUN_DIR}/seed.iso"
PID_FILE="${RUN_DIR}/qemu.pid"
LOG_FILE="${RUN_DIR}/serial.log"
SSH_KEY="${CACHE_DIR}/vm_ed25519"
VM_USER="tester"

MODE="aurora"
WITH_KDE=true
KEEP_VM=false
REUSE_VM=false
SAVE_CHECKPOINT=""
FROM_CHECKPOINT=""
CHECKPOINT_NAME="default"
VM_RAM=4096
VM_CPUS=4
SSH_PORT=2222
ACTION="test"

show_help() {
  cat <<EOF
test_fedora_vm.sh — Disposable Fedora 45 ARM64 KVM VM for testing setup_fedora.sh

Usage:
  ./test_fedora_vm.sh [options]
  ./test_fedora_vm.sh --checkpoint [NAME]
  ./test_fedora_vm.sh --list-checkpoints
  ./test_fedora_vm.sh --shell | --stop | --clean | --purge

Run Modes (how disk state is handled):
  (default)                  Fresh run: wipes run/overlay.qcow2, creates a clean
                             overlay from the cached Fedora 45 cloud image (~570 MB),
                             and re-downloads/reinstalls everything. Fresh VMs enable
                             max_parallel_downloads=10 and keepcache=True in dnf.
  --reuse                    No checkpoint needed: keeps the existing run/overlay.qcow2
                             (and leaves the VM booted if already running), re-uploads
                             the setup scripts, and re-runs them in seconds. Mutates
                             the same VM disk across runs until wiped or run fresh.
  --from-checkpoint [NAME]   Clean fast run: boots a fresh disposable CoW overlay
                             backed by saved checkpoint NAME (default: default).
                             Repeated runs never modify the checkpoint itself.

Checkpoints (stored under ${CHECKPOINTS_DIR}):
  --save-checkpoint [NAME]   After a test run succeeds, sync & stop the VM and save
                             run/overlay.qcow2 as checkpoint NAME (default: default).
                             Uses btrfs reflink when possible (instant, near-zero space).
  --checkpoint [NAME]        Standalone: save the existing run/overlay.qcow2 right now
                             as checkpoint NAME (default: default), without running tests.
  --list-checkpoints         List saved checkpoints, sizes, and timestamps.

Actions:
  --shell                    SSH into the running test VM
  --stop                     Sync and stop the running test VM (keeps overlay on disk)
  --clean                    Stop VM and delete run/ (keeps base image + checkpoints)
  --purge                    Stop VM and delete everything under ${CACHE_DIR}

Options:
  --mode aurora|fedora       Simulate Aurora Fedora Remix (default) or stock Fedora
  --with-kde                 Install minimal kconfig/kwin/flatpak before testing (default)
  --no-kde                   Skip installing kconfig/kwin/flatpak before testing
  --keep                     Leave the VM running after tests finish
  --ram MB                   VM RAM in MiB (default: 4096)
  --cpus N                   VM vCPU count (default: 4)
  --port PORT                Host localhost SSH port (default: 2222)
  -h, --help                 Show this help message and exit

Common Workflows:
  # 1. Full fresh install and save a checkpoint for future runs
  ./test_fedora_vm.sh --save-checkpoint base

  # 2. Save the overlay left behind by a previous run
  ./test_fedora_vm.sh --checkpoint base

  # 3. Test script edits against a clean post-package VM (never alters 'base')
  ./test_fedora_vm.sh --from-checkpoint base

  # 4. Fastest edit-test loop without checkpoints (keeps VM booted)
  ./test_fedora_vm.sh --reuse --keep

  # 5. Verify stock Fedora skips setup_fedora.sh
  ./test_fedora_vm.sh --mode fedora
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)
      MODE="${2:-}"
      shift 2
      ;;
    --with-kde)
      WITH_KDE=true
      shift
      ;;
    --no-kde)
      WITH_KDE=false
      shift
      ;;
    --reuse)
      REUSE_VM=true
      shift
      ;;
    --save-checkpoint)
      if [[ $# -ge 2 && "${2:-}" != -* ]]; then
        SAVE_CHECKPOINT="$2"
        shift 2
      else
        SAVE_CHECKPOINT="default"
        shift
      fi
      ;;
    --from-checkpoint)
      if [[ $# -ge 2 && "${2:-}" != -* ]]; then
        FROM_CHECKPOINT="$2"
        shift 2
      else
        FROM_CHECKPOINT="default"
        shift
      fi
      ;;
    --checkpoint)
      ACTION="checkpoint"
      if [[ $# -ge 2 && "${2:-}" != -* ]]; then
        CHECKPOINT_NAME="$2"
        shift 2
      else
        CHECKPOINT_NAME="default"
        shift
      fi
      ;;
    --list-checkpoints)
      ACTION="list-checkpoints"
      shift
      ;;
    --keep)
      KEEP_VM=true
      shift
      ;;
    --ram)
      VM_RAM="${2:-}"
      shift 2
      ;;
    --cpus)
      VM_CPUS="${2:-}"
      shift 2
      ;;
    --port)
      SSH_PORT="${2:-}"
      shift 2
      ;;
    --shell)
      ACTION="shell"
      shift
      ;;
    --stop)
      ACTION="stop"
      shift
      ;;
    --clean)
      ACTION="clean"
      shift
      ;;
    --purge)
      ACTION="purge"
      shift
      ;;
    -h|--help)
      show_help
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [[ "$MODE" != "aurora" && "$MODE" != "fedora" ]]; then
  echo "Invalid --mode '$MODE' (expected 'aurora' or 'fedora')" >&2
  exit 1
fi

if [[ "$REUSE_VM" == "true" && -n "$FROM_CHECKPOINT" ]]; then
  echo "Cannot combine --reuse with --from-checkpoint" >&2
  exit 1
fi

log_info()    { echo -e "\033[34m[VM]\033[0m $*"; }
log_ok()      { echo -e "\033[32m[OK]\033[0m $*"; }
log_warn()    { echo -e "\033[33m[WARN]\033[0m $*"; }
log_err()     { echo -e "\033[31m[ERR]\033[0m $*" >&2; }

ssh_opts() {
  echo -o StrictHostKeyChecking=no \
       -o UserKnownHostsFile=/dev/null \
       -o LogLevel=ERROR \
       -o ConnectTimeout=5 \
       -i "$SSH_KEY" \
       -p "$SSH_PORT"
}

vm_ssh() {
  # shellcheck disable=SC2046
  ssh $(ssh_opts) "${VM_USER}@127.0.0.1" "$@"
}

# Allocate a pseudo-TTY when attached to a terminal so dnf5/flatpak/curl show live progress bars
vm_ssh_tty() {
  if [[ -t 1 ]]; then
    # shellcheck disable=SC2046
    ssh -t $(ssh_opts) "${VM_USER}@127.0.0.1" "$@"
  else
    vm_ssh "$@"
  fi
}

vm_scp() {
  # shellcheck disable=SC2046
  scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
      -i "$SSH_KEY" -P "$SSH_PORT" "$@"
}

vm_is_running() {
  if [[ -f "$PID_FILE" ]]; then
    local pid
    pid=$(cat "$PID_FILE" 2>/dev/null || true)
    [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
    return $?
  fi
  return 1
}

stop_vm() {
  if [[ -f "$PID_FILE" ]]; then
    local pid
    pid=$(cat "$PID_FILE" 2>/dev/null || true)
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      # Flush guest filesystem buffers before halting QEMU
      if [[ -f "$SSH_KEY" ]]; then
        vm_ssh 'sync' >/dev/null 2>&1 || true
      fi
      log_info "Stopping VM (PID ${pid})..."
      kill "$pid" 2>/dev/null || true
      for _ in $(seq 1 20); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.5
      done
      kill -9 "$pid" 2>/dev/null || true
    fi
    rm -f "$PID_FILE"
  fi
}

checkpoint_dir_for() {
  local name="$1"
  echo "${CHECKPOINTS_DIR}/${MODE}-${name}"
}

save_checkpoint() {
  local name="$1"
  local dest
  dest="$(checkpoint_dir_for "$name")"

  if [[ ! -f "$OVERLAY_IMAGE" || ! -f "$VARS_IMAGE" || ! -f "$SEED_ISO" ]]; then
    log_err "No existing VM overlay found in ${RUN_DIR} to checkpoint"
    exit 1
  fi

  stop_vm
  mkdir -p "$dest"

  local backing
  backing=$(qemu-img info --output=json "$OVERLAY_IMAGE" 2>/dev/null \
    | python3 -c 'import json, sys; print(json.load(sys.stdin).get("backing-filename", ""))' 2>/dev/null || true)

  local tmp_overlay="${dest}/overlay.qcow2.tmp"
  rm -f "$tmp_overlay"

  if [[ "$backing" == "$BASE_IMAGE" ]]; then
    log_info "Saving checkpoint '${MODE}-${name}' (reflink copy)..."
    cp --reflink=auto "$OVERLAY_IMAGE" "$tmp_overlay"
  else
    log_info "Saving checkpoint '${MODE}-${name}' (flattening diff against base image)..."
    qemu-img convert -O qcow2 -b "$BASE_IMAGE" -F qcow2 "$OVERLAY_IMAGE" "$tmp_overlay"
  fi

  mv "$tmp_overlay" "${dest}/overlay.qcow2"
  # If the active overlay was backed by the checkpoint we just replaced, rebase it onto the new one
  if [[ "$backing" == "${dest}/overlay.qcow2" ]]; then
    qemu-img create -q -f qcow2 -F qcow2 -b "${dest}/overlay.qcow2" "$OVERLAY_IMAGE"
  fi
  cp --reflink=auto "$VARS_IMAGE" "${dest}/QEMU_VARS.fd"
  cp --reflink=auto "$SEED_ISO" "${dest}/seed.iso"
  log_ok "Saved checkpoint '${MODE}-${name}' at ${dest} ($(du -sh "$dest" | awk '{print $1}'))"
}

list_checkpoints() {
  if [[ ! -d "$CHECKPOINTS_DIR" ]]; then
    log_info "No checkpoints saved yet (${CHECKPOINTS_DIR})"
    return 0
  fi
  local found=false
  for d in "$CHECKPOINTS_DIR"/*; do
    [[ -d "$d" && -f "$d/overlay.qcow2" ]] || continue
    found=true
    printf "  %-28s %6s  %s\n" "$(basename "$d")" "$(du -sh "$d" | awk '{print $1}')" "$(date -r "$d/overlay.qcow2" '+%Y-%m-%d %H:%M')"
  done
  if [[ "$found" == "false" ]]; then
    log_info "No checkpoints saved yet (${CHECKPOINTS_DIR})"
  fi
}

case "$ACTION" in
  shell)
    vm_ssh
    exit 0
    ;;
  stop)
    stop_vm
    log_ok "VM stopped"
    exit 0
    ;;
  checkpoint)
    save_checkpoint "$CHECKPOINT_NAME"
    exit 0
    ;;
  list-checkpoints)
    list_checkpoints
    exit 0
    ;;
  clean)
    stop_vm
    rm -rf "$RUN_DIR"
    log_ok "Cleaned run directory (kept cached image and checkpoints in ${CACHE_DIR})"
    exit 0
    ;;
  purge)
    stop_vm
    rm -rf "$CACHE_DIR"
    log_ok "Removed ${CACHE_DIR}"
    exit 0
    ;;
esac

cleanup() {
  if [[ "$KEEP_VM" == "false" ]]; then
    stop_vm
  fi
}
trap cleanup EXIT

# ==============================================================================
# 1. Host Prerequisites
# ==============================================================================

check_host_deps() {
  if [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
    log_err "/dev/kvm is missing or not writable — KVM acceleration required"
    exit 1
  fi

  local missing_pkgs=()
  command -v qemu-system-aarch64 >/dev/null 2>&1 || missing_pkgs+=(qemu-system-aarch64)
  command -v qemu-img >/dev/null 2>&1 || missing_pkgs+=(qemu-img)
  if [[ ! -f /usr/share/edk2/aarch64/QEMU_EFI-pflash.raw && ! -f /usr/share/AAVMF/AAVMF_CODE.fd && ! -f /usr/share/edk2/aarch64/QEMU_EFI.fd ]]; then
    missing_pkgs+=(edk2-aarch64)
  fi
  if ! command -v genisoimage >/dev/null 2>&1 && ! command -v mkisofs >/dev/null 2>&1 && ! command -v xorriso >/dev/null 2>&1; then
    missing_pkgs+=(genisoimage)
  fi

  if [[ ${#missing_pkgs[@]} -gt 0 ]]; then
    log_info "Installing missing host packages: ${missing_pkgs[*]}"
    sudo dnf install -y "${missing_pkgs[@]}"
  fi

  if [[ -f /usr/share/edk2/aarch64/QEMU_EFI-pflash.raw && -f /usr/share/edk2/aarch64/vars-template-pflash.raw ]]; then
    EFI_CODE="/usr/share/edk2/aarch64/QEMU_EFI-pflash.raw"
    EFI_VARS_SRC="/usr/share/edk2/aarch64/vars-template-pflash.raw"
  elif [[ -f /usr/share/AAVMF/AAVMF_CODE.fd && -f /usr/share/AAVMF/AAVMF_VARS.fd ]]; then
    EFI_CODE="/usr/share/AAVMF/AAVMF_CODE.fd"
    EFI_VARS_SRC="/usr/share/AAVMF/AAVMF_VARS.fd"
  elif [[ -f /usr/share/edk2/aarch64/QEMU_EFI.fd && -f /usr/share/edk2/aarch64/QEMU_VARS.fd ]]; then
    EFI_CODE="/usr/share/edk2/aarch64/QEMU_EFI.fd"
    EFI_VARS_SRC="/usr/share/edk2/aarch64/QEMU_VARS.fd"
  else
    log_err "Could not locate aarch64 UEFI firmware (install edk2-aarch64)"
    exit 1
  fi

  log_ok "Host KVM, QEMU, and UEFI firmware ready"
}

# ==============================================================================
# 2. Download Base Image & Prepare SSH Key
# ==============================================================================

prepare_assets() {
  mkdir -p "$CACHE_DIR"

  if [[ "$REUSE_VM" == "true" ]]; then
    if [[ ! -f "$OVERLAY_IMAGE" || ! -f "$VARS_IMAGE" || ! -f "$SEED_ISO" ]]; then
      log_err "--reuse requested, but no existing VM overlay found in ${RUN_DIR}"
      exit 1
    fi
    log_ok "Reusing existing VM overlay in ${RUN_DIR}"
    return 0
  fi

  stop_vm
  rm -rf "$RUN_DIR"
  mkdir -p "$RUN_DIR"

  if [[ ! -f "$BASE_IMAGE" ]]; then
    log_info "Downloading Fedora 45 Cloud Base image (~570 MB)..."
    local tmp="${BASE_IMAGE}.tmp"
    curl -fL -o "$tmp" "$IMAGE_URL"
    mv "$tmp" "$BASE_IMAGE"
    log_ok "Downloaded ${BASE_IMAGE}"
  else
    log_ok "Using cached image ${BASE_IMAGE}"
  fi

  if [[ ! -f "$SSH_KEY" ]]; then
    ssh-keygen -t ed25519 -f "$SSH_KEY" -N "" -q -C "dotfiles-vm-test"
  fi
}

# ==============================================================================
# 3. Build Disposable Overlay & Cloud-Init Seed ISO
# ==============================================================================

prepare_vm_disk() {
  if [[ "$REUSE_VM" == "true" ]]; then
    return 0
  fi

  if [[ -n "$FROM_CHECKPOINT" ]]; then
    local ckpt
    ckpt="$(checkpoint_dir_for "$FROM_CHECKPOINT")"
    if [[ ! -f "${ckpt}/overlay.qcow2" || ! -f "${ckpt}/QEMU_VARS.fd" || ! -f "${ckpt}/seed.iso" ]]; then
      log_err "Checkpoint '${MODE}-${FROM_CHECKPOINT}' not found in ${CHECKPOINTS_DIR}"
      list_checkpoints
      exit 1
    fi
    log_info "Creating disposable overlay from checkpoint '${MODE}-${FROM_CHECKPOINT}'..."
    qemu-img create -q -f qcow2 -F qcow2 -b "${ckpt}/overlay.qcow2" "$OVERLAY_IMAGE"
    cp --reflink=auto "${ckpt}/QEMU_VARS.fd" "$VARS_IMAGE"
    cp --reflink=auto "${ckpt}/seed.iso" "$SEED_ISO"
    log_ok "Prepared overlay disk from checkpoint '${MODE}-${FROM_CHECKPOINT}'"
    return 0
  fi

  log_info "Creating disposable qcow2 overlay (30G virtual size)..."
  qemu-img create -q -f qcow2 -F qcow2 -b "$BASE_IMAGE" "$OVERLAY_IMAGE" 30G
  cp "$EFI_VARS_SRC" "$VARS_IMAGE"

  local pubkey
  pubkey=$(cat "${SSH_KEY}.pub")

  cat >"${RUN_DIR}/meta-data" <<EOF
instance-id: dotfiles-test-$(date +%s)
local-hostname: fedora-test
EOF

  cat >"${RUN_DIR}/user-data" <<EOF
#cloud-config
users:
  - name: ${VM_USER}
    groups: [wheel]
    sudo: ["ALL=(ALL) NOPASSWD:ALL"]
    shell: /bin/bash
    ssh_authorized_keys:
      - ${pubkey}
ssh_pwauth: false
package_update: false
EOF

  local iso_tool
  if command -v genisoimage >/dev/null 2>&1; then
    iso_tool="genisoimage"
  elif command -v mkisofs >/dev/null 2>&1; then
    iso_tool="mkisofs"
  else
    iso_tool="xorriso -as mkisofs"
  fi

  # shellcheck disable=SC2086
  $iso_tool -quiet -output "$SEED_ISO" -volid cidata -joliet -rock \
    "${RUN_DIR}/user-data" "${RUN_DIR}/meta-data"
  log_ok "Prepared overlay disk and cloud-init seed ISO"
}

# ==============================================================================
# 4. Boot VM & Wait for SSH
# ==============================================================================

wait_for_ssh() {
  log_info "Waiting for SSH (serial log: ${LOG_FILE})..."
  for i in $(seq 1 120); do
    if vm_ssh 'true' >/dev/null 2>&1; then
      log_ok "VM is up and accepting SSH (~${i}s)"
      return 0
    fi
    sleep 1
  done

  log_err "Timed out waiting for SSH. Last lines of ${LOG_FILE}:"
  tail -n 30 "$LOG_FILE" >&2 || true
  exit 1
}

boot_vm() {
  if [[ "$REUSE_VM" == "true" ]] && vm_is_running; then
    if vm_ssh 'true' >/dev/null 2>&1; then
      log_ok "VM already running and accepting SSH"
      return 0
    fi
    wait_for_ssh
    return 0
  fi

  log_info "Booting Fedora 45 VM (${VM_CPUS} vCPUs, ${VM_RAM} MiB RAM, SSH port ${SSH_PORT})..."
  qemu-system-aarch64 \
    -name "dotfiles-fedora-test" \
    -machine virt,gic-version=host \
    -accel kvm \
    -cpu host \
    -smp "$VM_CPUS" \
    -m "$VM_RAM" \
    -drive "if=pflash,format=raw,readonly=on,file=${EFI_CODE}" \
    -drive "if=pflash,format=raw,file=${VARS_IMAGE}" \
    -drive "if=virtio,format=qcow2,file=${OVERLAY_IMAGE}" \
    -drive "if=virtio,format=raw,media=cdrom,readonly=on,file=${SEED_ISO}" \
    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22" \
    -device virtio-net-pci,netdev=net0 \
    -display none \
    -monitor none \
    -serial "file:${LOG_FILE}" \
    -daemonize \
    -pidfile "$PID_FILE"

  wait_for_ssh
}

# ==============================================================================
# 5. Provision & Run Tests
# ==============================================================================

run_tests() {
  log_info "Uploading setup scripts to VM..."
  vm_scp "${REPO_DIR}/setup_new.sh" "${REPO_DIR}/setup_fedora.sh" "${VM_USER}@127.0.0.1:~/"
  vm_ssh "chmod +x ~/setup_new.sh ~/setup_fedora.sh"

  if [[ "$REUSE_VM" == "false" && -z "$FROM_CHECKPOINT" ]]; then
    # Speed up dnf downloads, keep cached RPMs, and pin fast HTTPS mirrors (with CloudFront fallback)
    log_info "Configuring fast Fedora mirrors (constant.com + CloudFront fallback)..."
    vm_ssh 'sudo sh -c "grep -q max_parallel_downloads /etc/dnf/dnf.conf || printf \"\nmax_parallel_downloads=10\nkeepcache=True\n\" >> /etc/dnf/dnf.conf"'
    vm_ssh 'sudo mkdir -p /etc/dnf/repos.override.d && sudo tee /etc/dnf/repos.override.d/99-fast-mirrors.repo >/dev/null << "EOF"
[fedora]
metalink=
baseurl=https://fedora.mirror.constant.com/fedora/linux/releases/$releasever/Everything/$basearch/os/,https://d2lzkl7pfhq30w.cloudfront.net/pub/fedora/linux/releases/$releasever/Everything/$basearch/os/

[updates]
metalink=
baseurl=https://fedora.mirror.constant.com/fedora/linux/updates/$releasever/Everything/$basearch/,https://d2lzkl7pfhq30w.cloudfront.net/pub/fedora/linux/updates/$releasever/Everything/$basearch/
EOF'
  fi

  # Seed a sample ~/.profile with unguarded lines on fresh VMs (or if missing)
  vm_ssh 'if [ ! -f ~/.profile ]; then cat > ~/.profile << "EOF"
. "$HOME/.cargo/env"
export PYENV_ROOT="$HOME/.pyenv"
command -v pyenv >/dev/null || export PATH="$PYENV_ROOT/bin:$PATH"
eval "$(pyenv init -)"
. "$HOME/.atuin/bin/env"
if [[ ":${PATH}:" != *":${HOME}/.local/bin:"* ]]; then
    PATH="${HOME}/.local/bin:${PATH}"
fi
EOF
fi'

  if [[ "$MODE" == "aurora" ]]; then
    if ! vm_ssh "grep -qi 'aurora' /etc/os-release" >/dev/null 2>&1; then
      log_info "Mocking /etc/os-release as Aurora Fedora Remix..."
      vm_ssh 'sudo tee /etc/os-release >/dev/null << "EOF"
NAME="Aurora Fedora Remix"
VERSION="45"
ID=fedora
VERSION_ID=45
PRETTY_NAME="Aurora Fedora Remix 45"
VARIANT="Aurora Remix"
VARIANT_ID=aurora
EOF'
    fi
  else
    log_info "Keeping stock Fedora /etc/os-release (expecting setup_fedora.sh to skip)..."
  fi

  if [[ "$WITH_KDE" == "true" && "$MODE" == "aurora" ]]; then
    if ! vm_ssh 'command -v kwriteconfig6 >/dev/null 2>&1 && command -v flatpak >/dev/null 2>&1'; then
      log_info "Installing minimal KDE/Flatpak packages in VM (kconfig, kwin, flatpak)..."
      vm_ssh_tty "sudo dnf install -y kf6-kconfig flatpak kwin-common || sudo dnf install -y kf6-kconfig flatpak"
    else
      log_ok "Minimal KDE/Flatpak packages already installed"
    fi
  fi

  log_info "=== RUN 1: ~/setup_fedora.sh --verbose ==="
  vm_ssh_tty "~/setup_fedora.sh --verbose"

  if [[ "$MODE" == "fedora" ]]; then
    log_ok "Stock Fedora skip test finished!"
    return 0
  fi

  log_info "=== RUN 2 (idempotency check): ~/setup_fedora.sh ==="
  vm_ssh_tty "~/setup_fedora.sh"

  log_info "=== Verifying all installed items inside VM ==="
  vm_ssh '
    pass=0
    miss=0
    ok()   { echo "  [OK]   $1"; pass=$((pass+1)); }
    fail() { echo "  [MISS] $1"; miss=$((miss+1)); }
    skip() { echo "  [SKIP] $1"; }

    echo "-- DNF extra packages --"
    for p in chromium firefoxpwa ghostty heroic-games-launcher ladybird playerctl qrencode snapd strace tailscale vte291 widevine-installer; do
      rpm -q "$p" >/dev/null 2>&1 && ok "rpm:$p" || fail "rpm:$p"
    done

    echo "-- Local / built RPMs --"
    for p in littlesnitch slack; do
      rpm -q "$p" >/dev/null 2>&1 && ok "rpm:$p ($(rpm -q --qf "%{VERSION}" "$p"))" || fail "rpm:$p"
    done

    echo "-- DNF speed & mirror overrides --"
    for f in /etc/dnf/libdnf5.conf.d/99-parallel-downloads.conf /etc/dnf/repos.override.d/99-fast-mirrors.repo; do
      [ -f "$f" ] && ok "$f" || fail "$f"
    done

    echo "-- Flatpaks --"
    if command -v flatpak >/dev/null 2>&1; then
      for app in app.zen_browser.zen com.bilingify.readest com.hunterwittenborn.Alto com.onepassword.OnePassword dev.diegovsky.Riff dev.vencord.Vesktop it.mijorus.gearlever md.obsidian.Obsidian org.signal.Signal; do
        flatpak info "$app" >/dev/null 2>&1 && ok "flatpak:$app" || fail "flatpak:$app"
      done
      ov=$(flatpak override --user --show com.onepassword.OnePassword 2>/dev/null || true)
      if grep -q "!fallback-x11" <<<"$ov" && grep -q "x11;" <<<"$ov"; then
        ok "1Password X11 clipboard override"
      else
        fail "1Password X11 clipboard override"
      fi
    else
      skip "flatpak not installed"
    fi

    echo "-- CLI / manual tools --"
    for c in vicinae agy hermes; do
      if command -v "$c" >/dev/null 2>&1 || [ -x "$HOME/.local/bin/$c" ]; then
        ok "cmd:$c"
      else
        fail "cmd:$c"
      fi
    done

    echo "-- Antigravity App --"
    for f in "$HOME/.local/opt/antigravity/Antigravity.AppImage" "$HOME/.local/share/applications/antigravity-app.desktop" "$HOME/.local/share/icons/hicolor/512x512/apps/antigravity-app.png"; do
      [ -e "$f" ] && ok "$f" || fail "$f"
    done

    echo "-- Services & configs --"
    if systemctl is-enabled sshd >/dev/null 2>&1 && systemctl is-active sshd >/dev/null 2>&1; then
      ok "sshd enabled & active"
    else
      fail "sshd enabled & active"
    fi
    if /usr/bin/sh -n "$HOME/.profile" 2>/dev/null && grep -q "\[ -f" "$HOME/.profile"; then
      ok "~/.profile POSIX-safe"
    else
      fail "~/.profile POSIX-safe"
    fi
    for f in "$HOME/.local/bin/track-notifier" "$HOME/.config/systemd/user/track-notifier.service" "$HOME/.config/vicinae/settings.json"; do
      [ -f "$f" ] && ok "$f" || fail "$f"
    done

    echo "-- KDE configs --"
    if command -v kwriteconfig6 >/dev/null 2>&1; then
      [ "$(kreadconfig6 --file "$HOME/.config/kwinrulesrc" --group steam-borders --key decorationpolicy 2>/dev/null)" = "server" ] \
        && ok "kwinrulesrc steam-borders" || fail "kwinrulesrc steam-borders"
      [ "$(kreadconfig6 --file "$HOME/.config/kdeglobals" --group KScreen --key XwaylandClientsScale 2>/dev/null)" = "false" ] \
        && ok "kdeglobals XwaylandClientsScale=false" || fail "kdeglobals XwaylandClientsScale=false"
      if [ -f /usr/share/kwin/tabbox/big_icons/contents/ui/main.qml ]; then
        [ -f "$HOME/.local/share/kwin/tabbox/big_icons_hover/contents/ui/main.qml" ] \
          && ok "big_icons_hover QML" || fail "big_icons_hover QML"
        [ "$(kreadconfig6 --file "$HOME/.config/kwinrc" --group TabBox --key LayoutName 2>/dev/null)" = "big_icons_hover" ] \
          && ok "kwinrc LayoutName=big_icons_hover" || fail "kwinrc LayoutName=big_icons_hover"
      else
        skip "stock big_icons QML not installed"
      fi
    else
      skip "kwriteconfig6 not installed"
    fi

    echo "-- Summary: ${pass} passed, ${miss} missing --"
    if [ "$miss" -gt 0 ]; then
      echo "Check ~/.local/state/setup_fedora.log inside the VM for details."
      exit 1
    fi
  '

  log_ok "VM test completed — all checks passed!"
}

# ==============================================================================
# Main
# ==============================================================================

main() {
  check_host_deps
  prepare_assets
  prepare_vm_disk
  boot_vm
  run_tests

  if [[ -n "$SAVE_CHECKPOINT" ]]; then
    save_checkpoint "$SAVE_CHECKPOINT"
    if [[ "$KEEP_VM" == "true" ]]; then
      REUSE_VM=true
      boot_vm
    fi
  fi

  if [[ "$KEEP_VM" == "true" ]]; then
    echo ""
    log_info "VM left running (--keep). Useful commands:"
    echo "  $0 --reuse --keep   # Re-upload & re-run scripts in seconds"
    echo "  $0 --shell          # SSH into the VM"
    echo "  $0 --stop           # Stop the VM"
    echo "  $0 --checkpoint     # Save overlay as reusable checkpoint"
    echo "  $0 --clean          # Stop and remove overlay (keeps base + checkpoints)"
  fi
}

main "$@"
