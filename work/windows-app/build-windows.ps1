$ErrorActionPreference = "Stop"

# GitHub requires TLS 1.2 on older Windows PowerShell installations.
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# Build a self-contained Windows x64 folder.
# This script intentionally contains ASCII only for compatibility with
# Windows PowerShell 5.1, which may misread UTF-8 files without a BOM.
$AppName = [string]::Concat([char]0x7B51, [char]0x624B)
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Venv = Join-Path $Root ".venv-build"
$Vendor = Join-Path $Root "vendor"
$Dist = Join-Path $Root "dist"
$Output = Join-Path $Root "outputs"
$ClientSource = Get-Content -LiteralPath (Join-Path $Root "codex_glm_windows.py") -Raw -Encoding UTF8
$AppVersion = [regex]::Match($ClientSource, 'APP_VERSION = "([^"]+)"').Groups[1].Value
$AppBuild = [regex]::Match($ClientSource, 'APP_BUILD = (\d+)').Groups[1].Value
if (-not $AppVersion -or -not $AppBuild) { throw "Missing client release version." }
$CodexVersion = "0.154.0"
$CodexPackageUrl = "https://registry.npmmirror.com/@openai/codex/-/codex-$CodexVersion-win32-x64.tgz"
$CodexPackageArchive = Join-Path $Vendor "openai-codex-$CodexVersion-win32-x64.tgz"
$CodexPackageArchiveSha256 = "27eedae55e37ed1da4078b36a6ef9e4ffe8546a60fd6df5ee6408fdd16aff8ea"
$CodexExtractRoot = Join-Path $Vendor "codex-runtime"
$CodexPackage = Join-Path $CodexExtractRoot "package\vendor\x86_64-pc-windows-msvc"
$AppServer = Join-Path $CodexPackage "bin\codex.exe"
$CodeModeHost = Join-Path $CodexPackage "bin\codex-code-mode-host.exe"

function Find-Python {
    $probe = "import sys, struct; ok = sys.platform == 'win32' and (3, 11) <= sys.version_info[:2] < (3, 14) and struct.calcsize('P') == 8; print(sys.executable) if ok else sys.exit(3)"
    $candidates = @(
        @{ Command = "py"; Prefix = @("-3.11") },
        @{ Command = "py"; Prefix = @("-3") },
        @{ Command = "python"; Prefix = @() }
    )
    foreach ($candidate in $candidates) {
        $command = $candidate.Command
        if (-not (Get-Command $command -ErrorAction SilentlyContinue)) { continue }
        $Arguments = @($candidate.Prefix) + @("-c", $probe)
        $PreviousErrorActionPreference = $ErrorActionPreference
        $ErrorActionPreference = "SilentlyContinue"
        try {
            $FoundLines = & $command @Arguments 2>$null
            $ExitCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $PreviousErrorActionPreference
        }
        $Found = ("$($FoundLines | Select-Object -Last 1)").Trim()
        if ($ExitCode -eq 0 -and $Found -and (Test-Path -LiteralPath $Found)) { return $Found }
    }
    throw "Python 3.11, 3.12, or 3.13 x64 was not found. Install Python x64 from python.org with Tcl/Tk enabled, then run this file again."
}

function Invoke-Python {
    param([string]$Executable, [string[]]$Arguments)
    & $Executable @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Python command failed (exit $LASTEXITCODE)." }
}

$Python = Find-Python
if (-not (Test-Path $Venv)) {
    Invoke-Python -Executable $Python -Arguments @("-m", "venv", $Venv)
}
$VenvPython = Join-Path $Venv "Scripts\python.exe"
Invoke-Python -Executable $VenvPython -Arguments @("-c", "import sys, struct, ctypes, tkinter, ssl; assert (3, 11) <= sys.version_info[:2] < (3, 14) and struct.calcsize('P') == 8; print('Build runtime imports OK:', sys.version.split()[0])")
Invoke-Python -Executable $VenvPython -Arguments @("-m", "pip", "install", "--upgrade", "pip")
Invoke-Python -Executable $VenvPython -Arguments @("-m", "pip", "install", "--upgrade", "pyinstaller>=6.11,<7", "Pillow>=10.4,<13", "tkinterdnd2>=0.4.3,<1")

New-Item -ItemType Directory -Force -Path $Vendor, $Output | Out-Null
if (-not (Test-Path $AppServer) -or -not (Test-Path $CodeModeHost)) {
    if (-not (Test-Path $CodexPackageArchive)) {
        Write-Host "Bundled Codex runtime was not found; downloading official npm package..."
        if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
            & curl.exe --fail --location --retry 3 --connect-timeout 20 --output $CodexPackageArchive $CodexPackageUrl
            if ($LASTEXITCODE -ne 0) { throw "Could not download the official Codex runtime." }
        } else {
            Invoke-WebRequest -UseBasicParsing -Uri $CodexPackageUrl -OutFile $CodexPackageArchive
        }
    } else {
        Write-Host "Using bundled official Codex Windows runtime (offline)."
    }
    $ActualCodexHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $CodexPackageArchive).Hash.ToLower()
    if ($ActualCodexHash -ne $CodexPackageArchiveSha256) {
        throw "Codex runtime checksum mismatch. Expected $CodexPackageArchiveSha256, got $ActualCodexHash."
    }
    if (Test-Path $CodexExtractRoot) { Remove-Item -LiteralPath $CodexExtractRoot -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $CodexExtractRoot | Out-Null
    & tar.exe -xzf $CodexPackageArchive -C $CodexExtractRoot
    if ($LASTEXITCODE -ne 0) { throw "Could not extract the official Codex App Server package." }
}
foreach ($RequiredCodexFile in @(
    "bin\codex.exe",
    "bin\codex-code-mode-host.exe",
    "codex-resources\codex-command-runner.exe",
    "codex-resources\codex-windows-sandbox-setup.exe",
    "codex-path\rg.exe",
    "codex-package.json"
)) {
    if (-not (Test-Path (Join-Path $CodexPackage $RequiredCodexFile))) { throw "Incomplete Codex package: $RequiredCodexFile" }
}

