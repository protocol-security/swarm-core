#!/bin/bash
set -euo pipefail

# Reads stream-json (JSONL) from stdin and prints human-readable
# activity summaries to stdout.  Designed to be used with:
#
#   agent_run ... | tee "$LOG" | activity-filter.sh
#
# The jq filter is read from the file path in SWARM_JQ_FILTER_FILE
# (written by harness.sh from the loaded driver).  If not set or
# not readable, falls back to the built-in Claude Code filter.
#
# Each tool_use content block becomes one full-line ANSI
# yellow output (matching harness green for visual contrast):
#   \033[33m12:34:56   agent[1] Read src/main.ts\033[0m
#   \033[33m12:35:01   agent[1] Shell: npm test\033[0m
#
# Uses a single jq invocation for efficiency (no per-line fork).

AGENT_ID="${AGENT_ID:-?}"

# Read driver-provided jq filter from file, or use built-in default.
if [ -n "${SWARM_JQ_FILTER_FILE:-}" ] && [ -r "$SWARM_JQ_FILTER_FILE" ]; then
    JQ_FILTER=$(cat "$SWARM_JQ_FILTER_FILE")
else
    JQ_FILTER='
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
  if .type == "system" and .subtype == "init" then
    (.session_id // empty | provider_session) |
    "\(prefix) Provider session: \(.)" + reset
  elif .type == "assistant" then
    .message.content[]? |
    if .type == "thinking" then
      ((.thinking // "") | first_line | safe_text | truncate(80)) as $s |
      if ($s | length) > 0 then
        "\(prefix) Think: " + $s + reset
      elif ((.signature // "") | length) > 0 then
        "\(prefix) Think: [encrypted]" + reset
      else
        "\(prefix) Think: [empty]" + reset
      end
    elif .type == "tool_use" then
      if   .name == "Bash"  then "\(prefix) Shell: " + ((.input.command // "") | first_line | safe_text | truncate(80)) + reset
      elif .name == "Read"  then "\(prefix) Read "  + ((.input.file_path // .input.path // "") | safe_text) + reset
      elif .name == "Write" then "\(prefix) Write " + ((.input.file_path // .input.path // "") | safe_text) + reset
      elif .name == "Edit"  then "\(prefix) Edit "  + ((.input.file_path // .input.path // "") | safe_text) + reset
      elif .name == "MultiEdit" then "\(prefix) MultiEdit " + ((.input.file_path // .input.path // "") | safe_text) + reset
      elif .name == "Glob"  then "\(prefix) Glob "  + ((.input.pattern // "") | safe_text) + reset
      elif .name == "Grep"  then "\(prefix) Grep "  + ((.input.pattern // "") | safe_text) + reset
      elif .name == "Task"  then "\(prefix) Task: " + ((.input.description // .input.prompt // "") | first_line | safe_text | truncate(60)) + reset
      else "\(prefix) " + (.name | safe_text) + reset
      end
    else empty
    end
  else empty
  end
'
fi

exec jq --unbuffered --raw-input --arg id "$AGENT_ID" -r "$JQ_FILTER"
