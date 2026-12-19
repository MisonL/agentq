#!/usr/bin/env bash
# Smoke: every remote command line a client builds must fit inside the SMALLEST
# remote command-line limit we have measured on a real Windows host.
#
# Why this exists.  Windows sshd runs the client's command as
# `<DefaultShell> <DefaultShellCommandOption> "<command>"`, and DefaultShell can
# be cmd.exe, powershell.exe or Git Bash -- three different parsers with three
# different limits.  Measured by character-wise bisection on a real host
# (2026-09-22):
#
#     Git Bash  (bash -lc "<cmd>")              8,176
#     cmd.exe   (cmd /c "<cmd>")                8,155
#     powershell (-c/-Command "<cmd>")          8,125   <-- the smallest
#
# Exceeding the limit does not fail loudly.  The command line is TRUNCATED; for
# an -EncodedCommand payload that cuts the base64 mid-stream, PowerShell reports
# a parse error ("TerminatorExpectedAtEndOfString"), and the client reports a
# protocol-probe failure -- every command on that host stops working, and the
# message points at the remote deployment rather than at the client's own
# command length.
#
# This is not hypothetical.  The Windows protocol probe grew from 491 to 3,216
# script characters when reparse-point validation was added, putting its command
# line at 8,658 -- over ALL THREE limits.  Nothing in the suite noticed, because
# every other check either parses the file or runs it on macOS.  Length is a
# purely static quantity, so it can be asserted here without any remote host.
#
# WHAT THIS DOES NOT COVER: whether the command actually runs, whether the
# chosen limit is right for a host we have not measured, or the exit-code
# behaviour of each DefaultShell (see docs/PLAN.md A5b -- an outer PowerShell flattens
# non-zero exit codes to 1, which this check cannot see).
set -euo pipefail

root=$(unset CDPATH; cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)

# python3 is a real dependency of this check: the extraction / parsing steps
# below are Python.  Probe that it RUNS, not that a name resolves -- measured
# 2026-10-20 on a zh-CN Windows 10, where `python3` is the Microsoft Store
# alias: the check died at its first Python step with exit 49 and ZERO output,
# which run-tests.sh can only report as a bare FAIL with no cause.  Same rule as
# the pwsh usability probes: an interpreter that cannot execute is an
# ENVIRONMENT fault, say so and do not claim the contract ran.
python3_probe_status=0
python3 -c 'import sys' >/dev/null 2>&1 || python3_probe_status=$?
if [ "$python3_probe_status" -ne 0 ]; then
    printf '%s\n' 'remote-command-length NOT run: the python3 on PATH cannot execute (a Microsoft Store alias cannot run scripts).' >&2
    printf '%s\n' 'Install a real Python 3 and put it on PATH, then re-run.' >&2
    exit 1
fi
posix_client="$root/skill/assets/client/unix/agentq"
windows_client="$root/skill/assets/client/windows/agentq.ps1"
sshp_client="$root/skill/assets/client/windows/sshp.ps1"

# The smallest measured limit, with a deliberate margin: a command that only
# just fits is one small edit away from not fitting.
smallest_measured_limit=8125
safety_margin=256
budget=$((smallest_measured_limit - safety_margin))
# The shortest thing any of these sites can legitimately be (a bare
# `powershell.exe` plus a flag) -- anything below this means the extractor
# found no command line at all.
min_plausible=32

# The exact prefix both clients prepend to the base64 payload.  Its length is
# part of the command line, so it is measured rather than assumed.
prefix='powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand '

failures=0
sites=0

