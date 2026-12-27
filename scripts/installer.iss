#ifndef AppVersion
  #define AppVersion "0.9.5"
#endif
#ifndef PayloadDir
  #define PayloadDir "..\artifacts\DormCast-" + AppVersion + "-win-x64"
#endif

[Setup]
#ifdef SmokeTest
AppId={{AD419A2F-126A-41DF-AC7E-D90DD9C98751}
#else
AppId={{E1B13DE4-4D41-4FCB-A84B-14E4C3CD1E72}
#endif
AppName=宿舍之音 DormCast
AppVersion={#AppVersion}
AppPublisher=DormCast
AppCopyright=Copyright (C) 2026 DormCast contributors
DefaultDirName={localappdata}\Programs\DormCast
DefaultGroupName=宿舍之音
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.19045
OutputDir=..\artifacts
#ifdef SmokeTest
OutputBaseFilename=DormCast-{#AppVersion}-SmokeTest
#else
OutputBaseFilename=DormCast-{#AppVersion}-Setup-x64
#endif
SetupIconFile=..\src\DormCast\Assets\dormcast.ico
UninstallDisplayIcon={app}\DormCast.exe
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
CloseApplications=no
#ifndef SmokeTest
AppMutex=Local\DormCast.Desktop
#endif
SetupLogging=yes
LicenseFile=..\LICENSE

[Languages]
Name: "chinesesimp"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "快捷方式："

[Files]
Source: "{#PayloadDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
#ifndef SmokeTest
Name: "{autoprograms}\宿舍之音"; Filename: "{app}\DormCast.exe"; WorkingDir: "{app}"
Name: "{autodesktop}\宿舍之音"; Filename: "{app}\DormCast.exe"; WorkingDir: "{app}"; Tasks: desktopicon
#endif

[Run]
Filename: "{app}\DormCast.exe"; Description: "启动宿舍之音"; Flags: nowait postinstall skipifsilent

[UninstallDelete]
Type: files; Name: "{app}\*.tmp"

[Code]
const
  VbCableUninstallKey = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\VB:VBCABLE {87459874-1236-4469}';
  VbCableServiceKey = 'SYSTEM\CurrentControlSet\Services\VBAudioVACMME';

function IsVirtualCableInstalled(): Boolean;
var
  UninstallExe: String;
begin
  Result :=
    RegKeyExists(HKLM64, VbCableUninstallKey) or
    RegKeyExists(HKLM64, VbCableServiceKey) or
    FileExists(ExpandConstant('{commonpf64}\VB\CABLE\VBCABLE_Setup_x64.exe'));
  if (not Result) and RegQueryStringValue(HKLM64, VbCableUninstallKey, 'UninstallString', UninstallExe) then
    Result := Trim(UninstallExe) <> '';
end;

procedure InitializeWizard;
var
  Page: TWizardPage;
  Guide: TNewStaticText;
begin
  Page := CreateCustomPage(wpSelectDir, '虚拟声卡（VB-CABLE）', '使用系统声音同步广播前，请先确认虚拟声卡状态。');
  Guide := TNewStaticText.Create(Page);
  Guide.Parent := Page.Surface;
  Guide.Left := 0;
  Guide.Top := 8;
  Guide.Width := Page.SurfaceWidth;
  Guide.Height := Page.SurfaceHeight - 16;
  Guide.AutoSize := False;
  Guide.WordWrap := True;
  if IsVirtualCableInstalled() then
    Guide.Caption := '已检测到 VB-CABLE，可直接继续安装或更新宿舍之音。' + #13#10#13#10 +
      '打开软件后选择实际扬声器或耳机作为本机输出。卸载宿舍之音时可选择是否保留驱动，默认保留。'
  else
    Guide.Caption := '仅作为接收端使用时，可以直接继续安装。同步广播系统声音时，需另行安装一次随附的 VB-CABLE 官方驱动。' + #13#10#13#10 +
      '1. 安装完成后，打开宿舍之音，在「高级选项」中选择「安装虚拟声卡」。' + #13#10#13#10 +
      '2. 在官方驱动窗口点击 Install Driver，按提示重启电脑。' + #13#10#13#10 +
      '3. 再次打开宿舍之音，选择扬声器或耳机作为本机输出。' + #13#10#13#10 +
      '驱动原包保存在安装目录的 Drivers 文件夹。卸载时可选择是否保留驱动，默认保留。';
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Choice: Integer;
#ifndef SmokeTest
  ResultCode: Integer;
  SetupExe: String;
#endif
begin
  { Only after the user has confirmed an interactive uninstall. }
  if (CurUninstallStep <> usUninstall) or UninstallSilent() then Exit;
  if not IsVirtualCableInstalled() then Exit;
  Choice := TaskDialogMsgBox(
    '是否保留 VB-CABLE 虚拟声卡？',
    '其他软件也可能使用这块声卡。卸载驱动会中断相关音频，可能需要重启电脑。',
    mbConfirmation, MB_YESNO, ['保留驱动（推荐）'#13#10'只卸载宿舍之音',
     '卸载驱动'#13#10'打开 VB-CABLE，在官方窗口点击 Remove Driver'],
    IDYES);
  if Choice <> IDNO then Exit;
#ifndef SmokeTest
  { Only elevate the official uninstaller in the system installation directory. }
  SetupExe := ExpandConstant('{commonpf64}\VB\CABLE\VBCABLE_Setup_x64.exe');
  if not FileExists(SetupExe) then
  begin
    MsgBox('未找到官方卸载程序。请在 Windows「设置 → 应用 → 已安装的应用」中卸载 VB-CABLE。宿舍之音将继续卸载。',
      mbInformation, MB_OK);
    Exit;
  end;
  if not ShellExec('runas', SetupExe, '', ExtractFileDir(SetupExe), SW_SHOWNORMAL, ewWaitUntilTerminated, ResultCode) then
    MsgBox('未能启动官方卸载程序，已保留驱动。宿舍之音将继续卸载。', mbInformation, MB_OK);
#endif
end;
