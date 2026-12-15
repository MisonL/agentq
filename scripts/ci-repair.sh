#!/bin/sh
# Repair the one ci outcome that is not a test result, and resume the release
# that was waiting for it.
#
# Driven by .github/workflows/ci-rerun-cancelled.yml, which passes the finished
# ci run as environment variables.  The logic lives here rather than inline in
# the workflow for the same reason scripts/require-green-ci.sh does: it can then
# be driven with a stub `gh` and every branch can be asserted without the API.
#
# What it does, and only this:
#
#   failure, no job concluded `failure`, at least one job `cancelled`
#     -> POST rerun-failed-jobs, unless this is already the third attempt.
#        Measured 2026-12-14: the macos job of a tag push had steps=0 and no
#        runner name -- a runner-level cancellation, not a test result.
#   failure, a job concluded `failure`
#     -> nothing.  That is a real result and rerunning would hide it.
#   success
#     -> any `release`/`npm` run for the same sha that concluded `failure` is
#        rerun, because a tag push is a one-shot event: once those two have
#        stopped at the ci gate, nothing would ever trigger them again.
#
# Guards, each of which has a case in smoke/31:
#   * pull_request runs are ignored (a release never waits for them);
#   * only the newest ci run for its ref may act -- an older cancelled run was
#     superseded, and rerunning it would resurrect a stale commit;
#   * at most two reruns per run (run_attempt < 3), so a permanently
#     unassignable runner cannot spin;
#   * a missing/stale run id is never sent to the API.  This one was measured:
#     the first version of this script extracted the id with
#     `[.workflow_runs[] | select(...)][0] | "\(.id)"`, which yields the STRING
#     "null" when the array is empty, and `gh api -X POST .../runs/null/rerun`
#     failed the workflow with HTTP 404 (2026-12-14, run 49321000743).  A
#     "nothing to resume" path must not look like an error.
set -eu

RUN_ID=${RUN_ID:?}
RUN_ATTEMPT=${RUN_ATTEMPT:-1}
RUN_CONCLUSION=${RUN_CONCLUSION:?}
HEAD_SHA=${HEAD_SHA:?}
HEAD_BRANCH=${HEAD_BRANCH:-}
EVENT=${EVENT:-}
repo=${GITHUB_REPOSITORY:?}
api="repos/$repo/actions"

say() { printf '%s\n' "$*"; }
note() { printf '::notice::%s\n' "$*"; }
warn() { printf '::warning::%s\n' "$*"; }

case "$RUN_ID" in
    ''|*[!0-9]*) echo "refusing to act on a non-numeric run id: $RUN_ID" >&2; exit 2 ;;
esac
case "$RUN_ATTEMPT" in
    ''|*[!0-9]*) echo "refusing to act on a non-numeric attempt: $RUN_ATTEMPT" >&2; exit 2 ;;
esac

if [ "$EVENT" = pull_request ]; then
    say "pull_request run; nothing to repair"
    exit 0
fi

newest_raw=''
newest_status=0
newest_raw=$(gh api "$api/workflows/ci.yml/runs?branch=$HEAD_BRANCH&per_page=1" \
    --jq '.workflow_runs[0].id // empty' 2>&1) || newest_status=$?
if [ "$newest_status" -ne 0 ]; then
    # The API did not answer, so "is this the newest run?" is UNKNOWN.  Acting
    # on an unknown is how a stale run gets rerun -- the exact thing the guard
    # exists to prevent -- so do nothing this round.  A later ci completion
    # re-runs this workflow, which is the natural retry.
    warn "could not ask which ci run is newest for $HEAD_BRANCH ($(printf '%s' "$newest_raw" | head -1 | cut -c1-160)); not repairing this round"
    exit 0
fi
newest=$newest_raw
case "$newest" in
    ''|*[!0-9]*) newest='' ;;
esac
if [ -n "$newest" ] && [ "$newest" != "$RUN_ID" ]; then
    say "not the newest ci run for $HEAD_BRANCH (newest $newest, this $RUN_ID); nothing to do"
    exit 0
fi

jobs=$(gh api "$api/runs/$RUN_ID/jobs?per_page=100" \
    --jq '.jobs[] | "\(.name)\t\(.conclusion // "incomplete")"')

