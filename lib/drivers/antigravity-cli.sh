#!/bin/bash
# shellcheck disable=SC2034
# Agent driver: Antigravity CLI.
# Implements the role interface for Google's Antigravity CLI (agy).

# shellcheck source=_common.sh
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

agent_default_model() { echo "gemini-2.5-pro"; }
agent_name()    { echo "Antigravity CLI"; }
agent_cmd()     { echo "agy"; }

agent_version() {
    local v
    v=$(agy --version 2>/dev/null || echo "unknown")
    echo "${v%% *}"
}

# Run one agent session.
# Args: <model> <prompt_text> <logfile> [append_system_prompt_file].
agent_run() {
    local model="$1" prompt_text="$2" logfile="$3"
    local append_file="${4:-}"

    # Antigravity CLI reads GEMINI.md and AGENTS.md from the workspace root.
    if [ -n "$append_file" ] && [ -f "$append_file" ]; then
        cp "$append_file" /workspace/GEMINI.md 2>/dev/null || true
    fi

    local -a args=(
        -p "$prompt_text"
        --model "$model"
        --dangerously-skip-permissions
        --output-format stream-json
    )
    if [ -n "${ANTIGRAVITY_EFFORT:-}" ]; then
        args+=(--effort "$ANTIGRAVITY_EFFORT")
    fi

    # _run_reaped puts agy in its own process group and SIGKILLs the group
    # after the main process exits, so any helper subprocesses that inherit
    # stdout cannot keep the downstream activity-filter pipeline blocked.
    _run_reaped "$logfile" agy "${args[@]}"
}

# Start Antigravity CLI's native interactive UI.
# Args: <model> <prompt_file> [append_system_prompt_file].
agent_interactive_run() {
    local model="$1" prompt_file="${2:-}" append_file="${3:-}"

    if [ -n "$append_file" ] && [ -f "$append_file" ]; then
        cp "$append_file" /workspace/GEMINI.md 2>/dev/null || true
    fi

    local -a args=(
        --model "$model"
        --dangerously-skip-permissions
    )
    if [ -n "${ANTIGRAVITY_EFFORT:-}" ]; then
        args+=(--effort "$ANTIGRAVITY_EFFORT")
    fi

    if [ -n "$prompt_file" ] && [ -f "$prompt_file" ]; then
        printf 'Profile prompt is available at %s\n' "$prompt_file"
    fi

    agy "${args[@]}"
}

# Write agent-specific settings into the user home directory.
# Headless API-key authentication requires modelProvider="gemini" in
# ~/.gemini/antigravity-cli/settings.json alongside GEMINI_API_KEY.
agent_settings() {
    local _workspace="$1"
    local agy_home="${HOME}/.gemini/antigravity-cli"
    mkdir -p "$agy_home" 2>/dev/null \
        || { sudo mkdir -p "$agy_home" \
             && sudo chown "$(id -u):$(id -g)" "$agy_home"; }
    cat > "${agy_home}/settings.json" <<'SETTINGS'
{"modelProvider":"gemini"}
SETTINGS
}

# Extract stats from an Antigravity CLI stream-json result event.
# The terminal result event shape is:
#   {"event":"result","result":{"status":"SUCCESS","duration_seconds":6.88,
#    "num_turns":1,"usage":{"input_tokens":N,"output_tokens":N,
#    "cache_read_tokens":N}}}
agent_extract_stats() {
    local logfile="$1"
    local result_line
    result_line=$(grep '"event"[[:space:]]*:[[:space:]]*"result"' \
        "$logfile" 2>/dev/null | tail -1 || true)
    if [ -z "$result_line" ]; then
        printf "0\t0\t0\t0\t0\t0\t0\t0"
        return
    fi
    local cost tok_in tok_out cached dur turns
    cost=0
    tok_in=$(echo "$result_line" \
        | jq -r '.result.usage.input_tokens // 0' 2>/dev/null || true)
    tok_in="${tok_in:-0}"
    tok_out=$(echo "$result_line" \
        | jq -r '.result.usage.output_tokens // 0' 2>/dev/null || true)
    tok_out="${tok_out:-0}"
    cached=$(echo "$result_line" \
        | jq -r '.result.usage.cache_read_tokens // 0' 2>/dev/null || true)
    cached="${cached:-0}"
    dur=$(echo "$result_line" \
        | jq -r '((.result.duration_seconds // 0) * 1000 | floor)' \
            2>/dev/null || true)
    dur="${dur:-0}"
    turns=$(echo "$result_line" \
        | jq -r '.result.num_turns // 0' 2>/dev/null || true)
    turns="${turns:-0}"
    # Map to standard 8-field format:
    # cost, tok_in, tok_out, cache_rd, cache_cr, dur, api_ms, turns.
    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s" \
        "$cost" "$tok_in" "$tok_out" "$cached" "0" "$dur" "$dur" "$turns"
}

