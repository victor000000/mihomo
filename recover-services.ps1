# Manual recovery for this provisioned Windows gateway. All dependencies are local.
# Double-click recover-services.vbs in Explorer. Use -CheckOnly in PowerShell for diagnostics.
# state\service-recovery\latest.log records the result. Exit 0 = ready, 1 = partial,
# 2 = offline or repair error, 3 = another run is in progress.
[CmdletBinding(DefaultParameterSetName='Recover')]
param(
    [Parameter(ParameterSetName='Recover')][switch]$CheckOnly,
    [Parameter(Mandatory,ParameterSetName='Probe')][ValidateRange(1,65535)][int]$TestProxyPort,
    [Parameter(ParameterSetName='Probe')][ValidateSet('YOUTUBE')][string]$TestGroup,
    [Parameter(Mandatory,ParameterSetName='Outage')][switch]$TestAliyunOutage,
    [Parameter(ParameterSetName='Outage')][string]$Adapter
)

$ErrorActionPreference = 'Stop'
$runtime = Join-Path $PSScriptRoot 'runtime'
$engine = Join-Path $runtime 'mihomo.exe'
$config = Join-Path $runtime 'config.yaml'
$state = Join-Path $PSScriptRoot 'state\service-recovery'
$activationLock = Join-Path $PSScriptRoot 'state\jd-handoff\activation.lock'
$log = Join-Path $state 'latest.log'
$proxy = '127.0.0.1:7897'
$api = 'http://127.0.0.1:9097'
$inet = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'

function Log([string]$Message) {
    if ($TestProxyPort) { return }
    $line = '{0:HH:mm:ss}  {1}' -f (Get-Date), $Message
    Add-Content -LiteralPath $log -Value $line -Encoding UTF8
    Write-Host $line
}

function New-Client([bool]$UseProxy) {
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $handler.UseProxy = $UseProxy
    if ($UseProxy) { $handler.Proxy = [Net.WebProxy]::new("http://$proxy", $false) }
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(12)
    return $client
}

function Set-ControllerAuth([string]$Path = $config) {
    $control.DefaultRequestHeaders.Authorization = $null
    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    $line = Select-String -LiteralPath $Path -Encoding UTF8 -Pattern '^secret:\s*(.*)$' | Select-Object -First 1
    if (!$line) { return }
    $value = $line.Matches[0].Groups[1].Value.Trim()
    if ($value -match "^'(.*)'\s*(?:#.*)?$") { $value = $Matches[1].Replace("''", "'") }
    elseif ($value.StartsWith('"')) {
        if ($value -notmatch '^("(?:[^"\\]|\\.)*")\s*(?:#.*)?$') { return }
        try { $value = $Matches[1] | ConvertFrom-Json } catch { return }
    }
    else { $value = ($value -replace '\s+#.*$', '').Trim() }
    if ($value) { $control.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $value) }
}

function Get-Api([string]$Path) {
    return ($control.GetStringAsync("$api$Path").GetAwaiter().GetResult() | ConvertFrom-Json)
}

function Get-CoreState {
    $pattern = '(?i)(?:^|\s)-f\s+"?' + [regex]::Escape($config) + '"?(?:\s|$)'
    $cores = @(Get-CimInstance Win32_Process -Filter "Name='mihomo.exe'" | Where-Object {
        $_.ExecutablePath -eq $engine -and $_.CommandLine -match $pattern -and $_.CommandLine -notmatch '(?:^|\s)-t(?:\s|$)'
    })
    $ports = @(Get-NetTCPConnection -State Listen -ErrorAction Stop | Where-Object { $_.LocalPort -in 7897,9097 })
    foreach ($port in $ports) {
        if ($port.OwningProcess -notin @($cores.ProcessId)) {
            return [pscustomobject]@{ Ready=$false; Cores=@(); Blocked="Port $($port.LocalPort) belongs to another process (PID $($port.OwningProcess))." }
        }
    }
    $ready = $false
    if (7897 -in $ports.LocalPort -and 9097 -in $ports.LocalPort -and @($ports.OwningProcess | Sort-Object -Unique).Count -eq 1) {
        $response = $null
        try {
            $response = $control.GetAsync("$api/version").GetAwaiter().GetResult()
        } catch { }
        if ($response) {
            try {
                if ([int]$response.StatusCode -in 401,403) {
                    return [pscustomobject]@{ Ready=$false; Cores=@(); Blocked='The controller rejected the saved credential.' }
                }
                if ($response.IsSuccessStatusCode) {
                    $ready = [bool]($response.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json).version
                }
            } finally { $response.Dispose() }
        }
    }
    return [pscustomobject]@{ Ready=$ready; Cores=$cores; Blocked=$null }
}

