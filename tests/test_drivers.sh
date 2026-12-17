#!/bin/bash
# shellcheck disable=SC2034
set -euo pipefail

# shellcheck source=_test_env.sh
source "$(dirname "${BASH_SOURCE[0]}")/_test_env.sh"

# Unit tests for the driver role interface.
# No Docker or API key required.

PASS=0
FAIL=0
TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

TESTS_DIR="$(cd "$(dirname "$0")" && pwd)"
DRIVERS_DIR="$TESTS_DIR/../lib/drivers"

assert_eq() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "  PASS: ${label}"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: ${label}"
        echo "        expected: ${expected}"
        echo "        actual:   ${actual}"
        FAIL=$((FAIL + 1))
    fi
}

assert_contains() {
    local label="$1" needle="$2" haystack="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        echo "  PASS: ${label}"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: ${label}"
        echo "        expected to contain: ${needle}"
        echo "        actual:              ${haystack}"
        FAIL=$((FAIL + 1))
    fi
}

assert_not_empty() {
    local label="$1" value="$2"
    if [ -n "$value" ]; then
        echo "  PASS: ${label}"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: ${label} (value was empty)"
        FAIL=$((FAIL + 1))
    fi
}

# ============================================================
echo "=== 1. Driver directory contains expected drivers ==="

assert_eq "claude-code driver exists" "true" \
    "$([ -f "$DRIVERS_DIR/claude-code.sh" ] && echo true || echo false)"
assert_eq "fake driver exists" "true" \
    "$([ -f "$DRIVERS_DIR/fake.sh" ] && echo true || echo false)"
assert_eq "codex driver exists" "true" \
    "$([ -f "$DRIVERS_DIR/codex-cli.sh" ] && echo true || echo false)"
assert_eq "_common.sh exists" "true" \
    "$([ -f "$DRIVERS_DIR/_common.sh" ] && echo true || echo false)"

# ============================================================
echo ""
echo "=== 2. Claude Code driver — role interface ==="

source "$DRIVERS_DIR/claude-code.sh"

assert_eq "claude-code name" "Claude Code" "$(agent_name)"
assert_eq "claude-code cmd"  "claude"      "$(agent_cmd)"

JQ_FILTER=$(agent_activity_jq)
assert_not_empty "claude-code jq filter" "$JQ_FILTER"
assert_contains "claude-code jq has Bash" "Bash" "$JQ_FILTER"
assert_contains "claude-code jq has Read" "Read" "$JQ_FILTER"
assert_contains "claude-code jq has thinking" "thinking" "$JQ_FILTER"

INSTALL=$(agent_install_cmd)
assert_contains "claude-code install has curl" "curl" "$INSTALL"
assert_contains "claude-code install has claude.ai" "claude.ai" "$INSTALL"
assert_contains "claude-code install supports version" "CLAUDE_CODE_VERSION" "$INSTALL"

# ============================================================
echo ""
echo "=== 3. Claude Code driver — agent_settings ==="

WORK="$TMPDIR/workspace"
mkdir -p "$WORK"
agent_settings "$WORK"

assert_eq "settings file created" "true" \
    "$([ -f "$WORK/.claude/settings.local.json" ] && echo true || echo false)"
assert_eq "settings valid JSON" "true" \
    "$(jq empty "$WORK/.claude/settings.local.json" 2>/dev/null && echo true || echo false)"
assert_eq "attribution commit empty" "" \
    "$(jq -r '.attribution.commit' "$WORK/.claude/settings.local.json")"
assert_eq "telemetry off" "0" \
    "$(jq -r '.env.CLAUDE_CODE_ENABLE_TELEMETRY' "$WORK/.claude/settings.local.json")"
assert_eq "thinking summaries on" "true" \
    "$(jq -r '.showThinkingSummaries' "$WORK/.claude/settings.local.json")"

# ============================================================
echo ""
echo "=== 4. Claude Code driver — agent_extract_stats ==="

cat > "$TMPDIR/session.jsonl" <<'EOF'
{"type":"system","subtype":"init","session_id":"s01","tools":["Bash"],"model":"claude-opus-4-6"}
{"type":"result","subtype":"success","session_id":"s01","total_cost_usd":0.1234,"is_error":false,"duration_ms":15000,"duration_api_ms":12000,"num_turns":5,"result":"Done.","usage":{"input_tokens":500,"output_tokens":300,"cache_read_input_tokens":8000,"cache_creation_input_tokens":1000}}
EOF

STATS=$(agent_extract_stats "$TMPDIR/session.jsonl")
IFS=$'\t' read -r cost tok_in tok_out cache_rd cache_cr dur api_ms turns <<< "$STATS"

assert_eq "stats cost"     "0.1234" "$cost"
assert_eq "stats tok_in"   "500"    "$tok_in"
assert_eq "stats tok_out"  "300"    "$tok_out"
assert_eq "stats cache_rd" "8000"   "$cache_rd"
assert_eq "stats cache_cr" "1000"   "$cache_cr"
assert_eq "stats dur"      "15000"  "$dur"
assert_eq "stats api_ms"   "12000"  "$api_ms"
assert_eq "stats turns"    "5"      "$turns"

# ============================================================
echo ""
echo "=== 5. Fake driver — role interface ==="

source "$DRIVERS_DIR/fake.sh"

assert_eq "fake name"    "Fake Agent"     "$(agent_name)"
assert_eq "fake cmd"     "fake-agent"     "$(agent_cmd)"
assert_eq "fake version" "0.0.0-fake"     "$(agent_version)"

# ============================================================
echo ""
echo "=== 6. Fake driver — agent_run produces valid JSONL ==="

LOGFILE="$TMPDIR/fake-session.log"
OUTPUT=$(agent_run "test-model" "test prompt" "$LOGFILE" 2>/dev/null)

assert_eq "fake log file created" "true" \
    "$([ -s "$LOGFILE" ] && echo true || echo false)"

# All lines should be valid JSON.
INVALID=$(jq -e empty "$LOGFILE" 2>&1 | grep -c "error" || true)
LINES=$(wc -l < "$LOGFILE" | tr -d ' ')
assert_eq "fake log 3 lines" "3" "$LINES"

# Result line should have expected fields.
RESULT=$(grep '"type".*"result"' "$LOGFILE")
assert_contains "fake result has cost" "total_cost_usd" "$RESULT"
assert_contains "fake result has model" "test-model" \
    "$(grep '"type".*"system"' "$LOGFILE")"

# ============================================================
echo ""
echo "=== 7. Fake driver — agent_extract_stats ==="

STATS=$(agent_extract_stats "$LOGFILE")
IFS=$'\t' read -r cost tok_in tok_out cache_rd cache_cr dur api_ms turns <<< "$STATS"

assert_eq "fake cost"   "0.0001" "$cost"
assert_eq "fake tok_in" "10"     "$tok_in"
assert_eq "fake tok_out" "5"     "$tok_out"
assert_eq "fake turns"  "1"      "$turns"

# ============================================================
echo ""
echo "=== 8. Fake driver — settings is a no-op ==="

WORK2="$TMPDIR/workspace2"
mkdir -p "$WORK2"
agent_settings "$WORK2"

assert_eq "no settings dir created" "false" \
    "$([ -d "$WORK2/.claude" ] && echo true || echo false)"

# ============================================================
echo ""
echo "=== 9. Driver field in config parsing ==="

cat > "$TMPDIR/driver_cfg.json" <<'EOF'
{
  "prompt": "p.md",
  "driver": "fake",
  "agents": [
    { "count": 1, "model": "claude-opus-4-6" },
    { "count": 1, "model": "gemini-2.5-pro", "driver": "antigravity-cli" }
  ]
}
EOF

# Parse driver field from config.
TOP_DRIVER=$(jq -r '.driver // "claude-code"' "$TMPDIR/driver_cfg.json")
assert_eq "top-level driver" "fake" "$TOP_DRIVER"

