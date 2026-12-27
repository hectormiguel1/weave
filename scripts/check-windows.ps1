<#
.SYNOPSIS
    Native Windows amd64 checks for the weave package.

.DESCRIPTION
    The Windows counterpart of scripts/check.sh. Run it natively on Windows amd64:

        powershell -ExecutionPolicy Bypass -File scripts\check-windows.ps1

    Steps:
      compiler pin  WEAVE_ODIN, or odin on PATH. Its version must equal the first line of
                    odin-version.txt, and `odin root` must be the directory that holds it.
      snapshot      copy of the tree without .git and .tools. The copy must hash exactly like
                    the live tree at the moment the copy starts, so a stale or torn snapshot
                    is a setup error. Live edits made during the run cannot mix into results.
      root package  check and object build for windows_amd64.
      root tests    odin test, debug and speed. Must run at least one test and report success.
      containerfs   containerfs and archivefs test packages, debug and speed.
      consumers     tests/consumer and tests/host_loop, debug and speed.
      ports         ports/windows (roundtrip.odin: overlapped read through an IOCP) built for
                    windows_amd64, then run from the snapshot root against its payload.bin
                    fixture.
      examples      check, build and run examples/hello, futures, scopes, service, host_loop,
                    process, virtual_files, nested_pack and compressed_pack. service also runs with 2 workers. Every example runs with the
                    snapshot root as working directory, so examples/service finds README.md.

    A test step passes only when odin reports at least one test that ran and succeeded. Zero
    tests ("No tests to run."), a missing package, or empty output is a failure, not a skip.

    Every child process has a timeout. On timeout its whole process tree is killed with
    taskkill. Compiler and program output goes to log files under .tools\tmp, not the console.
    Temporary files live under .tools\tmp and are removed on exit. TEMP and TMP are changed
    only for this process and restored afterwards. Nothing is installed, and no PATH, registry
    or other persistent setting is touched.

    Environment overrides:
      WEAVE_ODIN              compiler binary (default: odin found on PATH)
      WEAVE_SKIP_EXAMPLES=1   skip the examples
      T_CHECK, T_BUILD, T_TEST_DEBUG, T_TEST_SPEED, T_EXAMPLE, T_EXAMPLE_RUN
                              seconds per step

    Not covered here (run on Linux instead): tests/abi, the Linux amd64 fiber ABI tests, and the
    examples outside the list below. scripts/check.sh runs those.

    Exit status: 0 when every step passes, 1 when a step fails, 2 for setup errors.
#>

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# Setup errors are thrown with this prefix so that every finally block still runs; the top
# level turns the prefix into exit status 2.
$script:SetupPrefix = 'weave-setup: '

# Output that proves a test package actually ran tests and they all passed.
$script:TestPattern = 'Finished [1-9][0-9]* tests? in [^\r\n]*successful'
# odin's message for a package with no @(test) procedures. It exits 0, so it is checked
# explicitly and treated as a failure.
$script:NoTestsPattern = 'No tests to run|no procedures with @\(test\) attribute found'

function Stop-Setup([string]$Message) {
    throw ($script:SetupPrefix + $Message)
}

function Get-Seconds([string]$Name, [int]$Default) {
    $raw = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrEmpty($raw)) { return $Default }
    [int]$n = 0
    if (-not [int]::TryParse($raw, [ref]$n) -or $n -lt 1) {
        Stop-Setup "$Name must be a whole number of seconds, at least 1"
    }
    return $n
}

function Read-Settings {
    $script:T_CHECK = Get-Seconds 'T_CHECK' 120
    $script:T_BUILD = Get-Seconds 'T_BUILD' 120
    $script:T_TEST_DEBUG = Get-Seconds 'T_TEST_DEBUG' 300
    $script:T_TEST_SPEED = Get-Seconds 'T_TEST_SPEED' 300
    $script:T_EXAMPLE = Get-Seconds 'T_EXAMPLE' 120
    $script:T_EXAMPLE_RUN = Get-Seconds 'T_EXAMPLE_RUN' 60
}

function Assert-NativeWindowsAmd64 {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        Stop-Setup 'not Windows; run this script natively on Windows amd64'
    }
    $arch = $env:PROCESSOR_ARCHITEW6432
    if ([string]::IsNullOrEmpty($arch)) { $arch = $env:PROCESSOR_ARCHITECTURE }
    if ($arch -ne 'AMD64') { Stop-Setup "not amd64 (processor architecture '$arch')" }
}

