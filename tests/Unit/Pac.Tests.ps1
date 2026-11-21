BeforeAll {
    $source = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'tools/Serve-Pac.ps1'
}

Describe 'PAC generation from a relocated checkout' {
    It 'reads direct domains from the runtime directory alongside the copied script' {
        $tools = Join-Path $TestDrive 'tools'
        $runtime = Join-Path $TestDrive 'runtime'
        $null = New-Item -ItemType Directory -Path $tools, $runtime
        $script = Join-Path $tools 'Serve-Pac.ps1'
        Copy-Item -LiteralPath $source -Destination $script
        @(
            'rules:'
            '  - DOMAIN-SUFFIX,local.example,LOCAL'
            '  - DOMAIN-SUFFIX,proxied.example,AUTO'
        ) | Set-Content -LiteralPath (Join-Path $runtime 'config.yaml')

        . $script -FunctionsOnly
        $domains = @(Get-DirectDomains)

        $domains | Should -Contain 'local.example'
        $domains | Should -Not -Contain 'proxied.example'
    }
}
