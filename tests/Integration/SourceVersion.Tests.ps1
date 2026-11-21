BeforeAll {
    $root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    Import-Module "$root\src\NetStack\Repository.psm1" -Force
}
Describe 'Version discovery without Git' {
    BeforeEach {
        $fixture = Join-Path $TestDrive 'source'
        New-Item $fixture -ItemType Directory -Force | Out-Null
        '0.0.3' | Set-Content (Join-Path $fixture 'VERSION')
        'must not publish' | Set-Content (Join-Path $fixture 'private-password.txt')
    }
    It 'includes the toolkit version in a source export' {
        @(Get-RepositoryFile -Root $fixture -WithoutGit) | Should -Contain 'VERSION'
    }
    It 'does not broaden publication to arbitrary root files' {
        $files = @(Get-RepositoryFile -Root $fixture -WithoutGit)
        $files | Should -Not -Contain 'private-password.txt'
        $files.Count | Should -Be 1
    }
}

Describe 'Source archive release checks' {
    BeforeAll {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $validator = Join-Path $root 'tools/Test-SourceBundle.ps1'
    }

    BeforeEach {
        $workspace = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $payload = Join-Path $workspace 'payload'
        $artifacts = Join-Path $workspace 'artifacts'
        $null = New-Item -ItemType Directory -Path $payload, $artifacts -Force
        $version = Join-Path $payload 'VERSION'
        '0.0.3' | Set-Content -LiteralPath $version
        Copy-Item -LiteralPath $version -Destination $workspace
        $entry = @{ path = 'VERSION'; sha256 = (Get-FileHash -LiteralPath $version -Algorithm SHA256).Hash }
        $manifest = Join-Path $payload 'source-manifest.json'
        $archive = Join-Path $artifacts 'mihomo-toolkit.zip'
    }

    It 'rejects a file absent from the manifest' {
        'synthetic payload' | Set-Content -LiteralPath (Join-Path $payload 'unlisted.txt')
        ConvertTo-Json -InputObject @($entry) | Set-Content -LiteralPath $manifest
        [IO.Compression.ZipFile]::CreateFromDirectory($payload, $archive)

        { & $validator -RepositoryRoot $workspace } | Should -Throw '*Source manifest does not match the archive contents*'
    }

    It 'rejects repeated paths in the manifest' {
        ConvertTo-Json -InputObject @($entry, $entry) | Set-Content -LiteralPath $manifest
        [IO.Compression.ZipFile]::CreateFromDirectory($payload, $archive)

        { & $validator -RepositoryRoot $workspace } | Should -Throw '*Invalid or duplicate source manifest path*'
    }
}

Describe 'Release packaging from a Git checkout' {
    It 'includes tracked source and excludes an untracked file in a source directory' -Skip:(-not (Get-Command git -ErrorAction SilentlyContinue)) {
        $work = Join-Path $TestDrive 'checkout'
        $docs = Join-Path $work 'docs'
        $null = New-Item -ItemType Directory -Path $docs -Force
        '0.0.3' | Set-Content -LiteralPath (Join-Path $work 'VERSION')
        'synthetic local notes' | Set-Content -LiteralPath (Join-Path $docs 'local.md')
        & git -C $work init -q
        $LASTEXITCODE | Should -Be 0
        & git -C $work add -- VERSION
        $LASTEXITCODE | Should -Be 0

        $bundle = & (Join-Path $root 'tools/Build-SourceBundle.ps1') -RepositoryRoot $work
        $zip = [IO.Compression.ZipFile]::OpenRead($bundle.Path)
        try {
            $paths = @($zip.Entries.FullName)
            $paths | Should -Contain 'VERSION'
            $paths | Should -Not -Contain 'docs/local.md'
        } finally { $zip.Dispose() }
    }
}
