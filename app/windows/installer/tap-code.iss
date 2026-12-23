; Windows 用戶端安裝檔（Inno Setup 7，ISCC 編譯；由 app/windows/installer/inno.sh build 傳入下列定義）。
;   SourceDir      flutter build windows 的 Release 資料夾（已經過 scripts/release-audit.sh）
;   AppVersion     對外版本，例如 pre-26.12.3、26.12
;   VersionNumber  四段數字 a.b.c.N，第四段是內部建置號：App 內自更新照安裝檔的 FILEVERSION 防止降版
;   OutputDir、OutputBaseName  產出位置與檔名（不含 .exe）
;
; 只為目前使用者安裝、不需要系統管理員權限：預設位置是 %LOCALAPPDATA%\Programs\Tap-Code，
; 開始功能表捷徑、預設勾選的桌面捷徑與「应用和功能」的登記都在目前使用者底下。

#ifndef SourceDir
  #error 未指定 SourceDir
#endif
#ifndef AppVersion
  #error 未指定 AppVersion
#endif
#ifndef VersionNumber
  #error 未指定 VersionNumber
#endif
#ifndef OutputDir
  #define OutputDir "."
#endif
#ifndef OutputBaseName
  #define OutputBaseName "Tap-Code-" + AppVersion + "-windows-x64-setup"
#endif
#ifndef ExeName
  #define ExeName "tap_code.exe"
#endif

[Setup]
; AppId 固定不變：升級時沿用同一個「应用和功能」登記，原生端的 kUninstallKey（updater/update_core.h）照它定位。
AppId={{7C3E2A51-5B8D-4E0F-9A61-2F4D8B6C1E93}
AppName=Tap Code
AppVersion={#AppVersion}
AppVerName=Tap Code {#AppVersion}
AppPublisher=Tap Code
VersionInfoVersion={#VersionNumber}
VersionInfoProductVersion={#VersionNumber}
VersionInfoProductTextVersion={#AppVersion}
VersionInfoCompany=Tap Code
VersionInfoProductName=Tap Code
VersionInfoDescription=Tap Code Setup
VersionInfoCopyright=Copyright (C) 2026 Tap Code
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
DefaultDirName={autopf}\Tap-Code
DisableDirPage=auto
DisableProgramGroupPage=yes
DisableReadyPage=no
UsePreviousAppDir=yes
UninstallDisplayName=Tap Code
UninstallDisplayIcon={app}\{#ExeName}
SetupIconFile=..\runner\resources\app_icon.ico
OutputDir={#OutputDir}
OutputBaseFilename={#OutputBaseName}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ShowLanguageDialog=no
; 客户端執行中不安裝、不卸載（與 runner/main.cpp 的單一執行個體同名）；不替使用者結束任何程序。
AppMutex=Local\TapCode.Client.SingleInstance
SetupMutex=Local\TapCode.Client.Setup
CloseApplications=no
RestartApplications=no

[Languages]
Name: "chinesesimplified"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"
Name: "english"; MessagesFile: "compiler:Default.isl"

[InstallDelete]
; 覆蓋安裝時先清掉舊版的資源資料夾與舊名捷徑，避免留下已刪除的舊檔或重複捷徑。
Type: filesandordirs; Name: "{app}\data\flutter_assets"
Type: filesandordirs; Name: "{app}\data\web-bundle"
Type: files; Name: "{autoprograms}\Tap-Code.lnk"
Type: files; Name: "{autodesktop}\Tap-Code.lnk"

[Tasks]
; 預設勾選建立桌面捷徑；覆蓋安裝與 App 內自更新沿用使用者上次的勾選狀態（Inno Setup 預設 UsePreviousTasks=yes）。
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\Tap Code"; Filename: "{app}\{#ExeName}"; WorkingDir: "{app}"
Name: "{autodesktop}\Tap Code"; Filename: "{app}\{#ExeName}"; WorkingDir: "{app}"; Tasks: desktopicon

[Run]
; 互動安裝完成後可勾選啟動；靜默安裝（App 內自更新）由更新助手自己啟動新版。
Filename: "{app}\{#ExeName}"; Description: "{cm:LaunchProgram,Tap Code}"; Flags: nowait postinstall skipifsilent

[UninstallDelete]
; 只刪除自更新留下的快取與紀錄；登入資料與偏好設定保留（與執行內核「卸载默认保留数据」一致）。
Type: filesandordirs; Name: "{localappdata}\Tap-Code\updates"
Type: files; Name: "{localappdata}\Tap-Code\last-update-error.json"
Type: files; Name: "{localappdata}\Tap-Code\logs\updater.log"
Type: dirifempty; Name: "{localappdata}\Tap-Code\logs"
Type: dirifempty; Name: "{localappdata}\Tap-Code"
