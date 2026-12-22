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
export FAKE_NODES_NETWORK="$tmp/nodes-network"
export FAKE_READY="$tmp/ready"
export FAKE_CURL_ARGS="$tmp/curl-args.log"
export PATH="$tmp/bin:$PATH"
mkdir -p "$tmp/bin" "$FAKE_SECRETS"

cat >"$tmp/bin/podman" <<'MOCK'
#!/usr/bin/env bash
echo "podman $*" >>"$FAKE_LOG"
case "$1 $2" in
    "secret inspect") [[ -e "$FAKE_SECRETS/$3" ]] ;;
    "network exists")
        if [[ "$3" == "agentux-nodes" ]]; then
            [[ -e "$FAKE_NODES_NETWORK" ]]
        else
            [[ -e "$FAKE_NETWORK" ]]
        fi
        ;;
    "network inspect")
        if [[ "$3" == "agentux-nodes" ]]; then
            cat "$FAKE_NODES_NETWORK"
        else
            cat "$FAKE_NETWORK"
        fi
        ;;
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
echo "curl $*" >>"$FAKE_CURL_ARGS"
[[ -e "$FAKE_READY" ]]
MOCK
cat >"$tmp/bin/sleep" <<'MOCK'
#!/usr/bin/env bash
# The wait passes at once: the timeout is counted by the script's SECONDS.
exec /usr/bin/sleep 1
MOCK
chmod +x "$tmp/bin/"*
host_policy="$tmp/root/etc/agentux/node-policy.yaml"
nodes="$tmp/root/var/lib/agentux/nodes"

