$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'StateStore.psm1')
Add-Type -AssemblyName System.Net.Http

function Invoke-MihomoActivationValidation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $FilePath,
        [string] $Arguments,
        [Parameter(Mandatory)] [string] $StandardOutputPath,
        [Parameter(Mandatory)] [string] $StandardErrorPath,
        [ValidateRange(1, 20000)] [int] $TimeoutMilliseconds = 20000
    )

    $startInfo = [Diagnostics.ProcessStartInfo]::new($FilePath, $Arguments)
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    $stdout = $null
    $stderr = $null
    $outputReader = $null
    $errorReader = $null
    $copies = $null
    $started = $false
    try {
        $stdout = [IO.File]::Create($StandardOutputPath)
        $stderr = [IO.File]::Create($StandardErrorPath)
        $started = $process.Start()
        if (-not $started) { throw 'Configuration validation could not start' }

        $timer = [Diagnostics.Stopwatch]::StartNew()
        $outputReader = $process.StandardOutput
        $errorReader = $process.StandardError
        $copies = [Threading.Tasks.Task[]]@(
            $outputReader.BaseStream.CopyToAsync($stdout)
            $errorReader.BaseStream.CopyToAsync($stderr)
        )
        $remaining = [int][Math]::Max(0, $TimeoutMilliseconds - $timer.ElapsedMilliseconds)
        if (-not $process.WaitForExit($remaining)) { throw 'Configuration validation timed out' }

        $remaining = [int][Math]::Max(0, $TimeoutMilliseconds - $timer.ElapsedMilliseconds)
        if (-not [Threading.Tasks.Task]::WaitAll($copies, $remaining)) { throw 'Configuration validation output capture timed out' }
        if ($process.ExitCode -ne 0) { throw "Configuration validation failed (exit $($process.ExitCode))" }
    } finally {
        try {
            if ($started -and -not $process.HasExited) {
                try { $process.Kill() }
                catch [InvalidOperationException] { if (-not $process.HasExited) { throw } }
                $null = $process.WaitForExit(1000)
            }
            if ($copies) {
                # Retain buffered output on timeout without holding the activation lock indefinitely.
                try { $null = [Threading.Tasks.Task]::WaitAll($copies, 1000) }
                catch [AggregateException] {}
            }
        } finally {
            if ($outputReader) { $outputReader.Dispose() }
            if ($errorReader) { $errorReader.Dispose() }
            if ($stdout) { $stdout.Dispose() }
            if ($stderr) { $stderr.Dispose() }
            $process.Dispose()
        }
    }
}

function Invoke-MihomoActivationController {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [uri] $Uri,
        [ValidateSet('Get', 'Put', 'Delete')] [string] $Method = 'Get',
        [string] $Body,
        [string[]] $CredentialConfigs = @(),
        [ValidateRange(1, 60)] [int] $TimeoutSeconds = 5,
        [Threading.CancellationToken] $CancellationToken = [Threading.CancellationToken]::None
    )

    $limit = [Threading.CancellationTokenSource]::CreateLinkedTokenSource(
        $CancellationToken, [Threading.CancellationToken]::None)
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [Threading.Timeout]::InfiniteTimeSpan
    $request = $null
    $response = $null
    try {
        $limit.CancelAfter($TimeoutSeconds * 1000)
        $limit.Token.ThrowIfCancellationRequested()
        if ($CredentialConfigs.Count -and !$Uri.IsLoopback) { throw 'Controller credentials require a loopback address.' }
        $credentials = [Collections.Generic.List[string]]::new()
        foreach ($path in $CredentialConfigs) {
            if (!(Test-Path -LiteralPath $path -PathType Leaf)) { continue }
            $line = Select-String -LiteralPath $path -Encoding UTF8 -Pattern '^secret:\s*(.*)$' | Select-Object -First 1
            $value = ''
            if ($line) {
                $value = $line.Matches[0].Groups[1].Value.Trim()
                if ($value -match "^'(.*)'\s*(?:#.*)?$") { $value = $Matches[1].Replace("''", "'") }
                elseif ($value -match '^("(?:[^"\\]|\\.)*")\s*(?:#.*)?$') { $value = $Matches[1] | ConvertFrom-Json }
                else { $value = ($value -replace '\s+#.*$', '').Trim() }
            }
            if (!$credentials.Contains($value)) { $credentials.Add($value) }
        }
        if (!$credentials.Count) { $credentials.Add('') }
        foreach ($value in $credentials) {
            if ($request) { $request.Dispose(); $response.Dispose() }
            $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new($Method.ToUpperInvariant()), $Uri)
            if ($value) { $request.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $value) }
            if ($PSBoundParameters.ContainsKey('Body')) {
                $request.Content = [Net.Http.StringContent]::new($Body, [Text.Encoding]::UTF8, 'application/json')
            }
            $pending = $client.SendAsync($request, $limit.Token)
            $pending.Wait($limit.Token)
            $response = $pending.GetAwaiter().GetResult()
            if ([int]$response.StatusCode -notin 401,403) { break }
        }
        $null = $response.EnsureSuccessStatusCode()
        if ($Method -eq 'Get') {
            $json = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            ConvertFrom-Json -InputObject $json
        }
    } catch {
        if ($limit.IsCancellationRequested) {
            throw [TimeoutException]::new('Mihomo controller request deadline expired.', $_.Exception)
        }
        throw
    } finally {
        if ($response) { $response.Dispose() }
        if ($request) { $request.Dispose() }
        $client.Dispose()
        $limit.Dispose()
    }
}

