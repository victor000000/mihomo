$ErrorActionPreference='Stop'
# Retire the pre-native tasks first: several run deleted scripts, and MihomoSplitter would start a
# competing SYSTEM supervisor. Disable (not delete) and keep an exported copy of each.
$legacy='AliyunTunnel','MihomoSplitter','NetDashCollector','NetDashServer','AdapterMonitor','AutoLearnRules','AutoLearnRulesLimited','NetworkStatus','BootAudit','BootWatch','MobileHotspot','MobileHotspotStatus','SingBoxCapture'
$backup=Join-Path (Split-Path -Parent $PSScriptRoot) ('state\startup-gateway\legacy-'+(Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
foreach($name in $legacy){
 $task=Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
 if($task -and $task.State -ne 'Disabled'){
  New-Item -ItemType Directory $backup -Force|Out-Null
  Export-ScheduledTask -TaskName $name|Set-Content "$backup\$name.xml" -Encoding Unicode
  $task|Disable-ScheduledTask|Out-Null
  Write-Output "Disabled legacy task $name (backup: $backup)"
 }
}
& "$PSScriptRoot\Set-MihomoAutostart.ps1"
& "$PSScriptRoot\Register-MihomoAdapterRecovery.ps1"
& "$PSScriptRoot\Register-MihomoHotspot.ps1"
if(Test-Path "$PSScriptRoot\..\config\codex-cloud-tunnel.json"){
 $cloud=Get-Content "$PSScriptRoot\..\config\codex-cloud-tunnel.json" -Raw|ConvertFrom-Json
 if($cloud.enabled){& "$PSScriptRoot\Register-CodexCloudTunnel.ps1"}
}
Write-Output 'Mihomo, native adapter recovery, PAC and Windows hotspot startup registered.'