# command_line_length <script-text>
# Encodes exactly as the clients do: UTF-16LE, then base64, then the prefix.
# Reads the script from stdin so multi-line scripts need no quoting games.
command_line_length() {
    local encoded
    encoded=$(iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\n') || return 1
    printf '%s' "$(( ${#prefix} + ${#encoded} ))"
}

# extract_between <file> <start-marker> <end-marker>
# Prints the text strictly between the two markers, exclusive.
# extract_function <file> <"name() {"> -> the whole function, marker line through
# the closing `}` at column 0.  extract_between above stops at the FIRST `}`,
# which is right for a one-expression constant but wrong for a shell function:
# the Windows protocol probe carries a PowerShell script full of braces, so
# extract_between returned only its first two lines and the routing assertions
# below would have reported a false red (measured 2026-12-19).
extract_function() {
    awk -v marker="$2" '
        $0 == marker { in_fn = 1 }
        in_fn { print }
        in_fn && $0 == "}" { exit }
    ' "$1"
}

# extract_ps_function <ps1> <"function Name {"> -> the whole function.
# The column-0 `}` rule fails for PowerShell too: these functions embed
# here-strings (@' ... '@) whose contents include braces at column 0
# (Get-WindowsAgentQProtocolProbeCommand has `}` on its own line at 3201,
# measured 2026-12-19), so the extraction stopped 8 lines in and the routing
# assertion reported a false red.  This tracks here-string regions and brace
# depth instead.
extract_ps_function() {
    python3 - "$1" "$2" <<'PYEOFPS'
import io, sys
path, marker = sys.argv[1], sys.argv[2]
lines = io.open(path, encoding="utf-8").read().splitlines()
start = None
for i, line in enumerate(lines):
    if line.strip() == marker.strip():
        start = i
        break
if start is None:
    sys.exit(0)
depth = 0
in_here = None
out = []
for line in lines[start:]:
    out.append(line)
    if in_here is not None:
        if line.startswith(in_here):
            in_here = None
        continue
    stripped = line.rstrip()
    if stripped.endswith("@'") or stripped.endswith('@"'):
        in_here = "'@" if stripped.endswith("@'") else '"@'
        continue
    depth += line.count("{") - line.count("}")
    if depth <= 0 and len(out) > 1:
        break
sys.stdout.write("\n".join(out) + "\n")
PYEOFPS
}

# body_contains <text> <needle> -- literal substring test.  NOT `printf | grep -q`:
# smoke/01's repo_pipes rule rejects that shape (pipefail + quiet grep => SIGPIPE
# on the writer => a FOUND match reads as absent), and this file is subject to it.
body_contains() {
    case "$1" in
        *"$2"*) return 0 ;;
        *) return 1 ;;
    esac
}

extract_between() {
    python3 - "$1" "$2" "$3" <<'PY'
import io, sys
path, start_marker, end_marker = sys.argv[1], sys.argv[2], sys.argv[3]
src = io.open(path, encoding='utf-8').read()
i = src.find(start_marker)
if i < 0:
    sys.exit("start marker not found: %s" % start_marker)
j = src.find(end_marker, i + len(start_marker))
if j < 0:
    sys.exit("end marker not found: %s" % end_marker)
sys.stdout.write(src[i + len(start_marker):j])
PY
}

# check_site <label> <length>
check_site() {
    local label=$1 length=$2
    local verdict
    sites=$((sites + 1))
    # A zero length is not a short command line -- it is an extraction that
    # matched nothing, and reporting it as "ok" is the false-green this file has
    # already been bitten by twice (the site-2 marker that matched a variable
    # name and reported a meaningless 150).  Every real site is at least a
    # program name, so require a floor rather than trusting `<= budget`.
    if [ "$length" -lt "$min_plausible" ]; then
        printf '%s\n' "FAIL $label: measured $length chars, below the $min_plausible floor -- the extraction matched nothing" >&2
        failures=$((failures + 1))
        return
    fi
    if [ "$length" -le "$budget" ]; then
        verdict='ok'
    else
        verdict='OVER'
        failures=$((failures + 1))
    fi
    printf '%-46s %6s chars  (budget %s)  %s\n' "$label" "$length" "$budget" "$verdict"
}

# 1. POSIX client: the Windows protocol probe.
#
# What matters is the COMMAND LINE the client sends, not the size of the script
# it carries.  A probe that ships its body on stdin has a small constant command
# line no matter how large the script grows -- which is exactly the property the
# fix introduced, so measuring the script would report the fix as still broken.
# The probe's command line is whatever `windows_probe_command_line` prints.
probe_cmdline=$(extract_between "$posix_client" 'windows_probe_command_line() {' '}' |
    grep -o 'powershell\.exe[^"]*')
check_site 'POSIX client: Windows protocol probe' "$(printf '%s' "$probe_cmdline" | wc -c | tr -d '[:space:]')"

# The script body must NOT be on that command line.  If a future edit goes back
# to -EncodedCommand, site 1 above stays short only by accident of the extraction
# and this assertion is what catches it.
if grep -q -- '-EncodedCommand' <<< "$probe_cmdline"; then
    printf 'POSIX client: Windows protocol probe puts the script on the command line (-EncodedCommand)\n' >&2
    failures=$((failures + 1))
