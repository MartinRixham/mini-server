#!/bin/bash
# Unmount the file systems systemd leaves behind at shutdown, before dracut
# closes the encrypted disks (25-dm-shutdown.sh).

check() {
    return 0
}

depends() {
    echo shutdown
}

install() {
    inst_multiple grep sleep umount
    inst_hook shutdown 10 "$moddir/shutdown-mounts.sh"
}
