# mini-server
Mini server config.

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
