#!/usr/bin/env bash
# Build the TR3600 kernel + module tree with OpenWrt's build system and
# package it for consumption by a NixOS system.
#
# Reproducible inputs:
#   - openwrt-rev (pinned commit)
#   - dts/ (board dts, not in upstream OpenWrt)
#   - patches/tr3600-device.mk (device definition)
#   - config/kernel.fragment (kernel config deltas)
#   - config/host-features.fragment (common feature set from the host kernel)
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

# OpenWrt's Kernel/Configure/Default appends CONFIG_KERNEL_* values from the
# top-level .config after the target config fragments. Patch it to append our
# combined fragment last to .config.target so it wins over the original target
# config and those KERNEL_* defaults; otherwise options such as SECURITY,
# AUDIT, FTRACE and DEFAULT_BBR get forced back to OpenWrt's defaults.
cat "$ROOT/config/kernel.fragment" "$ROOT/config/host-features.fragment" \
  > "$OW/tr3600-kernel.fragment"
git -C "$OW" apply --whitespace=nowarn "$ROOT/patches/kernel-fragment-order.patch"

# ---------------------------------------------------------------------------
# 3. Build
# ---------------------------------------------------------------------------
{
  echo "CONFIG_TARGET_mediatek=y"
  echo "CONFIG_TARGET_mediatek_filogic=y"
  echo "CONFIG_TARGET_mediatek_filogic_DEVICE_cudy_tr3600-v1=y"
  # Keep the top-level KERNEL_* knobs in sync with the fragment; the patched
  # Kernel/Configure/Default also applies the fragment last, so it wins even
  # where OpenWrt's KERNEL_* defaults say otherwise.
  echo "CONFIG_KERNEL_DEVTMPFS=y"
  echo "CONFIG_KERNEL_PSI=y"
  echo "CONFIG_KERNEL_CGROUP_FREEZER=y"
  echo "CONFIG_KERNEL_CGROUP_DEVICE=y"
  # The target builds a separate initramfs image; choose zstd for that image.
  # kernel.fragment keeps RD_ZSTD=y for both the NixOS initrd and the
  # trampoline/rescue initrd.
  echo "CONFIG_TARGET_INITRAMFS_COMPRESSION_ZSTD=y"
  echo "# CONFIG_TARGET_INITRAMFS_COMPRESSION_XZ is not set"
  # NF_TABLES is a module, so NFT_SOCKET can only be a module too. Select its
  # kmod package (and its deps explicitly), otherwise the symbol is enabled
  # but no .ko is installed into the kernel module tree we publish.
  echo "CONFIG_PACKAGE_kmod-nft-core=y"
  echo "CONFIG_PACKAGE_kmod-nf-socket=y"
  echo "CONFIG_PACKAGE_kmod-nft-socket=y"
} >> "$OW/.config"

# Cache-restored build artifacts are newer than the fresh checkout; make
# would otherwise rebuild everything. Age the sources so the cache wins.
find "$OW" \
  \( -path "$OW/build_dir" -o -path "$OW/staging_dir" -o -path "$OW/dl" \
     -o -path "$OW/tmp" -o -path "$OW/.git" \) -prune \
  -o -type f -exec touch -d "2000-01-01" {} + 2>/dev/null || true

log "make defconfig"
make -C "$OW" defconfig
grep -E "CONFIG_TARGET_(PROFILE|mediatek_filogic_DEVICE_cudy_tr3600-v1)" "$OW/.config" || {
  echo "device not selected in .config" >&2
  exit 1
}

log "building (jobs=$JOBS)"
if ! make -C "$OW" -j"$JOBS" V=s world 2>&1 | tee "$WORK/build.log"; then
  echo "---- build failed ----" >&2
  echo "---- error lines ----" >&2
  grep -nE "(^| )error:|Error [0-9]|failed" "$WORK/build.log" | tail -40 >&2 || true
  exit 1
fi
tail -20 "$WORK/build.log"

# ---------------------------------------------------------------------------
# 4. Collect artifacts
# ---------------------------------------------------------------------------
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
SYSMAP="$LINUX_DIR/System.map"
ROOTDIR=$(echo "$OW"/build_dir/target-*/root-mediatek)
MODS="$ROOTDIR/lib/modules/$KVER"

for f in "$IMG" "$DTB" "$CFG" "$MODS"; do
  [ -e "$f" ] || { echo "missing artifact: $f" >&2; exit 1; }
done

