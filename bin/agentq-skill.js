#!/usr/bin/env node
// agentq-skill: copy this package's `skill/` directory to where a Skill loader
// expects it.  It is a COPIER, not an installer.
//
// The distinction is the whole point.  AgentQ deploys by staging the platform
// directory on the target host and running that platform's installer
// (`sh install-agentq.sh`, or `install-agentq.ps1 -StageDirectory <dir>`).  This
// command does none of that: it moves 30 files on the machine you are sitting
// at, and the deployment step still has to happen afterwards, on the target.
// Anything that claimed otherwise would be the "npm installed it, so it must be
// deployed" mistake this repository exists to avoid.
//
// No dependencies and no postinstall: a network-installed package that runs
// arbitrary code at install time is refused by npm's own `strict-allow-scripts`
// in recent versions, and it is a security review flag everywhere else.
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const os = require('node:os');

const PROGRAM = 'agentq-skill';

// The eight files that must be executable after a copy.  `npm install` applies
// the caller's umask to the modes recorded in the tarball (measured: 0755 -> 0700
// under umask 077, and even a 0700 source lands as 0744), so the mode CANNOT be
// carried by the package -- it has to be re-applied here.
//
// This list is deliberately a copy of `skill_modes_expected_exec` in
// smoke/01-syntax-and-parity.sh, and smoke/01 asserts the two agree.  A second
// list is a liability; a second list that a check compares is a detection.
const EXECUTABLE = [
  'skill/assets/client/unix/agentq',
  'skill/assets/client/unix/install-client.sh',
  'skill/assets/client/unix/sshp',
  'skill/assets/client/windows/agentq.bash',
  'skill/assets/client/windows/sshp.bash',
  'skill/assets/unix/agentq',
  'skill/assets/unix/agentq-server',
  'skill/assets/windows-git-bash/agentq',
];

// The package root is the REPOSITORY root, so every manifest path starts with
// `skill/`.  `--dest` names a Skill DIRECTORY, i.e. the thing a loader looks
// for `SKILL.md` in -- so that one segment is stripped on the way out.
//
// Measured 2026-11-27: it was not, and `--dest ~/.agents/skills/agentq` (also
// the default) produced `~/.agents/skills/agentq/skill/SKILL.md`.  A loader
// asking for `<dir>/SKILL.md` found nothing, and `--check` could not validate
// any correctly installed Skill either: run against a real one it reported all
// 30 files missing and all 30 real files as extras.  The whole npm channel
// produced a directory nothing could load.
const SKILL_PREFIX = 'skill/';

function destinationPath(destination, packagedFile) {
  if (!packagedFile.startsWith(SKILL_PREFIX)) {
    fail('packaged path is outside skill/: ' + packagedFile);
  }
  return path.join(destination, packagedFile.slice(SKILL_PREFIX.length));
}

// The version is READ from the package manifest rather than repeated here: the
// repository already keeps the version in nine places, and npm users type
// `--version` about as often as `--help`.  A tenth hand-maintained copy would
// be one more place to forget on the next bump.
function packageVersion() {
  const manifest = path.join(__dirname, '..', 'package.json');
  const parsed = JSON.parse(fs.readFileSync(manifest, 'utf8'));
  if (typeof parsed.version !== 'string' || parsed.version === '') {
    fail('package.json carries no version');
  }
  return parsed.version;
}

function usage(out) {
  const lines = [
    'Usage: agentq-skill [--dest <dir>] [--check] [--list] [--quiet] [--version]',
    '',
    'Copies this package\'s skill/ directory (30 files) to a destination,',
    'default ' + defaultDestination() + '.',
    '',
    '  --dest <dir>   where to copy to (created if absent)',
    '  --check        do not write; report whether the destination matches',
    '                 the packaged bytes and the eight executable modes',
    '  --list         print the packaged file list and exit',
    '  --quiet        only report failures',
    '  --version      print this package\'s version and exit',
    '',
    'Exit codes: 0 ok / match, 1 drift (--check only), 2 usage or unsafe path.',
    '',
    'This copies files.  It does not deploy AgentQ: after this, stage the',
    'platform directory on the target host and run that host\'s installer',
    '(see skill/references/install.md).',
  ];
  out.write(lines.join('\n') + '\n');
}

function defaultDestination() {
  const home = process.env.HOME || process.env.USERPROFILE;
  if (!home) return path.join('~', '.agents', 'skills', 'agentq');
  return path.join(home, '.agents', 'skills', 'agentq');
}