function Get-NormalDir([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    return [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
}

# Resolve the compiler without changing anything: WEAVE_ODIN first, then odin on PATH.
function Resolve-Compiler {
    if (-not [string]::IsNullOrEmpty($env:WEAVE_ODIN)) {
        $candidate = $env:WEAVE_ODIN
        $source = 'WEAVE_ODIN'
    } else {
        $cmd = Get-Command -Name odin -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if (-not $cmd) {
            Stop-Setup 'no compiler: set WEAVE_ODIN to the pinned odin.exe, or put odin on PATH'
        }
        $candidate = $cmd.Source
        $source = 'PATH'
    }
    if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        Stop-Setup "compiler not found ($source): $candidate"
    }
    return [IO.Path]::GetFullPath($candidate)
}

# Quote one argument for the Windows command line (CommandLineToArgvW rules). Paths with
# spaces and empty arguments come out as one argument each.
function Format-Arg([string]$Arg) {
    if ($Arg.Length -gt 0 -and $Arg -notmatch '[\s"]') { return $Arg }
    $escaped = [regex]::Replace($Arg, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

# Kill a process and all of its descendants. Every error is ignored: the process may be gone,
# and taskkill exists only on Windows.
function Stop-ProcessTree([int]$ProcessId) {
    $tk = Get-Command -Name taskkill.exe -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($tk) {
        try { & $tk.Source /T /F /PID $ProcessId *> $null } catch { }
    }
    Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
}

# Run a native command with a timeout. Output is read through pipes into .NET tasks, and each
# task is waited for to end-of-stream before the result is returned, so the captured text is
# complete. (Start-Process -RedirectStandardOutput copies the streams asynchronously, and a
# WaitForExit with a timeout can return before that copy has finished; that lost output.)
# Every result has the same fields. ExitCode is -1 when the process could not start
# (StartError says why), and 124 with TimedOut set when it was killed for running past the
# timeout. Out and Err hold the text; OutLog and ErrLog hold the same text in files.
function Invoke-Bounded {
    param(
        [string]$FilePath,
        [string[]]$Arguments = @(),
        [string]$WorkingDirectory,
        [int]$TimeoutSec,
        [string]$Stem
    )
    $outLog = "$Stem.out.txt"
    $errLog = "$Stem.err.txt"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.Arguments = (@($Arguments) | ForEach-Object { Format-Arg $_ }) -join ' '
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
    } catch {
        return [pscustomobject]@{
            ExitCode = -1; TimedOut = $false; StartError = $_.Exception.Message
            Out = ''; Err = ''; OutLog = $outLog; ErrLog = $errLog
        }
    }
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()

    $timedOut = $false
    if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
        $timedOut = $true
        Stop-ProcessTree $proc.Id
        [void]$proc.WaitForExit(10000)
    }
    # Wait for end-of-stream. A descendant that outlived a kill could hold the pipes open, so
    # the wait is bounded; a stream that is still open then yields what it has.
    [void]$outTask.Wait(30000)
    [void]$errTask.Wait(30000)
    $outText = ''
    $errText = ''
    if ($outTask.IsCompleted) { $outText = $outTask.Result }
    if ($errTask.IsCompleted) { $errText = $errTask.Result }
    [IO.File]::WriteAllText($outLog, $outText)
    [IO.File]::WriteAllText($errLog, $errText)

    if ($timedOut) {
        return [pscustomobject]@{
            ExitCode = 124; TimedOut = $true; StartError = ''
            Out = $outText; Err = $errText; OutLog = $outLog; ErrLog = $errLog
        }
    }
    $code = $proc.ExitCode
    return [pscustomobject]@{
        ExitCode = [int]$code; TimedOut = $false; StartError = ''
        Out = $outText; Err = $errText; OutLog = $outLog; ErrLog = $errLog
    }
}

# '' when the run succeeded, otherwise why it did not.
function Get-RunProblem($Run) {
    if ($Run.StartError) { return "could not start: $($Run.StartError)" }
    if ($Run.TimedOut) { return 'timed out' }
    if ($Run.ExitCode -ne 0) { return "exit $($Run.ExitCode)" }
    return ''
}

function Show-Tail([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) {
        Write-Host '(no output captured)'
        return
    }
    $lines = @($Text -split "`r?`n")
    $start = [Math]::Max(0, $lines.Count - 40)
    for ($i = $start; $i -lt $lines.Count; $i++) { Write-Host $lines[$i] }
}

function Add-Result([string]$Line) {
    [void]$script:Results.Add($Line)
}

# Run one step and record PASS or FAIL. Returns $true on pass, $false on fail.
#   -Pattern  regex the combined stdout and stderr must match. Empty output fails any
#             non-empty pattern. Without a pattern, only the exit code is checked.
# A step fails when its exit code is not 0, when it times out, when it cannot start, when
# odin reports that no tests ran, or when -Pattern does not match.
function Invoke-Step {
    param(
        [string]$Name,
        [int]$Seconds,
        [string]$FilePath,
        [string[]]$Arguments = @(),
        [string]$WorkingDirectory,
        [string]$Pattern = ''
    )
    $safe = $Name -replace '[^A-Za-z0-9_.-]', '_'
    $stem = Join-Path $script:LogDir $safe
    Write-Host "==> $Name (timeout ${Seconds}s)"
    $r = Invoke-Bounded -FilePath $FilePath -Arguments $Arguments -WorkingDirectory $WorkingDirectory `
        -TimeoutSec $Seconds -Stem $stem
    $text = $r.Out + $r.Err

    $reason = Get-RunProblem $r
    if ($reason -eq '' -and $text -match $script:NoTestsPattern) {
        $reason = 'no @(test) procedures ran: the test set is missing or empty'
    }
    if ($reason -eq '' -and $Pattern -ne '') {
        if ([string]::IsNullOrWhiteSpace($text)) {
            $reason = 'no output, but the step must print a matching line'
        } elseif ($text -notmatch $Pattern) {
            $reason = "output does not match /$Pattern/"
        }
    }
    if ($reason -eq '') {
        Add-Result "PASS  $Name"
        return $true
    }
    $script:Failures++
    Add-Result "FAIL  $Name ($reason)"
    Show-Tail $text
    return $false
}

# Sorted list of every file in the tree, excluding the top-level .git and .tools entries.
function Get-RepoFiles([string]$Root) {
    Get-ChildItem -LiteralPath $Root -Force |
        Where-Object { $_.Name -notin @('.git', '.tools') } |
        ForEach-Object {
            if ($_.PSIsContainer) {
                Get-ChildItem -LiteralPath $_.FullName -Recurse -File -Force
            } else {
                $_
            }
        }
}

function Get-TreeHash([string]$Root) {
    $prefix = $Root.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    $lines = @()
    foreach ($f in @(Get-RepoFiles $Root)) {
        $rel = $f.FullName.Substring($prefix.Length).Replace('\', '/')
        $lines += ('{0} {1}' -f (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash, $rel)
    }
    $text = ($lines | Sort-Object) -join "`n"
    $sha = [Security.Cryptography.SHA256]::Create()
    return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text)))).Replace('-', '')
}

