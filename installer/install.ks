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
# `bootc upgrade` pulls updates from there.
ostreecontainer --url=@PAYLOAD_REF@ --transport=containers-storage --no-signature-verification
%post --erroronfail
set -e
bootc switch --mutate-in-place --transport registry @PAYLOAD_REF@
%end


# Intentionally left free of user settings: set them in the installer.
# These only pre-fill the installer screens; they can still be changed there.
keyboard --vckeymap=gb --xlayouts=gb
timezone Europe/London --utc
# Without this, Anaconda saves a NIC it didn't bring up with autoconnect=no,
# and that profile stops NetworkManager making its automatic DHCP connection.
network --device=link --bootproto=dhcp --onboot=yes --activate
# Anaconda sets the default systemd target itself, overriding the image's
# graphical.target with multi-user.target after a text install. Keep graphical.
xconfig --startxonboot
# Partitioning is written by the %pre script below, which runs before this
# line is read: every disk is wiped and one btrfs volume, RAID1 for data and
# metadata, spans all of them. The EFI partition and an ext4 /boot are mdraid
# RAID1 mirrors on every disk, so the machine can still load its kernel when
# any one disk is gone. Anaconda uses md metadata 1.0 (stored at the end of
# the partition) for these, so the firmware and GRUB see each copy as a plain
# FAT or ext4 partition. No swap partition: zram is set up in the image.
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
  # With one disk, plain partitions; with more, a RAID1 mirror of each.
  # Kickstart names: raid.efi.N and raid.boot.N are mirror members, btrfs.N
  # the btrfs volume members, N counting the disks from 1.
  n=0 efi= boot= members=
  for d in $disks; do
    n=$((n + 1))
    if [ -d /sys/firmware/efi ]; then
      [ $# -ge 2 ] && echo "part raid.efi.$n --size=600 --ondisk=$d" && efi="$efi raid.efi.$n"
      [ $# -ge 2 ] || echo "part /boot/efi --fstype=efi --size=600 --ondisk=$d"
    else
      # GRUB's core image for BIOS machines: one per disk.
      echo "part biosboot --fstype=biosboot --size=1 --ondisk=$d"
    fi
    [ $# -ge 2 ] && echo "part raid.boot.$n --size=1024 --ondisk=$d" && boot="$boot raid.boot.$n"
    [ $# -ge 2 ] || echo "part /boot --fstype=ext4 --size=1024 --ondisk=$d"
    echo "part btrfs.$n --size=1 --grow --ondisk=$d"
    members="$members btrfs.$n"
  done
  [ -n "$efi" ] && echo "raid /boot/efi --level=RAID1 --fstype=efi --device=efi$efi"
  [ -n "$boot" ] && echo "raid /boot --level=RAID1 --fstype=ext4 --device=boot$boot"
  echo "btrfs / --label=root $raid$members"
} > /tmp/part.ks
cat /tmp/part.ks
%end

# Anaconda writes a / line to fstab with btrfs mount options. On bootc, / is
# a composefs overlay mounted by the initrd (from root= and rootflags=), so
# systemd-remount-fs fails applying those options to it and the system
# starts 'degraded'. bootc's own installer writes no / line; do the same.
%post
awk '$2 != "/"' /etc/fstab > /etc/fstab.new && mv /etc/fstab.new /etc/fstab
cat /etc/fstab
%end
