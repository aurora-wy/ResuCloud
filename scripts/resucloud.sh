#!/usr/bin/env bash
# Deploy, verify, and clean up one project.
# Usage: bash scripts/resucloud.sh {images|deploy|verify|status|cleanup [--volumes]}
# Environment variables, all optional:
#   RESUCLOUD_PROJECT_NAME  Compose project name. It isolates containers, networks, and volumes.
#                           Default: resucloud-<current user UID>.
#   RESUCLOUD_HTTP_PORT     Host loopback port for edge A. Default: 18080.
#   RESUCLOUD_EDGE_B_PORT   Host loopback port for edge B. Default: the next port after edge A.
#   RESUCLOUD_*_IMAGE       Optional image names. The script uses only images already present locally.
# The three set flags apply to the whole script, including functions defined below.
#   -e            Exit when any command fails, so a failed step does not continue the release.
#   -u            Exit when a variable is unset, so an empty port or key is not interpolated.
#   -o pipefail   A pipeline fails when any earlier command in it fails, not only the last one.
set -euo pipefail

# The repository root is the parent of this script. Later paths stay valid regardless of the caller's directory.
root_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd -- "$root_dir"
# $UID is the user running the script. Different users on one machine get different default project names.
project=${RESUCLOUD_PROJECT_NAME:-resucloud-$UID}
# .env holds only the generated local S3 keys, mode 0600, and Git ignores it.
env_file="$root_dir/.env"
# Fixed bucket name. The Nginx origin path must use the same name.
bucket=resucloud-site
bucket_uri="s3://$bucket/"
# Local CA and the edge certificate it signs. The keys stay on this machine.
cert_dir="$root_dir/infra/certs"
ca_file="$cert_dir/ca.crt"
cert_file="$cert_dir/edge.crt"
key_file="$cert_dir/edge.key"

# Errors go to stderr. exit 1 plus set -e stops the deploy at the first failure.
die() {
    printf '%s\n' "$*" >&2
    exit 1
}

# --project-name lets several checkouts run at once.
# --env-file supplies the keys for Compose interpolation without putting them on the command line.
compose() {
    docker compose --project-name "$project" --env-file "$env_file" \
        -f "$root_dir/infra/compose.yaml" "$@"
}

lock_project() {
    # File descriptor 9 is reserved for the lock, away from the script's own standard streams.
    # flock -n fails immediately, so deploy, verify, and cleanup cannot change one project together.
    exec 9>"$root_dir/.env.$project.lock"
    flock -n 9 || die "Another command is working on $project."
}

# Start the AWS CLI on the project network. The name storage resolves only inside that network.
# --endpoint-url is the SeaweedFS S3 port, 8333, and it does not use the public network.
# --cli-connect-timeout and --cli-read-timeout make one attempt return quickly. The outer loop retries.
# -T disables a pseudo-terminal, --rm removes the container, and --no-deps does not start other services.
s3() {
    # "$@" is the AWS CLI arguments from the caller, such as s3 cp or s3api head-bucket.
    compose run --rm --no-deps -T publisher \
        --endpoint-url http://storage:8333 --cli-connect-timeout 3 --cli-read-timeout 5 "$@"
}

create_env() {
    # Keep an existing .env so a later deploy does not replace the keys already in use.
    [[ -f "$env_file" ]] && return 0

    local key secret
    # -N12 and -N24 are the random byte counts: 12 for the access key, 24 for the secret. -tx1 prints hex.
    key=$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')
    secret=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
    # umask 077 makes the new file owner-only. noclobber refuses to overwrite a file created concurrently.
    (umask 077; set -o noclobber
        printf 'RESUCLOUD_S3_ACCESS_KEY=%s\nRESUCLOUD_S3_SECRET_KEY=%s\n' "$key" "$secret" > "$env_file"
    # Another deploy may have just written the file. A non-empty file is safe to keep.
    ) || [[ -s "$env_file" ]] || die "Could not create $env_file"
}

