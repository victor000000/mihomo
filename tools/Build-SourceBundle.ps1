[CmdletBinding()]
param(
    [string] $RepositoryRoot,
    [string] $OutputPath,
    [switch] $Force
)

$ErrorActionPreference = 'Stop'
if (!$RepositoryRoot) { $RepositoryRoot = Split-Path -Parent $PSScriptRoot }
$RepositoryRoot = (Resolve-Path -LiteralPath $RepositoryRoot).Path
if (-not $OutputPath) { $OutputPath = Join-Path $RepositoryRoot 'artifacts\mihomo-toolkit.zip' }
$OutputPath = [IO.Path]::GetFullPath($OutputPath)
if (Test-Path -LiteralPath $OutputPath -PathType Container) { throw 'Output path must be a file.' }
if ((Test-Path -LiteralPath $OutputPath) -and -not $Force) { throw 'Output already exists; use -Force to replace the source bundle.' }
Import-Module (Join-Path $PSScriptRoot '..\src\NetStack\Repository.psm1') -Force
$paths = @(Get-RepositoryFile -Root $RepositoryRoot | Where-Object {
    $_ -match '^(src|tools|tests|web)[\\/]' -or
    ($_ -match '^docs[\\/]current[\\/][^\\/]+\.md$' -and $_ -ne 'docs\current\HANDOFF.md') -or
    $_ -match '^[^\\/]+\.(bat|ps1|md|mobileconfig)$' -or
    $_ -in @('VERSION', '.gitignore', '.gitattributes', 'runtime\mihomo-supervisor.ps1', 'recover-services.vbs',
        'docs\README.md', 'docs\verification\2026-11-07-toolkit-0.0.3.md', 'docs\verification\2026-11-07-native-documentation-review.md',
        'config\mihomo-config.template.yaml', 'config\clashmi-recommended-rules.yaml',
        'config\domestic-suffixes.txt', 'config\paid-mix.json', '.github\workflows\ci.yml')
})
$paths = @($paths | Where-Object {
    [IO.Path]::GetExtension($_) -notin @('.exe', '.dll', '.zip', '.nupkg', '.pcap', '.pfx', '.pem', '.key') -and
    $_ -notmatch '(?i)^[^\\/]*(credential|password|secret)[^\\/]*$'
})
if (-not $paths.Count) { throw 'No maintained source files found.' }
$policies = @('mihomo-adapters.json', 'network-architecture.json', 'dispatch-policy.json', 'codex-cloud-tunnel.json')

$stage = Join-Path ([IO.Path]::GetTempPath()) ('mihomo-source-' + [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($stage)
try {
    foreach ($relative in $paths) {
        $source = Join-Path $RepositoryRoot $relative
        if ((Get-Item -LiteralPath $source).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Source bundles cannot include symbolic links.' }
        $target = Join-Path $stage $relative
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
        Copy-Item -LiteralPath $source -Destination $target
    }
    foreach ($name in $policies) {
        $example = Join-Path $RepositoryRoot "config\examples\$name"
        # Keep the examples in the archive so a source-only export can rebuild itself.
        foreach ($relative in @("config\examples\$name", "config\$name")) {
            $target = Join-Path $stage $relative
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
            if ((Get-Item -LiteralPath $example).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'A sample policy must be a regular file.' }
            Copy-Item -LiteralPath $example -Destination $target
            $paths += $relative
        }
    }
    $manifest = @(
        foreach ($relative in $paths) {
            [pscustomobject]@{ path = ($relative -replace '\\', '/'); sha256 = (Get-FileHash -LiteralPath (Join-Path $stage $relative) -Algorithm SHA256).Hash }
        }
    )
    [IO.File]::WriteAllText((Join-Path $stage 'source-manifest.json'), (ConvertTo-Json -InputObject $manifest -Depth 3), [Text.UTF8Encoding]::new($false))
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($OutputPath))
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $temporaryArchive = "$OutputPath.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        # .NET Framework's CreateFromDirectory uses backslashes in ZIP names.
        # The manifest already holds portable paths for Windows and WSL.
        $zip = [IO.Compression.ZipFile]::Open($temporaryArchive, [IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($entryName in (@($manifest.path) + 'source-manifest.json')) {
                $file = Join-Path $stage $entryName
                [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $file, $entryName)
            }
        } finally { $zip.Dispose() }
        Move-Item -LiteralPath $temporaryArchive -Destination $OutputPath -Force:$Force
    } finally { if (Test-Path -LiteralPath $temporaryArchive) { Remove-Item -LiteralPath $temporaryArchive -Force } }
    [pscustomobject]@{ Path = $OutputPath; Files = $paths.Count; DeploymentReady = $false }
} finally {
    Remove-Item -LiteralPath $stage -Recurse -Force
}
