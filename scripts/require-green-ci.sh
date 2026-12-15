#!/bin/sh
# Require a SUCCESSFUL ci run for the commit a release points at.
#
# Why this exists: ci.yml triggers on branch pushes, pull requests and dispatch
# -- never on a tag -- while release.yml and npm.yml trigger only on tags.  Until
# 0.1.90 nothing tied "released" to "tested": a commit that had never gone
# through the suite could be tagged and released as long as its version records
# and changelog index agreed with the tag.
#
# Usage: sh scripts/require-green-ci.sh <sha>
# Env:   GITHUB_REPOSITORY (owner/name), GH_TOKEN, and optionally
#        REQUIRE_CI_WAIT_SECONDS (default 5400), REQUIRE_CI_GRACE_SECONDS (180),
#        REQUIRE_CI_POLL_SECONDS (30).
#
# Three states are distinguished, because they need different answers:
#
#   success          -> continue
#   real failure     -> stop.  At least one JOB concluded `failure`, so the code
#                       or the suite is at fault; rerunning would only hide it.
#   only cancelled   -> keep waiting.  Measured 2026-12-14 on this repository's
#                       0.1.91 tag push: the macos job had `steps=0`, no runner
#                       name, and went from `started` to `cancelled` after ~15
#                       minutes -- a runner-level cancellation, not a test
#                       result.  release/npm failed at the gate for it (which is
#                       the gate working), and the answer was to rerun the job.
#                       Making a human do that is fine; making the gate call it
#                       a code failure is not, because the next reader goes
#                       looking for a bug that does not exist.  The companion
#                       workflow ci-rerun-cancelled.yml performs that rerun
#                       automatically (bounded), so waiting is usually enough.
set -eu

sha=${1:-}
if [ -z "$sha" ]; then
    echo "usage: sh scripts/require-green-ci.sh <sha>" >&2
    exit 2
fi
# A short sha silently matches nothing in the runs API, so an abbreviated id
# would look like "never tested" instead of "you passed the wrong thing".
case "$sha" in
    *[!0-9a-f]*) echo "the commit must be a lowercase hex sha: $sha" >&2; exit 2 ;;
esac
if [ "${#sha}" -ne 40 ]; then
    echo "the commit must be the FULL 40-character sha (a short one matches no runs): $sha" >&2
    exit 2
fi

repo=${GITHUB_REPOSITORY:-}
if [ -z "$repo" ]; then
    echo "GITHUB_REPOSITORY is not set" >&2
    exit 2
fi

wait_seconds=${REQUIRE_CI_WAIT_SECONDS:-5400}
grace_seconds=${REQUIRE_CI_GRACE_SECONDS:-180}
poll_seconds=${REQUIRE_CI_POLL_SECONDS:-30}

deadline=$(( $(date +%s) + wait_seconds ))
grace_end=$(( $(date +%s) + grace_seconds ))
waited_for_cancelled=''
waited_for_unreadable=''

# Job conclusions for one run, one per line, or the API's own error text with a
# non-zero status.  Read on demand rather than from the run list: the list
# carries only the aggregate conclusion, and `failure` there is exactly what a
# cancelled job also produces.
#
# The status is RETURNED, not folded with `|| true`.  Until 2026-12-15 both this
# and the run query below swallowed their exit codes, which made "the API did
# not answer" indistinguishable from "the API says there is nothing":
#   * a transient 5xx/rate-limit on the run query produced zero rows, and after
#     the 3-second grace the script asserted "this commit never went through the
#     suite" -- a strong, false, accusing claim, delivered INSTANTLY instead of
#     waiting the 90 minutes it was given;
#   * a failed jobs query on a run that concluded `failure` was classified as
#     an "unexplained failure", so the human was told there was an unmodelled
#     result when the truth was an API error.
# Both are the same defect this project keeps finding: an error folded into a
# value that means something else.
job_conclusions() {
    gh api "repos/$repo/actions/runs/$1/jobs?per_page=100" \
        --jq '.jobs[] | "\(.name)\t\(.conclusion // "incomplete")"' 2>&1
}

# One line of an API error, for a message a human has to read.
api_error() { printf '%s' "$1" | head -1 | cut -c1-200; }

