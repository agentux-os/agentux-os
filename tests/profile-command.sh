#!/usr/bin/env bash
# The command profile against stand-ins for podman, systemctl, curl and
# sleep: nothing is written until configuration and secrets are in place, an
# old network is reported instead of removed, and a complete setup installs
# the bundle, pins the image, starts Command and waits until it is ready.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
script="$here/files/usr/libexec/agentux/profile-command"
export AGENTUX_COMMAND_ROOT="$tmp/root"
export AGENTUX_COMMAND_READY_TIMEOUT=2
export FAKE_LOG="$tmp/calls.log"
export FAKE_SECRETS="$tmp/secrets"
export FAKE_NETWORK="$tmp/network"
export FAKE_READY="$tmp/ready"
export PATH="$tmp/bin:$PATH"
mkdir -p "$tmp/bin" "$FAKE_SECRETS"

cat >"$tmp/bin/podman" <<'MOCK'
#!/usr/bin/env bash
echo "podman $*" >>"$FAKE_LOG"
case "$1 $2" in
    "secret inspect") [[ -e "$FAKE_SECRETS/$3" ]] ;;
    "network exists") [[ -e "$FAKE_NETWORK" ]] ;;
    "network inspect") cat "$FAKE_NETWORK" ;;
    "pull --quiet") echo "sha256:abc" ;;
    *) echo "unexpected podman $*" >&2; exit 2 ;;
esac
MOCK
cat >"$tmp/bin/systemctl" <<'MOCK'
#!/usr/bin/env bash
echo "systemctl $*" >>"$FAKE_LOG"
MOCK
cat >"$tmp/bin/curl" <<'MOCK'
#!/usr/bin/env bash
echo "curl ${*: -1}" >>"$FAKE_LOG"
[[ -e "$FAKE_READY" ]]
MOCK
cat >"$tmp/bin/sleep" <<'MOCK'
#!/usr/bin/env bash
# The wait passes at once: the timeout is counted by the script's SECONDS.
exec /usr/bin/sleep 1
MOCK
chmod +x "$tmp/bin/"*

fail() {
    echo "profile-command test: $*" >&2
    exit 1
}
apply() {
    bash "$script" 2>"$tmp/err"
}
units="$tmp/root/etc/containers/systemd/agentux-command"

# No bundle in the image: refused.
if apply; then fail "applied without a bundle"; fi
grep -q 'no Command server bundle' "$tmp/err" || fail "$(cat "$tmp/err")"

# The bundle the image carries.
bundle="$tmp/root/usr/share/agentux-command"
mkdir -p "$bundle/deploy/quadlet" "$bundle/deploy/config"
printf '[Container]\nImage=ghcr.io/agentux-os/agentux-command:0.3.0\nIP=10.89.42.10\n' >"$bundle/deploy/quadlet/agentux-command.container"
printf '[Network]\nSubnet=10.89.42.0/24\n' >"$bundle/deploy/quadlet/agentux-command.network"
printf '[Container]\nImage=docker.io/library/postgres:16\nSecret=agentux-command-postgres-password,type=env,target=POSTGRES_PASSWORD\n' >"$bundle/deploy/quadlet/agentux-command-postgres.container"
printf '[Container]\nImage=docker.io/library/nats:2.10\nSecret=agentux-command-nats-token,target=nats-token\n' >"$bundle/deploy/quadlet/agentux-command-nats.container"
digest="ghcr.io/agentux-os/agentux-command@sha256:$(printf '9%.0s' {1..64})"
printf '%s\n' "$digest" >"$bundle/image"
printf '0.3.0\n' >"$bundle/VERSION"

# No configuration: refused, nothing installed or started.
if apply; then fail "applied without configuration"; fi
grep -q 'requires configuration' "$tmp/err" || fail "$(cat "$tmp/err")"
[[ ! -e "$units" ]] || fail "units were written without configuration"

# Placeholders from the example: refused.
config="$tmp/root/var/lib/agentux/command/command.env"
printf 'AGENTUX_COMMAND_PUBLIC_URL=https://command.example.invalid\n' >"$config"
if apply; then fail "applied with placeholders"; fi
grep -q 'placeholder' "$tmp/err" || fail "$(cat "$tmp/err")"
printf 'AGENTUX_COMMAND_PUBLIC_URL=https://command.acme.test\n' >"$config"

