#!/bin/bash
# Shared helpers for driver implementations.
#
# Drivers that emit the standard JSONL format (with a "result" line
# containing usage stats) can delegate agent_extract_stats to
# _extract_jsonl_stats rather than reimplementing the same parsing.
#
# Drivers that shell out to an external CLI and pipe its stdout to
# the activity-filter pipeline MUST use _run_reaped to execute the
# CLI (see below for why).
#
# Usage in a driver file:
#   source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
#   agent_extract_stats() { _extract_jsonl_stats "$1"; }
#   agent_run() { _run_reaped "$logfile" cli --arg ... "$prompt"; }

# Activity watchdog for _run_reaped.
#
# Polls <logfile>'s mtime every $SWARM_ACTIVITY_POLL seconds
# (default 10).  If it hasn't advanced for <timeout> seconds while
# the CLI is still alive, SIGTERM the CLI's process group; if the
# group doesn't exit within $SWARM_WATCHDOG_GRACE seconds (default
# 10) SIGKILL it.  This catches the case `_run_reaped` alone
# cannot: the CLI itself is alive but deadlocked internally
# (inside a model request, a long-running MCP tool, or an I/O
# wait), so `wait "$_cmd_pid"` never returns and the post-wait
# group-kill never runs.  Without this, the harness sits on the
# `| tee` pipe indefinitely and only an external `docker stop`
# recovers the container.
#
# Activated only when $SWARM_ACTIVITY_TIMEOUT is a positive
# integer; 0 (the default) disables the watchdog, preserving the
# pre-0.20.5 behaviour for operators who haven't opted in.  The
# two tunables ($SWARM_ACTIVITY_POLL, $SWARM_WATCHDOG_GRACE) are
# defaulted to production-sensible values; tests override them to
# keep the behavioural suite under a few seconds.
#
# The mtime probe uses GNU `stat -c %Y` with a BSD `stat -f %m`
# fallback so the helper is runnable on stock macOS CI runners
# too, even though it only meaningfully fires inside the Linux
# production container.
#
# Args: <logfile> <cmd_pid> <timeout_seconds>
_reap_watchdog() {
    local _logfile="$1" _cmd_pid="$2" _timeout="$3"
    local _poll="${SWARM_ACTIVITY_POLL:-10}"
    local _grace="${SWARM_WATCHDOG_GRACE:-10}"
    if ! [[ "$_poll" =~ ^[0-9]+$ ]]  || [ "$_poll"  -lt 1 ]; then _poll=10;  fi
    if ! [[ "$_grace" =~ ^[0-9]+$ ]] || [ "$_grace" -lt 1 ]; then _grace=10; fi

    local _last_mtime _mtime _now _last_activity _i
    _last_activity=$(date +%s)
    # Seed _last_mtime from the current logfile so the first tick
    # can detect staleness immediately.  If stat fails (logfile
    # not yet created by tee) we fall through to 0, which the
    # first advance will overwrite.
    _last_mtime=$(stat -c %Y "$_logfile" 2>/dev/null \
        || stat -f %m "$_logfile" 2>/dev/null \
        || echo 0)

    while kill -0 "$_cmd_pid" 2>/dev/null; do
        sleep "$_poll"
        _mtime=$(stat -c %Y "$_logfile" 2>/dev/null \
            || stat -f %m "$_logfile" 2>/dev/null \
            || echo 0)
        if [ "$_mtime" -gt "$_last_mtime" ]; then
            _last_mtime="$_mtime"
            _last_activity=$(date +%s)
            continue
        fi
        _now=$(date +%s)
        if [ $((_now - _last_activity)) -ge "$_timeout" ]; then
            printf '[swarm watchdog] no log activity for %ss, ' \
                "$((_now - _last_activity))" >&2
            printf 'killing pgrp %s (SIGTERM -> %ss -> SIGKILL)\n' \
                "$_cmd_pid" "$_grace" >&2
            kill -TERM -- "-$_cmd_pid" 2>/dev/null || true
            # Poll for the group to die; exit early if SIGTERM
            # was honoured (the common case -- bash's default
            # SIGTERM handler exits), otherwise fall through to
            # SIGKILL after $_grace seconds.
            for _i in $(seq 1 "$_grace"); do
                kill -0 "$_cmd_pid" 2>/dev/null || return
                sleep 1
            done
            kill -KILL -- "-$_cmd_pid" 2>/dev/null || true
            return
        fi
    done
}

