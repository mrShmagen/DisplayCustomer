param([string]$Endpoint,[string]$Shop,[string]$Cache)
$ErrorActionPreference='Stop'
[Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12
[void][IO.Directory]::CreateDirectory($Cache)
function Fetch([string]$url,[string]$path,[long]$limit){
 $req=[Net.HttpWebRequest]::Create($url);$req.AllowAutoRedirect=$false;$req.Timeout=15000;$req.ReadWriteTimeout=15000;$req.UserAgent='PivlandDisplay/0.8';$req.Method='GET'
 $res=$null;$stream=$null;$out=$null
 try {
  $res=$req.GetResponse();if([int]$res.StatusCode -ne 200){throw 'HTTP status'}
  if($res.ContentLength -gt $limit){throw 'File too large'}
  $stream=$res.GetResponseStream();$out=[IO.File]::Open($path,[IO.FileMode]::Create,[IO.FileAccess]::Write,[IO.FileShare]::None)
  $buf=New-Object byte[] 65536;$total=0L;$deadline=[datetime]::UtcNow.AddMinutes(3)
  while(($n=$stream.Read($buf,0,$buf.Length)) -gt 0){$total+=$n;if($total -gt $limit -or [datetime]::UtcNow -gt $deadline){throw 'Download limit'};$out.Write($buf,0,$n)}
  if($res.ContentLength -ge 0 -and $total -ne $res.ContentLength){throw 'Incomplete download'}
 }finally{if($out){$out.Dispose()};if($stream){$stream.Dispose()};if($res){$res.Dispose()}}
}
function ReplaceFile([string]$source,[string]$destination){if([IO.File]::Exists($destination)){[IO.File]::Replace($source,$destination,[NullString]::Value)}else{[IO.File]::Move($source,$destination)}}
function CheckHash([string]$path,[string]$hash,[long]$bytes){
 try{if(![IO.File]::Exists($path) -or ([IO.FileInfo]::new($path)).Length -ne $bytes){return $false};return ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ieq $hash)}catch{return $false}
}
$manifest=Join-Path $Cache 'playlist.json';$tmp=Join-Path $Cache 'playlist.tmp'
try {
 Fetch ($Endpoint+'?shop='+[Uri]::EscapeDataString($Shop)) $tmp 262144
 $raw=[IO.File]::ReadAllText($tmp,[Text.Encoding]::UTF8);$m=ConvertFrom-Json -InputObject $raw
 if($m.version -ne 1 -or $m.shop -cne $Shop -or $null -eq $m.items -or @($m.items).Count -gt 60){throw 'Invalid playlist'}
 $seen=@{};$limit=0L
 foreach($x in @($m.items)){
  if(!$x -or [string]$x.id -cnotmatch '^[a-f0-9]{32}$' -or [string]$x.ext -cnotmatch '^(jpg|png|mp4)$' -or [string]$x.sha256 -cnotmatch '^[a-f0-9]{64}$' -or $seen.ContainsKey([string]$x.id)){throw 'Invalid media entry'}
  if([long]$x.bytes -lt 12 -or [long]$x.bytes -gt 52428800 -or [int]$x.duration -lt 0 -or [int]$x.duration -gt 600){throw 'Invalid media size/duration'}
  if($null -ne $x.start -and $null -ne $x.end -and [long]$x.start -ge [long]$x.end){throw 'Invalid interval'}
  $seen[[string]$x.id]=$true;$limit+=[long]$x.bytes
 }
 if($limit -gt 1073741824){throw 'Playlist too large'}
 # Publish verified schedule before downloading so a disabled/removed ad stops promptly.
 ReplaceFile $tmp $manifest
 # Remove unused files; files in use are retried next sync.
 foreach($f in @(Get-ChildItem -LiteralPath $Cache -File)){
  if($f.Name -match '^([a-f0-9]{32})-[a-f0-9]{64}\.(jpg|png|mp4)$'){
   $name=$f.Name;$keep=$false;foreach($x in @($m.items)){if($name -ceq ($x.id+'-'+$x.sha256+'.'+$x.ext)){$keep=$true;break}}
   if(!$keep){try{[IO.File]::Delete($f.FullName)}catch{}}
  }elseif($f.Name -match '^retry-([a-f0-9]{32})\.txt$'){if(!$seen.ContainsKey($Matches[1])){try{[IO.File]::Delete($f.FullName)}catch{}}
  }elseif($f.Name -match '^download-[a-f0-9]{32}\.tmp$'){try{[IO.File]::Delete($f.FullName)}catch{}}
 }
 # One missing file per cycle; keeps schedule refresh independent of long playlists.
 foreach($x in @($m.items | Sort-Object sort,id)){
  $path=Join-Path $Cache ($x.id+'-'+$x.sha256+'.'+$x.ext)
  if([IO.File]::Exists($path) -and ([IO.FileInfo]::new($path)).Length -eq [long]$x.bytes){continue}
  $retry=Join-Path $Cache ('retry-'+$x.id+'.txt')
  if([IO.File]::Exists($retry) -and [IO.File]::GetLastWriteTimeUtc($retry) -gt [datetime]::UtcNow.AddMinutes(-5)){continue}
  $part=Join-Path $Cache ('download-'+$x.id+'.tmp')
  try { Fetch ($Endpoint+'?media='+$x.id) $part ([long]$x.bytes);if(!(CheckHash $part $x.sha256 ([long]$x.bytes))){throw 'Hash mismatch'};ReplaceFile $part $path; if([IO.File]::Exists($retry)){[IO.File]::Delete($retry)} } catch { [IO.File]::WriteAllText($retry,'retry'); return 'more' } finally {if([IO.File]::Exists($part)){[IO.File]::Delete($part)}}
  return 'more'
 }
 return 'ok'
}finally{if([IO.File]::Exists($tmp)){[IO.File]::Delete($tmp)}}
