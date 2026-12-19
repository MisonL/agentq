#!/usr/bin/env bash
# Smoke: the request-record metadata scan keeps its exact contract.
#
# This check exists because the full suite could not see a regression in this
# code.  A change that skipped the crash-window repair scan entirely -- and so
# left a legal `state: "removed"` record unarchived forever -- ran the whole
# suite green (17 ran, 0 failed).  Another that dropped the per-record binding
# check silently ACCEPTED a record whose filename and internal `request_id`
# disagreed, also green.  `docs/verification-status.md` has said all along that smoke proves
# parsing and bad-argument rejection but "does not prove any branch behaves
# correctly"; this is that gap, pinned.
#
# What is asserted here, all on a synthetic runtime so a failure is
# attributable to the scan rather than to a missing daemon:
#
# 1. Every malformed record is refused with exit 2, reason=protocol_error,
# an EXPECTED stderr fragment, and one jq diagnostic line. The file also
# diffs every case against a "baseline" tree -- but that tree is a copy
# of the SAME asset, so in a default run the diff can only show the two
# sides agree, not that either is right. It carries information only in
# mutation mode (AGENTQ_SMOKE_SERVER points the variant at an edited
# copy); the expected fragments and rc assertions are what hold the
# contract in CI. Said plainly because "byte-identical against a
# recorded baseline" overstated it (review round eight).
#   2. The legal crash-window state self-heals: a `removed` record plus its
#      tombstone collapses to the tombstone, and the record is gone.
#   3. `prepared`/`adding` records keep `task_id: null` legal, and `removed`
#      records are still accepted by the loader while rejected by the aggregate.
# 4. The accepted paths exit 0 (the null_* cases). What the stdout diff
# against the baseline copy proves, and does not, is stated in item 1.
#
# What this check does NOT cover, recorded so the green is not over-read:
# the aggregate filter in `load_request_records` re-checks the filename/id
# binding itself, but `repair_removed_request_records` (pass 1) rejects every
# malformed record first, so on the `status` path that second check is
# unreachable -- replacing it with a constant leaves this check green.  That was
# verified by mutation and is benign here, not a coverage hole: the aggregate's
# own binding logic was tested directly (`jq -cse --args -f` on a mismatched
# record errors, on a matching one it does not).  A change that made pass 1
# permissive would make the aggregate load-bearing, and this check would then
# start exercising it.
#
# A note on how the cases are built: every case re-seeds the record directory
# from scratch.  `status` WRITES (it archives `removed` records into
# tombstones), so running two variants against one directory would let the
# first consume the input the second was supposed to see -- a check that
# reports IDENTICAL while measuring nothing.
set -euo pipefail

root=$(unset CDPATH; cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/agentq-smoke-records.XXXXXX")
work=$(unset CDPATH; cd -- "$work" && pwd -P)
trap 'rm -rf -- "$work"' EXIT

# Two independent trees so a variant can never be measured against state the
# other one already mutated.
for side in base variant; do
    mkdir -p "$work/$side/config" "$work/$side/data/task_logs" \
        "$work/$side/data/agentq-cancellations" \
        "$work/$side/data/agentq-requests/.locks" \
        "$work/$side/data/agentq-requests/.tombstones" \
        "$work/$side/runtime"
    cp "$root/skill/assets/unix/agentq-server" "$work/$side/agentq-server"
    cp "$root/skill/assets/unix/pueue.yml" "$work/$side/config/pueue.yml"
    chmod 700 "$work/$side/agentq-server"
    # The server asks pueue for both the task snapshot and the group list; a
    # stub that answers only the first makes status die with "group is missing",
    # which looks like a record problem but is not.
    cat > "$work/$side/pueue" <<'SH'
#!/bin/sh
case "$*" in
  *"status --json"*)
    printf '%s\n' '{"tasks":{},"groups":{"agentq":{"status":"Running","parallel_tasks":1},"default":{"status":"Running","parallel_tasks":1}}}'
    ;;
  *"group --json"*)
    printf '%s\n' '{"agentq":{"status":"Running","parallel_tasks":1},"default":{"status":"Running","parallel_tasks":1}}'
    ;;
  *) printf '%s 4.0.4\n' pueue ;;
