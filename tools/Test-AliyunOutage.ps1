# Isolate one deployed adapter and both lost exits in a fresh loopback-only gateway.
[CmdletBinding()]
param([string]$Adapter)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$state = Join-Path $root 'state\service-recovery'
$id = [Guid]::NewGuid().ToString('N')
$workspace = Join-Path $state "outage-$id"
$relativeStage = "state/service-recovery/outage-$id/profiles"
$stage = Join-Path $root $relativeStage
$reportFile = Join-Path $state ("aliyun-outage-{0:yyyyMMdd-HHmmss}-$id.json" -f (Get-Date))
$cases = @()
$result = 2
$ownsWorkspace = $false

function New-LoopbackPort {
    $socket = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    try { $socket.Start(); return $socket.LocalEndpoint.Port }
    finally { $socket.Stop() }
}

function New-DrillConfigs([int]$Port) {
    # Windows Python with PyYAML or the gateway project's existing WSL environment.
    $argsForBuilder = @('-B','tools/Build-OutageConfig.py','--input','runtime/config.yaml',
        '--stage',$relativeStage,'--port',[string]$Port,'--controller-port',[string]$controllerPort)
    if ($soleAdapter) { $argsForBuilder += @('--sole-adapter',$soleAdapter) }
    $python = Get-Command python.exe -CommandType Application -All -ErrorAction SilentlyContinue |
        Where-Object { $_.Source -notmatch '\\WindowsApps\\' } | Select-Object -First 1
    if ($python) {
        & $python.Source -B -c "import importlib.util,sys;sys.exit(importlib.util.find_spec('yaml') is None)"
        if ($LASTEXITCODE -eq 0) {
            & $python.Source @argsForBuilder
            if ($LASTEXITCODE -ne 0) { throw 'Could not prepare isolated gateway configs.' }
            return
        }
    }
    $wsl = Join-Path $env:WINDIR 'System32\wsl.exe'
    if (!(Test-Path -LiteralPath $wsl)) { throw 'The outage drill requires local Python 3 and PyYAML.' }
    & $wsl --cd $root --exec python3 @argsForBuilder
    if ($LASTEXITCODE -ne 0) { throw 'Could not prepare isolated configs with the local WSL Python and PyYAML.' }
}

function Get-WarpSelection([string]$Directory, [int]$Owner) {
    $settings = Get-Content -Raw -LiteralPath (Join-Path $Directory 'config.json') | ConvertFrom-Json
    $listening = @(Get-NetTCPConnection -LocalPort $controllerPort -State Listen -ErrorAction SilentlyContinue)
    if ($listening.Count -ne 1 -or $listening[0].OwningProcess -ne $Owner -or $listening[0].LocalAddress -ne '127.0.0.1') {
        throw 'The isolated failover controller could not be verified.'
    }
    Add-Type -AssemblyName System.Net.Http
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false
    $http = [Net.Http.HttpClient]::new($handler)
    try {
        $http.Timeout = [TimeSpan]::FromSeconds(12)
        $http.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer',$settings.secret)
        $base = "http://127.0.0.1:$controllerPort"
        $group = $settings.'proxy-groups' | Where-Object name -eq 'YOUTUBE'
        $query = 'url={0}&expected={1}&timeout=5500' -f [uri]::EscapeDataString($group.url),$group.'expected-status'
        $selections = @(for ($attempt = 1; $attempt -le 2; $attempt++) {
            try { $null = $http.GetStringAsync("$base/group/YOUTUBE/delay?$query").GetAwaiter().GetResult() } catch {}
            $actual = $http.GetStringAsync("$base/proxies/YOUTUBE").GetAwaiter().GetResult() | ConvertFrom-Json
            $actual.now
            if ($actual.now -eq 'YOUTUBE-WARP') { break }
            if ($attempt -eq 1) { Start-Sleep -Milliseconds 500 }
        })
        return [pscustomobject]@{ Selected=$selections[-1]; Attempts=$selections }
    } finally { $http.Dispose() }
}