# A missing secret, of those the bundle's units name: refused, named.
touch "$FAKE_SECRETS/agentux-command-postgres-password"
if apply; then fail "applied without every secret"; fi
grep -q 'agentux-command-nats-token' "$tmp/err" || fail "$(cat "$tmp/err")"
touch "$FAKE_SECRETS/agentux-command-nats-token"

# A network from before the fixed range: reported, never removed.
printf '10.89.0.0/24 \n' >"$FAKE_NETWORK"
if apply; then fail "applied over an old network"; fi
grep -q "podman network rm agentux-command" "$tmp/err" || fail "$(cat "$tmp/err")"
if grep -q 'podman network rm' "$FAKE_LOG"; then fail "the network was removed"; fi
if grep -q '^systemctl' "$FAKE_LOG"; then fail "something started before the checks passed"; fi
[[ ! -e "$units" ]] || fail "units were written before the checks passed"
printf '10.89.42.0/24 \n' >"$FAKE_NETWORK"

# Command that never gets ready: reported after the timeout.
: >"$FAKE_LOG"
if apply; then fail "applied though Command never became ready"; fi
grep -q 'did not become ready' "$tmp/err" || fail "$(cat "$tmp/err")"

# Everything in place: installed, pinned by digest, started, ready.
: >"$FAKE_LOG"
touch "$FAKE_READY" "$units/image" "$units/config"
mkdir -p "$units/agentux-command.container.d"
printf '[Container]\nEnvironment=X=1\n' >"$units/agentux-command.container.d/50-operator.conf"
# Units an earlier bundle had (the object store, up to Command 0.4.1).
printf '[Container]\nImage=quay.io/minio/minio:latest\n' >"$units/agentux-command-object-store.container"
printf '[Volume]\n' >"$units/agentux-command-object-store.volume"
apply >"$tmp/out" || fail "a complete setup failed: $(cat "$tmp/err")"
grep -q 'is running and ready' "$tmp/out" || fail "$(cat "$tmp/out")"
for unit in agentux-command.container agentux-command.network agentux-command-postgres.container; do
    cmp -s "$bundle/deploy/quadlet/$unit" "$units/$unit" || fail "$unit not installed as shipped"
done
grep -qx "Image=$digest" "$units/agentux-command.container.d/10-agentux-profile.conf" || fail "image not pinned by digest"
[[ -e "$units/agentux-command.container.d/50-operator.conf" ]] || fail "the operator's drop-in was removed"
[[ ! -e "$units/image" && ! -e "$units/config" ]] || fail "old markers left in the Quadlet directory"
[[ ! -e "$units/agentux-command-object-store.container" && ! -e "$units/agentux-command-object-store.volume" ]] \
    || fail "units the bundle no longer has were left"
grep -q '^systemctl stop agentux-command-object-store.service' "$FAKE_LOG" || fail "a dropped container was not stopped"
grep -q "^podman pull --quiet $digest" "$FAKE_LOG" || fail "the pinned image was not pulled first"
grep -q '^systemctl daemon-reload' "$FAKE_LOG" || fail "no daemon-reload"
pull=$(grep -n 'podman pull' "$FAKE_LOG" | cut -d: -f1)
start=$(grep -n 'systemctl start agentux-command.service' "$FAKE_LOG" | cut -d: -f1)
ready=$(grep -n '^curl http://127.0.0.1:8080/readyz' "$FAKE_LOG" | tail -1 | cut -d: -f1)
((pull < start && start < ready)) || fail "out of order: $(cat "$FAKE_LOG")"

# Applying again changes nothing it does not own.
before="$(find "$units" -type f -exec sha256sum {} + | sort)"
apply >/dev/null || fail "a second apply failed: $(cat "$tmp/err")"
[[ "$before" == "$(find "$units" -type f -exec sha256sum {} + | sort)" ]] || fail "a second apply changed the units"

echo "profile-command tests passed"
