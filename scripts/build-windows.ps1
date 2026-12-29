[CmdletBinding()]
param(
    [string]$Dotnet = 'dotnet',
    [string]$OutputDirectory = '',
    [switch]$Run,
    [string]$Cargo = 'cargo',
    [switch]$LegacyWpf
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'windows-package.ps1')
$repoRoot = Split-Path $PSScriptRoot -Parent
if (!$OutputDirectory) {
    $OutputDirectory = Join-Path $repoRoot 'build/windows/win-x64'
    if ($LegacyWpf) { $OutputDirectory += '-wpf' }
}
$OutputDirectory = Resolve-SurfDirectory $OutputDirectory

function Publish-SurfDotnet([string]$Project, [string]$Destination) {
    $file = Join-Path $repoRoot "windows/$Project/$Project.csproj"
    & $Dotnet restore $file --configfile (Join-Path $repoRoot 'windows/NuGet.Config') -r win-x64 -p:SelfContained=true
    if ($LASTEXITCODE -ne 0) { throw "$Project restore failed." }
    & $Dotnet publish $file -c Release -r win-x64 --self-contained true --no-restore -o $Destination
    if ($LASTEXITCODE -ne 0) { throw "$Project publish failed." }
}

$stage = New-SurfStage $OutputDirectory
try {
    if ($LegacyWpf) {
        Publish-SurfDotnet 'SurfLyrics.Windows' $stage
    } else {
        $manifest = Join-Path $repoRoot 'rust/windows/Cargo.toml'
        $targetDir = Join-Path $repoRoot 'build/windows/cargo'
        if ($env:CARGO_TARGET_DIR) { $targetDir = $env:CARGO_TARGET_DIR }
        $triple = 'x86_64-pc-windows-msvc'
        & $Cargo build --locked --manifest-path $manifest --release --target $triple --target-dir $targetDir --bin surflyrics
        if ($LASTEXITCODE -ne 0) { throw 'Windows Rust build failed.' }
        Copy-Item -LiteralPath (Join-Path $targetDir "$triple/release/surflyrics.exe") -Destination (Join-Path $stage 'SurfLyrics.exe')
    }
    Publish-SurfDotnet 'SurfLyrics.Settings' (Join-Path $stage 'Settings')
    Copy-Item -LiteralPath (Join-Path $repoRoot 'windows/SurfLyrics.Windows/Assets/Fonts/OFL.txt') -Destination (Join-Path $stage 'Pretendard-JP-LICENSE.txt')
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