fi
if grep -q -- '-Command -' <<< "$probe_cmdline"; then
    :
else
    printf 'POSIX client: Windows protocol probe does not read its script from stdin (-Command -)\n' >&2
    failures=$((failures + 1))
fi

# 2. POSIX client: the Windows platform probe.
#
# It does not inline a command line -- it calls the two helpers, so the thing to
# assert is that it ROUTES through them.  Checking only the shared constant
# (which site 1 already measures) would let the platform probe regress to
# -EncodedCommand while every length stayed green.
platform_probe_body=$(extract_between "$posix_client" 'windows_probe_command() {' '}')
if grep -q 'make_windows_probe_script_file' <<< "$platform_probe_body"; then
    :
else
    printf 'POSIX client: Windows platform probe does not build a stdin script file\n' >&2
    failures=$((failures + 1))
fi
if grep -q 'windows_probe_command_line' <<< "$platform_probe_body"; then
    :
else
    printf 'POSIX client: Windows platform probe does not use the shared command line\n' >&2
    failures=$((failures + 1))
fi
if grep -q -- '-EncodedCommand' <<< "$platform_probe_body"; then
    printf 'POSIX client: Windows platform probe puts the script on the command line (-EncodedCommand)\n' >&2
    failures=$((failures + 1))
fi
# 2b. POSIX client: the WINDOWS AGENTQ PROTOCOL probe.
#
# This is the site the whole file was written for, and it was MISSING: the
# protocol probe is the command whose line measured 8,658 characters before the
# fix, yet site 2 only routed the PLATFORM probe through the helpers.  Site 1
# measures the shared constant itself, so an edit that put `-EncodedCommand`
# back into THIS function -- leaving the constant untouched -- kept every length
# green (measured on a mutated copy: all sites reported ok).  The fix and the
# regression live in the caller, so the caller is what must be asserted.
protocol_probe_body=$(extract_function "$posix_client" 'windows_agentq_protocol_probe_command() {')
if [ -z "$protocol_probe_body" ]; then
    printf '%s\n' 'POSIX client: windows_agentq_protocol_probe_command could not be extracted -- the routing assertions below would test nothing' >&2
    failures=$((failures + 1))
fi
for routing_marker in make_windows_probe_script_file windows_probe_command_line; do
    if ! body_contains "$protocol_probe_body" "$routing_marker"; then
        printf 'POSIX client: the Windows protocol probe no longer routes through %s\n' "$routing_marker" >&2
        failures=$((failures + 1))
    fi
done
if body_contains "$protocol_probe_body" '-EncodedCommand'; then
    printf '%s\n' 'POSIX client: the Windows protocol probe puts the script on the command line (-EncodedCommand)' >&2
    failures=$((failures + 1))
fi
# Calibration: the marker list must be able to go red.  A body without the
# routing call has to fail the loop above, and the real body must pass it.
if body_contains "windows_probe_prepared_command_line='powershell.exe -EncodedCommand x'" 'make_windows_probe_script_file'; then
    printf '%s\n' 'remote-command-length: the routing calibration is broken (a body with no helper call matched)' >&2
    failures=$((failures + 1))
fi
if ! body_contains 'make_windows_probe_script_file x' 'make_windows_probe_script_file'; then
    printf '%s\n' 'remote-command-length: the routing calibration rejects a body that calls the helper' >&2
    failures=$((failures + 1))
fi

# Both probes share one command line, so it is measured once (site 1) rather than
# counted twice; report it here so the four-site layout stays legible.  The
# verdict is recomputed rather than printed as a hard-coded ok -- the first
# version printed ok here even after site 1 reported OVER (cosmetic, but a
# reader scanning the table saw a contradiction).
if [ "${#probe_cmdline}" -gt "$budget" ]; then
    probe_cmdline_verdict='OVER'
else
    probe_cmdline_verdict='ok'
fi
# NOT counted as a site: nothing is measured here that site 1 did not measure.
# The first version both counted it and could print `ok` after site 1 said OVER,
# which inflated sites and contradicted itself.
printf '%-46s %6s chars  (budget %s)  %s\n' \
    'POSIX client: Windows platform probe' "${#probe_cmdline}" "$budget" "$probe_cmdline_verdict"

