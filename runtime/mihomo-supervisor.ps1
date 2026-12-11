# Native Mihomo supervisor; no VM or tunnel startup dependency.
# Also keeps the two non-critical sidecars alive (PAC server, diagnostics observer) so a
# post-reboot failure is recorded instead of silently missing. Helper failures never stop
# the proxy itself.
$ErrorActionPreference = 'Continue'

$Dir     = $PSScriptRoot
$Exe     = "$Dir\mihomo.exe"
$Cfg     = "$Dir\config.yaml"
$LogFile = "$Dir\mihomo-supervisor.log"
$Root    = Split-Path $PSScriptRoot -Parent


function Write-SupLog([string]$msg) {
    # The trace is optional: a missing RebootTrace module must not silence the plain log.
    try { Write-RebootTrace $trace 'supervisor-event' @{Message=$msg} } catch { }
    try {
        Add-Content -LiteralPath $LogFile -Encoding UTF8 `
            -Value ('{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg)
    } catch { }
}

# Stops the log from growing without bound across reboots; keeps one previous file.
function Rotate-Log([string]$path,[int]$maxBytes) {
    try {
        if ((Test-Path $path) -and (Get-Item $path).Length -gt $maxBytes) { Move-Item $path "$path.old" -Force }
    } catch { }
}

function Get-PowerShellProcesses {
    try {
        @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction Stop)
    } catch { @() }
}

function Get-HelperProcesses([string]$pattern) {
    @(Get-PowerShellProcesses | Where-Object { $_.CommandLine -and $_.CommandLine -like "*$pattern*" })
}

function Start-HiddenPowerShell([string]$scriptPath,[string]$label) {
    $pwsh = Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'
    if (!(Test-Path -LiteralPath $pwsh)) { $pwsh = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe' }
    try {
        Start-Process "$env:WINDIR\System32\conhost.exe" -WindowStyle Hidden -ArgumentList `
            "--headless `"$pwsh`" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$scriptPath`"" | Out-Null
        Write-SupLog "started $label ($scriptPath)"
        return $true
    } catch {
        Write-SupLog "ERROR: could not start $label : $($_.Exception.Message)"
        return $false
    }
}

$script:lastHelperState = ''
$script:lastPacAttempt  = [datetime]::MinValue
$script:lastDiagAttempt = [datetime]::MinValue
$script:lastYoutubeCheck = [datetime]::MinValue

# Sidecars are recreatable and independent: the PAC server serves phone/hotspot clients, the
# observer writes per-boot JSONL evidence. Neither is required for local proxying to work.
function Ensure-Helpers {
    try {
        if ((Test-Path -LiteralPath (Join-Path $Root 'state\service-recovery\youtube-warp.enabled')) -and
            (Get-Date) - $script:lastYoutubeCheck -ge [TimeSpan]::FromMinutes(2)) {
            $script:lastYoutubeCheck = Get-Date
            [void](Start-HiddenPowerShell (Join-Path $Root 'tools\Start-YoutubeWarp.ps1') 'YouTube fallback check')
        }
        $pacListening = @(Get-NetTCPConnection -State Listen -LocalPort 8080 -ErrorAction SilentlyContinue).Count -gt 0
        $pacCount     = @(Get-HelperProcesses 'Serve-Pac.ps1').Count
        $diagCount    = @(Get-HelperProcesses 'Watch-NetworkDiagnostics.ps1').Count

        if (-not $pacListening) {
            if ((Get-Date) - $script:lastPacAttempt -ge [TimeSpan]::FromSeconds(120)) {
                $script:lastPacAttempt = Get-Date
                if (Start-HiddenPowerShell (Join-Path $Root 'tools\Serve-Pac.ps1') 'PAC server') { $pacCount++ }
            }
        }
        if ($diagCount -eq 0) {
            if ((Get-Date) - $script:lastDiagAttempt -ge [TimeSpan]::FromSeconds(120)) {
                $script:lastDiagAttempt = Get-Date
                [void](Start-HiddenPowerShell (Join-Path $Root 'tools\Watch-NetworkDiagnostics.ps1') 'network diagnostics observer')
            }
        }

        $state = 'pac={0}(listener={1}) diagnostics={2}' -f $pacCount,$pacListening,$diagCount
        if ($state -ne $script:lastHelperState) {
            Write-SupLog "helper state: $state"
            $script:lastHelperState = $state
        }
    } catch {
        Write-SupLog "helper check failed: $($_.Exception.Message)"
    }
}

