FROM quay.io/fedora/fedora-bootc:45

# A server with a GNOME desktop: Fedora Server's package selection plus the
# GNOME group, baked into the image (a bootc install copies the image as-is, so
# software can't be picked in the installer). Boot to the graphical login.
# zram swap comes from zram-generator-defaults, which the server group pulls in.
# mcelog only supports Intel CPUs: on AMD it fails at every boot and leaves the
# system 'degraded'. The kernel reports machine checks itself, so drop it.
# bootupd before 0.4.0 won't follow the installer's /boot/grub2/grubenv link to
# the EFI system partition (see below), so bootloader-update.service fails and
# leaves the system 'degraded'. Fedora 45 only has a newer one in
# updates-testing so far; this line does nothing once the base image has it.
# GNOME Software's rpm-ostree plugin asks for an admin password at every login
# to refresh the RPM repos. bootc updates the system, so drop the plugin.
# PackageKit doesn't run on image-based systems, so its command-not-found helper
# only adds a D-Bus error to every mistyped command: drop it too.
# Virtual machines are managed with virt-manager instead of the GNOME group's
# Boxes.
# rpm-ostree-countme only reports to Fedora's usage statistics, and leaves the
# system 'degraded' when it can't reach the mirrors. Mask its timer: Fedora's
# presets would enable it again at the first boot if it were just disabled.
# multipathd-queueing.service fails at every shutdown unless multipathd runs,
# which it doesn't without an /etc/multipath.conf: mask it.
# systemd-tmpfiles expects /usr/local/sbin, which the base image doesn't have,
# and can't make it on a machine, where /usr is read-only.
RUN dnf -y group install --exclude=gnome-boxes \
      server-product-environment gnome-desktop && \
    dnf -y install greenboot virt-manager libvirt-daemon-kvm \
      libvirt-daemon-config-network snapper btrfs-assistant \
      btrfsmaintenance && \
    dnf -y install --enablerepo=updates-testing 'bootupd >= 0.4.0' && \
    dnf -y remove mcelog gnome-software-rpm-ostree \
      PackageKit-command-not-found && \
    dnf clean all && \
    systemctl set-default graphical.target && \
    systemctl mask rpm-ostree-countme.timer multipathd-queueing.service && \
    mkdir -p /usr/local/sbin

# Keep booting when one disk of the RAID1 btrfs root dies (see the installer
# kickstart in installer/install.ks): rootflags=degraded, plus a dracut module that
# lets the initrd mount the root degraded once it has waited 30s for missing
# disks. The /boot md mirror is started degraded by mdadm's own last-resort
# timer. disk-health.timer then reports the missing disk.
# The initramfs ships prebuilt in the image, so rebuild it to add the module.
# dracut copies /root, a link to /var/roothome, which only exists once booted.
# At shutdown dracut-shutdown.service unpacks the initramfs again, to detach the
# root disks from there. It doesn't know bootc's name for it (initramfs.img), so
# link the name it looks for.
# Every disk has its own EFI system partition: esp-sync.service copies the one
# bootupd updates to the others at every boot (see files/usr/libexec/esp-sync).
# Nightly, bootc-fetch-apply-updates.service also installs firmware and Flatpak
# updates
# (files/usr/lib/systemd/system/bootc-fetch-apply-updates.service.d).
# Flathub is set up by files/etc/flatpak/remotes.d: flatpak adds the remotes it
# finds there by itself. `flatpak remote-add` would write to /var, which an
# update doesn't change on machines that are already installed.
#
# Hourly snapshots of the home directories: snapper's timers, with its default
# config (how many to keep) pointed at /var/home. `snapper create-config` would
# need the subvolume to exist, so copy the template. The installer makes /home the btrfs
# subvolume that needs. The OS itself needs no snapshots: bootc keeps the
# previous image. Btrfs Assistant is a graphical way to browse and restore them.
#
# btrfs maintenance: a monthly scrub and a weekly balance, scheduled in
# files/etc/sysconfig/btrfsmaintenance. btrfsmaintenance-refresh-cron.sh makes
# the timers from that file; it hides errors, so check them. The .path unit runs
# it again when the file is changed on a machine.
#
# Automatic rollback of a bad update (greenboot, installed above): when bootc
# stages a new image, a boot counter is set in GRUB's environment
# (files/usr/lib/systemd/system/greenboot-set-rollback-trigger.service.d).
# GRUB can't write to the md /boot, so that is kept on the ESP instead
# (EFI/fedora/grubenv; files/ replaces greenboot's GRUB snippet with
# usr/lib/bootupd/grub2-static/configs.d/08_greenboot.cfg, and the installer
# links /boot/grub2/grubenv to it). GRUB counts down every boot, and the
# health check (files/usr/lib/greenboot/check/required.d) clears the counter
# once the server is up; when it fails, greenboot reboots. After 3 failed boots GRUB
# starts the previous image, and greenboot makes it the default. Boots that
# never reach the health check also reboot, so they count: a kernel panic or
# a failed initrd (kargs.d/20-greenboot.toml), and a hang if the machine has a
# hardware watchdog (system.conf.d/50-watchdog.conf).
COPY files/ /
RUN kver=$(ls /usr/lib/modules) && \
    mkdir -p "$(realpath -m /root)" && \
    DRACUT_NO_XATTR=1 dracut --force "/usr/lib/modules/$kver/initramfs.img" "$kver" && \
    ln -s initramfs.img "/usr/lib/modules/$kver/initrd" && \
    systemctl enable disk-health.timer esp-sync.service greenboot-healthcheck.service \
      snapper-timeline.timer snapper-cleanup.timer && \
    sed 's|^SUBVOLUME=.*|SUBVOLUME="/var/home"|' \
      /usr/share/snapper/config-templates/default > /etc/snapper/configs/home && \
    grep -qx 'SUBVOLUME="/var/home"' /etc/snapper/configs/home && \
    grep -qx 'TIMELINE_CREATE="yes"' /etc/snapper/configs/home && \
    /usr/share/btrfsmaintenance/btrfsmaintenance-refresh-cron.sh systemd-timer && \
    systemctl enable btrfsmaintenance-refresh.path && \
    systemctl is-enabled btrfs-scrub.timer btrfs-balance.timer && \
    grep -qx 'OnCalendar=Sat .*' /etc/systemd/system/btrfs-scrub.timer.d/schedule.conf && \
    grep -qx 'OnCalendar=Sun .*' /etc/systemd/system/btrfs-balance.timer.d/schedule.conf

