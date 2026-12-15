#!/bin/sh
# Trampoline init: runs from the FIT in flash, finds the NixOS generation on
# the USB stick and kexecs its kernel + initrd. Not a NixOS initrd.

set -u
export PATH=/bin

mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
mount -t proc proc /proc 2>/dev/null || true
mount -t sysfs sysfs /sys 2>/dev/null || true

root=""
i=0
while [ "$i" -lt 30 ]; do
  root="$(findfs LABEL=nixos 2>/dev/null || true)"
  [ -n "$root" ] && break
  sleep 1
  i=$((i + 1))
done

if [ -z "$root" ]; then
  echo "trampoline: no filesystem labeled nixos, trying /dev/sda" >&2
  root=/dev/sda
fi

mounted=""
writable=""
for dev in "$root" /dev/sda /dev/sda1; do
  [ -n "$dev" ] || continue
  if mount -t ext4 -o rw "$dev" /mnt 2>/dev/null; then
    mounted=1
    writable=1
    break
  fi
  if mount -t ext4 -o ro "$dev" /mnt 2>/dev/null; then
    mounted=1
    break
  fi
done

if [ -z "$mounted" ]; then
  echo "trampoline: cannot mount the USB root" >&2
  exec sh
fi

# Resolve symlinks inside the mounted root. Absolute targets like
# /nix/store/... belong to the USB root, not to this initramfs.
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

# If the previous attempt at this generation never reached multi-user (the
# success service removes the marker), skip it and try an older generation.
pending=/mnt/boot/trampoline-pending
last="$(cat "$pending" 2>/dev/null || true)"

cur="$(resolve /nix/var/nix/profiles/system)"
gens="$cur"
for l in $(ls -1dt /mnt/nix/var/nix/profiles/system-*-link 2>/dev/null); do
  g="$(resolve "${l#/mnt}")"
  [ "$g" = "$cur" ] && continue
  gens="$gens
$g"
done

for gen in $gens; do
  case "$gen" in
    /nix/store/*) ;;
    *) continue ;;
  esac

  kernel="$(resolve "$gen/kernel")"
  initrd="$(resolve "$gen/initrd")"
  [ -f "/mnt$kernel" ] || continue
  [ -f "/mnt$initrd" ] || continue

  if [ -n "$last" ] && [ "$last" = "$gen" ]; then
    echo "trampoline: $gen did not reach multi-user, skipping" >&2
    continue
  fi

  params="$(cat "/mnt$gen/kernel-params" 2>/dev/null || true)"
  echo "trampoline: kexec $gen" >&2

  if [ -n "$writable" ]; then
    echo "$gen" > "$pending" || writable=""
  fi

  for syscall in --kexec-syscall --kexec-file-syscall; do
    if kexec $syscall -l "/mnt$kernel" \
         --initrd="/mnt$initrd" \
         --append="$params init=$gen/init" \
         --dtb=/board.dtb; then
      kexec -e
    fi
  done
done

echo "trampoline: kexec failed" >&2
exec sh