function Start-Hidden([string]$File, [string]$Arguments, [switch]$Capture) {
    $info = [Diagnostics.ProcessStartInfo]::new($File, $Arguments)
    $info.WorkingDirectory = $runtime
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $Capture.IsPresent
    $info.RedirectStandardError = $Capture.IsPresent
    return [Diagnostics.Process]::Start($info)
}

function Test-Config([string]$Path) {
    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $p = Start-Hidden $engine ('-t -d "{0}" -f "{1}"' -f $runtime, $Path) -Capture
    try {
        $stdout = $p.StandardOutput.ReadToEndAsync()
        $stderr = $p.StandardError.ReadToEndAsync()
        if (!$p.WaitForExit(15000)) {
            $p.Kill()
            throw 'Gateway configuration validation timed out.'
        }
        # Native diagnostics can contain private configuration values. Use them
        # only to distinguish a parse rejection from a missing asset or I/O error.
        if ($p.ExitCode -ne 0) {
            $diagnostic = $stdout.GetAwaiter().GetResult() + $stderr.GetAwaiter().GetResult()
            if ($diagnostic -notmatch '(?i)yaml:|unmarshal|proxy .+ not found|proxy group .+ not found|proxy group .+ loop') {
                throw 'The engine could not validate the configuration. Check its local dependencies.'
            }
        }
        return ($p.ExitCode -eq 0)
    } finally { $p.Dispose() }
}

function Get-ConfigHash([string]$Path) {
    if (Test-Path -LiteralPath $Path -PathType Leaf) { return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }
    return $null
}

function Test-RecoveryCheckpoint {
    $liveHash = Get-ConfigHash $config
    foreach ($name in 'last-good.yaml','previous-good.yaml') {
        $saved = Join-Path $state $name
        try {
            $hash = Get-ConfigHash $saved
            if ($hash -and ($hash -eq $liveHash -or (Test-Config $saved))) {
                if ($name -eq 'previous-good.yaml') { Log 'Using the previous verified recovery checkpoint.' }
                return $true
            }
        } catch {}
    }
    Log 'A saved recovery checkpoint is missing or could not be validated at either location.'
    return $false
}

function Repair-DiskConfig {
    $original = Get-ConfigHash $config
    if (Test-Config $config) { return $true }
    if ($CheckOnly) { Log 'The on-disk gateway configuration needs repair.'; return $false }
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($activationLock))
    $lock = [IO.File]::Open($activationLock, 'OpenOrCreate', 'ReadWrite', 'None')
    try {
        $copy = Join-Path $runtime ("recovery-" + [Guid]::NewGuid() + '.tmp')
        try {
            $verified = $false
            foreach ($name in 'last-good.yaml','previous-good.yaml') {
                $saved = Join-Path $state $name
                if (!(Test-Path -LiteralPath $saved -PathType Leaf)) { continue }
                try {
                    Copy-Item -LiteralPath $saved -Destination $copy -Force
                    $verified = Test-Config $copy
                } catch { $verified = $false }
                if ($verified) { break }
            }
            if (!$verified) { throw 'No saved local gateway configuration passed validation.' }
            if ((Get-ConfigHash $config) -ne $original) { throw 'The configuration changed during validation. Run recovery again.' }
            if (Test-Path -LiteralPath $config) {
                $bad = Join-Path $state ('invalid-{0:yyyyMMdd-HHmmssfff}.yaml' -f (Get-Date))
                [IO.File]::Replace($copy, $config, $bad)
            } else { [IO.File]::Move($copy, $config) }
        } finally { if (Test-Path -LiteralPath $copy) { Remove-Item -LiteralPath $copy } }
        Set-ControllerAuth
        Log "Restored the locally verified configuration from $name."
        return $true
    } finally { $lock.Dispose() }
}

