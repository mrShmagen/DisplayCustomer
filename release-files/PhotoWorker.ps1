param([string]$Endpoint,[string]$Sku,[string]$Path)
$ErrorActionPreference='Stop'
$resp=$null; $stream=$null; $out=$null; $tmp=$Path+'.tmp'; $status='error'
try {
 [Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12
 $u=[Uri]($Endpoint+'?sku='+[Uri]::EscapeDataString($Sku))
 if($u.Scheme -ne 'https'){throw 'HTTPS required'}
 $req=[Net.HttpWebRequest]::Create($u); $req.Timeout=4500; $req.ReadWriteTimeout=4500; $req.AllowAutoRedirect=$false; $req.UserAgent='PivlandDisplay/0.6'; $req.Accept='image/jpeg'
 $resp=$req.GetResponse()
 if($resp.ContentType -notmatch '^image/jpeg(?:;|$)' -or $resp.ContentLength -gt 524288){throw 'Invalid image response'}
 $stream=$resp.GetResponseStream(); $out=[IO.File]::Create($tmp); $buf=New-Object byte[] 8192; $size=0; $clock=[Diagnostics.Stopwatch]::StartNew()
 while(($n=$stream.Read($buf,0,$buf.Length)) -gt 0){$size+=$n;if($size -gt 524288 -or $clock.ElapsedMilliseconds -gt 10000){throw 'Image limit'};$out.Write($buf,0,$n)}
 $out.Dispose();$out=$null
 $bytes=[IO.File]::ReadAllBytes($tmp)
 if($bytes.Length -lt 4 -or $bytes[0] -ne 255 -or $bytes[1] -ne 216 -or $bytes[$bytes.Length-2] -ne 255 -or $bytes[$bytes.Length-1] -ne 217){throw 'Invalid JPEG'}
 if([IO.File]::Exists($Path)){[IO.File]::Replace($tmp,$Path,[NullString]::Value)}else{[IO.File]::Move($tmp,$Path)}
 $status='ok'
} catch [Net.WebException] {
 if($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 404){$status='missing';try{if([IO.File]::Exists($Path)){[IO.File]::Delete($Path)}}catch{}} 
 if($_.Exception.Response){$_.Exception.Response.Close()}
} catch {} finally {if($out){$out.Dispose()};if($stream){$stream.Dispose()};if($resp){$resp.Dispose()};if([IO.File]::Exists($tmp)){try{[IO.File]::Delete($tmp)}catch{}}}
$status
