# mini-server
Mini server config.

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
