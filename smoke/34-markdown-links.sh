#!/usr/bin/env bash
# 34-markdown-links -- every RELATIVE markdown link in a published file resolves.
#
# WHY: on 2026-11-29 a link in .github/ISSUE_TEMPLATE/feature_request.md pointed
# at `../skill/SKILL.md`.  From `.github/ISSUE_TEMPLATE/` that resolves to
# `.github/skill/SKILL.md`, which does not exist, so the link on a user-facing
# bug-template page was a 404.  Nothing checked it: the identifier rule reads
# content, the format rule reads whitespace, and no rule had ever resolved a
# link target.  The repository is public and these files are the front door.
#
# WHAT IT DOES NOT DO: it does not touch http(s) links (no network, and a
# transient failure would make the suite lie), anchors (#fragments), or links
# inside a fenced code block.  It also does NOT claim to catch a link that
# resolves but lands on the wrong document -- only that the target exists.
#
# The subtle part is what counts as a link: markdown has no escape for this, so
# `]` `(` `)` sequences inside INLINE CODE look exactly like links.  This
# project writes `[void](...)` and `[int](97753.5)` in its own prose, and the
# first run of the extractor below reported five "broken links" that were all
# PowerShell casts.  Inline code spans are stripped before extraction, and the
# self-test pins both directions of that.
set -u

# python3 is the extractor.  Probe that it RUNS, not just that it exists: on a
# zh-CN Windows 10 `python3` is the Microsoft Store alias, which answers
# `command -v`, exits 49 and prints nothing -- smoke/01's census requires this
# `|| exit` shape so an environment fault is never reported as a contract
# failure (and `|| true` would not count, because nobody would read the result).
command -v python3 >/dev/null 2>&1 || {
    printf '%s\n' 'missing required command: python3' >&2
    exit 2
}
if ! python3 -c 'import sys' >/dev/null 2>&1; then
    printf '%s\n' 'python3 is present but cannot execute; the link extractor cannot run' >&2
    exit 2
fi

root=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
failures=0
cases=0

work=$(mktemp -d "${TMPDIR:-/tmp}/agentq-mdlinks.XXXXXX")
trap 'rm -rf "$work"' EXIT

# Strip fenced blocks and inline code spans, then print `file<TAB>target` for
# every relative link.
link_scan() { # <repo root>
    python3 - "$1" <<'PY'
import os, re, subprocess, sys

root = sys.argv[1]
# A git checkout is the normal case; a plain directory (the self-test probe)
# has no index, so fall back to walking it.  Without the fallback the probe
# extracted nothing and the self-test failed -- which is the check working: a
# scan that silently sees no files must never read as a pass.
files = subprocess.run(['git', '-C', root, 'ls-files', '*.md'],
                       capture_output=True, text=True).stdout.split()
if not files:
    files = []
    for base, _dirs, names in os.walk(root):
        for name in names:
            if name.endswith('.md'):
                files.append(os.path.relpath(os.path.join(base, name), root))
fence = re.compile(r'^[ \t]*(```|~~~)')
inline = re.compile(r'`[^`\n]*`')


def strip_code(text):
    out, in_fence = [], False
    for line in text.split('\n'):
        if fence.match(line):
            in_fence = not in_fence
            out.append('')
            continue
        out.append('' if in_fence else inline.sub('', line))
    return '\n'.join(out)


for name in files:
    try:
        raw = open(os.path.join(root, name), encoding='utf-8').read()
    except OSError as error:
        # Not `continue`: a file this scan cannot read is not a file it checked.
        sys.stderr.write('markdown-links: cannot read %s: %s\n' % (name, error))
        sys.exit(1)
    body = strip_code(raw)
    # Reference-style definitions (`[label]: ../somewhere`) are links too, and
    # the inline pattern below cannot see them -- so a document that switched to
    # reference syntax would have had ALL of its links silently drop out of the
    # scan while the pass stayed green (measured 2026-12-04 with one inline link
    # plus one broken reference definition: links=1 broken=0).
    for m in re.finditer(r'^\s{0,3}\[[^\]\n]+\]:\s*<?([^\s>]+)', body, re.MULTILINE):
        target = m.group(1)
        if target.startswith(('http://', 'https://', 'mailto:', '#', '<')):
            continue
        target = target.split('#')[0]
        if target:
            print('%s\t%s' % (name, target))
    for m in re.finditer(r'\]\(([^)\s]+)[^)]*\)', body):
        target = m.group(1)
        if target.startswith(('http://', 'https://', 'mailto:', '#', '<')):
            continue
        target = target.split('#')[0]
        if not target:
            continue
        print('%s\t%s' % (name, target))
PY
}

