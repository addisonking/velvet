param(
    [ValidateSet("x64", "arm64")]
    [string]$Arch = "x64"
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$Target = if ($Arch -eq "arm64") { "aarch64-pc-windows-msvc" } else { "x86_64-pc-windows-msvc" }
$OutDir = Join-Path $Root "build\win-$Arch"

Push-Location $Root
try {
    bun install
    bun run build
} finally {
    Pop-Location
}

Push-Location (Join-Path $Root "src-tauri")
try {
    cargo build --release --target $Target
} finally {
    Pop-Location
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
Copy-Item -Force (Join-Path $Root "src-tauri\target\$Target\release\Velvet.exe") (Join-Path $OutDir "Velvet.exe")
Write-Host "built $OutDir\Velvet.exe"
