# Build-PhotoDemon.ps1 v1.0.0
# Download and run the pinned twinBASIC Community IDE on GitHub's Windows
# runner, then verify and package the executable with the checked-out App tree.
# The build and the launch use separate temporary directories.

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if (-not $IsWindows -or [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'X64' -or
    $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'Run this script on a standard GitHub-hosted Windows x64 Actions runner.'
}

$version = '1062'
$releaseTag = "beta-x-$version"
$compilerSha256 = '10c9038aec65f357cf6eb44d022a330a18be4a742def5c86b3d5266899c8d465'
$harnessCommit = '0c98fbfd6514222a537dc6d6b7ae07a5225ec4b8'

$work = Join-Path $env:RUNNER_TEMP "photodemon-$env:GITHUB_RUN_ID-$env:GITHUB_RUN_ATTEMPT"
$logDir = Join-Path $env:RUNNER_TEMP 'photodemon-logs'
$debugPort = 19227
$webviewArgsKey = 'HKLM:/Software/Policies/Microsoft/Edge/WebView2/AdditionalBrowserArguments'
$webviewArgsName = 'twinBASIC.exe'
$appliedWebviewArgs = $false
New-Item -ItemType Directory -Path $work, $logDir | Out-Null
Start-Transcript -Path (Join-Path $logDir 'runner.log') | Out-Null
try {
    $repo = $env:GITHUB_WORKSPACE
    $commit = git -C $repo rev-parse --verify HEAD
    if ($LASTEXITCODE -ne 0 -or $commit -ne $env:GITHUB_SHA) {
        throw "Expected checkout $env:GITHUB_SHA, got $commit."
    }
    $changed = git -C $repo status --porcelain --untracked-files=all
    if ($LASTEXITCODE -ne 0 -or $changed) { throw 'The source checkout must be clean.' }
    Write-Host "Source $env:GITHUB_REPOSITORY@$commit"
    Write-Host "twinBASIC Community Edition BETA $version"
    "Source commit: $commit" >> $env:GITHUB_STEP_SUMMARY
    "Compiler: twinBASIC Community Edition BETA $version" >> $env:GITHUB_STEP_SUMMARY

    $download = Join-Path $work 'twinBASIC.zip'
    $url = "https://github.com/twinbasic/twinbasic/releases/download/$releaseTag/twinBASIC_IDE_BETA_$version.zip"
    Invoke-WebRequest -Uri $url -OutFile $download
    if ((Get-FileHash -LiteralPath $download -Algorithm SHA256).Hash -ne $compilerSha256) {
        throw 'twinBASIC download SHA-256 does not match the pinned release.'
    }
    $compiler = Join-Path $work 'twinBASIC'
    Expand-Archive -LiteralPath $download -DestinationPath $compiler
    $ide = Join-Path $compiler 'twinBASIC.exe'
    if (-not (Test-Path -LiteralPath $ide -PathType Leaf)) { throw 'Release ZIP is missing twinBASIC.exe.' }

    # Microsoft Edge and its WebView2 runtime register separately. The
    # twinBASIC IDE needs the Evergreen WebView2 runtime on the build host.
    $runtimeId = '{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    $runtimeKeys = @(
        "HKLM:/SOFTWARE/WOW6432Node/Microsoft/EdgeUpdate/Clients/$runtimeId"
        "HKLM:/SOFTWARE/Microsoft/EdgeUpdate/Clients/$runtimeId"
        "HKCU:/SOFTWARE/Microsoft/EdgeUpdate/Clients/$runtimeId"
    )
    $webview = Get-ItemPropertyValue -Path $runtimeKeys -Name pv -ErrorAction SilentlyContinue |
        Where-Object { $_ -and $_ -ne '0.0.0.0' } | Select-Object -First 1
    if (-not $webview) {
        $installer = Join-Path $work 'MicrosoftEdgeWebView2RuntimeInstallerX64.exe'
        Invoke-WebRequest -Uri 'https://go.microsoft.com/fwlink/?LinkId=2124701' -OutFile $installer
        $signature = Get-AuthenticodeSignature -LiteralPath $installer
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'Microsoft Corporation') {
            throw 'Microsoft WebView2 installer signature could not be verified.'
        }
        $installation = Start-Process -FilePath $installer -ArgumentList '/silent', '/install' -PassThru
        if (-not $installation.WaitForExit(180000)) {
            $installation.Kill($true)
            throw 'WebView2 installation timed out.'
        }
        if ($installation.ExitCode -ne 0) { throw "WebView2 installation failed (exit $($installation.ExitCode))." }
        $webview = Get-ItemPropertyValue -Path $runtimeKeys -Name pv -ErrorAction SilentlyContinue |
            Where-Object { $_ -and $_ -ne '0.0.0.0' } | Select-Object -First 1
        if (-not $webview) { throw 'WebView2 is still unregistered after installation.' }
    }
    Write-Host "Build host WebView2 Evergreen runtime $webview"

    $harness = Join-Path $work 'harness'
    git init --quiet $harness
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize the harness checkout.' }
    git -C $harness fetch --quiet --depth 1 https://github.com/twinbasic/documentation.git $harnessCommit
    if ($LASTEXITCODE -ne 0) { throw 'Could not fetch the pinned twinBASIC documentation harness.' }
    git -C $harness checkout --quiet --detach $harnessCommit
    if ($LASTEXITCODE -ne 0) { throw 'Could not check out the pinned twinBASIC documentation harness.' }

    # WebView2 returned ERROR_INVALID_WINDOW_HANDLE on the harness's private
    # desktop on windows-2025. Use the runner user's desktop for both IDE runs.
    $env:TB_BROKER = 'off'
    $env:TBBUILD_SHOW = '1'
    $env:PD_BUILD_LOGS = $logDir
    $env:PD_WEBVIEW2_DEBUG_PORT = "$debugPort"

    # WebView2 150+ ignores environment-supplied browser flags for elevated
    # applications. Configure the supported per-app machine policy for this
    # ephemeral runner and restore the previous value after the IDEs exit.
    # https://github.com/MicrosoftEdge/WebView2Feedback/issues/5640#issuecomment-4923662109
    $previousWebviewArgs = Get-ItemPropertyValue -Path $webviewArgsKey -Name $webviewArgsName -ErrorAction SilentlyContinue
    if (-not (Test-Path -LiteralPath $webviewArgsKey)) {
        New-Item -Path $webviewArgsKey -Force | Out-Null
    }
    New-ItemProperty -LiteralPath $webviewArgsKey -Name $webviewArgsName -PropertyType String `
        -Value "--remote-debugging-port=$debugPort" -Force | Out-Null
    $appliedWebviewArgs = $true

    $importLog = Join-Path $logDir 'import.txt'
    node (Join-Path $PSScriptRoot 'import-photodemon.mjs') $repo $work $ide $harness > $importLog 2>&1
    $importExit = $LASTEXITCODE
    Get-Content -LiteralPath $importLog
    if ($importExit -ne 0) { throw "PhotoDemon.vbp import failed (exit $importExit). See the import logs." }

    $reportPath = Join-Path $logDir 'compiler.json'
    $compilerStderr = Join-Path $logDir 'compiler.stderr.log'
    node (Join-Path $harness 'scripts/tbbuild.mjs') (Join-Path $work 'PhotoDemon.twinproj') `
        --ide $ide --port $debugPort --arch win32 --build --compile-timeout 240 --build-timeout 240 --json > $reportPath 2> $compilerStderr
    $buildExit = $LASTEXITCODE
    Get-Content -LiteralPath $compilerStderr
    if ($buildExit -ne 0) {
        Get-Content -LiteralPath $reportPath -TotalCount 100
        throw "twinBASIC compilation or linking failed (exit $buildExit). See compiler.json and compiler.stderr.log."
    }

    $report = Get-Content -LiteralPath $reportPath -Raw | ConvertFrom-Json
    if ($report.arch -ne 'win32' -or $null -eq $report.errors -or $report.errors -ne 0 -or
        -not $report.built -or -not (Test-Path -LiteralPath $report.built -PathType Leaf)) {
        throw 'twinBASIC did not report a successful Win32 build with an executable.'
    }
    $executable = Get-Item -LiteralPath $report.built
    if ($executable.LastWriteTimeUtc -lt (Get-Item -LiteralPath $work).CreationTimeUtc.AddSeconds(-2)) {
        throw 'The compiler reported an executable older than this job.'
    }

    # Validate IMAGE_FILE_MACHINE_I386, PE32, the executable bit, and the absence of a CLR header.
    $reader = [IO.BinaryReader]::new($executable.OpenRead())
    try {
        if ($reader.BaseStream.Length -lt 64 -or $reader.ReadUInt16() -ne 0x5a4d) { throw 'Missing MZ header.' }
        $reader.BaseStream.Position = 0x3c
        $pe = $reader.ReadInt32()
        if ($pe -lt 64 -or $pe -gt $reader.BaseStream.Length - 26) { throw 'Invalid PE offset.' }
        $reader.BaseStream.Position = $pe
        if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne 0x014c) { throw 'Expected an x86 PE file.' }
        $reader.BaseStream.Position = $pe + 20
        $optionalSize = $reader.ReadUInt16()
        $flags = $reader.ReadUInt16()
        if (($flags -band 0x2002) -ne 0x0002 -or $reader.ReadUInt16() -ne 0x010b) {
            throw 'Expected a native Win32 PE32 executable.'
        }
        if ($optionalSize -lt 96 -or $reader.BaseStream.Length -lt ($pe + 24 + $optionalSize)) {
            throw 'Invalid PE optional header size.'
        }
        $reader.BaseStream.Position = $pe + 24 + 92
        if ($reader.ReadUInt32() -gt 14) {
            if ($optionalSize -lt (96 + 15 * 8)) { throw 'Truncated PE data directories.' }
            $reader.BaseStream.Position = $pe + 24 + 96 + 14 * 8
            if ($reader.ReadUInt64() -ne 0) { throw 'The executable has a CLR header.' }
        }
    } finally {
        $reader.Dispose()
    }
    $exeHash = (Get-FileHash -LiteralPath $executable.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    "Compilation: passed (PE32 x86, SHA-256 $exeHash)" >> $env:GITHUB_STEP_SUMMARY

    # Archive from HEAD so the plug-ins and accompanying files match the same
    # source commit even if the build created files in its working directory.
    $runtimeZip = Join-Path $work 'runtime.zip'
    $layout = Join-Path $work 'portable'
    git -C $repo archive --format=zip "--output=$runtimeZip" $commit -- App AUTHORS.md INSTALL.md LICENSE.md README.md 'Donate to PhotoDemon.url'
    if ($LASTEXITCODE -ne 0) { throw 'Could not stage portable app files from the source commit.' }
    Expand-Archive -LiteralPath $runtimeZip -DestinationPath $layout
    Copy-Item -LiteralPath $executable.FullName -Destination (Join-Path $layout 'PhotoDemon.exe')

    $provenance = [ordered]@{
        repository = $env:GITHUB_REPOSITORY
        source_commit = $commit
        run_url = "$env:GITHUB_SERVER_URL/$env:GITHUB_REPOSITORY/actions/runs/$env:GITHUB_RUN_ID"
        run_attempt = $env:GITHUB_RUN_ATTEMPT
        compiler = "twinBASIC Community Edition BETA $version"
        compiler_release = $url
        compiler_sha256 = $compilerSha256
        architecture = 'win32 (PE32/I386)'
        exe_sha256 = $exeHash
    }
    $provenance | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $layout 'Build-info.json')

    $zip = Join-Path $work "PhotoDemon-win32-$($commit.Substring(0, 12)).zip"
    [IO.Compression.ZipFile]::CreateFromDirectory($layout, $zip)

    # Launch an extraction of the ZIP so the check also covers the portable
    # layout. Test for PhotoDemon's versioned main window and continued life.
    $smokeDir = Join-Path $work 'launch-test'
    Expand-Archive -LiteralPath $zip -DestinationPath $smokeDir
    if (-not (Get-ChildItem -LiteralPath (Join-Path $smokeDir 'App/PhotoDemon/Plugins') -Filter '*.dll' -File)) {
        throw 'The portable ZIP contains no App/PhotoDemon/Plugins DLLs.'
    }
    foreach ($required in 'PDHelper_win32.dll', 'libzstd.dll', 'exiftool.exe') {
        if (-not (Test-Path -LiteralPath (Join-Path $smokeDir "App/PhotoDemon/Plugins/$required") -PathType Leaf)) {
            throw "Required portable plug-in missing from ZIP: $required"
        }
    }
    $smokeExe = Join-Path $smokeDir 'PhotoDemon.exe'
    if ((Get-FileHash -LiteralPath $smokeExe -Algorithm SHA256).Hash -ne $exeHash) {
        throw 'The packaged executable differs from the verified compiler output.'
    }
    "package=$zip" >> $env:GITHUB_OUTPUT
    try {
        $app = Start-Process -FilePath $smokeExe -WorkingDirectory $smokeDir -PassThru
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $windowSince = $null
        while ($timer.Elapsed.TotalSeconds -lt 45) {
            $app.Refresh()
            if ($app.HasExited) { throw "PhotoDemon exited with code $($app.ExitCode) during startup." }
            if ($app.MainWindowHandle -ne 0 -and $app.MainWindowTitle -match '^PhotoDemon\s+\d' -and $app.Responding) {
                if ($null -eq $windowSince) { $windowSince = $timer.Elapsed }
                if (($timer.Elapsed - $windowSince).TotalSeconds -ge 5) { break }
            } else {
                $windowSince = $null
            }
            Start-Sleep -Seconds 1
        }
        if ($timer.Elapsed.TotalSeconds -ge 45) {
            throw "No responsive PhotoDemon main window appeared within 45 seconds. Last title: '$($app.MainWindowTitle)'"
        }
        Write-Host "Launched packaged executable. Window: $($app.MainWindowTitle)"
        'Hosted Windows launch: passed' >> $env:GITHUB_STEP_SUMMARY
    } catch {
        $launchFailure = $_
        'Hosted Windows launch: failed. The verified build ZIP is available for diagnosis.' >> $env:GITHUB_STEP_SUMMARY
        $debugDir = Join-Path $smokeDir 'Data/Debug'
        if (Test-Path -LiteralPath $debugDir -PathType Container) {
            Get-ChildItem -LiteralPath $debugDir -Filter '*.log' -File |
                Copy-Item -Destination $logDir
        }
        if ($app -and -not $app.HasExited) {
            # Use the same Windows desktop helper as the compiler harness,
            # restricted to the process launched from this run's portable ZIP.
            $probe = @'
import { writeFileSync } from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
const [harness, pid, logs] = process.argv.slice(2);
const helper = pathToFileURL(path.join(harness, 'scripts/lib/tb-ide.mjs'));
const { captureWindow, desktopWindows } = await import(helper);
const windows = (await desktopWindows('Default', { children: true })).filter((window) => window.pid === Number(pid));
writeFileSync(path.join(logs, 'launch-windows.json'), JSON.stringify(windows, null, 2));
for (const window of windows.filter((entry) => entry.depth === 0 && entry.visible).slice(0, 4)) {
  await captureWindow('Default', window.hwnd, path.join(logs, `launch-${window.hwnd}.png`)).catch(console.error);
}
'@
            $probe | node --input-type=module - $harness "$($app.Id)" $logDir
        }
        throw $launchFailure
    } finally {
        if ($app -and -not $app.HasExited) {
            taskkill /PID $app.Id /T /F | Out-Null
        }
        if ($app) { $app.Dispose() }
    }
} finally {
    if ($appliedWebviewArgs) {
        if ($null -eq $previousWebviewArgs) {
            Remove-ItemProperty -LiteralPath $webviewArgsKey -Name $webviewArgsName
        } else {
            Set-ItemProperty -LiteralPath $webviewArgsKey -Name $webviewArgsName -Value $previousWebviewArgs
        }
    }
    'Windows 8.1: not tested' >> $env:GITHUB_STEP_SUMMARY
    Stop-Transcript | Out-Null
}
