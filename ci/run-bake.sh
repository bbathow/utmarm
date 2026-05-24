#!/usr/bin/env bash
# Boot the freshly-built aarch64 VM under qemu, wait for cloud-init +
# provision.sh to finish, then power it down cleanly. Designed to run
# inside the GitHub Actions ARM runner (where /dev/kvm is available),
# but falls back to TCG so it can also be exercised on x86_64 hosts.
#
# Env:
#   DISK_GB          virtual disk size (must match build.sh)         [40]
#   BAKE_RAM_MB      RAM for the bake VM                             [4096]
#   BAKE_VCPUS       vCPUs for the bake VM                           [4]
#   BAKE_SSH_KEY     path to the ephemeral SSH PRIVATE key whose
#                    PUBLIC key was baked into seed.iso              [required]
#   BAKE_TIMEOUT_S   overall wall-clock budget (seconds)             [7200]
#   SSH_PORT         host port forwarded to guest :22                [2222]
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/build"

DISK_GB="${DISK_GB:-40}"
BAKE_RAM_MB="${BAKE_RAM_MB:-4096}"
BAKE_VCPUS="${BAKE_VCPUS:-4}"
BAKE_TIMEOUT_S="${BAKE_TIMEOUT_S:-14400}"  # 4h — TCG aarch64 can take 90+ min for the full provision
SSH_PORT="${SSH_PORT:-2222}"

[[ -n "${BAKE_SSH_KEY:-}" && -r "$BAKE_SSH_KEY" ]] \
  || { echo "BAKE_SSH_KEY must point to an SSH private key whose pubkey is baked into seed.iso" >&2; exit 1; }

DISK="$BUILD/disk-${DISK_GB}gb.qcow2"
SEED="$BUILD/seed.iso"
[[ -f "$DISK" && -f "$SEED" ]] || { echo "missing $DISK or $SEED — run ./build.sh first" >&2; exit 1; }

# Pick acceleration: HVF (macOS/Apple Silicon) > KVM (Linux) > TCG fallback.
# Under HVF/KVM, -cpu must be "host"; under TCG it's "max".
ACCEL=""
CPU="max"
if [[ "$(uname -s)" == "Darwin" ]] && sysctl -n kern.hv_support 2>/dev/null | grep -q '^1$'; then
  ACCEL="hvf"
  CPU="host"
  echo "==> Hypervisor.framework available — using hvf"
elif [[ -e /dev/kvm && -r /dev/kvm && -w /dev/kvm ]]; then
  ACCEL="kvm"
  CPU="host"
  echo "==> KVM available — using kvm"
else
  ACCEL="tcg,thread=multi"
  echo "==> no HW accel — falling back to TCG (multi-threaded, slow)"
fi

# UEFI firmware locations differ by distro / homebrew prefix
EFI=""
for cand in \
  /usr/share/qemu-efi-aarch64/QEMU_EFI.fd \
  /usr/share/AAVMF/AAVMF_CODE.fd \
  /usr/share/edk2/aarch64/QEMU_EFI.fd \
  /opt/homebrew/share/qemu/edk2-aarch64-code.fd \
  /usr/local/share/qemu/edk2-aarch64-code.fd; do
  [[ -f "$cand" ]] && { EFI="$cand"; break; }
done
[[ -n "$EFI" ]] || { echo "no aarch64 UEFI firmware found (Linux: apt install qemu-efi-aarch64; macOS: brew install qemu)" >&2; exit 1; }
echo "==> firmware: $EFI"

CONSOLE_LOG="$BUILD/bake-console.log"
QEMU_PID_FILE="$BUILD/qemu.pid"
QMP_SOCK="$BUILD/qmp.sock"
: > "$CONSOLE_LOG"

cleanup() {
  if [[ -f "$QEMU_PID_FILE" ]] && kill -0 "$(cat "$QEMU_PID_FILE")" 2>/dev/null; then
    echo "==> force-killing qemu (pid $(cat "$QEMU_PID_FILE"))"
    kill "$(cat "$QEMU_PID_FILE")" || true
    sleep 2
    kill -9 "$(cat "$QEMU_PID_FILE")" 2>/dev/null || true
  fi
  rm -f "$QMP_SOCK" "$QEMU_PID_FILE"
}
trap cleanup EXIT

echo "==> launching qemu-system-aarch64 (RAM ${BAKE_RAM_MB}M, vCPU $BAKE_VCPUS, accel $ACCEL, cpu $CPU)"
qemu-system-aarch64 \
  -name utmarm-bake \
  -machine virt,gic-version=max \
  -accel "$ACCEL" \
  -cpu "$CPU" \
  -smp "$BAKE_VCPUS" \
  -m "${BAKE_RAM_MB}M" \
  -bios "$EFI" \
  -drive "if=virtio,file=$DISK,format=qcow2,cache=writeback" \
  -drive "if=virtio,file=$SEED,format=raw,readonly=on" \
  -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22" \
  -device "virtio-net-pci,netdev=net0" \
  -device "virtio-rng-pci" \
  -display none \
  -serial "file:$CONSOLE_LOG" \
  -qmp "unix:$QMP_SOCK,server,nowait" \
  -pidfile "$QEMU_PID_FILE" \
  -daemonize