check_images() {
    local images image
    # --profile tools includes the publisher image, which exists only during upload.
    images=$(compose --profile tools config --images)
    # An empty IFS keeps each image name on one line, including any spaces.
    while IFS= read -r image; do
        # pull_policy is never, so a missing image fails here instead of pulling halfway through deploy.
        docker image inspect "$image" >/dev/null 2>&1 \
            || die "Local image missing: $image. See README for offline import."
    done <<< "$images"
}

wait_for_storage() {
    local attempt
    # Up to 12 tries, 2 seconds apart. weed mini creates the bucket during startup, so the first head-bucket often comes too early.
    for attempt in {1..12}; do
        if s3 s3api head-bucket --bucket "$bucket" >/dev/null 2>&1; then
            return 0
        fi
        sleep 2
    done
    # One last request surfaces the SeaweedFS error instead of hiding it.
    s3 s3api head-bucket --bucket "$bucket"
}

assign_ports() {
    local edge_a edge_b
    # Edge A keeps RESUCLOUD_HTTP_PORT, so a command that sets only that variable still works.
    edge_a=${RESUCLOUD_HTTP_PORT:-18080}
    # Edge B takes the next port unless one was chosen, so the two caches can bind at once.
    edge_b=${RESUCLOUD_EDGE_B_PORT:-$((edge_a + 1))}
    # The values are placed in a 127.0.0.1:port mapping. Reject anything that is not an integer.
    [[ "$edge_a" =~ ^[0-9]+$ && "$edge_b" =~ ^[0-9]+$ ]] \
        || die 'Edge ports must be integers.'
    # 1 through 65535 is the TCP range. Port 0 would be assigned at random and is not a stable demo address.
    (( edge_a >= 1 && edge_a <= 65535 && edge_b >= 1 && edge_b <= 65535 )) \
        || die 'Edge ports must be between 1 and 65535.'
    # The same port cannot show two independent caches, and the second container would fail to bind.
    [[ "$edge_a" != "$edge_b" ]] || die 'The two edge ports must be different.'
    # Export both so Compose interpolation and a raw docker compose command see the same pair.
    export RESUCLOUD_HTTP_PORT=$edge_a
    export RESUCLOUD_EDGE_B_PORT=$edge_b
}

