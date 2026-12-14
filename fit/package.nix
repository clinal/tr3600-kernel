# Assemble the firmware FIT from a released bootloader kernel tarball.
#
# Used by CI after bootloader/build.sh; can also be called locally:
#   nix build --impure --expr '...'
{ pkgs, kernelTar, version }:
let
  kernel = pkgs.stdenvNoCC.mkDerivation {
    pname = "linux-tr3600-bootloader-artifact";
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
    inherit (static) busybox kexec-tools util-linux;
  };
in
pkgs.callPackage ./fit.nix {
  inherit kernel initramfs dtb;
}
