#!/bin/sh
# Write a FIT image into a UBI kernel volume of the TR3600.
#
# Runs on the router (OpenWrt / busybox). Slot 0 = `kernel`, slot 1 = `kernel2`.
# The vendor U-Boot reads the whole volume with `ubi read` and then `bootm`s it,
# so the volume must be at least as large as the FIT.
#
# U-Boot also validates the paired rootfs volume (`rootfs` / `rootfs2`) even
# when the FIT has no rootfs node: it reads a squashfs superblock (48 bytes;
# bytes_used at offset 40) and marks the slot invalid if the volume is missing
# or empty. This script keeps a tiny valid squashfs header stub when it has to
# remove or recreate the paired volume.
#
# usage: flash-fit.sh <fit.itb> [slot: 0|1] [--switch] [--backup] [--shrink]
#
#   --switch   set dual_boot.current_slot to the chosen slot
#   --backup   dump the current volume to /tmp first
#   --shrink   shrink the rootfs_data overlay by the missing LEBs (destructive)
set -e

FIT="${1:-}"
SLOT="${2:-1}"
SWITCH=""
BACKUP=""
SHRINK=""
for a in "$@"; do
  case "$a" in
    --switch) SWITCH=--switch ;;
    --backup) BACKUP=--backup ;;
    --shrink) SHRINK=--shrink ;;
  esac
done

if [ -z "$FIT" ] || [ ! -f "$FIT" ]; then
  echo "usage: $0 <fit.itb> [0|1] [--switch] [--backup] [--shrink]" >&2
  exit 1
fi

case "$SLOT" in
  0) VOL=kernel ;;
  1) VOL=kernel2 ;;
  *) echo "slot must be 0 or 1" >&2; exit 1 ;;
esac

[ -f /sys/class/ubi/ubi0/eraseblock_size ] || {
  echo "no /dev/ubi0; is UBI attached?" >&2
  exit 1
}

SIZE=$(wc -c < "$FIT")
LEB=$(cat /sys/class/ubi/ubi0/eraseblock_size)
NEED=$(( (SIZE + LEB - 1) / LEB ))

voldev() {
  for d in /sys/class/ubi/ubi0_*; do
    [ -d "$d" ] || continue
    if [ "$(cat "$d/name" 2>/dev/null)" = "$1" ]; then
      echo "/dev/$(basename "$d")"
      return 0
    fi
  done
  return 1
}

lebcount() {
  cat "/sys/class/ubi/$(basename "$1")/reserved_ebs" 2>/dev/null || echo 0
}

# U-Boot checks the paired rootfs as a squashfs image: magic at offset 0 and
# bytes_used (u64 LE) at offset 40. A 4 KiB stub with those fields is enough;
# the FIT has no rootfs node, so U-Boot then ignores the payload.
ensure_rootfs_stub() {
  STUB_VOL="$1"
  STUB_HEADER="${2:-}"
  STUB_TMP_HEADER=""

  STUB_DEV=$(voldev "$STUB_VOL" 2>/dev/null || true)
  if [ -n "$STUB_DEV" ] && [ "$(dd if="$STUB_DEV" bs=4 count=1 2>/dev/null)" = "hsqs" ]; then
    return 0
  fi

  if [ -z "$STUB_HEADER" ]; then
    for name in rootfs rootfs2; do
      d=$(voldev "$name" 2>/dev/null || true)
      if [ -n "$d" ] && [ "$(dd if="$d" bs=4 count=1 2>/dev/null)" = "hsqs" ]; then
        STUB_HEADER=$(mktemp)
        STUB_TMP_HEADER="$STUB_HEADER"
        dd if="$d" of="$STUB_HEADER" bs=4096 count=1 2>/dev/null
        break
      fi
    done
  fi

  STUB_TMP=$(mktemp)
  if [ -n "$STUB_HEADER" ]; then
    dd if="$STUB_HEADER" of="$STUB_TMP" bs=4096 count=1 2>/dev/null
  else
    dd if=/dev/zero of="$STUB_TMP" bs=4096 count=1 2>/dev/null
    printf 'hsqs' | dd of="$STUB_TMP" conv=notrunc 2>/dev/null
  fi
  # bytes_used = 4096, little endian, at squashfs superblock offset 40
  printf '\000\020\000\000\000\000\000\000' | \
    dd of="$STUB_TMP" bs=1 seek=40 conv=notrunc 2>/dev/null

  if [ -z "$STUB_DEV" ]; then
    ubimkvol /dev/ubi0 -N "$STUB_VOL" -s "$LEB"
    STUB_DEV=$(voldev "$STUB_VOL")
  fi
  echo "writing squashfs header stub to $STUB_VOL ($STUB_DEV)"
  ubiupdatevol "$STUB_DEV" -s 4096 "$STUB_TMP"
  rm -f "$STUB_TMP"
  if [ -n "$STUB_TMP_HEADER" ]; then rm -f "$STUB_TMP_HEADER"; fi
}

CUR=""
CUR_LEBS=0
if CUR=$(voldev "$VOL"); then
  CUR_LEBS=$(lebcount "$CUR")
