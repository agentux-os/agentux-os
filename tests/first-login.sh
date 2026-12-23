#!/usr/bin/env bash
# first-login against stand-ins for npm, curl and mise: an agent that was
# installed but can't start is installed again, and is never taken for a
# finished first login, whichever agent it is.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
fail() { echo "first-login: $*" >&2; cat "$work/out" >&2; exit 1; }

# put COMMAND: installs it. The one named by BROKEN runs only from its
# install number GOOD_FROM on; its own --version always answers when it is an
# ACP adapter, as the real ones do.
cat >"$work/bin/put" <<'MOCK'
#!/usr/bin/env bash
echo "$1" >>"$FAKE/installs"
code=0
if [[ "$1" == "$BROKEN" ]] && (( $(grep -cx -- "$1" "$FAKE/installs") < GOOD_FROM )); then code=1; fi
dir="$HOME/.local/bin"
[[ "$1" == opencode ]] && dir="$HOME/.opencode/bin"
mkdir -p "$dir"
printf '#!/bin/sh\ncase "$0 $*" in *-acp\\ --version) exit 0 ;; esac\nexit %s\n' "$code" >"$dir/$1"
chmod +x "$dir/$1"
MOCK
cat >"$work/bin/npm" <<'MOCK'
#!/usr/bin/env bash
echo "$*" >>"$FAKE/npm.log"
case "$*" in
    *@openai/codex*) put codex ;;
    *codex-acp*) put claude-agent-acp; put codex-acp ;;
esac
MOCK
# Vendor installers: scripts that install the agent.
cat >"$work/bin/curl" <<'MOCK'
#!/usr/bin/env bash
case "$*" in
    *claude.ai*) agent=claude ;;
    *opencode.ai*) agent=opencode ;;
    *antigravity.google*) agent=agy ;;
esac
while (( $# )); do [[ "$1" == --output ]] && printf '#!/bin/sh\nput %s\n' "$agent" >"$2"; shift; done
MOCK
printf '#!/bin/sh\n' >"$work/bin/mise"
printf '#!/bin/sh\n' >"$work/bin/sleep"
chmod +x "$work/bin/"*

# first_login BROKEN GOOD_FROM: a first login of a new user.
first_login() {
    rm -rf "${work:?}/home" "$work/npm.log" "$work/installs"
    mkdir "$work/home"
    env -u XDG_STATE_HOME -u XDG_DATA_HOME FAKE="$work" BROKEN="$1" GOOD_FROM="$2" \
        HOME="$work/home" PATH="$work/bin:$PATH" \
        "$root/files/usr/libexec/agentux/first-login" >"$work/out" 2>&1
}
state="$work/home/.local/state/agentux"
installs() { grep -cx -- "$1" "$work/installs"; }

first_login none 1 || fail "failed with working agents"
[[ -e "$state/first-login.done" ]] || fail "no marker with working agents"
[[ -z "$(sort "$work/installs" | uniq -d)" ]] || fail "installed a working agent twice"
if grep -qv -- --prefer-online "$work/npm.log"; then
    fail "npm may reuse its cached list of versions"
fi

while IFS=: read -r agent step kind; do
    first_login "$agent" 2 || fail "$agent: did not recover"
    [[ "$(installs "$agent")" == 2 ]] || fail "$agent: not installed again"
    [[ -e "$state/first-login.done" ]] || fail "$agent: no marker after recovering"

    rc=0; first_login "$agent" 99 || rc=$?
    grep -qP "^$step\tfailed\t" "$state/first-login.steps" || fail "$agent: step not failed"
    if [[ "$kind" == required ]]; then
        [[ $rc != 0 && ! -e "$state/first-login.done" ]] || fail "$agent: done without it, so never retried"
    else
        [[ $rc == 0 && -e "$state/first-login.done" ]] || fail "$agent is optional"
    fi
done <<'AGENTS'
claude:Claude Code:required
opencode:OpenCode:required
agy:Antigravity CLI:required
codex:Codex:required
claude-agent-acp:ACP adapters:optional
codex-acp:ACP adapters:optional
AGENTS
echo "first-login: ok"