fail() {
    echo "profile-command test: $*" >&2
    exit 1
}
apply() {
    bash "$script" "$@" 2>"$tmp/err"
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
[[ "$(cat "$tmp/root/var/lib/agentux/command/fleet-mode")" == "workstations" ]] || fail "fleet-mode was not recorded as workstations"
[[ ! -e "$units/agentux-nodes.network" && ! -e "$units/agentux-node@.container" ]] || fail "node units installed in workstations mode"

# Invalid fleet mode is rejected before writing anything.
if apply --fleet-mode invalid; then fail "accepted invalid fleet mode"; fi
grep -q "invalid fleet mode" "$tmp/err" || fail "$(cat "$tmp/err")"

# TLS configured in command.env: native HTTPS /readyz check, with --cacert when configured.
: >"$FAKE_LOG"
: >"$FAKE_CURL_ARGS"
printf 'AGENTUX_COMMAND_PUBLIC_URL=https://command.acme.test\nAGENTUX_COMMAND_TLS_CERT_FILE=/etc/agentux/tls/cert.pem\nAGENTUX_COMMAND_TLS_KEY_FILE=/etc/agentux/tls/key.pem\nAGENTUX_COMMAND_TLS_CA_FILE=/etc/agentux/tls/ca.pem\n' >"$config"
mkdir -p "$tmp/root/etc/agentux/tls"
printf 'ca-placeholder\n' >"$tmp/root/etc/agentux/tls/ca.pem"
apply >"$tmp/out" || fail "TLS apply failed: $(cat "$tmp/err")"
grep -q '^curl https://127.0.0.1:8080/readyz$' "$FAKE_LOG" || fail "did not check HTTPS /readyz natively: $(cat "$FAKE_LOG")"
grep -q -- "--cacert $tmp/root/etc/agentux/tls/ca.pem" "$FAKE_CURL_ARGS" || fail "did not pass --cacert: $(cat "$FAKE_CURL_ARGS")"
if grep -q -- '--insecure' "$FAKE_CURL_ARGS"; then fail "curl must never use --insecure"; fi

# autonomous-containers without deploy/nodes/ in bundle: refused.
if apply --fleet-mode autonomous-containers; then fail "applied autonomous-containers without deploy/nodes/"; fi
grep -q 'deploy/nodes/quadlet' "$tmp/err" || fail "$(cat "$tmp/err")"

# Add deploy/nodes/ to the mock bundle.
mkdir -p "$bundle/deploy/nodes/quadlet"
printf '[Network]\nSubnet=10.89.43.0/24\n' >"$bundle/deploy/nodes/quadlet/agentux-nodes.network"
printf '[Container]\nUser=10002:10002\n' >"$bundle/deploy/nodes/quadlet/agentux-node@.container"
printf '[Container]\nNetwork=agentux-nodes.network\n' >"$bundle/deploy/nodes/quadlet/agentux-command-nodes.conf.example"
printf 'commands:\n  run.start: allow\nagents:\n  isolation: required\n' >"$bundle/deploy/nodes/node-policy.yaml"
printf 'AGENTUX_COMMAND_URL=https://command.example.invalid:8080\n' >"$bundle/deploy/nodes/node.env.example"

# autonomous-containers without TLS or https:// NODE_URL: refused.
printf 'AGENTUX_COMMAND_PUBLIC_URL=https://command.acme.test\n' >"$config"
if apply --fleet-mode autonomous-containers; then fail "applied autonomous-containers without TLS"; fi
grep -q 'requires TLS for autonomous nodes' "$tmp/err" || fail "$(cat "$tmp/err")"

# autonomous-containers with wrong existing agentux-nodes subnet: refused without removing network.
printf 'AGENTUX_COMMAND_PUBLIC_URL=https://command.acme.test\nAGENTUX_COMMAND_TLS_CERT_FILE=/etc/agentux/tls/cert.pem\nAGENTUX_COMMAND_TLS_KEY_FILE=/etc/agentux/tls/key.pem\n' >"$config"
printf '10.89.99.0/24 \n' >"$FAKE_NODES_NETWORK"
: >"$FAKE_LOG"
if apply --fleet-mode autonomous-containers; then fail "applied over wrong agentux-nodes subnet"; fi
grep -q 'podman network rm agentux-nodes' "$tmp/err" || fail "$(cat "$tmp/err")"
if grep -q 'podman network rm' "$FAKE_LOG"; then fail "agentux-nodes network was removed"; fi
printf '10.89.43.0/24 \n' >"$FAKE_NODES_NETWORK"

# autonomous-containers with TLS (single-host dual-home): installs node units, drop-in, the nodes' policy and settings.
: >"$FAKE_LOG"
apply --fleet-mode autonomous-containers >"$tmp/out" || fail "autonomous-containers apply failed: $(cat "$tmp/err")"
grep -q 'fleet mode: autonomous-containers' "$tmp/out" || fail "$(cat "$tmp/out")"
grep -q 'provision-node.sh' "$tmp/out" || fail "missing provision-node.sh hint: $(cat "$tmp/out")"
cmp -s "$bundle/deploy/nodes/quadlet/agentux-nodes.network" "$units/agentux-nodes.network" || fail "agentux-nodes.network not installed"
cmp -s "$bundle/deploy/nodes/quadlet/agentux-node@.container" "$units/agentux-node@.container" || fail "agentux-node@.container not installed"
cmp -s "$bundle/deploy/nodes/quadlet/agentux-command-nodes.conf.example" "$units/agentux-command.container.d/20-agentux-nodes-network.conf" || fail "dual-home drop-in not installed"
cmp -s "$bundle/deploy/nodes/node-policy.yaml" "$nodes/node-policy.yaml" || fail "the nodes' policy not installed"
cmp -s "$bundle/deploy/nodes/node.env.example" "$nodes/node.env" || fail "the nodes' settings not installed"
[[ "$(stat -c %a "$nodes/node.env")" == 600 ]] || fail "node.env is readable by others"
# It allows run.start without asking: never the host's own policy.
[[ ! -e "$host_policy" ]] || fail "the nodes' policy was installed as the host's"
grep -q '^systemctl restart agentux-command.service' "$FAKE_LOG" || fail "a running Command was not restarted on the nodes network"
[[ "$(cat "$tmp/root/var/lib/agentux/command/fleet-mode")" == "autonomous-containers" ]] || fail "fleet-mode not recorded"

# Operator edits are preserved on re-apply, which restarts nothing.
printf '# operator custom policy\nagents:\n  isolation: required\n' >"$nodes/node-policy.yaml"
printf 'AGENTUX_COMMAND_URL=https://command.acme.test:8080\n' >"$nodes/node.env"
printf '# host policy\n' >"$host_policy"
: >"$FAKE_LOG"
before_nodes="$(find "$units" -type f -exec sha256sum {} + | sort)"
apply --fleet-mode autonomous-containers >/dev/null || fail "autonomous-containers second apply failed: $(cat "$tmp/err")"
[[ "$before_nodes" == "$(find "$units" -type f -exec sha256sum {} + | sort)" ]] || fail "second autonomous-containers apply changed units"
grep -q 'operator custom policy' "$nodes/node-policy.yaml" || fail "the nodes' policy was overwritten"
grep -q 'command.acme.test' "$nodes/node.env" || fail "node.env was overwritten"
[[ "$(<"$host_policy")" == '# host policy' ]] || fail "the host's policy was changed"
if grep -q '^systemctl restart' "$FAKE_LOG"; then fail "an unchanged Command was restarted"; fi

# Applying without a mode keeps the one applied last.
apply >"$tmp/out" || fail "apply without a mode failed: $(cat "$tmp/err")"
grep -q 'fleet mode: autonomous-containers' "$tmp/out" || fail "the applied mode was forgotten: $(cat "$tmp/out")"

# hybrid mode with external AGENTUX_COMMAND_NODE_URL: omits/removes dual-home drop-in.
printf 'AGENTUX_COMMAND_PUBLIC_URL=https://command.acme.test\nAGENTUX_COMMAND_NODE_URL=https://nodes.acme.test\n' >"$config"
apply --fleet-mode hybrid >"$tmp/out" || fail "hybrid apply failed: $(cat "$tmp/err")"
grep -q 'fleet mode: hybrid' "$tmp/out" || fail "$(cat "$tmp/out")"
[[ -e "$units/agentux-nodes.network" && -e "$units/agentux-node@.container" ]] || fail "node units missing in hybrid mode"
[[ ! -e "$units/agentux-command.container.d/20-agentux-nodes-network.conf" ]] || fail "dual-home drop-in must be removed when AGENTUX_COMMAND_NODE_URL is set"
[[ "$(cat "$tmp/root/var/lib/agentux/command/fleet-mode")" == "hybrid" ]] || fail "fleet-mode not recorded as hybrid"

# Back to workstations from a dual-home setup: the node units go, Command
# leaves the nodes network, and what the operator owns stays.
printf 'AGENTUX_COMMAND_PUBLIC_URL=https://command.acme.test\nAGENTUX_COMMAND_TLS_CERT_FILE=/etc/agentux/tls/cert.pem\nAGENTUX_COMMAND_TLS_KEY_FILE=/etc/agentux/tls/key.pem\n' >"$config"
apply --fleet-mode hybrid >/dev/null || fail "dual-home hybrid apply failed: $(cat "$tmp/err")"
[[ -e "$units/agentux-command.container.d/20-agentux-nodes-network.conf" ]] || fail "dual-home drop-in missing in hybrid mode"
: >"$FAKE_LOG"
apply --fleet-mode workstations >"$tmp/out" || fail "back to workstations failed: $(cat "$tmp/err")"
for left in agentux-command.container.d/20-agentux-nodes-network.conf agentux-nodes.network agentux-node@.container; do
    [[ ! -e "$units/$left" ]] || fail "$left left in workstations mode"
done
[[ -e "$units/agentux-command.container.d/50-operator.conf" ]] || fail "the operator's drop-in was removed"
grep -q 'operator custom policy' "$nodes/node-policy.yaml" || fail "the nodes' policy was removed"
[[ "$(<"$host_policy")" == '# host policy' ]] || fail "the host's policy was changed"
grep -qF 'systemctl stop agentux-node@*.service' "$FAKE_LOG" || fail "the nodes were not stopped"
grep -q '^systemctl restart agentux-command.service' "$FAKE_LOG" || fail "Command was left on the nodes network"
[[ "$(cat "$tmp/root/var/lib/agentux/command/fleet-mode")" == "workstations" ]] || fail "fleet-mode not recorded as workstations"

# A mode nobody could have applied is refused, not taken for the default.
echo nonsense >"$tmp/root/var/lib/agentux/command/fleet-mode"
if apply; then fail "accepted an invalid saved mode"; fi
grep -q "invalid fleet mode 'nonsense'" "$tmp/err" || fail "$(cat "$tmp/err")"

echo "profile-command tests passed"