function New-Snapshot([string]$Dest) {
    $prefix = $script:RepoRoot.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    foreach ($f in @(Get-RepoFiles $script:RepoRoot)) {
        $rel = $f.FullName.Substring($prefix.Length)
        $target = Join-Path $Dest $rel
        $dir = Split-Path -Parent $target
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        Copy-Item -LiteralPath $f.FullName -Destination $target -Force
    }
}

# Compiler pin: version must match odin-version.txt, and the root must be the SDK directory
# that holds this compiler and contains core/ and base/.
function Test-CompilerPin([string]$Odin, [string]$Expected) {
    $v = Invoke-Bounded -FilePath $Odin -Arguments @('version') -WorkingDirectory $script:RepoRoot `
        -TimeoutSec 60 -Stem (Join-Path $script:LogDir 'probe-version')
    $problem = Get-RunProblem $v
    if ($problem -ne '') { Stop-Setup "'odin version' failed ($problem)" }
    $raw = $v.Out.Trim()
    if ($raw -eq '') { Stop-Setup "'odin version' printed nothing" }
    # `odin version` prints "<argv0> version <version>"; the version is the last field.
    $actual = ($raw -split '\s+')[-1]
    if ($actual -ne $Expected) {
        Stop-Setup "version mismatch: compiler reports '$actual', odin-version.txt pins '$Expected'"
    }

    $r = Invoke-Bounded -FilePath $Odin -Arguments @('root') -WorkingDirectory $script:RepoRoot `
        -TimeoutSec 60 -Stem (Join-Path $script:LogDir 'probe-root')
    $problem = Get-RunProblem $r
    if ($problem -ne '') { Stop-Setup "'odin root' failed ($problem)" }
    $reported = Get-NormalDir ($r.Out.Trim())
    if ($reported -eq '') { Stop-Setup "'odin root' printed nothing" }
    $expectedRoot = Get-NormalDir (Split-Path -Parent $Odin)
    if (-not [string]::Equals($reported, $expectedRoot, [StringComparison]::OrdinalIgnoreCase)) {
        Stop-Setup "root mismatch: compiler root '$reported' is not '$expectedRoot'"
    }
    foreach ($need in @('core', 'base')) {
        if (-not (Test-Path -LiteralPath (Join-Path $expectedRoot $need) -PathType Container)) {
            Stop-Setup "compiler root lacks $need/: $expectedRoot"
        }
    }

    Write-Host "compiler: $Odin"
    Write-Host "version:  $actual (matches odin-version.txt)"
    Write-Host "root:     $expectedRoot"
}

