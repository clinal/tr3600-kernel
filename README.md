# tr3600-kernel

Kernel + kernel-module builds for the **Cudy TR3600 v1 (MediaTek MT7987B)**,
produced by OpenWrt's build system in CI and consumed by a NixOS system.

MT7987 is not in mainline Linux, and OpenWrt's WiFi stack (`mac80211`
backports + `mt76`) is built outside the kernel tree. Instead of porting all
of that into Nix, this repository pins upstream OpenWrt, adds the TR3600 board
support and the config deltas NixOS needs, builds a normal OpenWrt image, and
publishes the kernel bits as a release artifact.

This is **not** an OpenWrt fork: the pinned commit lives in
[`openwrt-rev`](./openwrt-rev), everything else is applied by
[`scripts/build.sh`](./scripts/build.sh).

## Release artifacts

Two independent workflows publish releases:

- `kernel-<build key>` — full USB kernel + module tree
- `bootloader-<build key>` — flashable trampoline FIT (plus the raw kernel artifact)

The key hashes the inputs (`openwrt-rev`, the relevant kernel config/build
scripts, `dts/`, `patches/`). A push whose key already has a release builds
nothing; `workflow_dispatch` always builds and uses a `-manual-r<N>` tag.

USB kernel tarball:

```
Image                                     # arm64 kernel
dtbs/mediatek/mt7987b-cudy-tr3600-v1.dtb
config                                    # the exact kernel .config
System.map
lib/modules/<uname -r>/                   # kernel + mac80211 + mt76 modules,
                                          # modules.dep/modules.alias generated
```

Bootloader release assets:

```
tr3600-bootloader-fit.itb                 # flash this (kernel + loader + dtb)
tr3600-bootloader-fit.itb.sha256
tr3600-bootloader-6.18.67.tar.zst         # raw kernel artifact
                                          # (Image, dtbs/, config, System.map)
```

`manifest.json`:

```json
{
  "mode": "kernel",
  "kernelVersion": "6.18.67",
  "modDirVersion": "6.18.67",
  "openwrtRev": "…",
  "archive": "tr3600-kernel-6.18.67.tar.zst",
  "sha256": "…",
  "builtAt": "…"
}
```

Consumers pin `manifest.json`'s `sha256`; the artifact is then a fixed-output
derivation in Nix and is cached like any other source.

## What the build changes

1. **Board DTS** — `dts/` is copied into `target/linux/mediatek/dts/`
   (TR3600 support is not in upstream OpenWrt; it comes from the known-good
   local tree).
2. **Device definition** — `patches/tr3600-device.mk` is appended to
   `target/linux/mediatek/image/filogic.mk`. It additionally selects
   `kmod-usb-storage`/`kmod-usb-storage-uas`.
