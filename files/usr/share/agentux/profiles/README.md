# AgentUX OS profiles

The signed image is the same for every role. The profile manager records the
role selected during installation and applies it on first boot:

```sh
agentux profile show
agentux profile plan workstation
sudo agentux profile apply node
```

Available profiles are `workstation`, `node`, `command`, `executive`,
`complete` and `custom`. The catalog is read-only; applied state is kept in
`/var/lib/agentux/profile.json` and an installer seed is consumed from
`/var/lib/agentux/profile-intent.json`.

`custom` takes its components, checked against the catalog's `components`
when the profile is seeded, so a wrong selection fails in setup rather than at
first boot:

```sh
sudo agentux profile seed custom --components node,office-client
agentux profile show    # "intent": the selection waiting for first boot
```

First boot applies exactly that set (`agentux profile apply-intent`), and
applying it again changes nothing. A selection with `command-server` waits
like the `command` profile: the intent is kept until Command is configured.

## The `command` profile

The image carries AgentUX Command's server bundle for one release, in
`/usr/share/agentux-command`:
- `VERSION` is the release;
- `image` is its container image, pinned by digest;
- `deploy/` is that release's Quadlet units, systemd units, scripts and
  example configuration, with its own `README.md`.

**Before applying.** The profile writes nothing until the operator has
provided:

1. **The configuration** in `/var/lib/agentux/command/command.env`. Start
   from `deploy/config/command.env.example` and replace every placeholder
   (`replace-with-…`, `example.invalid`). The profile creates the directory.
2. **The Podman secrets** that the bundle's Quadlet units name (`Secret=`);
   the profile reads the list from the bundle and names any that is missing.
   Once the object store is gone (the first Command release after 0.4.1),
   that is only the PostgreSQL password:

   ```sh
   printf '%s' "$POSTGRES_PASSWORD" | sudo podman secret create agentux-command-postgres-password -
   ```

   Up to 0.4.1 the bundle also has an object store, and the profile asks for
   its two MinIO secrets, `agentux-command-minio-root-user` and
   `agentux-command-minio-root-password`
   ([agentux-command#118](https://github.com/agentux-os/agentux-command/issues/118)).

**Applying:**

```sh
sudo agentux profile apply command
```

The profile:
1. pulls the pinned image;
2. installs the bundle's units in `/etc/containers/systemd/agentux-command/`,
   and stops and removes those an earlier bundle had and this one does not
   (their volumes and secrets stay);
3. pins the image in a drop-in of its own,
   `agentux-command.container.d/10-agentux-profile.conf`;
4. starts Command, which starts PostgreSQL;
5. waits until `/readyz` answers (up to 5 minutes).

If something is missing, it names it and changes nothing.

**Applying again** after an OS update moves the units to the image's
release. It leaves alone:
- data, which is in volumes;
- drop-ins you add with a higher number (`50-local.conf`);
- `command.env`.

`AGENTUX_COMMAND_IMAGE=<reference>` runs another image instead of the pinned
one.

**Upgrading from Command 0.2.** The bundle network now has a fixed range. A
network created before it keeps Command from starting, so the profile stops
and says so. Stop the bundle, run `sudo podman network rm agentux-command`
(data is kept in volumes), and apply again. Take a backup first, as
`deploy/README.md` explains.

**Opt-in parts.** Backups and the egress rules are not turned on by the
profile. See `deploy/README.md`. Their scripts are in `deploy/scripts/`. When
installing their units, point `ExecStart=` at that directory, or copy the
scripts to `/usr/local/libexec/agentux-command/`.

**Removing.** `agentux profile remove command-server` is refused: taking a
Command server down is an operator's decision, and its data is never deleted
implicitly.

PostgreSQL, NATS and object storage remain container services owned
by `agentux-command`; they are never installed as OS packages.

## Unattended machines

`agentux-provision.service` sets a machine up on first boot from a provision file (profile, Command enrollment, node policy, agent preferences), found on the kernel command line (`agentux.provision=/path`), in QEMU's fw_cfg (`opt/org.agentux/provision`), on a filesystem labelled `AGENTUX`, or in `/boot` or `/etc/agentux/provision.yaml`. See `aux provision` in agentux-core's `docs/provision.md`.