# Run an external CLI in its own process group, tee its stdout to
# <logfile>, redirect its stderr to <logfile>.err, and propagate its
# exit code.  After the CLI's main process exits, SIGKILL the entire
# process group so any surviving descendants release their FDs.
#
# Args: <logfile> <cmd> [args...]
#
# WHY PROCESS GROUPS:
#   Agent CLIs (codex, claude, agy) commonly spawn helper
#   subprocesses -- MCP servers, subagents, reasoning workers, IPC
#   brokers -- that inherit the parent's stdout.  When the CLI's
#   main process exits without waiting for those children, the
#   children keep the pipe to `tee` open, `tee` never sees EOF, and
#   the entire downstream `| /activity-filter.sh` pipeline wedges
#   indefinitely.  The harness blocks on the pipe and no progress
#   is made until the container is externally killed.
#
#   `setsid` gives the CLI a fresh session/process group (pgid =
#   cmd_pid), so every descendant it forks inherits that pgid.
#   After `wait` returns, `kill -KILL -- -$cmd_pid` signals the
#   entire group, forcing any lingering descendant to exit and
#   release its pipe FD.  The downstream pipeline then observes
#   EOF and drains cleanly.
#
# WHY AN ACTIVITY WATCHDOG:
#   The process-group kill only fires after `wait "$_cmd_pid"`
#   returns.  If the CLI itself is alive but deadlocked (long-
#   running MCP tool, stuck model request, blocked I/O), `wait`
#   blocks forever and the group-kill never runs -- empirically
#   observed as "silence for 4h22m until external docker stop"
#   on codex-cli swarms.  Setting SWARM_ACTIVITY_TIMEOUT to a
#   positive integer enables `_reap_watchdog` above, which
#   SIGTERMs the CLI's process group after that many seconds of
#   logfile staleness and falls through to SIGKILL after another
#   10 seconds.  Default 0 (disabled); 300-600 is a good starting
#   point for production codex-cli / claude-code swarms.
#
# EXIT STATUS:
#   Returns the CLI's wait-reported exit code (128+N for signalled
#   exits), preserved across the tee pipe via PIPESTATUS.
#
# PORTABILITY:
#   `stdbuf` and `setsid` are GNU utilities (coreutils / util-linux).
#   They're always present on the production target (the
#   debian:bookworm-slim container), but stock macOS ships neither.
#   To keep unit tests runnable on non-Linux CI runners we degrade
#   gracefully when either is absent:
#     - no stdbuf -> bare `tee` (same fallback `fake.sh` uses);
#     - no setsid -> run the command in-line and skip the group kill.
#   The setsid fallback effectively disables the zombie-reaping
#   protection, but that protection only matters inside the
#   production container where setsid is always available.
_run_reaped() {
    local logfile="$1"; shift

    local _tee_cmd=(tee "$logfile")
    if command -v stdbuf >/dev/null 2>&1; then
        _tee_cmd=(stdbuf -oL tee "$logfile")
    fi

    if ! command -v setsid >/dev/null 2>&1; then
        "$@" 2>"${logfile}.err" | "${_tee_cmd[@]}"
        return "${PIPESTATUS[0]}"
    fi

    # Normalise the activity-timeout knob: strict positive integer
    # enables the watchdog, anything else (unset, 0, non-numeric)
    # disables it.  Defensive regex because the value comes from
    # the environment and a typo shouldn't crash every session.
    local _wd_timeout="${SWARM_ACTIVITY_TIMEOUT:-0}"
    if ! [[ "$_wd_timeout" =~ ^[0-9]+$ ]]; then
        _wd_timeout=0
    fi

    {
        setsid "$@" 2>"${logfile}.err" &
        local _cmd_pid=$!
        local _wd_pid=""
        if [ "$_wd_timeout" -gt 0 ]; then
            # Route watchdog diagnostics into the CLI's stderr
            # file so operators inspecting <logfile>.err can tell
            # a watchdog-killed exit from a crashed-on-its-own
            # exit after the fact.  Without this tee-side stderr
            # gets swallowed if the caller redirected it.
            _reap_watchdog "$logfile" "$_cmd_pid" "$_wd_timeout" \
                2>>"${logfile}.err" &
            _wd_pid=$!
        fi
        # `wait || _ec=$?` keeps set -e from firing on a non-zero
        # CLI exit, which would terminate the subshell before the
        # group kill below runs and leave surviving descendants
        # holding the tee pipe open (empirically observed on
        # exit-42 in unit tests).
        local _ec=0
        wait "$_cmd_pid" || _ec=$?
        # Group kill: -$_cmd_pid targets the process group whose
        # leader is the setsid'd command.  Swallow errors -- an
        # already-empty group is fine.
        kill -KILL -- "-$_cmd_pid" 2>/dev/null || true
        # Tear down the watchdog (if one was started) so it doesn't
        # keep polling a dead pid for up to its 10s sleep window.
        if [ -n "$_wd_pid" ]; then
            kill "$_wd_pid" 2>/dev/null || true
            wait "$_wd_pid" 2>/dev/null || true
        fi
        exit "$_ec"
    } | "${_tee_cmd[@]}"
    return "${PIPESTATUS[0]}"
}

