[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('\A[0-9]+\.[0-9]+\.[0-9]+\z')][string]$Version,
    [Parameter(Mandatory)][string]$Installer,
    [Parameter(Mandatory)][string]$OutputDirectory
)

$ErrorActionPreference = 'Stop'
if (![IO.Path]::IsPathFullyQualified($Installer) -or ![IO.Path]::IsPathFullyQualified($OutputDirectory)) {
    throw 'Installer and OutputDirectory must be absolute paths.'
}
if (![IO.File]::Exists($Installer) -or [IO.Path]::GetExtension($Installer) -ne '.exe' -or
    (Get-Item -LiteralPath $Installer).Length -eq 0) {
    throw "Expected a non-empty setup executable at $Installer"
}

$id = 'aloedawn.SurfLyrics'
$schemaVersion = '1.28.0'
$repo = 'https://github.com/aloedawn/SurfLyrics'
$tag = "windows-v$Version"
$productCode = '{A18D1AA8-BFD0-433D-8D27-C0AE99E847BE}_is1'
$hash = (Get-FileHash -LiteralPath $Installer -Algorithm SHA256).Hash
[void][IO.Directory]::CreateDirectory($OutputDirectory)

function Write-Manifest([string]$FileName, [string]$Kind, [string]$Body) {
    $yaml = @"
# yaml-language-server: `$schema=https://aka.ms/winget-manifest.$($Kind.ToLowerInvariant()).$schemaVersion.schema.json

PackageIdentifier: $id
PackageVersion: $Version
$Body
ManifestType: $Kind
ManifestVersion: $schemaVersion
"@
    [IO.File]::WriteAllText((Join-Path $OutputDirectory $FileName), $yaml + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
}

Write-Manifest "$id.yaml" version 'DefaultLocale: en-US'
Write-Manifest "$id.locale.en-US.yaml" defaultLocale @"
PackageLocale: en-US
Publisher: aloedawn
PublisherUrl: https://github.com/aloedawn
PublisherSupportUrl: $repo/issues
PackageName: SurfLyrics
PackageUrl: $repo/tree/windows
License: GPL-3.0
LicenseUrl: $repo/blob/windows/LICENSE
ShortDescription: Display synchronized Spotify and Apple Music lyrics on the Windows taskbar.
Tags:
- apple-music
- lyrics
- spotify
- taskbar
ReleaseNotesUrl: $repo/releases/tag/$tag
Documentations:
- DocumentLabel: Windows guide
  DocumentUrl: $repo/blob/windows/docs/WINDOWS.md
"@
Write-Manifest "$id.installer.yaml" installer @"
MinimumOSVersion: 10.0.19041.0
InstallerType: inno
Scope: user
UpgradeBehavior: install
ProductCode: '$productCode'
AppsAndFeaturesEntries:
- DisplayName: SurfLyrics
  Publisher: aloedawn
  ProductCode: '$productCode'
Installers:
- Architecture: x64
  InstallerUrl: $repo/releases/download/$tag/SurfLyrics-$Version-windows-x64-setup.exe
  InstallerSha256: $hash
"@