# Create a local CA and one edge certificate. A later deploy keeps them.
ensure_tls() {
    [[ -s "$ca_file" && -s "$cert_file" && -s "$key_file" ]] && return 0
    command -v openssl >/dev/null 2>&1 || die 'openssl is required to create the edge certificate.'
    mkdir -p "$cert_dir"
    local ca_cnf server_cnf csr
    ca_cnf=$(mktemp)
    server_cnf=$(mktemp)
    csr=$(mktemp)
    cat > "$ca_cnf" <<'EOF'
[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no
[dn]
CN = ResuCloud edge CA
[v3_ca]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
EOF
    cat > "$server_cnf" <<'EOF'
[req]
distinguished_name = dn
prompt = no
[dn]
CN = 127.0.0.1
[v3]
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = IP:127.0.0.1,DNS:localhost,DNS:resume.test
EOF
    # umask 077 keeps private keys owner-only. curl trusts ca.crt, not the leaf.
    (umask 077
        openssl req -x509 -nodes -newkey rsa:2048 -sha256 -days 825 \
            -keyout "$cert_dir/ca.key" -out "$ca_file" \
            -config "$ca_cnf" -extensions v3_ca \
        && openssl req -new -nodes -newkey rsa:2048 \
            -keyout "$key_file" -out "$csr" -config "$server_cnf" \
        && openssl x509 -req -in "$csr" -CA "$ca_file" -CAkey "$cert_dir/ca.key" \
            -CAcreateserial -out "$cert_file" -days 825 -sha256 \
            -extfile "$server_cnf" -extensions v3
    ) || die "Could not create $cert_file"
    rm -f "$ca_cnf" "$server_cnf" "$csr"
    [[ -s "$ca_file" && -s "$cert_file" && -s "$key_file" ]] || die "Could not create $cert_file"
}

# $1 is the Compose service: gateway for edge A, edge-b for edge B. 443 is the TLS port inside the container.
edge_url() {
    local endpoint
    endpoint=$(compose port "$1" 443)
    printf 'https://%s\n' "$endpoint"
}

# Trust this project's CA. --cacert rejects a certificate signed by anything else.
edge_curl() {
    curl --noproxy '*' --cacert "$ca_file" "$@"
}

# $1 is the edge URL. Wait up to 10 seconds for Nginx to accept connections.
wait_for_gateway() {
    local url=$1 attempt
    for attempt in {1..10}; do
        # --noproxy '*' keeps an ambient HTTP proxy from capturing the loopback address.
        if edge_curl -fsS --max-time 5 "$url/" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    # After the loop, try once more and leave curl's own error in the output.
    edge_curl -fsS --max-time 5 "$url/" >/dev/null
}

# Order: storage ready, test the Nginx config, upload assets, upload the homepage, then recreate both edges.
deploy() {
    # verify compares these two files byte for byte, so do not create containers when either is missing.
    [[ -f src/index.html && -f src/styles.css ]] || die 'Site files are missing from src/.'
    # The server version only confirms that the daemon accepts commands.
    docker version --format '{{.Server.Version}}' >/dev/null
    create_env
    ensure_tls
    check_images

    compose up -d storage
    wait_for_storage
    # nginx -t checks the config before the edges are recreated, so the previous cache stays offline.
    compose run --rm --no-deps -T gateway nginx -t

    # Upload styles and other assets before the homepage, so the new page does not point at missing files.
    # --exclude leaves the homepage for the next call, which sets its Content-Type.
    s3 s3 cp /site/ "$bucket_uri" --recursive --exclude 'index.html' --only-show-errors
    s3 s3api put-object --bucket "$bucket" --key index.html --body /site/index.html \
        --content-type 'text/html; charset=utf-8' --query ETag --output text

    # --force-recreate rebuilds both edges. Cache lives in each container filesystem and is dropped with it.
    # Origin data stays on the storage-data volume. --no-deps does not restart storage.
    compose up -d --no-deps --force-recreate gateway edge-b
    local url_a url_b
    url_a=$(edge_url gateway)
    url_b=$(edge_url edge-b)
    wait_for_gateway "$url_a"
    wait_for_gateway "$url_b"
    printf 'Deployed %s\n  edge-a %s/\n  edge-b %s/\n' "$project" "$url_a" "$url_b"
}

# $1 is the header file from curl -D. Print X-Cache-Status, such as MISS or HIT.
cache_status() {
    awk 'tolower($1) == "x-cache-status:" { sub(/\r$/, "", $2); print $2; exit }' "$1"
}

# $1 URL, $2 body path, $3 header path, $4 timing path. -w writes only the total seconds to stdout.
timed_get() {
    edge_curl -fsS --max-time 10 \
        -D "$3" -o "$2" -w '%{time_total}' "$1" > "$4"
}

# $1 is the seconds file written by timed_get. Print three decimal places for the verification record.
seconds() {
    awk -v value="$(cat "$1")" 'BEGIN { printf "%.3f", value }'
}

# Run in a subshell so the temp directory and its trap do not leak into the rest of the script.
# The five checks are: object matches source, unsigned access is denied, edge A is MISS then HIT,
# edge B has its own MISS then HIT, and both edges serve the stylesheet and a 404.
verify() (
    [[ -s "$ca_file" && -s "$cert_file" ]] || die "Edge certificate is missing. Run deploy first."
    local url_a url_b probe scratch status auth_error
    local a_miss a_hit b_miss b_hit
    # gateway is edge A and edge-b is edge B. The port is the one the container actually published.
    url_a=$(edge_url gateway)
    url_b=$(edge_url edge-b)
    # The query is part of the Nginx cache key. Seconds, pid, and a random value keep two runs from sharing one entry.
    probe="$(date +%s)-$$-$RANDOM"
    scratch=$(mktemp -d)
    # Remove the temp directory on EXIT, including when a comparison fails early.
    trap 'rm -rf -- "$scratch"' EXIT

    # "-" writes the object to stdout instead of leaving a file in the container.
    s3 s3 cp "${bucket_uri}index.html" - --only-show-errors > "$scratch/object.html"
    # cmp -s checks bytes only and prints nothing when they differ.
    cmp -s src/index.html "$scratch/object.html" || die 'S3 homepage differs from src/index.html.'
    printf 'PASS  authenticated S3 download matches source\n'

    # --no-sign-request omits the keys on purpose. A private bucket returns 403 or AccessDenied.
    # Success here means the anonymous request was accepted, which is a failure.
    if auth_error=$(s3 --no-sign-request s3api head-bucket --bucket "$bucket" 2>&1); then
        die 'Unsigned S3 request unexpectedly succeeded.'
    fi
    # CLI versions report the denial as (403) or (AccessDenied). Either one confirms access control.
    if [[ "$auth_error" != *'(403)'* && "$auth_error" != *'(AccessDenied)'* ]]; then
        die "Could not confirm S3 access control: $auth_error"
    fi
    printf 'PASS  unsigned S3 request was denied\n'

    # a1 and b1 are the first request for one new URL on each edge. Both must be MISS.
    # a2 and b2 are the second request on each edge and must be HIT. A is requested first, so a HIT on B would mean the caches are shared.
    timed_get "$url_a/?verify=$probe" "$scratch/a1.html" "$scratch/a1.headers" "$scratch/a1.time"
    timed_get "$url_b/?verify=$probe" "$scratch/b1.html" "$scratch/b1.headers" "$scratch/b1.time"
    timed_get "$url_a/?verify=$probe" "$scratch/a2.html" "$scratch/a2.headers" "$scratch/a2.time"
    timed_get "$url_b/?verify=$probe" "$scratch/b2.html" "$scratch/b2.headers" "$scratch/b2.time"
    # A missing header leaves the status empty, so the comparison fails instead of looking like a HIT.
    a_miss=$(cache_status "$scratch/a1.headers")
    b_miss=$(cache_status "$scratch/b1.headers")
    a_hit=$(cache_status "$scratch/a2.headers")
    b_hit=$(cache_status "$scratch/b2.headers")
    [[ "$a_miss/$a_hit" == MISS/HIT ]] \
        || die "edge-a expected MISS/HIT, got '${a_miss:-none}/${a_hit:-none}'."
    [[ "$b_miss/$b_hit" == MISS/HIT ]] \
        || die "edge-b expected its own MISS/HIT, got '${b_miss:-none}/${b_hit:-none}'."
    # The first body from an edge must be the stored object, not an error page.
    cmp -s "$scratch/object.html" "$scratch/a1.html" || die 'edge-a differs from S3.'
    # The second body must match the first, so the HIT is the response just cached.
    cmp -s "$scratch/a1.html" "$scratch/a2.html" || die 'edge-a cached response differs from origin.'
    cmp -s "$scratch/a1.html" "$scratch/b1.html" || die 'edge-b differs from edge-a.'
    cmp -s "$scratch/b1.html" "$scratch/b2.html" || die 'edge-b cached response differs from origin.'
    # Homepage Cache-Control is no-cache, so the browser does not keep a copy. The HIT is at the edge.
    grep -iq '^cache-control:[[:space:]]*no-cache' "$scratch/a1.headers" \
        || die 'The homepage is cacheable by the browser.'
    # These headers are added by the edge and are not part of the cached object.
    grep -iq '^x-content-type-options:[[:space:]]*nosniff' "$scratch/a1.headers" \
        || die 'The edge did not send X-Content-Type-Options.'
    grep -iq '^x-frame-options:[[:space:]]*DENY' "$scratch/a1.headers" \
        || die 'The edge did not send X-Frame-Options.'
    grep -iq '^server:[[:space:]]*nginx/' "$scratch/a1.headers" \
        && die 'The edge advertised its Nginx version.'
    printf 'PASS  edge-a %s MISS %ss then HIT %ss\n' \
        "$url_a" "$(seconds "$scratch/a1.time")" "$(seconds "$scratch/a2.time")"
    printf 'PASS  edge-b %s has a separate cache: MISS %ss then HIT %ss\n' \
        "$url_b" "$(seconds "$scratch/b1.time")" "$(seconds "$scratch/b2.time")"

    timed_get "$url_a/styles.css" "$scratch/a.css" "$scratch/a.css.headers" "$scratch/a.css.time"
    timed_get "$url_b/styles.css" "$scratch/b.css" "$scratch/b.css.headers" "$scratch/b.css.time"
    grep -iq '^content-type:[[:space:]]*text/css' "$scratch/a.css.headers" \
        || die 'The stylesheet has an unexpected content type.'
    # max-age=600 matches the 10-minute static-asset TTL in Nginx.
    grep -iq '^cache-control:[[:space:]]*public, max-age=600' "$scratch/a.css.headers" \
        || die 'The stylesheet is not cached as a static asset.'
    cmp -s src/styles.css "$scratch/a.css" || die 'edge-a stylesheet differs from source.'
    cmp -s "$scratch/a.css" "$scratch/b.css" || die 'edge-b stylesheet differs from edge-a.'

    # An unknown object must not be cached as 200. Both edges fetch it and return 404.
    status=$(edge_curl -sS --max-time 10 -o /dev/null -w '%{http_code}' \
        "$url_a/not-found-$probe")
    [[ "$status" == 404 ]] || die "edge-a expected 404 for an unknown object, got $status."
    status=$(edge_curl -sS --max-time 10 -o /dev/null -w '%{http_code}' \
        "$url_b/not-found-$probe")
    [[ "$status" == 404 ]] || die "edge-b expected 404 for an unknown object, got $status."
    printf 'PASS  stylesheet and missing-object response on both edges\n'
)

status() {
    # -a includes exited containers, so a failed edge is visible and not only the running ones.
    compose ps -a
    # Compose writes this label. Limit the list to the current project.
    docker network ls --filter "label=com.docker.compose.project=$project"
    docker volume ls --filter "label=com.docker.compose.project=$project"
}

# verify, status, and cleanup need the same key pair that uploaded the objects.
require_env() {
    [[ -f "$env_file" ]] || die 'Project .env is missing. Run deploy first.'
}

usage() {
    # The second argument applies only to cleanup: omit it to keep the volume, or pass --volumes to delete the objects.
    printf 'Usage: bash scripts/resucloud.sh {images|deploy|verify|status|cleanup [--volumes]}\n'
}

# The project name becomes part of container and volume names, so only lowercase, digits, underscore, and hyphen are allowed.
[[ "$project" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die 'Invalid RESUCLOUD_PROJECT_NAME.'
# No argument means help. Resolve ports before taking the lock, so a bad port does not hold the lock file.
action=${1:-help}
case "$action" in
    deploy|verify|status|cleanup|images) assign_ports ;;
esac

# Lock only commands that change the running project or depend on that checkpoint. images only reads the config.
case "$action" in
    deploy|verify|cleanup) lock_project ;;
esac

# images lists images. deploy uploads and starts. verify runs the five checks.
# status lists containers, networks, and volumes. cleanup removes containers and the network; --volumes also removes object data.
case "$action" in
    help|-h|--help) usage ;;
    images)
        # Without .env, the example file only lets Compose resolve the config and list images.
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
            # No argument: remove containers and the network, and keep the storage-data volume.
            '') compose --profile tools down ;;
            # --volumes also deletes the object data. Images and .env stay on the machine.
            --volumes) compose --profile tools down --volumes ;;
            *) usage; exit 1 ;;
        esac
        ;;
    *) usage; exit 1 ;;
esac