# Extract stats from a JSONL log containing a "result" line.
# Falls back to treating the entire file as a single JSON object.
# Prints: cost\ttok_in\ttok_out\tcache_rd\tcache_cr\tdur\tapi_ms\tturns
_extract_jsonl_stats() {
    local logfile="$1"
    local RESULT_LINE
    RESULT_LINE=$(grep '"type"[[:space:]]*:[[:space:]]*"result"' "$logfile" 2>/dev/null | tail -1 || true)
    if [ -z "$RESULT_LINE" ]; then
        RESULT_LINE=$(cat "$logfile" 2>/dev/null || true)
    fi
    local cost dur api_ms turns tok_in tok_out cache_rd cache_cr
    cost=$(echo "$RESULT_LINE" | jq -r '.total_cost_usd // 0' 2>/dev/null || true)
    cost="${cost:-0}"
    dur=$(echo "$RESULT_LINE" | jq -r '.duration_ms // 0' 2>/dev/null || true)
    dur="${dur:-0}"
    api_ms=$(echo "$RESULT_LINE" | jq -r '.duration_api_ms // 0' 2>/dev/null || true)
    api_ms="${api_ms:-0}"
    turns=$(echo "$RESULT_LINE" | jq -r '.num_turns // 0' 2>/dev/null || true)
    turns="${turns:-0}"
    tok_in=$(echo "$RESULT_LINE" | jq -r '.usage.input_tokens // 0' 2>/dev/null || true)
    tok_in="${tok_in:-0}"
    tok_out=$(echo "$RESULT_LINE" | jq -r '.usage.output_tokens // 0' 2>/dev/null || true)
    tok_out="${tok_out:-0}"
    cache_rd=$(echo "$RESULT_LINE" | jq -r '.usage.cache_read_input_tokens // 0' 2>/dev/null || true)
    cache_rd="${cache_rd:-0}"
    cache_cr=$(echo "$RESULT_LINE" | jq -r '.usage.cache_creation_input_tokens // 0' 2>/dev/null || true)
    cache_cr="${cache_cr:-0}"
    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s" \
        "$cost" "$tok_in" "$tok_out" "$cache_rd" "$cache_cr" "$dur" "$api_ms" "$turns"
}

