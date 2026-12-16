# Kickstart for the installer ISO (see installer/Containerfile).
#
# Nothing here sets users, so Anaconda stops at its hub and asks for them:
# nothing is written to disk until someone presses "Begin Installation".
# Do NOT add users (rootpw, user) together with a reboot line unless you want
# the install to wipe every disk without prompting.
#
# The PAYLOAD_REF placeholders below are replaced with the server image when
# the installer is built (installer/Containerfile).

# Install the server image from the copy embedded in the ISO (no network
# needed), then make the installed system track it in the registry, so
# `bootc upgrade` pulls updates from there, and only accepts signed ones
# (--enforce-container-sigpolicy: see the policy in the Containerfile).
ostreecontainer --url=@PAYLOAD_REF@ --transport=containers-storage --no-signature-verification
%post --erroronfail
set -e
bootc switch --mutate-in-place --transport registry --enforce-container-sigpolicy @PAYLOAD_REF@
%end


# Intentionally left free of user settings: set them in the installer.
# These only pre-fill the installer screens; they can still be changed there.
keyboard --vckeymap=gb --xlayouts=gb
timezone Europe/London --utc
# Without this, Anaconda saves a NIC it didn't bring up with autoconnect=no,
# and that profile stops NetworkManager making its automatic DHCP connection.
network --device=link --bootproto=dhcp --onboot=yes --activate --hostname=miniserver
# Anaconda sets the default systemd target itself, overriding the image's
# graphical.target with multi-user.target after a text install. Keep graphical.
xconfig --startxonboot
# Partitioning is written by the %pre script below, which runs before this
# line is read: every disk is wiped and one btrfs volume, RAID1 for data and
# metadata, spans all of them. An ext4 /boot is an mdraid RAID1 mirror on
# every disk (md metadata 1.0, stored at the end of the partition, so GRUB
# sees each copy as a plain ext4 partition), and every disk has its own EFI
# system partition (ESP), so the machine can still load its kernel when any
# one disk is gone. The ESPs are not mirrored with md: bootupd only installs
# to real ESPs (an md member has the wrong partition type), and the firmware
# writes to an ESP behind md's back. bootupd installs and updates the first
# disk's ESP (/boot/efi); esp-sync copies it to the others (see %post).
# /home is a subvolume of the btrfs volume, so that snapper can snapshot it
# (btrfs only snapshots whole subvolumes). The OS is in another, root, and not in
# the volume's top level: there, bootc's mounts of /etc and /var look like mounts of
# the top level to Btrfs Assistant, and it can't find the snapshots. Anaconda puts
# rootflags=subvol=root on the kernel command line, which systemd adds to the
# image's rootflags=degraded.
# Every member of the btrfs volume is encrypted with LUKS. No passphrase is set
# here, so Anaconda asks for one before it shows its hub. Booting takes
# the passphrase, except after the nightly update (/usr/libexec/luks-unattended in
# the image).
# /boot and the ESPs are not encrypted.
# No swap partition: zram is set up in the image.
%include /tmp/part.ks

%pre --log=/tmp/part.log
# Whole, fixed, writable disks. Leave out zram, eMMC boot areas and the disk
# holding the installer (it has an iso9660 filesystem).
disks=
for d in $(lsblk -dnro NAME,TYPE,RM,RO | awk '$2 == "disk" && $3 == 0 && $4 == 0 {print $1}'); do
  case $d in zram*|mmcblk*boot*) continue ;; esac
  lsblk -nro FSTYPE "/dev/$d" | grep -qx iso9660 && continue
  disks="$disks $d"