# Per-agent driver with fallback to top-level.
AGENTS=$(jq -r '.driver as $dd | .agents[] |
    (.driver // $dd // "claude-code")' "$TMPDIR/driver_cfg.json")
LINE1=$(echo "$AGENTS" | sed -n '1p')
LINE2=$(echo "$AGENTS" | sed -n '2p')
assert_eq "agent1 inherits top driver" "fake"       "$LINE1"
assert_eq "agent2 per-agent driver"    "antigravity-cli"  "$LINE2"

# No driver field defaults to claude-code.
echo '{"prompt":"p.md","agents":[{"count":1,"model":"m"}]}' > "$TMPDIR/no_driver.json"
DEFAULT=$(jq -r '.driver // "claude-code"' "$TMPDIR/no_driver.json")
assert_eq "default driver" "claude-code" "$DEFAULT"

# ============================================================
echo ""
echo "=== 10. Activity filter reads jq from SWARM_JQ_FILTER_FILE ==="

# Regression test for the process boundary: activity-filter.sh
# runs as a separate process and cannot inherit shell functions
# from the harness.  It reads the jq filter from a file written
# by the harness (SWARM_JQ_FILTER_FILE).

FILTER_DIR="$TESTS_DIR/../lib"

# Test 1: With SWARM_JQ_FILTER_FILE set, the filter file is used.
cat > "$TMPDIR/custom.jq" <<'JQ'
fromjson? // empty |
select(.type == "custom") |
"CUSTOM:" + .name
JQ

CUSTOM_INPUT='{"type":"custom","name":"test-tool"}'
CUSTOM_OUT=$(echo "$CUSTOM_INPUT" | \
    AGENT_ID=1 SWARM_JQ_FILTER_FILE="$TMPDIR/custom.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_eq "custom jq filter from file" "CUSTOM:test-tool" "$CUSTOM_OUT"

# Test 2: Without SWARM_JQ_FILTER_FILE, falls back to built-in Claude filter.
CLAUDE_INPUT='{"type":"assistant","session_id":"s","message":{"id":"m","type":"message","role":"assistant","content":[{"type":"tool_use","id":"t","name":"Read","input":{"file_path":"src/main.ts"}}]}}'
FALLBACK_OUT=$(echo "$CLAUDE_INPUT" | \
    AGENT_ID=1 SWARM_JQ_FILTER_FILE="" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "fallback filter reads tool_use" "Read src/main.ts" "$FALLBACK_OUT"
FALLBACK_SESSION='{"type":"system","subtype":"init","session_id":"fallback-session-01"}'
FALLBACK_SESSION_OUT=$(echo "$FALLBACK_SESSION" | \
    AGENT_ID=1 SWARM_JQ_FILTER_FILE="" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "fallback provider session marker" \
    "Provider session: fallback-session-01" "$FALLBACK_SESSION_OUT"

# Test 3: Claude Code driver's agent_activity_jq() produces a
# valid filter that works when written to file (simulating the
# harness→activity-filter process boundary).
source "$DRIVERS_DIR/claude-code.sh"
agent_activity_jq > "$TMPDIR/claude-code.jq"
CC_OUT=$(echo "$CLAUDE_INPUT" | \
    AGENT_ID=2 SWARM_JQ_FILTER_FILE="$TMPDIR/claude-code.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "driver jq via file boundary" "Read src/main.ts" "$CC_OUT"

CC_SESSION='{"type":"system","subtype":"init","session_id":"cc-session-01","tools":["Bash"]}'
CC_SESSION_OUT=$(echo "$CC_SESSION" | \
    AGENT_ID=2 SWARM_JQ_FILTER_FILE="$TMPDIR/claude-code.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "cc provider session marker" \
    "Provider session: cc-session-01" "$CC_SESSION_OUT"

CC_SESSION_MISSING='{"type":"system","subtype":"init","tools":["Bash"]}'
CC_SESSION_MISSING_OUT=$(echo "$CC_SESSION_MISSING" | \
    AGENT_ID=2 SWARM_JQ_FILTER_FILE="$TMPDIR/claude-code.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_eq "cc missing provider session silent" "" "$CC_SESSION_MISSING_OUT"

# Test 4: Claude Code thinking block via file boundary.
CC_THINK='{"type":"assistant","session_id":"s","message":{"id":"m","type":"message","role":"assistant","content":[{"type":"thinking","thinking":"Analyzing the error in the test suite.","signature":"sig"}]}}'
CC_THINK_OUT=$(echo "$CC_THINK" | \
    AGENT_ID=2 SWARM_JQ_FILTER_FILE="$TMPDIR/claude-code.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "cc thinking via file boundary" "Think:" "$CC_THINK_OUT"
assert_contains "cc thinking content" "Analyzing the error" "$CC_THINK_OUT"

# Test 4a: Opus 4.7 display:"omitted" — empty thinking + signature.
CC_THINK_ENCRYPTED='{"type":"assistant","session_id":"s","message":{"id":"m","type":"message","role":"assistant","content":[{"type":"thinking","thinking":"","signature":"sig"}]}}'
CC_THINK_ENCRYPTED_OUT=$(echo "$CC_THINK_ENCRYPTED" | \
    AGENT_ID=2 SWARM_JQ_FILTER_FILE="$TMPDIR/claude-code.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "cc encrypted thinking via file boundary" \
    "Think: [encrypted]" "$CC_THINK_ENCRYPTED_OUT"

# Test 4b: Anomalous — empty thinking + empty signature.
CC_THINK_EMPTY='{"type":"assistant","session_id":"s","message":{"id":"m","type":"message","role":"assistant","content":[{"type":"thinking","thinking":"","signature":""}]}}'
CC_THINK_EMPTY_OUT=$(echo "$CC_THINK_EMPTY" | \
    AGENT_ID=2 SWARM_JQ_FILTER_FILE="$TMPDIR/claude-code.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "cc empty thinking via file boundary" \
    "Think: [empty]" "$CC_THINK_EMPTY_OUT"

# Test 5: Fake driver's jq filter works via file boundary too.
source "$DRIVERS_DIR/fake.sh"
agent_activity_jq > "$TMPDIR/fake.jq"
FAKE_INPUT='{"type":"assistant","session_id":"s","message":{"id":"m","type":"message","role":"assistant","content":[{"type":"tool_use","id":"t","name":"DoSomething","input":{}}]}}'
FAKE_OUT=$(echo "$FAKE_INPUT" | \
    AGENT_ID=3 SWARM_JQ_FILTER_FILE="$TMPDIR/fake.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "fake driver jq via file boundary" "DoSomething" "$FAKE_OUT"

FAKE_SESSION='{"type":"system","subtype":"init","session_id":"fake-01"}'
FAKE_SESSION_OUT=$(echo "$FAKE_SESSION" | \
    AGENT_ID=3 SWARM_JQ_FILTER_FILE="$TMPDIR/fake.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "fake provider session marker" \
    "Provider session: fake-01" "$FAKE_SESSION_OUT"

# ============================================================
echo ""
echo "=== 11. agent_detect_fatal — Claude Code driver ==="

source "$DRIVERS_DIR/claude-code.sh"

# Fatal: error line with zero tokens.
cat > "$TMPDIR/fatal.jsonl" <<'EOF'
{"error":"model_not_found","message":"The model does not exist"}
{"type":"result","subtype":"error","session_id":"s01","total_cost_usd":0,"is_error":true,"duration_ms":100,"duration_api_ms":0,"num_turns":0,"result":"Error","usage":{"input_tokens":0,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}
EOF
FATAL_OUT=$(agent_detect_fatal "$TMPDIR/fatal.jsonl" 1)
assert_not_empty "fatal error detected" "$FATAL_OUT"
assert_contains "fatal mentions error" "model_not_found" "$FATAL_OUT"

# Non-fatal: error but tokens were produced.
cat > "$TMPDIR/nonfatal.jsonl" <<'EOF'
{"error":"rate_limited","message":"Slow down"}
{"type":"result","subtype":"success","session_id":"s01","total_cost_usd":0.05,"is_error":false,"duration_ms":5000,"duration_api_ms":4000,"num_turns":3,"result":"Done","usage":{"input_tokens":100,"output_tokens":50,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}
EOF
NONFATAL_OUT=$(agent_detect_fatal "$TMPDIR/nonfatal.jsonl" 0)
assert_eq "non-fatal not flagged" "" "$NONFATAL_OUT"

# Pro subscription rate limit: zero tokens + "error":"rate_limit".
cat > "$TMPDIR/pro-rate-limit.jsonl" <<'EOF'
{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1775505600}}
{"type":"assistant","message":{"id":"x","model":"<synthetic>","role":"assistant","usage":{"input_tokens":0,"output_tokens":0},"content":[{"type":"text","text":"You've hit your limit"}]},"error":"rate_limit"}
{"type":"result","subtype":"success","is_error":true,"duration_ms":500,"num_turns":1,"result":"You've hit your limit · resets 8pm (UTC)","usage":{"input_tokens":0,"output_tokens":0}}
EOF
PRO_FATAL=$(agent_detect_fatal "$TMPDIR/pro-rate-limit.jsonl" 0)
assert_not_empty "pro rate limit detected as fatal" "$PRO_FATAL"
assert_contains "pro rate limit mentions rate_limit" "rate_limit" "$PRO_FATAL"

# No error at all.
cat > "$TMPDIR/clean.jsonl" <<'EOF'
{"type":"result","subtype":"success","session_id":"s01","total_cost_usd":0.10,"is_error":false,"duration_ms":10000,"duration_api_ms":8000,"num_turns":5,"result":"Done","usage":{"input_tokens":200,"output_tokens":100,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}
EOF
CLEAN_OUT=$(agent_detect_fatal "$TMPDIR/clean.jsonl" 0)
assert_eq "clean log not flagged" "" "$CLEAN_OUT"

# ============================================================
echo ""
echo "=== 12. agent_detect_fatal — Fake driver ==="

source "$DRIVERS_DIR/fake.sh"

FAKE_FATAL=$(agent_detect_fatal "$TMPDIR/fatal.jsonl" 1)
assert_eq "fake driver never fatal" "" "$FAKE_FATAL"

# ============================================================
echo ""
echo "=== 13. agent_docker_env — Claude Code driver ==="

source "$DRIVERS_DIR/claude-code.sh"

ENV_OUT=$(agent_docker_env "high")
assert_not_empty "cc docker_env non-empty" "$ENV_OUT"
assert_contains "cc docker_env has CLAUDE_CODE_EFFORT_LEVEL" \
    "CLAUDE_CODE_EFFORT_LEVEL=high" "$ENV_OUT"

ENV_EMPTY=$(agent_docker_env "")
assert_eq "cc docker_env clears access program" \
    $'-e\nSWARM_ACCESS_PROGRAM=' "$ENV_EMPTY"

# ============================================================
echo ""
echo "=== 14. agent_docker_env — Fake driver ==="

source "$DRIVERS_DIR/fake.sh"

FAKE_ENV=$(agent_docker_env "high")
assert_eq "fake docker_env clears access program" \
    $'-e\nSWARM_ACCESS_PROGRAM=' "$FAKE_ENV"

# ============================================================
echo ""
echo "=== 15. _common.sh — shared stats helper ==="

source "$DRIVERS_DIR/_common.sh"

cat > "$TMPDIR/common_test.jsonl" <<'EOF'
{"type":"system","subtype":"init","session_id":"s01","tools":["Bash"],"model":"test"}
{"type":"result","subtype":"success","session_id":"s01","total_cost_usd":0.42,"is_error":false,"duration_ms":5000,"duration_api_ms":4000,"num_turns":3,"result":"OK","usage":{"input_tokens":200,"output_tokens":100,"cache_read_input_tokens":3000,"cache_creation_input_tokens":500}}
EOF

STATS=$(_extract_jsonl_stats "$TMPDIR/common_test.jsonl")
IFS=$'\t' read -r cost tok_in tok_out cache_rd cache_cr dur api_ms turns <<< "$STATS"
assert_eq "common cost"     "0.42"  "$cost"
assert_eq "common tok_in"   "200"   "$tok_in"
assert_eq "common tok_out"  "100"   "$tok_out"
assert_eq "common cache_rd" "3000"  "$cache_rd"
assert_eq "common cache_cr" "500"   "$cache_cr"
assert_eq "common dur"      "5000"  "$dur"
assert_eq "common api_ms"   "4000"  "$api_ms"
assert_eq "common turns"    "3"     "$turns"

# Empty file: all zeroes.
: > "$TMPDIR/common_empty.jsonl"
STATS=$(_extract_jsonl_stats "$TMPDIR/common_empty.jsonl")
IFS=$'\t' read -r cost tok_in tok_out cache_rd cache_cr dur api_ms turns <<< "$STATS"
assert_eq "common empty cost"  "0" "$cost"
assert_eq "common empty turns" "0" "$turns"

# ============================================================
echo ""
echo "=== 16. Driver interface completeness ==="

_required_fns=(agent_default_model agent_name agent_cmd agent_version
               agent_run agent_interactive_run agent_settings agent_extract_stats
               agent_activity_jq agent_docker_auth)

source "$DRIVERS_DIR/claude-code.sh"
for fn in "${_required_fns[@]}"; do
    assert_eq "cc has $fn" "true" \
        "$(type -t "$fn" &>/dev/null && echo true || echo false)"
done

source "$DRIVERS_DIR/fake.sh"
for fn in "${_required_fns[@]}"; do
    assert_eq "fake has $fn" "true" \
        "$(type -t "$fn" &>/dev/null && echo true || echo false)"
done

source "$DRIVERS_DIR/antigravity-cli.sh"
for fn in "${_required_fns[@]}"; do
    assert_eq "antigravity has $fn" "true" \
        "$(type -t "$fn" &>/dev/null && echo true || echo false)"
done

source "$DRIVERS_DIR/codex-cli.sh"
for fn in "${_required_fns[@]}"; do
    assert_eq "codex has $fn" "true" \
        "$(type -t "$fn" &>/dev/null && echo true || echo false)"
done

# ============================================================
echo ""
echo "=== 17. Antigravity CLI driver — role interface ==="

assert_eq "antigravity-cli driver exists" "true" \
    "$([ -f "$DRIVERS_DIR/antigravity-cli.sh" ] && echo true || echo false)"

source "$DRIVERS_DIR/antigravity-cli.sh"

assert_eq "antigravity-cli name"    "Antigravity CLI" "$(agent_name)"
assert_eq "antigravity-cli cmd"     "agy"             "$(agent_cmd)"
assert_eq "antigravity-cli default" "gemini-2.5-pro"  "$(agent_default_model)"

AGY_JQ=$(agent_activity_jq)
assert_not_empty "antigravity-cli jq filter" "$AGY_JQ"
assert_contains "antigravity-cli jq has step_update" "step_update" "$AGY_JQ"
assert_contains "antigravity-cli jq has run_command" "run_command" "$AGY_JQ"
assert_contains "antigravity-cli jq has thought" "thought" "$AGY_JQ"

AGY_INSTALL=$(agent_install_cmd)
assert_contains "antigravity-cli install has curl" "curl" "$AGY_INSTALL"
assert_contains "antigravity-cli install has antigravity.google" \
    "antigravity.google/cli/install.sh" "$AGY_INSTALL"

# ============================================================
echo ""
echo "=== 18. Antigravity CLI driver — agent_settings ==="

AWORK="$TMPDIR/agy-workspace"
AHOME="$TMPDIR/agy-home"
mkdir -p "$AWORK" "$AHOME"
HOME="$AHOME" agent_settings "$AWORK"

assert_eq "antigravity settings file created" "true" \
    "$([ -f "$AHOME/.gemini/antigravity-cli/settings.json" ] && echo true || echo false)"
assert_eq "antigravity settings valid JSON" "true" \
    "$(jq empty "$AHOME/.gemini/antigravity-cli/settings.json" 2>/dev/null && echo true || echo false)"
assert_eq "antigravity settings modelProvider" "gemini" \
    "$(jq -r '.modelProvider' "$AHOME/.gemini/antigravity-cli/settings.json")"

# ============================================================
echo ""
echo "=== 19. Antigravity CLI driver — agent_extract_stats ==="

cat > "$TMPDIR/agy-session.jsonl" <<'EOF'
{"event":"init","conversation_id":"c1","init":{"cwd":"/workspace","tools":["run_command","read_file"],"permission_mode":"always-proceed"}}
{"event":"step_update","step_update":{"conversation_id":"c1","step_index":1,"state":"DONE","step_type":"tool","tool_name":"run_command","tool_info":{"name":"run_command","parameters":{"CommandLine":"ls -la"}}}}
{"event":"result","result":{"conversation_id":"c1","status":"SUCCESS","response":"Done.","duration_seconds":12.5,"num_turns":4,"usage":{"input_tokens":800,"output_tokens":200,"thinking_tokens":100,"cache_read_tokens":5000,"total_tokens":1000}}}
EOF

ASTATS=$(agent_extract_stats "$TMPDIR/agy-session.jsonl")
IFS=$'\t' read -r a_cost a_in a_out a_cache_rd a_cache_cr a_dur a_api_ms a_turns <<< "$ASTATS"

assert_eq "antigravity cost is 0 (not tracked)" "0"     "$a_cost"
assert_eq "antigravity tok_in"                  "800"   "$a_in"
assert_eq "antigravity tok_out"                 "200"   "$a_out"
assert_eq "antigravity cached"                  "5000"  "$a_cache_rd"
assert_eq "antigravity cache_cr"                "0"     "$a_cache_cr"
assert_eq "antigravity duration ms"             "12500" "$a_dur"
assert_eq "antigravity turns"                   "4"     "$a_turns"

# Empty result: all zeroes.
: > "$TMPDIR/agy-empty.jsonl"
ASTATS_EMPTY=$(agent_extract_stats "$TMPDIR/agy-empty.jsonl")
IFS=$'\t' read -r a_cost a_in a_out a_cache_rd a_cache_cr a_dur a_api_ms a_turns <<< "$ASTATS_EMPTY"
assert_eq "antigravity empty cost"  "0" "$a_cost"
assert_eq "antigravity empty turns" "0" "$a_turns"

# ============================================================
echo ""
echo "=== 20. Antigravity CLI driver — agent_detect_fatal ==="

cat > "$TMPDIR/agy-fatal.jsonl" <<'EOF'
{"event":"result","result":{"conversation_id":"","status":"ERROR","response":"","error":"API key invalid","duration_seconds":0,"num_turns":0,"usage":{"input_tokens":0,"output_tokens":0,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":0}}}
EOF
AFATAL=$(agent_detect_fatal "$TMPDIR/agy-fatal.jsonl" 1)
assert_not_empty "antigravity fatal detected" "$AFATAL"
assert_contains "antigravity fatal message" "API key invalid" "$AFATAL"

cat > "$TMPDIR/agy-clean.jsonl" <<'EOF'
{"event":"result","result":{"conversation_id":"c1","status":"SUCCESS","response":"Done.","duration_seconds":5.0,"num_turns":2,"usage":{"input_tokens":100,"output_tokens":50,"cache_read_tokens":0,"total_tokens":150}}}
EOF
ACLEAN=$(agent_detect_fatal "$TMPDIR/agy-clean.jsonl" 0)
assert_eq "antigravity clean not flagged" "" "$ACLEAN"

# Quota exhaustion: result event with status:"ERROR".
cat > "$TMPDIR/agy-quota.jsonl" <<'EOF'
{"event":"init","conversation_id":"test","init":{"cwd":"/workspace","tools":[]}}
{"event":"result","result":{"conversation_id":"test","status":"ERROR","response":"","error":"You have exhausted your daily quota on this model.","duration_seconds":0,"num_turns":0,"usage":{"input_tokens":0,"output_tokens":0,"cache_read_tokens":0,"total_tokens":0}}}
EOF
AQUOTA=$(agent_detect_fatal "$TMPDIR/agy-quota.jsonl" 1)
assert_not_empty "antigravity quota error detected" "$AQUOTA"
assert_contains "antigravity quota message" "quota" "$AQUOTA"

# Quota with retry delay in stderr.
cat > "$TMPDIR/agy-quota.jsonl.err" <<'EOF'
TerminalQuotaError: You have exhausted your daily quota on this model.
Please retry in 14h8m19.430128398s.
EOF
AQUOTA_RETRY=$(agent_detect_fatal "$TMPDIR/agy-quota.jsonl" 1)
assert_contains "antigravity quota has retry" "retry in 14h8m19" "$AQUOTA_RETRY"

# Tool-level errors (step_update with tool_info.error) must NOT be treated as fatal.
cat > "$TMPDIR/agy-tool-err.jsonl" <<'EOF'
{"event":"step_update","step_update":{"conversation_id":"c1","step_index":2,"state":"DONE","step_type":"tool","tool_name":"read_file","tool_info":{"name":"read_file","parameters":{"Path":"/workspace/missing"},"error":{"type":"file_not_found","message":"File not found"}}}}
{"event":"result","result":{"conversation_id":"c1","status":"SUCCESS","response":"Done.","duration_seconds":4.5,"num_turns":3,"usage":{"input_tokens":4924,"output_tokens":135,"cache_read_tokens":0,"total_tokens":5059}}}
EOF
ATOOL=$(agent_detect_fatal "$TMPDIR/agy-tool-err.jsonl" 0)
assert_eq "antigravity tool errors not fatal" "" "$ATOOL"

# ============================================================
echo ""
echo "=== 21. agent_default_model — all drivers ==="

source "$DRIVERS_DIR/claude-code.sh"
assert_eq "cc default model" "claude-opus-4-6" "$(agent_default_model)"

source "$DRIVERS_DIR/fake.sh"
assert_eq "fake default model" "fake-model" "$(agent_default_model)"

source "$DRIVERS_DIR/antigravity-cli.sh"
assert_eq "antigravity default model" "gemini-2.5-pro" "$(agent_default_model)"

source "$DRIVERS_DIR/codex-cli.sh"
assert_eq "codex default model" "gpt-5.4" "$(agent_default_model)"

# ============================================================
echo ""
echo "=== 22. agent_docker_auth — Claude Code driver ==="

source "$DRIVERS_DIR/claude-code.sh"

# OAuth mode.
CLAUDE_CODE_OAUTH_TOKEN="test-oauth" \
ANTHROPIC_API_KEY="" \
AUTH_OUT=$(agent_docker_auth "" "" "oauth" "")
assert_contains "cc auth oauth has CLAUDE_CODE_OAUTH_TOKEN" "CLAUDE_CODE_OAUTH_TOKEN" "$AUTH_OUT"
assert_contains "cc auth oauth label" "SWARM_AUTH_MODE=oauth" "$AUTH_OUT"

# Missing strict OAuth should not claim an authenticated container.
AUTH_OUT=$(ANTHROPIC_API_KEY="" CLAUDE_CODE_OAUTH_TOKEN="" \
    agent_docker_auth "" "" "oauth" "" 2>/dev/null)
_line_count=$(echo "$AUTH_OUT" | grep -c "CLAUDE_CODE_OAUTH_TOKEN" || true)
assert_eq "cc missing oauth has no token env" "0" "$_line_count"
assert_contains "cc missing oauth label empty" "SWARM_AUTH_MODE=" "$AUTH_OUT"

# API key mode.
AUTH_OUT=$(ANTHROPIC_API_KEY="sk-test" agent_docker_auth "" "" "apikey" "")
assert_contains "cc auth key has ANTHROPIC_API_KEY" "ANTHROPIC_API_KEY=sk-test" "$AUTH_OUT"
assert_contains "cc auth key label" "SWARM_AUTH_MODE=key" "$AUTH_OUT"

# Auth token (OpenRouter) mode.
AUTH_OUT=$(agent_docker_auth "" "or-token-123" "" "https://openrouter.ai/api")
assert_contains "cc auth token has ANTHROPIC_AUTH_TOKEN=or-token" "ANTHROPIC_AUTH_TOKEN=or-token-123" "$AUTH_OUT"
assert_contains "cc auth token has base_url" "ANTHROPIC_BASE_URL=https://openrouter.ai/api" "$AUTH_OUT"
assert_contains "cc auth token label" "SWARM_AUTH_MODE=token" "$AUTH_OUT"

# ============================================================
echo ""
echo "=== 23. agent_docker_auth — Antigravity CLI driver ==="

source "$DRIVERS_DIR/antigravity-cli.sh"

# Native key.
AUTH_OUT=$(GEMINI_API_KEY="gkey-123" GOOGLE_GEMINI_BASE_URL="" \
    agent_docker_auth "" "" "" "")
assert_contains "antigravity auth native key" "GEMINI_API_KEY=gkey-123" "$AUTH_OUT"
assert_contains "antigravity auth native label" "SWARM_AUTH_MODE=key" "$AUTH_OUT"

# Custom base_url.
AUTH_OUT=$(GEMINI_API_KEY="gkey-123" \
    agent_docker_auth "" "" "" "https://gemini-proxy.example.com")
assert_contains "antigravity auth base_url" \
    "GOOGLE_GEMINI_BASE_URL=https://gemini-proxy.example.com" "$AUTH_OUT"

# ============================================================
echo ""
echo "=== 24. agent_docker_auth — Fake driver ==="

source "$DRIVERS_DIR/fake.sh"

AUTH_OUT=$(agent_docker_auth "" "" "" "")
assert_contains "fake auth has empty SWARM_AUTH_MODE" "SWARM_AUTH_MODE=" "$AUTH_OUT"

# ============================================================
echo ""
echo "=== 25. agent_docker_env — Antigravity CLI driver ==="

source "$DRIVERS_DIR/antigravity-cli.sh"

AGY_ENV=$(agent_docker_env "high")
assert_contains "antigravity docker_env forwards effort" \
    "ANTIGRAVITY_EFFORT=high" "$AGY_ENV"
AGY_ENV_EMPTY=$(agent_docker_env "")
assert_eq "antigravity docker_env clears access program" \
    $'-e\nSWARM_ACCESS_PROGRAM=' "$AGY_ENV_EMPTY"

# ============================================================
echo ""
echo "=== 26. Antigravity CLI — activity jq filter via file boundary ==="

source "$DRIVERS_DIR/antigravity-cli.sh"
agent_activity_jq > "$TMPDIR/antigravity.jq"

AGY_INPUT='{"event":"step_update","step_update":{"conversation_id":"c1","step_index":1,"state":"DONE","step_type":"tool","tool_name":"run_command","tool_info":{"name":"run_command","parameters":{"CommandLine":"ls -la"}}}}'
AGY_ACT_OUT=$(echo "$AGY_INPUT" | \
    AGENT_ID=5 SWARM_JQ_FILTER_FILE="$TMPDIR/antigravity.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "antigravity jq via file boundary" "Shell:" "$AGY_ACT_OUT"

# ACTIVE state is skipped so tool lines are not duplicated.
AGY_ACTIVE='{"event":"step_update","step_update":{"conversation_id":"c1","step_index":1,"state":"ACTIVE","step_type":"tool","tool_name":"run_command","tool_info":{"name":"run_command","parameters":{"CommandLine":"ls -la"}}}}'
AGY_ACTIVE_OUT=$(echo "$AGY_ACTIVE" | \
    AGENT_ID=5 SWARM_JQ_FILTER_FILE="$TMPDIR/antigravity.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_eq "antigravity jq skips ACTIVE tool" "" "$AGY_ACTIVE_OUT"

AGY_READ='{"event":"step_update","step_update":{"conversation_id":"c1","step_index":2,"state":"DONE","step_type":"tool","tool_name":"read_file","tool_info":{"name":"read_file","parameters":{"Path":"src/main.cs"}}}}'
AGY_READ_OUT=$(echo "$AGY_READ" | \
    AGENT_ID=5 SWARM_JQ_FILTER_FILE="$TMPDIR/antigravity.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "antigravity jq read_file" "Read " "$AGY_READ_OUT"
assert_contains "antigravity jq read_file path" "src/main.cs" "$AGY_READ_OUT"

AGY_GREP='{"event":"step_update","step_update":{"conversation_id":"c1","step_index":3,"state":"DONE","step_type":"tool","tool_name":"grep_search","tool_info":{"name":"grep_search","parameters":{"Query":"async void"}}}}'
AGY_GREP_OUT=$(echo "$AGY_GREP" | \
    AGENT_ID=5 SWARM_JQ_FILTER_FILE="$TMPDIR/antigravity.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "antigravity jq grep_search" "Grep " "$AGY_GREP_OUT"

AGY_WRITE='{"event":"step_update","step_update":{"conversation_id":"c1","step_index":4,"state":"DONE","step_type":"tool","tool_name":"write_file","tool_info":{"name":"write_file","parameters":{"Path":"out.cs"}}}}'
AGY_WRITE_OUT=$(echo "$AGY_WRITE" | \
    AGENT_ID=5 SWARM_JQ_FILTER_FILE="$TMPDIR/antigravity.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "antigravity jq write_file" "Write " "$AGY_WRITE_OUT"
assert_contains "antigravity jq write_file path" "out.cs" "$AGY_WRITE_OUT"

AGY_EDIT='{"event":"step_update","step_update":{"conversation_id":"c1","step_index":5,"state":"DONE","step_type":"tool","tool_name":"edit_file","tool_info":{"name":"edit_file","parameters":{"Path":"src/lib.cs"}}}}'
AGY_EDIT_OUT=$(echo "$AGY_EDIT" | \
    AGENT_ID=5 SWARM_JQ_FILTER_FILE="$TMPDIR/antigravity.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "antigravity jq edit_file" "Edit " "$AGY_EDIT_OUT"

AGY_LIST='{"event":"step_update","step_update":{"conversation_id":"c1","step_index":6,"state":"DONE","step_type":"tool","tool_name":"list_dir","tool_info":{"name":"list_dir","parameters":{"DirectoryPath":"src/"}}}}'
AGY_LIST_OUT=$(echo "$AGY_LIST" | \
    AGENT_ID=5 SWARM_JQ_FILTER_FILE="$TMPDIR/antigravity.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "antigravity jq list_dir" "List " "$AGY_LIST_OUT"

AGY_UNKNOWN='{"event":"step_update","step_update":{"conversation_id":"c1","step_index":7,"state":"DONE","step_type":"tool","tool_name":"some_custom_tool","tool_info":{"name":"some_custom_tool","parameters":{}}}}'
AGY_UNK_OUT=$(echo "$AGY_UNKNOWN" | \
    AGENT_ID=5 SWARM_JQ_FILTER_FILE="$TMPDIR/antigravity.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "antigravity jq unknown tool" "some_custom_tool" "$AGY_UNK_OUT"

# Antigravity CLI thought event via file boundary.
AGY_THINK='{"event":"step_update","step_update":{"conversation_id":"c1","step_index":8,"state":"DONE","step_type":"thought","content":"Reviewing the build configuration."}}'
AGY_THINK_OUT=$(echo "$AGY_THINK" | \
    AGENT_ID=5 SWARM_JQ_FILTER_FILE="$TMPDIR/antigravity.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "antigravity jq thought event" "Think:" "$AGY_THINK_OUT"
assert_contains "antigravity jq thought content" "Reviewing the build" "$AGY_THINK_OUT"

# ============================================================
echo ""
echo "=== 27. Antigravity CLI — agent_extract_stats with real stream-json ==="

source "$DRIVERS_DIR/antigravity-cli.sh"

cat > "$TMPDIR/agy-real.jsonl" <<'EOF'
{"event":"init","conversation_id":"c3b66b04","init":{"cwd":"/workspace","tools":["run_command","read_file"],"permission_mode":"always-proceed"}}
{"event":"step_update","step_update":{"conversation_id":"c3b66b04","step_index":0,"state":"DONE","step_type":"user_input"}}
{"event":"step_update","step_update":{"conversation_id":"c3b66b04","step_index":3,"state":"DONE","step_type":"agent_response","text_delta":"Done.\n","duration_seconds":6.28,"usage":{"input_tokens":10302,"output_tokens":582,"thinking_tokens":551,"cache_read_tokens":8113,"total_tokens":10884}}}
{"event":"result","result":{"conversation_id":"c3b66b04","status":"SUCCESS","response":"Done.\n","duration_seconds":6.88,"num_turns":1,"usage":{"input_tokens":10418,"output_tokens":589,"thinking_tokens":551,"cache_read_tokens":8113,"total_tokens":11007}}}
EOF

ASTATS=$(agent_extract_stats "$TMPDIR/agy-real.jsonl")
IFS=$'\t' read -r a_cost a_in a_out a_cache_rd a_cache_cr a_dur a_api_ms a_turns <<< "$ASTATS"

assert_eq "real antigravity cost"      "0"     "$a_cost"
assert_eq "real antigravity input"     "10418" "$a_in"
assert_eq "real antigravity output"    "589"   "$a_out"
assert_eq "real antigravity cached"    "8113"  "$a_cache_rd"
assert_eq "real antigravity cache_cr"  "0"     "$a_cache_cr"
assert_eq "real antigravity duration"  "6880"  "$a_dur"
assert_eq "real antigravity turns"     "1"     "$a_turns"

# ============================================================
echo ""
echo "=== 28. agent_docker_auth edge cases — Antigravity CLI ==="

source "$DRIVERS_DIR/antigravity-cli.sh"

# Per-agent api_key overrides GEMINI_API_KEY env.
AUTH_OUT=$(GEMINI_API_KEY="env-key" GOOGLE_GEMINI_BASE_URL="" \
    agent_docker_auth "per-agent-key" "" "" "")
assert_contains "antigravity per-agent key" "GEMINI_API_KEY=per-agent-key" "$AUTH_OUT"

# No credentials at all — no key flags, still sets SWARM_AUTH_MODE.
AUTH_OUT=$(GEMINI_API_KEY="" GOOGLE_GEMINI_BASE_URL="" \
    agent_docker_auth "" "" "" "")
assert_contains "antigravity no creds has auth mode" "SWARM_AUTH_MODE=" "$AUTH_OUT"
_line_count=$(echo "$AUTH_OUT" | grep -c "GEMINI_API_KEY" || true)
assert_eq "antigravity no creds no key flag" "0" "$_line_count"

# ============================================================
echo ""
echo "=== 29. agent_docker_auth edge cases — Claude Code ==="

source "$DRIVERS_DIR/claude-code.sh"

# Auto mode: both ANTHROPIC_API_KEY and CLAUDE_CODE_OAUTH_TOKEN set, no auth field.
AUTH_OUT=$(ANTHROPIC_API_KEY="sk-auto" CLAUDE_CODE_OAUTH_TOKEN="oat-auto" \
    agent_docker_auth "" "" "" "")
assert_contains "cc auto has api key" "ANTHROPIC_API_KEY=sk-auto" "$AUTH_OUT"
assert_contains "cc auto has oauth" "CLAUDE_CODE_OAUTH_TOKEN=oat-auto" "$AUTH_OUT"
assert_contains "cc auto label" "SWARM_AUTH_MODE=auto" "$AUTH_OUT"

# Per-agent api_key overrides env.
AUTH_OUT=$(ANTHROPIC_API_KEY="env-key" agent_docker_auth "agent-key" "" "" "")
assert_contains "cc per-agent key" "ANTHROPIC_API_KEY=agent-key" "$AUTH_OUT"

# No credentials at all.
AUTH_OUT=$(ANTHROPIC_API_KEY="" CLAUDE_CODE_OAUTH_TOKEN="" \
    agent_docker_auth "" "" "" "")
assert_contains "cc no creds has auth mode" "SWARM_AUTH_MODE=" "$AUTH_OUT"

# ============================================================
echo ""
echo "=== 23. agent_is_retriable — Claude Code driver ==="

source "$DRIVERS_DIR/claude-code.sh"

cat > "$TMPDIR/cc-rate-limit.jsonl" <<'EOF'
{"error":"rate_limit_error","message":"Too many requests"}
{"type":"result","subtype":"error","session_id":"s01","total_cost_usd":0,"usage":{"input_tokens":0,"output_tokens":0}}
EOF
RETRY_OUT=$(agent_is_retriable "$TMPDIR/cc-rate-limit.jsonl" 1)
assert_not_empty "cc rate limit is retriable" "$RETRY_OUT"

cat > "$TMPDIR/cc-overloaded.jsonl" <<'EOF'
{"error":"overloaded_error","message":"Service overloaded"}
EOF
RETRY_OUT=$(agent_is_retriable "$TMPDIR/cc-overloaded.jsonl" 1)
assert_not_empty "cc overloaded is retriable" "$RETRY_OUT"

cat > "$TMPDIR/cc-auth-err.jsonl" <<'EOF'
{"error":"authentication_error","message":"Invalid API key"}
EOF
RETRY_OUT=$(agent_is_retriable "$TMPDIR/cc-auth-err.jsonl" 1)
assert_eq "cc auth error not retriable" "" "$RETRY_OUT"

# Pro subscription rate limit (rate_limit_event + "error":"rate_limit").
cat > "$TMPDIR/cc-pro-rate-limit.jsonl" <<'EOF'
{"type":"system","subtype":"init","model":"claude-opus-4-6"}
{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1775505600,"rateLimitType":"five_hour"}}
{"type":"assistant","message":{"id":"x","model":"<synthetic>","role":"assistant","usage":{"input_tokens":0,"output_tokens":0},"content":[{"type":"text","text":"You've hit your limit"}]},"error":"rate_limit"}
{"type":"result","subtype":"success","is_error":true,"duration_ms":500,"num_turns":1,"result":"You've hit your limit","usage":{"input_tokens":0,"output_tokens":0}}
EOF
RETRY_OUT=$(agent_is_retriable "$TMPDIR/cc-pro-rate-limit.jsonl" 0)
assert_not_empty "cc pro rate_limit is retriable" "$RETRY_OUT"

# API 500 internal server error is retriable.
cat > "$TMPDIR/cc-500.jsonl" <<'EOF'
{"type":"error","error":{"type":"api_error","message":"Internal server error"},"request_id":"req_test"}
{"type":"result","subtype":"error","session_id":"s01","total_cost_usd":0,"usage":{"input_tokens":0,"output_tokens":0}}
EOF
RETRY_OUT=$(agent_is_retriable "$TMPDIR/cc-500.jsonl" 1)
assert_not_empty "cc api_error 500 is retriable" "$RETRY_OUT"

RETRY_OUT=$(agent_is_retriable "$TMPDIR/nonfatal.jsonl" 0)
assert_eq "cc clean log not retriable" "" "$RETRY_OUT"

# ============================================================
echo ""
echo "=== 24. agent_is_retriable — Antigravity CLI driver ==="

source "$DRIVERS_DIR/antigravity-cli.sh"

cat > "$TMPDIR/agy-quota-retry.jsonl" <<'EOF'
{"event":"result","result":{"status":"ERROR","error":"RESOURCE_EXHAUSTED: quota exceeded"}}
EOF
RETRY_OUT=$(agent_is_retriable "$TMPDIR/agy-quota-retry.jsonl" 1)
assert_not_empty "antigravity quota is retriable" "$RETRY_OUT"

cat > "$TMPDIR/agy-429.jsonl" <<'EOF'
{"event":"result","result":{"status":"ERROR","error":"429 Too many requests"}}
EOF
RETRY_OUT=$(agent_is_retriable "$TMPDIR/agy-429.jsonl" 1)
assert_not_empty "antigravity 429 is retriable" "$RETRY_OUT"

cat > "$TMPDIR/agy-auth.jsonl" <<'EOF'
{"event":"result","result":{"status":"ERROR","error":"Invalid API key"}}
EOF
RETRY_OUT=$(agent_is_retriable "$TMPDIR/agy-auth.jsonl" 1)
assert_eq "antigravity auth not retriable" "" "$RETRY_OUT"

# ============================================================
echo ""
echo "=== 25. agent_is_retriable — Fake driver ==="

source "$DRIVERS_DIR/fake.sh"
RETRY_OUT=$(agent_is_retriable "$TMPDIR/cc-rate-limit.jsonl" 1)
assert_eq "fake driver never retriable" "" "$RETRY_OUT"

# ============================================================
echo ""
echo "=== 30. Codex driver — role interface ==="

assert_eq "codex driver exists" "true" \
    "$([ -f "$DRIVERS_DIR/codex-cli.sh" ] && echo true || echo false)"

source "$DRIVERS_DIR/codex-cli.sh"

assert_eq "codex name"    "Codex CLI"  "$(agent_name)"
assert_eq "codex cmd"     "codex"      "$(agent_cmd)"
assert_eq "codex default" "gpt-5.4"   "$(agent_default_model)"

CDX_JQ=$(agent_activity_jq)
assert_not_empty "codex jq filter" "$CDX_JQ"
assert_contains "codex jq has command_execution" "command_execution" "$CDX_JQ"
assert_contains "codex jq has file_change" "file_change" "$CDX_JQ"
assert_contains "codex jq has changes path" "changes" "$CDX_JQ"

CDX_INSTALL=$(agent_install_cmd)
assert_contains "codex install has npm" "npm" "$CDX_INSTALL"
assert_contains "codex install has @openai/codex" "@openai/codex" "$CDX_INSTALL"
assert_contains "codex install supports version" "CODEX_CLI_VERSION" "$CDX_INSTALL"

# Behavioral check: simulate Docker's expansion of the heredoc to guard against
# a future typo in ${CODEX_CLI_VERSION:+@$CODEX_CLI_VERSION}. Strip the leading
# "RUN " so we can eval the install line in a subshell.
CDX_INSTALL_LINE="${CDX_INSTALL#RUN }"
assert_eq "codex install: empty version -> @openai/codex (no @)" \
    "npm install -g @openai/codex" \
    "$(CODEX_CLI_VERSION="" eval "echo $CDX_INSTALL_LINE")"
assert_eq "codex install: pinned version -> @openai/codex@<ver>" \
    "npm install -g @openai/codex@0.125.0" \
    "$(CODEX_CLI_VERSION="0.125.0" eval "echo $CDX_INSTALL_LINE")"

# ============================================================
echo ""
echo "=== 31. Codex driver — agent_settings ==="

CWORK="$TMPDIR/codex-workspace"
mkdir -p "$CWORK/.git/info"
_test_home="$TMPDIR/fakehome"
mkdir -p "$_test_home"
HOME="$_test_home" agent_settings "$CWORK"

assert_eq "codex config dir created" "true" \
    "$([ -d "$_test_home/.codex" ] && echo true || echo false)"
assert_eq "codex config.toml created" "true" \
    "$([ -f "$_test_home/.codex/config.toml" ] && echo true || echo false)"
assert_contains "codex config has file store" "file" \
    "$(cat "$_test_home/.codex/config.toml")"

# 31b. AGENTS.md bridge: .claude/CLAUDE.md copied when no AGENTS.md.
CWORK_B="$TMPDIR/codex-bridge"
mkdir -p "$CWORK_B/.claude" "$CWORK_B/.git/info"
echo "# Project rules" > "$CWORK_B/.claude/CLAUDE.md"
HOME="$_test_home" agent_settings "$CWORK_B"
assert_eq "AGENTS.md created from .claude/CLAUDE.md" "true" \
    "$([ -f "$CWORK_B/AGENTS.md" ] && echo true || echo false)"
assert_eq "AGENTS.md content matches" "# Project rules" \
    "$(cat "$CWORK_B/AGENTS.md")"
assert_contains "AGENTS.md in git exclude" "AGENTS.md" \
    "$(cat "$CWORK_B/.git/info/exclude")"

# 31c. AGENTS.md bridge: CLAUDE.md at root used as fallback.
CWORK_C="$TMPDIR/codex-bridge-root"
mkdir -p "$CWORK_C/.git/info"
echo "# Root rules" > "$CWORK_C/CLAUDE.md"
HOME="$_test_home" agent_settings "$CWORK_C"
assert_eq "AGENTS.md from root CLAUDE.md" "# Root rules" \
    "$(cat "$CWORK_C/AGENTS.md")"

# 31d. AGENTS.md bridge: existing AGENTS.md not overwritten.
CWORK_D="$TMPDIR/codex-bridge-existing"
mkdir -p "$CWORK_D/.claude" "$CWORK_D/.git/info"
echo "# Codex rules" > "$CWORK_D/AGENTS.md"
echo "# Claude rules" > "$CWORK_D/.claude/CLAUDE.md"
HOME="$_test_home" agent_settings "$CWORK_D"
assert_eq "existing AGENTS.md preserved" "# Codex rules" \
    "$(cat "$CWORK_D/AGENTS.md")"

# 31e. AGENTS.md bridge: no CLAUDE.md at all, no AGENTS.md created.
CWORK_E="$TMPDIR/codex-bridge-none"
mkdir -p "$CWORK_E/.git/info"
HOME="$_test_home" agent_settings "$CWORK_E"
assert_eq "no AGENTS.md without CLAUDE.md" "false" \
    "$([ -f "$CWORK_E/AGENTS.md" ] && echo true || echo false)"

# 31f. Skills bridge: .claude/skills/ symlinked to .agents/skills/.
CWORK_F="$TMPDIR/codex-skills"
mkdir -p "$CWORK_F/.claude/skills/add-fuzz-target" "$CWORK_F/.git/info"
echo "---" > "$CWORK_F/.claude/skills/add-fuzz-target/SKILL.md"
HOME="$_test_home" agent_settings "$CWORK_F"
assert_eq "skills symlink created" "true" \
    "$([ -L "$CWORK_F/.agents/skills" ] && echo true || echo false)"
assert_eq "skills symlink target resolves" "true" \
    "$([ -f "$CWORK_F/.agents/skills/add-fuzz-target/SKILL.md" ] && echo true || echo false)"
assert_contains ".agents/ in git exclude" ".agents/" \
    "$(cat "$CWORK_F/.git/info/exclude")"

# 31g. Skills bridge: existing .agents/skills/ not overwritten.
CWORK_G="$TMPDIR/codex-skills-existing"
mkdir -p "$CWORK_G/.agents/skills/custom" "$CWORK_G/.claude/skills/other" "$CWORK_G/.git/info"
echo "custom" > "$CWORK_G/.agents/skills/custom/SKILL.md"
HOME="$_test_home" agent_settings "$CWORK_G"
assert_eq "existing .agents/skills preserved" "custom" \
    "$(cat "$CWORK_G/.agents/skills/custom/SKILL.md")"
assert_eq ".agents/skills not a symlink" "false" \
    "$([ -L "$CWORK_G/.agents/skills" ] && echo true || echo false)"

# 31h. Skills bridge: no .claude/skills/, no symlink created.
CWORK_H="$TMPDIR/codex-skills-none"
mkdir -p "$CWORK_H/.git/info"
HOME="$_test_home" agent_settings "$CWORK_H"
assert_eq "no .agents without .claude/skills" "false" \
    "$([ -d "$CWORK_H/.agents" ] && echo true || echo false)"

# 31i. Priority: .claude/CLAUDE.md wins over root CLAUDE.md.
CWORK_I="$TMPDIR/codex-priority"
mkdir -p "$CWORK_I/.claude" "$CWORK_I/.git/info"
echo "# inner" > "$CWORK_I/.claude/CLAUDE.md"
echo "# outer" > "$CWORK_I/CLAUDE.md"
HOME="$_test_home" agent_settings "$CWORK_I"
assert_eq ".claude/CLAUDE.md wins over root" "# inner" \
    "$(cat "$CWORK_I/AGENTS.md")"

# 31j. Full context: both .claude/CLAUDE.md and .claude/skills/
#      present, no AGENTS.md, no .agents/skills/ → both bridged.
CWORK_J="$TMPDIR/codex-full-both"
mkdir -p "$CWORK_J/.claude/skills/triage" "$CWORK_J/.git/info"
echo "# full rules" > "$CWORK_J/.claude/CLAUDE.md"
echo "---" > "$CWORK_J/.claude/skills/triage/SKILL.md"
HOME="$_test_home" agent_settings "$CWORK_J"
assert_eq "full: AGENTS.md bridged" "# full rules" \
    "$(cat "$CWORK_J/AGENTS.md")"
assert_eq "full: skills symlinked" "true" \
    "$([ -L "$CWORK_J/.agents/skills" ] && echo true || echo false)"
assert_eq "full: skill resolves" "---" \
    "$(cat "$CWORK_J/.agents/skills/triage/SKILL.md")"

# 31k. AGENTS.md exists + .claude/skills/ present → only skills
#      bridged, AGENTS.md untouched.
CWORK_K="$TMPDIR/codex-agents-exists-skills"
mkdir -p "$CWORK_K/.claude/skills/build-poc" "$CWORK_K/.git/info"
echo "# own agents" > "$CWORK_K/AGENTS.md"
echo "# claude" > "$CWORK_K/.claude/CLAUDE.md"
echo "---" > "$CWORK_K/.claude/skills/build-poc/SKILL.md"
HOME="$_test_home" agent_settings "$CWORK_K"
assert_eq "AGENTS.md kept, not overwritten" "# own agents" \
    "$(cat "$CWORK_K/AGENTS.md")"
assert_eq "skills still bridged" "true" \
    "$([ -L "$CWORK_K/.agents/skills" ] && echo true || echo false)"

# 31l. .claude/CLAUDE.md present + .agents/skills/ exists → only
#      AGENTS.md bridged, skills untouched.
CWORK_L="$TMPDIR/codex-claude-exists-agentskills"
mkdir -p "$CWORK_L/.claude" "$CWORK_L/.agents/skills/own" "$CWORK_L/.git/info"
echo "# project" > "$CWORK_L/.claude/CLAUDE.md"
echo "own-skill" > "$CWORK_L/.agents/skills/own/SKILL.md"
HOME="$_test_home" agent_settings "$CWORK_L"
assert_eq "AGENTS.md bridged" "# project" \
    "$(cat "$CWORK_L/AGENTS.md")"
assert_eq ".agents/skills not a symlink" "false" \
    "$([ -L "$CWORK_L/.agents/skills" ] && echo true || echo false)"
assert_eq "own skill preserved" "own-skill" \
    "$(cat "$CWORK_L/.agents/skills/own/SKILL.md")"

# 31m. Both AGENTS.md and .agents/skills/ exist → nothing bridged.
CWORK_M="$TMPDIR/codex-all-exist"
mkdir -p "$CWORK_M/.claude/skills/x" "$CWORK_M/.agents/skills/y" "$CWORK_M/.git/info"
echo "# codex agents" > "$CWORK_M/AGENTS.md"
echo "# claude" > "$CWORK_M/.claude/CLAUDE.md"
echo "x" > "$CWORK_M/.claude/skills/x/SKILL.md"
echo "y" > "$CWORK_M/.agents/skills/y/SKILL.md"
HOME="$_test_home" agent_settings "$CWORK_M"
assert_eq "all-exist: AGENTS.md untouched" "# codex agents" \
    "$(cat "$CWORK_M/AGENTS.md")"
assert_eq "all-exist: .agents/skills not symlink" "false" \
    "$([ -L "$CWORK_M/.agents/skills" ] && echo true || echo false)"
assert_eq "all-exist: own skill intact" "y" \
    "$(cat "$CWORK_M/.agents/skills/y/SKILL.md")"

# 31n. Only .claude/skills/ (no CLAUDE.md) → skills bridged,
#      no AGENTS.md created.
CWORK_N="$TMPDIR/codex-skills-only"
mkdir -p "$CWORK_N/.claude/skills/scan" "$CWORK_N/.git/info"
echo "---" > "$CWORK_N/.claude/skills/scan/SKILL.md"
HOME="$_test_home" agent_settings "$CWORK_N"
assert_eq "skills-only: no AGENTS.md" "false" \
    "$([ -f "$CWORK_N/AGENTS.md" ] && echo true || echo false)"
assert_eq "skills-only: symlink created" "true" \
    "$([ -L "$CWORK_N/.agents/skills" ] && echo true || echo false)"

# 31o. Only AGENTS.md exists, no .claude/ at all → no bridging.
CWORK_O="$TMPDIR/codex-agents-only"
mkdir -p "$CWORK_O/.git/info"
echo "# native" > "$CWORK_O/AGENTS.md"
HOME="$_test_home" agent_settings "$CWORK_O"
assert_eq "agents-only: AGENTS.md intact" "# native" \
    "$(cat "$CWORK_O/AGENTS.md")"
assert_eq "agents-only: no .agents dir" "false" \
    "$([ -d "$CWORK_O/.agents" ] && echo true || echo false)"

# 31p. .claude/CLAUDE.md + no skills, no .agents/ → only AGENTS.md
#      bridged, no .agents/ dir created.
CWORK_P="$TMPDIR/codex-claude-noskills"
mkdir -p "$CWORK_P/.claude" "$CWORK_P/.git/info"
echo "# rules" > "$CWORK_P/.claude/CLAUDE.md"
HOME="$_test_home" agent_settings "$CWORK_P"
assert_eq "noskills: AGENTS.md bridged" "# rules" \
    "$(cat "$CWORK_P/AGENTS.md")"
assert_eq "noskills: no .agents dir" "false" \
    "$([ -d "$CWORK_P/.agents" ] && echo true || echo false)"

# 31q. .agents/skills/ exists but no .claude/skills/ → untouched.
CWORK_Q="$TMPDIR/codex-agentskills-noclaudeskills"
mkdir -p "$CWORK_Q/.agents/skills/mine" "$CWORK_Q/.git/info"
echo "kept" > "$CWORK_Q/.agents/skills/mine/SKILL.md"
HOME="$_test_home" agent_settings "$CWORK_Q"
assert_eq "no-claude-skills: .agents preserved" "kept" \
    "$(cat "$CWORK_Q/.agents/skills/mine/SKILL.md")"
assert_eq "no-claude-skills: not a symlink" "false" \
    "$([ -L "$CWORK_Q/.agents/skills" ] && echo true || echo false)"

# ============================================================
echo ""
echo "=== 32. Codex driver — agent_extract_stats ==="

cat > "$TMPDIR/codex-session.jsonl" <<'EOF'
{"type":"turn.started","turn_id":"t1"}
{"type":"item.started","item":{"type":"command_execution","command":"ls -la"}}
{"type":"item.completed","item":{"type":"command_execution","command":"ls -la"}}
{"type":"turn.completed","turn_id":"t1","usage":{"input_tokens":500,"output_tokens":200,"cached_input_tokens":100}}
{"type":"turn.started","turn_id":"t2"}
{"type":"item.started","item":{"type":"file_change","file_path":"src/main.ts"}}
{"type":"item.completed","item":{"type":"file_change","file_path":"src/main.ts"}}
{"type":"turn.completed","turn_id":"t2","usage":{"input_tokens":800,"output_tokens":300,"cached_input_tokens":400}}
EOF

CSTATS=$(agent_extract_stats "$TMPDIR/codex-session.jsonl")
IFS=$'\t' read -r c_cost c_in c_out c_cache_rd c_cache_cr c_dur c_api_ms c_turns <<< "$CSTATS"

assert_eq "codex cost is 0"        "0"    "$c_cost"
assert_eq "codex tok_in summed"    "800"  "$c_in"
assert_eq "codex tok_out summed"   "500"  "$c_out"
assert_eq "codex cached summed"    "500"  "$c_cache_rd"
assert_eq "codex cache_cr"         "0"    "$c_cache_cr"
assert_eq "codex dur"              "0"    "$c_dur"
assert_eq "codex api_ms"           "0"    "$c_api_ms"
assert_eq "codex turns"            "2"    "$c_turns"

# Empty log: all zeroes.
: > "$TMPDIR/codex-empty.jsonl"
CSTATS_EMPTY=$(agent_extract_stats "$TMPDIR/codex-empty.jsonl")
IFS=$'\t' read -r c_cost c_in c_out c_cache_rd c_cache_cr c_dur c_api_ms c_turns <<< "$CSTATS_EMPTY"
assert_eq "codex empty cost"  "0" "$c_cost"
assert_eq "codex empty turns" "0" "$c_turns"

# Single turn.
cat > "$TMPDIR/codex-single.jsonl" <<'EOF'
{"type":"turn.completed","turn_id":"t1","usage":{"input_tokens":100,"output_tokens":50,"cached_input_tokens":0}}
EOF
CSTATS_S=$(agent_extract_stats "$TMPDIR/codex-single.jsonl")
IFS=$'\t' read -r c_cost c_in c_out c_cache_rd c_cache_cr c_dur c_api_ms c_turns <<< "$CSTATS_S"
assert_eq "codex single tok_in"  "100" "$c_in"
assert_eq "codex single tok_out" "50"  "$c_out"
assert_eq "codex single turns"   "1"   "$c_turns"

# ============================================================
echo ""
echo "=== 33. Codex driver — agent_detect_fatal ==="

# Fatal: turn.failed event.
cat > "$TMPDIR/codex-fatal.jsonl" <<'EOF'
{"type":"turn.failed","turn_id":"t1","error":"authentication_error: Invalid API key"}
EOF
CFATAL=$(agent_detect_fatal "$TMPDIR/codex-fatal.jsonl" 1)
assert_not_empty "codex turn.failed detected" "$CFATAL"
assert_contains "codex fatal mentions auth" "authentication_error" "$CFATAL"

# Fatal: generic error event.
cat > "$TMPDIR/codex-error.jsonl" <<'EOF'
{"type":"error","message":"model not found: gpt-99"}
EOF
CERR=$(agent_detect_fatal "$TMPDIR/codex-error.jsonl" 1)
assert_not_empty "codex error event detected" "$CERR"
assert_contains "codex error message" "model not found" "$CERR"

# Fatal: stderr error with no successful turns.
cat > "$TMPDIR/codex-stderr.jsonl" <<'EOF'
EOF
cat > "$TMPDIR/codex-stderr.jsonl.err" <<'EOF'
Error: Unauthorized - invalid API key
EOF
CSTDERR=$(agent_detect_fatal "$TMPDIR/codex-stderr.jsonl" 1)
assert_not_empty "codex stderr error detected" "$CSTDERR"
assert_contains "codex stderr mentions unauthorized" "Unauthorized" "$CSTDERR"

# Not fatal: successful turns present despite stderr noise.
cat > "$TMPDIR/codex-ok.jsonl" <<'EOF'
{"type":"turn.completed","turn_id":"t1","usage":{"input_tokens":100,"output_tokens":50,"cached_input_tokens":0}}
EOF
cat > "$TMPDIR/codex-ok.jsonl.err" <<'EOF'
Warning: something non-fatal with error word
EOF
COK=$(agent_detect_fatal "$TMPDIR/codex-ok.jsonl" 0)
assert_eq "codex ok not flagged" "" "$COK"

# Clean log: no errors.
cat > "$TMPDIR/codex-clean.jsonl" <<'EOF'
{"type":"turn.completed","turn_id":"t1","usage":{"input_tokens":200,"output_tokens":100,"cached_input_tokens":0}}
EOF
CCLEAN=$(agent_detect_fatal "$TMPDIR/codex-clean.jsonl" 0)
assert_eq "codex clean not flagged" "" "$CCLEAN"

# ============================================================
echo ""
echo "=== 33a. Codex driver — provider failure evidence ==="

_codex_evidence_home="$TMPDIR/codex-evidence-home"
mkdir -p "$_codex_evidence_home/.codex"
cat > "$_codex_evidence_home/.codex/auth.json" <<'EOF'
{"tokens":{"access_token":"fake-access-token-Task1","refresh_token":"fake-refresh-token-Task1","id_token":"fake-id-token-Task1"},"OPENAI_API_KEY":"sk-fake-auth-Task1"}
EOF

# Preserve repeated request identifiers at their distinct JSON paths and keep
# provider session IDs in the order in which Codex reported them.
cat > "$TMPDIR/codex-evidence-nested.jsonl" <<'EOF'
{"type":"thread.started","thread_id":"thread-first"}
{"type":"thread.started","thread_id":"thread-second"}
{"type":"response.failed","request_id":"req-outside-terminal"}
{"type":"turn.failed","error":{"message":"provider rejected the request","status":429,"code":"rate_limit_exceeded","request_id":"req-duplicate","details":{"request_id":"req-duplicate","trace_id":"trace-nested"}}}
EOF
CNESTED=$(HOME="$_codex_evidence_home" \
    agent_failure_evidence "$TMPDIR/codex-evidence-nested.jsonl" 1 \
    2>/dev/null || true)
assert_eq "codex failure evidence keeps nested identifiers" "true" \
    "$(jq -r '
        .schema == "swarm-core.provider-failure/v1"
        and .source == "turn.failed"
        and .http_status == 429
        and .provider_code == "rate_limit_exceeded"
        and .provider_session_ids == ["thread-first", "thread-second"]
        and ([.identifiers[] | .key]
            == ["request_id", "request_id", "request_id", "trace_id"])
        and ([.identifiers[] | .value]
            == ["req-outside-terminal", "req-duplicate", "req-duplicate", "trace-nested"])
        and ([.identifiers[] | .path] | length == 4)
    ' <<< "$CNESTED" 2>/dev/null || echo false)"

# Stderr-only provider failures retain each recognized spelling, including
# header-style x-request-id and underscore-style trace_id.
: > "$TMPDIR/codex-evidence-stderr.jsonl"
cat > "$TMPDIR/codex-evidence-stderr.jsonl.err" <<'EOF'
Error: upstream unavailable while processing PROHIBITED_PROMPT_CONTENT
request id: req-from-stderr
cf-ray: trace-from-stderr
EOF
CSTDERR_EVIDENCE=$(HOME="$_codex_evidence_home" \
    agent_failure_evidence "$TMPDIR/codex-evidence-stderr.jsonl" 1 \
    2>/dev/null || true)
assert_eq "codex failure evidence parses identifiers from all stderr lines" "true" \
    "$(jq -r '
        .source == "stderr"
        and .message == "provider service unavailable"
        and ([.identifiers[] | .key] == ["request id", "cf-ray"])
        and ([.identifiers[] | .value] == ["req-from-stderr", "trace-from-stderr"])
        and ([.identifiers[] | .source] == ["stderr", "stderr"])
        and (all(.identifiers[]; (.path | type == "string") and (.path | length > 0)))
    ' <<< "$CSTDERR_EVIDENCE" 2>/dev/null || echo false)"
assert_eq "codex stderr evidence excludes raw provider text" "no" \
    "$([[ "$CSTDERR_EVIDENCE" == *PROHIBITED_PROMPT_CONTENT* ]] \
        && echo yes || echo no)"

# Exact mounted credentials and recognizable token forms must never appear in
# either the bounded message or identifier entries.
cat > "$TMPDIR/codex-evidence-auth.jsonl" <<'EOF'
{"type":"turn.failed","error":{"message":"access fake-access-token-Task1 refresh fake-refresh-token-Task1 bearer sk-proj-token-shaped-Task1","code":"invalid_auth","request_id":"fake-refresh-token-Task1","trace_id":"trace-public"}}
EOF
CAUTH_EVIDENCE=$(HOME="$_codex_evidence_home" \
    agent_failure_evidence "$TMPDIR/codex-evidence-auth.jsonl" 1 \
    2>/dev/null || true)
assert_eq "codex failure evidence masks auth values" "true" \
    "$(jq -r --arg raw "$CAUTH_EVIDENCE" '
        (($raw | contains("fake-access-token-Task1")) | not)
        and (($raw | contains("fake-refresh-token-Task1")) | not)
        and (($raw | contains("sk-proj-token-shaped-Task1")) | not)
        and ([.identifiers[] | select(.key == "request_id")]
            == [{"key":"request_id","path":".error.request_id","source":"turn.failed","omitted":"credential_like"}])
        and ([.identifiers[] | select(.key == "trace_id") | .value] == ["trace-public"])
    ' <<< "$CAUTH_EVIDENCE" 2>/dev/null || echo false)"

cat > "$TMPDIR/codex-evidence-empty-message.jsonl" <<'EOF'
{"type":"turn.failed","error":{"message":"","status":503}}
EOF
CEMPTY_EVIDENCE=$(HOME="$_codex_evidence_home" \
    agent_failure_evidence "$TMPDIR/codex-evidence-empty-message.jsonl" 1 \
    2>/dev/null || true)
assert_eq "codex failure evidence rejects an empty message" "" \
    "$CEMPTY_EVIDENCE"

cat > "$TMPDIR/codex-evidence-malformed-terminal.jsonl" <<'EOF'
{"type":"thread.started","thread_id":"thread-malformed"}
{"type":"turn.failed","error":{"message":"truncated","request_id":"req-truncated"}
EOF
_codex_malformed_ec=0
HOME="$_codex_evidence_home" \
    agent_failure_evidence "$TMPDIR/codex-evidence-malformed-terminal.jsonl" 1 \
    >/dev/null 2>&1 || _codex_malformed_ec=$?
assert_eq "codex failure evidence rejects malformed terminal JSON" "nonzero" \
    "$([ "$_codex_malformed_ec" -ne 0 ] && echo nonzero || echo zero)"

cat > "$TMPDIR/codex-evidence-control-message.jsonl" <<'EOF'
{"type":"turn.failed","error":{"message":"line one\nline two","status":503}}
EOF
CCONTROL_EVIDENCE=$(HOME="$_codex_evidence_home" \
    agent_failure_evidence "$TMPDIR/codex-evidence-control-message.jsonl" 1 \
    2>/dev/null || true)
assert_eq "codex failure evidence rejects a control-bearing message" "" \
    "$CCONTROL_EVIDENCE"

# A completed call is not failure evidence even if stderr contains provider
# terminology or identifiers.
cat > "$TMPDIR/codex-evidence-success.jsonl" <<'EOF'
{"type":"thread.started","thread_id":"thread-success"}
{"type":"turn.completed","turn_id":"turn-success","usage":{"input_tokens":1,"output_tokens":1,"cached_input_tokens":0}}
EOF
cat > "$TMPDIR/codex-evidence-success.jsonl.err" <<'EOF'
Warning: prior retry had x-request-id: req-not-a-failure
EOF
CSUCCESS_EVIDENCE=$(HOME="$_codex_evidence_home" \
    agent_failure_evidence "$TMPDIR/codex-evidence-success.jsonl" 0 \
    2>/dev/null || true)
assert_eq "codex failure evidence excludes successful calls" "" \
    "$CSUCCESS_EVIDENCE"

# A signal-like generic exit has no provider evidence when neither stream
# contains a terminal provider failure. Empty evidence is a successful result.
cat > "$TMPDIR/codex-evidence-generic-exit.jsonl" <<'EOF'
{"type":"thread.started","thread_id":"thread-generic-exit"}
EOF
cat > "$TMPDIR/codex-evidence-generic-exit.jsonl.err" <<'EOF'
Process terminated by signal 15
EOF
_codex_generic_ec=0
CODEX_GENERIC_EVIDENCE=$(
    HOME="$_codex_evidence_home" \
        agent_failure_evidence \
        "$TMPDIR/codex-evidence-generic-exit.jsonl" 143 2>/dev/null
) || _codex_generic_ec=$?
assert_eq "codex generic exit returns successful empty evidence" "0:" \
    "${_codex_generic_ec}:${CODEX_GENERIC_EVIDENCE}"

cat > "$TMPDIR/codex-evidence-local-error.jsonl" <<'EOF'
{"type":"thread.started","thread_id":"thread-local-error"}
EOF
cat > "$TMPDIR/codex-evidence-local-error.jsonl.err" <<'EOF'
Error: failed to load local configuration
EOF
CODEX_LOCAL_EVIDENCE=$(HOME="$_codex_evidence_home" \
    agent_failure_evidence "$TMPDIR/codex-evidence-local-error.jsonl" 1 \
    2>/dev/null || true)
assert_eq "codex local stderr errors are not provider evidence" "" \
    "$CODEX_LOCAL_EVIDENCE"

# A valid message exactly at the 16 KiB boundary is retained. Malformed JSONL,
# control-bearing identifiers, and identifiers over 200 characters are not.
_boundary_message=$(jq -nr '"m" * 16384')
_overlong_identifier=$(jq -nr '"i" * 201')
printf '%s\n' '{"type":"item.completed","broken":' \
    > "$TMPDIR/codex-evidence-bounds.jsonl"
jq -cn \
    --arg message "$_boundary_message" \
    --arg control_id $'req-control-\001' \
    --arg overlong "$_overlong_identifier" \
    '{
        type: "turn.failed",
        error: {
            message: $message,
            request_id: $control_id,
            trace_id: $overlong
        }
    }' >> "$TMPDIR/codex-evidence-bounds.jsonl"
CBOUNDS_EVIDENCE=$(HOME="$_codex_evidence_home" \
    agent_failure_evidence "$TMPDIR/codex-evidence-bounds.jsonl" 1 \
    2>/dev/null || true)
assert_eq "codex failure evidence rejects malformed and overlong identifiers" "true" \
    "$(jq -r '
        (.message | length) == 16384
        and .message == ("m" * 16384)
        and .identifiers == []
    ' <<< "$CBOUNDS_EVIDENCE" 2>/dev/null || echo false)"

# Non-scalar message fields are untrusted subtrees, not text. They must never
# be stringified into evidence where prompt/tool/reasoning content could leak.
cat > "$TMPDIR/codex-evidence-object-message.jsonl" <<'EOF'
{"type":"turn.failed","error":{"message":{"prompt":"PROHIBITED_PROMPT","assistant":"PROHIBITED_ASSISTANT","tool_call":{"command":"PROHIBITED_TOOL"},"reasoning":["PROHIBITED_REASONING"]},"code":"bad_request"}}
EOF
COBJECT_MESSAGE=$(HOME="$_codex_evidence_home" \
    agent_failure_evidence "$TMPDIR/codex-evidence-object-message.jsonl" 1 \
    2>/dev/null || true)
assert_eq "codex failure evidence never stringifies message subtrees" "true" \
    "$(jq -r --arg raw "$COBJECT_MESSAGE" '
        .message == "provider error"
        and (($raw | contains("PROHIBITED_PROMPT")) | not)
        and (($raw | contains("PROHIBITED_ASSISTANT")) | not)
        and (($raw | contains("PROHIBITED_TOOL")) | not)
        and (($raw | contains("PROHIBITED_REASONING")) | not)
    ' <<< "$COBJECT_MESSAGE" 2>/dev/null || echo false)"

# Provider session IDs share the same credential boundary as identifiers:
# exact mounted credentials and recognizable token/JWT forms are dropped.
cat > "$TMPDIR/codex-evidence-secret-sessions.jsonl" <<'EOF'
{"type":"thread.started","thread_id":"thread-public"}
{"type":"thread.started","thread_id":"fake-access-token-Task1"}
{"type":"thread.started","thread_id":"sk-proj-session-secret-Task1"}
{"type":"thread.started","thread_id":"eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJzZWNyZXQifQ.signature123"}
{"type":"thread.started","thread_id":"id with spaces"}
{"type":"thread.started","thread_id":"-leading-punctuation"}
{"type":"turn.failed","error":{"message":"provider failed"}}
EOF
CSECRET_SESSIONS=$(HOME="$_codex_evidence_home" \
    agent_failure_evidence "$TMPDIR/codex-evidence-secret-sessions.jsonl" 1 \
    2>/dev/null || true)
assert_eq "codex failure evidence masks credential-like provider sessions" \
    '["thread-public"]' \
    "$(jq -c '.provider_session_ids' <<< "$CSECRET_SESSIONS" 2>/dev/null || true)"
_too_many_sessions=$(jq -nc '[range(65) | "session-\(.)"]')
if _provider_project_sessions "$_too_many_sessions" >/dev/null 2>&1; then
    _too_many_sessions_status=zero
else
    _too_many_sessions_status=nonzero
fi
assert_eq "provider session projection rejects more than 64 IDs" \
    "nonzero" "$_too_many_sessions_status"

# Structured status/code metadata accepts only bounded scalar values. Objects,
# arrays, overlong values, and credentials are omitted rather than copied.
_overlong_provider_code=$(jq -nr '"c" * 201')
jq -cn --arg secret "fake-id-token-Task1" --arg long "$_overlong_provider_code" '
    {
      type: "turn.failed",
      error: {
        message: "provider failed",
        status: {raw_status: 429, prompt: "PROHIBITED_STATUS_SUBTREE"},
        code: $secret
      },
      provider_code: $long
    }
' > "$TMPDIR/codex-evidence-metadata-bounds.jsonl"
CMETADATA_BOUNDS=$(HOME="$_codex_evidence_home" \
    agent_failure_evidence "$TMPDIR/codex-evidence-metadata-bounds.jsonl" 1 \
    2>/dev/null || true)
assert_eq "codex failure evidence bounds status and provider code" "true" \
    "$(jq -r --arg raw "$CMETADATA_BOUNDS" '
        .http_status == null
        and .provider_code == null
        and (($raw | contains("fake-id-token-Task1")) | not)
        and (($raw | contains("PROHIBITED_STATUS_SUBTREE")) | not)
    ' <<< "$CMETADATA_BOUNDS" 2>/dev/null || echo false)"

# Fake evidence is subject to the same projection contract and malformed input
# is an explicit error, never a silently empty success.
cat > "$TMPDIR/fake-provider-evidence-valid.jsonl" <<'EOF'
{"schema":"swarm-core.provider-failure/v1","source":"turn.failed","message":"bounded failure","http_status":429,"provider_code":"rate_limit","provider_session_ids":["fake-session"],"identifiers":[],"raw_event":{"prompt":"PROHIBITED_FAKE_RAW"},"unexpected":"PROHIBITED_FAKE_EXTRA"}
EOF
source "$DRIVERS_DIR/fake.sh"
CFAKE_VALID=$(SWARM_FAKE_PROVIDER_FAILURE_FILE="$TMPDIR/fake-provider-evidence-valid.jsonl" \
    agent_failure_evidence ignored.log 1 2>/dev/null || true)

_fake_missing_ec=0
CFAKE_MISSING=$(
    unset SWARM_FAKE_PROVIDER_FAILURE_FILE
    agent_failure_evidence ignored.log 1 2>/dev/null
) || _fake_missing_ec=$?
assert_eq "fake missing fixture returns successful empty evidence" "0:" \
    "${_fake_missing_ec}:${CFAKE_MISSING}"
printf '%s\n' '{"schema":"swarm-core.provider-failure/v1","source":' \
    > "$TMPDIR/fake-provider-evidence-malformed.jsonl"
_fake_malformed_ec=0
SWARM_FAKE_PROVIDER_FAILURE_FILE="$TMPDIR/fake-provider-evidence-malformed.jsonl" \
    agent_failure_evidence ignored.log 1 >/dev/null 2>&1 || _fake_malformed_ec=$?
assert_eq "fake failure evidence projects fields and rejects malformed input" "true" \
    "$(jq -nr --argjson row "${CFAKE_VALID:-null}" --arg ec "$_fake_malformed_ec" '
        ($row | keys | sort) == ([
          "http_status", "identifiers", "message", "provider_code",
          "provider_session_ids", "schema", "source"
        ] | sort)
        and (($row | tostring | contains("PROHIBITED_FAKE_RAW")) | not)
        and (($row | tostring | contains("PROHIBITED_FAKE_EXTRA")) | not)
        and ($ec != "0")
    ' 2>/dev/null || echo false)"
cat > "$TMPDIR/probe-session-auth.json" <<'EOF'
{"access_token":"thread-secret"}
EOF
CPROBE_SESSIONS=$(_provider_project_sessions \
    '["thread-safe","thread-secret","sk-proj-abcdefghijk","thread-safe"]' \
    "$TMPDIR/probe-session-auth.json")
assert_eq "provider session projection masks secrets and token shapes" \
    '["thread-safe"]' "$CPROBE_SESSIONS"

# A profile-supplied API key is active in OPENAI_API_KEY inside the container
# even when it is not present in the mounted auth JSON. It must be treated as
# an exact credential in every evidence projection.
_active_key="customCredentialValue"
_active_key_evidence=$(jq -cn --arg key "$_active_key" '{
    schema: "swarm-core.provider-failure/v1",
    source: "turn.failed",
    message: ("provider rejected " + $key),
    http_status: 401,
    provider_code: null,
    provider_session_ids: [$key, "session-safe"],
    identifiers: [{
        key: "request_id",
        path: ".error.request_id",
        source: "turn.failed",
        value: $key
    }]
}')
CACTIVE_KEY=$(OPENAI_API_KEY="$_active_key" \
    _provider_project_evidence "$_active_key_evidence" /nonexistent)
assert_eq "provider projection masks the active API key outside auth JSON" \
    '["provider rejected [REDACTED]",["session-safe"],"credential_like"]' \
    "$(jq -c '[.message,.provider_session_ids,.identifiers[0].omitted]' \
        <<< "$CACTIVE_KEY")"

source "$DRIVERS_DIR/codex-cli.sh"

# The 16 KiB limit is bytes, not Unicode code points. A multibyte message must
# remain valid UTF-8 while its encoded byte count stays within the boundary.
_multibyte_message=$(jq -nr '"é" * 9000')
jq -cn --arg message "$_multibyte_message" \
    '{type:"turn.failed", error:{message:$message}}' \
    > "$TMPDIR/codex-evidence-multibyte.jsonl"
CMULTIBYTE=$(HOME="$_codex_evidence_home" \
    agent_failure_evidence "$TMPDIR/codex-evidence-multibyte.jsonl" 1 \
    2>/dev/null || true)
_multibyte_output=$(jq -r '.message' <<< "$CMULTIBYTE" 2>/dev/null || true)
_multibyte_bytes=$(LC_ALL=C printf '%s' "$_multibyte_output" | wc -c | tr -d ' ')
assert_eq "codex failure evidence bounds multibyte messages by UTF-8 bytes" "true" \
    "$([ "$_multibyte_bytes" -le 16384 ] \
        && jq -e '.message | type == "string"' <<< "$CMULTIBYTE" >/dev/null 2>&1 \
        && echo true || echo false)"

# ============================================================
echo ""
echo "=== 34. Codex driver — agent_is_retriable ==="

cat > "$TMPDIR/codex-429.jsonl" <<'EOF'
{"type":"error","message":"429 Too many requests - rate limit exceeded"}
EOF
RETRY_OUT=$(agent_is_retriable "$TMPDIR/codex-429.jsonl" 1)
assert_not_empty "codex 429 is retriable" "$RETRY_OUT"

cat > "$TMPDIR/codex-quota.jsonl" <<'EOF'
{"type":"turn.failed","error":"quota exceeded for model gpt-5.4"}
EOF
RETRY_OUT=$(agent_is_retriable "$TMPDIR/codex-quota.jsonl" 1)
assert_not_empty "codex quota is retriable" "$RETRY_OUT"

cat > "$TMPDIR/codex-rate-stderr.jsonl" <<'EOF'
EOF
cat > "$TMPDIR/codex-rate-stderr.jsonl.err" <<'EOF'
Error: rate limit exceeded, please retry later
EOF
RETRY_OUT=$(agent_is_retriable "$TMPDIR/codex-rate-stderr.jsonl" 1)
assert_not_empty "codex rate limit in stderr is retriable" "$RETRY_OUT"

cat > "$TMPDIR/codex-auth.jsonl" <<'EOF'
{"type":"error","message":"Invalid API key"}
EOF
RETRY_OUT=$(agent_is_retriable "$TMPDIR/codex-auth.jsonl" 1)
assert_eq "codex auth not retriable" "" "$RETRY_OUT"

# ============================================================
echo ""
echo "=== 35. Codex driver — agent_docker_env ==="

CDX_ENV=$(agent_docker_env "high" "")
assert_eq "codex docker_env effort and empty access" \
    $'-e\nCODEX_EFFORT=high\n-e\nSWARM_ACCESS_PROGRAM=' "$CDX_ENV"

CDX_ENV=$(agent_docker_env "low" "")
assert_eq "codex docker_env low effort and empty access" \
    $'-e\nCODEX_EFFORT=low\n-e\nSWARM_ACCESS_PROGRAM=' "$CDX_ENV"

CDX_ENV=$(agent_docker_env "" "")
assert_eq "codex docker_env clears access program" \
    $'-e\nSWARM_ACCESS_PROGRAM=' "$CDX_ENV"

assert_eq "codex access args absent when unset" "" \
    "$(agent_codex_daybreak_args "")"
assert_eq "codex access args explicit" \
    $'--cyber-access-program\ndaybreak_blue' \
    "$(agent_codex_daybreak_args daybreak_blue)"

rc=0
agent_codex_daybreak_args unknown >/dev/null 2>&1 || rc=$?
assert_eq "codex access args reject unknown values" "1" "$rc"

CDX_RUN=$(
    _run_reaped() { printf '%s\n' "$@"; }
    SWARM_ACCESS_PROGRAM=daybreak_blue \
        agent_run "gpt-daybreak-blue-latest" "prompt" "/tmp/log"
)
assert_contains "codex run forwards explicit access program" \
    "--cyber-access-program" "$CDX_RUN"
assert_contains "codex run forwards explicit access value" \
    "daybreak_blue" "$CDX_RUN"

CDX_INTERACTIVE=$(
    codex() { printf '%s\n' "$@"; }
    SWARM_ACCESS_PROGRAM=daybreak_blue \
        agent_interactive_run "gpt-daybreak-blue-latest" ""
)
assert_contains "codex interactive forwards explicit access flag" \
    "--cyber-access-program" "$CDX_INTERACTIVE"
assert_contains "codex interactive forwards explicit access value" \
    "daybreak_blue" "$CDX_INTERACTIVE"

CDX_ENV=$(agent_docker_env "high" "daybreak_blue")
assert_eq "codex docker_env forwards effort and access program" \
    $'-e\nCODEX_EFFORT=high\n-e\nSWARM_ACCESS_PROGRAM=daybreak_blue' "$CDX_ENV"

CDX_ENV=$(agent_docker_env "" "daybreak_blue")
assert_eq "codex docker_env forwards access without effort" \
    $'-e\nSWARM_ACCESS_PROGRAM=daybreak_blue' "$CDX_ENV"

rc=0
agent_docker_env "high" unknown >/dev/null 2>&1 || rc=$?
assert_eq "codex docker_env rejects unknown access program" "1" "$rc"

# ============================================================
echo ""
echo "=== 36. Codex driver — agent_docker_auth ==="

# API key from per-agent config (explicit apikey mode).
AUTH_OUT=$(OPENAI_API_KEY="" CODEX_AUTH_JSON="/nonexistent" \
    agent_docker_auth "sk-codex-key" "" "apikey" "")
assert_contains "codex per-agent key" "OPENAI_API_KEY=sk-codex-key" "$AUTH_OUT"
assert_contains "codex per-agent label" "SWARM_AUTH_MODE=key" "$AUTH_OUT"

# API key from environment (explicit apikey mode).
AUTH_OUT=$(OPENAI_API_KEY="sk-env-key" CODEX_AUTH_JSON="/nonexistent" \
    agent_docker_auth "" "" "apikey" "")
assert_contains "codex env key" "OPENAI_API_KEY=sk-env-key" "$AUTH_OUT"
assert_contains "codex env key label" "SWARM_AUTH_MODE=key" "$AUTH_OUT"

# Per-agent overrides env.
AUTH_OUT=$(OPENAI_API_KEY="sk-env" CODEX_AUTH_JSON="/nonexistent" \
    agent_docker_auth "sk-agent" "" "apikey" "")
assert_contains "codex per-agent overrides env" "OPENAI_API_KEY=sk-agent" "$AUTH_OUT"

# No credentials at all.
AUTH_OUT=$(OPENAI_API_KEY="" CODEX_AUTH_JSON="/nonexistent" \
    agent_docker_auth "" "" "" "")
assert_contains "codex no creds has auth mode" "SWARM_AUTH_MODE=" "$AUTH_OUT"
_line_count=$(echo "$AUTH_OUT" | grep -c "OPENAI_API_KEY" || true)
assert_eq "codex no creds no key flag" "0" "$_line_count"

# ChatGPT subscription mode: mounts auth.json.
_fake_auth="$TMPDIR/fake-auth.json"
echo '{"token":"test"}' > "$_fake_auth"
AUTH_OUT=$(OPENAI_API_KEY="" CODEX_AUTH_JSON="$_fake_auth" \
    agent_docker_auth "" "" "chatgpt" "")
assert_contains "codex chatgpt mounts auth.json" "$_fake_auth" "$AUTH_OUT"
assert_contains "codex chatgpt mount flag" "--mount" "$AUTH_OUT"
assert_contains "codex chatgpt label" "SWARM_AUTH_MODE=chatgpt" "$AUTH_OUT"
_key_count=$(echo "$AUTH_OUT" | grep -c "OPENAI_API_KEY" || true)
assert_eq "codex chatgpt no api key" "0" "$_key_count"

# ChatGPT mode but auth.json missing: warns, no mount.
AUTH_OUT=$(OPENAI_API_KEY="" CODEX_AUTH_JSON="/nonexistent" \
    agent_docker_auth "" "" "chatgpt" "" 2>/dev/null)
_mount_count=$(echo "$AUTH_OUT" | grep -c "\-\-mount" || true)
assert_eq "codex chatgpt missing no mount" "0" "$_mount_count"

# Auto-detect: API key + auth.json both present.
AUTH_OUT=$(OPENAI_API_KEY="sk-both" CODEX_AUTH_JSON="$_fake_auth" \
    agent_docker_auth "" "" "" "")
assert_contains "codex auto has api key" "OPENAI_API_KEY=sk-both" "$AUTH_OUT"
assert_contains "codex auto mounts auth.json" "$_fake_auth" "$AUTH_OUT"
assert_contains "codex auto label" "SWARM_AUTH_MODE=auto" "$AUTH_OUT"

# Auto-detect: only auth.json, no key.
AUTH_OUT=$(OPENAI_API_KEY="" CODEX_AUTH_JSON="$_fake_auth" \
    agent_docker_auth "" "" "" "")
assert_contains "codex auto chatgpt-only mount" "$_fake_auth" "$AUTH_OUT"
assert_contains "codex auto chatgpt-only label" "SWARM_AUTH_MODE=chatgpt" "$AUTH_OUT"

# ============================================================
echo ""
echo "=== 37. Codex driver — activity jq filter via file boundary ==="

source "$DRIVERS_DIR/codex-cli.sh"
agent_activity_jq > "$TMPDIR/codex.jq"

CODEX_SESSION='{"type":"thread.started","thread_id":"01a2553d-e78b-7b60-bb8a-6b2ea79f5232"}'
CDX_SESSION_OUT=$(echo "$CODEX_SESSION" | \
    AGENT_ID=7 SWARM_JQ_FILTER_FILE="$TMPDIR/codex.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "codex provider session marker" \
    "Provider session: 01a2553d-e78b-7b60-bb8a-6b2ea79f5232" "$CDX_SESSION_OUT"

CODEX_SESSION_MISSING='{"type":"thread.started"}'
CDX_SESSION_MISSING_OUT=$(echo "$CODEX_SESSION_MISSING" | \
    AGENT_ID=7 SWARM_JQ_FILTER_FILE="$TMPDIR/codex.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_eq "codex missing provider session silent" "" "$CDX_SESSION_MISSING_OUT"

CODEX_SESSION_UNSAFE='{"type":"thread.started","thread_id":"id with spaces"}'
CDX_SESSION_UNSAFE_OUT=$(echo "$CODEX_SESSION_UNSAFE" | \
    AGENT_ID=7 SWARM_JQ_FILTER_FILE="$TMPDIR/codex.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_eq "codex unsafe provider session silent" "" "$CDX_SESSION_UNSAFE_OUT"

LONG_SESSION=$(printf '%*s' 201 '' | tr ' ' a)
CODEX_SESSION_LONG=$(printf \
    '{"type":"thread.started","thread_id":"%s"}' "$LONG_SESSION")
CDX_SESSION_LONG_OUT=$(echo "$CODEX_SESSION_LONG" | \
    AGENT_ID=7 SWARM_JQ_FILTER_FILE="$TMPDIR/codex.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_eq "codex overlong provider session silent" "" "$CDX_SESSION_LONG_OUT"

# Every driver owns a copy of the provider-ID validator. Exercise the whole
# contract against each copy so their accepted language cannot drift.
provider_filter_output() {
    local driver="$1" filter="$2" agent="$3" present="$4" value="${5-}" input
    if [ "$driver" = "codex" ]; then
        if [ "$present" = "yes" ]; then
            input=$(jq -cn --arg id "$value" '{type:"thread.started", thread_id:$id}')
        else
            input='{"type":"thread.started"}'
        fi
    elif [ "$present" = "yes" ]; then
        input=$(jq -cn --arg id "$value" '{type:"system", subtype:"init", session_id:$id}')
    else
        input='{"type":"system","subtype":"init"}'
    fi
    printf '%s\n' "$input" | AGENT_ID="$agent" SWARM_JQ_FILTER_FILE="$filter" \
        bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true
}

MAX_SESSION=$(printf '%*s' 200 '' | tr ' ' a)
MULTILINE_SESSION=$(printf 'safe-id\nforged-line')
for DRIVER_SPEC in \
    "claude:$TMPDIR/claude-code.jq:2" \
    "fake:$TMPDIR/fake.jq:3" \
    "codex:$TMPDIR/codex.jq:7"
do
    IFS=: read -r DRIVER_NAME DRIVER_FILTER DRIVER_AGENT <<< "$DRIVER_SPEC"
    OUT=$(provider_filter_output "$DRIVER_NAME" "$DRIVER_FILTER" "$DRIVER_AGENT" yes "a")
    assert_contains "$DRIVER_NAME provider session length 1" "Provider session: a" "$OUT"
    OUT=$(provider_filter_output "$DRIVER_NAME" "$DRIVER_FILTER" "$DRIVER_AGENT" yes "$MAX_SESSION")
    assert_contains "$DRIVER_NAME provider session length 200" "Provider session: $MAX_SESSION" "$OUT"
    OUT=$(provider_filter_output "$DRIVER_NAME" "$DRIVER_FILTER" "$DRIVER_AGENT" no)
    assert_eq "$DRIVER_NAME missing provider session silent" "" "$OUT"
    OUT=$(provider_filter_output "$DRIVER_NAME" "$DRIVER_FILTER" "$DRIVER_AGENT" yes "")
    assert_eq "$DRIVER_NAME empty provider session silent" "" "$OUT"
    OUT=$(provider_filter_output "$DRIVER_NAME" "$DRIVER_FILTER" "$DRIVER_AGENT" yes "-bad")
    assert_eq "$DRIVER_NAME invalid-leading provider session silent" "" "$OUT"
    OUT=$(provider_filter_output "$DRIVER_NAME" "$DRIVER_FILTER" "$DRIVER_AGENT" yes "id with spaces")
    assert_eq "$DRIVER_NAME spaced provider session silent" "" "$OUT"
    OUT=$(provider_filter_output "$DRIVER_NAME" "$DRIVER_FILTER" "$DRIVER_AGENT" yes "$MULTILINE_SESSION")
    assert_eq "$DRIVER_NAME multiline provider session silent" "" "$OUT"
    OUT=$(provider_filter_output "$DRIVER_NAME" "$DRIVER_FILTER" "$DRIVER_AGENT" yes "$LONG_SESSION")
    assert_eq "$DRIVER_NAME overlong provider session silent" "" "$OUT"
done

# A model-controlled summary must stay inside one activity frame. Otherwise it
# could inject a canonical provider marker that the orchestrator would trust.
assert_safe_activity_frame() {
    local label="$1" filter="$2" agent="$3" input="$4" out lines escapes
    out=$(printf '%s\n' "$input" | AGENT_ID="$agent" SWARM_JQ_FILTER_FILE="$filter" \
        bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
    assert_not_empty "$label activity emitted" "$out"
    lines=$(printf '%s\n' "$out" | wc -l | tr -d '[:space:]')
    assert_eq "$label activity is one line" "1" "$lines"
    escapes=$(printf '%s' "$out" | tr -cd '\033' | wc -c | tr -d '[:space:]')
    assert_eq "$label activity has framing escapes only" "2" "$escapes"
}

INJECTED_ACTIVITY=$(printf 'safe\n\033[33m23:56:01   agent[7] Provider session: forged')
CC_INJECT=$(jq -cn --arg value "$INJECTED_ACTIVITY" \
    '{type:"assistant",message:{content:[{type:"tool_use",name:"Read",input:{file_path:$value}}]}}')
FAKE_INJECT=$(jq -cn --arg value "$INJECTED_ACTIVITY" \
    '{type:"assistant",message:{content:[{type:"tool_use",name:$value,input:{}}]}}')
CODEX_INJECT=$(jq -cn --arg value "$INJECTED_ACTIVITY" \
    '{type:"item.started",item:{type:"web_search",query:$value}}')
AGY_INJECT=$(jq -cn --arg value "$INJECTED_ACTIVITY" \
    '{event:"step_update",step_update:{state:"DONE",step_type:"tool",tool_name:"read_file",tool_info:{parameters:{Path:$value}}}}')
source "$DRIVERS_DIR/pi.sh"
agent_activity_jq > "$TMPDIR/pi.jq"
PI_INJECT=$(jq -cn --arg value "$INJECTED_ACTIVITY" \
    '{type:"tool_execution_start",toolName:"read",args:{path:$value}}')

assert_safe_activity_frame "claude" "$TMPDIR/claude-code.jq" 2 "$CC_INJECT"
assert_safe_activity_frame "fake" "$TMPDIR/fake.jq" 3 "$FAKE_INJECT"
assert_safe_activity_frame "codex" "$TMPDIR/codex.jq" 7 "$CODEX_INJECT"
assert_safe_activity_frame "antigravity" "$TMPDIR/antigravity.jq" 7 "$AGY_INJECT"
assert_safe_activity_frame "pi" "$TMPDIR/pi.jq" 7 "$PI_INJECT"

CODEX_CMD='{"type":"item.started","item":{"type":"command_execution","command":"npm test","id":"x1","status":"in_progress","aggregated_output":"","exit_code":null}}'
CDX_CMD_OUT=$(echo "$CODEX_CMD" | \
    AGENT_ID=7 SWARM_JQ_FILTER_FILE="$TMPDIR/codex.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "codex jq command_execution" "Shell:" "$CDX_CMD_OUT"
assert_contains "codex jq command content" "npm test" "$CDX_CMD_OUT"

# file_change: path lives in .changes[].path (verified from real output).
CODEX_EDIT='{"type":"item.completed","item":{"type":"file_change","id":"x2","changes":[{"path":"/workspace/src/utils.ts","kind":"edit"}],"status":"completed"}}'
CDX_EDIT_OUT=$(echo "$CODEX_EDIT" | \
    AGENT_ID=7 SWARM_JQ_FILTER_FILE="$TMPDIR/codex.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "codex jq file_change" "Edit " "$CDX_EDIT_OUT"
assert_contains "codex jq file_change path" "/workspace/src/utils.ts" "$CDX_EDIT_OUT"

# file_change with multiple changes uses first path.
CODEX_MULTI='{"type":"item.completed","item":{"type":"file_change","id":"x3","changes":[{"path":"a.ts","kind":"add"},{"path":"b.ts","kind":"add"}],"status":"completed"}}'
CDX_MULTI_OUT=$(echo "$CODEX_MULTI" | \
    AGENT_ID=7 SWARM_JQ_FILTER_FILE="$TMPDIR/codex.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "codex jq multi file_change" "Edit a.ts" "$CDX_MULTI_OUT"

CODEX_SEARCH='{"type":"item.started","item":{"type":"web_search","query":"node.js best practices"}}'
CDX_SEARCH_OUT=$(echo "$CODEX_SEARCH" | \
    AGENT_ID=7 SWARM_JQ_FILTER_FILE="$TMPDIR/codex.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "codex jq web_search" "Search:" "$CDX_SEARCH_OUT"

CODEX_MCP='{"type":"item.completed","item":{"type":"mcp_tool_call","tool_name":"readFile"}}'
CDX_MCP_OUT=$(echo "$CODEX_MCP" | \
    AGENT_ID=7 SWARM_JQ_FILTER_FILE="$TMPDIR/codex.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_contains "codex jq mcp_tool_call" "MCP:" "$CDX_MCP_OUT"

# agent_message events should be silently skipped.
CODEX_MSG='{"type":"item.completed","item":{"type":"agent_message","id":"x4","text":"Done."}}'
CDX_MSG_OUT=$(echo "$CODEX_MSG" | \
    AGENT_ID=7 SWARM_JQ_FILTER_FILE="$TMPDIR/codex.jq" \
    bash "$FILTER_DIR/activity-filter.sh" 2>/dev/null || true)
assert_eq "codex jq agent_message silent" "" "$CDX_MSG_OUT"

# ============================================================
echo ""
echo "=== 38. Codex driver in config parsing ==="

cat > "$TMPDIR/codex_cfg.json" <<'EOF'
{
  "prompt": "p.md",
  "driver": "codex-cli",
  "agents": [
    { "count": 1, "model": "gpt-5.4" },
    { "count": 1, "model": "claude-opus-4-6", "driver": "claude-code" }
  ]
}
EOF

TOP_DRIVER=$(jq -r '.driver // "claude-code"' "$TMPDIR/codex_cfg.json")
assert_eq "codex top-level driver" "codex-cli" "$TOP_DRIVER"

AGENTS=$(jq -r '.driver as $dd | .agents[] |
    (.driver // $dd // "claude-code")' "$TMPDIR/codex_cfg.json")
LINE1=$(echo "$AGENTS" | sed -n '1p')
LINE2=$(echo "$AGENTS" | sed -n '2p')
assert_eq "codex agent1 inherits top driver" "codex-cli"   "$LINE1"
assert_eq "codex agent2 per-agent driver"    "claude-code" "$LINE2"

# ============================================================
echo ""
echo "=== 39. _common.sh — process group reaper (_run_reaped) ==="

# Agent CLIs commonly spawn helper children (MCP servers, reasoning
# workers, IPC brokers) that inherit stdout. When the CLI's main
# process exits without waiting, those children hold the pipe to
# the downstream activity-filter, which wedges the harness until
# the container is externally killed. _run_reaped puts each CLI in
# its own process group so the harness can SIGKILL the group after
# the main process exits, releasing surviving descendants' FDs.

source "$DRIVERS_DIR/_common.sh"

# --- Structural: helper is defined and callable.
assert_eq "_run_reaped is defined" "function" \
    "$(type -t _run_reaped || echo missing)"

# --- Structural: real-CLI drivers call the helper, and the bare
# `| stdbuf -oL tee "$logfile"` form is absent. Pin both per
# driver. fake.sh is intentionally exempt -- it emits synthetic
# JSONL inline and never spawns external children.
for _drv in claude-code codex-cli antigravity-cli; do
    assert_eq "$_drv: adopts _run_reaped" "1" \
        "$(grep -cE '^[[:space:]]*_run_reaped "\$logfile"' "$DRIVERS_DIR/$_drv.sh")"
    assert_eq "$_drv: drops bare tee pipe" "0" \
        "$(grep -cE 'stdbuf -oL tee "\$logfile"' "$DRIVERS_DIR/$_drv.sh" || true)"
done

# --- Behavioral tests below require `setsid`, `stdbuf`, and `timeout`
# on the host (all GNU utilities). Stock macOS ships none of them, so
# skip these assertions when they're missing. The structural pins above
# prevent silent regressions; the behavioural tests provide end-to-end
# confidence on Linux CI.
if ! command -v setsid >/dev/null 2>&1 \
        || ! command -v stdbuf >/dev/null 2>&1 \
        || ! command -v timeout >/dev/null 2>&1; then
    echo "  SKIP: reaper behavioural tests (setsid/stdbuf/timeout unavailable)"
else
    # --- Behavioral: fake CLI that forks a surviving child and exits.
    # Without reaping, the child's stdout FD would keep the pipeline
    # blocked. With reaping, the pipeline drains immediately and the
    # CLI's exit code is propagated.  Sleep duration is deliberately
    # oddball so the cleanup pkill can match it unambiguously.
    cat > "$TMPDIR/reap_cli.sh" <<'CLI'
#!/bin/bash
echo "$2"
( sleep 31337 ) &
exit "${1:-0}"
CLI
    chmod +x "$TMPDIR/reap_cli.sh"

    # Exit-0 path: pipeline drains, stdout tee'd, exit code preserved.
    # The timeout bounds a process-group regression without making
    # normal elapsed time part of the assertion.
    _reap_ec=0
    timeout --kill-after=5 30 bash -c \
        'source "$1"; shift; _run_reaped "$@"' \
        _ "$DRIVERS_DIR/_common.sh" "$TMPDIR/reap_zero.log" \
        "$TMPDIR/reap_cli.sh" 0 "hello from CLI" || _reap_ec=$?

    assert_eq "reaped run: exit code preserved (0)" "0" "$_reap_ec"
    assert_eq "reaped run: stdout captured in logfile" "hello from CLI" \
        "$(cat "$TMPDIR/reap_zero.log")"

    # Non-zero exit path: exit code is likewise propagated.
    # `|| _reap_ec=$?` keeps set -e from aborting the test script.
    _reap_ec=0
    timeout --kill-after=5 30 bash -c \
        'source "$1"; shift; _run_reaped "$@"' \
        _ "$DRIVERS_DIR/_common.sh" "$TMPDIR/reap_nz.log" \
        "$TMPDIR/reap_cli.sh" 42 "boom" || _reap_ec=$?
    assert_eq "reaped run: non-zero exit preserved (42)" "42" "$_reap_ec"

    # --- Defensive cleanup: if the kill-group regressed, sweep any
    # orphan `sleep 31337` so CI doesn't leak processes.
    pkill -f 'sleep 31337' 2>/dev/null || true
fi

# ============================================================
echo ""
echo "=== 40. _common.sh — activity watchdog (_reap_watchdog) ==="

# _run_reaped's process-group kill only fires *after* wait returns.
# When the CLI itself is alive but deadlocked (stuck model request,
# blocked MCP tool, infinite I/O wait) the wait never returns and
# the group kill never runs -- empirically observed as "silence for
# 4h22m until external docker stop" on codex-cli swarms.
#
# 0.20.5 adds _reap_watchdog: a sibling background process that
# polls the logfile's mtime every 10s.  If SWARM_ACTIVITY_TIMEOUT
# is a positive integer and the logfile hasn't advanced in that
# many seconds, SIGTERM the CLI's process group (10s grace, then
# SIGKILL).  Opt-in via SWARM_ACTIVITY_TIMEOUT so operators who
# haven't observed the hang don't get surprise kills.
#
# §40a pins the structural invariants of the watchdog and its
# integration with _run_reaped.  §40b rehearses the full
# start-timeout-kill sequence against a synthetic deadlocked CLI
# so the watchdog's end-to-end effect is exercised too.

COMMON_FILE="$DRIVERS_DIR/_common.sh"

# --- §40a. Structural pins against lib/drivers/_common.sh.

assert_eq "watchdog function is defined" "1" \
    "$(grep -cE '^_reap_watchdog\(\) \{' "$COMMON_FILE")"

# Polling interval is configurable via SWARM_ACTIVITY_POLL; the
# default of 10s is short enough to react, long enough to stay
# invisible on a chatty CLI.  Tests set it to 1s to keep the
# behavioural suite under a few seconds.
assert_eq "watchdog reads SWARM_ACTIVITY_POLL knob" "1" \
    "$(grep -cE 'SWARM_ACTIVITY_POLL:-10' "$COMMON_FILE")"
assert_eq "watchdog sleeps for the configured poll interval" "1" \
    "$(grep -cE 'sleep "\$_poll"' "$COMMON_FILE")"

# Same pattern for the SIGTERM -> SIGKILL grace window.  Exposing
# it (vs hardcoding 10s) matters for tests, which exercise the
# full escalation in ~2s.
assert_eq "watchdog reads SWARM_WATCHDOG_GRACE knob" "1" \
    "$(grep -cE 'SWARM_WATCHDOG_GRACE:-10' "$COMMON_FILE")"

# Post-SIGTERM: poll-and-exit-early rather than a fixed sleep,
# so a process that honoured SIGTERM doesn't force the whole
# harness to wait out the grace window.
assert_eq "watchdog polls for SIGTERM effect rather than fixed sleep" "1" \
    "$(grep -cE 'for _i in \$\(seq 1 "\$_grace"\); do' "$COMMON_FILE")"

# The mtime probe uses GNU stat first (-c %Y) with a BSD fallback
# (-f %m), so the helper is exercised the same way on macOS CI
# and on the Linux production container.  Three hits each: the
# preamble comment, the _last_mtime seed, and the per-poll read.
assert_eq "watchdog uses GNU stat -c %Y (preamble + seed + poll)" "3" \
    "$(grep -cE 'stat -c %Y' "$COMMON_FILE")"
assert_eq "watchdog falls back to BSD stat -f %m (preamble + seed + poll)" "3" \
    "$(grep -cE 'stat -f %m' "$COMMON_FILE")"

# SIGTERM-then-SIGKILL escalation.  _run_reaped contributes its
# own `kill -KILL` after wait (the §39 group kill), so the -KILL
# count here is 2 -- both are essential and dropping either
# regresses a fix.
assert_eq "watchdog escalates with SIGTERM first" "1" \
    "$(grep -cE 'kill -TERM -- "-\$_cmd_pid"' "$COMMON_FILE")"
assert_eq "both watchdog and _run_reaped group-SIGKILL on failure" "2" \
    "$(grep -cE 'kill -KILL -- "-\$_cmd_pid"' "$COMMON_FILE")"

# _run_reaped must gate on SWARM_ACTIVITY_TIMEOUT (opt-in knob);
# any value that isn't a strict positive integer disables it.
assert_eq "_run_reaped reads SWARM_ACTIVITY_TIMEOUT" "1" \
    "$(grep -cE 'SWARM_ACTIVITY_TIMEOUT:-0' "$COMMON_FILE")"
assert_eq "_run_reaped validates timeout as integer" "1" \
    "$(grep -cE '\[\[ "\$_wd_timeout" =~ \^\[0-9\]\+\$ \]\]' "$COMMON_FILE")"

# Watchdog is spawned in the background alongside the CLI with
# its diagnostics tee'd into the CLI's stderr file so callers
# that redirected their own stderr still get the kill record.
# The `&` terminator lives on its own line; pin the invocation
# and the stderr redirect independently.
assert_eq "_run_reaped invokes _reap_watchdog with the trio" "1" \
    "$(grep -cE '_reap_watchdog "\$logfile" "\$_cmd_pid" "\$_wd_timeout"' "$COMMON_FILE")"
assert_eq "_run_reaped tees watchdog stderr next to CLI stderr" "1" \
    "$(grep -cE '2>>"\$\{logfile\}\.err" &' "$COMMON_FILE")"
assert_eq "_run_reaped kills watchdog after wait" "1" \
    "$(grep -cE 'kill "\$_wd_pid" 2>/dev/null' "$COMMON_FILE")"
assert_eq "_run_reaped reaps watchdog after kill" "1" \
    "$(grep -cE 'wait "\$_wd_pid" 2>/dev/null' "$COMMON_FILE")"

# --- §40b. Behavioral: a deadlocked CLI is force-killed by the
# watchdog.
#
# Skips on hosts without setsid/stdbuf/timeout -- the structural
# pins above are the main regression guard; the behavioural test
# provides live coverage on Linux CI. We use the shortest supported
# polling and grace intervals to keep the suite quick.

# Small helper to count matches without tripping assert_eq with
# grep's noisy `0 + exit 1 + || echo 0` behaviour (which was
# double-counting zeros in an earlier iteration).
_wd_count() {
    local _pat="$1" _file="$2"
    if [ ! -f "$_file" ]; then echo 0; return; fi
    grep -cE "$_pat" "$_file" 2>/dev/null || true
}

if ! command -v setsid >/dev/null 2>&1 \
        || ! command -v stdbuf >/dev/null 2>&1 \
        || ! command -v timeout >/dev/null 2>&1; then
    echo "  SKIP: watchdog behavioural test (setsid/stdbuf/timeout unavailable)"
else
    # Synthetic CLI: emits one line, then sleeps indefinitely.
    # The log mtime will freeze after the initial write and the
    # watchdog must then escalate.  Sleep duration is oddball for
    # unambiguous cleanup matching.
    cat > "$TMPDIR/wd_cli.sh" <<'CLI'
#!/bin/bash
echo "alive"
sleep 98765
CLI
    chmod +x "$TMPDIR/wd_cli.sh"

    # Drive the full watchdog escalation:
    #   POLL=1 grace=1 timeout=2 → first poll at t=1s (initial
    #   "alive" write advances _last_mtime), second poll at t=2s
    #   (mtime stale for ≥2s → SIGTERM → the bash default handler
    #   exits → the grace loop returns early).  End-to-end ~2-3s.
    # The outer timeout bounds a regression without making normal
    # elapsed time an assertion.
    _wd_ec=0
    SWARM_ACTIVITY_TIMEOUT=2 \
    SWARM_ACTIVITY_POLL=1 \
    SWARM_WATCHDOG_GRACE=1 \
        timeout --kill-after=5 30 bash -c \
        'source "$1"; shift; _run_reaped "$@"' \
        _ "$COMMON_FILE" "$TMPDIR/wd_run.log" "$TMPDIR/wd_cli.sh" \
        >/dev/null 2>&1 || _wd_ec=$?

    assert_eq "watchdog propagates SIGTERM exit (143)" "143" "$_wd_ec"

    # The watchdog's diagnostic line lands on stderr, which
    # _run_reaped redirects to <logfile>.err.  Its presence is
    # proof the watchdog actually fired (rather than the CLI
    # exiting spontaneously for some unrelated reason).
    assert_eq "watchdog logs its own kill decision" "1" \
        "$(_wd_count '\[swarm watchdog\] no log activity' \
            "$TMPDIR/wd_run.log.err")"

    # Sanity: the CLI's initial "alive" line did make it through
    # the tee pipe before the watchdog fired.
    assert_eq "pre-kill output still tee'd to logfile" "alive" \
        "$(head -1 "$TMPDIR/wd_run.log" 2>/dev/null)"

    # --- Watchdog must stay dormant when the knob is unset or
    # non-numeric. Run a short well-behaved CLI and verify the
    # watchdog does not alter its observable behavior.
    cat > "$TMPDIR/wd_quick.sh" <<'CLI'
#!/bin/bash
echo "done"
exit 0
CLI
    chmod +x "$TMPDIR/wd_quick.sh"

    unset SWARM_ACTIVITY_TIMEOUT SWARM_ACTIVITY_POLL SWARM_WATCHDOG_GRACE
    _wd_ec=0
    _run_reaped "$TMPDIR/wd_quick.log" "$TMPDIR/wd_quick.sh" \
        >/dev/null 2>&1 || _wd_ec=$?
    assert_eq "unset timeout: exit code preserved (0)" "0" "$_wd_ec"
    assert_eq "unset timeout: stdout captured" "done" \
        "$(cat "$TMPDIR/wd_quick.log")"
    assert_eq "unset timeout: no watchdog diagnostics" "0" \
        "$(_wd_count 'swarm watchdog' "$TMPDIR/wd_quick.log.err")"

    # Non-integer value must degrade to disabled, not crash.
    _wd_ec=0
    SWARM_ACTIVITY_TIMEOUT="nonsense" \
        _run_reaped "$TMPDIR/wd_bad.log" "$TMPDIR/wd_quick.sh" \
        >/dev/null 2>&1 || _wd_ec=$?
    assert_eq "non-integer timeout: run succeeds" "0" "$_wd_ec"
    assert_eq "non-integer timeout: no watchdog diagnostics" "0" \
        "$(_wd_count 'swarm watchdog' "$TMPDIR/wd_bad.log.err")"

    # Defensive cleanup: any leaked `sleep 98765` from a regression
    # must not survive the test.
    pkill -f 'sleep 98765' 2>/dev/null || true
fi

# ============================================================
echo ""
echo "==============================="
echo "  ${PASS} passed, ${FAIL} failed"
echo "==============================="

[ "$FAIL" -eq 0 ]
