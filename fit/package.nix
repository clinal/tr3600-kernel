# Assemble the firmware FIT from the released kernel tarball.
#
# The same kernel artifact is used by the USB NixOS system and by this
# trampoline FIT; no separate bootloader kernel is built.
{ pkgs, kernelTar, version }:
let
  kernel = pkgs.stdenvNoCC.mkDerivation {
    pname = "linux-tr3600-fit-artifact";
    inherit version;
    src = kernelTar;
    nativeBuildInputs = [ pkgs.zstd ];
    dontUnpack = true;
    installPhase = ''
      mkdir -p $out
      tar --zstd -xf $src -C $out
    '';
  };

  static = pkgs.pkgsCross.aarch64-multiplatform.pkgsStatic;
  dtb = "${kernel}/dtbs/mediatek/mt7987b-cudy-tr3600-v1.dtb";
  firmware = pkgs.fetchurl {
    url = "https://gitlab.com/kernel-firmware/linux-firmware/-/raw/20261124/mediatek/mt7987/i2p5ge-phy-pmb.bin";
    hash = "sha256-lB4xGEk9XLFDI5aOvBGTsjQR18MwpWYBTu61HF6n7UU=";
  };
  firmwareDsp = pkgs.fetchurl {
    url = "https://gitlab.com/kernel-firmware/linux-firmware/-/raw/20261124/mediatek/mt7987/i2p5ge-phy-DSPBitTb.bin";
    hash = "sha256-H3t/0cJDV24EwWuYxknbHjMm9qcVVWwqVglLzX0wDXE=";
  };
  initramfs = pkgs.callPackage ./initramfs.nix {
    inherit dtb firmware firmwareDsp;
    inherit (static) busybox kexec-tools util-linux openssh;
  };
in
pkgs.callPackage ./fit.nix {
  inherit kernel initramfs dtb;
}
