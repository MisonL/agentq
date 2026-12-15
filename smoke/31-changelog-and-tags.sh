#!/usr/bin/env bash
# CHANGELOG and tag discipline: the rules CLAUDE.md states, enforced.
#
# CLAUDE.md says the changelog is THREE layers -- tag -> version index -> log
# entry -- and that a release updates all three.  Until this check, none of
# that was machine-enforced: the index could name a tag that does not exist,
# a tag could lose its index line, an entry could omit the `|  <verification>`
# line the short format requires, and a release could be tagged lightweight
# while every earlier one was annotated.  Each of those has been true at some
# point in this repository's history.
#
# Four rules, each with the same shape as the rest of this suite -- the
# predicate is what decides, and the check self-calibrates on a fixture that
# carries one positive case and one case per failure mode it claims to catch:
#
#   A  every version-index line names a tag that exists
#   B  every vX.Y.Z tag has exactly one version-index line
#   C  the index is strictly descending (newest first)
#   D  the newest log entry carries the `|  ...` verification line, and a
#      "missing verification" region cannot re-enter from the TOP of the log
#   E  every tag from v0.1.31 on is ANNOTATED (`cat-file -t` says `tag`)
#
# D is deliberately bounded to the newest entry.  Measured 2026-11-14: 137 of
# the 227 descending entries predate the short-format convention (2026-10-15)
# and legitimately end without a verification line -- rewriting them is
# rewriting history, which this repository does not do.  What must be true is
# that the NEXT entry cannot be written without one; that is checked on the
# entry that has not been written yet.  The historic tail is counted and
# reported, never failed on.
#
# Exit codes: 0 pass (or pass with NOT-covered), 1 failure.
set -euo pipefail

root=$(unset CDPATH; cd -- "$(dirname -- "$0")/.." && pwd -P)
changelog="$root/CHANGELOG.md"
failures=0
fail() { printf 'FAIL %s\n' "$*" >&2; failures=$((failures + 1)); }

