[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') { throw 'Run this uninstaller on Windows.' }
. (Join-Path $PSScriptRoot 'windows-package.ps1')
. (Join-Path $PSScriptRoot 'windows-registration.ps1')
$install = Resolve-SurfDirectory $PSScriptRoot
$state = Get-SurfRegistration $install ''
if (!$state.Previous.Count) { throw 'The SurfLyrics registration does not identify this installation.' }

# Release a working-directory handle to the app before moving it.
$parent = [IO.Directory]::GetParent($install).FullName
Set-Location -LiteralPath $parent
[Environment]::CurrentDirectory = $parent
Invoke-SurfSwap -Destination $install -Kind Install -Register {
    Update-SurfRegistration $state -Remove
}
Write-Output 'SurfLyrics removed. Personal settings have been preserved.'
