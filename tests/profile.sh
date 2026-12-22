#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
cleanup() {
    rc=$?
    if (( rc != 0 )); then
        echo "profile tests failed (exit $rc, last command: ${BASH_COMMAND})" >&2
    fi
    rm -rf "$tmp"
    exit "$rc"
}
trap cleanup EXIT

export AGENTUX_PROFILE_ROOT="$tmp/root"
export AGENTUX_PROFILE_STATE="$tmp/state/profile.json"
export AGENTUX_PROFILE_CATALOG="$here/files/usr/share/agentux/profiles/catalog.json"
mkdir -p "$tmp/root" "$tmp/state"

show_state="$(bash "$here/files/usr/bin/agentux" profile show)"
grep -q '"requested":null' <<<"$show_state"

show="$(bash "$here/files/usr/bin/agentux" profile plan workstation)"
grep -q '"profile":"workstation"' <<<"$show"
grep -q '"node"' <<<"$show"
grep -q '"desktop"' <<<"$show"

custom="$(bash "$here/files/usr/bin/agentux" profile plan custom --components node,desktop)"
grep -q '"components":\["desktop","node"\]' <<<"$custom"

bash "$here/files/usr/bin/agentux" profile apply workstation >/dev/null
test -s "$AGENTUX_PROFILE_STATE"
jq -e '.applied | sort == ["desktop","node"]' "$AGENTUX_PROFILE_STATE" >/dev/null

before="$(sha256sum "$AGENTUX_PROFILE_STATE")"
bash "$here/files/usr/bin/agentux" profile apply workstation >/dev/null
after="$(sha256sum "$AGENTUX_PROFILE_STATE")"
test "$before" = "$after"

if bash "$here/files/usr/bin/agentux" profile apply not-a-profile >/dev/null 2>&1; then
    echo "unknown profile was accepted" >&2
    exit 1
fi
test "$before" = "$(sha256sum "$AGENTUX_PROFILE_STATE")"

if bash "$here/files/usr/bin/agentux" profile apply command >/dev/null 2>&1; then
    echo "unconfigured Command profile was accepted" >&2
    exit 1
fi
grep -q '"status":"failed"' "$AGENTUX_PROFILE_STATE"
jq -e '.applied | sort == ["desktop","node"]' "$AGENTUX_PROFILE_STATE" >/dev/null

bash "$here/files/usr/bin/agentux" profile seed node
test -s "$tmp/state/profile-intent.json"
bash "$here/files/usr/bin/agentux" profile apply-intent >/dev/null
test ! -e "$tmp/state/profile-intent.json"
grep -q '"requested":"node"' "$AGENTUX_PROFILE_STATE"

if bash "$here/files/usr/bin/agentux" profile apply command >/dev/null 2>"$tmp/command-error"; then
    echo "unconfigured Command profile was accepted" >&2
    exit 1
fi
grep -q '"status":"failed"' "$AGENTUX_PROFILE_STATE"
grep -q 'command-server' "$AGENTUX_PROFILE_STATE"

if bash "$here/files/usr/bin/agentux" profile apply workstation >/dev/null 2>&1; then
    if bash "$here/files/usr/bin/agentux" profile remove node >/dev/null 2>&1; then
        echo "node removal was accepted while desktop depends on it" >&2
        exit 1
    fi
fi

# Custom: the selection is checked when it is seeded, kept in the intent,
# shown back to setup, and applied exactly, idempotently, on first boot.
rm -f "$AGENTUX_PROFILE_STATE"
if bash "$here/files/usr/bin/agentux" profile seed custom >/dev/null 2>&1; then
    echo "custom seed without components was accepted" >&2
    exit 1
fi
if bash "$here/files/usr/bin/agentux" profile seed custom --components node,warp-drive >/dev/null 2>&1; then
    echo "custom seed with an unknown component was accepted" >&2
    exit 1
