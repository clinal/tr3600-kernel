# Initramfs for the firmware-resident trampoline kernel.
#
# Normal boot: busybox + util-linux findfs/mount + kexec-tools, which mounts
# the USB NixOS root and kexecs the current generation. The initrd is zstd
# compressed, matching OpenWrt's RD_ZSTD kernel config.
#
# Rescue mode (mode switch on): also contains a static OpenSSH and busybox
# udhcpd/ip so the initrd can serve DHCP and SSH on the LAN without booting
# NixOS.  The rescue services are only started by init.sh when the switch is
# on; normal boot never starts them.
{ stdenvNoCC, cpio, findutils, busybox, kexec-tools, util-linux, openssh, zstd,
  dtb, firmware, firmwareDsp }:
stdenvNoCC.mkDerivation {
  name = "tr3600-trampoline-initramfs";

  nativeBuildInputs = [ cpio zstd findutils ];

  buildCommand = ''
    mkdir -p root/bin root/dev root/proc root/sys root/mnt root/run root/tmp \
      root/etc/ssh root/root root/var/empty
    ln -s /proc/mounts root/etc/mtab

    cp ${busybox}/bin/busybox root/bin/busybox
    for app in sh cat echo ls readlink sleep mkdir rm cp mv grep sed awk \
               tr cut printf test false true ip ifconfig udhcpd chmod chown ln \
               head brctl; do
      ln -s busybox root/bin/$app
    done

    # The built-in MT7987 2.5GbE PHY driver requests these during probe; without
    # them the firmware loader stalls for 60s waiting for a sysfs fallback.
    mkdir -p root/lib/firmware/mediatek/mt7987
    cp ${firmware} root/lib/firmware/mediatek/mt7987/i2p5ge-phy-pmb.bin
    cp ${firmwareDsp} root/lib/firmware/mediatek/mt7987/i2p5ge-phy-DSPBitTb.bin

    cp ${util-linux}/bin/findfs root/bin/findfs
    cp ${util-linux}/bin/mount root/bin/mount
    cp ${kexec-tools}/bin/kexec root/bin/kexec

    # static OpenSSH: sshd resolves its helper binaries from the compiled-in
    # store path, so keep that exact path inside the initramfs as well.
    mkdir -p "root${openssh}/bin" "root${openssh}/libexec"
    cp ${openssh}/bin/sshd ${openssh}/bin/ssh-keygen "root${openssh}/bin/"
    cp ${openssh}/libexec/sshd-auth ${openssh}/libexec/sshd-session \
      "root${openssh}/libexec/"
    ln -s ${openssh}/bin/sshd root/bin/sshd
    ln -s ${openssh}/bin/ssh-keygen root/bin/ssh-keygen

    cat > root/etc/ssh/sshd_config <<'EOF'
    Port 22
    HostKey /etc/ssh/ssh_host_ed25519_key
    PermitRootLogin yes
    PasswordAuthentication yes
    KbdInteractiveAuthentication no
    PubkeyAuthentication yes
    PidFile /run/sshd.pid
    PrintMotd no
    EOF

    cat > root/etc/passwd <<'EOF'
    root:$6$tr3600$6fSsmAEssSES0RN8Ont0SgM0ej10LM1HuiazD89A9uSJEVVEPUC0WIYegVF60xOulfHOld6glsqZ1dEMIa8gk/:0:0:root:/root:/bin/sh
    sshd:x:100:101:sshd:/var/empty:/bin/false
    EOF

    cat > root/etc/shadow <<'EOF'
    root:$6$tr3600$6fSsmAEssSES0RN8Ont0SgM0ej10LM1HuiazD89A9uSJEVVEPUC0WIYegVF60xOulfHOld6glsqZ1dEMIa8gk/:1:0:99999:7:::
    sshd:*:1:0:99999:7:::
    EOF
    chmod 600 root/etc/shadow

    cat > root/etc/group <<'EOF'
    root:x:0:
    sshd:x:101:
    EOF

    cp ${dtb} root/board.dtb
    cp ${./init.sh} root/init
    chmod +x root/init

    # The kernel unpacker may preserve archive ownership; force root:root
    # (especially for /etc/shadow and sshd's /var/empty).
    (cd root && find . -print0 | \
      cpio --null -o -H newc --reproducible --owner=0:0 2>/dev/null) \
      | zstd -19 -T0 -q -c > $out
  '';

  passthru = { inherit dtb; };
}
