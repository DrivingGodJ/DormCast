[CmdletBinding()]
param([switch]$IncludePortable, [switch]$IncludeMacOS, [ValidateSet('normal', 'important')][string]$Importance = 'normal')
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
[xml]$project = Get-Content -LiteralPath "$projectRoot/src/DormCast.Desktop/DormCast.Desktop.csproj" -Raw
$version = [string]$project.Project.PropertyGroup.Version
$dir = Join-Path $projectRoot 'artifacts'
$prefix = "DormCast-$version"
$names = @("$prefix-Setup-x64.exe")
if ($IncludeMacOS) { $names += @("$prefix-macOS-arm64.dmg", "$prefix-macOS-arm64.zip") }
$apk = Get-Item -LiteralPath "$dir/DormCast-Receiver-$version.apk" -ErrorAction SilentlyContinue
if (-not $apk) {
    $apk = Get-ChildItem -LiteralPath $dir -File -Filter 'DormCast-Receiver-*.apk' |
        Where-Object { $_.Name -match '^DormCast-Receiver-\d+\.\d+\.\d+\.apk$' } |
        Sort-Object { [version]($_.BaseName -replace '^DormCast-Receiver-', '') } -Descending | Select-Object -First 1
}
if ($apk) { $names += $apk.Name }
function Get-ReleaseHash([string]$name) {
    (Get-FileHash -LiteralPath (Join-Path $dir $name) -Algorithm SHA256).Hash.ToLowerInvariant()
}
$assets = @(foreach ($name in $names) {
    $file = Get-Item -LiteralPath (Join-Path $dir $name)
    if ($file.Length -le 0) { throw "Empty asset $name" }
    [ordered]@{
        name = $name
        size = $file.Length
        browser_download_url = "https://github.com/DrivingGodJ/DormCast/releases/download/v$version/$name"
        digest = "sha256:$(Get-ReleaseHash $name)"
    }
})
$manifest = [ordered]@{ tag_name = "v$version"; draft = $false; prerelease = $false; importance = $Importance; body = "DormCast $version"; assets = $assets } | ConvertTo-Json -Depth 5
$utf8 = [Text.UTF8Encoding]::new($false)
[IO.File]::WriteAllText("$dir/update.json", $manifest, $utf8)
$names += @("$prefix-source.zip", 'update.json')
if ($IncludePortable) { $names += "$prefix-win-x64.zip" }
$checksums = foreach ($name in $names) { "$(Get-ReleaseHash $name)  $name" }
[IO.File]::WriteAllLines("$dir/SHA256SUMS.txt", $checksums, $utf8)
Write-Host "Packaged $($names.Count) files and SHA256SUMS.txt for v$version."
