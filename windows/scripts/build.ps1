# builds the windows installer natively (what the release workflow runs)
# usage: $env:VERSION = "1.2.3"; ./windows/scripts/build.ps1 [-Arch x64|arm64]
param(
    [ValidateSet("x64", "arm64")]
    [string]$Arch = "x64"
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$Target = if ($Arch -eq "arm64") { "aarch64-pc-windows-msvc" } else { "x86_64-pc-windows-msvc" }
$Version = if ($env:VERSION) { $env:VERSION } else { "0.0.0" }

Push-Location $Root
try {
    bun install --frozen-lockfile
    if ($LASTEXITCODE -ne 0) { throw "bun install failed" }
    # a file, because powershell mangles quotes in json passed to native commands
    $Config = Join-Path ([IO.Path]::GetTempPath()) "velvet-version.json"
    @{ version = $Version } | ConvertTo-Json | Set-Content -Encoding ascii $Config
    bun tauri build --target $Target --bundles nsis --config $Config
    if ($LASTEXITCODE -ne 0) { throw "tauri build failed" }

    $OutDir = Join-Path $Root "build"
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    $Installer = Join-Path $OutDir "Velvet-Setup-$Arch.exe"
    Copy-Item -Force "src-tauri\target\$Target\release\bundle\nsis\Velvet_${Version}_$Arch-setup.exe" $Installer
    Write-Host "built $Installer"
} finally {
    Pop-Location
}
