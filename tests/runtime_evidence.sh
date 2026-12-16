#!/bin/bash
set -uo pipefail

# Runtime-shape tests for evidence export.  Docker is a filesystem-backed
# fixture: no daemon, provider, image build, or swarm launch is used.
# shellcheck source=_test_env.sh
source "$(dirname "${BASH_SOURCE[0]}")/_test_env.sh"

TESTS_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$TESTS_DIR/.." && pwd)"
CONTROL="$REPO_ROOT/libexec/control"
IFACE="swarm-core.control/v1"
WORK=$(mktemp -d)
WORK=$(cd -P "$WORK" && pwd -P)
CHECKOUT="$WORK/checkout"
RUNTIME="$WORK/runtime"
FD="$WORK/docker"
FBIN="$WORK/bin"
PROJECT="evidence-fixture-$$"
ENGAGEMENT="engagement-1"
TOKEN="0123456789abcdef0123456789abcdef"
IMAGE_ID="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
AVAILABLE_IMAGE_ID="$IMAGE_ID"
export AVAILABLE_IMAGE_ID
PASS=0
FAIL=0

cleanup() {
    chmod -R u+rwx "$WORK" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

check() {
    local label="$1" actual="$2" expected="$3"
    if [ "$actual" = "$expected" ]; then
        printf '  PASS: %s\n' "$label"
        PASS=$((PASS + 1))
    else
        printf '  FAIL: %s\n    expected: %s\n    actual:   %s\n' \
            "$label" "$expected" "$actual"
        FAIL=$((FAIL + 1))
    fi
}

mkdir -p "$CHECKOUT" "$RUNTIME" "$FD" "$FBIN"
chmod 700 "$RUNTIME"
env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
    GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=commit.gpgsign \
    GIT_CONFIG_VALUE_0=false GIT_CONFIG_KEY_1=tag.gpgsign \
    GIT_CONFIG_VALUE_1=false git -C "$CHECKOUT" init -q -b main
env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
    GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=commit.gpgsign \
    GIT_CONFIG_VALUE_0=false GIT_CONFIG_KEY_1=tag.gpgsign \
    GIT_CONFIG_VALUE_1=false git -C "$CHECKOUT" \
    -c user.name=test -c user.email=test@example.invalid \
    commit -q --allow-empty -m init
CHECKOUT=$(cd -P "$CHECKOUT" && pwd -P)
BASE=$(git -C "$CHECKOUT" rev-parse HEAD)

cat > "$FBIN/docker" <<'EOF'
#!/bin/bash
set -u
d="$FD"
printf '%s\n' "$*" >> "$d/log"
if [ "${1:-}" = --context ]; then
    export DOCKER_CONTEXT="$2"
    shift 2
fi
case "${1:-} ${2:-}" in
    "context show") echo fixture-context; exit 0 ;;
    "info -f") echo fixture-daemon; exit 0 ;;