function Repair-Core {
    Start-Sleep -Seconds 2
    $current = Get-CoreState
    if ($current.Blocked) { throw $current.Blocked }
    if ($current.Ready) { return }
    foreach ($core in $current.Cores) {
        $same = Get-Process -Id $core.ProcessId -ErrorAction SilentlyContinue
        if ($same -and $same.Path -eq $engine -and [Math]::Abs(($same.StartTime - $core.CreationDate).TotalSeconds) -lt 1) {
            Log "Restarting the unresponsive project gateway (PID $($same.Id))."
            $same.Kill()
            if (!$same.WaitForExit(5000)) { throw 'The gateway did not exit in time.' }
        }
    }
    $supervisor = Join-Path $runtime 'mihomo-supervisor.ps1'
    $watcherPattern = '(?i)(?:^|\s)-File\s+"?' + [regex]::Escape($supervisor) + '"?(?:\s|$)'
    $watcher = Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" |
        Where-Object { $_.CommandLine -match $watcherPattern }
    if (!(Test-Path -LiteralPath $supervisor)) {
        (Start-Hidden $engine ('-d "{0}" -f "{1}"' -f $runtime, $config)).Dispose()
        Log 'Started the validated gateway directly because its supervisor file is missing.'
    } elseif (!$watcher) {
        $shell = Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'
        if (!(Test-Path -LiteralPath $shell)) { $shell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe' }
        (Start-Hidden $shell ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $supervisor)).Dispose()
        Log 'Started the local gateway supervisor.'
    }
    $until = (Get-Date).AddSeconds(90)
    do {
        Start-Sleep -Seconds 2
        $current = Get-CoreState
        if ($current.Blocked) { throw $current.Blocked }
        if ($current.Ready) { return }
    } while ((Get-Date) -lt $until)
    throw 'The local gateway did not open both managed ports in time.'
}

$targets = @(
    @{ Name='Codex backend'; Group='CHATGPT'; Url='https://chatgpt.com/backend-api/codex/models?client_version=0.0.0'; Codes=@(401) }
    @{ Name='OpenAI API'; Group='CHATGPT'; Url='https://api.openai.com/v1/models'; Codes=@(401) }
    @{ Name='Bilibili homepage'; Group='BILIBILI'; Url='https://www.bilibili.com/'; Codes=@(200); Media='text/html'; PagePattern='bili-(?:header|layout)|/laputa-home/' }
    @{ Name='Bilibili page script'; Group='BILIBILI-ASSETS'; Url='https://s1.hdslb.com/bfs/seed/jinkela/short/bmg/register/fallback.js'; Codes=@(200); Media=@('application/javascript','text/javascript','application/x-javascript') }
    @{ Name='Bilibili API'; Group='BILIBILI'; Url='https://api.bilibili.com/x/web-interface/nav'; Codes=@(200); Media='application/json' }
    @{ Name='Bilibili media CDN'; Group='BILIBILI-MEDIA'; Url='https://upos-sz-mirrorcos.bilivideo.com/crossdomain.xml'; Codes=@(200) }
    @{ Name='YouTube'; Group='YOUTUBE'; Url='https://www.youtube.com/generate_204'; Codes=@(204) }
    @{ Name='YouTube images'; Group='YOUTUBE'; Url='https://i.ytimg.com/vi/jNQXAC9IVRw/default.jpg'; Codes=@(200); Media='image/jpeg' }
    @{ Name='iCloud Notes'; Group='ICLOUD-WEB'; Url='https://www.icloud.com/notes/'; Codes=@(200); Media='text/html' }
    @{ Name='iCloud sign-in script'; Group='ICLOUD-ASSETS'; Url='https://appleid.cdn-apple.com/appleauth/static/jsapi/authService.latest.min.js'; Codes=@(200); Media=@('application/javascript','text/javascript') }
    @{ Name='Lingoda website'; Group='LINGODA-WEB'; Url='https://www.lingoda.com/en/'; Codes=@(200) }
    @{ Name='Lingoda learner'; Group='LINGODA'; Url='https://learn.lingoda.com/en/account'; Codes=@(200,301,302,303,307,308) }
    @{ Name='Lingoda vocabulary'; Group='LINGODA'; Url='https://learn.lingoda.com/en/account/vocabulary'; Codes=@(200); Media='text/html' }
    @{ Name='Lingoda classroom'; Group='LINGODA-CLASS'; Url='https://class.lingoda.com/en/diagnostics'; Codes=@(200); Media='text/html'; CheckStartup=$true }
)

