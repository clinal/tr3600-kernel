#!/usr/bin/env bash
# Build the TR3600 kernel + module tree with OpenWrt's build system and
# package it for consumption by a NixOS system.
#
# Reproducible inputs:
#   - openwrt-rev (pinned commit)
#   - dts/ (board dts, not in upstream OpenWrt)
#   - patches/tr3600-device.mk (device definition)
#   - config/kernel.fragment (kernel config deltas)
#
# Outputs in dist/:
#   tr3600-kernel-<ver>.tar.zst
#   tr3600-kernel-<ver>.tar.zst.sha256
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

# ---------------------------------------------------------------------------
# 1. OpenWrt source at the pinned commit
# ---------------------------------------------------------------------------
if [ ! -d "$OW/.git" ]; then
  log "cloning openwrt"
  git init -q "$OW"
  git -C "$OW" remote add origin https://github.com/openwrt/openwrt.git
fi

log "fetching openwrt $REV"
git -C "$OW" fetch -q --depth 1 origin "$REV"
git -C "$OW" checkout -q -f FETCH_HEAD
git -C "$OW" clean -qfd

# ---------------------------------------------------------------------------
# 2. TR3600 board support + kernel config
# ---------------------------------------------------------------------------
log "adding TR3600 dts and device definition"
cp "$ROOT/dts/mt7987.dtsi" \
   "$ROOT/dts/mt7987a.dtsi" \
   "$ROOT/dts/mt7987b.dtsi" \
   "$ROOT/dts/mt7987b-cudy-tr3600-v1.dts" \
   "$OW/target/linux/mediatek/dts/"
cat "$ROOT/patches/tr3600-device.mk" >> "$OW/target/linux/mediatek/image/filogic.mk"
cat "$ROOT/config/kernel.fragment" >> "$OW/target/linux/mediatek/filogic/config-6.18"

# ---------------------------------------------------------------------------
# 3. Build
# ---------------------------------------------------------------------------
{
  echo "CONFIG_TARGET_mediatek=y"
  echo "CONFIG_TARGET_mediatek_filogic=y"
  echo "CONFIG_TARGET_mediatek_filogic_DEVICE_cudy_tr3600-v1=y"
} >> "$OW/.config"

log "make defconfig"
make -C "$OW" defconfig >/dev/null

log "building (jobs=$JOBS)"
make -C "$OW" -j"$JOBS" image

# ---------------------------------------------------------------------------
# 4. Collect artifacts
# ---------------------------------------------------------------------------
LINUX_DIR=$(echo "$OW"/build_dir/target-*/linux-mediatek_filogic/linux-*)
[ -d "$LINUX_DIR" ] || { echo "kernel build dir not found" >&2; exit 1; }

KREL_FILE="$LINUX_DIR/include/config/kernel.release"
[ -f "$KREL_FILE" ] || { echo "kernel.release not found" >&2; exit 1; }
KVER="$(cat "$KREL_FILE")"

IMG="$LINUX_DIR/Image"
DTB="$LINUX_DIR/image-mt7987b-cudy-tr3600-v1.dtb"
CFG="$LINUX_DIR/.config"
SYSMAP="$LINUX_DIR/System.map"
ROOTDIR=$(echo "$OW"/build_dir/target-*/root-mediatek)
MODS="$ROOTDIR/lib/modules/$KVER"

for f in "$IMG" "$DTB" "$CFG" "$MODS"; do
  [ -e "$f" ] || { echo "missing artifact: $f" >&2; exit 1; }
done

log "staging artifacts (kernel $KVER)"
STAGE="$WORK/stage"
rm -rf "$STAGE"
mkdir -p "$STAGE/dtbs/mediatek" "$STAGE/lib/modules"
cp "$IMG" "$STAGE/Image"
cp "$DTB" "$STAGE/dtbs/mediatek/mt7987b-cudy-tr3600-v1.dtb"
cp "$CFG" "$STAGE/config"
[ -f "$SYSMAP" ] && cp "$SYSMAP" "$STAGE/System.map"
cp -a "$MODS" "$STAGE/lib/modules/$KVER"

# OpenWrt does not ship modules.dep/modules.alias in the build tree; generate
# them so kmod in NixOS can resolve dependencies and modalias autoloading.
log "running depmod"
depmod -b "$STAGE" -a "$KVER"

# ---------------------------------------------------------------------------
# 5. Package
# ---------------------------------------------------------------------------
TAR="$DIST/tr3600-kernel-$KVER.tar.zst"
log "creating $TAR"
tar -C "$STAGE" --zstd -cf "$TAR" .

SHA="$(sha256sum "$TAR" | cut -d' ' -f1)"
printf '%s  %s\n' "$SHA" "$(basename "$TAR")" > "$TAR.sha256"

cat > "$DIST/manifest.json" <<EOF
{
  "kernelVersion": "$KVER",
  "modDirVersion": "$KVER",
  "openwrtRev": "$REV",
  "archive": "$(basename "$TAR")",
  "sha256": "$SHA",
  "builtAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
EOF

log "done: $TAR ($(du -h "$TAR" | cut -f1))"
