#!/bin/bash
set -euo pipefail

# shellcheck source=_test_env.sh
source "$(dirname "${BASH_SOURCE[0]}")/_test_env.sh"

# Real-Docker smoke test for the fake-driver probe. No provider CLI is
# installed or invoked.
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKDIR=$(mktemp -d)
PROJECT="swarm-core-probe-$$-$(date +%s)"
IMAGE_TAG="${PROJECT}-image"
RUNTIME_DIR="$WORKDIR/runtime"
CHECKOUT="$WORKDIR/Probe Checkout"
IMAGE_ID=""

cleanup() {
    docker ps -aq --filter "label=swarm-core.project=${PROJECT}" \
        | xargs -r docker rm -f >/dev/null 2>&1 || true
    docker volume ls -q --filter "label=swarm-core.project=${PROJECT}" \
        | xargs -r docker volume rm -f >/dev/null 2>&1 || true
    docker image rm -f "$IMAGE_TAG" >/dev/null 2>&1 || true
    rm -rf "$WORKDIR"
}
trap cleanup EXIT

check() {
    local label="$1" actual="$2" expected="$3"
    if [ "$actual" != "$expected" ]; then
        printf 'FAIL: %s\n  expected: %s\n  actual:   %s\n' \
            "$label" "$expected" "$actual" >&2
        exit 1
    fi
    printf 'PASS: %s\n' "$label"
}

mkdir -p "$CHECKOUT"
env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_COUNT=2 \
    GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false \
    GIT_CONFIG_KEY_1=tag.gpgsign GIT_CONFIG_VALUE_1=false \
    git -C "$CHECKOUT" init -q -b main
env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_COUNT=2 \
    GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false \
    GIT_CONFIG_KEY_1=tag.gpgsign GIT_CONFIG_VALUE_1=false \
    git -C "$CHECKOUT" -c user.name=test -c user.email=test@example.invalid \
    commit -q --allow-empty -m init
mkdir -p "$RUNTIME_DIR"

# The Dockerfile owns the canonical driver-set label. Pi is installed only to
# prove an unprobed runtime driver remains in the exact image.
docker build --quiet --tag "$IMAGE_TAG" \
    --build-arg SWARM_AGENTS=fake,pi "$REPO_ROOT" >/dev/null
IMAGE_ID=$(docker image inspect -f '{{.Id}}' "$IMAGE_TAG")
check "Dockerfile embeds the requested driver set" \
    "$(docker image inspect -f \
        '{{ index .Config.Labels "swarm-core.drivers" }}' "$IMAGE_TAG")" fake,pi
cat > "$WORKDIR/probe-auth.json" <<'EOF'
{"access_token":"fake-secret-session"}
EOF

probe_runner() {
    local mode="$1"
    shift
    docker run --rm --pull never \
        -e SWARM_DRIVER=fake -e SWARM_MODEL=fake \
        -e "SWARM_FAKE_PROBE_MODE=${mode}" "$@" \
        --entrypoint /probe.sh "$IMAGE_ID"
}

for mode in malformed-log oversized-log oversized-log-err \
        oversized-stdout oversized-stderr; do
    rc=0
    probe_runner "$mode" > "$WORKDIR/${mode}.out" 2>/dev/null || rc=$?
    check "probe rejects ${mode}" \
        "$([ "$rc" -ne 0 ] && [ ! -s "$WORKDIR/${mode}.out" ] \
            && echo rejected || echo accepted)" rejected
done

probe_runner secret-session \
    --mount "type=bind,source=$WORKDIR/probe-auth.json,target=/home/agent/.codex/auth.json,readonly" \
    > "$WORKDIR/secret-session.json"
check "probe success masks credential-like provider sessions" \
    "$(jq -c '.provider_session_ids' "$WORKDIR/secret-session.json")" \
    '["fake-safe-session"]'

