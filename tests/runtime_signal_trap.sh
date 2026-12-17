#!/bin/bash
# shellcheck disable=SC2034
set -uo pipefail

# shellcheck source=_test_env.sh
source "$(dirname "${BASH_SOURCE[0]}")/_test_env.sh"

# tests/runtime_signal_trap.sh
#
# Drive the harness's emergency-push paths under real Docker.
# The structural assertions in tests/test_session_end_push.sh §6
# and §7 pin the shape of `_session_end_push`, `_run_agent_session`,
# `_on_signal`, and the TERM/INT trap installation, but cannot
# prove the trap actually fires under a real container's signal
# delivery semantics.  This test runs the harness in a real
# container, drives each abnormal-exit path that previously lost
# commits, and asserts the commit lands on origin/agent-work.
#
# Scenarios:
#   3.  Mid-session SIGTERM -> exit 143, commit lands.
#   3b. Terminal evidence interrupted by SIGTERM is persisted.
#   3c. SIGTERM during retry backoff does not duplicate evidence.
#   3f. SIGTERM when a retry starts cannot reuse its prior usage.
#   3g. SIGTERM while retry state is unpublished adds no phantom evidence.
#   3d. Restarted workspace advances the persisted session sequence.
#   3e. Malformed evidence cannot prevent the emergency push.
#   4.  Mid-session SIGINT  -> exit 130, commit lands.
#   5.  Fatal-error session -> exit 1,   commit lands.
#   6.  cmd_stop banner reads the active SWARM_STOP_TIMEOUT.
#
# Requires Docker.  No API key needed -- a synthetic
# test-committer driver mounts in via `-v` and bypasses every
# real agent CLI.  Wall-clock: ~60 s after the image is cached.

TESTS_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$TESTS_DIR/.." && pwd)"
LAUNCH_SH="${REPO_ROOT}/bin/swarm"

# Docker-gated: skip cleanly when the host has no daemon (CI lanes
# that only run --unit, dev laptops without Docker, etc.).
if ! command -v docker >/dev/null 2>&1; then
    echo "SKIP: docker not found"
    exit 0
fi
if ! docker info >/dev/null 2>&1; then
    echo "SKIP: docker daemon not running"
    exit 0
fi

IMAGE_TAG="swarm-core-runtime-test"
WORKDIR=$(mktemp -d /tmp/swarm-core-runtime-XXXXXX)
NAMES=(
    swarm-core-runtime-test-1
    swarm-core-runtime-test-2
    swarm-core-runtime-test-3
    swarm-core-runtime-test-4
    swarm-core-runtime-test-5
    swarm-core-runtime-test-6
    swarm-core-runtime-test-7
    swarm-core-runtime-test-8
    swarm-core-runtime-test-9
    swarm-core-runtime-test-10
    swarm-core-runtime-test-11
    swarm-core-runtime-test-12
)

cleanup() {
    docker rm -f "${NAMES[@]}" 2>/dev/null >/dev/null || true
    # The agents wrote into upstream.git as the container's user, whose
    # files rm cannot always delete on native Linux.  Remove them as
    # root with the test image, which needs no pull.
    docker run --rm --user 0 --entrypoint rm \
        -v "$WORKDIR:/workdir" "$IMAGE_TAG" -rf /workdir/upstream.git \
        >/dev/null 2>&1 || true
    rm -rf "$WORKDIR"
}
trap cleanup EXIT

PASS=0
FAIL=0

check() {
    local label="$1" actual="$2" expected="$3"
    if [ "$actual" = "$expected" ]; then
        echo "    PASS: ${label}  (${actual})"
        PASS=$((PASS + 1))
    else
        echo "    FAIL: ${label}  expected=${expected} got=${actual}"
        FAIL=$((FAIL + 1))
    fi
}

check_contains() {
    local label="$1" haystack="$2" needle="$3"
    if grep -qF -- "$needle" <<< "$haystack"; then
        echo "    PASS: ${label}"
        PASS=$((PASS + 1))
    else
        echo "    FAIL: ${label}  missing '${needle}'"
        printf '%s\n' "$haystack" | tail -8 | sed 's/^/          /'
        FAIL=$((FAIL + 1))
    fi
}

# Build the test image (cached after first run).  SWARM_AGENTS=fake
# skips the claude-code / codex / antigravity CLI install layers since
# the synthetic driver below replaces every real agent.
echo "--- Building ${IMAGE_TAG} (fake driver only) ---"
docker build --quiet --tag "$IMAGE_TAG" \
    --build-arg SWARM_AGENTS=fake "$REPO_ROOT" >/dev/null

