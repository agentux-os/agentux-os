#!/usr/bin/env bash
# Validate the AgentUX Flatpak repository configuration, scripts, and (with --e2e)
# perform a full runtime-free GPG-signed OSTree export, local HTTP serve,
# remote-add via /usr/libexec/agentux/flatpak-remote, update v1 -> v2, and
# verify rollback commit retention.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
e2e=false
[[ ${1:-} == --e2e ]] && e2e=true

fail=0
ok() { printf 'ok    %s\n' "$1"; }
bad() { printf 'FAIL  %s\n' "$1"; fail=1; }

assert_cmd() {
    local desc=$1; shift
    local out
    if out=$("$@" 2>&1); then
        ok "$desc"
    else
        bad "$desc"
        printf '      %s\n' "$out"
    fi
}

echo "== static checks"
app_dir="$root/flatpak/apps/org.agentuxos.Hello"
assert_cmd "sample manifest exists" test -f "$app_dir/org.agentuxos.Hello.yml"
assert_cmd "sample script exists" test -f "$app_dir/agentux-hello.sh"
assert_cmd "sample metainfo exists" test -f "$app_dir/org.agentuxos.Hello.metainfo.xml"
assert_cmd "sample desktop file exists" test -f "$app_dir/org.agentuxos.Hello.desktop"
assert_cmd "flatpak README exists" test -f "$root/flatpak/README.md"
assert_cmd "repo file exists" test -f "$root/files/usr/share/agentux/flatpak/agentux.flatpakrepo"
assert_cmd "repo file points at download.agentuxos.org/flatpak/" \
    grep -qx 'Url=https://download.agentuxos.org/flatpak/' "$root/files/usr/share/agentux/flatpak/agentux.flatpakrepo"
assert_cmd "flatpak-remote helper is executable" test -x "$root/files/usr/libexec/agentux/flatpak-remote"
assert_cmd "user service exists" test -f "$root/files/usr/lib/systemd/user/agentux-flatpak-remote.service"
assert_cmd "user service skips system users" \
    grep -qx 'ConditionUser=!@system' "$root/files/usr/lib/systemd/user/agentux-flatpak-remote.service"
assert_cmd "Containerfile enables agentux-flatpak-remote.service" \
    grep -q 'agentux-flatpak-remote.service' "$root/Containerfile"

# Empty GPGKey= must be a clean no-op (exit 0 without calling flatpak).
tmp_noop=$(mktemp -d)
trap 'rm -rf "$tmp_noop"' EXIT
if out=$(AGENTUX_FLATPAK_REPO_FILE="$root/files/usr/share/agentux/flatpak/agentux.flatpakrepo" \
    FLATPAK_USER_DIR="$tmp_noop/user" \
    "$root/files/usr/libexec/agentux/flatpak-remote" 2>&1); then
    if [[ $out == *"skipping"* ]]; then
        ok "flatpak-remote skips cleanly when GPGKey= is empty"
    else
        bad "flatpak-remote exited 0 but did not report skipping: $out"
    fi
else
    bad "flatpak-remote failed when GPGKey= is empty: $out"
fi

if [[ $e2e == false ]]; then
    # Verify publish-flatpak.sh --dry-run on a minimal synthetic signed dir.
    synth="$tmp_noop/repo"
    mkdir -p "$synth/objects" "$synth/deltas" "$synth/refs" "$synth/delta-indexes"
    touch "$synth/config" "$synth/summary" "$synth/summary.sig" "$synth/agentux.flatpakrepo"
    dry_out=$("$root/.github/scripts/publish-flatpak.sh" --dry-run "$synth")
    assert_cmd "publish-flatpak dry-run marks objects immutable" \
        grep -q 'objects .*max-age=31536000, immutable' <<<"$dry_out"
    assert_cmd "publish-flatpak dry-run marks summary short-cached" \
        grep -q 'summary .*max-age=300' <<<"$dry_out"
    exit "$fail"
fi

echo "== e2e checks (ephemeral GPG + OSTree + local HTTP)"
for bin in flatpak gpg ostree python3 jq; do
    command -v "$bin" >/dev/null || { echo "missing required tool for --e2e: $bin" >&2; exit 2; }
done

work=$(mktemp -d)
server_pid=""
# shellcheck disable=SC2317,SC2329 # invoked by trap EXIT
cleanup() {
    if [[ -n $server_pid ]]; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -rf "$work" "$tmp_noop"
}
trap cleanup EXIT

gpghome="$work/gnupg"
mkdir -p "$gpghome"
chmod 700 "$gpghome"
gpg --homedir "$gpghome" --batch --passphrase '' \
    --quick-gen-key "AgentUX Test <test@agentuxos.org>" rsa2048 sign never >/dev/null 2>&1
key_fpr=$(gpg --homedir "$gpghome" --list-secret-keys --with-colons test@agentuxos.org \
    | awk -F: '/^fpr:/ {print $10; exit}')
[[ -n $key_fpr ]] || { echo "failed to generate ephemeral GPG key" >&2; exit 1; }
pubkey_b64=$(gpg --homedir "$gpghome" --export "$key_fpr" | base64 | tr -d '\n')

repo="$work/repo"
ostree init --mode=archive-z2 --repo="$repo"

