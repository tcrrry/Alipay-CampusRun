param([ValidateSet('Start','Stop','Status','Watch','OpenAlipay','RecoverAlipay')][string]$Action='Status',[switch]$Once,[switch]$NoMain)
$ErrorActionPreference='Stop'
$adb=Join-Path $PSScriptRoot 'platform-tools\adb.exe'
. (Join-Path $PSScriptRoot 'Local-Settings.ps1')
$wsa=Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\WsaClient.exe'
$script:alipayPackage='com.eg.android.AlipayGphone'
$script:moduleTag='CadenceDiagnostic'
# Fresh module evidence window. Motion sensors emit frequently while simulated, but a healthy idle hook may be quieter.
$script:moduleFreshSeconds=120
$script:bootSettleSeconds=15
$script:minProcessAgeBeforeForceStop=15
$script:sportStatePath=Join-Path $env:TEMP 'campus-run-sport-state.json'
$script:sportStateMaxAgeSeconds=43200
$script:wsaSettled=$false
function Report([string]$message,[string]$state){[pscustomobject]@{Message=$message;State=$state}}
function Wait-Seconds([double]$Seconds){if($Seconds -gt 0){Start-Sleep -Seconds $Seconds}}
function InvokeAdb([string[]]$AdbArguments,[switch]$AllowFailure){
 $ErrorActionPreference='Continue'
 $output=& $adb @AdbArguments 2>$null
 if($LASTEXITCODE -ne 0 -and !$AllowFailure){throw '连接操作失败，请重连 WSA 后重试。'}
 return $output
}
function IsConnected {return [bool]((InvokeAdb @('devices')) -match ('^'+[regex]::Escape($device)+'\s+device$'))}
function IsUnauthorized {return [bool]((InvokeAdb @('devices') -AllowFailure) -match ('^'+[regex]::Escape($device)+'\s+unauthorized(?:\s|$)'))}
function IsRunning {return [bool]((InvokeAdb @('-s',$device,'shell','content','call','--uri','content://lab.campus.sim.state','--method','state')) -match 'enabled=true')}
function InvokeRoot([string]$Command,[switch]$AllowFailure){
 if(!$script:rootExecutable){
  $candidate=(InvokeAdb @('-s',$device,'shell','command -v su') -AllowFailure | Out-String).Trim()
  if($candidate -match '^/[A-Za-z0-9_./-]+$'){$script:rootExecutable=$candidate}
  else{
   $candidate=(InvokeAdb @('-s',$device,'shell','ls','/debug_ramdisk/su') -AllowFailure | Out-String).Trim()
   if($candidate -eq '/debug_ramdisk/su'){$script:rootExecutable=$candidate}else{throw '未找到 Root 命令，请检查 Magisk 是否正常运行。'}
  }
 }
 InvokeAdb @('-s',$device,'shell',$script:rootExecutable,'-c',$Command) -AllowFailure:$AllowFailure
}
function CheckFramework {
 InvokeAdb @('-s',$device,'push',(Join-Path $PSScriptRoot 'campus-preflight.sh'),'/data/local/tmp/campus-preflight.sh') | Out-Null
 $check=(InvokeRoot 'sh /data/local/tmp/campus-preflight.sh' -AllowFailure | Out-String)
 if($check -match 'ZYGISK_DISABLED'){throw 'Zygisk 已关闭。请在 Magisk 启用 Zygisk 并重启 WSA，再点击开始。'}
 if($check -match 'VECTOR_DISABLED'){throw 'Vector 已被禁用或标记卸载。请在 Magisk 恢复 Vector 并重启 WSA，再点击开始。'}
 if($check -notmatch 'FRAMEWORK_CONFIG_OK'){throw '框架检查未通过，请检查 Root、Vector 和校园跑模块是否仍已安装。'}
}
function Get-AlipayPid {
 $raw=InvokeAdb @('-s',$device,'shell','pidof',$script:alipayPackage) -AllowFailure | Out-String
 $first=($raw.Trim() -split '\s+')[0]
 if($first -match '^\d+$'){return [int]$first}
 return 0
}
function Get-DeviceEpoch {
 $raw=InvokeAdb @('-s',$device,'shell','date','+%s') -AllowFailure | Out-String
 $val=0.0
 if([double]::TryParse($raw.Trim(),[ref]$val)){return $val}
 return [double][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
}
function ConvertFrom-ElapsedText([string]$Text){
 # Android toybox ps supports etime= formatted as MM:SS, HH:MM:SS or DD-HH:MM:SS (not etimes=).
 $t=$Text.Trim()
 $days=0
 if($t -match '-'){$bits=$t -split '-',2;$days=[int]$bits[0];$t=$bits[1]}
 $parts=$t -split ':'
 if($parts.Count -eq 2 -and $parts[0] -match '^\d+$' -and $parts[1] -match '^\d+$'){return [double]($days*86400+[int]$parts[0]*60+[int]$parts[1])}
 if($parts.Count -eq 3 -and $parts[0] -match '^\d+$' -and $parts[1] -match '^\d+$' -and $parts[2] -match '^\d+$'){return [double]($days*86400+[int]$parts[0]*3600+[int]$parts[1]*60+[int]$parts[2])}
 return $null
}
function Get-ProcessAgeSeconds([int]$ProcessId){
 if($ProcessId -le 0){return $null}
 $raw=InvokeAdb @('-s',$device,'shell','ps','-p',"$ProcessId",'-o','etime=') -AllowFailure | Out-String
 return (ConvertFrom-ElapsedText $raw)
}
function Get-WsaBootInfo {
 $now=Get-DeviceEpoch
 $uptimeRaw=InvokeAdb @('-s',$device,'shell','cat','/proc/uptime') -AllowFailure | Out-String
 $up=0.0
 [void][double]::TryParse(($uptimeRaw.Trim() -split '\s+')[0],[ref]$up)
 $bootId=(InvokeAdb @('-s',$device,'shell','cat','/proc/sys/kernel/random/boot_id') -AllowFailure | Out-String).Trim()
 return [pscustomobject]@{Now=$now;BootEpoch=($now-$up);BootId=$bootId}
}
function ConvertFrom-LogcatEpochLine([string]$Line){
 if($Line -match '^\s*(\d+(?:\.\d+)?)\s+(\d+)\s+(\d+)\s+[A-Z]\s+([^:]+):\s*(.*)$'){
  return [pscustomobject]@{Epoch=[double]$Matches[1];Pid=[int]$Matches[2];Tag=$Matches[4].Trim();Message=$Matches[5];Raw=$Line}
 }
 return $null
}
function Get-ModuleLogEntries([int]$ProcessId,[int]$Tail=600){
 # Filter explicitly by PID so stale logs from a previous Alipay process cannot count as current module health.
 $argsList=@('-s',$device,'logcat','-d','-t',"$Tail",'-v','epoch','-s','CadenceDiagnostic:I')
 $lines=@(InvokeAdb $argsList -AllowFailure)
 $entries=@()
 foreach($line in $lines){
  $parsed=ConvertFrom-LogcatEpochLine ([string]$line)
  if($null -ne $parsed -and $parsed.Pid -eq $ProcessId){$entries+=$parsed}
 }
 return $entries
}
function Get-DisplayState {
 # Returns On, Off, or Unknown. Display OFF is a normal state after the user closes/switches away from Alipay.
 $power=InvokeAdb @('-s',$device,'shell','dumpsys','power') -AllowFailure | Out-String
 if($power -match 'Display Power: state=OFF' -or $power -match 'Display State=OFF' -or $power -match 'mScreenState=OFF' -or $power -match 'mWakefulness=(Asleep|Dozing)'){return 'Off'}
 if($power -match 'Display Power: state=ON' -or $power -match 'Display State=ON' -or $power -match 'mScreenState=ON' -or $power -match 'mWakefulness=Awake'){return 'On'}
 return 'Unknown'
}
function Get-ForegroundInfo {
 # WSA freeform: global topResumed/mCurrentFocus often belong to the Windows placeholder even while an app window stays visible on screen.
 $act=InvokeAdb @('-s',$device,'shell','dumpsys','activity','activities') -AllowFailure | Out-String
 $win=InvokeAdb @('-s',$device,'shell','dumpsys','window','windows') -AllowFailure | Out-String
 $component=$null
 foreach($pattern in @('topResumedActivity\s*=','mResumedActivity\s*[:=]','ResumedActivity\s*[:=]')){
  foreach($line in ($act -split "`n")){
   if($line -match $pattern -and $line -match '([a-zA-Z0-9_.]+/[a-zA-Z0-9_.$]+)'){$component=$Matches[1];break}
  }
  if($component){break}
 }
 if(!$component -and $win -match 'mCurrentFocus[^\r\n]*?\s([a-zA-Z0-9_.]+/[a-zA-Z0-9_.$]+)'){$component=$Matches[1]}
 $focused=($component -and $component.StartsWith($script:alipayPackage+'/',[StringComparison]::OrdinalIgnoreCase))
 $windowVisible=$null
 if($win){
  $winLines=$win -split "`n"
  for($i=0;$i -lt $winLines.Count;$i++){
   if($winLines[$i] -match 'Window\{' -and $winLines[$i] -match [regex]::Escape($script:alipayPackage)){
    $windowVisible=$null
    for($j=$i;$j -lt [Math]::Min($i+32,$winLines.Count);$j++){
     if($j -gt $i -and $winLines[$j] -match 'Window\{'){break}
     if($winLines[$j] -match 'isVisible=false|mViewVisibility=0x[48]'){$windowVisible=$false}
     elseif($winLines[$j] -match 'isVisible=true|mViewVisibility=0x0'){$windowVisible=$true}
    }
    break
   }
  }
 }
 $taskVisible=$false
 foreach($line in ($act -split "`n")){
  if($line -match 'Task\{' -and $line -match ('A=\d+:'+[regex]::Escape($script:alipayPackage)+'\b') -and $line -match 'visible=true'){$taskVisible=$true;break}
 }
 $onScreen=($windowVisible -eq $true) -or $taskVisible
 return [pscustomobject]@{Component=$component;AlipayForeground=[bool]$focused;WindowVisible=$windowVisible;TaskVisible=$taskVisible;OnScreen=[bool]$onScreen}
}
function Get-AnrInfo([int]$ProcessId){
 $lines=@(InvokeAdb @('-s',$device,'logcat','-d','-t','500','-v','epoch','-s','ActivityManager:E') -AllowFailure)
 $now=Get-DeviceEpoch
 $latest=$null
 foreach($line in $lines){
  if([string]$line -match 'ANR in com\.eg\.android\.AlipayGphone'){
   $epoch=0.0
   if([string]$line -match '^\s*(\d+(?:\.\d+)?)'){$epoch=[double]$Matches[1]}
   if($epoch -gt 0 -and ($now-$epoch) -le 300){$latest=[string]$line}
  }
 }
 return [pscustomobject]@{Anr=($null -ne $latest);Evidence=$latest}
}
function Get-AlipayHealth {
 # Structured health snapshot separating process exit, ANR, display OFF, background/no-foreground, and module states.
 if(!(IsConnected)){return [pscustomobject]@{Code='Disconnected';Pid=0;Display='Unknown';Foreground=$false;Message='WSA 已断开连接。'}}
 $pidNow=Get-AlipayPid
 if($pidNow -le 0){return [pscustomobject]@{Code='ProcessExited';Pid=0;Display='Unknown';Foreground=$false;Message='支付宝进程当前未运行。'}}
 $display=Get-DisplayState
 if($display -eq 'Off'){return [pscustomobject]@{Code='DisplayOff';Pid=$pidNow;Display=$display;Foreground=$false;Message='显示处于关闭状态（用户息屏或关闭窗口后的正常现象）。'}}
 $fg=Get-ForegroundInfo
 $anrInfo=Get-AnrInfo $pidNow
 if($anrInfo.Anr){return [pscustomobject]@{Code='Anr';Pid=$pidNow;Display=$display;Foreground=$fg.OnScreen;Focused=$fg.AlipayForeground;WindowVisible=$fg.WindowVisible;Message='检测到支付宝近期 ANR（应用无响应）记录。'}}
 if(!$fg.OnScreen -and !$fg.AlipayForeground){return [pscustomobject]@{Code='NoForegroundActivity';Pid=$pidNow;Display=$display;Foreground=$false;WindowVisible=$fg.WindowVisible;Message='支付宝当前不在屏幕显示（窗口已退到后台或被关闭，非黑屏证据）。'}}
 if($fg.WindowVisible -eq $false -and !$fg.TaskVisible){return [pscustomobject]@{Code='WindowHidden';Pid=$pidNow;Display=$display;Foreground=$false;WindowVisible=$false;Message='支付宝窗口当前不可见（未据此自动重启）。'}}
 $entries=@(Get-ModuleLogEntries $pidNow 800)
 $now=Get-DeviceEpoch
 if($entries.Count -eq 0){
  return [pscustomobject]@{Code='ModuleNotInjected';Pid=$pidNow;Display=$display;Foreground=$fg.OnScreen;Focused=$fg.AlipayForeground;WindowVisible=$fg.WindowVisible;Message='支付宝窗口在屏，但当前主进程尚未发现模块日志（可能仍在启动或尚未进入加载模块的页面）。'}
 }
 $motion=$entries | Where-Object {$_.Message -match 'motion event state:'} | Select-Object -Last 1
 $freshnessSource=if($motion){$motion}else{$entries | Select-Object -Last 1}
 $age=$now-[double]$freshnessSource.Epoch
 $hasFreshMotion=($null -ne $motion -and $age -le $script:moduleFreshSeconds)
 if($hasFreshMotion){
  return [pscustomobject]@{Code='Healthy';Pid=$pidNow;Display=$display;Foreground=$fg.OnScreen;Focused=$fg.AlipayForeground;WindowVisible=$fg.WindowVisible;FreshAgeSeconds=$age;Message='支付宝窗口在屏，模块心跳新鲜。'}
 }
 $allAge=$now-[double](($entries | Select-Object -Last 1).Epoch)
 if($allAge -le $script:moduleFreshSeconds){
  return [pscustomobject]@{Code='Healthy';Pid=$pidNow;Display=$display;Foreground=$fg.OnScreen;Focused=$fg.AlipayForeground;WindowVisible=$fg.WindowVisible;FreshAgeSeconds=$allAge;Message='支付宝窗口在屏，模块近期有活动日志。'}
 }
 return [pscustomobject]@{Code='ModuleStale';Pid=$pidNow;Display=$display;Foreground=$fg.OnScreen;Focused=$fg.AlipayForeground;WindowVisible=$fg.WindowVisible;FreshAgeSeconds=$age;Message=('支付宝窗口在屏且模块已注入，但最近 '+[int]$age+' 秒未见新的运动/模块日志（未开启模拟或未进入运动页时暂缺运动事件属正常现象，不能据此判定为 Vector 作用域错误或黑屏）。')}
}
function HasLiveModule {
 $h=Get-AlipayHealth
 return ($h.Code -eq 'Healthy')
}
function StopSimulation {
 if(!(IsConnected)){InvokeAdb @('connect',$device) -AllowFailure | Out-Null;if(!(IsConnected)){throw 'WSA 无法连接，未能确认停止。请关闭 WSA，或重连后点击停止。'}}
 if(IsConnected){InvokeRoot 'am stopservice -n lab.campus.sim/.RouteService' -AllowFailure | Out-Null;InvokeAdb @('-s',$device,'shell','content','call','--uri','content://lab.campus.sim.state','--method','stop') | Out-Null;if(IsRunning){throw '模拟尚未停止，请重试。'}}
}
function RestoreDisplaySettings {
 # Keep each monitor's native metrics. A global phone-size override clips desktop-positioned windows.
 $displays=InvokeAdb @('-s',$device,'shell','dumpsys','window','displays')
 $displayIds=@(0)
 foreach($line in $displays){if($line -match 'Display: mDisplayId=(\d+)'){$displayIds+=[int]$Matches[1]}}
 foreach($displayId in @($displayIds | Select-Object -Unique)){
  $size=InvokeAdb @('-s',$device,'shell','wm','size','-d',"$displayId")
  $density=InvokeAdb @('-s',$device,'shell','wm','density','-d',"$displayId")
  if($size -match 'Override size:'){InvokeAdb @('-s',$device,'shell','wm','size','reset','-d',"$displayId") | Out-Null}
  if($density -match 'Override density:'){InvokeAdb @('-s',$device,'shell','wm','density','reset','-d',"$displayId") | Out-Null}
  $metrics=@(InvokeAdb @('-s',$device,'shell','wm','size','-d',"$displayId")) + @(InvokeAdb @('-s',$device,'shell','wm','density','-d',"$displayId"))
  if($metrics -match 'Override (size|density):'){throw '显示区域仍存在强制缩放，请稍后重试显示修复。'}
 }
}
function Start-WsaProcess([string[]]$WsaArgs,[switch]$PassThru){
 if($PassThru){return Start-Process -FilePath $wsa -ArgumentList $WsaArgs -WindowStyle Hidden -PassThru}
 Start-Process -FilePath $wsa -ArgumentList $WsaArgs -WindowStyle Hidden
}
function OpenAlipay {
 if(IsConnected){RestoreDisplaySettings}
 Start-WsaProcess @('/launch',('wsa://'+$script:alipayPackage))
}
function Get-LastSportStopMarker {
 # Numeric epoch marker avoids string-mismatch false positives when logcat rotates or PIDs change.
 $lines=@(InvokeAdb @('-s',$device,'logcat','-d','-t','800','-v','epoch','-s','CadenceDiagnostic:I') -AllowFailure)
 $best=0.0
 foreach($line in $lines){
  $p=ConvertFrom-LogcatEpochLine ([string]$line)
  if($null -ne $p -and $p.Message -match 'native API: stopSportDetect$' -and $p.Epoch -gt $best){$best=$p.Epoch}
 }
 return $best
}
function LastRunEnd {return (Get-LastSportStopMarker)}
function LastSportEvent {
 # Kept only for diagnostic reference (last matching line for current boot, never used alone to decide a live run).
 $lines=@(InvokeAdb @('-s',$device,'logcat','-d','-t','2500','-v','epoch','-s','CadenceDiagnostic:I') -AllowFailure)
 return (@($lines | Where-Object {$_ -match 'native API: (start|stop)SportDetect$'} | Select-Object -Last 1))
}
function Read-SportStateCache {
 if(!$script:sportStatePath -or !(Test-Path -LiteralPath $script:sportStatePath)){return $null}
 try{return (Get-Content -Raw -LiteralPath $script:sportStatePath | ConvertFrom-Json)}catch{return $null}
}
function Clear-SportStateCache {
 if($script:sportStatePath -and (Test-Path -LiteralPath $script:sportStatePath)){
  try{Remove-Item -LiteralPath $script:sportStatePath -Force -ErrorAction Stop}catch{}
 }
}
function Save-SportStateCache([int]$ProcessId,[double]$StartEpoch,[double]$ProcessStartEpoch,[string]$BootId){
 if(!$script:sportStatePath){return}
 $state=[ordered]@{Pid=$ProcessId;StartEpoch=$StartEpoch;ProcessStartEpoch=$ProcessStartEpoch;BootId=$BootId;SavedAtUtc=[DateTime]::UtcNow.ToString('o')}
 $tempPath=$script:sportStatePath+'.tmp'
 try{
  [IO.File]::WriteAllText($tempPath,($state|ConvertTo-Json -Compress),(New-Object Text.UTF8Encoding($false)))
  Move-Item -LiteralPath $tempPath -Destination $script:sportStatePath -Force -ErrorAction Stop
 }catch{}
}
function Test-SportStateCache($Cache,[int]$ProcessId,$Boot,[double]$ProcessStartEpoch){
 if($null -eq $Cache -or [int]$Cache.Pid -ne $ProcessId -or !$Boot.BootId -or [string]$Cache.BootId -ne [string]$Boot.BootId){return $false}
 $start=0.0
 if(![double]::TryParse([string]$Cache.StartEpoch,[ref]$start)){return $false}
 $age=[double]$Boot.Now-$start
 $afterProcessStart=($ProcessStartEpoch -le 0) -or ($start -ge ($ProcessStartEpoch-5))
 return ($start -ge ([double]$Boot.BootEpoch-2) -and $afterProcessStart -and $age -ge -5 -and $age -le $script:sportStateMaxAgeSeconds)
}
function Get-SportTimingState {
 # Persist an actually observed start so logcat rotation cannot remove the active-run safety lock.
 # The cache is valid only for the same PID, process generation and WSA boot; it never infers a run from sensor subscriptions.
 $pidNow=Get-AlipayPid
 if($pidNow -le 0){Clear-SportStateCache;return [pscustomobject]@{Timing=$false;Known=$true;Reason='ProcessExited';Pid=0}}
 $boot=Get-WsaBootInfo
 $etimes=Get-ProcessAgeSeconds $pidNow
 $procStart=if($null -ne $etimes){[double]$boot.Now-$etimes}else{0.0}
 $cache=Read-SportStateCache
 $cacheValid=Test-SportStateCache $cache $pidNow $boot $procStart
 $lines=@(InvokeAdb @('-s',$device,'logcat','-d','-t','3000','-v','epoch','-s','CadenceDiagnostic:I') -AllowFailure)
 $ownEvents=@()
 foreach($line in $lines){
  $p=ConvertFrom-LogcatEpochLine ([string]$line)
  if($null -ne $p -and $p.Pid -eq $pidNow -and $p.Message -match 'native API: (start|stop)SportDetect$'){$ownEvents+=$p}
 }
 $last=$ownEvents | Sort-Object Epoch | Select-Object -Last 1
 if($null -ne $last -and $last.Message -match 'stopSportDetect$'){
  # A stop older than the cached start belongs to an earlier run and must not clear the newer lock.
  if($cacheValid -and [double]$cache.StartEpoch -gt [double]$last.Epoch){return [pscustomobject]@{Timing=$true;Known=$true;Reason='ConfirmedCurrentPidTimingCached';Pid=$pidNow;EventEpoch=[double]$cache.StartEpoch}}
  Clear-SportStateCache
  return [pscustomobject]@{Timing=$false;Known=$true;Reason='LatestIsStop';Pid=$pidNow}
 }
 if($null -ne $last){
  $isCurrentGeneration=($last.Epoch -ge ($boot.BootEpoch-2)) -and ($last.Epoch -ge ($procStart-5)) -and (($boot.Now-$last.Epoch) -ge -5) -and (($boot.Now-$last.Epoch) -le $script:sportStateMaxAgeSeconds)
  if($isCurrentGeneration){
   Save-SportStateCache $pidNow $last.Epoch $procStart $boot.BootId
   return [pscustomobject]@{Timing=$true;Known=$true;Reason='ConfirmedCurrentPidTiming';Pid=$pidNow;EventEpoch=$last.Epoch}
  }
  Clear-SportStateCache
  return [pscustomobject]@{Timing=$false;Known=$true;Reason='StaleStartBeforeBootOrProcess';Pid=$pidNow;EventEpoch=$last.Epoch}
 }
 if($cacheValid){return [pscustomobject]@{Timing=$true;Known=$true;Reason='ConfirmedCurrentPidTimingCached';Pid=$pidNow;EventEpoch=[double]$cache.StartEpoch}}
 Clear-SportStateCache
 return [pscustomobject]@{Timing=$false;Known=$true;Reason='NoSportEventForCurrentPid';Pid=$pidNow}
}
function ConnectWsa {
 if(!(IsConnected)){
  Start-WsaProcess @('/launch','wsa://system')
  $ready=$false
  $deadline=[DateTime]::UtcNow.AddMinutes(3)
  $unauthorizedSince=$null;$noticeShown=$false;$retriedUnauthorized=$false
  while([DateTime]::UtcNow -lt $deadline){
   InvokeAdb @('connect',$device) -AllowFailure | Out-Null
   if(IsConnected){$ready=$true;break}
   if(IsUnauthorized){
    if(!$unauthorizedSince){$unauthorizedSince=[DateTime]::UtcNow}
    if(!$noticeShown){
     $noticeShown=$true
     Report '等待 ADB 授权。若没有 Allow，在 WSA 高级设置打开 Manage developer settings，关开 USB 调试。' 'Starting'
     try {Start-Process 'wsa-settings:'} catch {}
    }
    if(!$retriedUnauthorized -and ([DateTime]::UtcNow-$unauthorizedSince).TotalSeconds -ge 20){
     $retriedUnauthorized=$true
     Report '正在重新连接调试通道，请留意安卓授权弹窗；如果仍未出现，请按教程关闭再开启 USB 调试。' 'Starting'
     InvokeAdb @('disconnect',$device) -AllowFailure | Out-Null
    }
   }else{$unauthorizedSince=$null}
   Wait-Seconds 2
  }
  if(!$ready){if(IsUnauthorized){throw 'WSA 调试仍未授权。请按教程第 10-12 页关闭再开启 USB 调试，允许电脑调试后，返回 02 重新点击开始。'};throw 'WSA 连接失败，请确认 WSA 开发人员模式已开启，打开 WSA 的文件并等待启动后重试。'}
 }
 # sys.boot_completed=1 alone is not enough: wait for package/activity services and Root/Magisk runtime.
 for($attempt=0;$attempt -lt 45;$attempt++){
  $bootOk=((InvokeAdb @('-s',$device,'shell','getprop','sys.boot_completed') -AllowFailure | Out-String).Trim() -eq '1')
  $pmOk=((InvokeAdb @('-s',$device,'shell','pm','path','android') -AllowFailure | Out-String) -match 'package:')
  $anim=(InvokeAdb @('-s',$device,'shell','getprop','init.svc.bootanim') -AllowFailure | Out-String).Trim()
  $animOk=($anim -in @('','stopped'))
  $rootOk=$false
  try{if(((InvokeRoot 'echo ROOT_RUNTIME_OK' -AllowFailure | Out-String) -match 'ROOT_RUNTIME_OK')){$rootOk=$true}}catch{}
  if($bootOk -and $pmOk -and $animOk -and $rootOk){
   if(!$script:wsaSettled){
    # Let boot broadcast receivers and Alipay's boot-triggered services finish initial startup before we touch Alipay.
    Wait-Seconds $script:bootSettleSeconds
    $script:wsaSettled=$true
   }
   return
  }
  Wait-Seconds 2
 }
 throw 'WSA 系统或模块运行时尚未稳定完成启动，请稍后再点击开始。'
}
function Assert-NoActiveRunBeforeDisruptiveAction([string]$OperationName){
 $sport=Get-SportTimingState
 if($sport.Timing){throw ('检测到校园跑正在计时，已取消「'+$OperationName+'」以保护跑步现场。')}
 return $sport
}
function FreshWsaSession {
 Assert-NoActiveRunBeforeDisruptiveAction '重启 WSA' | Out-Null
 StopSimulation
 $shutdown=Start-WsaProcess @('/shutdown') -PassThru
 try{if($null -ne $shutdown -and !$shutdown.WaitForExit(20000)){throw 'WSA 关闭超时，未强制结束进程，请稍后重试。'}}finally{if($null -ne $shutdown){$shutdown.Dispose()}}
 $closed=$false
 for($attempt=0;$attempt -lt 15;$attempt++){if(!(IsConnected)){$closed=$true;break};Wait-Seconds 1}
 if(!$closed){throw 'WSA 仍在运行，未能清理旧图形会话。'}
 $script:rootExecutable=$null
 $script:wsaSettled=$false
 ConnectWsa
}
function LastGraphicsError {
 # Only severe rendering failures; a lone EGL_BAD_ACCESS line is not sufficient to declare a broken graphics session.
 return (@(InvokeAdb @('-s',$device,'logcat','-d','-t','800','-v','epoch','-s','EGL_emulation:E','OpenGLRenderer:F') -AllowFailure) | Where-Object {$_ -match 'EGL_BAD_ALLOC|error 0x3003|drawRenderNode called on a context with no surface'} | Select-Object -Last 1)
}
function Restart-AlipaySafely([switch]$ForceStop){
 # Re-check timing right before force-stop to close the check-then-act race window.
 if($ForceStop){
  $pidBefore=Get-AlipayPid
  if($pidBefore -gt 0){
   $age=Get-ProcessAgeSeconds $pidBefore
   if($null -ne $age -and $age -lt $script:minProcessAgeBeforeForceStop){
    # Avoid killing Alipay while boot-triggered services are still initializing (before the final timing check).
    Wait-Seconds ([math]::Ceiling($script:minProcessAgeBeforeForceStop-$age))
   }
  }
  # Re-confirm timing immediately before force-stop so no sleep opens a check-then-act race window.
  Assert-NoActiveRunBeforeDisruptiveAction '强制停止并重开支付宝' | Out-Null
  InvokeAdb @('-s',$device,'shell','am','force-stop',$script:alipayPackage) | Out-Null
 }
 OpenAlipay
 InvokeAdb @('-s',$device,'shell','am','broadcast','-a','lab.campus.sim.HIDE_PANEL','-p','lab.campus.sim') -AllowFailure | Out-Null
}
function Wait-AlipayReady([int]$TimeoutSeconds=45){
 $deadline=[DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
 $lastCode='Unknown'
 while([DateTime]::UtcNow -lt $deadline){
  $h=Get-AlipayHealth
  $lastCode=$h.Code
  if($h.Code -eq 'Healthy'){return $h}
  Wait-Seconds 2
 }
 return [pscustomobject]@{Code=$lastCode;Healthy=$false}
}
function WatchRun($baseline){
 $graphicsBaseline=LastGraphicsError
 $tick=0
 while($true){
  Wait-Seconds 3
  $tick++
  if(!(IsConnected)){Report 'WSA 已断开，当前状态无法确认；重连后请先检查或停止模拟。' 'Disconnected';return}
  if(!(IsRunning)){Report '模拟已停止。' 'Stopped';return}
  $latestStop=Get-LastSportStopMarker
  if($null -ne $baseline -and $latestStop -gt [double]$baseline){StopSimulation;Report '检测到跑步结束，已自动停止模拟。' 'Stopped';return}
  if(($tick % 4) -eq 1){
   $h=Get-AlipayHealth
   if($h.Code -eq 'ProcessExited'){Report '支付宝进程已退出（模拟服务仍在运行）。如非本人关闭，可在非计时状态点击黑屏重开支付宝。' 'ProcessExited'}
   elseif($h.Code -eq 'Anr'){Report '检测到支付宝 ANR（无响应）。如界面持续卡住，请先结束跑步或确认未在计时后重开支付宝。' 'Anr'}
   elseif($h.Code -in @('Healthy','ModuleStale','ModuleNotInjected') -and $h.Foreground){
    $graphicsError=LastGraphicsError
    if($graphicsError -and $graphicsError -ne $graphicsBaseline){
     $graphicsBaseline=$graphicsError
     Report '检测到严重图形异常。请结束当前跑步后点击黑屏重开支付宝（本次不会自动重启）。' 'GraphicsError'
    }
   }
  }
 }
}
function Start-RouteSimulationForFreshRun {
 Report '正在准备框架和定位服务…' 'Starting'
 InvokeAdb @('-s',$device,'push',(Join-Path $PSScriptRoot 'campus-prepare.sh'),'/data/local/tmp/campus-prepare.sh') | Out-Null
 $prepared=InvokeRoot 'sh /data/local/tmp/campus-prepare.sh'
 if($prepared -notmatch 'FRAMEWORK_(READY|RESTORED)'){throw '校园跑框架准备失败，请检查 Magisk 和 Vector。'}
 if($prepared -match 'FRAMEWORK_RESTORED'){FreshWsaSession}
 Report '正在检查框架和运动权限…' 'Starting'
 CheckFramework
 InvokeAdb @('-s',$device,'shell','cmd','appops','set','lab.campus.sim','android:mock_location','allow') | Out-Null
 $mockLocationStatus=InvokeAdb @('-s',$device,'shell','cmd','appops','get','lab.campus.sim','android:mock_location')
 if(!($mockLocationStatus -match '^MOCK_LOCATION:\s+allow(?:;|\s|$)')){throw '路线定位权限未生效，请重新运行 01 安装并查看提示。'}
 InvokeAdb @('-s',$device,'shell','pm','grant',$script:alipayPackage,'android.permission.ACTIVITY_RECOGNITION') | Out-Null
 InvokeAdb @('-s',$device,'shell','cmd','appops','set',$script:alipayPackage,'ACTIVITY_RECOGNITION','allow') | Out-Null
 $configPath=Join-Path $env:TEMP 'campus-run-config.json'
 if(!(Test-Path -LiteralPath $configPath)){throw '未找到路线配置，请先在控制窗口绘制地图路线或选择 GPX。'}
 InvokeAdb @('-s',$device,'push',$configPath,'/data/local/tmp/campus-run-config.json') | Out-Null
 InvokeAdb @('-s',$device,'shell','chmod','644','/data/local/tmp/campus-run-config.json') | Out-Null
 $script:simulationStartedByThisAction=$true
 InvokeRoot 'am start-foreground-service -n lab.campus.sim/.RouteService' | Out-Null
 Wait-Seconds 0.5
 if(!(IsRunning)){throw '模拟未能启动，请打开原控制程序查看提示。'}
}
if(!$NoMain){
try {
 switch($Action){
  'Status' {
   if(!(IsConnected)){Report 'WSA 尚未连接，点击开始可自动连接。' 'Offline'}
   elseif(IsRunning){
    CheckFramework
    $h=Get-AlipayHealth
    if($h.Code -eq 'Healthy'){Report '模拟正在运行，支付宝模块与前台窗口正常。' 'Running'}
    elseif($h.Code -in @('DisplayOff','NoForegroundActivity')){Report ('模拟正在运行。'+$h.Message) 'Running'}
    else{Report ('模拟服务已运行。'+$h.Message+'（未确认前不会自动重启。）') 'Unchecked'}
   }else{Report '模拟已停止。' 'Stopped'}
   return
  }
  'Stop' {StopSimulation;Report '模拟已停止。' 'Stopped';return}
  'Watch' {WatchRun (LastRunEnd);return}
  'OpenAlipay' {OpenAlipay;Report '已打开支付宝。' 'Info';return}
 }
 $recover=$Action -eq 'RecoverAlipay'
 Report '正在连接 WSA…' 'Starting'
 ConnectWsa
 $sport=Get-SportTimingState
 if($sport.Timing){
  $script:preserveExistingRun=$true
  if(!(IsRunning)){throw '检测到校园跑正在计时，但模拟服务已停止；请先结束本次跑步再修复。'}
  Report '确认当前支付宝进程正在计时，保留当前会话，不执行重启或强停。' 'Running'
  if(!$Once){WatchRun (LastRunEnd)}
  return
 }
 $wasSimulationRunning=IsRunning
 $resumeSimulation=$recover -and $wasSimulationRunning
 if($resumeSimulation){
  CheckFramework
  $baseline=LastRunEnd
 }else{
  Start-RouteSimulationForFreshRun
  $baseline=LastRunEnd
 }
 Report '正在打开支付宝并验证前台窗口与模块状态…' 'Starting'
 # Fresh Start does not blindly force-stop a just-booted Alipay; it only force-stops after minimum process age and a sport re-check.
 $force=$recover
 Restart-AlipaySafely -ForceStop:$force
 $readyResult=Wait-AlipayReady 45
 if($readyResult.Code -ne 'Healthy' -and $recover){
  # Tier 2 recovery: graded fallback to a full FreshWsaSession, but ONLY when not timing and after re-confirming.
  Report '重开支付宝后仍未确认健康（当前状态：'+$readyResult.Code+'），准备升级恢复…' 'Starting'
  Assert-NoActiveRunBeforeDisruptiveAction '重启 WSA 进行升级恢复' | Out-Null
  FreshWsaSession
  if($wasSimulationRunning){
   # Restore the location service using its untouched on-device config and parameters.
   InvokeAdb @('-s',$device,'shell','cmd','appops','set','lab.campus.sim','android:mock_location','allow') -AllowFailure | Out-Null
   InvokeRoot 'am start-foreground-service -n lab.campus.sim/.RouteService' -AllowFailure | Out-Null
   Wait-Seconds 1
  }
  CheckFramework
  Restart-AlipaySafely -ForceStop
  $readyResult=Wait-AlipayReady 45
 }
 if($readyResult.Code -ne 'Healthy'){
  $reason=switch($readyResult.Code){
   'ModuleNotInjected' {'当前支付宝进程未发现模块日志（可能未注入或仍在初始化）'}
   'ModuleStale' {'模块已加载但近期没有新的运动/模块活动日志'}
   'NoForegroundActivity' {'支付宝未能进入前台显示 Activity'}
   'WindowHidden' {'支付宝前台窗口不可见'}
   'DisplayOff' {'显示仍处于关闭状态'}
   'ProcessExited' {'支付宝进程未能保持运行'}
   'Anr' {'支付宝出现 ANR 无响应'}
   default {'未通过前台与模块健康检查'}
  }
  throw ('支付宝启动后验证未通过：'+$reason+'。未继续自动重启；请先运行 04 故障诊断保留现场。')
 }
 if(!(IsRunning)){throw '模拟服务已停止，请重新点击开始。'}
 Report '已就绪：支付宝前台与模块状态已确认，显示和运动权限已配置。进入校园跑，按提示验证后开始。' 'Running'
 if($Once){return}
 WatchRun $baseline
}catch{
 if($script:simulationStartedByThisAction -and !$script:preserveExistingRun){try{StopSimulation}catch{}}
 Report $_.Exception.Message 'Error'
}
}
