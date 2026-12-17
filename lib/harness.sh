#!/bin/bash
set -euo pipefail

# Force C numeric locale so `awk` / `printf '%f'` parse and
# format decimals with `.` regardless of the container's
# LC_NUMERIC.  See swarm dashboard header for details.
export LC_NUMERIC=C

# Container entrypoint: clone, setup, loop agent sessions.

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    cat <<HELP
Usage: $0

Container entrypoint for swarm agents. Not intended to be run
directly -- launched automatically inside Docker by swarm.

Clones the bare repo, runs optional setup, then loops agent
sessions until the agent is idle for MAX_IDLE cycles.

Required environment:
  SWARM_PROMPT   Path to prompt file (relative to repo root).

Optional environment:
  SWARM_MODEL    Model (default: driver's default model).
  AGENT_ID       Agent identifier (default: unnamed).
  SWARM_DRIVER   Agent driver (default: claude-code).
  SWARM_SETUP    Setup script to run before first session.
  MAX_IDLE       Idle sessions before exit (default: 3).
  MAX_RETRY_WAIT Max seconds to retry on fatal errors (default: 0 = no retry).
  INJECT_GIT_RULES  Inject git coordination rules (default: true).
  SWARM_CONTEXT  Context mode: full (default), slim, or none.
HELP
    exit 0
fi

AGENT_ID="${AGENT_ID:-unnamed}"
SWARM_PROMPT="${SWARM_PROMPT:?SWARM_PROMPT is required.}"
SWARM_SETUP="${SWARM_SETUP:-}"
MAX_IDLE="${MAX_IDLE:-3}"
MAX_RETRY_WAIT="${MAX_RETRY_WAIT:-0}"
INJECT_GIT_RULES="${INJECT_GIT_RULES:-true}"
SWARM_CONTEXT="${SWARM_CONTEXT:-full}"
SWARM_DRIVER="${SWARM_DRIVER:-claude-code}"
STATS_FILE="agent_logs/stats_agent_${AGENT_ID}.tsv"

# Load the agent driver.
DRIVER_FILE="/drivers/${SWARM_DRIVER}.sh"
if [ ! -f "$DRIVER_FILE" ]; then
    echo "ERROR: driver not found: ${DRIVER_FILE}" >&2
    exit 1
fi
# shellcheck source=drivers/claude-code.sh
source "$DRIVER_FILE"

# Validate the driver implements all required interface functions.
_required_fns=(agent_default_model agent_name agent_cmd agent_version
               agent_run agent_settings agent_extract_stats
               agent_activity_jq agent_docker_auth)
for _fn in "${_required_fns[@]}"; do
    if ! type -t "$_fn" &>/dev/null; then
        echo "ERROR: driver '${SWARM_DRIVER}' missing required function: ${_fn}" >&2
        exit 1
    fi
done
unset _required_fns _fn

# Resolve model: explicit env > driver default.
SWARM_MODEL="${SWARM_MODEL:-$(agent_default_model)}"

# Backward compat: export CLAUDE_MODEL so existing hooks and
# dashboard env-parsing still work.
export CLAUDE_MODEL="${SWARM_MODEL}"

GREEN=$'\033[32m'
RED=$'\033[31m'
RST=$'\033[0m'

hlog() {
    printf '%s%s harness[%s] %s%s\n' \
        "$GREEN" "$(date +%H:%M:%S)" "$AGENT_ID" "$*" "$RST"
}

hlog_err() {
    printf '%s%s harness[%s] %s%s\n' \
        "$RED" "$(date +%H:%M:%S)" "$AGENT_ID" "$*" "$RST"
}

hlog_pipe() {
    while IFS= read -r line; do
        printf '%s%s harness[%s] %s%s\n' \
            "$GREEN" "$(date +%H:%M:%S)" "$AGENT_ID" "$line" "$RST"
    done
}

# Ship unpushed local commits via a scratch worktree.
#
# Fallback for when the in-place `git pull --rebase && git push`
# retry loop in the session-end push block has exhausted all three
# tries.  A scratch worktree doesn't need the main worktree to be
# clean -- it's a fresh detached checkout of origin/agent-work that
# we cherry-pick onto, then push from.
#
# WHY THIS EXISTS:
#   Empirically (see CHANGELOG.md 0.20.5 at tag v0.24.0) the
#   in-place rebase path fails on real-world codex-cli swarms that
#   run against a superproject with submodules and context-stripping
#   git hooks: stash + submodule-sync put the tree clean, but by the
#   time the rebase's pre-apply check runs, something -- most likely
#   the post-checkout hook firing during the rebase's internal
#   checkouts under .git/rebase-merge/ -- has re-dirtied the tree.
#   The commits are already in .git/objects; we don't need the main
#   worktree at all to ship them upstream.
#
#   The agents themselves already use this pattern manually inside a
#   session (e.g. `git -C /tmp/agent1-rankpush-XYZ cherry-pick ...
#   && git push origin HEAD:agent-work`); hoisting the same dance
#   into the harness turns the retry loop's "fail 3 times and lose
#   the commits" terminal state into a "one more attempt via a
#   pristine checkout" rescue.
#
# WHY IT WORKS:
#   The scratch worktree is a fresh detached checkout of
#   origin/agent-work (after an explicit refetch), and hooks are
#   suppressed in it via core.hooksPath=/dev/null so the context-
#   stripping post-checkout hook cannot re-delete files the cherry-
#   pick is meant to bring back.  Each unpushed commit is applied
#   via `cherry-pick -n` (no-commit); if the apply produces no net
#   change against HEAD the commit is dropped silently (equivalent
#   to git 2.45's `cherry-pick --empty=drop`, done by hand so we
#   stay portable to the git 2.39 on Debian bookworm), otherwise
#   it's committed with the original author/message via
#   `git commit -C`.  That handles the "skipped previously applied
#   commit" case from bug report Pattern A.  Submodules are
#   intentionally not checked out in the scratch worktree -- the
#   push only cares about the superproject's gitlinks, and keeping
#   the worktree submodule-free sidesteps the submodule-drift
#   dirtiness that tripped Pattern C.
#
# Sets _SCRATCH_SOURCE to the commit whose history it transplants and,
# after a push, _SCRATCH_PUSHED to the commit it pushed (see
# _transplant_settled).  origin/agent-work is read once, as the base
# the commits are listed against and transplanted onto.
# Returns: 0 on successful push, 1 on any failure.
_scratch_worktree_push() {
    local _scratch _src _base _tip _shas _n_shas sha _rc=0
    _SCRATCH_SOURCE=""
    _SCRATCH_PUSHED=""

    # The retry loop may have left a half-rebased state behind.
    # Clean it up so `origin/agent-work..HEAD` below names the
    # original local commits, not partially-applied copies.
    if [ -d .git/rebase-merge ] || [ -d .git/rebase-apply ]; then
        git rebase --abort 2>/dev/null \
            || rm -rf .git/rebase-merge .git/rebase-apply
    fi

    # Refetch origin/agent-work so the scratch worktree starts from
    # the current tip.  A stale ref here would mean cherry-picking
    # onto an older base and getting the push rejected for non-ff.
    git fetch --no-recurse-submodules origin agent-work 2>&1 \
        | hlog_pipe || true

    if ! _src=$(git rev-parse -q --verify HEAD 2>/dev/null) \
            || ! _base=$(git rev-parse -q --verify origin/agent-work \
                2>/dev/null) \
            || ! _shas=$(git rev-list --reverse "${_base}..${_src}" \
                2>/dev/null)
    then
        hlog_err "scratch push: cannot list the unpushed commits"
        return 1
    fi
    _SCRATCH_SOURCE=$_src
    if [ -z "$_shas" ]; then
        hlog "scratch push: no unpushed commits (already in sync)"
        return 0
    fi
    _n_shas=$(printf '%s\n' "$_shas" | wc -l | tr -d ' ')
    hlog "scratch push: transplanting ${_n_shas} commit(s)"

    _scratch="/tmp/swarm-push-${AGENT_ID}-$$-${RANDOM}"
    # Clean any prior path at this exact name (shouldn't exist, but
    # `git worktree add` refuses if it does).
    rm -rf "$_scratch" 2>/dev/null || true

    # core.hooksPath=/dev/null is essential: `git worktree add` fires
    # post-checkout in the new worktree, and in a linked worktree
    # `.git` is a gitfile pointing at the superproject's worktrees
    # dir, not a directory. Any consumer-installed post-checkout
    # hook that references `.git/hooks/<relative-path>` therefore
    # fails with "Not a directory" and tanks the whole worktree-add.
    # Hooks are irrelevant for a detached scratch worktree anyway --
    # we only use it to cherry-pick and push.
    if ! git -c core.hooksPath=/dev/null worktree add --detach --quiet \
            "$_scratch" "$_base" 2>&1 | hlog_pipe; then
        hlog_err "scratch push: worktree add failed"
        rm -rf "$_scratch" 2>/dev/null || true
        git worktree prune 2>/dev/null || true
        return 1
    fi

    # Cherry-pick each commit in two steps: apply-without-commit,
    # then commit preserving the original metadata.  This lets us
    # detect commits that produce no net change (because an
    # equivalent patch is already upstream via a different SHA --
    # the "skipped previously applied commit" case from bug report
    # Pattern A) and silently drop them.  `cherry-pick --empty=drop`
    # would be the direct equivalent but wasn't added until git
    # 2.45; Debian bookworm (the base image) ships git 2.39, so we
    # do the drop manually and stay portable to git >= 2.12.
    for sha in $_shas; do
        if ! git -C "$_scratch" -c core.hooksPath=/dev/null \
                cherry-pick -n "$sha" 2>&1 | hlog_pipe; then
            hlog_err "scratch push: cherry-pick failed for ${sha}"
            git -C "$_scratch" reset --hard HEAD 2>/dev/null || true
            _rc=1
            break
        fi
        # If the apply produced no net change (both the index and
        # the worktree match HEAD), this commit's diff is already
        # present upstream -- drop it silently and move on.  The
        # index, which is what gets committed, is compared as a tree,
        # so that no diff setting (diff.ignoreSubmodules hides a
        # gitlink change) drops a commit that changes something.
        if [ "$(git -C "$_scratch" write-tree 2>/dev/null)" \
                    = "$(git -C "$_scratch" rev-parse -q --verify \
                        'HEAD^{tree}' 2>/dev/null)" ] \
                && git -C "$_scratch" diff --quiet 2>/dev/null; then
            hlog "scratch push: dropping redundant commit ${sha:0:12}"
            continue
        fi
        if ! git -C "$_scratch" -c core.hooksPath=/dev/null \
                commit --allow-empty-message -C "$sha" 2>&1 \
                | hlog_pipe; then
            hlog_err "scratch push: commit failed for ${sha}"
            git -C "$_scratch" reset --hard HEAD 2>/dev/null || true
            _rc=1
            break
        fi
    done

    if [ "$_rc" -eq 0 ]; then
        # Nothing else moves the scratch HEAD, so it is what the push
        # below sends.
        if ! _tip=$(git -C "$_scratch" rev-parse -q --verify HEAD \
                2>/dev/null); then
            hlog_err "scratch push: cannot read the transplanted tip"
            _rc=1
        elif git -C "$_scratch" push origin HEAD:agent-work 2>&1 \
                | hlog_pipe; then
            hlog "scratch push: succeeded"
            _SCRATCH_PUSHED=$_tip
        else
            hlog_err "scratch push: push rejected"
            _rc=1
        fi
    fi

    # Salvage step: if the transplant failed (cherry-pick conflict,
    # commit failure, or final push rejection) park the local
    # unpushed commits on origin under `agent-parked/<agent>-<ts>`.
    # The park ref holds the agent's original SHAs (not the replay
    # attempts in the scratch worktree, which were reset), so
    # harvest and manual recovery see the exact commits the agent
    # made.  Without this, a cherry-pick conflict on the integration
    # branch drops the agent's work on the floor.
    if [ "$_rc" -ne 0 ] && [ -n "$_shas" ]; then
        local _park_ref
        _park_ref="refs/heads/agent-parked/${AGENT_ID}-$(date -u +%Y%m%dT%H%M%SZ)"
        # Retry the park push with the same bounded backoff as the
        # primary rebase path.  Without this, a transient /upstream
        # hiccup (e.g. a momentarily corrupt loose object during a
        # concurrent unpack on the bare repo) silently drops the
        # parked commit on the floor: scratch push already failed,
        # harness logs "commits remain in local repo", and the
        # container is ephemeral so the commit dies with it.
        local _park_ok=false
        for _ptry in 1 2 3; do
            sleep $((RANDOM % 5 + 1))
            if git push origin "HEAD:${_park_ref}" 2>&1 | hlog_pipe; then
                hlog "scratch push: parked ${_n_shas} commit(s) at ${_park_ref#refs/heads/}"
                _park_ok=true
                break
            fi
            hlog "scratch push: park retry ${_ptry}/3"
        done
        if [ "$_park_ok" != true ]; then
            hlog_err "scratch push: parking also failed; commits remain in local repo"
        fi
    fi

    # Tear down regardless of outcome so /tmp doesn't accumulate
    # dozens of orphan worktrees across a long swarm run.
    git worktree remove --force "$_scratch" 2>/dev/null \
        || rm -rf "$_scratch" 2>/dev/null || true
    git worktree prune 2>/dev/null || true

    return "$_rc"
}

# Succeed when resetting the branch to DEST, origin/agent-work as
# fetched after a scratch transplant that succeeded, loses nothing.
# The transplant shipped a copy of every commit in the history of
# _SCRATCH_SOURCE that origin lacked, or dropped one whose replay
# changed nothing (its change was on origin already, or a merge driver
# the config defines resolved it away, as `git pull --rebase` does
# too); it fails otherwise.  So nothing is lost when
# `git status` shows no change, HEAD is still _SCRATCH_SOURCE (no commit
# came after the transplant listed them), and DEST has _SCRATCH_PUSHED
# (or, when there was nothing to push, _SCRATCH_SOURCE itself).  `git
# cherry` cannot tell, since it compares patch ids: a copy whose
# context moved (a nearby line changed on origin), an empty commit, or
# a change origin has from another commit all look missing to it.
# Otherwise _UNSETTLED says why; any failure counts as "not settled".
# Nothing may write the workspace meanwhile: the emergency push of a
# signal, with the agent perhaps still running, does not reset.
_transplant_settled() {
    local _dest="$1" _st
    if ! _st=$(git status --porcelain 2>/dev/null); then
        _UNSETTLED="the tree's status cannot be read"
        return 1
    fi
    if [ -n "$_st" ]; then
        _UNSETTLED="the tree is dirty"
        return 1
    fi
    if [ -z "${_SCRATCH_SOURCE:-}" ] \
            || [ "$(git rev-parse -q --verify HEAD 2>/dev/null)" \
                != "$_SCRATCH_SOURCE" ]; then
        _UNSETTLED="HEAD is not the commit it transplanted"
        return 1
    fi
    if ! git merge-base --is-ancestor \
            "${_SCRATCH_PUSHED:-$_SCRATCH_SOURCE}" "$_dest" 2>/dev/null; then
        _UNSETTLED="origin/agent-work does not have what was shipped"
        return 1
    fi
    return 0
}

# Ship any local commits to origin/agent-work.  Called both
# inline at session end and before fatal-error exits / signal
# trap handlers so commits an agent made during a session that
# then hit a fatal error or a SIGTERM are not abandoned with
# the container.
#
# Side effect: updates the global AFTER to the post-push tip of
# origin/agent-work so the caller can use it for idle tracking.
# Returns 0 on success or no-op (nothing to push, or pushed
# cleanly), 1 if there were unpushed commits and every push
# path failed.
_session_end_push() {
    git fetch --no-recurse-submodules origin 2>&1 | hlog_pipe
    AFTER=$(git rev-parse origin/agent-work)

    local _local_head _dirty _stash_before _stash_after
    local _push_ok _try

    # Safety net: if the agent committed locally but failed to
    # push (concurrent lock, transient error), push on its behalf
    # with jittered retries to avoid collisions across containers.
    _local_head=$(git rev-parse HEAD)
    if [ "$_local_head" = "$AFTER" ] \
            || [ "$(git rev-list origin/agent-work..HEAD 2>/dev/null | wc -l)" -eq 0 ]; then
        return 0
    fi

    hlog "found unpushed local commits, pushing"

    # The session-end push rebases local commits onto origin/agent-work.
    # Any dirty state in the working tree -- tracked mods, deletions,
    # untracked scratch files, submodule pointer drift -- has to be
    # cleaned out first or `git pull --rebase` will refuse with
    # "cannot rebase: You have unstaged changes" and the retry loop
    # burns through all three attempts without pushing.
    #
    # v0.20.2 tried to solve this with `rebase.autoStash=true`, but
    # autoStash has three documented gaps that caused real push
    # failures in production (see CHANGELOG.md 0.20.4 at tag v0.24.0
    # for the failure-mode breakdown):
    #
    #   (1) `git stash` defaults to NOT stashing untracked files, so
    #       autoStash silently leaves `?? <path>` in the worktree and
    #       the rebase refuses anyway.
    #
    #   (2) `git stash` does NOT capture submodule pointer drift
    #       (`M <submodule>`) regardless of flags -- the superproject
    #       gitlink diff is simply not visible to stash's default
    #       traversal.  Agents that run `cargo build`, `git worktree
    #       add`, or anything else that bumps a submodule HEAD trip
    #       this every time.
    #
    #   (3) When autoStash does create a stash, the auto-pop after a
    #       successful rebase is best-effort per git's own docs and
    #       was observed failing mid-rebase on
    #       "skipped previously applied commit" in multi-agent swarms.
    #
    # The fix below sidesteps all three by doing the stash explicitly
    # (with --include-untracked), re-syncing submodule HEADs to what
    # the superproject expects, and running the rebase against a
    # guaranteed-clean tree.  We intentionally do NOT pop the stash:
    # the next loop iteration runs `git reset --hard origin/agent-work`
    # at the top, which would wipe a popped stash anyway, so popping
    # here buys nothing while reintroducing the autoStash-pop conflict
    # class.  The stash stays in reflog (`git stash list`) for
    # forensic recovery if an operator needs to inspect what was
    # in-flight.
    _dirty=$(git status --porcelain=v1 2>/dev/null)
    if [ -n "$_dirty" ]; then
        hlog "dirty worktree before push:"
        printf '%s\n' "$_dirty" | hlog_pipe

        # Stash session changes so the rebase starts clean. Durable provider
        # evidence and usage rows stay in the workspace because emergency
        # shutdown, evidence export, and cost reporting must still see them
        # after this retained stash.
        # Count-before / count-after also detects the submodule-only case,
        # where stash has nothing it can capture.
        _stash_before=$(git stash list 2>/dev/null | wc -l)
        git stash push --include-untracked --quiet \
            -m "swarm-core pre-push $(date -u +%s)" \
            -- . ':(exclude)agent_logs/provider_failures_*.jsonl' \
            ':(exclude)agent_logs/provider_failures_*.state' \
            ':(exclude)agent_logs/stats_agent_*.tsv' \
            2>&1 | hlog_pipe || true
        _stash_after=$(git stash list 2>/dev/null | wc -l)
        if [ "$_stash_after" -gt "$_stash_before" ]; then
            hlog "pre-push stash: $(git rev-parse 'stash@{0}' 2>/dev/null)"
        fi

        # (b) Re-sync submodule HEADs to the superproject's expected
        # gitlink.  This is what clears `M <submodule>` from status
        # -- stash cannot reach it.  A forced checkout is safe here
        # because dirty submodule state is ephemeral build output;
        # anything worth preserving should already be in a commit or
        # in the stash above.  Only submodules checked out already, at
        # any depth, and nothing cloned or fetched: one that lacks its
        # commit is logged and left (lib/submodules.sh).
        swarm_submodules_sync /workspace hlog
    fi

    _push_ok=false
    for _try in 1 2 3; do
        sleep $((RANDOM % 5 + 1))
        # Clean up stale rebase state that blocks git pull --rebase.
        if [ -d .git/rebase-merge ] || [ -d .git/rebase-apply ]; then
            git rebase --abort 2>/dev/null || rm -rf .git/rebase-merge .git/rebase-apply
        fi
        # Bare `git pull --rebase` -- the pre-stash + submodule-sync
        # above guarantees a clean tree, so there is nothing for the
        # rebase to trip on and autoStash is intentionally absent
        # (see the comment block above for why).
        #
        # core.hooksPath=/dev/null is also essential here.  Rebase
        # drives internal checkouts through .git/rebase-merge/,
        # firing post-checkout / post-rewrite on every pick.
        # Consumer-installed hooks that touch the worktree
        # (regenerate docs, stamp build artifacts, etc.) therefore
        # re-dirty the tree mid-rebase and fail every retry.  Our
        # own prepare-commit-msg / post-rewrite hooks (installed
        # above) are no-ops for commits that already carry a
        # `Model:` trailer, and every agent-made commit does,
        # because prepare-commit-msg ran at commit time -- so
        # suppressing both during the session-end rebase is safe.
        # The `-c core.hooksPath=/dev/null` override only disables
        # client-side hooks; server-side hooks on /upstream
        # (pre-receive, etc.) still run.
        if git -c core.hooksPath=/dev/null pull --rebase origin agent-work 2>&1 | hlog_pipe \
                && git -c core.hooksPath=/dev/null push origin agent-work 2>&1 | hlog_pipe; then
            _push_ok=true
            break
        fi
        hlog "push retry ${_try}/3"
    done

    # Fallback: if all three in-place rebase attempts failed, ship
    # the unpushed commits via a scratch worktree.  This path
    # ignores the main worktree's state entirely -- it cherry-
    # picks onto a fresh checkout of origin/agent-work, so
    # whatever is re-dirtying the rebase (submodule drift,
    # context-stripping hooks firing during .git/rebase-merge
    # checkouts, a commit already upstream tripping "skipped
    # previously applied commit") cannot affect it.  Empirically
    # turns the 0.20.4 "100% data loss on push failure" state
    # into "push succeeds via transplant" for every failure
    # pattern we've observed in production.
    local _transplanted=false
    if [ "$_push_ok" != true ]; then
        hlog "rebase path exhausted, trying scratch worktree fallback"
        if _scratch_worktree_push; then
            _push_ok=true
            _transplanted=true
        fi
    fi

    if [ "$_push_ok" = true ]; then
        git fetch --no-recurse-submodules origin 2>&1 | hlog_pipe
        AFTER=$(git rev-parse origin/agent-work)
        # The scratch push shipped copies of the local commits; the
        # originals are still on this branch and on no origin ref.
        # Move the branch to what was pushed, so the workspace does
        # not look like it holds unshipped work, but only when that
        # loses nothing (_transplant_settled).  Otherwise the branch
        # stays, and the loop top pushes again or stops the harness
        # with the commits and the edits in /workspace.  An emergency
        # push (_SEP_EMERGENCY) ends the harness anyway, and keeps it.
        if [ "$_transplanted" = true ] && [ -z "${_SEP_EMERGENCY:-}" ]; then
            if _transplant_settled "$AFTER"; then
                git reset -q --hard "$AFTER" 2>&1 | hlog_pipe || true
            else
                hlog_err "scratch push: keeping the local branch;" \
                    "${_UNSETTLED}"
            fi
        fi
        return 0
    fi

    hlog_err "push failed after 3 retries and scratch fallback"
    return 1
}

# Run one agent session in the background so the parent's `wait`
# on it can be interrupted by SIGTERM, which is what lets the
# _on_signal trap below kill the agent and ship in-flight local
# commits before docker's SIGKILL hits.  Foreground pipelines
# defer trap handlers until the child returns (see bash(1)
# under "SIGNALS"), so the original
#   agent_run ... | /activity-filter.sh
# left the harness deaf to SIGTERM for the entire session.
# A backgrounded subshell with `wait` is signal-interruptible
# and `pipefail` (inherited from the parent shell) keeps the
# return code identical to the original pipeline's.
#
# Side effect: sets the global _SESSION_PID for the duration of
# the wait so _on_signal can target the running pipeline; resets
# it to "" before returning so a signal arriving between
# sessions does not chase a stale PID.
_run_agent_session() {
    local model="$1" prompt="$2" logfile="$3" append="$4"
    local rc=0
    ( agent_run "$model" "$prompt" "$logfile" "$append" \
            | /activity-filter.sh ) &
    _SESSION_PID=$!
    wait "$_SESSION_PID" || rc=$?
    _SESSION_PID=""
    return "$rc"
}

# Atomically expose whether a known provider failure is fully persisted. A
# pending state makes export fail closed even when the JSONL file is absent.
harness_set_provider_evidence_state() {
    local state="$1"
    local output_file="${_PROVIDER_EVIDENCE_STATE_FILE:-agent_logs/provider_failures_${AGENT_ID}.state}"
    local output_dir="${output_file%/*}" tmp
    [ "$state" = clean ] || [ "$state" = pending ] || return 1
    mkdir -p "$output_dir" || return 1
    tmp=$(mktemp "${output_dir}/.provider-state-${AGENT_ID}.XXXXXX") \
        || return 1
    if ! chmod 600 "$tmp" \
            || ! printf '%s\n' "$state" > "$tmp" \
            || { ! sync -f "$tmp" 2>/dev/null && ! sync; } \
            || ! mv -f "$tmp" "$output_file" \
            || { ! sync -f "$output_dir" 2>/dev/null && ! sync; }; then
        rm -f "$tmp"
        return 1
    fi
}

# A setup interrupted before the first provider invocation still has a
# complete empty evidence stream. Publish that state before setup can block.
harness_require_clean_provider_evidence_state() {
    if [ -L "$_PROVIDER_EVIDENCE_STATE_FILE" ]; then
        hlog_err "provider failure evidence state is unsafe"
        return 1
    fi
    if [ ! -e "$_PROVIDER_EVIDENCE_STATE_FILE" ]; then
        if ! harness_set_provider_evidence_state clean; then
            hlog_err "cannot initialize provider failure evidence state"
            return 1
        fi
    elif [ "$(cat "$_PROVIDER_EVIDENCE_STATE_FILE" 2>/dev/null)" != clean ]; then
        hlog_err "provider failure evidence persistence is pending"
        return 1
    fi
}

# Atomically discard provider failures superseded by an invocation that did not
# end in a recognized provider failure. The pending marker remains visible
# until the empty stream is durable.
harness_clear_provider_failures() {
    local output_dir="agent_logs"
    local output_file="${output_dir}/provider_failures_${AGENT_ID}.jsonl"
    local tmp

    [ -e "$output_file" ] || return 0
    mkdir -p "$output_dir" || return 1
    tmp=$(mktemp "${output_dir}/.provider-failures-${AGENT_ID}.XXXXXX") \
        || return 1
    if ! chmod 600 "$tmp" \
            || { ! sync -f "$tmp" 2>/dev/null && ! sync; } \
            || ! mv -f "$tmp" "$output_file" \
            || { ! sync -f "$output_dir" 2>/dev/null && ! sync; }; then
        rm -f "$tmp"
        return 1
    fi
}


# Persist one bounded provider terminal-failure record, enriched only with
# harness-owned session metadata.  Drivers return no record when the CLI exit
# was generic or successful, so those exits do not create evidence rows.
harness_append_provider_failure() {
    local logfile="$1" exit_code="$2" retry_hint="$3" retry_index="$4"
    local evidence row output_dir output_file tmp existing_key size

    harness_set_provider_evidence_state pending || return 1
    if ! type -t agent_failure_evidence >/dev/null 2>&1; then
        harness_clear_provider_failures \
            && harness_set_provider_evidence_state clean
        return
    fi
    evidence=$(agent_failure_evidence "$logfile" "$exit_code" 2>/dev/null) \
        || return 1
    if [ -z "$evidence" ]; then
        harness_clear_provider_failures \
            && harness_set_provider_evidence_state clean
        return
    fi

    row=$(jq -ce \
        --arg agent "$AGENT_ID" \
        --argjson session_sequence "${SESSION_SEQUENCE:-0}" \
        --argjson retry_index "$retry_index" \
        --arg observed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --arg driver "$SWARM_DRIVER" \
        --arg model "$SWARM_MODEL" \
        --argjson cli_exit_code "$exit_code" \
        --arg retry_hint "$retry_hint" '
        select(type == "object")
        | select(.schema == "swarm-core.provider-failure/v1")
        | {
            schema,
            source,
            message,
            http_status,
            provider_code,
            provider_session_ids,
            identifiers
        }
        | . + {
            agent: $agent,
            session_sequence: $session_sequence,
            retry_index: $retry_index,
            observed_at: $observed_at,
            driver: $driver,
            model: $model,
            cli_exit_code: $cli_exit_code,
            retry_hint: (if $retry_hint == "server_error" then "transient"
                elif ($retry_hint == "rate_limited" or $retry_hint == "transient")
                then $retry_hint
                else null
                end)
        }
    ' <<< "$evidence" 2>/dev/null) || return 1

    output_dir="agent_logs"
    output_file="${output_dir}/provider_failures_${AGENT_ID}.jsonl"
    if [ -f "$output_file" ]; then
        existing_key=$(jq -sc \
            --argjson session_sequence "${SESSION_SEQUENCE:-0}" \
            --argjson retry_index "$retry_index" '
            any(.[];
                .session_sequence == $session_sequence
                and .retry_index == $retry_index)
        ' "$output_file" 2>/dev/null) || return 1
        if [ "$existing_key" = "true" ]; then
            harness_set_provider_evidence_state clean
            return
        fi
    fi
    mkdir -p "$output_dir" || return 1
    tmp=$(mktemp "${output_dir}/.provider-failures-${AGENT_ID}.XXXXXX") \
        || return 1
    if ! chmod 600 "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    if [ -f "$output_file" ] && ! cat "$output_file" > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    if ! printf '%s\n' "$row" >> "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    size=$(wc -c < "$tmp" 2>/dev/null) || {
        rm -f "$tmp"
        return 1
    }
    size="${size//[[:space:]]/}"
    case "$size" in
        ''|*[!0-9]*) rm -f "$tmp"; return 1 ;;
    esac
    if [ "$size" -gt 1048576 ]; then
        rm -f "$tmp"
        return 1
    fi
    if ! sync -f "$tmp" 2>/dev/null && ! sync; then
        rm -f "$tmp"
        return 1
    fi
    if ! mv -f "$tmp" "$output_file"; then
        rm -f "$tmp"
        return 1
    fi
    harness_set_provider_evidence_state clean || return 1
}

_mark_pending_stats_cut_short() {
    local expected="$1" replacement tmp size

    case "$expected" in
        *$'\t'1) replacement=$expected ;;
        *$'\t'0) replacement="${expected%$'\t'0}"$'\t1' ;;
        *) return 1 ;;
    esac
    [ "$(tail -n 1 "$STATS_FILE" 2>/dev/null)" = "$expected" ] \
        || return 1
    [ "$replacement" != "$expected" ] || return 0

    tmp=$(mktemp "${STATS_FILE}.cut-short.XXXXXX") || return 1
    if ! cp -p "$STATS_FILE" "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    size=$(wc -c < "$tmp" | tr -d ' ') || {
        rm -f "$tmp"
        return 1
    }
    if [ "$size" -lt 2 ] \
            || ! printf '1' | dd of="$tmp" bs=1 seek=$((size - 2)) \
                conv=notrunc 2>/dev/null \
            || [ "$(tail -n 1 "$tmp" 2>/dev/null)" != "$replacement" ] \
            || ! mv -f "$tmp" "$STATS_FILE"; then
        rm -f "$tmp"
        return 1
    fi
}

record_session_stats() {
    local logfile="$1" elapsed_ms="$2" cut_short="$3"
    local _stats_guard=false _stats_pending_signal="" _stats_rc=0
    local _stats_row=""

    case "$cut_short" in
        0|1) ;;
        *) return 1 ;;
    esac

    # Defer signals until the appended row and its guard agree. A signal
    # during the append corrects that row before the handler runs.
    if [ "${_CURRENT_STATS_LOGFILE:-}" = "$logfile" ]; then
        if [ -n "${_CURRENT_STATS_PENDING_ROW:-}" ]; then
            _stats_guard=true
            trap '_stats_pending_signal=TERM; cut_short=1' TERM
            trap '_stats_pending_signal=INT; cut_short=1' INT
            _stats_row=$_CURRENT_STATS_PENDING_ROW
            if [ "$cut_short" = "1" ] \
                    && _mark_pending_stats_cut_short "$_stats_row"; then
                _CURRENT_STATS_RECORDED=true
                _CURRENT_STATS_PENDING_ROW=""
            else
                _stats_rc=1
            fi
            trap '_on_signal TERM' TERM
            trap '_on_signal INT' INT
            if [ -n "$_stats_pending_signal" ]; then
                _on_signal "$_stats_pending_signal"
            fi
            return "$_stats_rc"
        fi
        if [ "${_CURRENT_STATS_RECORDED:-false}" = true ]; then
            return 0
        fi
        _stats_guard=true
        trap '_stats_pending_signal=TERM; cut_short=1' TERM
        trap '_stats_pending_signal=INT; cut_short=1' INT
    fi

    if [ "$_stats_rc" -eq 0 ] \
            && ! STATS_LINE=$(agent_extract_stats "$logfile"); then
        _stats_rc=1
    else
        IFS=$'\t' read -r cost tok_in tok_out cache_rd cache_cr dur \
            api_ms turns <<< "$STATS_LINE"
        cost="${cost:-0}"; tok_in="${tok_in:-0}"; tok_out="${tok_out:-0}"
        cache_rd="${cache_rd:-0}"; cache_cr="${cache_cr:-0}"
        dur="${dur:-0}"; api_ms="${api_ms:-0}"; turns="${turns:-0}"

        # Fall back to wall-clock time when the driver has no native timing.
        [ "$dur" = "0" ] && dur="$elapsed_ms"
        [ "$api_ms" = "0" ] && api_ms="$elapsed_ms"

        # Compute cost from token counts when the driver does not report it.
        if [ -n "${SWARM_PRICE_INPUT:-}" ]; then
            if ! cost=$(awk \
                    -v i="$tok_in" \
                    -v o="$tok_out" \
                    -v c="$cache_rd" \
                    -v pi="$SWARM_PRICE_INPUT" \
                    -v po="${SWARM_PRICE_OUTPUT:-0}" \
                    -v pc="${SWARM_PRICE_CACHED:-0}" '
                BEGIN {
                    printf "%.6f", (i * pi + o * po + c * pc) / 1000000
                }
            '); then
                _stats_rc=1
            fi
        fi

        if [ "$_stats_rc" -eq 0 ] \
                && ! mkdir -p "$(dirname "$STATS_FILE")"; then
            _stats_rc=1
        fi
        if [ "$_stats_rc" -eq 0 ]; then
            printf -v _stats_row \
                "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s" \
                "$(date +%s)" "$cost" "$tok_in" "$tok_out" \
                "$cache_rd" "$cache_cr" "$dur" "$api_ms" "$turns" \
                "$cut_short"
            if $_stats_guard; then
                _CURRENT_STATS_PENDING_ROW=$_stats_row
            fi
            if ! printf '%s\n' "$_stats_row" >> "$STATS_FILE"; then
                _stats_rc=1
            else
                hlog "session end cost=\$${cost} in=${tok_in}" \
                    "out=${tok_out} turns=${turns} time=${dur}ms"
            fi
        fi
    fi

    if $_stats_guard; then
        trap '_on_signal TERM' TERM
        trap '_on_signal INT' INT
        if [ -n "$_stats_pending_signal" ]; then
            _on_signal "$_stats_pending_signal"
            return "$_stats_rc"
        fi
        if [ "$_stats_rc" -eq 0 ]; then
            _CURRENT_STATS_RECORDED=true
            _CURRENT_STATS_PENDING_ROW=""
        fi
    fi
    return "$_stats_rc"
}

# Handle SIGTERM / SIGINT: kill the in-flight agent session so
# `wait` in _run_agent_session returns, push any local commits
# the agent already made this session, then exit with the
# conventional signal exit code.
#
# Without this trap, `docker stop` (default: SIGTERM + 10s grace
# + SIGKILL) abandoned any unpushed commits sitting in
# /workspace/.git -- the harness was busy waiting on the agent
# pipeline and the bottom-of-loop push block never ran.  Pair
# this with `docker stop -t 60` (see swarm cmd_stop) so the
# emergency push has time to land before SIGKILL.
_on_signal() {
    local sig="$1"
    local exit_code invocation_logfile
    case "$sig" in
        TERM) exit_code=143 ;;
        INT)  exit_code=130 ;;
        *)    exit_code=1   ;;
    esac
    invocation_logfile="${_CURRENT_STATS_LOGFILE:-}"
    hlog_err "received SIG${sig}, attempting emergency push"
    if [ -n "${_SESSION_PID:-}" ] \
            && kill -0 "$_SESSION_PID" 2>/dev/null; then
        kill -TERM "$_SESSION_PID" 2>/dev/null || true
        # Brief grace for the agent to flush; then force.
        sleep 1
        kill -KILL "$_SESSION_PID" 2>/dev/null || true
    fi
    if [ -n "$invocation_logfile" ]; then
        if ! record_session_stats "$invocation_logfile" \
                "$(( (SECONDS - _CURRENT_RUN_START) * 1000 ))" 1; then
            hlog_err "failed to persist session stats"
        fi
    fi
    if cd /workspace 2>/dev/null; then
        if [ -n "$invocation_logfile" ] \
                && ! harness_append_provider_failure "$invocation_logfile" \
                    "$exit_code" "" "${RETRY_INDEX:-0}"; then
            hlog_err "failed to persist provider failure evidence"
        fi
        _SEP_EMERGENCY=1
        _session_end_push || true
    fi
    hlog "emergency shutdown complete"
    exit "$exit_code"
}

GIT_USER_NAME="${GIT_USER_NAME:-swarm-agent}"
GIT_USER_EMAIL="${GIT_USER_EMAIL:-agent@swarm.local}"
git config --global user.name "$GIT_USER_NAME"
git config --global user.email "$GIT_USER_EMAIL"
# shellcheck source=signing.sh
source /signing.sh
# shellcheck source=submodules.sh
source /submodules.sh
configure_git_signing

# Capture CLI version once for the prepare-commit-msg hook.
AGENT_CLI_VERSION=$(agent_version)
export AGENT_CLI_VERSION
export AGENT_CLI_NAME
AGENT_CLI_NAME=$(agent_name)
export SWARM_RUN_CONTEXT="${SWARM_RUN_CONTEXT:-unknown}"
export SWARM_CFG_PROMPT="${SWARM_CFG_PROMPT:-${SWARM_PROMPT}}"
export SWARM_CFG_SETUP="${SWARM_CFG_SETUP:-${SWARM_SETUP}}"

hlog "starting driver=${SWARM_DRIVER} model=${SWARM_MODEL} prompt=${SWARM_PROMPT} context=${SWARM_CONTEXT}"
_PROVIDER_EVIDENCE_FILE="/workspace/agent_logs/provider_failures_${AGENT_ID}.jsonl"
_PROVIDER_EVIDENCE_STATE_FILE="/workspace/agent_logs/provider_failures_${AGENT_ID}.state"

# Write the driver's activity jq filter to a file so the
# activity-filter.sh subprocess (piped from agent_run) can read it.
# This bridges the process boundary: the driver is sourced here but
# activity-filter.sh runs as a separate process.
SWARM_JQ_FILTER_FILE=$(mktemp /tmp/swarm-jq-XXXXXX.jq)
agent_activity_jq > "$SWARM_JQ_FILTER_FILE"
export SWARM_JQ_FILTER_FILE

if [ ! -d "/workspace/.git" ]; then
    hlog "cloning upstream"
    git clone -q /upstream /workspace
    cd /workspace

    # The submodules the engagement mirrored, at any depth, each from
    # its mirror and never from the network (lib/submodules.sh).  The
    # others keep their URLs and are left for the agent to init on
    # demand.  One that cannot be checked out stops the startup.
    swarm_submodules_init /mirrors/manifest.json /workspace hlog

    git checkout -q agent-work

    # Strip .claude context per the context mode setting.
    # See: "Evaluating AGENTS.md" (arXiv:2602.11988) for motivation.
    if [ -d .claude ]; then
        case "$SWARM_CONTEXT" in
            none)
                hlog "context=none: removing .claude/"
                rm -rf .claude
                ;;
            slim)
                hlog "context=slim: keeping only .claude/CLAUDE.md"
                find .claude -mindepth 1 -maxdepth 1 ! -name CLAUDE.md \
                    -exec rm -rf {} +
                ;;
        esac
    fi

    # Install git hooks that re-strip context after pulls/checkouts.
    # Without these, `git pull --rebase` restores the stripped files.
    # Claude Code respects context internally, but other drivers
    # (Codex, Antigravity) see the raw filesystem.
    if [ "$SWARM_CONTEXT" != "full" ]; then
        cat > .git/hooks/_strip_context <<CTXHOOK
#!/bin/bash
case "$SWARM_CONTEXT" in
    none) rm -rf .claude 2>/dev/null ;;
    slim) [ -d .claude ] && find .claude -mindepth 1 -maxdepth 1 ! -name CLAUDE.md -exec rm -rf {} + 2>/dev/null ;;
esac
CTXHOOK
        chmod +x .git/hooks/_strip_context
        for _hook in post-merge post-checkout; do
            printf '#!/bin/bash\n.git/hooks/_strip_context\n' \
                > ".git/hooks/$_hook"
            chmod +x ".git/hooks/$_hook"
        done
    fi

    if ! harness_require_clean_provider_evidence_state; then
        exit 1
    fi

    # Run project-specific setup if provided.
    if [ -n "$SWARM_SETUP" ] && [ -f "$SWARM_SETUP" ]; then
        hlog "running setup ${SWARM_SETUP}"
        sudo -E bash "$SWARM_SETUP"
        # Setup runs as root; reclaim ownership so the agent user
        # (and git reset on restart) can modify all workspace files.
        sudo chown -R "$(id -u):$(id -g)" /workspace
    fi

    # Write agent-specific settings (e.g. Claude Code disables its
    # Co-Authored-By trailer, attribution header, and telemetry).
    agent_settings /workspace

    # Install prepare-commit-msg hook to append provenance trailers.
    # Fires on every commit including git commit -m.
    SWARM_VERSION=$(cat /swarm-version 2>/dev/null || echo "unknown")
    export SWARM_VERSION
    mkdir -p .git/hooks
    cat > .git/hooks/prepare-commit-msg <<'HOOK'
#!/bin/bash
if ! grep -q '^Model:' "$1"; then
    printf '\nModel: %s\nTools: swarm %s, %s %s\n' \
        "$SWARM_MODEL" "$SWARM_VERSION" "$AGENT_CLI_NAME" "$AGENT_CLI_VERSION" >> "$1"
    printf '> Run: %s\n' "$SWARM_RUN_CONTEXT" >> "$1"
    cfg="$SWARM_CFG_PROMPT"
    [ -n "$SWARM_CFG_SETUP" ] && cfg="${cfg}, ${SWARM_CFG_SETUP}"
    printf '> Cfg: %s\n' "$cfg" >> "$1"
    ctx_label="$SWARM_CONTEXT"
    [ "$ctx_label" = "none" ] && ctx_label="bare"
    [ "$SWARM_CONTEXT" != "full" ] && \
        printf '> Ctx: %s\n' "$ctx_label" >> "$1" || true
fi
HOOK
    chmod +x .git/hooks/prepare-commit-msg

    # Post-rewrite hook: re-inject trailers lost during rebase/amend.
    # Not affected by --no-verify, so acts as a safety net.
    cat > .git/hooks/post-rewrite <<'HOOK'
#!/bin/bash
# Amend HEAD if provenance trailers were lost during rebase/amend.
msg=$(git log -1 --format='%B' HEAD 2>/dev/null) || exit 0
if printf '%s' "$msg" | grep -q '^Model:'; then
    exit 0
fi
trailer=$(printf '\nModel: %s\nTools: swarm %s, %s %s\n' \
    "$SWARM_MODEL" "$SWARM_VERSION" "$AGENT_CLI_NAME" "$AGENT_CLI_VERSION")
trailer+=$(printf '> Run: %s\n' "$SWARM_RUN_CONTEXT")
cfg="$SWARM_CFG_PROMPT"
[ -n "$SWARM_CFG_SETUP" ] && cfg="${cfg}, ${SWARM_CFG_SETUP}"
trailer+=$(printf '> Cfg: %s\n' "$cfg")
ctx_label="$SWARM_CONTEXT"
[ "$ctx_label" = "none" ] && ctx_label="bare"
[ "$SWARM_CONTEXT" != "full" ] && \
    trailer+=$(printf '> Ctx: %s\n' "$ctx_label") || true
git commit --amend --no-verify --no-edit -m "${msg}${trailer}" \
    --allow-empty >/dev/null 2>&1 || true
# Re-strip .claude context after rebase (covers git pull --rebase).
[ -x .git/hooks/_strip_context ] && .git/hooks/_strip_context
HOOK
    chmod +x .git/hooks/post-rewrite

    # Pre-commit hook: prevent accidental staging of internal files
    # and submodule pointer changes from broad `git add`.
    cat > .git/hooks/pre-commit <<'HOOK'
#!/bin/bash
# Unstage internal harness/agent files that should never be committed.
git reset -q HEAD -- agent_logs/ .claude/settings.local.json 2>/dev/null || true

# Silently unstage submodule pointer changes so agents can't
# accidentally commit a submodule bump via broad `git add`.
changed_subs=$(git diff --cached --diff-filter=M --name-only | while read -r path; do
    if git ls-tree HEAD -- "$path" 2>/dev/null | grep -q '^160000 '; then
        echo "$path"
    fi
done)
if [ -n "$changed_subs" ]; then
    echo "$changed_subs" | while read -r sub; do
        git reset -q HEAD -- "$sub" 2>/dev/null || true
    done
fi
HOOK
    chmod +x .git/hooks/pre-commit

    mkdir -p agent_logs
    hlog "setup complete"
fi

cd /workspace
if ! harness_require_clean_provider_evidence_state; then
    exit 1
fi
STATS_FILE="/workspace/${STATS_FILE}"

IDLE_COUNT=0
IDLE_FILE="/workspace/agent_logs/idle_agent_${AGENT_ID}"
RETRY_FILE="/workspace/agent_logs/retry_agent_${AGENT_ID}"
rm -f "$RETRY_FILE"
SESSION_SEQUENCE=0
if [ -f "$_PROVIDER_EVIDENCE_FILE" ]; then
    if ! SESSION_SEQUENCE=$(jq -sr '
        [.[] | .session_sequence
            | select(type == "number" and . >= 0 and floor == .)]
        | max // 0
    ' "$_PROVIDER_EVIDENCE_FILE" 2>/dev/null); then
        SESSION_SEQUENCE=0
        harness_set_provider_evidence_state pending || true
        hlog_err "existing provider failure evidence is malformed"
        exit 1
    fi
fi
RETRY_INDEX=0

# Install signal handlers after workspace setup so the emergency
# push has a /workspace/.git to push from.  Setting these here,
# not at the top of the script, keeps an interrupt during the
# initial clone from chasing a missing repo.
trap '_on_signal TERM' TERM
trap '_on_signal INT' INT

# Print a commit of HEAD that no origin ref holds (agent-work, swarm/*
# or agent-parked/*, as last fetched), or nothing when every commit is
# on one.  A missing origin/agent-work or a failing rev-list prints
# "unknown", so the caller treats it as unshipped.
_unshipped_commit() {
    local out
    if ! git rev-parse -q --verify refs/remotes/origin/agent-work \
            >/dev/null 2>&1; then
        echo unknown
        return 0
    fi
    if ! out=$(git rev-list -n 1 HEAD --not refs/remotes/origin/agent-work \
            --remotes='origin/swarm/*' --remotes='origin/agent-parked/*' \
            2>/dev/null); then
        echo unknown
        return 0
    fi
    printf '%s' "$out"
}

while true; do
    # Reset to latest. Do not re-init submodules; setup changes would be lost.
    git fetch --prune --no-recurse-submodules origin 2>&1 | hlog_pipe
    # Commits on no origin ref (an earlier push and its park both
    # failed, or the container restarted before it could push) exist
    # only on this branch, and the reset below would leave them in the
    # reflog alone.  Ship them first; if that fails, stop and keep
    # them on the branch, where cleanup finds them.
    if [ -n "$(_unshipped_commit)" ]; then
        hlog "unshipped commits from an earlier session, pushing them"
        _session_end_push || true
        git fetch --prune --no-recurse-submodules origin 2>&1 \
            | hlog_pipe || true
        if [ -n "$(_unshipped_commit)" ]; then
            hlog_err "commits remain on no origin ref; keeping them" \
                "in /workspace and exiting"
            exit 1
        fi
    fi
    git reset --hard origin/agent-work 2>&1 | hlog_pipe

    BEFORE=$(git rev-parse origin/agent-work)
    COMMIT=$(git rev-parse --short=6 HEAD)
    LOGFILE="agent_logs/agent_${AGENT_ID}_${COMMIT}_$(date +%s).log"
    mkdir -p agent_logs

    hlog "session start at=${COMMIT}"

    if [ ! -f "$SWARM_PROMPT" ]; then
        hlog_err "prompt file not found: ${SWARM_PROMPT}, skipping"
        sleep 2
        continue
    fi

    APPEND_FILE=""
    if [ "$INJECT_GIT_RULES" = "true" ] && [ -f /agent-system-prompt ]; then
        APPEND_FILE="/agent-system-prompt"
    fi
    SESSION_SEQUENCE=$((SESSION_SEQUENCE + 1))
    RETRY_INDEX=0

    AGENT_RUN_EXIT=0
    _CURRENT_STATS_LOGFILE=""
    : > "$LOGFILE"
    _CURRENT_RUN_START=$SECONDS
    _CURRENT_STATS_RECORDED=false
    _CURRENT_STATS_PENDING_ROW=""
    _CURRENT_STATS_LOGFILE=$LOGFILE
    if ! harness_set_provider_evidence_state pending; then
        hlog_err "failed to mark provider failure evidence pending"
        exit 1
    fi
    _run_agent_session "$SWARM_MODEL" "$(cat "$SWARM_PROMPT")" \
        "$LOGFILE" "$APPEND_FILE" || AGENT_RUN_EXIT=$?
    _run_elapsed_ms=$(( (SECONDS - _CURRENT_RUN_START) * 1000 ))

    record_session_stats "$LOGFILE" "$_run_elapsed_ms" 0

    # Ask the driver to detect fatal errors (model not found, auth
    # failure, etc.).  The driver inspects its own log format.
    FATAL_MSG=""
    if type -t agent_detect_fatal &>/dev/null; then
        FATAL_MSG=$(agent_detect_fatal "$LOGFILE" "$AGENT_RUN_EXIT")
    fi
    # Generic fallback: a non-zero exit with zero tokens is fatal
    # when retry is disabled.  When retry is enabled, treat it as
    # potentially transient (network error, temporary outage) so
    # the backoff loop gets a chance to recover.
    _zero_token_fatal=false
    if [ -z "$FATAL_MSG" ] && [ "$AGENT_RUN_EXIT" -ne 0 ] \
            && [ "$tok_in" = "0" ] && [ "$tok_out" = "0" ]; then
        FATAL_MSG="agent exited with code ${AGENT_RUN_EXIT} and produced no tokens"
        _zero_token_fatal=true
    fi
    if [ -n "$FATAL_MSG" ]; then
        _retriable=""
        if [ "$MAX_RETRY_WAIT" -gt 0 ]; then
            if type -t agent_is_retriable &>/dev/null; then
                _retriable=$(agent_is_retriable "$LOGFILE" "$AGENT_RUN_EXIT" || true)
            fi
            # Zero-token exits are often transient (network loss,
            # DNS failure, temporary outage).  Allow retry.
            if [ -z "$_retriable" ] && [ "$_zero_token_fatal" = true ]; then
                _retriable="zero_tokens"
            fi
        fi
        if ! harness_append_provider_failure "$LOGFILE" "$AGENT_RUN_EXIT" \
                "$_retriable" "$RETRY_INDEX"; then
            hlog_err "failed to persist provider failure evidence"
            _session_end_push || true
            exit 1
        fi
        if [ -n "$_retriable" ] && [ "$MAX_RETRY_WAIT" -gt 0 ]; then
            _backoff=30; _total_waited=0
            while [ "$_total_waited" -lt "$MAX_RETRY_WAIT" ]; do
                hlog_err "retriable error: ${FATAL_MSG}"
                hlog "retrying in ${_backoff}s (waited ${_total_waited}/${MAX_RETRY_WAIT}s)"
                printf '%s/%s\n' "$_total_waited" "$MAX_RETRY_WAIT" > "$RETRY_FILE"
                sleep "$_backoff"
                _total_waited=$((_total_waited + _backoff))
                _backoff=$((_backoff * 2))
                if [ "$_backoff" -gt 1800 ]; then
                    _backoff=1800
                fi
                hlog "retry: starting session"
                rm -f "$RETRY_FILE"
                _CURRENT_STATS_LOGFILE=""
                _CURRENT_STATS_PENDING_ROW=""
                : > "$LOGFILE"
                RETRY_INDEX=$((RETRY_INDEX + 1))
                AGENT_RUN_EXIT=0
                _CURRENT_RUN_START=$SECONDS
                _CURRENT_STATS_RECORDED=false
                _CURRENT_STATS_LOGFILE=$LOGFILE
                if ! harness_set_provider_evidence_state pending; then
                    hlog_err "failed to mark provider failure evidence pending"
                    _session_end_push || true
                    exit 1
                fi
                _run_agent_session "$SWARM_MODEL" "$(cat "$SWARM_PROMPT")" \
                    "$LOGFILE" "$APPEND_FILE" || AGENT_RUN_EXIT=$?
                _run_elapsed_ms=$(( (SECONDS - _CURRENT_RUN_START) * 1000 ))
                record_session_stats "$LOGFILE" "$_run_elapsed_ms" 0
                FATAL_MSG=""
                if type -t agent_detect_fatal &>/dev/null; then
                    FATAL_MSG=$(agent_detect_fatal "$LOGFILE" "$AGENT_RUN_EXIT")
                fi
                if [ -z "$FATAL_MSG" ]; then
                    if ! harness_append_provider_failure "$LOGFILE" \
                            "$AGENT_RUN_EXIT" "" "$RETRY_INDEX"; then
                        hlog_err "failed to persist provider failure evidence"
                        _session_end_push || true
                        exit 1
                    fi
                    hlog "retry: session succeeded"
                    rm -f "$RETRY_FILE"
                    break
                fi
                _retriable=$(agent_is_retriable "$LOGFILE" "$AGENT_RUN_EXIT" || true)
                if ! harness_append_provider_failure "$LOGFILE" \
                        "$AGENT_RUN_EXIT" "$_retriable" "$RETRY_INDEX"; then
                    hlog_err "failed to persist provider failure evidence"
                    _session_end_push || true
                    exit 1
                fi
                if [ -z "$_retriable" ]; then
                    hlog_err "fatal (non-retriable): ${FATAL_MSG}"
                    hlog_err "exiting due to unrecoverable error"
                    # Ship any local commits the agent made before
                    # the fatal error so they are not abandoned.
                    _session_end_push || true
                    exit 1
                fi
            done
            if [ -n "$FATAL_MSG" ]; then
                hlog_err "fatal: ${FATAL_MSG}"
                hlog_err "retry wait limit reached (${MAX_RETRY_WAIT}s), exiting"
                _session_end_push || true
                exit 1
            fi
        else
            hlog_err "fatal: ${FATAL_MSG}"
            hlog_err "exiting due to unrecoverable error"
            _session_end_push || true
            exit 1
        fi
    else
        if ! harness_append_provider_failure "$LOGFILE" \
                "$AGENT_RUN_EXIT" "" "$RETRY_INDEX"; then
            hlog_err "failed to persist provider failure evidence"
            _session_end_push || true
            exit 1
        fi
    fi

    _session_end_push || true

    if [ "$BEFORE" = "$AFTER" ]; then
        IDLE_COUNT=$((IDLE_COUNT + 1))
        printf '%s/%s\n' "$IDLE_COUNT" "$MAX_IDLE" > "$IDLE_FILE"
        hlog "no commits (idle ${IDLE_COUNT}/${MAX_IDLE})"
        if [ "$IDLE_COUNT" -ge "$MAX_IDLE" ]; then
            hlog "idle limit reached, exiting"
            exit 0
        fi
    else
        IDLE_COUNT=0
        rm -f "$IDLE_FILE"
        hlog "session end, restarting"
    fi
done