function fail(message) {
  process.stderr.write(PROGRAM + ': ' + message + '\n');
  process.exit(2);
}

// Every file under `skill/`, as repo-relative POSIX paths, sorted.  Sorting with
// a byte comparison keeps the list stable across hosts whose locale would order
// `SKILL.md` differently.
function listSkillFiles(packageRoot) {
  const out = [];
  const walk = (relative) => {
    const absolute = path.join(packageRoot, relative);
    let entries;
    try {
      entries = fs.readdirSync(absolute, { withFileTypes: true });
    } catch (error) {
      fail('cannot read ' + relative + ': ' + error.message);
    }
    for (const entry of entries) {
      const child = relative + '/' + entry.name;
      if (entry.isDirectory()) walk(child);
      else if (entry.isFile()) out.push(child);
      // A symlink inside skill/ would be a deployment hazard (the installers
      // refuse unsafe path chains); report it rather than silently skipping.
      else if (entry.isSymbolicLink()) fail('refusing a symlink inside the Skill: ' + child);
    }
  };
  walk('skill');
  out.sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
  return out;
}

function sha256(file) {
  return crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
}

// The destination leaf must not be a symlink: writing through one would put the
// files somewhere the caller did not name, and the caller would then stage the
// wrong directory on the target host.
//
// Existing ANCESTORS are allowed to be symlinks.  They have to be: on macOS both
// `/var` and `/tmp` are symlinks, so refusing them would refuse every temporary
// destination -- measured 2026-11-24, the first version of this guard failed on
// its own test directory with `/var is a symlink`.  What matters is the leaf,
// which is the path this command creates or overwrites.
function assertSafeDestination(destination) {
  const resolved = path.resolve(destination);
  let stat;
  try {
    stat = fs.lstatSync(resolved);
  } catch (error) {
    if (error.code === 'ENOENT') return; // does not exist yet: this command creates it
    fail('cannot inspect ' + resolved + ': ' + error.message);
  }
  if (stat.isSymbolicLink()) fail('destination is a symlink: ' + resolved);
  if (!stat.isDirectory()) fail('destination exists and is not a directory: ' + resolved);
}

// A destination is safe only if NOTHING under it is a symlink.  The leaf check
// above was the whole guard until now, and it is not enough: `dest/assets` can
// be a symlink to a directory outside the destination, and every file copied
// into `dest/assets/unix/...` then lands wherever that link points.  Measured
// by a review (2026-12-04) on a destination whose `assets` was a link to an
// external tree: the copier overwrote the external `agentq` client, exited 0,
// and left the link in place; `--check` on the same tree reported "matches".
// Writing outside the path the caller named is the failure this refuses.
function assertNoNestedLinks(destination) {
  const resolved = path.resolve(destination);
  let stat;
  try {
    stat = fs.lstatSync(resolved);
  } catch (error) {
    if (error.code === 'ENOENT') return []; // created by this command
    fail('cannot inspect ' + resolved + ': ' + error.message);
  }
  if (!stat.isDirectory()) return [];
  const offenders = [];
  const walk = (directory) => {
    let entries;
    try {
      entries = fs.readdirSync(directory, { withFileTypes: true });
    } catch (error) {
      fail('cannot read ' + directory + ': ' + error.message);
    }
    for (const entry of entries) {
      const full = path.join(directory, entry.name);
      if (entry.isSymbolicLink()) {
        offenders.push(full);
        continue;
      }
      if (entry.isDirectory()) walk(full);
    }
  };
  walk(resolved);
  return offenders;
}

