FROM quay.io/fedora/fedora-bootc:45

# Fedora Server plus the GNOME desktop, baked in because a bootc install can't
# pick software in the installer.
# - bootupd: before 0.4.0, bootloader-update.service fails on the installer's
#   /boot/grub2/grubenv link to the ESP. Fedora 45 only has a newer one in
#   updates-testing; this does nothing once the base image has it.
# - virt-manager replaces the GNOME group's Boxes.
# - mcelog fails at every boot on AMD; the kernel reports machine checks itself.
# - gnome-software-rpm-ostree asks for an admin password at every login; bootc
#   does the updates.
# - PackageKit-command-not-found only prints D-Bus errors on image-based systems.
# - rpm-ostree-countme (usage statistics) fails when the mirrors are unreachable.
#   Masked, as presets would re-enable it at first boot.
# - multipathd-queueing fails at every shutdown when multipathd isn't running.
# - ollama-base and ollama-vulkan, not ollama: that also installs the ROCm backend,
#   which takes 6 GB, and AMD doesn't support ROCm on the server's Ryzen 7 7730U.
# - plymouth-system-theme: the graphical passphrase prompt (kargs.d/40-plymouth.toml).
#   Plymouth comes with Fedora Server, but only with text themes.
# - cage runs Iotas without a display for iotas-sync@.service.
# - systemd-tmpfiles needs /usr/local/sbin, and can't make it: /usr is read-only.
RUN dnf -y group install --exclude=gnome-boxes \
      server-product-environment gnome-desktop && \
    dnf -y install greenboot virt-manager libvirt-daemon-kvm \
      libvirt-daemon-config-network snapper btrfs-assistant \
      btrfsmaintenance ollama-base ollama-vulkan mesa-vulkan-drivers cage \
      plymouth-system-theme && \
    dnf -y install --enablerepo=updates-testing 'bootupd >= 0.4.0' && \
    dnf -y remove mcelog gnome-software-rpm-ostree \
      PackageKit-command-not-found && \
    dnf clean all && \
    systemctl set-default graphical.target && \
    systemctl mask rpm-ostree-countme.timer multipathd-queueing.service && \
    mkdir -p /usr/local/sbin

# Degraded boot: if a disk of the RAID1 btrfs root (installer/install.ks) dies,
# rootflags=degraded and the 91btrfs-degraded dracut module mount it anyway after
# waiting 30s. dracut starts the /boot md mirror degraded after about 2 minutes
# (rd.md.uuid), so such a boot takes that long. disk-health.timer reports the
# missing disk.
#
# Encryption: the root disks use LUKS (installer/install.ks). Booting takes the
# passphrase, except for the nightly update's reboot: update-reboot gives the TPM a
# key to the disks, and luks-unattended-disarm.service removes it once the new boot
# is healthy (see files/usr/libexec/luks-unattended).
#
# Initramfs: rebuilt to add that module, and 91shutdown-mounts, which lets the
# encrypted disks be closed at shutdown. dracut copies /root, a link to
# /var/roothome, which doesn't exist in the build. dracut-shutdown.service unpacks
# the initramfs at shutdown to detach the root disks, but looks for it as
# "initrd", so link that name.
#
# Bootloader: esp-sync.service copies the EFI system partition bootupd updates to
# the other disks at every boot.
#
# Updates: bootc-fetch-apply-updates.service.d adds firmware and Flatpak updates
# to the nightly OS update. Flathub comes from files/etc/flatpak/remotes.d, as
# `flatpak remote-add` writes to /var, which updates don't change.
#
# Home snapshots: hourly, by snapper with its default config pointed at /var/home.
# Copy the template, as `snapper create-config` needs the subvolume (made by the
# installer) to exist. The OS needs none: bootc keeps the previous image.
#
# btrfs maintenance: scheduled in files/etc/sysconfig/btrfsmaintenance.
# btrfsmaintenance-refresh-cron.sh makes the timers from it but hides errors, so
# check them. The .path unit reruns it when the file changes on a machine.
#
# Server services: quadlets in files/usr/share/containers/systemd, started by
# headless.target. podman-auto-update.timer updates their images every night.
#
# Rollback: for a new image, greenboot sets a boot counter on the ESP, as GRUB
# can't write to the md /boot (see 08_greenboot.cfg). GRUB counts down every boot
# and the health check (greenboot/check/required.d) clears the counter, or reboots
# if it fails. After 3 failed boots GRUB starts the previous image, and greenboot
# makes it the default. Kernel panics and initrd failures
# (kargs.d/20-greenboot.toml) and, with a hardware watchdog, hangs
# (system.conf.d/50-watchdog.conf) also reboot, so they count.
COPY files/ /
RUN kver=$(ls /usr/lib/modules) && \
    mkdir -p "$(realpath -m /root)" && \
    DRACUT_NO_XATTR=1 dracut --force "/usr/lib/modules/$kver/initramfs.img" "$kver" && \
    ln -s initramfs.img "/usr/lib/modules/$kver/initrd" && \
    systemctl enable disk-health.timer esp-sync.service luks-unattended-setup.service \
      luks-unattended-disarm.service greenboot-healthcheck.service \
      snapper-timeline.timer snapper-cleanup.timer podman-auto-update.timer && \
    sed 's|^SUBVOLUME=.*|SUBVOLUME="/var/home"|' \
      /usr/share/snapper/config-templates/default > /etc/snapper/configs/home && \
    grep -qx 'SUBVOLUME="/var/home"' /etc/snapper/configs/home && \
    grep -qx 'TIMELINE_CREATE="yes"' /etc/snapper/configs/home && \
    /usr/share/btrfsmaintenance/btrfsmaintenance-refresh-cron.sh systemd-timer && \
    systemctl enable btrfsmaintenance-refresh.path && \
    systemctl is-enabled btrfs-scrub.timer btrfs-balance.timer && \
    grep -qx 'OnCalendar=monthly' /etc/systemd/system/btrfs-scrub.timer.d/schedule.conf && \
    grep -qx 'OnCalendar=weekly' /etc/systemd/system/btrfs-balance.timer.d/schedule.conf

