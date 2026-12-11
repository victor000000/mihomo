BeforeAll {
    $script:RecoverySource = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'recover-services.ps1'
}

Describe 'Aliyun outage reporting' {
    BeforeAll {
        . (Join-Path (Split-Path $RecoverySource) 'tools\Test-AliyunOutage.ps1')
    }
    It 'requires a tested adapter for a complete result' {
        $missing = [pscustomobject]@{scope='adapter';state='unavailable';checks=@()}
        $warp = [pscustomobject]@{scope='windows-warp';state='passed';checks=@([pscustomobject]@{Ok=$true})}
        Get-DrillExitCode @($missing) | Should -Be 2
        Get-DrillExitCode @($missing,$warp) | Should -Be 1
        $partial = [pscustomobject]@{scope='adapter';state='failed';checks=@([pscustomobject]@{Ok=$true})}
        Get-DrillExitCode @($partial,$warp) | Should -Be 1
        $partial.state = 'passed'
        Get-DrillExitCode @($partial,$warp) | Should -Be 0
    }
    It 'does not count checks invalidated by a lost listener' {
        $invalid = [pscustomobject]@{scope='adapter';state='error';checks=@([pscustomobject]@{Ok=$true})}
        Get-DrillExitCode @($invalid) | Should -Be 2
    }
}

Describe 'Recovery launcher and supervisor boundaries' {
    It 'returns each child recovery result through the headless launcher' {
        $fixture = Join-Path $TestDrive "launcher's folder"
        [void][IO.Directory]::CreateDirectory($fixture)
        $launcher = Join-Path $fixture 'recover-services.vbs'
        Copy-Item -LiteralPath (Join-Path (Split-Path $RecoverySource) 'recover-services.vbs') -Destination $launcher
        $stub = 'param([switch]$CheckOnly); if (!$CheckOnly) { exit 99 }; exit [int]([IO.File]::ReadAllText((Join-Path $PSScriptRoot "code")))'
        [IO.File]::WriteAllText((Join-Path $fixture 'recover-services.ps1'), $stub)
        foreach ($code in 0,1,2,3) {
            [IO.File]::WriteAllText((Join-Path $fixture 'code'), [string]$code)
            $info = [Diagnostics.ProcessStartInfo]::new((Join-Path $env:WINDIR 'System32/cscript.exe'), ('//B //NoLogo "{0}" /check' -f $launcher))
            $info.UseShellExecute = $false
            $info.CreateNoWindow = $true
            $p = [Diagnostics.Process]::Start($info)
            try {
                $p.WaitForExit(15000) | Should -BeTrue
                $p.ExitCode | Should -Be $code
            } finally { $p.Dispose() }
        }
    }

    It 'reports a missing PowerShell script while preserving the last recovery run' {
        $fixture = Join-Path $TestDrive 'launcher'
        $reports = Join-Path $fixture 'state/service-recovery'
        [void][IO.Directory]::CreateDirectory($reports)
        $launcher = Join-Path $fixture 'recover-services.vbs'
        Copy-Item -LiteralPath (Join-Path (Split-Path $RecoverySource) 'recover-services.vbs') -Destination $launcher
        $latest = Join-Path $reports 'latest.log'
        [IO.File]::WriteAllText($latest, 'previous fixture run')
        $info = [Diagnostics.ProcessStartInfo]::new((Join-Path $env:WINDIR 'System32/cscript.exe'), ('//B //NoLogo "{0}"' -f $launcher))
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $p = [Diagnostics.Process]::Start($info)
        try {
            $p.WaitForExit(5000) | Should -BeTrue
            $p.ExitCode | Should -Be 2
        } finally { $p.Dispose() }
        (Get-Content -LiteralPath (Join-Path $reports 'launcher-error.log') -Raw) | Should -Match 'Missing recover-services.ps1'
        [IO.File]::ReadAllText($latest) | Should -Be 'previous fixture run'
    }

    It 'permits supervision only when both ports belong to the same project core' {
        $supervisor = Join-Path $TestDrive 'mihomo-supervisor.ps1'
        Copy-Item -LiteralPath (Join-Path (Split-Path $RecoverySource) 'runtime/mihomo-supervisor.ps1') -Destination $supervisor
        . $supervisor
        $ports = @([pscustomobject]@{ LocalPort=7897; OwningProcess=42 }, [pscustomobject]@{ LocalPort=9097; OwningProcess=42 })
        Mock Get-CimInstance { [pscustomobject]@{ ExecutablePath=$Exe; CommandLine=('mihomo -f "{0}"' -f $Cfg) } }
        Test-SupervisedListener $ports | Should -BeTrue
        $ports[0].OwningProcess = 43
        Test-SupervisedListener $ports | Should -BeFalse
        $ports[0].OwningProcess = 42
        Mock Get-CimInstance { [pscustomobject]@{ ExecutablePath=$Exe; CommandLine='mihomo -f "other.yaml"' } }
        Test-SupervisedListener $ports | Should -BeFalse
        Test-SupervisedListener @($ports[0]) | Should -BeFalse
    }
}

