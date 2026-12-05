Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:Program = Split-Path -Leaf $PSCommandPath
# Same top-level trap as its sibling `agentq.ps1` (0.1.18 there, missing here
# until 0.1.29).  Without it an UNEXPECTED throw -- a temporary-file identity
# assertion, the remote-user-environment resolver, a rethrow from a failed ssh
# -- ended the script with exit 1 and a raw PowerShell exception dump (file,
# line, ANSI colour), where the POSIX twin's `fail()` writes one `sshp: <msg>`
# line and exits 2.  Measured 2026-11-10 on the same symlinked-TMPDIR input:
# `agentq.ps1` answered `agentq.ps1: Invalid AgentQ temporary file path...` with
# exit 2, `sshp.ps1` answered exit 1 with the raw dump.  A trap does NOT
# intercept `exit`, so every deliberate code (Stop-Sshp's 2, the probe codes)
# keeps its exact value.
trap {
    [Console]::Error.WriteLine("$($script:Program): $($_.Exception.Message)")
    exit 2
}
# IsNullOrEmpty, NOT IsNullOrWhiteSpace: the POSIX twin resolves SSHP_* with
# `${VAR:-default}` / `[ -n ]`, which substitute only for EMPTY, so a
# whitespace-only value is SET there and goes on to validation.  Measured
# 2026-11-05 on the 0.1.19 assets: SSHP_SSH=' ' and SSHP_RECONNECT_DELAY=' '
# both exited 2 on POSIX (named refusals) and 255 here (treated as unset ->
# PATH ssh / default delay).  Same class as the AGENTQ_* variables, where the
# same one-line change was made; smoke/12's static rule pins it for the agentq
# pair, and this pair must not drift from it.  Empty still means default.
$script:ReconnectDelayInput = if (![string]::IsNullOrEmpty($env:SSHP_RECONNECT_DELAY)) {
    $env:SSHP_RECONNECT_DELAY
} else {
    "2"
}
$script:ReconnectDelay = 0
$script:SshPath = $null
$script:TargetHost = ""
$script:SessionName = "ghostty"
# The session name rides the same -EncodedCommand line as the resolved Zellij
# path, which Get-WindowsSessionCommand already bounds at 1024.  The name itself
# had NO bound until 2026-11-05, only a charset: measured then, a 4000-character
# name produced a 10986-character command line, past the 8,125 that the
# DefaultShell truncates at, and the tail was dropped silently.  This is the
# POSIX twin's constant; smoke/19 reads both out of the assets.
$script:SessionNameLimit = 1024
$script:LastInteractiveSshResult = $null
$script:PreparationResult = $null
$script:ResolvedZellijPath = ""

function Show-Usage {
    param([switch]$ToStandardError)
    # stdout is the DATA channel, stderr the DIAGNOSTIC one; the POSIX twin
    # writes usage to stderr for an argument error and to stdout for --help.
    # Measured 2026-10-28: this client's error path gave stdout 305 B / stderr
    # 0 B where the POSIX client gave stdout 0 B / stderr 379 B.
    $writer = if ($ToStandardError) { [Console]::Error } else { [Console]::Out }
    $writer.WriteLine(@"
Usage: $($script:Program) [--check] <ssh-host-or-alias> [session-name]

Attach to a persistent tmux, GNU screen, or Zellij session on an SSH host.
The default session name is ghostty.
On a missing dependency, the first connection asks before installing it.
The --check mode only probes and never installs anything.
"@)
}

function Stop-Sshp {
    param([string]$Message)

    [Console]::Error.WriteLine("$($script:Program): $Message")
    exit 2
}

function Convert-ToReconnectDelay {
    param([string]$Value)

    # Digits-only first, then the 32-bit bound -- the POSIX twin's contract.
    # [int]::TryParse alone accepts `+5` and ` 5` (measured: both parse to 5),
    # which the POSIX side refuses; the two clients must agree on what the
    # variable accepts, and a value ssh's `sleep` could not take is a
    # configuration error worth naming at startup rather than at the first
    # reconnect.
    [int]$seconds = 0
    if ($Value -cnotmatch '\A[0-9]+\z') {
        Stop-Sshp "SSHP_RECONNECT_DELAY must be a non-negative 32-bit integer"
    }
    if (![int]::TryParse($Value, [ref]$seconds) -or ($seconds -lt 0)) {
        Stop-Sshp "SSHP_RECONNECT_DELAY must be a non-negative 32-bit integer"
    }
    return $seconds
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

function Resolve-SshPath {
    if (![string]::IsNullOrEmpty($env:SSHP_SSH)) {
        $sshItem = Get-Item -LiteralPath $env:SSHP_SSH -Force -ErrorAction SilentlyContinue
        if ($null -eq $sshItem) {
            Stop-Sshp "SSHP_SSH is not an executable file: $env:SSHP_SSH"
        }
        if (!(Test-NonReparseWindowsFilePath -Path $env:SSHP_SSH)) {
            Stop-Sshp "SSHP_SSH is not a regular non-reparse file: $env:SSHP_SSH"
        }
        # Windows has no execute bit, so there is nothing to test here the way
        # the POSIX twin's `[ -x ]` does.  What CAN be answered is whether
        # launching the file will work at all -- and until 2026-10-30 this file
        # did not ask, nine days after its own sibling did.  `agentq.ps1`'s
        # Resolve-SshPath gained exactly this probe on 2026-10-21 (see the long
        # comment there); sshp.ps1, which resolves the SAME kind of value from
        # the same kind of environment variable, never did.  Measured
        # 2026-10-30 on macOS pwsh with SSHP_SSH pointing at an existing 0644
        # regular file: this client exited **1** and printed "remote dependency
        # probe failed for both Unix and Windows shells" -- a LOCAL
        # misconfiguration reported as a REMOTE failure, pointing the operator
        # at the wrong machine -- while the POSIX twin refused the same input
        # with exit 2 naming the file.
        #
        # The launch that failed was `& $script:SshPath` (below), and on macOS
        # that operator reaches LaunchServices: it OPENED the file in whatever
        # app the machine associates with it (measured: TextEdit went from not
        # running to running).  This probe cannot do that -- it uses
        # ProcessStartInfo with UseShellExecute = $false, which calls fork/exec
        # and throws on a non-executable file instead of asking the window
        # server -- which is why the sibling's probe was measured to open no
        # window at all.
        #
        # The probe is a real launch with an argument ssh rejects immediately
        # (`-V` is a version request; any code it returns is IGNORED -- the only
        # question is whether the process starts and exits), so it costs no
        # connection and touches no remote host.
        $probeError = $null
        # Declared before the try: the catch block inspects it, and under
        # StrictMode reading an unassigned variable throws -- which would turn
        # a controlled refusal into an uncaught throw.
        $probe = $null
        try {
            $probeInfo = [System.Diagnostics.ProcessStartInfo]::new()
            $probeInfo.FileName = [System.IO.Path]::GetFullPath($env:SSHP_SSH)
            $probeInfo.Arguments = "-V"
            $probeInfo.UseShellExecute = $false
            $probeInfo.CreateNoWindow = $true
            $probeInfo.RedirectStandardOutput = $true
            $probeInfo.RedirectStandardError = $true
            # stdin must be a CLOSED pipe, not this process's stdin.  A wrapper
            # that reads stdin to EOF before doing anything (a common shape for
            # ssh shims: `cat > /dev/null`) otherwise blocks forever, because a
            # redirected-from console stdin never reaches EOF -- the 10s budget
            # then fires and a perfectly launchable SSHP_SSH is refused.
            $probeInfo.RedirectStandardInput = $true
            $probe = [System.Diagnostics.Process]::Start($probeInfo)
            # Asynchronous reads, THEN a bounded wait.  Reading both streams
            # with ReadToEnd() before WaitForExit would let a file that ignores
            # -V and never exits (a GUI program, a wrapper waiting on input)
            # hang the client forever, so the 10s budget would never apply.
            # The tasks themselves are never awaited: after Kill() GetResult()
            # could throw on a dead pipe, and the only question asked here is
            # whether the process starts and exits.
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
            Stop-Sshp "SSHP_SSH cannot be launched: $($env:SSHP_SSH): $probeError"
        }
        return [System.IO.Path]::GetFullPath($env:SSHP_SSH)
    }

    $command = Get-Command ssh.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $command) {
        $command = Get-Command ssh -ErrorAction SilentlyContinue | Select-Object -First 1
    }
    if ($null -eq $command) {
        Stop-Sshp "OpenSSH client is required; install ssh.exe or set SSHP_SSH"
    }

    $path = $command.Source
    if ([string]::IsNullOrWhiteSpace($path)) {
        $path = $command.Path
    }
    if ([string]::IsNullOrWhiteSpace($path)) {
        Stop-Sshp "OpenSSH client path is unavailable"
    }
    $sshItem = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if ($null -eq $sshItem) {
        Stop-Sshp "OpenSSH client path is unavailable"
    }
    if (!(Test-NonReparseWindowsFilePath -Path $path)) {
        Stop-Sshp "OpenSSH client path is unsafe: $path"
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
            # Narrow the mode BEFORE anything is written into the file.  On
            # Unix, [File]::Open honours the ambient umask, so under the common
            # 022 this file was group- and world-readable (measured 2026-12-04
            # on pwsh 7.5/macOS: UserRead, UserWrite, GroupRead, OtherRead) while
            # the POSIX twin creates a 0700 private directory first.  The file
            # carries `-E` diagnostics and resolved paths, not credentials, but
            # on a multi-user host "readable by everyone" is not the contract
            # this client states.  Windows inherits a per-user temp ACL, so the
            # narrowing is Unix-only.
            #
            # Capability probe, NOT `$IsWindows`.  `$IsWindows`/`$IsLinux`/
            # `$IsMacOS` are PowerShell CORE automatic variables: Windows
            # PowerShell 5.1 -- which this client supports, and which CI runs
            # this very file under -- does not define them.  0.1.68 wrote
            # `if (!$IsWindows)`, and on 5.1 that either reads as $null (so the
            # negation is TRUE and the code calls [System.IO.File]::SetUnixFileMode,
            # which .NET Framework does not have) or, under Set-StrictMode, is a
            # terminating error before the branch.  The client died before its
            # probe either way (CI 2026-12-05: "expected message missing: remote
            # dependency probe" on the 5.1 job).  Which of the two mechanisms
            # fired was NOT established -- the symptom is identical -- so this
            # comment names both rather than picking one.
            #
            # Asking the binary what it can do works on both interpreters and
            # needs no version check.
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
                # elements in PSObject, and reflection's Invoke rejects the
                # wrapper ("PSObject cannot be converted to System.String").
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
    throw "Unable to create a unique sshp temporary file for $Prefix"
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
        throw "Invalid sshp temporary file path; expected a regular non-reparse file: $Path"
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
        [Console]::Error.WriteLine("$($script:Program): refusing to remove an unsafe sshp temporary file: $Path")
        return $false
    }
    try {
        Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
    } catch {
        [Console]::Error.WriteLine("$($script:Program): failed to remove sshp temporary file: $Path")
        return $false
    }
    $remaining = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -ne $remaining) {
        [Console]::Error.WriteLine("$($script:Program): sshp temporary file remained after cleanup: $Path")
        return $false
    }
    return $true
}

