#!/usr/bin/env bash
set -e

ROOTDIR=$(pwd)

. $ROOTDIR/.defs.mk

ARCH=$(dpkg-architecture -qDEB_HOST_ARCH)
DATECODE=$(date +%Y%m%d%H%M%S00)

ISOPATH=$ROOTDIR/iso-images/$BUILDTYPE
ISOPATH_STAGE=$ROOTDIR/iso-images/$BUILDTYPE/stage_iso
IMAGEPATH=$ROOTDIR/images/$BUILDTYPE

# The nexus stage_iso re-squash is retired; the source image now comes straight
# from the authoritative vyos-build ISO, loop-mounted at $ISO_MNT below.
LIVE_IMAGE_ISO=$ROOTDIR/vyos-build/build/live-image-$ARCH.hybrid.iso

BOOT3OFFSET=0
SPLOFFSET=0x800
UBOOTOFFSET=0x1800
BOOTIMGSIZE_MB=7

if [[ "$BUILDTYPE" == "bookworm-am64xx-evm" ]]; then
    UENVFILE="$ROOTDIR/updates/uEnv/uEnv-am64x-evm.txt"
elif [[ "$BUILDTYPE" == "bookworm-j7200-evm" ]]; then
    UENVFILE="$ROOTDIR/updates/uEnv/uEnv-j72x-evm.txt"
else
    UENVFILE="$ROOTDIR/updates/uEnv/uEnv-igos.txt"
    SPLOFFSET=0x700
    UBOOTOFFSET=0x1000
    BOOTIMGSIZE_MB=4
    # Secure iGOS U-Boot bakes bootcmd into the signed image and never sources
    # uEnv.txt (ti-bdebstrap build_bsp.sh). Whether THIS image's u-boot is the
    # secure build is read from the ISO below (/boot/u-boot/secure_boot), not
    # from IGOS_SECURE, so the decision follows the u-boot actually shipped.
    IGOS_BOARD=1
fi

if [[ ! -e "$LIVE_IMAGE_ISO" ]]; then
    echo "Error: missing vyos-build ISO: $LIVE_IMAGE_ISO"
    exit 1
fi

IMG=$ROOTDIR/iso-images/$BUILDTYPE/igos-prod-firm-${BUILDTYPE}.img
BOOTIMG=$ROOTDIR/iso-images/$BUILDTYPE/igos-prod-boot-${BUILDTYPE}.img
SIZE=14G

WORKDIR=$ISOPATH/prod-work
ROOTFS=$WORKDIR/rootfs
UBOOTWORK=$WORKDIR/boot
ISO_MNT=$WORKDIR/iso
MOUNT=$ROOTFS/mnt
MOUNT_P2=$ROOTFS/mnt/p3/boot/efi
MOUNT_P3=$ROOTFS/mnt/p3


cleanup() {
    echo "Cleaning up..."

    sudo umount -lf "$ROOTFS/mnt/iso" 2>/dev/null || true
    sudo umount -lf "$ISO_MNT" 2>/dev/null || true
    sudo losetup -d "$ISO_LOOP" 2>/dev/null || true
    sudo umount -lf "$ROOTFS/dev" 2>/dev/null || true
    sudo umount -lf "$ROOTFS/proc" 2>/dev/null || true
    sudo umount -lf "$ROOTFS/sys" 2>/dev/null || true
    sudo umount -lf "$ROOTFS/run" 2>/dev/null || true
    sudo umount -lf "$MOUNT_P2" 2>/dev/null || true
    sudo umount -lf "$MOUNT_P3" 2>/dev/null || true
    sudo losetup -d "$LOOP" 2>/dev/null || true
    # cleanup the prod-work/rootfs and prod-work/boot work unsquashed directories
    sudo rm -rf $WORKDIR
}
trap cleanup EXIT

echo "Current pwd is ...${ROOTDIR}"
sudo mkdir -p $WORKDIR
sudo mkdir -p $ROOTFS

echo "Creating target partition p3 mount point ...${MOUNT_P3}"
sudo mkdir -p $MOUNT_P3

echo "Removing existing raw disk images ..."
files=$(find $ROOTDIR/iso-images/$BUILDTYPE -maxdepth 1 -type f -name "*.img")
if [ -n "$files" ]; then
    echo "Found .img files:"
    echo "$files"
    sudo find $ROOTDIR/iso-images/$BUILDTYPE -maxdepth 1 -type f -name "*.img" -delete
fi
sync

echo "Creating raw disk image..."
sudo truncate -s $SIZE "$IMG"

echo "Attaching loop device..."
LOOP=$(sudo losetup --show -fP "$IMG")

echo "Partitioning disk..."

sudo parted -s $LOOP mklabel gpt

# p1: U-Boot environment (RAW ~256KB)
sudo parted -s $LOOP mkpart UBOOT_ENV 1MiB 1.25MiB

# p2: EFI (FAT32)
sudo parted -s $LOOP mkpart EFI fat32 1.25MiB 513MiB
sudo parted -s $LOOP set 2 esp on

# p3: ROOT (EXT4)
sudo parted -s $LOOP mkpart ROOT ext4 513MiB 100%

sudo partprobe $LOOP
sleep 2

echo "Formatting filesystems..."

# DO NOT format p1 (raw env partition)

# Format EFI
sudo mkfs.vfat -n EFI ${LOOP}p2

# Format rootfs
sudo mkfs.ext4 -L persistence ${LOOP}p3

echo "Mounting target..."

# Mount root FIRST (now p3)
sudo mount ${LOOP}p3 "$MOUNT_P3"

# Create EFI mountpoint inside rootfs
sudo mkdir -p "$MOUNT_P2"