function main(argv) {
  let destination = defaultDestination();
  let destinationGiven = false;
  let check = false;
  let list = false;
  let quiet = false;

  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    switch (arg) {
      case '-h':
      case '--help':
        usage(process.stdout);
        return 0;
      case '--dest': {
        const value = argv[index + 1];
        if (value === undefined || value === '') fail('--dest requires a directory');
        destination = value;
        destinationGiven = true;
        index += 1;
        break;
      }
      case '--check':
        check = true;
        break;
      case '--list':
        list = true;
        break;
      case '--version':
        process.stdout.write(PROGRAM + ' ' + packageVersion() + '\n');
        return 0;
      case '--quiet':
        quiet = true;
        break;
      default:
        // An unknown flag is a refusal, not something to ignore: `--dest=/x`
        // (with an equals sign) is a plausible typo, and treating it as "no
        // arguments" would copy to the default location instead.
        fail('unknown argument: ' + arg + ' (try --help)');
    }
  }
  if (!destinationGiven && destination.startsWith('~')) {
    fail('HOME is not set; export HOME or pass --dest <directory>');
  }

  const packageRoot = path.resolve(__dirname, '..');
  const files = listSkillFiles(packageRoot);
  // Both modes must see this, but `list` does not touch the destination.


  if (list) {
    for (const file of files) process.stdout.write(file + '\n');
    return 0;
  }

  assertSafeDestination(destination);
  const nestedLinks = assertNoNestedLinks(destination);

  if (check) {
    let drifted = 0;
    // A link anywhere under the destination means `--check` cannot speak for
    // those bytes: the walk below reads through it, so a tree of links to the
    // package itself reads as "matches" while a copy would write outside.
    for (const link of nestedLinks) {
      drifted += 1;
      process.stderr.write(PROGRAM + ': symbolic link inside the destination: ' + link + '\n');
    }
    for (const file of files) {
      const target = destinationPath(destination, file);
      let same = false;
      // `sha256` follows the link, so a symlink pointing at a file with the
      // right content used to read as "matches".  It is not the package's
      // file, and a copy would (before the guard below) write THROUGH it.
      let link = false;
      try {
        link = fs.lstatSync(target).isSymbolicLink();
      } catch (error) {
        link = false;
      }
      if (link) {
        drifted += 1;
        process.stderr.write(PROGRAM + ': symbolic link, not a regular file: ' + target + '\n');
        continue;
      }
      try {
        same = sha256(path.join(packageRoot, file)) === sha256(target);
      } catch (error) {
        same = false;
      }
      if (!same) {
        drifted += 1;
        process.stderr.write(PROGRAM + ': missing or different: ' + target + '\n');
      }
    }
    for (const file of EXECUTABLE) {
      const target = destinationPath(destination, file);
      let mode = 0;
      try {
        mode = fs.statSync(target).mode;
      } catch (error) {
        continue; // already reported as missing above
      }
      if ((mode & 0o111) === 0) {
        drifted += 1;
        process.stderr.write(PROGRAM + ': not executable: ' + target + '\n');
      }
    }
    // A file the package does not ship is drift too.  Without this, `--check`
    // printed `matches (30 files)` for a directory holding 31 -- measured
    // 2026-11-27 by planting `stale.txt` -- so it answered "does this look like
    // the package" while never looking at part of the state.  An old
    // `references/*.md` left behind by a rename is exactly what an agent
    // reading the Skill directory would pick up.
    //
    // REPORTED, never deleted: `--dest` is the user's directory, and removing
    // files there is not this command's business.  The install path stays
    // non-destructive for the same reason.
    const extras = [];
    const walkDestination = (absolute, relative) => {
      for (const entry of fs.readdirSync(absolute, { withFileTypes: true })) {
        const childRelative = relative === '' ? entry.name : relative + '/' + entry.name;
        const childAbsolute = path.join(absolute, entry.name);
        if (entry.isDirectory()) walkDestination(childAbsolute, childRelative);
        else if (
          entry.isFile() &&
          !files.some((packaged) => packaged.slice(SKILL_PREFIX.length) === childRelative)
        ) {
          extras.push(childRelative);
        }
      }
    };
    if (fs.existsSync(destination)) walkDestination(destination, '');
    for (const extra of extras.sort()) {
      drifted += 1;
      process.stderr.write(PROGRAM + ': not part of this package: ' + path.join(destination, extra) + '\n');
    }
    if (drifted === 0) {
      if (!quiet) process.stdout.write(PROGRAM + ': ' + destination + ' matches (' + files.length + ' files, no extras)\n');
      return 0;
    }
    return 1;
  }

  // Refuse BEFORE the first byte is written.  The per-file lstat below catches
  // a link that occupies a packaged path; a link on a DIRECTORY (`assets ->
  // /elsewhere`) is not one of those paths, so every file written underneath it
  // would land outside the destination while every per-file check said the path
  // was clean.  Measured by a review (2026-12-04): an external `agentq` client
  // was overwritten and the command exited 0.
  if (nestedLinks.length > 0) {
    fail(
      'refusing to write through a symbolic link: destination contains ' +
        nestedLinks.join(', ')
    );
  }

  // SAFETY GATE.  Pruning deletes regular files in the destination tree, so a
  // mistyped `--dest` (a HOME, a project root) must never turn into data loss.
  // Only prune a directory that ALREADY looks like a previously installed Skill
  // -- i.e. it has a regular SKILL.md at its root BEFORE this copy.  A brand-new
  // destination has no old files to remove anyway, and a wrong destination has
  // no SKILL.md, so both correctly skip pruning.  Measured 2026-12-01: without
  // this gate a --dest pointing at a directory with an unrelated file deleted
  // that file.
  const skillMarker = path.join(destination, 'SKILL.md');
  let pruneAllowed = false;
  try {
    pruneAllowed = fs.lstatSync(skillMarker).isFile();
  } catch (error) {
    if (error.code !== 'ENOENT') fail('cannot inspect ' + skillMarker + ': ' + error.message);
  }

  for (const file of files) {
    const target = destinationPath(destination, file);
    fs.mkdirSync(path.dirname(target), { recursive: true });
    // `copyFileSync` opens the destination with O_TRUNC, which FOLLOWS a
    // symbolic link: a `SKILL.md -> ~/.ssh/authorized_keys` planted in the
    // destination would be overwritten with the package's bytes instead of
    // being replaced, and nothing in the output said so (measured 2026-12-03).
    // The destination belongs to the user, so refuse rather than unlink: a
    // symlink there is either deliberate or an attack, and neither is this
    // command's to destroy.
    let existing = null;
    try {
      existing = fs.lstatSync(target);
    } catch (error) {
      if (error.code !== 'ENOENT') fail('cannot inspect ' + target + ': ' + error.message);
    }
    if (existing && existing.isSymbolicLink()) {
      fail('refusing to write through a symbolic link: ' + target);
    }
    // `fs.copyFileSync` copies bytes only -- no newline or encoding conversion
    // happens here, which is what keeps the two canonical server copies
    // byte-identical after a copy.
    fs.copyFileSync(path.join(packageRoot, file), target);
  }
  // Remove files LEFT OVER from an older Skill version.  The loop above only
  // writes the current 30 files; without this, a file deleted from a later
  // release stays in the global Skill directory forever, and `--check` reports
  // it as drift -- but nobody runs --check automatically after a copy.  Measured
  // 2026-12-01: planting OLD-README.md and an obsolete asset in the destination
  // survived a copy and only `agentq-skill --check` noticed them.
  //
  // Safety: walk only the subtree this package OWNS (`skill/`), never follow a
  // symlink, and only unlink REGULAR files not present in this package.  The
  // destination leaf itself is already rejected if it is a symlink; nested
  // symlinks get the same treatment here so a planted link cannot make us delete
  // something outside the Skill directory.
  const packagedRelative = new Set(files.map((file) => file.slice(SKILL_PREFIX.length)));
  const prune = (absolute, relative) => {
    let entries;
    try {
      entries = fs.readdirSync(absolute, { withFileTypes: true });
    } catch (error) {
      if (error.code === 'ENOENT') return;
      fail('cannot inspect ' + absolute + ': ' + error.message);
    }
    for (const entry of entries) {
      const childRelative = relative === '' ? entry.name : relative + '/' + entry.name;
      const childAbsolute = path.join(absolute, entry.name);
      if (entry.isSymbolicLink()) {
        fail('refusing to prune a symlink in the Skill directory: ' + childAbsolute);
      }
      if (entry.isDirectory()) {
        prune(childAbsolute, childRelative);
      } else if (entry.isFile() && !packagedRelative.has(childRelative)) {
        fs.unlinkSync(childAbsolute);
        if (!quiet) {
          process.stderr.write(PROGRAM + ': removed obsolete file: ' + childRelative + '\n');
        }
      }
    }
  };
  if (pruneAllowed) prune(destination, '');

  for (const file of EXECUTABLE) fs.chmodSync(destinationPath(destination, file), 0o755);

  // The canonical pair is the package's own hard invariant; re-checking it here
  // costs one comparison and turns a corrupted copy or a mangled tarball into a
  // loud failure at the moment it happens.
  const left = destinationPath(destination, 'skill/assets/unix/agentq-server');
  const right = destinationPath(destination, 'skill/assets/windows-git-bash/agentq');
  if (!fs.readFileSync(left).equals(fs.readFileSync(right))) {
    fail('the two canonical server copies differ after the copy: ' + destination);
  }

  if (!quiet) {
    process.stdout.write(
      PROGRAM + ': copied ' + files.length + ' files to ' + destination + ' (SKILL.md is at its root)\n' +
      PROGRAM + ': this is not a deployment. Stage the platform directory on the target host and run its installer.\n'
    );
  }
  return 0;
}

process.exitCode = main(process.argv.slice(2));
