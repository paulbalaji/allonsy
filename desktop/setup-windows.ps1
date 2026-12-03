[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$winget = Get-Command winget.exe -CommandType Application -ErrorAction SilentlyContinue
if (!$winget) {
    throw 'Install App Installer from the Microsoft Store to enable WinGet, then run this script again.'
}

$packages = @('Microsoft.EdgeWebView2Runtime', 'yt-dlp.yt-dlp', 'Gyan.FFmpeg', 'DenoLand.Deno')
foreach ($package in $packages) {
    Write-Host "Checking $package"
    & $winget.Source list --exact --id $package --source winget
    if ($LASTEXITCODE -eq 0) {
        continue
    }
    & $winget.Source install --exact --id $package --source winget
    if ($LASTEXITCODE -ne 0) {
        throw "WinGet could not install $package (exit code $LASTEXITCODE)."
    }
}

Write-Host 'Open a new terminal for the updated PATH, then run .\cli\allonsy.exe doctor.'
