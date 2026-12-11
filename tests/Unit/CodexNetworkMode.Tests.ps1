BeforeAll {
    $root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    . (Join-Path $root 'tools\CodexNetworkMode.ps1')
}

Describe 'WinINET proxy endpoint parsing' {
    It 'reads the plain host:port form' {
        $e = Resolve-CodexProxyEndpoint -ProxyServer '127.0.0.1:7897'
        $e.HasValue | Should -BeTrue
        $e.Host | Should -Be '127.0.0.1'
        $e.Port | Should -Be 7897
        $e.IsLoopback | Should -BeTrue
    }

    It 'reads the per-protocol list WinINET also stores' {
        $e = Resolve-CodexProxyEndpoint -ProxyServer 'http=127.0.0.1:7897;https=127.0.0.1:7897'
        $e.HasValue | Should -BeTrue
        $e.Host | Should -Be '127.0.0.1'
        $e.Port | Should -Be 7897
    }

    It 'reads a URL form and an explicit port' {
        $e = Resolve-CodexProxyEndpoint -ProxyServer 'http://127.0.0.1:7897'
        $e.Host | Should -Be '127.0.0.1'
        $e.Port | Should -Be 7897
    }

    It 'treats localhost and ::1 as loopback and a remote host as not' {
        (Resolve-CodexProxyEndpoint -ProxyServer 'localhost:7897').IsLoopback | Should -BeTrue
        (Resolve-CodexProxyEndpoint -ProxyServer '[::1]:7897').IsLoopback | Should -BeTrue
        (Resolve-CodexProxyEndpoint -ProxyServer '10.0.0.5:8080').IsLoopback | Should -BeFalse
    }

    It 'reports no value for an empty or unset proxy instead of throwing' {
        (Resolve-CodexProxyEndpoint -ProxyServer '').HasValue | Should -BeFalse
        (Resolve-CodexProxyEndpoint -ProxyServer $null).HasValue | Should -BeFalse
    }
}

Describe 'Codex proxy-path mode' {
    It 'calls a live loopback proxy that carries the API the expected path' {
        $m = Get-CodexProxyMode -ProxyEnable 1 -ProxyServer '127.0.0.1:7897' -PortListening $true -ProxyCarriesApi $true
        $m.Mode | Should -Be 'managed-proxy'
        $m.Healthy | Should -BeTrue
        $m.ExpectProxy | Should -BeTrue
        $m.Port | Should -Be 7897
    }

    It 'calls a configured proxy with nothing listening dead, not healthy' {
        $m = Get-CodexProxyMode -ProxyEnable 1 -ProxyServer '127.0.0.1:7897' -PortListening $false -ProxyCarriesApi $null
        $m.Mode | Should -Be 'proxy-dead'
        $m.Healthy | Should -BeFalse
        $m.ExpectProxy | Should -BeFalse
    }

    It 'calls a listening port that does not carry the API dead' {
        $m = Get-CodexProxyMode -ProxyEnable 1 -ProxyServer '127.0.0.1:7897' -PortListening $true -ProxyCarriesApi $false
        $m.Mode | Should -Be 'proxy-dead'
        $m.Healthy | Should -BeFalse
    }

    It 'stays provisional when the API probe has not run yet' {
        $m = Get-CodexProxyMode -ProxyEnable 1 -ProxyServer '127.0.0.1:7897' -PortListening $true -ProxyCarriesApi $null
        $m.Mode | Should -Be 'managed-proxy'
        $m.Healthy | Should -BeNullOrEmpty
    }

    It 'does not claim a proxy this toolkit does not manage' {
        $m = Get-CodexProxyMode -ProxyEnable 1 -ProxyServer '10.0.0.5:8080' -PortListening $false
        $m.Mode | Should -Be 'external-proxy'
        $m.Healthy | Should -BeNullOrEmpty
    }

    It 'reads a PAC-only configuration as PAC mode' {
        $m = Get-CodexProxyMode -ProxyEnable 0 -ProxyServer '' -AutoConfigUrl 'http://127.0.0.1:8080/proxy.pac'
        $m.Mode | Should -Be 'pac'
    }

    It 'reads the clean direct configuration as direct mode' {
        $m = Get-CodexProxyMode -ProxyEnable 0 -ProxyServer '' -PortListening $false -DirectReachable $true
        $m.Mode | Should -Be 'direct'
        $m.Healthy | Should -BeTrue
        $m.ExpectProxy | Should -BeFalse
    }

    It 'fails direct mode when the raw route does not answer' {
        $m = Get-CodexProxyMode -ProxyEnable 0 -ProxyServer '' -DirectReachable $false
        $m.Mode | Should -Be 'direct'
        $m.Healthy | Should -BeFalse
    }
}

