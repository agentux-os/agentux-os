# AgentUX OS profiles

The signed image is the same for every role. The `workstation` profile is
usable standalone by an individual developer, or enrolled in an organization
with `aux node enroll` so Command and Office can observe and govern
human-operated work ([ADR 0032](https://github.com/agentux-os/agentux/blob/main/docs/adr/0032-workstation-iso-and-containerized-autonomous-nodes.md)).
The profile manager records the role selected during installation and applies
it on first boot:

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
5. waits until `/readyz` answers (up to 5 minutes). When both
   `AGENTUX_COMMAND_TLS_CERT_FILE` and `AGENTUX_COMMAND_TLS_KEY_FILE` are set
   in `command.env`, it checks `https://127.0.0.1:8080/readyz` natively using
   the host trust store (or `AGENTUX_COMMAND_READY_CA_CERT` /
   `AGENTUX_COMMAND_TLS_CA_FILE` via `curl --cacert`; `--insecure` is never
   used). Override the URL with `AGENTUX_COMMAND_READY_URL` if needed.

**Fleet modes ([ADR 0032](https://github.com/agentux-os/agentux/blob/main/docs/adr/0032-workstation-iso-and-containerized-autonomous-nodes.md)).**
Profiles containing `command-server` (`command`, `complete`, or `custom`)
accept `--fleet-mode {workstations|autonomous-containers|hybrid}` (or
`AGENTUX_COMMAND_FLEET_MODE` in the environment or `command.env`):

- `workstations` (default) — installs only `deploy/quadlet/` for
  human-operated workstations.
- `autonomous-containers` — additionally installs `agentux-nodes.network`,
  `agentux-node@.container`, and
  `agentux-command.container.d/20-agentux-nodes-network.conf` (when
  `AGENTUX_COMMAND_NODE_URL` is empty for single-host dual-home mode). If they
  are absent, it also creates the nodes' `node-policy.yaml` and `node.env` in
  `/var/lib/agentux/nodes/`; edit `node.env` before provisioning nodes. The
  host's own `/etc/agentux/node-policy.yaml` is never touched.
  Requires TLS (`AGENTUX_COMMAND_TLS_CERT_FILE`/`_KEY_FILE` or
  `AGENTUX_COMMAND_NODE_URL=https://...`) and a Command bundle carrying
  `deploy/nodes/`.
- `hybrid` — same node units as `autonomous-containers`, intended for
  organizations running both human workstations and autonomous containers.

```sh
sudo agentux profile apply command --fleet-mode hybrid
```

The selected mode is saved in `/var/lib/agentux/command/fleet-mode` and
recorded in `/var/lib/agentux/profile.json`. Applying again without a mode
keeps it. Going back to `workstations` stops the node containers on this
machine, removes their units and takes Command off their network; their
volumes, secrets, policy and `node.env` stay. Command restarts when its unit
changed.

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
