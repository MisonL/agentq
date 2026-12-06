#!/bin/sh

set -eu

program=${0##*/}
script_directory=$(unset CDPATH; cd "$(dirname "$0")" && pwd -P)
destination_directory=${AGENTQ_CLIENT_BIN_DIR:-}
destination_explicit=${AGENTQ_CLIENT_BIN_DIR:+yes}
staged_agentq_path=''
staged_sshp_path=''
check_only=false

usage() {
    # The body below is a QUOTED heredoc.  With `<<EOF` the backticks in this
    # help text were command substitution: `--help` RAN `--bin-dir ""`, printed
    # `--bin-dir: command not found` to stderr, and dropped the phrase from its
    # own usage line (found by review 2026-12-06).  The only expansion needed is
    # the program name, so that one line is printed separately.
    printf 'Usage: %s [--check] [--bin-dir <directory>]\n\n' "$program"
    cat <<'AGENTQ_CLIENT_USAGE'
Install the POSIX AgentQ and sshp clients for the current user.

With --check, verify that both destination clients match the canonical assets
without creating, replacing, or removing any file.

Environment:
  AGENTQ_CLIENT_BIN_DIR   Destination directory when --bin-dir is not given;
                          --bin-dir wins if both are set.  An EMPTY value is
                          treated as unset and the default (~/.local/bin) is
                          used; this is NOT the same as `--bin-dir ""`, which
                          is refused.
AGENTQ_CLIENT_USAGE
}

fail() {
    printf '%s: %s\n' "$program" "$1" >&2
    exit 2
}

require_safe_path() {
    case "$1" in
        -*) fail "path must not begin with a hyphen: $1" ;;
    esac
}

path_chain_is_safe() {
    guard_path=$1
    case "$guard_path" in
        '') return 1 ;;
    esac
    case "/$guard_path/" in
        */../*) return 1 ;;
    esac

    guard_probe='.'
    guard_remaining=$guard_path
    case "$guard_remaining" in
        /*)
            guard_probe=/
            guard_remaining=${guard_remaining#/}
            ;;
    esac

    while [ -n "$guard_remaining" ]; do
        case "$guard_remaining" in
            */*)
                guard_component=${guard_remaining%%/*}
                guard_remaining=${guard_remaining#*/}
                ;;
            *)
                guard_component=$guard_remaining
                guard_remaining=''
                ;;
        esac
        [ -n "$guard_component" ] || continue
        [ "$guard_component" = . ] && continue
        if [ "$guard_probe" = / ]; then
            guard_probe=/$guard_component
        else
            guard_probe=$guard_probe/$guard_component
        fi
        [ ! -L "$guard_probe" ] || return 1
    done
}