esac
SH
    printf '#!/bin/sh\nprintf "%%s 4.0.4\\n" pueued\n' > "$work/$side/pueued"
    chmod 700 "$work/$side/pueue" "$work/$side/pueued"
done

# The baseline server lives at "$work/base/agentq-server" by construction (see
# the loop above); only the variant is overridable.  An earlier `base=` line
# here was a dead variable -- nothing ever read it, and the path is used
# directly -- so it is gone rather than left looking load-bearing.
variant=${AGENTQ_SMOKE_SERVER:-$work/variant/agentq-server}
if [ "$variant" != "$work/variant/agentq-server" ]; then
    cp "$variant" "$work/variant/agentq-server"
    chmod 700 "$work/variant/agentq-server"
fi

failures=0
cases=0
reason_gaps=0

# A record in `accepted` shape.  $1 request_id, $2 overrides (jq -c on top).
record_json() {
    printf '{"version":1,"request_id":"%s","payload":{"workdir":"/tmp","label":"smoke","argv":["true"]},"task_label":"agentq:%s","state":"accepted","task_id":1001,"task_created_at":"2026-09-29T00:00:00Z","created_at":"2026-09-29T00:00:00Z"}' "$1" "$1"
}

# seed <side> <filename> <json>  -- wipes both record and tombstone dirs first.
seed() {
    local side=$1 name=$2 body=$3
    find "$work/$side/data/agentq-requests" -maxdepth 1 -name '*.json' -delete
    find "$work/$side/data/agentq-requests/.tombstones" -maxdepth 1 -name '*.json' -delete
    printf '%s\n' "$body" > "$work/$side/data/agentq-requests/$name"
}

# run_case <side> <label> [args...]
run_case() {
    local side=$1 label=$2
    shift 2
    local rc=0
    ( cd "$work/$side" && AGENTQ_SMOKE_HOME="$work/$side" "$work/$side/agentq-server" "$@" ) \
        >"$work/$side.$label.out" 2>"$work/$side.$label.err" || rc=$?
    printf '%s' "$rc" > "$work/$side.$label.rc"
}

# The two trees live at different paths, so every message that names a record
# carries a different absolute path -- and the program name differs too.  Strip
# both before comparing, or every case reports a difference that is only the
# harness's own layout.  (This was a real false red in the first draft: the
# check failed 7 of 21 cases against an unchanged server.)
normalize() {
    sed -e "s|$1|TREE|g" -e 's|^[^ ]*/agentq-server:|agentq-server:|' "$2"
}

compare_case() {
    local label=$1
    cases=$((cases + 1))
    local base_rc variant_rc
    base_rc=$(cat "$work/base.$label.rc")
    variant_rc=$(cat "$work/variant.$label.rc")
    if [ "$base_rc" != "$variant_rc" ]; then
        printf 'records-contract %s: exit code differs (baseline %s, variant %s)\n' \
            "$label" "$base_rc" "$variant_rc" >&2
        failures=$((failures + 1))
        return
    fi
    if ! diff -q <(normalize "$work/base" "$work/base.$label.out") \
                 <(normalize "$work/variant" "$work/variant.$label.out") >/dev/null; then
        printf 'records-contract %s: stdout differs\n' "$label" >&2
        diff <(normalize "$work/base" "$work/base.$label.out") \
             <(normalize "$work/variant" "$work/variant.$label.out") >&2 | head -10 || true
        failures=$((failures + 1))
    fi
    if ! diff -q <(normalize "$work/base" "$work/base.$label.err") \
                 <(normalize "$work/variant" "$work/variant.$label.err") >/dev/null; then
        printf 'records-contract %s: stderr differs\n' "$label" >&2
        diff <(normalize "$work/base" "$work/base.$label.err") \
             <(normalize "$work/variant" "$work/variant.$label.err") >&2 | head -10 || true
        failures=$((failures + 1))
    fi
}