sleep 2
[[ -f "$QEMU_PID_FILE" ]] && kill -0 "$(cat "$QEMU_PID_FILE")" 2>/dev/null \
  || { echo "qemu failed to start"; tail -n 50 "$CONSOLE_LOG" || true; exit 1; }
echo "==> qemu pid: $(cat "$QEMU_PID_FILE")"

SSH_OPTS=(-i "$BAKE_SSH_KEY"
          -o StrictHostKeyChecking=no
          -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR
          -o ConnectTimeout=10
          -p "$SSH_PORT" dev@127.0.0.1)

start=$(date +%s)
elapsed() { echo $(( $(date +%s) - start )); }

# --- Phase 1: wait for SSH ---
echo "==> waiting for SSH on 127.0.0.1:${SSH_PORT} ..."
until ssh "${SSH_OPTS[@]}" -o BatchMode=yes true 2>/dev/null; do
  if (( $(elapsed) > BAKE_TIMEOUT_S )); then
    echo "TIMEOUT waiting for SSH"; tail -n 100 "$CONSOLE_LOG"; exit 1
  fi
  sleep 15
  printf '.'
done
echo " up after $(elapsed)s"

# --- Phase 2: wait for cloud-init to finish (then provision.sh) ---
# Three terminal states to watch for:
#   1. /var/lib/provisioned exists  -> success
#   2. cloud-init status == error   -> module(s) failed (e.g. provision.sh non-zero)
#   3. cloud-init status == done but no /var/lib/provisioned -> provision.sh failed silently
# Without (2)+(3), a broken provision.sh would just hang until BAKE_TIMEOUT_S.
echo "==> waiting for cloud-init + provision.sh ..."
fail_cloudinit() {
  echo
  echo "==> $1"
  ssh "${SSH_OPTS[@]}" 'sudo tail -n 120 /var/log/cloud-init-output.log' || true
  echo "---"
  ssh "${SSH_OPTS[@]}" 'sudo cloud-init status --long 2>/dev/null || true' || true
  exit 1
}
while true; do
  if ssh "${SSH_OPTS[@]}" 'test -f /var/lib/provisioned' 2>/dev/null; then
    echo
    echo "==> /var/lib/provisioned present after $(elapsed)s"
    break
  fi
  ci_status="$(ssh "${SSH_OPTS[@]}" 'sudo cloud-init status 2>/dev/null | awk "/^status:/ {print \$2}"' 2>/dev/null || echo "")"
  case "$ci_status" in
    error)    fail_cloudinit "cloud-init reported status: error" ;;
    done)     fail_cloudinit "cloud-init done but /var/lib/provisioned missing — provision.sh failed" ;;
  esac
  if (( $(elapsed) > BAKE_TIMEOUT_S )); then
    fail_cloudinit "TIMEOUT after ${BAKE_TIMEOUT_S}s"
  fi
  if [[ $(( $(elapsed) % 60 )) -lt 15 ]]; then
    ssh "${SSH_OPTS[@]}" 'sudo tail -n 3 /var/log/cloud-init-output.log 2>/dev/null | sed "s/^/  ci> /"' || true
  fi
  sleep 15
done

# --- Phase 3: quick smoke test ---
echo "==> smoke test"
ssh "${SSH_OPTS[@]}" '
  set -e
  echo "kernel: $(uname -r)"
  java -version 2>&1 | head -1
  go version
  python3 --version
  node -v
  gh --version | head -1
  sonar-scanner -v 2>&1 | grep -E "Scanner|Java" | head -2
  ls -l /var/lib/provisioned
'

# --- Phase 4: clean shutdown ---
echo "==> issuing poweroff"
ssh "${SSH_OPTS[@]}" 'sudo systemctl poweroff' || true

# wait up to 60s for qemu to exit
for _ in $(seq 1 30); do
  kill -0 "$(cat "$QEMU_PID_FILE")" 2>/dev/null || { echo "==> qemu exited cleanly"; rm -f "$QEMU_PID_FILE"; break; }
  sleep 2
done

if [[ -f "$QEMU_PID_FILE" ]] && kill -0 "$(cat "$QEMU_PID_FILE")" 2>/dev/null; then
  echo "==> qemu didn't exit, sending QMP system_powerdown"
  printf '{"execute":"qmp_capabilities"}{"execute":"system_powerdown"}' \
    | (command -v socat >/dev/null && socat - "UNIX-CONNECT:$QMP_SOCK" || nc -U "$QMP_SOCK") || true
  sleep 15
fi

echo "==> bake done"