# 3. POSIX client: the launcher wrapper that carries a real submit's arguments.
launcher_script=$(extract_between "$posix_client" "windows_launcher_wrapper='" "'"$'\n')
check_site 'POSIX client: launcher argument wrapper' \
    "$(printf '%s' "$launcher_script" | command_line_length)"

# 4. Windows client: the Windows protocol probe.
#
# Same rule as site 1 -- what matters is the command line, which the client now
# takes from a single constant.  Measure that constant and assert it neither
# carries the script (-EncodedCommand) nor forgets the stdin form (-Command -).
win_probe_cmdline=$(python3 - "$windows_client" <<'PYEOF3'
import io, re, sys
src = io.open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'\$script:WindowsProbeCommandLine\s*=\s*"([^"]*)"', src)
sys.stdout.write(m.group(1) if m else "")
PYEOF3
)
check_site 'Windows client: Windows protocol probe' \
    "$(printf '%s' "$win_probe_cmdline" | wc -c | tr -d '[:space:]')"
if grep -q -- '-EncodedCommand' <<< "$win_probe_cmdline"; then
    printf 'Windows client: Windows protocol probe puts the script on the command line (-EncodedCommand)\n' >&2
    failures=$((failures + 1))
fi
if grep -q -- '-Command -' <<< "$win_probe_cmdline"; then
    :
else
    printf 'Windows client: Windows protocol probe does not read its script from stdin (-Command -)\n' >&2
    failures=$((failures + 1))
fi

# 4b. Windows client: the same routing assertion on the twin.
#
# The POSIX half proved that a site can exist for the CONSTANT while the
# CALLER regresses; the Windows client has the identical shape (one constant,
# two probe builders), so the same hole was open there.  Asserting only one side
# is this repo's recurring mistake -- two implementations of one contract, and a
# rule written for one of them.
win_protocol_body=$(extract_ps_function "$windows_client" 'function Get-WindowsAgentQProtocolProbeCommand {')
if [ -z "$win_protocol_body" ]; then
    printf '%s\n' 'Windows client: Get-WindowsAgentQProtocolProbeCommand could not be extracted' >&2
    failures=$((failures + 1))
fi
if ! body_contains "$win_protocol_body" '$script:WindowsProbeCommandLine'; then
    printf '%s\n' 'Windows client: the Windows protocol probe no longer uses the shared command line' >&2
    failures=$((failures + 1))
fi
if body_contains "$win_protocol_body" '-EncodedCommand'; then
    printf '%s\n' 'Windows client: the Windows protocol probe puts the script on the command line (-EncodedCommand)' >&2
    failures=$((failures + 1))
fi
# The twin's PLATFORM probe builder is a separate function that must route the
# same way (symmetry with site 2; measured 2026-12-19: replacing its Command with
# an inline string left every site green).
win_platform_body=$(extract_ps_function "$windows_client" 'function Get-WindowsProbeCommand {')
if [ -z "$win_platform_body" ]; then
    printf '%s\n' 'Windows client: Get-WindowsProbeCommand could not be extracted' >&2
    failures=$((failures + 1))
fi
if ! body_contains "$win_platform_body" 'Command = $script:WindowsProbeCommandLine'; then
    printf '%s\n' 'Windows client: the Windows platform probe no longer uses the shared command line' >&2
    failures=$((failures + 1))
fi

# 5. Windows client: the launcher argument wrapper

#
# This site was missing, and its absence was invisible: the check counted four
# sites and the Windows client's OWN launcher wrapper -- a different string from
# the POSIX client's, at a different length -- was never measured.  Padding it
# past the budget changed nothing here.  It is sent the same way (base64 via
# -EncodedCommand), so it is subject to the same truncation failure.
#
# The wrapper is a PowerShell here-string, so the length that matters is the
# length of the COMMAND LINE the client builds: the literal prefix plus the
# base64 of the UTF-16LE wrapper.
win_launcher_len=$(python3 - "$windows_client" <<'PYEOF4'
import base64, io, re, sys
src = io.open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"\$launcherWrapper\s*=\s*@'\r?\n(.*?)\r?\n'@", src, re.S)
if not m:
    sys.stdout.write("0")
    sys.exit(0)
