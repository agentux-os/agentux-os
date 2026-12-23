#!/usr/bin/env bash
# Publish a built, signed Flatpak OSTree repository to R2 (download.agentuxos.org).
# Follows the same R2 conventions as .github/scripts/publish-screenshots.sh.
#
#   .github/scripts/publish-flatpak.sh [--dry-run] REPO_DIR
#
# Environment (required unless --dry-run):
#   R2_ACCOUNT_ID, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY
set -euo pipefail

dry_run=false
if [[ ${1:-} == --dry-run ]]; then
    dry_run=true
    shift
fi

repo_dir=${1:?usage: publish-flatpak.sh [--dry-run] REPO_DIR}
bucket=${R2_BUCKET:-agentux-downloads}
prefix=${R2_PREFIX:-flatpak}
base=${FLATPAK_BASE_URL:-https://download.agentuxos.org}

[[ -d $repo_dir ]] || { echo "::error::repo directory not found: $repo_dir"; exit 1; }
[[ -f $repo_dir/summary && -f $repo_dir/summary.sig ]] || {
    echo "::error::$repo_dir is missing summary or summary.sig (not a signed repo)"
    exit 1
}
[[ -f $repo_dir/agentux.flatpakrepo ]] || {
    echo "::error::$repo_dir is missing agentux.flatpakrepo"
    exit 1
}

if [[ $dry_run == false ]]; then
    for v in R2_ACCOUNT_ID R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY; do
        [[ -n ${!v:-} ]] || { echo "::error::$v is not set"; exit 1; }
    done
    command -v aws >/dev/null || sudo snap install aws-cli --classic
    export AWS_ACCESS_KEY_ID=$R2_ACCESS_KEY_ID
    export AWS_SECRET_ACCESS_KEY=$R2_SECRET_ACCESS_KEY
    export AWS_DEFAULT_REGION=auto
    export AWS_REQUEST_CHECKSUM_CALCULATION=when_required
    export AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
    endpoint="https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com"
fi

long="public, max-age=31536000, immutable"
short="public, max-age=300"

upload_dir() {
    local sub=$1 cache=$2
    [[ -d $repo_dir/$sub ]] || return 0
    if [[ $dry_run == true ]]; then
        echo "DRY-RUN sync $repo_dir/$sub -> s3://$bucket/$prefix/$sub (cache-control: $cache)"
    else
        aws s3 --endpoint-url "$endpoint" --only-show-errors sync \
            "$repo_dir/$sub" "s3://$bucket/$prefix/$sub" \
            --cache-control "$cache"
    fi
}

upload_file() {
    local rel=$1 cache=$2 ctype=${3:-application/octet-stream}
    [[ -f $repo_dir/$rel ]] || return 0
    if [[ $dry_run == true ]]; then
        echo "DRY-RUN cp $repo_dir/$rel -> s3://$bucket/$prefix/$rel (cache-control: $cache, content-type: $ctype)"
    else
        aws s3 --endpoint-url "$endpoint" --only-show-errors cp \
            "$repo_dir/$rel" "s3://$bucket/$prefix/$rel" \
            --content-type "$ctype" --cache-control "$cache"
    fi
}

# Upload immutable content first so clients never observe metadata referencing missing objects.
upload_dir objects "$long"
upload_dir deltas "$long"
upload_dir delta-indexes "$short"
upload_dir refs "$short"
upload_file config "$short" text/plain
upload_file summary "$short" application/octet-stream
upload_file summary.sig "$short" application/octet-stream
upload_file agentux.flatpakrepo "$short" text/plain

if [[ $dry_run == false ]]; then
    {
        echo "## Published AgentUX Flatpak repository"
        echo
        echo "- Repository URL: $base/$prefix/"
        echo "- Repo file: $base/$prefix/agentux.flatpakrepo"
        if [[ -f $repo_dir/agentux.gpg.b64 ]]; then
            echo
            echo "Set \`GPGKey=\` in \`files/usr/share/agentux/flatpak/agentux.flatpakrepo\` to:"
            echo
            echo '```'
            cat "$repo_dir/agentux.gpg.b64"
            echo '```'
        fi
    } >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
fi
echo "publish-flatpak: complete (dry_run=$dry_run)"
