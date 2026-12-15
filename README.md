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

One workflow publishes one release containing both artifacts:

- `kernel-<build key>` — raw USB kernel + module tarball **and** flashable
  trampoline/rescue FIT

The key hashes the inputs (`openwrt-rev`, the relevant kernel config/build
scripts, `dts/`, `patches/`, `fit/`). A push whose key already has a release
builds nothing; `workflow_dispatch` always builds and uses a `-manual-r<N>`
tag.

The kernel tarball is shared by both NixOS (USB root) and the FIT; there is no
separate bootloader-kernel build.

Kernel tarball:

```
Image                                     # arm64 kernel
dtbs/mediatek/mt7987b-cudy-tr3600-v1.dtb
config                                    # the exact kernel .config
System.map
lib/modules/<uname -r>/                   # kernel + mac80211 + mt76 modules,
                                          # modules.dep/modules.alias generated
```

Same release, FIT asset:

```
tr3600-bootloader-fit.itb                 # flash this (kernel + initramfs + dtb)
tr3600-bootloader-fit.itb.sha256
```

`manifest.json`:

```json
{
  "kernelVersion": "6.18.67",
  "modDirVersion": "6.18.67",
  "openwrtRev": "…",
  "archive": "tr3600-kernel-6.18.67.tar.zst",
  "sha256": "…",
  "fit": "tr3600-bootloader-fit.itb",
  "fitSha256": "…",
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
| `RD_ZSTD` | both NixOS and trampoline/rescue initrds are zstd |
| `KEXEC_FILE` | trampoline kexecs the USB NixOS generation (arm64 has no legacy `KEXEC`) |
| `GPIO_SYSFS` | trampoline reads the mode switch (GPIO0) |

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
| `ZRAM` + `ZSMALLOC` + `ZRAM_DEF_COMP_ZSTD` + `CRYPTO_LZO` | `zramSwap.enable = true` (`modules/common.nix`) |

`config/kernel.fragment` carries the board/NixOS-required deltas. The
broader common feature set lives in `config/host-features.fragment`, mirroring
the host NixOS kernel defaults (full nftables/xtables/conntrack, filesystems,
block/storage, security/LSM, crypto, cgroups/namespaces, tracing/BPF and
common network protocols) while excluding hardware drivers, architecture
specific options, tests and deprecated interfaces. `scripts/build.sh` patches
OpenWrt's `Kernel/Configure/Default` so these fragments are applied after the
`CONFIG_KERNEL_*` and package overrides and therefore actually win.

Not enabled on purpose: `ACPI`/`EFI`/`DMIID` (no ACPI on this board). The
NixOS kernel package wrapper must set `features = {}` so NixOS skips its
kernel-config assertions; `DMIID` is not needed at runtime on an ARM board.

Optional, only if the node runs more than the mesh stack:

- `BRIDGE_NETFILTER` — the `home` node writes `net.bridge.bridge-nf-call-*`
  sysctls; a router acting as a bridge would want it.
- `VXLAN`, `IP_VS*` — only the `dokploy` app uses them (`nodes/home/apps`).
- `PPP/PPPOE` are already modules; needed if the WAN is PPPoE.

## Flashing the bootloader FIT

The bootloader FIT is the only thing written to the TR3600's NAND. By
default it goes into slot 1 (`kernel2`), leaving slot 0 (`kernel`) as the
rollback slot.

1. Download `tr3600-bootloader-fit.itb` and
   `tr3600-bootloader-fit.itb.sha256` from the desired `kernel-<key>`
   release.
2. Verify the checksum:

   ```sh
   sha256sum -c tr3600-bootloader-fit.itb.sha256
   ```

3. Copy `tr3600-bootloader-fit.itb` and [`flash-fit.sh`](./flash-fit.sh) to the
   router. Run the script as root from OpenWrt:

   ```sh
   ./flash-fit.sh tr3600-bootloader-fit.itb 1 --switch --backup
   ```

   From NixOS, bring the UBI/U-Boot tools into `PATH` first:

   ```sh
   sudo nix shell nixpkgs#mtdutils nixpkgs#ubootTools -c \
     ./flash-fit.sh tr3600-bootloader-fit.itb 1 --switch --backup
   ```

   Add `--shrink` only if the script reports that the free UBI pool is too
   small; it can shrink the inactive `rootfs`/`rootfs_data` volumes. Reboot
   and watch the serial console at 115200 8n1.

   - `--switch` clears `dual_boot.slot_1_invalid` and sets
     `dual_boot.current_slot=1`.
   - `--backup` saves the old volume to `/tmp` before replacing it.
   - Rollback: `fw_setenv dual_boot.current_slot 0`.

U-Boot validates the paired rootfs volume (`rootfs` for slot 0, `rootfs2`
for slot 1) as squashfs even when the FIT has no rootfs node. `flash-fit.sh`
keeps a 1-LEB squashfs header stub when it removes or recreates that volume;
do not leave the paired volume missing or empty.

## Rescue mode

The mode switch is GPIO0 (active low). During normal boot (`off`), the
trampoline mounts the USB NixOS root and kexecs the current generation. If the
switch is `on` at boot, the trampoline stays in the initrd and starts:

- both Ethernet ports bridged together (`br0`); either port serves IPv4
  `192.168.77.1/24` and DHCP `192.168.77.100-200`
- IPv6 ULA `fd77:77:77::1/64`
- OpenSSH on port 22 with `root` / `nixos`

The USB root is mounted at `/mnt` when available; `kexec` is available for
manual kernel loading. DHCP/SSH are started only in rescue mode (or as a
fallback when the normal USB/kexec path fails).

## Build locally

```sh
./scripts/build.sh           # kernel + modules tarball
```

The FIT is assembled by the `build` workflow from the same
`tr3600-kernel-<ver>.tar.zst` (and `fit/` with Nix).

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

The bootloader/trampoline FIT is assembled by the `build` workflow from the
same kernel artifact and an initramfs built in `fit/`; the initramfs has a
normal loader path and a switch-controlled rescue SSH path.

## Updating the kernel

1. Bump `openwrt-rev`.
2. Let CI publish a new release.
3. Update the pinned URL/sha256 in the NixOS repo. The USB kernel update does
   not require flashing the bootloader FIT; if `fit/` or the kernel changed,
   flash the `tr3600-bootloader-fit.itb` from the same `kernel-<key>` release
   using the steps above.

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
