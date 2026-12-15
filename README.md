# mini-server
Mini server config.

## Disk encryption

The installer encrypts every disk of the root volume (the OS, `/var` and
`/home`) with LUKS. It asks for a passphrase when it starts: keep it somewhere
safe, such as a password manager.

The first boot asks for the passphrase on the console. `luks-tpm-enroll.service`
then has the machine's TPM unlock the disks, so later boots, the nightly update's
included, need nobody. The passphrase keeps working. If the TPM can't unlock the
disks (it was cleared, or the disks were moved to another machine), the boot waits
for the passphrase, and typing it sets up the TPM again. A machine without a TPM 2.0
asks at every boot, and so is down after a nightly update until someone answers.

This protects the data on a disk that is lost, sold or sent in for repair. It
does not protect against someone who takes the whole machine: it unlocks itself,
and `/boot` is neither encrypted nor verified, so they can change what it starts.

To see whether the TPM can unlock the disks, run
`systemctl status luks-tpm-enroll.service`. Machines installed before this was
added are not encrypted and keep working: reinstall them to encrypt them.

## Automatic rollback

Machines install updates and reboot into them every night. Firmware and
system-wide Flatpak apps are updated at the same time. If an OS update
doesn't boot properly, greenboot puts the previous image back:

- After an update, the health check
  (`files/usr/lib/greenboot/check/required.d/10-mini-server.sh`) must pass:
  NetworkManager, sshd and gdm are running. If it fails, greenboot reboots.
- A kernel panic, a failed initrd or, with a hardware watchdog, a hang also
  causes a reboot.
- GRUB counts these boots. After 3 failed boots it starts the previous image,
  and greenboot makes that the default. GRUB can't write to the mirrored
  `/boot`, so it keeps the count on the EFI system partition
  (`EFI/fedora/grubenv`, linked from `/boot/grub2/grubenv`). This means only
  UEFI machines get automatic rollback, and only those installed with this
  setup, because the installer creates the counter file.
- If GRUB can't load the new image's kernel, it starts the previous image
  straight away.

The nightly update keeps running. If the registry still holds the broken
image, it will probably be installed and rolled back again every night until
a fixed image is pushed. To see what happened on
a machine, run `bootc status` and
`journalctl -b -u greenboot-healthcheck.service`. To add a check, put a
script in `files/usr/lib/greenboot/check/required.d/` (if it fails, the boot
counts as failed) or `wanted.d/` (if it fails, the failure is only reported).

## Home snapshots

snapper takes a snapshot of everybody's home directories every hour, and keeps
10 hourly, 10 daily, 10 monthly and 10 yearly ones (snapper's defaults; on a
machine they are in `/etc/snapper/configs/home`). Browse and restore them with Btrfs
Assistant on the desktop, or in a terminal. They are in `/home/.snapshots`,
which only root can read:

```sh
sudo snapper -c home list
sudo cp -a /home/.snapshots/NUMBER/snapshot/USER/FILE /home/USER/
```

Snapshots are on the same disks as the files, so they help with a deleted or
overwritten file, but they are not a backup. Deleting a big file only frees its
space once the last snapshot that holds it is gone; to free it sooner, run
`sudo snapper -c home delete NUMBER`.

Containers and images made by users, toolboxes included, are not in the
snapshots: they are in `/var/lib/user-containers/UID` instead of the home
directory. The directory is made when the user logs in, and deleting a user
doesn't delete it.

This needs `/home` to be a btrfs subvolume, which the installer creates.
Machines installed before this was added take no snapshots: reinstall them.

## btrfs maintenance

Two jobs look after the disks, after the nightly update:

- On the first Saturday of the month, a scrub reads everything and repairs
  damaged data from the other disk. If it finds errors, `disk-health.service`
  fails and the problem is shown at SSH login.
- Every Sunday, a balance frees up chunks of the disk that are nearly empty. It
  is skipped while `disk-health.service` reports a problem.

Fedora's `fstrim.timer` trims SSDs weekly, and snapper deletes old snapshots
every hour. To see what happened on a machine, run
`sudo btrfs scrub status /var` and `journalctl -u btrfs-scrub -u btrfs-balance`.
The schedule is in `files/etc/sysconfig/btrfsmaintenance`.

## Signed images

CI signs every image it pushes, and installed machines only accept updates
signed with that key. The public key is in the image at
`files/etc/pki/containers/mini-server.pub`; the private key and its passphrase
are GitHub Actions secrets.

To make a new key pair:

```sh
head -c 32 /dev/urandom | base64 -w0 > passphrase
skopeo generate-sigstore-key --output-prefix mini-server --passphrase-file passphrase
```

This writes `mini-server.private` and `mini-server.pub`. Then:

1. Copy `mini-server.pub` to `files/etc/pki/containers/mini-server.pub` and
   commit it.
2. Add two repository secrets, in GitHub under Settings → Secrets and
   variables → Actions → New repository secret (or with `gh secret set`):
   - `SIGNING_KEY`: the contents of `mini-server.private`
   - `SIGNING_KEY_PASSPHRASE`: the contents of `passphrase`

   ```sh
   gh secret set SIGNING_KEY < mini-server.private
   gh secret set SIGNING_KEY_PASSPHRASE < passphrase
   ```
3. Keep `mini-server.private` and `passphrase` somewhere safe (a password
   manager) and delete the local copies. Don't commit them.

Machines installed before a key change only accept images signed with the
old key, so they stop updating: reinstall them.