function Test-SupervisedListener($Listeners) {
    $owners = @($Listeners.OwningProcess | Sort-Object -Unique)
    if ($owners.Count -ne 1 -or 7897 -notin $Listeners.LocalPort -or 9097 -notin $Listeners.LocalPort) { return $false }
    $process = Get-CimInstance Win32_Process -Filter "ProcessId=$($owners[0])" -ErrorAction Stop
    $pattern = '(?i)(?:^|\s)-f\s+"?' + [regex]::Escape($Cfg) + '"?(?:\s|$)'
    return $process.ExecutablePath -eq $Exe -and $process.CommandLine -match $pattern
}

if ($MyInvocation.InvocationName -eq '.') { return }
Import-Module "$PSScriptRoot\..\src\NetStack\RebootTrace.psm1" -Force
$trace=New-RebootTrace $Root 'proxy-supervisor'
Write-SupLog "supervisor start (pid $PID)"
try { Write-SupLog "Windows boot=$((Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('o')); configSHA256=$((Get-FileHash $Cfg).Hash)" } catch { Write-SupLog "Startup metadata unavailable: $($_.Exception.Message)" }

if (-not (Test-Path $Exe)) { Write-SupLog "ERROR: mihomo.exe not found at $Exe"; exit 1 }
if (-not (Test-Path $Cfg)) { Write-SupLog "ERROR: config.yaml not found at $Cfg"; exit 1 }

try {
    $exeVersion = (& $Exe -v 2>&1 | Select-Object -First 1)
    Write-SupLog "mihomo binary: $ExeVersion"
} catch { Write-SupLog "mihomo -v unavailable: $($_.Exception.Message)" }

# The saved native policy can start immediately; health checks select available paths.

$attempt = 0
$lastOwner = ''
$lastDispatchCheck = [datetime]::MinValue
$lastControlCheck = [datetime]::MinValue
Ensure-Helpers
while ($true) {
    try {
        $inUse = @(Get-NetTCPConnection -State Listen -ErrorAction Stop | Where-Object { $_.LocalPort -in 7897,9097 })
        $owned = $inUse.Count -and (Test-SupervisedListener $inUse)
    } catch {
        Write-SupLog 'Could not determine gateway port ownership. Will recheck.'
        Start-Sleep -Seconds 15
        continue
    }
    if ($inUse) {
        $owner = (@($inUse.OwningProcess | Sort-Object -Unique) -join ',')
        $identity = "$owner (both project ports=$owned)"
        if ($identity -ne $lastOwner) {
            Write-SupLog "Gateway listener PID=$identity"
            $lastOwner = $identity
        }
        if (!$owned) { Start-Sleep -Seconds 15; continue }
        if (((Get-Date) - $lastControlCheck).TotalSeconds -ge 60) {
            try { $version = (Invoke-RestMethod 'http://127.0.0.1:9097/version' -TimeoutSec 4).version } catch { $version = "unreachable: $($_.Exception.Message)" }
            Write-SupLog "controller check: $version"
            $lastControlCheck = Get-Date
        }
        if (((Get-Date) - $lastDispatchCheck).TotalSeconds -ge 60) {
            try { & "$PSScriptRoot\..\tools\Start-AdaptiveDispatch.ps1" } catch { Write-SupLog "Adaptive dispatch startup unavailable: $($_.Exception.GetType().Name)" }
            $lastDispatchCheck = Get-Date
        }
        Ensure-Helpers
        Start-Sleep -Seconds 15; continue
    }
    if ($lastOwner) { Write-SupLog "Proxy listener disappeared; previous owner PID=$lastOwner"; $lastOwner = '' }

    $attempt++
    Write-SupLog "starting mihomo (attempt $attempt)"

    Rotate-Log "$Dir\mihomo.log" 20MB
    Rotate-Log "$Dir\mihomo.err" 4MB

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $lineCount = 0
    & $Exe -d $Dir -f $Cfg 2>&1 | ForEach-Object {
        $lineCount++
        if (($lineCount % 128) -eq 0) { Rotate-Log "$Dir\mihomo.log" 20MB }
        try { Add-Content -LiteralPath "$Dir\mihomo.log" -Encoding UTF8 -Value $_ } catch { }
    }
    $sw.Stop()
    Write-SupLog ("mihomo exited code={0} after {1:N0}s; output lines={2}" -f $LASTEXITCODE, $sw.Elapsed.TotalSeconds, $lineCount)

    $wait = [Math]::Min(60, 5 * $attempt)
    Write-SupLog "  retry in ${wait}s"
    Start-Sleep -Seconds $wait
    Ensure-Helpers
}
