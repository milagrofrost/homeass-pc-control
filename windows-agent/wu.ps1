# Windows Update runner for HaAgent. Started by agent.ps1 (as SYSTEM) in its own process so long
# downloads/installs never block the agent. Writes progress/results to C:\ProgramData\HaAgent\wu.json,
# which the agent publishes to Home Assistant. Never restarts the PC itself (the agent decides that).
#   wu.ps1            scan only
#   wu.ps1 -Install   scan, download, install
#   -IncludeDrivers   also driver updates (off by default: unattended chipset/display/Wi-Fi driver
#                     swaps are the usual way a PC wakes up with no screen or network)
param([switch]$Install, [switch]$IncludeDrivers)
$ErrorActionPreference = 'Stop'
$Base = Join-Path $env:ProgramData 'HaAgent'
$Out  = Join-Path $Base 'wu.json'
$LogF = Join-Path $Base 'log\wu.log'
# what Windows itself would install (no optional/preview); software only unless drivers were asked for
$Criteria = "IsInstalled=0 and IsHidden=0 and BrowseOnly=0" + $(if($IncludeDrivers){''}else{" and Type='Software'"})

function Save($h){ ($h | ConvertTo-Json -Compress -Depth 4) | Set-Content $Out -Encoding UTF8 }
function L($m){
  if((Test-Path $LogF) -and (Get-Item $LogF).Length -gt 1MB){ Move-Item $LogF "$LogF.old" -Force }
  Add-Content $LogF ("{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date),$m)
}
function Scan($sess){
  $r = $sess.CreateUpdateSearcher().Search($Criteria)
  $list = @(); for($i=0; $i -lt $r.Updates.Count; $i++){ $list += $r.Updates.Item($i) }
  ,$list
}

$st = [ordered]@{ status='checking'; mode=$(if($Install){'install'}else{'scan'}) + $(if($IncludeDrivers){'+drivers'}else{''}); pending=0; installed=0; failed=0
                  reboot_required=$false; titles=@(); started=(Get-Date).ToString('yyyy-MM-dd HH:mm'); finished=''; error='' }
Save $st; L "---- start ($($st.mode))"
try {
  $sess = New-Object -ComObject Microsoft.Update.Session
  $sess.ClientApplicationID = 'HaAgent'
  $ups = Scan $sess
  $st.pending = $ups.Count; $st.titles = @($ups | ForEach-Object Title)
  L "scan: $($ups.Count) applicable"; foreach($u in $ups){ L "  - $($u.Title)" }

  if($Install -and $ups.Count){
    $coll = New-Object -ComObject Microsoft.Update.UpdateColl
    foreach($u in $ups){
      # Don't accept license terms on the user's behalf: updates that need it are left for Windows / a person.
      if($u.EulaAccepted){ [void]$coll.Add($u) } else { L "  skip (needs license acceptance): $($u.Title)" }
    }
    if($coll.Count){
      $st.status='downloading'; Save $st
      $dl = $sess.CreateUpdateDownloader(); $dl.Updates = $coll
      $d = $dl.Download(); L "download result code $($d.ResultCode)"
      $inst = New-Object -ComObject Microsoft.Update.UpdateColl
      for($i=0; $i -lt $coll.Count; $i++){ if($coll.Item($i).IsDownloaded){ [void]$inst.Add($coll.Item($i)) } }
      if($inst.Count){
        $st.status='installing'; Save $st
        $in = $sess.CreateUpdateInstaller(); $in.Updates = $inst
        $r = $in.Install()
        for($i=0; $i -lt $inst.Count; $i++){
          $rc = $r.GetUpdateResult($i).ResultCode          # 2 succeeded, 3 succeeded with errors, 4 failed, 5 aborted
          if($rc -eq 2 -or $rc -eq 3){ $st.installed++ } else { $st.failed++ }
          L "  install result $rc : $($inst.Item($i).Title)"
        }
      }
    }
    $left = Scan $sess
    $st.pending = $left.Count; $st.titles = @($left | ForEach-Object Title)
  }
  $st.reboot_required = [bool](New-Object -ComObject Microsoft.Update.SystemInfo).RebootRequired
  $st.status = if($st.failed){ 'finished with errors' } elseif($st.installed){ 'installed' } elseif($st.pending){ 'updates available' } else { 'up to date' }
} catch {
  $st.status = 'error'; $st.error = "$_"; L "ERROR $_"
}
$st.finished = (Get-Date).ToString('yyyy-MM-dd HH:mm'); Save $st
L "done: $($st.status), installed $($st.installed), failed $($st.failed), still pending $($st.pending), reboot required $($st.reboot_required)"