# expect_refused <label> <expected-message-fragment>
#
# A malformed record must fail closed: exit 2 and reason=protocol_error.  Exit 2
# is the protocol-error class, and the reason line is the machine-readable
# channel CLAUDE.md documents -- a site that degrades to exit 1 or drops the
# reason has broken the contract the clients read.
expect_refused() {
    local label=$1 expected=$2
    cases=$((cases + 1))
    local rc
    rc=$(cat "$work/variant.$label.rc")
    if [ "$rc" != 2 ]; then
        printf 'records-contract %s: expected exit 2, got %s\n' "$label" "$rc" >&2
        head -3 "$work/variant.$label.err" >&2 || true
        failures=$((failures + 1))
        return
    fi
    if ! grep -qF -- "$expected" "$work/variant.$label.err"; then
        printf 'records-contract %s: stderr does not contain %s\n' "$label" "$expected" >&2
        head -3 "$work/variant.$label.err" >&2 || true
        failures=$((failures + 1))
    fi
    if ! grep -qxF -- "agentq-server: reason=protocol_error" \
        <(normalize "$work/variant" "$work/variant.$label.err"); then
        printf 'records-contract %s: stderr does not carry reason=protocol_error\n' "$label" >&2
        head -3 "$work/variant.$label.err" >&2 || true
        reason_gaps=$((reason_gaps + 1))
        failures=$((failures + 1))
    fi
}

# assert_jq_diagnostics <label> <expected-count>
#
# A malformed record is diagnosed by jq's own message (e.g. "jq: parse error:
# ..."), and the repair pass reaches it through a PER-FILE jq in its fallback
# path -- exactly one diagnostic line per malformed record.  This count is the
# lock against a fold that runs a batch jq first and lets ITS stderr escape:
# then every diagnostic prints twice.  compare_case cannot see that in a default
# run, because base and variant are the same asset and it only diffs the two
# sides -- a doubled line is identical on both.  (Measured: the first draft of
# the repair fold leaked the aggregate jq's stderr this way and printed each
# parse error twice, while compare_case stayed green.)
assert_jq_diagnostics() {
    local label=$1 expected=$2
    cases=$((cases + 1))
    local count
    # `|| true`: grep -c prints 0 AND exits 1 on no match; without it the
    # assignment would abort under `set -e`.
    count=$(grep -c '^jq:' "$work/variant.$label.err" || true)
    if [ "$count" != "$expected" ]; then
        printf 'records-contract %s: expected %s jq diagnostic line(s), got %s\n' \
            "$label" "$expected" "$count" >&2
        head -6 "$work/variant.$label.err" >&2 || true
        failures=$((failures + 1))
    fi
}

# ---------------------------------------------------------------- case setup
# Every case is seeded into BOTH trees with identical bytes.
case_wellformed() { seed base "$1" "$2"; seed variant "$1" "$2"; }
good_id=AQSMOKE-0000000000001

# 1. A well-formed record must be accepted (and both sides must agree).
case_wellformed "$good_id.json" "$(record_json "$good_id")"
run_case base wellformed status
run_case variant wellformed status
compare_case wellformed
# ACCEPTED is a property of one side, not a comparison.  In a default run base
# and variant are the same asset, so compare_case passes when BOTH reject a valid
# record -- measured 2026-12-19: making the record scan refuse `state=accepted`
# left this file entirely green.  The absolute assertion is deliberately "not
# refused": the fixture has no Pueue task for the record, and pinning the exact
# rc for a record whose task is absent would pin the harness, not the contract.
cases=$((cases + 1))
wellformed_rc=$(cat "$work/variant.wellformed.rc")
if [ "$wellformed_rc" = 2 ] ||
    grep -qF 'invalid AgentQ request record' "$work/variant.wellformed.err"; then
    printf 'records-contract wellformed: a well-formed record was REFUSED (exit %s): %s\n' \
        "$wellformed_rc" "$(head -3 "$work/variant.wellformed.err" | tr '\n' '|')" >&2
    failures=$((failures + 1))
