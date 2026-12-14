#!/usr/bin/env bash
# Build a T2-Mac Linux kernel with the pcie_acs_override= patch, as Debian packages.
#
# Run on a Debian/Proxmox host (works from any directory). Output: ./build/*.deb
#
#   LOCALVERSION=-1-t2-acs ./scripts/build.sh          # kernel version follows the t2linux patch set
#   KVER=6.18.65 T2_BRANCH=6.18 ./scripts/build.sh      # pin explicitly
#   PREPARE_ONLY=1 ./scripts/build.sh      # fetch + patch + configure, don't compile
set -euo pipefail

KVER="${KVER:-}"
T2_BRANCH="${T2_BRANCH:-6.18}"
LOCALVERSION="${LOCALVERSION:--1-t2-acs}"
JOBS="${JOBS:-$(( $(nproc) * 2 / 3 ))}"
BASE_CONFIG="${BASE_CONFIG:-}"
PREPARE_ONLY="${PREPARE_ONLY:-0}"

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${WORK:-$REPO/build}"
mkdir -p "$WORK"
cd "$WORK"

log() { printf '\n==> %s\n' "$*"; }

log "Installing build dependencies"
if [ "$(id -u)" -eq 0 ] && [ "${SKIP_DEPS:-0}" != 1 ]; then
  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    build-essential bc bison flex libssl-dev libelf-dev libncurses-dev dwarves \
    rsync cpio kmod dpkg-dev debhelper fakeroot zstd xz-utils git libdw-dev lz4 patch curl
fi

log "Fetching the t2linux patch set ($T2_BRANCH)"
[ -d linux-t2-patches ] || git clone -q --depth 1 -b "$T2_BRANCH" \
  https://github.com/t2linux/linux-t2-patches.git

# The t2linux patches are developed against one specific stable release
# (see their `version` file); newer stable releases can break the HID patches.
[ -n "$KVER" ] || KVER="$(sed -n 's/^KVER=//p' linux-t2-patches/version)"
SRC="$WORK/linux-$KVER"

log "Fetching Linux $KVER"
major="v${KVER%%.*}.x"
[ -f "linux-$KVER.tar.xz" ] || curl -fL -o "linux-$KVER.tar.xz" \
  "https://cdn.kernel.org/pub/linux/kernel/$major/linux-$KVER.tar.xz"
rm -rf "$SRC"
tar xf "linux-$KVER.tar.xz"

log "Applying t2linux patches"
cd "$SRC"
# Some t2linux patches are multi-commit series touching the same files, so
# they must be applied for real (a --dry-run can't see earlier sub-patches).
for p in ../linux-t2-patches/*.patch; do
  name="$(basename "$p")"
  if patch -Np1 -s --no-backup-if-mismatch < "$p"; then
    echo "applied   $name"
  else
    echo "FAILED    $name -- try KVER=\$(sed -n 's/^KVER=//p' $WORK/linux-t2-patches/version)" >&2
    exit 1
  fi
done

log "Applying local patches"
for p in "$REPO"/patches/*.patch; do
  patch -Np1 < "$p"
done

log "Configuring"
if [ -z "$BASE_CONFIG" ]; then
  BASE_CONFIG="$REPO/config/t2-base.config"
  [ -f "$BASE_CONFIG" ] || BASE_CONFIG="/boot/config-$(uname -r)"
fi
cp "$BASE_CONFIG" .config
[ -f ../linux-t2-patches/extra_config ] && cat ../linux-t2-patches/extra_config >> .config
scripts/config --set-str LOCALVERSION "$LOCALVERSION"
scripts/config --disable LOCALVERSION_AUTO
scripts/config --disable DEBUG_INFO_BTF --disable DEBUG_INFO_DWARF5 --disable DEBUG_INFO_DWARF4 \
  --disable DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT --enable DEBUG_INFO_NONE
scripts/config --set-str SYSTEM_TRUSTED_KEYS "" --set-str SYSTEM_REVOCATION_KEYS ""
make olddefconfig
cp .config "$WORK/final.config"

if [ "$PREPARE_ONLY" = 1 ]; then log "PREPARE_ONLY set: stopping before compile"; exit 0; fi

log "Building with $JOBS jobs"
nice -n 10 make -j"$JOBS" KDEB_PKGVERSION="${KVER}-1+acs1" bindeb-pkg
mkdir -p "$REPO/build/out"
mv ../*.deb "$REPO/build/out/" 2>/dev/null || true
log "Done: $(ls "$REPO/build/out")"
