# =============================================================================
#  tools\CodexNetworkMode.ps1 - classify the proxy path Codex is supposed to use.
#
#  Why this file exists (measured 2026-10-30 and again 2026-11-08):
#
#  fix-codex.ps1 was written for one failure mode - the MSIX private store keeps
#  a proxy that nothing is listening on, so every Codex turn dies in SynSent and
#  the window only says "Reconnecting... waiting for network". Its verdicts are
#  written from that assumption:
#
#    * any app-server socket to 127.0.0.1:7897          -> "fail, cached proxy"
#    * an unreadable store (Codex holds User.dat open)  -> "UNKNOWN, not clean"
#
#  Both are wrong while the toolkit is in its normal managed-proxy deployment,
#  where HKCU ProxyEnable=1, ProxyServer=127.0.0.1:7897 and mihomo answers on
#  7897. There, Codex dialling 7897 is the CORRECT path, and the private store
#  mirroring the live system proxy is expected rather than a trap. Measured on
#  this machine:
#
#    * api.openai.com resets on the raw OS route (curl exit 35) and answers
#      through 7897 (HTTP 401) - clearing the store would take Codex off the only
#      working route to its own backend;
#    * docs/verification/2026-10-30.md already records the same conclusion for
#      the read-only run: "7897 answers, so a cached 127.0.0.1:7897 value is a
#      working proxy rather than the SynSent trap".
#
#  So the decision needs the mode, not one assumption. This file owns that
#  decision as three pure functions - no I/O, no process control, no registry
#  writes - which is what makes it testable offline (tests/Unit/CodexNetworkMode.Tests.ps1).
#  fix-codex.ps1 collects the facts and only asks here.
#
#  Modes:
#    managed-proxy   system proxy is on, points at a loopback port this toolkit
#                    owns, the port listens and carries the API -> Codex SHOULD
#                    dial it; a store record for it is expected
#    proxy-dead      system proxy is on but that loopback port does not listen or
#                    does not carry the API -> the SynSent trap; repair needed
#    external-proxy  system proxy points somewhere this toolkit does not manage;
#                    the path is not ours to judge
#    pac             proxy off, AutoConfigURL set; WinINET resolves through PAC
#    direct          proxy off, no PAC; the store must not record a proxy
# =============================================================================

Set-StrictMode -Off

function Resolve-CodexProxyEndpoint {
    <#
      .SYNOPSIS
        Read one WinINET proxy endpoint out of the ProxyServer value.
      .DESCRIPTION
        ProxyServer is not always "host:port". WinINET also stores per-protocol
        lists ("http=127.0.0.1:7897;https=127.0.0.1:7897") and URLs
        ("http://127.0.0.1:7897"), and either can appear in a virtualised store.
        Returns HasValue/Host/Port/IsLoopback/Raw; never throws on junk.
    #>
    [CmdletBinding()]
    param([string] $ProxyServer)

    $result = [pscustomobject]@{ HasValue = $false; Host = $null; Port = $null; IsLoopback = $false; Raw = $ProxyServer }
    if ([string]::IsNullOrWhiteSpace($ProxyServer)) { return $result }

    $candidate = $null
    foreach ($part in ($ProxyServer -split ';')) {
        $token = $part.Trim()
        if (-not $token) { continue }
        # Per-protocol form: drop the "http=" / "https=" / "socks=" prefix.
        $token = $token -replace '^(?i)[a-z]+=', ''
        if ($token) { $candidate = $token; break }
    }
    if (-not $candidate) { return $result }

    $hostName = $null
    $port = $null
    if ($candidate -match '^(?i)(https?)://') {
        $uri = $null
        if ([uri]::TryCreate($candidate, [UriKind]::Absolute, [ref]$uri)) {
            $hostName = $uri.Host
            if ($uri.Port -gt 0) { $port = $uri.Port }
        }
    } elseif ($candidate -match '^\[(?<h>[0-9a-fA-F:]+)\](:(?<p>\d{1,5}))?$') {
        $hostName = $Matches['h']
        if ($Matches['p']) { $port = [int]$Matches['p'] }
    } elseif ($candidate -match '^(?<h>[^:\s]+):(?<p>\d{1,5})$') {
        $hostName = $Matches['h']
        $port = [int]$Matches['p']
    } elseif ($candidate -match '^[^:\s]+$') {
        $hostName = $candidate
    }
    if (-not $hostName) { return $result }

    $loopback = ($hostName -eq 'localhost') -or
                ($hostName -eq '::1') -or
                ($hostName -match '^127(\.\d{1,3}){3}$')
    return [pscustomobject]@{
        HasValue   = $true
        Host       = $hostName
        Port       = $port
        IsLoopback = $loopback
        Raw        = $ProxyServer
    }
}

