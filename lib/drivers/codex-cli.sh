#!/bin/bash
# shellcheck disable=SC2034
# Agent driver: OpenAI Codex CLI
# Implements the role interface for OpenAI's Codex CLI.

# shellcheck source=_common.sh
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

agent_default_model() { echo "gpt-5.4"; }
agent_name()    { echo "Codex CLI"; }
agent_cmd()     { echo "codex"; }

agent_version() {
    local v
    v=$(codex --version 2>/dev/null || echo "unknown")
    # `codex --version` prints "codex-cli 0.120.0"; extract the number.
    v="${v##* }"
    echo "${v:-unknown}"
}

agent_codex_daybreak_args() {
    local access_program="${1:-}"
    case "$access_program" in
        "") ;;
        daybreak_blue)
            printf '%s\n' '--cyber-access-program' 'daybreak_blue' ;;
        *)
            echo "ERROR: unsupported Codex access_program:" \
                 "${access_program}." >&2
            return 1 ;;
    esac
}

# Run one agent session.
# Args: <model> <prompt_text> <logfile> [append_system_prompt_file]
agent_run() {
    local model="$1" prompt_text="$2" logfile="$3"
    local append_file="${4:-}"

    # Prepend system instructions directly into the prompt.
    # codex exec with --skip-git-repo-check may not load
    # .codex/instructions.md, so inline them to be safe.
    if [ -n "$append_file" ] && [ -f "$append_file" ]; then
        prompt_text="$(cat "$append_file")"$'\n\n'"$prompt_text"
    fi

    local effort_args=()
    if [ -n "${CODEX_EFFORT:-}" ]; then
        effort_args=(-c "model_reasoning_effort=\"${CODEX_EFFORT}\"")
    fi
    local daybreak_args=() daybreak_arg
    agent_codex_daybreak_args "${SWARM_ACCESS_PROGRAM:-}" \
        >/dev/null || return 1
    while IFS= read -r daybreak_arg; do
        daybreak_args+=("$daybreak_arg")
    done < <(agent_codex_daybreak_args "${SWARM_ACCESS_PROGRAM:-}")

    # _run_reaped puts codex in its own process group and SIGKILLs
    # the group after codex exits, so surviving children (MCP
    # servers, reasoning workers) can't keep the downstream
    # activity-filter pipeline blocked by holding stdout.
    _run_reaped "$logfile" codex exec \
        --dangerously-bypass-approvals-and-sandbox \
        -m "$model" \
        --json \
        --skip-git-repo-check \
        "${effort_args[@]+"${effort_args[@]}"}" \
        "${daybreak_args[@]+"${daybreak_args[@]}"}" \
        "$prompt_text"
}

# Start Codex CLI's native interactive UI.
# Args: <model> <prompt_file> [append_system_prompt_file]
agent_interactive_run() {
    local model="$1" prompt_file="${2:-}" append_file="${3:-}"

    if [ -n "$append_file" ] && [ -f "$append_file" ] \
            && [ ! -f /workspace/AGENTS.md ]; then
        cp "$append_file" /workspace/AGENTS.md 2>/dev/null || true
        mkdir -p /workspace/.git/info
        echo "AGENTS.md" >> /workspace/.git/info/exclude
    fi

    local effort_args=()
    if [ -n "${CODEX_EFFORT:-}" ]; then
        effort_args=(-c "model_reasoning_effort=\"${CODEX_EFFORT}\"")
    fi
    local daybreak_args=() daybreak_arg
    agent_codex_daybreak_args "${SWARM_ACCESS_PROGRAM:-}" \
        >/dev/null || return 1
    while IFS= read -r daybreak_arg; do
        daybreak_args+=("$daybreak_arg")
    done < <(agent_codex_daybreak_args "${SWARM_ACCESS_PROGRAM:-}")

    if [ -n "$prompt_file" ] && [ -f "$prompt_file" ]; then
        printf 'Profile prompt is available at %s\n' "$prompt_file"
    fi

    codex \
        --dangerously-bypass-approvals-and-sandbox \
        -m "$model" \
        --skip-git-repo-check \
        "${effort_args[@]+"${effort_args[@]}"}" \
        "${daybreak_args[@]+"${daybreak_args[@]}"}"
}

