Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:Program = Split-Path -Leaf $PSCommandPath

# Top-level trap, the same shape the launcher got in 0.1.15.  A `throw` that
# escapes a -File script exits 1 with a CLIXML stack trace on stderr, which is
# indistinguishable from "the task failed" to a caller and is NOT the contract's
# 2 for a client-side configuration problem -- the POSIX twin answers the same
# conditions with 2 and an `agentq:` line.  Reachable surfaces, all before any
# exit-2 site runs: Resolve-CurrentWindowsUserProfile (5 throws: missing SID,
# unreadable ProfileList key, empty/missing profile directory, reparse profile,
# ACL read failure) is called at script scope a few lines below; New-FileTree /
# New-TemporaryPath throw on UnauthorizedAccessException and on an identity that
# cannot be recorded, and Invoke-SshLogged re-throws by design "so its caller can
# decide" -- no caller decided.
#
# A trap does NOT intercept `exit`: the deliberate exit sites (Stop-AgentQ,
# every `exit <probe code>`) keep their exact codes -- measured for the launcher
# on real PS 5.1.  Setting $script:Program first keeps the prefix right even
# when the throw predates the later assignments.
#
# KNOWN BOUNDARY -- hard termination leaves its temporary files behind.  The
# POSIX clients install `trap ... cleanup_client_runtime; exit 130` for
# HUP/INT/TERM, so a supervisor killing the client removes the whole 0700
# temporary directory.  PowerShell has no equivalent that this client can rely
# on: `trap` does not intercept `exit`, and on pwsh-on-Unix SIGTERM ends the
# process without running a `finally` (measured 2026-12-10 in a review: the
# POSIX twin delivered 130 and no residue under the same signal, this client
# delivered 143 and left `agentq-ssh-*.tmp` in the shared temporary directory).
# Two things keep that boundary from becoming a hole, and both are asserted
# rather than assumed: New-TemporaryPath narrows each file to 0600 on Unix
# (smoke/12 runs the real function and checks the mode), and the files carry
# ssh diagnostics and the remote command's stderr -- not credentials.  Reclaiming
# by PID prefix was considered and rejected: it would delete another concurrent
# session's live files for the same reason it would delete a stale one.
trap {
    [Console]::Error.WriteLine("$($script:Program): $($_.Exception.Message)")
    exit 2
}

