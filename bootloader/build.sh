#!/usr/bin/env bash
# Build the minimal firmware-resident trampoline kernel for the TR3600.
#
# This intentionally does not build OpenWrt packages or a root filesystem:
# only the kernel Image and dtb are needed. The full bootloader .config is
# appended after OpenWrt's generic/subtarget fragments so it wins.
#
# Outputs in dist/:
#   tr3600-bootloader-<ver>.tar.zst
#   tr3600-bootloader-<ver>.tar.zst.sha256
#   manifest.json
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${WORK:-$ROOT/work}"
DIST="$ROOT/dist"
JOBS="${JOBS:-$(nproc)}"
REV="$(tr -d '[:space:]' < "$ROOT/openwrt-rev")"
OW="$WORK/openwrt"

log() { printf '>>> %s\n' "$*"; }

rm -rf "$DIST"
mkdir -p "$DIST" "$WORK"

log "fetching openwrt $REV"
if [ ! -d "$OW/.git" ]; then
  git init -q "$OW"
  git -C "$OW" remote add origin https://github.com/openwrt/openwrt.git
fi
git -C "$OW" fetch -q --depth 1 origin "$REV"
git -C "$OW" checkout -q -f FETCH_HEAD
git -C "$OW" clean -qfd

log "adding TR3600 dts and device definition"
cp "$ROOT/dts/mt7987.dtsi" \
   "$ROOT/dts/mt7987a.dtsi" \
   "$ROOT/dts/mt7987b.dtsi" \
   "$ROOT/dts/mt7987b-cudy-tr3600-v1.dts" \
   "$OW/target/linux/mediatek/dts/"
cat "$ROOT/patches/tr3600-device.mk" >> "$OW/target/linux/mediatek/image/filogic.mk"

# OpenWrt's kernel config is a merge of generic + subtarget fragments. Append
# the complete bootloader config to both so it is the last value seen.
log "applying bootloader kernel config"
cat "$ROOT/bootloader/kernel.config" >> "$OW/target/linux/generic/config-6.18"
cat "$ROOT/bootloader/kernel.config" >> "$OW/target/linux/mediatek/filogic/config-6.18"

{
  echo "CONFIG_TARGET_mediatek=y"
  echo "CONFIG_TARGET_mediatek_filogic=y"
  echo "CONFIG_TARGET_mediatek_filogic_DEVICE_cudy_tr3600-v1=y"
  # No OpenWrt initramfs image; its compression choice would append RD_*
  # values after our kernel config and disable RD_GZIP.
  echo "# CONFIG_TARGET_ROOTFS_INITRAMFS is not set"
  echo "# CONFIG_TARGET_ROOTFS_INITRAMFS_SEPARATE is not set"
  # Kernel/Configure appends CONFIG_KERNEL_* from .config after the kernel
  # fragments; KERNEL_DEVTMPFS defaults to n and would turn DEVTMPFS back off.
  echo "CONFIG_KERNEL_DEVTMPFS=y"
} >> "$OW/.config"

# Cache-restored build artifacts are newer than the fresh checkout; make
# would otherwise rebuild everything. Age the sources so the cache wins.
find "$OW" \
  \( -path "$OW/build_dir" -o -path "$OW/staging_dir" -o -path "$OW/dl" \
     -o -path "$OW/tmp" -o -path "$OW/.git" \) -prune \
  -o -type f -exec touch -d "2000-01-01" {} + 2>/dev/null || true

log "make defconfig"
make -C "$OW" defconfig
grep -q "CONFIG_TARGET_mediatek_filogic_DEVICE_cudy_tr3600-v1=y" "$OW/.config" || {
  echo "device not selected in .config" >&2
  exit 1
}

# prepare == target/stamp-compile: toolchain + target kernel, no packages.
log "building bootloader kernel (jobs=$JOBS)"
if ! make -C "$OW" -j"$JOBS" V=s prepare > "$WORK/build.log" 2>&1; then
  echo "---- build failed, last 200 lines ----"
  tail -200 "$WORK/build.log"
  echo "---- error lines ----"
  grep -nE "(^| )error:|Error [0-9]|failed" "$WORK/build.log" | tail -40 || true
  exit 1
