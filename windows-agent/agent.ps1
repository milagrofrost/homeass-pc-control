# HaAgent for Windows - runs as SYSTEM (scheduled task at boot), reports to Home Assistant via MQTT discovery.
# Tracks ONE configured user's session: unlocked / in use / game running, with local persistent counters.
# Updates go out through Semaphore (windows-agent/deploy.yml); install.ps1 is only for the first install.
$ErrorActionPreference = 'Stop'
$Base = Join-Path $env:ProgramData 'HaAgent'
$Cfg  = Get-Content (Join-Path $Base 'config.json') -Raw | ConvertFrom-Json
$Dev  = ($Cfg.device_name.ToLower() -replace '[^a-z0-9_]','_')
$Root = "homeagent/$Dev"
$IdleThr   = [int]$Cfg.idle_threshold_s
$SamplePeriod = 30   # full publish / disk-log cadence
$FastPeriod   = 5    # session sampling cadence (lock/unlock detection)
$UpdStart  = [TimeSpan]::Parse([string]$Cfg.update_window_start)   # nightly update window start, e.g. 03:00
$UpdMin    = [int]$Cfg.update_window_minutes
$CloseProcs = @($Cfg.close_processes)
$LogDir = Join-Path $Base 'log'; New-Item -ItemType Directory -Force $LogDir | Out-Null

$mutex = New-Object Threading.Mutex($false,'Global\HaAgentMutex')
if (-not $mutex.WaitOne(0)) { exit }