build_and_export() {
    local version=$1 bdir="$work/build-$1"
    mkdir -p "$bdir/files/bin" "$bdir/files/share/metainfo" "$bdir/files/share/applications"
    cat >"$bdir/metadata" <<'EOF'
[Application]
name=org.agentuxos.Hello
runtime=org.freedesktop.Platform/x86_64/24.08
sdk=org.freedesktop.Sdk/x86_64/24.08
command=agentux-hello
EOF
    sed "s/VERSION=\"0.1.0\"/VERSION=\"$version\"/" "$app_dir/agentux-hello.sh" >"$bdir/files/bin/agentux-hello"
    chmod 755 "$bdir/files/bin/agentux-hello"
    cp "$app_dir/org.agentuxos.Hello.metainfo.xml" "$bdir/files/share/metainfo/"
    cp "$app_dir/org.agentuxos.Hello.desktop" "$bdir/files/share/applications/"
    flatpak build-finish --command=agentux-hello "$bdir" >/dev/null
    flatpak build-export --gpg-homedir="$gpghome" --gpg-sign="$key_fpr" \
        --subject="AgentUX Hello $version" "$repo" "$bdir" stable >/dev/null
    flatpak build-update-repo --generate-static-deltas \
        --gpg-homedir="$gpghome" --gpg-sign="$key_fpr" "$repo" >/dev/null
}

build_and_export 0.1.0
commit_v1=$(ostree rev-parse --repo="$repo" app/org.agentuxos.Hello/x86_64/stable)
build_and_export 0.2.0
commit_v2=$(ostree rev-parse --repo="$repo" app/org.agentuxos.Hello/x86_64/stable)
assert_cmd "v2 produces a distinct signed commit from v1" test "$commit_v1" != "$commit_v2"
ok "exported signed commits v1=${commit_v1::12} v2=${commit_v2::12}"

port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
python3 -m http.server "$port" --bind 127.0.0.1 --directory "$repo" >/dev/null 2>&1 &
server_pid=$!
for _ in $(seq 50); do
    python3 -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:$port/summary')" >/dev/null 2>&1 && break
    sleep 0.1
done

cat >"$work/agentux.flatpakrepo" <<EOF
[Flatpak Repo]
Title=AgentUX Test
Url=http://127.0.0.1:$port/
Homepage=https://agentuxos.org/
Comment=Ephemeral test repository
GPGKey=$pubkey_b64
EOF
cp "$work/agentux.flatpakrepo" "$repo/agentux.flatpakrepo"

dry_out=$("$root/.github/scripts/publish-flatpak.sh" --dry-run "$repo")
assert_cmd "publish-flatpak dry-run marks objects immutable" \
    grep -q 'objects .*max-age=31536000, immutable' <<<"$dry_out"
assert_cmd "publish-flatpak dry-run marks deltas immutable" \
    grep -q 'deltas .*max-age=31536000, immutable' <<<"$dry_out"
assert_cmd "publish-flatpak dry-run marks summary short-cached" \
    grep -q 'summary .*max-age=300' <<<"$dry_out"
assert_cmd "publish-flatpak dry-run marks agentux.flatpakrepo short-cached" \
    grep -q 'agentux.flatpakrepo .*max-age=300' <<<"$dry_out"

export FLATPAK_USER_DIR="$work/flatpak-user"
export XDG_DATA_HOME="$work/data"
export XDG_CACHE_HOME="$work/cache"
mkdir -p "$FLATPAK_USER_DIR" "$XDG_DATA_HOME" "$XDG_CACHE_HOME"

assert_cmd "flatpak-remote adds signed remote from HTTP repo" \
    env AGENTUX_FLATPAK_REPO_FILE="$work/agentux.flatpakrepo" "$root/files/usr/libexec/agentux/flatpak-remote"
assert_cmd "flatpak remote-ls sees org.agentuxos.Hello" \
    bash -c "flatpak remote-ls --user --columns=application agentux | grep -qx org.agentuxos.Hello"

# Verify an unsigned/tampered repo is refused by verifying GPG commit signatures in a client OSTree repo.
client_repo="$work/client-repo"
ostree init --mode=bare-user --repo="$client_repo"
gpg --homedir "$gpghome" --export "$key_fpr" >"$work/trusted.gpg"
ostree remote add --repo="$client_repo" --gpg-import="$work/trusted.gpg" agentux "http://127.0.0.1:$port/"
assert_cmd "OSTree verifies and pulls signed v2 commit" \
    ostree pull --repo="$client_repo" agentux app/org.agentuxos.Hello/x86_64/stable
assert_cmd "OSTree pulls signed v1 commit for rollback" \
    ostree pull --repo="$client_repo" agentux "$commit_v1"
assert_cmd "pulled rollback commit exists in client repo" \
    ostree show --repo="$client_repo" "$commit_v1"

# Confirm signature verification rejects a different untrusted key.
bad_gpghome="$work/bad-gnupg"
mkdir -p "$bad_gpghome"
chmod 700 "$bad_gpghome"
gpg --homedir "$bad_gpghome" --batch --passphrase '' \
    --quick-gen-key "Untrusted <bad@example.com>" rsa2048 sign never >/dev/null 2>&1
bad_fpr=$(gpg --homedir "$bad_gpghome" --list-secret-keys --with-colons bad@example.com \
    | awk -F: '/^fpr:/ {print $10; exit}')
gpg --homedir "$bad_gpghome" --export "$bad_fpr" >"$work/untrusted.gpg"
bad_client="$work/bad-client-repo"
ostree init --mode=bare-user --repo="$bad_client"
ostree remote add --repo="$bad_client" --gpg-import="$work/untrusted.gpg" agentux "http://127.0.0.1:$port/"
if ostree pull --repo="$bad_client" agentux app/org.agentuxos.Hello/x86_64/stable >/dev/null 2>&1; then
    bad "untrusted GPG key should have rejected signed commit"
else
    ok "untrusted GPG key rejected signed commit"
fi

exit "$fail"