function Test-OneAdapter($Spec, [int]$Port) {
    $row = [ordered]@{ scope=$Spec.scope; adapter=$Spec.adapter; state='error'; independentRemotePaths=$Spec.independentRemotePaths
        includesWindowsWarp=$Spec.includesWindowsWarp; checks=@() }
    if ($Spec.scope -eq 'adapter') {
        $nic = Get-NetAdapter -Physical | Where-Object Name -eq $Spec.adapter | Select-Object -First 1
        if (!$nic -or $nic.Status -ne 'Up') { $row.state = 'unavailable'; return [pscustomobject]$row }
    }
    $dir = Join-Path $stage $Spec.directory
    $info = [Diagnostics.ProcessStartInfo]::new((Join-Path $root 'runtime\mihomo.exe'),
        ('-d "{0}" -f "{1}"' -f $dir,(Join-Path $dir 'config.json')))
    $info.WorkingDirectory = $dir
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $core = [Diagnostics.Process]::Start($info)
    try {
        if ($Spec.includesWindowsWarp) { & (Join-Path $PSScriptRoot 'Start-YoutubeWarp.ps1') -CheckOnly }
        # Drain private native diagnostics without including them in the receipt.
        $null = $core.StandardOutput.ReadToEndAsync()
        $null = $core.StandardError.ReadToEndAsync()
        $until = [DateTime]::UtcNow.AddSeconds(15)
        do {
            $listener = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
            if ($listener.Count) {
                if (@($listener | Where-Object { $_.OwningProcess -ne $core.Id -or $_.LocalAddress -notin '::1','127.0.0.1' }).Count) {
                    throw 'The probe port is shared or belongs to a different process.'
                }
                break
            }
            if ($core.HasExited) { throw 'The isolated gateway exited before its listener opened.' }
            Start-Sleep -Milliseconds 150
        } while ([DateTime]::UtcNow -lt $until)
        if (!$listener.Count) { throw 'The isolated gateway did not open its listener.' }
        if ($Spec.scope -eq 'windows-warp') {
            $selection = Get-WarpSelection $dir $core.Id
            $row.selected = $selection.Selected
            $row.selectionAttempts = $selection.Attempts
        }
        $probe = @{ TestProxyPort=$Port }
        if ($Spec.scope -eq 'windows-warp') { $probe.TestGroup = 'YOUTUBE' }
        $payload = & (Join-Path $root 'recover-services.ps1') @probe
        $rows = ConvertFrom-Json -InputObject $payload
        if (!$rows.Count -or $core.HasExited) { throw 'The isolated gateway did not complete the service probes.' }
        # PS 5.1 adds an adapted Count property to an array returned by
        # ConvertFrom-Json. Re-enumerate to keep the receipt's checks a JSON array.
        if ($Spec.includesWindowsWarp) { & (Join-Path $PSScriptRoot 'Start-YoutubeWarp.ps1') -CheckOnly }
        if ($Spec.scope -eq 'adapter' -and $Spec.includesWindowsWarp) {
            $up = @(Get-NetAdapter -Physical | Where-Object Status -eq 'Up')
            if ($up.Count -ne 1 -or $up[0].Name -ne $Spec.adapter) { throw 'The physical uplinks changed during the WARP check.' }
        }
        $row.checks = @($rows | ForEach-Object { $_ })
        $row.state = if (@($rows | Where-Object { !$_.Ok }).Count) { 'failed' } else { 'passed' }
        if ($Spec.scope -eq 'windows-warp' -and $row.selected -ne 'YOUTUBE-WARP') { $row.state = 'failed' }
    } catch {
        $row.error = $_.Exception.GetBaseException().Message
    } finally {
        try { if (!$core.HasExited) { $core.Kill(); $core.WaitForExit() } } finally { $core.Dispose() }
    }
    return [pscustomobject]$row
}

function Get-DrillExitCode($Cases) {
    $tested = @($Cases | Where-Object { $_.state -ne 'unavailable' })
    if (@($tested | Where-Object scope -eq 'adapter').Count -and !@($tested | Where-Object { $_.state -ne 'passed' }).Count) { return 0 }
    if (@($tested | Where-Object { $_.state -in 'passed','failed' } | ForEach-Object { $_.checks } | Where-Object Ok).Count) { return 1 }
    return 2
}

if ($MyInvocation.InvocationName -eq '.') { return }
$report = [ordered]@{ schemaVersion=1; testedAt=[DateTimeOffset]::Now.ToString('o'); cases=@() }
[void][IO.Directory]::CreateDirectory($state)
Push-Location $root
try {
    $null = New-Item -ItemType Directory -Path $workspace -ErrorAction Stop
    $ownsWorkspace = $true
    $port = New-LoopbackPort
    do { $controllerPort = New-LoopbackPort } while ($controllerPort -eq $port)
    $report.configSha256 = (Get-FileHash -LiteralPath 'runtime/config.yaml').Hash
    $up = @(Get-NetAdapter -Physical | Where-Object Status -eq 'Up')
    $soleAdapter = $null
    if ($up.Count -eq 1) {
        try { & (Join-Path $PSScriptRoot 'Start-YoutubeWarp.ps1') -CheckOnly; $soleAdapter = $up[0].Name } catch {}
    }
    New-DrillConfigs $port
    $specs = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $stage 'cases.json') | ConvertFrom-Json
    if ($Adapter -and $Adapter -notin $specs.adapter) { throw 'No deployed adapter matched the requested alias.' }
    $specs = @($specs | Where-Object { !$Adapter -or $_.adapter -eq $Adapter -or $_.scope -eq 'windows-warp' })
    if (!$specs.Count) { throw 'No deployed adapter matched the requested alias.' }
    foreach ($spec in $specs) {
        $case = Test-OneAdapter $spec $port
        $cases += $case
        $passed = @($case.checks | Where-Object Ok).Count
        $label = if ($case.adapter) { $case.adapter } else { 'Windows WARP (YouTube)' }
        Write-Host "$label  $($case.state)  $passed/$($case.checks.Count) checks"
    }
    $result = Get-DrillExitCode $cases
    if ((Get-FileHash -LiteralPath 'runtime/config.yaml').Hash -ne $report.configSha256) {
        throw 'The installed configuration changed while the drill was in progress. Rerun the drill.'
    }
} catch {
    $report.error = $_.Exception.GetBaseException().Message
    Write-Warning $report.error
    $result = 2
} finally {
    Pop-Location
    if ($ownsWorkspace) { Remove-Item -LiteralPath $workspace -Recurse -Force }
    $report.cases = $cases
    $report.exitCode = $result
    $report | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $reportFile -Encoding UTF8
    Write-Host "Outage test report  $reportFile"
}
exit $result