function Log($m){
  $f = Join-Path $LogDir 'agent.log'
  if ((Test-Path $f) -and (Get-Item $f).Length -gt 1MB) { Move-Item $f "$f.old" -Force }
  Add-Content $f ("{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date),$m)
}

Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.Runtime.InteropServices;
public static class WtsNative {
  [StructLayout(LayoutKind.Sequential)] struct SI { public int SessionId; public IntPtr Name; public int State; }
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
  struct EX {
    public int Level; public int Pad; public int SessionId; public int SessionState; public int SessionFlags;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst=33)] public string WinStation;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst=21)] public string UserName;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst=18)] public string Domain;
    public long LogonTime, ConnectTime, DisconnectTime, LastInputTime, CurrentTime;
  }
  [DllImport("wtsapi32.dll", EntryPoint="WTSEnumerateSessionsW", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool WTSEnumerateSessions(IntPtr h,int r,int v,out IntPtr p,out int c);
  [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr p);
  [DllImport("wtsapi32.dll", EntryPoint="WTSQuerySessionInformationW", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool WTSQuerySessionInformation(IntPtr h,int sid,int cls,out IntPtr buf,out int bytes);
  [DllImport("wtsapi32.dll", SetLastError=true)] static extern bool WTSDisconnectSession(IntPtr h,int sid,bool wait);
  public class Row { public int Id; public string User; public int State; public int Flags; public long LastInput; public long Current; }
  public static List<Row> List() {
    var res = new List<Row>(); IntPtr p; int c;
    if (!WTSEnumerateSessions(IntPtr.Zero,0,1,out p,out c)) return res;
    int sz = Marshal.SizeOf(typeof(SI));
    for (int i=0;i<c;i++) {
      var si = (SI)Marshal.PtrToStructure(new IntPtr(p.ToInt64()+i*sz), typeof(SI));
      IntPtr b; int n;
      if (WTSQuerySessionInformation(IntPtr.Zero, si.SessionId, 25, out b, out n)) {
        var ex = (EX)Marshal.PtrToStructure(b, typeof(EX));
        res.Add(new Row{ Id=si.SessionId, User=ex.UserName, State=ex.SessionState, Flags=ex.SessionFlags, LastInput=ex.LastInputTime, Current=ex.CurrentTime });
        WTSFreeMemory(b);
      }
    }
    WTSFreeMemory(p); return res;
  }
  public static bool Disconnect(int id) { return WTSDisconnectSession(IntPtr.Zero,id,false); }
}
'@

Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class Pwr {
  [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint f);
  // Real sleep (S3/standby): hibernate=false, force=false, disableWakeEvent=false (keeps WoL + wake timers working)
  [DllImport("powrprof.dll", SetLastError=true)] public static extern bool SetSuspendState(bool hibernate, bool force, bool disableWakeEvent);
}
public static class RunAs {
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
  struct STARTUPINFO { public int cb; public string lpReserved, lpDesktop, lpTitle; public int dwX,dwY,dwXSize,dwYSize,dwXCountChars,dwYCountChars,dwFillAttribute,dwFlags; public short wShowWindow,cbReserved2; public IntPtr lpReserved2,hStdInput,hStdOutput,hStdError; }
  [StructLayout(LayoutKind.Sequential)] struct PI { public IntPtr hProcess,hThread; public int dwProcessId,dwThreadId; }
  [DllImport("wtsapi32.dll", SetLastError=true)] static extern bool WTSQueryUserToken(int sid, out IntPtr tok);
  [DllImport("advapi32.dll", SetLastError=true, CharSet=CharSet.Unicode)] static extern bool CreateProcessAsUserW(IntPtr tok,string app,string cmd,IntPtr pa,IntPtr ta,bool inh,uint flags,IntPtr env,string dir,ref STARTUPINFO si,out PI pi);
  [DllImport("userenv.dll", SetLastError=true)] static extern bool CreateEnvironmentBlock(out IntPtr env, IntPtr tok, bool inh);
  [DllImport("userenv.dll")] static extern bool DestroyEnvironmentBlock(IntPtr env);
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
  // Starts a process in the given session as that session's user. Returns pid, or a negative Win32 error.
  public static int Start(int sid, string cmdline) {
    IntPtr tok; if(!WTSQueryUserToken(sid, out tok)) return -Marshal.GetLastWin32Error();
    IntPtr env = IntPtr.Zero; CreateEnvironmentBlock(out env, tok, false);
    var si = new STARTUPINFO(); si.cb = Marshal.SizeOf(typeof(STARTUPINFO)); si.lpDesktop = "winsta0\\default";
    PI pi; int rc;
    if(CreateProcessAsUserW(tok, null, cmdline, IntPtr.Zero, IntPtr.Zero, false, 0x400|0x08000000, env, null, ref si, out pi)) { rc = pi.dwProcessId; CloseHandle(pi.hProcess); CloseHandle(pi.hThread); }
    else rc = -Marshal.GetLastWin32Error();
    if(env != IntPtr.Zero) DestroyEnvironmentBlock(env); CloseHandle(tok); return rc;
  }
}
'@

# ---------------- minimal MQTT 3.1.1 client ----------------
$script:tcp=$null; $script:ns=$null
function Add-U16($ms,[int]$n){ $ms.WriteByte([byte](($n -shr 8) -band 255)); $ms.WriteByte([byte]($n -band 255)) }
function Add-Str($ms,[string]$s){ $b=[Text.Encoding]::UTF8.GetBytes($s); Add-U16 $ms $b.Length; $ms.Write($b,0,$b.Length) }
function New-Packet([byte]$hdr,[byte[]]$body){
  $l=$body.Length; $ms=New-Object IO.MemoryStream; $ms.WriteByte($hdr)
  do { $d=$l % 128; $l=[int][math]::Floor($l/128); if($l -gt 0){$d=$d -bor 128}; $ms.WriteByte([byte]$d) } while($l -gt 0)
  $ms.Write($body,0,$body.Length); ,$ms.ToArray()
}
function Send-Bytes([byte[]]$b){ $script:ns.Write($b,0,$b.Length); $script:ns.Flush() }
function Read-Exact([int]$n){
  $buf=New-Object byte[] $n; $got=0
  while($got -lt $n){ $r=$script:ns.Read($buf,$got,$n-$got); if($r -le 0){throw 'mqtt eof'}; $got+=$r }
  ,$buf
}
function Mqtt-Close { try{ if($script:tcp){$script:tcp.Close()} }catch{}; $script:tcp=$null; $script:ns=$null }
function Mqtt-Connect {
  Mqtt-Close
  $script:tcp = New-Object Net.Sockets.TcpClient
  $script:tcp.ReceiveTimeout=5000; $script:tcp.SendTimeout=5000
  $iar=$script:tcp.BeginConnect($Cfg.mqtt_host,[int]$Cfg.mqtt_port,$null,$null)
  if(-not $iar.AsyncWaitHandle.WaitOne(5000)){ throw 'mqtt connect timeout' }
  $script:tcp.EndConnect($iar); $script:ns=$script:tcp.GetStream()
  $ms=New-Object IO.MemoryStream
  Add-Str $ms 'MQTT'; $ms.WriteByte(4); $ms.WriteByte(0x26); Add-U16 $ms 90
  Add-Str $ms "haagent-$Dev"; Add-Str $ms "$Root/status"; Add-Str $ms 'offline'
  Send-Bytes (New-Packet 0x10 $ms.ToArray())
  $ack = Read-Exact 4
  if($ack[0] -ne 0x20 -or $ack[3] -ne 0){ throw "mqtt connack refused ($($ack[3]))" }
  # subscribe to commands
  $ms=New-Object IO.MemoryStream; Add-U16 $ms 1; Add-Str $ms "$Root/cmd/#"; $ms.WriteByte(0)
  Send-Bytes (New-Packet 0x82 $ms.ToArray())
  Pub "$Root/status" 'online' $true
}
function Pub([string]$topic,[string]$payload,[bool]$retain=$false){
  $ms=New-Object IO.MemoryStream; Add-Str $ms $topic
  $pb=[Text.Encoding]::UTF8.GetBytes($payload); $ms.Write($pb,0,$pb.Length)
  $h=[byte]0x30; if($retain){$h=[byte]0x31}
  Send-Bytes (New-Packet $h $ms.ToArray())
}
function Poll-Incoming {
  while($script:ns.DataAvailable){
    $h=$script:ns.ReadByte(); if($h -lt 0){throw 'mqtt eof'}
    $mult=1; $len=0
    do { $b=$script:ns.ReadByte(); if($b -lt 0){throw 'mqtt eof'}; $len+=($b -band 127)*$mult; $mult*=128 } while($b -band 128)
    $body = if($len -gt 0){ Read-Exact $len } else { @() }
    if((($h -shr 4) -eq 3) -and $body.Length -ge 2){
      $tl=$body[0]*256+$body[1]; $topic=[Text.Encoding]::UTF8.GetString($body,2,$tl); $off=2+$tl
      if((($h -shr 1) -band 3) -gt 0){$off+=2}
      $payload=[Text.Encoding]::UTF8.GetString($body,$off,$body.Length-$off)
      try { Handle-Command $topic $payload } catch { Log "command error: $_" }
    }
  }
}

# ---------------- session logic ----------------
function Get-Tracked {
  $rows = [WtsNative]::List() | Where-Object { $_.User -and $_.User -ieq $Cfg.tracked_user }
  if(-not $rows){ return $null }
  $act = $rows | Where-Object State -eq 0 | Select-Object -First 1
  if($act){ return $act }
  $rows | Select-Object -First 1
}
function Handle-Command([string]$topic,[string]$payload){
  if($topic -eq "$Root/cmd/lock" -and $Cfg.allow_lock){
    $s=Get-Tracked; if($s){ Log "CMD lock -> disconnect session $($s.Id)"; [void][WtsNative]::Disconnect($s.Id) } else { Log 'CMD lock: no session' }
  } elseif($topic -eq "$Root/cmd/sleep" -and $Cfg.allow_sleep){
    # NOT rundll32 (it mangles the args and hibernates). Direct call; blocks until resume, then the main loop reconnects.
    Log 'CMD sleep (S3)'; $ok=[Pwr]::SetSuspendState($false,$false,$false); Log "resumed from sleep (ok=$ok)"; Mqtt-Close   # socket is stale after resume; next use throws -> main loop reconnects
  } elseif($topic -eq "$Root/cmd/update_now"){
    $script:win.manualEnd=(Get-Date).AddMinutes($UpdMin); Log "CMD update_now -> window until $($script:win.manualEnd)"
  } elseif($topic -eq "$Root/cmd/windows_update"){
    Log 'CMD windows_update'; Start-WU 'manual'          # installs only; restart is left to the nightly slot or the Restart button
  } elseif($topic -eq "$Root/cmd/restart"){
    Log 'CMD restart (60 s warning)'; & shutdown.exe /r /t 60 /d p:4:1 /c "Restart requested from Home Assistant"
  } else { Log "ignored command $topic" }
}

# ---------------- persistent counters ----------------
$UsageFile = Join-Path $Base 'usage.json'
function Load-Usage {
  $today=(Get-Date).ToString('yyyy-MM-dd')
  try { $u = Get-Content $UsageFile -Raw | ConvertFrom-Json; if($u.date -eq $today){ return @{date=$today;unlocked=[double]$u.unlocked;active=[double]$u.active;playing=[double]$u.playing} } } catch {}
  @{date=$today;unlocked=0.0;active=0.0;playing=0.0}
}
$script:usage = Load-Usage
$script:last  = Get-Date
$script:prevState=$null; $script:prevUnl=$false; $script:stateChanged=$false
$script:pendingEvents = New-Object Collections.ArrayList
$script:slow=@{}; $script:lastSlow=[datetime]::MinValue

# ---------------- nightly update window ----------------
$script:win=@{active=$false;manualEnd=[datetime]::MinValue;closed=$false;launched=$false}
function Get-WindowEnd($now){
  foreach($d in 0,-1){ $s=$now.Date.AddDays($d)+$UpdStart; $e=$s.AddMinutes($UpdMin); if($now -ge $s -and $now -lt $e){ return $e } }
  if($script:win.manualEnd -gt $now){ return $script:win.manualEnd }
  return $null
}
function Window-Tick($now,[int]$sid,[bool]$unlocked){
  $end = Get-WindowEnd $now
  if($end){
    if(-not $script:win.active){
      $script:win.active=$true; $script:win.closed=$false; $script:win.launched=$false   # Apply-Hold keeps the PC awake
      Log "UPDATE WINDOW start (until $end)"; $script:stateChanged=$true
    }
    if($sid -ge 0 -and -not $unlocked){      # only touch things while the kid is NOT at the screen
      if(-not $script:win.launched){
        $script:win.launched=$true
        $running = Get-Process EpicGamesLauncher -ErrorAction SilentlyContinue | Where-Object SessionId -eq $sid
        if(-not $running){
          $exe='C:\Program Files (x86)\Epic Games\Launcher\Portal\Binaries\Win64\EpicGamesLauncher.exe'
          if(Test-Path $exe){ $r=[RunAs]::Start($sid,"`"$exe`" -silent"); Log "window: Epic launcher not running, started in session $sid (result $r)" }
        }
      }
      if(-not $script:win.closed -and $Cfg.close_games_in_window -and $CloseProcs.Count){
        $script:win.closed=$true
        $p=@(Get-Process -Name $CloseProcs -ErrorAction SilentlyContinue | Where-Object SessionId -eq $sid)
        if($p.Count){ Log ("window: closing " + (($p | ForEach-Object Name) -join ', ')); $p | Stop-Process -Force -ErrorAction SilentlyContinue }
      }
    }
  } elseif($script:win.active){
    $script:win.active=$false
    Log 'UPDATE WINDOW end'; $script:stateChanged=$true
  }
}

# ---------------- Windows Update (wu.ps1 runs in its own SYSTEM process) ----------------
$WuScript = Join-Path $Base 'wu.ps1'; $WuFile = Join-Path $Base 'wu.json'
$WuTime   = [TimeSpan]::Parse($(if($Cfg.wu_time){[string]$Cfg.wu_time}else{'04:00'}))          # nightly install (inside the 03:00 window)
$WuReboot = [TimeSpan]::Parse($(if($Cfg.wu_reboot_time){[string]$Cfg.wu_reboot_time}else{'04:45'}))  # nightly restart if needed
$script:wu=@{proc=$null;ranDate='';rebootDate='';read=[datetime]::MinValue
             status='not run yet';pending=0;installed=0;reboot='OFF';last='never';attrs='{}'}
function WU-Running { [bool]($script:wu.proc -and -not $script:wu.proc.HasExited) }
function Start-WU([string]$why){
  if(WU-Running){ Log "WU: already running ($why)"; return }
  if(-not (Test-Path $WuScript)){ Log 'WU: wu.ps1 missing'; return }
  $script:wu.proc = Start-Process powershell.exe -WindowStyle Hidden -PassThru `
    -ArgumentList ("-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$WuScript`" -Install" + $(if($Cfg.wu_include_drivers){' -IncludeDrivers'}else{''}))
  Log "WU: install run started ($why), pid $($script:wu.proc.Id)"
  $script:wu.status='starting'; $script:stateChanged=$true
}
function Read-WU($now){
  if(($now-$script:wu.read).TotalSeconds -lt 15){ return }
  $script:wu.read=$now
  try {
    $j = Get-Content $WuFile -Raw | ConvertFrom-Json
    $new=@{ status=[string]$j.status; pending=[int]$j.pending; installed=[int]$j.installed
            reboot=$(if($j.reboot_required){'ON'}else{'OFF'}); last=$(if($j.finished){[string]$j.finished}else{'running'})
            attrs=(@{ titles=@($j.titles); failed=[int]$j.failed; started=[string]$j.started; mode=[string]$j.mode; error=[string]$j.error } | ConvertTo-Json -Compress -Depth 3) }
    foreach($k in $new.Keys){ if([string]$script:wu[$k] -ne [string]$new[$k]){ $script:wu[$k]=$new[$k]; $script:stateChanged=$true } }
  } catch {}
}
function WU-Tick($now,[bool]$unlocked){
  Read-WU $now
  $today=$now.ToString('yyyy-MM-dd'); $tod=$now.TimeOfDay
  # nightly install, inside the update window so the PC is held awake and Fortnite got the first hour
  if($script:wu.ranDate -ne $today -and $tod -ge $WuTime -and $tod -lt $WuTime.Add([TimeSpan]::FromMinutes(30))){
    $script:wu.ranDate=$today
    if($unlocked){ Log 'WU: nightly run skipped, screen unlocked' } else { Start-WU 'nightly' }
  }
  # nightly restart, only if an update asked for it, the install is finished, and nobody is at the screen
  if($script:wu.rebootDate -ne $today -and $tod -ge $WuReboot -and $tod -lt $WuReboot.Add([TimeSpan]::FromMinutes(60)) `
     -and $script:wu.reboot -eq 'ON' -and -not (WU-Running)){
    $script:wu.rebootDate=$today
    if($unlocked){ Log 'WU: restart needed but screen unlocked, skipped' }
    else { Log 'WU: restarting to finish updates'; & shutdown.exe /r /t 60 /d p:2:17 /c "Restarting to finish Windows updates" }
  }
}
# One place decides whether the PC must stay awake: update window or a running Windows Update.
$script:held=$false
function Apply-Hold {
  $want = $script:win.active -or (WU-Running)
  if($want -ne $script:held){
    $script:held=$want
    [void][Pwr]::SetThreadExecutionState([uint32]$(if($want){2147483649}else{2147483648}))   # CONTINUOUS|SYSTEM_REQUIRED / CONTINUOUS
    Log "keep-awake $(if($want){'on'}else{'off'})"
  }
}
$FnFile = Join-Path $Base 'fortnite.json'
$script:fn=@{ver='unknown';updated='none seen yet';checked=[datetime]::MinValue}
try { $j=Get-Content $FnFile -Raw | ConvertFrom-Json; $script:fn.ver=[string]$j.ver; $script:fn.updated=[string]$j.updated } catch {}
function Get-FortniteInfo($now){
  if(($now-$script:fn.checked).TotalSeconds -lt 300){ return }
  $script:fn.checked=$now
  try {
    $raw = Get-FortniteBuild
    if(-not $raw){ return }
    $m=[regex]::Match($raw,'Release-(\d+\.\d+)-CL-(\d+)')
    $ver = if($m.Success){ "$($m.Groups[1].Value) (CL$($m.Groups[2].Value))" } else { $raw }
    if($ver -ne $script:fn.ver){
      if($script:fn.ver -ne 'unknown'){ $script:fn.updated=$now.ToString('yyyy-MM-dd HH:mm'); Log "FORTNITE VERSION $($script:fn.ver) -> $ver" }
      $script:fn.ver=$ver
      (@{ver=$script:fn.ver;updated=$script:fn.updated} | ConvertTo-Json -Compress) | Set-Content $FnFile -Encoding ASCII
    }
  } catch {}
}
# Installed build string. The game's own cloudcontent.json is right under either Epic launcher;
# the new one no longer writes the Manifests\*.item files, which are only the fallback.
function Get-FortniteBuild {
  $dirs=@()
  try {
    $l=Get-Content 'C:\ProgramData\Epic\UnrealEngineLauncher\LauncherInstalled.dat' -Raw -ErrorAction Stop | ConvertFrom-Json
    $dirs+=@($l.InstallationList | Where-Object AppName -eq 'Fortnite' | ForEach-Object InstallLocation)
  } catch {}
  $dirs+='C:\Program Files\Epic Games\Fortnite'
  foreach($d in $dirs){
    try {
      $v=[string](Get-Content (Join-Path $d 'Cloud\cloudcontent.json') -Raw -ErrorAction Stop | ConvertFrom-Json).BuildVersion
      if($v){ return $v }
    } catch {}
  }
  foreach($f in Get-ChildItem 'C:\ProgramData\Epic\EpicGamesLauncher\Data\Manifests\*.item' -ErrorAction SilentlyContinue){
    try { $j=Get-Content $f.FullName -Raw | ConvertFrom-Json; if($j.DisplayName -eq 'Fortnite'){ return [string]$j.AppVersionString } } catch {}
  }
}

function Sample {
  $now=Get-Date; $dt=($now-$script:last).TotalSeconds; $script:last=$now
  if($dt -gt ($FastPeriod*6) -or $dt -lt 0){ $dt=0 }   # gap = sleep/suspend/clock change: don't count
  $today=$now.ToString('yyyy-MM-dd')
  if($script:usage.date -ne $today){ $script:usage=@{date=$today;unlocked=0.0;active=0.0;playing=0.0} }

  $s = Get-Tracked
  $state='signed_out'; $idle=-1; $unlocked=$false; $inuse=$false; $game=$false; $sid=-1
  if($s){
    $sid=$s.Id
    if($s.LastInput -gt 0 -and $s.Current -ge $s.LastInput){ $idle=[int](($s.Current-$s.LastInput)/10000000) }
    if($s.State -eq 4){ $state='disconnected' }
    elseif($s.State -eq 0){
      if($s.Flags -eq 0){ $state='locked' }
      else { $unlocked=$true; if($idle -lt 0 -or $idle -lt $IdleThr){ $state='in_use'; $inuse=$true } else { $state='idle' } }
    } else { $state='other' }
    $procs = @(Get-Process -Name $Cfg.games -ErrorAction SilentlyContinue | Where-Object SessionId -eq $sid)
    $game = ($procs.Count -gt 0)
  }
  $playing = ($game -and $unlocked)
  if($unlocked){ $script:usage.unlocked += $dt }
  if($inuse){    $script:usage.active   += $dt }
  if($playing){  $script:usage.playing  += $dt }
  # ---- lock / unlock / sign-in / sign-out transitions ----
  $changed=$false
  if($null -ne $script:prevState -and $state -ne $script:prevState){
    $changed=$true; $ev=$null
    if($script:prevState -eq 'signed_out'){ $ev='signed_in' }
    elseif($state -eq 'signed_out'){ $ev='signed_out' }
    elseif($unlocked -and -not $script:prevUnl){ $ev='unlocked' }
    elseif((-not $unlocked) -and $script:prevUnl){ $ev='locked' }
    if($ev){
      [void]$script:pendingEvents.Add($ev); Log "EVENT $ev ($($script:prevState) -> $state)"
      try { Add-Content (Join-Path $LogDir ("events-{0:yyyy-MM}.csv" -f $now)) ("{0:yyyy-MM-dd HH:mm:ss},{1},{2},{3}" -f $now,$ev,$script:prevState,$state) } catch {}
    }
  }
  $script:prevState=$state; $script:prevUnl=$unlocked
  $script:stateChanged = $script:stateChanged -or $changed

  Window-Tick $now $sid $unlocked
  WU-Tick $now $unlocked
  Apply-Hold
  Get-FortniteInfo $now

  # ---- slow work (disk write, CIM) at most every $SamplePeriod seconds, or right after a change ----
  if($changed -or (($now-$script:lastSlow).TotalSeconds -ge $SamplePeriod)){
    $script:lastSlow=$now
    try { ($script:usage | ConvertTo-Json -Compress) | Set-Content $UsageFile -Encoding ASCII } catch {}
    try { Add-Content (Join-Path $LogDir ("usage-{0:yyyy-MM}.csv" -f $now)) ("{0:yyyy-MM-dd HH:mm:ss},{1},{2},{3},{4}" -f $now,$state,$idle,[int]$game,$sid) } catch {}
    $cpu=(Get-CimInstance Win32_Processor | Measure-Object LoadPercentage -Average).Average
    $os=Get-CimInstance Win32_OperatingSystem
    $mem=[math]::Round(100-($os.FreePhysicalMemory/$os.TotalVisibleMemorySize*100),1)
    $dk=Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'"
    $script:slow=@{
      cpu=[math]::Round([double]$cpu,0); memory=$mem
      disk_used=[math]::Round(100-($dk.FreeSpace/$dk.Size*100),1); disk_free=[math]::Round($dk.FreeSpace/1GB,1)
      uptime=[math]::Round(((Get-Date)-$os.LastBootUpTime).TotalHours,1)
    }
  }
  $r = @{ }
  foreach($k in $script:slow.Keys){ $r[$k]=$script:slow[$k] }
  $r + @{
    update_window=$(if($script:win.active){'ON'}else{'OFF'}); fortnite_version=$script:fn.ver; fortnite_updated=$script:fn.updated
    wu_status=$(if((WU-Running) -and ($script:wu.status -notin 'checking','downloading','installing')){'running'}else{$script:wu.status})
    wu_pending=$script:wu.pending; wu_installed=$script:wu.installed; wu_last=$script:wu.last; wu_reboot=$script:wu.reboot; wu_attrs=$script:wu.attrs
    session_state=$state; idle_min=$(if($idle -ge 0){[math]::Round($idle/60,1)}else{0})
    user_unlocked=$(if($unlocked){'ON'}else{'OFF'}); user_in_use=$(if($inuse){'ON'}else{'OFF'})
    game_running=$(if($game){'ON'}else{'OFF'}); playing=$(if($playing){'ON'}else{'OFF'})
    unlocked_today=[math]::Round($script:usage.unlocked/60,1); active_today=[math]::Round($script:usage.active/60,1); playing_today=[math]::Round($script:usage.playing/60,1)
  }
}

function Disc([string]$comp,[string]$key,[string]$name,[hashtable]$extra){
  $o=[ordered]@{
    name=$name; unique_id="haagent_${Dev}_$key"; has_entity_name=$true; availability_topic="$Root/status"
    device=[ordered]@{ identifiers=@("haagent_$Dev"); name=$Cfg.device_name; manufacturer='HaAgent'; model='Windows agent' }
  }
  if($comp -eq 'button'){ $o['command_topic']="$Root/cmd/$key"; $o['payload_press']='PRESS' } else { $o['state_topic']="$Root/state/$key" }
  foreach($k in $extra.Keys){ $o[$k]=$extra[$k] }
  # Facts that stay true while the PC sleeps (installed version) keep their last retained value instead of going unavailable.
  if($o.Contains('no_avail')){ $o.Remove('no_avail'); $o.Remove('availability_topic') }
  Pub "homeassistant/$comp/haagent_${Dev}_$key/config" ($o | ConvertTo-Json -Depth 5 -Compress) $true
}
function Publish-Discovery {
  Disc sensor cpu 'CPU load' @{unit_of_measurement='%';state_class='measurement';icon='mdi:cpu-64-bit'}
  Disc sensor memory 'Memory used' @{unit_of_measurement='%';state_class='measurement';icon='mdi:memory'}
  Disc sensor disk_used 'Disk C used' @{unit_of_measurement='%';state_class='measurement';icon='mdi:harddisk'}
  Disc sensor disk_free 'Disk C free' @{unit_of_measurement='GB';state_class='measurement';icon='mdi:harddisk'}
  Disc sensor uptime 'Uptime' @{unit_of_measurement='h';state_class='measurement';icon='mdi:timer-outline'}
  Disc sensor session_state 'Session state' @{icon='mdi:account-clock'}
  Disc sensor idle_min 'Input idle' @{unit_of_measurement='min';state_class='measurement';icon='mdi:sleep'}
  Disc sensor unlocked_today 'Unlocked today' @{unit_of_measurement='min';state_class='measurement';icon='mdi:lock-open-variant'}
  Disc sensor active_today 'Active today' @{unit_of_measurement='min';state_class='measurement';icon='mdi:account-clock'}
  Disc sensor playing_today 'Playing today' @{unit_of_measurement='min';state_class='measurement';icon='mdi:gamepad-variant'}
  Disc binary_sensor user_unlocked 'Screen unlocked' @{device_class='lock';payload_on='ON';payload_off='OFF'}
  Disc binary_sensor user_in_use 'In use' @{payload_on='ON';payload_off='OFF';icon='mdi:account-check'}
  Disc binary_sensor game_running 'Game running' @{payload_on='ON';payload_off='OFF';icon='mdi:gamepad-variant'}
  Disc binary_sensor playing 'Playing' @{payload_on='ON';payload_off='OFF';icon='mdi:controller'}
  Disc sensor fortnite_version 'Fortnite version' @{icon='mdi:tag';no_avail=$true}
  Disc sensor fortnite_updated 'Fortnite update seen' @{icon='mdi:update';no_avail=$true}
  Disc binary_sensor update_window 'Update window' @{payload_on='ON';payload_off='OFF';icon='mdi:download'}
  Disc button update_now 'Run update window now' @{icon='mdi:download-circle'}
  Disc sensor wu_status 'Windows Update' @{icon='mdi:microsoft-windows';json_attributes_topic="$Root/state/wu_attrs";no_avail=$true}
  Disc sensor wu_pending 'Windows updates pending' @{icon='mdi:update';state_class='measurement';no_avail=$true}
  Disc sensor wu_installed 'Windows updates installed (last run)' @{icon='mdi:check-decagram';no_avail=$true}
  Disc sensor wu_last 'Windows Update last run' @{icon='mdi:calendar-clock';no_avail=$true}
  Disc binary_sensor wu_reboot 'Restart required' @{device_class='update';payload_on='ON';payload_off='OFF';no_avail=$true}
  Disc button windows_update 'Run Windows Update now' @{icon='mdi:microsoft-windows'}
  Disc button restart 'Restart' @{icon='mdi:restart'}
  Disc event session_event 'Session event' @{event_types=@('locked','unlocked','signed_in','signed_out');icon='mdi:lock-clock'}
  if($Cfg.allow_lock){  Disc button lock 'Lock' @{icon='mdi:lock'} }
  if($Cfg.allow_sleep){ Disc button sleep 'Sleep' @{icon='mdi:power-sleep'} }
}

# ---------------- main loop ----------------
Log "agent starting: device=$Dev tracked=$($Cfg.tracked_user) broker=$($Cfg.mqtt_host)"
$connected=$false; $nextConnect=Get-Date; $nextSample=Get-Date; $nextPublish=Get-Date
while($true){
  try {
    if(-not $connected -and (Get-Date) -ge $nextConnect){
      try { Mqtt-Connect; Publish-Discovery; $connected=$true; Log 'mqtt connected' }
      catch { Log "mqtt connect failed: $_"; Mqtt-Close; $nextConnect=(Get-Date).AddSeconds(15) }
    }
    if((Get-Date) -ge $nextSample){
      $nextSample=(Get-Date).AddSeconds($FastPeriod)
      $v=Sample
      if($connected){
        # events first so HA automations see the transition before the new state values
        while($script:pendingEvents.Count -gt 0){
          $ev=$script:pendingEvents[0]; $script:pendingEvents.RemoveAt(0)
          Pub "$Root/state/session_event" ('{"event_type":"' + $ev + '"}') $false
        }
        if($script:stateChanged -or ((Get-Date) -ge $nextPublish)){
          foreach($k in $v.Keys){ Pub "$Root/state/$k" ([string]$v[$k]) $true }
          $nextPublish=(Get-Date).AddSeconds($SamplePeriod); $script:stateChanged=$false
        }
      } elseif($script:pendingEvents.Count -gt 20){ $script:pendingEvents.Clear() }
    }
    if($connected){ Poll-Incoming }
  } catch {
    Log "loop error: $_"; $connected=$false; Mqtt-Close; $nextConnect=(Get-Date).AddSeconds(10)
  }
  Start-Sleep -Milliseconds 500
}
