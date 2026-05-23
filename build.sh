#!/usr/bin/env bash
# Build utmarm assets: a resized Debian 12 ARM64 qcow2 disk plus a
# cloud-init NoCloud seed.iso. Works on macOS (for local builds) and
# Linux (for the GitHub Actions pipeline).
#
# Usage:
#   DISK_GB=40 SSH_PUBKEY_FILE=~/.ssh/id_ed25519.pub ./build.sh
#
# Env (all optional, defaults shown):
#   DISK_GB=40                       resized virtual disk size
#   RAM_MB=4096                      hint printed to stdout; set in UTM GUI
#   SSH_PUBKEY_FILE=~/.ssh/id_ed25519.pub   one OR many keys (one per line)
#   DEBIAN_CHANNEL=bookworm          base distro codename
#   FORCE_DOWNLOAD=0                 set to 1 to re-download the base image
#   BAKE_IN_CI=0                     set to 1 to auto-run provision.sh from
#                                    cloud-init (used by ci/run-bake.sh)
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
BUILD="$ROOT/build"
SEED_SRC="$BUILD/seed-src"

DISK_GB="${DISK_GB:-40}"
RAM_MB="${RAM_MB:-4096}"
DEBIAN_CHANNEL="${DEBIAN_CHANNEL:-bookworm}"
SSH_PUBKEY_FILE="${SSH_PUBKEY_FILE:-$HOME/.ssh/id_ed25519.pub}"
FORCE_DOWNLOAD="${FORCE_DOWNLOAD:-0}"
BAKE_IN_CI="${BAKE_IN_CI:-0}"

IMG="debian-12-genericcloud-arm64.qcow2"
URL_BASE="https://cloud.debian.org/images/cloud/${DEBIAN_CHANNEL}/latest"

say() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# ---- preflight -------------------------------------------------------------

OS="$(uname -s)"
case "$OS" in
  Darwin) MKISOFS_PKG="cdrtools" ;;
  Linux)  MKISOFS_PKG="genisoimage / cloud-image-utils" ;;
  *)      die "unsupported OS: $OS" ;;
esac

need() { command -v "$1" >/dev/null 2>&1 || die "missing tool: $1  (install $2)"; }
need qemu-img qemu
need curl     curl
need python3  python3

# mkisofs / genisoimage / xorriso — first one wins
ISO_TOOL=""
for c in mkisofs genisoimage xorrisofs; do
  if command -v "$c" >/dev/null 2>&1; then ISO_TOOL="$c"; break; fi
done
[[ -n "$ISO_TOOL" ]] || die "missing ISO tool (mkisofs / genisoimage / xorrisofs) — install $MKISOFS_PKG"

# shasum (macOS) or sha512sum (Linux)
if command -v sha512sum >/dev/null 2>&1; then
  SUM_CMD=(sha512sum)
  SUM_CHECK_CMD=(sha512sum -c)
elif command -v shasum >/dev/null 2>&1; then
  SUM_CMD=(shasum -a 512)
  SUM_CHECK_CMD=(shasum -a 512 -c)
else
  die "no SHA-512 tool"
fi

[[ -r "$SSH_PUBKEY_FILE" ]] \
  || die "SSH public key file not found: $SSH_PUBKEY_FILE  (generate with: ssh-keygen -t ed25519)"

mkdir -p "$BUILD" "$SEED_SRC"

# ---- download + verify base image -----------------------------------------

cd "$BUILD"

if [[ "$FORCE_DOWNLOAD" == "1" || ! -f "$IMG" ]]; then
  say "downloading $IMG"
  curl -fL --progress-bar -o "$IMG" "$URL_BASE/$IMG"
fi

say "fetching checksums"
curl -fsSL -o SHA512SUMS "$URL_BASE/SHA512SUMS"

say "verifying SHA512"
grep " $IMG\$" SHA512SUMS > expected.sha512 \
  || die "no checksum line for $IMG in SHA512SUMS"
"${SUM_CHECK_CMD[@]}" expected.sha512 \
  || die "checksum mismatch for $IMG"

# ---- resize disk -----------------------------------------------------------

WORK_DISK="disk-${DISK_GB}gb.qcow2"
say "copying base → $WORK_DISK and resizing to ${DISK_GB}G"
cp "$IMG" "$WORK_DISK"
qemu-img resize "$WORK_DISK" "${DISK_GB}G"

# ---- render cloud-init user-data ------------------------------------------

say "rendering cloud-init payload (pubkeys: $SSH_PUBKEY_FILE, bake_in_ci=$BAKE_IN_CI)"
cp "$ROOT/cloud-init/meta-data" "$SEED_SRC/meta-data"

python3 - "$ROOT/cloud-init/user-data.tmpl" "$SSH_PUBKEY_FILE" "$SEED_SRC/user-data" "$BAKE_IN_CI" <<'PY'
import sys, pathlib
tmpl_path, keys_path, out_path, bake = sys.argv[1:5]
tmpl = pathlib.Path(tmpl_path).read_text()
keys = [k.strip() for k in pathlib.Path(keys_path).read_text().splitlines() if k.strip()]
if not keys:
    sys.exit("no SSH public keys found in " + keys_path)
keys_block = "\n".join(f"      - {k}" for k in keys)
ci_runcmd = "  - [ /usr/local/sbin/provision.sh ]" if bake == "1" else ""
out = (tmpl
       .replace("__SSH_KEYS_BLOCK__", keys_block)
       .replace("__CI_BAKE_RUNCMD__", ci_runcmd))
pathlib.Path(out_path).write_text(out)
PY

# ---- build seed.iso (NoCloud) ---------------------------------------------

say "building seed.iso (NoCloud) with $ISO_TOOL"
rm -f seed.iso
"$ISO_TOOL" -quiet -output seed.iso \
  -volid CIDATA -joliet -rock \
  "$SEED_SRC/user-data" "$SEED_SRC/meta-data"

# ---- summary ---------------------------------------------------------------

say "build complete"
cat <<EOF

  disk image : $BUILD/$WORK_DISK   ($(du -h "$WORK_DISK" | awk '{print $1}'))
  seed ISO   : $BUILD/seed.iso     ($(du -h seed.iso     | awk '{print $1}'))
  SSH user   : dev   (key auth, no password)
  Bake in CI : $BAKE_IN_CI
  Suggested  : RAM ${RAM_MB} MB · vCPU 2 · disk ${DISK_GB} GB

Next (local):
  1. AirDrop the two files above to the iPad → "Save to Files".
  2. In UTM SE → '+' → Emulate → Linux → manually configure per README.md.
  3. Boot, watch the serial console for cloud-init 'final_message'.
  4. SSH from Terminus: ssh dev@127.0.0.1 -p 2222
  5. If BAKE_IN_CI=0: tmux new -s prov && sudo /usr/local/sbin/provision.sh
EOF