esac
sub="${1:-}"
[ $# -eq 0 ] || shift
if [ "$sub" = container ] || [ "$sub" = volume ] || [ "$sub" = image ]; then
    sub="$sub ${1:-}"
    [ $# -eq 0 ] || shift
fi
if [ "$sub" = "image inspect" ]; then
    [ "${1:-}" = -f ] || exit 98
    shift 2
    [ "${1:-}" = "$AVAILABLE_IMAGE_ID" ] || exit 1
    printf '%s\n' "$AVAILABLE_IMAGE_ID"
    exit 0
fi
labels_of() {
    jq -c '.Config.Labels // .Labels // {}' <<< "$1"
}
selected() {
    local object="$1" filter key want labels
    shift
    labels=$(labels_of "$object")
    for filter in "$@"; do
        case "$filter" in
            label=*=*)
                key=${filter#label=}; want=${key#*=}; key=${key%%=*}
                [ "$(jq -r --arg k "$key" '.[$k] // ""' \
                    <<< "$labels")" = "$want" ] || return 1 ;;
            label=*)
                key=${filter#label=}
                jq -e --arg k "$key" 'has($k)' <<< "$labels" \
                    >/dev/null || return 1 ;;
            name=*)
                want=${filter#name=}
                [[ $(jq -r '.Name // ""' <<< "$object") == *"$want"* ]] \
                    || return 1 ;;
            id=*)
                want=${filter#id=}
                [[ $(jq -r '.Id // ""' <<< "$object") == "$want"* ]] \
                    || return 1 ;;
            volume=*)
                want=${filter#volume=}
                jq -e --arg v "$want" '
                    any(.Mounts[]?;
                        .Type == "volume" and .Name == $v)
                    ' <<< "$object" >/dev/null || return 1 ;;
        esac
    done
}
case "$sub" in
    ps)
        quiet=false
        all=false
        format=""
        filters=()
        while [ $# -gt 0 ]; do
            case "$1" in
                -a|--no-trunc) all=true ;;
                -q|-aq) quiet=true; [ "$1" != -aq ] || all=true ;;
                --format|-f) format="$2"; shift ;;
                --filter) filters+=("$2"); shift ;;
            esac
            shift
        done
        while IFS= read -r object; do
            [ -n "$object" ] || continue
            if ! $all && [ "$(jq -r '.State.Running // false' \
                    <<< "$object")" != true ]; then
                continue
            fi
            selected "$object" "${filters[@]}" || continue
            if $quiet || [ "$format" = '{{.ID}}' ]; then
                jq -r .Id <<< "$object"
            elif [[ "$format" == *'"owner":'* ]]; then
                jq -c '{id:.Id,name:(.Name|ltrimstr("/")),
                    project:(.Config.Labels["swarm-core.project"]//""),
                    owner:(.Config.Labels["swarm-core.checkout"]//"")}' \
                    <<< "$object"
            else
                jq -r '.Name | ltrimstr("/")' <<< "$object"
            fi
        done < "$d/containers.jsonl"
        ;;
    inspect|"container inspect")
        format=""
        if [ "${1:-}" = --format ] || [ "${1:-}" = -f ]; then
            format="$2"
            shift 2
        fi
        id="$1"
        object=$(jq -c --arg id "$id" \
            'select(.Id == $id or (.Name | ltrimstr("/")) == $id)' \
            "$d/containers.jsonl")
        [ -n "$object" ] || exit 1
        case "$format" in
            *'"labels":'*)
                jq -c '{id:.Id,labels:.Config.Labels}' <<< "$object" ;;
            *'.State.Status'*)
                jq -r '[.State.Status,(.State.Error // \"\")] | join(\"|\")' \
                    <<< "$object" ;;
            '') printf '[%s]\n' "$object" ;;
            *) exit 98 ;;
        esac
        ;;
    "volume ls")
        filters=()
        while [ $# -gt 0 ]; do
            case "$1" in
                -q) ;;
                --filter) filters+=("$2"); shift ;;
            esac
            shift
        done
        while IFS= read -r object; do
            [ -n "$object" ] || continue
            selected "$object" "${filters[@]}" || continue
            jq -r .Name <<< "$object"
        done < "$d/volumes.jsonl"
        ;;
    "volume inspect")
        format=""
        if [ "${1:-}" = --format ] || [ "${1:-}" = -f ]; then
            format="$2"
            shift 2
        fi
        name="$1"
        object=$(jq -c --arg name "$name" 'select(.Name == $name)' \
            "$d/volumes.jsonl")
        [ -n "$object" ] || exit 1
        if [ -n "$format" ]; then
            jq -c .Labels <<< "$object"
        else
            printf '[%s]\n' "$object"
        fi
        ;;
    cp)
        src="$1" dst="$2"
        ref=${src%%:*}
        path=${src#*:}
        id=$(jq -r --arg ref "$ref" \
            'select(.Id == $ref or (.Name | ltrimstr("/")) == $ref) | .Id' \
            "$d/containers.jsonl")
        [ -n "$id" ] || exit 1
        from="$d/container-fs/$id${path%/.}"
        [ -e "$from" ] || [ -L "$from" ] || exit 1
        if [ "$dst" = - ]; then
            tar -C "$(dirname "$from")" -cf - "$(basename "$from")"
        elif [ "${path%/.}" != "$path" ]; then
            mkdir -p "$dst"
            cp -a "$from"/. "$dst"/
        elif [ -f "$from" ] && [ ! -r "$from" ]; then
            mode=$(stat -c '%a' "$from")
            chmod u+r "$from"
            cp -a "$from" "$dst"
            chmod "$mode" "$from" "$dst"
        else
            cp -a "$from" "$dst"
        fi
        ;;
    run)
        run_args="$*"
        volume="" bind="" readonly=false
        while [ $# -gt 0 ]; do
            case "$1" in
                --mount)
                    mount="$2"; shift
                    case ",$mount," in
                        *,type=volume,*)
                            volume=$(printf '%s' "$mount" | tr ',' '\n' \
                                | awk -F= '$1 == "src" || $1 == "source" \
                                    {print $2; exit}')
                            case ",$mount," in
                                *,readonly,*|*,ro,*) readonly=true ;;
                            esac ;;
                        *,type=bind,*) bind=yes ;;
                    esac
                    ;;
                -v) bind=yes; shift ;;
            esac
            shift
        done
        [ -n "$volume" ] && $readonly && [ -z "$bind" ] || exit 97
        case " $run_args " in
            *" --entrypoint /usr/local/bin/swarm-evidence-reader "*) ;;
            *) exit 96 ;;
        esac
        filename=${run_args##* }
        root="$d/volume-fs/$volume/workspace"
        python3 - "$root" "$filename" "$d/swap-source" \
            "$d/pending-after-state-read" <<'PY'
import os
import stat
import sys

root, filename, swap_source, pending_after_state_read = sys.argv[1:]
flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
try:
    workspace = os.open(root, flags)
except FileNotFoundError:
    raise SystemExit(0)
except OSError:
    raise SystemExit(41)
try:
    logs = os.open("agent_logs", flags, dir_fd=workspace)
except FileNotFoundError:
    raise SystemExit(46)
except OSError:
    raise SystemExit(41)
state_name = filename.removesuffix(".jsonl") + ".state"
try:
    state = os.open(
        state_name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
        dir_fd=logs)
except FileNotFoundError:
    state = None
if state is not None:
    with os.fdopen(state, "rb", closefd=True) as status:
        if status.read(7) != b"clean\n":
            raise SystemExit(45)
if os.path.exists(pending_after_state_read):
    state_path = os.path.join(root, "agent_logs", state_name)
    with open(state_path, "wb") as pending:
        pending.write(b"pending\n")
    if state is not None:
        raise SystemExit(44)
try:
    evidence = os.open(
        filename, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=logs
    )
except FileNotFoundError:
    raise SystemExit(0)
except OSError:
    raise SystemExit(41)

if state is None:
    raise SystemExit(45)

with os.fdopen(evidence, "rb", closefd=True) as source:
    info = os.fstat(source.fileno())
    if not stat.S_ISREG(info.st_mode) or not info.st_mode & 0o444:
        raise SystemExit(41)
    if info.st_size > 1048576:
        raise SystemExit(43)
    if os.path.exists(swap_source):
        os.replace(swap_source, os.path.join(root, "agent_logs", filename))
    data = source.read(info.st_size + 1)
    if len(data) != info.st_size:
        raise SystemExit(44)
    sys.stdout.buffer.write(data)
PY
        ;;
    *)
        printf 'fake docker: unexpected call: %s %s\n' "$sub" "$*" >&2
        exit 99
        ;;
