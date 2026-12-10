#!/bin/sh
# Runs in the initrd. Give every disk of the btrfs root time to show up; a
# normal boot mounts /sysroot well before then and this exits unused.
sleep 30
mountpoint -q /sysroot && exit 0
echo "<2>btrfs root still incomplete after 30s: mounting it degraded (a disk is missing)"
touch /run/btrfs-degraded
udevadm trigger --action=change --subsystem-match=block --property-match=ID_BTRFS_READY=0
