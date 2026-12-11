BeforeAll {
    $root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    $stateModule = Join-Path $root 'src/NetStack/StateStore.psm1'
    $activationModule = Join-Path $root 'src/NetStack/MihomoActivation.psm1'
    Import-Module $stateModule
    Import-Module $activationModule
}

Describe 'Activation rollback ownership' {
    BeforeEach {
        $directory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = [IO.Directory]::CreateDirectory($directory)
        $live = Join-Path $directory 'config.yaml'
        $backup = Join-Path $directory 'before-handoff.yaml'
        $owner = Join-Path $directory 'activation-owner.json'
        $marker = Join-Path $directory 'handoff-original.committed'
        [IO.File]::WriteAllText($backup, 'mode: direct')
        [IO.File]::WriteAllText($live, 'mode: rule')
        Write-AtomicJson -Path "$backup.selections.json" -Value @{ selections = @() }
        Write-AtomicJson -Path $owner -Value @{ marker = [IO.Path]::GetFileName($marker); restoring = $false }
        $restore = @{
            LiveConfig = $live
            BackupConfig = $backup
            ExpectedHash = (Get-FileHash -LiteralPath $live -Algorithm SHA256).Hash
            OwnerPath = $owner
            CommitFile = $marker
            Controller = 'http://controller.invalid'
        }
        $lock = Enter-StateLock -Path (Join-Path $directory 'activation.lock')
        Mock Invoke-MihomoActivationController -ModuleName MihomoActivation {}
    }

    AfterEach {
        if ($lock) { $lock.Dispose() }
    }

    It 'leaves a newer config and controller state intact after an older failure' {
        [IO.File]::WriteAllText($live, 'mode: global')
        Restore-MihomoActivation @restore | Should -BeFalse
        [IO.File]::ReadAllText($live) | Should -Be 'mode: global'
        Should -Invoke Invoke-MihomoActivationController -ModuleName MihomoActivation -Exactly -Times 0
    }

    It 'rejects a stale rollback even when the newer activation used the same YAML' {
        Write-AtomicJson -Path $owner -Value @{ marker = 'handoff-newer.committed'; restoring = $false }
        Restore-MihomoActivation @restore | Should -BeFalse
        [IO.File]::ReadAllText($live) | Should -Be 'mode: rule'
        Should -Invoke Invoke-MihomoActivationController -ModuleName MihomoActivation -Exactly -Times 0
    }

    It 'skips an activation with a completion marker before reloading' {
        [IO.File]::WriteAllText($marker, 'verified')
        Restore-MihomoActivation @restore | Should -BeFalse
        [IO.File]::ReadAllText($live) | Should -Be 'mode: rule'
        Should -Invoke Invoke-MihomoActivationController -ModuleName MihomoActivation -Exactly -Times 0
    }

    It 'replaces the candidate and restores automatic and pinned groups' {
        $proxies = [pscustomobject]@{
            'Auto pool' = [pscustomobject]@{ type = 'Fallback'; now = 'current'; fixed = '' }
            'Pinned pool' = [pscustomobject]@{ type = 'Fallback'; now = 'current'; fixed = 'preferred' }
            'Test pool' = [pscustomobject]@{ type = 'URLTest'; now = 'current'; fixed = '' }
            'Manual pool' = [pscustomobject]@{ type = 'Selector'; now = 'manual' }
            'Balanced pool' = [pscustomobject]@{ type = 'LoadBalance'; now = 'current' }
        }
        $selections = @(Get-MihomoActivationSelections -Proxies $proxies)
        $selections.Count | Should -Be 4
        Write-AtomicJson -Path "$backup.selections.json" -Value @{ selections = $selections }

        Restore-MihomoActivation @restore | Should -BeTrue

        [IO.File]::ReadAllText($live) | Should -Be 'mode: direct'
        Should -Invoke Invoke-MihomoActivationController -ModuleName MihomoActivation -Exactly -Times 5
        Should -Invoke Invoke-MihomoActivationController -ModuleName MihomoActivation -Exactly -Times 1 -ParameterFilter {
            $Method -eq 'Put' -and $Uri.AbsolutePath -eq '/configs' -and
                $TimeoutSeconds -eq 30 -and $CancellationToken.CanBeCanceled
        }
        Should -Invoke Invoke-MihomoActivationController -ModuleName MihomoActivation -Exactly -Times 1 -ParameterFilter {
            $Method -eq 'Delete' -and $Uri.AbsolutePath -eq '/proxies/Auto%20pool'
        }
        Should -Invoke Invoke-MihomoActivationController -ModuleName MihomoActivation -Exactly -Times 1 -ParameterFilter {
            $Method -eq 'Delete' -and $Uri.AbsolutePath -eq '/proxies/Test%20pool'
        }
        Should -Invoke Invoke-MihomoActivationController -ModuleName MihomoActivation -Exactly -Times 1 -ParameterFilter {
            $Method -eq 'Put' -and $Uri.AbsolutePath -eq '/proxies/Pinned%20pool' -and ($Body | ConvertFrom-Json).name -eq 'preferred'
        }
        Should -Invoke Invoke-MihomoActivationController -ModuleName MihomoActivation -Exactly -Times 1 -ParameterFilter {
            $Method -eq 'Put' -and $Uri.AbsolutePath -eq '/proxies/Manual%20pool' -and ($Body | ConvertFrom-Json).name -eq 'manual'
        }
    }

    It 'can retry the controller reload after the same owner restored the backup to disk' {
        Mock Invoke-MihomoActivationController -ModuleName MihomoActivation { throw 'fixture controller unavailable' }
        { Restore-MihomoActivation @restore } | Should -Throw '*fixture controller unavailable*'
        [IO.File]::ReadAllText($live) | Should -Be 'mode: direct'
        (Get-Content -LiteralPath $owner -Raw | ConvertFrom-Json).restoring | Should -BeTrue

        Mock Invoke-MihomoActivationController -ModuleName MihomoActivation {}
        Restore-MihomoActivation @restore | Should -BeTrue
        Should -Invoke Invoke-MihomoActivationController -ModuleName MihomoActivation -Exactly -Times 2
    }
}

Describe 'Activation controller and watchdog deadlines' {
    BeforeEach {
        $directory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = [IO.Directory]::CreateDirectory($directory)
        $lockPath = Join-Path $directory 'activation.lock'
        $commitFile = Join-Path $directory 'handoff-fixture.committed'
        $logPath = "$commitFile.guard.log"
        $held = Enter-StateLock -Path $lockPath
        $guardLock = $null
    }

    AfterEach {
        if ($guardLock) { $guardLock.Dispose() }
        if ($held) { $held.Dispose() }
    }

    It 'times out a request to a controller that accepts TCP without responding' {
        $held.Dispose()
        $held = $null
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $accept = $null
        $job = $null
        try {
            $listener.Start()
            $accept = $listener.AcceptTcpClientAsync()
            $uri = 'http://127.0.0.1:{0}/configs' -f $listener.LocalEndpoint.Port
            $job = Start-Job -ArgumentList $stateModule, $activationModule, $lockPath, $uri -ScriptBlock {
                param($StateModule, $ActivationModule, $LockPath, $Uri)
                $ErrorActionPreference = 'Stop'
                Import-Module $StateModule
                Import-Module $ActivationModule
                $ownerLock = Enter-StateLock -Path $LockPath
                try {
                    Invoke-MihomoActivationController -Method Put -Uri $Uri -Body '{}' -TimeoutSeconds 2
                } catch {
                    $_.Exception.Message
                } finally {
                    $ownerLock.Dispose()
                }
            }
            $null = Wait-Job -Job $job -Timeout 15
            $job.State | Should -Be 'Completed'
            @(Receive-Job $job) | Should -Contain 'Mihomo controller request deadline expired.'
            $accept.Status | Should -Be 'RanToCompletion'
        } finally {
            $listener.Stop()
            if ($accept -and $accept.Status -eq 'RanToCompletion') { $accept.Result.Dispose() }
            if ($job) {
                Stop-Job $job -ErrorAction SilentlyContinue
                Remove-Job $job -Force -ErrorAction SilentlyContinue
            }
        }

        $guardLock = Enter-StateLock -Path $lockPath -TimeoutMilliseconds 1000
        $guardLock.CanWrite | Should -BeTrue
    }

    It 'continues past a lock wait timeout and takes over after the owner releases the file' {
        $script:ownerHandle = $held
        $script:lockAttempts = 0
        Mock Enter-StateLock -ModuleName MihomoActivation {
            $script:lockAttempts++
            if ($script:lockAttempts -eq 1) {
                $script:ownerHandle.Dispose()
                throw [TimeoutException]::new('The fixture owner held the lock during the first wait.')
            }
            [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        }

        $guardLock = Wait-MihomoActivationLock -LockPath $lockPath -CommitFile $commitFile -LogPath $logPath

        $guardLock.CanWrite | Should -BeTrue
        Should -Invoke Enter-StateLock -ModuleName MihomoActivation -Exactly -Times 2 -ParameterFilter {
            $TimeoutMilliseconds -eq 5000
        }
        Get-Content -LiteralPath $logPath -Raw | Should -Match 'waiting for the activation lock'
    }

    It 'disarms the watchdog when a busy owner records completion' {
        $script:completedMarker = $commitFile
        Mock Enter-StateLock -ModuleName MihomoActivation {
            [IO.File]::WriteAllText($script:completedMarker, 'verified')
            throw [TimeoutException]::new('The fixture owner finished during this wait.')
        }

        $guardLock = Wait-MihomoActivationLock -LockPath $lockPath -CommitFile $commitFile -LogPath $logPath

        $guardLock | Should -BeNullOrEmpty
        Should -Invoke Enter-StateLock -ModuleName MihomoActivation -Exactly -Times 1
        $held.CanWrite | Should -BeTrue
    }
}

Describe 'Headless configuration validation' {
    BeforeEach {
        $directory = Join-Path $TestDrive ('validator fixture ' + [guid]::NewGuid().ToString('N'))
        $null = [IO.Directory]::CreateDirectory($directory)
        $fixturePath = Join-Path $directory 'inert validator.ps1'
        $engine = if ($PSVersionTable.PSEdition -eq 'Desktop') { 'powershell.exe' } else { 'pwsh.exe' }
        $validation = @{
            FilePath = Join-Path $PSHOME $engine
            Arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $fixturePath
            StandardOutputPath = Join-Path $directory 'stdout.log'
            StandardErrorPath = Join-Path $directory 'stderr.log'
        }
    }

    It 'captures both streams without blocking a successful child on a full pipe' {
        [IO.File]::WriteAllText($fixturePath, @'
[Console]::Out.Write('o' * 131072)
[Console]::Error.Write('e' * 131072)
exit 0
'@)
        Invoke-MihomoActivationValidation @validation

        ([IO.File]::ReadAllText($validation.StandardOutputPath) -ceq ('o' * 131072)) | Should -BeTrue
        ([IO.File]::ReadAllText($validation.StandardErrorPath) -ceq ('e' * 131072)) | Should -BeTrue
    }

    It 'reports the nonzero exit code after retaining each stream' {
        [IO.File]::WriteAllText($fixturePath, @'
[Console]::Out.Write('fixture stdout')
[Console]::Error.Write('fixture stderr')
exit 7
'@)
        { Invoke-MihomoActivationValidation @validation } | Should -Throw '*validation failed (exit 7)*'

        [IO.File]::ReadAllText($validation.StandardOutputPath) | Should -Be 'fixture stdout'
        [IO.File]::ReadAllText($validation.StandardErrorPath) | Should -Be 'fixture stderr'
    }

    It 'terminates a timed-out child and retains its output' {
        $pidPath = Join-Path $directory 'fixture pid.txt'
        [IO.File]::WriteAllText($fixturePath, @'
param([string] $PidPath)
[Console]::Out.Write('stdout before timeout')
[Console]::Out.Flush()
[Console]::Error.Write('stderr before timeout')
[Console]::Error.Flush()
[IO.File]::WriteAllText($PidPath, [string]$PID)
$stopAt = [DateTime]::UtcNow.AddSeconds(30)
while ([DateTime]::UtcNow -lt $stopAt -and -not [IO.File]::Exists("$PidPath.stop")) {
    Start-Sleep -Milliseconds 50
}
'@)
        $validation.Arguments += ' -PidPath "{0}"' -f $pidPath
        $validation.TimeoutMilliseconds = 5000
        try {
            { Invoke-MihomoActivationValidation @validation } | Should -Throw '*validation timed out*'

            $fixtureProcessId = [int][IO.File]::ReadAllText($pidPath)
            $fixtureProcess = Get-Process -Id $fixtureProcessId -ErrorAction SilentlyContinue
            $fixtureProcess | Should -BeNullOrEmpty
            [IO.File]::ReadAllText($validation.StandardOutputPath) | Should -Be 'stdout before timeout'
            [IO.File]::ReadAllText($validation.StandardErrorPath) | Should -Be 'stderr before timeout'
        } finally {
            [IO.File]::WriteAllText("$pidPath.stop", '')
        }
    }
}