esac
EOF
chmod +x "$FBIN/docker"
cat > "$FBIN/sync" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FD/sync.log"
if [ "${SYNC_FILE_UNSUPPORTED:-0}" = 1 ] && [ "${1:-}" = -f ]; then
    exit 1
fi
[ "${SYNC_FAIL:-0}" = 0 ] || exit 1
exec /usr/bin/sync "$@"
EOF
chmod +x "$FBIN/sync"

fixture_reset() {
    chmod -R u+rwx "$FD" 2>/dev/null || true
    rm -rf "$FD"
    mkdir -p "$FD/container-fs" "$FD/volume-fs"
    : > "$FD/log"
    : > "$FD/sync.log"
    : > "$FD/containers.jsonl"
    : > "$FD/volumes.jsonl"
    jq -cn --arg p "$PROJECT" --arg c "$CHECKOUT" \
        --arg e "$ENGAGEMENT" --arg t "$TOKEN" --arg b "$BASE" \
        --arg image_id "$IMAGE_ID" \
        '{schema:"swarm-core.state/v1",project:$p,repo_root:$c,
          engagement_id:$e,engagement_token:$t,
          engagement_started_at:"2026-12-14T12:00:00Z",base_commit:$b,
          docker_daemon:"fixture-daemon",image_id:$image_id}' \
        > "$RUNTIME/state.json"
    chmod 600 "$RUNTIME/state.json"
}

full_id() {
    printf '%s' "$1" | { sha256sum 2>/dev/null || shasum -a 256; } \
        | cut -c1-64
}

add_container() {
    local name="$1" status="$2" token="${3:-$TOKEN}" agent="${4:-1}"
    local role="${5:-agent}" id volume number="$agent"
    [ "$agent" = post ] && number=""
    id=$(full_id "$name")
    volume="${name}-ws-fixture"
    jq -cn --arg id "$id" --arg name "$name" --arg p "$PROJECT" \
        --arg c "$CHECKOUT" --arg e "$ENGAGEMENT" --arg t "$token" \
        --arg a "$number" --arg role "$role" --arg status "$status" \
        --arg volume "$volume" \
        '{Id:$id,Name:("/"+$name),Image:"sha256:fixture-image",
          Config:{Image:"fixture-image",Labels:{
            "swarm-core.project":$p,"swarm-core.checkout":$c,
            "swarm-core.engagement":$e,"swarm-core.engagement-token":$t,
            "swarm-core.role":$role,"swarm-core.profile-index":"1",
            "swarm-core.agent-number":$a,"swarm-core.nonce":"fixture"}},
          State:{Status:$status,Running:($status == "running"),
            ExitCode:(if $status == "running" then 0 else 42 end)},
          Mounts:[{Type:"volume",Name:$volume,Destination:"/workspace",
                   Driver:"local",Mode:"",RW:true,Propagation:""}]}' \
        >> "$FD/containers.jsonl"
    add_volume "$volume" "$name" "$token"
    mkdir -p "$FD/container-fs/$id"
    ln -s "$FD/volume-fs/$volume/workspace" \
        "$FD/container-fs/$id/workspace"
    printf '%s' "$id"
}

