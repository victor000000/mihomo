param([Parameter(Mandatory)][string]$Candidate, [switch]$PreferWindowsDirect)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = Split-Path -Parent $PSScriptRoot
$runtime = Join-Path $root 'runtime'
$live = Join-Path $runtime 'config.yaml'
$dir = Join-Path $root 'state/jd-handoff'
$controller = 'http://127.0.0.1:9097'
Import-Module (Join-Path $root 'src/NetStack/StateStore.psm1')
Import-Module (Join-Path $root 'src/NetStack/MihomoActivation.psm1')

function Get-MihomoActivationHttpStatus {
    param([string] $Url, [datetime] $Until = [datetime]::MaxValue)

    $retry = $PSBoundParameters.ContainsKey('Until')
    do {
        $remaining = ($Until - [datetime]::UtcNow).TotalMilliseconds
        if ($remaining -le 0) { throw 'Activation acceptance deadline expired.' }
        $request = [Net.HttpWebRequest]::Create($Url)
        $request.Proxy = [Net.WebProxy]::new('http://127.0.0.1:7897')
        $request.Timeout = [int][Math]::Ceiling([Math]::Min([double]12000, [double]$remaining))
        $request.ReadWriteTimeout = $request.Timeout
        $response = $null
        try {
            $response = $request.GetResponse()
            return [int]$response.StatusCode
        } catch {
            $response = $_.Exception.GetBaseException().Response
            if ($response) { return [int]$response.StatusCode }
        } finally {
            if ($response) { $response.Close() }
        }
        # A reload clears route health. Several dials can fail before the first uplink check completes.
        if ($retry) {
            $pauseMs = [Math]::Min(750.0, ($Until - [datetime]::UtcNow).TotalMilliseconds)
            if ($pauseMs -gt 0) { Start-Sleep -Milliseconds ([int]$pauseMs) }
        }
    } while ($retry)
    return 0
}

