param(
    [Parameter(Mandatory)] [string] $BackupConfig,
    [Parameter(Mandatory)] [string] $ExpectedHash,
    [Parameter(Mandatory)] [string] $CommitFile,
    [int] $TimeoutSec = 90
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$live = Join-Path $root 'runtime/config.yaml'
$dir = Join-Path $root 'state/jd-handoff'
$log = "$CommitFile.guard.log"
Import-Module (Join-Path $root 'src/NetStack/StateStore.psm1')
Import-Module (Join-Path $root 'src/NetStack/MihomoActivation.psm1')

for ($i = 0; $i -lt $TimeoutSec; $i++) {
    if (Test-Path -LiteralPath $CommitFile) {
        'Activation finished. Detached rollback disarmed.' | Set-Content -LiteralPath $log
        return
    }
    Start-Sleep -Seconds 1
}

try {
    $lock = Wait-MihomoActivationLock -LockPath (Join-Path $dir 'activation.lock') -CommitFile $CommitFile -LogPath $log
} catch {
    'Detached rollback could not acquire the activation lock.' | Set-Content -LiteralPath $log
    throw
}
if (-not $lock) {
    'Activation finished. Detached rollback disarmed.' | Set-Content -LiteralPath $log
    return
}
try {
    if (Test-Path -LiteralPath $CommitFile) {
        'Activation finished. Detached rollback disarmed.' | Set-Content -LiteralPath $log
        return
    }
    $ownerPath = Join-Path $dir 'activation-owner.json'
    $restored = Restore-MihomoActivation -LiveConfig $live -BackupConfig $BackupConfig -ExpectedHash $ExpectedHash -OwnerPath $ownerPath -CommitFile $CommitFile -Controller 'http://127.0.0.1:9097' -WarningVariable restoreWarnings
    if ($restored) {
        'rolled back' | Set-Content -LiteralPath $CommitFile
        'Detached rollback reloaded the previous config.' | Set-Content -LiteralPath $log
        if ($restoreWarnings) { $restoreWarnings | Add-Content -LiteralPath $log }
    } else {
        'rollback skipped' | Set-Content -LiteralPath $CommitFile
        'Detached rollback skipped because the activation no longer owns the current config.' | Set-Content -LiteralPath $log
        exit 1
    }
} catch [TimeoutException] {
    'Detached rollback reached its controller deadline. Check whether the controller loaded the restored config.' | Set-Content -LiteralPath $log
    throw
} catch {
    'Detached rollback could not complete recovery.' | Set-Content -LiteralPath $log
    throw
} finally {
    $lock.Dispose()
}
