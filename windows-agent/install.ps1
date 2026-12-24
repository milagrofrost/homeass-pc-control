# Run elevated. Usage: install.ps1 -DeviceName battlenet -TrackedUser <kid-a-account> [-Games a,b] [-Broker 10.10.200.232]
param(
  [Parameter(Mandatory)][string]$DeviceName,
  [Parameter(Mandatory)][string]$TrackedUser,
  [string[]]$Games = @('FortniteClient-Win64-Shipping'),
  [string]$Broker = '10.10.200.232',
  [int]$IdleThresholdSeconds = 300,
  [string]$UpdateWindowStart = '03:00',
  [int]$UpdateWindowMinutes = 120,
  [string]$WindowsUpdateTime = '04:00',
  [string]$WindowsUpdateRebootTime = '04:45',
  [string[]]$CloseProcesses = @('FortniteClient-Win64-Shipping','FortniteClient-Win64-Shipping_EAC_EOS','FortniteLauncher','FortniteBootstrapper')
)
$ErrorActionPreference='Stop'
$dir = Join-Path $env:ProgramData 'HaAgent'
New-Item -ItemType Directory -Force $dir | Out-Null
Copy-Item (Join-Path $PSScriptRoot 'agent.ps1') (Join-Path $dir 'agent.ps1') -Force
Copy-Item (Join-Path $PSScriptRoot 'wu.ps1') (Join-Path $dir 'wu.ps1') -Force
[ordered]@{ device_name=$DeviceName; tracked_user=$TrackedUser; mqtt_host=$Broker; mqtt_port=1883
  idle_threshold_s=$IdleThresholdSeconds; games=$Games; allow_lock=$true; allow_sleep=$true
  update_window_start=$UpdateWindowStart; update_window_minutes=$UpdateWindowMinutes; close_games_in_window=$true; close_processes=$CloseProcesses
  wu_time=$WindowsUpdateTime; wu_reboot_time=$WindowsUpdateRebootTime; wu_include_drivers=$false } |
  ConvertTo-Json | Set-Content (Join-Path $dir 'config.json') -Encoding ASCII
# lock the folder down: only SYSTEM + Administrators can write; users can't tamper with the counters
icacls $dir /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'Administrators:(OI)(CI)F' | Out-Null
$act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$dir\agent.ps1`""
$trg = New-ScheduledTaskTrigger -AtStartup
$set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName 'HaAgent' -Action $act -Trigger $trg -Settings $set -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
# nightly wake timer: wakes the PC from sleep 5 minutes before the update window (works on Wi-Fi, no Wake-on-LAN needed)
$wakeAt = ([datetime]::Today + [TimeSpan]::Parse($UpdateWindowStart)).AddMinutes(-5)
$wAct = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -WindowStyle Hidden -Command Start-Sleep -Seconds 30'
$wTrg = New-ScheduledTaskTrigger -Daily -At $wakeAt
$wSet = New-ScheduledTaskSettingsSet -WakeToRun -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
Register-ScheduledTask -TaskName 'HaAgentWake' -Action $wAct -Trigger $wTrg -Settings $wSet -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
# make sure wake timers are allowed on AC power
powercfg /setacvalueindex SCHEME_CURRENT SUB_SLEEP BD3B718A-0680-4D9D-8AB2-E1D2B4AC806D 1 | Out-Null
powercfg /setactive SCHEME_CURRENT | Out-Null
# wake only on magic packet: pattern-match wake lets any ping/connection wake the PC seconds after bedtime sleep
# (-NoRestart so an SSH install isn't cut off; it takes effect at the next adapter restart or reboot)
Get-NetAdapter -Physical | ForEach-Object {
  Set-NetAdapterPowerManagement -Name $_.Name -WakeOnPattern Disabled -WakeOnMagicPacket Enabled -NoRestart -ErrorAction SilentlyContinue
  Set-NetAdapterAdvancedProperty -Name $_.Name -DisplayName 'Wake on pattern match' -DisplayValue Disabled -NoRestart -ErrorAction SilentlyContinue
}
Stop-ScheduledTask -TaskName 'HaAgent' -ErrorAction SilentlyContinue
Start-ScheduledTask -TaskName 'HaAgent'
"installed. task state: " + (Get-ScheduledTask -TaskName HaAgent).State