body = m.group(1).replace("\r\n", "\n")
encoded = base64.b64encode(body.encode("utf-16-le")).decode("ascii")
prefix = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "
sys.stdout.write(str(len(prefix) + len(encoded)))
PYEOF4
)
check_site 'Windows client: launcher argument wrapper' "$win_launcher_len"

# 6-7. Windows client: the two UNIX scripts, which now ride the command line.
#
# These sites did not exist before the A21 fix: the scripts used to travel as a
# raw argv element (small on the command line, but word-split by PowerShell 5.1).
# Moving them to the base64 channel put them ON the command line for the first
# time, and base64 of UTF-8 is ~4/3 the size of the script -- so this fix made
# these two command lines LONGER than the bytes they replaced.  Measuring them is
# the price of that fix; leaving them unmeasured is how the Windows launcher
# wrapper went unmeasured until 2026-09-24 (padded to 26,538 chars, still green).
#
# Which limit actually applies: these scripts run under a POSIX shell -- on a
# unix target, or on a Windows target whose DefaultShell is Git Bash (that is the
# only Windows case sshp's MINGW detection can see, since it keys on `uname -s`).
# So the real bound is bash/Git-Bash (8,176) or a unix ARG_MAX, both of which are
# LARGER than this check's 8,125 budget -- applying it here is CONSERVATIVE, not
# exact.  Conservative is the right choice: a command that clears the smallest
# limit clears every one of them, and the point of raising these two sites at all
# is that nothing measured them before.
#
# The command line is `printf %s <b64> | base64 -d | sh`, so the length is the
# fixed prefix plus the base64 of the UTF-8 script.  The sshp SESSION command is
# deliberately NOT base64-wrapped (it needs a tty on stdin, see docs/PLAN.md A21) and
# is not measured here for the same reason it is not wrapped.
unix_cmdline_len() {
    python3 - "$sshp_client" "$1" <<'PYEOF5'
import base64, io, re, sys
src = io.open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"function " + sys.argv[2] + r" \{\r?\n    return Convert-ToPosixScriptCommand -Script @'\r?\n(.*?)\r?\n'@",
              src, re.S)
if not m:
    sys.stdout.write("0")
    sys.exit(0)
body = m.group(1).replace("\r\n", "\n")
encoded = base64.b64encode(body.encode("utf-8")).decode("ascii")
sys.stdout.write(str(len("printf %s ") + len(encoded) + len(" | base64 -d | sh")))
PYEOF5
}
check_site 'Windows client: unix probe script' "$(unix_cmdline_len Get-UnixProbeCommand)"
check_site 'Windows client: unix install script' "$(unix_cmdline_len Get-UnixInstallCommand)"

# 8. sshp.ps1: the Windows probe and install scripts.
#
# These sites did not exist before 2026-10-17, and their absence was the exact
# shape of the P1 the audit found: the whole script (~8.1K Zellij resolver plus
# the body) travelled as `-EncodedCommand <base64>` ON THE COMMAND LINE --
# measured 23,210 / 23,882 chars, near three times the 8,125 budget -- while
# nothing measured it.  The client's own launcher wrapper went unmeasured for
# the same reason until 2026-09-24 (padded to 26,538 chars, still green).
# Fixed the same way agentq.ps1 fixed its probe: the script rides STDIN
# (`-Command -`), and the command line is the short constant.  Both commands
# are built by Get-WindowsScriptInvocation, so the constant is extracted from
# that function and asserted for the same two properties site 4 asserts for
# agentq.ps1: no -EncodedCommand, and -Command - present.
win_sshp_cmdline=$(python3 - "$sshp_client" <<'PYEOF6'
import io, re, sys
src = io.open(sys.argv[1], encoding="utf-8").read()
fn = re.search(r"function Get-WindowsScriptInvocation \{\r?\n(.*?)\r?\n\}", src, re.S)
if not fn:
    sys.stdout.write("")
    sys.exit(0)
body = fn.group(1)
m = re.search(r'Command = "([^"]*)"', body)
sys.stdout.write(m.group(1) if m else "")
PYEOF6
)
check_site 'sshp.ps1: Windows probe+install' "${#win_sshp_cmdline}"
if grep -q -- '-EncodedCommand' <<< "$win_sshp_cmdline"; then
    printf 'sshp.ps1 Get-WindowsScriptInvocation: the Windows script was put back on the command line (-EncodedCommand)\n' >&2
    failures=$((failures + 1))