# Return the jq program for parsing activity from stream-json.
agent_activity_jq() {
    cat <<'JQ'
def truncate(n):
  if length > n then .[:n-3] + "..." else . end;

def safe_text:
  tostring | gsub("[[:cntrl:]]"; " ");

def first_line:
  split("\n")[0] // .;

def ts:
  now | strftime("%H:%M:%S");

def prefix:
  "\u001b[33m\(ts)   agent[\($id)]";

def reset:
  "\u001b[0m";

fromjson? // empty |
select(.event == "step_update") |
.step_update |
if .step_type == "thought" and .state == "DONE" then
  "\(prefix) Think: "
  + ((.text_delta // .content // "") | first_line | safe_text | truncate(80)) + reset
elif .step_type == "tool" and .state == "DONE" then
  ((.tool_name // .tool_info.name // "unknown") | safe_text) as $name |
  (.tool_info.parameters // {}) as $p |
  if $name == "run_command" or $name == "run_shell_command" then
    "\(prefix) Shell: "
    + (($p.CommandLine // $p.command // "") | first_line | safe_text | truncate(80))
    + reset
  elif $name == "read_file" then
    "\(prefix) Read " + (($p.Path // $p.file_path // $p.path // "") | safe_text) + reset
  elif $name == "write_file" or $name == "write_to_file" then
    "\(prefix) Write " + (($p.Path // $p.file_path // $p.path // "") | safe_text) + reset
  elif $name == "edit_file" then
    "\(prefix) Edit " + (($p.Path // $p.file_path // $p.path // "") | safe_text) + reset
  elif $name == "list_dir" or $name == "list_directory" then
    "\(prefix) List "
    + (($p.DirectoryPath // $p.dir_path // $p.path // "") | safe_text) + reset
  elif $name == "grep_search" then
    "\(prefix) Grep " + (($p.Query // $p.pattern // "") | safe_text) + reset
  elif $name == "find_by_name" then
    "\(prefix) Find " + (($p.Pattern // $p.pattern // "") | safe_text) + reset
  else
    "\(prefix) " + $name + reset
  end
else empty
end
JQ
}

# Detect fatal errors in an Antigravity CLI session log.
# Checks the terminal result event for ERROR status or an error message.
# Tool-level errors in step_update.tool_info.error are ignored.
agent_detect_fatal() {
    local logfile="$1"

    local result_line
    result_line=$(grep '"event"[[:space:]]*:[[:space:]]*"result"' \
        "$logfile" 2>/dev/null | tail -1 || true)
    if [ -z "$result_line" ]; then
        return
    fi

    local status err_msg
    status=$(echo "$result_line" \
        | jq -r '.result.status // ""' 2>/dev/null || true)
    err_msg=$(echo "$result_line" \
        | jq -r '.result.error // ""' 2>/dev/null || true)

    if [ "$status" = "ERROR" ] || [ -n "$err_msg" ]; then
        local msg="${err_msg:-unknown API error}"
        # Enrich with retry delay from stderr if available.
        if [ -f "${logfile}.err" ]; then
            local retry
            retry=$(grep -o 'retry in [^.]*' "${logfile}.err" \
                2>/dev/null | head -1 || true)
            if [ -n "$retry" ]; then
                msg="${msg} (${retry})"
            fi
        fi
        echo "$msg"
    fi
}

# Detect retriable errors (rate limits, quota exhaustion).
# Returns non-empty string if the error is retriable, empty if fatal.
# Args: <logfile> <exit_code>.
agent_is_retriable() {
    local logfile="$1"
    grep -qi 'RESOURCE_EXHAUSTED\|429.*Too many\|Too many requests' \
        "$logfile" 2>/dev/null && echo "rate_limited" && return
    if [ -f "${logfile}.err" ]; then
        grep -qi 'rate.limit\|quota\|retry in\|too many requests' \
            "${logfile}.err" 2>/dev/null && echo "rate_limited" && return
    fi
    return 0
}

# Map generic config to agent-specific Docker env vars.
# Args: <effort> [access_program].
# Prints -e flags for docker run (one flag per line).
agent_docker_env() {
    local effort="${1:-}"
    _agent_access_program_none "${2:-}" || return 1
    if [ -n "$effort" ]; then
        printf -- '-e\nANTIGRAVITY_EFFORT=%s\n' "$effort"
    fi
    printf -- '-e\nSWARM_ACCESS_PROGRAM=\n'
}

# Resolve auth credentials and emit Docker -e flags.
# Args: <api_key> <auth_token> <auth_mode> <base_url>.
# Reads host env: GEMINI_API_KEY, GOOGLE_GEMINI_BASE_URL.
agent_docker_auth() {
    local api_key="$1"
    # auth_token=$2, auth_mode=$3 -- unused.
    local base_url="${4:-}"

    if [ -n "$base_url" ]; then
        printf -- '-e\nGOOGLE_GEMINI_BASE_URL=%s\n' "$base_url"
    elif [ -n "${GOOGLE_GEMINI_BASE_URL:-}" ]; then
        printf -- '-e\nGOOGLE_GEMINI_BASE_URL=%s\n' \
            "$GOOGLE_GEMINI_BASE_URL"
    fi

    local label=""
    local key="${api_key:-${GEMINI_API_KEY:-}}"
    if [ -n "$key" ]; then
        printf -- '-e\nGEMINI_API_KEY=%s\n' "$key"
        label="key"
    fi

    printf -- '-e\nSWARM_AUTH_MODE=%s\n' "$label"
}

# Dockerfile fragment to install this agent's CLI.
agent_install_cmd() {
    cat <<'INSTALL'
RUN curl -fsSL https://antigravity.google/cli/install.sh -o /tmp/agy-install.sh \
    && bash /tmp/agy-install.sh \
    && rm /tmp/agy-install.sh
ENV PATH="/home/agent/.local/bin:${PATH}"
INSTALL
}
