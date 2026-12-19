#!/usr/bin/env bash
# Smoke: the POSIX client's interrupt path -- a signal must stop the operation
# AND clean up, and it must do both on every signal, not just some of them.
#
# What this proves:
#   * an HUP/INT/TERM delivered while the client is inside an SSH call makes it
#     exit 130 (the sshp convention, also used by install-client.sh) rather than
#     run the operation to completion;
#   * every temporary the client allocated is gone afterwards -- asserted
#     against a redirected TMPDIR, so nothing on the developer's own TMPDIR can
#     be credited or blamed;
#   * the askpass wrapper built from AGENTQ_PASSWORD is removed on that path.
#
# Why this check exists (a real defect, not a hypothetical):
#   The client set `trap cleanup_config_snapshot EXIT HUP INT TERM` near the top
#   and later `trap cleanup_client_runtime EXIT`.  The second call rebinds ONLY
#   the EXIT slot, so HUP/INT/TERM kept pointing at cleanup_config_snapshot --
#   whose state had long since been cleared, making it a no-op.  Worse, a bash
#   signal handler that returns does NOT end the shell: it resumes after the
#   interrupted command (verified -- a handler for INT/TERM that only returns
#   leaves execution continuing past the interrupt).  So Ctrl-C during `wait`
#   neither stopped the wait nor ran the runtime cleanup.  If the process were
#   then killed outright, a 0700 askpass wrapper survived in TMPDIR.  Two
#   sibling assets already had the right form all along (sshp, install-client.sh
#   both use `trap 'exit 130' HUP INT TERM`) -- the classic "same mechanism
#   copied in several places, only one hardened".
#
# What this does NOT prove:
#   * anything about a real remote, a real sshd, or the protocol.  The ssh used
#     here is a stub that signals its parent and exits; this check is about the
#     client's own signal and cleanup handling only.
#   * SIGKILL.  That cannot be trapped, so no trap can cover it; the residue
#     assertion below is about catchable signals only.
set -euo pipefail