fi
if grep -q -- '-Command -' <<< "$win_sshp_cmdline"; then
    :
else
    printf 'sshp.ps1 Get-WindowsScriptInvocation: does not read its script from stdin (-Command -)\n' >&2
    failures=$((failures + 1))
fi
# The probe and install builders must both go through the stdin-channel helper
# (a builder that quietly kept the old EncodedCommand shape would not be
# measured by the constant above).  The PROBE must also still report the
# resolved Zellij path: the session command is the two-stage form whose script
# embeds that path, and a probe that stops reporting it makes every session
# start refuse with "no resolved Zellij path" (measured mutation M4: dropping
# the path line left this file green -- the length sites cannot see it).
if ! awk '
    $0 ~ "^function Get-WindowsProbeCommand \\{" { in_fn = 1 }
    in_fn && /__SSHP_ZELLIJ__/ { found = 1 }
    in_fn && /^\}/ { exit }
    END { exit found ? 0 : 1 }
' "$sshp_client"; then
    printf '%s\n' 'sshp.ps1 Get-WindowsProbeCommand: no longer reports the resolved Zellij path; the session start would refuse on every Windows host' >&2
    failures=$((failures + 1))
fi
for win_sshp_site in Get-WindowsProbeCommand Get-WindowsInstallCommand; do
    if ! grep -q "return Get-WindowsScriptInvocation -ScriptText" "$sshp_client" ||
        ! awk -v fn="$win_sshp_site" '
            $0 ~ "^function " fn " \\{" { in_fn = 1 }
            in_fn && /return Get-WindowsScriptInvocation -ScriptText/ { found = 1 }
            in_fn && /^\}/ { exit }
            END { exit found ? 0 : 1 }
        ' "$sshp_client"; then
        printf 'sshp.ps1 %s: no longer builds through the stdin-channel helper\n' "$win_sshp_site" >&2
        failures=$((failures + 1))
    fi
done

# 9. sshp.ps1: the Windows SESSION command -- the two-stage EncodedCommand form.
# It is short because the resolver ran during the probe and only the attach
# remains; this site exists so the property holds: a session command must stay
# under the same budget.  The path literal the session embeds is capped at
# 1024 chars in the client (remote-supplied text on a command line), so the
# session's own bound is prefix + base64 of the script skeleton + 1024*4/3;
# the measured number below uses the CAP, and any client change that lets the
# path grow unbounded reds here without needing a hostile path to exist.
win_sshp_session_len=$(python3 - "$sshp_client" <<'PYEOF7'
import base64, io, re, sys
src = io.open(sys.argv[1], encoding="utf-8").read()
fn = re.search(r"function Get-WindowsSessionCommand \{\r?\n(.*?)\r?\n\}", src, re.S)
if not fn:
    sys.stdout.write("0")
    sys.exit(0)
body = fn.group(1)
m = re.search(r'\$sessionScript = @"\r?\n(.*?)\r?\n"@', body, re.S)
if not m:
    sys.stdout.write("0")
    sys.exit(0)
script = m.group(1).replace("\r\n", "\n")
# Read the cap from the client itself.  Hard-coding 1024 here (the first
# version) made the site blind to the cap being raised: measured mutation M3,
# `-gt 1024` -> `-gt 16384`, stayed green because the extractor still padded
# to 1024.  The cap is the contract; the measurement must follow it.
cap = re.search(r"\$script:ResolvedZellijPath\.Length -gt ([0-9]+)", body)
if not cap:
    sys.stdout.write("0")
    sys.exit(0)
limit = int(cap.group(1))
script = script.replace("$zellijLiteral", "p" * limit)
script = script.replace("$sessionLiteral", "s" * 256)
encoded = base64.b64encode(script.encode("utf-16-le")).decode("ascii")
prefix = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "
sys.stdout.write(str(len(prefix) + len(encoded)))
PYEOF7
)
check_site 'sshp.ps1: Windows session (two-stage)' "$win_sshp_session_len"