# Issue the bounded, harmless provider probe and retain its JSONL stream.
# Args: <model> <output_log>
agent_probe() {
    local model="$1" output_log="$2"
    local effort_args=()
    if [ -n "${CODEX_EFFORT:-}" ]; then
        effort_args=(-c "model_reasoning_effort=\"${CODEX_EFFORT}\"")
    fi
    local access_args=() access_arg
    agent_codex_daybreak_args "${SWARM_ACCESS_PROGRAM:-}" \
        >/dev/null || return 1
    while IFS= read -r access_arg; do
        access_args+=("$access_arg")
    done < <(agent_codex_daybreak_args "${SWARM_ACCESS_PROGRAM:-}")

    _run_reaped "$output_log" codex exec \
        --dangerously-bypass-approvals-and-sandbox \
        -m "$model" \
        --json \
        --skip-git-repo-check \
        "${effort_args[@]+"${effort_args[@]}"}" \
        "${access_args[@]+"${access_args[@]}"}" \
        "Reply with OK only."
}

# Write agent-specific settings and authenticate.
# Config goes to ~/.codex/ (where Codex CLI looks by default),
# NOT /workspace/.codex/ (which is only for instructions.md).
agent_settings() {
    local _workspace="$1"
    local codex_home="${HOME}/.codex"
    mkdir -p "$codex_home" 2>/dev/null \
        || { sudo mkdir -p "$codex_home" && sudo chown "$(id -u):$(id -g)" "$codex_home"; }

    cat > "${codex_home}/config.toml" <<'TOML'
cli_auth_credentials_store = "file"
TOML

    # Codex reads AGENTS.md for project instructions, not
    # .claude/CLAUDE.md.  Bridge the gap when AGENTS.md is absent.
    if [ ! -f "${_workspace}/AGENTS.md" ]; then
        local _src=""
        [ -f "${_workspace}/.claude/CLAUDE.md" ] \
            && _src="${_workspace}/.claude/CLAUDE.md"
        [ -z "$_src" ] && [ -f "${_workspace}/CLAUDE.md" ] \
            && _src="${_workspace}/CLAUDE.md"
        if [ -n "$_src" ]; then
            cp "$_src" "${_workspace}/AGENTS.md"
            mkdir -p "${_workspace}/.git/info"
            echo "AGENTS.md" >> "${_workspace}/.git/info/exclude"
        fi
    fi

    # Codex reads skills from .agents/skills/, not .claude/skills/.
    # Symlink when the Codex location is absent (Codex supports
    # symlinked skill folders).  Only fires when .claude/skills/
    # exists (context=full); slim/none strip it so this is a no-op.
    if [ ! -d "${_workspace}/.agents/skills" ] \
        && [ -d "${_workspace}/.claude/skills" ]; then
        mkdir -p "${_workspace}/.agents"
        ln -s "../.claude/skills" "${_workspace}/.agents/skills"
        mkdir -p "${_workspace}/.git/info"
        echo ".agents/" >> "${_workspace}/.git/info/exclude"
    fi

    if [ -n "${OPENAI_API_KEY:-}" ]; then
        CODEX_HOME="$codex_home" \
            printenv OPENAI_API_KEY \
            | codex login --with-api-key 2>/dev/null || true
    fi
}