# Component-wise integer comparison, not string: v0.1.9 must sort BELOW
# v0.1.10, and a string comparison puts it above.  Defined BEFORE the rules --
# rule E compares against v0.1.31 and ran above the old definition (measured
# 2026-11-20: `version_gt: command not found` on every tag).
version_gt() { # $1 newer, $2 older -> 0 when $1 is strictly newer
    local a=${1#v} b=${2#v}
    local a1=${a%%.*} ar=${a#*.} b1=${b%%.*} br=${b#*.}
    local a2=${ar%%.*} a3=${ar#*.} b2=${br%%.*} b3=${br#*.}
    if [ "$a1" -ne "$b1" ]; then [ "$a1" -gt "$b1" ]; return; fi
    if [ "$a2" -ne "$b2" ]; then [ "$a2" -gt "$b2" ]; return; fi
    [ "$a3" -gt "$b3" ]
}

if [ ! -f "$changelog" ]; then
    printf 'FAIL CHANGELOG.md is missing; the three-layer release contract cannot be read\n' >&2
    exit 1
fi

work=$(mktemp "${TMPDIR:-/tmp}/agentq-changelog.XXXXXX")
# The trap removes every temp this script derives from $work (`.index`, `.log`,
# `.tags`, `.newest`), not only the bare name: the index/log/tag files are
# full copies of repo content, and leaving them in $TMPDIR after a run is a
# leak of exactly the files this check reads.  Measured 2026-11-18.
trap 'rm -f -- "$work" "$work".*' EXIT

# --- extract the version index --------------------------------------------
# An index line is "  - **[vX.Y.Z](<url>)** ...".  Extracted with sed rather than
# grep -o so the order is the file's order, which rule C depends on.
sed -n 's/^- \*\*\[\(v[0-9][0-9.]*\)\](.*/\1/p' "$changelog" >"$work.index"
index_count=$(grep -c . "$work.index" || true)

# --- extract the descending log section and its entries --------------------
# The descending section starts at its heading and ends at the ascending
# heading.  Located by content, not by line number: the file grows at the top.
desc_start=$(grep -n '^### 变更日志（2026-09-29 纳入 git 起' "$changelog" | head -1 | cut -d: -f1 || true)
asc_start=$(grep -n '^### .*升序' "$changelog" | head -1 | cut -d: -f1 || true)
if [ -z "$desc_start" ]; then
    fail 'the descending log section heading is missing (### 变更日志（2026-09-29 纳入 git 起 ...)'
    desc_start=0
fi
if [ -z "$asc_start" ]; then
    asc_start=$(wc -l <"$changelog" | tr -d ' ')
fi

if [ "$desc_start" -gt 0 ] && [ "$asc_start" -gt "$desc_start" ]; then
    awk -v s="$desc_start" -v e="$asc_start" 'NR > s && NR < e' "$changelog" >"$work.log"
else
    : >"$work.log"
fi



# rule_b_applies_to <tag> <snapshot-tag-or-empty> -- rule B holds a snapshot
# responsible only for index lines it COULD have written. At a branch checkout
# that is every tag; at a checkout sitting exactly on a release tag it is that
# tag and older ones, because the snapshot's CHANGELOG predates every later
# tag by definition. Measured 2026-11-21 by the independent review: re-running
# an old tag's release workflow once a newer tag exists demanded index lines
# for the newer tag and went red for a reason unrelated to that release.
# Reachability (git tag --merged HEAD) is NOT usable instead -- this
# repository's development checkouts are shallow/grafted, where it answers
# only the newest tag (measured 2026-11-21).
rule_b_applies_to() { # $1=tag, $2=snapshot tag or empty
    if [ -z "$2" ]; then return 0; fi
    case $1 in
    v[0-9]*.[0-9]*.[0-9]*) ;;
        *) return 0 ;;
        esac
    ! version_gt "$1" "$2"
}

# --- tags visible in this checkout ----------------------------------------
# A shallow or tag-less checkout is a HOST limitation, not a repository
# defect: report it as NOT-covered and skip rules A and B rather than
# failing a check that cannot see the data it needs.  The tag count is the
# separate oracle -- an empty list with a non-empty index means the checkout
# is not the repository's.
if git_tip=$(git -C "$root" rev-parse --is-inside-work-tree 2>/dev/null) && [ "$git_tip" = true ]; then
    # `git tag --list | sort` under `pipefail` would abort the script with NO
    # diagnostic if git failed, and folding the exit code into "no tags" would
    # turn a failed listing into NOT-covered.  A work tree git cannot list tags
    # in is a broken checkout: say so.
    if ! git -C "$root" tag --list 'v[0-9]*' >"$work.tags.raw" 2>/dev/null; then
        fail 'git tag --list failed inside a checkout git calls a work tree; the tag/index rules cannot run on an unreadable tag list'
        : >"$work.tags.raw"
    fi
    sort "$work.tags.raw" >"$work.tags"
    rm -f -- "$work.tags.raw"
else
    : >"$work.tags"
fi
tag_count=$(grep -c . "$work.tags" || true)

if [ "$tag_count" -eq 0 ] && [ "$index_count" -gt 0 ]; then
    printf 'NOT-covered(no-tags-in-checkout) index=%s: git could not list tags here, so tag/index agreement was not checked\n' "$index_count"
else
    # The release tag this checkout sits on, if it sits on one at all (the shape
        # a re-run of a tag-push workflow has). Empty everywhere else.
        snapshot_head_tag=$(git -C "$root" describe --exact-match --tags HEAD 2>/dev/null || true)
        case "$snapshot_head_tag" in
            v[0-9]*.[0-9]*.[0-9]*) ;;
        *) snapshot_head_tag='' ;;
esac

