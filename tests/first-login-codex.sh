#!/usr/bin/env bash
# first-login against stand-ins for npm, curl and mise: an npm install that
# succeeds without Codex's binary is tried again, and is never taken for a
# finished first login.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
fail() { echo "first-login-codex: $*" >&2; cat "$work/out" >&2; exit 1; }

# Installs a codex that runs only from attempt GOOD_FROM on.
cat >"$work/bin/npm" <<'MOCK'
#!/usr/bin/env bash
[[ "$*" == *@openai/codex* ]] || exit 0
echo "$*" >>"$FAKE/npm.log"
code=1
(( $(wc -l <"$FAKE/npm.log") >= GOOD_FROM )) && code=0
printf '#!/bin/sh\nexit %s\n' "$code" >"$HOME/.local/bin/codex"
chmod +x "$HOME/.local/bin/codex"
MOCK
# Vendor installers: scripts that do nothing.
cat >"$work/bin/curl" <<'MOCK'
#!/usr/bin/env bash
while (( $# )); do [[ "$1" == --output ]] && printf '#!/bin/sh\n' >"$2"; shift; done
MOCK
printf '#!/bin/sh\n' >"$work/bin/mise"
printf '#!/bin/sh\n' >"$work/bin/sleep"
chmod +x "$work/bin/"*

# first_login GOOD_FROM: a first login of a new user.
first_login() {
    rm -rf "${work:?}/home" "$work/npm.log"
    mkdir "$work/home"
    env -u XDG_STATE_HOME -u XDG_DATA_HOME FAKE="$work" GOOD_FROM="$1" HOME="$work/home" \
        PATH="$work/bin:$PATH" "$root/files/usr/libexec/agentux/first-login" >"$work/out" 2>&1
}
marker="$work/home/.local/state/agentux/first-login.done"

first_login 1 || fail "failed with a working codex"
[[ "$(wc -l <"$work/npm.log")" == 1 ]] || fail "installed a working codex again"

first_login 2 || fail "did not recover on the second attempt"
[[ -e "$marker" ]] || fail "no marker after recovering"
if grep -qv -- --prefer-online "$work/npm.log"; then
    fail "npm may reuse its cached list of versions"
fi

if first_login 99; then fail "succeeded without a working codex"; fi
[[ ! -e "$marker" ]] || fail "marked as done without a working codex, so never retried"
grep -q 'failed: Codex; will retry later' "$work/out" || fail "did not name Codex"
echo "first-login-codex: ok"