Describe 'Manual network recovery' {
    BeforeEach {
        $caseRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($caseRoot)
        $fixtureScript = Join-Path $caseRoot 'recover-services.ps1'
        Copy-Item -LiteralPath $RecoverySource -Destination $fixtureScript
        . $fixtureScript
        foreach ($path in @($config,$state,$activationLock)) {
            if (!$path.StartsWith("$caseRoot\", [StringComparison]::OrdinalIgnoreCase)) { throw 'Recovery fixture path escaped TestDrive.' }
        }
        $inet = 'TestDrive:\no-registry-access'
        Mock Start-Hidden { throw 'Native process launch is outside this fixture.' }
        [void][IO.Directory]::CreateDirectory($runtime)
        [void][IO.Directory]::CreateDirectory($state)
        Mock Log {}
        Mock Set-ControllerAuth {}
    }

    It 'checks the rendered-homepage markup after a Bilibili redirect to <Location>' -TestCases @(
        @{ Location='/zh-Hans'; Body='<div class="bili-layout">'; Expected=$true; Requests=2 }
        @{ Location='/blackboard/upgrade'; Body='<title>Browser download</title>'; Expected=$false; Requests=2 }
        @{ Location='https://other.example/zh-Hans'; Body=''; Expected=$false; Requests=1 }
    ) {
        param($Location,$Body,$Expected,$Requests)
        Add-Type -AssemblyName System.Net.Http
        $targets = @($targets | Where-Object Name -eq 'Bilibili homepage')
        $redirect = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::Found)
        $redirect.Headers.Location = [uri]::new($Location, [UriKind]::RelativeOrAbsolute)
        $page = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::OK)
        $page.Content = [Net.Http.StringContent]::new($Body, [Text.Encoding]::UTF8, 'text/html')
        $client = [pscustomobject]@{ Replies=[Collections.Queue]::new(); Sent=[Collections.Generic.List[string]]::new() }
        $client.Replies.Enqueue($redirect)
        $client.Replies.Enqueue($page)
        $client | Add-Member ScriptMethod SendAsync {
            param($message,$completion)
            $this.Sent.Add($message.Headers.UserAgent.ToString())
            $task = [Threading.Tasks.TaskCompletionSource[Net.Http.HttpResponseMessage]]::new()
            $task.SetResult($this.Replies.Dequeue())
            return $task.Task
        }
        try {
            $row = Test-Services $client 'Fixture'
            $row.Ok | Should -Be $Expected
            $client.Sent.Count | Should -Be $Requests
            foreach ($agent in $client.Sent) { $agent | Should -Be 'MihomoNetworkCheck/1.0' }
        } finally {
            while ($client.Replies.Count) { $client.Replies.Dequeue().Dispose() }
        }
    }

    It 'checks the startup script actually advertised by the classroom' {
        $html = '<script src="/assets/index-new.js"></script><script src="/api/systemConfig.456.js"></script>'
        (Get-ClassroomStartupUri $html).AbsoluteUri | Should -Be 'https://class.lingoda.com/api/systemConfig.456.js'
        $html = '<script src="//unrelated.example/assets/index.js"></script><script src="/assets/index-v2.js"></script>'
        (Get-ClassroomStartupUri $html).AbsolutePath | Should -Be '/assets/index-v2.js'
        Get-ClassroomStartupUri '<script src="http://class.lingoda.com/api/systemConfig.js"></script>' | Should -BeNullOrEmpty
    }

    It 'reports a classroom outage when only its presentation socket fails' {
        Add-Type -AssemblyName System.Net.Http
        $targets = @($targets | Where-Object CheckStartup -eq $true)
        $request = [pscustomobject]@{}
        $request | Add-Member ScriptMethod GetAwaiter { return $this }
        $request | Add-Member ScriptMethod GetResult {
            $result = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::OK)
            $result.Content = [Net.Http.StringContent]::new('classroom', [Text.Encoding]::UTF8, 'text/html')
            return $result
        }
        $client = [pscustomobject]@{ Request=$request }
        $client | Add-Member ScriptMethod GetAsync { return $this.Request }
        Mock Test-ClassroomStartup { [pscustomobject]@{ Ok=$true; HttpStatus=200 } }
        Mock Test-ClassroomPresentation { return [bool]$DirectConnection }
        $row = Test-Services $client 'Isolated proxy'
        $row.StartupHttpStatus | Should -Be 200
        $row.PresentationConnected | Should -BeFalse
        $row.Ok | Should -BeFalse
        (Test-Services $client 'Direct' -DirectConnection).Ok | Should -BeTrue
    }

    It 'keeps the invalid input and restores the exact validated backup' {
        [IO.File]::WriteAllText($config, 'invalid')
        [IO.File]::WriteAllText((Join-Path $state 'last-good.yaml'), 'good')
        Mock Test-Config { [IO.File]::ReadAllText($Path) -eq 'good' }
        Repair-DiskConfig | Should -BeTrue
        [IO.File]::ReadAllText($config) | Should -Be 'good'
        $bad = @(Get-ChildItem $state -Filter 'invalid-*.yaml')
        $bad.Count | Should -Be 1
        [IO.File]::ReadAllText($bad[0].FullName) | Should -Be 'invalid'
    }

    It 'preserves the live file when validation cannot finish' {
        [IO.File]::WriteAllText($config, 'untested')
        Mock Test-Config { throw 'validation timed out' }
        { Repair-DiskConfig } | Should -Throw '*timed out*'
        [IO.File]::ReadAllText($config) | Should -Be 'untested'
    }

    It 'reports a missing checkpoint and accepts a byte-identical validated copy' {
        [IO.File]::WriteAllText($config, 'valid fixture')
        Mock Test-Config { throw 'An identical validated file should not be parsed twice.' }
        Test-RecoveryCheckpoint | Should -BeFalse
        Copy-Item -LiteralPath $config -Destination (Join-Path $state 'last-good.yaml')
        Test-RecoveryCheckpoint | Should -BeTrue
        Should -Invoke Test-Config -Times 0
    }

    It 'recovers from the previous accepted configuration when both newer files are invalid' {
        [IO.File]::WriteAllText($config, 'broken live')
        $primary = Join-Path $state 'last-good.yaml'
        [IO.File]::WriteAllText($primary, 'broken backup')
        [IO.File]::WriteAllText((Join-Path $state 'previous-good.yaml'), 'verified previous')
        Mock Test-Config { [IO.File]::ReadAllText($Path) -eq 'verified previous' }
        Repair-DiskConfig | Should -BeTrue
        [IO.File]::ReadAllText($config) | Should -Be 'verified previous'
        [IO.File]::ReadAllText($primary) | Should -Be 'broken backup'
        Test-RecoveryCheckpoint | Should -BeTrue
    }

    It 'preserves an edit made while validating the recovery copy' {
        [IO.File]::WriteAllText($config, 'invalid')
        [IO.File]::WriteAllText((Join-Path $state 'last-good.yaml'), 'good')
        Mock Test-Config {
            if ($Path -eq $config) { return $false }
            [IO.File]::WriteAllText($config, 'newer')
            return $true
        }
        { Repair-DiskConfig } | Should -Throw '*changed during validation*'
        [IO.File]::ReadAllText($config) | Should -Be 'newer'
    }

    It 'probes direct access and leaves other owners and Windows proxy settings alone' {
        Mock Get-CoreState { [pscustomobject]@{ Ready=$false; Blocked='Foreign listener'; Cores=@() } }
        Mock Test-Services { [pscustomobject]@{ Group='BILIBILI'; Ok=$true } }
        Mock Repair-DiskConfig { throw 'Unexpected file repair' }
        Mock Repair-Core { throw 'Unexpected restart' }
        Mock Set-ManagedProxy { throw 'Unexpected proxy change' }
        Invoke-ServiceRecovery | Should -Be 1
        Should -Invoke Test-Services -Times 1 -Exactly -ParameterFilter { $Mode -eq 'Direct' }
        Should -Invoke Repair-DiskConfig -Times 0
        Should -Invoke Repair-Core -Times 0
        Should -Invoke Set-ManagedProxy -Times 0
    }

    It 'returns offline when every physical path is down' {
        Mock Get-CoreState { [pscustomobject]@{ Ready=$false; Blocked='No control'; Cores=@() } }
        Mock Test-Services { [pscustomobject]@{ Group='BILIBILI'; Ok=$false } }
        Mock Set-ManagedProxy { throw 'Unexpected proxy change' }
        Invoke-ServiceRecovery | Should -Be 2
        Should -Invoke Set-ManagedProxy -Times 0
    }

    It 'reports disk damage even when the running core serves all endpoints' {
        $CheckOnly = $true
        Mock Get-CoreState { [pscustomobject]@{ Ready=$true; Blocked=$null; Cores=@() } }
        Mock Test-Config { $false }
        Mock Test-Services { foreach ($t in $targets) { [pscustomobject]@{ Group=$t.Group; Ok=$true } } }
        Mock Set-ManagedProxy { $true }
        Mock Write-Paths {}
        Mock Repair-Core {}
        Invoke-ServiceRecovery | Should -Be 1
        Should -Invoke Repair-Core -Times 0
        (Test-Path $config) | Should -BeFalse
    }
}
