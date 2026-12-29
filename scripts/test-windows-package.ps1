[CmdletBinding()]
param()
# Offline fixtures only. No process termination, registry mutation or application launch.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'windows-package.ps1')
. (Join-Path $PSScriptRoot 'windows-registration.ps1')

function Expect-Failure([scriptblock]$Action, [string]$Reason) {
    try { & $Action }
    catch {
        if ($_.Exception.Message -notlike "*$Reason*") { throw }
        return
    }
    throw "Expected failure: $Reason"
}
function New-Fixture([string]$Path, [string]$Version) {
    [void][IO.Directory]::CreateDirectory((Join-Path $Path 'Settings'))
    foreach ($file in 'SurfLyrics.exe','Settings/SurfLyrics.Settings.exe','LICENSE.txt','Pretendard-JP-LICENSE.txt','Uninstall-SurfLyrics.ps1') {
        [IO.File]::WriteAllText((Join-Path $Path $file), $Version)
    }
    Write-SurfManifest $Path 'Install'
}
function Assert-Version([string]$Path, [string]$Version) {
    if ([IO.File]::ReadAllText((Join-Path $Path 'SurfLyrics.exe')) -ne $Version) {
        throw "Unexpected version at $Path"
    }
}
function Invoke-FixtureCargo {
    if ($args[0] -ne 'build' -or '--locked' -notin $args -or 'surflyrics' -notin $args) { throw 'Unexpected cargo arguments' }
    $out = Join-Path $args[[array]::IndexOf($args, '--target-dir') + 1] 'x86_64-pc-windows-msvc/release'
    [void][IO.Directory]::CreateDirectory($out)
    [IO.File]::WriteAllText((Join-Path $out 'surflyrics.exe'), 'Rust')
    $global:LASTEXITCODE = 0
}
function Invoke-FixtureDotnet {
    $global:LASTEXITCODE = 0
    if ($args[1] -notlike '*SurfLyrics.Settings.csproj' -or ![IO.File]::Exists($args[1])) {
        throw 'Only the WinUI settings project can be published with dotnet.'
    }
    if ($args[0] -eq 'publish') {
        $out = $args[[array]::IndexOf($args, '-o') + 1]
        [void][IO.Directory]::CreateDirectory($out)
        [IO.File]::WriteAllText((Join-Path $out 'SurfLyrics.Settings.exe'), 'WinUI')
    }
}