function Get-FileTextOrEmpty {
    param(
        [string]$Path,
        [switch]$Bounded,
        [string]$TruncationMarker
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
        if ([string]::IsNullOrEmpty($TruncationMarker)) {
            $TruncationMarker = "[diagnostic truncated after $maximumDiagnosticBytes bytes]"
        }
        $text += $TruncationMarker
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

function Join-Diagnostics {
    param(
        [string]$TransportDiagnostics,
        [string]$StandardError
    )

    $combined = $TransportDiagnostics
    if (![string]::IsNullOrWhiteSpace($StandardError)) {
        if (![string]::IsNullOrEmpty($combined) -and !$combined.EndsWith("`n")) {
            $combined += [Environment]::NewLine
        }
        $combined += $StandardError
    }
    return $combined
}

function Get-WindowsScriptInvocation {
    param([string]$ScriptText)

    # Hand a PowerShell script to ssh WITHOUT putting it on the command line.
    #
    # The previous shape was `powershell.exe ... -EncodedCommand <base64>` with
    # the WHOLE script (the ~8.1K Zellij resolver plus the body) on the command
    # line: measured 2026-10-17 at 23,210 chars for the probe and 23,882 for the
    # install -- roughly three times the smallest DefaultShell limit this repo
    # measured on a real host (powershell.exe 8,125, see smoke/14).  Over that
    # limit sshd TRUNCATES the command instead of rejecting it, the base64 tail
    # is cut mid-string, PowerShell dies with TerminatorExpectedAtEndOfString and
    # the client reports "remote dependency probe failed", blaming the
    # deployment.  agentq.ps1 solved the identical problem by moving the script
    # to stdin (`-Command -`, smoke/14 site 4); this client had not followed.
    #
    # The script travels on stdin now.  `-Command -` reads it in INTERACTIVE mode,
    # so a pending block is executed only when a blank line terminates it and at
    # EOF it is DISCARDED SILENTLY -- the same rule agentq.ps1 documents at
    # Add-ProbeExitToken, and the reason a blank line is appended here.  The
    # probe and install paths are non-interactive (-T), so sshd hands stdin to
    # PowerShell verbatim.  The SESSION path is interactive (-tt) and cannot use
    # this channel -- its stdin belongs to the multiplexer -- so it takes the
    # short two-stage form instead (see Get-WindowsSessionCommand).
    if ([string]::IsNullOrEmpty($ScriptText)) {
        Stop-Sshp "cannot prepare an empty Windows PowerShell command"
    }
    return [pscustomobject]@{
        Command = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command -"
        Input = ('$ProgressPreference = "SilentlyContinue"' + [Environment]::NewLine + $ScriptText + "`n`n")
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
    return "ssh"
}

function Invoke-SshLogged {
    param(
        [bool]$Interactive,
        [string]$RemoteCommand,
        [AllowNull()][string]$InputPayload
    )

    $logPath = New-TemporaryPath -Prefix "sshp-log"
    $outputPath = $null
    $errorPath = $null
    $result = $null
    $operationError = $null
    $cleanupFailurePaths = @()
    try {
        Assert-NonReparseTemporaryFilePath -Path $logPath
        $sshArguments = @(
            "-E", $logPath,
            "-o", "LogLevel=ERROR",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=10",
            "-o", "ServerAliveCountMax=6",
            "-o", "TCPKeepAlive=yes"
        )
        if ($Interactive) {
            $sshArguments += "-tt"
        } else {
            $sshArguments += "-T"
        }
        $sshArguments += @("--", $script:TargetHost, $RemoteCommand)

        $previousErrorActionPreference = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            if ($Interactive) {
                # Do not capture this call. Zellij and other terminal multiplexers need a direct TTY.
                & $script:SshPath @sshArguments
                $exitCode = Get-LastExitCodeOrFailure
                $transportDiagnostics = Get-FileTextOrEmpty -Path $logPath -Bounded
                $script:LastInteractiveSshResult = [pscustomobject]@{
                    ExitCode = $exitCode
                    Output = ""
                    TransportDiagnostics = $transportDiagnostics
                    Diagnostics = $transportDiagnostics
                }
                return
            }

            $outputPath = New-TemporaryPath -Prefix "sshp-output"
            $errorPath = New-TemporaryPath -Prefix "sshp-error"
            Assert-NonReparseTemporaryFilePath -Path $outputPath
            Assert-NonReparseTemporaryFilePath -Path $errorPath
            if ($null -eq $InputPayload) {
                & $script:SshPath @sshArguments 1> $outputPath 2> $errorPath
            } else {
                $InputPayload | & $script:SshPath @sshArguments 1> $outputPath 2> $errorPath
            }
            $exitCode = Get-LastExitCodeOrFailure
            $transportDiagnostics = Get-FileTextOrEmpty -Path $logPath -Bounded
            $standardError = Get-FileTextOrEmpty -Path $errorPath -Bounded
            $result = [pscustomobject]@{
                ExitCode = $exitCode
                Output = Get-FileTextOrEmpty -Path $outputPath -Bounded -TruncationMarker "[sshp stdout truncated after 65536 bytes]"
                TransportDiagnostics = $transportDiagnostics
                Diagnostics = Join-Diagnostics -TransportDiagnostics $transportDiagnostics -StandardError $standardError
            }
        } finally {
            $ErrorActionPreference = $previousErrorActionPreference
        }
    } catch {
        $operationError = $_
    } finally {
        $cleanupFailurePaths = @()
        foreach ($path in @($logPath, $outputPath, $errorPath)) {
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
        if ($Interactive -and $null -ne $script:LastInteractiveSshResult -and $cleanupFailurePaths.Count -gt 0) {
            $cleanupDiagnostics = ($cleanupFailurePaths | ForEach-Object {
                "$($script:Program): temporary cleanup failed: $_"
            }) -join [Environment]::NewLine
            if (![string]::IsNullOrEmpty($script:LastInteractiveSshResult.Diagnostics) -and
                !$script:LastInteractiveSshResult.Diagnostics.EndsWith("`n")) {
                $script:LastInteractiveSshResult.Diagnostics += [Environment]::NewLine
            }
            $script:LastInteractiveSshResult.Diagnostics += $cleanupDiagnostics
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
    if (!$Interactive) {
        return $result
    }
}

function Write-Diagnostics {
    param([string]$Diagnostics)

    if ([string]::IsNullOrEmpty($Diagnostics)) {
        return
    }
    $byteCount = [System.Text.Encoding]::UTF8.GetByteCount($Diagnostics)
    $diagnosticClass = Get-SshDiagnosticClass -Diagnostics $Diagnostics
    [Console]::Error.WriteLine("$($script:Program): SSH diagnostic omitted for safety (class=$diagnosticClass, $byteCount bytes)")
}

function Get-WindowsZellijResolverScript {
    return @'
function Resolve-RemoteApplication {
    param(
        [string[]]$CommandNames,
        [string[]]$Candidates
    )

    foreach ($commandName in $CommandNames) {
        $command = Get-Command $commandName -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $command) {
            continue
        }
        $commandPath = $command.Source
        if ([string]::IsNullOrWhiteSpace($commandPath)) {
            $commandPath = $command.Path
        }
        if ([string]::IsNullOrWhiteSpace($commandPath)) {
            continue
        }
        $commandItem = Get-Item -LiteralPath $commandPath -Force -ErrorAction SilentlyContinue
        if ($null -eq $commandItem) {
            continue
        }
        # An UNSAFE candidate is skipped, not fatal -- the same contract as the
        # install-client.ps1 Git Bash search.  The resolver walks several
        # locations (WinGet link/alias, package dir, scoop, cargo, choco) and a
        # reparse-point candidate must not abort the whole probe: under the
        # probe setting $ErrorActionPreference = "Stop", a throw exits before
        # any __SSHP_* marker, and the client then reports "remote dependency
        # probe failed", blaming the deployment (measured 2026-11-22 on macOS
        # with an extracted copy: a candidate under a symlinked parent threw).
        # If EVERY candidate is unsafe the resolver returns $null and the
        # probe answers INSTALL_REQUIRED/UNAVAILABLE, which is true.
        if (!(Test-NonReparseWindowsApplicationPath -Path $commandPath)) {
            continue
        }
        if (!$commandItem.PSIsContainer) {
            return [System.IO.Path]::GetFullPath($commandPath)
        }
    }
    foreach ($candidate in $Candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) {
            continue
        }
        $candidateItem = Get-Item -LiteralPath $candidate -Force -ErrorAction SilentlyContinue
        if ($null -eq $candidateItem) {
            continue
        }
        # Skip, do not throw -- see the note above.
        if (!(Test-NonReparseWindowsApplicationPath -Path $candidate)) {
            continue
        }
        if (!$candidateItem.PSIsContainer) {
            return [System.IO.Path]::GetFullPath($candidate)
        }
    }
    return $null
}

function Test-NonReparseWindowsApplicationPath {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $false
    }
    try {
        $fullPath = [System.IO.Path]::GetFullPath($Path)
        $item = Get-Item -LiteralPath $fullPath -Force -ErrorAction SilentlyContinue
        if ($null -eq $item -or $item.PSIsContainer -or
            (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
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
        return $true
    } catch {
        return $false
    }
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

function Resolve-RemoteUserEnvironment {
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
    return [pscustomobject]@{
        Profile = [System.IO.Path]::GetFullPath($userProfile)
        LocalAppData = Join-Path $userProfile "AppData\Local"
    }
}

$remoteUserEnvironment = Resolve-RemoteUserEnvironment

function Resolve-RemoteZellij {
    $candidates = [System.Collections.Generic.List[string]]::new()
    if (![string]::IsNullOrWhiteSpace($remoteUserEnvironment.LocalAppData)) {
        [void]$candidates.Add((Join-Path $remoteUserEnvironment.LocalAppData "Microsoft\WinGet\Links\zellij.exe"))
        $packageRoot = Join-Path $remoteUserEnvironment.LocalAppData "Microsoft\WinGet\Packages"
        foreach ($package in @(Get-ChildItem -LiteralPath $packageRoot -Directory -Filter "Zellij.Zellij_*" -ErrorAction SilentlyContinue)) {
            [void]$candidates.Add((Join-Path $package.FullName "zellij.exe"))
        }
    }
    if (![string]::IsNullOrWhiteSpace($remoteUserEnvironment.Profile)) {
        [void]$candidates.Add((Join-Path $remoteUserEnvironment.Profile "scoop\shims\zellij.exe"))
        [void]$candidates.Add((Join-Path $remoteUserEnvironment.Profile "scoop\apps\zellij\current\zellij.exe"))
        [void]$candidates.Add((Join-Path $remoteUserEnvironment.Profile ".cargo\bin\zellij.exe"))
    }
    if (![string]::IsNullOrWhiteSpace($env:ProgramData)) {
        [void]$candidates.Add((Join-Path $env:ProgramData "chocolatey\bin\zellij.exe"))
    }
    return Resolve-RemoteApplication -CommandNames @("zellij.exe") -Candidates $candidates.ToArray()
}

function Resolve-RemoteInstaller {
    $candidates = [System.Collections.Generic.List[string]]::new()
    if (![string]::IsNullOrWhiteSpace($remoteUserEnvironment.LocalAppData)) {
        [void]$candidates.Add((Join-Path $remoteUserEnvironment.LocalAppData "Microsoft\WindowsApps\winget.exe"))
    }
    $winget = Resolve-RemoteApplication -CommandNames @("winget.exe") -Candidates $candidates.ToArray()
    if ($null -ne $winget) {
        return [pscustomobject]@{ Kind = "winget"; Path = $winget }
    }

    $candidates.Clear()
    if (![string]::IsNullOrWhiteSpace($remoteUserEnvironment.Profile)) {
        [void]$candidates.Add((Join-Path $remoteUserEnvironment.Profile "scoop\shims\scoop.cmd"))
    }
    $scoop = Resolve-RemoteApplication -CommandNames @("scoop.cmd", "scoop.exe") -Candidates $candidates.ToArray()
    if ($null -ne $scoop) {
        return [pscustomobject]@{ Kind = "scoop"; Path = $scoop }
    }

    $candidates.Clear()
    if (![string]::IsNullOrWhiteSpace($env:ProgramData)) {
        [void]$candidates.Add((Join-Path $env:ProgramData "chocolatey\bin\choco.exe"))
    }
    $choco = Resolve-RemoteApplication -CommandNames @("choco.exe") -Candidates $candidates.ToArray()
    if ($null -ne $choco) {
        return [pscustomobject]@{ Kind = "choco"; Path = $choco }
    }
    return $null
}
'@
}

function Get-WindowsProbeCommand {
    $resolver = Get-WindowsZellijResolverScript
    return Get-WindowsScriptInvocation -ScriptText ($resolver + @'
$ErrorActionPreference = "Stop"
$zellij = Resolve-RemoteZellij
if ($null -ne $zellij) {
    [Console]::Out.Write("__SSHP_READY__:Windows")
    [Console]::Out.Write("`n__SSHP_ZELLIJ__:" + $zellij)
    exit 0
}
$installer = Resolve-RemoteInstaller
if ($null -ne $installer) {
    [Console]::Error.WriteLine("sshp: native Zellij is missing; a supported Windows installer is available.")
    [Console]::Out.Write("__SSHP_INSTALL_REQUIRED__:Windows")
    exit 42
}
[Console]::Error.WriteLine("sshp: native Zellij is missing and no supported Windows installer was found.")
[Console]::Out.Write("__SSHP_INSTALL_UNAVAILABLE__:Windows")
exit 127
'@)
}

function Convert-ToPosixScriptCommand {
    param([string]$Script)

    # Hand a POSIX shell script to ssh WITHOUT putting it on the command line.
    #
    # PowerShell 5.1 wraps a native argument containing a space in double quotes
    # but does not escape the double quotes already inside it, so a script passed
    # through `& $script:SshPath @sshArguments` is word-split before ssh sees it:
    # `printf "%s\n"` arrives as `printf %s\n`, `"$installer"` as `$installer`.
    # Measured both ways in a real shell -- the damaged probe exits 127 with a
    # corrupted marker instead of exiting 42 with `__SSHP_INSTALL_REQUIRED__`,
    # which the client reports as "remote dependency probe failed" and blames
    # the deployment.  See PLAN.md A21 and smoke/20.
    #
    # base64 is used rather than stdin because the install path runs with `-tt`
    # and needs its terminal on stdin; the payload rides the command line, which
    # costs nothing since the base64 alphabet needs no quoting.  `sh` is last in
    # the pipeline, so the script's exit status is what ssh reports.
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Script))
    return "printf %s $encoded | base64 -d | sh"
}

function Get-UnixProbeCommand {
    return Convert-ToPosixScriptCommand -Script @'
set -eu
platform=$(uname -s 2>/dev/null || printf "%s" unknown)

case "$platform" in
    MINGW*|MSYS*|CYGWIN*)
        # Let native PowerShell decide Windows dependencies and executable paths.
        printf "%s\n" "__SSHP_WINDOWS_SHELL__:$platform"
        exit 43
        ;;
esac

# Readiness is decided before any platform question: the session command needs
# only one multiplexer, so a host that has one can run it whatever uname -s
# reports.  A platform allow-list here refused a FreeBSD host that HAD tmux and
# told the user to install it (measured 2026-10-28: 127 here, READY on the
# Windows twin for the same target).
if command -v tmux >/dev/null 2>&1 ||
    command -v screen >/dev/null 2>&1 ||
    command -v zellij >/dev/null 2>&1; then
    printf "%s\n" "__SSHP_READY__:$platform"
    exit 0
fi

# This candidate list is FLAT and must stay equal to the list the install
# command below tries, in the same order: a platform-scoped list here refused
# (127) an install that the very same client would have performed (measured
# 2026-10-28: Linux with only Homebrew).
installer=
installer_label=
if command -v apt-get >/dev/null 2>&1; then installer=apt; installer_label=apt
elif command -v dnf >/dev/null 2>&1; then installer=dnf; installer_label=dnf
elif command -v yum >/dev/null 2>&1; then installer=yum; installer_label=yum
elif command -v pacman >/dev/null 2>&1; then installer=pacman; installer_label=pacman
elif command -v zypper >/dev/null 2>&1; then installer=zypper; installer_label=zypper
elif command -v apk >/dev/null 2>&1; then installer=apk; installer_label=apk
elif command -v brew >/dev/null 2>&1; then installer=brew; installer_label=Homebrew
elif command -v port >/dev/null 2>&1; then installer=port; installer_label=MacPorts
fi

if [ -z "$installer" ]; then
    printf "%s\n" "sshp: no supported package manager found for $platform; install tmux, GNU screen, or Zellij manually." >&2
    printf "%s\n" "__SSHP_INSTALL_UNAVAILABLE__:$platform"
    exit 127
fi
printf "%s\n" "sshp: a persistent session tool is missing; installer candidate: $installer_label." >&2
printf "%s\n" "__SSHP_INSTALL_REQUIRED__:$platform"
exit 42
'@
}

function Get-WindowsInstallCommand {
    $resolver = Get-WindowsZellijResolverScript
    return Get-WindowsScriptInvocation -ScriptText ($resolver + @'
$ErrorActionPreference = "Stop"
$zellij = Resolve-RemoteZellij
if ($null -ne $zellij) {
    exit 0
}
$installer = Resolve-RemoteInstaller
if ($null -eq $installer) {
    [Console]::Error.WriteLine("sshp: no supported Windows installer found for Zellij.")
    exit 127
}
switch ($installer.Kind) {
    "winget" {
        & $installer.Path install --id Zellij.Zellij --exact --accept-source-agreements --accept-package-agreements --disable-interactivity
    }
    "scoop" {
        & $installer.Path install zellij
    }
    "choco" {
        & $installer.Path install zellij --yes --no-progress
    }
    default {
        [Console]::Error.WriteLine("sshp: unsupported Windows installer: $($installer.Kind)")
        exit 127
    }
}
# NOT $lastExitCode: PowerShell identifiers are case-insensitive, so that name
# IS the automatic $LASTEXITCODE; at script scope the assignment replaces the
# integer with a PSVariable and the .Value read throws (measured 2026-10-18).
# The payload carries no Set-StrictMode, so an unset variable is $null rather
# than a throw -- and `exit $null` is exit 0, i.e. a FAILED install reported as
# success.  A CreateProcess failure (AV or a policy blocking the binary) is a
# non-terminating error that never sets the variable (measured 2026-10-17), so
# the fail-closed branch is reachable, not decorative.
$installerProbe = Get-Variable -Name LASTEXITCODE -ErrorAction SilentlyContinue
if ($null -eq $installerProbe) {
    exit 1
}
exit ([int]$installerProbe.Value)
'@)
}

function Get-UnixInstallCommand {
    return Convert-ToPosixScriptCommand -Script @'
set -eu
if command -v tmux >/dev/null 2>&1 ||
    command -v screen >/dev/null 2>&1 ||
    command -v zellij >/dev/null 2>&1; then
    exit 0
fi

run_as_root() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    elif command -v sudo >/dev/null 2>&1; then
        sudo "$@"
    else
        printf "%s\n" "sshp: $1 requires root privileges, but sudo is unavailable." >&2
        exit 127
    fi
}

# This list is FLAT and must stay equal to the probe candidate list above: a
# platform-scoped list here would refuse an install the probe just offered.
if command -v apt-get >/dev/null 2>&1; then
    run_as_root apt-get update
    run_as_root apt-get install -y tmux
elif command -v dnf >/dev/null 2>&1; then
    run_as_root dnf install -y tmux
elif command -v yum >/dev/null 2>&1; then
    run_as_root yum install -y tmux
elif command -v pacman >/dev/null 2>&1; then
    run_as_root pacman -S --needed --noconfirm tmux
elif command -v zypper >/dev/null 2>&1; then
    run_as_root zypper --non-interactive install tmux
elif command -v apk >/dev/null 2>&1; then
    run_as_root apk add tmux
elif command -v brew >/dev/null 2>&1; then
    brew install tmux
elif command -v port >/dev/null 2>&1; then
    run_as_root port install tmux
else
    printf "%s\n" "sshp: no supported package manager found; install tmux, GNU screen, or Zellij manually." >&2
    exit 127
fi

printf "%s\n" "sshp: dependency installation finished; rechecking in a fresh SSH session." >&2
'@
}

function Confirm-Install {
    if ([Console]::IsInputRedirected) {
        [Console]::Error.WriteLine("$($script:Program): dependency installation requires an interactive local terminal.")
        return $false
    }
    try {
        $answer = Read-Host "sshp: install the missing remote dependency automatically now? [y/N]"
    } catch {
        [Console]::Error.WriteLine("$($script:Program): dependency installation requires an interactive local terminal.")
        return $false
    }
    return (($answer -eq "y") -or ($answer -eq "Y") -or ($answer -eq "yes") -or ($answer -eq "YES"))
}

function ConvertTo-MarkerText {
    param([AllowNull()][string]$Text)

    # Line endings are a property of how the output was captured, not of its
    # content: a Windows redirect (PowerShell 5.1 `>` re-emits through Out-File;
    # this suite's native recorder writes WriteLine) produces CRLF, and .NET's
    # `(?m)^...$` does NOT match before `\r\n` -- measured 2026-10-17: the
    # two-line READY+ZELLIJ probe output failed the READY match on CRLF and
    # every Windows probe reported "remote dependency probe failed", while the
    # same bytes with LF passed.  The single-line probe that preceded 0.1.16
    # survived only because .Trim() removes a TRAILING CRLF; an internal one
    # (the second line, or a trailing one on the first) is untouched.  Every
    # marker match in this client funnels through here so the tolerance is
    # defined once.
    if ($null -eq $Text) {
        return ""
    }
    return ($Text -replace "`r`n", "`n").Trim()
}

function Get-ProbeOutcome {
    param([pscustomobject]$Result)

    $marker = ConvertTo-MarkerText $Result.Output
    if ($Result.ExitCode -eq 0) {
        if ($marker -cmatch '(?m)^__SSHP_READY__:Windows$') {
            return [pscustomobject]@{ Platform = "windows"; Ready = $true }
        }
        if ($marker -cmatch '(?m)^__SSHP_READY__:[^\r\n]+$') {
            return [pscustomobject]@{ Platform = "unix"; Ready = $true }
        }
    }
    if ($Result.ExitCode -eq 42) {
        if ($marker -cmatch '(?m)^__SSHP_INSTALL_REQUIRED__:Windows$') {
            return [pscustomobject]@{ Platform = "windows"; Ready = $false }
        }
        if ($marker -cmatch '(?m)^__SSHP_INSTALL_REQUIRED__:[^\r\n]+$') {
            return [pscustomobject]@{ Platform = "unix"; Ready = $false }
        }
    }
    if (($Result.ExitCode -eq 127) -and ($marker -cmatch '(?m)^__SSHP_INSTALL_UNAVAILABLE__:[^\r\n]+$')) {
        return [pscustomobject]@{ Platform = "unix"; Ready = $false; InstallUnavailable = $true }
    }
    return $null
}

function Test-WindowsShellMarker {
    param([pscustomobject]$Result)

    return ((ConvertTo-MarkerText $Result.Output) -cmatch '(?m)^__SSHP_WINDOWS_SHELL__:(MINGW|MSYS|CYGWIN)[^\r\n]*$')
}

function Get-WindowsProbeOutcome {
    param([pscustomobject]$Result)

    # Marker-first, status-second -- the POSIX twin's routing (probe success
    # branch -> READY, failure branch -> INSTALL_REQUIRED/INSTALL_UNAVAILABLE).
    # The first version required the exact pair (0,READY)/(42,REQUIRED)/
    # (127,UNAVAILABLE), which an sshd whose DefaultShell is powershell.exe can
    # never satisfy: that shell flattens a native child's exit code to 1 (A5b),
    # so an installable host answered 1+REQUIRED and this client reported
    # "probe failed" -- pointing at the deployment instead of the install.  The
    # marker is written by the probe body itself and is far more specific than
    # the exit code; the code is still recorded and still decides READY (a
    # READY marker with a non-zero status is contradictory and is refused).
    $marker = ConvertTo-MarkerText $Result.Output
    if ($marker -cmatch '(?m)^__SSHP_READY__:Windows$') {
        if ($Result.ExitCode -ne 0) {
            return $null
        }
        $resolved = ""
        if ($marker -cmatch '(?m)^__SSHP_ZELLIJ__:(.+)$') {
            $resolved = $Matches[1].Trim()
        }
        return [pscustomobject]@{ Platform = "windows"; Ready = $true; ZellijPath = $resolved }
    }
    if ($marker -cmatch '(?m)^__SSHP_INSTALL_REQUIRED__:Windows$') {
        return [pscustomobject]@{ Platform = "windows"; Ready = $false }
    }
    if ($marker -cmatch '(?m)^__SSHP_INSTALL_UNAVAILABLE__:Windows$') {
        return [pscustomobject]@{ Platform = "windows"; Ready = $false; InstallUnavailable = $true }
    }
    return $null
}

function Write-MissingDependency {
    param([string]$Platform)

    switch ($Platform) {
        "windows" {
            [Console]::Error.WriteLine("$($script:Program): persistent remote session unavailable: native Zellij is required on Windows.")
        }
        "unix" {
            [Console]::Error.WriteLine("$($script:Program): persistent remote session unavailable: tmux, GNU screen, or Zellij is required.")
        }
    }
}

function Set-PreparationResult {
    param(
        [int]$ExitCode,
        [string]$Platform
    )

    $script:PreparationResult = [pscustomobject]@{
        ExitCode = $ExitCode
        Platform = $Platform
    }
}

function Prepare-Remote {
    param([bool]$AllowInstall, [int]$CheckReconnectAttempts = 0)

    $installationAttempted = $false
    $reconnectAttempt = 0
    while ($true) {
        $unixProbe = Invoke-SshLogged -Interactive $false -RemoteCommand (Get-UnixProbeCommand)
        $outcome = Get-ProbeOutcome -Result $unixProbe
        $windowsShellDetected = Test-WindowsShellMarker -Result $unixProbe
        # A READY/INSTALL_REQUIRED marker that NAMES Windows is a Windows
        # conclusion arriving on the unix probe. The POSIX twin re-runs the
        # Windows probe in that case; this side used to accept the marker as
        # final, so a rewritten unix probe could make `--check` answer READY
        # while the session command then failed (twin divergence found
        #2026-11-22 in review).
        $windowsMarkerFromUnixProbe = ($null -ne $outcome) -and ($outcome.Platform -eq "windows")
        if (($null -eq $outcome) -or $windowsShellDetected -or $windowsMarkerFromUnixProbe) {
            if (($unixProbe.ExitCode -eq 255) -and (Test-SshTransportError -Diagnostics $unixProbe.TransportDiagnostics)) {
                if ($CheckReconnectAttempts -gt 0) {
                    $reconnectAttempt += 1
                    if ($reconnectAttempt -gt $CheckReconnectAttempts) {
                        Write-Diagnostics -Diagnostics $unixProbe.Diagnostics
                        [Console]::Error.WriteLine("$($script:Program): SSH transport stayed down after $CheckReconnectAttempts reconnect attempts; giving up (--check does not retry forever).")
                        Set-PreparationResult -ExitCode 255 -Platform ""
                        return
                    }
                }
                Write-Diagnostics -Diagnostics $unixProbe.Diagnostics
                [Console]::Error.WriteLine("$($script:Program): initial SSH transport lost; reconnecting in $($script:ReconnectDelay)s...")
                Start-Sleep -Seconds $script:ReconnectDelay
                continue
            }

            # Always use native PowerShell for Windows, including Git Bash servers.
            # The SSH server process may have a stale PATH that cannot reliably find Zellij.
            $windowsProbeCommand = Get-WindowsProbeCommand
            $windowsProbe = Invoke-SshLogged -Interactive $false -RemoteCommand $windowsProbeCommand.Command -InputPayload $windowsProbeCommand.Input
            $outcome = Get-WindowsProbeOutcome -Result $windowsProbe
            if ($null -eq $outcome) {
                if (($windowsProbe.ExitCode -eq 255) -and (Test-SshTransportError -Diagnostics $windowsProbe.TransportDiagnostics)) {
                    if ($CheckReconnectAttempts -gt 0) {
                        $reconnectAttempt += 1
                        if ($reconnectAttempt -gt $CheckReconnectAttempts) {
                            Write-Diagnostics -Diagnostics $windowsProbe.Diagnostics
                            [Console]::Error.WriteLine("$($script:Program): SSH transport stayed down after $CheckReconnectAttempts reconnect attempts; giving up (--check does not retry forever).")
                            Set-PreparationResult -ExitCode 255 -Platform ""
                            return
                        }
                    }
                    Write-Diagnostics -Diagnostics $windowsProbe.Diagnostics
                    [Console]::Error.WriteLine("$($script:Program): initial SSH transport lost; reconnecting in $($script:ReconnectDelay)s...")
                    Start-Sleep -Seconds $script:ReconnectDelay
                    continue
                }
                # (The 127 + INSTALL_UNAVAILABLE case was handled here with a
                # duplicate of the InstallUnavailable branch below, but
                # Get-WindowsProbeOutcome returns non-null for that combination,
                # so this branch was unreachable -- removed 2026-10-13; the
                # consumer at the outcome stage owns it.)
                Write-Diagnostics -Diagnostics $unixProbe.Diagnostics
                Write-Diagnostics -Diagnostics $windowsProbe.Diagnostics
                $failureDescription = if ($windowsShellDetected -or $windowsMarkerFromUnixProbe) { "the Windows shell" } else { "both Unix and Windows shells" }
                [Console]::Error.WriteLine("$($script:Program): remote dependency probe failed for $failureDescription.")
                # Propagate the probe's own status, as the POSIX twin does
                # (`return "$windows_probe_status"`): --check is a diagnostic,
                # and collapsing every failure to 2 hides the remote's answer.
                # 0 is impossible here (a zero exit with an unrecognised
                # marker is still a client-side contract failure, so it stays
                # 2 rather than masquerading as success).
                $probeExitCode = if ($windowsProbe.ExitCode -ne 0) { $windowsProbe.ExitCode } else { 2 }
                Set-PreparationResult -ExitCode $probeExitCode -Platform ""
                return
            }
            Write-Diagnostics -Diagnostics $windowsProbe.Diagnostics
        } else {
            Write-Diagnostics -Diagnostics $unixProbe.Diagnostics
        }

        if ($outcome.Ready) {
            if (($outcome.PSObject.Properties.Name -contains "ZellijPath") -and ![string]::IsNullOrWhiteSpace($outcome.ZellijPath)) {
                $script:ResolvedZellijPath = $outcome.ZellijPath
            }
            Set-PreparationResult -ExitCode 0 -Platform $outcome.Platform
            return
        }

        if (($outcome.PSObject.Properties.Name -contains "InstallUnavailable") -and $outcome.InstallUnavailable) {
            if ($outcome.Platform -eq "windows") {
                [Console]::Error.WriteLine("$($script:Program): persistent remote session unavailable: native Zellij is required on Windows and no supported installer was found.")
            } else {
                [Console]::Error.WriteLine("$($script:Program): persistent remote session unavailable: install tmux, GNU screen, or Zellij manually on the remote host.")
            }
            Set-PreparationResult -ExitCode 127 -Platform $outcome.Platform
            return
        }
        if (!$AllowInstall) {
            Write-MissingDependency -Platform $outcome.Platform
            Set-PreparationResult -ExitCode 127 -Platform $outcome.Platform
            return
        }
        if ($installationAttempted) {
            [Console]::Error.WriteLine("$($script:Program): installation completed, but the dependency is still unavailable in a fresh SSH session.")
            Set-PreparationResult -ExitCode 127 -Platform $outcome.Platform
            return
        }
        if (!(Confirm-Install)) {
            [Console]::Error.WriteLine("$($script:Program): dependency installation declined.")
            Set-PreparationResult -ExitCode 1 -Platform $outcome.Platform
            return
        }

        if ($outcome.Platform -eq "unix") {
            $installCommand = Get-UnixInstallCommand
            Invoke-SshLogged -Interactive $true -RemoteCommand $installCommand
            $installResult = $script:LastInteractiveSshResult
        } else {
            # Windows installs run non-interactively and take their script on
            # stdin (Get-WindowsScriptInvocation); the unix installer keeps the
            # -tt form because its package managers need the terminal.
            $installCommand = Get-WindowsInstallCommand
            $installResult = Invoke-SshLogged -Interactive $false -RemoteCommand $installCommand.Command -InputPayload $installCommand.Input
        }
        Write-Diagnostics -Diagnostics $installResult.Diagnostics
        if ($installResult.ExitCode -ne 0) {
            if (($installResult.ExitCode -eq 255) -and (Test-SshTransportError -Diagnostics $installResult.TransportDiagnostics)) {
                [Console]::Error.WriteLine("$($script:Program): installation SSH transport was lost; installation state is unknown, so it will not be retried automatically.")
            }
            Set-PreparationResult -ExitCode $installResult.ExitCode -Platform $outcome.Platform
            return
        }
        $installationAttempted = $true
    }
}

function Get-WindowsSessionCommand {
    # DELIBERATELY short, unlike the previous EncodedCommand form.
    # The session runs with -tt: sshd hands the pty's stdin to the multiplexer,
    # so the script CANNOT arrive on stdin -- and the command line cannot carry
    # the resolver either (the same 8,125-char DefaultShell truncation that
    # moved the probe and install scripts to stdin; the old session command
    # measured 22,274 chars).  The two-stage shape solves both at once:
    #
    #   1. The probe (Get-WindowsProbeCommand) already ran the full resolver on
    #      the same host moments ago and now reports the resolved zellij path
    #      after its marker; Prepare-Remote carries it in
    #      $script:ResolvedZellijPath.
    #   2. The session command is only the attach -- the path arrives as a
    #      single-quoted literal.  A single quote inside it would break that
    #      quoting, so the client refuses rather than emitting a script that
    #      word-splits.
    if ([string]::IsNullOrWhiteSpace($script:ResolvedZellijPath)) {
        Stop-Sshp "internal error: no resolved Zellij path from the probe; refusing to start a Windows session"
    }
    # The path is remote-supplied text that goes into a single-quoted PowerShell
    # literal on a command line.  Anything that could end the literal or the
    # line -- a quote, a newline, a control character -- is refused rather than
    # escaped: a well-formed resolved path never contains one, so a value that
    # does is either a resolver defect or a hostile probe answer, and neither
    # should be able to reshape the command.  The length bound is the same
    # argument one step further: this value rides an -EncodedCommand, whose
    # whole command line sshd TRUNCATES past the DefaultShell limit, so an
    # unbounded path could push the session command over it.  1024 is ~4x the
    # longest legitimate Windows path (MAX_PATH 260; a zellij.exe install path
    # is far shorter) and keeps the command line at ~5.5K, well under budget.
    if ($script:ResolvedZellijPath -match "['`r`n]") {
        Stop-Sshp "the resolved Zellij path contains a quote or line break; refusing to build the session command"
    }
    if ($script:ResolvedZellijPath -match '[\x00-\x1f]') {
        Stop-Sshp "the resolved Zellij path contains a control character; refusing to build the session command"
    }
    if ($script:ResolvedZellijPath.Length -gt 1024) {
        Stop-Sshp "the resolved Zellij path is longer than 1024 characters; refusing to build the session command"
    }
    $sessionLiteral = $script:SessionName.Replace("'", "''")
    $zellijLiteral = $script:ResolvedZellijPath
    $sessionScript = @"
`$ErrorActionPreference = 'Stop'
& '$zellijLiteral' attach --create '$sessionLiteral'
"@
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($sessionScript))
    return "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded"
}

function Get-UnixSessionCommand {
    # DELIBERATELY NOT base64-wrapped, unlike the probe and install commands.
    # This script `exec`s tmux/screen/Zellij, which require stdin to be a tty;
    # the `printf %s <b64> | base64 -d | sh` channel hands `sh` a PIPE on stdin
    # and the multiplexer then refuses with "Must be connected to a terminal."
    # (measured under a pty: stdin=tty starts screen, stdin=pipe does not).
    # What keeps this shape safe is that the script carries NO double quote at
    # all -- PowerShell 5.1 word-splits a splatted argument only at a `"`, so a
    # script without one survives as a single argument.  The session name is
    # single-quoted and its value is already restricted to `[A-Za-z0-9_.-]` at
    # argv parse time, so no quote can enter.  There used to be a single-quote
    # escape here that doubled `'` as `'""'` -- it would have INSERTED the very
    # double quotes that break this channel, silently re-opening the A21 word
    # split the moment it ever ran.  Removed.  If the charset guard is ever
    # loosened, the failure must be LOUD, so this function refuses a name that
    # carries any quote rather than transforming it (a `''` rewrite would
    # silently DROP the quote from the session name -- corruption, not safety).
    # `smoke/20` asserts this argument still round-trips as one argv element and
    # that the script still contains no `"`.
    if ($script:SessionName.Contains([string][char]39) -or $script:SessionName.Contains([string][char]34)) {
        throw "sshp: the session name may not contain quotes; the charset guard should have refused it earlier."
    }
    $escapedSession = $script:SessionName
    return @"
if command -v tmux >/dev/null 2>&1; then exec tmux new-session -A -s '$escapedSession'; fi
if command -v screen >/dev/null 2>&1; then exec screen -xRR -S '$escapedSession'; fi
if command -v zellij >/dev/null 2>&1; then exec zellij attach --create '$escapedSession'; fi
printf '%s\n' 'sshp: remote host has neither tmux, GNU screen, nor Zellij.' >&2
exit 127
"@
}

$script:ReconnectDelay = Convert-ToReconnectDelay -Value $script:ReconnectDelayInput
$arguments = @($args)
$checkOnly = $false
if (($arguments.Count -gt 0) -and ($arguments[0] -eq "--check")) {
    $checkOnly = $true
    if ($arguments.Count -eq 1) {
        $arguments = @()
    } else {
        $arguments = @($arguments[1..($arguments.Count - 1)])
    }
}
# Help is recognised on the FIRST token after the optional --check, whatever
# follows it: `-h extra` is a help request, not a malformed host (the POSIX
# twin's semantics, pinned by smoke/19's --help case), and a host that happens
# to begin with `-h` is not a name this client can ever dial anyway.
if (($arguments.Count -ge 1) -and (($arguments[0] -eq "-h") -or ($arguments[0] -eq "--help"))) {
    Show-Usage
    exit 0
}
if (($arguments.Count -lt 1) -or ($arguments.Count -gt 2)) {
    Show-Usage -ToStandardError
    exit 2
}

$script:TargetHost = $arguments[0]
# ANY whitespace, not just a whitespace-only name -- the POSIX twin's
# `*[[:space:]]*` guard.  IsNullOrWhiteSpace alone let `foo bar` and a
# tab-separated name through: measured 2026-10-17, `sshp.ps1 --check 'foo bar'`
# exited 0 (the probe ran against a name ssh has to quote its way through)
# while the POSIX client refused with exit 2.  0.1.16 added the POSIX guard but
# not this one, so the same input was accepted by one client and rejected by
# the other -- the divergence class this version set out to end.  The
# whitespace test runs BEFORE the empty test so a whitespace-only name reports
# the same message as the POSIX side.
# The set is the ASCII byte set, NOT `\s` or IsNullOrWhiteSpace: .NET's set also
# contains U+0085, NBSP and U+3000, and the POSIX twin strips the explicit byte
# list ` \t\n\r\f\v`.  With `\s` here, a NBSP-only host was refused (2) while
# the POSIX twin probed it and answered 0 when the target was ready -- measured
# 2026-11-19, same argv, both clients.  Anything outside the ASCII set is a
# VALUE on both sides, and ssh decides.
if ($script:TargetHost -match '[ \t\n\r\f\v]') {
    Stop-Sshp "SSH host must not contain whitespace"
}
if ([string]::IsNullOrEmpty($script:TargetHost)) {
    Stop-Sshp "SSH host must not be empty"
}
if ($script:TargetHost.StartsWith("-", [System.StringComparison]::Ordinal)) {
    Stop-Sshp "SSH host must not begin with a hyphen"
}
if ($arguments.Count -eq 2) {
    # An EMPTY session argument falls back to the default, exactly like the
    # POSIX twin's `${2:-ghostty}` (smoke/19 pins "empty session name is
    # accepted").  Before 2026-10-17 this assigned the empty string and the
    # charset guard then refused it -- the same input accepted by one client
    # and rejected by the other.
    if (![string]::IsNullOrEmpty($arguments[1])) {
        $script:SessionName = $arguments[1]
    }
}
if ($script:SessionName -cnotmatch '\A[A-Za-z0-9_.-]+\z') {
    Stop-Sshp "session name must contain only letters, numbers, dots, underscores, or hyphens"
}
if ($script:SessionName.StartsWith("-", [System.StringComparison]::Ordinal)) {
    Stop-Sshp "session name must not begin with a hyphen"
}
# Bounded for the same reason the resolved Zellij path is: both ride one
# -EncodedCommand line.  The charset guard above already limits the name to
# ASCII, so .Length and the POSIX twin's `${#session}` are the same number.
if ($script:SessionName.Length -gt $script:SessionNameLimit) {
    Stop-Sshp "session name must be at most $($script:SessionNameLimit) characters"
}

$script:SshPath = Resolve-SshPath
# PS 5.1 decodes a native child's redirected stdout with Console.OutputEncoding,
# and on a zh-CN Windows that is GBK: the probe and install legs of
# Invoke-SshLogged capture ssh with `1> file`, and a CJK word in that capture
# came back mangled on the real test host (the same class PLAN.md measured for
# agentq.ps1 on 2026-10-08; the guard existed there and not in this sibling --
# the "guard landed in one twin, not the other" class this repo has now paid
# for twice).  `[Console]::Out` uses the same property, so one setter pins
# decode AND encode.  Guarded exactly like the twin: with no usable console
# handle the setter throws, and the platform default is then the old behaviour.
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
}
$script:PreparationResult = $null
if ($checkOnly) {
    Prepare-Remote -AllowInstall:$false -CheckReconnectAttempts 3
} else {
    # -AllowInstall is a [bool] parameter, not a switch: a bare `-AllowInstall`
    # binds no value and the binder rejects the call (measured 2026-10-13 --
    # this broke every non---check session). The named-colon form is required.
    Prepare-Remote -AllowInstall:$true
}
$preparation = $script:PreparationResult
if ($null -eq $preparation) {
    Stop-Sshp "internal error: remote preparation returned no result"
}
if ($preparation.ExitCode -ne 0) {
    exit $preparation.ExitCode
}
if ($checkOnly) {
    if ($preparation.Platform -eq "windows") {
        [Console]::Out.WriteLine("persistent remote session: Zellij (Windows)")
    } else {
        [Console]::Out.WriteLine("persistent remote session: tmux, GNU screen, or Zellij")
    }
    exit 0
}

$sessionCommand = if ($preparation.Platform -eq "windows") { Get-WindowsSessionCommand } else { Get-UnixSessionCommand }
while ($true) {
    $script:LastInteractiveSshResult = $null
    Invoke-SshLogged -Interactive $true -RemoteCommand $sessionCommand
    $result = $script:LastInteractiveSshResult
    if ($null -eq $result) {
        Stop-Sshp "internal error: interactive SSH invocation returned no result"
    }
    Write-Diagnostics -Diagnostics $result.Diagnostics
    if ($result.ExitCode -ne 255) {
        exit $result.ExitCode
    }
    if (!(Test-SshTransportError -Diagnostics $result.TransportDiagnostics)) {
        exit $result.ExitCode
    }
    [Console]::Error.WriteLine("$($script:Program): SSH transport lost; reconnecting in $($script:ReconnectDelay)s...")
    Start-Sleep -Seconds $script:ReconnectDelay
}
