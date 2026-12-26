# AgentUX Flatpak Repository

Static, GPG-signed Flatpak repository published under
`https://download.agentuxos.org/flatpak/` (ADR 0019, `agentux-os#77`).

Every AgentUX image ships:

- `/usr/share/agentux/flatpak/agentux.flatpakrepo`
- `/usr/libexec/agentux/flatpak-remote`
- `/usr/lib/systemd/user/agentux-flatpak-remote.service` (enabled globally via
  `systemctl --global enable`, skipped for system users with
  `ConditionUser=!@system`)

While `GPGKey=` in `agentux.flatpakrepo` is empty (before the first signed
publish), `/usr/libexec/agentux/flatpak-remote` exits cleanly without adding an
untrusted remote.

## One-time owner setup

1. Generate a dedicated GPG signing key (no subkey surprises; store offline
   backup securely):

   ```bash
   gpg --batch --passphrase '' --quick-gen-key "AgentUX Flatpak Repo <flatpak@agentuxos.org>" rsa4096 sign never
   KEY_ID="$(gpg --list-secret-keys --with-colons flatpak@agentuxos.org | awk -F: '/^fpr:/ {print $10; exit}')"
   gpg --armor --export-secret-keys "$KEY_ID"
   ```

2. Add these secrets to the GitHub `release` environment:
   - `FLATPAK_GPG_PRIVATE_KEY` (ASCII-armored private key)
   - `FLATPAK_GPG_PASSPHRASE` (optional; leave unset if the key has no passphrase)
   - `R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY` (already used by release publishing)

3. Run the **Flatpak repository** workflow via `workflow_dispatch` with
   `publish=true`.

4. Copy the single-line base64 public key printed in the workflow summary (or
   from `https://download.agentuxos.org/flatpak/agentux.flatpakrepo`) into
   `files/usr/share/agentux/flatpak/agentux.flatpakrepo`'s `GPGKey=` field and
   merge a PR.

## Adding an app

Create `flatpak/apps/<app-id>/<app-id>.yml` with its supporting files (such as
metainfo and `.desktop`). `.github/scripts/build-flatpak-repo.sh` automatically
discovers and builds every `flatpak/apps/*/*.yml` manifest whose filename
matches its directory name.

## Local verification

```bash
bash tests/flatpak-repo.sh          # static + dry-run checks
bash tests/flatpak-repo.sh --e2e    # ephemeral GPG-signed OSTree + local HTTP E2E
```

## Rollback

OSTree keeps prior signed commits in the repository. To roll back a user
installation to a previous commit:

```bash
flatpak remote-info --user --log agentux org.agentuxos.Hello
flatpak update --user --commit=<previous-commit-sha> org.agentuxos.Hello
```
