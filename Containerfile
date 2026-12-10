FROM quay.io/almalinuxorg/almalinux-bootc:10

# "Server with GUI": the same package selection as the AlmaLinux installer
# option, baked into the image (a bootc install copies the image as-is, so
# software can't be picked in the installer). Boot to the graphical login.
# mcelog only supports Intel CPUs: on AMD it fails at every boot and leaves the
# system 'degraded'. The kernel reports machine checks itself, so drop it.
RUN dnf -y group install graphical-server-environment && \
    dnf -y remove mcelog && \
    dnf clean all && \
    systemctl set-default graphical.target

# The GUI group pulls in NetworkManager-config-server, whose 00-server.conf sets
# no-auto-default=*: a NIC not configured in the installer would stay down.
# Undo that so any wired NIC comes up with DHCP out of the box.
RUN printf '[main]\nno-auto-default=\n' \
      > /usr/lib/NetworkManager/conf.d/50-auto-default.conf

# Compressed swap in RAM. zram-generator is in the base image, but without a
# config (Fedora ships one in zram-generator-defaults; AlmaLinux doesn't) it
# creates no device.
RUN printf '[zram0]\nzram-size = min(ram / 2, 8192)\ncompression-algorithm = zstd\n' \
      > /usr/lib/systemd/zram-generator.conf

# Keep booting when one disk of the RAID1 btrfs root dies (see the installer
# kickstart in config.toml): rootflags=degraded, plus a dracut module that
# lets the initrd mount the root degraded once it has waited 30s for missing
# disks. The /boot and /boot/efi md mirrors are started degraded by mdadm's
# own last-resort timer. disk-health.timer then reports the missing disk.
# The initramfs ships prebuilt in the image, so rebuild it to add the module.
COPY files/ /
RUN kver=$(ls /usr/lib/modules) && \
    DRACUT_NO_XATTR=1 dracut --force "/usr/lib/modules/$kver/initramfs.img" "$kver" && \
    systemctl enable disk-health.timer

# Add packages and configuration for the server here, e.g.:
# RUN dnf -y install tmux && dnf clean all

RUN bootc container lint
