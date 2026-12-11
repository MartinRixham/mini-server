#!/usr/bin/env bash
# Install the shipped installer ISO into a throwaway VM, boot the result and
# check it over SSH.
#
#   tests/install-test.sh ISO EXPECTED_IMAGE_REF
#
# The ISO is interactive, so the test boots the ISO's own kernel and initrd
# with a test-only kickstart (added to the initrd) that %includes the ISO's
# real kickstart (which sets up partitioning) and then adds the answers a
# person would give: lock root with an SSH key, power off.
# Networking is deliberately left unset: the image must bring the NIC up on
# its own.
#
# Needs: qemu-system-x86_64, qemu-img, KVM, OVMF, xorriso, cpio, ssh.
# Environment overrides:
#   OVMF_CODE / OVMF_VARS  UEFI firmware (default: Ubuntu's ovmf package)
#   CHECK_GUI=0            skip the "Server with GUI" checks
#   LOG_DIR                where serial logs go (default: a temp dir)
#   INSTALL_TIMEOUT / BOOT_TIMEOUT  seconds (default 3600 / 900)
set -euo pipefail

iso=$(realpath "$1")
expected_image=$2

OVMF_CODE=${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}
OVMF_VARS=${OVMF_VARS:-/usr/share/OVMF/OVMF_VARS_4M.fd}
CHECK_GUI=${CHECK_GUI:-1}
INSTALL_TIMEOUT=${INSTALL_TIMEOUT:-3600}
BOOT_TIMEOUT=${BOOT_TIMEOUT:-900}