function Test-NonReparseWindowsProfilePath {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $false
    }

    try {
        $fullPath = [System.IO.Path]::GetFullPath($Path)
        $item = Get-Item -LiteralPath $fullPath -Force -ErrorAction Stop
    } catch {
        return $false
    }
    if (!$item.PSIsContainer -or (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
        return $false
    }

    $parent = [System.IO.Directory]::GetParent($fullPath)
    while ($null -ne $parent) {
        $parentItem = Get-Item -LiteralPath $parent.FullName -Force -ErrorAction SilentlyContinue
        if ($null -eq $parentItem -or !$parentItem.PSIsContainer -or
            (($parentItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
            return $false
        }
        $parent = $parent.Parent
    }
    return $true
}

function Resolve-CurrentWindowsUserProfile {
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        try {
            $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
            if (($null -eq $identity) -or ($null -eq $identity.User)) {
                throw "Windows user SID is unavailable"
            }
            $accountName = $identity.Name
            $profileKey = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$($identity.User.Value)"
            $userProfile = (Get-ItemProperty -LiteralPath $profileKey -Name ProfileImagePath -ErrorAction Stop).ProfileImagePath
            $userProfile = [Environment]::ExpandEnvironmentVariables([string]$userProfile)
            $profileItem = if ([string]::IsNullOrWhiteSpace($userProfile)) {
                $null
            } else {
                Get-Item -LiteralPath $userProfile -Force -ErrorAction SilentlyContinue
            }
            if ([string]::IsNullOrWhiteSpace($userProfile) -or ($null -eq $profileItem) -or !$profileItem.PSIsContainer) {
                throw "Windows user profile is unavailable for $($identity.Name)"
            }
            if (!(Test-NonReparseWindowsProfilePath -Path $userProfile)) {
                throw "Windows user profile path is not a regular non-reparse directory: $userProfile"
            }
            $acl = Get-Acl -LiteralPath $userProfile -ErrorAction Stop
            $hasUserAccess = @($acl.Access | Where-Object {
                $_.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Allow -and
                (($_.IdentityReference.Value -eq $accountName) -or ($_.IdentityReference.Value -eq $identity.User.Value)) -and
                (($_.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::Modify) -ne 0)
            }).Count -gt 0
            if (!$hasUserAccess) {
                throw "Windows user profile is not writable by $accountName"
            }
            return [System.IO.Path]::GetFullPath($userProfile)
        } catch {
            throw "Unable to resolve the current Windows user profile from the process SID: $($_.Exception.Message)"
        }
    }

    foreach ($candidate in @($env:USERPROFILE, $HOME)) {
        if (![string]::IsNullOrWhiteSpace($candidate)) {
            return [System.IO.Path]::GetFullPath($candidate)
        }
    }
    throw "User profile is unavailable"
}

function Test-NonReparseWindowsFilePath {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $false
    }
    try {
        $fullPath = [System.IO.Path]::GetFullPath($Path)
        if ([Environment]::OSVersion.Platform -eq [PlatformID]::Unix) {
            foreach ($systemAlias in @('/var', '/tmp')) {
                $aliasItem = Get-Item -LiteralPath $systemAlias -Force -ErrorAction SilentlyContinue
                $privateAlias = Join-Path '/private' $systemAlias.TrimStart('/')
                $privateAliasItem = Get-Item -LiteralPath $privateAlias -Force -ErrorAction SilentlyContinue
                if ($null -ne $aliasItem -and
                    (($aliasItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) -and
                    $null -ne $privateAliasItem -and $privateAliasItem.PSIsContainer -and
                    ($fullPath -eq $systemAlias -or $fullPath.StartsWith("$systemAlias/", [System.StringComparison]::Ordinal))) {
                    $fullPath = '/private' + $fullPath
                    break
                }
            }
        }
        $item = Get-Item -LiteralPath $fullPath -Force -ErrorAction Stop
    } catch {
        return $false
    }
    if ($item.PSIsContainer -or (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
        return $false
    }

    $parent = [System.IO.Directory]::GetParent($fullPath)
    while ($null -ne $parent) {
        $parentItem = Get-Item -LiteralPath $parent.FullName -Force -ErrorAction SilentlyContinue
        if ($null -eq $parentItem -or !$parentItem.PSIsContainer -or
            (($parentItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
            return $false
        }
        $parent = $parent.Parent
    }
    return $true
}

$script:UserProfileDirectory = Resolve-CurrentWindowsUserProfile
# IsNullOrEmpty, NOT IsNullOrWhiteSpace and NOT a `$null -ne` test, for every
# AGENTQ_* variable that names a value (a path, a program, an enumerated
# switch).  The POSIX twin resolves these with `[ -n ]` / `${VAR:-default}`,
# which substitute for EMPTY: a whitespace-only value is SET there and goes on
# to its normal validation, an empty one means "use the default".  This client
# must match both halves.  With IsNullOrWhiteSpace the same environment meant
# "unset" here and "set, refuse" there -- measured 2026-11-05 on the 0.1.19
# assets, the sharpest row being AGENTQ_CONFIG=' ': POSIX said "no SSH host
# configured" while this client read the DEFAULT config and connected to the
# host it named.  A `$null -ne` test would swing the other way and treat EMPTY
# as set -- smoke/12's `empty-means-default` / `config-empty` rows are the lock
# for that direction (measured 2026-11-18: they went red on exactly that
# change).  AGENTQ_HOST is the one exception in the OTHER direction: both
# clients document an ASCII-whitespace-only host as UNSET (it falls back to the
# configured host), which its read site below implements with
# Test-AsciiWhitespaceOnly -- NOT IsNullOrWhiteSpace, whose wider set would
# call a NBSP-only host unset here while the POSIX twin now hands it to ssh.
$script:ConfigPath = if (![string]::IsNullOrEmpty($env:AGENTQ_CONFIG)) {
    $env:AGENTQ_CONFIG
} else {
    Join-Path $script:UserProfileDirectory ".config\agentq\config"
}
$script:SubmitRetryAttempts = if (![string]::IsNullOrEmpty($env:AGENTQ_SUBMIT_RETRY_ATTEMPTS)) {
    $env:AGENTQ_SUBMIT_RETRY_ATTEMPTS
} else {
    "6"
}
$script:SubmitRetryDelay = if (![string]::IsNullOrEmpty($env:AGENTQ_SUBMIT_RETRY_DELAY)) {
    $env:AGENTQ_SUBMIT_RETRY_DELAY
} else {
    "2"
}
$script:OperationRetryAttempts = if (![string]::IsNullOrEmpty($env:AGENTQ_OPERATION_RETRY_ATTEMPTS)) {
    $env:AGENTQ_OPERATION_RETRY_ATTEMPTS
} else {
    "6"
}
$script:OperationRetryDelay = if (![string]::IsNullOrEmpty($env:AGENTQ_OPERATION_RETRY_DELAY)) {
    $env:AGENTQ_OPERATION_RETRY_DELAY
} else {
    "2"
}
$script:PlatformProbeTimeout = if (![string]::IsNullOrEmpty($env:AGENTQ_PLATFORM_PROBE_TIMEOUT)) {
    $env:AGENTQ_PLATFORM_PROBE_TIMEOUT
} else {
    "30"
}
# Validated by the same startup pass as the retry knobs: a configured-but-bad
# value must be REFUSED, not silently replaced by the default.  Read only when a
# cache entry is checked, a value that failed to parse would leave $ttl at its
# initial 604800 -- i.e. `AGENTQ_PLATFORM_PROBE_CACHE_TTL=abc` would quietly mean
# "seven days".  The POSIX twin has always refused it (is_bounded_positive_
# integer); measured 2026-10-21 that the two clients disagreed on exactly this
# variable, which is the kind of drift a user only notices on the platform they
# are not testing on.
$script:PlatformProbeCacheTtl = if (![string]::IsNullOrEmpty($env:AGENTQ_PLATFORM_PROBE_CACHE_TTL)) {
    $env:AGENTQ_PLATFORM_PROBE_CACHE_TTL
} else {
    "604800"
}
# Kept in step with the four version constants smoke/01 pins; the client
# carries its own copy because --version must answer without an SSH round trip.
$script:ClientVersion = "0.1.94"
# --stdin-script's payload must fit in ONE argv element on the TARGET, so the
# cap follows the target's Pueue command ceiling, not this machine's platform: a
# unix target takes up to 100000 base64 characters (the POSIX twin's
# MAX_ARG_STRLEN headroom), a Windows target 7800.  The Windows number is NOT
# CreateProcess's 32767 -- that was this constant's claim until 2026-11-12, and
# it is wrong: measured on a real Windows 10 target, Pueue stores the command in
# full (an 8256-character --stdin-script command came back byte-intact) and
# truncates it when pueued EXECUTES it, at 8191 characters of stored command
# (a 8160-character stored command ran, 8200 was cut and still exited 0).  The
# decode wrapper costs 156 characters around the base64, so the hard ceiling is
# 8191 - 156 = 8035; 7800 leaves 235 for whatever wrapper Pueue adds (its exact
# form was not read from source).  The full derivation is written out beside the
# POSIX twin's constants; smoke/14 pins the two numbers together.  Resolved per submission against the probed remote
# platform; see the submit arm.  Fixed 2026-10-16: a single constant applied the
# Windows cap to every target, refusing a 60K script to a unix host with a
# message that blamed the wrong limit.
$script:StdinScriptLimitUnix = 100000
$script:StdinScriptLimitWindows = 7800
# The LOCAL limit, which is the one that actually bites.
#
# The unix-target payload is base64 TWICE before it reaches ssh: once by the
# submit arm (the script itself) and once by New-UnixRemoteInvocation (the
# whole remote command, to survive PowerShell 5.1's argument quoting).  Both
# copies ride ONE argv element of the LOCAL ssh.exe, and the platform's own
# command-line limit then applies:
#
#   Windows  -- CreateProcess caps the WHOLE command line at 32767 characters
#   Linux    -- one argv element is capped at MAX_ARG_STRLEN = 131072
#   macOS    -- one argv element is capped at kern.argmax = 262144
#
# The outer base64 already costs 4/3 of the inner one, so a payload of N base64
# characters needs about 1.78*N on the local command line.
#
# Measured 2026-10-22 with this repo's own stub ssh: an 8-byte script produced
# a 750-character local argv (17 elements), of which the two base64 layers
# were 16 -- so the fixed overhead is about 734 characters.  On Windows that
# leaves 32767 - 734 = 32033 characters, i.e. about 24000 inner base64
# characters (13.5 KB of raw script).  The declared unix limit was 100000 --
# 4.2x more than Windows can transmit -- so scripts between 13.5 KB and 75 KB
# were ACCEPTED here and then failed at the local process launch, which
# surfaces as an unclassified exit 1 with the diagnostic redacted.
#
# The non-Windows value is the CONSERVATIVE of the two POSIX limits (Linux's
# 131072), so the same payload is accepted or refused identically wherever this
# client runs.
$script:LocalCommandLineLimit = if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
    32767
} else {
    131072
}
$script:LocalCommandLineFixedOverhead = 734
$script:RemotePlatform = if (![string]::IsNullOrEmpty($env:AGENTQ_REMOTE_PLATFORM)) {
    $env:AGENTQ_REMOTE_PLATFORM
} else {
    "auto"
}
$script:SshPath = $null
$script:TargetHost = $null
# Credential source for ssh password authentication.  Empty keeps BatchMode=yes
# exactly as it always was: fail fast, never wait for input.  A non-empty value
# switches ssh to BatchMode=no plus an askpass program.
#
# This is NOT the POSIX design transplanted, but it is closer than it looks.  On
# Windows ssh has no terminal to prompt on, so an askpass program is mandatory:
# with no console its readpassphrase() reads the CONSOLE via _getwch() and blocks
# forever instead of failing, which would hang an unattended queue.  Askpass is
# therefore the ONLY source this platform offers: see Resolve-CredentialSource.
# Like the POSIX client, the program is reached through SSH_ASKPASS_REQUIRE=force
# -- without it ssh never invokes the program at all (there is no DISPLAY on
# Windows, so it has no other trigger) and blocks on the console instead.
$script:CredentialSource = ""
$script:CredentialOptionLines = @()

function Show-Usage {
    param([switch]$ToStandardError)
    # stdout is the DATA channel and stderr is the DIAGNOSTIC channel -- the
    # whole redaction policy in SKILL.md is built on that split, and the POSIX
    # twin honours it (`usage` on stdout for --help, `usage >&2` for a bad
    # invocation).  Printing usage to stdout on the ERROR path put the banner in
    # the caller's captured result and left stderr empty: measured 2026-10-28,
    # `agentq.ps1` with no arguments gave stdout 2673 B / stderr 0 B where the
    # POSIX client gave stdout 0 B / stderr 2596 B.  The twin differential in
    # smoke/12 could not see it because its fragment check reads both streams
    # together.
    $writer = if ($ToStandardError) { [Console]::Error } else { [Console]::Out }
    $writer.WriteLine(@"
Usage:
  $($script:Program) [--host <ssh-host>] submit --workdir <remote-directory> [--label <label>] [--request-id <id>] -- <command> [arguments...]
  $($script:Program) [--host <ssh-host>] submit --workdir <remote-directory> [--label <label>] [--request-id <id>] --stdin-script < script
  $($script:Program) [--host <ssh-host>] lookup <request-id>
  $($script:Program) [--host <ssh-host>] status [--summary | --task <task-id>]
  $($script:Program) [--host <ssh-host>] logs <task-id> [--tail <line-count|all>]
  $($script:Program) [--host <ssh-host>] cancel <task-id>
  $($script:Program) [--host <ssh-host>] wait <task-id> [--timeout <seconds>]
  $($script:Program) [--host <ssh-host>] remove <task-id> | --label <label> --confirm
  $($script:Program) [--host <ssh-host>] doctor [--full]
  $($script:Program) --version

  doctor starts the pueued service if it is not running; it is NOT read-only.

Environment:
  AGENTQ_HOST                      Default SSH host when --host is omitted.
  AGENTQ_CONFIG                    Optional config file containing AGENTQ_HOST.
  AGENTQ_ASKPASS                   Program that prints the SSH password; enables
                                   password authentication.  Must be exactly one
                                   executable path: ssh executes the whole value as
                                   a single file name, so arguments and quotes are
                                   NOT supported.  A shebang script works on Git
                                   Bash's ssh; a .cmd or .ps1 does not.
  AGENTQ_PASSWORD                  SSH password as an environment variable.
                                   POSIX only; refused on Windows.
  AGENTQ_SUBMIT_RETRY_ATTEMPTS     Confirmed transport retries for submit.
  AGENTQ_SUBMIT_RETRY_DELAY        Delay in seconds between submit retries.
  AGENTQ_OPERATION_RETRY_ATTEMPTS  Confirmed transport retries for safe operations.
  AGENTQ_OPERATION_RETRY_DELAY     Delay in seconds between safe-operation retries.
  AGENTQ_PLATFORM_PROBE_TIMEOUT    Read-only platform/launcher probe limit in seconds.
  AGENTQ_PLATFORM_PROBE_CACHE      on (default) caches the resolved platform per
                                   host for 7 days; off probes every run.
  AGENTQ_PLATFORM_PROBE_CACHE_TTL  Cache lifetime in seconds; default 604800.
  AGENTQ_PLATFORM_CACHE_DIR        Directory holding the platform cache;
                                   defaults to %USERPROFILE%\.config\agentq.
  AGENTQ_WAIT_TIMEOUT              Default wait --timeout in seconds; the wait
                                   flag overrides it.
  AGENTQ_SSH                       OpenSSH client path; defaults to ssh.exe found on PATH.
  AGENTQ_REMOTE_PLATFORM           auto, unix, or windows; defaults to auto.
"@)
}

function Stop-AgentQ {
    param([string]$Message)

    [Console]::Error.WriteLine("$($script:Program): $Message")
    exit 2
}

function Test-PositiveInteger {
    param([string]$Value)

    return ($Value -cmatch '\A[1-9][0-9]*\z')
}

function Convert-ToPositiveInt32 {
    param(
        [string]$Value,
        [string]$Name
    )

    if (!(Test-PositiveInteger -Value $Value)) {
        Stop-AgentQ "$Name must be a positive 32-bit integer"
    }

    [long]$parsed = 0
    try {
        $parsed = [long]::Parse($Value, [System.Globalization.CultureInfo]::InvariantCulture)
    } catch {
        Stop-AgentQ "$Name must be a positive 32-bit integer"
    }
    if ($parsed -gt [int]::MaxValue) {
        Stop-AgentQ "$Name must be a positive 32-bit integer"
    }
    return [int]$parsed
}

function Test-PositiveIntegerOrAll {
    param([string]$Value)

    # -ceq, NOT -eq.  `all` is a VALUE the client forwards verbatim to the
    # server, and the server compares it with `[ "$2" = all ]` -- case-SENSITIVE.
    # With -eq this accepted `--tail ALL` locally and forwarded it, so the user
    # paid an SSH round trip to be told what the POSIX twin says immediately and
    # locally with exit 2.  Measured 2026-10-27 on the same input: 2 there before
    # any connection, and here past the local check, reaching ssh (255 against a
    # stub whose connection always fails).  The option TOKENS above stay
    # case-insensitive -- `-eq` is right for those; they are consumed by the
    # client.  This value is not.
    return (($Value -ceq "all") -or (Test-PositiveInteger -Value $Value))
}

function Test-TaskId {
    param([string]$Value)

    return ($Value -cmatch '\A[0-9]+\z')
}

function Convert-ToCanonicalTaskIdString {
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) {
        return $null
    }

    $typeName = $Value.GetType().FullName
    $invariantCulture = [System.Globalization.CultureInfo]::InvariantCulture
    switch ($typeName) {
        { $_ -in @(
                "System.Byte", "System.SByte", "System.Int16", "System.UInt16",
                "System.Int32", "System.UInt32", "System.Int64", "System.UInt64"
        ) } {
            if ($Value -lt 0) {
                return $null
            }
            if ($Value -eq 0) {
                return "0"
            }
            return ([System.IFormattable]$Value).ToString("0", $invariantCulture).TrimStart('0')
        }
        "System.Numerics.BigInteger" {
            if ($Value -lt 0) {
                return $null
            }
            if ($Value -eq 0) {
                return "0"
            }
            return ([System.IFormattable]$Value).ToString("0", $invariantCulture).TrimStart('0')
        }
        "System.Decimal" {
            [decimal]$decimalValue = $Value
            if ($decimalValue -lt 0 -or [decimal]::Truncate($decimalValue) -ne $decimalValue) {
                return $null
            }
            if ($decimalValue -eq 0) {
                return "0"
            }
            return $decimalValue.ToString("0", $invariantCulture).TrimStart('0')
        }
        "System.Double" {
            [double]$doubleValue = $Value
            $maxSafeInteger = 9007199254740991
            if ([double]::IsNaN($doubleValue) -or [double]::IsInfinity($doubleValue) -or
                $doubleValue -lt 0 -or [math]::Floor($doubleValue) -ne $doubleValue -or
                $doubleValue -gt $maxSafeInteger) {
                return $null
            }
            if ($doubleValue -eq 0) {
                return "0"
            }
            return $doubleValue.ToString("0", $invariantCulture).TrimStart('0')
        }
        "System.Single" {
            [double]$singleValue = $Value
            $maxSafeInteger = 9007199254740991
            if ([double]::IsNaN($singleValue) -or [double]::IsInfinity($singleValue) -or
                $singleValue -lt 0 -or [math]::Floor($singleValue) -ne $singleValue -or
                $singleValue -gt $maxSafeInteger) {
                return $null
            }
            if ($singleValue -eq 0) {
                return "0"
            }
            return $singleValue.ToString("0", $invariantCulture).TrimStart('0')
        }
        default {
            return $null
        }
    }
}

function Test-TaskIdMatch {
    param(
        [AllowNull()][object]$Actual,
        [string]$Expected
    )

    if ([string]::IsNullOrEmpty($Expected)) {
        return $true
    }
    if (!(Test-TaskId -Value $Expected)) {
        return $false
    }

    $canonicalExpected = $Expected.TrimStart('0')
    if ([string]::IsNullOrEmpty($canonicalExpected)) {
        $canonicalExpected = "0"
    }
    $canonicalActual = Convert-ToCanonicalTaskIdString -Value $Actual
    if ($null -eq $canonicalActual) {
        return $false
    }
    if ([string]::IsNullOrEmpty($canonicalActual)) {
        $canonicalActual = "0"
    }
    return $canonicalActual -ceq $canonicalExpected
}

function Test-RequestId {
    param([string]$Value)

    # `-cmatch` and `\A`/`\z`, not `-match` and `^`/`$`:
    #  * `-match` is case-INSENSITIVE by language rule, so U+212A (KELVIN SIGN)
    #    and U+0130 (LATIN CAPITAL I WITH DOT ABOVE) satisfied `[A-Za-z]` and
    #    the id went on to ssh while the POSIX twin and the server refused it
    #    (measured 2026-11-09 on pwsh 7.5.4).
    #  * `$` also matches BEFORE a trailing newline, so 16 letters plus LF
    #    passed; POSIX `case` and the server's byte set reject it.
    return (($Value -cmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{15,127}\z'))
}

function Read-AgentQConfigFile {
    param([string]$Path)

    Assert-NonReparseConfigFilePath -Path $Path

    $maximumConfigBytes = 4096
    $stream = $null
    try {
        $stream = [System.IO.File]::Open(
            $Path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::Read
        )
        $buffer = [byte[]]::new($maximumConfigBytes + 1)
        $offset = 0
        while ($offset -lt $buffer.Length) {
            $readCount = $stream.Read($buffer, $offset, $buffer.Length - $offset)
            if ($readCount -eq 0) {
                break
            }
            $offset += $readCount
        }
    } catch {
        throw "AgentQ config file could not be read"
    } finally {
        if ($null -ne $stream) {
            $stream.Dispose()
        }
    }

    if ($offset -gt $maximumConfigBytes) {
        throw "AgentQ config file exceeded the fixed limit of $maximumConfigBytes bytes"
    }

    try {
        $utf8EncodingInUse = $true
        if ($offset -ge 3 -and $buffer[0] -eq 0xEF -and $buffer[1] -eq 0xBB -and $buffer[2] -eq 0xBF) {
            $encoding = [System.Text.UTF8Encoding]::new($true, $true)
            $contentOffset = 3
        } elseif ($offset -ge 2 -and $buffer[0] -eq 0xFF -and $buffer[1] -eq 0xFE) {
            $encoding = [System.Text.UnicodeEncoding]::new($false, $true, $true)
            $contentOffset = 2
            $utf8EncodingInUse = $false
        } elseif ($offset -ge 2 -and $buffer[0] -eq 0xFE -and $buffer[1] -eq 0xFF) {
            $encoding = [System.Text.UnicodeEncoding]::new($true, $true, $true)
            $contentOffset = 2
            $utf8EncodingInUse = $false
        } else {
            $encoding = [System.Text.UTF8Encoding]::new($false, $true)
            $contentOffset = 0
        }
        # A NUL byte in a UTF-8 config: POSIX refuses it ("text syntax is
        # required") because a NUL can hide content from a line reader, while
        # .NET decodes U+0000 happily, so this client used the host out of a
        # file its twin rejected.  Measured 2026-11-04: identical file, POSIX
        # exit 2 / here 255.  Scanned only for the UTF-8 branches -- a UTF-16
        # file is full of NUL bytes by construction and is handled above.
        #
        # The refusal is raised OUTSIDE the try: a throw inside it is caught by
        # the `catch` below and rewritten into the generic "returned invalid
        # encoding", which is exactly the wrong-subject diagnostic this round
        # exists to remove (measured 2026-11-04: the operator saw the encoding
        # message and no mention of NUL).
        $nulFound = $utf8EncodingInUse -and
            [Array]::IndexOf($buffer, [byte]0, $contentOffset, $offset - $contentOffset) -ge 0
        if ($nulFound) {
            $decoded = $null
        } else {
            $decoded = $encoding.GetString($buffer, $contentOffset, $offset - $contentOffset)
        }
    } catch {
        throw "AgentQ config file returned invalid encoding"
    }
    if ($nulFound) {
        throw "AgentQ config file contains NUL bytes; text syntax is required"
    }
    return $decoded
}

function Test-AsciiWhitespaceOnly {
    # The blank test for a HOST, spelled as the ASCII byte set for the same
    # reason `--workdir` is: .NET's `\s` and IsNullOrWhiteSpace also match
    # U+0085, NBSP and U+3000, while the POSIX twin strips the explicit byte
    # list ` \t\n\r\f\v` and asks whether anything remains.  Anything outside
    # that list is a VALUE on both clients -- ssh gets it and decides.  Before
    # 0.1.35 this side used IsNullOrWhiteSpace and the POSIX side a locale
    # `[[:space:]]` shape test, so the same argv got THREE answers: measured
    # 2026-11-19, a NBSP-only host exited 255 on POSIX under LC_ALL=C, 2 on
    # POSIX under en_US.UTF-8, and 2 here.
    param([AllowNull()][AllowEmptyString()][string]$Value)

    if ($null -eq $Value) {
        return $true
    }
    return ($Value -match '^[ \t\n\r\f\v]*$')
}

function Remove-TrailingNewlines {
    # Only `\n` and `\r`: the POSIX twin's probe output passes through `$( )`,
    # which strips trailing NEWLINE characters and nothing else.  .NET's
    # TrimEnd() with no argument removes ALL whitespace, so a payload ending in
    # a TAB or a NBSP kept that character on POSIX (and then failed the exact
    # comparison) while this side silently dropped it and matched -- measured
    # 2026-11-20: `agentq-windows<TAB>` was exit 2 on POSIX and 0 here.
    param([AllowNull()][AllowEmptyString()][string]$Value)

    if ($null -eq $Value) {
        return $Value
    }
    return $Value.TrimEnd([char[]]@("`n", "`r"))
}

function Get-ConfiguredHost {
    $configItem = Get-Item -LiteralPath $script:ConfigPath -Force -ErrorAction SilentlyContinue
    if ($null -eq $configItem) {
        return ""
    }

    $configuredHost = ""
    $configText = Read-AgentQConfigFile -Path $script:ConfigPath
    foreach ($line in @($configText -split "`r?`n")) {
        # `*`, not `+`: an EMPTY value is an assignment too.  Both
        # clients take the LAST matching line, so the quantifier decides what a
        # trailing `AGENTQ_HOST=` means.  With `+` this line did not match, the
        # earlier value survived, and the two clients resolved the SAME config
        # to different hosts -- measured 2026-10-27: a file holding
        # `AGENTQ_HOST=first-host` then `AGENTQ_HOST=` made the POSIX client
        # refuse with exit 2 ("no SSH host configured") while this one connected
        # to first-host.  Blanking the line is how a user unsets a host; the
        # fail-closed answer is the POSIX one.
        # The character class is the ASCII byte set, NOT `\s`: .NET's `\s` also
        # matches NBSP and U+3000, so `AGENTQ_HOST=a<NBSP>b` failed to match here
        # and the line was ignored, while the POSIX twin's `LC_ALL=C` sed reads
        # NBSP as a value and connected to `a<NBSP>b` -- measured 2026-11-19,
        # same config file, exit 255 there and 2 here.  A value containing real
        # ASCII whitespace is still disqualified on both sides.
        if ($line -cmatch '\AAGENTQ_HOST=([^ \t\n\r\f\v]*)\z') {
            $configuredHost = $Matches[1]
        }
    }
    return $configuredHost
}

# Refuse rather than silently fall back to key-only authentication: a silent
# fallback would leave the operator believing a password was being used.
function Stop-Credential {
    param([string]$Message)

    [Console]::Error.WriteLine("$($script:Program): $Message")
    [Console]::Error.WriteLine("$($script:Program): refusing to run; clear the credential variable to go back to key-only authentication")
    exit 2
}

# Resolve the credential source.  Validation happens here, before anything
# reaches ssh -- including the platform probe, which is itself an ssh call that
# runs before operation dispatch.
function Resolve-CredentialSource {
    if (![string]::IsNullOrEmpty($env:AGENTQ_ASKPASS)) {
        $program = $env:AGENTQ_ASKPASS
        # ssh executes the WHOLE SSH_ASKPASS value as a SINGLE file name.  There
        # is no shell in between and no word splitting, so the value is legal
        # exactly when it names an existing executable file -- spaces and all: a
        # path under "Program Files" works, while "<path> --flag" and
        # "<path>" (quoted) do not.  The test is the FILE SYSTEM, not the
        # characters; rejecting anything containing a space would refuse good
        # paths.  Measured on a real Windows host (Git Bash MSYS ssh 9.9p1) and
        # confirmed locally (OpenSSH 10.3p1):
        #   <path with space>       -> authenticates (rc=0)
        #   <path> --flag           -> fails
        #   "<path>"                -> fails
        #   "cmd.exe /c helper.cmd" -> ssh_askpass: exec(...): No such file or directory
        # A ".ps1"/".cmd" therefore cannot be the program itself.
        #
        # Validating only the FIRST token (as an earlier revision did, when the
        # "cmd.exe /c" shape was believed to work) accepted values ssh can never
        # exec, and the failure surfaced as a connection timeout -- pointing the
        # operator at the network instead of at the credential setting.
        if (!(Test-NonReparseWindowsFilePath -Path $program)) {
            # Only diagnose the shape when the whole value really is not a file;
            # otherwise the file is fine and the problem is something else.
            if ($program.Contains('"') -or $program.Contains(' ')) {
                Stop-Credential ("AGENTQ_ASKPASS must be a single executable path with no arguments and no quotes; " +
                    "ssh executes the whole value as one file name, so neither is supported: $program")
            }
            Stop-Credential "AGENTQ_ASKPASS is not a regular non-reparse file: $program"
        }

        if (![string]::IsNullOrEmpty($env:AGENTQ_PASSWORD)) {
            Stop-Credential "AGENTQ_ASKPASS and AGENTQ_PASSWORD are both set; set only one"
        }
        # Same rule for the prompt source, and for the same reason the POSIX twin
        # gives: with an askpass program configured the prompt is silently
        # unreachable, and silently ignoring a credential setting is exactly what
        # Stop-Credential exists to refuse.  Measured 2026-10-21: with both set,
        # POSIX exited 2 with this message while this client accepted the pair
        # and used askpass -- so the same environment meant "ambiguous, fix it"
        # on one platform and "fine" on the other.  The refusal has a second,
        # Windows-specific justification: AGENTQ_PASSWORD_PROMPT is not supported
        # here at all, so a user who set it clearly expected it to be used.
        if (![string]::IsNullOrEmpty($env:AGENTQ_PASSWORD_PROMPT)) {
            Stop-Credential "AGENTQ_ASKPASS and AGENTQ_PASSWORD_PROMPT are both set; set only one"
        }

        # Windows has no execute bit, so nothing here answers what the POSIX
        # twin answers with `[ -x ]`.  What CAN be answered is whether the
        # program launches at all -- and leaving that unanswered made the twins
        # give DIFFERENT answers to the same input.  Measured 2026-12-02: a
        # regular non-executable askpass file gave POSIX exit 2 ("AGENTQ_ASKPASS
        # is not executable") before any ssh call, while this client accepted it
        # and forwarded the request to ssh.  PLAN.md recorded that divergence as
        # "not fixed and not measured"; this is the measurement and the fix.
        #
        # The probe is a REAL LAUNCH with a harmless prompt argument, because an
        # askpass program has no `--version`-style argument it must honour the
        # way ssh honours `-V`.  It costs one process and touches no remote host,
        # and it is the same shape Resolve-SshPath uses for AGENTQ_SSH.
        #
        # `$($program)` rather than `$program:` -- a colon there would parse as
        # a drive-qualified variable.
        # A SHEBANG script is exempt from the launch probe.  CreateProcess
        # (which is what this probe uses) cannot run a `#!/bin/sh` file, but the
        # ssh that actually executes askpass may well be able to: CLAUDE.md
        # records a real-host measurement on Git Bash's MSYS ssh 9.9p1 where a
        # shebang script "can execute normally", while `cmd.exe /c helper.cmd`
        # fails.  So probing such a file would answer the NATIVE-OpenSSH
        # question and false-reject a configuration that works.  Measured
        # 2026-12-02 on the CI windows job: without this exemption, smoke/12's
        # two well-formed askpass cases (plain and space, both shebang scripts)
        # were refused before ssh and the job went red -- the probe rejecting a
        # working setup, which is worse than the late 255 it was meant to
        # prevent.  Only files that are not shebang scripts are launched, which
        # is exactly the shape the divergence was about.
        $askPassIsShebang = $false
        try {
            $probeBytes = New-Object byte[] 2
            $probeStream = [System.IO.File]::OpenRead([System.IO.Path]::GetFullPath($program))
            try {
                $read = $probeStream.Read($probeBytes, 0, 2)
                if (($read -eq 2) -and ($probeBytes[0] -eq 0x23) -and ($probeBytes[1] -eq 0x21)) {
                    $askPassIsShebang = $true
                }
            } finally {
                $probeStream.Dispose()
            }
        } catch {
            # Unreadable here is not fatal: the launch probe below reports it
            # through Stop-Credential with the real reason.
            $askPassIsShebang = $false
        }
        $askPassProbeError = $null
        $askPassProbe = $null
        if (!$askPassIsShebang) {
            try {
                $askPassInfo = [System.Diagnostics.ProcessStartInfo]::new()
                $askPassInfo.FileName = [System.IO.Path]::GetFullPath($program)
                $askPassInfo.Arguments = '"AgentQ launch probe"'
                $askPassInfo.UseShellExecute = $false
                $askPassInfo.CreateNoWindow = $true
                $askPassInfo.RedirectStandardOutput = $true
                $askPassInfo.RedirectStandardError = $true
                # stdin must be a CLOSED pipe, not this process's stdin: an askpass
                # wrapper that reads to EOF would otherwise block until the budget
                # fires and a perfectly launchable program would be refused.  Same
                # measured hazard as the AGENTQ_SSH probe.
                $askPassInfo.RedirectStandardInput = $true
                $askPassProbe = [System.Diagnostics.Process]::Start($askPassInfo)
                [void]$askPassProbe.StandardOutput.ReadToEndAsync()
                [void]$askPassProbe.StandardError.ReadToEndAsync()
                $askPassProbe.StandardInput.Close()
                if (!$askPassProbe.WaitForExit(10000)) {
                    try { $askPassProbe.Kill() } catch { }
                    throw [System.TimeoutException]::new("did not exit within 10s")
                }
            } catch {
                if (($null -ne $askPassProbe) -and (!$askPassProbe.HasExited)) {
                    try { $askPassProbe.Kill() } catch { }
                }
                $askPassProbeError = $_.Exception.Message
            }
        }
        if ($null -ne $askPassProbeError) {
            Stop-Credential "AGENTQ_ASKPASS cannot be launched: $($program): $askPassProbeError"
        }

        $script:CredentialSource = "askpass"
        $script:AskPassProgram = $program
        return
    }

    if (![string]::IsNullOrEmpty($env:AGENTQ_PASSWORD)) {
        # Deliberately not supported on this platform, while it IS on POSIX.
        # AgentQ would have to write the secret somewhere ssh can read it, and
        # every available shape is worse than letting the user own it: a
        # temporary here has no cleanup mechanism to hook (this client has no
        # top-level trap), and a cmd.exe helper reading it back would corrupt any
        # password containing cmd metacharacters.  Neither can be measured
        # without a Windows host.  The askpass source has neither problem, so it
        # is the only one offered here.
        Stop-Credential "AGENTQ_PASSWORD is not supported on Windows; set AGENTQ_ASKPASS to a program that prints the password"
    }

    # "0" is the documented spelling for DISABLED (the POSIX twin treats it as
    # unset), so a shared environment must not fail here; any other non-empty
    # value is refused below.
    if (![string]::IsNullOrEmpty($env:AGENTQ_PASSWORD_PROMPT) -and $env:AGENTQ_PASSWORD_PROMPT -cne "0") {
        # Also not supported: Windows ssh reads the password from the console via
        # _getwch(), and with no console it blocks rather than failing -- so an
        # unattended call would hang forever instead of erroring.
        Stop-Credential "AGENTQ_PASSWORD_PROMPT is not supported on Windows; use AGENTQ_ASKPASS"
    }
}

# The askpass source is the ONLY credential source on this platform:
# AGENTQ_PASSWORD is refused in Resolve-CredentialSource (AgentQ cannot write
# the secret anywhere ssh reads it without the cleanup and metacharacter
# problems noted there).  So no temporary wrapper is created here -- ssh reads
# the secret from the user's own askpass program via SSH_ASKPASS_REQUIRE=force.
# (The POSIX client does build such a wrapper; this comment used to describe
# that mechanism, which does not exist in this file.)
function Get-CredentialSshOptions {
    if ($script:CredentialSource -eq "") {
        return @("-o", "BatchMode=yes")
    }
    return @("-o", "BatchMode=no", "-o", "NumberOfPasswordPrompts=1")
}

function Resolve-SshPath {
    if (![string]::IsNullOrEmpty($env:AGENTQ_SSH)) {
        $sshItem = Get-Item -LiteralPath $env:AGENTQ_SSH -Force -ErrorAction SilentlyContinue
        if ($null -eq $sshItem) {
            Stop-AgentQ "AGENTQ_SSH is not an executable file: $env:AGENTQ_SSH"
        }
        if (!(Test-NonReparseWindowsFilePath -Path $env:AGENTQ_SSH)) {
            Stop-AgentQ "AGENTQ_SSH is not a regular non-reparse file: $env:AGENTQ_SSH"
        }
        # Windows has no execute bit, so there is nothing to test here the way
        # the POSIX twin's `[ -x ]` does.  What CAN be answered -- and was not,
        # until 2026-10-21 -- is whether launching the file will work at all.
        # Without this, a directory-permission or extension problem reached
        # Start-Process, whose exception propagated out of Invoke-SshLogged
        # (it re-throws by design, so its caller can decide) with NO top-level
        # trap in this script: the client died with exit 1, a stack trace on
        # stderr and no controlled `agentq:` line -- while the POSIX twin
        # refused the same configuration at startup with exit 2.  Measured on
        # macOS pwsh: a non-executable regular file gave POSIX 2 and Windows 1.
        #
        # The probe is a real launch with an argument ssh rejects immediately,
        # so it costs no connection and touches no remote host.
        $probeError = $null
        # Declared before the try: the catch block inspects it, and under
        # StrictMode reading an unassigned variable throws -- which would turn
        # a controlled refusal into an uncaught throw.
        $probe = $null
        try {
            $probeInfo = [System.Diagnostics.ProcessStartInfo]::new()
            $probeInfo.FileName = [System.IO.Path]::GetFullPath($env:AGENTQ_SSH)
            $probeInfo.Arguments = "-V"
            $probeInfo.UseShellExecute = $false
            $probeInfo.CreateNoWindow = $true
            $probeInfo.RedirectStandardOutput = $true
            $probeInfo.RedirectStandardError = $true
            # stdin must be a CLOSED pipe, not this process's stdin.  A wrapper
            # that reads stdin to EOF before doing anything (a common shape for
            # ssh shims: `cat > /dev/null`) otherwise blocks forever, because a
            # redirected-from console stdin never reaches EOF -- the 10s budget
            # then fires and a perfectly launchable AGENTQ_SSH is refused.
            # Measured 2026-10-21 against this repo's own smoke/12 stub.
            $probeInfo.RedirectStandardInput = $true
            $probe = [System.Diagnostics.Process]::Start($probeInfo)
            # Asynchronous reads, THEN a bounded wait.  The first version read
            # both streams with ReadToEnd() before WaitForExit(10000), so a
            # file that ignores -V and never exits (a GUI program, a wrapper
            # waiting on input) hung the client forever and the 10s budget
            # never applied.  The tasks themselves are never awaited: the
            # probe only asks "does this launch and answer", and GetResult()
            # after Kill() could throw on a dead pipe.
            [void]$probe.StandardOutput.ReadToEndAsync()
            [void]$probe.StandardError.ReadToEndAsync()
            # Closing the write end gives the child EOF on stdin.
            $probe.StandardInput.Close()
            if (!$probe.WaitForExit(10000)) {
                try { $probe.Kill() } catch { }
                throw [System.TimeoutException]::new("did not exit within 10s of -V")
            }
        } catch {
            # A process that was started but overran its budget must not be
            # left running behind us.
            if (($null -ne $probe) -and (!$probe.HasExited)) {
                try { $probe.Kill() } catch { }
            }
            $probeError = $_.Exception.Message
        }
        if ($null -ne $probeError) {
            Stop-AgentQ "AGENTQ_SSH cannot be launched: $($env:AGENTQ_SSH): $probeError"
        }
        return [System.IO.Path]::GetFullPath($env:AGENTQ_SSH)
    }

    $command = Get-Command ssh.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $command) {
        $command = Get-Command ssh -ErrorAction SilentlyContinue | Select-Object -First 1
    }
    if ($null -eq $command) {
        Stop-AgentQ "OpenSSH client is required; install ssh.exe or set AGENTQ_SSH"
    }

    $path = $command.Source
    if ([string]::IsNullOrWhiteSpace($path)) {
        $path = $command.Path
    }
    if ([string]::IsNullOrWhiteSpace($path)) {
        Stop-AgentQ "OpenSSH client path is unavailable"
    }
    $sshItem = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if ($null -eq $sshItem) {
        Stop-AgentQ "OpenSSH client path is unavailable"
    }
    if (!(Test-NonReparseWindowsFilePath -Path $path)) {
        Stop-AgentQ "OpenSSH client path is unsafe: $path"
    }
    return [System.IO.Path]::GetFullPath($path)
}

function New-TemporaryPath {
    param([string]$Prefix)

    for ($attempt = 0; $attempt -lt 20; $attempt += 1) {
        $candidate = Join-Path ([System.IO.Path]::GetTempPath()) ("$Prefix-$PID-$([Guid]::NewGuid().ToString('N')).tmp")
        try {
            $stream = [System.IO.File]::Open(
                $candidate,
                [System.IO.FileMode]::CreateNew,
                [System.IO.FileAccess]::Write,
                [System.IO.FileShare]::None
            )
            $stream.Dispose()
            # Unix honours the ambient umask here, so under the common 022 this
            # file was group- and world-readable (measured 2026-12-10 on pwsh
            # 7.5.4/macOS: `-rw-r--r--`), while the POSIX client creates a 0700
            # private directory first and sshp.ps1 narrows the mode on the very
            # same [File]::Open.  The same file carries ssh `-E` diagnostics and
            # the remote command's stderr (Invoke-SshLogged), so on a multi-user
            # host "readable by everyone" is not the contract this client
            # states.  Windows inherits a per-user temp ACL; the narrowing is
            # Unix-only.
            #
            # Capability probe, NOT `$IsWindows`: that variable only exists in
            # PowerShell Core, and this client runs under Windows PowerShell 5.1
            # too (0.1.68 died exactly there calling SetUnixFileMode on .NET
            # Framework).  Asking the type what it can do needs no version check.
            $setUnixMode = [System.IO.File].GetMethods() |
                Where-Object { $_.Name -eq 'SetUnixFileMode' } |
                Where-Object {
                    $modeParameters = $_.GetParameters()
                    $modeParameters.Count -eq 2 -and
                        $modeParameters[0].ParameterType -eq [string]
                } |
                Select-Object -First 1
            if ($null -ne $setUnixMode -and
                [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Unix) {
                $unixModeType = $setUnixMode.GetParameters()[1].ParameterType
                # A typed object[] rather than `@(...)`: PowerShell wraps array
                # elements in PSObject and reflection's Invoke rejects it.
                $unixModeArguments = [object[]]::new(2)
                $unixModeArguments[0] = [string]$candidate
                $unixModeArguments[1] = [System.Enum]::Parse($unixModeType, 'UserRead, UserWrite')
                $setUnixMode.Invoke($null, $unixModeArguments) | Out-Null
            }
            try {
                Assert-NonReparseTemporaryFilePath -Path $candidate
            } catch {
                $identityFailureMessage = $_.Exception.Message
                if (!(Remove-SafeTemporaryFile -Path $candidate)) {
                    throw "$identityFailureMessage; temporary cleanup failed: $candidate"
                }
                throw
            }
            return $candidate
        } catch [System.IO.IOException] {
            continue
        }
    }
    throw "Unable to create a unique AgentQ temporary file for $Prefix"
}

function Test-NonReparseTemporaryFilePath {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $false
    }
    try {
        $fullPath = [System.IO.Path]::GetFullPath($Path)
        if ([Environment]::OSVersion.Platform -eq [PlatformID]::Unix) {
            foreach ($systemAlias in @('/var', '/tmp')) {
                $aliasItem = Get-Item -LiteralPath $systemAlias -Force -ErrorAction SilentlyContinue
                $privateAlias = Join-Path '/private' $systemAlias.TrimStart('/')
                $privateAliasItem = Get-Item -LiteralPath $privateAlias -Force -ErrorAction SilentlyContinue
                if ($null -ne $aliasItem -and
                    (($aliasItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) -and
                    $null -ne $privateAliasItem -and $privateAliasItem.PSIsContainer -and
                    ($fullPath -eq $systemAlias -or $fullPath.StartsWith("$systemAlias/", [System.StringComparison]::Ordinal))) {
                    $fullPath = '/private' + $fullPath
                    break
                }
            }
        }
        $item = Get-Item -LiteralPath $fullPath -Force -ErrorAction SilentlyContinue
        if ($null -ne $item) {
            if ($item.PSIsContainer -or
                (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
                return $false
            }
        }

        $parent = [System.IO.Directory]::GetParent($fullPath)
        if ($null -eq $parent) {
            return $false
        }
        while ($null -ne $parent) {
            $parentItem = Get-Item -LiteralPath $parent.FullName -Force -ErrorAction SilentlyContinue
            if ($null -eq $parentItem -or $parentItem.PSIsContainer -eq $false -or
                (($parentItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
                return $false
            }
            $parent = $parent.Parent
        }
        return $true
    } catch {
        return $false
    }
}

function Assert-NonReparseTemporaryFilePath {
    param([string]$Path)

    if (!(Test-NonReparseTemporaryFilePath -Path $Path)) {
        throw "Invalid AgentQ temporary file path; expected a regular non-reparse file: $Path"
    }
}

# The config path is not a temporary file, and a rejection must say so.  Using
# the temporary-file assertion above sent the operator looking at TMP/TEMP:
# measured 2026-11-04, a config under a symlinked directory printed
# `invalid AgentQ config: Invalid AgentQ temporary file path; ...` and named no
# config problem at all.  Same predicate, honest subject.
function Assert-NonReparseConfigFilePath {
    param([string]$Path)

    if (!(Test-NonReparseTemporaryFilePath -Path $Path)) {
        throw "Invalid AgentQ config path; expected a regular non-reparse file: $Path"
    }
}

function Remove-SafeTemporaryFile {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $true
    }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -eq $item) {
        return $true
    }
    if (!(Test-NonReparseTemporaryFilePath -Path $Path)) {
        [Console]::Error.WriteLine("$($script:Program): refusing to remove an unsafe AgentQ temporary file: $Path")
        return $false
    }
    try {
        Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
    } catch {
        [Console]::Error.WriteLine("$($script:Program): failed to remove AgentQ temporary file: $Path")
        return $false
    }
    $remaining = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -ne $remaining) {
        [Console]::Error.WriteLine("$($script:Program): AgentQ temporary file remained after cleanup: $Path")
        return $false
    }
    return $true
}

function Get-FileTextOrEmpty {
    param(
        [string]$Path,
        [switch]$Bounded
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return ""
    }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -eq $item) {
        return ""
    }
    Assert-NonReparseTemporaryFilePath -Path $Path

    if (!$Bounded) {
        return [System.IO.File]::ReadAllText($Path)
    }

    $maximumDiagnosticBytes = 65536
    $buffer = [byte[]]::new($maximumDiagnosticBytes + 1)
    $stream = $null
    $bytesRead = 0
    try {
        $stream = [System.IO.File]::Open(
            $Path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::ReadWrite
        )
        while ($bytesRead -lt $buffer.Length) {
            $readCount = $stream.Read($buffer, $bytesRead, $buffer.Length - $bytesRead)
            if ($readCount -le 0) {
                break
            }
            $bytesRead += $readCount
        }
    } finally {
        if ($null -ne $stream) {
            $stream.Dispose()
        }
    }

    $truncated = $bytesRead -gt $maximumDiagnosticBytes
    if ($truncated) {
        $bytesRead = $maximumDiagnosticBytes
    }
    # BOM-aware decode.  PowerShell 5.1's `2> $file` redirection (like `1>`)
    # decodes the child's output through the console code page and rewrites it
    # as UTF-16LE WITH a BOM (measured for `1>` on 2026-09-21: 1507407 ->
    # 3014810 bytes; smoke/10 rule B pins the coupling).  A UTF-8-only decode
    # of such a file yields interleaved NULs, so the `agentq-exit:` token and
    # the `reason=` line were unreadable on real PS 5.1 -- the A5b channel was
    # a no-op for this client.  Detect the BOM and decode accordingly; plain
    # UTF-8 (pwsh 7 redirection) stays byte-identical.
    $textOffset = 0
    $textEncoding = [System.Text.UTF8Encoding]::new($false, $false)
    if ($bytesRead -ge 2 -and $buffer[0] -eq 0xFF -and $buffer[1] -eq 0xFE) {
        $textEncoding = [System.Text.UnicodeEncoding]::new($false, $false)
        $textOffset = 2
    } elseif ($bytesRead -ge 2 -and $buffer[0] -eq 0xFE -and $buffer[1] -eq 0xFF) {
        $textEncoding = [System.Text.UnicodeEncoding]::new($true, $false)
        $textOffset = 2
    } elseif ($bytesRead -ge 3 -and $buffer[0] -eq 0xEF -and $buffer[1] -eq 0xBB -and $buffer[2] -eq 0xBF) {
        $textOffset = 3
    }
    $text = $textEncoding.GetString($buffer, $textOffset, $bytesRead - $textOffset)
    if ($truncated) {
        if (!$text.EndsWith("`n")) {
            $text += [Environment]::NewLine
        }
        $text += "[diagnostic truncated after $maximumDiagnosticBytes bytes]"
    }
    return $text
}

function Get-LastExitCodeOrFailure {
    # Not named $lastExitCode: PowerShell identifiers are case-insensitive, so
    # that name IS the automatic $LASTEXITCODE (safe here, inside a function,
    # but the same idiom at script scope corrupts the automatic variable --
    # measured 2026-10-18).  One name for both scopes removes the trap.
    $nativeProbe = Get-Variable -Name LASTEXITCODE -ErrorAction SilentlyContinue
    if ($null -eq $nativeProbe) {
        return 1
    }
    return [int]$nativeProbe.Value
}

function Convert-ToProcessArgument {
    param([AllowNull()][string]$Value)

    if ($null -eq $Value -or $Value.Length -eq 0) {
        return '""'
    }
    if ($Value -notmatch '[\s"]') {
        return $Value
    }

    $builder = [System.Text.StringBuilder]::new()
    [void]$builder.Append('"')
    $backslashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq [char]92) {
            $backslashes += 1
            continue
        }
        if ($character -eq [char]34) {
            [void]$builder.Append(('\' * (($backslashes * 2) + 1)))
            [void]$builder.Append('"')
            $backslashes = 0
            continue
        }
        if ($backslashes -gt 0) {
            [void]$builder.Append(('\' * $backslashes))
            $backslashes = 0
        }
        [void]$builder.Append($character)
    }
    if ($backslashes -gt 0) {
        [void]$builder.Append(('\' * ($backslashes * 2)))
    }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function New-SshProcessStartInfo {
    param(
        [string[]]$Arguments
    )

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $script:SshPath
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    # The askpass program has to reach ssh through the environment.  Set on the
    # ProcessStartInfo rather than through $env: so it cannot leak into any other
    # child this client starts.
    #
    # SSH_ASKPASS_REQUIRE=force is not optional here.  ssh reaches for the
    # askpass program only when it has no terminal AND is allowed to; on Windows
    # there is no DISPLAY, so WITHOUT this variable the program is never invoked
    # and ssh falls back to readpassphrase(), which reads the CONSOLE via
    # _getwch() -- and with no console it blocks forever instead of failing.
    # Measured on the real Windows test host (OpenSSH_for_Windows_9.5p1, started
    # the way this client starts ssh: ProcessStartInfo, redirected streams): with
    # the variable unset the call BLOCKS and the program is never called; with
    # `force` it returns rc=0 and the program is called once.  An earlier revision
    # omitted it on the false premise that "Windows ssh has no equivalent of
    # SSH_ASKPASS_REQUIRE" -- the Win32-OpenSSH builds in use here do support it
    # (measured: 9.5p1, the PATH default, and the Git Bash MSYS 9.9p1; only the
    # much older System32 8.1p1 predates it and blocks regardless).
    if ($script:CredentialSource -ne "") {
        $startInfo.EnvironmentVariables["SSH_ASKPASS"] = $script:AskPassProgram
        $startInfo.EnvironmentVariables["SSH_ASKPASS_REQUIRE"] = "force"
    } else {
        # EnvironmentVariables starts as a copy of THIS process's environment, so
        # an inherited SSH_ASKPASS would otherwise reach ssh.  Git Bash exports
        # one (measured on the real host: SSH_ASKPASS=C:/Git/mingw64/bin/
        # git-askpass.exe), and the POSIX client clears it for the same reason --
        # the credential sources are AGENTQ_ASKPASS/AGENTQ_PASSWORD, not whatever
        # the ambient environment happens to hold.  Remove is safe when absent.
        [void]$startInfo.EnvironmentVariables.Remove("SSH_ASKPASS")
        [void]$startInfo.EnvironmentVariables.Remove("SSH_ASKPASS_REQUIRE")
    }
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    # ssh emits UTF-8 (protocol responses, and task logs verbatim).  The .NET
    # default for a redirected stream is Console.OutputEncoding -- on a zh-CN
    # Windows that is GBK, and the repo has measured this exact class on the
    # real test host: a CJK word came back as `????` (PLAN.md, 2026-10-08; smoke/22
    # pins the same encoding in its driver for the same reason).  Pinned for
    # every child this client starts; the server installer already does this
    # for its own child (install-agentq.ps1).
    $startInfo.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $startInfo.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)
    $hasArgumentList = @($startInfo.PSObject.Properties.Match("ArgumentList")).Count -gt 0
    if ($hasArgumentList) {
        foreach ($argument in $Arguments) {
            [void]$startInfo.ArgumentList.Add($argument)
        }
    } else {
        $startInfo.Arguments = (($Arguments | ForEach-Object { Convert-ToProcessArgument -Value $_ }) -join ' ')
    }
    return $startInfo
}

function Stop-ProbeProcess {
    param([System.Diagnostics.Process]$Process)

    if ($null -eq $Process -or $Process.HasExited) {
        return ""
    }
    try {
        $Process.Kill($true)
        return ""
    } catch [System.Management.Automation.MethodException] {
        try {
            $Process.Kill()
            return ""
        } catch {
            return "; failed to terminate probe process: $($_.Exception.Message)"
        }
    } catch {
        return "; failed to terminate probe process: $($_.Exception.Message)"
    }
}

function Read-BoundedProcessStreamChunk {
    param(
        [Parameter(Mandatory = $true)][psobject]$State,
        [int]$MaximumCharacters
    )

    if ($State.Complete) {
        return $false
    }

    try {
        [int]$readCount = $State.Task.GetAwaiter().GetResult()
    } catch {
        $State.Complete = $true
        $State.Failure = $_.Exception.Message
        return $true
    }

    if ($readCount -le 0) {
        $State.Complete = $true
        return $true
    }

    if ($State.Characters -lt $MaximumCharacters) {
        [int]$remaining = $MaximumCharacters - $State.Characters
        [int]$copyCount = [Math]::Min($remaining, $readCount)
        if ($copyCount -gt 0) {
            [void]$State.Builder.Append($State.Buffer, 0, $copyCount)
            $State.Characters += $copyCount
        }
        if ($copyCount -lt $readCount) {
            $State.Truncated = $true
        }
    } else {
        $State.Truncated = $true
    }

    try {
        $State.Task = $State.Reader.ReadAsync($State.Buffer, 0, $State.Buffer.Length)
    } catch {
        $State.Complete = $true
        $State.Failure = $_.Exception.Message
    }
    return $true
}

function Invoke-SshLoggedWithTimeout {
    param(
        [string]$RemoteCommand,
        [AllowNull()][string]$InputPayload,
        [int]$TimeoutSeconds
    )

    $sshLogPath = New-TemporaryPath -Prefix "agentq-ssh-probe-log"
    try {
        Assert-NonReparseTemporaryFilePath -Path $sshLogPath
    } catch {
        $identityFailureMessage = $_.Exception.Message
        if (!(Remove-SafeTemporaryFile -Path $sshLogPath)) {
            throw "$identityFailureMessage; temporary cleanup failed: $sshLogPath"
        }
        throw
    }
    $process = $null
    try {
        $startInfo = New-SshProcessStartInfo -Arguments (@(
            "-E", $sshLogPath,
            "-o", "LogLevel=ERROR") + $script:CredentialOptionLines + @(
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=12",
            "-o", "TCPKeepAlive=yes",
            "--", $script:TargetHost, $RemoteCommand
        ))
        $process = [System.Diagnostics.Process]::new()
        $process.StartInfo = $startInfo
    } catch {
        $setupFailureMessage = $_.Exception.Message
        if ($null -ne $process) {
            $process.Dispose()
        }
        if (!(Remove-SafeTemporaryFile -Path $sshLogPath)) {
            throw "$setupFailureMessage; temporary cleanup failed: $sshLogPath"
        }
        throw
    }
    $started = $false
    $result = $null
    $timedOut = $false
    try {
        $started = $process.Start()
        if (!$started) {
            throw "failed to start OpenSSH client"
        }
        if ($null -ne $InputPayload) {
            $process.StandardInput.Write($InputPayload)
        }
        $process.StandardInput.Close()

        $maximumProbeStreamCharacters = 65536
        $probeStreamBufferCharacters = 4096
        $stdoutState = [pscustomobject]@{
            Name = "stdout"
            Reader = $process.StandardOutput
            Buffer = [char[]]::new($probeStreamBufferCharacters)
            Task = $null
            Builder = [System.Text.StringBuilder]::new()
            Characters = 0
            Truncated = $false
            Failure = ""
            Complete = $false
        }
        $stderrState = [pscustomobject]@{
            Name = "stderr"
            Reader = $process.StandardError
            Buffer = [char[]]::new($probeStreamBufferCharacters)
            Task = $null
            Builder = [System.Text.StringBuilder]::new()
            Characters = 0
            Truncated = $false
            Failure = ""
            Complete = $false
        }
        $stdoutState.Task = $stdoutState.Reader.ReadAsync(
            $stdoutState.Buffer,
            0,
            $stdoutState.Buffer.Length
        )
        $stderrState.Task = $stderrState.Reader.ReadAsync(
            $stderrState.Buffer,
            0,
            $stderrState.Buffer.Length
        )

        [int64]$timeoutMilliseconds = [int64]$TimeoutSeconds * 1000
        if ($timeoutMilliseconds -gt [int]::MaxValue) {
            $timeoutMilliseconds = [int]::MaxValue
        }
        $probeDeadline = [DateTime]::UtcNow.AddMilliseconds($timeoutMilliseconds)
        while ($true) {
            $progressed = $false
            if (!$stdoutState.Complete -and $stdoutState.Task.IsCompleted) {
                [void](Read-BoundedProcessStreamChunk -State $stdoutState -MaximumCharacters $maximumProbeStreamCharacters)
                $progressed = $true
            }
            if (!$stderrState.Complete -and $stderrState.Task.IsCompleted) {
                [void](Read-BoundedProcessStreamChunk -State $stderrState -MaximumCharacters $maximumProbeStreamCharacters)
                $progressed = $true
            }

            if ($process.HasExited) {
                break
            }
            if ([DateTime]::UtcNow -ge $probeDeadline) {
                $timedOut = $true
                break
            }
            if (!$progressed) {
                [void]$process.WaitForExit(50)
            }
        }

        if ($timedOut) {
            $timedOut = $true
            $killDiagnostic = Stop-ProbeProcess -Process $process
            $terminationDeadline = [DateTime]::UtcNow.AddMilliseconds(5000)
            while (!$process.HasExited -and [DateTime]::UtcNow -lt $terminationDeadline) {
                try {
                    [void]$process.WaitForExit(50)
                } catch {
                    $killDiagnostic += "; failed while waiting for probe process termination: $($_.Exception.Message)"
                    break
                }
            }
            $result = [pscustomobject]@{
                ExitCode = 124
                Output = ""
                TransportDiagnostics = Get-FileTextOrEmpty -Path $sshLogPath -Bounded
                Diagnostics = "$($script:Program): remote platform/protocol probe timed out after $TimeoutSeconds seconds$killDiagnostic"
            }
        }

        $drainDeadline = [DateTime]::UtcNow.AddMilliseconds(5000)
        while (!$stdoutState.Complete -or !$stderrState.Complete) {
            $progressed = $false
            if (!$stdoutState.Complete -and $stdoutState.Task.IsCompleted) {
                [void](Read-BoundedProcessStreamChunk -State $stdoutState -MaximumCharacters $maximumProbeStreamCharacters)
                $progressed = $true
            }
            if (!$stderrState.Complete -and $stderrState.Task.IsCompleted) {
                [void](Read-BoundedProcessStreamChunk -State $stderrState -MaximumCharacters $maximumProbeStreamCharacters)
                $progressed = $true
            }
            if (!$progressed) {
                if ([DateTime]::UtcNow -ge $drainDeadline) {
                    if (!$stdoutState.Complete) {
                        $stdoutState.Complete = $true
                        $stdoutState.Failure = "stream drain timed out after 5 seconds"
                    }
                    if (!$stderrState.Complete) {
                        $stderrState.Complete = $true
                        $stderrState.Failure = "stream drain timed out after 5 seconds"
                    }
                    break
                }
                [void]$process.WaitForExit(50)
            }
        }

        $standardOutput = $stdoutState.Builder.ToString()
        if ($stdoutState.Truncated) {
            if (!$standardOutput.EndsWith("`n")) {
                $standardOutput += [Environment]::NewLine
            }
            $standardOutput += "[probe stdout truncated after $maximumProbeStreamCharacters characters]"
        }
        if (![string]::IsNullOrEmpty($stdoutState.Failure)) {
            if (!$standardOutput.EndsWith("`n")) {
                $standardOutput += [Environment]::NewLine
            }
            $standardOutput += "[probe stdout read failed: $($stdoutState.Failure)]"
        }
        $standardError = $stderrState.Builder.ToString()
        if ($stderrState.Truncated) {
            if (!$standardError.EndsWith("`n")) {
                $standardError += [Environment]::NewLine
            }
            $standardError += "[probe stderr truncated after $maximumProbeStreamCharacters characters]"
        }
        if (![string]::IsNullOrEmpty($stderrState.Failure)) {
            if (!$standardError.EndsWith("`n")) {
                $standardError += [Environment]::NewLine
            }
            $standardError += "[probe stderr read failed: $($stderrState.Failure)]"
        }
        $transportDiagnostics = Get-FileTextOrEmpty -Path $sshLogPath -Bounded
        if ($timedOut) {
            $result.TransportDiagnostics = $transportDiagnostics
            if (![string]::IsNullOrWhiteSpace($standardError)) {
                if (![string]::IsNullOrEmpty($result.Diagnostics) -and !$result.Diagnostics.EndsWith("`n")) {
                    $result.Diagnostics += [Environment]::NewLine
                }
                $result.Diagnostics += $standardError
            }
        } else {
            $diagnostics = $transportDiagnostics
            if (![string]::IsNullOrWhiteSpace($standardError)) {
                if (![string]::IsNullOrEmpty($diagnostics) -and !$diagnostics.EndsWith("`n")) {
                    $diagnostics += [Environment]::NewLine
                }
                $diagnostics += $standardError
            }
            $result = [pscustomobject]@{
                ExitCode = $process.ExitCode
                Output = $standardOutput
                TransportDiagnostics = $transportDiagnostics
                Diagnostics = $diagnostics
            }
        }
    } catch {
        $result = [pscustomobject]@{
            ExitCode = 1
            Output = ""
            TransportDiagnostics = ""
            Diagnostics = "$($script:Program): failed to run remote platform/protocol probe: $($_.Exception.Message)"
        }
    } finally {
        if ($started -and !$process.HasExited) {
            [void](Stop-ProbeProcess -Process $process)
            [void]$process.WaitForExit(5000)
        }
        $process.Dispose()
        if (!(Remove-SafeTemporaryFile -Path $sshLogPath) -and $null -ne $result) {
            $cleanupDiagnostic = "$($script:Program): temporary cleanup failed: $sshLogPath"
            if (![string]::IsNullOrEmpty($result.Diagnostics) -and !$result.Diagnostics.EndsWith("`n")) {
                $result.Diagnostics += [Environment]::NewLine
            }
            $result.Diagnostics += $cleanupDiagnostic
        }
    }
    return $result
}

function Invoke-SshLogged {
    param(
        [string]$RemoteCommand,
        [AllowNull()][string]$InputPayload
    )

    $sshLogPath = $null
    $outputPath = $null
    $errorPath = $null
    $result = $null
    $operationError = $null
    $cleanupFailurePaths = @()
    try {
        $sshLogPath = New-TemporaryPath -Prefix "agentq-ssh-log"
        $outputPath = New-TemporaryPath -Prefix "agentq-ssh-output"
        $errorPath = New-TemporaryPath -Prefix "agentq-ssh-error"
        Assert-NonReparseTemporaryFilePath -Path $sshLogPath
        Assert-NonReparseTemporaryFilePath -Path $outputPath
        Assert-NonReparseTemporaryFilePath -Path $errorPath
        $sshArguments = @(
            "-E", $sshLogPath,
            "-o", "LogLevel=ERROR") + $script:CredentialOptionLines + @(
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=12",
            "-o", "TCPKeepAlive=yes",
            "--", $script:TargetHost, $RemoteCommand
        )

        $previousErrorActionPreference = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $previousAskPass = $env:SSH_ASKPASS
        $previousAskPassRequire = $env:SSH_ASKPASS_REQUIRE
        try {
            if ($script:CredentialSource -ne "") {
                $env:SSH_ASKPASS = $script:AskPassProgram
                # Without this ssh never invokes the program on Windows (no
                # DISPLAY) and blocks reading the console.  See
                # New-SshProcessStartInfo for the measurement.
                $env:SSH_ASKPASS_REQUIRE = "force"
            } else {
                # Clear an inherited value for the same reason the
                # ProcessStartInfo path does (Git Bash exports SSH_ASKPASS).
                Remove-Item Env:\SSH_ASKPASS -ErrorAction SilentlyContinue
                Remove-Item Env:\SSH_ASKPASS_REQUIRE -ErrorAction SilentlyContinue
            }
            if ($null -eq $InputPayload) {
                & $script:SshPath @sshArguments 1> $outputPath 2> $errorPath
            } else {
                $InputPayload | & $script:SshPath @sshArguments 1> $outputPath 2> $errorPath
            }
            $exitCode = Get-LastExitCodeOrFailure
            $transportDiagnostics = Get-FileTextOrEmpty -Path $sshLogPath -Bounded
            $standardError = Get-FileTextOrEmpty -Path $errorPath -Bounded
            # The launcher wrapper reports its status out of band on stderr as
            # `agentq-exit:<code>`, because an sshd whose DefaultShell is
            # powershell.exe flattens a native child's exit code to 1 -- so on
            # such a target the SSH exit code loses the 2/3/4/5/6 the recovery
            # logic depends on.  The wrapper emits the token for every
            # DefaultShell value and it agrees with the SSH code whenever that
            # code is trustworthy, so the token wins when present.  Only the
            # Windows launcher emits it; other remote commands do not.
            if ($script:RemotePlatform -eq "windows") {
                # The LAST token wins, not the first.  Two reasons, and the
                # second is the one that matters:
                #   * the wrapper writes its authoritative token AFTER the
                #     launcher's own stderr, so the last one is the real one;
                #   * this text is remote-controlled.  A remote (or anything that
                #     can write to its stderr) that emits `agentq-exit:0`
                #     before its real token would make a first-match reader
                #     report SUCCESS where the operation actually failed -- and
                #     this value drives the 3/4/5/6 recovery decisions, so a
                #     forged 0 silently skips the reconcile.
                # The POSIX client has always taken the last match; this aligns
                # the two copies rather than leaving them to disagree.
                # At most three digits: the protocol codes are 0-255.  A longer token cannot
                # be one of ours; leaving it unmatched falls back to the SSH exit
                # code, which is the fail-closed direction (the POSIX twin was
                # measured fail-open on a 20-digit token, 2026-10-06).
                # ASCII digits, not `\d` (which matches Unicode digits that the
                # [int] cast below may throw on) -- measured 2026-11-19.
                # The POSIX twin DELETES every CR (`tr -d '\r'`) and then anchors
                # with sed `$`; a TAB or an NBSP after the digits makes the line NOT a
                # token there. `\s*$` accepted those here, so the same stubbed stderr
                # gave POSIX exit 2 and this client exit 5 (measured 2026-11-20). CRs are
                # therefore removed first, then the anchor is applied -- the same two
                # steps the twin performs. TRAILING CRs are what this reader can actually
                # see: PowerShell's native stderr redirection (`2> file`) splits on CR
                # before the reader runs, so a CR BETWEEN the colon and the digits arrives
                # as two lines that nothing here can join (measured 2026-11-21 on the
                # literal bytes). The POSIX twin reads raw bytes and does see that shape
                # -- a recorded divergence, not one fixable in this architecture.
                $exitTokenSource = $standardError -replace "`r", ""
                $exitTokenMatches = [regex]::Matches($exitTokenSource, '(?m)^agentq-exit:([0-9]{1,3})$')
                if ($exitTokenMatches.Count -gt 0) {
                    $tokenCode = [int]$exitTokenMatches[$exitTokenMatches.Count - 1].Groups[1].Value
                    # 256-999 pass the length filter but are NOT protocol codes;
                    # a code above 255 is not ours -- ignore it and fall back to
                    # the SSH exit code (same 2026-10-13 tightening as the POSIX
                    # twin, where return 256 folds to 0).
                    if ($tokenCode -le 255) {
                        $exitCode = $tokenCode
                    }
                }
            }
            $diagnostics = $transportDiagnostics
            if (![string]::IsNullOrWhiteSpace($standardError)) {
                if (![string]::IsNullOrEmpty($diagnostics) -and !$diagnostics.EndsWith("`n")) {
                    $diagnostics += [Environment]::NewLine
                }
                $diagnostics += $standardError
            }
            $result = [pscustomobject]@{
                ExitCode = $exitCode
                Output = Get-FileTextOrEmpty -Path $outputPath
                TransportDiagnostics = $transportDiagnostics
                Diagnostics = $diagnostics
            }
        } finally {
            $ErrorActionPreference = $previousErrorActionPreference
            # Restored by assignment, not Remove-Item: the variable may have been
            # set in the environment before this client ran.
            if ($null -eq $previousAskPass) {
                Remove-Item Env:\SSH_ASKPASS -ErrorAction SilentlyContinue
            } else {
                $env:SSH_ASKPASS = $previousAskPass
            }
            if ($null -eq $previousAskPassRequire) {
                Remove-Item Env:\SSH_ASKPASS_REQUIRE -ErrorAction SilentlyContinue
            } else {
                $env:SSH_ASKPASS_REQUIRE = $previousAskPassRequire
            }
        }
    } catch {
        $operationError = $_
    } finally {
        $cleanupFailurePaths = @()
        foreach ($path in @($sshLogPath, $outputPath, $errorPath)) {
            if (!(Remove-SafeTemporaryFile -Path $path)) {
                $cleanupFailurePaths += $path
            }
        }
        if ($null -ne $result -and $cleanupFailurePaths.Count -gt 0) {
            $cleanupDiagnostics = ($cleanupFailurePaths | ForEach-Object {
                "$($script:Program): temporary cleanup failed: $_"
            }) -join [Environment]::NewLine
            if (![string]::IsNullOrEmpty($result.Diagnostics) -and !$result.Diagnostics.EndsWith("`n")) {
                $result.Diagnostics += [Environment]::NewLine
            }
            $result.Diagnostics += $cleanupDiagnostics
        }
    }
    if ($null -ne $operationError) {
        if ($cleanupFailurePaths.Count -gt 0) {
            $cleanupDiagnostics = ($cleanupFailurePaths | ForEach-Object {
                "$($script:Program): temporary cleanup failed: $_"
            }) -join [Environment]::NewLine
            throw "$($operationError.Exception.Message); $cleanupDiagnostics"
        }
        throw $operationError
    }
    return $result
}

function Invoke-WaitSshWithTimeout {
    # wait with a client-side deadline, modeled on Invoke-SshLoggedWithTimeout:
    # ssh runs as a Process so it can be killed when the budget elapses, and its
    # stdout/stderr are DRAINED ASYNCHRONOUSLY while the deadline loop runs.
    #
    # The drain is not optional.  New-SshProcessStartInfo redirects stdout and
    # stderr to PIPES, so a response larger than the pipe buffer would block ssh
    # on write and never exit -- the deadline loop would then report a false
    # timeout (measured 2026-10-15: the first version of this function never
    # read the pipes at all, so even a small completed response came back empty
    # and every `wait --timeout` failed validation with "response was empty").
    #
    # Killing the LOCAL ssh does not stop the remote wait, so a timed-out wait
    # would otherwise leave a remote `agentq-server wait` (and its `pueue wait
    # --quiet` child) running until the task ends.  On a UNIX target that is
    # bounded by the AGENTQ_WAIT_BUDGET assignment New-UnixRemoteInvocation
    # puts on the remote command; on a WINDOWS target there is no guaranteed
    # `timeout` on PATH, so the bound stays local-only -- the same asymmetry the
    # POSIX twin documents (measured 2026-10-28 over a real sshd: without the
    # assignment the Windows client left 1..5 orphans across five polls where
    # the POSIX client left 0).  Either way the caller surfaces exit 6 and may
    # poll status/logs instead.  On a completed run the exit token and reason
    # handling match Invoke-SshLogged.
    param(
        [string]$RemoteCommand,
        [AllowNull()][string]$InputPayload,
        [int]$TimeoutSeconds
    )

    $sshLogPath = $null
    $process = $null
    $started = $false
    $timedOut = $false
    $result = $null
    $operationError = $null
    $cleanupFailurePaths = @()
    try {
        $sshLogPath = New-TemporaryPath -Prefix "agentq-wait-log"
        Assert-NonReparseTemporaryFilePath -Path $sshLogPath
        $sshArguments = @(
            "-E", $sshLogPath,
            "-o", "LogLevel=ERROR") + $script:CredentialOptionLines + @(
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=12",
            "-o", "TCPKeepAlive=yes",
            "--", $script:TargetHost, $RemoteCommand
        )

        $previousErrorActionPreference = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $previousAskPass = $env:SSH_ASKPASS
        $previousAskPassRequire = $env:SSH_ASKPASS_REQUIRE
        try {
            if ($script:CredentialSource -ne "") {
                $env:SSH_ASKPASS = $script:AskPassProgram
                $env:SSH_ASKPASS_REQUIRE = "force"
            } else {
                Remove-Item Env:\SSH_ASKPASS -ErrorAction SilentlyContinue
                Remove-Item Env:\SSH_ASKPASS_REQUIRE -ErrorAction SilentlyContinue
            }
            $startInfo = New-SshProcessStartInfo -Arguments $sshArguments
            $process = [System.Diagnostics.Process]::new()
            $process.StartInfo = $startInfo
            if (!$process.Start()) {
                throw "failed to start OpenSSH client"
            }
            $started = $true
            if ($null -ne $InputPayload) {
                $process.StandardInput.Write($InputPayload)
                $process.StandardInput.Close()
            }

            # stdout is NOT bounded here: this is a remote PROTOCOL response,
            # and the POSIX twin reads it with no size cap. A 64KiB ceiling
            # silently truncated a large `wait` body and the failure surfaced
            # as a JSON protocol error; the platform probe keeps its own
            # bounded reader. stderr is diagnostics only, so it stays bounded
            # and the truncation is named in the diagnostics instead.
            $maximumStreamCharacters = [int]::MaxValue
            $maximumDiagnosticsCharacters = 65536
            $streamBufferCharacters = 4096
            $stdoutState = [pscustomobject]@{
                Name = "stdout"
                Reader = $process.StandardOutput
                Buffer = [char[]]::new($streamBufferCharacters)
                Task = $null
                Builder = [System.Text.StringBuilder]::new()
                Characters = 0
                Truncated = $false
                Failure = ""
                Complete = $false
            }
            $stderrState = [pscustomobject]@{
                Name = "stderr"
                Reader = $process.StandardError
                Buffer = [char[]]::new($streamBufferCharacters)
                Task = $null
                Builder = [System.Text.StringBuilder]::new()
                Characters = 0
                Truncated = $false
                Failure = ""
                Complete = $false
            }
            $stdoutState.Task = $stdoutState.Reader.ReadAsync($stdoutState.Buffer, 0, $stdoutState.Buffer.Length)
            $stderrState.Task = $stderrState.Reader.ReadAsync($stderrState.Buffer, 0, $stderrState.Buffer.Length)

            $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
            while ($true) {
                $progressed = $false
                if (!$stdoutState.Complete -and $stdoutState.Task.IsCompleted) {
                    [void](Read-BoundedProcessStreamChunk -State $stdoutState -MaximumCharacters $maximumStreamCharacters)
                    $progressed = $true
                }
                if (!$stderrState.Complete -and $stderrState.Task.IsCompleted) {
                    [void](Read-BoundedProcessStreamChunk -State $stderrState -MaximumCharacters $maximumDiagnosticsCharacters)
                    $progressed = $true
                }
                if ($process.HasExited) {
                    break
                }
                if ([DateTime]::UtcNow -ge $deadline) {
                    $timedOut = $true
                    break
                }
                if (!$progressed) {
                    [void]$process.WaitForExit(50)
                }
            }

            if ($timedOut) {
                [void](Stop-ProbeProcess -Process $process)
                $terminationDeadline = [DateTime]::UtcNow.AddMilliseconds(5000)
                while (!$process.HasExited -and [DateTime]::UtcNow -lt $terminationDeadline) {
                    [void]$process.WaitForExit(50)
                }
                $result = [pscustomobject]@{
                    ExitCode = 124
                    Output = ""
                    TransportDiagnostics = ""
                    Diagnostics = ""
                }
            } else {
                # Drain whatever is still buffered before reading the result:
                # the exit can be observed while the last chunk is in flight.
                $drainDeadline = [DateTime]::UtcNow.AddMilliseconds(5000)
                while (!$stdoutState.Complete -or !$stderrState.Complete) {
                    $progressed = $false
                    if (!$stdoutState.Complete -and $stdoutState.Task.IsCompleted) {
                        [void](Read-BoundedProcessStreamChunk -State $stdoutState -MaximumCharacters $maximumStreamCharacters)
                        $progressed = $true
                    }
                    if (!$stderrState.Complete -and $stderrState.Task.IsCompleted) {
                        [void](Read-BoundedProcessStreamChunk -State $stderrState -MaximumCharacters $maximumDiagnosticsCharacters)
                        $progressed = $true
                    }
                    if (!$progressed) {
                        if ([DateTime]::UtcNow -ge $drainDeadline) {
                            if (!$stdoutState.Complete) {
                                $stdoutState.Complete = $true
                                $stdoutState.Failure = "stream drain timed out after 5 seconds"
                            }
                            if (!$stderrState.Complete) {
                                $stderrState.Complete = $true
                                $stderrState.Failure = "stream drain timed out after 5 seconds"
                            }
                            break
                        }
                        [void]$process.WaitForExit(50)
                    }
                }

                $exitCode = $process.ExitCode
                $transportDiagnostics = Get-FileTextOrEmpty -Path $sshLogPath -Bounded
                $standardError = $stderrState.Builder.ToString()
                if ($stderrState.Truncated) {
                    if (!$standardError.EndsWith("`n")) {
                        $standardError += [Environment]::NewLine
                    }
                    $standardError += "[stderr truncated after $maximumDiagnosticsCharacters characters]"
                }
                if (![string]::IsNullOrEmpty($stderrState.Failure)) {
                    if (!$standardError.EndsWith("`n")) {
                        $standardError += [Environment]::NewLine
                    }
                    $standardError += "[stderr read failed: $($stderrState.Failure)]"
                }
                if ($stdoutState.Truncated) {
                    [Console]::Error.WriteLine("$($script:Program): wait response exceeded $maximumStreamCharacters characters; this client cannot validate it")
                }
                if ($script:RemotePlatform -eq "windows") {
                    # ASCII digits only; and the CRs are removed before the
                    # anchor -- both rules are the other reader's (see the note
                    # there: the POSIX twin deletes every CR first).
                    $exitTokenSource = $standardError -replace "`r", ""
                    $exitTokenMatches = [regex]::Matches($exitTokenSource, '(?m)^agentq-exit:([0-9]{1,3})$')
                    if ($exitTokenMatches.Count -gt 0) {
                        $tokenCode = [int]$exitTokenMatches[$exitTokenMatches.Count - 1].Groups[1].Value
                        if ($tokenCode -le 255) {
                            $exitCode = $tokenCode
                        }
                    }
                }
                $diagnostics = $transportDiagnostics
                if (![string]::IsNullOrWhiteSpace($standardError)) {
                    if (![string]::IsNullOrEmpty($diagnostics) -and !$diagnostics.EndsWith("`n")) {
                        $diagnostics += [Environment]::NewLine
                    }
                    $diagnostics += $standardError
                }
                $result = [pscustomobject]@{
                    ExitCode = $exitCode
                    Output = $stdoutState.Builder.ToString()
                    TransportDiagnostics = $transportDiagnostics
                    Diagnostics = $diagnostics
                }
            }
        } finally {
            $ErrorActionPreference = $previousErrorActionPreference
            if ($null -eq $previousAskPass) {
                Remove-Item Env:\SSH_ASKPASS -ErrorAction SilentlyContinue
            } else {
                $env:SSH_ASKPASS = $previousAskPass
            }
            if ($null -eq $previousAskPassRequire) {
                Remove-Item Env:\SSH_ASKPASS_REQUIRE -ErrorAction SilentlyContinue
            } else {
                $env:SSH_ASKPASS_REQUIRE = $previousAskPassRequire
            }
        }
    } catch {
        $operationError = $_
    } finally {
        if ($started -and ($null -ne $process) -and !$process.HasExited) {
            [void](Stop-ProbeProcess -Process $process)
            [void]$process.WaitForExit(5000)
        }
        if ($null -ne $process) {
            $process.Dispose()
        }
        foreach ($path in @($sshLogPath)) {
            if (!(Remove-SafeTemporaryFile -Path $path)) {
                $cleanupFailurePaths += $path
            }
        }
    }
    if ($null -ne $operationError) {
        if ($cleanupFailurePaths.Count -gt 0) {
            $cleanupDiagnostics = ($cleanupFailurePaths | ForEach-Object {
                "$($script:Program): temporary cleanup failed: $_"
            }) -join [Environment]::NewLine
            throw "$($operationError.Exception.Message); $cleanupDiagnostics"
        }
        throw $operationError
    }
    if ($cleanupFailurePaths.Count -gt 0 -and $null -ne $result) {
        $cleanupDiagnostics = ($cleanupFailurePaths | ForEach-Object {
            "$($script:Program): temporary cleanup failed: $_"
        }) -join [Environment]::NewLine
        $result.Diagnostics += $cleanupDiagnostics
    }
    return $result
}

function Get-PlatformProbeCachePath {
    # The file is named by a hash of the WHOLE host string.  Hashing a
    # sanitized form instead (the first version did) collapses distinct hosts
    # onto one file -- `a-b`, `a:b`, `a@b`, `a b` and `a,b` all sanitize to
    # `a-b` -- so two hosts could share a verdict, and the host is user input.
    # Only the hash reaches the path, so no character can escape the directory.
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($script:TargetHost)
        $hash = ($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString("x2") }) -join ''
    } finally {
        $sha.Dispose()
    }
    # $script:UserProfileDirectory, NOT $env:USERPROFILE: this client resolves
    # the profile from the process SID precisely because USERPROFILE can be
    # polluted by Git Bash, OpenSSH, runas or a stale session (see the config
    # path above and SKILL.md).  Using the raw environment here would let a
    # polluted value redirect the cache -- a second location the same rule was
    # meant to cover.  Measured 2026-10-21: this was the only remaining direct
    # read of USERPROFILE outside the documented non-Windows fallback.
    $baseDir = if (![string]::IsNullOrEmpty($env:AGENTQ_PLATFORM_CACHE_DIR)) { $env:AGENTQ_PLATFORM_CACHE_DIR } else { Join-Path $script:UserProfileDirectory ".config\agentq" }
    return (Join-Path (Join-Path $baseDir "platform-cache") "$($hash.Substring(0, 16)).json")
}

function Read-PlatformProbeCache {
    if (([string]::IsNullOrEmpty($env:AGENTQ_PLATFORM_PROBE_CACHE) -or ($env:AGENTQ_PLATFORM_PROBE_CACHE -ne "off")) -eq $false) {
        return $false
    }
    if ($script:RemotePlatform -ne "auto") {
        return $false
    }
    # EVERYTHING here is inside the try, including the path computation and the
    # field reads.  Measured 2026-10-21: a cache file holding valid JSON with a
    # missing field (`{}`, `null`, `{"platform":"unix"}`) made StrictMode Latest
    # throw PropertyNotFoundException at `$entry.platform` -- outside the old
    # try -- so an uncaught error escaped as exit 1 with a PowerShell stack and
    # every later command against that host failed, contradicting this
    # function's own contract that a broken cache must never break a working
    # command.  An unusable AGENTQ_PLATFORM_CACHE_DIR threw from Join-Path the
    # same way.  A malformed entry is a cache MISS, never an error.
    try {
        $path = Get-PlatformProbeCachePath
        if (!(Test-Path -LiteralPath $path -PathType Leaf)) {
            return $false
        }
        # A reparse point is refused, like the POSIX twin's `[ ! -L ]`: another
        # local process could otherwise redirect the read to a file of its choosing.
        if (!(Test-NonReparseWindowsFilePath -Path $path)) {
            return $false
        }
        $rawCacheText = Get-Content -LiteralPath $path -Raw
        # An ARRAY root is a MISS, and so is a second trailing object.  Both
        # sides used to disagree (measured 2026-11-18 on pwsh 7.5.4): the POSIX
        # twin's line-wise sed read an array entry as platform=unix and took
        # the LAST object of a `{...}{...}` file, while this side's
        # ConvertFrom-Json produced $null platform for the array and threw on
        # the trailing content.  Two clients, one cache file, two answers.  The
        # writer only ever emits one object, so refusing these shapes never
        # loses a real entry.
        if ($rawCacheText -match '^\s*\[') {
            return $false
        }
        # PS 5.1 has no -NoEnumerate (it was added in 6.0), so the parameter is
        # probed, exactly like -Depth below.  Without the probe the binder threw
        # ParameterBindingException, this function's own catch swallowed it as a
        # cache MISS, and the platform-probe cache therefore never HIT on 5.1 --
        # every `auto` command paid a full probe round trip and the array-root /
        # trailing-object rules this version aligned could not even be reached
        # there.  Found by PSScriptAnalyzer's 5.1 profile on 2026-11-19 and
        # reproduced by inspecting the bound parameters; not run on a real 5.1
        # host in that review (the code path is identical to the -Depth guard
        # that WAS measured).
        # Exactly one "platform" key, the same rule the POSIX twin applies by
        # counting occurrences.  ConvertFrom-Json keeps the LAST duplicate and
        # throws on none, so without this a corrupt cache
        # ({"platform":"unix","platform":"windows"}) pinned "windows" here
        # while POSIX re-probed and self-healed (measured 2026-11-20).
        if (([regex]::Matches($rawCacheText, '"platform"')).Count -ne 1) {
            return $false
        }
        $convertFromJsonForCache = Get-Command ConvertFrom-Json -ErrorAction Stop
        if ($convertFromJsonForCache.Parameters.ContainsKey("NoEnumerate")) {
            $entry = $rawCacheText | ConvertFrom-Json -NoEnumerate -ErrorAction Stop
        } else {
            $entry = $rawCacheText | ConvertFrom-Json -ErrorAction Stop
        }
        if (($null -eq $entry) -or ($entry -isnot [System.Management.Automation.PSCustomObject])) {
            return $false
        }
        $platformProperty = (Get-JsonProperty -Object $entry -Name "platform")
        $probedAtProperty = (Get-JsonProperty -Object $entry -Name "probed_at")
        if (($null -eq $platformProperty) -or ($null -eq $probedAtProperty)) {
            return $false
        }
        $platform = "$($platformProperty.Value)"
        # `-cne`, not `-ne`: PowerShell's comparison operators are
        # CASE-INSENSITIVE by default, so `{"platform":"UNIX"}` was a cache HIT
        # here while the POSIX twin's `case unix|windows` answered MISS and
        # re-probed -- one cache file, two answers, measured 2026-11-27.  The
        # writer emits only lowercase, so anything else is a corrupted cache,
        # and this function's own contract says a corrupted cache is a MISS.
        if (($platform -cne "unix") -and ($platform -cne "windows")) {
            return $false
        }
        $probedAt = 0
        # A JSON STRING is not an integer.  `TryParse` accepts "1764000000", so
        # `{"probed_at":"1764000000"}` was a HIT here and a MISS in the POSIX
        # twin (its capture now takes the whole token and its digits-only test
        # rejects the quotes).  The type test closes the same divergence from
        # the other side; `TryParse` still rejects a fractional value.
        if ($probedAtProperty.Value -is [string]) {
            return $false
        }
        if (!([int64]::TryParse("$($probedAtProperty.Value)", [ref]$probedAt))) {
            return $false
        }
        # Already validated at startup (positive 32-bit integer); no reparsing
        # here, so there is no way for a bad value to fall back to a default
        # silently.  INSIDE the try on purpose: DateTimeOffset.ToUnixTimeSeconds
        # only binds on .NET Framework from 4.6, and PS 5.1's documented floor
        # is 4.5.2 (flagged 2026-11-22, the final review round, unconfirmed --
        # no real 4.5.2 host is available; docs/PLAN.md records it as a
        # boundary in that round's section).  A MethodException there now
        # lands on the catch below,
        # i.e. "cache miss": the command falls through to the normal platform
        # probe instead of dying before dispatch.  The write site is already
        # inside Write-PlatformProbeCache's never-fatal try, so a 4.5.2 host
        # loses the cache WITHOUT losing the operation on both paths.
        $ttl = $script:PlatformProbeCacheTtl
        $age = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $probedAt
    } catch {
        return $false
    }
    # A timestamp from the future (clock skew, or an entry written while the
    # clock was ahead) must not make the entry immortal: with only the `-gt`
    # test a negative age always passes.
    if ($age -lt 0) {
        return $false
    }
    if ($age -gt $ttl) {
        return $false
    }
    $script:RemotePlatform = $platform
    return $true
}

function Write-PlatformProbeCache {
    if (![string]::IsNullOrEmpty($env:AGENTQ_PLATFORM_PROBE_CACHE) -and ($env:AGENTQ_PLATFORM_PROBE_CACHE -eq "off")) {
        return
    }
    # Declared before the try: the catch block below reads $temporary, and an
    # exception thrown before its assignment (Join-Path on an invalid
    # AGENTQ_PLATFORM_CACHE_DIR, New-Item refused) made the CATCH itself throw
    # "The variable '$temporary' cannot be retrieved because it has not been
    # set" under StrictMode -- an uncaught throw that killed an otherwise
    # successful command, against this function's "never fatal" contract.
    $temporary = $null
    try {
        $path = Get-PlatformProbeCachePath
        $dir = Split-Path -Parent $path
        if (!(Test-Path -LiteralPath $dir)) {
            [void](New-Item -ItemType Directory -Path $dir -Force)
        }
        # Refuse to write through a reparse point (the read side refuses to read
        # one, and a pre-planted link would otherwise make this truncate a file
        # of someone else's choosing).  Write to a temporary in the same
        # directory and move it into place so a concurrent reader never sees a
        # partial line.
        if (Test-Path -LiteralPath $path) {
            if (!(Test-NonReparseWindowsFilePath -Path $path)) {
                return
            }
        }
        $entry = @{ platform = $script:RemotePlatform; probed_at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); probe_ms = 0 }
        # -InputObject, because the HASH TABLE pipelines as one object -- `$entry
        # | ConvertTo-Json` sends its dictionary entries to the pipeline and a
        # two-key table wrote TWO concatenated JSON objects into one file.
        $json = ConvertTo-Json -InputObject $entry -Compress
        $temporary = "$path.$PID.tmp"
        [System.IO.File]::WriteAllText($temporary, $json + [Environment]::NewLine)
        # An overwrite is only atomic through File.Replace: the three-argument
        # File.Move(move, destination, overwrite) overload this once called
        # exists on .NET Core 3.0+ (then-measured: pwsh 7.5 lists Move(String,
        # String, Boolean) in GetMethods) but NOT on .NET Framework, so under
        # Windows PowerShell 5.1 -- the interpreter the .cmd/.bash launchers
        # actually use -- it threw "cannot find an overload" and the catch
        # turned the whole cache into a silent permanent no-op.  Replace
        # requires the destination to exist, which is exactly the split below;
        # its backup file is removed in the same breath and both arms keep the
        # read-then-replace race small the way the POSIX twin's `mv -f` does.
        if ([System.IO.File]::Exists($path)) {
            $backupPath = "$path.$PID.bak"
            [System.IO.File]::Replace($temporary, $path, $backupPath, $true)
            Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
        } else {
            [System.IO.File]::Move($temporary, $path)
        }
    } catch {
        # A cache we cannot write simply means every run probes again, which
        # is the pre-cache behaviour -- never fatal.
        if ($null -ne $temporary -and (Test-Path -LiteralPath $temporary)) {
            try { Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
}

function Invoke-PlatformProbeWithRecovery {
    param([Parameter(Mandatory = $true)]$Probe)

    $RemoteCommand = $Probe.Command
    $InputPayload = $Probe.Input
    $attempt = 0
    while ($true) {
        $result = Invoke-SshLoggedWithTimeout -RemoteCommand $RemoteCommand -InputPayload $InputPayload -TimeoutSeconds $script:PlatformProbeTimeout
        if (($result.ExitCode -ne 255) -or !(Test-SshTransportError -Diagnostics $result.TransportDiagnostics)) {
            return $result
        }

        $attempt += 1
        if ($attempt -gt $script:OperationRetryAttempts) {
            return $result
        }
        [Console]::Error.WriteLine("$($script:Program): SSH transport lost while detecting the remote platform; retrying $attempt/$($script:OperationRetryAttempts)...")
        Start-Sleep -Seconds $script:OperationRetryDelay
    }
}

function Get-SshDiagnosticClass {
    param([string]$Diagnostics)

    if ([string]::IsNullOrEmpty($Diagnostics)) {
        return "unknown"
    }
    if (Test-SshTransportError -Diagnostics $Diagnostics) {
        return "transport"
    }
    if ([regex]::IsMatch(
            ($Diagnostics -replace "`r", ""),
            '(?im)^([^:]*: )?(Permission denied|Host key verification failed|Could not resolve hostname|No supported authentication methods available)')) {
        return "authentication"
    }
    if ($Diagnostics -match '(?i)remote platform/protocol probe timed out after') {
        return "timeout"
    }
    return "ssh"
}

function Get-RemoteFailureReason {
    param([string]$Diagnostics)

    # The server emits a machine-readable `reason=<class>` line alongside every
    # exit-2 failure (see fail() in agentq-server).  Only that controlled token
    # is forwarded -- the character class is restricted to lower-case letters
    # and underscores, so a remote cannot smuggle arbitrary text through it.
    # Everything else in the diagnostics stays redacted to metadata only.
    if ([string]::IsNullOrEmpty($Diagnostics)) {
        return $null
    }
    $reasonMatches = [regex]::Matches(($Diagnostics -replace "`r", ""), "(?m)^[^:]*: reason=([a-z][a-z_]*)$")
    if ($reasonMatches.Count -eq 0) {
        return $null
    }
    # The LAST token, like the POSIX twin (`sed ... | tail -n 1`) and like the
    # exit-code reader in both clients: the final reason is the one the server
    # exited with, an earlier one belongs to a nested/subshell failure.
    # Measured 2026-11-20: the same two-line stderr gave
    # lock_contention (first) here and protocol_error (last) on POSIX.
    return $reasonMatches[$reasonMatches.Count - 1].Groups[1].Value
}

function Write-Diagnostics {
    param(
        [string]$Diagnostics,
        # The exit status of the ssh run these diagnostics came from.  The
        # reason token is a CONTRACT for failures, so a token found in the
        # stderr of a run that SUCCEEDED did not come from a failure.  Measured
        # 2026-11-10: a stub ssh exiting 0 whose stderr held
        # `agentq: reason=nope` printed `remote failure reason: nope` here on a
        # succeeding operation.  $null means "not known" and keeps the old
        # behaviour, which is correct for the probe-timeout and launch-failure
        # paths whose status really is a failure.
        [Nullable[int]]$ExitCode = $null
    )

    if ([string]::IsNullOrEmpty($Diagnostics)) {
        return
    }
    $byteCount = [System.Text.Encoding]::UTF8.GetByteCount($Diagnostics)
    $diagnosticClass = Get-SshDiagnosticClass -Diagnostics $Diagnostics
    $remoteReason = Get-RemoteFailureReason -Diagnostics $Diagnostics
    if (($null -ne $remoteReason) -and (($null -eq $ExitCode) -or ($ExitCode -ne 0))) {        [Console]::Error.WriteLine("$($script:Program): remote failure reason: $remoteReason")
    }
    [Console]::Error.WriteLine("$($script:Program): SSH diagnostic omitted for safety (class=$diagnosticClass, $byteCount bytes)")
    # The class line alone does not tell the operator what to DO, and the line
    # the caller prints on a failed platform probe ("set AGENTQ_REMOTE_PLATFORM")
    # actively points the wrong way: no value of that variable fixes a missing
    # key.  Measured on a real host offering only password auth: every AgentQ
    # command failed with the AGENTQ_REMOTE_PLATFORM hint and nothing else, which
    # reads like a remote service fault.
    #
    # This mirrors the POSIX client.  It was missing here for a while, and the
    # gap was invisible because the classifier itself was correct -- the class
    # said `authentication`, the hint just never followed.  Two of this client's
    # ssh calls hard-code BatchMode=yes, so it cannot answer a password prompt
    # either.
    #
    # The hint goes HERE, not at the caller's decision point: the caller invokes
    # the probe inside a command substitution, so the class and the log it
    # derived from are gone by the time the caller could act on them.
    # Branched, because the advice that fixes one case is wrong for the other.
    # The unconfigured branch is byte-for-byte the message this client has always
    # printed, so the existing assertion on it stays meaningful.
    if ($diagnosticClass -eq "authentication") {
        if ($script:CredentialSource -eq "") {
            [Console]::Error.WriteLine("$($script:Program): ssh could not authenticate to $($script:TargetHost); AgentQ runs ssh with BatchMode=yes, so it cannot answer a password prompt. Install a key for this host, or use an ssh-agent.")
            # AGENTQ_PASSWORD is deliberately NOT offered: this platform refuses
            # it (Resolve-CredentialSource, asserted by smoke/12) -- the hint was
            # copied verbatim from the POSIX twin, whose auth hint mentions
            # AGENTQ_PASSWORD because there it IS supported.  Measured 2026-10-13:
            # the suggested variable here led to an immediate exit 2.
            [Console]::Error.WriteLine("$($script:Program): to authenticate with a password instead, set AGENTQ_ASKPASS to a program that prints it (for example a system credential helper).")
        } else {
            [Console]::Error.WriteLine("$($script:Program): ssh could not authenticate to $($script:TargetHost) even though a credential source ($($script:CredentialSource)) is configured. Either the password was rejected, or the host does not accept password authentication; keys are tried first, so a key is not the problem.")
        }
    }
}

function Write-ResponseMetadata {
    param([AllowNull()][string]$Output)

    if ([string]::IsNullOrEmpty($Output)) {
        [Console]::Error.WriteLine("$($script:Program): raw response was empty")
        return
    }
    $byteCount = [System.Text.Encoding]::UTF8.GetByteCount($Output)
    [Console]::Error.WriteLine("$($script:Program): raw response omitted for safety ($byteCount bytes)")
}

function Write-OperationOutput {
    param([string]$Output)

    if (![string]::IsNullOrEmpty($Output)) {
        [Console]::Out.Write($Output)
    }
}

# An EXACT property lookup.  `$Object.PSObject.Properties[$Name]` and member
# access (`$Object.name`) are both CASE-INSENSITIVE in PowerShell, while the
# POSIX twin's jq filters (`has("task_id")`, `.task_id`) are case-SENSITIVE --
# measured 2026-11-19 on pwsh 7.5.4: a body of `{"TASK_ID":3,...}` passed every
# Windows validator and returned 0 here, and was refused with 2 by the POSIX
# client.  The channel is remote-controlled, so "which spelling of the field
# counts" has to be the same answer on both sides.
function Get-JsonProperty {
    param(
        [AllowNull()][object]$Object,
        [string]$Name
    )

    if ($null -eq $Object) {
        return $null
    }
    foreach ($property in $Object.PSObject.Properties) {
        if ($property.Name -ceq $Name) {
            return $property
        }
    }
    return $null
}

function Test-JsonObjectProperty {
    param(
        [AllowNull()][object]$Object,
        [string]$Name
    )

    return ($null -ne (Get-JsonProperty -Object $Object -Name $Name))
}

function Test-JsonNumber {
    param([AllowNull()][object]$Value)

    return ($null -ne (Convert-ToCanonicalTaskIdString -Value $Value))
}

function Test-JsonTaskMap {
    param([AllowNull()][object]$Tasks)

    if ($null -eq $Tasks -or $Tasks -isnot [pscustomobject]) {
        return $false
    }

    foreach ($property in $Tasks.PSObject.Properties) {
        if ($property.Name -cnotmatch '\A[0-9]+\z') {
            return $false
        }
        $canonicalKey = $property.Name.TrimStart('0')
        if ([string]::IsNullOrEmpty($canonicalKey)) {
            $canonicalKey = "0"
        }
        if ($canonicalKey -cne $property.Name) {
            return $false
        }
        $task = $property.Value
        if ($task -isnot [pscustomobject] -or
            !(Test-JsonObjectProperty -Object $task -Name "id") -or
            !(Test-JsonNumber -Value $task.id) -or
            !(Test-TaskIdMatch -Actual $task.id -Expected $property.Name)) {
            return $false
        }
    }

    return $true
}

function Test-Base64String {
    param([AllowNull()][object]$Value)

    if ($Value -isnot [string]) {
        return $false
    }
    if ($Value.Length -eq 0) {
        return $false
    }
    if (![regex]::IsMatch($Value, '^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) {
        return $false
    }
    try {
        [void][Convert]::FromBase64String($Value)
        return $true
    } catch {
        return $false
    }
}

function Test-JsonSummaryMap {
    # The compact queue view's tasks: keys are canonical id strings, values
    # carry {id, state, result?, label}.  `state` must be a non-empty string;
    # `result` and `label` are accepted as-is (the server owns their shape).
    param([AllowNull()][object]$Tasks)

    if ($null -eq $Tasks -or $Tasks -isnot [pscustomobject]) {
        return $false
    }

    foreach ($property in $Tasks.PSObject.Properties) {
        if ($property.Name -cnotmatch '\A[0-9]+\z') {
            return $false
        }
        $canonicalKey = $property.Name.TrimStart('0')
        if ([string]::IsNullOrEmpty($canonicalKey)) {
            $canonicalKey = "0"
        }
        if ($canonicalKey -cne $property.Name) {
            return $false
        }
        $task = $property.Value
        if ($task -isnot [pscustomobject] -or
            !(Test-JsonObjectProperty -Object $task -Name "id") -or
            !(Test-JsonNumber -Value $task.id) -or
            !(Test-TaskIdMatch -Actual $task.id -Expected $property.Name) -or
            !(Test-JsonObjectProperty -Object $task -Name "state") -or
            !($task.state -is [string]) -or
            $task.state.Length -eq 0) {
            return $false
        }
    }

    return $true
}

function Test-JsonBatchElementsAreObjects {
    # ConvertFrom-Json cannot answer "is this element an array?" -- it
    # UNWRAPS single-element arrays at every level (measured 2026-11-21,
    # pwsh 7.5.4: `[[{"task_id":1,"removed":true}]]` arrives as a one-element
    # array holding the OBJECT, and `[[o1,o2]]` as a two-element array), so
    # after parsing a nested array is indistinguishable from a flat one.
    # Test-JsonBatchRemoveResult accepted both while the POSIX twin's jq
    # filter (`all(.[]; type == "object")`) refused them -- one remote
    # payload, two answers (measured 2026-11-21 by the independent review).
    # The raw text still carries the shape, so this walks it OUTSIDE string
    # literals and rejects a `[` at the top level of the outer array.
    # Brackets inside strings, and inside an OBJECT (an unknown extra field's
    # array value), are left alone: the POSIX predicate ignores extra fields,
    # and rejecting those here would be the same divergence in the other
    # direction.
    param([AllowEmptyString()][string]$RawText)

    $text = Remove-TrailingNewlines -Value $RawText
    $start = $text.IndexOf('[')
    $end = $text.LastIndexOf(']')
    if ($start -lt 0 -or $end -le $start) {
        return $false
    }
    $inString = $false
    $escaped = $false
    $objectDepth = 0
    for ($index = $start + 1; $index -lt $end; $index += 1) {
        $character = $text[$index]
        if ($inString) {
            if ($escaped) {
                $escaped = $false
            } elseif ($character -eq [char]'\') {
                $escaped = $true
            } elseif ($character -eq [char]'"') {
                $inString = $false
            }
            continue
        }
        if ($character -eq [char]'"') {
            $inString = $true
        } elseif ($character -eq [char]'{') {
            $objectDepth += 1
        } elseif ($character -eq [char]'}') {
            $objectDepth -= 1
        } elseif ($character -eq [char]'[' -and $objectDepth -le 0) {
            return $false
        }
    }
    return $true
}

function Test-JsonBatchRemoveResult {
    # The batch-removal response is a JSON ARRAY of per-task results.  PS 5.1
    # and 7 both turn a JSON array into an object stream: `[]` arrives as $null
    # (measured in pwsh 7; 5.1 behaves the same for an empty array), and a
    # single-element array arrives UNWRAPPED as the element itself.  So the
    # array-ness cannot be tested with -is [array]; every entry must instead be
    # validated with @() wrapping.  But @($null) is still a ONE-element array
    # whose only element is $null (measured in pwsh 7.5.4), so an empty array
    # would be rejected unless the null input is handled explicitly here.
    #
    # `[null]`, `[[]]` and a BARE OBJECT all deserialize into shapes this
    # function used to accept, while the POSIX twin's jq filter requires a real
    # array of objects (measured 2026-11-20: POSIX exit 2, this side exit 0 on
    # all three).  The raw text is the only place the shapes are still
    # distinguishable on PS 5.1, so the caller passes it and the ARRAY-ness is
    # decided here: the response must start with `[` (a bare object and a
    # `null` body are refused), and the only array that may deserialize to
    # $null is the EMPTY one.
    param([AllowNull()][object]$Response, [AllowEmptyString()][string]$RawText)

    if (-not (Remove-TrailingNewlines -Value $RawText).TrimStart(' ', "`t", "`r", "`n").StartsWith("[")) {
        return $false
    }

    # A nested array inside the top-level array is invisible after
    # ConvertFrom-Json unwraps it; the raw text still shows it, and the
    # POSIX twin refuses that shape (see Test-JsonBatchElementsAreObjects).
    if (-not (Test-JsonBatchElementsAreObjects -RawText $RawText)) {
        return $false
    }

    if ($null -eq $Response) {
        # `[]` and `[null]` both arrive as $null; only the empty array is a
        # valid batch.  Distinguish by the text between the brackets.
        $inner = (Remove-TrailingNewlines -Value $RawText).Trim()
        $inner = $inner.Substring(1, $inner.Length - 2).Trim()
        return ($inner.Length -eq 0)
    }

    foreach ($entry in @($Response)) {
        if ($entry -isnot [pscustomobject] -or
            !(Test-JsonObjectProperty -Object $entry -Name "task_id") -or
            !(Test-JsonNumber -Value $entry.task_id) -or
            !(Test-JsonObjectProperty -Object $entry -Name "removed") -or
            !($entry.removed -is [bool])) {
            return $false
        }
    }

    # `[[]]` deserializes to an empty array whose single element vanished; the
    # text says "there is an element", so require one object per element.  The
    # count check is the cheap discriminator between `[]` and `[[]]`: for any
    # non-empty text there must be at least one validated entry.
    if (@($Response).Count -eq 0) {
        $inner = $RawText.Trim()
        $inner = $inner.Substring(1, $inner.Length - 2).Trim()
        return ($inner.Length -eq 0)
    }

    return $true
}

function Test-JsonTimestamp {
    param([AllowNull()][object]$Value)

    return (($Value -is [string] -and $Value.Length -gt 0) -or
        ($Value -is [datetime]) -or ($Value -is [datetimeoffset]))
}

function ConvertFrom-AgentQJsonText {
    # One parser for every RESPONSE body, so the date-coercion rule cannot
    # drift between the validators.  pwsh coerces a string that looks like an
    # ISO-8601 timestamp into [DateTime] unless told otherwise; a task output
    # that IS exactly a timestamp then fails the [string] checks and `logs`
    # exits 2 where the POSIX twin prints the line (measured 2026-11-20:
    # `{"task":...,"output":"2026-11-20T10:00:00Z"}` with no trailing newline,
    # POSIX rc=0 / Windows rc=2).  -DateKind exists from pwsh 7.5; Windows
    # PowerShell 5.1 does not coerce at all, and 7.0-7.4 offer no opt-out
    # (recorded boundary in docs/PLAN.md).
    param([string]$Text)

    $convertFromJson = Get-Command ConvertFrom-Json -ErrorAction Stop
    $arguments = @{ ErrorAction = "Stop" }
    if ($convertFromJson.Parameters.ContainsKey("Depth")) {
        $arguments.Depth = 100
    }
    if ($convertFromJson.Parameters.ContainsKey("DateKind")) {
        $arguments.DateKind = "String"
    }
    return ($Text | ConvertFrom-Json @arguments)
}

function Test-AgentQJsonResponse {
    param(
        [string]$Operation,
        [string]$Output,
        [string]$ExpectedRequestId = "",
        [string]$ExpectedTaskId = ""
    )

    if ([string]::IsNullOrWhiteSpace($Output)) {
        [Console]::Error.WriteLine("$($script:Program): remote $Operation response failed the AgentQ JSON protocol validation: response was empty")
        return $false
    }

    # The POSIX twin slurps the body with `jq -s` and reads `.[0]`, so a
    # top-level ARRAY is a protocol violation there (a one-element array
    # becomes `[[...]]`). ConvertFrom-Json unwraps a one-element array
    # into its element, so a one-element array literal passed THIS validator
    # (measured 2026-11-22 on pwsh 7.5.4: submit object=True,
    # array-of-one=True). Pin the root object from the raw text, the same
    # way Test-JsonBatchRemoveResult pins remove_batch's root array.
    if ($Operation -ne "remove_batch") {
        $rootText = $Output.TrimStart([char[]]@(0x20,0x09,0x0A,0x0D))
        if (($rootText.Length -eq 0) -or ($rootText[0] -cne [char]'{')) {
            [Console]::Error.WriteLine("$($script:Program): remote $Operation response failed the AgentQ JSON protocol validation: root value is not an object")
            Write-ResponseMetadata -Output $Output
            return $false
        }
    }

    try {
        $response = ConvertFrom-AgentQJsonText -Text $Output
    } catch {
        [Console]::Error.WriteLine("$($script:Program): remote $Operation response failed the AgentQ JSON protocol validation: invalid JSON response")
        Write-ResponseMetadata -Output $Output
        return $false
    }

    $valid = $false
    switch ($Operation) {
        "submit" {
            $valid = (Test-JsonObjectProperty -Object $response -Name "task_id") -and
                (Test-JsonObjectProperty -Object $response -Name "request_id") -and
                (Test-JsonObjectProperty -Object $response -Name "reused") -and
                (Test-JsonNumber -Value $response.task_id) -and
                ($response.request_id -is [string]) -and
                ($response.request_id.Length -gt 0) -and
                ([string]::IsNullOrEmpty($ExpectedRequestId) -or $response.request_id -ceq $ExpectedRequestId) -and
                ($response.reused -is [bool])
        }
        "lookup" {
            $taskIdProperty = (Get-JsonProperty -Object $response -Name "task_id")
            $taskIdValue = if ($null -ne $taskIdProperty) {
                $taskIdProperty.Value
            } else {
                $null
            }
            $hasAcceptedFields = (Test-JsonObjectProperty -Object $response -Name "task_id") -and
                (Test-JsonObjectProperty -Object $response -Name "request_id") -and
                (Test-JsonObjectProperty -Object $response -Name "reused") -and
                !(Test-JsonObjectProperty -Object $response -Name "state") -and
                (Test-JsonNumber -Value $taskIdValue) -and
                ($response.request_id -is [string]) -and
                ($response.request_id.Length -gt 0) -and
                ([string]::IsNullOrEmpty($ExpectedRequestId) -or $response.request_id -ceq $ExpectedRequestId) -and
                ($response.reused -is [bool])
            $states = @("not_found", "not_started", "accepted", "ambiguous", "removing", "removed")
            $stateTaskIdValid = if (Test-JsonObjectProperty -Object $response -Name "state") {
                switch ([string]$response.state) {
                    { $_ -ceq "not_found" -or $_ -ceq "not_started" -or $_ -ceq "ambiguous" } {
                        $null -eq $taskIdValue
                    }
                    { $_ -ceq "accepted" -or $_ -ceq "removing" -or $_ -ceq "removed" } {
                        Test-JsonNumber -Value $taskIdValue
                    }
                    default {
                        $false
                    }
                }
            } else {
                $false
            }
            $hasState = (Test-JsonObjectProperty -Object $response -Name "state") -and
                !(Test-JsonObjectProperty -Object $response -Name "reused") -and
                ($response.state -is [string]) -and
                ($states -ccontains $response.state) -and
                (Test-JsonObjectProperty -Object $response -Name "request_id") -and
                ($response.request_id -is [string]) -and
                ($response.request_id.Length -gt 0) -and
                ([string]::IsNullOrEmpty($ExpectedRequestId) -or $response.request_id -ceq $ExpectedRequestId) -and
                (Test-JsonObjectProperty -Object $response -Name "task_id") -and
                $stateTaskIdValid
            $valid = $hasAcceptedFields -or $hasState
        }
        { $_ -eq "status" -or $_ -eq "doctor_full" } {
            $valid = (Test-JsonObjectProperty -Object $response -Name "tasks") -and
                (Test-JsonTaskMap -Tasks $response.tasks)
        }
        { $_ -eq "status_summary" -or $_ -eq "doctor" } {
            # The compact queue view (status --summary, and doctor's default
            # queue section).  `summary: true` distinguishes this shape from
            # the full decorated map; requiring it keeps a caller from reading
            # full-status fields off a summary response.
            $valid = (Test-JsonObjectProperty -Object $response -Name "summary") -and
                # A BOOLEAN, like the POSIX twin's `.summary == true`: `-eq
                # $true` is loose and accepts the STRING "true" (and the number
                # 1), so a summary body without the marker would pass this
                # client and be refused by the other one (measured 2026-11-19
                # on pwsh 7.5.4; smoke/12 pins the string case).
                ($response.summary -is [bool]) -and
                ($response.summary -eq $true) -and
                (Test-JsonObjectProperty -Object $response -Name "tasks") -and
                (Test-JsonSummaryMap -Tasks $response.tasks)
        }
        "status_task" {
            $taskObject = if (Test-JsonObjectProperty -Object $response -Name "task") {
                $response.task
            } else {
                $null
            }
            $taskIdValue = if (Test-JsonObjectProperty -Object $taskObject -Name "id") {
                $taskObject.id
            } else {
                $null
            }
            $valid = ($taskObject -is [pscustomobject]) -and
                (Test-JsonNumber -Value $taskIdValue) -and
                (Test-TaskIdMatch -Actual $taskIdValue -Expected $ExpectedTaskId) -and
                (Test-JsonObjectProperty -Object $taskObject -Name "status") -and
                ($taskObject.status -is [pscustomobject])
        }
        "remove_batch" {
            # A JSON `null` body is NOT an empty batch, though ConvertFrom-Json
            # maps both `null` and `[]` to $null (measured 2026-11-19 on pwsh
            # 7.5.4).  The POSIX twin's filter requires the response to be a
            # real array, so a null body was a protocol violation there and a
            # successful removal here.  The raw text is the only place the two
            # shapes are still distinguishable on PS 5.1 (which has no
            # -NoEnumerate to keep `[]` from collapsing), so it is passed down
            # and the root shape is decided there.
            $valid = Test-JsonBatchRemoveResult -Response $response -RawText $Output
        }
        "logs" {
            $taskObject = if (Test-JsonObjectProperty -Object $response -Name "task") {
                $response.task
            } else {
                $null
            }
            $taskIdProperty = if (Test-JsonObjectProperty -Object $taskObject -Name "id") {
                (Get-JsonProperty -Object $taskObject -Name "id")
            } else {
                $null
            }
            $taskIdValue = if ($null -ne $taskIdProperty) { $taskIdProperty.Value } else { $null }
            $hasPlainOutput = (Test-JsonObjectProperty -Object $response -Name "output") -and
                ($response.output -is [string]) -and
                !(Test-JsonObjectProperty -Object $response -Name "output_encoding") -and
                !(Test-JsonObjectProperty -Object $response -Name "output_base64")
            $hasBase64Output = (Test-JsonObjectProperty -Object $response -Name "output") -and
                ($null -eq $response.output) -and
                (Test-JsonObjectProperty -Object $response -Name "output_encoding") -and
                ($response.output_encoding -is [string]) -and
                ($response.output_encoding -ceq "base64") -and
                (Test-JsonObjectProperty -Object $response -Name "output_base64") -and
                (Test-Base64String -Value $response.output_base64)
            $valid = (Test-JsonObjectProperty -Object $response -Name "task") -and
                ($taskObject -is [pscustomobject]) -and
                (Test-JsonNumber -Value $taskIdValue) -and
                (Test-TaskIdMatch -Actual $taskIdValue -Expected $ExpectedTaskId) -and
                ($hasPlainOutput -or $hasBase64Output)
        }
        "wait" {
            $valid = (Test-JsonObjectProperty -Object $response -Name "task") -and
                ($response.task -is [pscustomobject]) -and
                (Test-JsonObjectProperty -Object $response.task -Name "id") -and
                (Test-JsonNumber -Value $response.task.id) -and
                (Test-TaskIdMatch -Actual $response.task.id -Expected $ExpectedTaskId) -and
                (Test-JsonObjectProperty -Object $response.task -Name "status") -and
                ($response.task.status -is [pscustomobject]) -and
                (Test-JsonObjectProperty -Object $response.task.status -Name "Done") -and
                ($response.task.status.Done -is [pscustomobject]) -and
                (Test-JsonObjectProperty -Object $response.task.status.Done -Name "result") -and
                (($response.task.status.Done.result -is [string] -and $response.task.status.Done.result.Length -gt 0) -or
                    ($response.task.status.Done.result -is [pscustomobject] -and
                        @($response.task.status.Done.result.PSObject.Properties).Count -gt 0))
            if (!$valid) {
                $valid = (Test-JsonObjectProperty -Object $response -Name "task_id") -and
                    (Test-JsonNumber -Value $response.task_id) -and
                    (Test-TaskIdMatch -Actual $response.task_id -Expected $ExpectedTaskId) -and
                    (Test-JsonObjectProperty -Object $response -Name "state") -and
                    (($response.state -ceq "removed") -or ($response.state -ceq "unavailable"))
            }
        }
        "cancel" {
            $valid = (Test-JsonObjectProperty -Object $response -Name "task_id") -and
                (Test-JsonNumber -Value $response.task_id) -and
                (Test-TaskIdMatch -Actual $response.task_id -Expected $ExpectedTaskId) -and
                (Test-JsonObjectProperty -Object $response -Name "action") -and
                ($response.action -ceq "cancel_requested") -and
                (Test-JsonObjectProperty -Object $response -Name "cancellation_requested_at") -and
                (Test-JsonTimestamp -Value $response.cancellation_requested_at) -and
                (!(Test-JsonObjectProperty -Object $response -Name "cancellation_mode") -or
                    ($response.cancellation_mode -ceq "queued_removed"))
        }
        "cancel_pending" {
            $valid = (Test-JsonObjectProperty -Object $response -Name "task_id") -and
                (Test-JsonNumber -Value $response.task_id) -and
                (Test-TaskIdMatch -Actual $response.task_id -Expected $ExpectedTaskId) -and
                (Test-JsonObjectProperty -Object $response -Name "state") -and
                ($response.state -ceq "cancellation_pending") -and
                (Test-JsonObjectProperty -Object $response -Name "cancellation_requested_at") -and
                (Test-JsonTimestamp -Value $response.cancellation_requested_at)
        }
        "remove" {
            $valid = (Test-JsonObjectProperty -Object $response -Name "task_id") -and
                (Test-JsonNumber -Value $response.task_id) -and
                (Test-TaskIdMatch -Actual $response.task_id -Expected $ExpectedTaskId) -and
                # A BOOLEAN, not PowerShell's loose -eq: `-eq` turns the
                # strings "True" and the number 1 into $true (measured
                # 2026-11-18 on pwsh 7.5.4), while the POSIX twin's jq filter
                # requires a real boolean and contract.md says every protocol
                # value is matched in its canonical form.  Same for
                # output_encoding below ("BASE64" -eq "base64" is $true).
                (Test-JsonObjectProperty -Object $response -Name "removed") -and ($response.removed -is [bool]) -and ($response.removed -eq $true)
        }
        default {
            $valid = ($response -is [pscustomobject])
        }
    }

    if ($valid) {
        return $true
    }

    [Console]::Error.WriteLine("$($script:Program): remote $Operation response failed the AgentQ JSON protocol validation")
    Write-ResponseMetadata -Output $Output
    return $false
}

function Test-AgentQWaitContract {
    param(
        [string]$Output,
        [int]$ExitCode,
        [string]$ExpectedTaskId = ""
    )

    # Exit 1 has a documented second source: `pueue wait` returned 0 while the
    # task snapshot had not reached a terminal state, and the server answers
    # with an EMPTY body plus `pueue wait exited 0 before task M completed`
    # (contract.md's exit-code section).  The Done/Failed checks below would
    # report that shape as exit 2 ("protocol error"), the opposite of the
    # documented 1 -- the POSIX twin carries the same exception.  Only a
    # byte-empty body and only status 1: anything else still fails closed.
    if (($ExitCode -eq 1) -and [string]::IsNullOrEmpty($Output)) {
        return $true
    }

    if (!(Test-AgentQJsonResponse -Operation "wait" -Output $Output -ExpectedTaskId $ExpectedTaskId)) {
        return $false
    }

    try {
        if ([string]::IsNullOrWhiteSpace($Output)) {
            return $false
        }
        $parsed = ConvertFrom-AgentQJsonText -Text $Output
        if ($ExitCode -eq 0) {
            return $parsed.task.status.Done.result -ceq "Success"
        }
        if ($ExitCode -eq 1) {
            return (Test-JsonObjectProperty -Object $parsed -Name "task") -and
                ($parsed.task -is [pscustomobject]) -and
                (Test-JsonObjectProperty -Object $parsed.task -Name "status") -and
                ($parsed.task.status -is [pscustomobject]) -and
                (Test-JsonObjectProperty -Object $parsed.task.status -Name "Done") -and
                ($parsed.task.status.Done -is [pscustomobject]) -and
                (Test-JsonObjectProperty -Object $parsed.task.status.Done -Name "result") -and
                (($parsed.task.status.Done.result -is [string] -and $parsed.task.status.Done.result.Length -gt 0) -or
                    ($parsed.task.status.Done.result -is [pscustomobject] -and
                        @($parsed.task.status.Done.result.PSObject.Properties).Count -gt 0)) -and
                # Case-SENSITIVE (-cne), like the POSIX twin's
                # `.status.Done.result != "Success"`.  PowerShell's `-ne` is
                # case-insensitive, so a result of "success"/"SUCCESS" satisfied
                # "not the Success sentinel" and the contract was REFUSED: a
                # task the server reports as failed (exit 1, result "success")
                # came back as exit 2 "failed the AgentQ exit/result contract"
                # from this client and as the task's own exit 1 from the POSIX
                # one.  Measured 2026-11-19 on pwsh 7.5.4 with a stub ssh;
                # smoke/12's validator table pins both directions.
                ($parsed.task.status.Done.result -cne "Success")
        }
        if ($ExitCode -eq 5) {
            return ($parsed.state -ceq "removed") -and (Test-JsonNumber -Value $parsed.task_id)
        }
        if ($ExitCode -eq 6) {
            return ($parsed.state -ceq "unavailable") -and (Test-JsonNumber -Value $parsed.task_id)
        }
        return $true
    } catch {
        return $false
    }
}

function Test-SshTransportError {
    param([string]$Diagnostics)

    if ([string]::IsNullOrWhiteSpace($Diagnostics)) {
        return $false
    }

    $normalized = $Diagnostics -replace "`r", ""
    $pattern = '^(ssh: connect to host [^\s]+ port [0-9]+: (Connection (refused|timed out|reset by peer|aborted)|Operation timed out|No route to host|Network is unreachable|Host is down)|Connection reset by [^\s]+ port [0-9]+\.?|Connection to [^\s]+ closed by remote host\.?|Connection timed out during banner exchange|banner exchange: Connection to [^\s]+ port [0-9]+: (Connection (timed out|reset by peer)|No route to host|Network is unreachable|Host is down)|kex_exchange_identification: (read: )?(Connection (reset by peer|timed out|refused)|No route to host|Network is unreachable|Host is down)|client_loop: .* (Broken pipe|Connection reset by peer)|packet_write_wait: Connection to [^:]+: Broken pipe|Write failed: Broken pipe|Read from remote host [^:]+: Connection reset by peer|Timeout, server [^\s]+ not responding\.)$'
    return [regex]::IsMatch($normalized, $pattern, [System.Text.RegularExpressions.RegexOptions]::Multiline)
}

function Convert-ToPosixQuotedArgument {
    param([string]$Value)

    $singleQuote = [string][char]39
    $quoteEscape = $singleQuote + [string][char]92 + $singleQuote + $singleQuote
    return $singleQuote + $Value.Replace($singleQuote, $quoteEscape) + $singleQuote
}

function New-UnixRemoteInvocation {
    param(
        [string[]]$Arguments,
        [int]$WaitBudgetSeconds = 0
    )

    # The wrapper is the POSIX client's, byte for byte (remote_base_command in
    # client/unix/agentq).  The two clients are one contract, so the same argv
    # against the same unix target must produce the same remote command; a
    # differential on the decoded command is what smoke/12 now runs.
    #
    # The budget clause is load-bearing, not decoration.  Before 2026-10-28
    # this wrapper had no AGENTQ_WAIT_BUDGET handling and the wait path never
    # set the variable, so a timed-out `wait --timeout` left the remote
    # `agentq-server wait` (and its `pueue wait --quiet` child) alive until the
    # task ended -- measured over a real sshd: 1,2,3,4,5 orphans across five
    # polls, where the POSIX client against the same target left 0.  The bound
    # is conditional because `timeout` is not guaranteed on PATH (macOS ships
    # none), in which case the budget stays local-only, exactly as the POSIX
    # twin documents.
    $script = 'agentq_run() { agentq_server="$HOME/.local/bin/agentq"; if [ -n "$AGENTQ_WAIT_BUDGET" ] && command -v timeout >/dev/null 2>&1; then exec timeout "$AGENTQ_WAIT_BUDGET" "$agentq_server" "$@"; fi; exec "$agentq_server" "$@"; }; agentq_run'
    if ($WaitBudgetSeconds -gt 0) {
        # A leading assignment statement, not a `timeout <N>s <command>`
        # prefix: the command begins with a function definition, which shell
        # grammar allows only in command position (measured 2026-10-16 on the
        # POSIX twin -- a prefix makes the whole line a syntax error and every
        # wait dies with an empty response).
        $script = "AGENTQ_WAIT_BUDGET=${WaitBudgetSeconds}s; " + $script
    }
    foreach ($argument in $Arguments) {
        $script += " " + (Convert-ToPosixQuotedArgument -Value $argument)
    }
    # The script travels base64-encoded, NOT as a command-line argument.
    # PowerShell 5.1 wraps a native argument containing a space in double quotes
    # but does not escape the double quotes already inside it, so handing this
    # script to ssh through `& $script:SshPath @sshArguments` splits it: `"$@"`
    # arrives as `$@` and the remote shell then word-splits every argument a
    # second time, so `--workdir '/tmp/my dir'` reaches the server as two
    # arguments.  Measured against the model smoke/09 calibrates and executed
    # both ways in a real shell -- see PLAN.md A21 and smoke/20.  The base64
    # alphabet needs no quoting, so the command line survives whatever the local
    # PowerShell does to it; `sh` is last in the pipeline, so the script's exit
    # status is still what ssh returns.
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($script))
    $command = "printf %s $encoded | base64 -d | sh"
    # The LOCAL command line, measured, not assumed: CreateProcess caps a
    # Windows command line at 32767 characters, and this payload rides ONE argv
    # element of the local ssh.exe.  Exceeding it is not a clean failure -- the
    # launch itself fails, the client dies with an unclassified exit 1, and
    # the diagnostic is redacted, so the operator is told nothing about the
    # real cause.  Refuse here instead, with the same "stage it as a file"
    # instruction the size guard gives.
    $localCommandLineLength = $script:LocalCommandLineFixedOverhead + $command.Length
    if ($localCommandLineLength -gt $script:LocalCommandLineLimit) {
        Stop-AgentQ ("the remote command is too long for this platform's local ssh command line (" +
            $localCommandLineLength + " characters, limit " + $script:LocalCommandLineLimit +
            "); stage the script as a file and submit a command that reads it")
    }
    return [pscustomobject]@{
        Command = $command
        Input = $null
    }
}

function Convert-ArgumentsToBase64 {
    param([string[]]$Arguments)

    $bytes = [System.Collections.Generic.List[byte]]::new()
    foreach ($argument in $Arguments) {
        if ($argument.IndexOf([char]0) -ge 0) {
            Stop-AgentQ "arguments cannot contain NUL bytes"
        }
        foreach ($byte in [System.Text.Encoding]::UTF8.GetBytes($argument)) {
            [void]$bytes.Add($byte)
        }
        [void]$bytes.Add(0)
    }
    if ($bytes.Count -eq 0) {
        Stop-AgentQ "internal error: Windows argument stream is empty"
    }
    return [Convert]::ToBase64String($bytes.ToArray())
}

function New-WindowsRemoteInvocation {
    param([string[]]$Arguments)

    $launcherWrapper = @'
$ProgressPreference = "SilentlyContinue"
$maximumArgumentPayloadCharacters = 1048576
# Read stdin one BYTE at a time via the .NET stream.  Measured 2026-10-14 on the
# Windows test host: the 4096-char [Console]::In.Read(char[]) block loop hangs
# intermittently once the payload passes ~4.5K characters (near-certainly past
# ~8.6K) -- a PS 5.1 Console.In block-read stall on the OpenSSH pipe; per-byte
# reads completed 12/12 (payloads up to 53K) with no hang.  The payload is
# base64 ASCII, so byte-wise accumulation is loss-free.
$payloadStream = [Console]::OpenStandardInput()
$payloadBuilder = [System.Text.StringBuilder]::new()
while ($true) {
    $payloadReadByte = $payloadStream.ReadByte()
    if ($payloadReadByte -lt 0) {
        break
    }
    if (($payloadBuilder.Length + 1) -gt $maximumArgumentPayloadCharacters) {
        [Console]::Error.WriteLine("agentq: Windows argument payload exceeds $maximumArgumentPayloadCharacters characters")
        [Console]::Error.WriteLine("agentq-exit:2")
        exit 2
    }
    [void]$payloadBuilder.Append([char]$payloadReadByte)
}
$payload = $payloadBuilder.ToString()
& "C:\ProgramData\AgentQ\agentq-launcher.ps1" -ArgumentsBase64 $payload
$launcherExitCode = Get-Variable -Name LASTEXITCODE -ErrorAction SilentlyContinue
if ($null -eq $launcherExitCode) {
    [Console]::Error.WriteLine("agentq-exit:1")
    exit 1
}
$agentqLauncherExit = [int]$launcherExitCode.Value
[Console]::Error.WriteLine("agentq-exit:$agentqLauncherExit")
exit $agentqLauncherExit
'@
    $encodedWrapper = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($launcherWrapper))
    return [pscustomobject]@{
        Command = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encodedWrapper"
        Input = Convert-ArgumentsToBase64 -Arguments $Arguments
    }
}

function New-RemoteInvocation {
    param(
        [string[]]$Arguments,
        # The client-side wait budget, in seconds; 0 means "no budget".  Only
        # the unix arm carries it remotely -- on a windows target there is no
        # guaranteed `timeout`, exactly as the POSIX twin's
        # `if [ "$remote_platform" != windows ]` gate.
        [int]$WaitBudgetSeconds = 0
    )

    switch ($script:RemotePlatform) {
        "unix" {
            return New-UnixRemoteInvocation -Arguments $Arguments -WaitBudgetSeconds $WaitBudgetSeconds
        }
        "windows" {
            return New-WindowsRemoteInvocation -Arguments $Arguments
        }
        default {
            Stop-AgentQ "internal error: unsupported remote platform: $($script:RemotePlatform)"
        }
    }
}

function Initialize-ClientTransport {
    if (![string]::IsNullOrWhiteSpace($script:SshPath)) {
        return
    }
    $script:SshPath = Resolve-SshPath
    Initialize-RemoteInvocation
}

# Windows remote command lines are TRUNCATED, not rejected, past the remote
# shell's limit -- and that limit depends on the DefaultShell sshd was configured
# with (measured on a real host: Git Bash 8,176 / cmd.exe 8,155 /
# powershell.exe 8,125).  The reparse hardening pushed the protocol probe's script
# to 3,216 characters, an 8,658-character command line: over all three.  The base64
# was cut mid-stream and every command on that host failed, reporting a protocol
# problem that pointed at the deployment rather than at the client.
#
# So the script body does not go on the command line.  It travels on stdin, which
# leaves a fixed 76-character command line however large the script grows.
# Measured on the same host: 8,658 -> rc=1 with empty output (dead);
# 76 -> rc=0 with the correct token.
$script:WindowsProbeCommandLine = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command -"

# Wrap a probe script so its exit status survives the REMOTE shell, not just
# PowerShell.  With DefaultShell=powershell.exe an outer PowerShell flattens a
# native child's non-zero exit code to 1 (measured: inner 2/42/43/44/45/124 all
# arrive as 1), destroying the launcher's 42-45 contract.  Git Bash and cmd.exe
# pass it through.  The fix is out of band: the script prints "agentq-exit:<code>"
# and the caller reads the code from stdout -- measured to survive all three
# outer shells intact while only the exit-code column was flattened.
function Add-ProbeExitToken {
    param([string]$Script)

    # A probe signals failure with `exit N`.  That ends the whole script, so a
    # token line appended after the body would never run -- and under an outer
    # PowerShell the code would arrive flattened to 1 with nothing to recover it.
    # So every `exit N` in the body is rewritten to write the token AT the exit
    # site and then really exit.  The rewrite is anchored to a statement
    # boundary so an `exit` inside a string cannot match.
    # The alternation must allow LEADING INDENTATION before a bare `exit`, not
    # just `^` or `;`.  (?m)^ matches only immediately after a newline, so on an
    # indented multi-line body -- which is what the AgentQ protocol probe is --
    # every `exit N` was skipped and the token line never ran.  Measured: 0 of 7
    # exits rewritten on the real probe body, so under a `DefaultShell` of
    # powershell.exe the 42/43/44/45 codes flattened to 1 with nothing to recover
    # them -- exactly the regression this channel exists to close.  `[ \t]*`
    # covers indentation; the `;` alternative still covers the single-line
    # `; exit N` form the platform probe uses.
    #
    # The first version rewrote `exit N` to `$agentqProbeExit = N` and reported
    # the variable in a trailer.  That was measured wrong on 2026-10-06: an
    # assignment does NOT terminate, and the failure branches are sequential
    # `if` statements, not an if/else chain -- so a missing launcher fell through
    # every later check and the unconditional final `...-ready` write, and the
    # LAST code assigned (44, reparse-unsafe) won the token.  The client then
    # reported "protocol probe failed" + 44 instead of "deployment is
    # incomplete" + 2, and the 42/43 branches were unreachable.  Writing the
    # token before `exit` restores the original control flow exactly.
    $rewritten = [regex]::Replace($Script, '(?m)(^[ \t]*|;[ \t]*)exit ([0-9]+)', '${1}[Console]::Out.Write("agentq-exit:" + $2); exit $2')
    # The probe body travels to `powershell.exe -Command -` on STDIN, and stdin
    # is read in INTERACTIVE mode: a line that opens a block (`if {`, `function
    # {`, `try {`) puts the reader into continuation, and the buffered statement
    # runs only when a BLANK LINE terminates it.  At EOF a pending buffer is
    # DISCARDED SILENTLY -- rc=0, no output, nothing executed.  The protocol
    # probe is a multi-line here-string, so without this terminator the whole
    # probe body is thrown away and every command against a Windows target fails
    # with "protocol probe failed", pointing at the deployment rather than at the
    # client.  Measured on a real Windows host (OpenSSH_for_Windows sshd, PS
    # 5.1): the identical body with one trailing newline -> empty output rc=0;
    # with a blank line appended -> "agentq-windows-launcher-ready" + the exit
    # token.  Reproduced four ways (pwsh 7 and PS 5.1, via Git Bash ssh and via a
    # POSIX ssh).  The platform probe is single-line and so was never affected --
    # which is why only the protocol probe, and only Windows targets, broke.
    return ($rewritten + "`n" +
        # Reached only when the body completed without exiting: the success path.
        '[Console]::Out.Write("agentq-exit:0")' + "`n" +
        'exit 0' + "`n`n")
}

function Get-WindowsProbeCommand {
    $script = '$ProgressPreference = "SilentlyContinue"; [Console]::Out.Write("agentq-windows")'
    return [pscustomobject]@{
        Command = $script:WindowsProbeCommandLine
        Input = (Add-ProbeExitToken -Script $script)
    }
}

function Get-WindowsAgentQProtocolProbeCommand {
    $script = @'
$ProgressPreference = "SilentlyContinue"
$launcher = "C:\ProgramData\AgentQ\agentq-launcher.ps1"
$launcherItem = Get-Item -LiteralPath $launcher -Force -ErrorAction SilentlyContinue
if ($null -eq $launcherItem) {
    [Console]::Out.Write("agentq-windows-launcher-missing")
    exit 42
}
function Test-NonReparseLauncherPath {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $false
    }
    try {
        $fullPath = [System.IO.Path]::GetFullPath($Path)
        $pathItem = Get-Item -LiteralPath $fullPath -Force -ErrorAction SilentlyContinue
        if ($null -eq $pathItem -or $pathItem.PSIsContainer -or
            (($pathItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
            return $false
        }
        $parent = [System.IO.Directory]::GetParent($fullPath)
        if ($null -eq $parent) {
            return $false
        }
        while ($null -ne $parent) {
            $parentItem = Get-Item -LiteralPath $parent.FullName -Force -ErrorAction SilentlyContinue
            if ($null -eq $parentItem -or !$parentItem.PSIsContainer -or
                (($parentItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
                return $false
            }
            $parent = $parent.Parent
        }
    } catch {
        return $false
    }
    return $true
}
if (!(Test-NonReparseLauncherPath -Path $launcher)) {
    [Console]::Out.Write("agentq-windows-launcher-invalid")
    exit 44
}
$maximumLauncherBytes = 262144
$launcherStream = $null
try {
    $launcherStream = [System.IO.File]::Open(
        $launcher,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::Read
    )
    $launcherBytes = [byte[]]::new($maximumLauncherBytes + 1)
    $launcherOffset = 0
    while ($launcherOffset -lt $launcherBytes.Length) {
        $readCount = $launcherStream.Read($launcherBytes, $launcherOffset, $launcherBytes.Length - $launcherOffset)
        if ($readCount -eq 0) {
            break
        }
        $launcherOffset += $readCount
    }
} catch {
    [Console]::Out.Write("agentq-windows-launcher-invalid")
    exit 44
} finally {
    if ($null -ne $launcherStream) {
        $launcherStream.Dispose()
    }
}
if ($launcherOffset -gt $maximumLauncherBytes) {
    [Console]::Out.Write("agentq-windows-launcher-too-large")
    exit 45
}
try {
    if ($launcherOffset -ge 3 -and $launcherBytes[0] -eq 0xEF -and $launcherBytes[1] -eq 0xBB -and $launcherBytes[2] -eq 0xBF) {
        $launcherEncoding = [System.Text.UTF8Encoding]::new($true, $true)
        $launcherContentOffset = 3
    } elseif ($launcherOffset -ge 2 -and $launcherBytes[0] -eq 0xFF -and $launcherBytes[1] -eq 0xFE) {
        $launcherEncoding = [System.Text.UnicodeEncoding]::new($false, $true, $true)
        $launcherContentOffset = 2
    } elseif ($launcherOffset -ge 2 -and $launcherBytes[0] -eq 0xFE -and $launcherBytes[1] -eq 0xFF) {
        $launcherEncoding = [System.Text.UnicodeEncoding]::new($true, $true, $true)
        $launcherContentOffset = 2
    } else {
        $launcherEncoding = [System.Text.UTF8Encoding]::new($false, $true)
        $launcherContentOffset = 0
    }
    $contents = $launcherEncoding.GetString($launcherBytes, $launcherContentOffset, $launcherOffset - $launcherContentOffset)
} catch {
    [Console]::Out.Write("agentq-windows-launcher-invalid")
    exit 44
}
if (!(Test-NonReparseLauncherPath -Path $launcher)) {
    [Console]::Out.Write("agentq-windows-launcher-invalid")
    exit 44
}
if ($contents.IndexOf("ArgumentsBase64", [System.StringComparison]::Ordinal) -lt 0) {
    [Console]::Out.Write("agentq-windows-launcher-incompatible")
    exit 43
}
[Console]::Out.Write("agentq-windows-launcher-ready")
'@
    return [pscustomobject]@{
        Command = $script:WindowsProbeCommandLine
        Input = (Add-ProbeExitToken -Script $script)
    }
}

# Read a probe's status from its out-of-band token when it carries one.
#
# A Windows probe ends by printing "agentq-exit:<code>" (see Add-ProbeExitToken).
# That is authoritative, because an outer PowerShell flattens the SSH exit code
# to 1 when sshd's DefaultShell is powershell.exe.  Without the token the probe
# is not one of ours, so the SSH exit code stands.
function Resolve-ProbeExitToken {
    param(
        [int]$SshExitCode,
        [string]$Output
    )
    # The token is read the way the POSIX twin reads it, not the way a
    # PowerShell regex naturally would.  Measured 2026-11-20 with the same stub
    # sequence fed to both clients, three divergences:
    #   1. `agentq-windows\nagentq-exit:0\nagentq-exit:300`: the twin takes the
    #      LAST occurrence only, finds 300, rejects it (256-999 is not a
    #      protocol code) and falls back to the SSH exit code.  This copy
    #      BACKTRACKED to the earlier 0 and reported success -- so a remote
    #      could plant `agentq-exit:0` and then a garbage token to steer the
    #      reader, which is the exact forgery the last-match rule exists to
    #      stop.
    #   2. `agentq-exit:1234`: the twin takes the leading digit run, sees four
    #      digits and ignores the token; the `{1,3}` regex here matched "123"
    #      and accepted it.
    #   3. `agentq-exit:007`: both copies read it as 7 (leading zeros are digits
    #      like any other); `agentq-exit:0007` is FOUR digits, so both copies
    #      ignore it -- the twin's `{1,3}` and this copy's `Length -le 3` agree.
    #   4. `agentq-exit:5` followed by a TAB or an NBSP: the PROBE path in the
    #      twin reads the leading digit run with no line-end anchor (`${var%%[!0123456789]*}`),
    #      so a trailing blank is fine THERE -- the strict line-end anchor
    #      belongs to the OPERATION path's stderr reader, a different parser
    #      (measured 2026-11-20).  Do not add a terminator requirement here.
    # So: last occurrence, leading digit run, 1-3 digits, <= 255, else ignore
    # the token entirely.  The output keeps everything BEFORE that occurrence,
    # with the trailing newlines the POSIX command substitution would strip.
    $markerIndex = $Output.LastIndexOf("agentq-exit:", [System.StringComparison]::Ordinal)
    if ($markerIndex -ge 0) {
        $afterMarker = $Output.Substring($markerIndex + "agentq-exit:".Length)
        $digitRun = [regex]::Match($afterMarker, '^[0-9]+')
        if ($digitRun.Success) {
            $tokenText = $digitRun.Value
            if (($tokenText.Length -le 3)) {
                $tokenCode = [int]$tokenText
                if (($tokenCode -le 255)) {
                    return [pscustomobject]@{
                        ExitCode = $tokenCode
                        Output = (Remove-TrailingNewlines -Value $Output.Substring(0, $markerIndex))
                    }
                }
            }
        }
    }
    return [pscustomobject]@{ ExitCode = $SshExitCode; Output = $Output }
}

# The probe markers are compared with -ceq / -clike, NOT -eq / -like: the
# markers are a PROTOCOL (a value the remote writes and this client matches), and
# PowerShell's loose comparison folds case, so a remote answering
# "AGENTQ-WINDOWS" was accepted here while the POSIX twin (whose `case` arms are
# literal) refused it -- measured 2026-11-19 on pwsh 7.5.4.  Same rule the rest
# of the protocol validation follows.
function Confirm-WindowsAgentQProtocol {
    $protocolProbe = Invoke-PlatformProbeWithRecovery -Probe (Get-WindowsAgentQProtocolProbeCommand)
    Resolve-ProbeExitToken -SshExitCode $protocolProbe.ExitCode -Output $protocolProbe.Output |
        ForEach-Object { $protocolProbe.ExitCode = $_.ExitCode; $protocolProbe.Output = $_.Output }
    if (($protocolProbe.ExitCode -eq 0) -and ((Remove-TrailingNewlines -Value $protocolProbe.Output) -ceq "agentq-windows-launcher-ready")) {
        return
    }

    Write-Diagnostics -Diagnostics $protocolProbe.Diagnostics -ExitCode $protocolProbe.ExitCode
    if ($protocolProbe.ExitCode -eq 124) {
        exit 124
    }
    if (($protocolProbe.ExitCode -eq 42) -and ((Remove-TrailingNewlines -Value $protocolProbe.Output) -ceq "agentq-windows-launcher-missing")) {
        Stop-AgentQ "remote Windows AgentQ deployment is incomplete: C:/ProgramData/AgentQ/agentq-launcher.ps1 is missing; upgrade AgentQ on $($script:TargetHost) before using it"
    }
    if (($protocolProbe.ExitCode -eq 43) -and ((Remove-TrailingNewlines -Value $protocolProbe.Output) -ceq "agentq-windows-launcher-incompatible")) {
        Stop-AgentQ "remote Windows AgentQ deployment is incompatible: C:/ProgramData/AgentQ/agentq-launcher.ps1 does not support the ArgumentsBase64 protocol; upgrade AgentQ on $($script:TargetHost) before using it"
    }
    if (($protocolProbe.ExitCode -eq 44) -and ((Remove-TrailingNewlines -Value $protocolProbe.Output) -ceq "agentq-windows-launcher-invalid")) {
        Stop-AgentQ "remote Windows AgentQ deployment is unsafe: C:/ProgramData/AgentQ/agentq-launcher.ps1 or its parent is a reparse path; repair the protected deployment before using it"
    }
    if (($protocolProbe.ExitCode -eq 45) -and ((Remove-TrailingNewlines -Value $protocolProbe.Output) -ceq "agentq-windows-launcher-too-large")) {
        Stop-AgentQ "remote Windows AgentQ deployment is incompatible: C:/ProgramData/AgentQ/agentq-launcher.ps1 exceeds the protocol probe size limit; repair the protected deployment before using it"
    }
    # The probe's OWN status, like the POSIX twin, not a flat 2.  The two
    # clients disagreed here until 2026-10-21: a probe that failed because the
    # SSH transport died returned 255 there and 2 here, and those two codes
    # mean opposite things to a caller (255 = transport, retry; 2 = protocol
    # or argument error, do not).  Measured with a stub ssh that exits 255 and
    # writes the real `Connection refused` line: POSIX 255, Windows 2.
    # Codes 42-45 and 124 were already handled explicitly above; this is the
    # remaining arm, so it must propagate too.  A 0 with a mismatched payload
    # is still a protocol failure -- 2 -- exactly as the POSIX side does.
    $protocolExitCode = $protocolProbe.ExitCode
    if ($protocolExitCode -eq 0) {
        $protocolExitCode = 2
    }
    [Console]::Error.WriteLine("$($script:Program): native Windows AgentQ service protocol probe failed on $($script:TargetHost)")
    exit $protocolExitCode
}

function Confirm-NativeWindowsPlatform {
    $windowsProbe = Invoke-PlatformProbeWithRecovery -Probe (Get-WindowsProbeCommand)
    Resolve-ProbeExitToken -SshExitCode $windowsProbe.ExitCode -Output $windowsProbe.Output |
        ForEach-Object { $windowsProbe.ExitCode = $_.ExitCode; $windowsProbe.Output = $_.Output }
    if (($windowsProbe.ExitCode -eq 0) -and ((Remove-TrailingNewlines -Value $windowsProbe.Output) -ceq "agentq-windows")) {
        $script:RemotePlatform = "windows"
        Confirm-WindowsAgentQProtocol
        return $true
    }

    Write-Diagnostics -Diagnostics $windowsProbe.Diagnostics -ExitCode $windowsProbe.ExitCode
    if ($windowsProbe.ExitCode -eq 124) {
        exit 124
    }
    if (($windowsProbe.ExitCode -eq 0)) {
        # Zero status with an unrecognised payload is a client-side contract
        # failure, not a remote answer -- 2 like any other protocol error.
        Stop-AgentQ "native Windows platform probe returned an unexpected response"
    }
    # Propagate the probe's own status, as the POSIX twin does
    # (`return "$windows_platform_status"`).  This used to collapse every
    # failure to 2, so a dead transport exited 2 ("fix your arguments") here
    # and 255 ("retry") there.  Measured 2026-10-21; the 255/2 collapse had
    # already been fixed in Confirm-WindowsAgentQProtocol, not here.
    [Console]::Error.WriteLine("$($script:Program): native Windows platform probe failed after a Windows shell was detected")
    exit $windowsProbe.ExitCode
}

function Initialize-RemoteInvocation {
    switch ($script:RemotePlatform) {
        "auto" {
            # Cache first, mirroring the POSIX twin: the cache records the
            # PLATFORM verdict, and a hit skips the platform probes -- but NOT
            # the launcher-protocol check.  initialize_remote_invocation on the
            # POSIX side calls probe_windows_agentq_protocol unconditionally
            # once the platform is windows, and platform_cache_write fires
            # before that probe, so an entry is not proof the launcher
            # answered.  Returning here on a windows hit made the two clients
            # disagree on the same host and cache (measured 2026-11-20:
            # POSIX 2 with the "deployment is incomplete" diagnostic, Windows 0
            # against a launcher that reported 42).  Fail closed, as the POSIX
            # comment says: a host whose launcher broke after the entry was
            # written must be re-checked, not trusted.
            if (Read-PlatformProbeCache) {
                if ($script:RemotePlatform -eq "windows") {
                    Confirm-WindowsAgentQProtocol
                }
                return
            }
            $unixProbe = Invoke-PlatformProbeWithRecovery -Probe ([pscustomobject]@{
                Command = "uname -s 2>/dev/null"
                Input = $null
            })
            if ($unixProbe.ExitCode -eq 0) {
                switch (Remove-TrailingNewlines -Value $unixProbe.Output) {
                    { $_ -clike "MINGW*" -or $_ -clike "MSYS*" -or $_ -clike "CYGWIN*" } {
                        [void](Confirm-NativeWindowsPlatform)
                        Write-PlatformProbeCache
                        return
                    }
                    { $_ -clike "Linux*" -or $_ -clike "Darwin*" } {
                        $script:RemotePlatform = "unix"
                        Write-PlatformProbeCache
                        return
                    }
                }
            } elseif ($unixProbe.ExitCode -eq 255) {
                Write-Diagnostics -Diagnostics $unixProbe.Diagnostics -ExitCode $unixProbe.ExitCode
                # 255 is OpenSSH's own failure code, and the POSIX twin returns
                # it without running the Windows probe: either the recovery
                # loop already spent its whole transport-retry budget, or ssh
                # failed for a reason the Windows probe would hit identically
                # (authentication, host key, name resolution).  This arm used
                # to fall through unless the diagnostics happened to contain a
                # recognised transport line, so with a failed ssh that wrote no
                # log the client still spent a SECOND full retry budget on the
                # Windows probe -- and then reported "unable to detect the
                # remote platform" (exit 2) instead of the transport failure
                # (255), which a caller reads as "fix your arguments" rather
                # than "the connection is down".  Measured 2026-10-21 with a
                # stub ssh exiting 255 and writing no -E log: POSIX 255,
                # Windows 2.  Deliberately NOT applied to 124 (a slow host says
                # nothing about the platform).
                [Console]::Error.WriteLine("$($script:Program): SSH transport failed while detecting the remote platform")
                exit 255
            } elseif ($unixProbe.ExitCode -eq 124) {
                # Deliberately does NOT exit: the POSIX twin keeps going here,
                # because a probe timeout on a slow host says nothing about the
                # platform, and the Windows probe is the only way to find out.
                # It used to exit 124 here, so a slow-but-Windows host failed a
                # command the POSIX client completed.  Measured divergence
                # 2026-10-21 (this file's own comment below already said the
                # 255 rule was "deliberately NOT applied to 124").
                Write-Diagnostics -Diagnostics $unixProbe.Diagnostics -ExitCode $unixProbe.ExitCode
            }

            $windowsProbe = Invoke-PlatformProbeWithRecovery -Probe (Get-WindowsProbeCommand)
            Resolve-ProbeExitToken -SshExitCode $windowsProbe.ExitCode -Output $windowsProbe.Output |
                ForEach-Object { $windowsProbe.ExitCode = $_.ExitCode; $windowsProbe.Output = $_.Output }
            if (($windowsProbe.ExitCode -eq 0) -and ((Remove-TrailingNewlines -Value $windowsProbe.Output) -ceq "agentq-windows")) {
                $script:RemotePlatform = "windows"
                Confirm-WindowsAgentQProtocol
                Write-PlatformProbeCache
                return
            }
            Write-Diagnostics -Diagnostics $windowsProbe.Diagnostics -ExitCode $windowsProbe.ExitCode
            # No exit 124 here either: with the unix probe timed out and the
            # Windows probe timed out too, the POSIX twin takes its "both
            # failed" arm, which prints the unsupported-platform line and
            # returns the LOCAL probe's status (2 only when that status is 0,
            # which cannot happen in this arm).  Exiting 124 here instead made
            # the same input mean "timeout" on Windows and "unsupported
            # platform" on POSIX.  The both-failed arm below now owns it and
            # propagates the unix probe's status.
            if (($unixProbe.ExitCode -ne 0) -and ($windowsProbe.ExitCode -ne 0)) {
                # Twin of `return "$local_platform_status"`: the local (unix)
                # probe's own status is the answer -- 255 stays 255, 124 stays
                # 124, and only a zero status (impossible here) would become 2.
                # Stop-AgentQ is fixed at 2, so this writes the same message and
                # exits with the propagated code itself.
                $localProbeExitCode = if ($unixProbe.ExitCode -ne 0) { $unixProbe.ExitCode } else { 2 }
                [Console]::Error.WriteLine("$($script:Program): unable to detect the remote platform; set AGENTQ_REMOTE_PLATFORM to unix or windows only when the target is known")
                exit $localProbeExitCode
            }
            # The probe output is remote-controlled.  Print it as a single
            # charset-limited token -- first line, ASCII word characters only,
            # capped -- so it can never inject ANSI sequences, extra lines, or a
            # forged line-initial "agentq:" prefix.  Measured on the POSIX twin
            # (2026-10-06): a remote whose uname-probe stdout was
            # "FreeBSD\n\033[2Jagentq: remote failure reason: lock_contention"
            # forged a line byte-identical to the client's own reason output.
            $unixProbeHint = ($unixProbe.Output -split "`n")[0]
            $unixProbeHint = ($unixProbeHint -replace '[^A-Za-z0-9_.-]', '')
            if ($unixProbeHint.Length -gt 32) { $unixProbeHint = $unixProbeHint.Substring(0, 32) }
            if ([string]::IsNullOrEmpty($unixProbeHint)) { $unixProbeHint = 'empty' }
            Stop-AgentQ "unsupported or undetectable remote platform (probe reported: $unixProbeHint)"
        }
        "unix" {
            return
        }
        "windows" {
            Confirm-WindowsAgentQProtocol
            return
        }
        default {
            Stop-AgentQ "AGENTQ_REMOTE_PLATFORM must be auto, unix, or windows"
        }
    }
}

function Invoke-SubmitWithRecovery {
    param(
        [string]$RequestId,
        [pscustomobject]$SubmitInvocation,
        [pscustomobject]$LookupInvocation
    )

    $attempt = 0
    while ($true) {
        $result = Invoke-SshLogged -RemoteCommand $SubmitInvocation.Command -InputPayload $SubmitInvocation.Input
        if ($result.ExitCode -eq 0) {
            if (!(Test-AgentQJsonResponse -Operation "submit" -Output $result.Output -ExpectedRequestId $RequestId)) {
                Write-Diagnostics -Diagnostics $result.Diagnostics -ExitCode $result.ExitCode
                return 2
            }
            Write-OperationOutput -Output $result.Output
            return 0
        }
        Write-Diagnostics -Diagnostics $result.Diagnostics -ExitCode $result.ExitCode
        if (($result.ExitCode -ne 255) -or !(Test-SshTransportError -Diagnostics $result.TransportDiagnostics)) {
            Write-OperationOutput -Output $result.Output
            return $result.ExitCode
        }

        $attempt += 1
        if ($attempt -gt [int]$script:SubmitRetryAttempts) {
            [Console]::Error.WriteLine("$($script:Program): SSH transport remained unavailable while submitting request $RequestId; recover later with: $($script:Program) --host $($script:TargetHost) lookup $RequestId")
            return 255
        }

        [Console]::Error.WriteLine("$($script:Program): SSH transport lost while submitting request $RequestId; reconciling attempt $attempt/$($script:SubmitRetryAttempts)...")
        Start-Sleep -Seconds ([int]$script:SubmitRetryDelay)
        $lookup = Invoke-SshLogged -RemoteCommand $LookupInvocation.Command -InputPayload $LookupInvocation.Input
        Write-Diagnostics -Diagnostics $lookup.Diagnostics -ExitCode $lookup.ExitCode
        if ($lookup.ExitCode -eq 0) {
            if (!(Test-AgentQJsonResponse -Operation "lookup" -Output $lookup.Output -ExpectedRequestId $RequestId)) {
                return 2
            }
            Write-OperationOutput -Output $lookup.Output
            return 0
        }
        if ($lookup.ExitCode -in @(3, 4, 5)) {
            if (!(Test-AgentQJsonResponse -Operation "lookup" -Output $lookup.Output -ExpectedRequestId $RequestId)) {
                return 2
            }
        }
        if ($lookup.ExitCode -eq 3) {
            continue
        }
        if (($lookup.ExitCode -eq 255) -and (Test-SshTransportError -Diagnostics $lookup.TransportDiagnostics)) {
            continue
        }
        Write-OperationOutput -Output $lookup.Output
        return $lookup.ExitCode
    }
}

function Invoke-SafeOperationWithRecovery {
    param(
        [string]$OperationName,
        [pscustomobject]$Invocation,
        [string]$ExpectedRequestId = "",
        [string]$ExpectedTaskId = "",
        [int]$WaitTimeoutSeconds = 0,
        # The validation profile: usually the operation name, but the status
        # and doctor modes answer with shapes of their own, so their call sites
        # pass it explicitly rather than weakening the shared validator.
        [string]$ResponseProfile = ""
    )
    $validationProfile = if (![string]::IsNullOrEmpty($ResponseProfile)) { $ResponseProfile } else { $OperationName }

    $attempt = 0
    while ($true) {
        if (($OperationName -eq "wait") -and ($WaitTimeoutSeconds -gt 0)) {
            $result = Invoke-WaitSshWithTimeout -RemoteCommand $Invocation.Command -InputPayload $Invocation.Input -TimeoutSeconds $WaitTimeoutSeconds
            if ($result.ExitCode -eq 124) {
                # The budget elapsed while the task is still running.  Exit 6
                # is the contract's "final state could not be confirmed"
                # class -- a timed-out wait is exactly that, not an error and
                # not retryable.
                [Console]::Error.WriteLine("$($script:Program): wait budget of $WaitTimeoutSeconds seconds elapsed; task $ExpectedTaskId may still be running")
                return 6
            }
        } else {
            $result = Invoke-SshLogged -RemoteCommand $Invocation.Command -InputPayload $Invocation.Input
        }
        if ($result.ExitCode -eq 0) {
            if (!(Test-AgentQJsonResponse -Operation $validationProfile -Output $result.Output -ExpectedRequestId $ExpectedRequestId -ExpectedTaskId $ExpectedTaskId)) {
                Write-Diagnostics -Diagnostics $result.Diagnostics -ExitCode $result.ExitCode
                return 2
            }
            if (($OperationName -eq "wait") -and !(Test-AgentQWaitContract -Output $result.Output -ExitCode 0 -ExpectedTaskId $ExpectedTaskId)) {
                [Console]::Error.WriteLine("$($script:Program): remote wait response failed the AgentQ exit/result contract for exit 0")
                return 2
            }
            Write-OperationOutput -Output $result.Output
            return 0
        }
        Write-Diagnostics -Diagnostics $result.Diagnostics -ExitCode $result.ExitCode
        if (($OperationName -eq "wait") -and ($result.ExitCode -in @(1, 5, 6)) -and
            !(Test-AgentQWaitContract -Output $result.Output -ExitCode $result.ExitCode -ExpectedTaskId $ExpectedTaskId)) {
            [Console]::Error.WriteLine("$($script:Program): remote wait response failed the AgentQ exit/result contract for exit $($result.ExitCode)")
            return 2
        }
        if (($OperationName -eq "lookup") -and ($result.ExitCode -in @(3, 4, 5))) {
            if (!(Test-AgentQJsonResponse -Operation "lookup" -Output $result.Output -ExpectedRequestId $ExpectedRequestId)) {
                return 2
            }
        }
        if (($result.ExitCode -ne 255) -or !(Test-SshTransportError -Diagnostics $result.TransportDiagnostics)) {
            Write-OperationOutput -Output $result.Output
            return $result.ExitCode
        }

        $attempt += 1
        if ($attempt -gt [int]$script:OperationRetryAttempts) {
            [Console]::Error.WriteLine("$($script:Program): SSH transport remained unavailable while running $OperationName on $($script:TargetHost)")
            return 255
        }
        [Console]::Error.WriteLine("$($script:Program): SSH transport lost while running $OperationName; retrying $attempt/$($script:OperationRetryAttempts)...")
        Start-Sleep -Seconds ([int]$script:OperationRetryDelay)
    }
}

function Invoke-Mutation {
    param(
        [string]$OperationName,
        [pscustomobject]$Invocation,
        [string]$ExpectedTaskId = "",
        # The validation profile: "remove_batch" for the batch form, whose
        # response is an array of per-task results rather than one object.
        [string]$ResponseProfile = ""
    )
    $validationProfile = if (![string]::IsNullOrEmpty($ResponseProfile)) { $ResponseProfile } else { $OperationName }

    $result = Invoke-SshLogged -RemoteCommand $Invocation.Command -InputPayload $Invocation.Input
    Write-Diagnostics -Diagnostics $result.Diagnostics -ExitCode $result.ExitCode
    if ($result.ExitCode -eq 0 -and !(Test-AgentQJsonResponse -Operation $validationProfile -Output $result.Output -ExpectedTaskId $ExpectedTaskId)) {
        return 2
    }
    if (($OperationName -eq "cancel") -and ($result.ExitCode -eq 4)) {
        # The exit code stays 4: it is the server's own contract statement
        # ("cannot decide safely; STOP, do not retry").  A body that fails
        # validation is a reason to trust the response LESS, not to downgrade
        # it to 2 -- which reads as "protocol/parameter error, fix your
        # arguments and try again", the opposite of what a cancellation_pending
        # state requires.  Only a body that PASSED validation may reach stdout;
        # the validator has already printed its diagnostic.  Same rule as the
        # POSIX twin.
        if (Test-AgentQJsonResponse -Operation "cancel_pending" -Output $result.Output -ExpectedTaskId $ExpectedTaskId) {
            Write-OperationOutput -Output $result.Output
        }
        return 4
    }
    # Exit 2 means "protocol/parameter error" and the server writes no body on
    # that path; the POSIX twin suppresses whatever a non-conforming remote
    # put on stdout there (measured 2026-11-20: the same stub gave an empty
    # stdout on POSIX and the JSON body here).  Keep the suppression twin-equal.
    if ($result.ExitCode -ne 2) {
        Write-OperationOutput -Output $result.Output
    }
    return $result.ExitCode
}

$script:SubmitRetryAttempts = Convert-ToPositiveInt32 -Value $script:SubmitRetryAttempts -Name "AGENTQ_SUBMIT_RETRY_ATTEMPTS"
$script:SubmitRetryDelay = Convert-ToPositiveInt32 -Value $script:SubmitRetryDelay -Name "AGENTQ_SUBMIT_RETRY_DELAY"
$script:OperationRetryAttempts = Convert-ToPositiveInt32 -Value $script:OperationRetryAttempts -Name "AGENTQ_OPERATION_RETRY_ATTEMPTS"
$script:OperationRetryDelay = Convert-ToPositiveInt32 -Value $script:OperationRetryDelay -Name "AGENTQ_OPERATION_RETRY_DELAY"
$script:PlatformProbeTimeout = Convert-ToPositiveInt32 -Value $script:PlatformProbeTimeout -Name "AGENTQ_PLATFORM_PROBE_TIMEOUT"
$script:PlatformProbeCacheTtl = Convert-ToPositiveInt32 -Value $script:PlatformProbeCacheTtl -Name "AGENTQ_PLATFORM_PROBE_CACHE_TTL"

# Both directions are UTF-8: ssh emits UTF-8 (protocol responses and task logs
# verbatim), and this client's own output is UTF-8 like the POSIX twin's.
# PS 5.1 decodes a native child's stdout with Console.OutputEncoding, and on a
# zh-CN Windows that is GBK -- measured on the real test host: a CJK word came back
# as `????` (PLAN.md 2026-10-08).  `[Console]::Out` uses the same property, so
# this one line pins decode AND encode for the `& ssh ... 1> file` path (the
# ProcessStartInfo path pins its own encodings).  Guarded: with no usable
# console handle the setter throws, and the platform default is then simply the
# old behaviour.
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
}

# Resolved before anything reaches ssh: the platform probe is itself an ssh call
# and runs before operation dispatch, so a source applied only to the operation
# path would be unreachable.
Resolve-CredentialSource
$script:CredentialOptionLines = Get-CredentialSshOptions

# A config-read failure here (oversized file, undecodable encoding, reparse
# path) must exit 2 with the controlled "agentq: ..." message, like the POSIX
# twin.  Thrown raw it escapes as an unhandled PowerShell exception: exit 1
# (protocol "general failure" -- indistinguishable from an operation failure)
# and a stack-trace dump on stderr.  Measured 2026-10-13 with an oversized and
# an invalidly-encoded AGENTQ_CONFIG.  Get-ConfiguredHost returns "" when the
# config is ABSENT, which is normal and must not be caught.
try {
    $configuredHost = Get-ConfiguredHost
} catch {
    Stop-AgentQ ("invalid AgentQ config: " + $_.Exception.Message)
}
$script:TargetHost = if (!(Test-AsciiWhitespaceOnly $env:AGENTQ_HOST)) { $env:AGENTQ_HOST } else { $configuredHost }
$arguments = @($args)
$position = 0
while ($position -lt $arguments.Count) {
    if ($arguments[$position] -eq "--host") {
        if (($position + 1) -ge $arguments.Count) {
            Stop-AgentQ "--host requires an SSH host"
        }
        $script:TargetHost = $arguments[$position + 1]
        $position += 2
        continue
    }
    if (($arguments[$position] -eq "-h") -or ($arguments[$position] -eq "--help") -or ($arguments[$position] -eq "help")) {
        Show-Usage
        exit 0
    }
    if ($arguments[$position] -eq "--version") {
        # Local only: the CLIENT's version constant (see the POSIX twin).  The
        # server's version comes from doctor's agentq= line; the two are
        # separate deployments and deliberately not negotiated.
        # The POSIX twin prints `<program> <version>` with program = "agentq";
        # $script:Program is "agentq.ps1" (useful in error prefixes, wrong
        # here).  Measured 2026-10-21: the two clients disagreed on this line,
        # so a script parsing --version had to special-case the platform.
        Write-Output "agentq $($script:ClientVersion)"
        exit 0
    }
    break
}

if (Test-AsciiWhitespaceOnly $script:TargetHost) {
    Stop-AgentQ "no SSH host configured; pass --host or set AGENTQ_HOST"
}
if ($script:TargetHost.StartsWith("-", [System.StringComparison]::Ordinal)) {
    Stop-AgentQ "SSH host must not begin with a hyphen"
}
if ($position -ge $arguments.Count) {
    Show-Usage -ToStandardError
    exit 2
}

$operation = $arguments[$position]
$position += 1
# PowerShell's `switch` and `-eq` fold case, and that folding is not ASCII-only:
# `loo<U+212A>up` matches "lookup" and --wor<U+212A>dir -eq "--workdir" is True,
# while [StringComparison]::OrdinalIgnoreCase (correctly) says False (measured
# 2026-12-03).  POSIX `case` compares bytes, so the same argv is an unknown
# command there and was accepted here -- one input, two answers.  Option and
# command words are ASCII by definition, so a non-ASCII one is rejected before
# it can be folded into a match.
if ([regex]::IsMatch($operation, '[^\x00-\x7F]')) {
    Stop-AgentQ "unknown command: $operation"
}
switch ($operation) {
    "submit" {
        $workdir = ""
        $label = "command"
        $requestId = ""
        $requestIdGiven = $false
        $stdinScript = $false
        $commandStart = -1
        while ($position -lt $arguments.Count) {
            $optionToken = $arguments[$position]
            if ($optionToken.StartsWith("-") -and [regex]::IsMatch($optionToken, '[^\x00-\x7F]')) {
                Stop-AgentQ "unknown submit option: $optionToken"
            }
            switch ($arguments[$position]) {
                "--workdir" {
                    if (($position + 1) -ge $arguments.Count) {
                        Stop-AgentQ "--workdir requires a directory"
                    }
                    $workdir = $arguments[$position + 1]
                    $position += 2
                    continue
                }
                "--label" {
                    if (($position + 1) -ge $arguments.Count) {
                        Stop-AgentQ "--label requires a label"
                    }
                    if ([string]::IsNullOrEmpty($arguments[$position + 1])) {
                        # `remove --label` refuses an empty label; see the POSIX twin.
                        Stop-AgentQ "--label must not be empty"
                    }
                    if ($arguments[$position + 1].StartsWith("agentq:", [System.StringComparison]::Ordinal)) {
                        # AgentQ's own Pueue label namespace; see the POSIX twin.
                        Stop-AgentQ "label cannot start with the reserved prefix agentq:"
                    }
                    $label = $arguments[$position + 1]
                    $position += 2
                    continue
                }
                "--request-id" {
                    if (($position + 1) -ge $arguments.Count) {
                        Stop-AgentQ "--request-id requires a value"
                    }
                    $requestIdGiven = $true
                    $requestId = $arguments[$position + 1]
                    $position += 2
                    continue
                }
                "--stdin-script" {
                    $stdinScript = $true
                    $position += 1
                    continue
                }
                "--" {
                    $commandStart = $position + 1
                    $position = $arguments.Count
                    continue
                }
                default {
                    Stop-AgentQ "unknown submit option: $($arguments[$position])"
                }
            }
        }
        if ([string]::IsNullOrEmpty($workdir) -or
            ($workdir -match '^[ \t\n\r\f\v]*$')) {
            # ASCII whitespace only, spelled explicitly: .NET `\s` also matches
            # U+0085, NBSP and U+3000, while the POSIX twin's `[[:space:]]`
            # followed the locale and never matched U+0085 -- so the same argv
            # got opposite answers depending on the caller's locale (measured
            # 2026-11-09).  Both twins use this ASCII set; anything else is a
            # value and the server rejects it as a non-absolute path.
            Stop-AgentQ "--workdir is required"
        }
        if ($stdinScript) {
            if ($commandStart -ge 0 -and $commandStart -lt $arguments.Count) {
                Stop-AgentQ "submit --stdin-script takes the script from standard input; drop the command after --"
            }
        } else {
            if ($commandStart -lt 0 -or $commandStart -ge $arguments.Count) {
                Stop-AgentQ "submit requires a command after --, or --stdin-script with the script on standard input"
            }
        }
        if ([string]::IsNullOrEmpty($requestId) -and !$requestIdGiven) {
            # IsNullOrEmpty, not IsNullOrWhiteSpace: same reasoning as workdir
            # above -- POSIX tests `[ -z ]` so `--request-id ' '` falls through
            # to Test-RequestId and fails, while IsNullOrWhiteSpace silently
            # generates a new GUID and submits (measured 2026-11-09: POSIX 2 /
            # Windows 255).
            $requestId = "aq-" + ([Guid]::NewGuid().ToString("N"))
        }
        if (!(Test-RequestId -Value $requestId)) {
            Stop-AgentQ "--request-id must be 16-128 ASCII letters, numbers, dots, underscores, or hyphens and start with a letter or number"
        }

        Initialize-ClientTransport
        if ($stdinScript) {
            # The script travels as ONE base64 argument through the documented
            # decode pattern (`printf %s <b64> | base64 -d | sh`) -- the base64
            # alphabet needs no quoting, so the payload survives every hop
            # (ssh, the remote shell, Pueue's argv) byte-exactly.  The bound is
            # the target's Pueue command ceiling, not an argv limit: Linux caps
            # one argv element at MAX_ARG_STRLEN (128 KiB), while a Windows
            # target truncates the STORED command at 8191 characters when
            # pueued executes it (see the constants at the top of this file).
            # Bigger scripts belong in a staged file (SKILL.md).
            if (![Console]::IsInputRedirected) {
                Stop-AgentQ "submit --stdin-script needs the script on standard input (pipe or redirect it)"
            }
            # The cap belongs to the TARGET's Pueue, not this machine: the
            # same client can drive a Linux host (MAX_ARG_STRLEN headroom ->
            # 100000 b64 chars) or a Windows host (8191-char stored command ->
            # 7800).
            # Fixed 2026-10-16: it used to apply the Windows cap to every
            # target, so a 60K-character script to a unix host was refused
            # with a message that blamed the wrong limit.
            #
            # On THIS client a unix target has a LOCAL cap as well: the payload
            # is base64'd twice (here and in New-UnixRemoteInvocation) and both
            # copies ride one argv element of the local ssh.exe, whose command
            # line CreateProcess caps at 32767 characters.  Measured 2026-10-22:
            # with a 734-character fixed overhead the usable budget is about
            # 18000 base64 characters, not the 100000 the target would allow.
            # Without the tighter cap a 13.5 KB-75 KB script passed this check
            # and then failed at the local process launch instead.
            #
            # It is computed BEFORE the read because the read is bounded by it;
            # a ceiling taken from the larger of the two limits leaves the
            # refusal waiting for EOF (see the two measurements below).
            $stdinScriptLimit = if ($script:RemotePlatform -eq "windows") {
                $script:StdinScriptLimitWindows
            } else {
                $script:StdinScriptLimitUnix
            }
            if ($script:RemotePlatform -ne "windows") {
                # 4/3 for the outer base64 plus the fixed local overhead, in
                # the same units the check compares (base64 characters).
                # Floor, not a plain [int] cast: PowerShell rounds a cast to the
                # nearest even integer, so 97753.5 became 97754 while the POSIX
                # twin's shell arithmetic truncates to 97753.  One character of
                # divergence in a bound is still divergence -- the twins must
                # accept and refuse the same payloads (measured 2026-11-11).
                $localBudget = [int][Math]::Floor(($script:LocalCommandLineLimit - $script:LocalCommandLineFixedOverhead) * 3 / 4)
                if ($localBudget -lt $stdinScriptLimit) {
                    $stdinScriptLimit = $localBudget
                }
            }
            # Read at most enough BYTES to exceed that base64 budget, then let
            # the check below refuse -- never more, and never a block at a time.
            #
            # 1. The bound must be the target's own, not the larger of the two:
            #    with a ceiling sized to 100000 base64 characters (300003 bytes)
            #    any producer holding the pipe open stalled the refusal until EOF
            #    for every payload between the target's budget and that ceiling.
            #    Measured 2026-11-11: 100000 bytes, writer still open, unix
            #    target -- the POSIX twin exited 2 in about 1s, this client was
            #    still reading at 12s.  The 2026-11-10 fix for the same class
            #    used a payload ABOVE that ceiling (400000 bytes), so the window
            #    stayed open and its case stayed green.
            # 2. ReadByte, not a block read: 0.1.10 measured Windows PowerShell
            #    5.1 hanging intermittently on [Console]::In.Read(char[]) over
            #    the OpenSSH pipe past ~4.5K characters (near-certainly past
            #    ~8.6K), while per-byte reads on this same .NET stream completed
            #    12/12 at payloads up to 53K.  The launcher wrapper inside
            #    New-WindowsRemoteInvocation carries that fix too; this is the
            #    second stdin reader in this file, so it needs the same shape.
            #    Only this one is reachable on a Windows host without the
            #    launcher, and smoke/12 pins it statically because the PS 5.1
            #    pipe shape cannot be reproduced on the hosts that run the suite.
            #
            # +1 byte so the base64 length of what was read is always past the
            # budget.  The "base64 length" in the refusal below is therefore the
            # length of what was READ, not of the whole script -- exactly what
            # the POSIX twin's `head -c $((limit * 3 / 4 + 1))` reports, so the
            # two twins keep the same message shape.
            $stdinByteLimit = [int]([Math]::Floor($stdinScriptLimit * 3 / 4)) + 1
            $stdinStream = [Console]::OpenStandardInput()
            $stdinMemory = New-Object System.IO.MemoryStream
            try {
                while ($stdinMemory.Length -lt $stdinByteLimit) {
                    $nextByte = $stdinStream.ReadByte()
                    if ($nextByte -lt 0) { break }
                    $stdinMemory.WriteByte([byte]$nextByte)
                }
                $scriptBytes = $stdinMemory.ToArray()
            } finally {
                $stdinStream.Dispose()
                $stdinMemory.Dispose()
            }
            if ($scriptBytes.Length -eq 0) {
                Stop-AgentQ "submit --stdin-script received no script on standard input"
            }
            $scriptBase64 = [Convert]::ToBase64String($scriptBytes)
            if ($scriptBase64.Length -gt $stdinScriptLimit) {
                Stop-AgentQ ("the script is too large for --stdin-script (base64 length " + $scriptBase64.Length +
                    " exceeds $stdinScriptLimit on this target); stage it as a file and submit a command that reads it")
            }
            # The decode pipeline's LAST stage is `sh`, so on a target
            # without `base64` the `base64 -d` stage dies, `sh` reads empty
            # input and exits 0, and the task lands in Done/Success having
            # executed NOTHING -- a fail-open, because the client's own
            # `command -v base64` check runs on the LOCAL machine.  The guard
            # therefore has to make the pipeline's own terminal status
            # nonzero: it sits BEFORE the pipeline, on the `||`, so the
            # failure is produced instead of executed.  (An `||`-attached
            # recovery clause after the pipeline does NOT do this -- it runs
            # only after the pipeline already exited 0.  Measured 2026-10-16.)
            # Same shape as the POSIX twin's `--stdin-script` arm (smoke/05
            # and smoke/12 lock both).
            $commandArguments = @("sh", "-c", "command -v base64 >/dev/null 2>&1 || { echo 'agentq: --stdin-script requires base64 on the target' >&2; exit 2; }; printf %s $scriptBase64 | base64 -d | sh")
        } else {
            $commandArguments = @($arguments[$commandStart..($arguments.Count - 1)])
        }
        # A Windows target's Pueue stores the command as ONE escaped string and
        # executes it through a command line capped at 8191 characters.  A
        # longer one is CUT, and the task usually still exits 0, so the caller
        # cannot tell its command lost its tail.  Measured 2026-11-12 on the
        # Windows test target (Pueue 4.0.4, Git Bash shell_command): a stored
        # command of 8160 characters ran correctly, 8200 was cut (`printf %s
        # <A x 8160> | wc -c` printed the A's instead of the count).  The cap
        # belongs to pueued, so it applies to cmd and Git Bash targets alike.
        #
        # The estimate is an UPPER bound under the escaping Pueue 4.0.4
        # applies: every argument pays its quoting (+2) and every embedded
        # single quote its escape (+3), joined by one space.  Over-estimating
        # refuses a command that would have fitted; under-estimating submits
        # one that gets cut, which is the failure this guard exists for -- so
        # the bound errs high, keeping 91 characters of margin under the
        # measured 8191.  The unit is UTF-8 BYTES, not .NET character counts
        # and not the shell's `Length`: the POSIX twin counts with `wc -c` for
        # exactly this reason -- `${#arg}` is bytes under dash and CHARACTERS
        # under bash with a UTF-8 locale, so a character-based unit would give
        # the same command three different verdicts across the hosts this repo
        # is developed and tested on.  Bytes over-estimate the real ceiling
        # (UTF-16 units), which is the safe direction: refuse early, never cut.
        if ($script:RemotePlatform -eq "windows") {
            $windowsCommandLength = 0
            foreach ($windowsArgument in $commandArguments) {
                $windowsCommandLength += [System.Text.Encoding]::UTF8.GetByteCount($windowsArgument) + 2
                $windowsCommandLength += 3 * (($windowsArgument -split "'").Count - 1)
            }
            if ($commandArguments.Count -gt 0) {
                $windowsCommandLength += $commandArguments.Count - 1
            }
            if ($windowsCommandLength -gt 8100) {
                Stop-AgentQ ("the command is too long for a Windows target's Pueue (about " + $windowsCommandLength +
                    " escaped characters; pueued cuts the stored command at 8191 and the task still reports success); stage the script as a file and submit a command that runs it")
            }
        }
        $submitArguments = @("submit", "--workdir", $workdir, "--label", $label, "--request-id", $requestId, "--") + $commandArguments
        $lookupArguments = @("lookup", $requestId)
        $submitInvocation = New-RemoteInvocation -Arguments $submitArguments
        $lookupInvocation = New-RemoteInvocation -Arguments $lookupArguments
        exit (Invoke-SubmitWithRecovery -RequestId $requestId -SubmitInvocation $submitInvocation -LookupInvocation $lookupInvocation)
    }
    "lookup" {
        if (($arguments.Count - $position) -ne 1) {
            Stop-AgentQ "lookup requires one request id"
        }
        if (!(Test-RequestId -Value $arguments[$position])) {
            Stop-AgentQ "request id must be 16-128 ASCII letters, numbers, dots, underscores, or hyphens and start with a letter or number"
        }
        Initialize-ClientTransport
        $invocation = New-RemoteInvocation -Arguments @("lookup", $arguments[$position])
        exit (Invoke-SafeOperationWithRecovery -OperationName "lookup" -Invocation $invocation -ExpectedRequestId $arguments[$position])
    }
    "status" {
        # Three modes, three server responses: the full decorated queue, the
        # compact summary ({"tasks":{...},"summary":true}), and the single
        # decorated task wrapped in {"task":...} like logs and wait.  A bare
        # numeric id is almost certainly a `logs` call -- say so instead of
        # burning a round trip on the server's rejection.
        $remaining = $arguments.Count - $position
        $statusProfile = "status"
        $remoteStatusArgs = @("status")
        if ($remaining -eq 2 -and $arguments[$position] -eq "--task") {
            if (!(Test-TaskId -Value $arguments[$position + 1])) {
                Stop-AgentQ "task id must be a non-negative integer"
            }
            $remoteStatusArgs = @("status", "--task", $arguments[$position + 1])
            $statusProfile = "status_task"
        } elseif ($remaining -eq 1 -and $arguments[$position] -eq "--summary") {
            $remoteStatusArgs = @("status", "--summary")
            $statusProfile = "status_summary"
        } elseif ($remaining -ne 0) {
            Stop-AgentQ "status accepts --summary or --task <task-id>"
        }
        Initialize-ClientTransport
        $invocation = New-RemoteInvocation -Arguments $remoteStatusArgs
        # The expected task id travels with the status_task profile: without it
        # Test-TaskIdMatch treats an empty Expected as "no constraint" and a
        # response naming a DIFFERENT task passes validation (the same gap the
        # POSIX client closes by passing $status_expected_task_id).  Only the
        # --task mode has an id to pin.
        if ($statusProfile -eq "status_task") {
            exit (Invoke-SafeOperationWithRecovery -OperationName "status" -Invocation $invocation -ResponseProfile $statusProfile -ExpectedTaskId $arguments[$position + 1])
        }
        exit (Invoke-SafeOperationWithRecovery -OperationName "status" -Invocation $invocation -ResponseProfile $statusProfile)
    }
    "doctor" {
        # Default queue section is the compact summary; --full restores the
        # historical decorated dump.  doctor itself is NOT read-only (it starts
        # the pueued service); that warning lives in the usage text.
        $remaining = $arguments.Count - $position
        $doctorProfile = "doctor"
        $remoteDoctorArgs = @("doctor")
        if ($remaining -eq 1 -and $arguments[$position] -eq "--full") {
            $remoteDoctorArgs = @("doctor", "--full")
            $doctorProfile = "doctor_full"
        } elseif ($remaining -ne 0) {
            Stop-AgentQ "doctor accepts --full or no arguments"
        }
        Initialize-ClientTransport
        $invocation = New-RemoteInvocation -Arguments $remoteDoctorArgs
        exit (Invoke-SafeOperationWithRecovery -OperationName "doctor" -Invocation $invocation -ResponseProfile $doctorProfile)
    }
    "logs" {
        $remaining = $arguments.Count - $position
        if (($remaining -ne 1) -and ($remaining -ne 3)) {
            Stop-AgentQ "logs requires a task id and optional --tail <line-count|all>"
        }
        $taskId = $arguments[$position]
        if (!(Test-TaskId -Value $taskId)) {
            Stop-AgentQ "task id must be a non-negative integer"
        }
        $remoteArguments = @("logs", $taskId)
        if ($remaining -eq 3) {
            if ($arguments[$position + 1] -ne "--tail") {
                Stop-AgentQ "logs accepts only --tail <line-count|all>"
            }
            if (!(Test-PositiveIntegerOrAll -Value $arguments[$position + 2])) {
                Stop-AgentQ "--tail must be a positive integer or all"
            }
            $remoteArguments += @("--tail", $arguments[$position + 2])
        }
        Initialize-ClientTransport
        $invocation = New-RemoteInvocation -Arguments $remoteArguments
        exit (Invoke-SafeOperationWithRecovery -OperationName "logs" -Invocation $invocation -ExpectedTaskId $taskId)
    }
    "cancel" {
        if (($arguments.Count - $position) -ne 1) {
            Stop-AgentQ "cancel requires one task id"
        }
        if (!(Test-TaskId -Value $arguments[$position])) {
            Stop-AgentQ "task id must be a non-negative integer"
        }
        Initialize-ClientTransport
        $invocation = New-RemoteInvocation -Arguments @("cancel", $arguments[$position])
        exit (Invoke-Mutation -OperationName "cancel" -Invocation $invocation -ExpectedTaskId $arguments[$position])
    }
    "wait" {
        $waitArgs = $arguments.Count - $position
        if (($waitArgs -ne 1) -and ($waitArgs -ne 3)) {
            Stop-AgentQ "wait requires a task id and optional --timeout <seconds>"
        }
        if (!(Test-TaskId -Value $arguments[$position])) {
            Stop-AgentQ "task id must be a non-negative integer"
        }
        $waitTimeoutSeconds = 0
        $remoteWaitArgs = @("wait", $arguments[$position])
        if ($waitArgs -eq 3) {
            if ($arguments[$position + 1] -ne "--timeout") {
                Stop-AgentQ "wait accepts only --timeout <seconds>"
            }
            if (!($arguments[$position + 2] -cmatch '\A[1-9][0-9]*\z')) {
                Stop-AgentQ "--timeout must be a positive integer"
            }
            $waitTimeoutSeconds = Convert-ToPositiveInt32 -Value $arguments[$position + 2] -Name "--timeout"
            # The budget is client-side only: the server's `wait` takes exactly
            # one task id, so --timeout must NOT travel on the remote command
            # (forwarding it makes the server answer `wait requires one task id`
            # with exit 2).  $remoteWaitArgs stays as plain `wait <id>`; the
            # budget reaches the target as the AGENTQ_WAIT_BUDGET assignment
            # the unix wrapper consumes, so the remote wait is bounded too.
        } elseif (![string]::IsNullOrEmpty($env:AGENTQ_WAIT_TIMEOUT)) {
            if ($env:AGENTQ_WAIT_TIMEOUT -cnotmatch '\A[1-9][0-9]*\z') {
                Stop-AgentQ "AGENTQ_WAIT_TIMEOUT must be a positive integer"
            }
            # Convert-ToPositiveInt32, not a bare [int] cast: 99999999999
            # passes the regex but throws on the cast, and an unhandled throw
            # exits 1 with a stack trace instead of the contract's exit 2
            # (measured 2026-10-15).  Same guard as every other numeric env
            # var in this file.
            $waitTimeoutSeconds = Convert-ToPositiveInt32 -Value $env:AGENTQ_WAIT_TIMEOUT -Name "AGENTQ_WAIT_TIMEOUT"
        }
        Initialize-ClientTransport
        # The budget is handed to the invocation builder, not appended here:
        # only the unix arm can use it (the windows launcher has no guaranteed
        # `timeout`), and that arm decides where the assignment goes.  Building
        # it at the call site would put the variable in front of the whole
        # `printf ... | base64 -d | sh` pipeline, where the assignment is not
        # visible to the decoded script.
        $invocation = New-RemoteInvocation -Arguments $remoteWaitArgs -WaitBudgetSeconds $waitTimeoutSeconds
        if ($waitTimeoutSeconds -gt 0) {
            exit (Invoke-SafeOperationWithRecovery -OperationName "wait" -Invocation $invocation -ExpectedTaskId $arguments[$position] -WaitTimeoutSeconds $waitTimeoutSeconds)
        }
        exit (Invoke-SafeOperationWithRecovery -OperationName "wait" -Invocation $invocation -ExpectedTaskId $arguments[$position])
    }
    "remove" {
        $remaining = $arguments.Count - $position
        if ($remaining -ge 1 -and $arguments[$position] -eq "--request") {
            # Retire a request record stuck in `adding` (0.1.82).  Takes a
            # REQUEST id, not a task id: the record never got one.  Same
            # --confirm discipline as --label; the server still refuses unless
            # Pueue reports NO task for this request's label.
            if ($remaining -ne 3) {
                Stop-AgentQ "remove --request requires exactly a request id and --confirm"
            }
            if ($arguments[$position + 2] -ne "--confirm") {
                Stop-AgentQ "remove --request requires --confirm: retiring a record is irreversible from the queue side"
            }
            if (!(Test-RequestId -Value $arguments[$position + 1])) {
                Stop-AgentQ "request id must be 16-128 ASCII letters, numbers, dots, underscores or dashes"
            }
            Initialize-ClientTransport
            $invocation = New-RemoteInvocation -Arguments @("remove", "--request", $arguments[$position + 1], "--confirm")
            exit (Invoke-Mutation -OperationName "remove" -Invocation $invocation -ResponseProfile "remote-mutation")
        }
        if ($remaining -eq 3 -and $arguments[$position] -eq "--label") {
            # Batch removal by user label.  --confirm is mandatory: a batch
            # deletion must be explicitly acknowledged, locally AND on the
            # server, so a typo cannot wipe a queue with one round trip.
            if ($arguments[$position + 2] -ne "--confirm") {
                Stop-AgentQ "remove --label requires --confirm: a batch removal must be explicitly acknowledged"
            }
            if ([string]::IsNullOrEmpty($arguments[$position + 1])) {
                Stop-AgentQ "remove --label requires a non-empty label"
            }
            if ($arguments[$position + 1].StartsWith("agentq:", [System.StringComparison]::Ordinal)) {
                Stop-AgentQ "label cannot start with the reserved prefix agentq:"
            }
            Initialize-ClientTransport
            $invocation = New-RemoteInvocation -Arguments @("remove", "--label", $arguments[$position + 1], "--confirm")
            exit (Invoke-Mutation -OperationName "remove" -Invocation $invocation -ResponseProfile "remove_batch")
        }
        if ($remaining -eq 2 -and $arguments[$position] -eq "--label") {
            Stop-AgentQ "remove --label requires --confirm: a batch removal must be explicitly acknowledged"
        }
        if ($remaining -ne 1) {
            Stop-AgentQ "remove requires one task id, or --label <label> --confirm, or --request <id> --confirm"
        }
        if (!(Test-TaskId -Value $arguments[$position])) {
            Stop-AgentQ "task id must be a non-negative integer"
        }
        Initialize-ClientTransport
        $invocation = New-RemoteInvocation -Arguments @("remove", $arguments[$position])
        exit (Invoke-Mutation -OperationName "remove" -Invocation $invocation -ExpectedTaskId $arguments[$position])
    }
    default {
        Stop-AgentQ "unknown command: $operation"
    }
}
