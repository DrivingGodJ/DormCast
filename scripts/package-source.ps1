param([switch]$UseGitArchive)
$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$projectRoot = Split-Path -Parent $PSScriptRoot
[xml]$project = Get-Content -LiteralPath (Join-Path $projectRoot 'src/DormCast/DormCast.csproj') -Raw
$version = [string]$project.Project.PropertyGroup.Version
$zipPath=Join-Path $projectRoot "artifacts/DormCast-$version-source.zip"
New-Item -ItemType Directory -Force (Split-Path -Parent $zipPath) | Out-Null
if ($UseGitArchive) {
    # Releases must preserve the macOS symlinks, scripts, Android and CI files from the exact commit.
    & git -C $projectRoot archive --format=zip --prefix=DormCast-source/ -o $zipPath HEAD
    if ($LASTEXITCODE -ne 0) { throw 'Git source archive failed.' }
    return
}
$files=@()
foreach($dir in @('src','tests','scripts','docs','licenses')) {
    $files += Get-ChildItem -LiteralPath (Join-Path $projectRoot $dir) -File -Recurse -Force | Where-Object { $_.FullName -notmatch '[\\/](bin|obj|evidence[^\\/]*)[\\/]' -and $_.Name -notmatch '^(winui-|sync-|features-)?test-report\.md$' }
}
foreach($file in @('.gitignore','global.json','README.md','README.en.md','LICENSE','THIRD-PARTY-NOTICES.md')) { $files+=Get-Item -LiteralPath (Join-Path $projectRoot $file) -Force }
$stream=[IO.File]::Open($zipPath,[IO.FileMode]::Create)
$zip=[IO.Compression.ZipArchive]::new($stream,[IO.Compression.ZipArchiveMode]::Create,$false,[Text.Encoding]::UTF8)
$rootPrefix = $projectRoot.TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar
try {
    foreach($file in $files) {
        $relative=$file.FullName.Substring($rootPrefix.Length).Replace('\','/')
        [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip,$file.FullName,"DormCast-source/$relative",[IO.Compression.CompressionLevel]::Optimal) | Out-Null
    }
}
finally { $zip.Dispose(); $stream.Dispose() }
Write-Output "Packaged $($files.Count) source/docs/license files."