fi

# 2. Malformed JSON.
case_wellformed AQBADJSON-0000000001.json '{ this is not json'
run_case base badjson status
run_case variant badjson status
compare_case badjson
expect_refused badjson 'invalid AgentQ request record'
assert_jq_diagnostics badjson 1

# 3. Wrong protocol version.
case_wellformed AQVERBAD-00000000001.json "$(record_json AQVERBAD-00000000001 | sed 's/"version":1/"version":2/')"
run_case base verbad status
run_case variant verbad status
compare_case verbad
expect_refused verbad 'invalid AgentQ request record'
assert_jq_diagnostics verbad 1

# 4. The filename and the record's own request_id disagree.  This is the case a
#    dropped per-record binding check silently accepts.
case_wellformed AQMISMATCH-0000000001.json "$(record_json AQOTHER-000000000001)"
run_case base mismatch status
run_case variant mismatch status
compare_case mismatch
expect_refused mismatch 'invalid AgentQ request record'
assert_jq_diagnostics mismatch 1

# 5. A non-integral task id.
case_wellformed AQFLOAT-000000000001.json "$(record_json AQFLOAT-000000000001 | sed 's/"task_id":1001/"task_id":10.5/')"
run_case base float status
run_case variant float status
compare_case float
expect_refused float 'invalid AgentQ request record'
assert_jq_diagnostics float 1

# 6. `accepted` with a null task_created_at -- the state/id pairing is checked.
case_wellformed AQNOCREATED-00000001.json "$(record_json AQNOCREATED-00000001 | sed 's/"task_created_at":"2026-09-29T00:00:00Z"/"task_created_at":null/')"
run_case base nocreated status
run_case variant nocreated status
compare_case nocreated
expect_refused nocreated 'invalid AgentQ request record'
assert_jq_diagnostics nocreated 1

# 7. An illegal request-id filename (too short for the documented shape).
# The trigger is the FILENAME being too short for the documented shape; the sed
# that used to sit here replaced a string with itself (no-op, removed 2026-10-06).
case_wellformed short.json "$(record_json short)"
run_case base shortname status
run_case variant shortname status
compare_case shortname
expect_refused shortname 'invalid AgentQ request record filename'

# 7b. The same illegal filename with a body that NAMES ITSELF.  Case 7 cannot
# show the filename rule deciding anything: its body carries the good id, so
# the aggregate filter refuses the pair on the body and the filename check is
# never the party that fails.  Here the body agrees with the file, so only a
# filename rule can refuse it.  What this case pins is the CONTRACT, not which
# reader enforces it: measured 2026-11-14, the refusal comes from the repair
# and scan readers (each checks the name before reading), and deleting the
# fast path's own filename check inside load_request_records left every case
# in this file green.  That check is therefore defence in depth -- a command
# that ever reaches load_request_records without one of those readers would
# otherwise be served a record the contract rejects (proved at the function
# level, recorded in docs/PLAN.md 第八十五类).
case_wellformed shortself.json "$(record_json shortself)"
run_case base shortself status
run_case variant shortself status
compare_case shortself
expect_refused shortself 'invalid AgentQ request record filename'

