#!/bin/bash
# Boot a RAID1 btrfs root with a disk missing: wait for every member first,
# then let it mount degraded (with rootflags=degraded on the kernel line).

check() {
    return 0
}

depends() {
    echo btrfs systemd
}

install() {
    inst_rules 65-btrfs-degraded.rules
    inst_script "$moddir/btrfs-degraded-wait.sh" /usr/libexec/btrfs-degraded-wait
    inst_simple "$moddir/btrfs-degraded-wait.service" \
        "$systemdsystemunitdir/btrfs-degraded-wait.service"
    inst_multiple sleep touch rm mountpoint udevadm systemctl
    $SYSTEMCTL -q --root "$initdir" add-wants initrd.target btrfs-degraded-wait.service
}
