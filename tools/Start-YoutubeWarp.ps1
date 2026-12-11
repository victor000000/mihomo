# Maintain the loopback bridge only on gateways enrolled with their existing WARP profile.
[CmdletBinding(DefaultParameterSetName='Maintain')]
param([Parameter(ParameterSetName='Enroll')][switch]$Enroll,
      [Parameter(ParameterSetName='Inspect')][switch]$CheckOnly)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$state = Join-Path $root 'state\service-recovery'
$marker = Join-Path $state 'youtube-warp.enabled'
if (!$Enroll -and !(Test-Path -LiteralPath $marker)) {
    if ($CheckOnly) { throw 'The local WARP fallback has not been enrolled.' }
    return
}
$cli = Join-Path $env:ProgramFiles 'Cloudflare\Cloudflare WARP\warp-cli.exe'
$python = Join-Path $env:USERPROFILE '.cache\codex-runtimes\codex-primary-runtime\dependencies\python\pythonw.exe'
$bridge = Join-Path $PSScriptRoot 'YoutubeWarp.py'
$oldMode = $null
$connectedHere = $false
$started = $null
function Invoke-Warp([string[]]$Arguments) {
    $output = & $cli @Arguments
    if ($LASTEXITCODE -ne 0) { throw 'The existing WARP client rejected a local command.' }
    return ($output -join "`n")
}
function Get-LoopbackOwner([int]$Port) {
    $listeners = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
    if (!$listeners.Count) { return $null }
    $pids = @($listeners.OwningProcess | Sort-Object -Unique)
    if ($pids.Count -ne 1 -or @($listeners | Where-Object LocalAddress -notin '127.0.0.1','::1').Count) {
        throw "Local port $Port is shared or exposed outside loopback."
    }
    return $pids[0]
}

$mutex = [Threading.Mutex]::new($false,'Local\MihomoYoutubeWarpStartup')
$held = $false
try {
    try { $held = $mutex.WaitOne(30000) } catch [Threading.AbandonedMutexException] { $held = $true }
    if (!$held) { throw 'Another YouTube fallback startup is in progress.' }
    foreach ($file in $cli,$python,$bridge) {
        if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw 'A local YouTube fallback dependency is missing.' }
    }
    $existing = Get-LoopbackOwner 38467
    if ($existing) {
        $process = Get-CimInstance Win32_Process -Filter "ProcessId=$existing"
        if ($process.ExecutablePath -ne $python -or $process.CommandLine -notlike "*`"$bridge`"*") {
            throw 'A different process owns the YouTube fallback port.'
        }
    }
    $svc = Get-CimInstance Win32_Service -Filter "Name='CloudflareWARP'"
    if (!$svc -or !$svc.ProcessId) { throw 'The Cloudflare WARP service is unavailable.' }
    $upstream = Get-LoopbackOwner 40000
    if ($upstream -and $upstream -ne $svc.ProcessId) { throw 'A different process owns the WARP proxy port.' }
    $settings = Invoke-Warp @('settings')
    if ($CheckOnly) {
        if (!$existing -or !$upstream -or $settings -notmatch '(?im)Mode:\s*(?:WarpProxy|Proxy)\b' -or
            (Invoke-Warp @('status')) -notmatch '(?im)^Status update:\s*Connected') {
            throw 'The enrolled WARP fallback is unavailable.'
        }
        return
    }
    if ($settings -notmatch '(?im)Mode:\s*(?:WarpProxy|Proxy)\b') {
        if (!$Enroll -or $settings -notmatch '(?im)Mode:\s*DnsOverHttps\b' -or
            (Invoke-Warp @('status')) -notmatch '(?im)^Status update:\s*Disconnected') {
            throw 'WARP must have an existing profile in local proxy mode.'
        }
        $oldMode = 'doh'
        $null = Invoke-Warp @('mode','proxy')
    }
    if ((Invoke-Warp @('status')) -notmatch '(?im)^Status update:\s*Connected') {
        $null = Invoke-Warp @('connect')
        $connectedHere = $true
    }
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do {
        $upstream = Get-LoopbackOwner 40000
        if ($upstream -and $upstream -ne $svc.ProcessId) { throw 'Unexpected WARP listener owner.' }
        if ($upstream -and (Invoke-Warp @('status')) -match '(?im)^Status update:\s*Connected') { break }
        if ([DateTime]::UtcNow -ge $until) { throw 'WARP did not connect its local proxy in time.' }
        Start-Sleep -Milliseconds 300
    } while ($true)
    if (!$existing) {
        $info = [Diagnostics.ProcessStartInfo]::new($python,('-I -B "{0}"' -f $bridge))
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $started = [Diagnostics.Process]::Start($info)
        $until = [DateTime]::UtcNow.AddSeconds(8)
        do {
            if ($started.HasExited) { throw 'The YouTube fallback listener exited.' }
            if ((Get-LoopbackOwner 38467) -eq $started.Id) { break }
            if ([DateTime]::UtcNow -ge $until) { throw 'The YouTube fallback listener did not start.' }
            Start-Sleep -Milliseconds 150
        } while ($true)
    }
    if ($Enroll) {
        [void][IO.Directory]::CreateDirectory($state)
        [IO.File]::WriteAllText($marker,'Existing WARP profile, YouTube only.')
    }
} catch {
    if ($started -and !$started.HasExited) { $started.Kill() }
    if ($Enroll -and $connectedHere) { $null = Invoke-Warp @('disconnect') }
    if ($oldMode) { $null = Invoke-Warp @('mode',$oldMode) }
    throw
} finally {
    if ($started) { $started.Dispose() }
    if ($held) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