function Get-CodexProxyMode {
    <#
      .SYNOPSIS
        Turn the proxy facts into one mode, and say whether the path can work.
      .PARAMETER ProxyEnable
        HKCU ProxyEnable (0/1 or $null when unset).
      .PARAMETER ProxyServer
        HKCU ProxyServer, in any WinINET form.
      .PARAMETER AutoConfigUrl
        HKCU AutoConfigURL; a non-empty value with the proxy off means PAC mode.
      .PARAMETER PortListening
        Whether something accepts TCP on the resolved loopback port.
      .PARAMETER ProxyCarriesApi
        The through-the-proxy probe: $true/$false when measured, $null when the
        caller has not probed (the classification then stays provisional).
      .PARAMETER DirectReachable
        The raw-route probe, for direct mode.
      .PARAMETER DefaultPort
        Port assumed when ProxyServer names a host without one (7897 here).
      .OUTPUTS
        Mode, Healthy, ExpectProxy, Host, Port, Reason.
    #>
    [CmdletBinding()]
    param(
        [object] $ProxyEnable,
        [string] $ProxyServer,
        [string] $AutoConfigUrl,
        [bool]   $PortListening = $false,
        [object] $ProxyCarriesApi = $null,
        [object] $DirectReachable = $null,
        [int]    $DefaultPort = 7897
    )

    $enabled = $false
    try { $enabled = ($null -ne $ProxyEnable -and [int]$ProxyEnable -eq 1) } catch { $enabled = $false }
    $hasPac  = -not [string]::IsNullOrWhiteSpace($AutoConfigUrl)
    $endpoint = Resolve-CodexProxyEndpoint -ProxyServer $ProxyServer
    $port = if ($endpoint.Port) { [int]$endpoint.Port } else { $DefaultPort }

    $mode = 'direct'
    $healthy = $null
    $expect = $false
    $reason = ''

    if ($enabled -and $endpoint.HasValue -and $endpoint.IsLoopback) {
        if (-not $PortListening) {
            $mode = 'proxy-dead'
            $healthy = $false
            $expect = $false
            $reason = "the system proxy is on but nothing is listening on $($endpoint.Host):$port"
        } elseif ($null -ne $ProxyCarriesApi -and -not [bool]$ProxyCarriesApi) {
            $mode = 'proxy-dead'
            $healthy = $false
            $expect = $false
            $reason = "the system proxy is on and $($endpoint.Host):$port listens, but that port did not carry the API"
        } elseif ($null -ne $ProxyCarriesApi) {
            $mode = 'managed-proxy'
            $healthy = $true
            $expect = $true
            $reason = "the managed loopback proxy on port $port is listening and carries the API"
        } else {
            $mode = 'managed-proxy'
            $healthy = $null
            $expect = $true
            $reason = "the managed loopback proxy on port $port is listening (offline probes not run yet)"
        }
    } elseif ($enabled -and $endpoint.HasValue) {
        $mode = 'external-proxy'
        $healthy = $null
        $expect = $true
        $reason = "the system proxy points at $($endpoint.Host):$port, which this toolkit does not manage"
    } elseif ($enabled -and -not $endpoint.HasValue) {
        if ($hasPac) {
            $mode = 'pac'
            $expect = $null
            $reason = 'the proxy switch is on but carries no endpoint; the PAC at AutoConfigURL resolves the path'
        } else {
            $mode = 'proxy-dead'
            $healthy = $false
            $reason = 'the system proxy is on but ProxyServer holds no usable endpoint'
        }
    } elseif ($hasPac) {
        $mode = 'pac'
        $expect = $null
        $reason = 'the proxy is switched off but AutoConfigURL is set, so WinINET resolves through PAC'
    } else {
        $mode = 'direct'
        $expect = $false
        if ($null -ne $DirectReachable -and [bool]$DirectReachable) {
            $healthy = $true
            $reason = 'no proxy is configured and the raw OS route answers'
        } elseif ($null -ne $DirectReachable) {
            $healthy = $false
            $reason = 'no proxy is configured and the raw OS route did not answer'
        } else {
            $reason = 'no proxy is configured (raw route not probed yet)'
        }
    }

    return [pscustomobject]@{
        Mode        = $mode
        Healthy     = $healthy
        ExpectProxy = $expect
        Host        = $endpoint.Host
        Port        = $port
        Reason      = $reason
    }
}