function Wait-MihomoActivationLock {
    [CmdletBinding()]
    [OutputType([IO.FileStream])]
    param(
        [Parameter(Mandatory)] [string] $LockPath,
        [Parameter(Mandatory)] [string] $CommitFile,
        [Parameter(Mandatory)] [string] $LogPath
    )

    $reportedWaiting = $false
    while (-not (Test-Path -LiteralPath $CommitFile)) {
        try {
            return Enter-StateLock -Path $LockPath -TimeoutMilliseconds 5000
        } catch [TimeoutException] {
            if (-not $reportedWaiting) {
                'Detached rollback is waiting for the activation lock.' | Set-Content -LiteralPath $LogPath -ErrorAction SilentlyContinue
                $reportedWaiting = $true
            }
        }
    }
}

function Set-MihomoActivationConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Source,
        [Parameter(Mandatory)] [string] $LiveConfig,
        [string] $DisplacedConfig
    )
    $temporary = "$LiveConfig.activation-$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::Copy($Source, $temporary)
        if ([IO.File]::Exists($LiveConfig)) {
            if ($DisplacedConfig) { [IO.File]::Replace($temporary, $LiveConfig, $DisplacedConfig) }
            else { [IO.File]::Replace($temporary, $LiveConfig, [NullString]::Value) }
        } else { [IO.File]::Move($temporary, $LiveConfig) }
    } finally {
        [IO.File]::Delete($temporary)
    }
}

function Get-MihomoActivationSelections {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [psobject] $Proxies)

    foreach ($property in $Proxies.PSObject.Properties) {
        $proxy = $property.Value
        if ($proxy.type -eq 'Selector' -and $proxy.now) {
            [pscustomobject]@{ group = $property.Name; type = $proxy.type; member = $proxy.now }
        } elseif ($proxy.type -in @('Fallback', 'URLTest') -and $proxy.PSObject.Properties['fixed']) {
            [pscustomobject]@{ group = $property.Name; type = $proxy.type; member = [string]$proxy.fixed }
        }
    }
}

function Restore-MihomoActivation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $LiveConfig,
        [Parameter(Mandatory)] [string] $BackupConfig,
        [Parameter(Mandatory)] [string] $ExpectedHash,
        [Parameter(Mandatory)] [string] $OwnerPath,
        [Parameter(Mandatory)] [string] $CommitFile,
        [Parameter(Mandatory)] [string] $Controller
    )

    # Call only while holding activation.lock. The marker distinguishes
    # generations even when two activations use byte-identical candidates.
    if ((Test-Path -LiteralPath $CommitFile) -or -not (Test-Path -LiteralPath $OwnerPath -PathType Leaf)) {
        return $false
    }

    $owner = Get-Content -LiteralPath $OwnerPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($owner.marker -cne [IO.Path]::GetFileName($CommitFile) -or -not (Test-Path -LiteralPath $LiveConfig -PathType Leaf)) {
        return $false
    }

    $liveHash = (Get-FileHash -LiteralPath $LiveConfig -Algorithm SHA256).Hash
    if ($liveHash -eq $ExpectedHash) {
        # A failed controller reload can leave the backup on disk. Record
        # this phase first so the detached guard can retry that reload.
        $owner.restoring = $true
        Write-AtomicJson -Path $OwnerPath -Value $owner -ErrorAction Stop
        Set-MihomoActivationConfig -Source $BackupConfig -LiveConfig $LiveConfig -DisplacedConfig "$BackupConfig.displaced.yaml"
    } elseif (-not $owner.restoring -or $liveHash -ne (Get-FileHash -LiteralPath $BackupConfig -Algorithm SHA256).Hash) {
        return $false
    }

    $deadline = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(45))
    try {
        $requestOptions = @{ CancellationToken = $deadline.Token; CredentialConfigs = @($LiveConfig, "$BackupConfig.displaced.yaml") }
        $reload = @{ path = $LiveConfig } | ConvertTo-Json -Compress
        Invoke-MihomoActivationController -Method Put -Uri "$Controller/configs" -Body $reload -TimeoutSeconds 30 @requestOptions

        $snapshot = Get-Content -LiteralPath "$BackupConfig.selections.json" -Raw -Encoding UTF8 | ConvertFrom-Json
        [array] $selections = $snapshot.selections
        $failed = 0
        for ($i = 0; $i -lt $selections.Count; $i++) {
            if ($deadline.IsCancellationRequested) {
                $failed += $selections.Count - $i
                break
            }
            $selection = $selections[$i]
            $uri = "$Controller/proxies/" + [uri]::EscapeDataString($selection.group)
            try {
                if ($selection.member) {
                    $body = @{ name = $selection.member } | ConvertTo-Json -Compress
                    Invoke-MihomoActivationController -Method Put -Uri $uri -Body $body @requestOptions
                } else {
                    Invoke-MihomoActivationController -Method Delete -Uri $uri @requestOptions
                }
            } catch {
                $failed++
            }
        }
        if ($failed) {
            Write-Warning "The previous config was reloaded. The controller did not restore $failed saved selections."
        }
        return $true
    } finally {
        $deadline.Dispose()
    }
}

Export-ModuleMember -Function @(
    'Invoke-MihomoActivationValidation'
    'Invoke-MihomoActivationController'
    'Wait-MihomoActivationLock'
    'Set-MihomoActivationConfig'
    'Get-MihomoActivationSelections'
    'Restore-MihomoActivation'
)