while : ; do
    runs_raw=''
    runs_status=0
    runs_raw=$(gh api \
        "repos/$repo/actions/workflows/ci.yml/runs?head_sha=$sha&per_page=100" \
        --jq '.workflow_runs[] | "\(.id)\t\(.status)\t\(.conclusion // "")"' 2>&1) || runs_status=$?
    if [ "$runs_status" -ne 0 ]; then
        # No answer is not "no run".  Keep polling: the wait is bounded, and
        # asserting that the commit was never tested needs a SUCCESSFUL query
        # that returned nothing.
        runs=''
        runs_known=0
        last_api_error=$(api_error "$runs_raw")
    else
        runs=$runs_raw
        runs_known=1
        last_api_error=''
    fi

    decision=''
    unreadable_jobs=''
    # Any completed successful run settles it, whatever else is in the list.
    if printf '%s\n' "$runs" | grep -q "	completed	success$"; then
        decision=green
    elif [ -n "$runs" ]; then
        real_failure=''
        only_cancelled=''
        while IFS='	' read -r run_id run_status run_conclusion; do
            [ "$run_status" = completed ] || continue
            case "$run_conclusion" in
                failure|timed_out|action_required) ;;
                *) continue ;;
            esac
            jobs_raw=''
            jobs_status=0
            jobs_raw=$(job_conclusions "$run_id") || jobs_status=$?
            if [ "$jobs_status" -ne 0 ]; then
                # The run concluded failure but its job list could not be read.
                # Neither green nor a known failure: say so, and keep waiting.
                # Treating it as a real failure would blame the code for an API
                # error; treating it as cancelled would wait on a rerun that
                # nothing will trigger.
                unreadable_jobs="${unreadable_jobs}run $run_id: $(api_error "$jobs_raw"); "
                continue
            fi
            jobs=$jobs_raw
            if printf '%s\n' "$jobs" | grep -q "	failure$"; then
                real_failure="${real_failure}run $run_id: ${jobs}; "
            elif printf '%s\n' "$jobs" | grep -q "	cancelled$"; then
                only_cancelled="${only_cancelled}run $run_id (${run_conclusion}): ${jobs}; "
            else
                # Completed failure, and no job says `failure` or `cancelled`.
                # That is an UNEXPLAINED failure (a job list that could not be
                # read, a conclusion this script does not model, or jobs that
                # never materialised).  Waiting could burn the whole budget on
                # something a rerun will not fix, so it is treated as real:
                # fail-closed, and the message says which part was unclear.
                real_failure="${real_failure}run $run_id (${run_conclusion}) with no readable job conclusion: ${jobs:-<no jobs>}; "
            fi
        done <<EOF
$runs
EOF
        if [ -n "$real_failure" ]; then
            echo "::error::$sha has a ci run in which a job really FAILED: $real_failure"
            decision=real-failure
        elif [ -n "$only_cancelled" ]; then
            decision=only-cancelled
        elif [ -n "$unreadable_jobs" ]; then
            if [ -z "$waited_for_unreadable" ]; then
                echo "a ci run for $sha concluded failure but its job list could not be read; waiting:"
                echo "  $unreadable_jobs"
                waited_for_unreadable=1
            fi
        fi
    fi

    case "$decision" in
    green)
        echo "ci is green for $sha"
        exit 0
        ;;
    real-failure)
        echo "A job concluded failure.  This is not the runner-cancellation flake:" >&2
        echo "  $real_failure" >&2
        exit 1
        ;;
    only-cancelled)
        if [ -z "$waited_for_cancelled" ]; then
            echo "ci for $sha has no failure but at least one CANCELLED job; waiting for the rerun:"
            echo "  $only_cancelled"
            waited_for_cancelled=1
        fi
        ;;
    esac

    now=$(date +%s)
    if [ "$now" -ge "$deadline" ]; then
        if [ "$runs_known" -eq 0 ]; then
            echo "::error::could not ask the API for $sha's ci runs within ${wait_seconds}s; last error: $last_api_error" >&2
        else
            echo "::error::no successful ci run for $sha within ${wait_seconds}s" >&2
            printf '%s\n' "$runs" >&2
        fi
        [ -z "$unreadable_jobs" ] || printf 'unreadable job lists: %s\n' "$unreadable_jobs" >&2
        exit 1
    fi
    if [ "$now" -ge "$grace_end" ] && [ "$runs_known" -eq 1 ] && [ -z "$runs" ]; then
        echo "::error::no ci run exists for $sha; this commit never went through the suite" >&2
        exit 1
    fi
    sleep "$poll_seconds"
done