foreach ($File in @("codex_glm_windows.py", "windows_launcher.py", "ui_checks.py", "CodexGLM.spec", "README-USER.txt", "LICENSE-CODEX.txt")) {
    if (-not (Test-Path (Join-Path $Root $File))) { throw "$File was not found." }
}

Push-Location $Root
try {
    Invoke-Python -Executable $VenvPython -Arguments @("-m", "unittest", "discover", "-s", "tests", "-v")
    Invoke-Python -Executable $VenvPython -Arguments @("-m", "PyInstaller", "--noconfirm", "--clean", "CodexGLM.spec")
    Copy-Item -LiteralPath (Join-Path $Root "README-USER.txt") -Destination (Join-Path $Dist "$AppName\README-USER.txt")
    Copy-Item -LiteralPath (Join-Path $Root "LICENSE-CODEX.txt") -Destination (Join-Path $Dist "$AppName\LICENSE-CODEX.txt")
} finally {
    Pop-Location
}

# Test a relocated copy without Python or project directories on PATH.
$VerifyDir = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ("CodexGLM-verify-" + [guid]::NewGuid().ToString("N")))
$Report = Join-Path $Output ("runtime-self-test-" + [guid]::NewGuid().ToString("N") + ".json")
try {
    $VerifyApp = Join-Path $VerifyDir.FullName $AppName
    New-Item -ItemType Directory -Force -Path $VerifyApp | Out-Null
    Get-ChildItem -LiteralPath (Join-Path $Dist $AppName) | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination $VerifyApp -Recurse
    }
    $Exe = Join-Path $VerifyApp "$AppName.exe"
    $Runtime = Join-Path $VerifyApp "_internal"
    foreach ($DLL in @("_ctypes.pyd", "_tkinter.pyd")) {
        if (-not (Test-Path (Join-Path $Runtime $DLL))) { throw "Missing packaged dependency: $DLL" }
    }
    $RuntimeDLLs = @(Get-ChildItem -LiteralPath $Runtime -Filter "*.dll" -File)
    if ($RuntimeDLLs.Count -eq 0) { throw "No packaged Python runtime DLLs were found in $Runtime" }
    foreach ($CodexFile in @(
        "bin\codex.exe",
        "bin\codex-code-mode-host.exe",
        "codex-resources\codex-command-runner.exe",
        "codex-resources\codex-windows-sandbox-setup.exe",
        "codex-path\rg.exe",
        "codex-package.json"
    )) {
        if (-not (Test-Path (Join-Path $Runtime $CodexFile))) { throw "Missing packaged Codex file: $CodexFile" }
    }
    $Process = New-Object System.Diagnostics.Process
    $Process.StartInfo.FileName = $Exe
    $Process.StartInfo.Arguments = '--self-test "' + $Report + '"'
    $Process.StartInfo.WorkingDirectory = $VerifyDir.FullName
    $Process.StartInfo.UseShellExecute = $false
    $Process.StartInfo.EnvironmentVariables["PATH"] = "$env:SystemRoot\System32;$env:SystemRoot"
    $Process.StartInfo.EnvironmentVariables.Remove("PYTHONHOME")
    $Process.StartInfo.EnvironmentVariables.Remove("PYTHONPATH")
    try {
        [void]$Process.Start()
        if (-not $Process.WaitForExit(45000)) {
            $Process.Kill()
            $Process.WaitForExit()
            throw "Packaged EXE self-test timed out. Check $Report"
        }
        if (Test-Path $Report) { Get-Content -LiteralPath $Report }
        if ($Process.ExitCode -ne 0 -or -not (Test-Path $Report)) {
            throw "Packaged EXE failed its runtime self-test. Check $Report"
        }
        $Result = Get-Content -LiteralPath $Report -Raw | ConvertFrom-Json
        if ($Result.ok -ne $true -or $Result.frozen -ne $true -or $Result.version -ne $AppVersion -or $Result.build -ne [int]$AppBuild) {
            throw "Invalid EXE self-test report: $Report"
        }
    } finally {
        $Process.Dispose()
    }
} finally {
    Remove-Item -LiteralPath $VerifyDir.FullName -Recurse -Force
}

$Zip = Join-Path $Output "Zhushou-Windows-x64.zip"
Compress-Archive -Path (Join-Path $Dist $AppName) -DestinationPath $Zip -Force
$VersionedZip = Join-Path $Output "Zhushou-Windows-x64-v$AppVersion-build$AppBuild.zip"
Copy-Item -LiteralPath $Zip -Destination $VersionedZip -Force
$Hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $VersionedZip).Hash.ToLower()
Set-Content -LiteralPath "$VersionedZip.sha256" -Encoding ASCII -Value "$Hash  $([IO.Path]::GetFileName($VersionedZip))"
Write-Host "Build complete: $Zip"
Write-Host "Versioned release: $VersionedZip"
Write-Host "Share the dist\$AppName folder or outputs\Zhushou-Windows-x64.zip."