assert_no_symlink_path_chain() {
    guard_path=$1
    guard_description=$2
    case "$guard_path" in
        '') fail "$guard_description cannot be empty" ;;
    esac
    case "/$guard_path/" in
        */../*) fail "$guard_description must not contain parent traversal: $guard_path" ;;
    esac
    path_chain_is_safe "$guard_path" || fail "$guard_description contains a symbolic link: $guard_path"
}

assert_regular_directory_path() {
    directory_path=$1
    directory_description=$2
    assert_no_symlink_path_chain "$directory_path" "$directory_description"
    [ -d "$directory_path" ] || fail "$directory_description is not a directory: $directory_path"
}

assert_regular_file_path() {
    file_path=$1
    file_description=$2
    assert_no_symlink_path_chain "$file_path" "$file_description"
    if [ -e "$file_path" ] && [ ! -f "$file_path" ]; then
        fail "$file_description is not a regular file: $file_path"
    fi
}

move_client_file() {
    client_move_source=$1
    client_move_destination=$2
    client_move_description=${3:-client file}

    if [ ! -f "$client_move_source" ] || [ -L "$client_move_source" ] ||
        ! path_chain_is_safe "$client_move_source"; then
        printf '%s: %s source is unsafe or missing: %s\n' \
            "$program" "$client_move_description" "$client_move_source" >&2
        return 1
    fi
    if ! path_chain_is_safe "$client_move_destination" ||
        { [ -e "$client_move_destination" ] && [ ! -f "$client_move_destination" ]; }; then
        printf '%s: %s destination is unsafe or not a regular file: %s\n' \
            "$program" "$client_move_description" "$client_move_destination" >&2
        return 1
    fi
    if ! mv -f -- "$client_move_source" "$client_move_destination"; then
        printf '%s: failed to move %s: %s -> %s\n' \
            "$program" "$client_move_description" "$client_move_source" "$client_move_destination" >&2
        return 1
    fi
    if [ ! -f "$client_move_destination" ] || [ -L "$client_move_destination" ] ||
        ! path_chain_is_safe "$client_move_destination" ||
        [ -e "$client_move_source" ] || [ -L "$client_move_source" ]; then
        printf '%s: %s move identity check failed: %s -> %s\n' \
            "$program" "$client_move_description" "$client_move_source" "$client_move_destination" >&2
        return 1
    fi
}

remove_client_file() {
    client_remove_path=$1
    client_remove_description=${2:-temporary client path}

    [ -n "$client_remove_path" ] || return 0
    if [ ! -e "$client_remove_path" ] && [ ! -L "$client_remove_path" ]; then
        return 0
    fi
    if ! path_chain_is_safe "$client_remove_path" ||
        [ ! -f "$client_remove_path" ] || [ -L "$client_remove_path" ]; then
        printf '%s: %s is unsafe; preserving it: %s\n' \
            "$program" "$client_remove_description" "$client_remove_path" >&2
        return 1
    fi
    if ! rm -f -- "$client_remove_path"; then
        printf '%s: %s cleanup failed; preserving it: %s\n' \
            "$program" "$client_remove_description" "$client_remove_path" >&2
        return 1
    fi
    if [ -e "$client_remove_path" ] || [ -L "$client_remove_path" ]; then
        printf '%s: %s remained after cleanup; preserving it: %s\n' \
            "$program" "$client_remove_description" "$client_remove_path" >&2
        return 1
    fi
}

cleanup_on_exit() {
    client_exit_status=$?
    trap - EXIT HUP INT TERM
    client_cleanup_safe=true
    # Every staged file must be cleared on exit: the installer now stages BOTH
    # clients before moving EITHER (see the install loop), so two staging paths
    # can be live at once -- dropping one here would leak it as residue.
    for client_staging_path in "$staged_agentq_path" "$staged_sshp_path"; do
        if [ -n "$client_staging_path" ] && ! remove_client_file "$client_staging_path"; then
            client_cleanup_safe=false
        fi
    done
    if [ "$client_cleanup_safe" = false ] && [ "$client_exit_status" -eq 0 ]; then
        client_exit_status=1
    fi
    exit "$client_exit_status"
}

trap cleanup_on_exit EXIT
trap 'exit 130' HUP INT TERM

while [ "$#" -gt 0 ]; do
    case "$1" in
        --check)
            check_only=true
            shift
            ;;
        --bin-dir)
            [ "$#" -ge 2 ] || fail '--bin-dir requires a directory'
            destination_directory=$2
            destination_explicit=yes
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            fail "unknown option: $1"
            ;;
    esac
done

# The $HOME default is resolved only AFTER argv parsing, so `--help` answers
# without a HOME at all (measured 2026-11-22, Codex review P2: with HOME unset
# the expansion died with `HOME: unbound variable`, exit 1).
#
# An empty AGENTQ_CLIENT_BIN_DIR is NOT refused -- it is treated as unset, and
# the default directory is used.  This comment claimed the opposite until
# 2026-11-29; measured that day, `AGENTQ_CLIENT_BIN_DIR="" install-client.sh`
# installed into `~/.local/bin` and exited 0.  `${VAR:-}` cannot tell "" from
# unset, and `${VAR:+yes}` leaves `destination_explicit` empty either way, so
# the empty-string refusal at the explicit-argument check is never reached from
# the environment.  Only `--bin-dir ""` is refused.  Stated here because the
# distinction is load-bearing: an empty variable installs somewhere the caller
# did not name, and a comment that says otherwise is worse than no comment.
if [ -z "$destination_directory" ]; then
    if [ -n "$destination_explicit" ]; then
        fail 'destination directory cannot be empty'
    fi
    [ -n "${HOME:-}" ] || fail 'HOME is not set; export HOME or pass --bin-dir <directory>'
    destination_directory="$HOME/.local/bin"
fi
require_safe_path "$destination_directory"
assert_no_symlink_path_chain "$destination_directory" 'destination directory'

for client in agentq sshp; do
    source_path="$script_directory/$client"
    [ -f "$source_path" ] || fail "client asset is missing: $source_path"
    [ -x "$source_path" ] || fail "client asset is not executable: $source_path"
done

if [ "$check_only" = true ]; then
    # A MISSING destination directory is drift, not a protocol error: SKILL.md
    # documents `--check` as 0 match / 1 missing or drift / 2 unsafe or bad
    # arguments, and the Windows twin's Invoke-CanonicalClientCheck reports each
    # client as missing and returns 1.  assert_regular_directory_path would
    # fail(2) here, so the same state answered 2 on POSIX and 1 on Windows.
    if [ ! -d "$destination_directory" ]; then
        printf '%s: client directory is missing: %s\n' "$program" "$destination_directory" >&2
        exit 1
    fi
    assert_regular_directory_path "$destination_directory" 'destination directory'
    client_drift_found=false
    for client in agentq sshp; do
        source_path="$script_directory/$client"
        destination_path="$destination_directory/$client"
        assert_regular_file_path "$destination_path" 'client destination path'
        if [ ! -f "$destination_path" ]; then
            printf '%s: client is missing from destination: %s\n' "$program" "$client" >&2
            client_drift_found=true
        elif ! cmp -s "$source_path" "$destination_path"; then
            printf '%s: client does not match canonical asset: %s\n' "$program" "$client" >&2
            client_drift_found=true
        elif [ ! -x "$destination_path" ]; then
            # BYTES ARE NOT THE INSTALL RESULT.  The install path stages the
            # file and `chmod 700`s it, so the execute bit is part of what an
            # install produces; a byte-identical copy with the bit cleared is
            # unrunnable (the shell answers 126) while this check said "match".
            # Measured 2026-11-20 (independent review, reproduced here):
            # install, `chmod 600` both clients, `--check` -> exit 0 and
            # "match", `agentq --version` -> 126.  Drift exits 1, like every
            # other mismatch.  The Windows twin compares hashes only; which
            # Windows ACL/extension state is equivalent to "executable" there
            # has NOT been measured, so it is not claimed.
            printf '%s: client is not executable in destination: %s\n' "$program" "$client" >&2
            client_drift_found=true
        fi
    done
    if [ "$client_drift_found" = true ]; then
        exit 1
    fi
    printf '%s\n' "AgentQ clients match canonical assets in $destination_directory"
    exit 0
fi

umask 077
mkdir -p "$destination_directory" || fail "cannot create destination directory: $destination_directory"
assert_regular_directory_path "$destination_directory" 'destination directory'

# A host that runs the AgentQ SERVER and a client together has both of them
# aimed at "$HOME/.local/bin/agentq": install-agentq.sh puts its exec wrapper
# there, and this installer's default destination is the same path.  Installing
# the client therefore used to replace the wrapper silently -- exit 0, the
# 60-byte wrapper gone, a 175 KB client in its place -- after which the remote
# `agentq_run` exec'd the CLIENT on the target and every protocol call died with
# exit 2 and empty output (measured 2026-10-09 on a WSL host).  This is the only
# file that can clobber the wrapper, so this is where it must stop.  The wrapper
# is recognizable: it is the one asset whose body execs agentq/agentq-server,
# and no client or server asset contains that fragment (measured: 1 / 0 / 0).
# One indirection, so the guard's own decision can be exercised: the grep is
# resolved through this variable, and smoke/21 points it at a recording copy so
# that every arm of the guard below (continue, wrapper, unreadable) is entered
# by a case -- one case per arm.  A guard that cannot be reached
# is not a guard -- measured 2026-11-17: neither a PATH shim nor a chmod-000
# wrapper can make the real grep exit 2 here (the installer already required
# the file to be readable), so the rc=2 arm had never been entered by a case,
# and a mutation folding `0` with `*` survived the whole check.
# Same override convention as AGENTQ_*: a test harness may name the grep, and
# in a normal install the name is resolved from PATH.
grep_command=${AGENTQ_INSTALL_CLIENT_GREP:-grep}
client_conflict_path="$destination_directory/agentq"
if [ -f "$client_conflict_path" ] && [ ! -L "$client_conflict_path" ]; then
    # The grep's status is captured, not swallowed: `grep -q ... &&` collapses
    # rc=1 (no match) and rc=2 (the file could not be read) into the same
    # "not a wrapper" verdict, so ONE transient read failure replaced a live
    # server wrapper with the client -- the exact silent-clobber this guard
    # exists to prevent, and the same rc=1-is-the-only-"absent" rule the server
    # applies to its own readers (PLAN A6 / 第八十一类 ④).  Measured by the
    # 2026-11-16 review: with a grep that fails once, the old guard continued
    # and staged the clients.
    client_conflict_status=0
    "$grep_command" -q 'agentq/agentq-server' "$client_conflict_path" 2>/dev/null || client_conflict_status=$?
    case "$client_conflict_status" in
        1) : ;;
        0)
            fail "destination holds the AgentQ server wrapper, not a client (a co-located server install owns this path); install the clients elsewhere with --bin-dir: $client_conflict_path"
            ;;
        *)
            fail "cannot inspect the existing AgentQ client destination (grep exit $client_conflict_status); refusing to overwrite it without knowing what it is: $client_conflict_path"
            ;;
    esac
fi

# Stage BOTH clients before moving EITHER.  A per-client stage+move installs
# agentq first and then runs cp/chmod/mv for sshp -- so a failure on the second
# client (unreadable asset, full destination) leaves a NEW agentq paired with a
# STALE sshp, and the pair is only ever read together.  Measured: an asset
# readable only as 111 passes both prechecks (-f, -x) and fails only at cp --
# exactly the window this ordering closes.  After this loop every remaining
# failure is a move failure, and a move either happens or does not; the trap
# clears any staged file whose move never ran.
for client in agentq sshp; do
    source_path="$script_directory/$client"
    staged_path=$(mktemp "$destination_directory/.${client}.new.XXXXXX") || fail "cannot create temporary client path: $client"
    destination_path="$destination_directory/$client"
    # Register with the exit trap IMMEDIATELY, before cp/chmod: from here until
    # the variable is cleared this file exists on disk, and any fail() between
    # now and the commit phase leaves it stranded unless the trap knows it.
    case "$client" in
        agentq) staged_agentq_path=$staged_path ;;
        sshp) staged_sshp_path=$staged_path ;;
    esac

    assert_regular_file_path "$staged_path" 'temporary client path'
    assert_regular_file_path "$destination_path" 'client destination path'
    cp "$source_path" "$staged_path" || fail "cannot stage client: $client"
    assert_regular_file_path "$staged_path" 'temporary client path'
    chmod 700 "$staged_path" || fail "cannot set executable mode: $staged_path"
    assert_regular_directory_path "$destination_directory" 'destination directory'
    assert_regular_file_path "$staged_path" 'temporary client path'
    assert_regular_file_path "$destination_path" 'client destination path'
done

# Commit phase: two adjacent renames.  Each variable is cleared only AFTER its
# move succeeds -- clearing first would strand a staged file the trap can no
# longer see when the move itself fails (mv failures leave the source in
# place), and the trap is the only thing that cleans it.
move_client_file "$staged_agentq_path" "$destination_directory/agentq" 'client' ||
    fail "cannot install client: $destination_directory/agentq"
staged_agentq_path=''
move_client_file "$staged_sshp_path" "$destination_directory/sshp" 'client' ||
    fail "cannot install client: $destination_directory/sshp"
staged_sshp_path=''

printf '%s\n' "installed AgentQ clients in $destination_directory"