function Invoke-AllSteps {
    $odin = $script:Odin
    $src = $script:SrcDir
    $out = $script:OutDir

    # Root package: check and object build.
    [void](Invoke-Step -Name 'check .' -Seconds $script:T_CHECK -FilePath $odin `
        -Arguments @('check', '.', '-no-entry-point', "-target:$($script:Target)") -WorkingDirectory $src)
    [void](Invoke-Step -Name 'build object' -Seconds $script:T_BUILD -FilePath $odin `
        -Arguments @('build', '.', '-build-mode:obj', '-no-entry-point', "-target:$($script:Target)",
            "-out:$(Join-Path $out 'weave.obj')") -WorkingDirectory $src)
    # Object naming is the compiler's: expect weave*.obj (or .o) files next to -out.
    $objects = @(Get-ChildItem -LiteralPath $out -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like 'weave*' -and ($_.Extension -eq '.obj' -or $_.Extension -eq '.o') })
    if ($objects.Count -eq 0) {
        $script:Failures++
        Add-Result "FAIL  build object output (no weave*.obj in $out)"
    } else {
        Add-Result "PASS  build object output ($($objects.Count) file(s))"
    }

    # Root tests: the package has @(test) procedures, so zero tests is a failure.
    $testDebug = Join-Path $out 'test_debug.exe'
    $testSpeed = Join-Path $out 'test_speed.exe'
    [void](Invoke-Step -Name 'test debug' -Seconds $script:T_TEST_DEBUG -FilePath $odin `
        -Arguments @('test', '.', '-debug', "-target:$($script:Target)", "-out:$testDebug") `
        -WorkingDirectory $src -Pattern $script:TestPattern)
    [void](Invoke-Step -Name 'test speed' -Seconds $script:T_TEST_SPEED -FilePath $odin `
        -Arguments @('test', '.', '-o:speed', "-target:$($script:Target)", "-out:$testSpeed") `
        -WorkingDirectory $src -Pattern $script:TestPattern)

    foreach ($pkg in @('containerfs', 'archivefs')) {
        if (-not (Test-Path -LiteralPath (Join-Path $src $pkg) -PathType Container)) {
            Stop-Setup "required test package missing: $pkg"
        }
        $debugExe = Join-Path $out "${pkg}_debug.exe"
        $speedExe = Join-Path $out "${pkg}_speed.exe"
        [void](Invoke-Step -Name "$pkg debug" -Seconds $script:T_TEST_DEBUG -FilePath $odin `
            -Arguments @('test', $pkg, '-debug', "-target:$($script:Target)", "-out:$debugExe") `
            -WorkingDirectory $src -Pattern $script:TestPattern)
        [void](Invoke-Step -Name "$pkg speed" -Seconds $script:T_TEST_SPEED -FilePath $odin `
            -Arguments @('test', $pkg, '-o:speed', "-target:$($script:Target)", "-out:$speedExe") `
            -WorkingDirectory $src -Pattern $script:TestPattern)
    }

    # External consumer packages. A missing directory is a setup error.
    foreach ($pkg in @('consumer', 'host_loop')) {
        $pkgDir = Join-Path $src "tests\$pkg"
        if (-not (Test-Path -LiteralPath $pkgDir -PathType Container)) {
            Stop-Setup "required external test package missing: tests/$pkg"
        }
        $debugExe = Join-Path $out "consumer_${pkg}_debug.exe"
        $speedExe = Join-Path $out "consumer_${pkg}_speed.exe"
        [void](Invoke-Step -Name "consumer $pkg debug" -Seconds $script:T_TEST_DEBUG -FilePath $odin `
            -Arguments @('test', "tests/$pkg", '-debug', "-target:$($script:Target)", "-out:$debugExe") `
            -WorkingDirectory $src -Pattern $script:TestPattern)
        [void](Invoke-Step -Name "consumer $pkg speed" -Seconds $script:T_TEST_SPEED -FilePath $odin `
            -Arguments @('test', "tests/$pkg", '-o:speed', "-target:$($script:Target)", "-out:$speedExe") `
            -WorkingDirectory $src -Pattern $script:TestPattern)
    }

    # Standalone Windows port: overlapped file read through an IOCP. It reads
    # ports/windows/roundtrip/payload.bin relative to the working directory, so it runs from
    # the snapshot root. A missing fixture is a setup error.
    $fixture = Join-Path $src 'ports\windows\roundtrip\payload.bin'
    if (-not (Test-Path -LiteralPath $fixture -PathType Leaf)) {
        Stop-Setup 'required fixture missing: ports/windows/roundtrip/payload.bin'
    }
    $portExe = Join-Path $out 'ports_windows_roundtrip.exe'
    $built = Invoke-Step -Name 'ports windows roundtrip build' -Seconds $script:T_BUILD -FilePath $odin `
        -Arguments @('build', 'ports/windows', "-target:$($script:Target)", "-out:$portExe") `
        -WorkingDirectory $src
    if ($built) {
        [void](Invoke-Step -Name 'ports windows roundtrip run' -Seconds $script:T_EXAMPLE_RUN `
            -FilePath $portExe -WorkingDirectory $src `
            -Pattern 'windows IOCP overlapped read roundtrip: ok')
    }

    # Examples: check and build, then run. Each runs from the snapshot root.
    if ($env:WEAVE_SKIP_EXAMPLES -eq '1') {
        Add-Result 'SKIP  examples (WEAVE_SKIP_EXAMPLES=1)'
        return
    }
    foreach ($name in $script:Examples) {
        $dir = Join-Path $src "examples\$name"
        if (-not (Test-Path -LiteralPath (Join-Path $dir 'main.odin') -PathType Leaf)) {
            $script:Failures++
            Add-Result "FAIL  example $name (examples\$name\main.odin missing)"
            continue
        }
        # Each example must print something; examples with a known line are matched on it.
        $pattern = '\S'
        if ($script:ExamplePatterns.ContainsKey($name)) { $pattern = $script:ExamplePatterns[$name] }
        $exe = Join-Path $out "example_$name.exe"
        [void](Invoke-Step -Name "example check $name" -Seconds $script:T_EXAMPLE -FilePath $odin `
            -Arguments @('check', '.', "-target:$($script:Target)") -WorkingDirectory $dir)
        $built = Invoke-Step -Name "example build $name" -Seconds $script:T_EXAMPLE -FilePath $odin `
            -Arguments @('build', '.', "-target:$($script:Target)", "-out:$exe") -WorkingDirectory $dir
        if (-not $built) { continue }

        [void](Invoke-Step -Name "example run $name" -Seconds $script:T_EXAMPLE_RUN -FilePath $exe `
            -WorkingDirectory $src -Pattern $pattern)
        if ($name -eq 'service') {
            # Optional worker-count argument must keep working.
            [void](Invoke-Step -Name 'example run service 2 workers' -Seconds $script:T_EXAMPLE_RUN `
                -FilePath $exe -Arguments @('2') -WorkingDirectory $src -Pattern $pattern)
        }
    }
}

