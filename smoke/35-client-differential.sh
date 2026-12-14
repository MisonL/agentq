#!/usr/bin/env bash
# Smoke: the two clients must answer the SAME way to the same input.
#
# CLAUDE.md states the contract -- "两份客户端对同一输入必须给同一答案" -- and
# names the 2026-10-21 divergences that were found by hand: numeric bounds,
# leading zeros, --tail shapes, AGENTQ_REMOTE_PLATFORM case, launcher probe
# codes.  Each of those is now fixed and individually locked, but nothing
# compares the two implementations across a TABLE of inputs, so the next check
# added to one client and not the other still lands silently.
#
# What is compared is the EXIT CODE, not the message.  Message text is written
# for a human and differs on purpose (POSIX says "of at most 2147483647",
# PowerShell says "positive 32-bit integer"); `reason=` is the machine contract
# and neither client emits it -- the server does.  Comparing prose would report
# every wording choice as a regression.
#
# This check does NOT run in CI's windows job, and that is deliberate.  The
# Windows client probes its ssh with `-V` before using it; a `#!/bin/sh` stub is
# launchable from Git Bash and from pwsh on Linux/macOS but NOT by a native
# Windows process.  There the PowerShell client never reaches ssh while the
# POSIX client does, so every valid input reports as a divergence -- measured on
# run 46589562288: 20 false divergences, all shaped "POSIX sent the request to
# ssh=1, PowerShell=0".  That is the fixture failing, not the twins disagreeing.
# smoke/01's ci_pin carries the matching exemption, with the same reason.
#
# The ssh binary is a stub in BOTH cases: this is about local validation, and a
# real ssh would turn every case into a network test.  The stub exits 0 with
# empty stdout, so cases that PASS local validation go on to fail JSON
# validation -- which is itself identical on both sides and therefore a usable
# "accepted the input" signal.
set -euo pipefail

