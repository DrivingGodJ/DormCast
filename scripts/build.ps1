[CmdletBinding()]
param([switch]$SkipChecks, [switch]$IncludePortable, [switch]$IncludeMacOS, [switch]$UseGitArchive, [ValidateSet('normal', 'important')][string]$Importance = 'normal')
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
Push-Location $projectRoot
try {
    $dotnetExe = Join-Path $projectRoot '.tools\dotnet\dotnet.exe'
    if (-not (Test-Path -LiteralPath $dotnetExe)) { $dotnetExe = (Get-Command dotnet -ErrorAction Stop).Source }
    $env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
    $env:DOTNET_ROOT = Split-Path -Parent $dotnetExe
    $desktopProject = 'src/DormCast.Desktop/DormCast.Desktop.csproj'
    [xml]$project = Get-Content -LiteralPath $desktopProject -Raw
    $version = [string]$project.Project.PropertyGroup.Version
    $outputDirectory = "artifacts/DormCast-$version-win-x64"
    & $dotnetExe restore $desktopProject --locked-mode -r win-x64
    if ($LASTEXITCODE -ne 0) { throw 'Restore failed.' }
    if (-not $SkipChecks) {
        & $dotnetExe run --project tests/DormCast.Checks -c Release
        if ($LASTEXITCODE -ne 0) { throw 'Checks failed.' }
        & node tests/sync-math-checks.cjs
        if ($LASTEXITCODE -ne 0) { throw 'Browser synchronization checks failed.' }
        & node tests/web-join-checks.cjs
        if ($LASTEXITCODE -ne 0) { throw 'Web entry checks failed.' }
        & node tests/theme-color-checks.cjs
        if ($LASTEXITCODE -ne 0) { throw 'Browser cover theme checks failed.' }
    }
    & $dotnetExe publish $desktopProject -c Release -r win-x64 --self-contained true -o $outputDirectory
    if ($LASTEXITCODE -ne 0) { throw 'Publish failed.' }
    Copy-Item -LiteralPath scripts/firewall.ps1 -Destination "$outputDirectory/firewall.ps1"
    Copy-Item -LiteralPath docs/GUIDE.zh-CN.md -Destination "$outputDirectory/使用说明.md"
    Copy-Item -LiteralPath README.md,README.en.md -Destination $outputDirectory
    Copy-Item -LiteralPath LICENSE -Destination "$outputDirectory/LICENSE"
    New-Item -ItemType Directory -Force "$outputDirectory/docs" | Out-Null
    Get-ChildItem -LiteralPath docs -File | Where-Object { $_.Name -notmatch '^(winui-|sync-|features-)?test-report\.md$' } | Copy-Item -Destination "$outputDirectory/docs"
    New-Item -ItemType Directory -Force "$outputDirectory/Updates" | Out-Null
    Copy-Item -LiteralPath scripts/Install-Update.ps1 -Destination "$outputDirectory/Updates/Install-Update.ps1"
    & "$PSScriptRoot/collect-licenses.ps1"
    Copy-Item -LiteralPath licenses -Destination $outputDirectory -Recurse -Force
    Copy-Item -LiteralPath THIRD-PARTY-NOTICES.md -Destination "$outputDirectory/THIRD-PARTY-NOTICES.md"
    $driverArchive = Join-Path $projectRoot '.tools/drivers/VBCABLE_Driver_Pack46.zip'
    if (-not (Test-Path -LiteralPath $driverArchive)) { throw 'Place the unchanged official VBCABLE_Driver_Pack46.zip in .tools/drivers before packaging.' }
    New-Item -ItemType Directory -Force "$outputDirectory/Drivers" | Out-Null
    Copy-Item -LiteralPath $driverArchive -Destination "$outputDirectory/Drivers/VBCABLE_Driver_Pack46.zip"
    Copy-Item -LiteralPath docs/driver-first-use.txt -Destination "$outputDirectory/Drivers/首次使用说明.txt"
    if ($IncludePortable) {
        Compress-Archive -Path "$outputDirectory/*" -DestinationPath "artifacts/DormCast-$version-win-x64.zip" -Force
    }
    & "$PSScriptRoot/package-source.ps1" -UseGitArchive:$UseGitArchive
    $iscc = Join-Path $projectRoot '.tools/innosetup/ISCC.exe'
    if (-not (Test-Path -LiteralPath $iscc)) { $iscc = (Get-Command ISCC.exe -ErrorAction Stop).Source }
    & $iscc "/DAppVersion=$version" "/DPayloadDir=$(Join-Path $projectRoot $outputDirectory)" "$PSScriptRoot/installer.iss"
    if ($LASTEXITCODE -ne 0) { throw 'Installer compilation failed.' }
    & "$PSScriptRoot/package-release.ps1" -Importance $Importance -IncludePortable:$IncludePortable -IncludeMacOS:$IncludeMacOS
}
finally { Pop-Location }