function Remove-WorkDir {
    if ($script:WorkDir -and (Test-Path -LiteralPath $script:WorkDir)) {
        Remove-Item -LiteralPath $script:WorkDir -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $script:WorkDir) {
            Write-Host "warning: could not remove $($script:WorkDir)" -ForegroundColor Yellow
        }
    }
}

function Write-Summary {
    Write-Host ''
    Write-Host '---- summary ----'
    foreach ($line in $script:Results) { Write-Host $line }
}

function Main {
    Assert-NativeWindowsAmd64

    $script:RepoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
    $script:ToolsDir = Join-Path $script:RepoRoot '.tools'
    $versionFile = Join-Path $script:RepoRoot 'odin-version.txt'
    if (-not (Test-Path -LiteralPath $versionFile -PathType Leaf)) { Stop-Setup "missing $versionFile" }
    $expected = (Get-Content -LiteralPath $versionFile -TotalCount 1).Trim()
    if ($expected -eq '') { Stop-Setup "$versionFile has no version on its first line" }

    $script:Odin = Resolve-Compiler

    $script:WorkDir = Join-Path $script:ToolsDir ('tmp\check-windows.' + [guid]::NewGuid().ToString('N').Substring(0, 12))
    $script:SrcDir = Join-Path $script:WorkDir 'src'
    $script:OutDir = Join-Path $script:WorkDir 'out'
    $script:LogDir = Join-Path $script:WorkDir 'logs'
    $tmpDir = Join-Path $script:WorkDir 'tmp'
    foreach ($d in @($script:SrcDir, $script:OutDir, $script:LogDir, $tmpDir)) {
        New-Item -ItemType Directory -Path $d -Force | Out-Null
    }

    # The compiler writes its odin-* object directories under TEMP/TMP. Point them into the
    # work directory for this process only, and restore them on every exit path.
    $savedTemp = $env:TEMP
    $savedTmp = $env:TMP
    try {
        $env:TEMP = $tmpDir
        $env:TMP = $tmpDir

        Test-CompilerPin $script:Odin $expected

        # Snapshot: the copy must hash exactly like the live tree taken just before it, so
        # the results describe the tree as it was when the run began.
        $liveBefore = Get-TreeHash $script:RepoRoot
        New-Snapshot $script:SrcDir
        $snapshot = Get-TreeHash $script:SrcDir
        if ($snapshot -ne $liveBefore) {
            Stop-Setup 'the live tree changed while the snapshot was copied; rerun the script'
        }
        Write-Host "snapshot: $script:SrcDir ($snapshot)"

        Invoke-AllSteps

        $liveAfter = Get-TreeHash $script:RepoRoot
        Write-Summary
        if ($liveBefore -eq $liveAfter) {
            Write-Host 'live tree: unchanged during run'
        } else {
            Write-Host 'live tree: changed during run; results describe the snapshot above'
        }
        if ($script:Failures -gt 0) {
            Write-Host "RESULT: FAILED ($($script:Failures) step(s))" -ForegroundColor Red
            return 1
        }
        Write-Host 'RESULT: PASSED' -ForegroundColor Green
        return 0
    }
    finally {
        $env:TEMP = $savedTemp
        $env:TMP = $savedTmp
        Remove-WorkDir
    }
}

$script:Target = 'windows_amd64'
$script:Examples = @('hello', 'futures', 'scopes', 'service', 'host_loop', 'process', 'virtual_files', 'nested_pack', 'compressed_pack')
# Examples whose output is checked for a specific line. The others only need non-empty output.
$script:ExamplePatterns = @{
    'process' = 'hello from argv'
}
$script:Results = New-Object System.Collections.ArrayList
$script:Failures = 0
$script:Odin = ''
$script:RepoRoot = ''
$script:ToolsDir = ''
$script:WorkDir = ''
$script:SrcDir = ''
$script:OutDir = ''
$script:LogDir = ''

$code = 1
try {
    Read-Settings
    $code = Main
} catch {
    $message = $_.Exception.Message
    if ($message.StartsWith($script:SetupPrefix)) {
        Write-Host ('setup error: ' + $message.Substring($script:SetupPrefix.Length)) -ForegroundColor Red
        $code = 2
    } else {
        Write-Host "error: $message" -ForegroundColor Red
        if ($script:Results.Count -gt 0) { Write-Summary }
        $code = 1
    }
}
exit $code
