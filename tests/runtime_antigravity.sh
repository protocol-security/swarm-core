#!/bin/bash
set -euo pipefail

# Real Antigravity CLI + Docker runtime check (no credentials or live API).
# Verifies Dockerfile installs agy without Node.js, agent_settings writes
# modelProvider="gemini", and agy emits parseable stream-json on error.
# shellcheck source=_test_env.sh
source "$(dirname "${BASH_SOURCE[0]}")/_test_env.sh"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/project.sh
source "$ROOT/lib/project.sh"
if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    echo "SKIP: Docker unavailable"
    exit 0
fi

WORK=$(mktemp -d /tmp/swarm-agy-e2e.XXXXXX)
PROJECT=$(swarm_project_id "$(basename "$WORK")")
IMAGE="${PROJECT}-agent"
cleanup() {
    local img
    for img in $(docker images --format '{{.Repository}}:{{.Tag}}' \
            "${IMAGE}-keep" 2>/dev/null) "$IMAGE"; do
        docker image rm "$img" >/dev/null 2>&1 || true
    done
    rm -rf "$WORK"
}
trap cleanup EXIT

docker build --quiet -t "$IMAGE" \
    --build-arg SWARM_AGENTS=antigravity-cli "$ROOT" >/dev/null

# Verify agy is installed under user agent and Node.js was not pulled in.
VER=$(docker run --rm --entrypoint bash "$IMAGE" -c '
    set -euo pipefail
    command -v agy >/dev/null
    ! command -v node >/dev/null
    source /drivers/antigravity-cli.sh
    agent_version
')
test -n "$VER"
test "$VER" != "unknown"
printf 'PASS: agy %s installed without Node.js\n' "$VER"

# Verify agent_settings writes modelProvider="gemini" and agy fails cleanly
# on an unknown model with a stream-json error result that agent_detect_fatal
# recognizes.
FATAL=$(docker run --rm -e GEMINI_API_KEY=dummy-key \
    --entrypoint bash "$IMAGE" -c '
    set -euo pipefail
    source /drivers/antigravity-cli.sh
    agent_settings /workspace
    test "$(jq -r .modelProvider \
        "$HOME/.gemini/antigravity-cli/settings.json")" = gemini
    rc=0
    agy -p "hi" --model does-not-exist-model \
        --output-format stream-json >/tmp/out.jsonl 2>/tmp/out.jsonl.err \
        || rc=$?
    test "$rc" -ne 0
    agent_detect_fatal /tmp/out.jsonl "$rc"
')
test -n "$FATAL"
printf 'PASS: agent_settings and stream-json fatal error detection\n'