# 8. A malformed record sitting between two good ones -- the batch must not
#    fail open on position.
case_wellformed AQAAA-00000000000001.json "$(record_json AQAAA-00000000000001)"
case_wellformed AQZZZ-00000000000001.json "$(record_json AQZZZ-00000000000001)"
printf '%s\n' 'garbage' > "$work/base/data/agentq-requests/AQMMM-00000000000001.json"
printf '%s\n' 'garbage' > "$work/variant/data/agentq-requests/AQMMM-00000000000001.json"
run_case base midbad status
run_case variant midbad status
compare_case midbad
expect_refused midbad 'invalid AgentQ request record'
assert_jq_diagnostics midbad 1

# 9. `task_id: null` is LEGAL for prepared/adding.  A reader that assumes a
#    numeric task_id would reject these.
for state in prepared adding; do
    name=AQNULL-00000000000001
    body=$(printf '{"version":1,"request_id":"%s","payload":{"workdir":"/tmp","label":"smoke","argv":["true"]},"task_label":"agentq:%s","state":"%s","task_id":null,"task_created_at":null,"created_at":"2026-09-29T00:00:00Z"}' "$name" "$name" "$state")
    case_wellformed "$name.json" "$body"
    run_case base "null_$state" status
    run_case variant "null_$state" status
    compare_case "null_$state"
    cases=$((cases + 1))
    if [ "$(cat "$work/variant.null_$state.rc")" != 0 ]; then
        printf 'records-contract null_%s: a %s record must be accepted, got exit %s\n' \
            "$state" "$state" "$(cat "$work/variant.null_$state.rc")" >&2
        failures=$((failures + 1))
    fi
done

# 10. The crash window: a `removed` record whose tombstone is already written,
#     with the active record not yet deleted.  The repair pass must archive it
#     and leave exactly one tombstone.  Skipping that pass leaves the record
#     behind forever -- and the full suite does not notice.
crash_id=AQCRASH-000000000001
crash_record=$(printf '{"version":1,"request_id":"%s","payload":{"workdir":"/tmp","label":"smoke","argv":["true"]},"task_label":"agentq:%s","state":"removed","task_id":1001,"task_created_at":"2026-09-29T00:00:00Z","created_at":"2026-09-29T00:00:00Z"}' "$crash_id" "$crash_id")
crash_tombstone=$(printf '{"version":1,"request_id":"%s","task_id":1001,"task_created_at":"2026-09-29T00:00:00Z","state":"removed","removed_at":"2026-09-29T01:00:00Z"}' "$crash_id")
for side in base variant; do
    find "$work/$side/data/agentq-requests" -maxdepth 1 -name '*.json' -delete
    find "$work/$side/data/agentq-requests/.tombstones" -maxdepth 1 -name '*.json' -delete
    printf '%s\n' "$crash_record" > "$work/$side/data/agentq-requests/$crash_id.json"
    printf '%s\n' "$crash_tombstone" > "$work/$side/data/agentq-requests/.tombstones/$crash_id.json"
done
run_case base crashwin status
run_case variant crashwin status
compare_case crashwin
cases=$((cases + 1))
remaining=$(find "$work/variant/data/agentq-requests" -maxdepth 1 -name '*.json' | wc -l | tr -d ' ')
tombstones=$(find "$work/variant/data/agentq-requests/.tombstones" -maxdepth 1 -name '*.json' | wc -l | tr -d ' ')
if [ "$remaining" != 0 ] || [ "$tombstones" != 1 ]; then
    printf 'records-contract crashwin: the crash window did not self-heal (records=%s tombstones=%s, expected 0/1)\n' \
        "$remaining" "$tombstones" >&2
    failures=$((failures + 1))
fi

