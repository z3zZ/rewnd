; Inno Setup script for the Windows installer (rewnd-setup.exe).
;
; Build it with:   python build.py --installer
; which runs PyInstaller first and then this script, passing the version from rewnd/__init__.py.
; By hand:         ISCC /DAppVersion=1.3.1 installer\rewnd.iss      (after python build.py)
;
; Installs for the current user only, so there is no admin prompt. It only ever touches the
; program folder: settings (%APPDATA%\rewnd) and recorded sessions are left alone, on install,
; upgrade and uninstall.

#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif

[Setup]
; AppId ties upgrades and the uninstaller to earlier installs. Never change it.
AppId={{6F0B7C1E-3D5A-4E0B-9C36-52A1D7E84F10}
AppName=rewnd
AppVersion={#AppVersion}
AppVerName=rewnd {#AppVersion}
AppPublisher=rewnd
AppPublisherURL=https://rewnd.dev
AppSupportURL=https://github.com/z3zZ/rewnd/issues
AppUpdatesURL=https://github.com/z3zZ/rewnd/releases/latest
VersionInfoVersion={#AppVersion}
PrivilegesRequired=lowest
DefaultDirName={autopf}\rewnd
DisableDirPage=auto
DisableProgramGroupPage=yes
DisableReadyPage=no
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
WizardStyle=modern
SetupIconFile=..\rewnd\assets\rewnd.ico
UninstallDisplayIcon={app}\rewnd.exe
UninstallDisplayName=rewnd
OutputDir=..\dist
OutputBaseFilename=rewnd-setup
Compression=lzma2/max
SolidCompression=yes
; If rewnd is open during an upgrade, offer to close it instead of failing on files in use.
CloseApplications=yes
RestartApplications=no

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[InstallDelete]
; Clear the previous version's bundled libraries so files a new version no longer ships don't linger.
Type: filesandordirs; Name: "{app}\_internal"

[Files]
Source: "..\dist\rewnd\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\rewnd"; Filename: "{app}\rewnd.exe"
Name: "{autodesktop}\rewnd"; Filename: "{app}\rewnd.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\rewnd.exe"; Description: "{cm:LaunchProgram,rewnd}"; Flags: nowait postinstall skipifsilent
