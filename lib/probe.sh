#!/bin/bash
set -uo pipefail

# Run inside the selected agent image. Only the projected probe result is
# written to stdout; provider stdout and stderr stay in private temporary
# files that disappear with the --rm container.
DRIVER="${SWARM_DRIVER:-}"
PROBE_CAPTURE_LIMIT=1048576

probe_capture_bounded() {
    local path="$1" label="$2" size=0
    if [ -e "$path" ]; then
        [ -f "$path" ] || {
            echo "ERROR: probe ${label} is not a regular file." >&2
            return 1
        }
        size=$(wc -c < "$path" 2>/dev/null) || return 1
    fi
    if [ "$size" -gt "$PROBE_CAPTURE_LIMIT" ]; then
        echo "ERROR: probe ${label} is too large." >&2
        return 1
    fi
}
MODEL="${SWARM_MODEL:-}"
case "$DRIVER" in
    ''|*[!A-Za-z0-9._-]*)
        echo "ERROR: invalid probe driver." >&2
        exit 1 ;;
esac
if [ ! -r "/drivers/${DRIVER}.sh" ]; then
    echo "ERROR: probe driver is not installed: ${DRIVER}." >&2
    exit 1
fi
# shellcheck source=/dev/null
source "/drivers/${DRIVER}.sh"
if ! type -t agent_probe >/dev/null 2>&1; then
    echo "ERROR: driver '${DRIVER}' has no probe mode." >&2
    exit 1
fi

PROBE_TMP=$(mktemp -d /tmp/swarm-probe.XXXXXX) || exit 1
trap 'rm -rf "$PROBE_TMP"' EXIT HUP INT TERM
LOG="$PROBE_TMP/provider.jsonl"
STDOUT="$PROBE_TMP/stdout"
STDERR="$PROBE_TMP/stderr"
mkdir -p "$PROBE_TMP/workspace" || exit 1
if type -t agent_settings >/dev/null 2>&1; then
    agent_settings "$PROBE_TMP/workspace" \
        > "$PROBE_TMP/settings.out" 2> "$PROBE_TMP/settings.err" || {
        echo "ERROR: probe driver settings failed." >&2
        exit 1
    }
fi
: > "$LOG"

probe_rc=0
(
    # Leave one filesystem block above the accepted size so an attempted
    # overflow remains observable to probe_capture_bounded after SIGXFSZ.
    ulimit -f "$((PROBE_CAPTURE_LIMIT / 1024 + 1))" || exit 1
    agent_probe "$MODEL" "$LOG"
) > "$STDOUT" 2> "$STDERR" || probe_rc=$?
[ -f "$LOG" ] || {
    echo "ERROR: probe driver produced no output log." >&2
    exit 1
}
probe_capture_bounded "$LOG" "output log" || exit 1
probe_capture_bounded "${LOG}.err" "output log stderr" || exit 1
probe_capture_bounded "$STDOUT" "captured stdout" || exit 1
probe_capture_bounded "$STDERR" "captured stderr" || exit 1
if ! jq -sRe '
      split("\n")
      | all(.[]; length == 0 or (try (fromjson | true) catch false))
    ' "$LOG" >/dev/null 2>&1; then
    echo "ERROR: probe driver produced malformed JSONL output." >&2
    exit 1
fi

version=$(agent_version 2>/dev/null || printf 'unknown')
if ! jq -en --arg value "$version" '
        $value | type == "string" and length > 0 and length <= 200
        and (test("[[:cntrl:]]") | not)' >/dev/null 2>&1; then
    version=unknown
fi

if [ "$probe_rc" -eq 0 ]; then
    sessions=$(jq -sc '
      [ .[]
        | if .type == "thread.started" then .thread_id
          elif .type == "system" and .subtype == "init" then .session_id
          else empty end ]
    ' "$LOG" 2>/dev/null) || {
        echo "ERROR: probe driver produced malformed success output." >&2
        exit 1
    }
    auth_json="${CODEX_AUTH_JSON:-${HOME}/.codex/auth.json}"
    sessions=$(_provider_project_sessions "$sessions" "$auth_json") || {
        echo "ERROR: probe driver produced unsafe success metadata." >&2
        exit 1
    }
    jq -cn --arg version "$version" --argjson sessions "$sessions" '
      {result: "success", cli_version: $version,
       provider_session_ids: $sessions, failure: null}'
    exit 0
fi

if ! type -t agent_failure_evidence >/dev/null 2>&1; then
    echo "ERROR: probe failure has no evidence extractor." >&2
    exit 1
fi
failure=$(agent_failure_evidence "$LOG" "$probe_rc" 2>/dev/null) || {
    echo "ERROR: probe failure evidence is malformed." >&2
    exit 1
}
[ -n "$failure" ] || {
    echo "ERROR: probe failed without provider failure evidence." >&2
    exit 1
}
if ! failure=$(jq -ce '
      select(type == "object"
        and .schema == "swarm-core.provider-failure/v1"
        and (.provider_session_ids | type == "array")
        and (.identifiers | type == "array"))
      | {schema, source, message, http_status, provider_code,
         provider_session_ids, identifiers}
    ' <<< "$failure" 2>/dev/null); then
    echo "ERROR: probe failure evidence is malformed." >&2
    exit 1
fi
sessions=$(jq -c '.provider_session_ids' <<< "$failure") || exit 1
jq -cn --arg version "$version" --argjson sessions "$sessions" \
    --argjson failure "$failure" '
  {result: "failure", cli_version: $version,
   provider_session_ids: $sessions, failure: $failure}'
