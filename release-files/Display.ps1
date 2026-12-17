param([switch]$Demo,[switch]$ManagedLaunch,[string]$UpdateToken="",[long]$ResumeSinceUtcTicks=0)
$script:applyUpdate=$false
$script:updateJob=$null
$script:updateRunspace=$null
$ErrorActionPreference='Stop'
$root=$PSScriptRoot
$stateFile=Join-Path $root 'state.json'; $paidFile=Join-Path $root 'paid.json'
$logFile=Join-Path $root 'display.log'
function Log([string]$s) { try { Add-Content -LiteralPath $logFile -Value ('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date),$s) -Encoding UTF8 } catch {} }
Add-Type -AssemblyName PresentationFramework,PresentationCore,WindowsBase,System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PivNative {
 [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left,Top,Right,Bottom; }
 [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
 [DllImport("dwmapi.dll")] private static extern int DwmSetWindowAttribute(IntPtr h, int attribute, ref int value, int size);
 public static int ExcludeFromPeek(IntPtr h) { int enabled = 1; return DwmSetWindowAttribute(h, 12, ref enabled, sizeof(int)); }
 [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
 [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int command);
 [DllImport("user32.dll")] public static extern bool ClipCursor(ref RECT r);
 [DllImport("user32.dll", EntryPoint="ClipCursor")] public static extern bool ReleaseCursor(IntPtr r);
 [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int k);
 [DllImport("user32.dll",SetLastError=true)] public static extern bool SetWindowPos(IntPtr h,IntPtr after,int x,int y,int w,int hgt,uint flags);
 [DllImport("user32.dll",EntryPoint="GetWindowLongW")] public static extern int GetWindowLong(IntPtr h,int index);
 [DllImport("user32.dll",EntryPoint="SetWindowLongW")] public static extern int SetWindowLong(IntPtr h,int index,int val);
}
'@
[PivNative]::SetProcessDPIAware() | Out-Null
$mutex = New-Object System.Threading.Mutex($false,'Local\PivlandDisplayV1')
$owned=$false; $timer=$null; $media=$null; $script:photoJob=$null; $script:photoRunspace=$null
try {
 try { $owned=$mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $owned=$true }
 if (!$owned) { throw 'Программа уже запущена.' }
 $screens=@([System.Windows.Forms.Screen]::AllScreens)
 $primary=[System.Windows.Forms.Screen]::PrimaryScreen
 $target=@($screens | Where-Object { !$_.Primary } | Sort-Object DeviceName | Select-Object -First 1)
 if (!$target.Count -and !$Demo) { throw 'Второй монитор не найден. В Windows выберите Win+P → Расширить.' }
 $isDual=$target.Count -gt 0
 if (!$isDual) { $target=@($primary) }
 $bounds=$target[0].Bounds
 [xml]$xaml=Get-Content -LiteralPath (Join-Path $root 'Display.xaml') -Raw -Encoding UTF8
 $reader=New-Object System.Xml.XmlNodeReader $xaml
 $win=[Windows.Markup.XamlReader]::Load($reader)
 $ui=@{}; foreach($n in 'DesignRoot','Bubbles','Receipt','Clock','Rows','ItemsScroll','ModeText','ItemCount','Discount','BonusPanel','Bonus','CashbackPanel','Cashback','AvailablePanel','Available','SpentPanel','Spent','EarnPanel','Earn','Total','Hint','Idle','Welcome','SiteQR','AdImage','AdVideo','Thanks','PaidTotal','PaidEarnPanel','PaidEarn','PaidSpentPanel','PaidSpent','BrandFallback','HeaderLogo','WelcomeLogo','ThanksLogo','PromoBorder','PromoTitle','PromoText','PromoArea','PromoAmount','PromoProgress','PromoNextBorder','PromoNextTitle','PromoNextAmount','PromoNextText','PromoNextProgress','RecPanel','RecCards','WheelOverlay','WheelDisc','WheelRotation','WheelHeadline','WheelDetail') { $ui[$n]=$win.FindName($n) }
 # Preserve uniform scaling while adapting the design canvas to the physical monitor aspect.
 $designHeight=720.0
 if($isDual -and $bounds.Width -gt 0){ $designHeight=1280.0 * $bounds.Height / $bounds.Width }
 $ui.DesignRoot.Height=$designHeight
 $media=$ui.AdVideo
 $ui.SiteQR.Source=New-Object Windows.Media.Imaging.BitmapImage ([Uri](Join-Path $root 'site-qr.png'))
 # Load the original brand asset unchanged; retain existing text if not installed.
 try {
  $logoPath=Join-Path $root 'logo.png'
  if([IO.File]::Exists($logoPath)){
   $brand=New-Object Windows.Media.Imaging.BitmapImage;$brand.BeginInit();$brand.CacheOption='OnLoad';$brand.DecodePixelWidth=480;$brand.UriSource=[Uri]$logoPath;$brand.EndInit();$brand.Freeze()
   foreach($n in 'HeaderLogo','WelcomeLogo','ThanksLogo'){$ui[$n].Source=$brand;$ui[$n].Visibility='Visible'}
   $ui.BrandFallback.Visibility='Collapsed'
  }
 }catch{Log ('Logo: '+$_.Exception.Message)}
 $script:mode=''; $script:lockMouse=$isDual; $script:wasLocked=$false; $script:pressed=@{}; $script:adUntil=[datetime]::MinValue; $script:adIndex=-1; $script:lastRender=''; $script:paidUntil=[datetime]::MinValue; $script:paidStamp=[datetime]::MinValue; $script:stateStamp=[datetime]::MinValue; $script:current=$null; $script:paid=$null; $script:started=[datetime]::UtcNow; $script:demoStep=0; $script:demoNext=[datetime]::UtcNow.AddSeconds(4)
 # Preserve receipts arriving during a short managed restart, not old transactions.
 if($ManagedLaunch -and $ResumeSinceUtcTicks -gt 0){try{$resume=[datetime]::new($ResumeSinceUtcTicks,[DateTimeKind]::Utc);if($resume -le $script:started -and $resume -ge $script:started.AddMinutes(-2)){$script:started=$resume}}catch{}}
 $culture=[Globalization.CultureInfo]::GetCultureInfo('ru-RU')
 function Money($v) { try { return ([decimal]$v).ToString('N2',$culture)+' ₽' } catch { return '—' } }
 function Qty($v) { try { return ([decimal]$v).ToString('0.###',$culture) } catch { return '—' } }
 function Brush([string]$hex) { return [Windows.Media.BrushConverter]::new().ConvertFromString($hex) }
 # Photo cache: network I/O runs in an independent PowerShell runspace.
 $script:photoEndpoint=''; $script:photoCache=Join-Path $root 'photo-cache'; $script:photoRetry=@{}; $script:photoWanted=@{}; $script:photoEnabled=$false
 try {
  $ep=(Get-Content -LiteralPath (Join-Path $root 'photo-url.txt') -Raw -Encoding UTF8).Trim()
  $uri=[Uri]$ep
  if($uri.IsAbsoluteUri -and $uri.Scheme -eq 'https' -and !$uri.Query -and !$uri.Fragment -and !$uri.UserInfo){
   [void][IO.Directory]::CreateDirectory($script:photoCache); $script:photoEndpoint=$ep
   $script:photoWorker=Get-Content -LiteralPath (Join-Path $root 'PhotoWorker.ps1') -Raw -Encoding UTF8
   $script:photoEnabled=$true
  }
 } catch { Log ('Photo setup: '+$_.Exception.Message) }
 function PhotoPath([string]$sku){
  $sha=[Security.Cryptography.SHA256]::Create();try{$key=([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($sku)))).Replace('-','').ToLowerInvariant()}finally{$sha.Dispose()}
  Join-Path $script:photoCache ($key+'.jpg')
 }
 function PhotoSku($item){$sku=([string]$item.sku).Trim();if($sku -match '\A[\p{L}\p{N}_.-]{1,64}\z'){return $sku};return ''}
 function LoadPhoto($img,[string]$path){
  try {
   if(![IO.File]::Exists($path)){ $img.Source=$null;return }
   $b=New-Object Windows.Media.Imaging.BitmapImage;$b.BeginInit();$b.CacheOption='OnLoad';$b.CreateOptions='IgnoreImageCache';$b.DecodePixelWidth=160;$b.UriSource=[Uri]$path;$b.EndInit();$b.Freeze();$img.Source=$b
  } catch {$img.Source=$null;try{[IO.File]::Delete($path)}catch{}}
 }
 function AddProduct($grid,$item){
  $g=New-Object Windows.Controls.Grid
  $g.Margin='0,0,8,0'
  $sku=PhotoSku $item
  if($script:photoEnabled){
   $c=New-Object Windows.Controls.ColumnDefinition;$c.Width=[Windows.GridLengthConverter]::new().ConvertFromString('46');[void]$g.ColumnDefinitions.Add($c)
  }
  if($script:photoEnabled -and $sku){
   $frame=New-Object Windows.Controls.Border;$frame.Width=40;$frame.Height=40;$frame.CornerRadius='5';$frame.Background=[Windows.Media.Brushes]::Transparent;$frame.VerticalAlignment='Center';$frame.HorizontalAlignment='Left'
   $inner=New-Object Windows.Controls.Grid
   $img=New-Object Windows.Controls.Image;$img.Stretch='Uniform';$img.Margin='1';[void]$inner.Children.Add($img);$frame.Child=$inner;[void]$g.Children.Add($frame)
   $path=PhotoPath $sku; LoadPhoto $img $path
   # Empty slot until an actual picture is available.
   if(!$script:photoWanted.ContainsKey($sku)){$script:photoWanted[$sku]=@{path=$path;views=@()}}
   $script:photoWanted[$sku].views+=@{img=$img}
  }
  $c=New-Object Windows.Controls.ColumnDefinition;$c.Width=[Windows.GridLengthConverter]::new().ConvertFromString('*');[void]$g.ColumnDefinitions.Add($c)
  $t=New-Object Windows.Controls.TextBlock;$t.Text=[string]$item.name;$t.FontFamily=[Windows.Media.FontFamily]::new('Segoe UI');$t.FontSize=16;$t.Foreground=Brush '#F8FAFC';$t.FontWeight='SemiBold';$t.TextWrapping='Wrap';$t.VerticalAlignment='Center';$t.MaxHeight=43;$t.TextTrimming='CharacterEllipsis';$namePanel=New-Object Windows.Controls.StackPanel;$namePanel.VerticalAlignment='Center';[void]$namePanel.Children.Add($t)
  if($item.gift -eq $true -and $null -ne $item.sum -and [decimal]$item.sum -eq 0){$tag=New-Object Windows.Controls.TextBlock;$tag.Text='ПОДАРОК';$tag.Foreground=Brush '#34D399';$tag.FontSize=10;$tag.FontWeight='Bold';[void]$namePanel.Children.Add($tag)}
  [Windows.Controls.Grid]::SetColumn($namePanel,$g.ColumnDefinitions.Count-1);[void]$g.Children.Add($namePanel)
  [Windows.Controls.Grid]::SetColumn($g,0);[void]$grid.Children.Add($g)
 }
 function PhotoTick {
  if(!$script:photoEnabled){return}
  $now=[datetime]::UtcNow
  if($script:photoJob){
   if(!$script:photoJob.async.IsCompleted){return}
   $j=$script:photoJob;$status='error'
   try{$result=@($j.ps.EndInvoke($j.async));if($result.Count){$status=[string]$result[-1]}}catch{}finally{$j.ps.Dispose();$script:photoJob=$null}
   $script:photoRetry[$j.sku]=$now.AddMinutes($(if($status -eq 'missing'){15}elseif($status -eq 'ok'){1}else{2}))
   if($script:photoWanted.ContainsKey($j.sku)){
    foreach($v in $script:photoWanted[$j.sku].views){LoadPhoto $v.img $j.path}
   }
   if($script:recPhotoWanted -and $script:recPhotoWanted.ContainsKey($j.sku)){foreach($v in $script:recPhotoWanted[$j.sku].views){LoadPhoto $v.img $j.path}}
  }
  if($script:mode -ne 'receipt' -or $Demo){return}
  $wanted=@{};foreach($k in $script:recPhotoWanted.Keys){$wanted[$k]=$script:recPhotoWanted[$k]};foreach($k in $script:photoWanted.Keys){$wanted[$k]=$script:photoWanted[$k]}
  foreach($sku in @($wanted.Keys)){
   if($script:photoRetry.ContainsKey($sku) -and $script:photoRetry[$sku] -gt $now){continue}
   $path=$wanted[$sku].path
   if([IO.File]::Exists($path) -and [IO.File]::GetLastWriteTimeUtc($path) -gt $now.AddHours(-24)){continue}
   if(!$script:photoRunspace){$script:photoRunspace=[RunspaceFactory]::CreateRunspace();$script:photoRunspace.Open()}
   $ps=[PowerShell]::Create();$ps.Runspace=$script:photoRunspace
   try{[void]$ps.AddScript($script:photoWorker).AddArgument($script:photoEndpoint).AddArgument($sku).AddArgument($path);$async=$ps.BeginInvoke();$script:photoJob=@{ps=$ps;async=$async;sku=$sku;path=$path}}
   catch{$ps.Dispose();$script:photoRetry[$sku]=$now.AddMinutes(2)}
   break
  }
 }
 # Centrally managed playlist. Network and disk downloads never run on the WPF dispatcher.
 $script:adJob=$null;$script:adRunspace=$null;$script:adConfig=$null;$script:adSyncNext=[datetime]::MinValue;$script:adManifestStamp=[datetime]::MinValue;$script:adManifest=$null;$script:adKey='';$script:adPlaying=$null
 try {
  if(!$Demo){
   $cfg=ConvertFrom-Json -InputObject ([IO.File]::ReadAllText((Join-Path $root 'ad-config.json'),[Text.Encoding]::UTF8))
   $uri=[Uri]$cfg.endpoint
   if($cfg.enabled -eq $true -and $cfg.shop -cin @('00П1','00П2','00П3','00ПБ','00PG','00P5','00P7') -and $uri.IsAbsoluteUri -and $uri.Scheme -eq 'https' -and !$uri.Query -and !$uri.Fragment -and !$uri.UserInfo){
    $script:adConfig=$cfg;$sha=[Security.Cryptography.SHA256]::Create();try{$key=([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($cfg.endpoint+'|'+$cfg.shop))))).Replace('-','').ToLowerInvariant()}finally{$sha.Dispose()};$script:adCache=Join-Path (Join-Path $root 'ad-cache') $key
    [void][IO.Directory]::CreateDirectory($script:adCache);$script:adWorker=Get-Content -LiteralPath (Join-Path $root 'AdWorker.ps1') -Raw -Encoding UTF8
   }
  }
 } catch { $script:adConfig=$null; Log ('Ad setup: '+$_.Exception.Message) }
 function ReadAdManifest {
  if(!$script:adConfig){return}
  $path=Join-Path $script:adCache 'playlist.json'
  if(![IO.File]::Exists($path)){return}
  try {
   $stamp=[IO.File]::GetLastWriteTimeUtc($path);if($stamp -eq $script:adManifestStamp){return}
   $m=ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($path,[Text.Encoding]::UTF8));if($m.version -ne 1 -or $m.shop -cne $script:adConfig.shop -or $null -eq $m.items){return}
   $script:adManifest=$m;$script:adManifestStamp=$stamp
  }catch{}
 }
 function RemoteAds {
  if(!$script:adManifest){return}
  $epoch=[long][math]::Floor(([datetime]::UtcNow-[datetime]::new(1970,1,1,0,0,0,[DateTimeKind]::Utc)).TotalSeconds)
  foreach($x in @($script:adManifest.items)){
   if(!$x -or [string]$x.id -cnotmatch '^[a-f0-9]{32}$' -or [string]$x.sha256 -cnotmatch '^[a-f0-9]{64}$' -or [string]$x.ext -cnotmatch '^(jpg|png|mp4)$'){continue}
   if(($null -ne $x.start -and $epoch -lt [long]$x.start) -or ($null -ne $x.end -and $epoch -ge [long]$x.end)){continue}
   $path=Join-Path $script:adCache ($x.id+'-'+$x.sha256+'.'+$x.ext)
   if([IO.File]::Exists($path) -and ([IO.FileInfo]::new($path)).Length -eq [long]$x.bytes){[pscustomobject]@{path=$path;key=($x.id+'-'+$x.sha256);duration=[int]$x.duration;video=($x.ext -eq 'mp4')}}
  }
 }
 function AdTick {
  if(!$script:adConfig){return}
  $now=[datetime]::UtcNow
  if($script:adJob -and $script:adJob.async.IsCompleted){
   $j=$script:adJob;$status='error';try{$r=@($j.ps.EndInvoke($j.async));if($r.Count){$status=[string]$r[-1]}}catch{Log ('Ad sync: '+$_.Exception.Message)}finally{$j.ps.Dispose();$script:adJob=$null}
   $script:adSyncNext=$now.AddSeconds($(if($status -eq 'more'){2}else{60}))
  }
  if(!$script:adJob -and $now -ge $script:adSyncNext){
   try{
    if(!$script:adRunspace){$script:adRunspace=[RunspaceFactory]::CreateRunspace();$script:adRunspace.Open()}
    $ps=[PowerShell]::Create();$ps.Runspace=$script:adRunspace
    try{[void]$ps.AddScript($script:adWorker).AddArgument([string]$script:adConfig.endpoint).AddArgument([string]$script:adConfig.shop).AddArgument($script:adCache);$script:adJob=@{ps=$ps;async=$ps.BeginInvoke()}}catch{$ps.Dispose();throw}
   }catch{Log ('Ad startup: '+$_.Exception.Message);$script:adSyncNext=$now.AddSeconds(60)}
  }
  ReadAdManifest
  if($script:mode -eq 'idle' -and $script:adManifest){
   $active=@(RemoteAds);$key=(@($active | ForEach-Object {$_.key+'='+$_.duration}) -join '|')
   if($key -ne $script:adKey){
    $script:adKey=$key
    if($script:adPlaying -and !(@($active | ForEach-Object {$_.key}) -contains $script:adPlaying)){$script:adIndex=-1;NextAd}
    elseif(!$script:adPlaying -and $active.Count){$script:adIndex=0;NextAd}
   }
  }
 }
 # Updates are downloaded and verified in a background runspace. Only the stable
 # launcher can replace files, after an explicit idle exit from this display.
 $script:testUpdates=[IO.File]::Exists((Join-Path $root 'update-test.flag'))
 $script:updateKey=if($script:testUpdates){'update-test-public.xml'}else{'update-public.xml'}
 $script:updateInterval=if($script:testUpdates){10}else{600}
 $script:updateNext=[datetime]::UtcNow.AddSeconds($(if($script:testUpdates){2}else{15}));$script:updatePending='';$script:idleSince=[datetime]::MinValue
 function UpdateTick([datetime]$now){
  if($Demo -or !$ManagedLaunch){return}
  if($script:updateJob -and $script:updateJob.async.IsCompleted){
   $j=$script:updateJob;try{$out=@($j.ps.EndInvoke($j.async));if($out.Count){$script:updatePending=[string]$out[-1]}}catch{Log ('Update check: '+$_.Exception.Message)}finally{$j.ps.Dispose();$script:updateJob=$null}
   $script:updateNext=$now.AddSeconds($script:updateInterval)
  }
  if(!$script:updateJob -and !$script:updatePending -and $now -ge $script:updateNext -and [IO.File]::Exists((Join-Path $root $script:updateKey))){
   try{
    if(!$script:updateRunspace){$script:updateRunspace=[RunspaceFactory]::CreateRunspace();$script:updateRunspace.Open()}
    $ps=[PowerShell]::Create();$ps.Runspace=$script:updateRunspace
    try{[void]$ps.AddCommand((Join-Path $root 'UpdateCheck.ps1')).AddArgument($root);$script:updateJob=@{ps=$ps;async=$ps.BeginInvoke()}}catch{$ps.Dispose();throw}
   }catch{Log ('Update worker: '+$_.Exception.Message);$script:updateNext=$now.AddSeconds($script:updateInterval)}
  }
  # Never use the stale-receipt timeout as permission to restart a real receipt.
  $active=$script:current -and $script:current.mode -in @('receipt','payment') -and $script:stateStamp -gt $script:paidStamp
  if($script:mode -ne 'idle' -or $active){$script:idleSince=[datetime]::MinValue;return}
  if($script:idleSince -eq [datetime]::MinValue){$script:idleSince=$now}
  if($script:updatePending -and ($script:testUpdates -or ($now-$script:idleSince).TotalMinutes -ge 2) -and !$script:updateJob){
   if(!$script:testUpdates){
    foreach($file in @($stateFile,$paidFile)){
     if([IO.File]::Exists($file) -and ($now-[IO.File]::GetLastWriteTimeUtc($file)).TotalMinutes -lt 2){return}
    }
   }
   $script:applyUpdate=$true;$win.Close()
  }
 }
 # Stage 1.1: centrally configured checkout modules. No UI or checkout side effects yet.
 # Wheel settings are central on all updated clients; recommendations retain test-channel gating.
 $script:featureNames=@('recommendations','thresholds','purchase_info','wheel')
 $script:featureSettings=@{};$script:featureShop='';$script:featureJob=$null;$script:featureRunspace=$null
 $script:featureNext=[datetime]::MinValue;$script:featureReceived=[datetime]::MinValue
 $script:featureStatusKey='';$script:featureConnection='waiting'
 $script:recRules=@();$script:recMapped=$false;$script:recPhotoWanted=@{};$script:recKey='';$script:recPanel=$null;$script:recCards=$null;$script:recShown=@();$script:recReason='waiting';$script:recReceiptSkus=@();$script:recTriggerCounts=@();$script:recServerReason='';$script:recError=''
 if(!$Demo){
  try{
   $fc=ConvertFrom-Json -InputObject ([IO.File]::ReadAllText((Join-Path $root 'ad-config.json'),[Text.Encoding]::UTF8))
   if($fc.shop -is [string] -and $fc.shop -cin @('00П1','00П2','00П3','00ПБ','00PG','00P5','00P7')){$script:featureShop=$fc.shop}
  }catch{Log ('Feature setup: '+$_.Exception.Message)}
 }
 $script:featureWorker=@'
param([string]$Shop)
$ErrorActionPreference='Stop'
[Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12
$url='https://app.pivland.ru/new4/display_features.php?feed=1&shop='+[Uri]::EscapeDataString($Shop)
$req=[Net.HttpWebRequest]::Create($url)
$req.Timeout=5000;$req.ReadWriteTimeout=5000;$req.AllowAutoRedirect=$false;$req.Accept='application/json';$req.UserAgent='PivlandDisplay/features-1'
$res=$null;$stream=$null;$mem=$null
try{
 $res=$req.GetResponse()
 if([int]$res.StatusCode -ne 200 -or $res.ContentType -notmatch '^application/json(?:;|$)' -or $res.ContentLength -gt 524288){throw 'Invalid feature feed response'}
 $stream=$res.GetResponseStream();$mem=[IO.MemoryStream]::new();$buf=New-Object byte[] 4096;$deadline=[datetime]::UtcNow.AddSeconds(10)
 while(($n=$stream.Read($buf,0,$buf.Length)) -gt 0){if($mem.Length+$n -gt 524288 -or [datetime]::UtcNow -gt $deadline){throw 'Feature feed limit'};$mem.Write($buf,0,$n)}
 [Text.UTF8Encoding]::new($false,$true).GetString($mem.ToArray())
}finally{if($mem){$mem.Dispose()};if($stream){$stream.Dispose()};if($res){$res.Dispose()}}
'@
 function GetDisplayFeature([string]$name) {
  if(!$script:featureShop -or !$script:featureSettings.ContainsKey($name)){return}
  if(([datetime]::UtcNow-$script:featureReceived).TotalMinutes -ge 10){return}
  $x=$script:featureSettings[$name]
  if($x.enabled -ne $true){return}
  $epoch=[long][math]::Floor(([datetime]::UtcNow-[datetime]::new(1970,1,1,0,0,0,[DateTimeKind]::Utc)).TotalSeconds)
  if(($null -ne $x.start -and $epoch -lt [long]$x.start) -or ($null -ne $x.end -and $epoch -ge [long]$x.end)){return}
  return $x
 }
 function GetWheelThreshold {
  if($Demo){return [decimal]700}
  if($script:featureConnection -ne 'ok' -or ([datetime]::UtcNow-$script:featureReceived).TotalSeconds -ge 90){return}
  $x=GetDisplayFeature 'wheel'
  if($null -ne $x -and $null -ne $x.threshold){return [decimal]$x.threshold}
 }
 $script:wheelSettingsKey='';$script:wheelPromoKey=''
 function PublishWheelSettings {
  if($Demo){return}
  $threshold=GetWheelThreshold
  $validUntil=[long]0
  if($null -ne $threshold){
   $epoch=[datetime]::new(1970,1,1,0,0,0,[DateTimeKind]::Utc)
   $validUntil=[long][math]::Floor(($script:featureReceived.AddSeconds(90)-$epoch).TotalSeconds)
   $end=$script:featureSettings['wheel'].end
   if($null -ne $end){$validUntil=[math]::Min($validUntil,[long]$end)}
  }
  $settings=[ordered]@{version=1;shop=$script:featureShop;enabled=($null -ne $threshold);threshold=$(if($null -ne $threshold){$threshold}else{700});valid_until=$validUntil}
  $json=ConvertTo-Json -InputObject $settings -Compress
  if($json -cne $script:wheelSettingsKey -or ![IO.File]::Exists((Join-Path $root 'wheel-settings.json'))){
   try{
    $file=Join-Path $root 'wheel-settings.json';$tmp=$file+'.tmp'
    [IO.File]::WriteAllText($tmp,$json,[Text.UTF8Encoding]::new($false))
    if([IO.File]::Exists($file)){[IO.File]::Replace($tmp,$file,[NullString]::Value)}else{[IO.File]::Move($tmp,$file)}
    $script:wheelSettingsKey=$json
   }catch{Log ('Wheel settings write: '+$_.Exception.Message)}
  }
  $promoKey=[string]$threshold
  if($promoKey -cne $script:wheelPromoKey){
   $script:wheelPromoKey=$promoKey
   if($script:mode -eq 'receipt' -and $script:current){RenderPromo $script:current}
  }
 }
 function FeatureStatus([bool]$force=$false){
  $status=[ordered]@{}
  foreach($name in $script:featureNames){
   $x=$script:featureSettings[$name]
   $active=$null -ne (GetDisplayFeature $name)
   $status[$name]=[ordered]@{active=$active;configured=($null -ne $x -and $x.enabled -eq $true);priority=$(if($x){$x.priority}else{100})}
  }
  $status['wheel'].active=$null -ne (GetWheelThreshold)
  $status['wheel']['threshold']=GetWheelThreshold
  $connection=$script:featureConnection
  if($script:featureReceived -ne [datetime]::MinValue -and ([datetime]::UtcNow-$script:featureReceived).TotalMinutes -ge 10){$connection='expired'}
  $key=ConvertTo-Json -InputObject @{connection=$connection;features=$status} -Depth 5 -Compress
  if($force -or $key -cne $script:featureStatusKey){
   if($key -cne $script:featureStatusKey){Log ('Feature configuration: '+$key)}
   $script:featureStatusKey=$key
   try{
    $diagnostic=[ordered]@{schema=1;shop=$script:featureShop;connection=$connection;received_utc=$(if($script:featureReceived -ne [datetime]::MinValue){$script:featureReceived.ToString('o')}else{$null});features=$status;recommendations=@{mapped=$script:recMapped;rules=$script:recRules.Count;shown=@($script:recShown);reason=$script:recReason;server_reason=$script:recServerReason;error=$script:recError;receipt_skus=@($script:recReceiptSkus);trigger_counts=@($script:recTriggerCounts)}}
    [IO.File]::WriteAllText((Join-Path $root 'features-status.json'),(ConvertTo-Json -InputObject $diagnostic -Depth 5),[Text.UTF8Encoding]::new($false))
   }catch{}
  }
 }
 function FeatureTick([datetime]$now){
  if(!$script:featureShop){PublishWheelSettings;return}
  $changed=$false
  if($script:featureJob -and $script:featureJob.async.IsCompleted){
   $j=$script:featureJob
   try{
    $result=@($j.ps.EndInvoke($j.async))
    if($j.ps.HadErrors -or $result.Count -ne 1){throw 'Feature worker failed'}
    $m=ConvertFrom-Json -InputObject ([string]$result[0])
    if($m.version -ne 1 -or $m.shop -cne $script:featureShop -or $null -eq $m.features){throw 'Invalid feature feed'}
    $validated=@{}
    foreach($name in $script:featureNames){
     $prop=$m.features.PSObject.Properties[$name]
     if(!$prop){throw ('Missing feature '+$name)}
     $x=$prop.Value
     if($null -eq $x -or $x.enabled -isnot [bool] -or ($x.priority -isnot [int] -and $x.priority -isnot [long]) -or $x.priority -lt 0 -or $x.priority -gt 1000){throw 'Invalid feature settings'}
     foreach($field in 'start','end'){
      if(!$x.PSObject.Properties[$field]){throw 'Missing schedule'}
      $v=$x.$field
      if($null -ne $v -and $v -isnot [int] -and $v -isnot [long]){throw 'Invalid schedule'}
     }
     if($null -ne $x.start -and $null -ne $x.end -and $x.start -ge $x.end){throw 'Invalid feature interval'}
     if($name -eq 'wheel'){
      # Legacy site responses cannot enable the new cash-register integration.
      if(!$x.PSObject.Properties['threshold']){$x.enabled=$false;$x | Add-Member -NotePropertyName threshold -NotePropertyValue 700}
      if(($x.threshold -isnot [int] -and $x.threshold -isnot [long]) -or $x.threshold -lt 1 -or $x.threshold -gt 1000000){throw 'Invalid wheel threshold'}
     }
     $validated[$name]=$x
    }
    $script:recRules=@();$script:recMapped=$false;$script:recTriggerCounts=@();$script:recServerReason=[string]$m.recommendations.reason;$script:recError=''
    try{
     if($m.recommendations.mapped -eq $true -and $m.recommendations.mapped -is [bool] -and @($m.recommendations.rules).Count -le 100){
      $rules=@();$seen=@{}
      foreach($rule in @($m.recommendations.rules)){
       if($null -eq $rule){continue}
       $p=$rule.product;$sku=PhotoSku $p
       if(!$sku -or [string]$rule.id -cnotmatch '\A[a-f0-9]{24}\z' -or $seen.ContainsKey([string]$rule.id) -or $rule.priority -lt 0 -or $rule.priority -gt 1000 -or $p.name -isnot [string] -or !$p.name.Trim() -or $p.name.Length -gt 500 -or @($rule.triggers).Count -gt 5000){throw 'Invalid recommendation'}
       if($null -ne $p.price -and (($p.price -isnot [int] -and $p.price -isnot [long] -and $p.price -isnot [double] -and $p.price -isnot [decimal]) -or [decimal]$p.price -le 0)){throw 'Invalid recommendation price'}
       $triggerIndex=@{};foreach($trigger in @($rule.triggers)){if($trigger -isnot [string] -or $trigger -cnotmatch '\A[\p{L}\p{N}_.-]{1,64}\z'){throw 'Invalid trigger SKU'};$triggerIndex[$trigger]=$true}
       $seen[[string]$rule.id]=$true;$rules+=@{priority=[int]$rule.priority;id=[string]$rule.id;matches=$triggerIndex;product=$p}
      }
      $script:recRules=@($rules | Sort-Object -Property @{Expression={$_.priority};Descending=$true},@{Expression={$_.id};Descending=$false})
      $script:recMapped=$true;$script:recTriggerCounts=@($script:recRules | ForEach-Object {@{sku=$_.product.sku;count=$_.matches.Count}})
     }
    }catch{$script:recError=$_.Exception.Message;Log ('Recommendation config: '+$script:recError);$script:recRules=@();$script:recMapped=$false}
    $script:featureSettings=$validated;$script:featureReceived=$now;$script:featureConnection='ok';$changed=$true
   }catch{
    $script:featureConnection='offline';$script:recError=$_.Exception.Message;$script:recRules=@();$script:recMapped=$false;$script:recTriggerCounts=@()
    if($script:featureReceived -eq [datetime]::MinValue){$script:featureSettings=@{}}
   }finally{$j.ps.Dispose();$script:featureJob=$null}
   $script:featureNext=$now.AddSeconds(30)
  }
  if(!$script:featureJob -and $now -ge $script:featureNext){
   try{
    if(!$script:featureRunspace){$script:featureRunspace=[RunspaceFactory]::CreateRunspace();$script:featureRunspace.Open()}
    $ps=[PowerShell]::Create();$ps.Runspace=$script:featureRunspace
    try{[void]$ps.AddScript($script:featureWorker).AddArgument($script:featureShop);$script:featureJob=@{ps=$ps;async=$ps.BeginInvoke()}}catch{$ps.Dispose();throw}
   }catch{$script:featureConnection='offline';$script:featureNext=$now.AddSeconds(30)}
  }
  PublishWheelSettings
  FeatureStatus $changed
 }
 # Recommendations are resolved locally from the current receipt SKU list.
 function InitRecommendations {
  if($script:recPanel){return}
  $script:recPanel=$ui.RecPanel;$script:recCards=$ui.RecCards
 }
 function MakeRecCard($p){
  # Two-column photo tiles: full-bleed image and a readable caption at the bottom.
  $b=New-Object Windows.Controls.Border;$b.CornerRadius='8';$b.Background=Brush '#141414';$b.BorderBrush=Brush '#3D3020';$b.BorderThickness='1';$b.Margin='2';$b.Height=142;$b.ClipToBounds=$true
  $g=New-Object Windows.Controls.Grid;$g.ClipToBounds=$true
  $sku=PhotoSku $p
  if($script:photoEnabled -and $sku){
   $img=New-Object Windows.Controls.Image;$img.Stretch='UniformToFill';$img.HorizontalAlignment='Stretch';$img.VerticalAlignment='Stretch';$img.IsHitTestVisible=$false
   [Windows.Media.RenderOptions]::SetBitmapScalingMode($img,[Windows.Media.BitmapScalingMode]::HighQuality)
   [void]$g.Children.Add($img)
   $path=PhotoPath $sku;LoadPhoto $img $path;$script:recPhotoWanted[$sku]=@{path=$path;views=@(@{img=$img})}
  }
  $footer=New-Object Windows.Controls.Border;$footer.VerticalAlignment='Bottom';$footer.Padding='6,12,6,5';$footer.IsHitTestVisible=$false
  $shade=New-Object Windows.Media.LinearGradientBrush
  $shade.StartPoint=[Windows.Point]::new(0.5,0);$shade.EndPoint=[Windows.Point]::new(0.5,1)
  foreach($stop in @(@{color='#000B0906';offset=0},@{color='#E80B0906';offset=0.25},@{color='#FF0B0906';offset=1})){
   $color=[Windows.Media.ColorConverter]::ConvertFromString($stop.color)
   [void]$shade.GradientStops.Add([Windows.Media.GradientStop]::new($color,[double]$stop.offset))
  }
  $footer.Background=$shade
  $stack=New-Object Windows.Controls.StackPanel
  $name=New-Object Windows.Controls.TextBlock;$name.Text=[string]$p.name;$name.FontFamily=[Windows.Media.FontFamily]::new('Segoe UI');$name.FontSize=13;$name.Foreground=Brush '#FFFFFF';$name.FontWeight='SemiBold';$name.TextWrapping='Wrap';$name.TextTrimming='CharacterEllipsis';$name.LineHeight=16;$name.LineStackingStrategy='BlockLineHeight';$name.MaxHeight=32
  [void]$stack.Children.Add($name)
  if($null -ne $p.price -or $p.volume){
   $line=New-Object Windows.Controls.Grid;$line.Margin='0,2,0,0'
   $left=New-Object Windows.Controls.ColumnDefinition;$left.Width=[Windows.GridLength]::new(1,[Windows.GridUnitType]::Star);[void]$line.ColumnDefinitions.Add($left)
   $right=New-Object Windows.Controls.ColumnDefinition;$right.Width=[Windows.GridLength]::Auto;[void]$line.ColumnDefinitions.Add($right)
   if($null -ne $p.price){
    $price=New-Object Windows.Controls.TextBlock;$price.Text=Money $p.price;$price.FontSize=18;$price.FontWeight='Bold';$price.Foreground=Brush '#FBBF24'
    $fit=New-Object Windows.Controls.Viewbox;$fit.StretchDirection='DownOnly';$fit.HorizontalAlignment='Left';$fit.VerticalAlignment='Center';$fit.Child=$price
    [void]$line.Children.Add($fit)
   }
   if($p.volume){
    $unit=New-Object Windows.Controls.TextBlock;$unit.Text=[string]$p.volume;$unit.FontSize=10;$unit.Foreground=Brush '#D4D4D8';$unit.TextTrimming='CharacterEllipsis';$unit.VerticalAlignment='Center';$unit.Margin='4,0,0,0';$unit.MaxWidth=42
    if($null -eq $p.price){[Windows.Controls.Grid]::SetColumn($unit,0);$unit.HorizontalAlignment='Left';$unit.Margin='0';$unit.MaxWidth=120}else{[Windows.Controls.Grid]::SetColumn($unit,1)}
    [void]$line.Children.Add($unit)
   }
   [void]$stack.Children.Add($line)
  }
  $footer.Child=$stack;[void]$g.Children.Add($footer);$b.Child=$g;return $b
 }
 function RecommendationTick{
  $active=(!$Demo -and $script:testUpdates -and $script:mode -eq 'receipt' -and $script:current -and $script:current.mode -eq 'receipt' -and $script:featureConnection -eq 'ok' -and $script:recMapped -and $null -ne (GetDisplayFeature 'recommendations'))
  if(!$active){
   $reason=if($Demo){'demo'}elseif(!$script:featureShop){'shop_not_configured'}elseif($script:mode -ne 'receipt' -or !$script:current -or $script:current.mode -ne 'receipt'){'no_active_receipt'}elseif($script:featureConnection -ne 'ok'){'feed_offline'}elseif($null -eq (GetDisplayFeature 'recommendations')){'module_disabled_or_outside_schedule'}elseif(!$script:recMapped){'shop_not_mapped_or_invalid_feed'}else{'inactive'}
   $changed=($reason -cne $script:recReason -or $script:recKey -ne '')
   $script:recReason=$reason;$script:recKey='';$script:recShown=@();$script:recPhotoWanted=@{};$script:recReceiptSkus=@()
   if($script:recPanel -and $script:recPanel.Visibility -ne 'Collapsed'){$script:recPanel.Visibility='Collapsed';$script:recCards.Children.Clear();$changed=$true}
   if($changed -and !$Demo){FeatureStatus $true}
   return
  }
  $key=([string]$script:featureReceived.Ticks)+'|'+$script:lastRender
  if($key -ceq $script:recKey){return}
  $script:recKey=$key
  $inReceipt=@{};foreach($item in @($script:current.items)){$sku=PhotoSku $item;if($sku){$inReceipt[$sku]=$true}}
  $script:recReceiptSkus=@($inReceipt.Keys);$selected=@();$seen=@{}
  foreach($rule in $script:recRules){
   $sku=PhotoSku $rule.product
   if($inReceipt.ContainsKey($sku) -or $seen.ContainsKey($sku)){continue}
   $match=$false;foreach($code in $inReceipt.Keys){if($rule.matches.ContainsKey($code)){$match=$true;break}}
   if(!$match){continue}
   $seen[$sku]=$true;$selected+=,$rule.product;if($selected.Count -ge 4){break}
  }
  $script:recPhotoWanted=@{};$script:recShown=@($selected | ForEach-Object {$_.sku});$script:recReason=if($selected.Count){'shown'}elseif(!$script:recRules.Count){'no_available_rules'}elseif(!$inReceipt.Count){'receipt_sku_missing'}else{'no_matching_rule_or_already_in_receipt'}
  if($selected.Count){
   InitRecommendations;$script:recCards.Children.Clear()
   foreach($p in $selected){[void]$script:recCards.Children.Add((MakeRecCard $p))}
   $script:recPanel.Visibility='Visible';$ui.ItemsScroll.UpdateLayout();$ui.ItemsScroll.ScrollToEnd()
  }elseif($script:recPanel){$script:recPanel.Visibility='Collapsed';$script:recCards.Children.Clear()}
  FeatureStatus $true
 }
 function StopAd { $script:adPlaying=$null; $media.Stop(); $media.Source=$null; $media.Visibility='Collapsed'; $ui.AdImage.Source=$null; $ui.AdImage.Visibility='Collapsed'; $ui.Welcome.Visibility='Visible' }
 function NextAd {
   StopAd
   if($script:adConfig){ReadAdManifest;$files=@(RemoteAds)}else{$files=@(Get-ChildItem -LiteralPath (Join-Path $root 'media') -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -match '^\.(png|jpe?g|bmp|mp4|wmv)$' } | Sort-Object Name | ForEach-Object {[pscustomobject]@{path=$_.FullName;key=$_.Name;duration=0;video=($_.Extension -match '^\.(mp4|wmv)$')}})}
   $script:adIndex=($script:adIndex+1)%($files.Count+1)
   $script:adUntil=[datetime]::UtcNow.AddSeconds(10)
   if ($script:adIndex -eq 0) { return }
   $f=$files[$script:adIndex-1]
   try {
    $script:adPlaying=$f.key
    if ($f.video) { $media.Source=[Uri]$f.path; $media.Visibility='Visible'; $ui.Welcome.Visibility='Collapsed'; $script:adUntil=[datetime]::UtcNow.AddSeconds($(if($f.duration -gt 0){$f.duration}else{600})); $media.Play() }
    else { $b=New-Object Windows.Media.Imaging.BitmapImage; $b.BeginInit(); $b.CacheOption='OnLoad'; $b.UriSource=[Uri]$f.path; $b.EndInit(); $ui.AdImage.Source=$b; $ui.AdImage.Visibility='Visible'; $ui.Welcome.Visibility='Collapsed';$script:adUntil=[datetime]::UtcNow.AddSeconds($(if($f.duration -gt 0){$f.duration}else{10})) }
   } catch { Log $_.Exception.Message; StopAd }
 }
 $media.Add_MediaEnded({ if ($script:mode -eq 'idle') { NextAd } })
 $media.Add_MediaFailed({ Log 'Не удалось воспроизвести видео'; StopAd; $script:adUntil=[datetime]::UtcNow.AddSeconds(4) })
 function SetMode([string]$m) {
  if ($script:mode -eq $m) { return }
  StopAd; $script:mode=$m; if($m -ne 'receipt'){$script:photoWanted=@{};$script:lastRender=''}
  $ui.Receipt.Visibility=if($m -eq 'receipt'){'Visible'}else{'Collapsed'}
  $ui.Idle.Visibility=if($m -eq 'idle'){'Visible'}else{'Collapsed'}
  $ui.Thanks.Visibility=if($m -eq 'paid'){'Visible'}else{'Collapsed'}
  if($m -eq 'idle') { $script:adIndex=-1; NextAd }
 }
 function AddCell($grid,[int]$col,[string]$value,[int]$size,[string]$color,[bool]$bold) {
  $t=New-Object Windows.Controls.TextBlock; $t.Text=$value; $t.FontSize=$size; $t.Foreground=Brush $color; $t.VerticalAlignment='Center'; if($bold){$t.FontWeight='SemiBold'}
  if($col -eq 0){
   $t.Margin='0,0,9,0'; $t.TextTrimming='CharacterEllipsis'
   [Windows.Controls.Grid]::SetColumn($t,$col); [void]$grid.Children.Add($t)
  } else {
   # Never truncate money or quantity: fit the complete value inside its column.
   $t.TextTrimming='None'; $t.TextWrapping='NoWrap'; $t.TextAlignment='Right'
   $fit=New-Object Windows.Controls.Viewbox; $fit.Stretch='Uniform'; $fit.StretchDirection='DownOnly'; $fit.HorizontalAlignment='Right'; $fit.VerticalAlignment='Center'; $fit.Margin='6,0,5,0'; $fit.Child=$t
   [Windows.Controls.Grid]::SetColumn($fit,$col); [void]$grid.Children.Add($fit)
  }
 }
 function Metric([string]$panel,[string]$value,$number,[string]$kind='qty') {
  $ui[$panel].Visibility='Collapsed';$ui[$value].Text=''
  if($null -eq $number){return}
  try { $n=[decimal]$number; if($n -lt 0){return}; $ui[$value].Text=switch($kind){'money'{Money $n};'percent'{(Qty $n)+'%'};default{Qty $n}}; $ui[$panel].Visibility='Visible' } catch {}
 }
 function RenderPaid($s) {
  $ui.PaidTotal.Text=Money $s.total
  if(!$script:paidDiscountLabel){
   $script:paidDiscountLabel=New-Object Windows.Controls.TextBlock
   $script:paidDiscountLabel.FontSize=32
   $script:paidDiscountLabel.FontWeight='Bold'
   $script:paidDiscountLabel.Foreground=Brush '#34D399'
   $script:paidDiscountLabel.HorizontalAlignment='Center'
   $script:paidDiscountLabel.Margin=[Windows.Thickness]::new(0,8,0,0)
   $parent=$ui.PaidTotal.Parent
   $parent.Children.Insert(($parent.Children.IndexOf($ui.PaidTotal)+1),$script:paidDiscountLabel)
  }
  $script:paidDiscountLabel.Visibility='Collapsed'
  if($null -ne $s.discount -and [decimal]$s.discount -gt 0){
   $script:paidDiscountLabel.Text='Ваша скидка: '+(Money $s.discount)
   $script:paidDiscountLabel.Visibility='Visible'
  }
  Metric 'PaidEarnPanel' 'PaidEarn' $s.bonus_expected
  Metric 'PaidSpentPanel' 'PaidSpent' $s.bonus_spent_amount 'money'
  SetMode 'paid'
 }
 # Central wheel threshold preview. Does not grant a prize or modify the receipt.
 function RenderPromo($s){
  $ui.PromoArea.Visibility='Collapsed';$ui.PromoNextBorder.Visibility='Collapsed'
  $threshold=GetWheelThreshold
  if($null -eq $threshold -or $s.mode -ne 'receipt' -or $null -eq $s.total -or !@($s.items | Where-Object {$_ -ne $null}).Count){return}
  $ui.PromoProgress.Value=0
  $ui.PromoProgress.Maximum=[double]$threshold
  try{$total=if($null -ne $s.wheel_eligible_total){[decimal]$s.wheel_eligible_total}else{[decimal]$s.total}}catch{return}
  if($total -lt 0){return}
  $ui.PromoProgress.Value=[double][math]::Min($threshold,$total)
  $ui.PromoProgress.Foreground=Brush '#FBBF24'
  if($total -lt $threshold){
   $ui.PromoTitle.Text=('АКЦИЯ ОТ '+$threshold.ToString('0')+' ₽')
   $ui.PromoTitle.Foreground=Brush '#FBBF24';$ui.PromoAmount.Foreground=Brush '#FBBF24'
   $ui.PromoAmount.Text='Ещё '+(Money ($threshold-$total))
   $ui.PromoText.Text='До участия в рулетке'
   $ui.PromoBorder.Background=Brush '#21190E';$ui.PromoBorder.BorderBrush=Brush '#996115'
  }else{
   $ui.PromoTitle.Text=('АКЦИЯ ОТ '+$threshold.ToString('0')+' ₽')
   $ui.PromoTitle.Foreground=Brush '#34D399';$ui.PromoAmount.Foreground=Brush '#34D399'
   $ui.PromoAmount.Text='Порог достигнут'
   $ui.PromoText.Text='Рулетка при оплате'
   $ui.PromoBorder.Background=Brush '#12251A';$ui.PromoBorder.BorderBrush=Brush '#34D399';$ui.PromoProgress.Foreground=Brush '#34D399'
   $ui.PromoNextProgress.Value=[double][math]::Min([decimal]1200,$total)
   $ui.PromoNextProgress.Foreground=Brush '#FBBF24'
   $ui.PromoNextTitle.Foreground=Brush '#FBBF24';$ui.PromoNextAmount.Foreground=Brush '#FBBF24'
   $ui.PromoNextBorder.Background=Brush '#21190E';$ui.PromoNextBorder.BorderBrush=Brush '#805C29'
   if($total -lt 1200){
    $ui.PromoNextAmount.Text='Ещё '+(Money ([decimal]1200-$total))
    $ui.PromoNextText.Text='До следующего порога. Условия уточняются.'
   }else{
    $ui.PromoNextAmount.Text='Порог достигнут'
    $ui.PromoNextText.Text='Условия следующего предложения уточняются.'
    $ui.PromoNextTitle.Foreground=Brush '#34D399';$ui.PromoNextAmount.Foreground=Brush '#34D399';$ui.PromoNextProgress.Foreground=Brush '#34D399'
    $ui.PromoNextBorder.Background=Brush '#12251A';$ui.PromoNextBorder.BorderBrush=Brush '#34D399'
   }
   if($threshold -lt 1200){$ui.PromoNextBorder.Visibility='Visible'}
  }
  $ui.PromoArea.Visibility='Visible'
 }
 # 1C owns the result and the actual discount. The display is read-only.
 $script:wheelSectors=@(1,3,2,1,4,2,1,3,2,5,1,4,2,3,1)
 $script:wheelUsed=$false;$script:wheelArmed=$false;$script:wheelPhase='hidden'
 $script:wheelStarted=[datetime]::MinValue;$script:wheelEnds=[datetime]::MinValue
 $script:wheelResult=0;$script:wheelAngle=0;$script:wheelConfirmed=$false
 $script:wheelAmount=0;$script:wheelActiveDraw='';$script:wheelPending=$false
 $script:wheelCompletedFile=Join-Path $root 'wheel-completed.txt'
 $script:wheelSeenFile=Join-Path $root 'wheel-seen.txt'
 $script:wheelSeen=''
 try{if(Test-Path -LiteralPath $script:wheelSeenFile){$script:wheelSeen=[IO.File]::ReadAllText($script:wheelSeenFile).Trim()}}catch{}
 function GetConfirmedWheel($s,[bool]$allowPending=$false) {
  # Pending determines the animation only; applied alone confirms the discount.
  if($s.mode -cne 'payment' -or $null -eq $s.wheel -or @($s.items | Where-Object {$_ -ne $null}).Count -eq 0){return}
  $w=$s.wheel
  if($w.status -ceq 'pending' -and !$allowPending){return}
  if($w.status -cnotin @('pending','applied') -or [string]$s.receipt_id -cnotmatch '^[0-9a-fA-F-]{36}$' -or [string]$w.receipt_id -cne [string]$s.receipt_id -or [string]$w.draw_id -cnotmatch '^[0-9a-fA-F-]{36}$'){return}
  $id=[guid]::Empty;$receipt=[guid]::Empty
  if(![guid]::TryParseExact([string]$w.draw_id,'D',[ref]$id) -or $id -eq [guid]::Empty -or ![guid]::TryParseExact([string]$s.receipt_id,'D',[ref]$receipt) -or $receipt -eq [guid]::Empty){return}
  try{
   if($null -eq $w.sector -or $null -eq $w.percent -or $null -eq $w.amount -or $null -eq $w.eligible_total -or $null -eq $s.discount){return}
   $sector=[decimal]$w.sector;$percent=[decimal]$w.percent;$amount=[decimal]$w.amount;$eligible=[decimal]$w.eligible_total
   $threshold=if($null -ne $w.threshold){[decimal]$w.threshold}else{[decimal]700}
   if($threshold -lt 1 -or $threshold -gt 1000000 -or $threshold -ne [math]::Truncate($threshold)){return}
   if($sector -lt 0 -or $sector -gt 14 -or $sector -ne [math]::Truncate($sector) -or $percent -ne $script:wheelSectors[[int]$sector] -or $eligible -lt $threshold){return}
   if($w.status -ceq 'applied' -and ($amount -le 0 -or $amount -gt [decimal]$s.discount)){return}
   if($w.status -ceq 'pending' -and $amount -ne 0){return}
   return @{id=$id.ToString('D');sector=[int]$sector;percent=[int]$percent;amount=$amount;status=[string]$w.status}
  }catch{return}
 }
 $script:winLayer=New-Object Windows.Controls.Grid
 $script:winLayer.Background=Brush '#F205100A'
 $script:winLayer.Visibility='Collapsed';$script:winLayer.IsHitTestVisible=$false
 $script:winCanvas=New-Object Windows.Controls.Canvas
 [void]$script:winLayer.Children.Add($script:winCanvas)
 $fit=New-Object Windows.Controls.Viewbox
 $fit.Width=1080;$fit.Height=$designHeight*0.83
 $fit.HorizontalAlignment='Center';$fit.VerticalAlignment='Center'
 $fit.RenderTransformOrigin=[Windows.Point]::new(0.5,0.5)
 $script:winScale=New-Object Windows.Media.ScaleTransform
 $script:winRotate=New-Object Windows.Media.RotateTransform
 $tg=New-Object Windows.Media.TransformGroup
 [void]$tg.Children.Add($script:winScale);[void]$tg.Children.Add($script:winRotate)
 $fit.RenderTransform=$tg
 $script:winNumber=New-Object Windows.Controls.TextBlock
 $script:winNumber.FontWeight='Black';$script:winNumber.FontSize=320
 $script:winNumber.Foreground=Brush '#42FF79'
 $glow=New-Object Windows.Media.Effects.DropShadowEffect
 $glow.Color=[Windows.Media.ColorConverter]::ConvertFromString('#24FF65')
 $glow.ShadowDepth=0;$glow.BlurRadius=32;$glow.Opacity=0.95
 $script:winNumber.Effect=$glow;$fit.Child=$script:winNumber
 [void]$script:winLayer.Children.Add($fit)
 [Windows.Controls.Panel]::SetZIndex($script:winLayer,1000)
 [void]$ui.DesignRoot.Children.Add($script:winLayer)
 $script:winParticles=@()
 function ShowWinEffect([datetime]$now){
  $script:winNumber.Text=([string]$script:wheelResult)+'%'
  $script:winEffectStart=$now
  $script:winScale.ScaleX=0;$script:winScale.ScaleY=0;$script:winRotate.Angle=0
  $script:winLayer.Opacity=1;$script:winLayer.Visibility='Visible'
  $script:winCanvas.Children.Clear();$script:winParticles=@()
  $random=[Random]::new()
  $count=if($script:wheelResult -eq 5){84}else{48}
  for($j=0;$j -lt $count;$j++){
   $p=New-Object Windows.Shapes.Rectangle
   $p.Width=$random.Next(5,13);$p.Height=$random.Next(8,19)
   $p.Fill=Brush (@('#FFD65A','#FBBF24','#42FF79','#B8FFCE')[$j%4])
   $p.Opacity=0;$p.RenderTransformOrigin=[Windows.Point]::new(0.5,0.5)
   $rot=New-Object Windows.Media.RotateTransform;$p.RenderTransform=$rot
   [void]$script:winCanvas.Children.Add($p)
   $a=$random.NextDouble()*2*[math]::PI;$v=$random.Next(100,420)
   $script:winParticles+=@{shape=$p;rot=$rot;vx=([math]::Cos($a)*$v);vy=([math]::Sin($a)*$v);spin=$random.Next(-240,241);delay=($random.NextDouble()*2)}
  }
 }
 function WinEffectTick([datetime]$now){
  if($script:winLayer.Visibility -ne 'Visible'){return}
  $t=($now-$script:winEffectStart).TotalSeconds
  if($t -ge 7){$script:winLayer.Visibility='Collapsed';$script:winCanvas.Children.Clear();$script:winParticles=@();return}
  $u=[math]::Min(1,[math]::Max(0,$t/1.15))
  $scale=if($u -ge 1){1}else{1-[math]::Exp(-5*$u)*[math]::Cos(12*$u)}
  $script:winScale.ScaleX=$scale;$script:winScale.ScaleY=$scale
  $script:winRotate.Angle=360*(1-[math]::Pow(1-$u,3))
  $script:winLayer.Opacity=[math]::Min(1,[math]::Max(0,(7-$t)/0.65))
  foreach($p in $script:winParticles){
   $age=$t-$p.delay
   if($age -lt 0){continue}
   $p.shape.Opacity=[math]::Max(0,1-$age/4.5)
   [Windows.Controls.Canvas]::SetLeft($p.shape,640+$p.vx*$age)
   [Windows.Controls.Canvas]::SetTop($p.shape,$designHeight/2+$p.vy*$age+65*$age*$age)
   $p.rot.Angle=$p.spin*$age
  }
 }
 function HideTestWheel {
  if($script:wheelPhase -ne 'hidden'){
   $ui.WheelRotation.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty,$null)
   $ui.WheelOverlay.Visibility='Collapsed';$script:wheelPhase='hidden'
  }
 }
 function StartWheel([int]$idx,[bool]$confirmed,[decimal]$amount=0,[bool]$pending=$false) {
  $script:wheelUsed=$true;$script:wheelArmed=$false
  $script:wheelConfirmed=$confirmed;$script:wheelAmount=$amount;$script:wheelPending=$pending
  $script:wheelResult=$script:wheelSectors[$idx]
  $script:wheelAngle=[double](1800+((360-$idx*24)%360))
  $ui.WheelRotation.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty,$null)
  $ui.WheelRotation.Angle=0
  $ui.WheelHeadline.Text='Колесо вращается...';$ui.WheelHeadline.Foreground=Brush '#FBBF24'
  $ui.WheelDetail.Text=if($pending){'Определяем выигранную скидку'}elseif($confirmed){'Скидка уже учтена в чеке'}else{'Демонстрация рулетки'}
  $ui.WheelOverlay.Visibility='Visible'
  $anim=New-Object Windows.Media.Animation.DoubleAnimation
  $anim.From=0;$anim.To=$script:wheelAngle;$anim.Duration=[Windows.Duration]::new([TimeSpan]::FromSeconds(5))
  $ease=New-Object Windows.Media.Animation.CubicEase;$ease.EasingMode='EaseOut';$anim.EasingFunction=$ease
  $script:wheelStarted=[datetime]::UtcNow;$script:wheelEnds=$script:wheelStarted.AddSeconds(8);$script:wheelPhase='spinning'
  $ui.WheelRotation.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty,$anim)
 }
 function StartTestWheel {
  # Random selection is for explicitly launched visual-only demo.
  $random=[Security.Cryptography.RandomNumberGenerator]::Create()
  try{$bytes=New-Object byte[] 1;do{$random.GetBytes($bytes)}while($bytes[0] -ge 240);$idx=[int]($bytes[0] % 15)}finally{$random.Dispose()}
  StartWheel $idx $false
 }
 function ObserveTestWheel($s) {
  if($Demo){
   if($s.mode -eq 'receipt'){HideTestWheel;if(!$script:wheelUsed){$script:wheelArmed=$true};return}
   if($s.mode -eq 'payment' -and !$script:wheelUsed -and $script:wheelArmed -and [decimal]$s.total -ge 700){StartTestWheel}
   return
  }
  $w=GetConfirmedWheel $s $true
  if(!$w){HideTestWheel;$script:wheelActiveDraw='';return}
  if($script:wheelActiveDraw -eq $w.id){
   if($w.status -ceq 'applied'){$script:wheelAmount=$w.amount;$script:wheelConfirmed=$true}
   return
  }
  HideTestWheel
  $script:wheelActiveDraw=$w.id
  if($script:wheelSeen -eq $w.id){return}
  # Mark before animation: restart cannot redraw the same confirmed event.
  $script:wheelSeen=$w.id
  try{
   $tmp=$script:wheelSeenFile+'.tmp'
   [IO.File]::WriteAllText($tmp,$w.id,[Text.Encoding]::ASCII)
   [IO.File]::Copy($tmp,$script:wheelSeenFile,$true);[IO.File]::Delete($tmp)
  }catch{Log ('Wheel marker: '+$_.Exception.Message)}
  StartWheel $w.sector ($w.status -ceq 'applied') $w.amount ($w.status -ceq 'pending')
  Log ('Wheel '+$w.status+': '+$w.id+' sector '+$w.sector)
 }
 function ConfirmPaidWheel($s){
  # Payment may complete before the next receipt render: keep a confirmed result visible.
  if($script:wheelPhase -eq 'hidden' -or !$script:wheelActiveDraw -or $null -eq $s.wheel){return $false}
  $w=$s.wheel
  if($w.status -cne 'applied' -or [string]$w.draw_id -cne $script:wheelActiveDraw -or [string]$w.receipt_id -cne [string]$s.receipt_id){return $false}
  try{
   if([decimal]$w.percent -ne $script:wheelResult -or [decimal]$w.amount -le 0 -or [decimal]$w.amount -gt [decimal]$s.discount){return $false}
   $script:wheelAmount=[decimal]$w.amount;$script:wheelConfirmed=$true
   return $true
  }catch{return $false}
 }
 function TestWheelTick([datetime]$now){
  if($script:wheelPhase -eq 'hidden'){return}
  if($script:mode -ne 'receipt' -and !($script:mode -eq 'paid' -and $script:wheelConfirmed)){HideTestWheel;return}
  if($script:wheelPhase -eq 'spinning' -and ($now-$script:wheelStarted).TotalSeconds -ge 5){
   $ui.WheelRotation.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty,$null)
   $ui.WheelRotation.Angle=$script:wheelAngle
   if($script:wheelPending){
    # The display acknowledges only the exact draw after five seconds.
    try{
     $tmp=$script:wheelCompletedFile+'.tmp'
     [IO.File]::WriteAllText($tmp,$script:wheelActiveDraw,[Text.Encoding]::ASCII)
     [IO.File]::Copy($tmp,$script:wheelCompletedFile,$true);[IO.File]::Delete($tmp)
    }catch{Log ('Wheel completion: '+$_.Exception.Message)}
   }
   $script:wheelPhase='waiting'
   $script:wheelEnds=$now.AddSeconds(10)
   $ui.WheelHeadline.Text='Выпало '+$script:wheelResult+'%';$ui.WheelHeadline.Foreground=Brush '#FBBF24'
   $ui.WheelDetail.Text='Рассчитываем скидку...'
  }
  if($script:wheelPhase -eq 'waiting' -and ($script:wheelConfirmed -or !$script:wheelPending)){
   $ui.WheelHeadline.Text='Выпало '+$script:wheelResult+'%';$ui.WheelHeadline.Foreground=Brush '#34D399'
   $ui.WheelDetail.Text=if($script:wheelConfirmed){'Скидка '+(Money $script:wheelAmount)+' уже в чеке'}else{'Демонстрация. Сумма чека не изменена.'}
   $script:wheelPhase='result';$script:wheelEnds=$now.AddSeconds(7)
   ShowWinEffect $now
   $ui.WheelOverlay.Visibility='Collapsed'
  }
  if($now -ge $script:wheelEnds){
   HideTestWheel
  }
 }
 function RenderReceipt($s) {
   $render=ConvertTo-Json -InputObject $s -Depth 8 -Compress
   SetMode 'receipt'; if($render -eq $script:lastRender){return}; $script:lastRender=$render
   $script:photoWanted=@{}; $ui.Rows.Children.Clear(); $items=@($s.items | Where-Object { $_ -ne $null }); $i=0
   foreach($item in $items){
    $i++; $b=New-Object Windows.Controls.Border; $b.CornerRadius='6'; $b.Padding='5,2'; $b.Margin='0,0,0,2'; $b.Background=Brush $(if($i -eq $items.Count){'#34250F'}elseif($i%2 -eq 0){'#191919'}else{'#121212'})
    $g=New-Object Windows.Controls.Grid; foreach($w in @('*','125','72','135')){ $c=New-Object Windows.Controls.ColumnDefinition; $c.Width=[Windows.GridLengthConverter]::new().ConvertFromString($w); [void]$g.ColumnDefinitions.Add($c) }
    AddProduct $g $item; AddCell $g 1 (Money $item.price) 16 '#D4D4D8' $false; AddCell $g 2 (Qty $item.quantity) 17 '#F8FAFC' $false; AddCell $g 3 (Money $item.sum) 17 '#FBBF24' $true
    $b.Child=$g; [void]$ui.Rows.Children.Add($b)
   }
   $ui.ItemCount.Text=[string]$items.Count; $ui.Discount.Text=Money $s.discount; $ui.Total.Text=Money $s.total
   $ui.ModeText.Text=if($s.mode -eq 'payment'){'ОПЛАТА'}else{'ТЕКУЩИЙ ЧЕК'}
   $ui.Hint.Text=if($s.mode -eq 'payment'){'Ожидаем оплату'}else{'Спасибо, что выбираете нас'}
   Metric 'BonusPanel' 'Bonus' $s.bonus
   Metric 'CashbackPanel' 'Cashback' $s.cashback_percent 'percent'
   Metric 'AvailablePanel' 'Available' $s.bonus_available_amount 'money'
   Metric 'SpentPanel' 'Spent' $s.bonus_spent_amount 'money'
   Metric 'EarnPanel' 'Earn' $s.bonus_expected
   try{RenderPromo $s}catch{$ui.PromoArea.Visibility='Collapsed';Log ('Promo: '+$_.Exception.Message)}
   try{ObserveTestWheel $s}catch{HideTestWheel;Log ('Wheel: '+$_.Exception.Message)}
   $ui.ItemsScroll.UpdateLayout(); $ui.ItemsScroll.ScrollToEnd()
 }
 function ReadState([string]$path,[datetime]$prev) {
  if(!(Test-Path -LiteralPath $path)){return $null}
  try { $stamp=[IO.File]::GetLastWriteTimeUtc($path); if($stamp -le $prev -or $stamp -lt $script:started.AddSeconds(-5)){return $null}; $txt=[IO.File]::ReadAllText($path,[Text.Encoding]::UTF8); $obj=ConvertFrom-Json -InputObject $txt; if($obj.version -ne 1 -or $obj.mode -notin @('idle','receipt','payment','paid')){return $null}; return @{stamp=$stamp; data=$obj} } catch { return $null }
 }
 function Clip {
  if(!$script:lockMouse){ if($script:wasLocked){[PivNative]::ReleaseCursor([IntPtr]::Zero)|Out-Null;$script:wasLocked=$false}; return }
  $r=New-Object PivNative+RECT; $p=[System.Windows.Forms.Screen]::PrimaryScreen.Bounds; $r.Left=$p.Left;$r.Top=$p.Top;$r.Right=$p.Right;$r.Bottom=$p.Bottom
  $script:wasLocked=[PivNative]::ClipCursor([ref]$r)
 }
 function Hot([int]$k) {
  $down=(([PivNative]::GetAsyncKeyState(17) -band 0x8000) -ne 0) -and (([PivNative]::GetAsyncKeyState(18) -band 0x8000) -ne 0) -and (([PivNative]::GetAsyncKeyState($k) -band 0x8000) -ne 0)
  $hit=$down -and !$script:pressed[$k]; $script:pressed[$k]=$down; return $hit
 }
 $rng=[Random]::new(21); $dots=@(); for($i=0;$i -lt 28;$i++){ $e=New-Object Windows.Shapes.Ellipse; $sz=$rng.Next(8,44);$e.Width=$sz;$e.Height=$sz;$e.Stroke=Brush '#6F4111';$e.StrokeThickness=1.5;[Windows.Controls.Canvas]::SetLeft($e,$rng.Next(0,1280));$y=$rng.Next(0,[int]$designHeight);[Windows.Controls.Canvas]::SetTop($e,$y);[void]$ui.Bubbles.Children.Add($e);$dots+=@{shape=$e;y=[double]$y;speed=($rng.Next(2,8)/2.0)} }
 $win.Left=$bounds.Left; $win.Top=$bounds.Top; $win.Width=$bounds.Width; $win.Height=$bounds.Height
 if(!$isDual){$win.Topmost=$false;$win.ShowInTaskbar=$true;$win.ShowActivated=$true;$win.WindowStyle='SingleBorderWindow';$win.ResizeMode='CanResize';$win.Width=[math]::Min(1100,$bounds.Width-40);$win.Height=[math]::Min(650,$bounds.Height-60);$win.Left=$bounds.Left+20;$win.Top=$bounds.Top+20}
 $win.Show(); $handle=[Windows.Interop.WindowInteropHelper]::new($win).Handle
 if($isDual){ $ex=[PivNative]::GetWindowLong($handle,-20); [PivNative]::SetWindowLong($handle,-20,($ex -bor 0x08000000 -bor 0x80))|Out-Null; [PivNative]::SetWindowPos($handle,[IntPtr](-1),$bounds.Left,$bounds.Top,$bounds.Width,$bounds.Height,0x10 -bor 0x20 -bor 0x40)|Out-Null }
 if($isDual){
  try { $peekResult=[PivNative]::ExcludeFromPeek($handle); if($peekResult -ne 0){Log ('ExcludeFromPeek HRESULT: '+$peekResult)} } catch { Log ('ExcludeFromPeek: '+$_.Exception.Message) }
 }
 SetMode 'idle'; Clip
 $demoItems=@(@{name='Пакет чёрный 30×55';price=12;quantity=1;sum=12},@{name='Леденец на палочке';price=100;quantity=1;sum=100},@{name='Хадыженское светлое';price=246;quantity=8;sum=1968})
 $timer=New-Object Windows.Threading.DispatcherTimer; $timer.Interval=[TimeSpan]::FromMilliseconds(150)
 $timer.Add_Tick({
  try {
   if(Hot 123){$win.Close();return}; if(Hot 121){$script:lockMouse=$isDual -and !$script:lockMouse}; Clip
   if($isDual -and @([System.Windows.Forms.Screen]::AllScreens).Count -lt 2){$win.Close();return}
   if($isDual -and [PivNative]::IsIconic($handle)){
    [PivNative]::ShowWindow($handle,4)|Out-Null
    [PivNative]::SetWindowPos($handle,[IntPtr](-1),$bounds.Left,$bounds.Top,$bounds.Width,$bounds.Height,0x10 -bor 0x40)|Out-Null
   }
   $now=[datetime]::UtcNow; $ui.Clock.Text=(Get-Date -Format 'HH:mm'); foreach($dot in $dots){$dot.y-=$dot.speed;if($dot.y -lt -45){$dot.y=$designHeight+20};[Windows.Controls.Canvas]::SetTop($dot.shape,$dot.y)}
   if($Demo){ if($now -ge $script:demoNext -or (Hot 120)) { $script:demoStep=($script:demoStep+1)%5; $script:demoNext=$now.AddSeconds(9); switch($script:demoStep){1{RenderReceipt @{mode='receipt';items=$demoItems;total=2080;discount=0}} 2{RenderReceipt @{mode='receipt';items=$demoItems;total=2080;discount=0;bonus=497;cashback_percent=7;bonus_available_amount=497;bonus_expected=112}} 3{RenderReceipt @{mode='payment';items=$demoItems;total=2080;discount=0;bonus=497;cashback_percent=7;bonus_available_amount=497;bonus_expected=112}} 4{ RenderPaid @{total=2080;bonus_expected=112} } 0{HideTestWheel;$script:wheelUsed=$false;$script:wheelArmed=$false;SetMode 'idle'} } } }
   else {
    $r=ReadState $stateFile $script:stateStamp; if($r){$script:stateStamp=$r.stamp;$script:current=$r.data;if($r.data.mode -eq 'idle'){$script:wheelUsed=$false;$script:wheelArmed=$false}}
    $p=ReadState $paidFile $script:paidStamp; if($p){$script:paidStamp=$p.stamp; $script:paid=$p.data; if($p.data.mode -eq 'paid' -and ($now-$p.stamp).TotalSeconds -lt 10){if(!(ConfirmPaidWheel $p.data)){HideTestWheel};$script:wheelUsed=$false;$script:wheelArmed=$false;$script:paidUntil=$now.AddSeconds(5)}}
    $newReceipt=$script:current -and $script:current.mode -in @('receipt','payment') -and $script:stateStamp -gt $script:paidStamp.AddMilliseconds(700)
    if($newReceipt){$script:paidUntil=[datetime]::MinValue}
    if($now -lt $script:paidUntil){RenderPaid $script:paid}
    elseif($script:current -and $script:current.mode -in @('receipt','payment') -and $script:stateStamp -gt $script:paidStamp -and ($now-$script:stateStamp).TotalMinutes -lt 15){RenderReceipt $script:current}
    else{SetMode 'idle'}
   }
   try{TestWheelTick $now}catch{HideTestWheel;Log ('Wheel tick: '+$_.Exception.Message)}
   try{WinEffectTick $now}catch{$script:winLayer.Visibility='Collapsed';Log ('Win effect: '+$_.Exception.Message)}
   PhotoTick
   AdTick
   try{FeatureTick $now;RecommendationTick}catch{if($script:recPanel){$script:recPanel.Visibility='Collapsed'};$script:recPhotoWanted=@{};$script:recShown=@();$script:recReason='render_error';$script:recError=$_.Exception.Message;FeatureStatus $true;Log ('Features: '+$_.Exception.Message)}
   if($script:mode -eq 'idle' -and $now -ge $script:adUntil){NextAd}
   if($UpdateToken -match '\A[a-f0-9]{32}\z' -and !$script:updateReady){
    [IO.File]::WriteAllText((Join-Path $root ('update-ready-'+$UpdateToken+'.flag')),'ready');$script:updateReady=$true
   }
   UpdateTick $now
  } catch { Log $_.Exception.Message }
 })
 $win.Add_Closed({if($timer){$timer.Stop()};[PivNative]::ReleaseCursor([IntPtr]::Zero)|Out-Null;[Windows.Threading.Dispatcher]::CurrentDispatcher.BeginInvokeShutdown('Normal')})
 $timer.Start(); [Windows.Threading.Dispatcher]::Run()
} catch { Log ($_ | Out-String); if(!$UpdateToken){[System.Windows.Forms.MessageBox]::Show($_.Exception.Message,'Пивляндия Display')|Out-Null} }
finally { if($owned){[PivNative]::ReleaseCursor([IntPtr]::Zero)|Out-Null}; if($script:featureJob){try{$script:featureJob.ps.Stop();$script:featureJob.ps.Dispose()}catch{}};if($script:featureRunspace){try{$script:featureRunspace.Dispose()}catch{}}; if($script:updateJob){try{$script:updateJob.ps.Stop();$script:updateJob.ps.Dispose()}catch{}};if($script:updateRunspace){try{$script:updateRunspace.Dispose()}catch{}}; if($owned){[PivNative]::ReleaseCursor([IntPtr]::Zero)|Out-Null}; if($script:adJob){try{$script:adJob.ps.Stop();$script:adJob.ps.Dispose()}catch{}};if($script:adRunspace){try{$script:adRunspace.Dispose()}catch{}}; if($owned){[PivNative]::ReleaseCursor([IntPtr]::Zero)|Out-Null; if($timer){$timer.Stop()}; if($media){$media.Stop()};$mutex.ReleaseMutex()};$mutex.Dispose(); if($script:photoJob){try{$script:photoJob.ps.Stop();$script:photoJob.ps.Dispose()}catch{}};if($script:photoRunspace){try{$script:photoRunspace.Dispose()}catch{}} }

if($script:applyUpdate){exit 42}