add_volume() {
    local name="$1" owner="$2" token="${3:-$TOKEN}" checkout="${4:-$CHECKOUT}"
    jq -cn --arg name "$name" --arg owner "$owner" --arg p "$PROJECT" \
        --arg c "$checkout" --arg e "$ENGAGEMENT" --arg t "$token" \
        '{Name:$name,Driver:"local",Mountpoint:"/fixture/volume",
          Labels:{"swarm-core.project":$p,"swarm-core.checkout":$c,
            "swarm-core.engagement":$e,"swarm-core.engagement-token":$t,
            "swarm-core.container":$owner,"swarm-core.kind":"agent",
            "swarm-core.context":"full","swarm-core.nonce":"fixture"}}' \
        >> "$FD/volumes.jsonl"
    mkdir -p "$FD/volume-fs/$name/workspace/agent_logs"
    agent=${owner#"${PROJECT}-agent-"}
    [ "$agent" = post ] || [[ "$agent" =~ ^[1-9][0-9]{0,8}$ ]] || return
    printf '%s\n' clean \
        > "$FD/volume-fs/$name/workspace/agent_logs/provider_failures_${agent}.state"
}

row() {
    local agent="$1" session="$2" retry="$3" message="$4"
    jq -cn --arg agent "$agent" --argjson session "$session" \
        --argjson retry "$retry" --arg message "$message" \
        '{schema:"swarm-core.provider-failure/v1",source:"turn.failed",
          message:$message,http_status:503,provider_code:"overloaded",
          provider_session_ids:["provider-session-safe"],
          identifiers:[
            {key:"request_id",path:".error.request_id",
             value:"request-safe",source:"turn.failed"},
            {key:"trace_id",path:".error.trace_id",source:"turn.failed",
             omitted:"credential_like"}],agent:$agent,
          session_sequence:$session,retry_index:$retry,
          observed_at:"2026-12-14T12:34:56Z",driver:"fake",
          model:"fake-model",cli_exit_code:42,retry_hint:"transient"}'
}

