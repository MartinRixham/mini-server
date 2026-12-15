#!/bin/sh
# Runs in the initrd. Give every disk of the btrfs root time to show up; a
# normal boot mounts /sysroot well before then and this exits unused.
#
# A disk that is being unlocked (LUKS) is there, so don't count that time:
# someone may be typing the passphrase, and mounting one disk of the mirror
# before the other is unlocked would leave them out of step.
waited=0
while [ "$waited" -lt 30 ]; do
    sleep 1
    mountpoint -q /sysroot && exit 0
    if [ -n "$(systemctl list-units --plain --no-legend --state=activating 'systemd-cryptsetup@*.service')" ]; then
        waited=0
    else
        waited=$((waited + 1))
    fi
done
echo "<2>btrfs root still incomplete after 30s: mounting it degraded (a disk is missing)"
touch /run/btrfs-degraded
# dracut waits for every LUKS disk on the kernel command line, and fails the
# boot when one doesn't show up. The root can do without: stop waiting.
rm -f /var/lib/dracut/hooks/initqueue/finished/90-crypt.sh
udevadm trigger --action=change --subsystem-match=block --property-match=ID_BTRFS_READY=0