if [ "$RUN_CONCLUSION" = failure ]; then
    if printf '%s\n' "$jobs" | grep -q "	failure$"; then
        note "run $RUN_ID has a job that really failed; not rerunning"
        printf '%s\n' "$jobs"
        exit 0
    fi
    if ! printf '%s\n' "$jobs" | grep -q "	cancelled$"; then
        note "run $RUN_ID failed without a failed or cancelled job; not rerunning"
        printf '%s\n' "$jobs"
        exit 0
    fi
    if [ "$RUN_ATTEMPT" -ge 3 ]; then
        warn "run $RUN_ID was already rerun $((RUN_ATTEMPT - 1)) time(s); giving up"
        printf '%s\n' "$jobs"
        exit 0
    fi
    say "only cancelled jobs on attempt $RUN_ATTEMPT; rerunning them"
    printf '%s\n' "$jobs"
    gh api -X POST "$api/runs/$RUN_ID/rerun-failed-jobs"
    exit 0
fi

if [ "$RUN_CONCLUSION" != success ]; then
    say "ci concluded $RUN_CONCLUSION; nothing to repair"
    exit 0
fi

# Only a run that stopped AT THE CI GATE is ours to resume.  Without this
# filter any failed release/npm run for the same sha would be rerun when ci
# happens to be green -- including one that failed for its own reason (a
# changelog violation, a missing tagged version), which a rerun cannot fix.
# That is noise at best and, worse, it hides the real cause behind two
# identical repeat failures.  The gate step is identified by NAME; if that name
# ever changes, this guard goes quiet rather than rerunning the wrong thing,
# and smoke/01 asserts the name still exists in both workflows.
GATE_STEP_NAME='Require a green ci run for this commit'

# Did this run fail at the gate?  Reads the failed run's jobs and looks for a
# failed STEP with the gate's name.
stopped_at_the_gate() { # $1=run id -> 0 yes, 1 no, 2 unreadable
    _jobs=''
    _status=0
    _jobs=$(gh api "$api/runs/$1/jobs?per_page=100" \
        --jq '[.jobs[] | .steps[]? | select(.conclusion == "failure") | .name] | .[]' 2>&1) || _status=$?
    if [ "$_status" -ne 0 ]; then
        printf '%s\n' "$_jobs" >&2
        return 2
    fi
    printf '%s\n' "$_jobs" | grep -qxF -- "$GATE_STEP_NAME"
}

say "ci is green for $HEAD_SHA; checking the tag workflows"
for wf in release npm; do
    # `// empty` matters: without it an empty selection prints `null`, which is
    # a non-empty string and reaches the API as /runs/null/rerun.
    candidate=''
    candidate_status=0
    candidate=$(gh api "$api/workflows/$wf.yml/runs?head_sha=$HEAD_SHA&per_page=10" \
        --jq '[.workflow_runs[] | select(.conclusion == "failure")]
              | if length == 0 then empty else "\(.[0].id) \(.[0].run_attempt)" end' \
        2>&1) || candidate_status=$?
    if [ "$candidate_status" -ne 0 ]; then
        # "The API did not answer" is not "there is nothing to resume": the
        # second reading would leave a release stranded at the gate with no
        # trace of why.  Name it and skip only this workflow.
        warn "could not ask for $wf runs of $HEAD_SHA ($(printf '%s' "$candidate" | head -1 | cut -c1-160)); skipping it"
        continue
    fi
    if [ -z "$candidate" ]; then
        say "no failed $wf run for $HEAD_SHA; nothing to resume"
        continue
    fi
    run_id=${candidate%% *}
    attempt=${candidate##* }
    case "$run_id" in
        ''|*[!0-9]*) warn "ignoring an unusable run id for $wf: [$candidate]"; continue ;;
    esac
    case "$attempt" in
        ''|*[!0-9]*) attempt=1 ;;
    esac
    if [ "$attempt" -ge 3 ]; then
        warn "$wf run $run_id for $HEAD_SHA was already rerun $((attempt - 1)) time(s); leaving it"
        continue
    fi
    gate_status=0
    stopped_at_the_gate "$run_id" || gate_status=$?
    case "$gate_status" in
    0) ;;
    1)
        say "$wf run $run_id did not stop at the ci gate; leaving it alone (a rerun would not fix it)"
        continue
        ;;
    *)
        warn "could not read $wf run $run_id's steps; not rerunning it blindly"
        continue
        ;;
    esac
    say "rerunning $wf run $run_id for $HEAD_SHA (attempt $attempt)"
    gh api -X POST "$api/runs/$run_id/rerun"
done