# Read credential values that are safe to use only as an in-memory masking
# set. The recursive key match is deliberately restricted to credential
# fields; unrelated account and workspace identifiers are not secrets.
_provider_secret_values() {
    local auth_json="${1:-}" active_key="${OPENAI_API_KEY:-}"
    if [ ! -f "$auth_json" ]; then
        jq -cn --arg active_key "$active_key" \
            '[$active_key | select(length > 0)]'
        return
    fi
    jq -c --arg active_key "$active_key" '
        [
          paths(scalars) as $path
          | ($path[-1] | tostring | ascii_downcase) as $key
          | select($key | test("^(openai_api_key|api_?key|access_?token|refresh_?token|id_?token|auth_?token)$"))
          | getpath($path)
          | select(type == "string" and length > 0)
        ]
        + [$active_key | select(length > 0)]
        | unique
    ' "$auth_json" 2>/dev/null \
        || jq -cn --arg active_key "$active_key" \
            '[$active_key | select(length > 0)]'
}

# Mask both exact mounted credentials and common bearer/API-token shapes.
# Args: <text> [auth_json]
_provider_mask_text() {
    local text="${1:-}" auth_json="${2:-}"
    local secrets
    secrets=$(_provider_secret_values "$auth_json")
    jq -nr --arg text "$text" --argjson secrets "$secrets" '
        reduce $secrets[] as $secret
          ($text; if ($secret | length) > 0
                  then split($secret) | join("[REDACTED]")
                  else .
                 end)
        | gsub("(?i)(sk-(proj-)?[A-Za-z0-9._-]{8,}|Bearer[[:space:]]+[A-Za-z0-9._~+/-]{8,}={0,2}|eyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,})";
               "[REDACTED]")
        | reduce explode[] as $cp
            ({text: "", full: false};
             if .full then .
             elif ((.text + ([$cp] | implode)) | utf8bytelength) <= 16384
             then .text += ([$cp] | implode)
             else .full = true
             end)
        | .text
    '
}

# Enumerate every bounded request/trace scalar in jq traversal order.
# Credential-like values are represented by an omission object, never copied.
# Args: <event_json> <source> [auth_json]
_provider_identifier_entries() {
    local event_json="${1:-}" source="${2:-}" auth_json="${3:-}"
    local secrets
    secrets=$(_provider_secret_values "$auth_json")
    jq -cn \
        --argjson event "$event_json" \
        --arg source "$source" \
        --argjson secrets "$secrets" '
      def token_shaped:
        test("(?i)^(sk-(proj-)?[A-Za-z0-9._-]{8,}|Bearer[[:space:]]+[A-Za-z0-9._~+/-]{8,}={0,2}|eyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,})$");
      def json_path($path):
        reduce $path[] as $part
          ("";
           if ($part | type) == "number" then . + "[" + ($part | tostring) + "]"
           elif ($part | test("^[A-Za-z_][A-Za-z0-9_-]*$")) then . + "." + $part
           else . + "[" + ($part | tojson) + "]"
           end);
      [
        $event
        | paths(scalars) as $path
        | ($path[-1] | tostring) as $key
        | ($key | ascii_downcase) as $lower
        | ($lower | gsub("[ _-]"; "")) as $normalized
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
             end)
      ]
      | if length <= 128 then . else error("too many provider identifiers") end
    '
}