# --- rule A: every index line names a tag that exists ------------------
    while IFS= read -r v; do
        [ -n "$v" ] || continue
        grep -qxF -- "$v" "$work.tags" || fail "version index names $v, but no such tag exists in this checkout"
    done <"$work.index"

    # --- rule E: tags at or after v0.1.31 are ANNOTATED --------------------
    # CLAUDE.md requires annotated tags ("新 tag 一律带注释") and release.yml only
    # compares names, so a lightweight tag passes every gate.  Measured
    # 2026-11-19: nothing checked the object type at all.  The rule starts at
    # v0.1.31 -- seven of the 35 tags are lightweight, all from before that
    # version, and rewriting history is not what this check does.
    annotated_start=31
    annotated_checked=0
    while IFS= read -r v; do
        [ -n "$v" ] || continue
        # Any vX.Y.Z, not just v0.1.*: the rule is "tags at or after v0.1.31
        # are annotated", and a future v0.2.0 lightweight tag used to fall
        # through the v0.1-only parse and be skipped (measured 2026-11-20 with
        # a git stub: v0.2.0 answered `commit` and the check stayed green).
        case "$v" in
            v[0-9]*.[0-9]*.[0-9]*) ;;
            *) continue ;;
        esac
        # Here-string, not `printf | grep -q`: under pipefail a quiet grep
        # that matches EARLY closes the pipe, the writer takes SIGPIPE, and
        # the pipeline reports a found match as absent (smoke/01's repository
        # rule caught this exact line, 2026-11-20 -- the tag would have been
        # skipped as unparseable while the check stayed green).
        grep -qE '^v[0-9]+\.[0-9]+\.[0-9]+$' <<<"$v" || continue
        if version_gt v0.1."$annotated_start" "$v"; then
            continue
        fi
        annotated_checked=$((annotated_checked + 1))
        if [ "$(git -C "$root" cat-file -t "refs/tags/$v" 2>/dev/null || true)" != tag ]; then
            fail "$v is not an annotated tag (cat-file -t did not say 'tag')"
        fi
    done <"$work.tags"
    if [ "$annotated_checked" -eq 0 ]; then
        fail "the annotated-tag rule examined 0 tags (v0.1.$annotated_start and later exist in the index, so the enumerator is broken)"
    fi

    # --- rule B: every tag has exactly one index line ----------------------
    while IFS= read -r v; do
        [ -n "$v" ] || continue
            if ! rule_b_applies_to "$v" "$snapshot_head_tag"; then
            continue
        fi
        n=$(grep -cxF -- "$v" "$work.index" || true)
        case $n in
            1) ;;
            0) fail "tag $v has no version-index line in CHANGELOG.md" ;;
            *) fail "tag $v has $n version-index lines; it must have exactly one" ;;
        esac
    done <"$work.tags"

    # Every vX.Y.Z the index names must look like a tag (guards against an
    # index line whose link text is malformed and silently extracted).
    if [ "$index_count" -eq 0 ]; then
        fail 'the version index is empty: the Releases section is missing or its line shape changed'
    fi
fi

# --- rule C: the index is strictly descending ------------------------------
# Compared component-wise as integers, not as strings: v0.1.9 must sort BELOW
# v0.1.10, and a string comparison puts it above.  (version_gt is defined at
# the top: rule E needs it before this point.)
prev=''
while IFS= read -r v; do
    [ -n "$v" ] || continue
    if [ -n "$prev" ] && ! version_gt "$prev" "$v"; then
        fail "version index is not strictly descending: $prev is followed by $v"
    fi
    prev=$v
done <"$work.index"

newest_entry_block() {
    awk '
        /^[0-9]{4}-[0-9]{2}-[0-9]{2}  / {
            if (started) { exit }
            started = 1
            next
        }
        started { print }' "$1"
}
# Rule D and its calibration call this SAME predicate: a hand-copied
# twin silently stopped testing the live rule (measured 2026-11-22:
# widening the rule to accept a bare `  |` left every row green).
newest_has_verification() {
    newest_entry_block "$1" >"$1.block"
    grep -qE '^[[:space:]]*\|[[:space:]]*[^[:space:]]' "$1.block"
}
# --- rule D: the newest log entry carries a verification line --------------
# An entry begins with 'YYYY-MM-DD' followed by TWO spaces.  Its block runs to
# the next entry or the end of the section.  A verification line is a line in
# that block whose first non-space character is '|'.
newest_date=$(grep -m1 -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}  ' "$work.log" || true)
if [ -z "$newest_date" ]; then
    fail 'the descending log section has no entries; a changelog with no entries is not a pass'
else
    # Block of the newest entry: from its line to the next entry line.
    if ! newest_has_verification "$work.log"; then
        fail "the newest log entry ($newest_date) has no '|  <verification>' line; the short format requires one on every new entry"
    fi
    # The newest date must be the newest DATE too: a back-dated entry inserted
    # at the top would otherwise satisfy rule D with an old verification line.
    top_date=${newest_date%%  *}
    max_date=$(grep -oE '^[0-9]{4}-[0-9]{2}-[0-9]{2}' "$work.log" | sort | tail -1)
    if [ "$top_date" != "$max_date" ]; then
        fail "the first log entry is dated $top_date but the newest date in the section is $max_date; entries are newest-first"
    fi
fi

# --- report the historic tail (counted, never failed) ----------------------
total_entries=$(grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2}  ' "$work.log" || true)

