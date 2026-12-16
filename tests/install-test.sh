#!/usr/bin/env bash
# Install the shipped installer ISO into a throwaway VM, boot the result and
# check it over SSH.
#
#   tests/install-test.sh ISO EXPECTED_IMAGE_REF
#
# The ISO is interactive, so the test boots the ISO's own kernel and initrd
# with a test-only kickstart (added to the initrd) that %includes the ISO's
# real kickstart (which sets up partitioning) and then adds the answers a
# person would give: an encryption passphrase, lock root with an SSH key, power off.
# The passphrase is typed on the serial console each time a VM is started. The
# reboots for updates have to do without: the VM's TPM (emulated by swtpm) unlocks
# the disks.
# Networking is deliberately left unset: the image must bring the NIC up on
# its own.
#
# The failure scenarios (broken updates, a missing disk) run at the same time,
# each in its own VM on a copy of the installed disks: 3 VMs with 4 GB each.
#
# Needs: qemu-system-x86_64, qemu-img, KVM, OVMF, swtpm, xorriso, cpio, ssh, python3.
# Environment overrides:
#   OVMF_CODE / OVMF_VARS  UEFI firmware (default: Ubuntu's ovmf package)
#   CHECK_GUI=0            skip the "Server with GUI" checks
#   LOG_DIR                where serial logs go (default: a temp dir); each
#                          scenario after the install has its own directory in it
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
scenario_pids=()
cleanup() {
  if [ "${#scenario_pids[@]}" -gt 0 ]; then
    kill "${scenario_pids[@]}" 2>/dev/null || true
    wait "${scenario_pids[@]}" 2>/dev/null || true
  fi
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
# use_vm_files DIR: run VMs with the firmware variables, TPM and disks in DIR.
use_vm_files() {
  vm_files=$1
  qemu_common=(
    -machine q35,accel=kvm -cpu host -smp 4 -m 4096
    -drive "if=pflash,format=$(fw_format "$OVMF_CODE"),readonly=on,file=$OVMF_CODE"
    -drive "if=pflash,format=$(fw_format "$OVMF_VARS"),file=$1/vars"
    -display none
  )
  disk1=(-drive "file=$1/disk.qcow2,if=virtio,format=qcow2")
  disk2=(-drive "file=$1/disk2.qcow2,if=virtio,format=qcow2")
}
use_vm_files "$work"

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

passphrase='install test passphrase'
ssh-keygen -q -t ed25519 -N '' -f "$work/id"
mkdir "$work/ks"
cat > "$work/ks/test.ks" <<EOF
%include ${iso_ks_include}
cmdline
rootpw --lock
sshkey --username=root "$(cat "$work/id.pub")"
firstboot --disable
poweroff

# The ISO's %pre (which runs before this one) leaves out the passphrase, so that
# Anaconda asks for it. Nobody is there to answer.
%pre --erroronfail
grep -q -- --encrypted /tmp/part.ks
! grep -q -- --passphrase /tmp/part.ks
sed -i 's/--encrypted/& --passphrase="$passphrase"/' /tmp/part.ks
%end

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
ssh_key=$work/id
vm() {
  ssh -i "$ssh_key" -p "$port" -o BatchMode=yes -o ConnectTimeout=5 \
    -o LogLevel=ERROR -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    root@127.0.0.1 "$@"
}
# asks_passphrase LOG: whether the disks' passphrase was asked for.
asks_passphrase() { [ "$(count_prompts "$1")" -gt 0 ]; }
count_prompts() { grep -aci 'enter passphrase for disk' "$1" || true; }
# type_passphrase LOG: wait until the passphrase is asked for, and type it.
# With slow_typing=1, take longer than the 30s the initrd gives disks to show up:
# it must not take a locked disk for a missing one.
type_passphrase() {
  local deadline=$((SECONDS + BOOT_TIMEOUT))
  until asks_passphrase "$1"; do
    kill -0 "$qemu_pid" 2>/dev/null || fail "VM exited before asking for the passphrase"
    [ "$SECONDS" -lt "$deadline" ] || fail "the passphrase was not asked for within ${BOOT_TIMEOUT}s"
    sleep 1
  done
  echo "asked for the passphrase"
  sleep $((${slow_typing:-0} ? 60 : 3))
  python3 - "$vm_files/serial.sock" "$passphrase" <<'EOF2'
import socket, sys, time
s = socket.socket(socket.AF_UNIX)
s.connect(sys.argv[1])
s.sendall(sys.argv[2].encode() + b"\r")
time.sleep(1)
EOF2
}
# boot_vm LOG_NAME QEMU_DISK_ARGS...: boot the installed system, wait for SSH.
boot_vm() {
  local name=$1; shift
  local log=$LOG_DIR/$name.log
  : > "$log"
  stream_log "$log" "$name"
  # The TPM's contents stay in tpm/. swtpm exits with the VM (--terminate).
  mkdir -p "$vm_files/tpm"
  swtpm socket --tpm2 --tpmstate "dir=$vm_files/tpm" \
    --ctrl "type=unixio,path=$vm_files/tpm.sock" --terminate --daemon
  qemu-system-x86_64 "${qemu_common[@]}" "$@" \
    -chardev "socket,id=tpm,path=$vm_files/tpm.sock" \
    -tpmdev emulator,id=tpm0,chardev=tpm -device tpm-crb,tpmdev=tpm0 \
    -nic "user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:$port-:22" \
    -chardev "socket,id=serial,path=$vm_files/serial.sock,server=on,wait=off,logfile=$log" \
    -serial chardev:serial &
  qemu_pid=$!
  type_passphrase "$log"
  local deadline=$((SECONDS + BOOT_TIMEOUT)) ssh_err
  until ssh_err=$(vm true 2>&1); do
    kill -0 "$qemu_pid" 2>/dev/null || fail "VM exited while booting"
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "no SSH within ${BOOT_TIMEOUT}s of boot; last ssh error: ${ssh_err:-<none>}"
    sleep 10
  done
  echo "SSH is up"
}
# A shutdown takes seconds. If something keeps the encrypted disks in use, dracut
# tries to close them for 7 minutes (see dracut module 91shutdown-mounts).
shutdown_vm() {
  local start=$SECONDS
  vm systemctl poweroff || true
  wait "$qemu_pid" || true
  qemu_pid=
  stop_stream
  echo "the shutdown took $((SECONDS - start))s"
  [ $((SECONDS - start)) -lt 120 ] || fail "the shutdown took $((SECONDS - start))s"
}

log "Booting the installed disks (serial log: $LOG_DIR/boot.log)"
slow_typing=1 boot_vm boot "${disk1[@]}" "${disk2[@]}"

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
# The OS is in a subvolume. Btrfs Assistant takes any mount with subvolid=5 for the
# volume's top level, and doesn't find the snapshots if it is another directory.
root=$(vm findmnt -no FSROOT /sysroot || true)
[ "$root" = /root ] || fail "the OS is not in the btrfs subvolume 'root' (findmnt: $root)"
top=$(vm findmnt -lnO subvolid=5 -o TARGET || true)
[ -z "$top" ] || fail "mounted from the btrfs top level, not a subvolume: $top"
echo "the OS is in its own subvolume"

# Every member of the root is on LUKS. The slots: the passphrase and the key for
# unattended updates, but no TPM.
vm lsblk -o NAME,TYPE,FSTYPE,MOUNTPOINTS
vm cat /etc/crypttab /proc/cmdline
vm bash -s <<'EOF2' || fail "the root is not encrypted on both disks, or has the wrong keys"
set -eu
members=$(btrfs filesystem show --raw /sysroot | awk '$1 == "devid" {print $NF}')
[ "$(echo "$members" | wc -l)" = 2 ]
for member in $members; do
  [ "$(lsblk -dno TYPE "$member")" = crypt ]
  dmsetup table "$member" | grep -qw allow_discards
  disk=$(lsblk -nsrpo NAME,FSTYPE "$member" | awk '$2 == "crypto_LUKS" {print $1}')
  slots=$(systemd-cryptenroll "$disk")
  echo "$disk:"; echo "$slots"
  [ "$(echo "$slots" | grep -cw password)" = 2 ]
  ! echo "$slots" | grep -w tpm2
done
[ "$(stat -c %U:%a /var/lib/luks-unattended/key)" = root:600 ]
systemctl is-active luks-unattended-setup.service luks-unattended-disarm.service
EOF2
if grep -aq 'mounting it degraded' "$LOG_DIR/boot.log"; then
  fail "the root was mounted degraded while the passphrase was being typed"
fi
echo "the root is encrypted on both disks"

# The nightly update's reboot, here as if for new firmware: nobody types the
# passphrase, and afterwards the TPM can't unlock the disks any more.
[ "$(vm systemctl show -P ExecStart bootc-fetch-apply-updates.service | grep -o 'argv\[\]=[^;]*' | tr -d '\n')" = \
  'argv[]=/usr/bin/bootc upgrade --quiet argv[]=/usr/libexec/update-reboot ' ] ||
  fail "the nightly update does not end with update-reboot"
tpm_locked() {
  vm 'systemctl is-active --quiet luks-unattended-disarm.service &&
    for disk in $(blkid -t TYPE=crypto_LUKS -o device); do
      ! systemd-cryptenroll "$disk" | grep -w tpm2 || exit 1
    done'
}
old_boot=$(vm cat /proc/sys/kernel/random/boot_id)
prompts=$(count_prompts "$LOG_DIR/boot.log")
start=$SECONDS
vm 'touch /run/firmware-update-reboot && systemd-run -q /usr/libexec/update-reboot'
deadline=$((SECONDS + BOOT_TIMEOUT))
until boot=$(vm cat /proc/sys/kernel/random/boot_id 2>/dev/null) && [ "$boot" != "$old_boot" ]; do
  [ "$(count_prompts "$LOG_DIR/boot.log")" = "$prompts" ] ||
    fail "the update's reboot asked for the passphrase"
  [ "$SECONDS" -lt "$deadline" ] || fail "the VM did not reboot for an update within ${BOOT_TIMEOUT}s"
  sleep 5
done
state=$(vm systemctl is-system-running --wait || true)
[ "$state" = running ] || { vm systemctl --failed --no-pager || true; fail "system is '$state' after the update's reboot"; }
tpm_locked || fail "the TPM can still unlock the disks after the update's reboot"
echo "from reboot to a healthy system: $((SECONDS - start))s"
echo "an update reboots without the passphrase, and then the disks need it again"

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
  # grubenv (greenboot's boot counter) is copied at boot, then changed on the
  # first disk only once the health check passes.
  if [ -z "$first" ]; then first=$dir; else diff -r -x grubenv "$first" "$dir"; fi
done
EOF2
echo "each disk has an EFI system partition with the same contents"

# Firmware updates run with the nightly OS update.
vm systemctl cat bootc-fetch-apply-updates.service | grep -q firmware-update ||
  fail "the nightly update does not run firmware-update"
# Needs the LVFS: a failure here is reported, not fatal (as in the nightly run).
vm /usr/libexec/firmware-update || echo "warning: firmware-update failed (see above)" >&2
vm rm -f /run/firmware-update-reboot

# So do Flatpak updates.
vm systemctl cat bootc-fetch-apply-updates.service | grep -q 'flatpak update' ||
  fail "the nightly update does not run flatpak update"
vm flatpak remotes --system --columns=name | grep -qx flathub ||
  fail "the Flathub remote is not set up"
vm flatpak update --system --noninteractive || echo "warning: flatpak update failed (see above)" >&2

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

# The server's services are quadlets wanted by headless.target. Until a
# password is set in its config file, indefinite-articles is skipped rather than failing.
vm systemctl show -P Wants headless.target | grep -qw indefinite-articles.service ||
  fail "headless.target does not start indefinite-articles"
vm systemctl start indefinite-articles.service || fail "indefinite-articles fails without a password"
# From the journal: systemd unloads the skipped unit, so its Result is already lost.
vm "journalctl --sync; journalctl -b -u indefinite-articles.service -o cat |
  grep -q \"Skipped due to 'exec-condition'\"" ||
  fail "indefinite-articles is not skipped without a password"
config=$(vm stat -c %u:%g:%a /etc/indefinite-articles/indefinite-articles.toml || true)
[ "$config" = 2000000999:2000000999:600 ] ||
  fail "indefinite-articles.toml has the wrong owner or mode: '$config'"
# Starting it also starts Ollama, even when it is skipped.
vm curl -sSf --retry 10 --retry-delay 2 --retry-connrefused http://127.0.0.1:11434/api/version ||
  { vm journalctl -b -u ollama.service --no-pager || true; fail "Ollama does not start with indefinite-articles"; }
dir=$(vm stat -c %u:%g:%a:%C /var/home/indefinite-articles || true)
[ "$dir" = 2000000999:2000000999:700:system_u:object_r:container_file_t:s0 ] ||
  fail "/var/home/indefinite-articles has the wrong owner, mode or SELinux label: '$dir'"
vm systemctl is-active --quiet podman-auto-update.timer || fail "podman-auto-update.timer is not running"
echo "headless.target starts the server's services"

grep -qw rootflags=degraded <<<"$(vm cat /proc/cmdline)" ||
  fail "rootflags=degraded is not on the kernel command line: $(vm cat /proc/cmdline)"
vm systemctl is-enabled --quiet disk-health.timer || fail "disk-health.timer is not enabled"
vm systemctl start disk-health.service || fail "disk-health reports a problem with both disks present"
echo "degraded boot is set up and disk-health passes"

# Iotas and a Nextcloud server aren't here: only check that the units are valid and
# that Cage starts a program without a display.
vm systemd-analyze verify --man=no iotas-sync@root.service iotas-sync@root.timer ||
  fail "the iotas-sync units are not valid"
vm 'dir=$(mktemp -d) && XDG_RUNTIME_DIR=$dir WLR_BACKENDS=headless WLR_RENDERER=pixman \
  timeout 60 cage -- touch "$dir/ran"; [ -e "$dir/ran" ]' || fail "Cage does not work without a display"
echo "the iotas-sync units are valid and Cage works without a display"

vm systemctl is-active --quiet cockpit.socket || fail "cockpit.socket is not running"
vm firewall-cmd --quiet --query-service=cockpit || fail "the firewall blocks Cockpit"
vm 'curl -ksSf -o /dev/null https://localhost:9090/' || fail "Cockpit does not answer on port 9090"
echo "Cockpit is running"

[ "$(vm systemctl is-enabled rpm-ostree-countme.timer || true)" = masked ] ||
  fail "rpm-ostree-countme.timer is not masked"

# Home snapshots: the installer made /home a subvolume, and snapper's hourly
# job takes a snapshot of it.
home=$(vm findmnt -no FSTYPE,FSROOT /var/home || true)
[ "$(echo $home)" = "btrfs /home" ] || fail "/var/home is not the btrfs subvolume 'home' (findmnt: $home)"
# Cockpit warns about the mount if fstab has it at /home, the symlink.
# (findmnt --fstab resolves it, so read the file.)
vm cat /etc/fstab | awk '$2 == "/var/home" { found = 1 } END { exit !found }' ||
  fail "/var/home is not in fstab by its real path"
# The root's mount sets this for the whole filesystem (kargs.d/50-btrfs-compress.toml).
options=$(vm findmnt -no OPTIONS /var/home || true)
[[ ",$options," = *,compress=zstd:1,* ]] || fail "/var/home is not compressed (findmnt: $options)"
vm systemctl is-active --quiet snapper-timeline.timer || fail "snapper-timeline.timer is not running"
vm systemctl is-active --quiet snapper-cleanup.timer || fail "snapper-cleanup.timer is not running"
[ "$(vm stat -c %U:%a /var/home/.snapshots)" = root:750 ] || fail "/var/home/.snapshots is not only for root"
labels=$(vm restorecon -nv /var/home /var/home/.snapshots)
[ -z "$labels" ] || fail "/var/home has wrong SELinux labels: $labels"
vm 'mkdir /var/home/install-test && echo "keep me" > /var/home/install-test/file'
vm systemctl start snapper-timeline.service || fail "snapper-timeline.service failed"
vm rm -r /var/home/install-test
vm snapper -c home list || fail "snapper cannot list the home snapshots"
vm 'grep -qx "keep me" /var/home/.snapshots/*/snapshot/install-test/file' ||
  { vm journalctl -b -u snapper-timeline.service -u snapperd.service --no-pager || true
    fail "the deleted file is not in a home snapshot"; }
vm systemctl start snapper-cleanup.service || fail "snapper-cleanup.service failed"
echo "home directories are snapshotted"

# btrfs maintenance: the timers have our schedule, and the jobs do their work.
# The scripts always exit 0, even when they skip the filesystem: check the results.
for job in "btrfs-scrub *-*-01 00:00:00" "btrfs-balance Mon *-*-* 00:00:00"; do
  read -r unit time <<<"$job"
  vm systemctl is-active --quiet "$unit.timer" || fail "$unit.timer is not running"
  vm systemctl show -P TimersCalendar "$unit.timer" | grep -qF "OnCalendar=$time " ||
    fail "$unit.timer does not have the schedule from /etc/sysconfig/btrfsmaintenance"
  # --wait: these services count as started before they are done.
  vm systemctl start --wait "$unit.service" || fail "$unit.service failed"
  vm journalctl --sync
  vm journalctl -b -u "$unit.service" --no-pager
done
scrub=$(vm btrfs scrub status /var)
grep -Eq '^Status: +finished' <<<"$scrub" && grep -q 'no errors found' <<<"$scrub" ||
  fail "the scrub did not finish without errors: $scrub"
balances=$(vm journalctl -b -u btrfs-balance.service -o cat --no-pager | grep -c '^Done, had to relocate' || true)
[ "$balances" = 5 ] || fail "$balances of the 5 balance steps succeeded"
echo "btrfs scrub and balance work"

# Users' containers are stored outside /home, so they are not in its snapshots.
# Log in as a new user: that is what makes their storage directory.
vm 'useradd -m container-test && cd /home/container-test &&
  install -d -m 700 -o container-test -g container-test .ssh &&
  cat > .ssh/authorized_keys && restorecon -R .ssh' < "$work/id.pub" ||
  fail "could not add a test user"
# A small image made from the machine's own bash, to not need the network. The
# volume checks that the SELinux labels let containers write to their storage.
ssh -i "$ssh_key" -p "$port" -o BatchMode=yes -o LogLevel=ERROR \
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  container-test@127.0.0.1 bash -s <<'EOF2' || fail "a user cannot run containers from /var/lib/user-containers"
set -euo pipefail
dir=/var/lib/user-containers/$(id -u)
ls -ldZ "$dir"
[ "$(stat -c %U:%G:%a "$dir")" = container-test:container-test:700 ]
[ "$(podman info --format '{{.Store.GraphRoot}}')" = "$dir" ]
tar -ch /usr/bin/bash $(ldd /usr/bin/bash | grep -o '/[^ ]*') 2>/dev/null |
  podman import -q - container-test
podman run --rm --network none -v container-test:/data container-test \
  /usr/bin/bash -c 'echo hello > /data/file'
[ "$(cat "$dir/volumes/container-test/_data/file")" = hello ]
ls -Z "$dir"
[ ! -e ~/.local/share/containers/storage ]
EOF2
labels=$(vm restorecon -Rnv /var/lib/user-containers)
[ -z "$labels" ] || fail "/var/lib/user-containers has wrong SELinux labels: $labels"
vm loginctl terminate-user container-test || true
echo "users' containers are stored outside /home"

# greenboot: the health check passed, failed boots reboot, GRUB counts boots.
vm systemctl is-active --quiet greenboot-healthcheck.service boot-complete.target ||
  { vm journalctl -b -u greenboot-healthcheck.service --no-pager || true
    fail "greenboot's health check did not pass"; }
cmdline=$(vm cat /proc/cmdline)
for arg in panic=10 rd.emergency=reboot; do
  grep -qw "$arg" <<<"$cmdline" || fail "$arg is not on the kernel command line: $cmdline"
done
vm grep -q boot_counter /boot/grub2/grub.cfg ||
  { vm ls -l /boot/grub2 || true; fail "GRUB's config (/boot/grub2/grub.cfg) does not count boots"; }
# GRUB can't write to the md /boot: the counter is on the ESP, and
# /boot/grub2/grubenv links to it for grub2-editenv and greenboot.
vm grep -q 'EFI/fedora/grubenv' /boot/grub2/grub.cfg ||
  fail "GRUB's config does not keep greenboot's counter on the ESP"
vm ls -l /boot/grub2/grubenv /boot/efi/EFI/fedora/grubenv || true
target=$(vm readlink -f /boot/grub2/grubenv || true)
[ "$target" = /boot/efi/EFI/fedora/grubenv ] ||
  fail "/boot/grub2/grubenv does not link to the ESP's grubenv (it resolves to '$target')"
vm grub2-editenv - list || fail "grub2-editenv cannot read GRUB's environment"
esp_uuid=$(vm 'lsblk -no UUID "$(findmnt -nvfo SOURCE /boot/efi)"' || true)
vm cat /boot/grub2/greenboot-esp.cfg || true
[ "$(vm cat /boot/grub2/greenboot-esp.cfg || true)" = "set greenboot_esp_uuid=$esp_uuid" ] ||
  fail "/boot/grub2/greenboot-esp.cfg does not name the ESP at /boot/efi ($esp_uuid)"
echo "greenboot's health check passed and GRUB counts boots on the ESP"

# Broken updates: the installed image plus something that breaks it, built in
# the VM and switched to as bootc does with an update (in the scenarios below).
# Each should boot 3 times, then the installed image should start again and greenboot make it the default.
log "Preparing broken updates"
# copy-to-storage tags the booted image localhost/bootc for podman. By default
# it looks the image up under the name bootc tracks (the registry), but the
# installer pulled it from the ISO's containers-storage, so bootc's store has
# it under that name: pass the name from the store.
vm bootc image list --type host || true
source_image=$(vm bootc image list --type host --format json | python3 -c '
import json, sys
entries = json.load(sys.stdin)
for e in entries if isinstance(entries, list) else [entries]:
    name = e.get("image") or e.get("name") if isinstance(e, dict) else e
    if isinstance(name, dict):
        name = name.get("image")
    if not name:
        continue
    for prefix, repl in (("ostree-unverified-image:", ""), ("ostree-image-signed:", ""),
                         ("ostree-unverified-registry:", "registry:")):
        if name.startswith(prefix):
            name = repl + name[len(prefix):]
    print(name)
    break
') || true
[ -n "$source_image" ] || fail "no host image in bootc's store (see 'bootc image list' above)"
echo "copying $source_image from bootc's store"
vm bootc image copy-to-storage --source "$source_image" ||
  fail "could not copy the installed image ($source_image) to containers-storage"
# rollback_state: the boot id, booted image, whether boot-complete.target was
# reached, and greenboot's GRUB variables.
rollback_state() {
  vm bash -s <<'EOF2'
cat /proc/sys/kernel/random/boot_id
bootc status --format=json |
  python3 -c 'import json,sys; print(json.load(sys.stdin)["status"]["booted"]["image"]["image"]["image"])'
systemctl is-active boot-complete.target
grub2-editenv - list | grep -E '^boot_(counter|success)=' | sort
EOF2
}
# Each boot's kernel prints its version to the serial console once.
count_log() { grep -ac "$1" "$LOG_DIR/boot.log" || true; }
# test_rollback NAME FAILURE: switch to an image built from the Containerfile on
# stdin, and wait until it was rolled back. FAILURE is what the serial console
# shows each time the image fails.
test_rollback() {
  local name=$1 failure=$2 old_boot failed_before boots_before failed boots
  local deadline last='' now boot image complete
  log "Rolling back a broken update: $name (serial log: $LOG_DIR/boot.log)"
  vm "podman build -q -t localhost/mini-server-$name -" ||
    fail "could not build the $name image"
  vm bootc switch --transport containers-storage "localhost/mini-server-$name"
  old_boot=$(vm cat /proc/sys/kernel/random/boot_id)
  failed_before=$(count_log "$failure")
  boots_before=$(count_log 'Linux version [0-9]')
  # As update-reboot does. No passphrase is typed until the rollback is done.
  vm /usr/libexec/luks-unattended arm || fail "could not prepare the unattended reboot"
  vm systemctl reboot || true
  # The VM reboots by itself until the rollback: wait for a later boot of the
  # installed image whose health check passed (boot-complete.target comes after
  # greenboot-healthcheck.service, which also makes the rollback permanent).
  deadline=$((SECONDS + 4 * BOOT_TIMEOUT))
  while :; do
    [ "$SECONDS" -lt "$deadline" ] || fail "no rollback to the installed image within $((4 * BOOT_TIMEOUT))s"
    kill -0 "$qemu_pid" 2>/dev/null || fail "VM exited during the rollback"
    # 3 boots of the broken image and 1 of the installed one are expected. Don't
    # let a reboot loop fill the log until the deadline.
    boots=$(($(count_log 'Linux version [0-9]') - boots_before))
    [ "$boots" -le 10 ] || fail "no rollback to the installed image after $boots boots"
    sleep 10
    now=$(rollback_state 2>/dev/null | tr '\n' ' ') || continue
    [ "$now" != "$last" ] && echo "boot id, image, boot-complete, grubenv: $now"
    last=$now
    read -r boot image complete _ <<<"$now"
    [ "$boot" != "$old_boot" ] && [ "$image" = "$expected_image" ] && [ "$complete" = active ] && break
  done
  failed=$(($(count_log "$failure") - failed_before))
  [ "$failed" = 3 ] || fail "the $name image failed $failed times, expected 3"
  echo "the $name image failed $failed times"
  if grep -aq 'diskfilter writes are not supported' "$LOG_DIR/boot.log"; then
    fail "GRUB tried to write to the md /boot (diskfilter writes are not supported)"
  fi
  vm systemctl is-system-running --wait || true
  tpm_locked || fail "the TPM can still unlock the disks after the rollback"
  vm bootc status
  vm grub2-editenv - list
  if vm grub2-editenv - list | grep -q '^boot_counter='; then
    fail "boot_counter is still set after the rollback"
  fi
}

# The scenarios start from the installed system as it is now.
shutdown_vm

# boot_installed: boot both disks and wait until the boot is complete, so that
# greenboot's health check is done with GRUB's environment.
boot_installed() {
  log "Booting a copy of the installed disks (serial log: $LOG_DIR/boot.log)"
  boot_vm boot "${disk1[@]}" "${disk2[@]}"
  local state
  state=$(vm systemctl is-system-running --wait || true)
  [ "$state" = running ] || { vm systemctl --failed --no-pager || true; fail "system is '$state', not 'running'"; }
}

# The rollback is permanent: the next boot starts the installed image again.
check_rollback_is_permanent() {
  shutdown_vm
  log "Booting after the rollback (serial log: $LOG_DIR/boot-rolled-back.log)"
  boot_vm boot-rolled-back "${disk1[@]}" "${disk2[@]}"
  booted=$(vm bootc status --format=json | python3 -c \
    'import json,sys; print(json.load(sys.stdin)["status"]["booted"]["image"]["image"]["image"])')
  [ "$booted" = "$expected_image" ] || fail "after the rollback the machine boots '$booted', not '$expected_image'"
  vm systemctl is-active --quiet boot-complete.target || fail "greenboot's health check failed after the rollback"
  echo "the broken updates were rolled back to $expected_image"
  shutdown_vm
}

# Boots, but its health check always fails: greenboot reboots. The check logs to
# the journal, which goes to the serial console (see the test kickstart).
scenario_unhealthy() {
  boot_installed
  test_rollback unhealthy 'broken test image: failing' <<'EOF2'
FROM localhost/bootc
RUN printf '%s\n' '#!/bin/bash' \
      'logger -t install-test "broken test image: failing the health check"' 'exit 1' \
      > /usr/lib/greenboot/check/required.d/99-install-test.sh && \
    chmod 755 /usr/lib/greenboot/check/required.d/99-install-test.sh
EOF2
  check_rollback_is_permanent
}

# Never reaches the health check: without an init in the initrd the kernel tries
# to mount the root itself, which it can't (root=UUID=...), and panics
# (the pattern leaves out the kernel's second, "end Kernel panic" line).
scenario_panic() {
  boot_installed
  test_rollback panic '\] Kernel panic - not syncing' <<'EOF2'
FROM localhost/bootc
RUN echo 'kargs = ["rdinit=/install-test-no-init"]' > /usr/lib/bootc/kargs.d/99-install-test.toml
EOF2
  check_rollback_is_permanent
}

# The first disk holds the boot entry the installer made, so without it the
# firmware has to fall back to the second disk's copy of the EFI partition.
scenario_degraded() {
  log "Booting with the first disk removed (serial log: $LOG_DIR/boot-degraded.log)"
  boot_vm boot-degraded "${disk2[@]}"
  vm findmnt /sysroot || fail "root is not mounted"
  vm cat /proc/mdstat || true
  vm findmnt /boot || fail "/boot is not mounted with a disk missing"
  vm findmnt /var/home || fail "/home is not mounted with a disk missing"
  vm systemctl is-active --quiet esp-sync.service ||
    { vm journalctl -b -u esp-sync.service --no-pager || true; fail "esp-sync.service failed with a disk missing"; }
  # /boot/efi is the first disk's ESP, so fstab can't mount it: esp-sync mounts
  # the second disk's, which the firmware booted from and GRUB counted boots on.
  vm findmnt /boot/efi || fail "/boot/efi is not mounted with the first disk missing"
  vm grub2-editenv - list || fail "grub2-editenv cannot read GRUB's environment with a disk missing"
  vm systemctl is-active --quiet boot-complete.target ||
    { vm journalctl -b -u greenboot-healthcheck.service --no-pager || true
      fail "greenboot's health check did not pass with a disk missing"; }
  if vm systemctl start disk-health.service; then
    fail "disk-health passed with a disk missing"
  fi
  vm journalctl -b -u disk-health.service --no-pager -n 20 || true
  vm cat /run/motd.d/50-disk-health || fail "no disk warning for SSH logins"
  echo "booted with a disk missing and disk-health reports it"
  shutdown_vm
}

# start_scenario NAME PORT: run scenario_NAME in the background, in a VM with
# its own SSH port, firmware variables, TPM, logs, and overlays on the installed
# disks (which must not change while it runs). Its output is prefixed.
start_scenario() {
  local name=$1
  (
    base=$work
    work=$base/$name
    LOG_DIR=$LOG_DIR/$name
    port=$2
    scenario_pids=()
    trap cleanup EXIT
    trap 'exit 143' TERM
    mkdir -p "$work" "$LOG_DIR"
    cp "$base/vars" "$work/vars"
    cp -r "$base/tpm" "$work/tpm"
    for disk in disk disk2; do
      qemu-img create -q -f qcow2 -b "$base/$disk.qcow2" -F qcow2 "$work/$disk.qcow2"
    done
    use_vm_files "$work"
    "scenario_$name"
    log "PASS"
  ) > >(sed -u "s/^/[$name] /") 2>&1 &
  scenario_pids+=($!)
}

log "Running the failure scenarios at the same time"
scenarios=(unhealthy panic degraded)
for i in "${!scenarios[@]}"; do
  start_scenario "${scenarios[i]}" $((port + 1 + i))
done
failed=()
for i in "${!scenarios[@]}"; do
  wait "${scenario_pids[i]}" || failed+=("${scenarios[i]}")
done
scenario_pids=()
sleep 1 # let sed print the last lines
if [ "${#failed[@]}" -gt 0 ]; then
  printf '\nFAIL: scenarios: %s (see the lines starting with [NAME] above)\n' "${failed[*]}" >&2
  exit 1
fi
log "PASS"