cat > "$WORKDIR/profiles.json" <<'EOF'
[
  {"driver":"fake","model":"fake-a","effort":"low","auth":"none"},
  {"driver":"fake","model":"fake-a","effort":"low","auth":"none"},
  {"driver":"pi","model":"pi-model","auth":"apikey","probe":false,
   "pi_version":"1.8.0"},
  {"driver":"fake","model":"fake-b","auth":"none"}
]
EOF

cat > "$WORKDIR/fake-only-profiles.json" <<'EOF'
[
  {"driver":"fake","model":"fake-only","auth":"none"}
]
EOF
(
    cd "$CHECKOUT"
    env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
        GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=commit.gpgsign \
        GIT_CONFIG_VALUE_0=false GIT_CONFIG_KEY_1=tag.gpgsign \
        GIT_CONFIG_VALUE_1=false SWARM_PROJECT="$PROJECT" \
        SWARM_RUNTIME_DIR="$RUNTIME_DIR" SWARM_IMAGE_ID="$IMAGE_ID" \
        "$REPO_ROOT/bin/swarm" control \
        --interface swarm-core.control/v1 probe \
        --profiles "$WORKDIR/fake-only-profiles.json"
) > "$WORKDIR/fake-only-result.json"
check "exact probe image may contain unrequested drivers" \
    "$(jq -c '[.schema,.results[0].driver,.results[0].result]' \
        "$WORKDIR/fake-only-result.json")" \
    '["swarm-core.probe/v1","fake","success"]'

before_containers=$(docker ps -aq --filter "label=swarm-core.project=${PROJECT}" \
    | wc -l | tr -d ' ')
before_volumes=$(docker volume ls -q \
    --filter "label=swarm-core.project=${PROJECT}" | wc -l | tr -d ' ')

(
    cd "$CHECKOUT"
    env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
        GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=commit.gpgsign \
        GIT_CONFIG_VALUE_0=false GIT_CONFIG_KEY_1=tag.gpgsign \
        GIT_CONFIG_VALUE_1=false SWARM_PROJECT="$PROJECT" \
        SWARM_RUNTIME_DIR="$RUNTIME_DIR" SWARM_IMAGE_ID="$IMAGE_ID" \
        "$REPO_ROOT/bin/swarm" control \
        --interface swarm-core.control/v1 probe \
        --profiles "$WORKDIR/profiles.json"
) > "$WORKDIR/result.json"

check "probe schema and immutable image id" \
    "$(jq -c '[.schema,.image_id]' "$WORKDIR/result.json")" \
    "[\"swarm-core.probe/v1\",\"$IMAGE_ID\"]"
check "duplicate profiles are removed in first-seen order" \
    "$(jq -c '[.results[] | [.driver,.model,.effort,.access_program,.result]]' \
        "$WORKDIR/result.json")" \
    '[["fake","fake-a","low",null,"success"],["pi","pi-model",null,null,"not_probed"],["fake","fake-b",null,null,"success"]]'
check "unprobed drivers stay in the image without a provider invocation" \
    "$(jq -c '.results[1]' "$WORKDIR/result.json")" \
    '{"result":"not_probed","driver":"pi","model":"pi-model","effort":null,"access_program":null,"cli_version":"not-probed","provider_session_ids":[],"failure":null}'
check "provider session ids retain result order" \
    "$(jq -c '[.results[].provider_session_ids]' "$WORKDIR/result.json")" \
    '[["fake-01"],[],["fake-01"]]'
check "non-failures have no failure object" \
    "$(jq -r '[.results[] | select(.result != "failure") | .failure == null] | all' \
        "$WORKDIR/result.json")" true
(
    cd "$CHECKOUT"
    env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
        GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=commit.gpgsign \
        GIT_CONFIG_VALUE_0=false GIT_CONFIG_KEY_1=tag.gpgsign \
        GIT_CONFIG_VALUE_1=false SWARM_RUNTIME_DIR="$RUNTIME_DIR" \
        "$REPO_ROOT/bin/swarm" control \
        --interface swarm-core.control/v1 probe \
        --profiles "$WORKDIR/profiles.json"
) > "$WORKDIR/iid-result.json"
check "probe build captures a validated immutable iid" \
    "$(jq -r '.image_id | test("^sha256:[0-9a-f]{64}$")' \
        "$WORKDIR/iid-result.json")" true