export_evidence() {
    local agents container_agents volume_agents rc=0
    if ! jq -e '
            .provider_evidence.schema
            == "swarm-core.provider-evidence-inventory/v1"
            ' "$RUNTIME/state.json" >/dev/null 2>&1; then
        container_agents=$(jq -sc '
            [.[].Config.Labels["swarm-core.agent-number"]
             | select(type == "string" and test("^[1-9][0-9]{0,8}$"))]
            ' "$FD/containers.jsonl")
        volume_agents=$(jq -sc --arg prefix "${PROJECT}-agent-" '
            [.[].Labels["swarm-core.container"]
             | select(type == "string" and startswith($prefix))
             | ltrimstr($prefix)
             | select(test("^[1-9][0-9]{0,8}$"))]
            ' "$FD/volumes.jsonl")
        agents=$(jq -cn --argjson containers "$container_agents" \
            --argjson volumes "$volume_agents" \
            '$containers + $volumes | unique | sort_by(tonumber)')
        jq --argjson agents "$agents" '
            .provider_evidence = {
              schema: "swarm-core.provider-evidence-inventory/v1",
              expected_agents: $agents
            }' "$RUNTIME/state.json" > "$RUNTIME/state.new"
        mv "$RUNTIME/state.new" "$RUNTIME/state.json"
    fi
    (cd "$CHECKOUT" && PATH="$FBIN:$PATH" FD="$FD" \
        SWARM_PROJECT="$PROJECT" SWARM_RUNTIME_DIR="$RUNTIME" \
        "$BASH" "$CONTROL" --interface "$IFACE" export-evidence \
        > "$WORK/out" 2> "$WORK/err") || rc=$?
    printf '%s' "$rc"
}

no_output_failure() {
    local label="$1" rc="$2"
    check "$label exits nonzero" \
        "$([ "$rc" -ne 0 ] && echo yes || echo no)" yes
    check "$label emits no partial stdout" "$(cat "$WORK/out")" ""
}

# An exact validator for the Task 2 row plus its export bounds.
# shellcheck disable=SC2016
ROW_SCHEMA='def text($n): type == "string" and length <= $n
    and test("^[[:print:]]*$");
def integer: type == "number" and . == floor;
def ident: type == "object"
    and ((keys | sort) == ["key","path","source","value"]
      or (keys | sort) == ["key","omitted","path","source"])
    and (.key | text(200)) and (.path | text(200))
    and (.source | text(200))
    and (if has("value") then (.value | text(200))
         else .omitted == "credential_like" end);
type == "object"
and (keys | sort) == (["agent","cli_exit_code","driver","http_status",
    "identifiers","message","model","observed_at","provider_code",
    "provider_session_ids","retry_hint","retry_index","schema",
    "session_sequence","source"] | sort)
and .schema == "swarm-core.provider-failure/v1"
and (.source | text(200))
and (.message | type == "string" and utf8bytelength <= 16384)
and (.http_status == null or
    (.http_status | integer and . >= 100 and . <= 599))
and (.provider_code == null or (.provider_code | text(200)))
and (.provider_session_ids | type == "array" and length <= 64
    and all(.[]; text(200)))
and (.identifiers | type == "array" and length <= 128
    and all(.[]; ident))
and (.agent | text(200))
and (.session_sequence | integer and . >= 1)
and (.retry_index | integer and . >= 0)
and (.observed_at | type == "string"
    and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
and (.driver | text(200)) and (.model | text(200))
and (.cli_exit_code | integer and . >= 0 and . <= 255)
and (.retry_hint == null or
    (.retry_hint == "rate_limited" or .retry_hint == "transient"))'

echo "=== Evidence export fixtures ==="
fixture_reset
id=$(add_container "${PROJECT}-agent-1" running "$TOKEN" 1)
rc=$(export_evidence)
no_output_failure "running workload evidence source" "$rc"

fixture_reset
id2=$(add_container "${PROJECT}-agent-2" exited "$TOKEN" 2)
id1=$(add_container "${PROJECT}-agent-1" exited "$TOKEN" 1)
post_id=$(add_container "${PROJECT}-agent-post" exited "$TOKEN" post \
    post-process)
row 1 2 0 "agent-one-session-two" \
    > "$FD/container-fs/$id1/workspace/agent_logs/provider_failures_1.jsonl"
row 1 1 1 "agent-one-retry-one" \
    >> "$FD/container-fs/$id1/workspace/agent_logs/provider_failures_1.jsonl"
row 1 1 0 "agent-one-retry-zero" \
    >> "$FD/container-fs/$id1/workspace/agent_logs/provider_failures_1.jsonl"
row 2 1 0 "agent-two" \
    > "$FD/container-fs/$id2/workspace/agent_logs/provider_failures_2.jsonl"
row post 1 0 "post-live" \
    > "$FD/container-fs/$post_id/workspace/agent_logs/provider_failures_post.jsonl"
printf '%s\n' 'TOP SECRET PROMPT THAT MUST NEVER BE EXPORTED' \
    > "$FD/container-fs/$id1/workspace/agent_logs/agent_1_raw.log"
rc=$(export_evidence)
check "live workloads export" "$rc" 0
want_order='[["1",1,0,"agent-one-retry-zero"],'
want_order+='["1",1,1,"agent-one-retry-one"],'
want_order+='["1",2,0,"agent-one-session-two"],'
want_order+='["2",1,0,"agent-two"],'
want_order+='["post",1,0,"post-live"]]'
check "rows are sorted by agent, session, retry" \
    "$(jq -sc 'map([.agent,.session_sequence,.retry_index,.message])' \
        "$WORK/out" 2>/dev/null)" \
    "$want_order"
check "every row has the exact bounded schema" \
    "$(jq -sc "all(.[]; ${ROW_SCHEMA})" "$WORK/out" 2>/dev/null \
        || echo false)" true
check "successful export is preserved before cleanup" \
    "$(cmp -s "$WORK/out" "$RUNTIME/provider-evidence.jsonl" \
        && echo same || echo different)" same
check "preserved export metadata identifies the engagement and bytes" \
    "$(jq -r --arg e "$ENGAGEMENT" --arg t "$TOKEN" '
          [.schema, .engagement == $e, .token == $t,
           (.sha256 | test("^[0-9a-f]{64}$"))] | @tsv
        ' "$RUNTIME/provider-evidence.json" 2>/dev/null)" \
    $'swarm-core.provider-evidence-archive/v1\ttrue\ttrue\ttrue'
check "raw agent prompt is never exported" \
    "$(grep -qF 'TOP SECRET PROMPT' "$WORK/out" && echo present \
        || echo absent)" absent
fixture_reset
rm -f "$RUNTIME/provider-evidence.jsonl" "$RUNTIME/provider-evidence.json"
id=$(add_container "${PROJECT}-agent-1" exited "$TOKEN" 1)
row 1 1 0 "portable-sync" \
    > "$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.jsonl"
export SYNC_FILE_UNSUPPORTED=1
rc=$(export_evidence)
unset SYNC_FILE_UNSUPPORTED
check "portable global sync fallback exports evidence" "$rc" 0
check "portable sync fallback publishes the archive" \
    "$([ -f "$RUNTIME/provider-evidence.jsonl" ] \
        && [ -f "$RUNTIME/provider-evidence.json" ] && echo present \
        || echo absent)" present


fixture_reset
rm -f "$RUNTIME/provider-evidence.jsonl" "$RUNTIME/provider-evidence.json"
id=$(add_container "${PROJECT}-agent-1" exited "$TOKEN" 1)
row 1 1 0 "sync-failure" \
    > "$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.jsonl"
export SYNC_FAIL=1
rc=$(export_evidence)
unset SYNC_FAIL
no_output_failure "evidence durability failure" "$rc"
check "durability failure publishes no archive" \
    "$([ ! -e "$RUNTIME/provider-evidence.jsonl" ] \
        && [ ! -e "$RUNTIME/provider-evidence.json" ] && echo absent \
        || echo present)" absent

fixture_reset
jq '.num_agents = 2
        | .provider_evidence = {
            schema: "swarm-core.provider-evidence-inventory/v1",
            expected_agents: ["1", "2"]
          }' "$RUNTIME/state.json" > "$RUNTIME/state.new"
mv "$RUNTIME/state.new" "$RUNTIME/state.json"
add_container "${PROJECT}-agent-1" exited "$TOKEN" 1 >/dev/null
rc=$(export_evidence)
no_output_failure "missing expected workload source" "$rc"

fixture_reset
id=$(add_container "${PROJECT}-agent-3" exited "$TOKEN" 3)
row 3 1 0 "stopped-container" \
    > "$FD/container-fs/$id/workspace/agent_logs/provider_failures_3.jsonl"
rc=$(export_evidence)
check "stopped workload exports" "$rc" 0
check "stopped workload row" \
    "$(jq -sc 'map([.agent,.message])' "$WORK/out" 2>/dev/null)" \
    '[["3","stopped-container"]]'
fixture_reset
id=$(add_container "${PROJECT}-agent-post" exited "$TOKEN" post post-process)
row post 1 0 "post-stopped" \
    > "$FD/container-fs/$id/workspace/agent_logs/provider_failures_post.jsonl"
rc=$(export_evidence)
check "stopped post-process exports" "$rc" 0
check "stopped post-process row" \
    "$(jq -sc 'map([.agent,.message])' "$WORK/out" 2>/dev/null)" \
    '[["post","post-stopped"]]'


fixture_reset
volume="${PROJECT}-agent-7-ws-deadbeef"
owner="${PROJECT}-agent-7"
add_volume "$volume" "$owner"
row 7 1 0 "volume-only" \
    > "$FD/volume-fs/$volume/workspace/agent_logs/provider_failures_7.jsonl"
rc=$(export_evidence)
check "labelled workspace-volume-only recovery exports" "$rc" 0
check "volume-only row" \
    "$(jq -sc 'map([.agent,.message])' "$WORK/out" 2>/dev/null)" \
    '[["7","volume-only"]]'
check "volume helper is private and removed" \
    "$(grep '^run ' "$FD/log" | grep -Eq '(^| )--rm( |$)' \
        && echo yes || echo no)" yes
check "workspace volume helper mount is read-only" \
    "$(grep '^run ' "$FD/log" \
        | grep -E "type=volume,(src|source)=${volume}," \
        | grep -Eq '(readonly|(^|,)ro(,|$))' && echo yes || echo no)" yes
check "volume helper uses recorded immutable image" \
    "$(grep '^run ' "$FD/log" \
        | grep -q " ${IMAGE_ID} provider_failures_7.jsonl$" \
        && echo yes || echo no)" yes

fixture_reset
volume="${PROJECT}-agent-8-ws-deadbeef"
owner="${PROJECT}-agent-8"
add_volume "$volume" "$owner"
rm -rf "$FD/volume-fs/$volume/workspace/agent_logs"
rc=$(export_evidence)
check "incomplete launch volume without initialized logs exports" "$rc" 0
check "incomplete launch volume emits no rows" "$(cat "$WORK/out")" ""
fixture_reset
jq 'del(.image_id)' "$RUNTIME/state.json" > "$RUNTIME/state.new"
mv "$RUNTIME/state.new" "$RUNTIME/state.json"
id=$(add_container "${PROJECT}-agent-4" exited "$TOKEN" 4)
row 4 1 0 "legacy-image-tag" \
    > "$FD/container-fs/$id/workspace/agent_logs/provider_failures_4.jsonl"
rc=$(export_evidence)
check "legacy state without image id exports" "$rc" 0
check "legacy state helper uses project image tag" \
    "$(grep '^run ' "$FD/log" \
        | grep -q " ${PROJECT}-agent provider_failures_4.jsonl$" \
        && echo yes || echo no)" yes

fixture_reset
jq '.image_id = "not-an-image-id"' "$RUNTIME/state.json" \
    > "$RUNTIME/state.new"
mv "$RUNTIME/state.new" "$RUNTIME/state.json"
add_container "${PROJECT}-agent-1" exited "$TOKEN" 1 >/dev/null
rc=$(export_evidence)
no_output_failure "malformed recorded immutable image" "$rc"
check "malformed recorded image starts no helper" \
    "$(grep -q '^run ' "$FD/log" && echo yes || echo no)" no

fixture_reset
missing_image="sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
jq --arg image_id "$missing_image" '.image_id = $image_id' \
    "$RUNTIME/state.json" > "$RUNTIME/state.new"
mv "$RUNTIME/state.new" "$RUNTIME/state.json"
add_container "${PROJECT}-agent-1" exited "$TOKEN" 1 >/dev/null
rc=$(export_evidence)
no_output_failure "unavailable recorded immutable image" "$rc"
check "unavailable recorded image starts no helper" \
    "$(grep -q '^run ' "$FD/log" && echo yes || echo no)" no

fixture_reset
volume="${PROJECT}-agent-post-ws-deadbeef"
owner="${PROJECT}-agent-post"
add_volume "$volume" "$owner"
row post 1 0 "post-volume-only" \
    > "$FD/volume-fs/$volume/workspace/agent_logs/provider_failures_post.jsonl"
rc=$(export_evidence)
check "post-process workspace-volume-only recovery exports" "$rc" 0
check "post-process volume-only row" \
    "$(jq -sc 'map([.agent,.message])' "$WORK/out" 2>/dev/null)" \
    '[["post","post-volume-only"]]'


fixture_reset
id=$(add_container "${PROJECT}-agent-1" exited)
message=$'first line\nsecond\tline'
row 1 1 0 "$message" \
    > "$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.jsonl"
rc=$(export_evidence)
check "control-bearing provider message is rejected" \
    "$([ "$rc" -ne 0 ] && [ ! -s "$WORK/out" ] \
        && echo rejected || echo accepted)" rejected

fixture_reset
id=$(add_container "${PROJECT}-agent-1" exited)
row 1 1 0 "" \
    > "$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.jsonl"
rc=$(export_evidence)
no_output_failure "empty provider message" "$rc"

fixture_reset
id=$(add_container "${PROJECT}-agent-1" exited)
message=$(jq -nr '"é" * 8192')
row 1 1 0 "$message" \
    > "$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.jsonl"
rc=$(export_evidence)
check "16384-byte multibyte message exports" "$rc" 0
check "multibyte bound is measured in bytes" \
    "$(jq -sc '.[0].message | utf8bytelength' "$WORK/out" 2>/dev/null)" \
    16384

fixture_reset
id=$(add_container "${PROJECT}-agent-1" exited)
message=$(jq -nr '"é" * 8193')
row 1 1 0 "$message" \
    > "$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.jsonl"
rc=$(export_evidence)
no_output_failure "message over 16384 UTF-8 bytes" "$rc"

fixture_reset
id=$(add_container "${PROJECT}-agent-1" exited)
printf '%s\n' 'PRIVATE RAW PROMPT' \
    > "$FD/container-fs/$id/workspace/agent_logs/agent_1.log"
rc=$(export_evidence)
check "empty valid export exits zero" "$rc" 0
check "empty valid export emits zero rows" "$(cat "$WORK/out")" ""

fixture_reset
id=$(add_container "${PROJECT}-agent-1" exited)
row 1 1 0 "markerless-must-not-export" \
    > "$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.jsonl"
rm "$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.state"
rc=$(export_evidence)
no_output_failure "markerless provider evidence persistence" "$rc"

fixture_reset
id=$(add_container "${PROJECT}-agent-1" exited)
printf '%s\n' pending \
    > "$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.state"
rc=$(export_evidence)
no_output_failure "pending provider evidence persistence" "$rc"

fixture_reset
id=$(add_container "${PROJECT}-agent-1" exited)
printf '%s\n' clean \
    > "$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.state"
: > "$FD/pending-after-state-read"
rc=$(export_evidence)
no_output_failure "state becoming pending while evidence is absent" "$rc"

fixture_reset
id=$(add_container "${PROJECT}-agent-1" exited)
file="$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.jsonl"
row 1 1 0 "must-not-leak-before-malformed" > "$file"
printf '%s\n' '{"schema":"swarm-core.provider-failure/v1","broken":' >> "$file"
rc=$(export_evidence)
no_output_failure "malformed row" "$rc"
fixture_reset
id=$(add_container "${PROJECT}-agent-1" exited)
file="$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.jsonl"
row 2 1 0 "wrong-agent-owner" > "$file"
rc=$(export_evidence)
no_output_failure "row agent does not own its evidence file" "$rc"

fixture_reset
id=$(add_container "${PROJECT}-agent-1" exited)
file="$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.jsonl"
row 1 1 0 "overlong identifier source" \
    | jq -c '.identifiers[0].source = ("s" * 51)' > "$file"
rc=$(export_evidence)
no_output_failure "identifier source over 50 characters" "$rc"


fixture_reset
foreign_token="ffffffffffffffffffffffffffffffff"
foreign_id=$(add_container "${PROJECT}-agent-1" exited "$foreign_token" 1)
foreign_volume="${PROJECT}-agent-1-ws-foreign"
add_volume "$foreign_volume" "${PROJECT}-agent-1" "$foreign_token"
foreign_container_file="$FD/container-fs/$foreign_id/workspace/agent_logs"
foreign_container_file+="/provider_failures_1.jsonl"
foreign_volume_file="$FD/volume-fs/$foreign_volume/workspace/agent_logs"
foreign_volume_file+="/provider_failures_1.jsonl"
row 1 1 0 "FOREIGN-CONTAINER-SENTINEL" \
    > "$foreign_container_file"
row 1 1 0 "FOREIGN-VOLUME-SENTINEL" \
    > "$foreign_volume_file"
rc=$(export_evidence)
no_output_failure "mismatched engagement token" "$rc"
check "mismatched container source is not read" \
    "$(grep -q '^run ' "$FD/log" && echo read || echo unread)" \
    unread
check "mismatched volume source is not read" \
    "$(grep '^run ' "$FD/log" | grep -q "$foreign_volume" \
        && echo read || echo unread)" unread

fixture_reset
add_container "${PROJECT}-agent-1" exited "$TOKEN" 1 >/dev/null
add_container "${PROJECT}-agent-copy" exited "$TOKEN" 1 >/dev/null
rc=$(export_evidence)
no_output_failure "duplicate container ownership" "$rc"
check "duplicate container sources are not read" \
    "$(grep -q '^run ' "$FD/log" && echo read || echo unread)" unread

fixture_reset
add_volume "${PROJECT}-agent-1-ws-one" "${PROJECT}-agent-1"
add_volume "${PROJECT}-agent-1-ws-two" "${PROJECT}-agent-1"
rc=$(export_evidence)
no_output_failure "duplicate volume ownership" "$rc"
check "duplicate volume sources are not read" \
    "$(grep -q '^run ' "$FD/log" && echo read || echo unread)" unread

fixture_reset
id=$(add_container "${PROJECT}-agent-1" exited)
outside="$FD/outside-evidence.jsonl"
row 1 1 0 "linked-source" > "$outside"
ln -s "$outside" \
    "$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.jsonl"
rc=$(export_evidence)
no_output_failure "symlinked evidence path" "$rc"
fixture_reset
id=$(add_container "${PROJECT}-agent-1" exited)
logs="$FD/container-fs/$id/workspace/agent_logs"
outside="$FD/outside-agent-logs"
mkdir "$outside"
row 1 1 0 "parent-linked-source" \
    > "$outside/provider_failures_1.jsonl"
rm -rf "$logs"
ln -s "$outside" "$logs"
rc=$(export_evidence)
no_output_failure "symlinked agent_logs parent" "$rc"

fixture_reset
id=$(add_container "${PROJECT}-agent-1" exited)
file="$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.jsonl"
row 1 1 0 "descriptor-original" > "$file"
row 1 1 0 "SWAPPED-PATH-MUST-NOT-BE-READ" > "$FD/swap-source"
rc=$(export_evidence)
check "final-file swap keeps descriptor source" "$rc" 0
check "final-file swap cannot redirect evidence read" \
    "$(jq -sc 'map(.message)' "$WORK/out" 2>/dev/null)" \
    '["descriptor-original"]'


fixture_reset
id=$(add_container "${PROJECT}-agent-1" exited)
mkdir "$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.jsonl"
rc=$(export_evidence)
no_output_failure "non-regular evidence path" "$rc"

fixture_reset
id=$(add_container "${PROJECT}-agent-1" exited)
file="$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.jsonl"
dd if=/dev/zero bs=1048576 count=1 2>/dev/null | tr '\0' ' ' > "$file"
printf ' ' >> "$file"
row 1 1 0 "valid-row-after-oversize-padding" >> "$file"
rc=$(export_evidence)
no_output_failure "oversized evidence file" "$rc"

fixture_reset
id=$(add_container "${PROJECT}-agent-1" exited)
file="$FD/container-fs/$id/workspace/agent_logs/provider_failures_1.jsonl"
row 1 1 0 "unreadable-source" > "$file"
chmod 000 "$file"
rc=$(export_evidence)
no_output_failure "unreadable evidence file" "$rc"

echo ""
echo "==============================="
echo "  ${PASS} passed, ${FAIL} failed"
echo "==============================="
[ "$FAIL" -eq 0 ]