done
set -- $disks
echo "disks for the install:$disks"
# No usable disk: write nothing, so the installer asks instead.
: > /tmp/part.ks
[ $# -ge 1 ] || exit 0
# RAID1 needs two disks; with one, keep mkfs.btrfs's defaults.
raid=
[ $# -ge 2 ] && raid="--data=raid1 --metadata=raid1"
{
  echo "ignoredisk --only-use=$(echo $disks | tr ' ' ,)"
  echo "zerombr"
  echo "clearpart --all --initlabel --disklabel=gpt"
  # With one disk, a plain /boot; with more, a RAID1 mirror.
  # Kickstart names: raid.boot.N are mirror members, btrfs.N the btrfs volume
  # members, N counting the disks from 1.
  n=0 boot= members=
  for d in $disks; do
    n=$((n + 1))
    if [ -d /sys/firmware/efi ]; then
      # An ESP on every disk. Only the first is /boot/efi; Anaconda needs a
      # mount point to create the others, and %post takes them out of fstab.
      esp=/boot/efi
      [ $n -ge 2 ] && esp=/boot/efi$n
      echo "part $esp --fstype=efi --size=600 --ondisk=$d"
    else
      # GRUB's core image for BIOS machines: one per disk.
      echo "part biosboot --fstype=biosboot --size=1 --ondisk=$d"
    fi
    [ $# -ge 2 ] && echo "part raid.boot.$n --size=1024 --ondisk=$d" && boot="$boot raid.boot.$n"
    [ $# -ge 2 ] || echo "part /boot --fstype=ext4 --size=1024 --ondisk=$d"
    echo "part btrfs.$n --size=1024 --grow --ondisk=$d --encrypted --luks-version=luks2"
    members="$members btrfs.$n"
  done
  [ -n "$boot" ] && echo "raid /boot --level=RAID1 --fstype=ext4 --device=boot$boot"
  echo "btrfs none --label=mini-server $raid$members"
  # The last argument is the volume it is in, by its label. Anaconda looks for
  # subvolumes by that name too, so no subvolume can have the same one.
  echo "btrfs / --subvol --name=root mini-server"
  echo "btrfs /home --subvol --name=home mini-server"
} > /tmp/part.ks
cat /tmp/part.ks
%end

# Anaconda writes a / line to fstab with btrfs mount options. On bootc, / is
# a composefs overlay mounted by the initrd (from root= and rootflags=), so
# systemd-remount-fs fails applying those options to it and the system
# starts 'degraded'. bootc's own installer writes no / line; do the same.
# The extra ESPs (/boot/efi2, ...) are not mounted: esp-sync mounts them when
# it copies /boot/efi to them. /boot/efi itself is on the first disk only, so
# it is nofail: with that disk gone the system boots without it, and esp-sync
# mounts the ESP of a disk that is there at /boot/efi instead.
# /home is a symlink to /var/home. systemd resolves it, but Cockpit compares the
# paths as they are and warns that the mount will move on the next boot.
%post --erroronfail
set -e
awk '
  $2 == "/" || $2 ~ /^\/boot\/efi[0-9]+$/ { next }
  $2 == "/boot/efi" { $4 = $4 ",nofail,x-systemd.device-timeout=10s" }
  $2 == "/home" { $2 = "/var/home" }
  { print }
' /etc/fstab > /etc/fstab.new
mv /etc/fstab.new /etc/fstab
cat /etc/fstab
# The initrd unlocks the disks (see kargs.d/30-luks.toml in the image). Have the
# booted system leave them alone until the end of the shutdown
# (x-initrd.attach), and not wait for one that is missing (nofail).
if [ -f /etc/crypttab ]; then
awk '
  NF >= 2 && $1 !~ /^#/ {
    opts = "tpm2-device=auto,discard,nofail,x-initrd.attach"
    print $1, $2, (NF >= 3 ? $3 : "none"), opts
    next
  }
  { print }
' /etc/crypttab > /etc/crypttab.new
cat /etc/crypttab.new > /etc/crypttab
rm /etc/crypttab.new
cat /etc/crypttab
fi
# GRUB's environment, which holds greenboot's boot counter, goes on the ESP:
# GRUB cannot write to /boot, an md mirror (see
# /usr/lib/bootupd/grub2-static/configs.d/08_greenboot.cfg in the image).
# /boot/grub2/grubenv links to it, so grub2-editenv (and greenboot) use it
# too. BIOS machines have no ESP: they keep it in /boot, without counting.
if mountpoint -q /boot/efi; then
  env=/boot/efi/EFI/fedora/grubenv
  if [ -f /boot/grub2/grubenv ] && [ ! -L /boot/grub2/grubenv ]; then
    cp /boot/grub2/grubenv "$env"
  else
    grub2-editenv "$env" create
  fi
  ln -sfn ../efi/EFI/fedora/grubenv /boot/grub2/grubenv
  # Tell GRUB which ESP that is (/boot/efi, on the first disk).
  uuid=$(lsblk -no UUID "$(findmnt -nvfo SOURCE /boot/efi)")
  [ -n "$uuid" ]
  printf 'set greenboot_esp_uuid=%s\n' "$uuid" > /boot/grub2/greenboot-esp.cfg
  ls -l /boot/grub2/grubenv "$env"
  cat /boot/grub2/greenboot-esp.cfg
fi
# Where snapper keeps its snapshots of /home. `snapper create-config` would
# make this, but the config is already in the image
# (/etc/snapper/configs/home, see the Containerfile). tmpfiles.d/home-snapshots.conf sets its
# permissions at boot.
btrfs subvolume create /var/home/.snapshots
# Copy the ESP that bootupd just installed to the other disks.
/usr/libexec/esp-sync
%end