root=$(unset CDPATH; cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/agentq-smoke-diff.XXXXXX")
work=$(unset CDPATH; cd -- "$work" && pwd -P)
trap 'rm -rf -- "$work"' EXIT

posix_client="$root/skill/assets/client/unix/agentq"
ps_client="$root/skill/assets/client/windows/agentq.ps1"

pwsh_binary=${AGENTQ_SMOKE_PWSH:-$(command -v pwsh || true)}
if [ -z "$pwsh_binary" ]; then
    printf '%s\n' 'SKIPPED: pwsh is not available; the PowerShell twin was not executed'
    exit 0
fi
# Present is not working -- a corrupt startup cache kills every launch (five
# incidents on record, four distinct messages). Named as an environment fault,
# never as a twin divergence.
pwsh_probe_status=0
"$pwsh_binary" -NoProfile -NonInteractive -Command 'exit 0' >/dev/null 2>&1 || pwsh_probe_status=$?
if [ "$pwsh_probe_status" -ne 0 ]; then
    printf '%s\n' 'client-differential NOT run: the pwsh on PATH cannot execute (startup cache).' >&2
    printf '%s\n' 'Try: mv ~/.cache/powershell/StartupProfileData-NonInteractive{,.broken}' >&2
    exit 1
fi

# An isolated HOME, so neither client can see the operator's real config.
iso_home="$work/iso-home"
mkdir -p "$iso_home"

# A stub that succeeds without producing protocol JSON, and RECORDS that it
# ran.  The record is the second, stronger comparator below -- see run_case.
stub_dir="$work/stub"
mkdir -p "$stub_dir"
cat >"$stub_dir/ssh" <<'STUB'
#!/bin/sh
: >"${AGENTQ_SMOKE_SSH_CALLED:-/dev/null}"
exit 0
STUB
chmod 700 "$stub_dir/ssh"
# The Windows client runs the SAME stub through its own launcher path, so it
# must be a shape that path accepts -- a plain executable file, not a .exe.
ps_stub_arg="$stub_dir/ssh"

cases=0
failures=0

# run_case <label> [VAR=value ...] -- <client args...>
run_case() {
    local label=$1
    shift
    # bash 3.2 (macOS ships it) treats an EMPTY array expansion as unbound under
    # `set -u`, so `${envs[@]}` cannot be used before something is pushed.
    local envs=("AGENTQ_SMOKE_PLACEHOLDER=1")
    while [ "$#" -gt 0 ] && [ "$1" != '--' ]; do
        envs+=("$1")
        shift
    done
    [ "${1:-}" = '--' ] && shift

    # Two comparators, because exit code alone is not enough.  Measured
    # 2026-12-01: a mutation that made the POSIX --tail validator accept a
    # leading zero left this check GREEN -- the POSIX client forwarded
    # `--tail 007` to ssh and the stub's empty reply failed JSON validation
    # (exit 2), while the PowerShell client refused locally (exit 2).  Same
    # code, opposite behaviour, and "who validated it" is exactly the contract
    # CLAUDE.md states.  So also compare whether ssh was even called.
    local posix_marker="$work/called-posix" ps_marker="$work/called-ps"
    posix_status=0
    ps_status=0
    rm -f "$posix_marker" "$ps_marker"
    # HOME and USERPROFILE both point at an empty directory, and the config
    # variables are unset, so neither client can read the OPERATOR's real
    # ~/.config/agentq/config.  Without this the table is not a property of the
    # code: measured 2026-12-02 while building a hand differential, a blank
    # AGENTQ_HOST silently fell back to the host named in the developer's own
    # config, so the clients dialled a real machine and the "same answer"
    # comparison was reading environment state instead of behaviour.
    #
    # The comment sits ABOVE the marker assignment on purpose: putting it
    # between that line's trailing backslash and `env` terminates the command,
    # so the marker variable is assigned to nothing and never exported -- which
    # reported POSIX as "never reached ssh" on 30 of 109 cases (measured the
    # first time this isolation was added).
    AGENTQ_SMOKE_SSH_CALLED="$posix_marker" \
    env -u AGENTQ_CONFIG -u AGENTQ_ASKPASS -u AGENTQ_PASSWORD \
        -u AGENTQ_PASSWORD_PROMPT -u AGENTQ_PLATFORM_CACHE_DIR \
        HOME="$iso_home" USERPROFILE="$iso_home" \
        "${envs[@]}" AGENTQ_SSH="$stub_dir/ssh" AGENTQ_HOST=smoke-host \
        AGENTQ_REMOTE_PLATFORM=unix "$posix_client" "$@" >/dev/null 2>&1 || posix_status=$?
    AGENTQ_SMOKE_SSH_CALLED="$ps_marker" \
    env -u AGENTQ_CONFIG -u AGENTQ_ASKPASS -u AGENTQ_PASSWORD \
        -u AGENTQ_PASSWORD_PROMPT -u AGENTQ_PLATFORM_CACHE_DIR \
        HOME="$iso_home" USERPROFILE="$iso_home" \
        "${envs[@]}" AGENTQ_SSH="$ps_stub_arg" AGENTQ_HOST=smoke-host \
        AGENTQ_REMOTE_PLATFORM=unix "$pwsh_binary" -NoProfile -NonInteractive -File "$ps_client" "$@" \
        >/dev/null 2>&1 || ps_status=$?

    # Deliberately NOT local: run_case_forward/run_case_reject below assert on
    # these after run_case returns, and a differential alone cannot tell "both
    # twins agreed" from "both twins are broken the same way".
    posix_forwarded=0
    ps_forwarded=0
    [ -e "$posix_marker" ] && posix_forwarded=1
    [ -e "$ps_marker" ] && ps_forwarded=1

    cases=$((cases + 1))
    if [ "$posix_status" -ne "$ps_status" ]; then
        printf 'client-differential %s: POSIX exited %s, PowerShell exited %s -- the twins disagree\n' \
            "$label" "$posix_status" "$ps_status" >&2
        failures=$((failures + 1))
    elif [ "$posix_forwarded" -ne "$ps_forwarded" ]; then
        printf 'client-differential %s: POSIX sent the request to ssh=%s, PowerShell=%s -- one client validated it locally and the other forwarded it\n' \
            "$label" "$posix_forwarded" "$ps_forwarded" >&2
        failures=$((failures + 1))
    fi
}

# --- absolute expectations, not just agreement (2026-12-04) -----------------
# This table compared the two clients and nothing else, so a mutation that
# replaced BOTH with `exit 2` still reported 113 agreeing cases: agreement is a
# property of the pair, not of the contract.  Measured by a review: two stub
# clients printing nothing and exiting 2 left the check green.  These two
# wrappers pin the direction that agreement cannot: a VALID argv must reach ssh
# on both sides, and an INVALID one must be refused locally by both.
run_case_forward() { # label [env...] -- argv that both clients must accept
    run_case "$@"
    if [ "$posix_forwarded" -eq 0 ] || [ "$ps_forwarded" -eq 0 ]; then
        printf 'client-differential %s: a VALID argv never reached ssh (POSIX=%s PowerShell=%s)\n' \
            "$1" "$posix_forwarded" "$ps_forwarded" >&2
        failures=$((failures + 1))
    fi
}

run_case_reject() { # label [env...] -- argv both clients must refuse locally
    run_case "$@"
    if [ "$posix_forwarded" -ne 0 ] || [ "$ps_forwarded" -ne 0 ]; then
        printf 'client-differential %s: an INVALID argv was forwarded to ssh (POSIX=%s PowerShell=%s)\n' \
            "$1" "$posix_forwarded" "$ps_forwarded" >&2
        failures=$((failures + 1))
    fi
    if [ "$posix_status" -ne 2 ] || [ "$ps_status" -ne 2 ]; then
        printf 'client-differential %s: an INVALID argv must exit 2 on both clients (POSIX=%s PowerShell=%s)\n' \
            "$1" "$posix_status" "$ps_status" >&2
        failures=$((failures + 1))
    fi
}

# Positive controls: one per shape the table exercises, so the wrappers above
# are themselves exercised rather than dead code.
run_case_forward "valid status" -- status
run_case_forward "valid lookup" -- lookup aq0123456789abcd
run_case_forward "valid logs" -- logs 1
run_case_forward "valid submit" -- submit --workdir /tmp --label ok --request-id aq0123456789abcd -- true
run_case_reject "invalid tail" -- logs 1 --tail abc
run_case_reject "invalid command" -- nosuchcommand

# --- numeric environment variables: bounds, leading zeros, signs, junk -------
# Every one of these is validated LOCALLY by both clients, so the stub never
# runs.  The table is deliberate: 0 and leading zeros are the two shapes the
# 2026-10-21 audit found diverging, and the int32 boundary is the one the two
# implementations reach by different routes (string length vs int32 parse).
#
# The subcommand matters.  AGENTQ_WAIT_TIMEOUT is read ONLY on the `wait` path
# ($wait_timeout is assigned at the top but validated where wait parses its
# budget), so probing it against `status` measures nothing: measured
# 2026-12-01, a mutation that made the PowerShell twin accept a LEADING ZERO in
# AGENTQ_WAIT_TIMEOUT left this check green at 109 cases, because every case
# used `status`.  A differential that never exercises the code path under test
# reports agreement the same way a stub reports a real transport.
numeric_env() { # $1 = variable, $2... = the subcommand that reads it
    local var=$1
    shift
    local value
    for value in 0 007 2147483647 2147483648 99999999999 -1 +5 ' 5' '5 ' abc ''; do
        run_case "$var=[$value]" "$var=$value" -- "$@"
    done
}
numeric_env AGENTQ_WAIT_TIMEOUT wait 1
numeric_env AGENTQ_SUBMIT_RETRY_ATTEMPTS status
numeric_env AGENTQ_SUBMIT_RETRY_DELAY status
numeric_env AGENTQ_OPERATION_RETRY_ATTEMPTS status
numeric_env AGENTQ_OPERATION_RETRY_DELAY status
numeric_env AGENTQ_PLATFORM_PROBE_TIMEOUT status
numeric_env AGENTQ_PLATFORM_PROBE_CACHE_TTL status

# --- --tail: shape, leading zeros, magnitude, the `all` keyword -------------
#
# What this loop asserts is AGREEMENT, not bounding: both clients must give the
# same answer for the same input, and today both accept any magnitude and
# forward it to ssh (the 2147483647 bound lives in the server only --
# skill/references/contract.md says so explicitly, and smoke/01's parity rules
# do not require a client-side bound).  So do NOT "fix" a large value here by
# adding a client-side bound on one side: that is the asymmetry this table
# exists to catch, and it would turn every value in 2147483648.. on red.
for value in 0 00 000 007 5 2147483647 2147483648 99999999999999999999 -1 all ALL ''; do
    run_case "--tail [${value}]" -- logs 1 --tail "$value"
done

# --- AGENTQ_REMOTE_PLATFORM: PowerShell's switch is case-insensitive, the
# POSIX `case` is not -- a divergence found and fixed on 2026-10-21. ---------
for value in unix windows UNIX Windows UNKNOWN ''; do
    run_case "AGENTQ_REMOTE_PLATFORM=[${value}]" "AGENTQ_REMOTE_PLATFORM=$value" -- status
done

# --- request ids: the leading-character rule and the length bounds ----------
for value in a0123456789012345 .0123456789012345 -0123456789012345 _0123456789012345 \
             abc 'a b' 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'; do
    run_case "request-id [${value}]" -- lookup "$value"
done

# --- task ids: non-negative integer only -----------------------------------
for value in 0 1 007 2147483648 -1 abc ''; do
    run_case "task-id [${value}]" -- logs "$value"
done

# --- non-ASCII command and option words (2026-12-03) -----------------------
# PowerShell's `switch`/`-eq` fold Unicode case: the Kelvin sign U+212A folds to
# `k`, so `loo<U+212A>up` matched "lookup" and `--wor<U+212A>dir` matched
# "--workdir" there while POSIX `case` compares bytes and rejected both -- the
# same argv got two answers, and on the Windows side it was silently executed as
# a documented command.  Built here with printf so the literal never sits in the
# file (smoke/16 scans for host-shaped text; this is a Unicode test vector, not
# an address, but a raw U+212A in the source is unreadable in a diff anyway).
kelvin=$(printf '\342\204\252')
run_case "kelvin command word" -- "loo${kelvin}up"
run_case "kelvin option word" -- submit "--wor${kelvin}dir" /tmp -- true

# --- an EXPLICIT empty --request-id (2026-12-03) ---------------------------
# Both clients generated a fresh id when the flag was given an empty value,
# while the server rejects an empty one: the same argv meant "generate" on the
# client and "invalid" on the server.  Only an ABSENT flag may be generated now.
run_case "explicit empty request-id" -- submit --workdir /tmp --request-id "" -- true
run_case "absent request-id still generates" -- submit --workdir /tmp -- true

# The table must actually be large, or a shrunken loop reads as agreement.
if [ "$cases" -lt 80 ]; then
    printf 'client-differential: only %s case(s) ran (expected at least 80); the table shrank\n' "$cases" >&2
    exit 1
fi

if [ "$failures" -ne 0 ]; then
    printf 'client-differential: %s of %s case(s) disagree\n' "$failures" "$cases" >&2
    exit 1
fi

# Mutation proof, recorded alongside its history.  The FIRST version compared
# exit codes only and had none: five attempts to plant a divergence in the
# PowerShell twin all stayed green (AGENTQ_WAIT_TIMEOUT is guarded in three
# independent places), and a sixth -- relaxing the POSIX --tail validator so it
# accepts a leading zero -- stayed green for a more interesting reason: the
# POSIX client forwarded `--tail 007` to ssh and the stub's empty reply failed
# JSON validation (exit 2), while PowerShell refused locally (exit 2).  SAME
# exit code, OPPOSITE behaviour.  That is why run_case compares a second thing:
# whether ssh was called at all.
#
# With that comparator the same mutation now fails, which is the red proof the
# exit-code-only version could not have:
#
#   --tail [0]   POSIX sent the request to ssh=1, PowerShell=0
#   --tail [00]  ...  --tail [000] ...  --tail [007] ...  4 of 109 disagree
#
printf 'client-differential checks passed: cases=%s twins=agree pwsh=probed mutation-proof=tail-leading-zero\n' "$cases"