# 11. A record reached through a SYMLINK must be refused.  `path_chain_is_safe`
#     rejects any symlink component, and the record-path guards call it (via
#     `request_metadata_file_is_safe`) around the precision probe.  Nothing else
#     in this file exercises that guard: every other case seeds a plain file, so
#     dropping the guards entirely stayed GREEN until this case existed (measured
#     2026-10-11: a variant with the guards removed passed cases=27).  The guards
#     are the only thing standing between the scan and a record that a symlink
#     redirects elsewhere, so the lock has to be behavioural, not incidental.
#
#     The symlink is the RECORD itself, pointing at a well-formed file that lives
#     OUTSIDE the record directory: without the guard the scan would follow it and
#     accept the record; with the guard it must refuse with exit 2.
sym_id=AQSYMLINK-0000000001
sym_target="$work/symlink-target-$sym_id.json"
printf '%s\n' "$(record_json "$sym_id")" > "$sym_target"
for side in base variant; do
    find "$work/$side/data/agentq-requests" -maxdepth 1 -name '*.json' -delete
    find "$work/$side/data/agentq-requests/.tombstones" -maxdepth 1 -name '*.json' -delete
    ln -s "$sym_target" "$work/$side/data/agentq-requests/$sym_id.json"
done
run_case base symrecord status
run_case variant symrecord status
compare_case symrecord
expect_refused symrecord 'invalid AgentQ request record path'

# 12. Legacy records (written under the PRE-0.1.26 id rule, which had no
#     leading-character check) must be QUARANTINED, not refused.  Before 0.1.26
#     a `.`-led id wrote a hidden `.<id>.json`; `_`/`-`-led ids wrote ordinary
#     files.  Since the rule was tightened, those files match neither the record
#     scan's id test nor the temporary-file parser, so one leftover made EVERY
#     command exit 2 (measured 2026-11-09 in the sandbox: `lookup` answered
#     `invalid ... temporary process id`).  `quarantine_legacy_request_records`
#     moves them into `.legacy-orphans/` (bytes intact) on both the locked and
#     the lock-free paths.
#
#     The `.agentqtmp.`-looking case matters on its own: a blanket exemption for
#     that prefix would leave such a record for the TEMP pruner, which refuses
#     it -- so the exemption must recognise the real temp shape
#     (`.agentqtmp.<id>.<pid>.<random>.json`), not merely the prefix.
#
#     The block also runs under an explicit umask 022: a record carries the
#     user label and the working directory, and the quarantine directory must
#     still come out 0700 like its parent.  A bare `mkdir -p` inherits the
#     caller's umask and produced 0755 (measured 2026-11-09).
for side in base variant; do
    legacy_dir="$work/$side/data/agentq-requests"
    find "$legacy_dir" -maxdepth 1 -name '*.json' -delete
    find "$legacy_dir/.tombstones" -maxdepth 1 -name '*.json' -delete
    rm -rf "$legacy_dir/.legacy-orphans"
    printf '%s\n' "$(record_json '.aaaaaaaaaaaaaaa')" > "$legacy_dir/.aaaaaaaaaaaaaaa.json"
    # A copy of the bytes, so the quarantined file can be compared against what
    # was planted: "the file is still there" is not "the file is intact".
    [ "$side" = base ] && printf '%s\n' "$(record_json '.aaaaaaaaaaaaaaa')" > "$work/legacy-planted-a.json"
    printf '%s\n' "$(record_json '_aaaaaaaaaaaaaaa')" > "$legacy_dir/_aaaaaaaaaaaaaaa.json"
    printf '%s\n' "$(record_json '.agentqtmp.aaaaaaaaaaaaaaaa')" > "$legacy_dir/.agentqtmp.aaaaaaaaaaaaaaaa.json"
    # A REAL temp record must be left alone (the pruner owns it): wrong id
    # length is enough to make this a temp file rather than a record.
    printf '%s\n' '{"x":1}' > "$legacy_dir/.agentqtmp.Abcd.1234567890123.1234.abcd12.json"
done
( umask 022; run_case base legacyquarantine status; run_case variant legacyquarantine status )
cases=$((cases + 1))
# The command must SUCCEED.  The block below only looks at where the files ended
# up, so a quarantine that moved the files and then exited 2 -- the "refused
# instead of quarantined" shape this code exists to avoid -- passed every
# assertion here (measured 2026-12-19).
for side in base variant; do
    if [ "$(cat "$work/$side.legacyquarantine.rc")" != 0 ]; then
        printf 'records-contract (legacy quarantine): %s exited %s, expected 0 -- quarantining must not fail the command\n' \
            "$side" "$(cat "$work/$side.legacyquarantine.rc")" >&2
        failures=$((failures + 1))
    fi