# Seed a bare repo on the host that each container will mount as
# /upstream.  The container's harness clones from /upstream into
# /workspace, runs a session, and pushes back.
git init -q --bare --initial-branch=agent-work "$WORKDIR/upstream.git"
git clone -q "$WORKDIR/upstream.git" "$WORKDIR/seed"
(
    cd "$WORKDIR/seed" || exit 1
    git config user.email t@t
    git config user.name t
    git config commit.gpgsign false
    mkdir -p prompts
    echo "test prompt for runtime check" > prompts/test.md
    git add prompts/test.md
    git commit -qm seed
    git push -q origin agent-work
)
rm -rf "$WORKDIR/seed"
# The agent user pushes back here.  On native Linux its UID may differ
# from the host user's, so share the repo as create_bare_repo does.
git -C "$WORKDIR/upstream.git" config core.sharedRepository world
chmod -R a+rwX "$WORKDIR/upstream.git"

# Synthetic driver mounted at /drivers/test-committer.sh.  agent_run
# commits a file in /workspace, then sleeps for signal scenarios,
# or returns non-zero for the fatal and retry-backoff scenarios.
# TC_TAG marks each scenario's commit so we can grep for it on
# origin/agent-work afterwards.
cat > "$WORKDIR/test-committer.sh" <<'DRIVER'
#!/bin/bash
# shellcheck disable=SC2034
agent_default_model() { echo "test-committer"; }
agent_name()    { echo "Test Committer"; }
agent_cmd()     { echo "test-committer"; }
agent_version() { echo "0.0.0-test"; }
agent_run() {
    local model="$1" prompt_text="$2" logfile="$3"
    cd /workspace || return 1
    local tag="${TC_TAG:-tc-$$-$RANDOM}"
    local run_index=1
    if [ "${TC_RETRY_START_RACE:-0}" = "1" ]; then
        if [ -f /workspace/agent_logs/test-run-index ]; then
            run_index=$(cat /workspace/agent_logs/test-run-index)
            run_index=$((run_index + 1))
        fi
        printf '%s\n' "$run_index" \
            > /workspace/agent_logs/test-run-index
    fi
    echo "$(date -u +%s) ${tag}" >> committed-by-fake.txt
    git -c commit.gpgsign=false add committed-by-fake.txt
    git -c commit.gpgsign=false -c core.hooksPath=/dev/null \
        commit -qm "test commit [${tag}]" >/dev/null 2>&1
    if [ "${TC_RETRY_START_RACE:-0}" = "1" ] \
            && [ "$run_index" -eq 2 ]; then
        : > /workspace/agent_logs/retry-start-blocked
        sleep 600
    fi
    if [ "${TC_PROVIDER_FATAL:-0}" = "1" ]; then
        {
            printf '{"type":"system","subtype":"init","session_id":"tc","model":"%s"}\n' "$model"
            printf '%s\n' '{"type":"turn.failed","error":{"message":"provider terminal failure","http_status":503,"provider_code":"overloaded"},"prompt":"PROHIBITED_PROMPT","raw_event":{"prompt":"PROHIBITED_RAW"}}'
        } | tee "$logfile" >/dev/null
    else
        {
            printf '{"type":"thread.started","thread_id":"tc"}\n'
            if [ "${TC_NO_USAGE:-0}" != "1" ]; then
                printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":120,"cached_input_tokens":40,"output_tokens":30}}'
            fi
        } | tee "$logfile" >/dev/null
    fi
    if [ "${TC_RETRY_START_RACE:-0}" = "1" ] \
            && [ "$run_index" -eq 1 ]; then
        return 42
    fi
    if [ "${TC_FATAL:-0}" = "1" ]; then
        return 42
    fi
    sleep 600
}
agent_settings() { :; }
agent_detect_fatal() {
    local logfile="$1" exit_code="$2"
    if { [ "${TC_FATAL:-0}" = "1" ] \
            || [ "${TC_RETRY_START_RACE:-0}" = "1" ]; } \
            && [ "$exit_code" -ne 0 ]; then
        echo "test-committer: simulated fatal"
    fi
}
agent_failure_evidence() {
    local logfile="$1" exit_code="${2:-0}"
    [ "$exit_code" -ne 0 ] || return
    jq -c '
        select(.type == "turn.failed")
        | {
            schema: "swarm-core.provider-failure/v1",
            source: .type,
            message: .error.message,
            http_status: .error.http_status,
            provider_code: .error.provider_code,
            provider_session_ids: [],
            identifiers: []
        }
    ' "$logfile" | tail -1
}
agent_is_retriable() {
    if [ "${TC_RETRIABLE:-0}" = "1" ] \
            || [ "${TC_RETRY_START_RACE:-0}" = "1" ]; then
        echo transient
    fi
}
agent_extract_stats() {
    local logfile="$1"
    jq -rs '
        ([.[] | select(.type == "turn.completed") | .usage] | last) as $u
        | [0, ($u.input_tokens // 0), ($u.output_tokens // 0),
           ($u.cached_input_tokens // 0), 0, 0, 0,
           ([.[] | select(.type == "turn.completed")] | length)]
        | @tsv
    ' "$logfile"
}
agent_activity_jq() { echo 'fromjson? // empty | empty'; }
agent_docker_env() { :; }
agent_docker_auth() { printf -- '-e\nSWARM_AUTH_MODE=\n'; }
agent_install_cmd() { :; }
DRIVER

cat > "$WORKDIR/slow-setup.sh" <<'SETUP'
#!/bin/bash
touch /workspace/setup-started
sleep 600
SETUP
chmod +x "$WORKDIR/slow-setup.sh"
chmod +x "$WORKDIR/test-committer.sh"

start_container() {
    local name="$1"
    shift
    docker run -d --name "$name" \
        -v "$WORKDIR/upstream.git:/upstream:rw" \
        -v "$WORKDIR/test-committer.sh:/drivers/test-committer.sh:ro" \
        -e SWARM_DRIVER=test-committer \
        -e SWARM_MODEL=test-committer \
        -e SWARM_PROMPT=prompts/test.md \
        -e AGENT_ID=1 \
        -e GIT_USER_NAME=tc \
        -e GIT_USER_EMAIL=tc@tc \
        -e INJECT_GIT_RULES=false \
        "$@" \
        "$IMAGE_TAG" >/dev/null
}

wait_for_session() {
    local name="$1" timeout="${2:-30}"
    local i logs
    for i in $(seq 1 "$timeout"); do
        if logs=$(docker logs "$name" 2>&1) &&
            grep -q "session start at=" <<< "$logs"; then
            return 0
        fi
        sleep 1
    done
    echo "    timed out waiting for 'session start' in ${name}"
    docker logs "$name" 2>&1 | tail -15 | sed 's/^/      /'
    return 1
}

wait_for_setup() {
    local name="$1" timeout="${2:-30}"
    local i
    for i in $(seq 1 "$timeout"); do
        if docker exec "$name" test -e /workspace/setup-started \
                >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    echo "    timed out waiting for workspace setup in ${name}"
    return 1
}

wait_for_test_commit() {
    local name="$1" tag="$2" timeout="${3:-30}"
    local i subject
    for i in $(seq 1 "$timeout"); do
        subject=$(docker exec "$name" \
            git -C /workspace log -1 --format='%s' 2>/dev/null || true)
        if [ "$subject" = "test commit [${tag}]" ]; then
            return 0
        fi
        sleep 1
    done
    echo "    timed out waiting for test commit [${tag}] in ${name}"
    docker logs "$name" 2>&1 | tail -15 | sed 's/^/      /'
    return 1
}
wait_for_local_commit_count() {
    local name="$1" tag="$2" expected="$3" timeout="${4:-30}"
    local i count
    for i in $(seq 1 "$timeout"); do
        count=$(docker exec "$name" git -C /workspace log --format='%s' \
            2>/dev/null | grep -cF -- "test commit [${tag}]" || true)
        if [ "$count" = "$expected" ]; then
            return 0
        fi
        sleep 1
    done
    echo "    timed out waiting for ${expected} local commits [${tag}] in ${name}"
    return 1
}

wait_for_new_session() {
    local name="$1" previous="$2" timeout="${3:-30}"
    local i logs count
    for i in $(seq 1 "$timeout"); do
        logs=$(docker logs "$name" 2>&1 || true)
        count=$(grep -cF "session start at=" <<< "$logs" || true)
        if [ "$count" -gt "$previous" ]; then
            return 0
        fi
        sleep 1
    done
    echo "    timed out waiting for a new session in ${name}"
    return 1
}


wait_for_terminal_event() {
    local name="$1" timeout="${2:-30}"
    local i
    for i in $(seq 1 "$timeout"); do
        if docker exec "$name" sh -c \
            'grep -qF "\"type\":\"turn.failed\"" /workspace/agent_logs/agent_*.log' \
            >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    echo "    timed out waiting for terminal provider event in ${name}"
    return 1
}


wait_for_provider_row() {
    local name="$1" exit_code="$2" timeout="${3:-30}"
    local i
    for i in $(seq 1 "$timeout"); do
        if docker exec "$name" jq -e \
            --argjson exit_code "$exit_code" '
                select(.session_sequence == 1
                    and .retry_index == 0
                    and .cli_exit_code == $exit_code)
            ' /workspace/agent_logs/provider_failures_1.jsonl \
            >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    echo "    timed out waiting for provider row in ${name}"
    return 1
}

wait_for_retry_backoff() {
    local name="$1" timeout="${2:-30}"
    local i
    for i in $(seq 1 "$timeout"); do
        if docker exec "$name" \
            test -s /workspace/agent_logs/retry_agent_1 \
            >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    echo "    timed out waiting for retry backoff in ${name}"
    return 1
}

wait_for_retry_start_block() {
    local name="$1" timeout="${2:-60}"
    local i
    for i in $(seq 1 "$timeout"); do
        if docker exec "$name" \
            test -e /workspace/agent_logs/retry-start-blocked \
            >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    echo "    timed out waiting for blocked retry start in ${name}"
    return 1
}

replace_retry_log_with_fifo() {
    local name="$1"
    docker exec "$name" sh -c '
        set -- /workspace/agent_logs/agent_1_*.log
        [ "$#" -eq 1 ] && [ -f "$1" ] || exit 1
        rm -f "$1" && mkfifo "$1"
    '
}

wait_for_fifo_open_block() {
    local name="$1" timeout="${2:-45}"
    local i state
    for i in $(seq 1 "$timeout"); do
        state=$(docker exec "$name" cat /proc/1/wchan 2>/dev/null || true)
        if [ "$state" = "wait_for_partner" ]; then
            return 0
        fi
        sleep 1
    done
    echo "    timed out waiting for retry logfile open in ${name}"
    return 1
}

await_exit() {
    local name="$1" timeout="${2:-90}"
    local i status
    for i in $(seq 1 "$timeout"); do
        status=$(docker inspect --format '{{.State.Status}}' \
            "$name" 2>/dev/null || true)
        if [ "$status" = "exited" ]; then
            docker inspect --format '{{.State.ExitCode}}' "$name"
            return 0
        fi
        sleep 1
    done
    echo "    timed out waiting for ${name} to exit"
    return 1
}

count_landed() {
    local tag="$1"
    git -C "$WORKDIR/upstream.git" log --oneline agent-work \
        2>/dev/null | grep -cF -- "[$tag]" || true
}

count_provider_rows() {
    local name="$1"
    local copy="$WORKDIR/${name}-provider-failures.jsonl"
    rm -f "$copy"
    docker cp \
        "${name}:/workspace/agent_logs/provider_failures_1.jsonl" \
        "$copy" >/dev/null 2>&1 || true
    if [ -f "$copy" ]; then
        wc -l < "$copy" | tr -d ' '
    else
        echo 0
    fi
}

stats_rows_file() {
    local name="$1"
    local copy="$WORKDIR/${name}-stats.tsv"
    rm -f "$copy"
    docker cp "${name}:/workspace/agent_logs/stats_agent_1.tsv" \
        "$copy" >/dev/null 2>&1 || true
    printf '%s\n' "$copy"
}

stats_row_count() {
    local file
    file=$(stats_rows_file "$1")
    if [ -f "$file" ]; then
        wc -l < "$file" | tr -d ' '
    else
        echo 0
    fi
}

stats_projection() {
    local file
    file=$(stats_rows_file "$1")
    awk -F'\t' '{print $3 "," $4 "," $5 "," $9 "," $10}' "$file" \
        2>/dev/null || true
}

provider_rows_file() {
    printf '%s/%s-provider-failures.jsonl\n' "$WORKDIR" "$1"
}

echo
echo "=== Item 2: SIGTERM during setup leaves complete empty evidence ==="
start_container "${NAMES[11]}" \
    -v "$WORKDIR/slow-setup.sh:/slow-setup.sh:ro" \
    -e SWARM_SETUP=/slow-setup.sh
wait_for_setup "${NAMES[11]}" || exit 1
docker stop -t 1 "${NAMES[11]}" >/dev/null
await_exit "${NAMES[11]}" >/dev/null
STATE_2="$WORKDIR/setup-provider-state"
docker cp \
    "${NAMES[11]}:/workspace/agent_logs/provider_failures_1.state" \
    "$STATE_2" >/dev/null 2>&1 || true
check "setup stop retains a complete empty provider stream" \
    "$(cat "$STATE_2" 2>/dev/null || echo missing)" "clean"

echo
echo "=== Item 3: SIGTERM mid-session ==="
start_container "${NAMES[0]}" -e TC_TAG=sigterm-tag
wait_for_test_commit "${NAMES[0]}" sigterm-tag || exit 1
echo "  sending docker stop -t 60..."
docker stop -t 60 "${NAMES[0]}" >/dev/null
EXIT_3=$(await_exit "${NAMES[0]}")
LOGS_3=$(docker logs "${NAMES[0]}" 2>&1)
check          "exit code"                      "$EXIT_3" "143"
check_contains "log: received SIGTERM"          "$LOGS_3" "received SIGTERM"
check_contains "log: attempting emergency push" "$LOGS_3" "attempting emergency push"
check_contains "log: emergency shutdown complete" \
    "$LOGS_3" "emergency shutdown complete"
check          "commit landed on agent-work"    "$(count_landed sigterm-tag)" "1"
echo
check          "signal without terminal provider event adds no row" \
    "$(count_provider_rows "${NAMES[0]}")" "0"
check "SIGTERM after turn.completed writes exactly one stats row" \
    "$(stats_row_count "${NAMES[0]}")" "1"
check "SIGTERM preserves partial tokens and marks the row cut short" \
    "$(stats_projection "${NAMES[0]}")" "120,30,40,1,1"
echo

echo "=== Item 3a: SIGTERM before usage records zero usage ==="
start_container "${NAMES[7]}" -e TC_TAG=pre-usage-sigterm-tag \
    -e TC_NO_USAGE=1
wait_for_test_commit "${NAMES[7]}" pre-usage-sigterm-tag || exit 1
docker stop -t 60 "${NAMES[7]}" >/dev/null
EXIT_3A=$(await_exit "${NAMES[7]}")
check "exit code" "$EXIT_3A" "143"
check "SIGTERM before usage writes exactly one stats row" \
    "$(stats_row_count "${NAMES[7]}")" "1"
check "SIGTERM before usage records zero tokens and cut_short=1" \
    "$(stats_projection "${NAMES[7]}")" "0,0,0,0,1"
check "pre-usage in-flight commit landed on agent-work" \
    "$(count_landed pre-usage-sigterm-tag)" "1"
echo
echo

echo "=== Item 3b: SIGTERM retains an in-flight terminal provider event ==="
start_container "${NAMES[3]}" -e TC_TAG=provider-fatal-tag \
    -e TC_PROVIDER_FATAL=1
wait_for_test_commit "${NAMES[3]}" provider-fatal-tag || exit 1
wait_for_terminal_event "${NAMES[3]}" || exit 1
echo "  sending docker stop -t 60..."
docker stop -t 60 "${NAMES[3]}" >/dev/null
EXIT_3B=$(await_exit "${NAMES[3]}")
LOGS_3B=$(docker logs "${NAMES[3]}" 2>&1)
check          "exit code" "$EXIT_3B" "143"
check_contains "log: received SIGTERM" "$LOGS_3B" "received SIGTERM"
check_contains "log: attempting emergency push" \
    "$LOGS_3B" "attempting emergency push"
check          "terminal provider event persisted before shutdown" \
    "$(count_provider_rows "${NAMES[3]}")" "1"
ROWS_3B=$(provider_rows_file "${NAMES[3]}")
check "provider row has null retry hint and excludes raw input" \
    "$(jq -sc '
        length == 1
        and (.[0] | .schema == "swarm-core.provider-failure/v1"
            and .agent == "1"
            and .session_sequence == 1
            and .retry_index == 0
            and .driver == "test-committer"
            and .model == "test-committer"
            and .cli_exit_code == 143
            and .retry_hint == null
            and (.observed_at | type == "string" and length > 0)
            and (has("prompt") | not)
            and (has("raw_event") | not))
    ' "$ROWS_3B" 2>/dev/null || echo false)" "true"
check "in-flight commit landed on agent-work" \
    "$(count_landed provider-fatal-tag)" "1"
echo

echo
echo "=== Item 3h: SIGKILL after terminal event leaves evidence pending ==="
start_container "${NAMES[10]}" -e TC_TAG=provider-sigkill-tag \
    -e TC_PROVIDER_FATAL=1
wait_for_terminal_event "${NAMES[10]}" || exit 1
docker kill --signal=KILL "${NAMES[10]}" >/dev/null
EXIT_3H=$(await_exit "${NAMES[10]}")
STATE_3H="$WORKDIR/provider-sigkill.state"
docker cp \
    "${NAMES[10]}:/workspace/agent_logs/provider_failures_1.state" \
    "$STATE_3H" >/dev/null
check "SIGKILL window exits 137" "$EXIT_3H" "137"
check "SIGKILL window remains export-visible pending" \
    "$(cat "$STATE_3H")" "pending"
check "SIGKILL window has no falsely complete evidence row" \
    "$(count_provider_rows "${NAMES[10]}")" "0"
echo

echo "=== Item 3c: SIGTERM during retry backoff preserves one row ==="
start_container "${NAMES[4]}" \
    -e TC_TAG=retry-backoff-sigterm-tag \
    -e TC_PROVIDER_FATAL=1 \
    -e TC_FATAL=1 \
    -e TC_RETRIABLE=1 \
    -e MAX_RETRY_WAIT=300
wait_for_provider_row "${NAMES[4]}" 42 || exit 1
wait_for_retry_backoff "${NAMES[4]}" || exit 1
echo "  sending docker stop -t 60..."
docker stop -t 60 "${NAMES[4]}" >/dev/null
EXIT_3C=$(await_exit "${NAMES[4]}")
LOGS_3C=$(docker logs "${NAMES[4]}" 2>&1)
check          "exit code" "$EXIT_3C" "143"
check_contains "log: received SIGTERM" "$LOGS_3C" "received SIGTERM"
check          "retry backoff retains exactly one provider row" \
    "$(count_provider_rows "${NAMES[4]}")" "1"
ROWS_3C=$(provider_rows_file "${NAMES[4]}")
check "original CLI exit code remains and no signal row is added" \
    "$(jq -sc '
        length == 1
        and (.[0] | .session_sequence == 1
            and .retry_index == 0
            and .cli_exit_code == 42
            and .retry_hint == "transient")
        and ([.[] | select(.cli_exit_code == 143)] | length) == 0
    ' "$ROWS_3C" 2>/dev/null || echo false)" "true"
check "in-flight retry-backoff commit landed on agent-work" \
    "$(count_landed retry-backoff-sigterm-tag)" "1"
check "signal after retry stats recording does not duplicate its row" \
    "$(stats_row_count "${NAMES[4]}")" "1"
check "retry completed before the signal remains cut_short=0" \
    "$(stats_projection "${NAMES[4]}")" "0,0,0,0,0"

echo "=== Item 3f: SIGTERM when retry starts before output ==="
start_container "${NAMES[8]}" \
    -e TC_TAG=retry-start-sigterm-tag \
    -e TC_RETRY_START_RACE=1 \
    -e MAX_RETRY_WAIT=60
wait_for_retry_start_block "${NAMES[8]}" || exit 1
docker stop -t 60 "${NAMES[8]}" >/dev/null
EXIT_3F=$(await_exit "${NAMES[8]}")
check "exit code" "$EXIT_3F" "143"
check "completed attempt and interrupted retry write two stats rows" \
    "$(stats_row_count "${NAMES[8]}")" "2"
check "interrupted retry cannot inherit prior usage" \
    "$(stats_projection "${NAMES[8]}")" \
    $'120,30,40,1,0\n0,0,0,0,1'
check "both retry-race commits landed on agent-work" \
    "$(count_landed retry-start-sigterm-tag)" "2"
echo

echo "=== Item 3g: SIGTERM while retry state is unpublished ==="
start_container "${NAMES[9]}" \
    -e TC_TAG=retry-unpublished-sigterm-tag \
    -e TC_PROVIDER_FATAL=1 \
    -e TC_FATAL=1 \
    -e TC_RETRIABLE=1 \
    -e MAX_RETRY_WAIT=60
wait_for_provider_row "${NAMES[9]}" 42 || exit 1
wait_for_retry_backoff "${NAMES[9]}" || exit 1
replace_retry_log_with_fifo "${NAMES[9]}" || exit 1
wait_for_fifo_open_block "${NAMES[9]}" || exit 1
docker stop -t 60 "${NAMES[9]}" >/dev/null
EXIT_3G=$(await_exit "${NAMES[9]}")
check "exit code" "$EXIT_3G" "143"
check "unstarted retry adds no phantom provider row" \
    "$(count_provider_rows "${NAMES[9]}")" "1"
check "unstarted retry adds no phantom stats row" \
    "$(stats_row_count "${NAMES[9]}")" "1"
check "completed attempt stays non-cut-short" \
    "$(stats_projection "${NAMES[9]}")" "0,0,0,0,0"
check "pre-retry commit landed on agent-work" \
    "$(count_landed retry-unpublished-sigterm-tag)" "1"
echo
echo
echo
echo "=== Item 3d: SIGTERM evidence sequence survives container restart ==="
start_container "${NAMES[5]}" \
    -e TC_TAG=restart-durability-tag \
    -e TC_PROVIDER_FATAL=1
wait_for_test_commit "${NAMES[5]}" restart-durability-tag || exit 1
wait_for_terminal_event "${NAMES[5]}" || exit 1
docker stop -t 60 "${NAMES[5]}" >/dev/null
await_exit "${NAMES[5]}" >/dev/null
check "first terminal session persisted one provider row" \
    "$(count_provider_rows "${NAMES[5]}")" "1"
check "first restarted-session commit landed on agent-work" \
    "$(count_landed restart-durability-tag)" "1"
FIRST_SESSION_COUNT=$(docker logs "${NAMES[5]}" 2>&1 \
    | grep -cF "session start at=" || true)
docker restart "${NAMES[5]}" >/dev/null
wait_for_new_session "${NAMES[5]}" "$FIRST_SESSION_COUNT" || exit 1
wait_for_local_commit_count "${NAMES[5]}" restart-durability-tag 2 || exit 1
wait_for_terminal_event "${NAMES[5]}" || exit 1
docker stop -t 60 "${NAMES[5]}" >/dev/null
EXIT_3D=$(await_exit "${NAMES[5]}")
check "exit code after restarted session" "$EXIT_3D" "143"
check "restarted session persisted exactly two provider rows" \
    "$(count_provider_rows "${NAMES[5]}")" "2"
ROWS_3D=$(provider_rows_file "${NAMES[5]}")
check "provider rows use durable session sequences and initial retry index" \
    "$(jq -sc '
        length == 2
        and ([.[].session_sequence] == [1, 2])
        and all(.[]; .retry_index == 0)
    ' "$ROWS_3D" 2>/dev/null || echo false)" "true"
check "both restarted-session commits landed on agent-work" \
    "$(count_landed restart-durability-tag)" "2"
echo

echo "=== Item 3e: malformed evidence cannot suppress emergency push ==="
start_container "${NAMES[6]}" \
    -e TC_TAG=malformed-evidence-tag \
    -e TC_PROVIDER_FATAL=1
wait_for_test_commit "${NAMES[6]}" malformed-evidence-tag || exit 1
wait_for_terminal_event "${NAMES[6]}" || exit 1
MALFORMED_EVIDENCE='{"schema":"swarm-core.provider-failure/v1"'
docker exec "${NAMES[6]}" sh -c \
    'printf "%s\n" "$1" > /workspace/agent_logs/provider_failures_1.jsonl' \
    sh "$MALFORMED_EVIDENCE"
docker stop -t 60 "${NAMES[6]}" >/dev/null
EXIT_3E=$(await_exit "${NAMES[6]}")
LOGS_3E=$(docker logs "${NAMES[6]}" 2>&1)
check "exit code with malformed evidence" "$EXIT_3E" "143"
check_contains "log: malformed evidence persistence error" \
    "$LOGS_3E" "failed to persist provider failure evidence"
check "emergency commit lands despite malformed evidence" \
    "$(count_landed malformed-evidence-tag)" "1"
count_provider_rows "${NAMES[6]}" >/dev/null
ROWS_3E=$(provider_rows_file "${NAMES[6]}")
check "malformed evidence remains available for unsafe export" \
    "$(cat "$ROWS_3E" 2>/dev/null || true)" "$MALFORMED_EVIDENCE"
echo


echo "=== Item 4: SIGINT mid-session ==="
start_container "${NAMES[1]}" -e TC_TAG=sigint-tag
wait_for_test_commit "${NAMES[1]}" sigint-tag || exit 1
echo "  sending docker kill --signal=SIGINT..."
docker kill --signal=SIGINT "${NAMES[1]}" >/dev/null
EXIT_4=$(await_exit "${NAMES[1]}")
LOGS_4=$(docker logs "${NAMES[1]}" 2>&1)
check          "exit code"                      "$EXIT_4" "130"
check_contains "log: received SIGINT"           "$LOGS_4" "received SIGINT"
check_contains "log: attempting emergency push" "$LOGS_4" "attempting emergency push"
check_contains "log: emergency shutdown complete" \
    "$LOGS_4" "emergency shutdown complete"
check          "commit landed on agent-work"    "$(count_landed sigint-tag)" "1"
echo

echo "=== Item 5: Fatal-error mid-session ==="
start_container "${NAMES[2]}" -e TC_TAG=fatal-tag -e TC_FATAL=1
wait_for_session "${NAMES[2]}" || exit 1
EXIT_5=$(await_exit "${NAMES[2]}")
LOGS_5=$(docker logs "${NAMES[2]}" 2>&1)
check          "exit code"                      "$EXIT_5" "1"
check_contains "log: fatal: test-committer"     "$LOGS_5" "fatal: test-committer"
check_contains "log: exiting due to unrecoverable error" \
    "$LOGS_5" "exiting due to unrecoverable error"
check          "commit landed on agent-work"    "$(count_landed fatal-tag)" "1"
check "ordinary fatal completion writes one stats row" \
    "$(stats_row_count "${NAMES[2]}")" "1"
check "ordinary fatal completion remains cut_short=0" \
    "$(stats_projection "${NAMES[2]}")" "120,30,40,1,0"
echo

echo "=== Item 6: SWARM_STOP_TIMEOUT banner ==="
FAKE_DIR="$WORKDIR/fake-bin"
mkdir -p "$FAKE_DIR"
cat > "$FAKE_DIR/docker" <<'FD'
#!/bin/bash
# The daemon cmd_stop finds the engagement on, and no container of it.
case "$1 ${2:-}" in
    "info -f") echo d1 ;;
    "context show") echo default ;;
