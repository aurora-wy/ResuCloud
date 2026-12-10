#!/usr/bin/env bash
set -euo pipefail

root_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd -- "$root_dir"
project=${RESUCLOUD_PROJECT_NAME:-resucloud-$UID}
env_file="$root_dir/.env"
bucket=resucloud-site
bucket_uri="s3://$bucket/"

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

compose() {
    docker compose --project-name "$project" --env-file "$env_file" \
        -f "$root_dir/infra/compose.yaml" "$@"
}

lock_project() {
    # Keep deploy, verification and cleanup from changing the same checkpoint.
    exec 9>"$root_dir/.env.$project.lock"
    flock -n 9 || die "Another command is working on $project."
}

s3() {
    compose run --rm --no-deps -T publisher \
        --endpoint-url http://storage:8333 --cli-connect-timeout 3 --cli-read-timeout 5 "$@"
}

create_env() {
    [[ -f "$env_file" ]] && return 0

    local key secret
    key=$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')
    secret=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
    # Keep the generated S3 credentials local and preserve an existing configuration.
    (umask 077; set -o noclobber
        printf 'RESUCLOUD_S3_ACCESS_KEY=%s\nRESUCLOUD_S3_SECRET_KEY=%s\n' "$key" "$secret" > "$env_file"
    ) || [[ -s "$env_file" ]] || die "Could not create $env_file"
}

check_images() {
    local images image
    images=$(compose --profile tools config --images)
    while IFS= read -r image; do
        docker image inspect "$image" >/dev/null 2>&1 \
            || die "Local image missing: $image. See README for offline import."
    done <<< "$images"
}

wait_for_storage() {
    local attempt
    for attempt in {1..12}; do
        if s3 s3api head-bucket --bucket "$bucket" >/dev/null 2>&1; then
            return 0
        fi
        sleep 2
    done
    s3 s3api head-bucket --bucket "$bucket"
}

gateway_url() {
    local endpoint
    endpoint=$(compose port gateway 80)
    printf 'http://%s\n' "$endpoint"
}

wait_for_gateway() {
    local url=$1 attempt
    for attempt in {1..10}; do
        if curl --noproxy '*' -fsS --max-time 5 "$url/" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    curl --noproxy '*' -fsS --max-time 5 "$url/" >/dev/null
}

deploy() {
    [[ -f src/index.html && -f src/styles.css ]] || die 'Site files are missing from src/.'
    docker version --format '{{.Server.Version}}' >/dev/null
    create_env
    check_images

    compose up -d storage
    wait_for_storage
    compose run --rm --no-deps -T gateway nginx -t

    # Publish assets first so the new homepage can immediately reference them.
    s3 s3 cp /site/ "$bucket_uri" --recursive --exclude 'index.html' --only-show-errors
    s3 s3api put-object --bucket "$bucket" --key index.html --body /site/index.html \
        --content-type 'text/html; charset=utf-8' --query ETag --output text

    # The gateway's own cache is discarded on recreation. The S3 volume is kept.
    compose up -d --no-deps --force-recreate gateway
    local url
    url=$(gateway_url)
    wait_for_gateway "$url"
    printf 'Deployed %s at %s/\n' "$project" "$url"
}

cache_status() {
    awk 'tolower($1) == "x-cache-status:" { sub(/\r$/, "", $2); print $2; exit }' "$1"
}

verify() (
    local url probe scratch status auth_error miss hit
    url=$(gateway_url)
    probe="$(date +%s)-$$-$RANDOM"
    scratch=$(mktemp -d)
    trap 'rm -rf -- "$scratch"' EXIT

    s3 s3 cp "${bucket_uri}index.html" - --only-show-errors > "$scratch/object.html"
    cmp -s src/index.html "$scratch/object.html" || die 'S3 homepage differs from src/index.html.'
    printf 'PASS  authenticated S3 download matches source\n'

    if auth_error=$(s3 --no-sign-request s3api head-bucket --bucket "$bucket" 2>&1); then
        die 'Unsigned S3 request unexpectedly succeeded.'
    fi
    if [[ "$auth_error" != *'(403)'* && "$auth_error" != *'(AccessDenied)'* ]]; then
        die "Could not confirm S3 access control: $auth_error"
    fi
    printf 'PASS  unsigned S3 request was denied\n'

    # A unique query yields a cold cache key without clearing the live cache.
    curl --noproxy '*' -fsS --max-time 10 -D "$scratch/first.headers" \
        -o "$scratch/first.html" "$url/?verify=$probe"
    curl --noproxy '*' -fsS --max-time 10 -D "$scratch/second.headers" \
        -o "$scratch/second.html" "$url/?verify=$probe"
    miss=$(cache_status "$scratch/first.headers")
    hit=$(cache_status "$scratch/second.headers")
    [[ "$miss/$hit" == MISS/HIT ]] || die "Expected MISS/HIT, got '${miss:-none}/${hit:-none}'."
    cmp -s "$scratch/object.html" "$scratch/first.html" || die 'Gateway differs from S3.'
    cmp -s "$scratch/first.html" "$scratch/second.html" || die 'Cached response differs from origin.'
    printf 'PASS  browser endpoint returns the S3 object with MISS then HIT\n'

    curl --noproxy '*' -fsS --max-time 10 -D "$scratch/css.headers" \
        -o "$scratch/styles.css" "$url/styles.css"
    grep -iq '^content-type:[[:space:]]*text/css' "$scratch/css.headers" \
        || die 'The stylesheet has an unexpected content type.'
    cmp -s src/styles.css "$scratch/styles.css" || die 'Gateway stylesheet differs from source.'

    status=$(curl --noproxy '*' -sS --max-time 10 -o /dev/null -w '%{http_code}' \
        "$url/not-found-$probe")
    [[ "$status" == 404 ]] || die "Expected 404 for an unknown object, got $status."
    printf 'PASS  stylesheet and missing-object response\n'
)

status() {
    compose ps -a
    docker network ls --filter "label=com.docker.compose.project=$project"
    docker volume ls --filter "label=com.docker.compose.project=$project"
}

require_env() {
    [[ -f "$env_file" ]] || die 'Project .env is missing. Run deploy first.'
}

usage() {
    printf 'Usage: bash scripts/resucloud.sh {images|deploy|verify|status|cleanup [--volumes]}\n'
}

[[ "$project" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die 'Invalid RESUCLOUD_PROJECT_NAME.'
action=${1:-help}
case "$action" in
    deploy|verify|cleanup) lock_project ;;
esac

case "$action" in
    help|-h|--help) usage ;;
    images)
        [[ -f "$env_file" ]] || env_file="$root_dir/.env.example"
        compose --profile tools config --images
        ;;
    deploy) deploy ;;
    verify|status)
        require_env
        "$action"
        ;;
    cleanup)
        require_env
        case "${2:-}" in
            '') compose --profile tools down ;;
            --volumes) compose --profile tools down --volumes ;;
            *) usage; exit 1 ;;
        esac
        ;;
    *) usage; exit 1 ;;
esac