Describe 'private store verdict' {
    It 'calls a store that mirrors the live managed proxy expected, not a trap' {
        $v = Get-CodexStoreVerdict -RecordedProxies @('127.0.0.1:7897') -Mode 'managed-proxy' -ManagedPort 7897
        $v.Verdict | Should -Be 'expected'
    }

    It 'still treats the managed proxy as a trap when no managed proxy is live' {
        $v = Get-CodexStoreVerdict -RecordedProxies @('127.0.0.1:7897') -Mode 'direct' -ManagedPort 7897
        $v.Verdict | Should -Be 'stale'
    }

    It 'treats a different recorded endpoint as stale even under a managed proxy' {
        $v = Get-CodexStoreVerdict -RecordedProxies @('127.0.0.1:1080') -Mode 'managed-proxy' -ManagedPort 7897
        $v.Verdict | Should -Be 'stale'
    }

    It 'treats one foreign endpoint among expected ones as stale' {
        $v = Get-CodexStoreVerdict -RecordedProxies @('127.0.0.1:7897', '10.0.0.5:3128') -Mode 'managed-proxy' -ManagedPort 7897
        $v.Verdict | Should -Be 'stale'
        $v.Matching | Should -Contain '127.0.0.1:7897'
    }

    It 'calls an empty record clean' {
        (Get-CodexStoreVerdict -RecordedProxies @() -Mode 'direct').Verdict | Should -Be 'clean'
        (Get-CodexStoreVerdict -RecordedProxies @('') -Mode 'managed-proxy').Verdict | Should -Be 'clean'
    }
}

Describe 'app-server socket verdict' {
    It 'accepts a socket to the managed port only while that proxy is live' {
        (Get-CodexSocketVerdict -Port 7897 -Mode 'managed-proxy' -ManagedPort 7897).Ok | Should -BeTrue
        (Get-CodexSocketVerdict -Port 7897 -Mode 'managed-proxy' -ManagedPort 7897).Kind | Should -Be 'managed'
    }

    It 'rejects the same socket when the mode says no proxy is serving it' {
        (Get-CodexSocketVerdict -Port 7897 -Mode 'direct' -ManagedPort 7897).Ok | Should -BeFalse
        (Get-CodexSocketVerdict -Port 7897 -Mode 'proxy-dead' -ManagedPort 7897).Ok | Should -BeFalse
    }

    It 'accepts a direct HTTPS socket in direct mode and in managed-proxy mode' {
        (Get-CodexSocketVerdict -Port 443 -Mode 'direct' -ManagedPort 7897).Kind | Should -Be 'direct'
        (Get-CodexSocketVerdict -Port 443 -Mode 'managed-proxy' -ManagedPort 7897).Ok | Should -BeTrue
    }

    It 'does not forbid unrelated ports' {
        (Get-CodexSocketVerdict -Port 9090 -Mode 'managed-proxy' -ManagedPort 7897).Ok | Should -BeTrue
    }
}

Describe 'fix-codex wiring' {
    BeforeAll {
        $script:Script = Get-Content -LiteralPath (Join-Path $root 'fix-codex.ps1') -Raw
    }

    It 'asks the classifier instead of hard-coding one verdict for 7897' {
        $script:Script | Should -Match 'Get-CodexProxyMode'
        $script:Script | Should -Match 'Get-CodexStoreVerdict'
        $script:Script | Should -Match 'Get-CodexSocketVerdict'
    }

    It 'still refuses to guess when the classifier is missing' {
        $script:Script | Should -Match 'CodexNetworkMode\.ps1 is missing'
    }
}