fi
test ! -e "$tmp/state/profile-intent.json"
if bash "$here/files/usr/bin/agentux" profile seed node --components node >/dev/null 2>&1; then
    echo "components were accepted for a named profile" >&2
    exit 1
fi
bash "$here/files/usr/bin/agentux" profile seed custom --components office-client,node
jq -e '.profile == "custom" and .components == ["node","office-client"]' "$tmp/state/profile-intent.json" >/dev/null
bash "$here/files/usr/bin/agentux" profile show \
    | jq -e '.status == "unconfigured" and .intent == {profile:"custom",components:["node","office-client"]}' >/dev/null
bash "$here/files/usr/bin/agentux" profile apply-intent >/dev/null
test ! -e "$tmp/state/profile-intent.json"
jq -e '.requested == "custom" and .status == "applied" and .applied == ["node","office-client"]' "$AGENTUX_PROFILE_STATE" >/dev/null
bash "$here/files/usr/bin/agentux" profile show | jq -e 'has("intent") | not' >/dev/null
before="$(sha256sum "$AGENTUX_PROFILE_STATE")"
bash "$here/files/usr/bin/agentux" profile apply custom --components node,office-client >/dev/null
test "$before" = "$(sha256sum "$AGENTUX_PROFILE_STATE")"

# A named profile's intent carries no components.
bash "$here/files/usr/bin/agentux" profile seed workstation
jq -e 'has("components") | not' "$tmp/state/profile-intent.json" >/dev/null
bash "$here/files/usr/bin/agentux" profile show | jq -e '.intent == {profile:"workstation",components:null}' >/dev/null

# Command stays fail-closed inside a custom selection.
bash "$here/files/usr/bin/agentux" profile seed custom --components node,command-server
if bash "$here/files/usr/bin/agentux" profile apply-intent >/dev/null 2>&1; then
    echo "unconfigured Command server was accepted in a custom profile" >&2
    exit 1
fi
grep -q '"status":"failed"' "$AGENTUX_PROFILE_STATE"
test -e "$tmp/state/profile-intent.json"

# Fleet mode validation, seed/show/plan, and pass-through to profile-command.
rm -f "$tmp/state/profile-intent.json" "$AGENTUX_PROFILE_STATE"
if bash "$here/files/usr/bin/agentux" profile plan command --fleet-mode bogus >/dev/null 2>&1; then
    echo "invalid fleet mode was accepted" >&2
    exit 1
fi
if bash "$here/files/usr/bin/agentux" profile plan workstation --fleet-mode hybrid >/dev/null 2>&1; then
    echo "fleet mode was accepted on workstation profile" >&2
    exit 1
fi
plan_hybrid="$(bash "$here/files/usr/bin/agentux" profile plan command --fleet-mode hybrid)"
jq -e '.profile == "command" and .fleetMode == "hybrid"' <<<"$plan_hybrid" >/dev/null

bash "$here/files/usr/bin/agentux" profile seed command --fleet-mode hybrid
jq -e '.profile == "command" and .fleetMode == "hybrid"' "$tmp/state/profile-intent.json" >/dev/null
bash "$here/files/usr/bin/agentux" profile show \
    | jq -e '.intent == {profile:"command",components:null,fleetMode:"hybrid"}' >/dev/null

cat >"$tmp/mock-profile-command" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >"$MOCK_PROFILE_COMMAND_ARGS"
MOCK
chmod +x "$tmp/mock-profile-command"
export AGENTUX_PROFILE_COMMAND="$tmp/mock-profile-command"
export MOCK_PROFILE_COMMAND_ARGS="$tmp/profile-command-args"

bash "$here/files/usr/bin/agentux" profile apply-intent >/dev/null
test ! -e "$tmp/state/profile-intent.json"
grep -qx -- '--fleet-mode hybrid' "$MOCK_PROFILE_COMMAND_ARGS"
jq -e '.requested == "command" and .status == "applied" and .fleetMode == "hybrid"' "$AGENTUX_PROFILE_STATE" >/dev/null

echo "profile tests passed"
