#ifndef SourceDir
  #define SourceDir "..\BoringNotchWin\bin\Release\net8.0-windows10.0.22621.0\win-x64\publish"
#endif
#ifndef OutputDir
  #define OutputDir "output"
#endif

[Setup]
AppId={{8D6B4A73-1C2E-4E9B-8A10-5F3C9B2E7A14}
AppName=灵屿
AppVerName=灵屿 4.5.0
AppVersion=4.5.0
AppPublisher=灵屿 LingYu
AppPublisherURL=https://github.com/qinai1112/LingYu
DefaultDirName={autopf}\LingYu
UsePreviousAppDir=no
DefaultGroupName=灵屿
DisableProgramGroupPage=yes
PrivilegesRequired=admin
OutputDir={#OutputDir}
OutputBaseFilename=LingYu-Windows-x64-Setup
SetupIconFile=..\BoringNotchWin\Assets\AppIcon.ico
UninstallDisplayIcon={app}\LingYu.exe
UninstallDisplayName=灵屿 (LingYu)
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ArchitecturesInstallIn64BitMode=x64compatible
CloseApplications=yes
CloseApplicationsFilter=LingYu.exe,BoringNotchWin.exe

[Languages]
Name: "chinesesimplified"; MessagesFile: "compiler:Default.isl,ChineseSimplified.isl"

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "快捷方式选项："
Name: "startup"; Description: "开机自动启动灵屿（推荐）"; GroupDescription: "启动选项："
Name: "kvmservice"; Description: "安装锁屏键鼠守护服务（支持开机锁屏界面输密码与 UAC 弹窗控制，推荐）"; GroupDescription: "跨机键鼠选项："

[Dirs]
Name: "{commonappdata}\LingYu"; Permissions: users-modify

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\灵屿"; Filename: "{app}\LingYu.exe"
Name: "{autodesktop}\灵屿"; Filename: "{app}\LingYu.exe"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueName: "BoringNotchWin"; Flags: deletevalue
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "LingYu"; ValueData: """{app}\LingYu.exe"""; Flags: uninsdeletevalue; Tasks: startup

[Run]
Filename: "{sys}\sc.exe"; Parameters: "failure LingYuKvmService reset= 0 actions= """""; Flags: runhidden waituntilterminated; Tasks: kvmservice
Filename: "{sys}\sc.exe"; Parameters: "stop LingYuKvmService"; Flags: runhidden waituntilterminated; Tasks: kvmservice
Filename: "{sys}\sc.exe"; Parameters: "delete LingYuKvmService"; Flags: runhidden waituntilterminated; Tasks: kvmservice
Filename: "{sys}\sc.exe"; Parameters: "create LingYuKvmService binPath= ""\""{app}\LingYu.exe\"" --kvm-service"" start= auto DisplayName= ""灵屿跨机键鼠守护服务"""; Flags: runhidden waituntilterminated; Tasks: kvmservice
Filename: "{sys}\sc.exe"; Parameters: "failure LingYuKvmService reset= 60 actions= restart/3000/restart/5000/restart/10000"; Flags: runhidden waituntilterminated; Tasks: kvmservice
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""LingYu LAN KVM"""; Flags: runhidden waituntilterminated
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""LingYu LAN KVM UDP"""; Flags: runhidden waituntilterminated
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""LingYu LAN Inbound"""; Flags: runhidden waituntilterminated
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall add rule name=""LingYu LAN Inbound"" dir=in action=allow program=""{app}\LingYu.exe"" remoteip=localsubnet profile=any"; Flags: runhidden waituntilterminated
Filename: "{sys}\sc.exe"; Parameters: "start LingYuKvmService"; Flags: runhidden waituntilterminated; Tasks: kvmservice
Filename: "{win}\explorer.exe"; Parameters: """{app}\LingYu.exe"""; Description: "立即启动灵屿"; Flags: nowait postinstall skipifsilent

[UninstallRun]
Filename: "{sys}\sc.exe"; Parameters: "failure LingYuKvmService reset= 0 actions= """""; Flags: runhidden waituntilterminated; RunOnceId: "ClearRecLingYuKvm"
Filename: "{sys}\sc.exe"; Parameters: "stop LingYuKvmService"; Flags: runhidden waituntilterminated; RunOnceId: "StopLingYuKvm"
Filename: "{sys}\sc.exe"; Parameters: "delete LingYuKvmService"; Flags: runhidden waituntilterminated; RunOnceId: "DelLingYuKvm"
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""LingYu LAN KVM"""; Flags: runhidden waituntilterminated; RunOnceId: "DelFwTcp"
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""LingYu LAN KVM UDP"""; Flags: runhidden waituntilterminated; RunOnceId: "DelFwUdp"
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""LingYu LAN Inbound"""; Flags: runhidden waituntilterminated; RunOnceId: "DelFwInbound"

[Code]
procedure StopLingYuProcessesAndService();
var
  ResultCode: Integer;
  I: Integer;
begin
  // Disable service failure auto-restart before stopping so SCM never resurrects LingYu.exe mid-upgrade
  Exec(ExpandConstant('{sys}\sc.exe'), 'failure LingYuKvmService reset= 0 actions= ""', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Exec(ExpandConstant('{sys}\sc.exe'), 'stop LingYuKvmService', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);

  for I := 1 to 10 do
  begin
    Sleep(250);
    if not Exec(ExpandConstant('{sys}\cmd.exe'), '/C sc query LingYuKvmService | findstr /I "STOPPED 1060"', '', SW_HIDE, ewWaitUntilTerminated, ResultCode) then
      Break;
    if ResultCode = 0 then
      Break;
  end;

  Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM LingYu.exe', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM BoringNotchWin.exe', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Sleep(450);
end;

procedure CleanupLegacyLocalAppDataBinaries();
var
  LegacyDir, AppDir: String;
  FindRec: TFindRec;
  FilePath, LowerName: String;
begin
  LegacyDir := RemoveBackslashUnlessRoot(ExpandConstant('{localappdata}\LingYu'));
  AppDir := RemoveBackslashUnlessRoot(ExpandConstant('{app}'));
  if CompareText(LegacyDir, AppDir) = 0 then
    Exit;
  if not DirExists(LegacyDir) then
    Exit;

  // Safely remove only legacy binaries/runtime DLLs migrated to Program Files, preserving ALL user JSON configs, Screenshots, Recordings & tools
  if FindFirst(LegacyDir + '\*', FindRec) then
  begin
    try
      repeat
        if (FindRec.Attributes and FILE_ATTRIBUTE_DIRECTORY) = 0 then
        begin
          LowerName := Lowercase(FindRec.Name);
          FilePath := LegacyDir + '\' + FindRec.Name;
          if (LowerName = 'lingyu.exe') or
             (LowerName = 'boringnotchwin.exe') or
             (LowerName = 'lingyu.deps.json') or
             (LowerName = 'lingyu.runtimeconfig.json') or
             (Copy(LowerName, Length(LowerName) - 3, 4) = '.dll') or
             (Copy(LowerName, Length(LowerName) - 3, 4) = '.pdb') then
          begin
            DeleteFile(FilePath);
          end;
        end;
      until not FindNext(FindRec);
    finally
      FindClose(FindRec);
    end;
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  Result := '';
  StopLingYuProcessesAndService();
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then
  begin
    CleanupLegacyLocalAppDataBinaries();
  end;
end;

function InitializeUninstall(): Boolean;
begin
  StopLingYuProcessesAndService();
  Result := True;
end;