_probe_built_image=$(jq -r .image_id "$WORKDIR/iid-result.json")
_probe_pi_version=$(docker run --rm --pull never \
    --entrypoint pi "$_probe_built_image" --version)
check "probe build uses the pinned Pi version" \
    "$([[ "$_probe_pi_version" == *"1.8.0"* ]] && echo true || echo false)" \
    true
_probe_lifecycle_tag=probe-checkout-agent
check "normalized project probe does not mutate its lifecycle image tag" \
    "$(docker image inspect "$_probe_lifecycle_tag" >/dev/null 2>&1 \
        && echo present || echo absent)" absent
cat > "$WORKDIR/failure.jsonl" <<'EOF'
{"schema":"swarm-core.provider-failure/v1","source":"provider_error","message":"account unavailable [MASKED]","http_status":403,"provider_code":"account_budget","provider_session_ids":["fake-failed-01"],"identifiers":[{"key":"request_id","path":"$.error.request_id","source":"event","omitted":"credential_like"}]}
EOF
probe_runner empty-failure \
    --mount "type=bind,source=$WORKDIR/failure.jsonl,target=/tmp/failure.jsonl,readonly" \
    -e SWARM_FAKE_PROVIDER_FAILURE_FILE=/tmp/failure.jsonl \
    > "$WORKDIR/empty-failure.json"
check "stderr-only failure does not require a nonempty JSONL log" \
    "$(jq -r '.result' "$WORKDIR/empty-failure.json")" failure
cat > "$WORKDIR/failure-profile.json" <<'EOF'
[{"driver":"fake","model":"fake-failure","auth":"none"},
 {"driver":"pi","model":"pi-model","auth":"apikey","probe":false}]
EOF
(
    cd "$CHECKOUT"
    env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
        GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=commit.gpgsign \
        GIT_CONFIG_VALUE_0=false GIT_CONFIG_KEY_1=tag.gpgsign \
        GIT_CONFIG_VALUE_1=false SWARM_PROJECT="$PROJECT" \
        SWARM_RUNTIME_DIR="$RUNTIME_DIR" SWARM_IMAGE_ID="$IMAGE_ID" \
        SWARM_FAKE_PROVIDER_FAILURE_FILE="$WORKDIR/failure.jsonl" \
        "$REPO_ROOT/bin/swarm" control \
        --interface swarm-core.control/v1 probe \
        --profiles "$WORKDIR/failure-profile.json"
) > "$WORKDIR/failure-result.json"
check "fake terminal failure returns one bounded Task 1 object" \
    "$(jq -c '[.results[0].result,.results[0].provider_session_ids,
        .results[0].failure.schema,.results[0].failure.message,
        .results[0].failure.identifiers]' "$WORKDIR/failure-result.json")" \
    '["failure",["fake-failed-01"],"swarm-core.provider-failure/v1","account unavailable [MASKED]",[{"key":"request_id","path":"$.error.request_id","source":"event","omitted":"credential_like"}]]'
check "probe creates no engagement state" \
    "$([ ! -e "$RUNTIME_DIR/state.json" ] && echo none || echo present)" none
check "probe creates no target mirror or workspace mount" \
    "$(find "$RUNTIME_DIR" -mindepth 1 \
        \( -name 'upstream.git' -o -name 'target*' -o -name 'workspace*' \) \
        -print 2>/dev/null | wc -l | tr -d ' ')" 0
check "probe leaves no agent container" \
    "$(docker ps -aq --filter "label=swarm-core.project=${PROJECT}" \
        | wc -l | tr -d ' ')" "$before_containers"
check "probe leaves no workspace volume" \
    "$(docker volume ls -q --filter "label=swarm-core.project=${PROJECT}" \
        | wc -l | tr -d ' ')" "$before_volumes"