# --- self-calibration ------------------------------------------------------
# The predicates above must accept a good fixture and flag each bad shape.
# A rule that cannot report red is not a rule; this runs the SAME functions,
# extracted by sed from this file, over fixtures built here.
cal=ok
check_cal() { [ "$1" = "$2" ] || { cal=bad; printf 'calibration: expected %s, got %s (%s)\n' "$2" "$1" "$3" >&2; }; }

# version_gt: 0.1.10 is newer than 0.1.9 (string compare would say otherwise)
if version_gt v0.1.10 v0.1.9; then :; else cal=bad; printf 'calibration: version_gt v0.1.10 v0.1.9 returned false\n' >&2; fi
if version_gt v0.1.9 v0.1.10; then cal=bad; printf 'calibration: version_gt v0.1.9 v0.1.10 returned true\n' >&2; fi
if version_gt v0.1.30 v0.1.30; then cal=bad; printf 'calibration: version_gt compared equal versions as newer\n' >&2; fi

# newest_has_verification is the same function rule D uses (defined
# above); nothing is copied here, so a rule mutation cannot leave the
# calibration testing a stale twin.
cal_dir=$(mktemp -d "${TMPDIR:-/tmp}/agentq-changelog-cal.XXXXXX")
printf '2026-11-14  entry\n  |  ./run-tests.sh -> exit 0\n\n2026-11-13  older\n' >"$cal_dir/good.log"
printf '2026-11-14  entry without verification\n\n2026-11-13  older\n  |  ok\n' >"$cal_dir/no-verify.log"
printf '2026-11-14  entry\n  |  ok\n' >"$cal_dir/only.log"
# A bare `  |` is not a verification line: it has the marker and no record.
printf '2026-11-14  entry\n  |\n\n2026-11-13  older\n' >"$cal_dir/bare-bar.log"
if newest_has_verification "$cal_dir/good.log"; then :; else cal=bad; printf 'calibration: good fixture was flagged\n' >&2; fi
if newest_has_verification "$cal_dir/no-verify.log"; then cal=bad; printf 'calibration: an entry with no verification line passed\n' >&2; fi
if newest_has_verification "$cal_dir/only.log"; then :; else cal=bad; printf 'calibration: single-entry fixture was flagged\n' >&2; fi
if newest_has_verification "$cal_dir/bare-bar.log"; then cal=bad; printf 'calibration: an empty verification line ("  |") passed\n' >&2; fi
rm -rf "$cal_dir"
# rule_b_applies_to, both directions: the snapshot's own tag and older ones are
# its responsibility; a NEWER tag is not (that is the re-run fix), and a
# branch checkout is responsible for every tag.
rule_b_applies_to v0.1.38 v0.1.38 || { cal=bad; printf 'calibration: the snapshot tag itself was excluded from rule B\n' >&2; }
rule_b_applies_to v0.1.30 v0.1.38 || { cal=bad; printf 'calibration: an OLDER tag was excluded from rule B\n' >&2; }
if rule_b_applies_to v0.1.39 v0.1.38; then cal=bad; printf 'calibration: a NEWER tag was admitted to rule B\n' >&2; fi
rule_b_applies_to v0.1.39 '' || { cal=bad; printf 'calibration: a branch checkout excluded a tag from rule B\n' >&2; }
check_cal "$cal" ok 'rule predicates'
# The calibration must be load-bearing.  It used to only print: mutating the
# verification-line predicate to accept a bare `  |` made the four lines above
# report `calibration: ...` and the check still exited 0 (measured 2026-11-20),
# so the only regression detector for rule D could not turn anything red.
if [ "$cal" != ok ]; then
    failures=$((failures + 1))
fi

# contains_line <haystack> <needle> -- `case`, not `printf | grep -q`: under
# pipefail a quiet grep that finds its match exits early, the writer takes
# SIGPIPE, and the PIPELINE reports 143 -- a found match read as absent.
contains_line() {
    case "$1" in
    *"$2"*) return 0 ;;
    *) return 1 ;;
    esac
}