else
  CUR=""
fi

AVAIL=$(cat /sys/class/ubi/ubi0/avail_eraseblocks 2>/dev/null || \
  ubinfo /dev/ubi0 | sed -n 's/.*available logical eraseblocks: *\([0-9]*\).*/\1/p')
EXTRA=$(( NEED > CUR_LEBS ? NEED - CUR_LEBS : 0 ))

echo "fit:      $SIZE bytes -> $NEED LEBs"
echo "volume:   $VOL (current ${CUR_LEBS} LEBs)"
echo "free LEBs after removing it: $AVAIL"

CUR_SLOT=$(sed -n 's/.*boot_param.boot_image_slot=\([0-9]*\).*/\1/p' /proc/cmdline 2>/dev/null)
PAIR=rootfs
[ "$SLOT" = 1 ] && PAIR=rootfs2

DEFICIT=$(( EXTRA - AVAIL ))
if [ "$DEFICIT" -gt 0 ]; then
  echo "missing $DEFICIT LEBs for $VOL" >&2

  # The paired rootfs of the inactive slot is unused once this slot carries
  # the trampoline; removing it is safe and does not touch the running system.
  if { [ -z "$CUR_SLOT" ] || [ "$SLOT" != "$CUR_SLOT" ]; } &&
     PD=$(voldev "$PAIR"); then
    P_LEBS=$(lebcount "$PD")
    if [ "$SHRINK" = --shrink ]; then
      echo "removing inactive $PAIR ($P_LEBS LEBs)"
      HEADER=""
      if [ "$(dd if="$PD" bs=4 count=1 2>/dev/null)" = "hsqs" ]; then
        HEADER=$(mktemp)
        dd if="$PD" of="$HEADER" bs=4096 count=1 2>/dev/null
      fi
      ubirmvol /dev/ubi0 -N "$PAIR"
      ensure_rootfs_stub "$PAIR" "$HEADER"
      if [ -n "$HEADER" ]; then rm -f "$HEADER"; fi
      AVAIL=$(cat /sys/class/ubi/ubi0/avail_eraseblocks)
      DEFICIT=$(( EXTRA - AVAIL ))
    else
      echo "remove it with: ubirmvol /dev/ubi0 -N $PAIR" >&2
    fi
  fi

  if [ "$DEFICIT" -gt 0 ]; then
    if RD=$(voldev rootfs_data); then
      RD_LEBS=$(lebcount "$RD")
      if [ "$RD_LEBS" -gt "$DEFICIT" ]; then
        NEW=$(( RD_LEBS - DEFICIT ))
        echo "shrink the OpenWrt overlay with:" >&2
        echo "  ubirsvol /dev/ubi0 -N rootfs_data -S $NEW" >&2
        if [ "$SHRINK" = --shrink ]; then
          echo "shrinking rootfs_data: $RD_LEBS -> $NEW LEBs"
          ubirsvol /dev/ubi0 -N rootfs_data -S "$NEW"
          AVAIL=$(cat /sys/class/ubi/ubi0/avail_eraseblocks)
          DEFICIT=$(( EXTRA - AVAIL ))
        fi
      fi
    fi
  fi

  if [ "$SHRINK" != --shrink ]; then
    echo "re-run with --shrink to do it automatically" >&2
    exit 1
  fi
  if [ "$DEFICIT" -gt 0 ]; then
    echo "still missing $DEFICIT LEBs for $VOL" >&2
    exit 1
  fi
fi

if [ "$BACKUP" = --backup ] && [ -n "$CUR" ]; then
  OUT="/tmp/${VOL}.backup.$(date +%Y%m%d%H%M%S)"
  echo "backing up $CUR -> $OUT"
  cat "$CUR" > "$OUT"
fi

[ -n "$CUR" ] && ubirmvol /dev/ubi0 -N "$VOL"

echo "creating $VOL with $NEED LEBs"
ubimkvol /dev/ubi0 -N "$VOL" -s $(( NEED * LEB ))

DEV=$(voldev "$VOL")
echo "writing $FIT -> $DEV"
ubiupdatevol "$DEV" -s "$SIZE" "$FIT"

# Keep U-Boot's paired-rootfs validation happy even if the volume was already
# missing/empty before this run.
ensure_rootfs_stub "$PAIR"

if [ "$SWITCH" = --switch ]; then
  echo "switching U-Boot to slot $SLOT"
  if [ -f /etc/fw_env.config ]; then
    fw_setenv dual_boot.slot_${SLOT}_invalid 0
    fw_setenv dual_boot.current_slot "$SLOT"
  else
    printf '/dev/ubi0_0 0 0x80000 0x80000 1\n' > /tmp/fw_env.config
    fw_setenv -c /tmp/fw_env.config dual_boot.slot_${SLOT}_invalid 0
    fw_setenv -c /tmp/fw_env.config dual_boot.current_slot "$SLOT"
  fi
fi

echo
echo "done. reboot and watch the serial console (115200)."
echo "rollback: fw_setenv dual_boot.current_slot 0"