function Get-ClassroomStartupUri([string]$Html) {
    $fallback = $null
    foreach ($tag in [regex]::Matches($Html, '(?is)<script\b[^>]*?\ssrc\s*=\s*["'']([^"'']+)["'']')) {
        $uri = $null
        if (![uri]::TryCreate([uri]'https://class.lingoda.com/', $tag.Groups[1].Value, [ref]$uri)) { continue }
        if ($uri.Scheme -ne 'https' -or $uri.Host -ne 'class.lingoda.com' -or $uri.Port -ne 443 -or $uri.UserInfo) { continue }
        if ($uri.AbsolutePath -match '^/api/systemConfig(?:\.[\w-]+)*\.js$') { return $uri }
        if (!$fallback -and $uri.AbsolutePath -match '^/assets/[^/]+\.js$') { $fallback = $uri }
    }
    return $fallback
}

function Test-ClassroomStartup($Client, $Content) {
    $asset = $null
    $code = 0
    $valid = $false
    try {
        if ($Content.LoadIntoBufferAsync(1048576).Wait(5000)) {
            $uri = Get-ClassroomStartupUri ($Content.ReadAsStringAsync().GetAwaiter().GetResult())
            if ($uri) {
                $asset = $Client.GetAsync($uri, [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
                $code = [int]$asset.StatusCode
                $valid = $code -eq 200 -and $asset.Content.Headers.ContentType.MediaType -in 'application/javascript','text/javascript'
            }
        }
    } catch {} finally { if ($asset) { $asset.Dispose() } }
    return [pscustomobject]@{ Ok=$valid; HttpStatus=$code }
}

function Test-ClassroomPresentation([switch]$DirectConnection) {
    $socket = [Net.WebSockets.ClientWebSocket]::new()
    $timeout = [Threading.CancellationTokenSource]::new(6000)
    try {
        $socket.Options.Proxy = if ($DirectConnection) { [Net.WebProxy]::new() } else { [Net.WebProxy]::new("http://$proxy", $false) }
        $socket.Options.SetRequestHeader('Origin', 'https://class.lingoda.com')
        $null = $socket.ConnectAsync([uri]'wss://presentation.lingoda.com/', $timeout.Token).GetAwaiter().GetResult()
        return $socket.State -eq [Net.WebSockets.WebSocketState]::Open
    } catch { return $false }
    finally { $socket.Dispose(); $timeout.Dispose() }
}

function New-BilibiliHomepageRequest([uri]$Uri) {
    $message = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, $Uri)
    # Without a user agent the site can return a browser-download page.
    $message.Headers.UserAgent.ParseAdd('MihomoNetworkCheck/1.0')
    $message.Headers.Accept.ParseAdd('text/html')
    return $message
}

function Test-Services($Client, [string]$Mode, [switch]$DirectConnection) {
    $pending = foreach ($t in $targets) {
        $message = $null
        if ($t.PagePattern) {
            $message = New-BilibiliHomepageRequest $t.Url
            $request = $Client.SendAsync($message, [Net.Http.HttpCompletionOption]::ResponseHeadersRead)
        } else {
            $request = $Client.GetAsync($t.Url, [Net.Http.HttpCompletionOption]::ResponseHeadersRead)
        }
        [pscustomobject]@{ Target=$t; Request=$request; Message=$message }
    }
    foreach ($item in $pending) {
        $t = $item.Target
        $ok = $false
        $code = 0
        $startup = $null
        $presentation = $null
        $detail = 'connection failed or timed out'
        try {
            $response = $item.Request.GetAwaiter().GetResult()
            try {
                if ($t.PagePattern) {
                    $origin = [uri]$t.Url
                    $current = $origin
                    for ($hop = 0; $hop -lt 3; $hop++) {
                        if ([int]$response.StatusCode -notin 301,302,303,307,308 -or !$response.Headers.Location) { break }
                        $next = [uri]::new($current, $response.Headers.Location)
                        if ($next.Scheme -ne 'https' -or $next.Host -ne $origin.Host -or $next.Port -ne $origin.Port -or $next.UserInfo) { break }
                        $redirect = New-BilibiliHomepageRequest $next
                        try {
                            $page = $Client.SendAsync($redirect, [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
                        } finally { $redirect.Dispose() }
                        $response.Dispose()
                        $response = $page
                        $current = $next
                    }
                }
                $code = [int]$response.StatusCode
                $ok = $code -in $t.Codes -and (!$t.Media -or $response.Content.Headers.ContentType.MediaType -in $t.Media)
                if ($ok -and $code -ge 300 -and $code -lt 400) {
                    $to = $response.Headers.Location
                    $ok = $false
                    if ($to) {
                        $destination = [uri]::new([uri]$t.Url, $to)
                        $ok = $destination.Scheme -eq 'https' -and $destination.Host -match '(^|\.)lingoda\.com$'
                    }
                }
                $detail = "HTTP $code"
                if ($ok -and $t.PagePattern) {
                    $ok = $false
                    if ($response.Content.LoadIntoBufferAsync(1048576).Wait(10000)) {
                        $ok = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() -match $t.PagePattern
                    }
                    if (!$ok) { $detail += ', homepage markup missing' }
                }
                if ($t.CheckStartup -and $ok) {
                    $startup = Test-ClassroomStartup $Client $response.Content
                    $ok = $startup.Ok
                    $detail += ", startup script HTTP $($startup.HttpStatus)"
                    if ($ok) {
                        $presentation = Test-ClassroomPresentation -DirectConnection:$DirectConnection
                        $ok = $presentation
                        $detail += if ($ok) { ', presentation WebSocket open' } else { ', presentation WebSocket failed' }
                    }
                }
            } finally { $response.Dispose() }
        } catch {} finally {
            if ($item.Message) { $item.Message.Dispose() }
        }
        $status = if ($ok) { 'OK' } else { 'FAILED' }
        Log "$Mode $($t.Name): $detail ($status)"
        $row = [ordered]@{ Name=$t.Name; Group=$t.Group; HttpStatus=$code; Ok=$ok }
        if ($startup) { $row.StartupHttpStatus = $startup.HttpStatus }
        if ($null -ne $presentation) { $row.PresentationConnected = $presentation }
        [pscustomobject]$row
    }
}

function Refresh-Groups($Names) {
    $all = (Get-Api '/proxies').proxies
    $requests = foreach ($n in ($Names | Select-Object -Unique)) {
        $g = $all.PSObject.Properties[$n]
        if (!$g -or $g.Value.type -notin 'Fallback','URLTest' -or !$g.Value.testUrl) { continue }
        $url = [uri]::EscapeDataString([string]$g.Value.testUrl)
        $expected = [uri]::EscapeDataString([string]$g.Value.expectedStatus)
        $path = "$api/group/$([uri]::EscapeDataString($n))/delay?url=$url&expected=$expected&timeout=5500"
        [pscustomobject]@{ Name=$n; Request=$control.GetStringAsync($path) }
    }
    foreach ($r in $requests) {
        try { $null = $r.Request.GetAwaiter().GetResult(); Log "Refreshed $($r.Name) candidates." }
        catch { Log "No confirmed candidate from $($r.Name) during this check." }
    }
}

function Write-Paths {
    try {
        $all = (Get-Api '/proxies').proxies
        foreach ($name in 'PROXY-UPLINK','SERVICE-LA','SERVICE-TOKYO','BILIBILI','BILIBILI-ASSETS','BILIBILI-MEDIA','CHATGPT','YOUTUBE','ICLOUD','ICLOUD-WEB','ICLOUD-ASSETS','LINGODA','LINGODA-UPLINK','LINGODA-CLASS','LINGODA-CLASS-UPLINK') {
            $group = $all.PSObject.Properties[$name]
            if (!$group) { continue }
            $recent = foreach ($leaf in $group.Value.all) {
                $extra = $all.PSObject.Properties[$leaf].Value.extra
                if (!$extra) { continue }
                $test = $extra.PSObject.Properties[[string]$group.Value.testUrl]
                if (!$test -or !$test.Value.alive) { continue }
                $last = $test.Value.history | Select-Object -Last 1
                if ($last.delay -gt 0 -and ([datetimeoffset]::Now - [datetimeoffset]$last.time).TotalSeconds -le 120) { $leaf }
            }
            $passed = if (@($recent).Count) { $recent -join ', ' } else { 'none confirmed' }
            Log "$name selected $($group.Value.now). Recent successful paths: $passed."
        }
    } catch { Log 'Recent per-route measurements are unavailable.' }
}

function Set-ManagedProxy([bool]$Enable) {
    $p = Get-ItemProperty $inet
    if ($p.AutoConfigURL -or ($p.ProxyServer -and $p.ProxyServer -ne $proxy)) {
        Log 'A custom Windows proxy or PAC is configured. Check its selected route.'
        return $false
    }
    if (!$Enable -and $p.ProxyServer -ne $proxy) { return $true }
    if ([bool]$p.ProxyEnable -eq $Enable -and (!$Enable -or $p.ProxyServer -eq $proxy)) { return $true }
    if ($CheckOnly) { Log 'Windows user proxy settings need repair.'; return $false }
    if ($Enable) { Set-ItemProperty $inet -Name ProxyServer -Value $proxy }
    Set-ItemProperty $inet -Name ProxyEnable -Value ([int]$Enable)
    if (!('ServiceRecovery.WinInet' -as [type])) {
        Add-Type -Namespace ServiceRecovery -Name WinInet -MemberDefinition '[System.Runtime.InteropServices.DllImport("wininet.dll")] public static extern bool InternetSetOption(System.IntPtr h, int opt, System.IntPtr b, int len);'
    }
    foreach ($opt in 39,37) { [void][ServiceRecovery.WinInet]::InternetSetOption([IntPtr]::Zero,$opt,[IntPtr]::Zero,0) }
    Log "Windows user proxy enabled=$Enable."
    return $true
}

function Invoke-ServiceRecovery {
    $results = @()
    $ready = $false
    $protected = $true
    $diskReady = $false
    $checkpointReady = $false
    try {
        Set-ControllerAuth
        $current = Get-CoreState
        foreach ($name in 'last-good.yaml','previous-good.yaml') {
            if ($current.Blocked -ne 'The controller rejected the saved credential.') { break }
            $saved = Join-Path $state $name
            if (!(Test-Path -LiteralPath $saved -PathType Leaf)) { continue }
            Set-ControllerAuth $saved
            $current = Get-CoreState
        }
        $ready = $current.Ready
        if ($current.Blocked) { throw $current.Blocked }
        $protected = $false
        $diskReady = Repair-DiskConfig
        if ($diskReady) { $checkpointReady = Test-RecoveryCheckpoint }
        if (!$ready -and !$CheckOnly -and $diskReady) { Repair-Core; $ready = $true }
    } catch {
        Log "Gateway: $($_.Exception.GetBaseException().Message)"
        # Ownership or controller state may have changed while starting the core.
        if (!$ready) { try { $protected = [bool](Get-CoreState).Blocked } catch { $protected = $true } }
    }
    if ($ready) {
        $results = @(Test-Services $localProxy 'Proxy')
        $failed = @($results | Where-Object { !$_.Ok })
        if ($failed.Count -and !$CheckOnly) {
            if ('YOUTUBE' -in $failed.Group -and (Test-Path -LiteralPath (Join-Path $state 'youtube-warp.enabled'))) {
                try { & (Join-Path $PSScriptRoot 'tools\Start-YoutubeWarp.ps1') }
                catch { Log "YouTube WARP fallback: $($_.Exception.GetBaseException().Message)" }
            }
            try {
                Refresh-Groups @('DNS-ALIDNS-UPLINK','DNS-DNSPOD-UPLINK','PROXY-UPLINK')
                Refresh-Groups @('SERVICE-LA','SERVICE-TOKYO')
                # A recovered regional transport can also carry DNS if direct DNS failed.
                Refresh-Groups @('DNS-ALIDNS-UPLINK','DNS-DNSPOD-UPLINK')
                $groups = @($failed.Group)
                if ('ICLOUD-WEB' -in $groups -or 'ICLOUD-ASSETS' -in $groups) { Refresh-Groups @('ICLOUD') }
                if ('LINGODA' -in $groups) { Refresh-Groups @('LINGODA-UPLINK') }
                if ('LINGODA-CLASS' -in $groups) { Refresh-Groups @('LINGODA-CLASS-UPLINK') }
                if ('BILIBILI' -in $groups) { $groups += @('BILIBILI-ASSETS','BILIBILI-MEDIA') }
                Refresh-Groups $groups
            } catch { Log 'The controller became unavailable during route checks.' }
            $results = @(Test-Services $localProxy 'Retest')
        }
        Write-Paths
    }
    $up = @($results | Where-Object Ok).Count
    if ($up) {
        $selected = Set-ManagedProxy $true
        if ($up -eq $targets.Count -and $selected -and $diskReady -and $checkpointReady) { Log 'READY - all service checks passed.'; return 0 }
        Log "PARTIAL - $up/$($targets.Count) proxy checks passed."
        return 1
    } else {
        if (!$ready) { Log 'The local gateway is unavailable.' }
        $native = @(Test-Services $direct 'Direct' -DirectConnection)
        if (@($native | Where-Object Ok).Count) {
            if (!$CheckOnly -and !$protected) { $null = Set-ManagedProxy $false }
            Log 'PARTIAL - direct access is available. Run recovery again after the gateway or an exit returns.'
            return 1
        } else {
            Log 'OFFLINE - no tested route works. Reconnect a working uplink and run recovery again.'
            return 2
        }
    }
}

if ($MyInvocation.InvocationName -eq '.') { return }
if ($TestAliyunOutage) {
    & (Join-Path $PSScriptRoot 'tools\Test-AliyunOutage.ps1') -Adapter $Adapter
    exit $LASTEXITCODE
}
if ($PSCmdlet.ParameterSetName -eq 'Probe') {
    Add-Type -AssemblyName System.Net.Http
    $proxy = "127.0.0.1:$TestProxyPort"
    if ($TestGroup) { $targets = @($targets | Where-Object Group -eq $TestGroup) }
    $client = New-Client $true
    try {
        $rows = @(Test-Services $client 'Isolated proxy')
        ConvertTo-Json -InputObject $rows -Compress
        $passed = @($rows | Where-Object Ok).Count
        if ($passed -eq $targets.Count) { exit 0 }
        if ($passed) { exit 1 }
        exit 2
    } finally { $client.Dispose() }
}
$mutex = [Threading.Mutex]::new($false, 'Local\MihomoManualServiceRecovery')
$held = $false
$exitCode = 2
try {
    try { $held = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held = $true }
    if (!$held) { exit 3 }
    [void][IO.Directory]::CreateDirectory($state)
    "Manual network recovery $(Get-Date -Format o)  CheckOnly=$CheckOnly" | Set-Content -LiteralPath $log -Encoding UTF8
    Add-Type -AssemblyName System.Net.Http
    $control = New-Client $false
    $localProxy = New-Client $true
    $direct = New-Client $false
    $exitCode = Invoke-ServiceRecovery
} catch {
    if ($held -and (Test-Path -LiteralPath $state)) { Log "ERROR - $($_.Exception.GetBaseException().Message)" }
} finally {
    foreach ($client in @($control,$localProxy,$direct)) { if ($client) { $client.Dispose() } }
    if ($held) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
exit $exitCode
