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
  initramfs = pkgs.callPackage ./initramfs.nix {
    inherit dtb;
    inherit (static) busybox kexec-tools util-linux openssh;
  };
in
pkgs.callPackage ./fit.nix {
  inherit kernel initramfs dtb;
}