# The NixOS side relies on these being built in (root on USB, no initrd
# modules). Fail here instead of at boot if a package KCONFIG or a config
# merge changed them.
log "checking kernel config"
for sym in \
  CONFIG_DEVTMPFS CONFIG_AUTOFS_FS CONFIG_PSI \
  CONFIG_CGROUP_FREEZER CONFIG_CGROUP_DEVICE \
  CONFIG_CRYPTO_USER_API_HASH CONFIG_RD_ZSTD \
  CONFIG_KEXEC_FILE CONFIG_HOTPLUG_CPU CONFIG_GPIO_SYSFS CONFIG_GPIO_SYSFS_LEGACY \
  CONFIG_SECCOMP CONFIG_SECCOMP_FILTER CONFIG_PACKET CONFIG_INET CONFIG_IPV6 \
  CONFIG_FW_LOADER_COMPRESS CONFIG_FW_LOADER_COMPRESS_ZSTD \
  CONFIG_USB_XHCI_MTK CONFIG_USB_STORAGE CONFIG_USB_UAS CONFIG_EXT4_FS \
  CONFIG_NET_DSA CONFIG_NET_MEDIATEK_SOC CONFIG_MEDIATEK_2P5GE_PHY \
  CONFIG_VETH CONFIG_NET_SCH_FQ CONFIG_TCP_CONG_BBR CONFIG_DEFAULT_BBR \
  CONFIG_ZRAM
do
  grep -qx "$sym=y" "$CFG" || {
    echo "kernel config assertion failed: $sym=y" >&2
    grep -E "^#? ?$sym" "$CFG" >&2 || true
    exit 1
  }
done
grep -qx "CONFIG_NETFILTER_XTABLES=m" "$CFG" || {
  echo "kernel config assertion failed: CONFIG_NETFILTER_XTABLES=m" >&2
  exit 1
}
for sym in \
  CONFIG_IP_NF_IPTABLES CONFIG_IP6_NF_IPTABLES \
  CONFIG_NETFILTER_XT_MATCH_PKTTYPE CONFIG_NETFILTER_XT_MATCH_CONNTRACK \
  CONFIG_NETFILTER_XT_MATCH_LIMIT CONFIG_IP_NF_MATCH_RPFILTER \
  CONFIG_IP6_NF_MATCH_RPFILTER CONFIG_NFT_COMPAT \
  CONFIG_DUMMY CONFIG_MACVLAN CONFIG_IPVLAN CONFIG_BONDING CONFIG_TUN \
  CONFIG_WIREGUARD CONFIG_VXLAN CONFIG_GENEVE CONFIG_L2TP CONFIG_XFRM_USER \
  CONFIG_INET_ESP CONFIG_INET6_ESP CONFIG_NET_SCH_CAKE \
  CONFIG_INET_DIAG CONFIG_INET_TCP_DIAG CONFIG_PACKET_DIAG CONFIG_UNIX_DIAG
do
  grep -qx "$sym=m" "$CFG" || {
    echo "kernel config assertion failed: $sym=m" >&2
    grep -E "^#? ?$sym" "$CFG" >&2 || true
    exit 1
  }
done
for sym in CONFIG_NET_CLS CONFIG_NET_CLS_ACT CONFIG_INET_ESPINTCP CONFIG_INET6_ESPINTCP; do
  grep -qx "$sym=y" "$CFG" || {
    echo "kernel config assertion failed: $sym=y" >&2
    grep -E "^#? ?$sym" "$CFG" >&2 || true
    exit 1
  }
done

# NF_TABLES is a module, so nft_socket is too; it must actually be installed
# into the module tree we publish (CONFIG_PACKAGE_kmod-nft-socket selects it).
for m in nft_socket nf_socket_ipv4 nf_socket_ipv6; do
  [ -e "$MODS/$m.ko" ] || {
    echo "kernel module missing from artifact: $m.ko" >&2
    exit 1
  }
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

# OpenWrt flattens modules.builtin to bare file names; kmod needs the kernel's
# path-qualified version to detect built-in modules correctly. NixOS'
# makeModulesClosure also expects modules.order next to them.
CP_DEST="$STAGE/lib/modules/$KVER"
cp "$LINUX_DIR/modules.order" "$CP_DEST/modules.order"
cp "$LINUX_DIR/modules.builtin" "$CP_DEST/modules.builtin"
cp "$LINUX_DIR/modules.builtin.modinfo" "$CP_DEST/modules.builtin.modinfo"

# OpenWrt only installs kmod packages selected by the target into the rootfs.
# Pull in the remaining modules built from our config fragment so NixOS can
# autoload them (e.g. xtables, wireguard, vxlan, qdiscs).
find "$LINUX_DIR" -type f -name '*.ko' -print0 | while IFS= read -r -d '' ko; do
  base="${ko##*/}"
  [ -e "$CP_DEST/$base" ] && continue
  rel="${ko#"$LINUX_DIR"/}"
  mkdir -p "$CP_DEST/kernel/$(dirname "$rel")"
  cp "$ko" "$CP_DEST/kernel/$rel"
done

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
