#ifndef SourceDir
  #define SourceDir "..\BoringNotchWin\bin\Release\net8.0-windows10.0.22621.0\win-x64\publish"
#endif
#ifndef OutputDir
  #define OutputDir "output"
#endif

[Setup]
AppId={{8D6B4A73-1C2E-4E9B-8A10-5F3C9B2E7A14}
AppName=Boring Notch
AppVersion=1.0.0
AppPublisher=BoringNotch
DefaultDirName={localappdata}\BoringNotch
DefaultGroupName=Boring Notch
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputDir={#OutputDir}
OutputBaseFilename=BoringNotch-Windows-x64-Setup
SetupIconFile=..\BoringNotchWin\Assets\AppIcon.ico
UninstallDisplayIcon={app}\BoringNotchWin.exe
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ArchitecturesInstallIn64BitMode=x64compatible
CloseApplications=yes

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; GroupDescription: "Additional shortcuts:"
Name: "startup"; Description: "Launch Boring Notch automatically when Windows starts"; GroupDescription: "Startup:"

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\Boring Notch"; Filename: "{app}\BoringNotchWin.exe"
Name: "{autodesktop}\Boring Notch"; Filename: "{app}\BoringNotchWin.exe"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "BoringNotchWin"; ValueData: """{app}\BoringNotchWin.exe"""; Flags: uninsdeletevalue; Tasks: startup

[Run]
Filename: "{app}\BoringNotchWin.exe"; Description: "Launch Boring Notch"; Flags: nowait postinstall skipifsilent
