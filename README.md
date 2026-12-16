# mini-server
Mini server config.

## Disk encryption

The installer encrypts every disk of the root volume (the OS, `/var` and
`/home`) with LUKS. It asks for a passphrase when it starts: keep it somewhere
safe, such as a password manager.

Every boot waits for the passphrase on the console, with one exception: the reboot
of the nightly update. Just before it, the machine's TPM is given a key to the
disks, and once the updated system passes its health check (below) that key is
removed. So updates and rollbacks need nobody, but **after a power cut, a crash or
a reboot by hand the server is down until someone types the passphrase**.

To reboot by hand without typing it:

```sh
sudo /usr/libexec/luks-unattended arm && sudo systemctl reboot
```

This protects the data on a disk that is lost, sold or sent in for repair, and on a
whole machine that was unplugged and taken away. It does not protect:

- a machine that is running: the disks are unlocked;
- a machine taken in the minutes between an update's reboot and its health check;
- against someone who changes `/boot`, which is neither encrypted nor verified, to
  record the passphrase, and puts the machine back.

A machine without a TPM 2.0 downloads updates but doesn't reboot into them: they are
applied when someone reboots it. The same goes if
`systemctl status luks-unattended-setup.service` shows a failure; it says how to fix
it. Machines installed before this was added are not encrypted and keep working:
reinstall them to encrypt them.

## Server services

The server's services are containers, defined as quadlets in
`files/usr/share/containers/systemd/`. `headless.target` starts them, with everything
in `multi-user.target` but not the desktop. Machines boot to the desktop by default,
which doesn't start them. To switch a machine over:

```sh
sudo systemctl set-default headless.target
sudo systemctl isolate headless.target   # now, without a reboot: closes the desktop
```

Don't use `systemd.unit=` on the kernel command line instead: the health check (below)
goes by the default target, and would expect the desktop.

`podman-auto-update.timer` installs new versions of the containers every night. The
health check doesn't look at these services.

### indefinite-articles

[indefinite-articles](https://github.com/MartinRixham/indefinite-articles) emails a
daily list of articles. Its config file is made at boot, readable only by the service
(and root), and the service is skipped until a password is set in it. It uses
Ollama, which is in the image, starts with it and runs on the integrated GPU. The
first start downloads the models set under `[llm]` to `/var/lib/ollama` (several GB).

```sh
# 1. Set the email addresses, servers, usernames and passwords (password under
#    [email.smtp] and [email.imap]). To use Claude, also set claude_token under [llm]
#    to a token from `claude setup-token`, and uncomment the provider.
sudoedit /etc/indefinite-articles/indefinite-articles.toml

# 2. Start and test it.
sudo systemctl start indefinite-articles
sudo podman exec indefinite-articles indefinite-articles check --send-test
journalctl -u indefinite-articles -f
```

Its data, such as the database of articles and your ratings, is in
`/home/indefinite-articles`, so it is in the home snapshots (below). To go back to a
snapshot (root's shell, as only root can read them):

```sh
sudo -i
systemctl stop indefinite-articles
mv /home/indefinite-articles /home/indefinite-articles.old
cp -a /home/.snapshots/NUMBER/snapshot/indefinite-articles /home/
systemctl start indefinite-articles
```

## Iotas notes

`iotas-sync@USER.timer` syncs a user's [Iotas](https://flathub.org/apps/org.gnome.World.Iotas)
notes with Nextcloud every night at 3 am UTC, without anyone being logged in. It
starts Iotas on a display that isn't there, in [Cage](https://github.com/cage-kiosk/cage),
and stops it once it has synced. It does nothing while Iotas is already open.
Images in notes are still only downloaded when Iotas shows them.

Install Iotas from Flathub and connect it to Nextcloud once. Then, as that user, in a
shell on the server itself (over SSH or in Cockpit, not in a toolbox):

```sh
# 1. Create an app password in Nextcloud, under Settings > Security. Run this, paste
#    the password, then press Enter and Ctrl+D. It is stored encrypted.
sudo systemd-creds encrypt --with-key=host - /etc/credstore.encrypted/iotas-sync.$USER

# 2. Sync now, to test it, and then every night.
sudo systemctl start "iotas-sync@$USER.service"
journalctl -u "iotas-sync@$USER.service" -n 20
sudo systemctl enable --now "iotas-sync@$USER.timer"
```

## Cockpit

[Cockpit](https://cockpit-project.org), a web console for the server, is at
`https://miniserver.local:9090` (or the server's IP address). Log in with your user
name and password. The browser warns about the certificate, which is self-signed.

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
The installer also puts the OS in a subvolume, `root`. On machines installed before
that, Btrfs Assistant can't find the snapshots: use the terminal, or reinstall them.

## btrfs maintenance

Two jobs look after the disks, shortly after midnight:

- On the first day of the month, a scrub reads everything and repairs
  damaged data from the other disk. If it finds errors, `disk-health.service`
  fails and the problem is shown at SSH login.
- Every Monday, a balance frees up chunks of the disk that are nearly empty. It
  is skipped while `disk-health.service` reports a problem.

Fedora's `fstrim.timer` trims SSDs weekly, and snapper deletes old snapshots
every hour. To see what happened on a machine, run
`sudo btrfs scrub status /var` and `journalctl -u btrfs-scrub -u btrfs-balance`.
The schedule is in `files/etc/sysconfig/btrfsmaintenance`, and Btrfs Assistant
shows it on a machine.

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