$root = Join-Path ([IO.Path]::GetTempPath()) ("SurfLyrics-Test-" + [guid]::NewGuid().ToString('N'))
$oldCargoDir = $env:CARGO_TARGET_DIR
try {
    [void][IO.Directory]::CreateDirectory($root)
    $env:CARGO_TARGET_DIR = Join-Path $root 'cargo'
    $outDir = Join-Path $root 'portable test'
    $build = Join-Path $PSScriptRoot 'build-windows.ps1'
    $stub = @{ Cargo = 'Invoke-FixtureCargo'; Dotnet = 'Invoke-FixtureDotnet'; OutputDirectory = $outDir }
    $null = & $build @stub
    Assert-Version $outDir 'Rust'
    if ([IO.File]::ReadAllText((Join-Path $outDir 'Settings/SurfLyrics.Settings.exe')) -ne 'WinUI') {
        throw 'WinUI settings application missing from package'
    }
    # A subsequent build must safely replace its own package.
    $null = & $build @stub
    Assert-Version $outDir 'Rust'
    Assert-SurfPackage $outDir 'Build'
    Expect-Failure { Assert-SurfPackage $outDir 'Install' } 'Missing uninstaller'

    $targetDir = Join-Path $root 'custom destination'
    $candidate = New-SurfStage $targetDir
    New-Fixture $candidate 'v1'
    Expect-Failure { Resolve-SurfDirectory ([IO.Path]::GetPathRoot($root)) } 'Unsafe package path'
    [void][IO.Directory]::CreateDirectory($targetDir)
    $userFile = Join-Path $targetDir 'personal.txt'
    [IO.File]::WriteAllText($userFile, 'keep')
    Expect-Failure { Invoke-SurfSwap $targetDir $candidate Install } 'unmanaged folder'
    if ([IO.File]::ReadAllText($userFile) -ne 'keep') { throw 'Foreign folder modified' }
    [IO.File]::Delete($userFile)
    Invoke-SurfSwap $targetDir $candidate Install
    Assert-Version $targetDir 'v1'
    $link = Join-Path $targetDir 'other folder'
    $linkType = if ($env:OS -eq 'Windows_NT') { 'Junction' } else { 'SymbolicLink' }
    $null = New-Item -ItemType $linkType -Path $link -Target $outDir
    try {
        Expect-Failure { Invoke-SurfSwap -Destination $targetDir -Kind Install } 'Linked package entry'
        Expect-Failure { Resolve-SurfDirectory (Join-Path $link 'child') } 'Linked package path'
        Assert-Version $outDir 'Rust'
    } finally { [IO.Directory]::Delete($link, $false) }
    [IO.File]::WriteAllText($userFile, 'keep')
    Expect-Failure { Invoke-SurfSwap -Destination $targetDir -Kind Install } 'unrelated files'
    if ([IO.File]::ReadAllText($userFile) -ne 'keep') { throw 'Unmanaged file removed' }
    [IO.File]::Delete($userFile)
    New-Fixture $candidate 'v2'
    [IO.File]::WriteAllText((Join-Path $targetDir 'SurfLyrics.exe'), 'modified')
    Expect-Failure { Invoke-SurfSwap $targetDir $candidate Install } 'unrelated files'
    Assert-Version $targetDir 'modified'
    [IO.File]::WriteAllText((Join-Path $targetDir 'SurfLyrics.exe'), 'v1')
    Expect-Failure { Invoke-SurfSwap $targetDir $candidate Install { throw 'registration failed' } } 'registration failed'
    Assert-Version $targetDir 'v1'
    Assert-Version $candidate 'v2'
    Invoke-SurfSwap $targetDir $candidate Install
    Assert-Version $targetDir 'v2'
    Expect-Failure { Invoke-SurfSwap -Destination $targetDir -Kind Install -Register { throw 'detach failed' } } 'detach failed'
    Assert-Version $targetDir 'v2'
    Invoke-SurfSwap -Destination $targetDir -Kind Install
    if ([IO.Directory]::Exists($targetDir)) { throw 'Removal failed' }

    New-Fixture $targetDir 'legacy'
    [IO.File]::Delete((Join-Path $targetDir '.surflyrics-package'))
    [IO.File]::WriteAllText($userFile, 'keep')
    New-Fixture $candidate 'v3'
    Invoke-SurfSwap $targetDir $candidate Install -Legacy 3>$null
    $preserved = [IO.Directory]::GetDirectories($root, 'custom destination.previous-*')
    if ($preserved.Length -ne 1 -or [IO.File]::ReadAllText((Join-Path $preserved[0] 'personal.txt')) -ne 'keep') {
        throw 'Original legacy directory was not preserved'
    }
    Assert-Version $targetDir 'v3'

    # Replace the two registry writers with process-local fixtures before exercising rollback.
    $stateProbe = @{ Startup = ''; Apps = @{} }
    function Set-SurfUninstallKey($Values) { $stateProbe.Apps = $Values }
    function Set-SurfStartup([string]$Value) { $stateProbe.Startup = $Value }
    $fake = @{ Values = @{ DisplayName = 'new' }; Previous = @{}; Startup = 'on'; HasLink = $true; HasStartup = $false }
    Update-SurfRegistration $fake -AddStartup
    if ($stateProbe.Startup -ne 'on') { throw 'Startup registration failed' }
    $stateProbe.Startup = ''
    $fake.Previous = @{ DisplayName = 'old' }
    Update-SurfRegistration $fake
    if ($stateProbe.Startup) { throw 'Update re-enabled startup' }
    $fake.HasLink = $false
    $fake.Link = Join-Path $root 'fake.lnk'
    $fake.Shell = [pscustomobject]@{}
    $fake.Shell | Add-Member ScriptMethod CreateShortcut { throw 'shortcut failed' }
    Expect-Failure { Update-SurfRegistration $fake -AddStartup } 'shortcut failed'
    if ($stateProbe.Startup -or $stateProbe.Apps.DisplayName -ne 'old') { throw 'Registration rollback failed' }
    Write-Output 'Offline Windows packaging and rollback checks passed.'
} finally {
    $env:CARGO_TARGET_DIR = $oldCargoDir
    if ([IO.Directory]::Exists($root)) { [IO.Directory]::Delete($root, $true) }
}
