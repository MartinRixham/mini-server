#!/bin/sh
# Runs at shutdown, from the unpacked initramfs. systemd moves file systems it
# could not unmount, here /etc on the btrfs root, to /run/shutdown/mounts. dracut
# only unmounts what is under /oldroot, so it could not close the LUKS disks below
# them, and tried for 7 minutes. They are no longer in use now: unmount them.
while read -r _ mp _; do
    case $mp in
        */shutdown/mounts/*) umount "$mp" ;;
    esac
done < /proc/mounts
:
