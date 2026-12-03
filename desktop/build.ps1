$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

Push-Location (Join-Path $PSScriptRoot '..')
$stage = Join-Path $PWD "zig-out/.desktop-$([Guid]::NewGuid().ToString('N'))"
try {
    $bundle = Join-Path $stage 'Allonsy'
    $resources = Join-Path $bundle 'resources'
    New-Item -ItemType Directory -Force $resources | Out-Null
    dotnet publish desktop/windows/Allonsy.csproj --configuration Release --runtime win-x64 --self-contained --output $bundle
    zig build-exe src/desktop.zig -target x86_64-windows-gnu -lc -O ReleaseSafe "-femit-bin=$bundle/allonsy-engine.exe"
    Copy-Item desktop/index.html, desktop/app.css, desktop/app.js, desktop/assets/* $resources
    $destination = Join-Path $PWD 'zig-out/Allonsy'
    $previous = Join-Path $stage 'previous'
    if (Test-Path $destination) { Move-Item $destination $previous }
    try {
        Move-Item $bundle $destination
    } catch {
        if (Test-Path $previous) { Move-Item $previous $destination }
        throw
    }
    Write-Output "Built $destination/Allonsy.exe"
} finally {
    if (Test-Path $stage) { Remove-Item -Recurse $stage }
    Pop-Location
}