# Extract stats from Codex JSONL output.
# Codex emits turn.completed events with usage; sum across turns.
#   {"type":"turn.completed","usage":{"input_tokens":N,
#    "cached_input_tokens":N,"output_tokens":N}}
# NOTE: OpenAI includes cached tokens inside input_tokens, but
# the harness pricing formula treats them separately (like Claude).
# Subtract cached from input so they aren't double-counted.
agent_extract_stats() {
    local logfile="$1"
    local stats
    stats=$(grep '"type"[[:space:]]*:[[:space:]]*"turn.completed"' \
        "$logfile" 2>/dev/null \
        | jq -s '{
            tok_in:  (([.[].usage.input_tokens // 0] | add)
                    - ([.[].usage.cached_input_tokens // 0] | add)),
            tok_out: [.[].usage.output_tokens        // 0] | add,
            cached:  [.[].usage.cached_input_tokens  // 0] | add,
            turns:   length
        }' 2>/dev/null || true)
    if [ -z "$stats" ] || [ "$stats" = "null" ]; then
        printf "0\t0\t0\t0\t0\t0\t0\t0"
        return
    fi
    local tok_in tok_out cached turns
    tok_in=$(echo "$stats" | jq -r '.tok_in // 0')
    tok_out=$(echo "$stats" | jq -r '.tok_out // 0')
    cached=$(echo "$stats" | jq -r '.cached // 0')
    turns=$(echo "$stats" | jq -r '.turns // 0')
    # No native cost or timing from Codex JSONL; use pricing config.
    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s" \
        "0" "$tok_in" "$tok_out" "$cached" "0" "0" "0" "$turns"
}

# Return the jq program for parsing activity from Codex JSONL.
# Codex emits item.started/item.completed events with item types:
#   command_execution, agent_message, file_change, mcp_tool_call, etc.
# File paths live in .changes[].path (not .file_path).
# No separate reasoning type; thinking is internal to the model.
agent_activity_jq() {
    cat <<'JQ'
def truncate(n):
  if length > n then .[:n-3] + "..." else . end;

def safe_text:
  tostring | gsub("[[:cntrl:]]"; " ");

def provider_session:
  select(type == "string") |
  select(length > 0 and length <= 200) |
  select(test("\\A[A-Za-z0-9][A-Za-z0-9._:-]*\\z"));

def first_line:
  split("\n")[0] // .;

def ts:
  now | strftime("%H:%M:%S");

def prefix:
  "\u001b[33m\(ts)   agent[\($id)]";

def reset:
  "\u001b[0m";

fromjson? // empty |
if .type == "thread.started" then
  (.thread_id // empty | provider_session) |
  "\(prefix) Provider session: \(.)" + reset
elif .type == "item.started" then
  .item |
  if .type == "command_execution" then
    "\(prefix) Shell: " + ((.command // "") | first_line | safe_text | truncate(80)) + reset
  elif .type == "web_search" then
    "\(prefix) Search: " + ((.query // "") | safe_text) + reset
  else empty end
elif .type == "item.completed" then
  .item |
  if .type == "file_change" then
    "\(prefix) Edit " + ((.changes[0].path // "") | first_line | safe_text) + reset
  elif .type == "mcp_tool_call" then
    "\(prefix) MCP: " + ((.tool_name // "unknown") | safe_text) + reset
  else empty end
else empty end
JQ
}

# Detect fatal errors in a Codex session log.
# Checks for turn.failed and error events.
agent_detect_fatal() {
    local logfile="$1"

    local fail_line
    fail_line=$(grep '"type"[[:space:]]*:[[:space:]]*"turn.failed"' \
        "$logfile" 2>/dev/null | head -1 || true)
    if [ -n "$fail_line" ]; then
        echo "$fail_line" | jq -r '.error // .message // "turn failed"' \
            2>/dev/null || true
        return
    fi

    local error_line
    error_line=$(grep '"type"[[:space:]]*:[[:space:]]*"error"' \
        "$logfile" 2>/dev/null | head -1 || true)
    if [ -n "$error_line" ]; then
        echo "$error_line" | jq -r '.message // .error // "unknown error"' \
            2>/dev/null || true
        return
    fi

    # Check stderr for errors when log is empty or has no tokens.
    if [ -f "${logfile}.err" ]; then
        local err_msg
        err_msg=$(grep -i 'error\|invalid.*key\|unauthorized' \
            "${logfile}.err" 2>/dev/null \
            | grep -iv 'could not update PATH\|proceeding.*PATH' \
            | head -1 || true)
        if [ -n "$err_msg" ] && \
                ! grep -q '"type"[[:space:]]*:[[:space:]]*"turn.completed"' \
                "$logfile" 2>/dev/null; then
            echo "$err_msg"
        fi
    fi
}

# Emit one privacy-bounded terminal provider failure, or no output when the
# invocation has no provider failure evidence.
# Args: <logfile> <exit_code>
agent_failure_evidence() {
    local logfile="$1" exit_code="${2:-0}"
    local auth_json="${CODEX_AUTH_JSON:-${HOME}/.codex/auth.json}"
    local summary terminal selected source message masked identifiers sessions evidence
    local secrets stderr_capture stderr_line stderr_identifiers
    local stderr_message="provider request failed"

    secrets=$(_provider_secret_values "$auth_json")
    summary=$(jq -Rcn --argjson secrets "$secrets" '
      def token_shaped:
        test("(?i)^(sk-(proj-)?[A-Za-z0-9._-]{8,}|Bearer[[:space:]]+[A-Za-z0-9._~+/-]{8,}={0,2}|eyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,})$");
      def json_path($path):
        reduce $path[] as $part
          ("";
           if ($part | type) == "number" then . + "[" + ($part | tostring) + "]"
           elif ($part | test("^[A-Za-z_][A-Za-z0-9_-]*$"))
           then . + "." + $part
           else . + "[" + ($part | tojson) + "]"
           end);
      def identifier_entries($event; $source):
        [$event
         | paths(scalars) as $path
         | ($path[-1] | tostring) as $key
         | ($key | ascii_downcase | gsub("[ _-]"; "")) as $normalized
         | select($normalized == "requestid"
                  or $normalized == "xrequestid"
                  or $normalized == "traceid"
                  or $normalized == "cfray")
         | getpath($path)
         | select(type == "string" and length > 0 and length <= 200)
         | select(test("[[:cntrl:]]") | not)
         | . as $value
         | ({key: $key, path: json_path($path), source: $source}
            + if (($secrets | index($value)) != null or ($value | token_shaped))
              then {omitted: "credential_like"}
              else {value: $value}
              end)];
      reduce inputs as $line
        ({identifiers: [], sessions: [], terminal: null, selected: null,
          malformed: 0};
         ($line | try fromjson catch null) as $event
         | if $event == null
           then .malformed += 1
           else
             ($event.type // "") as $source
             | if $source == "thread.started"
                    and ($event.thread_id | type) == "string"
                    and ($event.thread_id | length) > 0
                    and ($event.thread_id | length) <= 200
                    and (($event.thread_id | test("[[:cntrl:]]")) | not)
               then .sessions += [$event.thread_id]
               else .
               end
             | .identifiers += identifier_entries($event; $source)
             | if (.identifiers | length) > 128
               then error("too many provider identifiers")
               else .
               end
             | if ($source == "turn.failed"
                   or $source == "error"
                   or $source == "turn.completed")
               then .terminal = $source
               | .malformed = 0
               | .selected = (
                   if $source == "turn.failed" or $source == "error"
                   then {source: $source, event: $event,
                         identifiers: .identifiers, sessions: .sessions}
                   else null
                   end)
               else .
               end
           end)
      | if .malformed > 0
        then error("malformed terminal provider event")
        elif (.sessions | length) > 64
        then error("too many provider sessions")
        else .
        end
    ' "$logfile" 2>/dev/null) || return 1
    terminal=$(jq -r '.terminal // empty' <<< "$summary")
    selected=$(jq -c '.selected // empty' <<< "$summary")
    stderr_capture=$(head -c 1048576 "${logfile}.err" 2>/dev/null || true)
    stderr_identifiers=$(jq -cn \
        --arg capture "$stderr_capture" \
        --argjson secrets "$secrets" '
      def token_shaped:
        test("(?i)^(sk-(proj-)?[A-Za-z0-9._-]{8,}|Bearer[[:space:]]+[A-Za-z0-9._~+/-]{8,}={0,2}|eyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,})$");
      [
        $capture
        | scan("(?i)(x-request-id|request[ _-]?id|trace[ _-]?id|cf-ray)[[:space:]]*[:=][[:space:]]*([^,;[:space:]]+)")
        | .[0] as $key
        | .[1] as $value
        | select($value | length > 0 and length <= 200)
        | select($value | test("[[:cntrl:]]") | not)
        | ({key: $key, path: "$stderr", source: "stderr"}
           + if (($secrets | index($value)) != null or ($value | token_shaped))
             then {omitted: "credential_like"}
             else {value: $value}
             end)
      ]
    ') || return 1

    if [ -n "$selected" ]; then
        source=$(jq -r '.source' <<< "$selected")
        message=$(jq -er '
            (.event.error.message // .event.message // null) as $message
            | if ($message | type) != "string"
              then "provider error"
              elif ($message | length) == 0
                   or ($message | test("[[:cntrl:]]"))
              then error("unsafe provider message")
              else $message
              end
        ' <<< "$selected") || return 0
        masked=$(_provider_mask_text "$message" "$auth_json")
        identifiers=$(jq -c --argjson stderr "$stderr_identifiers" '
            reduce (.identifiers + $stderr)[] as $identifier
              ([]; if index($identifier) == null
                   then . + [$identifier] else . end)
            | if length > 128 then error("too many provider identifiers") else . end
            ' <<< "$selected") || return 1
        sessions=$(jq -c '.sessions' <<< "$selected")

        evidence=$(jq -cn \
            --arg schema "swarm-core.provider-failure/v1" \
            --arg source "$source" \
            --arg message "$masked" \
            --argjson event "$(jq -c '.event' <<< "$selected")" \
            --argjson sessions "$sessions" \
            --argjson identifiers "$identifiers" '
          {
            schema: $schema,
            source: $source,
            message: $message,
            http_status:
              ($event.error.http_status // $event.error.status
               // $event.http_status // $event.status // null),
            provider_code:
              ($event.error.code // $event.provider_code
               // $event.code // null),
            provider_session_ids: $sessions,
            identifiers: $identifiers
          }
        ')
        _provider_project_evidence "$evidence" "$auth_json"
        return
    fi

    # Successful calls and generic process exits do not become provider
    # evidence, regardless of incidental warnings in stderr.
    if [ "$exit_code" -eq 0 ] || [ "$terminal" = "turn.completed" ]; then
        return 0
    fi

    stderr_line=$(grep -i \
        'unauthorized\|forbidden\|rate.limit\|too many requests\|quota\|service unavailable\|upstream unavailable\|bad gateway\|gateway timeout\|x-request-id\|request[ _-]*id\|trace[ _-]*id\|cf-ray\|http[ /:]*[45][0-9][0-9]\|status[ :]*[45][0-9][0-9]' \
        <<< "$stderr_capture" | head -1 || true)
    [ -n "$stderr_line" ] || return 0

    if grep -qi 'unauthorized\|forbidden' <<< "$stderr_line"; then
        stderr_message="provider authentication failed"
    elif grep -qi \
            'rate.limit\|too many requests\|quota\|http[ /:]*429\|status[ :]*429' \
            <<< "$stderr_line"; then
        stderr_message="provider rate limited the request"
    elif grep -qi \
            'service unavailable\|upstream unavailable\|bad gateway\|gateway timeout\|http[ /:]*5[0-9][0-9]\|status[ :]*5[0-9][0-9]' \
            <<< "$stderr_line"; then
        stderr_message="provider service unavailable"
    fi
    masked="$stderr_message"
    evidence=$(jq -cn \
        --arg message "$masked" \
        --argjson identifiers "$stderr_identifiers" '
      {
        schema: "swarm-core.provider-failure/v1",
        source: "stderr",
        message: $message,
        http_status: null,
        provider_code: null,
        provider_session_ids: [],
        identifiers: $identifiers
      }
    ')
    _provider_project_evidence "$evidence" "$auth_json"
}

# Detect retriable errors.
# Returns non-empty string if the error is retriable, empty if fatal.
# Args: <logfile> <exit_code>
#
# Two retriable classes:
#   * rate_limited — quota / rate-limit / usage-cap signals.
#   * transient    — SSE stream drops, 5xx gateway errors, connection
#                    resets, DNS flaps, and OpenAI's generic "An error
#                    occurred while processing your request. You can
#                    retry your request" signature.  Codex CLI itself
#                    only retries SSE reconnects 2/5 before giving up
#                    and printing `fatal: Reconnecting... N/5 (stream
#                    disconnected ...)`; without a transient class
#                    here, the harness exits on that message even
#                    though MAX_RETRY_WAIT is non-zero.
agent_is_retriable() {
    local logfile="$1"
    local _rate='429\|rate.limit\|too many requests\|quota\|usage.limit\|hit your.*limit'
    local _transient='stream disconnected\|reconnecting\.\.\.\|connection reset\|connection closed\|connection refused\|processing your request\|gateway timeout\|bad gateway\|service unavailable\|\b50[234]\b\|timed out\|temporarily unavailable\|at capacity\|please try a different model'
    for f in "$logfile" "${logfile}.err"; do
        [ -f "$f" ] || continue
        grep -qi "$_rate" "$f" 2>/dev/null \
            && echo "rate_limited" && return
        grep -qi "$_transient" "$f" 2>/dev/null \
            && echo "transient" && return
    done
    return 0
}

# Map effort and the explicit access program to container environment.
# Args: <effort> [access_program]
agent_docker_env() {
    local effort="${1:-}" access_program="${2:-}"
    agent_codex_daybreak_args "$access_program" >/dev/null || return 1
    if [ -n "$effort" ]; then
        printf -- '-e\nCODEX_EFFORT=%s\n' "$effort"
    fi
    printf -- '-e\nSWARM_ACCESS_PROGRAM=%s\n' "$access_program"
}

# Resolve auth credentials and emit Docker flags.
# Args: <api_key> <auth_token> <auth_mode> <base_url>
# Reads host env: OPENAI_API_KEY, CODEX_AUTH_JSON
#
# Auth modes:
#   chatgpt  — Mount ~/.codex/auth.json (ChatGPT subscription).
#   apikey   — Use OPENAI_API_KEY only.
#   (empty)  — Auto-detect: auth.json if found, else API key.
agent_docker_auth() {
    local api_key="$1" _auth_token="$2" auth_mode="$3" _base_url="$4"

    local label=""
    local key="${api_key:-${OPENAI_API_KEY:-}}"
    local auth_json="${CODEX_AUTH_JSON:-${HOME}/.codex/auth.json}"

    # Guard: detect a corrupted auth.json (directory instead of file),
    # which older code or a stale Docker -v mount may have created.
    if [ -d "$auth_json" ]; then
        echo "WARNING: ${auth_json} is a directory (should be a file)." >&2
        echo "  Fix with: sudo rm -rf '${auth_json}'" >&2
    fi

    # Use --mount instead of -v so Docker errors out (rather than
    # silently creating a directory) if the source file is missing.
    local _mount_fmt='--mount\ntype=bind,source=%s,target=/home/agent/.codex/auth.json,readonly\n'

    case "${auth_mode}" in
        chatgpt)
            if [ -f "$auth_json" ]; then
                printf -- "$_mount_fmt" "$auth_json"
                label="chatgpt"
            else
                echo "WARNING: auth=chatgpt but ${auth_json} not found" >&2
            fi
            ;;
        apikey)
            if [ -n "$key" ]; then
                printf -- '-e\nOPENAI_API_KEY=%s\n' "$key"
                label="key"
            fi
            ;;
        *)
            if [ -n "$key" ]; then
                printf -- '-e\nOPENAI_API_KEY=%s\n' "$key"
                label="key"
            fi
            if [ -f "$auth_json" ]; then
                printf -- "$_mount_fmt" "$auth_json"
                if [ -n "$label" ]; then label="auto"
                else label="chatgpt"; fi
            fi
            ;;
    esac

    printf -- '-e\nSWARM_AUTH_MODE=%s\n' "$label"
}

# Dockerfile fragment to install this agent's CLI.
# CODEX_CLI_VERSION is a Docker build-arg; empty = latest.
agent_install_cmd() {
    cat <<'INSTALL'
RUN npm install -g "@openai/codex${CODEX_CLI_VERSION:+@$CODEX_CLI_VERSION}"
INSTALL
}
