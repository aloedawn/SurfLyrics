; ISCC /DAppVersion=1.3.0 scripts\windows-setup.iss
#ifndef AppVersion
  #error AppVersion must be supplied by the release build
#endif
#define ProductGuid "A18D1AA8-BFD0-433D-8D27-C0AE99E847BE"
#define PackageDir "..\build\windows\win-x64"

[Setup]
AppId={{{#ProductGuid}}
AppName=SurfLyrics
AppVersion={#AppVersion}
AppPublisher=aloedawn
AppPublisherURL=https://github.com/aloedawn/SurfLyrics
AppSupportURL=https://github.com/aloedawn/SurfLyrics/issues
VersionInfoVersion={#AppVersion}.0
VersionInfoProductName=SurfLyrics
SetupIconFile=..\windows\Assets\SurfLyrics.ico
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.19041
DefaultDirName={localappdata}\Programs\SurfLyrics
UsePreviousAppDir=no
DisableDirPage=yes
DisableProgramGroupPage=yes
DisableReadyPage=no
DisableStartupPrompt=yes
UninstallDisplayName=SurfLyrics
UninstallDisplayIcon={app}\SurfLyrics.exe
SetupMutex=Local\SurfLyrics.Setup
AppMutex=Local\SurfLyrics.Windows
CloseApplications=no
RestartApplications=no
OutputDir=..\build\windows
OutputBaseFilename=SurfLyrics-{#AppVersion}-windows-x64-setup
Compression=lzma2
SolidCompression=yes
WizardStyle=modern

[Files]
; Do not install the PowerShell build marker, installer or uninstaller.
Source: "{#PackageDir}\SurfLyrics.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#PackageDir}\Settings\*"; DestDir: "{app}\Settings"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#PackageDir}\LICENSE.txt"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#PackageDir}\Pretendard-JP-LICENSE.txt"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#PackageDir}\WINDOWS.md"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#PackageDir}\WINDOWS_ANIMATION.md"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{userprograms}\SurfLyrics"; Filename: "{app}\SurfLyrics.exe"; WorkingDir: "{app}"; Flags: uninsneveruninstall

[Code]
const
  LegacyKey = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\SurfLyrics';
  ProductKey = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\{{#ProductGuid}}_is1';
  RunKey = 'Software\Microsoft\Windows\CurrentVersion\Run';
  ReparsePoint = $400;

function IsRedirected(const Path: String): Boolean;
var
  Item: TFindRec;
begin
  Result := False;
  if FindFirst(Path, Item) then
  begin
    Result := (Item.Attributes and ReparsePoint) <> 0;
    FindClose(Item);
  end;
end;

function CanUseDirectory(const Path: String; Upgrade: Boolean): Boolean;
var
  Item: TFindRec;
begin
  Result := not IsRedirected(Path);
  if not Result or not DirExists(Path) then Exit;
  if not FindFirst(AddBackslash(Path) + '*', Item) then Exit;
  try
    repeat
      if (Item.Name <> '.') and (Item.Name <> '..') then
      begin
        Result := Upgrade and ((Item.Attributes and ReparsePoint) = 0);
        if Result and ((Item.Attributes and FILE_ATTRIBUTE_DIRECTORY) <> 0) then
          Result := CanUseDirectory(AddBackslash(Path) + Item.Name, True);
        if not Result then Exit;
      end;
    until not FindNext(Item);
  finally
    FindClose(Item);
  end;
end;

function OwnShortcut(const LinkPath: String): Boolean;
var
  Shell, Link: Variant;
  Target: String;
begin
  Result := False;
  if not FileExists(LinkPath) or IsRedirected(LinkPath) then Exit;
  try
    Shell := CreateOleObject('WScript.Shell');
    Link := Shell.CreateShortcut(LinkPath);
    Target := Link.TargetPath;
    Result := CompareText(Target, ExpandConstant('{app}\SurfLyrics.exe')) = 0;
  except
    Log('Cannot verify the existing shortcut. Leaving it untouched.');
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Path, Registered, LinkPath: String;
  Upgrade: Boolean;
begin
  Path := RemoveBackslashUnlessRoot(ExpandConstant('{app}'));
  Result := 'SurfLyrics requires its dedicated per-user installation folder.';
  if CompareText(Path, ExpandConstant('{localappdata}\Programs\SurfLyrics')) <> 0 then Exit;
  if IsRedirected(ExpandConstant('{localappdata}\Programs')) then Exit;
  Result := 'Uninstall the PowerShell edition of SurfLyrics before using this installer.';
  if RegKeyExists(HKCU, LegacyKey) or FileExists(Path + '\.surflyrics-package') or
     FileExists(Path + '\Uninstall-SurfLyrics.ps1') then Exit;
  Result := 'The existing folder or registration is not owned by this SurfLyrics installer.';
  Upgrade := RegKeyExists(HKCU, ProductKey);
  if Upgrade then
  begin
    if not RegQueryStringValue(HKCU, ProductKey, 'InstallLocation', Registered) then Exit;
    if CompareText(RemoveBackslashUnlessRoot(Registered), Path) <> 0 then Exit;
    if not FileExists(Path + '\unins000.dat') or not FileExists(Path + '\unins000.exe') then Exit;
  end;
  if not CanUseDirectory(Path, Upgrade) then Exit;
  Result := 'A different application owns the SurfLyrics Start menu shortcut.';
  LinkPath := ExpandConstant('{userprograms}\SurfLyrics.lnk');
  if IsRedirected(LinkPath) or (FileExists(LinkPath) and (not Upgrade or not OwnShortcut(LinkPath))) then Exit;
  Result := '';
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  LinkPath, Command: String;
begin
  if CurUninstallStep <> usUninstall then Exit;
  LinkPath := ExpandConstant('{userprograms}\SurfLyrics.lnk');
  if OwnShortcut(LinkPath) then DeleteFile(LinkPath);
  if RegQueryStringValue(HKCU, RunKey, 'SurfLyrics', Command) then
    if CompareText(Command, ExpandConstant('"{app}\SurfLyrics.exe" --minimized')) = 0 then
      RegDeleteValue(HKCU, RunKey, 'SurfLyrics');
  { The app owns user settings in a different directory. Never remove it. }
end;
