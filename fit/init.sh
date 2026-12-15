#!/bin/sh
# Trampoline init: runs from the FIT in flash.
#
# The mode switch is GPIO0 (active low).  When it is on, stay in this initrd
# and start a rescue SSH server on the LAN; when it is off, find the current
# NixOS generation on the USB stick and kexec it.  Not a NixOS initrd.

set -u
export PATH=/bin

mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
mkdir -p /dev/pts /dev/shm
mount -t devpts devpts /dev/pts 2>/dev/null || true
mount -t proc proc /proc 2>/dev/null || true
mount -t sysfs sysfs /sys 2>/dev/null || true

resolve() {
  p="$1"
  i=0
  while [ "$i" -lt 16 ]; do
    link="/mnt$p"
    [ -L "$link" ] || break
    t="$(readlink "$link" 2>/dev/null || true)"
    [ -n "$t" ] || break
    case "$t" in
      /*) p="$t" ;;
      *) p="${p%/*}/$t" ;;
    esac
    i=$((i + 1))
  done
  printf '%s\n' "$p"
}

# Mount the USB NixOS root.  $1 is the findfs wait in seconds.
mount_usb() {
  wait="${1:-30}"
  root=""
  i=0
  while [ "$i" -lt "$wait" ]; do
    root="$(findfs LABEL=nixos 2>/dev/null || true)"
    [ -n "$root" ] && break
    sleep 1
    i=$((i + 1))
  done

  if [ -z "$root" ]; then
    echo "trampoline: no filesystem labeled nixos, trying /dev/sda" >&2
    root=/dev/sda
  fi

  for dev in "$root" /dev/sda /dev/sda1; do
    [ -n "$dev" ] || continue
    if mount -t ext4 -o rw "$dev" /mnt 2>/dev/null; then
      return 0
    fi
    if mount -t ext4 -o ro "$dev" /mnt 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

# The mode switch is GPIO0, active low: physical low means "on".
mode_switch_on() {
  base=""
  for chip in /sys/class/gpio/gpiochip*; do
    [ -r "$chip/base" ] || continue
    label="$(cat "$chip/label" 2>/dev/null || true)"
    case "$label" in
      pinctrl*)
        base="$(cat "$chip/base" 2>/dev/null || true)"
        break
        ;;
    esac
  done
  if [ -z "$base" ]; then
    for chip in /sys/class/gpio/gpiochip*; do
      [ -r "$chip/base" ] || continue
      base="$(cat "$chip/base" 2>/dev/null || true)"
      [ -n "$base" ] && break
    done
  fi
  [ -n "$base" ] || return 1
  gpio=$((base + 0))
  path="/sys/class/gpio/gpio$gpio"

  if [ ! -d "$path" ]; then
    echo "$gpio" > /sys/class/gpio/export 2>/dev/null || true
    i=0
    while [ ! -d "$path" ] && [ "$i" -lt 10 ]; do
      sleep 1
      i=$((i + 1))
    done
  fi

  [ -r "$path/value" ] || return 1
  val="$(cat "$path/value" 2>/dev/null || echo 1)"
  [ "$val" = "0" ]
}

start_rescue() {
  echo "trampoline: entering rescue mode" >&2
  echo "trampoline: rescue SSH on 192.168.77.1 and fd77:77:77::1 (root/nixos)" >&2

  # Keep the USB root mounted for inspection and manual kexec, but do not
  # make rescue mode depend on it.
  grep -q ' /mnt ' /proc/mounts 2>/dev/null || mount_usb 2 || \
    echo "trampoline: USB root not mounted" >&2

  mkdir -p /run /etc/ssh /var/empty /root

  # Bridge both Ethernet ports so rescue DHCP/SSH works on either cable.
  for d in /sys/class/net/eth*; do
    [ -e "$d" ] || continue
    name="${d##*/}"
    ip link set "$name" up 2>/dev/null || true
  done

  lan=""
  brctl delbr br0 2>/dev/null || true
  if brctl addbr br0 2>/dev/null; then
    for d in /sys/class/net/eth*; do
      [ -e "$d" ] || continue
      name="${d##*/}"
      brctl addif br0 "$name" 2>/dev/null || true
    done
    ip link set br0 up 2>/dev/null || true
    lan=br0
  fi
  if [ -z "$lan" ]; then
    for d in /sys/class/net/eth*; do
      [ -e "$d" ] || continue
      lan="${d##*/}"
      break
    done
  fi

  if [ -n "$lan" ]; then
    ip addr add 192.168.77.1/24 dev "$lan" 2>/dev/null || true

    echo 0 > "/proc/sys/net/ipv6/conf/$lan/disable_ipv6" 2>/dev/null || true
    ip -f inet6 addr add fd77:77:77::1/64 dev "$lan" 2>/dev/null || true

    cat > /etc/udhcpd.conf <<EOF
start 192.168.77.100
end 192.168.77.200
interface $lan
option subnet 255.255.255.0
option router 192.168.77.1
lease_file /run/udhcpd.leases
EOF
    udhcpd -f /etc/udhcpd.conf >/dev/null 2>&1 &
  fi

  if [ ! -f /etc/ssh/ssh_host_ed25519_key ]; then
    /bin/ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key
  fi
  # Keep logs on the serial console: there is no syslog in the initramfs.
  # OpenSSH requires sshd to be invoked by an absolute path.
  /bin/sshd -D -e -f /etc/ssh/sshd_config &

  # Keep PID 1 alive; kexec is available for manual use after logging in.
  while :; do
    sleep 3600
  done
}

if mode_switch_on; then
  start_rescue
fi

if ! mount_usb 30; then
  echo "trampoline: cannot mount the USB root" >&2
  start_rescue
fi

gen="$(resolve /nix/var/nix/profiles/system)"
case "$gen" in
  /nix/store/*) ;;
  *)
    echo "trampoline: no system generation found" >&2
    start_rescue
    ;;
esac

kernel="$(resolve "$gen/kernel")"
initrd="$(resolve "$gen/initrd")"
if [ ! -f "/mnt$kernel" ] || [ ! -f "/mnt$initrd" ]; then
  echo "trampoline: generation $gen is missing kernel/initrd" >&2
  start_rescue
fi

params="$(cat "/mnt$gen/kernel-params" 2>/dev/null || true)"
echo "trampoline: kexec $gen" >&2

for syscall in --kexec-file-syscall --kexec-syscall; do
  if kexec $syscall -l "/mnt$kernel" \
       --initrd="/mnt$initrd" \
       --append="$params init=$gen/init" \
       --dtb=/board.dtb; then
    kexec -e
  fi
done

echo "trampoline: kexec failed" >&2
start_rescue
