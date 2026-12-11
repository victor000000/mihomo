# Validate the published archive in isolation, without touching the live deployment.
[CmdletBinding()]
param([string] $RepositoryRoot, [string] $ArchivePath, [string] $ResultsPath)
$ErrorActionPreference = 'Stop'
if (!$RepositoryRoot) { $RepositoryRoot = Split-Path -Parent $PSScriptRoot }
$workspace = (Resolve-Path $RepositoryRoot).Path
if (!$ArchivePath) { $ArchivePath = Join-Path $workspace 'artifacts/mihomo-toolkit.zip' }
if (!$ResultsPath) { $ResultsPath = Join-Path $workspace "artifacts/test-results/source-export-$($PSVersionTable.PSVersion.Major).xml" }
$export = Join-Path ([IO.Path]::GetTempPath()) ('mihomo-source-' + [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($export)
$oldPathExt = $env:PATHEXT
try {
    # WSL can pass a Linux PATHEXT to Windows; ensure .exe runs synchronously.
    if (($env:PATHEXT -split ';') -notcontains '.EXE') { $env:PATHEXT = '.COM;.EXE;.BAT;.CMD' }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory((Resolve-Path -LiteralPath $ArchivePath).Path, $export)
    if ((Get-Content (Join-Path $export 'VERSION') -Raw).Trim() -ne (Get-Content (Join-Path $workspace 'VERSION') -Raw).Trim()) { throw 'Packaged toolkit version mismatch.' }
    $manifest = ConvertFrom-Json -InputObject (Get-Content -LiteralPath (Join-Path $export 'source-manifest.json') -Raw)
    $manifestPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $manifest) {
        $path = [string]$entry.path
        $segments = $path.Split('/')
        if ($path -match '[:\\]' -or $segments -contains '' -or $segments -contains '.' -or
            $segments -contains '..' -or -not $manifestPaths.Add($path)) {
            throw 'Invalid or duplicate source manifest path.'
        }
    }
    $archivePaths = @(
        Get-ChildItem -LiteralPath $export -File -Recurse -Force | ForEach-Object {
            $relative = $_.FullName.Substring($export.Length + 1).Replace('\', '/')
            if ($relative -ne 'source-manifest.json') { $relative }
        }
    )
    if (-not $manifestPaths.SetEquals([string[]]$archivePaths)) {
        throw 'Source manifest does not match the archive contents.'
    }
    foreach ($entry in $manifest) {
        if ((Get-FileHash -LiteralPath (Join-Path $export $entry.path) -Algorithm SHA256).Hash -ne $entry.sha256) {
            throw 'Packaged source checksum mismatch.'
        }
    }
    foreach ($policy in @('network-architecture.json', 'dispatch-policy.json', 'codex-cloud-tunnel.json', 'mihomo-adapters.json')) {
        $actual = (Get-FileHash -LiteralPath (Join-Path $export "config/$policy")).Hash
        if ($actual -ne (Get-FileHash -LiteralPath (Join-Path $workspace "config/examples/$policy")).Hash) {
            throw "Packaged policy differs from its source example: $policy"
        }
    }
    foreach ($file in @('recover-services.ps1', 'recover-services.vbs', 'runtime/mihomo-supervisor.ps1',
                        'tools/Test-AliyunOutage.ps1', 'tools/Build-OutageConfig.py',
                        'tools/Start-YoutubeWarp.ps1', 'tools/YoutubeWarp.py')) {
        if (!$manifestPaths.Contains($file)) { throw "Packaged recovery file missing: $file" }
    }
    foreach ($path in $manifestPaths) {
        if ($path -match '^(state/|out/|artifacts/|runtime/(?!mihomo-supervisor\.ps1$)|docs/(tasks/|current/HANDOFF\.md$))') {
            throw 'Private deployment material found in the archive.'
        }
    }
    $modules = Join-Path $export '.tools/Modules/Pester'
    $null = New-Item -ItemType Directory -Path $modules -Force
    Copy-Item -LiteralPath (Join-Path $workspace '.tools/Modules/Pester/5.5.0') -Destination $modules -Recurse
    $shellName = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }
    $shell = Join-Path $PSHOME $shellName
    & $shell -NoProfile -NonInteractive -WindowStyle Hidden -File (Join-Path $export 'tools/Invoke-RepoChecks.ps1') -RepoRoot $export -Quiet
    if ($LASTEXITCODE -ne 0) { throw "Packaged source checks failed (exit $LASTEXITCODE; shell $shell)." }
    & $shell -NoProfile -NonInteractive -WindowStyle Hidden -File (Join-Path $export 'tests/Run-Tests.ps1') -CI -Verbosity Normal -ResultsPath $ResultsPath
    if ($LASTEXITCODE -ne 0) { throw 'Packaged source tests failed.' }
    Push-Location $export
    try {
        & python -m unittest discover -s tests/gateway -p 'test_*.py'
        if ($LASTEXITCODE -ne 0) { throw 'Packaged Python tests failed.' }
        & node --test tests/web/dashboard.test.cjs
        if ($LASTEXITCODE -ne 0) { throw 'Packaged dashboard tests failed.' }
    } finally { Pop-Location }
} finally {
    $env:PATHEXT = $oldPathExt
    Remove-Item -LiteralPath $export -Recurse -Force
}
