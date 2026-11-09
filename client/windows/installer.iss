; Inno Setup script for the Windows installer, built by
; .github/workflows/windows.yml after "flutter build windows".
#define AppVersion GetEnv("HALYARD_VERSION")
#if AppVersion == ""
  #define AppVersion "0.0.0"
#endif

[Setup]
AppId={{8C1F6A52-6E1B-4C55-9C0E-4D7B8F2A1E33}
AppName=Halyard
AppVersion={#AppVersion}
AppPublisher=Halyard
DefaultDirName={autopf}\Halyard
DefaultGroupName=Halyard
DisableProgramGroupPage=yes
OutputDir=..\..\dist
OutputBaseFilename=Halyard-Setup
SetupIconFile=runner\resources\app_icon.ico
UninstallDisplayIcon={app}\Halyard.exe
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequiredOverridesAllowed=dialog
Compression=lzma2
SolidCompression=yes
WizardStyle=modern

[Languages]
#if FileExists(CompilerPath + "Languages\Korean.isl")
Name: "korean"; MessagesFile: "compiler:Languages\Korean.isl"
#endif
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion

[Icons]
Name: "{group}\Halyard"; Filename: "{app}\Halyard.exe"
Name: "{autodesktop}\Halyard"; Filename: "{app}\Halyard.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\Halyard.exe"; Description: "{cm:LaunchProgram,Halyard}"; Flags: nowait postinstall skipifsilent