# 10. The Windows `--stdin-script` bound, and the guard that enforces it.
#
# This file's budget above is about the SSH command line; this site is about a
# DIFFERENT ceiling that was mistaken for it.  Measured 2026-11-12 on a real
# Windows target (Pueue 4.0.4, Git Bash shell_command): Pueue stores the command
# in full (an 8256-character --stdin-script command came back byte-intact from
# `pueue status --json`) and CUTS it when pueued executes it, at 8191 characters
# of stored command -- a stored 8160 ran correctly, 8200 was cut and the task
# still exited 0.  Both clients had declared 20000, citing CreateProcess's
# 32767; every --stdin-script between ~8K and 20K was therefore accepted and
# silently lost its tail.
#
# Three properties, each one a way the fix can regress:
#   1. both twins agree on the constant (a one-sided edit is this repo's
#      recurring shape: two implementations of one contract);
#   2. the constant stays under the derived ceiling -- the decode wrapper costs
#      156 characters around the base64, so 8191 - 156 = 8035 is the absolute
#      maximum, and the shipped value keeps margin below it;
#   3. each client actually REFUSES above it, on the target-resolved platform,
#      instead of only declaring a number (a constant nothing enforces is the
#      same false green as a bound nothing reads).
windows_stdin_limit_posix=$(sed -n 's/^stdin_script_windows_limit=\([0-9][0-9]*\)$/\1/p' "$posix_client" | head -1)
windows_stdin_limit_ps=$(sed -n 's/^\$script:StdinScriptLimitWindows = \([0-9][0-9]*\)$/\1/p' "$windows_client" | head -1)
windows_stdin_decoder_overhead=156
windows_stdin_ceiling=$((8191 - windows_stdin_decoder_overhead))
if [ -z "$windows_stdin_limit_posix" ] || [ -z "$windows_stdin_limit_ps" ]; then
    printf 'Windows stdin-script bound: could not read the constant (POSIX %s, Windows %s) -- the extraction matched nothing\n' \
        "$windows_stdin_limit_posix" "${windows_stdin_limit_ps:-<none>}" >&2
    failures=$((failures + 1))
else
    sites=$((sites + 1))
    if [ "$windows_stdin_limit_posix" != "$windows_stdin_limit_ps" ]; then
        printf 'Windows stdin-script bound: the twins disagree (POSIX %s, Windows %s); the same script would be refused by one client and accepted by the other\n' \
            "$windows_stdin_limit_posix" "$windows_stdin_limit_ps" >&2
        failures=$((failures + 1))
    fi
    if [ "$windows_stdin_limit_posix" -ge "$windows_stdin_ceiling" ]; then
        printf 'Windows stdin-script bound %s is not under the measured ceiling %s (8191 stored characters minus the %s-character decode wrapper): a payload at the declared limit would be cut at execution and the task would still report success\n' \
            "$windows_stdin_limit_posix" "$windows_stdin_ceiling" "$windows_stdin_decoder_overhead" >&2
        failures=$((failures + 1))
    fi
    printf '%-46s %6s chars  (ceiling %s)  ok\n' 'Windows stdin-script bound (twins)' "$windows_stdin_limit_posix" "$windows_stdin_ceiling"