# Cockpit: the web console on port 9090, which comes with Fedora Server. The
# default firewall zone, public, doesn't let it in.
RUN systemctl enable cockpit.socket && \
    firewall-offline-cmd --add-service=cockpit && \
    firewall-offline-cmd --query-service=cockpit

# Users' containers (toolboxes included) are stored in /var/lib/user-containers,
# so home snapshots don't keep deleted ones (storage.rootless.conf.d). semanage
# regenerates file_contexts.local from its own copy when used on a machine, so put
# the SELinux labels there too; semanage can't change the policy in a build.
RUN install -m 600 /etc/selinux/targeted/contexts/files/file_contexts.local \
      /etc/selinux/targeted/active/file_contexts.local && \
    matchpathcon -n /var/lib/user-containers/1000/overlay | grep -q :container_ro_file_t:

# Only accept server images signed with our key (CI signs every push; the
# installer has bootc enforce this, see installer/install.ks). bootc refuses a
# policy whose default accepts anything, so reject by default and accept anything
# per transport: images from elsewhere (toolbox, podman pull) work as before.
RUN jq '.default = [{"type": "reject"}] | \
      reduce ("docker", "docker-archive", "docker-daemon", "oci", "oci-archive", \
              "containers-storage", "dir", "sif", "tarball") as $t \
        (.; .transports[$t][""] //= [{"type": "insecureAcceptAnything"}]) | \
      .transports.docker["ghcr.io/martinrixham/mini-server"] = \
        [{"type": "sigstoreSigned", \
          "keyPath": "/etc/pki/containers/mini-server.pub"}]' \
      /usr/share/containers/policy.json > /etc/containers/policy.json

# RPMFission (https://github.com/MartinRixham/rpmfission): import its key so dnf
# doesn't ask.
# toolbox-terminal starts users' interactive terminals in a toolbox container
# (root and SSH shells stay on the host). It brings in foot: hide foot's client
# and server launchers, which aren't for starting by hand. Containers have their
# own /etc but read prompt.sh from the host, so have it read home-path.sh too:
# terminals then open at ~ instead of /var/home/<user>.
RUN rpm --import /etc/pki/rpm-gpg/RPM-GPG-KEY-rpmfission && \
    dnf -y install zellij toolbox-terminal video-drivers-amd && \
    dnf clean all && \
    sed -i '/^\[Desktop Entry\]/a NoDisplay=true' \
      /usr/share/applications/footclient.desktop \
      /usr/share/applications/foot-server.desktop && \
    printf '\n%s\n' '. /run/host/etc/profile.d/home-path.sh' \
      >> /usr/share/toolbox-terminal/prompt.sh

# Clean up what the build left in /run, /tmp and /var, except what Podman mounts
# in /run (.containerenv, secrets, systemd/resolve/stub-resolv.conf).
# Updates don't change a machine's /var, so have systemd-tmpfiles make the
# directories packages expect there: those the linter lists as missing from
# tmpfiles.d.
RUN find /run /tmp -mindepth 1 -maxdepth 1 ! -name .containerenv ! -name secrets \
      ! -path /run/systemd -exec rm -rf {} + && \
    find /run/systemd -mindepth 1 -maxdepth 1 ! -name resolve -exec rm -rf {} + && \
    rm -rf /var/cache/libdnf5 /var/lib/dnf/repos && \
    find /var/cache /var/log /var/account -type f -delete && \
    bootc container lint --no-truncate 2>&1 | \
      sed -n 's|^  \(d /var/.*\)|\1|p' > /usr/lib/tmpfiles.d/mini-server-var.conf && \
    bootc container lint