# --- the ci repair: every guard, against a stubbed API -----------------------
#
# scripts/ci-repair.sh decides whether a ci failure was an accident worth
# rerunning, and whether a release that stopped at the gate should be resumed.
# Both are mutations of the Actions API, so the guards are the interesting part
# and every one of them has a case here.  The `success with nothing to resume`
# case exists because the first version of this script shipped a real defect:
# its `--jq` selection printed the STRING "null" for an empty array, that string
# reached the API as /runs/null/rerun, and the workflow died with HTTP 404 --
# a "nothing to do" path that looked like an error (measured 2026-12-14, run
# 49321000743, the 0.1.92 tag push).
repair_root=$(mktemp -d "${TMPDIR:-/tmp}/agentq-ci-repair.XXXXXX")
repair_bin="$repair_root/bin"
repair_data="$repair_root/data"
mkdir -p "$repair_bin" "$repair_data"
cat >"$repair_bin/gh" <<'REPAIREOF'
#!/bin/sh
# Stub: answers the four shapes ci-repair.sh asks for, from files the caller
# writes.  POSTs are only recorded -- nothing is mutated, and a test asserts on
# what was (or was not) posted.
printf '%s\n' "$*" >>"$REPAIR_DATA/calls.log"
case "$*" in
    *"-X POST"*)
        printf '%s\n' "$*" >>"$REPAIR_DATA/posts.log" ;;
    *"workflows/ci.yml/runs?branch="*)
        if [ -f "$REPAIR_DATA/fail-newest" ]; then echo 'gh: HTTP 503' >&2; exit 1; fi
        cat "$REPAIR_DATA/ci-newest.txt" 2>/dev/null || true ;;
    # The STEP query (which steps a run had failing) shares the URL shape with
    # the job query and is told apart by its jq filter, so it is matched first.
    *'steps[]?'*)
        rid=$(printf '%s\n' "$*" | sed -n 's#.*actions/runs/\([0-9]*\)/jobs.*#\1#p')
        if [ -f "$REPAIR_DATA/fail-steps" ]; then echo 'gh: HTTP 500' >&2; exit 1; fi
        cat "$REPAIR_DATA/steps-$rid.txt" 2>/dev/null || true ;;
    *"actions/runs/"*"/jobs?per_page=100"*)
        rid=$(printf '%s\n' "$*" | sed -n 's#.*actions/runs/\([0-9]*\)/jobs.*#\1#p')
        cat "$REPAIR_DATA/jobs-$rid.txt" 2>/dev/null || true ;;
    *"workflows/release.yml/runs?head_sha="*)
        if [ -f "$REPAIR_DATA/fail-release" ]; then echo 'gh: HTTP 502' >&2; exit 1; fi
        cat "$REPAIR_DATA/release-runs.txt" 2>/dev/null || true ;;
    *"workflows/npm.yml/runs?head_sha="*) cat "$REPAIR_DATA/npm-runs.txt" 2>/dev/null || true ;;
    *) echo "repair-stub: unhandled gh invocation: $*" >&2; exit 99 ;;
esac
REPAIREOF
chmod +x "$repair_bin/gh"
repair_sha=$(printf 'b%039d' 0)