work=$(mktemp -d)
LOG_DIR=${LOG_DIR:-$work}
mkdir -p "$LOG_DIR"
qemu_pid=
stream_pid=
cleanup() {
  [ -n "$qemu_pid" ] && kill "$qemu_pid" 2>/dev/null || true
  [ -n "$stream_pid" ] && kill "$stream_pid" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

log() { printf '\n==> %s\n' "$*"; }
# stream_log FILE PREFIX / stop_stream: echo a VM's serial log to stdout as it
# is written (the CI log shows the install and boots live), without terminal escape
# codes, each line prefixed.
stream_log() {
  : >> "$1"
  tail -n +1 -F "$1" 2>/dev/null > >(sed -uE \
    -e 's/\x1b\[[0-9;?!>=$]*[A-Za-z]//g' \
    -e 's/\x1bP[^\x1b]*\x1b\\//g; s/\x1bM//g' \
    -e 's/\x1b\][^\x07\x1b]*(\x07|\x1b\\)//g' \
    -e 's/\x1b[()][A-Z0-9]//g; s/\x1b[=>78c]//g; s/\x1b//g; s/\r//g' \
    -e "s/^/$2| /") &
  stream_pid=$!
}
stop_stream() {
  [ -n "$stream_pid" ] || return 0
  sleep 1 # let tail print the last lines
  kill "$stream_pid" 2>/dev/null || true
  stream_pid=
}
fail() {
  stop_stream
  printf '\nFAIL: %s\n' "$*" >&2
  for f in "$LOG_DIR"/*.log; do
    [ -f "$f" ] && { echo "--- last 50 lines of $f"; tail -n 50 "$f"; } >&2
  done
  exit 1
}

fw_format() { case $1 in *.qcow2) echo qcow2 ;; *) echo raw ;; esac; }
cp "$OVMF_VARS" "$work/vars"
chmod u+w "$work/vars"
qemu_common=(
  -machine q35,accel=kvm -cpu host -smp 4 -m 4096
  -drive "if=pflash,format=$(fw_format "$OVMF_CODE"),readonly=on,file=$OVMF_CODE"
  -drive "if=pflash,format=$(fw_format "$OVMF_VARS"),file=$work/vars"
  -display none
)
disk1=(-drive "file=$work/disk.qcow2,if=virtio,format=qcow2")
disk2=(-drive "file=$work/disk2.qcow2,if=virtio,format=qcow2")

log "Reading boot options from the ISO"
xorriso -osirrox on -indev "$iso" \
  -extract /images/pxeboot/vmlinuz "$work/vmlinuz" \
  -extract /images/pxeboot/initrd.img "$work/initrd.img" \
  -extract /EFI/BOOT/grub.cfg "$work/grub.cfg" 2>/dev/null
chmod u+w "$work/initrd.img"
# The kernel arguments of the ISO's install entry (the one with inst.stage2).
iso_args=$(grep -m1 -E '^[[:space:]]*linux(efi)?[[:space:]].*inst\.stage2=' "$work/grub.cfg" |
  awk '{$1 = $2 = ""; print}') || true
[ -n "$iso_args" ] || fail "no inst.stage2 boot entry in grub.cfg"
iso_ks=$(grep -om1 'inst\.ks=[^ ]*' <<<"$iso_args") || fail "no inst.ks in the install entry"
# Boot with the entry's own arguments (inst.stage2, enforcing=0, ...), but the
# test kickstart instead of the ISO's, and the console on serial.
boot_args=$(for a in $iso_args; do
  case $a in inst.ks=* | quiet | rhgb) ;; *) printf '%s ' "$a" ;; esac
done)
# The test kickstart %includes the ISO's: inst.ks=file:PATH is a file in the
# installer system, hd:LABEL:PATH one on the ISO (mounted at
# /run/install/repo).
case $iso_ks in
  inst.ks=file:*) iso_ks_include=${iso_ks#inst.ks=file:} ;;
  *) iso_ks_include=/run/install/repo${iso_ks##*:} ;;
esac
echo "install entry: $iso_args"
echo "$iso_ks (included from the test kickstart as $iso_ks_include)"

ssh-keygen -q -t ed25519 -N '' -f "$work/id"
mkdir "$work/ks"
cat > "$work/ks/test.ks" <<EOF
%include ${iso_ks_include}
cmdline
rootpw --lock
sshkey --username=root "$(cat "$work/id.pub")"
firstboot --disable
poweroff

# Test-only: copy the installed system's journal to the serial console so
# boot.log shows why SSH fails (network, sshd, key auth).
%post
mkdir -p /etc/systemd/journald.conf.d
printf '[Journal]\nForwardToConsole=yes\nTTYPath=/dev/ttyS0\nMaxLevelConsole=info\n' \
  > /etc/systemd/journald.conf.d/test-console.conf
# Show the network profiles the installer wrote (install.log).
{
  echo '--- NetworkManager profiles written by the installer'
  for f in /etc/NetworkManager/system-connections/* \
           /var/lib/NetworkManager/no-auto-default.state; do
    [ -e "\$f" ] && { echo "### \$f"; cat "\$f"; }
  done
  echo '--- end of NetworkManager profiles'
} > /dev/ttyS0 2>&1 || true
%end

# Test-only: if the install fails, show why on the serial console. Anaconda's
# error dialog only quotes the failing command; its output is in these logs.
%onerror
{
  for f in /tmp/program.log /tmp/packaging.log /tmp/anaconda.log /tmp/storage.log; do
    [ -f "\$f" ] && { echo "--- last 150 lines of \$f"; tail -n 150 "\$f"; }
  done
  # Anaconda quotes a failing command's output, but systemd tools may log to
  # the journal instead: show that, and rerun a failed systemd-tmpfiles with
  # its debug log on the console.
  echo "--- journal: tmpfiles and errors"
  journalctl -b --no-pager -o short-monotonic | grep -aiE 'tmpfiles|error|fail' | tail -n 80
  cmd=\$(grep -aoE "systemd-tmpfiles [^']*" /tmp/anaconda.log /tmp/packaging.log 2>/dev/null | tail -n 1 | cut -d: -f2-)
  if [ -n "\$cmd" ]; then
    echo "--- rerun: \$cmd"
    findmnt -R /mnt/sysroot || true
    SYSTEMD_LOG_LEVEL=debug SYSTEMD_LOG_TARGET=console \$cmd 2>&1 | tail -n 80
    echo "exit code: \${PIPESTATUS[0]}"
  fi
  echo "--- end of installer logs"
} > /dev/ttyS0 2>&1 || true
%end
EOF
# An uncompressed cpio appended to the initrd adds /test.ks to it. The kernel
# only finds an archive that starts on a 4-byte boundary (else "Initramfs
# unpacking failed: invalid magic"), so first pad the initrd with zeros.
size=$(stat -c %s "$work/initrd.img")
truncate -s $(((size + 3) / 4 * 4)) "$work/initrd.img"
(cd "$work/ks" && echo test.ks | cpio --quiet -o -H newc) >> "$work/initrd.img"

# Two disks, to check the btrfs volume spans every drive.
qemu-img create -q -f qcow2 "$work/disk.qcow2" 40G
qemu-img create -q -f qcow2 "$work/disk2.qcow2" 20G

log "Installing (serial log: $LOG_DIR/install.log)"
stream_log "$LOG_DIR/install.log" install
rc=0
timeout "$INSTALL_TIMEOUT" qemu-system-x86_64 "${qemu_common[@]}" "${disk1[@]}" "${disk2[@]}" \
  -cdrom "$iso" \
  -kernel "$work/vmlinuz" -initrd "$work/initrd.img" \
  -append "${boot_args}inst.ks=file:/test.ks inst.cmdline console=ttyS0" \
  -nic user,model=virtio-net-pci \
  -serial "file:$LOG_DIR/install.log" -no-reboot || rc=$?
stop_stream
[ "$rc" = 124 ] && fail "install did not finish within ${INSTALL_TIMEOUT}s"
[ "$rc" = 0 ] || fail "qemu exited with $rc during install"
# In cmdline mode a failed install also powers off: tell it apart by
# Anaconda's error report.
if grep -aq 'The installer will now terminate' "$LOG_DIR/install.log"; then
  echo "--- Anaconda's error:" >&2
  sed 's/\x1b\[[0-9;?]*[A-Za-z]//g' "$LOG_DIR/install.log" |
    grep -a -B2 -A6 'The exact error message is' >&2 || true
  fail "the install failed (see above)"
fi

port=2222
vm() {
  ssh -i "$work/id" -p "$port" -o BatchMode=yes -o ConnectTimeout=5 \
    -o LogLevel=ERROR -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    root@127.0.0.1 "$@"
}
# boot_vm LOG_NAME QEMU_DISK_ARGS...: boot the installed system, wait for SSH.
boot_vm() {
  local name=$1; shift
  stream_log "$LOG_DIR/$name.log" "$name"
  qemu-system-x86_64 "${qemu_common[@]}" "$@" \
    -nic "user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:$port-:22" \
    -serial "file:$LOG_DIR/$name.log" &
  qemu_pid=$!
  local deadline=$((SECONDS + BOOT_TIMEOUT)) ssh_err
  until ssh_err=$(vm true 2>&1); do
    kill -0 "$qemu_pid" 2>/dev/null || fail "VM exited while booting"
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "no SSH within ${BOOT_TIMEOUT}s of boot; last ssh error: ${ssh_err:-<none>}"
    sleep 10
  done
  echo "SSH is up"
}
shutdown_vm() {
  vm systemctl poweroff || true
  wait "$qemu_pid" || true
  qemu_pid=
  stop_stream
}

log "Booting the installed disks (serial log: $LOG_DIR/boot.log)"
boot_vm boot "${disk1[@]}" "${disk2[@]}"

log "Checking the installed system"
state=$(vm systemctl is-system-running --wait || true)
echo "system state: $state"
if [ "$state" != running ]; then
  vm systemctl --failed --no-pager || true
  fail "system is '$state', not 'running'"
fi

# / is a composefs overlay on bootc; the real root filesystem is /sysroot.
vm btrfs filesystem show /sysroot || true
devices=$(vm findmnt -no FSTYPE /sysroot || true),$(vm btrfs filesystem show /sysroot | grep -c devid || true)
[ "$devices" = btrfs,2 ] || fail "root is not one btrfs volume on both disks (fstype,devices: $devices)"
vm btrfs filesystem df /sysroot
profiles=$(vm btrfs filesystem df /sysroot | awk -F'[:,] *' '$1 == "Data" || $1 == "Metadata" {print $1 "=" $2}' | sort | tr '\n' ' ' || true)
[ "$profiles" = "Data=RAID1 Metadata=RAID1 " ] || fail "btrfs profiles are '$profiles', expected RAID1 data and metadata"
echo "root is a RAID1 btrfs volume across both disks"

vm cat /proc/mdstat || true
# The md device shows as type raid1 with a partition on each disk under it.
info=$(vm 'src=$(findmnt -no SOURCE /boot); lsblk -dno TYPE "$src"; lsblk -snro TYPE "$src" | grep -cx part' || true)
[ "$(echo $info)" = "raid1 2" ] || fail "/boot is not a RAID1 mirror on both disks (lsblk: $(echo $info))"
echo "/boot is a RAID1 mirror across both disks"

# An EFI system partition on each disk, kept the same by esp-sync.
vm cat /etc/fstab
vm findmnt /boot/efi || fail "/boot/efi is not mounted"
vm systemctl is-active --quiet esp-sync.service ||
  { vm journalctl -b -u esp-sync.service --no-pager || true; fail "esp-sync.service did not succeed"; }
vm bash -s <<'EOF2' || fail "the disks' EFI system partitions are not the same, bootable copies"
set -eu
esps=$(lsblk -nrpo NAME,PARTTYPE | awk 'tolower($2) == "c12a7328-f81f-11d2-ba4b-00a0c93ec93b" {print $1}')
echo "EFI system partitions:" $esps
[ "$(echo "$esps" | wc -l)" = 2 ]
first=
for esp in $esps; do
  # One ESP is already mounted read-write at /boot/efi, and the kernel will
  # not mount the same vfat device again read-only: use the existing mount.
  dir=$(findmnt -nfo TARGET --source "$esp" || true)
  if [ -z "$dir" ]; then
    dir=$(mktemp -d)
    mount -t vfat -o ro "$esp" "$dir"
  fi
  ls "$dir"/EFI/BOOT/BOOTX64.EFI
  if [ -z "$first" ]; then first=$dir; else diff -r "$first" "$dir"; fi
done
EOF2
echo "each disk has an EFI system partition with the same contents"

# Firmware updates run with the nightly OS update.
vm systemctl cat bootc-fetch-apply-updates.service | grep -q firmware-update ||
  fail "the nightly update does not run firmware-update"
# Needs the LVFS: a failure here is reported, not fatal (as in the nightly run).
vm /usr/libexec/firmware-update || echo "warning: firmware-update failed (see above)" >&2
vm rm -f /run/firmware-update-reboot

vm bootc status
booted=$(vm bootc status --format=json | python3 -c \
  'import json,sys; print(json.load(sys.stdin)["status"]["booted"]["image"]["image"]["image"])')
[ "$booted" = "$expected_image" ] || fail "bootc tracks '$booted', expected '$expected_image'"
echo "bootc tracks $booted"
sig=$(vm bootc status --format=json | python3 -c \
  'import json,sys; print(json.load(sys.stdin)["status"]["booted"]["image"]["image"].get("signature"))')
[ "$sig" = containerPolicy ] || fail "bootc does not verify updates (signature: $sig)"
vm podman image trust show | grep -F "${expected_image%:*}" | grep -q sigstore ||
  fail "the container policy does not require a signature for ${expected_image%:*}"
echo "bootc only accepts signed updates"

if [ "$CHECK_GUI" = 1 ]; then
  target=$(vm systemctl get-default)
  [ "$target" = graphical.target ] || fail "default target is $target"
  vm systemctl is-active --quiet gdm || fail "gdm is not running"
  echo "graphical.target is the default and gdm is running"
fi

grep -qw rootflags=degraded <<<"$(vm cat /proc/cmdline)" ||
  fail "rootflags=degraded is not on the kernel command line: $(vm cat /proc/cmdline)"
vm systemctl is-enabled --quiet disk-health.timer || fail "disk-health.timer is not enabled"
vm systemctl start disk-health.service || fail "disk-health reports a problem with both disks present"
echo "degraded boot is set up and disk-health passes"
shutdown_vm

# The first disk holds the boot entry the installer made, so without it the
# firmware has to fall back to the second disk's copy of the EFI partition.
log "Booting with the first disk removed (serial log: $LOG_DIR/boot-degraded.log)"
boot_vm boot-degraded "${disk2[@]}"
vm findmnt /sysroot || fail "root is not mounted"
vm cat /proc/mdstat || true
# /boot/efi is the first disk's ESP, so it is not there: the system boots
# from the second disk's copy.
vm findmnt /boot || fail "/boot is not mounted with a disk missing"
vm systemctl is-active --quiet esp-sync.service ||
  { vm journalctl -b -u esp-sync.service --no-pager || true; fail "esp-sync.service failed with a disk missing"; }
if vm systemctl start disk-health.service; then
  fail "disk-health passed with a disk missing"
fi
vm journalctl -b -u disk-health.service --no-pager -n 20 || true
vm cat /run/motd.d/50-disk-health || fail "no disk warning for SSH logins"
echo "booted with a disk missing and disk-health reports it"
shutdown_vm
log "PASS"
