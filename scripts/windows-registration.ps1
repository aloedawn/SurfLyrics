# The installer and uninstaller share one narrowly scoped, per-user registration.
$surfRunKey = 'Software\Microsoft\Windows\CurrentVersion\Run'
$surfAppsKey = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\SurfLyrics'
$surfUser = [Microsoft.Win32.Registry]::CurrentUser

function Get-SurfRegistration([string]$Directory, [string]$Version) {
    $exe = Join-Path $Directory 'SurfLyrics.exe'
    $prefs = Join-Path $Directory 'Settings/SurfLyrics.Settings.exe'
    $running = Get-Process -Name 'SurfLyrics','SurfLyrics.Settings' -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -in @($exe, $prefs) }
    if ($running) { throw 'Exit SurfLyrics from the tray before updating or uninstalling.' }

    $uninstaller = Join-Path $Directory 'Uninstall-SurfLyrics.ps1'
    $entries = @{
        DisplayName = 'SurfLyrics'
        Publisher = 'aloedawn'
        DisplayVersion = $Version
        InstallLocation = $Directory
        DisplayIcon = $exe
        UninstallString = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$uninstaller`""
        NoModify = 1
        NoRepair = 1
    }
    $previous = @{}
    $apps = $surfUser.OpenSubKey($surfAppsKey)
    if ($apps) {
        try {
            if ($apps.SubKeyCount -or $apps.ValueCount -ne $entries.Count) { throw 'Unrecognized uninstall registration.' }
            foreach ($name in $entries.Keys) {
                $expectedKind = if ($entries[$name] -is [int]) { 'DWord' } else { 'String' }
                if ($apps.GetValueKind($name) -ne $expectedKind) { throw "Unexpected registry type: $name" }
                $previous[$name] = $apps.GetValue($name)
                if ($name -ne 'DisplayVersion' -and $previous[$name] -ne $entries[$name]) {
                    throw 'Another installation owns the SurfLyrics registration.'
                }
            }
        } finally { $apps.Dispose() }
    }

    $startup = "`"$exe`" --minimized"
    $run = $surfUser.OpenSubKey($surfRunKey)
    $current = $null
    if ($run) {
        try {
            $current = $run.GetValue('SurfLyrics', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            if ($null -ne $current -and ($current -ne $startup -or $run.GetValueKind('SurfLyrics') -ne 'String')) {
                throw 'Another startup entry owns the SurfLyrics name.'
            }
        } finally { $run.Dispose() }
    }
    $link = Join-Path ([Environment]::GetFolderPath('Programs')) 'SurfLyrics.lnk'
    $shell = New-Object -ComObject WScript.Shell
    $hasLink = [IO.File]::Exists($link)
    if ($hasLink -and (([IO.File]::GetAttributes($link) -band [IO.FileAttributes]::ReparsePoint) -or
        $shell.CreateShortcut($link).TargetPath -ne $exe)) {
        throw 'An unrelated Start menu shortcut uses the SurfLyrics name.'
    }
    return @{
        Exe = $exe; Shell = $shell; Link = $link; HasLink = $hasLink
        Startup = $startup; HasStartup = ($null -ne $current)
        Values = $entries; Previous = $previous
    }
}

function Set-SurfUninstallKey($Values) {
    if (!$Values.Count) {
        $surfUser.DeleteSubKey($surfAppsKey, $false)
        return
    }
    $apps = $surfUser.CreateSubKey($surfAppsKey)
    try {
        foreach ($name in $Values.Keys) { $apps.SetValue($name, $Values[$name]) }
    } finally { $apps.Dispose() }
}

function Set-SurfStartup([string]$Value) {
    $run = $surfUser.CreateSubKey($surfRunKey)
    try {
        if ($Value) { $run.SetValue('SurfLyrics', $Value) }
        else { $run.DeleteValue('SurfLyrics', $false) }
    } finally { $run.Dispose() }
}

function Update-SurfRegistration($State, [switch]$Remove, [switch]$AddStartup) {
    $changeLogin = if ($Remove) { $State.HasStartup } else { $AddStartup -and !$State.HasStartup }
    $changedLogin = $false
    try {
        if ($Remove) { Set-SurfUninstallKey @{} }
        else { Set-SurfUninstallKey $State.Values }
        if ($changeLogin) {
            if ($Remove) { Set-SurfStartup '' }
            else { Set-SurfStartup $State.Startup }
            $changedLogin = $true
        }
        # The shortcut is the last operation, so a failed registry write leaves it intact.
        if ($Remove -and $State.HasLink) {
            [IO.File]::Delete($State.Link)
        } elseif (!$Remove -and !$State.HasLink) {
            $dir = [IO.Path]::GetDirectoryName($State.Link)
            [void][IO.Directory]::CreateDirectory($dir)
            $temp = Join-Path $dir ("SurfLyrics-$([guid]::NewGuid().ToString('N')).lnk")
            try {
                $shortcut = $State.Shell.CreateShortcut($temp)
                $shortcut.TargetPath = $State.Exe
                $shortcut.WorkingDirectory = $State.Values.InstallLocation
                $shortcut.IconLocation = "$($State.Exe),0"
                $shortcut.Description = 'SurfLyrics'
                $shortcut.Save()
                [IO.File]::Move($temp, $State.Link)
            } finally { [IO.File]::Delete($temp) }
        }
    } catch {
        try {
            if ($changedLogin -and $State.HasStartup) { Set-SurfStartup $State.Startup }
            elseif ($changedLogin) { Set-SurfStartup '' }
        } finally { Set-SurfUninstallKey $State.Previous }
        throw
    }
}