done
legacy_problem=''
for side in base variant; do
    d="$work/$side/data/agentq-requests"
    for name in '.aaaaaaaaaaaaaaa.json' '_aaaaaaaaaaaaaaa.json' '.agentqtmp.aaaaaaaaaaaaaaaa.json'; do
        [ -e "$d/.legacy-orphans/$name" ] || legacy_problem="$legacy_problem $side-missing:$name"
        [ ! -e "$d/$name" ] || legacy_problem="$legacy_problem $side-left:$name"
        # Byte-for-byte: a quarantine that rewrites the record on the way in
        # keeps every path assertion above true.
        if [ -e "$d/.legacy-orphans/$name" ] && [ "$name" = '.aaaaaaaaaaaaaaa.json' ]; then
            cmp -s "$d/.legacy-orphans/$name" "$work/legacy-planted-a.json" ||
                legacy_problem="$legacy_problem $side-bytes-changed:$name"
        fi
    done
    # The temp record must NOT be quarantined: it is this server's own
    # transient file, and the temp pruner (not this function) owns its fate.
    # Asserting "it is gone" would over-specify -- pruning is keyed on whether
    # the owning process is dead, which this check does not control.
    [ ! -e "$d/.legacy-orphans/.agentqtmp.Abcd.1234567890123.1234.abcd12.json" ] ||
        legacy_problem="$legacy_problem $side-temp-quarantined"
    # 0700, not the caller's umask 022.  Skipped only where no `stat` mode
    # form works (neither GNU `-c` nor BSD `-f`); an unreadable mode must not
    # be reported as a pass, so it is a failure, not a skip.
    legacy_mode=$(stat -c '%a' -- "$d/.legacy-orphans" 2>/dev/null || stat -f '%Lp' "$d/.legacy-orphans" 2>/dev/null)
    [ "$legacy_mode" = 700 ] || legacy_problem="$legacy_problem $side-quarantine-mode:${legacy_mode:-unknown}"
done
if [ -n "$legacy_problem" ]; then
    printf 'records-contract (legacy quarantine):%s\n' "$legacy_problem" >&2
    head -2 "$work/variant.legacyquarantine.err" >&2 || true
    failures=$((failures + 1))
fi
# A second run must not change anything (idempotent) and must not overwrite.
run_case variant legacyquarantine2 status
cases=$((cases + 1))
if [ ! -e "$work/variant/data/agentq-requests/.legacy-orphans/.aaaaaaaaaaaaaaa.json" ] ||
    [ -e "$work/variant/data/agentq-requests/.legacy-orphans/.aaaaaaaaaaaaaaa.json.1" ]; then
    printf '%s\n' 'records-contract (legacy quarantine): the second run moved or duplicated a quarantined file' >&2
    failures=$((failures + 1))
fi

# 13. A whitespace-only `--workdir` is refused LOCALLY by both clients, so it
#     never reaches this server; the value this server accepts is the outer
#     bound of that guard.  ASCII whitespace is not an absolute path and must
#     be refused with exit 2; NBSP/U+3000/U+0085 are VALUES (non-absolute, so
#     the same 2 -- but the point is that the server decides on the path rule,
#     not on a whitespace notion that drifts between the twins' locales).
#     Measured 2026-11-09: `[[:space:]]` made the POSIX client call NBSP blank
#     under a UTF-8 locale and a value under C, while .NET `\s` accepted
#     U+0085/NBSP/U+3000 -- the guard is a byte set on both sides now, and
#     this pins the server-side answer the guard has to stay narrower than.
python3_probe_status=0
python3 -c 'import sys' >/dev/null 2>&1 || python3_probe_status=$?
if [ "$python3_probe_status" -ne 0 ]; then
    printf '%s\n' 'records-contract NOT run: the python3 on PATH cannot execute (a Microsoft Store alias cannot run scripts); block 13 builds its whitespace fixtures with it.' >&2
    printf '%s\n' 'Install a real Python 3 and put it on PATH, then re-run.' >&2
    exit 1
