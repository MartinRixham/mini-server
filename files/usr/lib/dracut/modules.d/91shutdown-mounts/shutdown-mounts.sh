#!/bin/sh
# Runs at shutdown, from the unpacked initramfs. systemd moves file systems it
# could not unmount, here /etc on the btrfs root, to /run/shutdown/mounts. dracut
# only unmounts what is under /oldroot, so it could not close the LUKS disks below
# them, and tried for 7 minutes. Unmount them.
#
# They can still be in use: when the machine shuts down while it is still booting,
# the boot's plymouthd can survive with /var/log/boot.log open. systemd spares it,
# and dracut only kills what uses /oldroot. So kill what uses them first.
while read -r _ mp _; do
    case $mp in
        */shutdown/mounts/*)
            # Fails if it killed something: give that a moment to exit.
            killall_proc_mountpoint "$mp" || sleep 0.2
            umount "$mp"
            ;;
    esac
done < /proc/mounts

# The same process can have kept dracut from unmounting /oldroot, which it tried
# before this hook. Mounts can be nested or stacked, so go over them a few times.
for _ in 1 2 3 4 5; do
    grep -q ' /oldroot[/ ]' /proc/mounts || break
    while read -r _ mp _; do
        case $mp in
            /oldroot | /oldroot/*) umount "$mp" 2> /dev/null ;;
        esac
    done < /proc/mounts
done
:
