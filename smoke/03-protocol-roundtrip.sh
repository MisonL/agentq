#!/usr/bin/env bash
# Smoke: the JSON protocol round-trip against a real runtime, when one is
# available.  submit -> status -> logs -> wait -> remove, plus lookup, plus the
# two cancel paths (a running task is killed; a queued task is removed and must
# then surface as removed/5 rather than as a completed task), plus cancel
# replay, plus base64 log delivery for non-UTF-8 output, plus doctor.
#
# This layer needs an installed AgentQ runtime (an agentq home containing the
# `pueue` binary and a pueued).  The project does not vendor those binaries and
# the installer downloads them, so this check SKIPS when no runtime is present
# rather than reaching the network.  Set AGENTQ_SMOKE_HOME to point at one.
set -euo pipefail

runtime_home=${AGENTQ_SMOKE_HOME:-}

# NO fallback to $HOME/.agentq.  This check submits, cancels and removes tasks
# and swaps the repo's agentq-server into place, so pointing it at a real local
# AgentQ is a mutation of a queue nobody authorized this suite to touch.  It used
# to fall back there when AGENTQ_SMOKE_HOME was unset -- unlike every other
# runtime check (04/06/07/15/17) -- so on a developer machine that had AgentQ
# installed, "just run the tests" wrote to the real queue.
if [ -z "$runtime_home" ]; then
    printf '%s\n' 'protocol-roundtrip: SKIPPED (set AGENTQ_SMOKE_HOME to a throwaway runtime; this check mutates the queue and never falls back to the real one)'
    exit 0
fi

if [ ! -x "$runtime_home/pueue" ]; then
    printf '%s\n' 'protocol-roundtrip: SKIPPED (no installed runtime; set AGENTQ_SMOKE_HOME to enable)'
    exit 0
fi

for command_name in jq mktemp; do
    command -v "$command_name" >/dev/null 2>&1 || {
        printf 'missing required command: %s\n' "$command_name" >&2
        exit 2
    }
done

work=$(mktemp -d "${TMPDIR:-/tmp}/agentq-smoke-protocol.XXXXXX")
work=$(unset CDPATH; cd -- "$work" && pwd -P)

# The runtime supplies pueue/pueued (binaries, and the only reason this check
# needs a runtime at all); the SERVER must be the one in this repo.  Until
# 2026-10-21 it was "$runtime_home/agentq-server" -- a copy the sandbox made at
# its own creation time -- so every server-side change after that moment was
# invisible here.  Measured: the sandbox copy was 247276 bytes (the previous
# commit's asset) while the repo asset was 248213, and this check passed
# regardless.
#
# The server resolves its root from its OWN DIRECTORY ($0), and that root must
# be the runtime home: it refuses a symlinked data directory
# (ensure_data_directory), and the request records this check plants have to
# live where the running daemon's tasks are.  Its $program (and therefore every
# `agentq-server: reason=...` line this check asserts) is the basename of $0,
# so the file has to be NAMED agentq-server -- a staged copy under another name
# reports `agentq-server.smoke-under-test: reason=...` and fails the contract
# for a reason that has nothing to do with the code (measured 2026-10-21).
# So the runtime's own copy is swapped for the duration and restored by the
# EXIT trap; the original is kept beside it under a name a crashed run cannot
# mistake for the real one.
#
# The backup is `cp -p` of the original, taken ONCE (the `if [ ! -f ]` guard):
# a hard link was considered and rejected, because `mv -f backup server` in the
# EXIT trap would then restore by RENAME, and a second interrupted run would
# find the backup name gone while the live copy is still the staged one.
root=$(unset CDPATH; cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
server="$runtime_home/agentq-server"
server_backup="$runtime_home/agentq-server.smoke-original"
server_staging="$runtime_home/.agentq-server.smoke-staging.$$"
if [ ! -f "$server_backup" ]; then
    cp -p "$server" "$server_backup" || {
        printf '%s\n' 'protocol-roundtrip: cannot back up the runtime server before staging the repo asset' >&2
        exit 2
    }
fi
# Stage beside the live name, then rename over it: a reader between the two
# steps sees the old file or the new one, never a truncated one.
if ! cp "$root/skill/assets/unix/agentq-server" "$server_staging" ||
    ! chmod 700 "$server_staging" ||
    ! mv -f -- "$server_staging" "$server"; then
    rm -f -- "$server_staging"
    printf '%s\n' 'protocol-roundtrip: cannot stage the repo server into the runtime home' >&2
    exit 2
fi
request_id="smoke-$$-$(date -u '+%Y%m%dT%H%M%SZ')"

# Every task this check creates is tidied on EXIT, so a failure in the middle of
# a case cannot leave a live request record behind.  The batch block was the case
# that made this necessary (2026-10-16): it used to remove its two tasks only as
# its LAST assertion, so any earlier failure exited 1 with both tasks and both
# records still in the runtime -- and because Pueue reuses numeric task ids, the
# next run could then see two active records sharing one id and get a genuine
# "ambiguous AgentQ identity" failure, blaming the protocol for this check's
# residue.
#
# The trap is composed with the temp-dir removal rather than replacing it, and
# both functions it calls are defined before the first task can exist.
#
# The trap covers EVERY task this check creates, not just the batch pair: the
# first submit, the failing task, the binary-log task, the queued-cancel victim
# and the ambiguous-identity task all register here too (the 2026-10-16 fix
# registered only the batch pair, which is the same defect one case narrower).
# The `cancel_cleanup_ids` list is tidied by the explicit loop below, which runs
# only on the success path -- the trap is the backstop for the failure path.
#
# A/B proof that the trap is load-bearing (2026-10-16, sandbox runtime): the
# same injected mid-block failure, run twice -- with the trap the runtime is left
# with 0 request records; with the trap registration removed it is left with the
# batch pair's 2 records.  The residue is not cosmetic: Pueue reuses numeric task
# ids, so the next run can see two active records sharing one id and get a
# genuine "ambiguous AgentQ identity" failure, blaming the protocol for this
# check's residue.
request_record_directory="$runtime_home/data/agentq-requests"
record_still_active() {
    [ -d "$request_record_directory" ] || return 1
    # `-s ... any(...)`: with several files, plain `-e` keys its exit status off
    # the LAST file only, so a match in an earlier record would be missed.
    jq -e -s --argjson id "$1" 'any(.[]; .task_id == $id)' "$request_record_directory"/*.json >/dev/null 2>&1
}
cleanup_task_ids=''
cleanup_registered_tasks() {
    local id
    local record
    local record_task_id
    # Records are dropped after the server attempts below; see the comment
    # there for why the order matters.
    # Land anything still alive in a terminal state first: Pueue refuses to
    # remove a Running task instantly, so a remove-only loop would spin for its
    # whole budget (see the cancel-case cleanup comment below).
    for id in $cleanup_task_ids; do
        "$server" cancel "$id" >/dev/null 2>&1 || true
        "$server" remove "$id" >/dev/null 2>&1 || true
    done
    for id in $cleanup_task_ids; do
        for _ in $(seq 1 20); do
            record_still_active "$id" || break
            "$server" remove "$id" >/dev/null 2>&1 || true
            sleep 0.5
        done
    done

    # Pueue-DIRECT tasks (the blockers) have no request record, so every
    # server-mediated cancel/remove above answers 2; clear them with the
    # pueue binary itself, best effort, or they starve later checks.
    for id in $cleanup_task_ids ${blocker_ids:-}; do
        [ -n "$id" ] || continue
        PUEUE_CONFIG_PATH="$runtime_home/config/pueue.yml" "$runtime_home/pueue" kill "$id" >/dev/null 2>&1 || true
    done
    for id in $cleanup_task_ids ${blocker_ids:-}; do
        [ -n "$id" ] || continue
        for _ in $(seq 1 10); do
            PUEUE_CONFIG_PATH="$runtime_home/config/pueue.yml" "$runtime_home/pueue" remove "$id" >/dev/null 2>&1 && break
            sleep 0.5
        done
    done
    # Records are dropped only AFTER the server had its chance: a record
    # removed first makes the server's own remove answer 2 (it needs the
    # record to archive the request), the Pueue task then survives, and
    # the next run finds a recycled id with two owners. A task this run
    # could not remove keeps its record and is reported by the next run.
    if [ -d "$request_record_directory" ]; then
        for record in "$request_record_directory"/smoke-*.json; do
            [ -e "$record" ] || continue
            record_task_id=$(jq -r '.task_id // empty' "$record" 2>/dev/null || true)
            for id in $cleanup_task_ids; do
                if [ "$record_task_id" = "$id" ]; then
                    rm -f -- "$record"
                fi
            done
        done
    fi

}
# After the id-scoped cleanup above, whatever THIS run created belongs to this
# run: every record it plants carries `--request-id` starting with
# `$request_id` (`…-run`, `…-blk12`, `…-queued`, …), and the fixed fixture ids
# (`smoke-stale-instance-…`) start with `smoke-` but not with `$request_id`.
# Glob, not `find -newer "$work"`: `$work` is a fresh temp dir and macOS gives
# directories a one-second floor on mtime, so "newer than the run" can miss
# the records created inside that second.
cleanup_own_records() {
    local record
    [ -d "$request_record_directory" ] || return 0
    for record in "$request_record_directory"/"$request_id"*.json; do
        [ -e "$record" ] || continue
        rm -f -- "$record"
    done
}
# The agentq group's parallelism is set back to 1 on every exit path, FIRST in
# the trap.  The server's `verify_group` refuses to work on a group whose
# parallel_tasks is not 1 (`deployment_state`), so any other value left behind
# makes every later AgentQ command on this sandbox fail for a reason that has
# nothing to do with what the later check tests.  The queued case asserts the
# value it depends on, and this trap puts it back even when an earlier
# assertion dies; loudly, because a restore that silently failed would leave
# exactly that state.
restore_agentq_group() {
    [ -f "$runtime_home/config/pueue.yml" ] || return 0
    [ -x "$runtime_home/pueue" ] || return 0
    if ! PUEUE_CONFIG_PATH="$runtime_home/config/pueue.yml" \
            "$runtime_home/pueue" parallel --group agentq 1 >/dev/null 2>&1; then
        printf 'could not restore the agentq group parallelism to 1; the runtime may need a manual `pueue parallel --group agentq 1`\n' >&2
    fi
}
trap 'restore_agentq_group || true; cleanup_registered_tasks || true; cleanup_own_records || true; if [ -f "$server_backup" ]; then mv -f -- "$server_backup" "$server"; fi; rm -rf -- "$work"' EXIT

# The two instance-binding fixtures below plant files into the runtime's data
# directories.  Their paths are declared here, before any protocol work, so a
# leftover from an interrupted run is reported as the fixture collision it is.
# Declared later, a leftover record instead derails an earlier protocol step and
# the operator sees an unrelated failure ("ambiguous AgentQ identity") with no
# hint that the contract went unexercised.
stale_task_id=999000
stale_marker="$runtime_home/data/agentq-cancellations/$stale_task_id.json"
stale_record="$runtime_home/data/agentq-requests/smoke-stale-instance-aaaa.json"
reused_task_id=999001
reused_older_record="$runtime_home/data/agentq-requests/smoke-reuse-instance-aaaa.json"
reused_newer_record="$runtime_home/data/agentq-requests/smoke-reuse-instance-bbbb.json"
reused_marker="$runtime_home/data/agentq-cancellations/$reused_task_id.json"
ambiguous_record="$runtime_home/data/agentq-requests/smoke-ambiguous-old-aaaa.json"

for leftover in "$stale_marker" "$stale_record" \
        "$reused_older_record" "$reused_newer_record" "$reused_marker" \
        "$ambiguous_record"; do
    if [ -e "$leftover" ]; then
        printf 'fixture leftover blocks the run: %s\n' "$leftover" >&2
        printf '%s\n' 'clean it up and re-run (the instance-binding contract was NOT exercised)' >&2
        exit 1
    fi
done

# The check's OWN records from an earlier run are the same collision one step
# later, and the EXIT trap cannot always clear them: it removes each task from
# Pueue, and a task that is already gone (the queued-cancel victim, or anything
# the runtime dropped) leaves its record behind, because `remove` needs a task
# to remove.  Measured 2026-11-11, twice: a run that failed midway left four
# records this way, and the NEXT run then submitted onto the same recycled
# numeric ids and died at the first `wait` with "task N has an ambiguous AgentQ
# identity" -- an unrelated-looking failure that says nothing about the leftover
# or about the contract that went unexercised.  Report it as what it is.
# Every id this check builds starts with `smoke-` and carries its pid and a UTC
# stamp, so matching the prefix cannot hit a real deployment's records.
# A record whose remaining owner is a task that has since finished cannot be
# finished by the server (its `remove` needs a live task, and the tombstone
# path only continues `removing`), so the check that created it -- under a
# DIFFERENT pid and stamp, which is why it must be recognised by shape -- has
# no way to take it back.  Measured 2026-11-17: an interrupted run left five
# such records and every later run was refused.  They are matched by the exact
# label this check gives its fixtures (`smoke` / `smoke-<case>`), never by a
# user's label, and dropped with a line saying so.
own_leftovers=''
if [ -d "$runtime_home/data/agentq-requests" ]; then
    for candidate in "$runtime_home"/data/agentq-requests/smoke-*.json; do
        [ -e "$candidate" ] || [ -L "$candidate" ] || continue
        leftover_label=$(jq -r '.task_label // empty' "$candidate" 2>/dev/null || true)
        case "$leftover_label" in
            smoke|smoke-run|smoke-fail|smoke-bin|smoke-fullwording|smoke-line|smoke-literal|smoke-queued|smoke-ambiguous|smoke-ambiguous-old)
                printf 'dropping a record left by an earlier run of this check: %s (label %s)\n' \
                    "${candidate##*/}" "$leftover_label" >&2
                rm -f -- "$candidate"
                continue
                ;;
            # …but every record this check's server writes carries
            # `task_label = "agentq:" + request id`, and the request id is
            # `smoke-<pid>-<UTC stamp>` plus a case suffix (`-run`, `-blk12`,
            # `-queued`, …) -- so NONE of the fixed words above can ever match
            # a live record.  Measured 2026-11-20: a run interrupted (SIGTERM
            # from stopping the suite) right after the first submit left
            # `agentq:smoke-<pid>-<stamp>-run`, this guard could not recognise
            # it, and EVERY later run was refused -- the permanent self-brick
            # the fixed-word arm was written to prevent, still reachable
            # through the one label it left out.  Match the shape the check
            # builds (this file's own id comment: `smoke-` + pid + UTC stamp),
            # never a bare `smoke-*`: a user label that merely starts with
            # "smoke" is not this check's.
            # TWO arms, because `$request_id` itself is bare: the FIRST submit
            # carries `agentq:smoke-<pid>-<stamp>` with no case suffix, and a
            # pattern requiring `Z-` missed exactly that record -- the same
            # permanent self-brick through the one shape the first fix left out
            # (measured 2026-11-21 in review).
            agentq:smoke-[0-9]*-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z|agentq:smoke-[0-9]*-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z-*)
                printf 'dropping a record left by an earlier run of this check: %s (label %s)\n' \
                    "${candidate##*/}" "$leftover_label" >&2
                rm -f -- "$candidate"
                continue
                ;;
        esac
        own_leftovers="$own_leftovers ${candidate##*/}"
    done
fi
if [ -n "$own_leftovers" ]; then
    printf 'a previous run of this check left request record(s) in the runtime:%s\n' "$own_leftovers" >&2
    printf 'Run `%s remove <task-id>` for each, or delete those record files, then re-run.\n' "$server" >&2
    printf '%s\n' '(Pueue recycles numeric task ids, so submitting onto them would read as an identity collision.)' >&2
    exit 1
fi

# submit
if ! submit_output=$("$server" submit --workdir "$work" --label smoke \
        --request-id "$request_id" -- sh -c 'printf smoke-ok'); then
    printf '%s\n' 'submit failed' >&2
    exit 1
fi
task_id=$(jq -er '.task_id' <<<"$submit_output") || {
    printf 'submit returned no task_id: %s\n' "$submit_output" >&2
    exit 1
}
cleanup_task_ids="$cleanup_task_ids $task_id"

# lookup must find the same task
lookup_output=$("$server" lookup "$request_id") || {
    printf '%s\n' 'lookup failed' >&2
    exit 1
}
test "$(jq -r '.task_id' <<<"$lookup_output")" = "$task_id" || {
    printf '%s\n' 'lookup returned a different task_id' >&2
    exit 1
}

# status must list it
status_output=$("$server" status) || {
    printf '%s\n' 'status failed' >&2
    exit 1
}
jq -e --argjson id "$task_id" '.tasks | has($id|tostring)' <<<"$status_output" >/dev/null || {
    printf 'status does not list task %s\n' "$task_id" >&2
    exit 1
}

# wait must reach a terminal state.  The contract has three shapes:
#   {task: {...}}                     -- completed; exit 0 only if the task succeeded
#   {task_id, state: "removed"}       -- removed while waiting; exit 5
#   {task_id, state: "unavailable"}   -- final state unknown; exit 6
# A successful wait therefore means exit 0 AND a task whose Done.result is
# "Success".  Exit code alone is not enough, and neither is the payload alone.
wait_status=0
wait_output=$("$server" wait "$task_id") || wait_status=$?
if [ "$wait_status" -ne 0 ]; then
    printf 'wait exited %s: %s\n' "$wait_status" "$wait_output" >&2
    exit 1
fi
jq -e '.task.status.Done.result == "Success"' <<<"$wait_output" >/dev/null || {
    printf 'wait did not report a successful task: %s\n' "$wait_output" >&2
    exit 1
}

# A failing task must NOT be reported as a success.  This is the other half of
# the contract above, and it is the half a caller is most likely to get wrong:
# submit a command that exits non-zero and require wait to reject it.
failure_request_id="${request_id}-fail"
if ! failure_submit=$("$server" submit --workdir "$work" --label smoke-fail \
        --request-id "$failure_request_id" -- sh -c 'exit 7'); then
    printf '%s\n' 'submit of the failing task failed' >&2
    exit 1
fi
failure_task_id=$(jq -er '.task_id' <<<"$failure_submit") || {
    printf 'failing submit returned no task_id: %s\n' "$failure_submit" >&2
    exit 1
}
cleanup_task_ids="$cleanup_task_ids $failure_task_id"
failure_status=0
failure_output=$("$server" wait "$failure_task_id") || failure_status=$?
if [ "$failure_status" -ne 1 ]; then
    printf 'wait for a task that exited non-zero must exit 1, got %s: %s\n' \
        "$failure_status" "$failure_output" >&2
    exit 1
fi
# Positive assertion, not "the one bad value is absent".  The previous form only
# failed when jq PARSED the body and found "Success", so an empty body and a
# non-JSON body both passed the check (measured 2026-11-28): exactly the two
# shapes a broken wait would produce.  Requiring a parseable, non-Success Done
# result makes those fail here instead of three steps later.
if ! jq -e '.task.status.Done.result != "Success"' <<<"$failure_output" >/dev/null 2>&1; then
    printf 'wait for a failing task did not report a parseable non-Success Done result: %s\n' \
        "$(head -c 300 <<<"$failure_output")" >&2
    exit 1
fi
# And the predicate must actually REJECT the shapes the old one accepted, or
# this is just a differently-worded no-op.  Pinned inline because the two bad
# bodies cannot be produced through the real server on demand.
for bad_body in '' 'not json at all' '{"task":{"status":{"Done":{"result":"Success"}}}}'; do
    if jq -e '.task.status.Done.result != "Success"' <<<"$bad_body" >/dev/null 2>&1; then
        printf 'the failed-task wait assertion would accept a bad body: [%s]\n' "$bad_body" >&2
        exit 1
    fi
done

# cancel on a task that has already finished: exit 2, but with the
# `task_not_running` class -- NOT `protocol_error`.  This is the case 02 cannot
# cover (its runtime is a stub with no real tasks), and it is exactly the case
# where a caller must not "fix the arguments": the answer is to read
# status/wait, and the machine-readable reason is what tells it so.
finished_cancel_status=0
finished_cancel_stderr=$("$server" cancel "$failure_task_id" 2>&1 >/dev/null) || finished_cancel_status=$?
if [ "$finished_cancel_status" -ne 2 ]; then
    printf 'cancel of a finished task exited %s, expected 2: %s\n' \
        "$finished_cancel_status" "$finished_cancel_stderr" >&2
    exit 1
fi
if ! grep -qF -- 'task is not running' <<<"$finished_cancel_stderr"; then
    printf 'cancel of a finished task did not say "task is not running": %s\n' \
        "$finished_cancel_stderr" >&2
    exit 1
fi
if ! grep -qxF -- "agentq-server: reason=task_not_running" <<<"$finished_cancel_stderr"; then
    printf 'cancel of a finished task did not carry reason=task_not_running: %s\n' \
        "$finished_cancel_stderr" >&2
    exit 1
fi

# lookup for an unknown request id must be exit 3 with state not_found -- not a
# completion, and not something a caller may treat as a transient error.
lookup_status=0
lookup_output=$("$server" lookup "${request_id}-absent") || lookup_status=$?
if [ "$lookup_status" -ne 3 ]; then
    printf 'lookup of an unknown request exited %s, expected 3: %s\n' \
        "$lookup_status" "$lookup_output" >&2
    exit 1
fi
jq -e '.state == "not_found"' <<<"$lookup_output" >/dev/null || {
    printf 'lookup of an unknown request did not report not_found: %s\n' "$lookup_output" >&2
    exit 1
}

# A stale EMPTY operation lock must be recovered rather than blocking forever.
# This exercises stat_mtime (the lock's mtime decides staleness) and the
# recovery branch in acquire_operation_lock -- a path nothing else here covers,
# and one that is impractical to trigger by hand on a live install.
lock_directory="$runtime_home/runtime/agentq-operation.lock"
if [ -e "$lock_directory" ]; then
    printf 'operation lock already present before the recovery check: %s\n' "$lock_directory" >&2
    exit 1
fi
mkdir -p "$lock_directory"
# Backdate well past the server's empty-lock grace period.
# A failure to backdate means this assertion cannot be made -- which is NOT the
# same as the contract holding.  It used to print "skipping the recovery check"
# and fall through while the summary line still claimed `stale-lock=recovered`.
touch -t 202001010000 "$lock_directory" 2>/dev/null || {
    printf '%s\n' 'cannot backdate the lock directory; the stale-lock recovery contract was NOT exercised' >&2
    exit 1
}
if [ -d "$lock_directory" ]; then
    if ! "$server" status >/dev/null 2>"$work/recovery.stderr"; then
        printf 'status failed while recovering a stale empty lock: %s\n' \
            "$(head -1 "$work/recovery.stderr")" >&2
        exit 1
    fi
    if [ -e "$lock_directory" ]; then
        printf '%s\n' 'a stale empty operation lock was not recovered' >&2
        exit 1
    fi
fi

# ---------------------------------------------------------------------------
# cancel: the two paths, and what each one must NOT be reported as.
#
# SKILL.md gives cancel two success shapes:
#   running target -> pueue kill    -> {action: cancel_requested, cancellation_requested_at}
#   queued  target -> pueue remove  -> the same, plus cancellation_mode: "queued_removed"
# and says the second one must make a later `wait` report removed/5 rather than
# a completed task.  Nothing else in smoke/ covers either path, and both are
# easy to get wrong in the direction that matters: reporting a cancelled task
# as a finished one.
# ---------------------------------------------------------------------------

cancel_cleanup_ids=''

# --- a running task: cancel must kill it, and wait must not call it a success
running_request_id="${request_id}-run"
if ! running_submit=$("$server" submit --workdir "$work" --label smoke-run \
        --request-id "$running_request_id" -- sleep 60); then
    printf '%s\n' 'submit for the running-cancel case failed' >&2
    exit 1
fi
running_task_id=$(jq -er '.task_id' <<<"$running_submit") || {
    printf 'running-cancel submit returned no task_id: %s\n' "$running_submit" >&2
    exit 1
}
cancel_cleanup_ids="$cancel_cleanup_ids $running_task_id"

# The task must actually be running before cancel takes the kill path.
running_ready=0
for _ in $(seq 1 40); do
    if "$server" status 2>/dev/null \
        | jq -e --argjson id "$running_task_id" \
            '.tasks[($id|tostring)].status | has("Running")' >/dev/null 2>&1; then
        running_ready=1
        break
    fi
    sleep 0.5
done
if [ "$running_ready" -ne 1 ]; then
    printf 'task %s never reached Running; cannot exercise the kill path\n' \
        "$running_task_id" >&2
    exit 1
fi

running_cancel_status=0
running_cancel=$("$server" cancel "$running_task_id") || running_cancel_status=$?
if [ "$running_cancel_status" -ne 0 ]; then
    printf 'cancel of a running task exited %s: %s\n' \
        "$running_cancel_status" "$running_cancel" >&2
    exit 1
fi
jq -e '.action == "cancel_requested"' <<<"$running_cancel" >/dev/null || {
    printf 'cancel of a running task did not report cancel_requested: %s\n' "$running_cancel" >&2
    exit 1
}
jq -e '.cancellation_requested_at' <<<"$running_cancel" >/dev/null || {
    printf 'cancel did not report cancellation_requested_at: %s\n' "$running_cancel" >&2
    exit 1
}
# A killed task is not a removed one: queued_removed must not appear here.
if jq -e '.cancellation_mode == "queued_removed"' <<<"$running_cancel" >/dev/null 2>&1; then
    printf 'cancel of a running task claimed queued_removed: %s\n' "$running_cancel" >&2
    exit 1
fi

# wait must reject it.  The underlying result is Killed or Failed depending on
# the platform, so assert the contract (not Success, cancellation recorded)
# rather than a particular word.
killed_status=0
killed_output=$("$server" wait "$running_task_id") || killed_status=$?
if [ "$killed_status" -eq 0 ]; then
    printf 'wait exited 0 for a cancelled task: %s\n' "$killed_output" >&2
    exit 1
fi
if jq -e '.task.status.Done.result == "Success"' <<<"$killed_output" >/dev/null 2>&1; then
    printf 'wait reported Success for a cancelled task: %s\n' "$killed_output" >&2
    exit 1
fi
jq -e '.task.agentq.cancellation_requested_at' <<<"$killed_output" >/dev/null || {
    printf 'wait did not surface cancellation_requested_at: %s\n' "$killed_output" >&2
    exit 1
}
jq -e '.task.agentq.cancellation_reason == "user_requested"' <<<"$killed_output" >/dev/null || {
    printf 'wait did not surface cancellation_reason user_requested: %s\n' "$killed_output" >&2
    exit 1
}

# --- a queued task: cancel must remove it, and wait must report removed/5
#
# A task whose log is not valid UTF-8 must come back base64-encoded rather than
# as mangled text.  SKILL.md requires a caller to decode `output_base64` when
# `output_encoding` is "base64"; returning the bytes as a string would silently
# corrupt them.  `--tail all` is the WHOLE-FILE shape: Pueue refuses the read
# and says so in `output`.  The default (numbered) tail has a different shape --
# it replaces just the offending LINE (asserted separately below).
binary_request_id="${request_id}-bin"
if ! binary_submit=$("$server" submit --workdir "$work" --label smoke-bin \
        --request-id "$binary_request_id" -- \
        sh -c 'printf "\377\376\000binary\377"'); then
    printf '%s\n' 'submit for the binary-log case failed' >&2
    exit 1
fi
binary_task_id=$(jq -er '.task_id' <<<"$binary_submit") || {
    printf 'binary-log submit returned no task_id: %s\n' "$binary_submit" >&2
    exit 1
}
cancel_cleanup_ids="$cancel_cleanup_ids $binary_task_id"
cleanup_task_ids="$cleanup_task_ids $binary_task_id"
binary_wait_status=0
"$server" wait "$binary_task_id" >/dev/null 2>&1 || binary_wait_status=$?
if [ "$binary_wait_status" -ne 0 ]; then
    printf 'the binary-log task did not succeed (wait exited %s)\n' "$binary_wait_status" >&2
    exit 1
fi

binary_log_status=0
binary_log=$("$server" logs "$binary_task_id" --tail all 2>"$work/binary.err") || binary_log_status=$?
if [ "$binary_log_status" -ne 0 ]; then
    printf 'logs --tail all exited %s for a non-UTF-8 log: %s\n' \
        "$binary_log_status" "$(head -1 "$work/binary.err")" >&2
    exit 1
fi
jq -e '.output_encoding == "base64"' <<<"$binary_log" >/dev/null || {
    printf 'a non-UTF-8 log was not reported as base64: %s\n' \
        "$(head -c 200 <<<"$binary_log")" >&2
    exit 1
}
jq -e '.output_base64 | type == "string" and length > 0' <<<"$binary_log" >/dev/null || {
    printf 'a base64 log response carried no output_base64: %s\n' \
        "$(head -c 200 <<<"$binary_log")" >&2
    exit 1
}
# Decoding must reproduce the exact bytes the command wrote.  Compare against a
# fresh encoding of the expected bytes so a truncated or re-encoded payload is
# caught rather than merely "some base64".
decoded=$(jq -r '.output_base64' <<<"$binary_log" | base64 -d 2>/dev/null | od -An -tx1 | tr -d ' \n') || {
    printf 'the base64 log payload did not decode: %s\n' \
        "$(head -c 200 <<<"$binary_log")" >&2
    exit 1
}
expected=$(printf '\377\376\000binary\377' | od -An -tx1 | tr -d ' \n')
if [ "$decoded" != "$expected" ]; then
    printf 'the decoded log did not match the bytes written: %s vs %s\n' \
        "$decoded" "$expected" >&2
    exit 1
fi

# The `--tail all` wording can ALSO be a task's own output (a task that greps
# Pueue logs prints it verbatim).  Matching the text alone re-encoded such a
# log as base64 and contradicted the documented meaning of `output_encoding`
# ("the target output is not UTF-8") -- measured 2026-11-08 on the 0.1.24
# asset: an honest task was answered as base64.  Both wordings now decide by
# comparing the rendered window against the raw file, so this task must keep
# its plain output while the binary-log case above stays base64.
fullwording_request_id="${request_id}-fullw"
if ! fullwording_submit=$("$server" submit --workdir "$work" --label smoke-fullword \
        --request-id "$fullwording_request_id" -- \
        sh -c 'printf "x\n(Pueue error) Failed to read local log output file: stream did not contain valid UTF-8\ny\n"'); then
    printf '%s\n' 'submit for the full-wording control failed' >&2
    exit 1
fi
fullwording_task_id=$(jq -er '.task_id' <<<"$fullwording_submit") || {
    printf 'full-wording submit returned no task_id: %s\n' "$fullwording_submit" >&2
    exit 1
}
cancel_cleanup_ids="$cancel_cleanup_ids $fullwording_task_id"
cleanup_task_ids="$cleanup_task_ids $fullwording_task_id"
"$server" wait "$fullwording_task_id" >/dev/null 2>&1 || {
    printf '%s\n' 'the full-wording control task did not succeed' >&2
    exit 1
}
fullwording_status=0
fullwording_log=$("$server" logs "$fullwording_task_id" --tail all 2>"$work/fullwording.err") || fullwording_status=$?
if [ "$fullwording_status" -ne 0 ]; then
    printf 'logs --tail all exited %s for a task printing the full wording: %s\n' \
        "$fullwording_status" "$(head -1 "$work/fullwording.err")" >&2
    exit 1
fi
# --tail all returns the file content verbatim, INCLUDING its trailing newline
# (measured: a full-mode answer for "hello\n" is "hello\n"), so trim it before
# the comparison.
jq -e '((.output | rtrimstr("\n")) == "x\n(Pueue error) Failed to read local log output file: stream did not contain valid UTF-8\ny") and (has("output_encoding") | not)' \
    <<<"$fullwording_log" >/dev/null || {
    printf 'a task that printed the full wording itself was not returned as plain text: %s\n' \
        "$(head -c 200 <<<"$fullwording_log")" >&2
    exit 1
}

# The DEFAULT (numbered) tail renders an unreadable line differently: Pueue
# substitutes `Pueue: Failed to read line.` for that line and exits 0.  That
# text is byte-identical to a task printing the line itself (measured
# 2026-11-07), so the server cannot trust the text -- it re-reads the raw
# window.  Both directions are asserted on two tasks, or a fix that always
# re-encodes (or never does) would pass one and fail the other.
line_request_id="${request_id}-line"
if ! line_submit=$("$server" submit --workdir "$work" --label smoke-line \
        --request-id "$line_request_id" -- \
        sh -c 'printf "alpha\n\377\nomega\n"'); then
    printf '%s\n' 'submit for the default-tail invalid-line case failed' >&2
    exit 1
fi
line_task_id=$(jq -er '.task_id' <<<"$line_submit") || {
    printf 'default-tail submit returned no task_id: %s\n' "$line_submit" >&2
    exit 1
}
cancel_cleanup_ids="$cancel_cleanup_ids $line_task_id"
cleanup_task_ids="$cleanup_task_ids $line_task_id"
"$server" wait "$line_task_id" >/dev/null 2>&1 || {
    printf '%s\n' 'the default-tail invalid-line task did not succeed' >&2
    exit 1
}
line_status=0
line_log=$("$server" logs "$line_task_id" 2>"$work/line.err") || line_status=$?
if [ "$line_status" -ne 0 ]; then
    printf 'logs (default tail) exited %s for a log with one invalid line: %s\n' \
        "$line_status" "$(head -1 "$work/line.err")" >&2
    exit 1
fi
jq -e '.output_encoding == "base64"' <<<"$line_log" >/dev/null || {
    printf 'a default-tail log with invalid bytes was not reported as base64: %s\n' \
        "$(head -c 200 <<<"$line_log")" >&2
    exit 1
}
line_decoded=$(jq -r '.output_base64' <<<"$line_log" | base64 -d 2>/dev/null | od -An -tx1 | tr -d ' \n') || {
    printf 'the default-tail base64 payload did not decode: %s\n' \
        "$(head -c 200 <<<"$line_log")" >&2
    exit 1
}
line_expected=$(printf 'alpha\n\377\nomega\n' | od -An -tx1 | tr -d ' \n')
if [ "$line_decoded" != "$line_expected" ]; then
    printf 'the default-tail log did not reproduce the bytes written: %s vs %s\n' \
        "$line_decoded" "$line_expected" >&2
    exit 1
fi

# Control: a task that genuinely PRINTS the marker must keep its plain output.
# Without this, "always re-encode when the marker is seen" would pass the case
# above while mislabeling honest output as non-UTF-8.
literal_request_id="${request_id}-lite"
if ! literal_submit=$("$server" submit --workdir "$work" --label smoke-literal \
        --request-id "$literal_request_id" -- \
        sh -c 'printf "alpha\nPueue: Failed to read line.\nomega\n"'); then
    printf '%s\n' 'submit for the literal-marker control failed' >&2
    exit 1
fi
literal_task_id=$(jq -er '.task_id' <<<"$literal_submit") || {
    printf 'literal-marker submit returned no task_id: %s\n' "$literal_submit" >&2
    exit 1
}
cancel_cleanup_ids="$cancel_cleanup_ids $literal_task_id"
cleanup_task_ids="$cleanup_task_ids $literal_task_id"
"$server" wait "$literal_task_id" >/dev/null 2>&1 || {
    printf '%s\n' 'the literal-marker control task did not succeed' >&2
    exit 1
}
literal_status=0
literal_log=$("$server" logs "$literal_task_id" 2>"$work/literal.err") || literal_status=$?
if [ "$literal_status" -ne 0 ]; then
    printf 'logs (default tail) exited %s for a task printing the marker text: %s\n' \
        "$literal_status" "$(head -1 "$work/literal.err")" >&2
    exit 1
fi
jq -e '(.output == "alpha\nPueue: Failed to read line.\nomega") and (has("output_encoding") | not)' \
    <<<"$literal_log" >/dev/null || {
    printf 'a task that printed the marker itself lost its plain output: %s\n' \
        "$(head -c 200 <<<"$literal_log")" >&2
    exit 1
}

# The marker/secondary reads in `compact_log` run inside `logs`, which is
# called in an `if`/assignment context where errexit is OFF.  Each one used to
# end `|| var=''`: ONE jq failure left the marker empty and the substituted
# Pueue text was passed through as the task's own output with exit 0.  That is
# the FALL-OPEN direction, the opposite of the re-encode arm above, and none of
# the cases here could see it because a healthy jq never fails.
#
# The shim resolves the real jq first and fails exactly ONE argv -- the
# marker read's program -- so the case cannot pass by breaking jq generally.
# The argv is matched by its LITERAL source text, not by "some jq call after
# the Pueue read": two later reads share the same `< file` form, and a shim
# keyed on order would fire on the wrong one if the code were reordered.
logs_jq_shim_dir="$work/bin-jq-logs"
mkdir -p "$logs_jq_shim_dir"
logs_jq_real=$(command -v jq)
# The shim's own "already fired" flag lives in a file, not a shell variable: the
# variable was assigned here and only read inside the heredoc, which shellcheck
# reports as SC2034 -- and the state has to be visible to the shim process
# anyway, which a variable in this shell is not.
cat > "$logs_jq_shim_dir/jq" <<SH
#!/bin/sh
# Fail ONLY the compact_log marker read, once.  Every other call (including
# the ones inside the server that render the final JSON) goes to the real jq.
for a in "\$@"; do
    case "\$a" in
    *'contains("(Pueue error) Failed to read local log output file:")'*)
        if [ ! -f "$work/jq-logs-fired" ]; then
            : > "$work/jq-logs-fired"
            printf 'protocol-roundtrip probe: injected one compact_log jq read failure\n' >&2
            exit 5
        fi
        ;;
    esac
done
exec "$logs_jq_real" "\$@"
SH
chmod 700 "$logs_jq_shim_dir/jq"
fallopen_status=0
PATH="$logs_jq_shim_dir:$PATH" "$server" logs "$line_task_id" >"$work/fallopen.out" 2>"$work/fallopen.err" || fallopen_status=$?
if [ "$fallopen_status" -eq 0 ]; then
    printf '%s\n' 'a jq failure while reading the log marker was answered as success (exit 0): the substituted Pueue text may have been passed off as the task output' >&2
    exit 1
fi
if [ "$fallopen_status" -ne 2 ]; then
    printf 'a jq failure while reading the log marker exited %s, expected 2 (a loud refusal)\n' \
        "$fallopen_status" >&2
    exit 1
fi
if ! grep -q 'reason=protocol_error' "$work/fallopen.err"; then
    printf '%s\n' 'a jq failure while reading the log marker did not carry reason=protocol_error' >&2
    head -5 "$work/fallopen.err" >&2
    exit 1
fi
# And the refusal must also CLEAN UP.  `fail` runs inside the assignment's
# command substitution, so its `exit 2` ends only that subshell: a fix that
# forgets the parent's `return` passes every assertion above and still leaks
# the runtime temporary file -- one per failure, forever.  Anchored on the
# refusal's OWN path: the suffix is what compact_log's first argument creates,
# so this cannot see a temporary file another command happened to leave.
if compgen -G "$runtime_home/runtime/*.agentq-log*" >/dev/null; then
    printf '%s\n' 'the jq-failure refusal left its runtime temporary file behind: the guarded read fails loudly but does not clean up' >&2
    ls -1 "$runtime_home"/runtime/*.agentq-log* >&2
    exit 1
fi

# A FINISHED task whose log file is gone (rotation, cleanup) must not be
# reported as output either: the log is unavailable, which the contract already
# spells as `{"task_id":N,"state":"unavailable"}` with exit 6 (the same shape
# the identity-changed arm uses).  The file is removed directly -- pueue's
# `clean` would drop the TASK as well and exercise a different path.
deleted_log_path="$runtime_home/data/task_logs/$binary_task_id.log"
if [ ! -f "$deleted_log_path" ]; then
    printf 'cannot locate the finished task log to remove: %s\n' "$deleted_log_path" >&2
    exit 1
fi
rm -f "$deleted_log_path"
deleted_log_status=0
deleted_log_output=$("$server" logs "$binary_task_id" --tail all 2>"$work/deleted-log.err") || deleted_log_status=$?
jq -e --argjson id "$binary_task_id" \
    '.task_id == $id and .state == "unavailable"' <<<"$deleted_log_output" >/dev/null 2>&1 || {
    printf 'logs after the log file was removed: expected exit 6 unavailable, got exit %s: %s\n' \
        "$deleted_log_status" "$(head -c 300 <<<"$deleted_log_output")" >&2
    exit 1
}
if [ "$deleted_log_status" -ne 6 ]; then
    printf 'logs after the log file was removed exited %s, expected 6: %s\n' \
        "$deleted_log_status" "$(head -c 300 <<<"$deleted_log_output")" >&2
    exit 1
fi

# A log window bigger than the limit must answer `6/unavailable`, not a
# 50 MiB JSON string (measured 2026-11-27: that answered 0 with ~420 MiB peak
# RSS and several copies of the file in temp).  A truncated answer would be
# worse than no answer -- it LOOKS complete -- so the response names the limit
# and the caller can retry with a smaller --tail.  The log is grown in place
# after the task finished; no new submit is needed.
# NOTE: no `[ -f "$deleted_log_path" ]` guard here.  The previous case just
# REMOVED that file, so the guard would be permanently false and this whole
# block would never run -- measured 2026-11-27: the first version of this case
# passed with the limit set to a trillion bytes, i.e. it asserted nothing.
if true; then
    # Re-create the log with content over the 16 MiB cap rather than 17M lines.
    oversize_bytes=$((16777216 + 4096))
    mkdir -p "$(dirname "$deleted_log_path")"
    oversize_block=$(printf '%016384d' 0)
    oversize_blocks=$((oversize_bytes / 16384 + 1))
    oversize_tmp="$work/oversize.log"
    : > "$oversize_tmp"
    block_index=0
    while [ "$block_index" -lt "$oversize_blocks" ]; do
        printf '%s' "$oversize_block" >> "$oversize_tmp"
        block_index=$((block_index + 1))
    done
    cp "$oversize_tmp" "$deleted_log_path"
    chmod 600 "$deleted_log_path"
    oversize_status=0
    oversize_out=$("$server" logs "$binary_task_id" --tail all 2>"$work/oversize.err") || oversize_status=$?
    if [ "$oversize_status" -ne 6 ]; then
        printf 'logs on an over-limit window exited %s, expected 6: %s\n' \
            "$oversize_status" "$(head -c 200 "$work/oversize.err")" >&2
        exit 1
    fi
    jq -e --argjson id "$binary_task_id" \
        '.task_id == $id and .state == "unavailable" and .limit_bytes == 16777216' \
        <<<"$oversize_out" >/dev/null 2>&1 || {
        printf 'logs on an over-limit window did not name the cap: %s\n' \
            "$(head -c 300 <<<"$oversize_out")" >&2
        exit 1
    }
    if grep -q 'retry with a smaller --tail' "$work/oversize.err" || [ ! -s "$work/oversize.err" ]; then
        :
    else
        printf 'the over-limit refusal gave no actionable stderr: %s\n' \
            "$(head -1 "$work/oversize.err")" >&2
        exit 1
    fi
    rm -f "$deleted_log_path" "$oversize_tmp"
fi

# Queued means "no slot free": the victim has to be behind a task that is
# Running when it is submitted.
#
# The case does not predict Pueue -- it looks.  TWO 300-second blockers are
# queued FIRST, at parallelism 1, so at most one runs and the victim submitted
# behind them has nowhere to go; the group is normalised to 1 and the value is
# asserted before the case relies on it (see below).  A try that finds the
# victim started removes it (never `cancel`: a cancellation marker would poison
# the replay case below) and retries under a new request id; a third retry adds
# one more blocker.  The older shape -- zero blockers, then "lower the group to
# 0" -- is gone because `pueue parallel 0` means UNLIMITED, not paused
# (pueue 4.0.4 `parallel --help`, measured 2026-11-21), and the first try on a
# fresh group could dispatch the victim before any blocker existed.
#
# Every observation comes from the server.  `pueue status` is not evidence: it
# reported tasks as Running that never started, and a `sleep 60` as done after a
# second.  When no try queues the victim the case FAILS and says what it saw --
# it never passes without having exercised `queued_removed`.
blocker_started_id=''
task_status_name() {
    local id=$1
    local snapshot
    snapshot=$("$server" status 2>/dev/null) || {
        printf 'Unreadable'
        return 0
    }
    # An id Pueue no longer holds, and one whose row says Removed, are both "not
    # there"; a snapshot that will not parse is neither -- reporting it as
    # "Absent" would let a broken read pass for a completed removal.
    jq -r --argjson id "$id" \
        '.tasks[($id|tostring)] // "Absent"
         | if type != "object" then "Absent"
           else (.status | if type == "object" and ((keys[0]) == "Removed") then "Absent"
                           elif type == "object" then (keys[0]) else "Absent" end)
           end' \
        <<<"$snapshot" || true
    if ! jq -e . >/dev/null 2>&1 <<<"$snapshot"; then
        printf 'Unreadable'
    fi
}
task_shows_queued() {
    local id=$1
    local snapshot
    snapshot=$("$server" status 2>/dev/null) || return 1
    jq -e --argjson id "$id" '.tasks[($id|tostring)].status | has("Queued")' \
        <<<"$snapshot" >/dev/null 2>&1
}
# The check's own end/drop primitive: these are tasks this run created, and every
# call is a harness action.  Deliberately the only way this block ends a task --
# together with `add_blocker`, it is the whole surface where the queue is
# mutated.  The failure is PRINTED rather than swallowed: measured 2026-11-17,
# a `remove` that failed here left a record behind, and the run went on to a
# less informative "ambiguous" failure later (it also took minutes longer,
# because the victim was still Running).
agentq_task_harness() {
    local subcommand=$1
    local id=$2
    local status=0
    "$server" "$subcommand" "$id" >/dev/null 2>&1 || status=$?
    [ "$status" -eq 0 ] ||
        printf 'task %s %s exited %s\n' "$id" "$subcommand" "$status" >&2
    return 0
}

# End a task this run created and REQUIRE it to be gone. The primitive above
# tolerates a non-zero cancel/remove because "already gone" answers 2 for both
# -- but a cleanup that only PRINTS the failure and returns 0 lets the check
# exit 0 while leaving a task or a request record behind (review round eight:
# measured once with `remove` answering 2 and the run still green). Every
# caller that ends a task from an EARLIER run, or a victim whose slot the next
# step needs, goes through this one instead.
end_task_and_require_absent() {
    local id=$1
    local waited=0
    agentq_task_harness cancel "$id"
    agentq_task_harness remove "$id"
    remove_raw_task "$id"
    while [ "$(task_status_name "$id")" != Absent ]; do
        if [ "$waited" -ge 60 ]; then
            printf 'task %s survived cleanup (%s); later cases would run against its residue\n' \
            "$id" "$(task_status_name "$id")" >&2
            exit 1
        fi
        sleep 0.5
        waited=$((waited + 1))
    done
}

# Tasks added through `pueue add` DIRECTLY (the blockers) have no AgentQ
# request record, so every server-mediated cancel/remove answers2
# "AgentQ task metadata does not identify its request" -- measured 2026-11-21
# while this round's teardown left two Done blockers behind and then failed
# its own Absent assertion. The server was always the wrong tool for them;
# these helpers drive pueue itself.
remove_raw_task() { # $1=id
    PUEUE_CONFIG_PATH="$runtime_home/config/pueue.yml" "$runtime_home/pueue" remove "$1" >/dev/null 2>&1 || true
}
end_raw_task() { # $1=id; kill, wait out of Running/Queued, remove, require Absent
    local id=$1 waited=0 state
    PUEUE_CONFIG_PATH="$runtime_home/config/pueue.yml" "$runtime_home/pueue" kill "$id" >/dev/null 2>&1 || true
    while :; do
        state=$(pueue_task_state "$id")
        case "$state" in
            Running|Queued) ;;
            *) break ;;
        esac
        if [ "$waited" -ge 60 ]; then
            printf 'task %s stayed %s after a kill; later cases would starve behind it\n' "$id" "$state" >&2
            exit 1
        fi
        sleep 0.5
        waited=$((waited + 1))
    done
    remove_raw_task "$id"
    waited=0
        while :; do
        state=$(pueue_task_state "$id")
            case "$state" in
        Absent|Removed) return 0 ;;
        esac
            if [ "$waited" -ge 60 ]; then
            printf 'task %s survived cleanup (%s)\n' "$id" "$state" >&2
        exit 1
        fi
        sleep 0.5
    waited=$((waited + 1))
    done
}
blocker_ids=''
add_blocker() {
    local output
    local blocker_id
    if ! output=$(PUEUE_CONFIG_PATH="$runtime_home/config/pueue.yml" \
            "$runtime_home/pueue" add --group agentq --working-directory "$work" \
            -- env AGENTQ_SMOKE_BLOCKER=1 sleep 300 2>&1); then
        printf 'could not queue a blocker task: %s\n' "$output" >&2
        exit 1
    fi
    blocker_id=$(sed -n 's/.*(id \([0-9][0-9]*\))\..*/\1/p' <<<"$output")
    if [ -z "$blocker_id" ]; then
        printf 'could not read the blocker task id from: %s\n' "$output" >&2
        exit 1
    fi
    # Registered before anything else can fail: an unregistered blocker would
    # hold a slot for 300 seconds, and the trap could only wait it out.
    cleanup_task_ids="$cleanup_task_ids $blocker_id"
    blocker_ids="$blocker_ids $blocker_id"
    # No stdout at all -- the caller gets the id through this variable.  This
    # check captures the output of every command between itself and some later
    # ones, and a stray line would corrupt them (measured here once: a printed id
    # ended up inside a parsed JSON value).
    blocker_started_id=$blocker_id
}
pueue_parallel() {
    PUEUE_CONFIG_PATH="$runtime_home/config/pueue.yml" \
        "$runtime_home/pueue" parallel --group agentq "$1" >/dev/null 2>&1 || true
}

victim_request_id="${request_id}-queued"

# A pueued that came back up (restart, crash) restores its task list, and a
# blocker that outlived a killed run of THIS check holds a slot before this run
# adds anything -- measured 2026-11-17 in the shared sandbox.  Only tasks that
# carry this check's own blocker marker are ended here, and a restored victim
# carrying this request id's own label; the record below is dropped only once
# the victim task is really gone, because a record deleted under a live task is
# how a later submit on the id answers `ambiguous`.
# FAIL-CLOSED: a snapshot that cannot be read proves nothing, so the records
# below are only dropped when the read SUCCEEDED and every stale victim is
# confirmed gone (the old initial value of 1 answered "absent" for a failed
# read and deleted the records anyway).
stale_victim_absent=0
if stale_snapshot=$("$server" status 2>/dev/null); then
    stale_victim_absent=1
    # Both of this case's request ids, since the second try uses its own.
    stale_victim_ids=$(jq -r --arg v1 "$victim_request_id" --arg v2 "${request_id}-queued2" \
        '.tasks | to_entries[]
         | select((.value.label // "") == ("agentq:" + $v1)
                  or (.value.label // "") == ("agentq:" + $v2)) | .key' \
        <<<"$stale_snapshot" 2>/dev/null || true)
    for stale_id in $(jq -r --arg v1 "$victim_request_id" --arg v2 "${request_id}-queued2" \
            '.tasks | to_entries[]
             | select((.value.command // "") | contains("AGENTQ_SMOKE_BLOCKER=1")
                      or (.value.label // "") == ("agentq:" + $v1)
                      or (.value.label // "") == ("agentq:" + $v2))
             | .key' <<<"$stale_snapshot" 2>/dev/null || true); do
        printf 'ending a task left by an earlier run of this check: %s\n' "$stale_id" >&2
        end_task_and_require_absent "$stale_id"
    done
    if [ -n "$stale_victim_ids" ]; then
        for stale_id in $stale_victim_ids; do
            for _ in $(seq 1 20); do
                [ "$(task_status_name "$stale_id")" = Absent ] && break
                sleep 0.5
            done
            [ "$(task_status_name "$stale_id")" = Absent ] || stale_victim_absent=0
        done
    fi
fi
# The id is FIXED across tries, which is the point -- a started victim's record
# must be replaced, not duplicated -- so anything an interrupted earlier run
# left on it has to go first.  Every record this check plants carries the
# `$request_id` prefix, so this cannot reach a deployment's own requests.  A
# stale victim whose task would not go away keeps its record.
if [ "$stale_victim_absent" -eq 1 ]; then
    rm -f -- "${request_record_directory:?}/$victim_request_id.json"
    rm -f -- "${request_record_directory:?}/${request_id}-queued2.json"
fi

victim_queued=0
victim_task_id=''
victim_request_id_used=''
victim_states=''
# The case needs the group's ONLY slot busy when the victim is submitted: with
# two blockers queued under the deployment's parallelism of 1, at most one can
# run, so the victim has nowhere to go.  Normalise first -- an interrupted run
# of this check may have left the group at another value -- and assert the
# value took, because the rest of the case is meaningless otherwise.
# NOTE: 0 is NOT a pause.  `pueue parallel 0` means UNLIMITED (pueue 4.0.4
# `parallel --help`: "Setting this to 0 means an unlimited amount of parallel
# tasks"), and an earlier revision of this case used it as if it paused the
# group -- measured 2026-11-21: with 0 set, the two blockers ran concurrently
# (327 02:15:09-02:20:10 next to 328 02:16:25-02:21:25) and the victim was
# dispatched instead of Queued.
pueue_parallel 1
queued_group_parallel=$(PUEUE_CONFIG_PATH="$runtime_home/config/pueue.yml" \
    "$runtime_home/pueue" status --json 2>/dev/null \
    | jq -r '.groups.agentq.parallel_tasks // "?"' 2>/dev/null || printf '?')
if [ "$queued_group_parallel" != 1 ]; then
    printf 'cannot put the agentq group at parallelism 1 (live value: %s); the queued-cancel case needs its only slot busy\n' \
        "$queued_group_parallel" >&2
    exit 1
fi
# The blocker set is fixed before the first submit.  Measured 2026-11-17 on a
# pueued that had been running for days: the victim reaches Running within a
# second of its submit, so by the time a second try could add a blocker it has
# already finished -- "add one only if the first try started" always arrived too
# late.  Every blocker here is registered for cleanup first.
#
# Two, not more: a restarting pueued restores a KILLED task as Running, so a
# second blocker can still be busy when this runs.  What the case needs is that
# the victim's submit has NO free slot; if the Running count already fills the
# group (whatever its setting says), one Running blocker is enough.  The count
# is logged either way, so a green run says which shape it saw.
add_blocker
first_blocker_id=$blocker_started_id
add_blocker
second_blocker_id=$blocker_started_id
for _ in $(seq 1 60); do
    blockers_running=0
    for blocker in $first_blocker_id $second_blocker_id; do
        [ "$(task_status_name "$blocker")" = Running ] && blockers_running=$((blockers_running + 1))
    done
    [ "$blockers_running" -ge 1 ] && break
    sleep 0.5
done
if [ "${blockers_running:-0}" -lt 1 ]; then
    for blocker in $first_blocker_id $second_blocker_id; do
        printf 'blocker %s is %s\n' "$blocker" "$(task_status_name "$blocker")" >&2
    done
    printf 'no blocker task reached Running; cannot exercise the queued path\n' >&2
    exit 1
fi
printf 'queued-cancel setup: blockers running=%s group=%s\n' "$blockers_running" \
    "$(PUEUE_CONFIG_PATH="$runtime_home/config/pueue.yml" "$runtime_home/pueue" status --json 2>/dev/null \
        | jq -r '.groups.agentq.parallel_tasks // "?"' 2>/dev/null || printf '?')" >&2
# A victim this case ended has a tombstone once the removal finishes, and
# `submit` answers `already consumed` (exit 2) for an id that has one --
# measured twice.  So each try submits under its OWN id; only the id of the
# victim that stayed Queued is used by the assertions below.
victim_try=0
victim_try_ids=''
start_victim() {
    victim_try=$((victim_try + 1))
    victim_try_ids="$victim_try_ids $victim_try"
    victim_request_id="${request_id}-queued"
    [ "$victim_try" -gt 1 ] && victim_request_id="${request_id}-queued${victim_try}"
    if [ "$victim_try" -ge 3 ]; then
        # Third and later: a blocker that has definitely started by now.
        add_blocker
    fi
    if ! victim_submit=$("$server" submit --workdir "$work" --label smoke-queued \
            --request-id "$victim_request_id" -- sleep 60); then
        printf 'submit for the queued-cancel case failed (try %s)\\n' "$victim_try" >&2
        exit 1
    fi
    # No pause after the submit, and none before it either: the blockers hold
    # the group's only slot for the whole window (two queued 300-second
    # sleepers at parallelism 1 -- when the first ends, the second takes the
    # slot), so the victim stays Queued until the cancel runs.  An earlier
    # revision paused here instead, writing `pueue_parallel 0`; that set the
    # group to UNLIMITED (see the normalisation above), dispatched both the
    # queued blocker and the victim, and the cancel then answered
    # task_not_running (measured 2026-11-21: "task 329 cancel exited 2").
    if ! victim_task_id=$(jq -er '.task_id' <<<"$victim_submit"); then
        printf 'queued-cancel submit returned no task_id: %s\n' "$victim_submit" >&2
        exit 1
    fi
    victim_request_id_used=$victim_request_id
    cleanup_task_ids="$cleanup_task_ids $victim_task_id"
    for _ in $(seq 1 10); do
        if task_shows_queued "$victim_task_id"; then
            victim_queued=1
            break
        fi
        sleep 0.5
    done
    if [ "$victim_queued" -eq 1 ]; then
        victim_state=$(task_status_name "$victim_task_id")
        return 0
    fi
    victim_state=$(task_status_name "$victim_task_id")
    # End it with `remove` (never `cancel`, which would leave a cancellation
    # marker for the replay case below) and wait until the server no longer
    # lists it, so the slot it held is really free for the next try.
     end_task_and_require_absent "$victim_task_id"
    return 0
}
start_victim
while [ "$victim_queued" -ne 1 ] && [ "$victim_try" -lt 5 ]; do
    victim_states="$victim_states $victim_state"
    start_victim
done
[ "$victim_queued" -eq 1 ] && victim_states="$victim_states $(task_status_name "$victim_task_id")"
if [ "$victim_queued" -ne 1 ]; then
    printf 'a submitted task was never Queued (tries: %s; states: %s); the queued-cancel path was NOT exercised\n' \
        "${victim_try_ids# }" "${victim_states:-none}" >&2
    exit 1
fi
victim_request_id=$victim_request_id_used
queued_log_status=0
queued_log=$("$server" logs "$victim_task_id" 2>"$work/queued-log.err") || queued_log_status=$?
jq -e '.output == "" and (.task | type == "object")' <<<"$queued_log" >/dev/null 2>&1 || {
    printf 'logs on a Queued task: expected exit 0 with empty output, got exit %s: %s\n' \
        "$queued_log_status" "$(head -c 300 <<<"$queued_log")" >&2
    exit 1
}
if [ "$queued_log_status" -ne 0 ]; then
    printf 'logs on a Queued task exited %s, expected 0: %s\n' \
        "$queued_log_status" "$(head -c 300 <<<"$queued_log")" >&2
    exit 1
fi
if grep -qF '(Pueue error)' <<<"$queued_log"; then
    printf 'logs on a Queued task returned Pueue diagnostics as task output: %s\n' \
        "$(head -c 300 <<<"$queued_log")" >&2
    exit 1
fi

queued_cancel_status=0
queued_cancel=$("$server" cancel "$victim_task_id") || queued_cancel_status=$?
if [ "$queued_cancel_status" -ne 0 ]; then
    printf 'cancel of a queued task exited %s: %s\n' \
        "$queued_cancel_status" "$queued_cancel" >&2
    exit 1
fi
jq -e '.cancellation_mode == "queued_removed"' <<<"$queued_cancel" >/dev/null || {
    # Name the operation that actually ran, so a wrong branch is not mistaken
    # for a missing field: `kill`-shaped answers carry neither `state` nor
    # `cancellation_mode`, and this is the only place that can tell.
    queued_cancel_shape=$(jq -r '"action=" + (.action // "-") + " mode=" + (.cancellation_mode // "-") + " state=" + (.state // "-")' <<<"$queued_cancel" 2>/dev/null || true)
    printf 'cancel of a queued task did not report queued_removed (%s): %s\n' \
        "${queued_cancel_shape:-unparseable answer}" "$queued_cancel" >&2
    exit 1
}
jq -e '.action == "cancel_requested"' <<<"$queued_cancel" >/dev/null || {
    printf 'queued cancel did not report cancel_requested: %s\n' "$queued_cancel" >&2
    exit 1
}
# The field must EXIST before the replay comparison below can mean anything: if
# it vanished from both responses the comparison would be null == null and pass
# vacuously (measured 2026-10-06 by deleting it from the server's templates --
# this check stayed green).  The running path asserts the field at its own
# cancel; the queued path did not.
[ "$(jq -r '.cancellation_requested_at | type' <<<"$queued_cancel")" = string ] || {
    printf 'queued cancel did not report a cancellation_requested_at: %s\n' "$queued_cancel" >&2
    exit 1
}

# A cancel whose task has already left Pueue must REPLAY, not fail.  A confirmed
# cancellation is recorded in the task's cancellation marker (state
# "requested") and that marker outlives the task, so asking again must return
# the same answer with reused:true and exit 0 -- not "unknown AgentQ task id"
# with exit 2, which is the code for an argument error and would tell a caller

# its retry was malformed.  This is the queued_removed case above, replayed.
replay_status=0
replay_output=$("$server" cancel "$victim_task_id" 2>"$work/replay.err") || replay_status=$?
if [ "$replay_status" -ne 0 ]; then
    printf 'replaying a confirmed cancel exited %s, expected 0: %s\n' \
        "$replay_status" "$(head -1 "$work/replay.err")" >&2
    exit 1
fi
jq -e '.action == "cancel_requested"' <<<"$replay_output" >/dev/null || {
    printf 'a replayed cancel did not report cancel_requested: %s\n' "$replay_output" >&2
    exit 1
}
jq -e '.reused == true' <<<"$replay_output" >/dev/null || {
    printf 'a replayed cancel did not report reused: %s\n' "$replay_output" >&2
    exit 1
}
# The replay must report the ORIGINAL cancellation time, not a new one.
[ "$(jq -r '.cancellation_requested_at' <<<"$replay_output")" \
    = "$(jq -r '.cancellation_requested_at' <<<"$queued_cancel")" ] || {
    printf 'the replayed cancel changed cancellation_requested_at: %s vs %s\n' \
        "$(jq -r '.cancellation_requested_at' <<<"$replay_output")" \
        "$(jq -r '.cancellation_requested_at' <<<"$queued_cancel")" >&2
    exit 1
}

# The queued-cancel window is over.  End the blockers NOW rather than leaving
# them to the EXIT trap: they are 300-second sleepers, the second starts the
# moment the first ends, and the cases below submit tasks and wait for them
# (ambiguous identity, batch round-trip, cancel-while-running).  A blocker
# still holding the group's only slot starves every one of them until it
# expires -- measured 2026-11-21: the second blocker was still Running when
# this line was reached.  Both are already registered for the trap, so ending
# them here only moves the cleanup earlier.
# A kill is asynchronous and `remove` refuses a task that is still Running
# (measured 2026-11-21: removing immediately after the cancel answered exit 2
# for both blockers), so cancel both first, wait for them to leave Running,
# only then remove -- and wait for the removal, because the cases below need
# the slot for real.
pueue_task_state() { # $1=id; the Pueue status key, Absent when the id is gone
    PUEUE_CONFIG_PATH="$runtime_home/config/pueue.yml" "$runtime_home/pueue" status --json 2>/dev/null \
        | jq -r --arg id "$1" \
            '.tasks[$id].status // "Absent" | if type == "object" then keys[0] else "Absent" end' \
                2>/dev/null || printf 'Unreadable'
}
for blocker in $blocker_ids; do
    end_raw_task "$blocker"
done
for blocker in $blocker_ids; do
    for _ in $(seq 1 60); do
        case "$(pueue_task_state "$blocker")" in
            Running|Queued) sleep 0.5 ;;
            *) break ;;
        esac
    done
    remove_raw_task "$blocker"
done
# Every blocker -- including any a third retry added -- must be GONE before the
# cases below submit and wait: one left Running would hold the group's only
# slot for its whole 300 seconds.
for blocker in $blocker_ids; do
    blocker_gone=0
    for _ in $(seq 1 60); do
        case "$(pueue_task_state "$blocker")" in
            Absent|Removed) blocker_gone=1; break ;;
            *) sleep 0.5 ;;
        esac
    done
    if [ "$blocker_gone" -ne 1 ]; then
        printf 'a queued-case blocker is still in the queue after the window: %s (%s); later cases would starve behind it\n' \
            "$blocker" "$(pueue_task_state "$blocker")" >&2
        exit 1
    fi
done

# The replay must be pinned to the same task INSTANCE.  Pueue reuses numeric
# task ids, so a cancellation marker left behind by an earlier task that had
# this id must not make an unrelated task look like a replay.  Plant exactly
# that: a marker whose recorded creation time disagrees with the creation time
# AgentQ recorded for the id, and require the cancel to be refused.
# These two directories are created by the server during its own startup
# (ensure_cancellation_directory / ensure_request_directory) BEFORE any
# protocol work, so by the time this line runs -- after a full submit cycle --
# they must exist.  A missing directory is an environment fault, not a reason
# to skip: fail loudly.  (Previously this was `if [ -d ... ]` with a dead
# `if true` inside, so a missing directory skipped the assertion silently while
# the summary line still claimed `reuse-replay=reused` -- a false green the
# summary's own comment said had been fixed.)
if [ ! -d "$runtime_home/data/agentq-cancellations" ] || [ ! -d "$runtime_home/data/agentq-requests" ]; then
    printf 'protocol-roundtrip: AgentQ data directories are missing after a submit cycle; the runtime is unusable: %s\n' \
        "$runtime_home/data" >&2
    exit 1
fi
{
    printf '{"task_id":%s,"created_at":"2001-01-01T00:00:00Z","requested_at":"2001-01-01T00:00:01Z","reason":"user_requested","state":"requested"}\n' \
        "$stale_task_id" > "$stale_marker"
    printf '{"version":1,"request_id":"smoke-stale-instance-aaaa","payload":{"workdir":"%s","label":"stale","argv":["true"]},"task_label":"agentq:smoke-stale-instance-aaaa","state":"accepted","task_id":%s,"task_created_at":"2002-02-02T00:00:00Z","created_at":"2001-01-01T00:00:00Z"}\n' \
        "$work" "$stale_task_id" > "$stale_record"
    stale_marker_created=1
    stale_record_created=1
}
if [ "$stale_marker_created" -eq 1 ] && [ "$stale_record_created" -eq 1 ]; then
    stale_status=0
    stale_output=$("$server" cancel "$stale_task_id" 2>"$work/stale.err") || stale_status=$?
    rm -f -- "$stale_marker" "$stale_record"
    if [ "$stale_status" -ne 2 ]; then
        printf 'a stale marker at a reused task id was treated as a replay (exit %s): %s\n' \
            "$stale_status" "$stale_output" >&2
        exit 1
    fi
    grep -q 'unknown AgentQ task id' "$work/stale.err" || {
        printf 'a stale marker was refused for the wrong reason: %s\n' \
            "$(head -1 "$work/stale.err")" >&2
        exit 1
    }
fi

# A replay must also survive task-id REUSE.  Pueue recycles numeric ids, so an id
# that several tasks have used accumulates several records, while the
# cancellation marker names only the LATEST instance.  A scan that returns the
# FIRST record carrying the id therefore compares the marker against an EARLIER
# instance's creation time, refuses a perfectly valid replay with exit 2
# "unknown AgentQ task id", and tells the caller its retry was malformed.
# Plant exactly that shape: two records for one id, the first-sorting one
# belonging to an older instance, and a marker naming the newer one.  The cancel
# must still replay.
reused_fixture_ready=0
# The directory guard for this block is the one above (a missing AgentQ data
# directory already exited 1), so these writes run unconditionally rather than
# hiding behind a second `[ -d ... ] &&` whose failure the summary would not
# see.
{
    printf '{"version":1,"request_id":"smoke-reuse-instance-aaaa","payload":{"workdir":"%s","label":"reuse-older","argv":["true"]},"task_label":"agentq:smoke-reuse-instance-aaaa","state":"accepted","task_id":%s,"task_created_at":"2003-03-03T00:00:00Z","created_at":"2003-03-03T00:00:00Z"}\n' \
        "$work" "$reused_task_id" > "$reused_older_record"
    printf '{"version":1,"request_id":"smoke-reuse-instance-bbbb","payload":{"workdir":"%s","label":"reuse-newer","argv":["true"]},"task_label":"agentq:smoke-reuse-instance-bbbb","state":"accepted","task_id":%s,"task_created_at":"2004-04-04T00:00:00Z","created_at":"2004-04-04T00:00:00Z"}\n' \
        "$work" "$reused_task_id" > "$reused_newer_record"
    printf '{"task_id":%s,"created_at":"2004-04-04T00:00:00Z","requested_at":"2004-04-04T00:00:01Z","reason":"user_requested","state":"requested"}\n' \
        "$reused_task_id" > "$reused_marker"
    reused_fixture_ready=1
}
if [ "$reused_fixture_ready" -eq 1 ]; then
    reused_status=0
    reused_output=$("$server" cancel "$reused_task_id" 2>"$work/reused.err") || reused_status=$?
    rm -f -- "$reused_marker" "$reused_older_record" "$reused_newer_record"
    if [ "$reused_status" -ne 0 ]; then
        printf 'a replay at a REUSED task id was refused (exit %s), so a caller would be told its retry was malformed: %s\n' \
            "$reused_status" "$(head -1 "$work/reused.err")" >&2
        exit 1
    fi
    jq -e '.reused == true' <<<"$reused_output" >/dev/null || {
        printf 'a replay at a reused task id did not report reused: %s\n' "$reused_output" >&2
        exit 1
    }
fi

# A marker from an OLDER instance of a recycled id must be DELETED, not merely
# ignored.  `remove_cancellation_marker_for_task` only removes a marker whose
# created_at equals the instance it is called with, so the branch that means
# "this marker belongs to some other instance" called it with the CURRENT
# created_at -- a call that can never match by construction, i.e. a branch that
# reads as cleanup and removes nothing.  Consequence: the stale marker survives,
# and once the current instance leaves Pueue (rc=4) a later `cancel` for this id
# finds a marker whose created_at IS recorded as an older instance and answers
# `cancel_requested` / reused:true about a task nobody cancelled.
#
# The observation point is the finished task's id: a cancel on it takes the
# stale-marker branch and then fails `task is not running`, so nothing else
# writes a marker afterwards and the file's presence is the whole assertion.
stale_cleanup_marker="$runtime_home/data/agentq-cancellations/$task_id.json"
finished_cancel_status=0
printf '{"task_id":%s,"created_at":"2001-01-01T00:00:00Z","requested_at":"2001-01-01T00:00:01Z","reason":"user_requested","state":"requested"}\n' \
    "$task_id" > "$stale_cleanup_marker"
"$server" cancel "$task_id" >"$work/finished-cancel.out" 2>"$work/finished-cancel.err" ||
    finished_cancel_status=$?
if [ "$finished_cancel_status" -ne 2 ]; then
    printf 'cancelling a finished task exited %s, expected 2 with task_not_running: %s\n' \
        "$finished_cancel_status" "$(head -1 "$work/finished-cancel.err")" >&2
    rm -f -- "$stale_cleanup_marker"
    exit 1
fi
if [ -e "$stale_cleanup_marker" ] || [ -L "$stale_cleanup_marker" ]; then
    printf '%s\n' 'a cancellation marker from an older instance of this task id survived the cancel that found it; it will make a later cancel for this id answer reused:true about a task nobody cancelled' >&2
    rm -f -- "$stale_cleanup_marker"
    exit 1
fi
stale_marker_cleanup='removed'

# This is the assertion the whole case exists for: a task removed because it
# was cancelled must NOT come back as a completed task.
queued_wait_status=0
queued_wait=$("$server" wait "$victim_task_id") || queued_wait_status=$?
if [ "$queued_wait_status" -ne 5 ]; then
    printf 'wait after queued_removed exited %s, expected 5: %s\n' \
        "$queued_wait_status" "$queued_wait" >&2
    exit 1
fi
jq -e '.state == "removed"' <<<"$queued_wait" >/dev/null || {
    printf 'wait after queued_removed did not report removed: %s\n' "$queued_wait" >&2
    exit 1
}
if jq -e '.task.status.Done.result' <<<"$queued_wait" >/dev/null 2>&1; then
    printf 'wait after queued_removed reported a task result: %s\n' "$queued_wait" >&2
    exit 1
fi

# lookup must agree: the same request id is removed/5, not not_found and not a
# completion.
queued_lookup_status=0
queued_lookup=$("$server" lookup "$victim_request_id") || queued_lookup_status=$?
if [ "$queued_lookup_status" -ne 5 ]; then
    printf 'lookup after queued_removed exited %s, expected 5: %s\n' \
        "$queued_lookup_status" "$queued_lookup" >&2
    exit 1
fi
jq -e '.state == "removed"' <<<"$queued_lookup" >/dev/null || {
    printf 'lookup after queued_removed did not report removed: %s\n' "$queued_lookup" >&2
    exit 1
}

# --- a STASHED task must be removable, not killed (measured 2026-12-14)
#
# `Stashed` is a state AgentQ never creates -- stashing is something a human
# does to a queue it also uses -- and the removable predicate used to know only
# `Queued`.  So `cancel` on a stashed task fell through to `pueue kill`, which
# refuses it ("The command failed for tasks: <id>" on pueue 4.0.4) while
# `pueue remove` takes it ("Tasks removed from list"), and the answer was
# 4/cancellation_pending FOR EVER: nothing changes a stashed task's state on
# its own, and the caller is told that 4 means "stop, do not retry".  The task
# was simply uncancellable, and every attempt left a pending cancellation
# marker that makes later lookups answer cancellation_pending too.
#
# This case runs after the queued case has asserted its own wait/lookup and
# after that case's blockers are gone, so it creates its own slot holder: a
# victim has to be Queued first, because Pueue cannot stash a task that has
# started (measured 2026-12-14: `stash` on a Running task answers exit 1 for
# that task id).  The blocker is ended before the case returns, because the
# cases below submit tasks and wait for them.
stash_blocker_before=$blocker_started_id
add_blocker
stash_blocker_id=$blocker_started_id
stash_request_id="${request_id}-stashed"
if ! stash_submit=$("$server" submit --workdir "$work" --label smoke-stashed \
        --request-id "$stash_request_id" -- sleep 60); then
    printf '%s\n' 'submit for the stashed-cancel case failed' >&2
    exit 1
fi
stash_task_id=$(jq -er '.task_id' <<<"$stash_submit") || {
    printf 'stashed-cancel submit returned no task_id: %s\n' "$stash_submit" >&2
    exit 1
}
cleanup_task_ids="$cleanup_task_ids $stash_task_id"
stash_queued=0
for _ in $(seq 1 10); do
    if task_shows_queued "$stash_task_id"; then
        stash_queued=1
        break
    fi
    sleep 0.5
done
if [ "$stash_queued" -ne 1 ]; then
    printf 'the stashed-cancel victim never reached Queued (state %s); the stashed-cancel path was NOT exercised\n' \
        "$(task_status_name "$stash_task_id")" >&2
    exit 1
fi
if ! PUEUE_CONFIG_PATH="$runtime_home/config/pueue.yml" \
        "$runtime_home/pueue" stash "$stash_task_id" >/dev/null 2>&1; then
    printf 'pueue refused to stash the case victim %s\n' "$stash_task_id" >&2
    exit 1
fi
stash_state=$(task_status_name "$stash_task_id")
if [ "$stash_state" != Stashed ]; then
    printf 'the victim did not reach Stashed (state %s); the assertion below would test nothing\n' \
        "$stash_state" >&2
    exit 1
fi
stash_cancel_status=0
stash_cancel=$("$server" cancel "$stash_task_id" 2>"$work/stashed-cancel.err") || stash_cancel_status=$?
if [ "$stash_cancel_status" -ne 0 ]; then
    printf 'cancel of a STASHED task exited %s, expected 0 -- a stashed task is removable, not killable: %s\n' \
        "$stash_cancel_status" "$(head -1 "$work/stashed-cancel.err")" >&2
    exit 1
fi
jq -e '.action == "cancel_requested" and .cancellation_mode == "queued_removed"' <<<"$stash_cancel" >/dev/null || {
    printf 'cancel of a stashed task did not report queued_removed: %s\n' "$stash_cancel" >&2
    exit 1
}
for _ in $(seq 1 20); do
    [ "$(task_status_name "$stash_task_id")" = Absent ] && break
    sleep 0.5
done
if [ "$(task_status_name "$stash_task_id")" != Absent ]; then
    printf 'the stashed task was still listed after its cancel reported a confirmed removal\n' >&2
    exit 1
fi
# Free the slot for the cases below.  `add_blocker` already registered this id
# for the EXIT trap, so ending it here only moves the cleanup earlier.
if [ "$stash_blocker_id" != "$stash_blocker_before" ] && [ -n "$stash_blocker_id" ]; then
    end_raw_task "$stash_blocker_id"
fi

# Clean up every task this case created.  `remove` is what archives the request
# record; leaving the records behind would let them accumulate on a long-lived
# runtime, and because Pueue reuses numeric task ids a later run can then see
# two active records sharing one id and get a genuine "ambiguous AgentQ
# identity" failure.
#
# But Pueue REFUSES to remove a task that is still Running (measured on the
# local sandbox: `pueue remove <id>` against a Running task returns
# `The command failed for tasks: <id>`, exit 1, instantly -- it is not a slow
# path that a retry loop can wait out).  The long-running tasks here are `sleep 60`
# (and the queued-case blockers `sleep 300`, so the queue window cannot be
# outlived by its own slot holder), so a
# remove-only loop keeps re-attempting an impossible removal for its whole
# budget while the task is alive, then reports "cleanup left an active request
# record".  That is how the Linux CI job flaked (2026-10-10: one record still
# active when the 40x0.5s budget expired; the rerun and three local runs
# passed).  Land each task in a terminal state FIRST, via `cancel` --
# the documented order (SKILL.md workflow: cancel to stop, remove once finished)
# -- then the existing remove loop.  `cancel` on an already-removed or
# already-finished id exits 2, which is expected here and ignored.
#
# A single `remove` after cancel can still race the in-flight kill: the record
# is left in `removing` (exit 4) rather than archived.  That is exactly the
# documented meaning of `removing` -- the intent is persisted and only another
# explicit `remove` continues it -- so retry until the record is gone.
#
# The invariant is "no active request record still references this task id",
# not "remove exited 0": the victim is already removed, so `remove` on it exits
# 2, which is equally clean.  Checking the records themselves also means a
# server that wrongly reports success cannot fake the cleanup.
# (`request_record_directory` and `record_still_active` are defined at the top,
# next to the EXIT trap that also uses them -- one definition, two callers.)
cleanup_remaining=''
for id in $cancel_cleanup_ids; do
    "$server" cancel "$id" >/dev/null 2>&1 || true
    for _ in $(seq 1 40); do
        record_still_active "$id" || break
        "$server" remove "$id" >/dev/null 2>&1 || true
        record_still_active "$id" || break
        sleep 0.5
    done
    # A still-held record here is the planted second instance: the run died
    # before the ambiguous-identity case removed it (the victim actually
    # started in the queued case and is held for the line below, which names
    # it).  `remove` cannot finish an ambiguous identity, so name it and drop
    # it: it is this check's own fixture, and leaving it makes every later run
    # see an identity collision it did not create.
    if [ -e "$ambiguous_record" ]; then
        printf 'cleanup: dropping the planted %s record\n' "${ambiguous_record##*/}" >&2
        rm -f -- "${ambiguous_record:?}"
    fi
    record_still_active "$id" && cleanup_remaining="$cleanup_remaining $id"
done
if [ -n "$cleanup_remaining" ]; then
    printf 'cleanup left an active request record for task(s):%s\n' "$cleanup_remaining" >&2
    exit 1
fi

# doctor is the documented first call on a new host, and its happy path was
# never exercised -- only its argument rejection was.  It must report the
# runtime it is actually using (versions on stderr) and end with a usable queue
# status on stdout, so that a caller can tell "host is ready" from "host is
# half-deployed" instead of silently falling back to plain SSH.
doctor_status=0
doctor_out=$("$server" doctor 2>"$work/doctor.err") || doctor_status=$?
if [ "$doctor_status" -ne 0 ]; then
    printf 'doctor exited %s: %s\n' "$doctor_status" "$(head -1 "$work/doctor.err")" >&2
    exit 1
fi
grep -q '^pueue=' "$work/doctor.err" || {
    printf 'doctor did not report the pueue version: %s\n' \
        "$(head -c 200 "$work/doctor.err")" >&2
    exit 1
}
grep -q '^pueued=' "$work/doctor.err" || {
    printf 'doctor did not report the pueued version: %s\n' \
        "$(head -c 200 "$work/doctor.err")" >&2
    exit 1
}
# AgentQ's own version, distinct from the queue implementation's two lines
# above.  Asserted against the constant in the server asset being run, so this
# cannot pass with a stale or hardcoded literal -- and smoke/01 keeps that
# constant in step with the two installers and README.md.
agentq_recorded=$(grep -m1 '^agentq_version=' "$server" || true)
agentq_recorded=${agentq_recorded#agentq_version=}
agentq_recorded=${agentq_recorded#\'}
agentq_recorded=${agentq_recorded%\'}
if [ -z "$agentq_recorded" ]; then
    printf '%s\n' 'the server asset records no agentq_version constant; doctor cannot report one' >&2
    exit 1
fi
grep -qx "agentq=$agentq_recorded" "$work/doctor.err" || {
    printf 'doctor did not report the AgentQ version (expected agentq=%s): %s\n' \
        "$agentq_recorded" "$(head -c 200 "$work/doctor.err")" >&2
    exit 1
}
jq -e 'type == "object" and (.group | type == "object")' <<<"$doctor_out" >/dev/null || {
    printf 'doctor did not end with a usable queue status: %s\n' \
        "$(head -c 200 <<<"$doctor_out")" >&2
    exit 1
}

# logs must be retrievable
"$server" logs "$task_id" >/dev/null || {
    printf '%s\n' 'logs failed' >&2
    exit 1
}

# remove must succeed, for both tasks
for id in "$task_id" "$failure_task_id"; do
    "$server" remove "$id" >/dev/null || {
        printf 'remove failed for task %s\n' "$id" >&2
        exit 1
    }
done

# ---------------------------------------------------------------------------
# When two instances share one recycled task id, `wait` must refuse to guess.
# Pueue recycles numeric ids, so a long-lived runtime can hold an older record
# for an id alongside the live task using it now.  Reporting either instance's
# outcome as the other's is exactly the confusion instance-binding exists to
# prevent, so the contract is exit 6 / {"state": "unavailable"} -- the same
# "cannot confirm" answer `wait` gives when the queue is unreachable.  This is
# the id-reuse safety half of that work (the replay half is covered above).
#
# No separate control is needed here: the two `wait` assertions earlier in this
# script already require real answers (exit 0 + Done.result == "Success", and a
# rejected failure), so a server that answered 6 to everything would fail there
# rather than pass here.
# ---------------------------------------------------------------------------
ambiguous_request_id="${request_id}-ambiguous"
if ! ambiguous_submit=$("$server" submit --workdir "$work" --label smoke-ambiguous \
        --request-id "$ambiguous_request_id" -- sleep 60); then
    printf '%s\n' 'submit for the ambiguous-identity case failed' >&2
    exit 1
fi
ambiguous_task_id=$(jq -er '.task_id' <<<"$ambiguous_submit") || {
    printf 'ambiguous-identity submit returned no task_id: %s\n' "$ambiguous_submit" >&2
    exit 1
}

# Plant the second instance: a well-formed record for a DIFFERENT request that
# claims the same task id at a different creation time.  It must be valid in
# every other respect -- an invalid record is rejected by the metadata loader
# before the identity check ever runs, which would make this pass for the wrong
# reason (measured: the run dies at an earlier protocol step instead).
printf '{"version":1,"request_id":"smoke-ambiguous-old-aaaa","payload":{"workdir":"%s","label":"ambiguous-old","argv":["true"]},"task_label":"agentq:smoke-ambiguous-old-aaaa","state":"accepted","task_id":%s,"task_created_at":"2005-05-05T00:00:00Z","created_at":"2005-05-05T00:00:00Z"}\n' \
    "$work" "$ambiguous_task_id" > "$ambiguous_record"

ambiguous_status=0
ambiguous_output=$("$server" wait "$ambiguous_task_id" 2>"$work/ambiguous.err") || ambiguous_status=$?
# `status --task` must answer the SAME thing as `wait`/`logs` in this state.
# Measured before the 0.1.24 guard: 0 with Done+Success here while `wait` and
# `logs` both returned 6/unavailable -- and this is the documented polling
# fallback, so a caller could report the success `wait` refused to vouch for.
ambiguous_task_status_status=0
ambiguous_task_status=$("$server" status --task "$ambiguous_task_id" 2>"$work/ambiguous-task.err") || ambiguous_task_status_status=$?
rm -f -- "$ambiguous_record"

if [ "$ambiguous_status" -ne 6 ]; then
    printf 'wait on an id shared by two instances exited %s, expected 6: %s\n' \
        "$ambiguous_status" "$ambiguous_output" >&2
    exit 1
fi
jq -e '.state == "unavailable"' <<<"$ambiguous_output" >/dev/null || {
    printf 'wait on an ambiguous id did not report unavailable: %s\n' "$ambiguous_output" >&2
    exit 1
}
# Exit 6 must never carry a verdict: a caller that reads only the payload must
# not be able to mistake this for a finished task.
jq -e 'has("task") | not' <<<"$ambiguous_output" >/dev/null || {
    printf 'wait on an ambiguous id also reported a task outcome: %s\n' "$ambiguous_output" >&2
    exit 1
}
grep -q 'ambiguous AgentQ identity' "$work/ambiguous.err" || {
    printf 'an ambiguous id was refused for the wrong reason: %s\n' \
        "$(head -1 "$work/ambiguous.err")" >&2
    exit 1
}

if [ "$ambiguous_task_status_status" -ne 6 ]; then
    printf 'status --task on an id shared by two instances exited %s, expected 6: %s\n' \
        "$ambiguous_task_status_status" "$ambiguous_task_status" >&2
    exit 1
fi
jq -e --argjson id "$ambiguous_task_id" \
    '.task_id == $id and .state == "unavailable" and (has("task") | not)' \
    <<<"$ambiguous_task_status" >/dev/null || {
    printf 'status --task on an ambiguous id did not report unavailable: %s\n' \
        "$ambiguous_task_status" >&2
    exit 1
}
grep -q 'ambiguous AgentQ identity' "$work/ambiguous-task.err" || {
    printf 'status --task refused an ambiguous id for the wrong reason: %s\n' \
        "$(head -1 "$work/ambiguous-task.err")" >&2
    exit 1
}

# Clean up: the planted record is gone, so the id is unambiguous again and the
# task can be removed normally.  Cancel FIRST for the same reason as the loop
# above -- this task is `sleep 60` and still Running, and Pueue will not remove
# a running task.  Assert on the records themselves rather than on remove's exit
# code -- a server that wrongly reported success could not fake it.
# The task itself may already be gone -- measured 2026-11-17: the ambiguous
# task was absent from the server while its record was still on disk, and a
# `remove` that needs a live task then leaves the record forever.  So the loop
# ends on either condition: the record gone (normal), or the TASK gone (the
# record can no longer be finished by any command and has to be dropped).
ambiguous_task_cancel=$("$server" cancel "$ambiguous_task_id" 2>&1) || true
for _ in $(seq 1 40); do
    record_still_active "$ambiguous_task_id" || break
    [ "$(task_status_name "$ambiguous_task_id")" = Absent ] && break
    "$server" remove "$ambiguous_task_id" >/dev/null 2>&1 || true
    record_still_active "$ambiguous_task_id" || break
    sleep 0.5
done
if record_still_active "$ambiguous_task_id" &&
    [ "$(task_status_name "$ambiguous_task_id")" = Absent ]; then
    # Only the RECORD is left, and no command can finish it (remove needs the
    # task, the tombstone path needs a `removing` record).  Name it and drop it.
    printf 'ambiguous task %s is gone from the server; dropping its leftover record %s\n' \
        "$ambiguous_task_id" \
        "$(jq -rs 'map(.request_id // "-") | join(",")' "$request_record_directory"/*.json 2>/dev/null || true)" >&2
    rm -f -- "${request_record_directory:?}/${ambiguous_request_id:?}.json"
fi
if record_still_active "$ambiguous_task_id"; then
    printf 'cleanup left an active request record for ambiguous task %s (cancel said: %s)\n' \
        "$ambiguous_task_id" "$ambiguous_task_cancel" >&2
    exit 1
fi
if record_still_active "$ambiguous_task_id"; then
    printf 'cleanup left an active request record for ambiguous task %s; recorded ids: %s\n' \
        "$ambiguous_task_id" \
        "$(jq -rs 'map(.task_id // "-") | join(",")' "$request_record_directory"/*.json 2>/dev/null || true)" >&2
    exit 1
fi
# Registered for the EXIT trap as well: the assertion above runs only on the
# success path, and a failure between here and the end of the script would
# otherwise leave this record behind.
cleanup_task_ids="$cleanup_task_ids $ambiguous_task_id"

# ---------------------------------------------------------------------------
# The compact views (0.1.11): status --summary, status --task <id>, and
# doctor's default summary queue section.  Each is asserted against real Pueue
# output, so a shape that the client validators would reject fails here first.
# `agentq:` is AgentQ's own Pueue label namespace.  A user label with that
# prefix made `remove --label` unable to tell a user label from a raw one --
# measured 2026-11-07: `remove --label <raw label>` deleted the task whose USER
# label equalled that string and left the raw label's own task alive, exit 0.
# Both the producer and the consumer refuse the prefix; the positive control
# below pins that only the PREFIX is reserved.
reserved_submit_status=0
reserved_submit_out=$("$server" submit --workdir "$work" --label 'agentq:reserved-probe' \
    --request-id "${request_id}-resv" -- sh -c true 2>"$work/reserved.err") || reserved_submit_status=$?
if [ "$reserved_submit_status" -ne 2 ]; then
    printf 'submit accepted a label with the reserved agentq: prefix (exit %s): %s\n' \
        "$reserved_submit_status" "$(head -c 200 <<<"$reserved_submit_out")" >&2
    exit 1
fi
grep -q 'reserved prefix agentq:' "$work/reserved.err" || {
    printf 'the reserved-prefix rejection did not name the reason: %s\n' \
        "$(head -1 "$work/reserved.err")" >&2
    exit 1
}
grep -q 'reason=protocol_error' "$work/reserved.err" || {
    printf 'the reserved-prefix rejection carried the wrong reason class: %s\n' \
        "$(tail -1 "$work/reserved.err")" >&2
    exit 1
}

# The LAST --label used to be the only one validated (`label=$2` overwrites), so
# `--label agentq:x --label ok` passed HERE while both clients reject the first
# occurrence -- measured 2026-12-03: exit 0, task created.  A caller that skips
# the clients (plain ssh, which the contract allows) could plant a reserved
# label.  Every occurrence is checked now.
repeat_submit_status=0
repeat_submit_out=$("$server" submit --workdir "$work" --label 'agentq:reserved-probe' \
    --label 'not-reserved' --request-id "${request_id}-resv2" -- sh -c true 2>"$work/reserved-repeat.err") ||
    repeat_submit_status=$?
if [ "$repeat_submit_status" -ne 2 ]; then
    printf 'submit accepted a reserved label because a LATER --label replaced it (exit %s): %s\n' \
        "$repeat_submit_status" "$(head -c 200 <<<"$repeat_submit_out")" >&2
    exit 1
fi
grep -q 'reserved prefix agentq:' "$work/reserved-repeat.err" || {
    printf 'the repeated-label rejection did not name the reason: %s\n' \
        "$(head -1 "$work/reserved-repeat.err")" >&2
    exit 1
}
reserved_remove_status=0
"$server" remove --label 'agentq:reserved-probe' --confirm 2>"$work/reserved-rm.err" >/dev/null || reserved_remove_status=$?
if [ "$reserved_remove_status" -ne 2 ]; then
    printf 'remove --label accepted the reserved agentq: prefix (exit %s)\n' \
        "$reserved_remove_status" >&2
    exit 1
fi
grep -q 'reserved prefix agentq:' "$work/reserved-rm.err" || {
    printf 'remove --label did not name the reserved prefix: %s\n' \
        "$(head -1 "$work/reserved-rm.err")" >&2
    exit 1
}
# An EMPTY --label is refused at the producer: `remove --label ''` already
# refuses an empty label, so a task created with one could never be
# batch-removed (measured 2026-11-07: submit exit 0, remove --label '' exit 2).
empty_label_status=0
empty_label_out=$("$server" submit --workdir "$work" --label '' \
    --request-id "${request_id}-empt" -- sh -c true 2>"$work/empty-label.err") || empty_label_status=$?
if [ "$empty_label_status" -ne 2 ]; then
    printf 'submit accepted an empty --label (exit %s): %s\n' \
        "$empty_label_status" "$(head -c 200 <<<"$empty_label_out")" >&2
    exit 1
fi
grep -q -- '--label must not be empty' "$work/empty-label.err" || {
    printf 'the empty-label rejection did not name the reason: %s\n' \
        "$(head -1 "$work/empty-label.err")" >&2
    exit 1
}
grep -q 'reason=protocol_error' "$work/empty-label.err" || {
    printf 'the empty-label rejection carried the wrong reason class: %s\n' \
        "$(tail -1 "$work/empty-label.err")" >&2
    exit 1
}

# `is_request_id` promises "start with a letter or number" in its MESSAGE, and
# until 2026-11-09 neither the server nor the POSIX client enforced it: the
# leading-character arm was `[!class]` with no `*`, which only matches a
# one-character string.  A leading dot is worse than cosmetic -- the record path
# becomes `$request_directory/.<id>.json`, a HIDDEN file that every `*.json`
# glob in this server skips (`dotglob` is off), so the request could never be
# archived or repaired.  Both entry points (submit and lookup) must refuse it
# with the documented message and reason.
for invalid_rid in '.aaaaaaaaaaaaaaa' '_aaaaaaaaaaaaaaa' '-aaaaaaaaaaaaaaa'; do
    for entry in submit lookup; do
        invalid_rid_status=0
        if [ "$entry" = submit ]; then
            "$server" submit --workdir "$work" --request-id "$invalid_rid" -- sh -c true \
                >"$work/invalid-rid.out" 2>"$work/invalid-rid.err" || invalid_rid_status=$?
        else
            "$server" lookup "$invalid_rid" >"$work/invalid-rid.out" 2>"$work/invalid-rid.err" || invalid_rid_status=$?
        fi
        if [ "$invalid_rid_status" -ne 2 ]; then
            printf '%s accepted a request id starting with %s (exit %s)\n' \
                "$entry" "${invalid_rid%"${invalid_rid#?}"}" "$invalid_rid_status" >&2
            exit 1
        fi
        grep -q 'start with a letter or number' "$work/invalid-rid.err" || {
            printf '%s did not name the leading-character rule for %s: %s\n' \
                "$entry" "$invalid_rid" "$(head -1 "$work/invalid-rid.err")" >&2
            exit 1
        }
        grep -q 'reason=protocol_error' "$work/invalid-rid.err" || {
            printf '%s carried the wrong reason class for %s: %s\n' \
                "$entry" "$invalid_rid" "$(tail -1 "$work/invalid-rid.err")" >&2
            exit 1
        }
    done
done

# Positive control: a label that merely CONTAINS the string is not reserved.
contains_label_request_id="${request_id}-cont"
if ! contains_submit=$("$server" submit --workdir "$work" --label 'my-agentq:thing' \
        --request-id "$contains_label_request_id" -- sh -c true); then
    printf '%s\n' 'a label merely containing "agentq:" was wrongly rejected' >&2
    exit 1
fi
contains_task_id=$(jq -er '.task_id' <<<"$contains_submit") || {
    printf 'contains-label submit returned no task_id: %s\n' "$contains_submit" >&2
    exit 1
}
cancel_cleanup_ids="$cancel_cleanup_ids $contains_task_id"
cleanup_task_ids="$cleanup_task_ids $contains_task_id"
"$server" wait "$contains_task_id" >/dev/null 2>&1 || {
    printf '%s\n' 'the contains-label control task did not succeed' >&2
    exit 1
}

batch_label="batchroundtrip-$$-aaaa"
batch_a_id=''
batch_b_id=''
batch_a_rid=''
for suffix in a b; do
    rid="batchroundtrip-$$-${suffix}aaaa"
    submit_json=$("$server" submit --workdir "$work" --label "$batch_label" \
        --request-id "$rid" -- sh -c 'printf batch-ok') || {
        printf '%s\n' "batch-roundtrip submit ($suffix) failed" >&2
        exit 1
    }
    tid=$(jq -er '.task_id' <<<"$submit_json") || {
        printf 'batch-roundtrip submit returned no task_id: %s\n' "$submit_json" >&2
        exit 1
    }
    # Registered for the EXIT trap: every assertion below this point can fail,
    # and until 2026-10-16 a failure here left both tasks and both request
    # records in the runtime (the block removed them only as its last step).
    cleanup_task_ids="$cleanup_task_ids $tid"
    "$server" wait "$tid" >/dev/null || {
        printf 'batch-roundtrip wait for task %s failed\n' "$tid" >&2
        exit 1
    }
    if [ "$suffix" = a ]; then
        batch_a_id=$tid
        batch_a_rid=$rid
    else
        batch_b_id=$tid
    fi
done

# --summary answers one compact entry per task with the marker set.
summary_out=$("$server" status --summary) || {
    printf '%s\n' 'status --summary failed' >&2
    exit 1
}
jq -e --argjson a "$batch_a_id" --argjson b "$batch_b_id" '
    .summary == true
    and (.tasks | type == "object")
    and (.tasks[($a|tostring)].id == $a)
    and (.tasks[($a|tostring)].state == "Done")
    and (.tasks[($a|tostring)].result == "Success")
    and (.tasks[($b|tostring)].label | startswith("agentq:"))
' <<<"$summary_out" >/dev/null || {
    printf 'status --summary does not carry the batch tasks in the documented shape: %s\n' \
        "$(head -c 200 <<<"$summary_out")" >&2
    exit 1
}

# --task wraps the decorated task exactly like logs and wait do.
task_out=$("$server" status --task "$batch_a_id") || {
    printf '%s\n' 'status --task failed' >&2
    exit 1
}
jq -e --argjson id "$batch_a_id" '.task.id == $id and (.task.status.Done.result == "Success")' \
    <<<"$task_out" >/dev/null || {
    printf 'status --task does not wrap the task in the documented shape: %s\n' \
        "$(head -c 200 <<<"$task_out")" >&2
    exit 1
}

# The two LABEL surfaces differ on purpose, and that difference is what makes
# `remove --label` (which matches the USER label) a trap when a caller copies a
# label out of --summary: the summary deliberately does not join request
# records, so it can only report Pueue's raw `agentq:<request-id>`.  Pin both
# sides on the SAME task -- the raw form in the summary, the user label in
# --task -- so a change to either surface is visible here rather than only in
# a caller's batch removal that silently matched nothing.
jq -e --argjson a "$batch_a_id" --arg rid "$batch_a_rid" \
    '.tasks[($a|tostring)].label == ("agentq:" + $rid)' <<<"$summary_out" >/dev/null || {
    printf 'status --summary did not report Pueue raw label for task %s: %s\n' \
        "$batch_a_id" "$(head -c 200 <<<"$summary_out")" >&2
    exit 1
}
task_label_value=$(jq -r '.task.label' <<<"$task_out") || task_label_value=''
if [ "$task_label_value" != "$batch_label" ]; then
    printf 'status --task did not report the user label (%s) for task %s: %s\n' \
        "$batch_label" "$batch_a_id" "$task_label_value" >&2
    exit 1
fi

# doctor's default queue section is the same summary; --full keeps the map.
# Both are asserted against the batch tasks this block just created.  Until
# 2026-10-16 the first assertion only required `summary == true and tasks is an
# object`, which `{"summary":true,"tasks":{}}` satisfies, and the second only
# required that --full's summary marker is absent -- so a doctor answering an
# EMPTY summary, or one whose queue section had lost every task, stayed green.
# Both also sent stderr to /dev/null, hiding doctor's own failure diagnostics;
# stderr is captured now and the version lines are re-asserted, because the
# shape switch is exactly the kind of change that can drop them.
doctor_default_status=0
doctor_default_out=$("$server" doctor 2>"$work/doctor-shape.err") || doctor_default_status=$?
if [ "$doctor_default_status" -ne 0 ]; then
    printf 'doctor (summary shape) exited %s: %s\n' \
        "$doctor_default_status" "$(head -1 "$work/doctor-shape.err")" >&2
    exit 1
fi
jq -e --argjson a "$batch_a_id" --argjson b "$batch_b_id" '
    .summary == true
    and (.tasks | type == "object")
    and (.tasks[($a|tostring)].id == $a)
    and (.tasks[($a|tostring)].state == "Done")
    and (.tasks[($b|tostring)].id == $b)
' <<<"$doctor_default_out" >/dev/null || {
    printf 'doctor default did not answer the batch tasks in the summary shape: %s\n' \
        "$(head -c 200 <<<"$doctor_default_out")" >&2
    exit 1
}
grep -q '^pueue=' "$work/doctor-shape.err" || {
    printf 'doctor (summary shape) dropped its version lines: %s\n' \
        "$(head -c 200 "$work/doctor-shape.err")" >&2
    exit 1
}

doctor_full_status=0
doctor_full_out=$("$server" doctor --full 2>"$work/doctor-full.err") || doctor_full_status=$?
if [ "$doctor_full_status" -ne 0 ]; then
    printf 'doctor --full exited %s: %s\n' \
        "$doctor_full_status" "$(head -1 "$work/doctor-full.err")" >&2
    exit 1
fi
jq -e --argjson a "$batch_a_id" '
    (.summary == null or .summary == false)
    and (.tasks | type == "object")
    and (.tasks[($a|tostring)].id == $a)
    and (.tasks[($a|tostring)].status.Done.result == "Success")
' <<<"$doctor_full_out" >/dev/null || {
    printf 'doctor --full did not answer the decorated map for the batch task: %s\n' \
        "$(head -c 200 <<<"$doctor_full_out")" >&2
    exit 1
}

# Batch removal by label removes BOTH tasks and nothing else, and reports each
# result; an empty match is a successful no-op.
batch_out=$("$server" remove --label "$batch_label" --confirm) || {
    printf 'remove --label exited %s: %s\n' "$?" "$(head -c 200 <<<"${batch_out:-}")" >&2
    exit 1
}
jq -e --argjson a "$batch_a_id" --argjson b "$batch_b_id" '
    type == "array" and length == 2
    and ([.[] | select(.task_id == $a and .removed == true)] | length == 1)
    and ([.[] | select(.task_id == $b and .removed == true)] | length == 1)
' <<<"$batch_out" >/dev/null || {
    printf 'remove --label did not report both removals: %s\n' "$(head -c 200 <<<"$batch_out")" >&2
    exit 1
}
for id in "$batch_a_id" "$batch_b_id"; do
    "$server" status --task "$id" >/dev/null 2>&1 && {
        printf 'batch removal left task %s visible\n' "$id" >&2
        exit 1
    }
done
empty_out=$("$server" remove --label "no-such-label-$$" --confirm) || {
    printf 'remove --label with no matches exited %s\n' "$?" >&2
    exit 1
}
jq -e 'type == "array" and length == 0' <<<"$empty_out" >/dev/null || {
    printf 'a no-match batch removal did not answer an empty array: %s\n' "$(head -c 100 <<<"$empty_out")" >&2
    exit 1
}

# Every token below is printed only after its assertion actually ran -- the
# three that used to be conditionally skipped now exit 1 instead, so a green
# summary cannot coexist with an unexercised contract.
printf 'protocol-roundtrip checks passed: home=%s task=%s fail-task=%s lookup=not_found stale-lock=recovered cancel-running=ok cancel-queued=queued_removed/5 cancel-replay=reused reuse-replay=reused stale-marker=%s finished-cancel=task_not_running binary-log=base64 missing-log=empty/6 label-surfaces=raw/decorated line-marker=base64/0+text/0 full-wording=text/0 reserved-label=2/2 empty-label=2/2 status-ambiguous=unavailable/6 doctor=ok ambiguous-id=unavailable/6 summary=ok batch-remove=2/2+empty\n' \
    "$runtime_home" "$task_id" "$failure_task_id" "$stale_marker_cleanup"
