[CmdletBinding()]param([switch]$Check)
# Start the network; -Check only reports status.
if ($Check) { & "$PSScriptRoot\tools\Get-MihomoStatus.ps1" } else { & "$PSScriptRoot\tools\Start-MihomoNetwork.ps1" }
