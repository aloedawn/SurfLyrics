[CmdletBinding()]
param(
    [string]$Dotnet = 'dotnet',
    [string]$OutputDirectory = '',
    [switch]$Run,
    [string]$Cargo = 'cargo'
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'windows-package.ps1')
$repoRoot = Split-Path $PSScriptRoot -Parent
if (!$OutputDirectory) {
    $OutputDirectory = Join-Path $repoRoot 'build/windows/win-x64'
}
$OutputDirectory = Resolve-SurfDirectory $OutputDirectory

$stage = New-SurfStage $OutputDirectory
try {
    $manifest = Join-Path $repoRoot 'rust/windows/Cargo.toml'
    $targetDir = Join-Path $repoRoot 'build/windows/cargo'
    if ($env:CARGO_TARGET_DIR) { $targetDir = $env:CARGO_TARGET_DIR }
    $triple = 'x86_64-pc-windows-msvc'
    & $Cargo build --locked --manifest-path $manifest --release --target $triple --target-dir $targetDir --bin surflyrics
    if ($LASTEXITCODE -ne 0) { throw 'Windows Rust build failed.' }
    Copy-Item -LiteralPath (Join-Path $targetDir "$triple/release/surflyrics.exe") -Destination (Join-Path $stage 'SurfLyrics.exe')

    $settings = Join-Path $repoRoot 'windows/SurfLyrics.Settings/SurfLyrics.Settings.csproj'
    & $Dotnet restore $settings --configfile (Join-Path $repoRoot 'windows/NuGet.Config') -r win-x64 -p:SelfContained=true
    if ($LASTEXITCODE -ne 0) { throw 'WinUI settings restore failed.' }
    & $Dotnet publish $settings -c Release -r win-x64 --self-contained true --no-restore -o (Join-Path $stage 'Settings')
    if ($LASTEXITCODE -ne 0) { throw 'WinUI settings publish failed.' }

    Copy-Item -LiteralPath (Join-Path $repoRoot 'windows/Assets/Fonts/OFL.txt') -Destination (Join-Path $stage 'Pretendard-JP-LICENSE.txt')
    Copy-Item -LiteralPath (Join-Path $repoRoot 'LICENSE') -Destination (Join-Path $stage 'LICENSE.txt')
    foreach ($doc in 'WINDOWS.md','WINDOWS_ANIMATION.md') {
        Copy-Item -LiteralPath (Join-Path $repoRoot "docs/$doc") -Destination $stage
    }
    Write-SurfManifest $stage 'Build'
    Invoke-SurfSwap -Destination $OutputDirectory -Incoming $stage -Kind Build
} finally {
    if ([IO.Directory]::Exists($stage)) { [IO.Directory]::Delete($stage, $true) }
}
$exe = Join-Path $OutputDirectory 'SurfLyrics.exe'
Get-FileHash -LiteralPath $exe -Algorithm SHA256
if ($Run) { Start-Process -FilePath $exe }