# resolve <from-file> <target> -- print `ok` or `missing`
resolve() {
    python3 - "$1" "$2" <<'PY'
import os, sys
src, target = sys.argv[1], sys.argv[2]
path = os.path.normpath(os.path.join(os.path.dirname(src), target))
print('ok' if os.path.exists(path) else 'missing: ' + path)
PY
}

check_link() { # <label> <from> <target> <expect ok|missing>
    local label=$1 from=$2 target=$3 want=$4 got
    cases=$((cases + 1))
    got=$(resolve "$from" "$target")
    case "$want" in
    ok)
        if [ "$got" != ok ]; then
            printf 'markdown-links: %s -- %s links to %s, which resolves to %s\n' \
                "$label" "$from" "$target" "${got#missing: }" >&2
            failures=$((failures + 1))
        fi
        ;;
    missing)
        if [ "$got" = ok ]; then
            printf 'markdown-links: SELF-TEST %s -- expected %s + %s to MISS, but it resolved\n' \
                "$label" "$from" "$target" >&2
            failures=$((failures + 1))
        fi
        ;;
    esac
}

# --- self-test: the resolver must be able to say "missing" -------------------
# Without this the whole check is one-sided: a resolver that always answers
# `ok` would report zero broken links and look perfect.
check_link 'resolver' 'docs/PLAN.md' 'no-such-file-here.md' missing
check_link 'resolver' 'docs/PLAN.md' '../skill/SKILL.md' ok

# --- self-test: inline code is not a link ------------------------------------
probe_dir="$work/probe"
mkdir -p "$probe_dir"
cat > "$probe_dir/probe.md" <<'PROBE'
The cast `[void](...)` and `[int](97753.5)` are code, not links.
A real one is [here](target.md).
```
[inside](fenced.md)
```
PROBE
: > "$probe_dir/target.md"
extracted=$(link_scan "$work" 2>/dev/null | sed "s|$work/||")
if [ "$(printf '%s\n' "$extracted" | grep -c . || true)" != 1 ]; then
    printf 'markdown-links: SELF-TEST -- expected exactly 1 link from the probe, got [%s]\n' "$extracted" >&2
    failures=$((failures + 1))
fi
cases=$((cases + 1))
case "$extracted" in
*probe.md*target.md*) ;;
*)
    printf 'markdown-links: SELF-TEST -- the one real link in the probe was not extracted: [%s]\n' "$extracted" >&2
    failures=$((failures + 1))
    ;;
esac

# --- the real scan -----------------------------------------------------------
scanned=0
while IFS='	' read -r from target; do
    [ -n "$from" ] || continue
    scanned=$((scanned + 1))
    got=$(resolve "$from" "$target")
    if [ "$got" != ok ]; then
        printf 'markdown-links: %s links to %s, which resolves to %s\n' \
            "$from" "$target" "${got#missing: }" >&2
        failures=$((failures + 1))
    fi
done <<EOF
$(cd "$root" && link_scan "$root")
EOF

# A threshold, not just non-zero: the extractor itself can shrink (a regex
# change, a document switching to reference syntax) and a one-link scan still
# clears `-eq 0`.  Measured 2026-12-04: with a single inline link present the
# check printed links=1 broken=0 and exited 0.  The floor is deliberately below
# today's count (45) rather than equal to it, so ordinary document edits do not
# turn this into a number to maintain -- but losing most of the corpus does.
if [ "$scanned" -lt 30 ]; then
    printf 'markdown-links: only %s relative link(s) found; the extractor shrank, refusing to report a pass\n' \
        "$scanned" >&2
    exit 1
fi

if [ "$failures" -ne 0 ]; then
    printf 'markdown-links: %s failure(s)\n' "$failures" >&2
    exit 1
fi
printf 'markdown-links checks passed: links=%s broken=0 cases=%s\n' "$scanned" "$cases"
