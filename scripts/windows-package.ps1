# Shared by the builder, per-user installer, uninstaller and offline tests.
# Never follow a junction or delete a directory based on its name alone.
function Resolve-SurfDirectory([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'A package directory is required.' }
    $full = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path))
    $dir = [IO.DirectoryInfo]::new($full)
    if (!$dir.Parent -or $full.StartsWith('\\') -or $full -match '[*?]') {
        throw "Unsafe package path: $full"
    }
    $full = $dir.FullName.TrimEnd([IO.Path]::DirectorySeparatorChar)
    if ($env:OS -eq 'Windows_NT') {
        if ($full -notmatch '^[a-z]:\\' -or $full.Substring(2) -match ':|[. ](\\|$)') {
            throw "Expected a local directory: $full"
        }
        $settings = [IO.Path]::Combine($env:LOCALAPPDATA, 'SurfLyrics')
        if ($full -eq $settings -or $full.StartsWith("$settings\", [StringComparison]::OrdinalIgnoreCase)) {
            throw 'The SurfLyrics preferences directory is reserved.'
        }
        $reserved = @($env:USERPROFILE, $env:APPDATA, $env:LOCALAPPDATA, $env:WINDIR, $env:ProgramFiles, $env:ProgramData,
            [Environment]::GetFolderPath('Programs'), [Environment]::GetFolderPath('DesktopDirectory'),
            [Environment]::GetFolderPath('Personal'), [Environment]::GetFolderPath('Startup'))
        if ($full -in $reserved -or $full.StartsWith("$env:WINDIR\", [StringComparison]::OrdinalIgnoreCase)) {
            throw "Protected directory: $full"
        }
    }
    for ($ancestor = $dir; $ancestor; $ancestor = $ancestor.Parent) {
        if ($ancestor.Exists -and ($ancestor.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Linked package path: $ancestor"
        }
    }
    return $full
}

function Get-SurfContents([string]$Base, [string]$Directory) {
    foreach ($entry in [IO.DirectoryInfo]::new($Directory).EnumerateFileSystemInfos()) {
        if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Linked package entry: $entry" }
        $name = $entry.FullName.Substring($Base.Length + 1)
        if ($entry -is [IO.DirectoryInfo]) {
            "DIR $name"
            Get-SurfContents $Base $entry.FullName
        } elseif ($name -ne '.surflyrics-package') {
            $hash = (Get-FileHash -LiteralPath $entry.FullName -Algorithm SHA256).Hash
            if (!$hash) { throw "Unable to hash $entry" }
            "$hash $name"
        }
    }
}

function Get-SurfManifest([string]$Path, [string]$Kind) {
    $Path = Resolve-SurfDirectory $Path
    $entries = @(Get-SurfContents $Path $Path)
    foreach ($required in @('SurfLyrics.exe', 'Settings/SurfLyrics.Settings.exe', 'LICENSE.txt', 'Pretendard-JP-LICENSE.txt')) {
        if (![IO.File]::Exists((Join-Path $Path $required))) { throw "Incomplete package: $required" }
    }
    if ($Kind -eq 'Install' -and ![IO.File]::Exists((Join-Path $Path 'Uninstall-SurfLyrics.ps1'))) {
        throw 'Missing uninstaller.'
    }
    [array]::Sort($entries, [StringComparer]::Ordinal)
    return "SurfLyrics/1 $Kind`n" + ($entries -join "`n")
}

function Write-SurfManifest([string]$Path, [string]$Kind) {
    $content = Get-SurfManifest $Path $Kind
    [IO.File]::WriteAllText((Join-Path $Path '.surflyrics-package'), $content)
}

function Assert-SurfPackage([string]$Path, [string]$Kind) {
    $manifest = Join-Path $Path '.surflyrics-package'
    if (![IO.File]::Exists($manifest)) { throw "Refusing to replace an unmanaged folder: $Path" }
    $expected = Get-SurfManifest $Path $Kind
    if (![string]::Equals([IO.File]::ReadAllText($manifest), $expected, [StringComparison]::Ordinal)) {
        throw "Package contains changed or unrelated files. Check and preserve those files first: $Path"
    }
}

function New-SurfStage([string]$Destination) {
    $parent = [IO.Directory]::GetParent((Resolve-SurfDirectory $Destination)).FullName
    $stage = Join-Path $parent ('.SurfLyrics-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($stage)
    return $stage
}

function Invoke-SurfSwap {
    param([string]$Destination, [string]$Incoming, [ValidateSet('Build','Install')] [string]$Kind,
          [scriptblock]$Register = {}, [switch]$Legacy)
    $target = Resolve-SurfDirectory $Destination
    if ($Incoming) {
        $Incoming = Resolve-SurfDirectory $Incoming
        if ([IO.Directory]::GetParent($Incoming).FullName -ne [IO.Directory]::GetParent($target).FullName -or $target -eq $Incoming) {
            throw 'Package staging must use a separate sibling directory.'
        }
        Assert-SurfPackage $Incoming $Kind
    }
    $backup = $null
    $activated = $false
    if ([IO.Directory]::Exists($target)) {
        $empty = ![IO.Directory]::GetFileSystemEntries($target).Length
        if ($Legacy) {
            # Only a verified pre-manifest upgrade. Never delete its contents.
            if (!$Incoming -or $Kind -ne 'Install') { throw 'Cannot remove a legacy installation.' }
            [void](Get-SurfManifest $target 'Install')
        } elseif (!$empty -or !$Incoming) {
            Assert-SurfPackage $target $Kind
        }
        $backup = "$target.previous-$([guid]::NewGuid().ToString('N'))"
        [IO.Directory]::Move($target, $backup)
    } elseif (!$Incoming) { throw 'Installation no longer exists.' }
    try {
        if ($Incoming) {
            [IO.Directory]::Move($Incoming, $target)
            $activated = $true
        }
        & $Register
    } catch {
        if ($activated) { [IO.Directory]::Move($target, $Incoming) }
        if ($backup) { [IO.Directory]::Move($backup, $target) }
        throw
    }
    if ($backup) {
        if ($Legacy) { Write-Warning "Previous installation directory preserved at $backup"; return }
        try {
            if (!$empty) { Assert-SurfPackage $backup $Kind }
            [IO.Directory]::Delete($backup, !$empty)
        } catch { Write-Warning "Could not remove old package. Preserved at $backup. $_" }
    }
}
