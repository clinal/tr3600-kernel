# Appended to target/linux/mediatek/image/filogic.mk by scripts/build.sh.
#
# Same device definition as the known-good local OpenWrt tree, plus the USB
# storage kmods (the NixOS root lives on a USB stick).

define Device/cudy_tr3600-v1
  DEVICE_VENDOR := Cudy
  DEVICE_MODEL := TR3600
  DEVICE_VARIANT := v1
  DEVICE_DTS := mt7987b-cudy-tr3600-v1
  DEVICE_DTS_DIR := ../dts
  SUPPORTED_DEVICES += R126
  DEVICE_PACKAGES := mt7987-2p5g-phy-firmware kmod-mt7990-firmware \
	kmod-hwmon-pwmfan kmod-usb3 kmod-usb-storage kmod-usb-storage-uas
  KERNEL_IN_UBI := 1
  KERNEL_LOADADDR := 0x40000000
  UBINIZE_OPTS := -E 5
  BLOCKSIZE := 128k
  PAGESIZE := 2048
  IMAGE_SIZE := 237824k
  IMAGE/sysupgrade.bin := sysupgrade-tar | append-metadata
endef
TARGET_DEVICES += cudy_tr3600-v1
