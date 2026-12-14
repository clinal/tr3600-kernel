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

# If the previous attempt at this generation never reached multi-user (the
# success service removes the marker), skip it and try an older generation.
pending=/mnt/boot/trampoline-pending
last="$(cat "$pending" 2>/dev/null || true)"

# readlink -f cannot be used here: the profile symlink points at an absolute
# /nix/store path that only exists inside the mounted USB root, not in this
# initramfs. Resolve one level and prefix /mnt.
profile=/mnt/nix/var/nix/profiles/system
gens="$(readlink "$profile" 2>/dev/null || true)
$(for l in $(ls -1dt /mnt/nix/var/nix/profiles/system-*-link 2>/dev/null); do
    readlink "$l" 2>/dev/null
  done)"

for gen in $gens; do
  case "$gen" in
    /nix/store/*) gen_mnt="/mnt$gen" ;;
    *) continue ;;
  esac

  [ -f "$gen_mnt/kernel" ] || continue
  [ -f "$gen_mnt/initrd" ] || continue

  if [ -n "$last" ] && [ "$last" = "$gen" ]; then
    echo "trampoline: $gen did not reach multi-user, skipping" >&2
    continue
  fi

  params="$(cat "$gen_mnt/kernel-params" 2>/dev/null || true)"
  echo "trampoline: kexec $gen" >&2

  if [ -n "$writable" ]; then
    echo "$gen" > "$pending" || writable=""
  fi

  for syscall in --kexec-syscall --kexec-file-syscall; do
    if kexec $syscall -l "$gen_mnt/kernel" \
         --initrd="$gen_mnt/initrd" \
         --append="$params init=$gen/init" \
         --dtb=/board.dtb; then
      kexec -e
    fi
  done
done

echo "trampoline: kexec failed" >&2
exec sh
