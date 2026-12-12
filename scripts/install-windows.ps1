[CmdletBinding()]
param(
    [string]$Dotnet = 'dotnet',
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'Programs\SurfLyrics'),
    [switch]$NoLaunch,
    [switch]$SkipStartupUpdate
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
$stageDir = Join-Path $repoRoot 'build/windows/win-x64'
$InstallDir = [System.IO.Path]::GetFullPath($InstallDir)
$exePath = Join-Path $InstallDir 'SurfLyrics.exe'
$shortcutPath = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\SurfLyrics.lnk'
$runRegPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$uninstallRegPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\SurfLyrics'

& (Join-Path $PSScriptRoot 'build-windows.ps1') -Dotnet $Dotnet -OutputDirectory $stageDir
if ($LASTEXITCODE -ne 0) { throw 'Windows build failed.' }

$running = Get-Process -Name 'SurfLyrics', 'SurfLyrics.Settings' -ErrorAction SilentlyContinue
if ($running) {
    $running | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 700
}

if (Test-Path -LiteralPath $InstallDir) {
    Get-ChildItem -LiteralPath $InstallDir -Force | Remove-Item -Recurse -Force
} else {
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
}

Copy-Item -Path (Join-Path $stageDir '*') -Destination $InstallDir -Recurse -Force

$uninstallScript = Join-Path $InstallDir 'Uninstall-SurfLyrics.ps1'
$uninstallContent = @"
`$ErrorActionPreference = 'SilentlyContinue'
Get-Process -Name 'SurfLyrics', 'SurfLyrics.Settings' | Stop-Process -Force
Start-Sleep -Milliseconds 600
Remove-Item -LiteralPath '$shortcutPath' -Force
Remove-ItemProperty -Path '$runRegPath' -Name 'SurfLyrics'
Remove-Item -Path '$uninstallRegPath' -Recurse -Force
Start-Process -FilePath 'cmd.exe' -ArgumentList '/c timeout /t 2 /nobreak >nul & rmdir /s /q "$InstallDir"' -WindowStyle Hidden
"@
Set-Content -LiteralPath $uninstallScript -Value $uninstallContent -Encoding UTF8

$shortcutDir = Split-Path $shortcutPath -Parent
if (!(Test-Path -LiteralPath $shortcutDir)) {
    New-Item -ItemType Directory -Path $shortcutDir -Force | Out-Null
}
$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($shortcutPath)
$shortcut.TargetPath = $exePath
$shortcut.WorkingDirectory = $InstallDir
$shortcut.IconLocation = "$exePath,0"
$shortcut.Description = 'SurfLyrics'
$shortcut.Save()

if (-not $SkipStartupUpdate) {
    if (!(Test-Path -LiteralPath $runRegPath)) {
        New-Item -Path $runRegPath -Force | Out-Null
    }
    Set-ItemProperty -Path $runRegPath -Name 'SurfLyrics' -Value "`"$exePath`" --minimized"
}

New-Item -Path $uninstallRegPath -Force | Out-Null
Set-ItemProperty -Path $uninstallRegPath -Name 'DisplayName' -Value 'SurfLyrics'
Set-ItemProperty -Path $uninstallRegPath -Name 'Publisher' -Value 'aloedawn'
Set-ItemProperty -Path $uninstallRegPath -Name 'DisplayVersion' -Value '1.2.4'
Set-ItemProperty -Path $uninstallRegPath -Name 'InstallLocation' -Value $InstallDir
Set-ItemProperty -Path $uninstallRegPath -Name 'DisplayIcon' -Value $exePath
Set-ItemProperty -Path $uninstallRegPath -Name 'UninstallString' -Value "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$uninstallScript`""
Set-ItemProperty -Path $uninstallRegPath -Name 'NoModify' -Value 1 -Type DWord
Set-ItemProperty -Path $uninstallRegPath -Name 'NoRepair' -Value 1 -Type DWord

Write-Output "Installed SurfLyrics to $InstallDir"
if (-not $NoLaunch) {
    Start-Process -FilePath $exePath -WorkingDirectory $InstallDir
}
