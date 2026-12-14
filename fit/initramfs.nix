# Initramfs for the firmware-resident trampoline kernel.
#
# It contains only busybox (sh + coreutils applets), util-linux findfs/mount,
# kexec-tools and a copy of the board dtb. No systemd, no NixOS stage-1.
{ stdenvNoCC, cpio, gzip, findutils, busybox, kexec-tools, util-linux, dtb }:
stdenvNoCC.mkDerivation {
  name = "tr3600-trampoline-initramfs";

  nativeBuildInputs = [ cpio gzip findutils ];

  buildCommand = ''
    mkdir -p root/bin root/dev root/proc root/sys root/mnt root/run root/tmp root/etc
    ln -s /proc/mounts root/etc/mtab

    cp ${busybox}/bin/busybox root/bin/busybox
    for app in sh cat echo ls readlink sleep mkdir; do
      ln -s busybox root/bin/$app
    done

    cp ${util-linux}/bin/findfs root/bin/findfs
    cp ${util-linux}/bin/mount root/bin/mount
    cp ${kexec-tools}/bin/kexec root/bin/kexec

    cp ${dtb} root/board.dtb
    cp ${./init.sh} root/init
    chmod +x root/init

    (cd root && find . -print0 | cpio --null -o -H newc --reproducible 2>/dev/null) \
      | gzip -9 -n > $out
  '';

  passthru = { inherit dtb; };
}
