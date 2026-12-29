[CmdletBinding()]
param(
    [string]$Dotnet = 'dotnet',
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'Programs/SurfLyrics'),
    [switch]$NoLaunch,
    [switch]$SkipStartupUpdate,
    [string]$Cargo = 'cargo'
)
$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') { throw 'Run this installer on Windows.' }
. (Join-Path $PSScriptRoot 'windows-package.ps1')
. (Join-Path $PSScriptRoot 'windows-registration.ps1')
$InstallDir = Resolve-SurfDirectory $InstallDir
$repoRoot = Split-Path $PSScriptRoot -Parent
$manifest = Join-Path $repoRoot 'rust/windows/Cargo.toml'
$version = [regex]::Match([IO.File]::ReadAllText($manifest), '(?m)^version\s*=\s*"([^"]+)"').Groups[1].Value
if (!$version) { throw 'Missing Windows package version.' }

$incoming = New-SurfStage $InstallDir
try {
    & (Join-Path $PSScriptRoot 'build-windows.ps1') -Dotnet $Dotnet -Cargo $Cargo -OutputDirectory $incoming
    foreach ($script in 'windows-package.ps1','windows-registration.ps1','Uninstall-SurfLyrics.ps1') {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $script) -Destination $incoming
    }
    Write-SurfManifest $incoming 'Install'
    $state = Get-SurfRegistration $InstallDir $version
    $managed = [IO.File]::Exists((Join-Path $InstallDir '.surflyrics-package'))
    $legacy = $state.Previous.Count -gt 0 -and !$managed
    $firstInstall = !$state.Previous.Count -and !$managed
    Invoke-SurfSwap -Destination $InstallDir -Incoming $incoming -Kind Install -Legacy:$legacy -Register {
        Update-SurfRegistration $state -AddStartup:($firstInstall -and !$SkipStartupUpdate)
    }
} finally {
    if ([IO.Directory]::Exists($incoming)) { [IO.Directory]::Delete($incoming, $true) }
}
Write-Output "Installed SurfLyrics to $InstallDir"
if (!$NoLaunch) { Start-Process -FilePath $state.Exe }
