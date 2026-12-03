<?php
// Shared helpers for customer display only. No database or customer information.
const PD_MAX_BYTES = 52428800;
const PD_MAX_ITEMS = 60;
const PD_STORES = ['00П1'=>'Гурзуфская 1','00П2'=>'Киевская 101','00П3'=>'Астраханская 51','00ПБ'=>'Богдановка','00PG'=>'Грэс','00P5'=>'Заречное','00P7'=>'Никанорова 1'];
function pd_root(): string { return __DIR__.'/display_storage'; }
function pd_boot(): void {
    $p=pd_root();
    if (!is_dir($p) && !@mkdir($p,0750,true) && !is_dir($p)) throw new RuntimeException('Не удалось создать display_storage.');
    if (!is_writable($p)) throw new RuntimeException('Нет права записи в display_storage.');
    if (!is_file($p.'/.htaccess')) @file_put_contents($p.'/.htaccess',"Require all denied\n");
}
function pd_read(): array {
    $path=pd_root().'/playlist.json';
    if (!is_file($path)) return [];
    $raw=file_get_contents($path); if ($raw===false) throw new RuntimeException('Не удалось прочитать плейлист.');
    $list=json_decode($raw,true,512,JSON_THROW_ON_ERROR);
    if (!is_array($list)) throw new RuntimeException('Поврежден плейлист.');
    return $list;
}
function pd_change(callable $fn): void {
    pd_boot(); $lock=fopen(pd_root().'/playlist.lock','c');
    if (!$lock) throw new RuntimeException('Не удалось открыть блокировку.');
    $tmp=null;
    try {
        if (!flock($lock,LOCK_EX)) throw new RuntimeException('Не удалось заблокировать плейлист.');
        $list=pd_read(); $list=$fn($list);
        $tmp=tempnam(pd_root(),'pd-'); if ($tmp===false) throw new RuntimeException('Не удалось создать временный файл.');
        $json=json_encode(array_values($list),JSON_UNESCAPED_UNICODE|JSON_PRETTY_PRINT|JSON_THROW_ON_ERROR);
        if (file_put_contents($tmp,$json)!==strlen($json) || !rename($tmp,pd_root().'/playlist.json')) throw new RuntimeException('Не удалось сохранить плейлист.');
        $tmp=null;
    } finally { if ($tmp!==null && is_file($tmp)) @unlink($tmp); flock($lock,LOCK_UN); fclose($lock); }
}
function pd_id($id): bool { return is_string($id) && preg_match('/\A[a-f0-9]{32}\z/D',$id)===1; }
function pd_path(array $x): string {
    if (!pd_id($x['id']??null) || !in_array($x['ext']??null,['jpg','png','mp4'],true)) throw new RuntimeException('Неверный файл.');
    return pd_root().'/'.$x['id'].'.'.$x['ext'];
}
function pd_h($v): string {return htmlspecialchars((string)$v,ENT_QUOTES|ENT_SUBSTITUTE,'UTF-8');}
function pd_date($s): ?int {
    if ($s===null || $s==='') return null;
    if (!is_string($s)) throw new RuntimeException('Неверная дата.');
    $d=DateTimeImmutable::createFromFormat('!Y-m-d\TH:i',$s,new DateTimeZone('Europe/Moscow'));
    if (!$d || $d->format('Y-m-d\TH:i')!==$s) throw new RuntimeException('Неверная дата.');
    return $d->getTimestamp();
}
function pd_date_value($ts): string { return $ts===null?'':(new DateTimeImmutable('@'.(int)$ts))->setTimezone(new DateTimeZone('Europe/Moscow'))->format('Y-m-d\TH:i'); }
function pd_fields(array $p): array {
    $title=trim(is_string($p['title']??null)?$p['title']:'');
    if ($title==='' || strlen($title)>300) throw new RuntimeException('Укажите название (до 300 байт).');
    $stores=$p['stores']??[]; if (!is_array($stores)) throw new RuntimeException('Выберите магазины.');
    $stores=array_values(array_intersect(array_keys(PD_STORES),$stores));
    if (!$stores) throw new RuntimeException('Выберите хотя бы один магазин.');
    $duration=filter_var($p['duration']??null,FILTER_VALIDATE_INT,['options'=>['min_range'=>0,'max_range'=>600]]);
    $sort=filter_var($p['sort']??null,FILTER_VALIDATE_INT,['options'=>['min_range'=>0,'max_range'=>9999]]);
    if ($duration===false || $sort===false) throw new RuntimeException('Длительность 0–600 секунд; порядок 0–9999.');
    $start=pd_date($p['start']??null);$end=pd_date($p['end']??null);
    if ($start!==null && $end!==null && $start >= $end) throw new RuntimeException('Окончание должно быть позже начала.');
    return ['title'=>$title,'stores'=>$stores,'duration'=>$duration,'sort'=>$sort,'start'=>$start,'end'=>$end,'enabled'=>isset($p['enabled'])];
}
function pd_upload(array $f): array {
    if (($f['error']??null)!==UPLOAD_ERR_OK || !is_uploaded_file($f['tmp_name']??'')) throw new RuntimeException('Файл не загружен. Проверьте лимиты PHP upload_max_filesize и post_max_size.');
    $p=$f['tmp_name'];$size=filesize($p);
    if ($size===false || $size<12 || $size>PD_MAX_BYTES) throw new RuntimeException('Максимальный размер файла — 50 МиБ.');
    $mime=(new finfo(FILEINFO_MIME_TYPE))->file($p);
    $ext=['image/jpeg'=>'jpg','image/png'=>'png','video/mp4'=>'mp4','application/mp4'=>'mp4'][$mime]??null;
    if (!$ext) throw new RuntimeException('Разрешены только JPG, PNG и MP4.');
    if ($ext==='mp4') { $head=file_get_contents($p,false,null,0,12);if (substr($head,4,4)!=='ftyp') throw new RuntimeException('Неверный контейнер MP4.'); }
    else { $im=@getimagesize($p);if (!$im || $im[0]<1 || $im[1]<1 || $im[0]>4096 || $im[1]>4096 || $im['mime']!==$mime) throw new RuntimeException('Неверное изображение или размер больше 4096×4096.'); }
    $id=bin2hex(random_bytes(16));$hash=hash_file('sha256',$p);if (!$hash) throw new RuntimeException('Не удалось проверить файл.');
    $x=['id'=>$id,'ext'=>$ext,'bytes'=>$size,'sha256'=>$hash];
    if (!move_uploaded_file($p,pd_path($x))) throw new RuntimeException('Не удалось сохранить медиафайл.');
    return $x;
}
