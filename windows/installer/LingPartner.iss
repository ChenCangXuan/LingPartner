; LingPartner Windows installer for independent per-user editions.
; Build through scripts/package_windows.py, which supplies SourceDir, AppVersion,
; AppVersionInfo and Edition. Per-user install: no administrator rights required.

#ifndef SourceDir
  #define SourceDir "..\..\build\windows\x64\runner\Release"
#endif
#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif
#ifndef AppVersionInfo
  #define AppVersionInfo "0.0.0.0"
#endif
#ifndef Edition
  #define Edition "community"
#endif

#if Edition == "community"
  #define Product "LingPartnerCommunity"
#else
  #error Unrecognized Windows edition
#endif
#if GetStringFileInfo(SourceDir + "\LingPartner.exe", "ProductName") != Product
  #error Runner edition does not match requested installer
#endif

[Setup]
AppId={{5C5C7112-8F27-4200-8917-A7632F3951B6}
DefaultDirName={localappdata}\Programs\LingPartnerCommunity
DefaultGroupName=LingPartner Community
AppName={#Product}
AppVersion={#AppVersion}
AppVerName={#Product} {#AppVersion}
AppPublisher=LingPartner
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputDir=..\..\dist
OutputBaseFilename=LingPartner-{#Edition}-{#AppVersion}-setup
SetupIconFile=..\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\LingPartner.exe
UninstallDisplayName={#Product}
WizardStyle=modern
Compression=lzma2/max
SolidCompression=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
VersionInfoVersion={#AppVersionInfo}
VersionInfoProductName={#Product}
VersionInfoDescription=LingPartner installer

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; GroupDescription: "Additional shortcuts:"; Flags: unchecked

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[INI]
Filename: "{app}\LingPartner.ini"; Section: "Setup"; Key: "Edition"; String: "{#Edition}"; Flags: uninsdeleteentry uninsdeletesectionifempty

[Icons]
Name: "{group}\LingPartner"; Filename: "{app}\LingPartner.exe"; WorkingDir: "{app}"
Name: "{group}\Uninstall LingPartner"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#Product}"; Filename: "{app}\LingPartner.exe"; WorkingDir: "{app}"; Tasks: desktopicon

[Run]
Filename: "{app}\LingPartner.exe"; Description: "Launch LingPartner"; Flags: nowait postinstall skipifsilent

[Code]
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Runner, Existing: String;
begin
  Result := '';
  Runner := ExpandConstant('{app}\LingPartner.exe');
  if FileExists(Runner) then
  begin
    Existing := GetIniString('Setup', 'Edition', '', ExpandConstant('{app}\LingPartner.ini'));
    if Existing <> '{#Edition}' then
      Result := 'Choose a separate directory for this edition of LingPartner.';
  end;
end;