if (-not (Test-Path -LiteralPath $Candidate -PathType Leaf)) { throw 'Candidate must be a configuration file.' }
$lock = Enter-StateLock -Path (Join-Path $dir 'activation.lock')
$id = (Get-Date -Format yyyyMMdd-HHmmss-fff) + '-' + [guid]::NewGuid().ToString('N')
$staged = Join-Path $dir "candidate-$id.tmp"
$backup = Join-Path $dir "before-handoff-$id.yaml"
$commit = Join-Path $dir "handoff-$id.committed"
$ownerPath = Join-Path $dir 'activation-owner.json'
try {
    Copy-Item -LiteralPath $Candidate -Destination $staged
    $validation = @{
        FilePath = Join-Path $runtime 'mihomo.exe'
        Arguments = '-t -d "{0}" -f "{1}"' -f $runtime, $staged
        StandardOutputPath = Join-Path $dir 'production-validation.log'
        StandardErrorPath = Join-Path $dir 'production-validation.err'
    }
    Invoke-MihomoActivationValidation @validation

    $baseline = Get-MihomoActivationHttpStatus 'https://api.openai.com/v1/models'
    "Model API baseline HTTP $baseline"
    $all = Invoke-MihomoActivationController -Uri "$controller/proxies" -CredentialConfigs @($live)
    $selections = @(Get-MihomoActivationSelections -Proxies $all.proxies)
    Write-AtomicJson -Path "$backup.selections.json" -Value @{ selections = $selections } -ErrorAction Stop
    Copy-Item -LiteralPath $live -Destination $backup
    $hash = (Get-FileHash -LiteralPath $staged -Algorithm SHA256).Hash
    $guard = Join-Path $PSScriptRoot 'Mihomo-RollbackGuard.ps1'
    $shell = Join-Path $env:WINDIR 'System32/WindowsPowerShell/v1.0/powershell.exe'
    $arguments = '--headless "{0}" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{1}" -BackupConfig "{2}" -ExpectedHash "{3}" -CommitFile "{4}"' -f $shell, $guard, $backup, $hash, $commit
    Start-Process (Join-Path $env:WINDIR 'System32/conhost.exe') -WindowStyle Hidden -ArgumentList $arguments | Out-Null

    Write-AtomicJson -Path $ownerPath -Value @{ marker = [IO.Path]::GetFileName($commit); restoring = $false } -ErrorAction Stop
    $acceptUntil = [datetime]::UtcNow.AddSeconds(80)
    $deadline = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(80))
    try {
        $requestOptions = @{ CancellationToken = $deadline.Token; CredentialConfigs = @($live, $backup) }
        Set-MihomoActivationConfig -Source $staged -LiveConfig $live
        $reload = @{ path = $live } | ConvertTo-Json -Compress
        Invoke-MihomoActivationController -Method Put -Uri "$controller/configs" -Body $reload -TimeoutSeconds 30 @requestOptions
        Invoke-MihomoActivationController -Method Put -Uri "$controller/proxies/LOCAL" -Body '{"name":"DISPATCH"}' @requestOptions
        if ($PreferWindowsDirect) {
            $preferred = @{
                DISPATCH = 'WAN-win_turbo_phone'; CHATGPT = 'aliyun-tokyo'; ANTHROPIC = 'aliyun-tokyo'
                GOOGLE = 'aliyun-tokyo'; YOUTUBE = 'aliyun-tokyo'; IB = 'aliyun-tokyo'
                DEV = 'aliyun-tokyo'; ZOOM = 'aliyun-tokyo'; AUTO = 'TOKYO-POOL'
                LINGODA = 'aliyun-tokyo'; PROXY = 'AUTO'
            }
            foreach ($name in $preferred.Keys) {
                $uri = "$controller/proxies/" + [uri]::EscapeDataString($name)
                $current = Invoke-MihomoActivationController -Uri $uri -TimeoutSeconds 3 @requestOptions
                if ($current.type -notin @('Selector', 'Fallback')) { continue }
                if ($current.type -eq 'Fallback' -and ('SERVICE-LA' -in $current.all -or 'SERVICE-TOKYO' -in $current.all)) { continue }
                $selection = $preferred[$name]
                if ($name -in @('LINGODA', 'ZOOM') -and $current.all.Count -gt 0 -and $current.all[0] -like 'WAN-*') {
                    $selection = $current.all[0]
                }
                if ($selection -notin $current.all) { continue }
                $body = @{ name = $selection } | ConvertTo-Json -Compress
                Invoke-MihomoActivationController -Method Put -Uri $uri -Body $body @requestOptions
            }
        }
        foreach ($check in @(@('https://www.google.com/generate_204', 204), @('https://class.lingoda.com/en/diagnostics', 200),
                              @('https://www.youtube.com/generate_204', 204), @('https://api.bilibili.com/x/web-interface/nav', 200),
                              @('https://www.icloud.com/notes/', 200),
                              @('https://appleid.cdn-apple.com/appleauth/static/jsapi/authService.latest.min.js', 200),
                              @('https://learn.lingoda.com/en/account/vocabulary', 200),
                              @('https://chatgpt.com/backend-api/codex/models?client_version=0.0.0', 401))) {
            $deadline.Token.ThrowIfCancellationRequested()
            $code = Get-MihomoActivationHttpStatus $check[0] -Until $acceptUntil
            "After handoff $($check[0]) HTTP $code"
            if ($code -ne $check[1]) { throw 'Connectivity acceptance failed' }
        }
        $deadline.Token.ThrowIfCancellationRequested()
        $code = Get-MihomoActivationHttpStatus 'https://api.openai.com/v1/models' -Until $acceptUntil
        "Model API after handoff HTTP $code"
        if ($code -ne 401) { throw 'Model API connectivity acceptance failed' }
        $deadline.Token.ThrowIfCancellationRequested()
        if ((Get-FileHash -LiteralPath $live -Algorithm SHA256).Hash -ne $hash) { throw 'The live configuration changed during acceptance.' }
        'verified' | Set-Content -LiteralPath $commit
        try {
            $recovery = Join-Path $root 'state/service-recovery'
            [void][IO.Directory]::CreateDirectory($recovery)
            Set-MihomoActivationConfig -Source $staged -LiveConfig (Join-Path $recovery 'last-good.yaml') -DisplacedConfig (Join-Path $recovery 'previous-good.yaml')
        } catch {
            Write-Warning 'The gateway accepted the configuration. Its recovery checkpoint could not be updated.'
        }
        "HANDOFF_COMMITTED backup=$backup"
    } catch {
        $activationError = $_
        try {
            if (Restore-MihomoActivation -LiveConfig $live -BackupConfig $backup -ExpectedHash $hash -OwnerPath $ownerPath -CommitFile $commit -Controller $controller) {
                'rolled back' | Set-Content -LiteralPath $commit
            } else {
                'rollback skipped' | Set-Content -LiteralPath $commit
                Write-Warning 'Rollback skipped because the activation no longer owns the current config.'
            }
        } catch {
            Write-Warning 'Synchronous rollback failed. The detached guard will check ownership and retry.'
        }
        throw $activationError
    } finally {
        $deadline.Dispose()
    }
} finally {
    $lock.Dispose()
    if (Test-Path -LiteralPath $staged) { Remove-Item -LiteralPath $staged -ErrorAction SilentlyContinue }
}