# Users' containers (toolboxes included) are stored in /var/lib/user-containers
# instead of their home directories, so the snapshots above don't keep deleted
# ones for years (files/usr/share/containers/storage.rootless.conf.d). Their
# SELinux labels are in files/etc/selinux/targeted/contexts/files. semanage
# writes that file again from its own copy when someone uses it on a machine, so
# put them there too. (semanage itself can't change the policy in a build.)
RUN install -m 600 /etc/selinux/targeted/contexts/files/file_contexts.local \
      /etc/selinux/targeted/active/file_contexts.local && \
    matchpathcon -n /var/lib/user-containers/1000/overlay | grep -q :container_ro_file_t:

# Verified updates: bootc only accepts a server image signed with the key whose
# public half is files/etc/pki/containers/mini-server.pub (CI signs every push;
# the installer has bootc enforce this policy, see installer/install.ks).
# bootc refuses to enforce a policy whose default accepts anything, so the
# default is reject and each transport accepts anything instead: images from
# anywhere else (toolbox, podman pull) work as before.
RUN jq '.default = [{"type": "reject"}] | \
      reduce ("docker", "docker-archive", "docker-daemon", "oci", "oci-archive", \
              "containers-storage", "dir", "sif", "tarball") as $t \
        (.; .transports[$t][""] //= [{"type": "insecureAcceptAnything"}]) | \
      .transports.docker["ghcr.io/martinrixham/mini-server"] = \
        [{"type": "sigstoreSigned", \
          "keyPath": "/etc/pki/containers/mini-server.pub"}]' \
      /usr/share/containers/policy.json > /etc/containers/policy.json

# RPMFission (https://github.com/MartinRixham/rpmfission): the repo file and
# its signing key are in files/etc. Import the key so dnf trusts it without
# asking.
# toolbox-terminal starts users' interactive terminals inside a toolbox
# container (root and SSH shells stay on the host).
# It brings in the foot terminal: keep foot itself in the app grid but hide
# its client and server launchers, which aren't for starting by hand.
# Containers have their own /etc, but read toolbox-terminal's prompt.sh from the
# host: have it read files/etc/profile.d/home-path.sh too, so that terminals
# open at ~ instead of /var/home/<user>.
RUN rpm --import /etc/pki/rpm-gpg/RPM-GPG-KEY-rpmfission && \
    dnf -y install zellij toolbox-terminal video-drivers-amd && \
    dnf clean all && \
    sed -i '/^\[Desktop Entry\]/a NoDisplay=true' \
      /usr/share/applications/footclient.desktop \
      /usr/share/applications/foot-server.desktop && \
    printf '\n%s\n' '. /run/host/etc/profile.d/home-path.sh' \
      >> /usr/share/toolbox-terminal/prompt.sh

# Clean up what the build left in /run, /tmp and /var (logs, caches; all of it
# is made again when needed). Machines only get the image's /var when they are
# installed, not with updates: have systemd-tmpfiles make the directories that
# packages expect there, from the linter's list of those that no package's own
# tmpfiles.d has. Podman mounts .containerenv, secrets and
# systemd/resolve/stub-resolv.conf (where /etc/resolv.conf links to) in /run
# itself: those can't be removed.
RUN find /run /tmp -mindepth 1 -maxdepth 1 ! -name .containerenv ! -name secrets \
      ! -path /run/systemd -exec rm -rf {} + && \
    find /run/systemd -mindepth 1 -maxdepth 1 ! -name resolve -exec rm -rf {} + && \
    rm -rf /var/cache/libdnf5 /var/lib/dnf/repos && \
    find /var/cache /var/log /var/account -type f -delete && \
    bootc container lint --no-truncate 2>&1 | \
      sed -n 's|^  \(d /var/.*\)|\1|p' > /usr/lib/tmpfiles.d/mini-server-var.conf && \
    bootc container lint
