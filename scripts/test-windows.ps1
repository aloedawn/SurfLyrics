[CmdletBinding()]
param([string]$Dotnet = 'dotnet', [string]$Cargo = 'cargo')
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
& (Join-Path $PSScriptRoot 'test-windows-package.ps1')
foreach ($crate in 'core','windows') {
    & $Cargo test --locked --manifest-path (Join-Path $repoRoot "rust/$crate/Cargo.toml")
    if ($LASTEXITCODE -ne 0) { throw "Rust $crate tests failed." }
}
& node --test (Join-Path $PSScriptRoot 'spotify-client-bridge.test.mjs') (Join-Path $PSScriptRoot 'spotify-now-playing.test.mjs')
if ($LASTEXITCODE -ne 0) { throw 'Spotify bridge checks failed.' }

$config = Join-Path $repoRoot 'windows/NuGet.Config'
$settings = Join-Path $repoRoot 'windows/SurfLyrics.Settings/SurfLyrics.Settings.csproj'
& $Dotnet restore $settings --configfile $config -r win-x64 -p:SelfContained=true
if ($LASTEXITCODE -ne 0) { throw 'WinUI settings dependency restore failed.' }
& $Dotnet build $settings -c Release --no-restore -r win-x64 --self-contained true
if ($LASTEXITCODE -ne 0) { throw 'WinUI settings build failed.' }