function Get-CodexStoreVerdict {
    <#
      .SYNOPSIS
        Judge the proxy values found inside the Codex MSIX Helium store.
      .DESCRIPTION
        clean     no proxy recorded, or nothing readable was supplied
        expected  every recorded endpoint is the live managed proxy of this
                  deployment: the store is mirroring HKCU, not remembering a dead
                  one, and it must be left alone
        stale     a proxy is recorded while no managed proxy is live, or a value
                  that is not the managed proxy is recorded: this is the SynSent
                  trap and the store is what must be cleared
    #>
    [CmdletBinding()]
    param(
        [string[]] $RecordedProxies = @(),
        [string]   $Mode = 'direct',
        [int]      $ManagedPort = 7897
    )

    $values = @($RecordedProxies | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if (-not $values.Count) {
        return [pscustomobject]@{ Verdict = 'clean'; Reason = 'no proxy is recorded'; Matching = @() }
    }

    $matching = @()
    $foreign = @()
    foreach ($value in $values) {
        $endpoint = Resolve-CodexProxyEndpoint -ProxyServer $value
        $isManaged = $Mode -eq 'managed-proxy' -and
                     $endpoint.HasValue -and
                     $endpoint.IsLoopback -and
                     ($null -eq $endpoint.Port -or [int]$endpoint.Port -eq $ManagedPort)
        if ($isManaged) { $matching += $value } else { $foreign += $value }
    }

    if ($Mode -eq 'managed-proxy' -and -not $foreign.Count) {
        return [pscustomobject]@{
            Verdict  = 'expected'
            Reason   = "the store mirrors the live managed proxy on port $ManagedPort"
            Matching = $matching
        }
    }
    return [pscustomobject]@{
        Verdict  = 'stale'
        Reason   = if ($Mode -eq 'managed-proxy') {
                       "the store records a proxy that is not the live managed proxy: $($foreign -join ', ')"
                   } else {
                       "the store records a proxy while the network mode is '$Mode': $($values -join ', ')"
                   }
        Matching = $matching
    }
}

function Get-CodexSocketVerdict {
    <#
      .SYNOPSIS
        Judge one live app-server socket against the current mode.
      .OUTPUTS
        Kind: managed | dead-cached | direct | direct-bypass | other
        Ok:   whether this socket is consistent with the mode
    #>
    [CmdletBinding()]
    param(
        [int]    $Port,
        [string] $Mode = 'direct',
        [int]    $ManagedPort = 7897
    )

    if ($Port -eq $ManagedPort) {
        if ($Mode -eq 'managed-proxy') {
            return [pscustomobject]@{ Kind = 'managed'; Ok = $true; Text = "the managed proxy on port $ManagedPort (the expected path)" }
        }
        return [pscustomobject]@{ Kind = 'dead-cached'; Ok = $false; Text = "port $ManagedPort while the mode is '$Mode' - a cached proxy with no working path behind it" }
    }
    if ($Port -eq 80 -or $Port -eq 443) {
        if ($Mode -eq 'managed-proxy') {
            return [pscustomobject]@{ Kind = 'direct-bypass'; Ok = $true; Text = 'a direct HTTPS/HTTP socket, which a proxy-aware app may still open for bypassed hosts' }
        }
        return [pscustomobject]@{ Kind = 'direct'; Ok = $true; Text = 'a direct HTTPS/HTTP socket' }
    }
    return [pscustomobject]@{ Kind = 'other'; Ok = $true; Text = "port $Port, which neither mode forbids" }
}
