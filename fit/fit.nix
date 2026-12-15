# Firmware FIT for the vendor U-Boot: the normal TR3600 kernel + board dtb +
# the trampoline/rescue initramfs. U-Boot reads this from the UBI kernel slot;
# normal boot kexecs the NixOS generation from USB, while the mode switch can
# leave the system in the initrd rescue environment.
{ stdenv, gzip, ubootTools, dtc, kernel, initramfs, dtb }:
stdenv.mkDerivation {
  name = "tr3600-trampoline-fit";

  nativeBuildInputs = [ gzip ubootTools dtc ];

  dontUnpack = true;

  buildPhase = ''
    runHook preBuild

    gzip -9 -n -c ${kernel}/Image > Image.gz
    cp ${dtb} board.dtb
    cp ${initramfs} initramfs.cpio.zst

    cat > image.its <<'EOF'
    /dts-v1/;
    / {
      description = "TR3600 trampoline";
      #address-cells = <1>;

      images {
        kernel {
          description = "Linux TR3600";
          data = /incbin/("Image.gz");
          type = "kernel";
          arch = "arm64";
          os = "linux";
          compression = "gzip";
          load = <0x40000000>;
          entry = <0x40000000>;
          hash-1 { algo = "sha256"; };
        };

        fdt {
          description = "Cudy TR3600 v1";
          data = /incbin/("board.dtb");
          type = "flat_dt";
          arch = "arm64";
          compression = "none";
          hash-1 { algo = "sha256"; };
        };

        ramdisk {
          description = "TR3600 trampoline/rescue loader";
          data = /incbin/("initramfs.cpio.zst");
          type = "ramdisk";
          arch = "arm64";
          os = "linux";
          compression = "none";
          hash-1 { algo = "sha256"; };
        };
      };

      configurations {
        default = "conf-1";
        conf-1 {
          description = "trampoline";
          kernel = "kernel";
          fdt = "fdt";
          ramdisk = "ramdisk";
        };
      };
    };
    EOF

    mkimage -f image.its fit.itb

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out
    cp fit.itb $out/fit.itb
    runHook postInstall
  '';
}