fi
tail -20 "$WORK/build.log"

KDIR=$(echo "$OW"/build_dir/target-*/linux-mediatek_filogic)
[ -d "$KDIR" ] || { echo "kernel build dir not found" >&2; exit 1; }
LINUX_DIR=$(echo "$KDIR"/linux-[0-9]*)
[ -d "$LINUX_DIR" ] || { echo "kernel source dir not found" >&2; exit 1; }

KREL_FILE="$LINUX_DIR/include/config/kernel.release"
[ -f "$KREL_FILE" ] || { echo "kernel.release not found" >&2; exit 1; }
KVER="$(cat "$KREL_FILE")"

IMG="$KDIR/Image"
DTB="$KDIR/image-mt7987b-cudy-tr3600-v1.dtb"
CFG="$LINUX_DIR/.config"

# prepare only compiles the kernel; OpenWrt copies Image/dtbs during the
# image/install stage, so take them from the kernel build tree.
[ -f "$IMG" ] || cp "$LINUX_DIR/arch/arm64/boot/Image" "$IMG"

if [ ! -f "$DTB" ]; then
  # Board dts lives in the OpenWrt overlay, not in the kernel's dts Makefile,
  # so build it the way OpenWrt's image rules do: cpp + dtc.
  log "building dtb with cpp + dtc"
  gcc -E -nostdinc -undef -D__DTS__ -x assembler-with-cpp \
    -I "$LINUX_DIR/include" -I "$ROOT/dts" \
    "$ROOT/dts/mt7987b-cudy-tr3600-v1.dts" -o "$WORK/board.dts"
  "$LINUX_DIR/scripts/dtc/dtc" -I dts -O dtb -o "$DTB" "$WORK/board.dts"
fi

for f in "$IMG" "$DTB" "$CFG"; do
  [ -e "$f" ] || { echo "missing artifact: $f" >&2; exit 1; }
done

log "checking bootloader kernel config"
for sym in CONFIG_KEXEC_FILE CONFIG_KEXEC_CORE CONFIG_BLK_DEV_INITRD \
           CONFIG_RD_GZIP CONFIG_DEVTMPFS CONFIG_USB_XHCI_MTK \
           CONFIG_USB_STORAGE CONFIG_EXT4_FS; do
  grep -qx "$sym=y" "$CFG" || {
    echo "bootloader config assertion failed: $sym=y" >&2
    grep -E "^#? ?$sym" "$CFG" >&2 || true
    exit 1
  }
done
grep -qx "# CONFIG_MODULES is not set" "$CFG" || {
  echo "bootloader config assertion failed: CONFIG_MODULES=n" >&2
  exit 1
}

log "staging bootloader artifacts (kernel $KVER)"
STAGE="$WORK/stage"
rm -rf "$STAGE"
mkdir -p "$STAGE/dtbs/mediatek"
cp "$IMG" "$STAGE/Image"
cp "$DTB" "$STAGE/dtbs/mediatek/mt7987b-cudy-tr3600-v1.dtb"
cp "$CFG" "$STAGE/config"
[ -f "$LINUX_DIR/System.map" ] && cp "$LINUX_DIR/System.map" "$STAGE/System.map"

TAR="$DIST/tr3600-bootloader-$KVER.tar.zst"
log "creating $TAR"
tar -C "$STAGE" --zstd -cf "$TAR" .

SHA="$(sha256sum "$TAR" | cut -d' ' -f1)"
printf '%s  %s\n' "$SHA" "$(basename "$TAR")" > "$TAR.sha256"

cat > "$DIST/manifest.json" <<EOF
{
  "mode": "bootloader",
  "kernelVersion": "$KVER",
  "modDirVersion": "$KVER",
  "openwrtRev": "$REV",
  "archive": "$(basename "$TAR")",
  "sha256": "$SHA",
  "builtAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
EOF

log "done: $TAR ($(du -h "$TAR" | cut -f1))"