root=$(unset CDPATH; cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
client="$root/skill/assets/client/unix/agentq"
client=${AGENTQ_SMOKE_CLIENT:-$client}

if [ ! -x "$client" ]; then
    printf '%s\n' 'client-interrupt: FAIL (the POSIX client is missing or not executable)'
    exit 1
fi

work=$(mktemp -d /tmp/agentq-smoke-interrupt.XXXXXX)
work=$(unset CDPATH; cd -- "$work" && pwd -P)
# Keep the client's platform-probe cache inside this run (0.1.11); see 05 for
# the reasoning.
export AGENTQ_PLATFORM_CACHE_DIR="$work/platform-cache"
# and default the cache OFF: these cases exercise probing itself, and a
# warm entry (written by an earlier case for the same test host) would skip
# the probe under test. The dedicated cache case below re-enables it with
# its own fresh directory.
export AGENTQ_PLATFORM_PROBE_CACHE=off
cleanup() { rm -rf -- "$work"; }
# A signal handler that RETURNS lets the interrupted script resume; measured
# 2026-11-22 (Codex review P2) with a trap that printed cleanup and then
# continued into the rest of the fixture.  Use an explicit exit on signals.
trap 'cleanup; exit 130' HUP INT TERM
trap cleanup EXIT

failures=0
cases=0

# The client reads TMPDIR for every temporary it allocates, so pointing it at a
# directory this check owns is what makes "zero residue" a real assertion rather
# than a hope.
client_tmp="$work/tmp"
mkdir -p "$client_tmp"

# A stub ssh that interrupts the client from the inside.  Signalling the PARENT
# is the point: it proves the handler runs while an SSH call is outstanding,
# which is the window where the old trap bound the wrong function.  Signalling
# the client's own process group from outside would not distinguish the two
# shapes -- a child in the foreground process group receives SIGINT too, so the
# signal would reach the client either way and the test would pass even with the
# defect present.
cat > "$work/ssh" <<EOF
#!/bin/sh
# Record that we were reached, then interrupt the client mid-call.
: > "$work/ssh-invoked"
# The signal comes from the caller.  It used to be a hard-coded TERM, which
# made all three "per-signal" cases the same case run three times while the
# summary reported signals=TERM/INT/HUP.
kill -\${SMOKE_SIGNAL:-TERM} "\$(ps -o ppid= -p \$\$ | tr -d ' ')" 2>/dev/null || true
# Give the client a moment to run its handler, then exit normally so the client
# is not left waiting on a live child.
sleep 2
exit 255
EOF
chmod 700 "$work/ssh"

# A background job started by a non-interactive shell has SIGINT IGNORED (POSIX:
# an asynchronous command without job control begins with SIGINT/SIGQUIT
# ignored), and an IGNORED disposition cannot be trapped -- so plain `... &`
# made the INT case structurally untestable: the client survived and the old
# assertion passed for the wrong reason.
#
# The fix is JOB CONTROL, and it is MEASURED before it is relied on: with `set
# -m` around the launch the asynchronous command starts with the DEFAULT
# disposition.  The calibration victim below (six lines, no relation to the
# asset) uses the same trap and the same stub, so "this shell's job control does
# not deliver SIGINT" is reported as an ENVIRONMENT fault instead of being read
# as a client defect -- and instead of being hidden behind a NOT-covered token.
# Measured 2026-11-01 on bash 3.2.57 (macOS) and bash 5.2.21 (ubuntu:24.04):
# with job control the victim dies 130; without it, 9 (it ran to completion).
# (The earlier form needed `perl` to reset SIG_DFL in a wrapper; that made the
# INT arm depend on a tool no shell requires -- ubuntu:24.04 has perl but a slim
# image need not, and a check that gates its own coverage on an unrelated
# interpreter is the false-green shape this repo keeps hunting.)
#
# The notification channel must be silenced: with job control on, bash reports
# "Done"/"Terminated" for a finished job on stderr, and run-tests.sh reports a
# check by the LAST LINE of its output -- a late notice would replace the
# summary line the suite prints and the gates grep.  Turning job control back
# off right after the launch is what keeps bash from printing it at all.

# One run per signal.  All three are asserted separately: a fix that covered only
# INT (the common one) would pass a single-case check and is exactly the shape of
# the defect being guarded.
#
# Calibrate the INT mechanism FIRST (see the comment above): a six-line victim
# with the SAME trap and the SAME stub must die 130 under the same job-control
# launch.  Anything else is an environment fault, and the INT case is then not
# run -- the failure is already counted, so nothing reads green.
cat > "$work/int-victim" <<'EOF'
#!/bin/sh
trap 'exit 130' INT
"$INT_STUB" &
wait $!
exit 9
EOF
chmod 700 "$work/int-victim"
int_calibration=0
( set -m
  SMOKE_SIGNAL=INT INT_STUB="$work/ssh" "$work/int-victim" >/dev/null 2>&1 &
  victim_pid=$!
  set +m
  wait "$victim_pid"
) 2>/dev/null || int_calibration=$?
int_ready=true
if [ "$int_calibration" -ne 130 ]; then
    int_ready=false
    printf 'client-interrupt: this shell does not give a background job the default SIGINT disposition even under job control (calibration victim exited %s, expected 130) -- an ENVIRONMENT fault, so the INT case was not run; the TERM/HUP cases below are unaffected\n' \
        "$int_calibration" >&2
    failures=$((failures + 1))
fi
for signal_name in TERM INT HUP; do
    cases=$((cases + 1))
    # REMOVED, not created: the stub at line 81 is what creates this marker when
    # it is reached, and pre-creating it here made the `reached` assertion below
    # report success even if the client never made an SSH call at all (measured
    # 2026-11-27 -- the file existed before the client was even started).
    rm -f "$work/ssh-invoked"
    before=$(find "$client_tmp" -mindepth 1 | wc -l | tr -d ' ')

    if [ "$signal_name" = INT ] && [ "$int_ready" = false ]; then
        continue
    fi

    status=0
    # Job control only where it is needed (the INT case) and only for as long as
    # the launch takes: the child keeps the default dispositions, and turning it
    # back off before the job finishes means bash never gets to print a job
    # notice.  `set -m` in a non-interactive shell is the whole mechanism -- no
    # helper process, so the pid below is still the client's own.
    [ "$signal_name" = INT ] && set -m
    env -u AGENTQ_ASKPASS -u AGENTQ_PASSWORD_PROMPT \
        SMOKE_SIGNAL="$signal_name" \
        TMPDIR="$client_tmp" \
        AGENTQ_SSH="$work/ssh" \
        AGENTQ_HOST=127.0.0.1 \
        AGENTQ_REMOTE_PLATFORM=unix \
        AGENTQ_CONFIG="$work/absent-config" \
        AGENTQ_PASSWORD='agentq-smoke-interrupt-secret' \
        "$client" status >"$work/out.$signal_name" 2>"$work/err.$signal_name" &
    client_pid=$!
    [ "$signal_name" = INT ] && set +m

    # Wait for the stub to prove the client reached an SSH call, then let the
    # signal land.  Bounded so a client that never calls ssh fails instead of
    # hanging the suite.
    reached=0
    for _ in $(seq 1 100); do
        if [ -f "$work/ssh-invoked" ]; then
            reached=1
            break
        fi
        kill -0 "$client_pid" 2>/dev/null || break
        sleep 0.1
    done

    if [ "$reached" -ne 1 ]; then
        printf 'client-interrupt: %s never reached an SSH call, so the signal path was not exercised\n' \
            "$signal_name" >&2
        wait "$client_pid" 2>/dev/null || true
        failures=$((failures + 1))
        continue
    fi

    wait "$client_pid" 2>/dev/null || status=$?

    if [ "$status" -ne 130 ]; then
        printf 'client-interrupt: SIG%s did not stop the client (exit %s, expected 130): %s\n' \
            "$signal_name" "$status" "$(tr '\n' '|' < "$work/err.$signal_name")" >&2
        failures=$((failures + 1))
    fi

    # A doubled cleanup must not ACCUSE itself.  The signal trap runs the
    # cleanup and the EXIT trap runs it again, so the second pass sees paths
    # whose client temp DIRECTORY the first pass already removed -- and the
    # safety predicate (it requires a safe parent) used to refuse those
    # loudly: three "refusing to remove an unsafe ..." lines on every
    # interrupted shutdown, with nothing actually left behind (measured
    # 2026-12-08, rc=130).  The removal helpers now read "absent" as "nothing
    # to do"; a path that EXISTS and is unsafe still refuses -- 05 pins that
    # direction, this one pins the other.
    if grep -q 'refusing to remove an unsafe' "$work/err.$signal_name"; then
        printf 'client-interrupt: SIG%s made cleanup accuse paths it had already removed: %s\n' \
            "$signal_name" "$(tr '\n' '|' < "$work/err.$signal_name")" >&2
        failures=$((failures + 1))
    fi

    # Zero residue, counted in the redirected TMPDIR.  The askpass wrapper is the
    # one that matters most -- it is the file whose loss would leave a handle on
    # the password -- but the count covers every temporary the client allocated.
    after=$(find "$client_tmp" -mindepth 1 | wc -l | tr -d ' ')
    if [ "$after" -ne "$before" ]; then
        printf 'client-interrupt: SIG%s left %s file(s) behind in TMPDIR: %s\n' \
            "$signal_name" "$((after - before))" \
            "$(find "$client_tmp" -mindepth 1 -exec basename {} \; | tr '\n' ' ')" >&2
        failures=$((failures + 1))
    fi
done

# --- the backgrounded wait ssh must be stopped, not orphaned ---------------
# `wait --timeout` is the one path that runs ssh in the BACKGROUND.  A signal
# handler that only exits leaves that child alive: the client returns 130 while
# the remote `wait` keeps holding the server operation lock until its own
# budget elapses.  The stub records its own pid (and `exec`s the sleep, so the
# recorded pid IS the process the client spawned), which makes "the child is
# gone" a direct assertion rather than an inference from timing.
cases=$((cases + 1))
cat > "$work/ssh-hang" <<EOF
#!/bin/sh
: > "$work/ssh-hang-invoked"
printf '%s\n' "\$\$" > "$work/ssh-hang-pid"
exec sleep 30
EOF
chmod 700 "$work/ssh-hang"
rm -f "$work/ssh-hang-invoked" "$work/ssh-hang-pid"
hang_status=0
env -u AGENTQ_ASKPASS -u AGENTQ_PASSWORD_PROMPT \
    TMPDIR="$client_tmp" \
    AGENTQ_SSH="$work/ssh-hang" \
    AGENTQ_HOST=127.0.0.1 \
    AGENTQ_REMOTE_PLATFORM=unix \
    AGENTQ_CONFIG="$work/absent-config" \
    "$client" wait 1 --timeout 300 >"$work/hang-out" 2>"$work/hang-err" &
hang_client_pid=$!
hang_reached=0
for _ in $(seq 1 100); do
    if [ -f "$work/ssh-hang-invoked" ]; then
        hang_reached=1
        break
    fi
    kill -0 "$hang_client_pid" 2>/dev/null || break
    sleep 0.1
done
if [ "$hang_reached" -ne 1 ]; then
    printf '%s\n' 'client-interrupt: wait --timeout never reached its background SSH call, so the orphan window was not exercised' >&2
    kill "$hang_client_pid" 2>/dev/null || true
    wait "$hang_client_pid" 2>/dev/null || true
    failures=$((failures + 1))
else
    kill -TERM "$hang_client_pid" 2>/dev/null || true
    hang_term_start=$(date +%s)
    wait "$hang_client_pid" 2>/dev/null || hang_status=$?
    # The signal has to be acted on NOW, not when the child finishes.  Without
    # this bound the case proved only "eventually 130 and no orphan": the stub
    # sleeps 30s, so a client that waits for ssh to return before running its
    # trap passes every assertion here -- and that is exactly the defect the
    # sibling foreground case was written for (measured there: 31s to react).
    hang_term_elapsed=$(( $(date +%s) - hang_term_start ))
    if [ "$hang_term_elapsed" -gt 5 ]; then
        printf 'client-interrupt: SIGTERM during wait --timeout took %ss to act on; the remote wait may hold the operation lock that whole time\n' \
            "$hang_term_elapsed" >&2
        failures=$((failures + 1))
    fi
    if [ "$hang_status" -ne 130 ]; then
        printf 'client-interrupt: SIGTERM during wait --timeout exited %s, expected 130\n' "$hang_status" >&2
        failures=$((failures + 1))
    fi
    hang_ssh_pid=$(cat "$work/ssh-hang-pid" 2>/dev/null || true)
    if [ -z "$hang_ssh_pid" ]; then
        printf '%s\n' 'client-interrupt: the background wait stub did not record its pid; the orphan assertion cannot run' >&2
        failures=$((failures + 1))
    else
        # A kill is delivered immediately; the loop only absorbs scheduler lag.
        # 3s is far below the stub's own 30s, so a surviving child means the
        # client left it behind, not that the poll was impatient.
        hang_alive=1
        for _ in $(seq 1 30); do
            if ! kill -0 "$hang_ssh_pid" 2>/dev/null; then
                hang_alive=0
                break
            fi
            sleep 0.1
        done
        if [ "$hang_alive" -eq 1 ]; then
            printf 'client-interrupt: the backgrounded wait ssh (pid %s) survived the client exit; the remote wait keeps holding the operation lock\n' "$hang_ssh_pid" >&2
            kill "$hang_ssh_pid" 2>/dev/null || true
            failures=$((failures + 1))
        fi
    fi
fi

# --- an in-flight FOREGROUND ssh must be stopped too -----------------------
# The wait-with-timeout case above covers the one path that backgrounds ssh.
# Every other operation (`status`, `lookup`, `logs`, `submit`, `cancel`,
# `remove`, the submit recovery) runs ssh in the FOREGROUND under
# run_ssh_logged.  A foreground child is the blind spot of a signal trap: the
# shell's signal handler runs only AFTER the current command returns, so a trap
# that does not kill the child leaves the client deaf to SIGTERM for as long as
# ssh takes -- up to ConnectTimeout plus ServerAliveInterval x CountMax, i.e.
# ~3 minutes on a dead-but-not-refused peer.  Measured 2026-11-19 on this
# client with a stub that `exec`s `sleep 20`: `kill -TERM` after the SSH call
# was reached produced exit 130 only after 21s, and the stub had already
# finished on its own -- "the child is gone" was true for the wrong reason, so
# the pid assertion below has to be paired with a deadline on the CLIENT.
#
# The stub must not be a bare `exec sleep` either: a background job's stdin is
# /dev/null in a non-interactive shell (measured on bash and dash), so the
# client has to duplicate the caller's fd 0 into the child to keep a consumable
# stdin.  That is asserted by comparing what a stub can read against a payload
# written for it -- see the `status` case's stdin arm below.
cases=$((cases + 1))
cat > "$work/ssh-foreground" <<EOF
#!/bin/sh
: > "$work/ssh-foreground-invoked"
printf '%s\n' "\$\$" > "$work/ssh-foreground-pid"
exec 3<&0
exec sleep 30
EOF
chmod 700 "$work/ssh-foreground"
rm -f "$work/ssh-foreground-invoked" "$work/ssh-foreground-pid"
fg_status=0
fg_started=$(date +%s)
env -u AGENTQ_ASKPASS -u AGENTQ_PASSWORD_PROMPT \
    TMPDIR="$client_tmp" \
    AGENTQ_SSH="$work/ssh-foreground" \
    AGENTQ_HOST=127.0.0.1 \
    AGENTQ_REMOTE_PLATFORM=unix \
    AGENTQ_CONFIG="$work/absent-config" \
    "$client" status >"$work/fg-out" 2>"$work/fg-err" &
fg_client_pid=$!
fg_reached=0
for _ in $(seq 1 100); do
    if [ -f "$work/ssh-foreground-invoked" ]; then
        fg_reached=1
        break
    fi
    kill -0 "$fg_client_pid" 2>/dev/null || break
    sleep 0.1
done
if [ "$fg_reached" -ne 1 ]; then
    printf '%s\n' 'client-interrupt: status never reached its foreground SSH call, so the in-flight window was not exercised' >&2
    kill "$fg_client_pid" 2>/dev/null || true
    wait "$fg_client_pid" 2>/dev/null || true
    failures=$((failures + 1))
else
    kill -TERM "$fg_client_pid" 2>/dev/null || true
    wait "$fg_client_pid" 2>/dev/null || fg_status=$?
    fg_elapsed=$(($(date +%s) - fg_started))
    if [ "$fg_status" -ne 130 ]; then
        printf 'client-interrupt: SIGTERM during a foreground SSH call exited %s, expected 130\n' "$fg_status" >&2
        failures=$((failures + 1))
    fi
    # The deadline is the assertion the pid check cannot make on its own: the
    # stub lives 30s, so a client that only reaps after the child finishes
    # reports 130 and a dead child while still being deaf to the signal.
    if [ "$fg_elapsed" -ge 10 ]; then
        printf 'client-interrupt: SIGTERM during a foreground SSH call was not acted on until %ss in (the stub sleeps 30s); the signal handler runs only after the foreground child returns, so the client stays deaf to interrupts for the whole SSH call\n' \
            "$fg_elapsed" >&2
        failures=$((failures + 1))
    fi
    fg_ssh_pid=$(cat "$work/ssh-foreground-pid" 2>/dev/null || true)
    if [ -z "$fg_ssh_pid" ]; then
        printf '%s\n' 'client-interrupt: the foreground stub did not record its pid; the child assertion cannot run' >&2
        failures=$((failures + 1))
    else
        fg_alive=1
        for _ in $(seq 1 30); do
            if ! kill -0 "$fg_ssh_pid" 2>/dev/null; then
                fg_alive=0
                break
            fi
            sleep 0.1
        done
        if [ "$fg_alive" -eq 1 ]; then
            printf 'client-interrupt: the in-flight foreground ssh (pid %s) survived the client exit; the remote command keeps running unattended\n' \
                "$fg_ssh_pid" >&2
            kill "$fg_ssh_pid" 2>/dev/null || true
            failures=$((failures + 1))
        fi
    fi
fi

# A control case with no signal at all.  Without it, a client that simply always
# exited 130 -- or that never allocated a temporary in the first place -- would
# satisfy every case above while being broken in the ordinary path.  This is the
# same "both directions" discipline smoke/05 and smoke/17 use.
cases=$((cases + 1))
: > "$work/ssh-invoked"
cat > "$work/ssh-quiet" <<EOF
#!/bin/sh
exit 255
EOF
chmod 700 "$work/ssh-quiet"
control_status=0
env -u AGENTQ_ASKPASS -u AGENTQ_PASSWORD_PROMPT \
    TMPDIR="$client_tmp" \
    AGENTQ_SSH="$work/ssh-quiet" \
    AGENTQ_HOST=127.0.0.1 \
    AGENTQ_REMOTE_PLATFORM=unix \
    AGENTQ_CONFIG="$work/absent-config" \
    AGENTQ_PASSWORD='agentq-smoke-interrupt-secret' \
    "$client" status >/dev/null 2>&1 || control_status=$?
if [ "$control_status" -eq 130 ]; then
    printf '%s\n' 'client-interrupt: an unsignalled run exited 130; the signal cases prove nothing' >&2
    failures=$((failures + 1))
fi

# --- the foreground ssh must still carry the caller's stdin ---------------
# run_ssh_logged now backgrounds its ssh so the signal trap can reach it, and a
# background job in a non-interactive shell starts with stdin on /dev/null.
# Several launcher and probe flows feed their payload on stdin, so this
# regression would silently empty them.  The Windows target is used below
# because its protocol probe gives the stub something to read without the
# remote command needing to echo anything.
cat > "$work/ssh-stdin" <<EOF
#!/bin/sh
cat > "$work/stdin-received"
exit 0
EOF
chmod 700 "$work/ssh-stdin"
cases=$((cases + 1))
stdin_payload='agentq-stdin-payload-goes-through'
printf '%s' "$stdin_payload" |
    env -u AGENTQ_ASKPASS -u AGENTQ_PASSWORD_PROMPT \
        TMPDIR="$client_tmp" \
        AGENTQ_SSH="$work/ssh-stdin" \
        AGENTQ_HOST=127.0.0.1 \
        AGENTQ_REMOTE_PLATFORM=unix \
        AGENTQ_CONFIG="$work/absent-config" \
        "$client" status >/dev/null 2>"$work/stdin-err" || true
# The exit code is deliberately NOT asserted here: the stub prints nothing, so
# `status` refuses the empty output with 2, and that refusal is the ordinary
# contract rather than a property of the stdin channel.  What this case pins is
# the bytes the stub managed to READ.
if [ ! -s "$work/stdin-received" ]; then
    printf '%s\n' 'client-interrupt: the backgrounded ssh received no stdin; the interrupt fix emptied the caller stdin channel' >&2
    failures=$((failures + 1))
elif [ "$(cat "$work/stdin-received")" != "$stdin_payload" ]; then
    printf 'client-interrupt: the backgrounded ssh received [%s], not the caller stdin [%s]\n' \
        "$(cat "$work/stdin-received")" "$stdin_payload" >&2
    failures=$((failures + 1))
fi

# Static lock on the two trap shapes the behavioural cases above cannot reach.
# The signal cases exercise the ssh-call window; two other windows are real but
# not schedulable here, so they are pinned structurally.
cases=$((cases + 1))
# (1) The EARLY window (config validation) must also exit on a signal.  A
#     handler that merely cleans and returns lets the shell resume past the
#     interrupt.  Before 2026-10-12 this was `trap cleanup_config_snapshot EXIT
#     HUP INT TERM`; it must now be a `; exit 130` form.  The `|| true` is the
#     same requirement as (2): `cleanup_config_snapshot` returns non-zero when
#     any rm/rmdir fails or a snapshot file remains, and under `set -e` a bare
#     `cleanup_config_snapshot; exit 130` would exit with the CLEANUP code
#     instead of 130 -- turning "interrupted" into "failed".  Measured
#     2026-10-12: with the function returning 3, `dash`/`/bin/sh` exit 3, not
#     130.  The 0.1.5 fix corrected the bound function but left this window
#     without `|| true`; this lock now pins the hardened form in BOTH traps.
if ! grep -q "trap 'cleanup_config_snapshot || true; exit 130' HUP INT TERM" "$client"; then
    printf '%s\n' 'client-interrupt: the early (config-window) signal trap does not exit 130 authoritatively; a handler that returns resumes the script, and a failing cleanup swallows the 130' >&2
    failures=$((failures + 1))
fi
# (2) The main signal trap must not let a failing cleanup swallow `exit 130`.
#     `cleanup_client_runtime` returns non-zero when any step fails, and under
#     `set -e` a bare `cleanup_client_runtime; exit 130` would exit with the
#     cleanup code instead.  `|| true` keeps 130 authoritative.
cases=$((cases + 1))
if ! grep -q "trap 'cleanup_client_runtime || true; exit 130' HUP INT TERM" "$client"; then
    printf '%s\n' 'client-interrupt: the main signal trap can be short-circuited by a failing cleanup before exit 130' >&2
    failures=$((failures + 1))
fi
# (3) The two EXIT traps must carry `|| true` too.  2026-10-13 found this family
#     still bare on the EXIT slot in THREE assets (this client's early and main
#     traps, and the server's), and the server case was reproduced on a real
#     server: with a lock directory made unremovable, every protocol code
#     (`wait`'s 5, `fail`'s 2 with its reason line, even a success 0) came out
#     as 1.  The signal slots were hardened in 0.1.5/0.1.6 and this one was
#     missed -- the same mechanism, one slot over.  Measured on bash and dash:
#     `set -e; f(){ return 3; }; trap f EXIT; exit 5` exits 3, and with
#     `|| true` exits 5.
cases=$((cases + 1))
if ! grep -q "^trap 'cleanup_config_snapshot || true' EXIT$" "$client"; then
    printf '%s\n' 'client-interrupt: the early EXIT trap is not `|| true`-guarded; a failing snapshot cleanup replaces the client exit code (measured 2026-10-13)' >&2
    failures=$((failures + 1))
fi
cases=$((cases + 1))
if ! grep -q "^trap 'cleanup_client_runtime || true' EXIT$" "$client"; then
    printf '%s\n' 'client-interrupt: the main EXIT trap is not `|| true`-guarded; a failing runtime cleanup replaces the client exit code (measured 2026-10-13)' >&2
    failures=$((failures + 1))
fi

# --- the sshp PROBE must be interruptible too ------------------------------
# The probe used to run inside `probe_output=$(probe_remote_unix ...)`.  A
# command substitution is a subshell, and bash 3.2 defers the PARENT's trap
# until it returns, so `kill -TERM <client pid>` -- what a supervisor does --
# was not acted on until the probe finished: measured 2026-12-06, a stub that
# sleeps 30 gave 130 after 31s.  The probe is now a background job of the main
# shell and `wait` is interruptible, so the same signal lands at once.  This
# case pins the LATENCY, not just the code: 5s is far below the stub's 30s.
cases=$((cases + 1))
sshp_client="$root/skill/assets/client/unix/sshp"
cat > "$work/ssh-probe-hang" <<EOF
#!/bin/sh
if [ "\$1" = "-V" ]; then
    printf 'OpenSSH_9.9p2 stub\n'
    exit 0
fi
: > "$work/ssh-probe-invoked"
printf '%s\n' "\$\$" > "$work/ssh-probe-pid"
exec sleep 30
EOF
chmod 700 "$work/ssh-probe-hang"
rm -f "$work/ssh-probe-invoked" "$work/ssh-probe-pid"
probe_term_status=0
TMPDIR="$client_tmp" SSHP_SSH="$work/ssh-probe-hang" HOME="$work/home" \
    /bin/sh "$sshp_client" smoke-host >"$work/probe-out" 2>"$work/probe-err" &
probe_client_pid=$!
probe_reached=0
for _ in $(seq 1 100); do
    if [ -f "$work/ssh-probe-invoked" ]; then
        probe_reached=1
        break
    fi
    kill -0 "$probe_client_pid" 2>/dev/null || break
    sleep 0.1
done
if [ "$probe_reached" -ne 1 ]; then
    printf '%s\n' 'client-interrupt: the sshp probe never reached its ssh call' >&2
    kill "$probe_client_pid" 2>/dev/null || true
    wait "$probe_client_pid" 2>/dev/null || true
    failures=$((failures + 1))
else
    probe_term_started=$(date +%s)
    kill -TERM "$probe_client_pid" 2>/dev/null || true
    wait "$probe_client_pid" 2>/dev/null || probe_term_status=$?
    probe_term_elapsed=$(( $(date +%s) - probe_term_started ))
    if [ "$probe_term_status" -ne 130 ]; then
        printf 'client-interrupt: SIGTERM during the sshp probe exited %s, expected 130\n' \
            "$probe_term_status" >&2
        failures=$((failures + 1))
    fi
    if [ "$probe_term_elapsed" -gt 5 ]; then
        printf 'client-interrupt: SIGTERM during the sshp probe took %ss to act on; the probe is back inside an uninterruptible command substitution\n' \
            "$probe_term_elapsed" >&2
        failures=$((failures + 1))
    fi
    probe_ssh_pid=$(cat "$work/ssh-probe-pid" 2>/dev/null || true)
    # An unreadable pid file must not silently cancel the orphan assertion: the
    # other two cases in this file count it as a failure (hang_ssh_pid above),
    # and this one is the only place the shape differed (measured 2026-12-19 --
    # dropping the stub's pid write removed the assertion with the check green).
    if [ -z "$probe_ssh_pid" ]; then
        printf '%s\n' 'client-interrupt: the sshp probe stub did not record its pid; the orphan assertion cannot run' >&2
        failures=$((failures + 1))
    fi
    if [ -n "$probe_ssh_pid" ] && kill -0 "$probe_ssh_pid" 2>/dev/null; then
        sleep 0.3
        if kill -0 "$probe_ssh_pid" 2>/dev/null; then
            printf 'client-interrupt: the probe ssh (pid %s) survived the client exit\n' \
                "$probe_ssh_pid" >&2
            kill "$probe_ssh_pid" 2>/dev/null || true
            failures=$((failures + 1))
        fi
    fi
fi

if [ "$failures" -ne 0 ]; then
    printf 'client-interrupt: %s failure(s)\n' "$failures" >&2
    exit 1
fi
printf 'client-interrupt checks passed: cases=%s signals=TERM/INT/HUP exit=130 residue=none control=not-130 trap-shapes=pinned\n' "$cases"