fi
# ... and the ACTUAL enforcement of property 3: the `--stdin-script` bound.
#
# The two assertions above anchor on `windows_command_length`, which sums the
# NON-OPTION argv of a normal submit (`for windows_argument in "$@"`) -- and a
# `--stdin-script` submit has ZERO such args (`[ "$#" -eq 0 ] || fail`), so that
# accumulator is 0 and its guard can never fire on the path this site is about.
# The bound is enforced on the BASE64 LENGTH instead.  Until 2026-12-19 nothing
# in this file looked at that guard: deleting it kept every site green while the
# shipped clients silently accepted scripts whose tail Pueue cuts at 8191
# characters (the very defect site 10 documents).
posix_stdin_guard_rc=0
awk '
    /stdin_script_limit=\$stdin_script_windows_limit/ { anchor = NR }
    anchor && NR > anchor && NR - anchor <= 20 &&
        /\$\{#stdin_script_b64\}" -gt "\$stdin_script_limit/ { seen = 1 }
    anchor && NR > anchor && NR - anchor <= 20 && /fail "the script is too large/ { named = 1 }
    END { exit (anchor && seen && named) ? 0 : 1 }
' "$posix_client" || posix_stdin_guard_rc=$?
if [ "$posix_stdin_guard_rc" -ne 0 ]; then
    printf '%s\n' 'POSIX client: the --stdin-script size refusal is missing, or no longer compares the base64 length against stdin_script_limit -- a script past the Windows ceiling is accepted and its tail is cut by pueued' >&2
    failures=$((failures + 1))
fi
ps_stdin_guard=$(python3 - "$windows_client" <<'PYEOF9'
import io, re, sys
src = io.open(sys.argv[1], encoding="utf-8").read()
i = src.find('$stdinScriptLimit = if')
if i < 0:
    sys.stdout.write("missing")
    sys.exit(0)
window = src[i:i + 12000]
if not re.search(r'\$scriptBase64\.Length\s+-gt\s+\$stdinScriptLimit', window):
    sys.stdout.write("not-compared")
elif 'the script is too large for --stdin-script' not in window:
    sys.stdout.write("no-message")
else:
    sys.stdout.write("ok")
PYEOF9
)
if [ "$ps_stdin_guard" != ok ]; then
    printf 'Windows client: the --stdin-script size refusal is %s -- a script past the ceiling is accepted and pueued cuts its tail\n' \
        "$ps_stdin_guard" >&2
    failures=$((failures + 1))
fi

# The enforcement site.  Anchored on the guard's own accumulator rather than on
# its `if ... = windows` line: eight such lines exist in this client, so a rule
# armed by the first one reported the guard missing WHILE the guard was there
# (measured on the rule's first run).  This is the STORED-ARGV ceiling (the
# normal submit path), a DIFFERENT bound from the --stdin-script one above.  A fixed LINE WINDOW is the weak part --
# the variable and its comparison are 15 lines apart today and an unrelated
# edit can move them -- so the window is generous (25) and what it proves is
# that the comparison reads THIS accumulator, not some other length.
# No-set-e note: a no-match awk under `set -e -o pipefail` aborts the whole file
# with no message, which reads as an environment failure; hence `|| rc=$?`.
posix_windows_guard_rc=0
awk '
    /windows_command_length=0/ { found = 1; seen = NR }
    found && NR - seen <= 25 && match($0, /windows_command_length" -gt [0-9]+ \]/) {
        threshold = substr($0, RSTART, RLENGTH)
        sub(/.* -gt /, "", threshold)
        sub(/ \].*/, "", threshold)
        enforced = 1
    }
    END { exit (found && enforced && threshold + 0 <= 8100) ? 0 : 1 }
' "$posix_client" || posix_windows_guard_rc=$?
if [ "$posix_windows_guard_rc" -ne 0 ]; then
    printf '%s\n' 'POSIX client: the Windows stored-command guard is missing, no longer compares windows_command_length, or compares it against more than 8100 -- beyond that it lets pueued cut the command silently' >&2
    failures=$((failures + 1))
fi
ps_windows_guard=$(python3 - "$windows_client" <<'PYEOF8'
import io, re, sys
src = io.open(sys.argv[1], encoding="utf-8").read()
i = src.find('$windowsCommandLength = 0')
if i < 0:
    sys.stdout.write("missing")
    sys.exit(0)
window = src[i:i + 2000]
m = re.search(r'if \(\$windowsCommandLength -gt ([0-9]+)\)', window)
if not m:
    sys.stdout.write("unbounded")
elif int(m.group(1)) > 8100:
    sys.stdout.write("threshold " + m.group(1))
else:
    sys.stdout.write("ok")
PYEOF8
)
if [ "$ps_windows_guard" != ok ]; then
    printf 'Windows client: the stored-command guard is %s -- a long command is submitted for pueued to cut silently\n' "$ps_windows_guard" >&2
    failures=$((failures + 1))
fi

# The three DefaultShell limits this budget came from, restated so a reader can
# re-derive the number instead of trusting it.
printf '\nlimits measured on a real host: bash=8176 cmd=8155 powershell=8125\n'

if [ "$failures" -ne 0 ]; then
    printf '\n%s remote command line(s) exceed the budget.\n' "$failures" >&2
    printf '%s\n' 'A command over the limit is TRUNCATED by the remote shell, not rejected:' >&2
    printf '%s\n' 'for an -EncodedCommand payload the base64 is cut mid-stream and the' >&2
    printf '%s\n' 'client reports a protocol-probe failure. See docs/PLAN.md A5.' >&2
    exit 1
fi

printf '\nremote-command-length checks passed: sites=%s budget=%s smallest-limit=%s\n' \
    "$sites" \
    "$budget" "$smallest_measured_limit"
