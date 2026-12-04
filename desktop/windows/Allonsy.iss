#ifndef AllonsyVersion
  #error AllonsyVersion is required
#endif

[Setup]
AppId={{CE96052D-3A32-425E-A4ED-7D3DD66954BA}
AppName=Allonsy
AppVersion={#AllonsyVersion}
AppPublisher=Allonsy
AppPublisherURL=https://allonsy.download/
DefaultDirName={localappdata}\Programs\Allonsy
DefaultGroupName=Allonsy
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
UninstallDisplayIcon={app}\Allonsy.exe
OutputDir=..\..\zig-out
OutputBaseFilename=allonsy-windows-x86_64-setup
Compression=lzma2
SolidCompression=yes
WizardStyle=modern

[Files]
Source: "..\..\zig-out\Allonsy\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "..\..\zig-out\MicrosoftEdgeWebview2Setup.exe"; Flags: dontcopy

[Icons]
Name: "{autoprograms}\Allonsy"; Filename: "{app}\Allonsy.exe"

[Run]
Filename: "{app}\Allonsy.exe"; Description: "Open Allonsy"; Flags: nowait postinstall skipifsilent

[Code]
function HasWebView2Runtime: Boolean;
var
  Version: String;
  Key: String;
begin
  Key := 'Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}';
  Result := (RegQueryStringValue(HKLM32, Key, 'pv', Version) and (Version <> '') and (Version <> '0.0.0.0')) or
    (RegQueryStringValue(HKCU, Key, 'pv', Version) and (Version <> '') and (Version <> '0.0.0.0'));
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  ExitCode: Integer;
begin
  Result := '';
  if HasWebView2Runtime then Exit;
  ExtractTemporaryFile('MicrosoftEdgeWebview2Setup.exe');
  if not Exec(ExpandConstant('{tmp}\MicrosoftEdgeWebview2Setup.exe'), '/silent /install', '', SW_HIDE, ewWaitUntilTerminated, ExitCode) or
    (ExitCode <> 0) or not HasWebView2Runtime then
    Result := 'Microsoft Edge WebView2 Runtime could not be installed. Check your internet connection or install it from Microsoft, then run Allonsy Setup again.';
end;
