#ifndef SourceDir
  #define SourceDir "..\BoringNotchWin\bin\Release\net8.0-windows10.0.22621.0\win-x64\publish"
#endif
#ifndef OutputDir
  #define OutputDir "output"
#endif

[Setup]
AppId={{8D6B4A73-1C2E-4E9B-8A10-5F3C9B2E7A14}
AppName=灵屿
AppVerName=灵屿 2.1.0
AppVersion=2.1.0
AppPublisher=灵屿 LingYu
AppPublisherURL=https://github.com/qinai1112/boring.notch
DefaultDirName={localappdata}\BoringNotch
DefaultGroupName=灵屿
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputDir={#OutputDir}
OutputBaseFilename=LingYu-Windows-x64-Setup
SetupIconFile=..\BoringNotchWin\Assets\AppIcon.ico
UninstallDisplayIcon={app}\BoringNotchWin.exe
UninstallDisplayName=灵屿 (LingYu)
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ArchitecturesInstallIn64BitMode=x64compatible
CloseApplications=yes
CloseApplicationsFilter=BoringNotchWin.exe

[Languages]
Name: "chinesesimplified"; MessagesFile: "compiler:Default.isl,ChineseSimplified.isl"

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "快捷方式选项："
Name: "startup"; Description: "开机自动启动灵屿（推荐）"; GroupDescription: "启动选项："

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\灵屿"; Filename: "{app}\BoringNotchWin.exe"
Name: "{autodesktop}\灵屿"; Filename: "{app}\BoringNotchWin.exe"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "BoringNotchWin"; ValueData: """{app}\BoringNotchWin.exe"""; Flags: uninsdeletevalue; Tasks: startup

[Run]
Filename: "{app}\BoringNotchWin.exe"; Description: "立即启动灵屿"; Flags: nowait postinstall skipifsilent