fi
for ws_probe in 41 09 0a0d0c0b c2a0 e38080 c285; do
    cases=$((cases + 1))
    ws_value=$(python3 -c 'import sys; sys.stdout.buffer.write(bytes.fromhex(sys.argv[1]))' "$ws_probe") || {
        printf 'records-contract workdir %s: could not build the fixture value\n' "$ws_probe" >&2
        failures=$((failures + 1))
        continue
    }
    run_case variant "workdir_$ws_probe" submit --workdir "$ws_value" --request-id "AQQWSDIR-000000000$ws_probe" -- true
    ws_rc=$(cat "$work/variant.workdir_$ws_probe.rc")
    if [ "$ws_rc" != 2 ]; then
        printf 'records-contract workdir %s: a non-absolute workdir must be refused with 2, got %s\n' \
            "$ws_probe" "$ws_rc" >&2
        failures=$((failures + 1))
    fi
    # The REASON, not just the class.  Six different values all exiting 2 does not
    # show that the path rule rejected them: an earlier guard (request-id shape,
    # label, group) reaching 2 first would look identical -- and with a fresh
    # request id per probe a "record already used" refusal can no longer mask it
    # either.  Measured 2026-12-19: making normalize_workdir refuse EVERY value
    # left this block green, because nothing looked at what it said.
    if ! grep -qF 'working directory must be absolute' "$work/variant.workdir_$ws_probe.err"; then
        printf 'records-contract workdir %s: exit 2 came from something other than the path rule: %s\n' \
            "$ws_probe" "$(head -1 "$work/variant.workdir_$ws_probe.err")" >&2
        failures=$((failures + 1))
    fi
    if ! grep -qxF 'agentq-server: reason=protocol_error' "$work/variant.workdir_$ws_probe.err"; then
        printf 'records-contract workdir %s: the refusal carries no reason line\n' "$ws_probe" >&2
        failures=$((failures + 1))
    fi
done
# Positive control for the block above: a real absolute directory must NOT be
# refused by the path rule.  Without it "refuse everything" passes all six red
# rows -- the same two-direction rule smoke/19 applies to its charset guard.
cases=$((cases + 1))
run_case variant workdir_ok submit --workdir "$work/variant" --request-id AQQWSDIR-OK-000000001 -- true
if grep -qF 'working directory must be absolute' "$work/variant.workdir_ok.err"; then
    printf '%s\n' 'records-contract workdir positive control: an existing absolute workdir was refused by the path rule' >&2
    failures=$((failures + 1))
fi

# --------------------------------------------------------------- summary
if [ "$failures" -ne 0 ]; then
    printf 'records-contract checks FAILED: cases=%s failures=%s\n' "$cases" "$failures" >&2
    exit 1
fi
# The counter above was printed and never compared, so deleting a whole block
# of cases (or letting a filter shrink its input) still exited 0 while the
# coverage table in docs/verification-status.md quoted the old number as
# evidence (noted by a review 2026-12-04).  The floor is the count measured
# today; ADDING cases must raise it, and REMOVING cases is a deliberate edit
# that has to lower this line in the same diff.
if [ "$cases" -lt 41 ]; then
    printf 'records-contract: only %s case(s) ran, below the %s recorded when this check last grew; a block of cases disappeared\n' \
        "$cases" 41 >&2
    exit 1
fi
printf 'records-contract checks passed: cases=%s reason-gaps=%s\n' "$cases" "$reason_gaps"