esac
exit 0
FD
chmod +x "$FAKE_DIR/docker"

# cmd_stop checks the engagement in the state file (its token and
# daemon) before its banner, through lib/project.sh.
# shellcheck disable=SC1091 source=../lib/project.sh
source "$REPO_ROOT/lib/project.sh"
CMD_STOP_BODY=$(awk '/^cmd_stop\(\) \{/,/^\}$/' "$LAUNCH_SH")
# cmd_stop checks a copy of the state, which these make (in WORKDIR,
# which this test removes).
STOP_HELPERS=$(awk '/^(state_snapshot|swarm_tmp_file)\(\) \{/,/^\}$/' \
    "$LAUNCH_SH")
RUNTIME_DIR="$WORKDIR/stop-runtime"
mkdir -p "$RUNTIME_DIR"
STATE_FILE="$RUNTIME_DIR/state.json"
printf '%s\n' '{"schema":"swarm-core.state/v1","engagement_id":"e1",
    "engagement_token":"t1","docker_daemon":"d1"}' > "$STATE_FILE"
CHECKOUT_PATH="$WORKDIR"

BANNER_DEFAULT=$(
    eval "$CMD_STOP_BODY"
    eval "$STOP_HELPERS"
    SWARM_TMP_FILES=()
    NUM_AGENTS=2 IMAGE_NAME=fake PROJECT=fake TMPDIR="$WORKDIR" \
        PATH="$FAKE_DIR:$PATH" cmd_stop 2>&1 | head -1
)
check "default banner" \
    "$BANNER_DEFAULT" "--- Stopping agents (grace 60s) ---"

BANNER_120=$(
    eval "$CMD_STOP_BODY"
    eval "$STOP_HELPERS"
    SWARM_TMP_FILES=()
    NUM_AGENTS=2 IMAGE_NAME=fake PROJECT=fake TMPDIR="$WORKDIR" \
        PATH="$FAKE_DIR:$PATH" SWARM_STOP_TIMEOUT=120 cmd_stop 2>&1 \
        | head -1
)
check "SWARM_STOP_TIMEOUT=120 banner" \
    "$BANNER_120" "--- Stopping agents (grace 120s) ---"
echo

echo "==============================="
echo "  ${PASS} passed, ${FAIL} failed"
echo "==============================="

[ "$FAIL" -eq 0 ]