# repair_case <label> <expected-rc> <expected-fragment> <expect-post|no-post> <env pairs...>
#   files are pre-seeded between the call and the arguments by repair_seed
repair_case() {
    local label=$1 expected=$2 fragment=$3 post=$4
    shift 4
    local out='' rc=0
    out=$(env REPAIR_DATA="$repair_data" PATH="$repair_bin:$PATH" GITHUB_REPOSITORY=owner/name "$@" \
        sh "$root/scripts/ci-repair.sh" 2>&1) || rc=$?
    if [ "$rc" -ne "$expected" ]; then
        fail "ci repair [${label}]: exit ${rc}, expected ${expected}: $(printf '%s' "$out" | tail -1 | cut -c1-160)"
    elif ! contains_line "$out" "$fragment"; then
        fail "ci repair [${label}]: output does not contain '${fragment}': $(printf '%s' "$out" | tail -1 | cut -c1-160)"
    elif [ "$post" = expect-post ] && [ ! -s "$repair_data/posts.log" ]; then
        fail "ci repair [${label}]: nothing was posted, but the case requires one"
    elif [ "$post" = no-post ] && [ -s "$repair_data/posts.log" ]; then
        fail "ci repair [${label}]: posted to the API when it should not have: $(head -1 "$repair_data/posts.log")"
    fi
    rm -f "$repair_data"/*.txt "$repair_data/calls.log" "$repair_data/posts.log"
}
# Sets the four variables every repair case needs and EXPORTS them, so the case
# call sites stay readable and there is no unquoted word-splitting trick to
# explain (the earlier shape passed `$(repair_env ...)` into `env`, which is a
# deliberate split shellcheck cannot know about -- SC2046 on eight lines).
# No cleanup afterwards: every case that passes its variables explicitly spells
# out all of the ones the script reads, so a leftover export can only be inert.
repair_env() {
    RUN_ID=100
    RUN_CONCLUSION=$1
    RUN_ATTEMPT=${2:-1}
    HEAD_SHA=$repair_sha
    HEAD_BRANCH=main
    EVENT=push
    export RUN_ID RUN_CONCLUSION RUN_ATTEMPT HEAD_SHA HEAD_BRANCH EVENT
}

# A pull_request run is not what a release waits for.
repair_case pr-ignored 0 'pull_request run; nothing to repair' no-post \
    RUN_ID=100 RUN_CONCLUSION=failure RUN_ATTEMPT=1 HEAD_SHA="$repair_sha" HEAD_BRANCH=main EVENT=pull_request
# An older cancelled run was superseded; rerunning it would resurrect a stale commit.
printf '222\n' >"$repair_data/ci-newest.txt"
repair_env failure 1
repair_case superseded 0 'not the newest ci run' no-post
rm -f "$repair_data/ci-newest.txt"
# A job that really failed is a result, not an accident.
printf 'linux\tfailure\nwindows\tsuccess\n' >"$repair_data/jobs-100.txt"
repair_env failure 1
repair_case real-failure 0 'a job that really failed; not rerunning' no-post
# Only cancelled jobs -> rerun them.
printf 'macos\tcancelled\nlinux\tsuccess\n' >"$repair_data/jobs-100.txt"
repair_env failure 1
repair_case only-cancelled 0 'rerunning them' expect-post
# ... but not a third time.  The job list has to be seeded again: the case is
# about the attempt bound, and an empty job list would (correctly) be classified
# as "unexplained" first, which is a different branch.
printf 'macos\tcancelled\nlinux\tsuccess\n' >"$repair_data/jobs-100.txt"
repair_env failure 3
repair_case third-attempt 0 'already rerun 2 time(s); giving up' no-post
# A failure with no failed and no cancelled job is not the flake either.
printf 'macos\tincomplete\nlinux\tsuccess\n' >"$repair_data/jobs-100.txt"
repair_env failure 1
repair_case unexplained 0 'failed without a failed or cancelled job' no-post
# ci green, a release run stopped at the gate -> resume it.  The step name is
# what identifies "stopped at the gate": a run that failed for its own reason
# must NOT be rerun (below), so the fixture has to carry the gate step.
printf '555 1\n' >"$repair_data/release-runs.txt"
printf 'Require a green ci run for this commit\n' >"$repair_data/steps-555.txt"
repair_env success 1
repair_case resume-release 0 'rerunning release run 555' expect-post
# A release run that failed for its OWN reason must not be rerun.  This is the
# rule that keeps the repair from laundering a real problem: ci being green says
# nothing about a changelog violation, and rerunning that produces two identical
# failures and hides the cause.
printf '555 1\n' >"$repair_data/release-runs.txt"
printf 'Enforce the changelog and tag discipline at the tag\n' >"$repair_data/steps-555.txt"
repair_env success 1
repair_case failed-elsewhere 0 'did not stop at the ci gate' no-post
# ... and when the steps cannot be read, do not rerun blindly either.
printf '555 1\n' >"$repair_data/release-runs.txt"
: >"$repair_data/fail-steps"
repair_env success 1
repair_case steps-unreadable 0 'not rerunning it blindly' no-post
rm -f "$repair_data/fail-steps"
# ci green, nothing to resume -> no API mutation, and no `null` run id.
repair_env success 1
repair_case nothing-to-resume 0 'no failed npm run' no-post
# A stale/absent id must never be posted, even if the jq shape degenerates.
printf 'null\n' >"$repair_data/release-runs.txt"
repair_env success 1
repair_case null-run-id 0 'ignoring an unusable run id' no-post
# An API that does not answer must not be read as "nothing to do".  Both spots
# in ci-repair.sh swallowed their status until 2026-12-15: an unanswered
# "which run is newest" made the script act as if this run were the newest (the
# precise thing that guard exists to prevent), and an unanswered release query
# printed "no failed release run", leaving a stranded release with no trace.
: >"$repair_data/fail-newest"
repair_env failure 1
repair_case api-newest-unknown 0 'not repairing this round' no-post
rm -f "$repair_data/fail-newest"
printf 'macos\tcancelled\nlinux\tsuccess\n' >"$repair_data/jobs-100.txt"
: >"$repair_data/fail-release"
repair_env success 1
repair_case api-release-unknown 0 'skipping it' no-post
rm -f "$repair_data/fail-release"
# Inputs that cannot be acted on are refused before any query.
repair_case bad-run-id 2 'non-numeric run id' no-post \
    RUN_ID=abc RUN_CONCLUSION=failure HEAD_SHA="$repair_sha" HEAD_BRANCH=main EVENT=push
rm -rf "$repair_root"

# --- the ci gate: every branch, against a stubbed API ------------------------
#
# scripts/require-green-ci.sh is what release.yml and npm.yml run before they do
# anything irreversible, and it has FOUR outcomes that must not collapse into
# each other.  The one that matters here is the pair the inline version could
# not tell apart: a job that really FAILED (stop; rerunning would hide a real
# result) and a job that was CANCELLED before it started (keep waiting; a
# runner-level cancellation is not a test result -- measured 2026-12-14 on the
# 0.1.91 tag, where macos had steps=0 and no runner name).
#
# This drives the REAL script with a fake `gh` on PATH, so every decision is
# taken by the shipped code.  No network, no API token.
gate_root=$(mktemp -d "${TMPDIR:-/tmp}/agentq-ci-gate.XXXXXX")
gate_bin="$gate_root/bin"
gate_data="$gate_root/data"
mkdir -p "$gate_bin" "$gate_data"
cat >"$gate_bin/gh" <<'GATEEOF'
#!/bin/sh
# Answers the two shapes the gate asks for, from files provided by the caller.
printf '%s\n' "$*" >>"$GATE_DATA/calls.log"
case "$*" in
    # Failure injection: the API answering "nothing" and the API not answering
    # are different inputs, and the gate must not treat them alike.
    *"actions/workflows/ci.yml/runs?head_sha="*)
        if [ -f "$GATE_DATA/fail-runs" ]; then
            echo 'gh: HTTP 502 (Bad Gateway)' >&2
            exit 1
        fi
        cat "$GATE_DATA/runs.txt" 2>/dev/null || true ;;
    *"actions/runs/"*"/jobs?per_page=100"*)
        rid=$(printf '%s\n' "$*" | sed -n 's#.*actions/runs/\([0-9]*\)/jobs.*#\1#p')
        if [ -f "$GATE_DATA/fail-jobs" ]; then
            echo 'gh: API rate limit exceeded' >&2
            exit 1
        fi
        cat "$GATE_DATA/jobs-$rid.txt" 2>/dev/null || true ;;
    *) echo "gate-stub: unhandled gh invocation: $*" >&2; exit 99 ;;
esac
GATEEOF
chmod +x "$gate_bin/gh"
gate_sha=$(printf '%040d' 7)

# gate_case <label> <expected-rc> <expected-fragment> <runs-bytes> [jobs-run-id jobs-bytes]
gate_case() {
    local label=$1 expected=$2 fragment=$3 runs=$4
    shift 4
    rm -f "$gate_data"/*.txt "$gate_data/calls.log"
    printf '%b' "$runs" >"$gate_data/runs.txt"
    while [ $# -gt 1 ]; do
        printf '%b' "$2" >"$gate_data/jobs-$1.txt"
        shift 2
    done
    local out='' rc=0
    out=$(GATE_DATA="$gate_data" PATH="$gate_bin:$PATH" GITHUB_REPOSITORY=owner/name \
        REQUIRE_CI_WAIT_SECONDS=4 REQUIRE_CI_GRACE_SECONDS=1 REQUIRE_CI_POLL_SECONDS=1 \
        sh "$root/scripts/require-green-ci.sh" "$gate_sha" 2>&1) || rc=$?
    if [ "$rc" -ne "$expected" ]; then
        fail "ci gate [${label}]: exit ${rc}, expected ${expected}: $(printf '%s' "$out" | tail -1 | cut -c1-160)"
        return
    fi
    # `case`, not `printf | grep -q`: under pipefail a quiet grep that finds its
    # match exits early, the writer takes SIGPIPE, and the PIPELINE reports 143
    # -- a found match read as absent.  Same trap this file warns about above.
    case "$out" in
    *"$fragment"*) ;;
    *) fail "ci gate [${label}]: output does not contain '${fragment}': $(printf '%s' "$out" | tail -1 | cut -c1-160)" ;;
    esac
}

gate_case green 0 'ci is green for' '11\tcompleted\tsuccess\n'
# An API that does not answer is NOT an API that says "there is no run".  Until
# 2026-12-15 the gate folded the two together: a 502 on the run query produced
# zero rows, and the very next poll -- after a 3-second grace -- asserted "this
# commit never went through the suite", which is both false and accusing, and
# gave up instantly instead of using the 90 minutes it was granted.  Now it
# keeps asking and, at the deadline, names the API error instead.
: >"$gate_data/fail-runs"
gate_case api-norun-fails 1 'could not ask the API' '11\tcompleted\tsuccess\n'
rm -f "$gate_data/fail-runs"
# Same class on the job list: a run that concluded failure whose jobs cannot be
# read is neither green nor a known failure.  Calling it a real failure blames
# the code for an API error; calling it cancelled waits for a rerun that nothing
# will trigger.  It waits, then names the error.
: >"$gate_data/fail-jobs"
gate_case api-jobs-fails 1 'unreadable job lists' '11\tcompleted\tfailure\n'
rm -f "$gate_data/fail-jobs"
gate_case never-ran 1 'never went through the suite' ''
gate_case still-running 1 'no successful ci run for' '11\tin_progress\t\n'
gate_case real-failure 1 'really FAILED' '11\tcompleted\tfailure\n' 11 'linux\tfailure\nwindows\tsuccess\n'
gate_case only-cancelled 1 'CANCELLED job' '11\tcompleted\tfailure\n' 11 'macos\tcancelled\nlinux\tsuccess\n'
# A mixed run must read as a failure, not as the flake: one real failure is a
# result even when another job was cancelled.
gate_case mixed-cancelled-then-failed 1 'really FAILED' '11\tcompleted\tfailure\n' \
    11 'macos\tcancelled\nlinux\tfailure\n'
# No job list at all (the API answered for the run, jobs not yet materialised):
# the run is completed + failure, so it must NOT be treated as green, and it
# must not be silently called a cancellation either.
gate_case failure-without-jobs 1 'really FAILED' '11\tcompleted\tfailure\n' 11 ''
# Inputs that cannot be answered at all are refused before any query is made.
for gate_bad in abc1234 7ZZZ "'"; do
    rm -f "$gate_data/calls.log"
    rc=0
    GATE_DATA="$gate_data" PATH="$gate_bin:$PATH" GITHUB_REPOSITORY=owner/name \
        sh "$root/scripts/require-green-ci.sh" "$gate_bad" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 2 ]; then
        fail "ci gate: a sha of [${gate_bad}] exited ${rc}, expected 2 (unanswerable input)"
    fi
    if [ -f "$gate_data/calls.log" ]; then
        fail "ci gate: a sha of [${gate_bad}] still queried the API (nothing should be asked)"
    fi
done
# The gate must not accept a run that succeeded for ANOTHER commit: the stub
# answers by head_sha, so this is really asserting that the script passes the
# sha it was given.
rm -f "$gate_data"/*.txt
gate_sha_before=$gate_sha
printf '11\tcompleted\tsuccess\n' >"$gate_data/runs.txt"
: >"$gate_data/calls.log"
GATE_DATA="$gate_data" PATH="$gate_bin:$PATH" GITHUB_REPOSITORY=owner/name REQUIRE_CI_POLL_SECONDS=1 \
    sh "$root/scripts/require-green-ci.sh" "$gate_sha" >/dev/null 2>&1 || fail "ci gate: the green case failed on the second run"
if ! grep -q "head_sha=$gate_sha_before" "$gate_data/calls.log"; then
    fail "ci gate: the query did not carry the sha it was given"
fi
# Per-job conclusions must be REQUESTED: a gate that only reads the run's
# aggregate conclusion cannot tell a cancellation from a failure, which is the
# whole reason this script exists.  Checked on the SOURCE, because the green
# path legitimately returns before it ever asks (it does not need the jobs).
if ! grep -q 'jobs?per_page=100' "$root/scripts/require-green-ci.sh"; then
    fail 'ci gate: the script never asks for per-job conclusions'
fi
# ... and the behavioural half is the `real-failure` case above: it can only
# report "really FAILED" by having read the job list.
rm -rf "$gate_root"

if [ "$failures" -ne 0 ]; then
    printf 'changelog-and-tags: %s failure(s)\n' "$failures" >&2
    exit 1
fi

printf 'changelog-and-tags checks passed: index=%s tags=%s entries=%s newest-verified=yes order=descending\n' \
    "$index_count" "$tag_count" "$total_entries"
