#!/usr/bin/env bash
# Build and GPG-sign the AgentUX Flatpak OSTree repository from flatpak/apps/*.
#
#   .github/scripts/build-flatpak-repo.sh REPO_DIR BUILD_DIR
#
# Environment:
#   GPG_SIGN_KEY   GPG key ID or fingerprint to sign commits and summary (required)
#   GPG_HOME       Optional GNUPGHOME directory
#   APPS_DIR       Optional override for flatpak/apps
#   FLATPAK_URL    Public repo URL written into generated agentux.flatpakrepo
set -euo pipefail

repo_dir=${1:?usage: build-flatpak-repo.sh REPO_DIR BUILD_DIR}
build_dir=${2:?usage: build-flatpak-repo.sh REPO_DIR BUILD_DIR}
apps_dir=${APPS_DIR:-flatpak/apps}
flatpak_url=${FLATPAK_URL:-https://download.agentuxos.org/flatpak/}
gpg_key=${GPG_SIGN_KEY:?GPG_SIGN_KEY must be set}

gpg_args=(--gpg-sign="$gpg_key")
gpg_export_args=()
if [[ -n ${GPG_HOME:-} ]]; then
    gpg_args+=(--gpg-homedir="$GPG_HOME")
    gpg_export_args+=(--homedir "$GPG_HOME")
fi

mkdir -p "$repo_dir" "$build_dir"
if [[ ! -f $repo_dir/config ]]; then
    ostree init --mode=archive-z2 --repo="$repo_dir"
fi

shopt -s nullglob
manifests=()
for dir in "$apps_dir"/*; do
    [[ -d $dir ]] || continue
    id=$(basename "$dir")
    if [[ -f $dir/$id.yml ]]; then
        manifests+=("$dir/$id.yml")
    fi
done
if (( ${#manifests[@]} == 0 )); then
    echo "::error::no Flatpak manifests found under $apps_dir"
    exit 1
fi

for manifest in "${manifests[@]}"; do
    id=$(basename "$manifest" .yml)
    app_build="$build_dir/$id"
    echo "::group::flatpak-builder $id"
    flatpak-builder --force-clean --repo="$repo_dir" \
        --state-dir="$build_dir/.state-$id" \
        "${gpg_args[@]}" \
        "$app_build" "$manifest"
    echo "::endgroup::"
done

flatpak build-update-repo --generate-static-deltas "${gpg_args[@]}" "$repo_dir"

pubkey_b64=$(gpg "${gpg_export_args[@]}" --export "$gpg_key" | base64 | tr -d '\n')
[[ -n $pubkey_b64 ]] || { echo "::error::failed to export public GPG key $gpg_key"; exit 1; }
printf '%s\n' "$pubkey_b64" >"$repo_dir/agentux.gpg.b64"

cat >"$repo_dir/agentux.flatpakrepo" <<EOF
[Flatpak Repo]
Title=AgentUX
Url=$flatpak_url
Homepage=https://agentuxos.org/
Comment=Signed Flatpak applications published by AgentUX
Description=Sandbox-first applications published by AgentUX, updated independently of OS image releases.
GPGKey=$pubkey_b64
EOF

echo "Built and signed ${#manifests[@]} app(s) into $repo_dir"