3. **Kernel config** — `config/kernel.fragment` is appended to
   `target/linux/mediatek/filogic/config-6.18` (subtarget config, last in
   OpenWrt's merge order).

### Kernel config deltas

NixOS/systemd:

| option | why |
|---|---|
| `DEVTMPFS` | systemd mounts `/dev` |
| `AUTOFS_FS` | systemd required config |
| `CRYPTO_USER_API_HASH` | systemd creds/HMAC |
| `PSI`, `CGROUP_FREEZER`, `CGROUP_DEVICE` | systemd extras (safe to have) |
| `FW_LOADER_COMPRESS_ZSTD` | NixOS' `linux-firmware` is zstd-compressed |
| `RD_ZSTD` | NixOS' initrd is a zstd cpio |

Root on USB (no initrd modules needed):

```
USB, USB_XHCI_HCD, USB_XHCI_MTK, PHY_MTK_TPHY,
USB_STORAGE, USB_UAS, SCSI, BLK_DEV_SD, EXT4_FS   = y
```

`nix/infra` (the mesh/router stack this machine would join):

| option | used by |
|---|---|
| `NFT_SOCKET` | `socket cgroupv2` in the nftables rules (`modules/network/default.nix`, `modules/singbox`) |
| `VETH` | `Kind = "veth"` networks, `nixos-containers` |
| `NET_SCH_FQ` | `net.core.default_qdisc = "fq"` |
| `TCP_CONG_BBR` | `net.ipv4.tcp_congestion_control = "bbr"` |
| `ZRAM` + `ZSMALLOC` + `ZRAM_DEF_COMP_LZORLE` + `CRYPTO_LZO` | `zramSwap.enable = true` (`modules/common.nix`) |

Already enabled by OpenWrt and sufficient: `NF_TABLES` (inet/ip/ipv6/bridge),
`NFT_CT/NAT/MASQ/REDIR/TPROXY`, `NF_CONNTRACK_MARK`, `TUN`, `WIREGUARD`,
`BRIDGE`, `VLAN_8021Q`, `PPP/PPPOE`, `IP_MULTIPLE_TABLES`,
`IPV6_MULTIPLE_TABLES`, `USER_NS`, `NET_NS`.

Not enabled on purpose: `ACPI`/`EFI`/`DMIID` (no ACPI on this board). The
NixOS kernel package wrapper must set `features = {}` so NixOS skips its
kernel-config assertions; `DMIID` is not needed at runtime on an ARM board.

Optional, only if the node runs more than the mesh stack:

- `BRIDGE_NETFILTER` — the `home` node writes `net.bridge.bridge-nf-call-*`
  sysctls; a router acting as a bridge would want it.
- `VXLAN`, `IP_VS*` — only the `dokploy` app uses them (`nodes/home/apps`).
- `PPP/PPPOE` are already modules; needed if the WAN is PPPoE.

## Build locally

```sh
./scripts/build.sh           # USB kernel + modules
./bootloader/build.sh        # minimal trampoline kernel
```

Needs the usual OpenWrt host dependencies (`build-essential`, `flex`, `bison`,
`gawk`, `libncurses-dev`, `libssl-dev`, `python3`, `rsync`, `unzip`, `zstd`,
`kmod`, ~20 GB disk). A cold build takes 10–30 min on 4 cores; CI caches
downloads, the host/toolchain, and the target kernel build, so an unchanged
input rebuild is ~5 minutes.

## Consuming from NixOS

Sketch (lives in the NixOS repo, not here):

```nix
let
  manifest = builtins.fromJSON (builtins.readFile ./kernel-manifest.json);
  src = pkgs.fetchurl {
    url = "https://github.com/clinal/tr3600-kernel/releases/download/"
        + manifest.releaseTag + "/" + manifest.archive;
    hash = manifest.sha256;
  };
  kernel = pkgs.stdenvNoCC.mkDerivation {
    pname = "linux-tr3600";
    inherit (manifest) version;
    src = src;
    # unpack, then expose:
    #   $out/Image, $out/dtbs/..., $out/config, $out/System.map
    #   $modules/lib/modules/<modDirVersion>
    outputs = [ "out" "modules" ];
    # NixOS calls kernel.override unconditionally when computing
    # boot.kernelPackages; ignore the (empty) patch list.
    passthru = {
      inherit (manifest) modDirVersion;
      features = { };
      override = _: kernel;
    };
  };
in
{
  boot.kernelPackages = pkgs.linuxPackagesFor kernel;
}
```

The FIT is still assembled in Nix from `Image` + `dtbs/...` + the NixOS
initrd, so kernel updates never require rebuilding the NixOS side.

## Updating the kernel

1. Bump `openwrt-rev`.
2. Let CI publish a new prerelease.
3. Update the pinned URL/sha256 in the NixOS repo and flash the new FIT.

## Pin strategy

OpenWrt ships release branches (`openwrt-25.12`) and tags (`v25.12.x`), but
they do **not** carry `target/linux/mediatek/patches-6.18`: MT7987 support only
exists on `main` (kernel 6.18). Pinning a release tag would therefore build an
older kernel without MT7987.

So `openwrt-rev` tracks `main` by commit. `.github/workflows/update-pin.yml`
runs weekly (and manually): it resolves the latest `main` commit, commits it to
`openwrt-rev`, and dispatches `build.yml`, which publishes a new prerelease
tagged `kernel-<version>-<openwrt-rev>-r<run>`.

Once a release series carries kernel 6.18 + MT7987, switch the updater to the
newest release tag and keep the same artifact contract.
