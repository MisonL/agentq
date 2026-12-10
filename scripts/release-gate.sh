#!/bin/sh
# The single release gate both workflows call.
#
# It exists because the same rules were written twice and only one copy was
# reached: `release.yml` checked the version records, `npm.yml` published from
# the same tag without checking anything but `package.json`.  A tag whose
# changelog index was missing, or whose Windows client constant had drifted,
# failed `release` and still shipped to the registry -- measured by a review
# 2026-12-04 as an independent-workflow bypass, not a hypothetical.
#
# Usage: scripts/release-gate.sh <tag>   (v0.1.67 or 0.1.67)
# Exit: 0 when every record agrees AND the changelog index names the tag once.
set -u

tag=${1:-}
if [ -z "$tag" ]; then
    echo 'usage: scripts/release-gate.sh <tag>' >&2
    exit 2
fi
version=${tag#v}

failures=0
checked=0

unquote() { printf '%s' "$1" | tr -d "'\""; }

one() { # $1 label, $2 file, $3 pattern -- exactly one declaration
    count=$(grep -c "$3" "$2" 2>/dev/null || true)
    if [ "${count:-0}" -ne 1 ]; then
        printf '%-22s %s has %s line(s) matching %s (expected exactly 1)\n' \
            "$1" "$2" "${count:-0}" "$3" >&2
        failures=$((failures + 1))
    fi
}

compare() { # $1 label, $2 file, $3 value
    checked=$((checked + 1))
    if [ "$3" != "$version" ]; then
        printf '%-22s %s says %s, tag %s says %s\n' "$1" "$2" "$3" "$tag" "$version" >&2
        failures=$((failures + 1))
    fi
}

v=$(grep -m1 '^agentq_version=' skill/assets/unix/install-agentq.sh || true)
one 'POSIX installer' 'skill/assets/unix/install-agentq.sh' '^agentq_version='
compare 'POSIX installer' 'skill/assets/unix/install-agentq.sh' "$(unquote "${v#agentq_version=}")"

v=$(grep -m1 '^\$agentqVersion = ' skill/assets/windows-git-bash/install-agentq.ps1 || true)
one 'Windows installer' 'skill/assets/windows-git-bash/install-agentq.ps1' '^\$agentqVersion = '
compare 'Windows installer' 'skill/assets/windows-git-bash/install-agentq.ps1' "$(unquote "${v#* = }")"

v=$(grep -m1 '^agentq_version=' skill/assets/unix/agentq-server || true)
one 'server' 'skill/assets/unix/agentq-server' '^agentq_version='
compare 'server' 'skill/assets/unix/agentq-server' "$(unquote "${v#agentq_version=}")"

v=$(grep -m1 '^agentq_version=' skill/assets/windows-git-bash/agentq || true)
one 'server (twin)' 'skill/assets/windows-git-bash/agentq' '^agentq_version='
compare 'server (twin)' 'skill/assets/windows-git-bash/agentq' "$(unquote "${v#agentq_version=}")"

v=$(grep -m1 '^\*\*Version:\*\* ' README.md || true)
one 'README' 'README.md' '^\*\*Version:\*\* '
v=${v#\*\*Version:\*\* }
compare 'README' 'README.md' "${v%% *}"

# Only the FRONTMATTER record counts, and smoke/01 agrees.  A plain `grep -m1`
# over the whole file was satisfied by a body line: dropping the frontmatter
# `version:` and leaving `version: 0.1.88` in the prose kept this gate green
# while the Skill metadata was already broken (measured by a review 2026-12-10).
# smoke/01 ran the honest check, but tag pushes do not run smoke/01.
v=$(awk 'NR == 1 { next } /^---$/ { exit } /^version: / { found = $0 } END { print found }' skill/SKILL.md)
one 'Skill' 'skill/SKILL.md' '^version: '
compare 'Skill' 'skill/SKILL.md' "${v#version: }"

v=$(grep -m1 '^agentq_client_version=' skill/assets/client/unix/agentq || true)
one 'POSIX client' 'skill/assets/client/unix/agentq' '^agentq_client_version='
compare 'POSIX client' 'skill/assets/client/unix/agentq' "$(unquote "${v#agentq_client_version=}")"

v=$(grep -m1 '^\$script:ClientVersion = ' skill/assets/client/windows/agentq.ps1 || true)
one 'Windows client' 'skill/assets/client/windows/agentq.ps1' '^\$script:ClientVersion = '
compare 'Windows client' 'skill/assets/client/windows/agentq.ps1' "$(unquote "${v#* = }")"

v=$(node -p "require('./package.json').version" 2>/dev/null || true)
compare 'package.json' 'package.json' "$v"

# The changelog index is the human-readable half of the same claim: one line per
# released tag.  `smoke/31` checks this locally; the gate cannot assume the
# local suite ran, so it asks the same question here.
index=$(grep -c "releases/tag/$tag)" CHANGELOG.md 2>/dev/null || true)
if [ "${index:-0}" -ne 1 ]; then
    printf 'changelog            CHANGELOG.md names %s in %s index line(s) (expected exactly 1)\n' \
        "$tag" "${index:-0}" >&2
    failures=$((failures + 1))
fi

if [ "$failures" -ne 0 ]; then
    echo "$failures of $checked checked record(s) disagree with tag $tag" >&2
    exit 1
fi
echo "release gate: $checked record(s) and the changelog index agree with $tag"
