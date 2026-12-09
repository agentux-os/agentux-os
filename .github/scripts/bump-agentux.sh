#!/usr/bin/env bash
set -euo pipefail

containerfile=${AGENTUX_CONTAINERFILE:-Containerfile}
[[ -f "$containerfile" ]] || { echo "Containerfile not found: $containerfile" >&2; exit 2; }
command -v gh >/dev/null || { echo "gh is required (authenticate with gh auth login)" >&2; exit 2; }
for tool in curl jq; do command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }; done

latest() {
    local tag
    tag=$(gh release list --repo "agentux-os/$1" --exclude-drafts --limit 1 --json tagName --jq '.[0].tagName | ltrimstr("v")')
    [[ "$tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]] || { echo "no valid release found for agentux-os/$1: $tag" >&2; return 1; }
    printf '%s\n' "$tag"
}

core=$(latest agentux-core)
desktop=$(latest agentux-desktop)
command=$(latest agentux-command)
core_assets=$(gh release view "v$core" --repo agentux-os/agentux-core --json assets --jq '.assets[].name')
desktop_assets=$(gh release view "v$desktop" --repo agentux-os/agentux-desktop --json assets --jq '.assets[].name')
command_assets=$(gh release view "v$command" --repo agentux-os/agentux-command --json assets --jq '.assets[].name')

# AgentUX Office has its own version and ships in the desktop release.
office=$(sed -n 's/^agentux-office-\([0-9][0-9A-Za-z.]*\)-1\.x86_64\.rpm$/\1/p' <<<"$desktop_assets" | head -n 1)
[[ -n "$office" ]] || { echo "agentux-desktop v$desktop has no agentux-office RPM" >&2; exit 1; }

required=()
for arch in x86_64 aarch64; do
    required+=("agentux-$core-1.fc44.$arch.rpm" "agentux-cockpit-$desktop-1.$arch.rpm" "agentux-office-$office-1.$arch.rpm")
done
for bundle in common plasma cosmic; do
    archive="agentux-desktop-$bundle-$desktop.tar.gz"
    required+=("$archive" "$archive.sha256")
done
# AgentUX Command's server bundle comes from its release archives.
for arch in x86_64 aarch64; do
    archive="agentux-command-$command-$arch-linux.tar.gz"
    required+=("$archive" "$archive.sha256")
done

missing=()
for asset in "${required[@]}"; do
    if [[ "$asset" == agentux-*-1.fc44.*.rpm ]]; then
        grep -qxF "$asset" <<<"$core_assets" || missing+=("agentux-core v$core: $asset")
    elif [[ "$asset" == agentux-command-* ]]; then
        grep -qxF "$asset" <<<"$command_assets" || missing+=("agentux-command v$command: $asset")
    else
        grep -qxF "$asset" <<<"$desktop_assets" || missing+=("agentux-desktop v$desktop: $asset")
    fi
done
if ((${#missing[@]})); then
    printf 'missing release asset %s\n' "${missing[@]}" >&2
    exit 1
fi

checksum() {
    local archive=$1 repo=${2:-agentux-desktop} tag=${3:-v$desktop} sidecar output hash listed
    sidecar="$archive.sha256"
    output=$(gh release download "$tag" --repo "agentux-os/$repo" --pattern "$sidecar" --output -)
    read -r hash listed <<<"$output"
    listed=${listed#\*}
    [[ "$hash" =~ ^[a-f0-9]{64}$ && "$listed" == "$archive" ]] || { echo "invalid checksum sidecar $sidecar: $output" >&2; return 1; }
    printf '%s\n' "$hash"
}

common_sha=$(checksum "agentux-desktop-common-$desktop.tar.gz")
plasma_sha=$(checksum "agentux-desktop-plasma-$desktop.tar.gz")
cosmic_sha=$(checksum "agentux-desktop-cosmic-$desktop.tar.gz")
command_x86_64_sha=$(checksum "agentux-command-$command-x86_64-linux.tar.gz" agentux-command "v$command")
command_aarch64_sha=$(checksum "agentux-command-$command-aarch64-linux.tar.gz" agentux-command "v$command")

# The Command image the profile runs, pinned by the digest of its multi-arch
# index as the registry serves it (an anonymous pull token is enough).
image_digest() {
    local token digest
    token=$(curl -fsS "https://ghcr.io/token?scope=repository:agentux-os/agentux-command:pull" | jq -r '.token // empty')
    [[ -n "$token" ]] || { echo "no registry token for ghcr.io/agentux-os/agentux-command" >&2; return 1; }
    digest=$(curl -fsSI -H "Authorization: Bearer $token" \
        -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json" \
        "https://ghcr.io/v2/agentux-os/agentux-command/manifests/$command" \
        | tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: *//p')
    [[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || { echo "no image digest for ghcr.io/agentux-os/agentux-command:$command: $digest" >&2; return 1; }
    printf '%s\n' "$digest"
}
command_digest=$(image_digest)

declare -A values=(
    [AGENTUX_CORE_VERSION]="$core"
    [AGENTUX_DESKTOP_VERSION]="$desktop"
    [AGENTUX_OFFICE_VERSION]="$office"
    [AGENTUX_COMMON_SHA256]="$common_sha"
    [AGENTUX_PLASMA_SHA256]="$plasma_sha"
    [AGENTUX_COSMIC_SHA256]="$cosmic_sha"
    [AGENTUX_COMMAND_VERSION]="$command"
    [AGENTUX_COMMAND_X86_64_SHA256]="$command_x86_64_sha"
    [AGENTUX_COMMAND_AARCH64_SHA256]="$command_aarch64_sha"
    [AGENTUX_COMMAND_IMAGE_DIGEST]="$command_digest"
)
for key in "${!values[@]}"; do
    count=$(grep -c "^ARG $key=" "$containerfile" || true)
    [[ "$count" == 1 ]] || { echo "$containerfile must define ARG $key exactly once (found $count)" >&2; exit 1; }
done

directory=$(dirname -- "$containerfile")
tmp=$(mktemp "$directory/.agentux-containerfile.XXXXXX")
trap 'rm -f "$tmp"' EXIT
sed \
    -e "s|^ARG AGENTUX_CORE_VERSION=.*|ARG AGENTUX_CORE_VERSION=$core|" \
    -e "s|^ARG AGENTUX_DESKTOP_VERSION=.*|ARG AGENTUX_DESKTOP_VERSION=$desktop|" \
    -e "s|^ARG AGENTUX_OFFICE_VERSION=.*|ARG AGENTUX_OFFICE_VERSION=$office|" \
    -e "s|^ARG AGENTUX_COMMON_SHA256=.*|ARG AGENTUX_COMMON_SHA256=$common_sha|" \
    -e "s|^ARG AGENTUX_PLASMA_SHA256=.*|ARG AGENTUX_PLASMA_SHA256=$plasma_sha|" \
    -e "s|^ARG AGENTUX_COSMIC_SHA256=.*|ARG AGENTUX_COSMIC_SHA256=$cosmic_sha|" \
    -e "s|^ARG AGENTUX_COMMAND_VERSION=.*|ARG AGENTUX_COMMAND_VERSION=$command|" \
    -e "s|^ARG AGENTUX_COMMAND_X86_64_SHA256=.*|ARG AGENTUX_COMMAND_X86_64_SHA256=$command_x86_64_sha|" \
    -e "s|^ARG AGENTUX_COMMAND_AARCH64_SHA256=.*|ARG AGENTUX_COMMAND_AARCH64_SHA256=$command_aarch64_sha|" \
    -e "s|^ARG AGENTUX_COMMAND_IMAGE_DIGEST=.*|ARG AGENTUX_COMMAND_IMAGE_DIGEST=$command_digest|" \
    "$containerfile" > "$tmp"
for key in "${!values[@]}"; do
    grep -qx "ARG $key=${values[$key]}" "$tmp" || { echo "failed to update ARG $key" >&2; exit 1; }
done
chmod --reference="$containerfile" "$tmp"
mv -- "$tmp" "$containerfile"
trap - EXIT

echo "agentux-core $core, agentux-desktop $desktop, agentux-office $office, agentux-command $command (checksums verified, image $command_digest)"
if [[ "$containerfile" == "Containerfile" ]]; then
    git diff --stat -- "$containerfile"
fi