# Project provider session IDs through the same credential and token-shape
# boundary used by failure evidence. Order is retained and duplicates removed.
# Args: <sessions_json> [auth_json]
_provider_project_sessions() {
    local sessions_json="${1:-[]}" auth_json="${2:-}" secrets
    secrets=$(_provider_secret_values "$auth_json")
    jq -ce --argjson secrets "$secrets" '
      def token_shaped:
        test("(?i)^(sk-(proj-)?[A-Za-z0-9._-]{8,}|Bearer[[:space:]]+[A-Za-z0-9._~+/-]{8,}={0,2}|eyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,})$");
      reduce ([.[]
                | select(type == "string" and length > 0 and length <= 200)
                | select(test("^[A-Za-z0-9][A-Za-z0-9._:-]*$"))
                | . as $session
                | select(($secrets | index($session)) == null)
                | select(($session | token_shaped) | not)][]) as $id
        ([]; if index($id) == null then . + [$id] else . end)
      | if length <= 64 then . else error("too many provider sessions") end
    ' <<< "$sessions_json"
}

# Apply the single provider-failure output projection used by real and fake
# drivers. Invalid top-level evidence is rejected; unsafe optional values are
# dropped rather than copied.
# Args: <evidence_json> [auth_json]
_provider_project_evidence() {
    local evidence_json="${1:-}" auth_json="${2:-}"
    local secrets message sessions
    secrets=$(_provider_secret_values "$auth_json")
    message=$(jq -er '
        select(type == "object"
               and .schema == "swarm-core.provider-failure/v1"
               and (.source == "turn.failed"
                    or .source == "error"
                    or .source == "provider_error"
                    or .source == "stderr"
                    or .source == "provider_retry_exhaustion"))
        | .message
        | select(type == "string")
    ' <<< "$evidence_json") || return 1
    message=$(_provider_mask_text "$message" "$auth_json")
    sessions=$(jq -ce '.provider_session_ids' <<< "$evidence_json") \
        || return 1
    sessions=$(_provider_project_sessions "$sessions" "$auth_json") \
        || return 1

    jq -ce \
        --arg message "$message" \
        --argjson secrets "$secrets" \
        --argjson sessions "$sessions" '
      def token_shaped:
        if type == "string"
        then test("(?i)^(sk-(proj-)?[A-Za-z0-9._-]{8,}|Bearer[[:space:]]+[A-Za-z0-9._~+/-]{8,}={0,2}|eyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,})$")
        else false
        end;
      def safe_string($limit):
        if type == "string"
        then utf8bytelength > 0 and utf8bytelength <= $limit
             and (test("[[:cntrl:]]") | not)
        else false
        end;
      select(type == "object"
             and .schema == "swarm-core.provider-failure/v1"
             and (.source == "turn.failed"
                  or .source == "error"
                  or .source == "provider_error"
                  or .source == "stderr"
                  or .source == "provider_retry_exhaustion")
             and ($message | safe_string(16384))
             and (.provider_session_ids | type == "array")
             and (.identifiers | type == "array"))
      | {
          schema: "swarm-core.provider-failure/v1",
          source: .source,
          message: $message,
          http_status:
            (if (.http_status | type) == "number"
             then if .http_status == (.http_status | floor)
                     and .http_status >= 100 and .http_status <= 599
                  then .http_status else null end
             else null end),
          provider_code:
            (.provider_code as $code
             | if ($code | safe_string(200))
                  and (($secrets | index($code)) == null)
                  and (($code | token_shaped) | not)
               then $code else null end),
          provider_session_ids: $sessions,
          identifiers:
            [.identifiers[]
             | select(type == "object"
                      and (.key | safe_string(200))
                      and (.path | safe_string(200))
                      and (.source | safe_string(50)))
             | if .omitted == "credential_like"
               then {key, path, source, omitted: "credential_like"}
               elif (.value as $value
                     | ($value | safe_string(200))
                       and (($secrets | index($value)) == null)
                       and (($value | token_shaped) | not))
               then {key, path, source, value}
               else {key, path, source, omitted: "credential_like"}
               end]
        }
      | select(.identifiers | length <= 128)
    ' <<< "$evidence_json"
}

# Reject access-program configuration for drivers that do not implement one.
# Args: [access_program]
_agent_access_program_none() {
    local access_program="${1:-}"
    if [ -n "$access_program" ]; then
        echo "ERROR: access_program is not supported by this driver." >&2
        return 1
    fi
}