# Mount EFI (p2)
sudo mount ${LOOP}p2 "$MOUNT_P2"

echo "Extracting root filesystem..."
  
if [[ ! -d "$ROOTFS" ]]; then
    echo "Removing existing rootfs staging directory: $ROOTFS"
    sudo rm -rf $ROOTFS
fi

# Loop-mount the vyos-build ISO and source the squashfs + ISO tree from it
# (replaces the retired stage_iso).
sudo mkdir -p "$ISO_MNT"
ISO_LOOP=$(sudo losetup --show -f "$LIVE_IMAGE_ISO")
sudo mount -o ro "$ISO_LOOP" "$ISO_MNT"

sudo unsquashfs -f -d "$ROOTFS" "$ISO_MNT/live/filesystem.squashfs"

# Copy any customized uEnv.txt file for uboot into vFAT EFI partition, unless
# the ISO carries the secure iGOS u-boot (u-boot-<machine>-secure ships the
# secure_boot marker, staged to /boot/u-boot/ by vyos-build hook 27), which
# never reads it.
UBOOT_SECURE_MARKER="$ISO_MNT/boot/u-boot/secure_boot"
case "${IGOS_SECURE:-}" in
    1|true|yes|on)
        if [ ! -f "$UBOOT_SECURE_MARKER" ]; then
            echo "Error: IGOS_SECURE=${IGOS_SECURE} but the ISO's u-boot is not a Secure Boot build ($UBOOT_SECURE_MARKER missing)"
            exit 1
        fi
        ;;
esac
# The SoC type the u-boot was packaged for (u-boot package /usr/lib/u-boot/
# soc_type; packages without it are HS-FS) must be the one asked for: an HS-SE
# tiboot3 does not boot an unfused SoC, nor an HS-FS one a fused SoC.
UBOOT_SOC_MARKER="$ISO_MNT/boot/u-boot/soc_type"
UBOOT_SOC=$(cat "$UBOOT_SOC_MARKER" 2>/dev/null || echo hs-fs)
case "${IGOS_FUSED:-}" in
    1|true|yes|on) WANT_SOC=hs-se ;;
    *)             WANT_SOC=hs-fs ;;
esac
if [ "$UBOOT_SOC" != "$WANT_SOC" ]; then
    echo "Error: IGOS_FUSED=${IGOS_FUSED:-} wants a $WANT_SOC boot image but the ISO's u-boot is for $UBOOT_SOC SoCs"
    exit 1
fi
echo "U-Boot on the ISO is for $UBOOT_SOC SoCs"
if [ -n "${IGOS_BOARD:-}" ] && [ -f "$UBOOT_SECURE_MARKER" ]; then
    echo "Secure u-boot on the ISO ($(cat "$UBOOT_SECURE_MARKER" | cut -d' ' -f1)): skipping uEnv.txt; bootcmd is baked into the signed U-Boot"
else
    echo "Copying uEnv file ${UENVFILE} to uEnv.txt in the EFI partition"
    sudo cp $UENVFILE $MOUNT_P2/uEnv.txt
fi

echo "Preparing to chroot..."

sudo mount --bind /dev "$ROOTFS/dev"
sudo mount --bind /proc "$ROOTFS/proc"
sudo mount --bind /sys "$ROOTFS/sys"
sudo mount --bind /run "$ROOTFS/run"

sudo mkdir -p "$ROOTFS/mnt/iso"
sudo mount --bind "$ISO_MNT" "$ROOTFS/mnt/iso"

echo "Running prod_image.py with GRUB target: $LOOP"
# sudo chroot "$ROOTFS" ls -l "$LOOP"
sudo chroot "$ROOTFS" python3 /usr/lib/python3/dist-packages/vyos/system/prod_image.py --grub-target "$LOOP"

echo "==========================================================================="
echo "Production firmware image build complete: $IMG"
echo "==========================================================================="

# --- flash u-boot: consume the copy vyos-build already staged on the ISO -------
# vyos-build installs the per-flavor u-boot deb into the rootfs; hook
# 27-igos-uboot.binary stages tiboot3.bin/tispl.bin/u-boot.img into the ISO at
# /boot/u-boot/platform/. Whatever u-boot the ISO was built with IS the right one
# for this platform, so there is ONE uniform source -- no per-platform branch, no
# separate ti*-boot.squashfs. (Raw SoC ROM offsets are still set near the top.)
UBOOT_SRC="$ISO_MNT/boot/u-boot/platform"

if [[ ! -f "$UBOOT_SRC/tiboot3.bin" || ! -f "$UBOOT_SRC/tispl.bin" || ! -f "$UBOOT_SRC/u-boot.img" ]]; then
    echo "Error: u-boot payload missing on the ISO at $UBOOT_SRC"
    echo "       (vyos-build hook 27 did not stage it -- u-boot deb not installed?)"
    exit 1
fi

echo "Flashing u-boot from ISO: $UBOOT_SRC"
sudo dd if=/dev/zero of=$BOOTIMG bs=1M count=$BOOTIMGSIZE_MB

# tiboot3.bin
sudo dd if="$UBOOT_SRC/tiboot3.bin" of=$BOOTIMG bs=512 seek=$BOOT3OFFSET conv=notrunc

# tispl.bin
sudo dd if="$UBOOT_SRC/tispl.bin" of=$BOOTIMG bs=512 seek=$(($SPLOFFSET)) conv=notrunc

# u-boot.img
sudo dd if="$UBOOT_SRC/u-boot.img" of=$BOOTIMG bs=512 seek=$(($UBOOTOFFSET)) conv=notrunc

echo "==========================================================================="
echo "Production boot image build complete: $BOOTIMG"
echo "==========================================================================="


