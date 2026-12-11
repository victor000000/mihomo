BeforeAll {
    $root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    . (Join-Path $root 'tools/Watch-NetworkDiagnostics.ps1') -FunctionsOnly
}

Describe 'Network probe text summary' {
    It 'includes the captured HTTP code and timings' {
        $probe = @{ Target = 'openai'; Exit = 0; Result = '401 0.000 0.002 0.080 0.110 0.112' }
        Format-NetworkProbeLine $probe | Should -Be 'openai: exit=0 401 0.000 0.002 0.080 0.110 0.112'
    }

    It 'retains the transport error and timeout with incomplete timings' {
        $probe = @{ Target = 'proxy'; Exit = 28; Result = '000 0.001 0.000 0.000 0.000 8.000'; TimedOut = $true; Error = 'request timed out' }
        Format-NetworkProbeLine $probe | Should -Be 'proxy: exit=28 000 0.001 0.000 0.000 0.000 8.000 timed out request timed out'
    }
}
