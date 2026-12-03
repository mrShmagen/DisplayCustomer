<?php
require_once __DIR__.'/display_common.php';
header('X-Content-Type-Options: nosniff');
header('Cache-Control: no-store');
try {
    $list=pd_read();
    if (isset($_GET['media'])) {
        $id=$_GET['media'];if (!pd_id($id)) {http_response_code(404);exit;}
        foreach ($list as $x) {
            if ($x['id']!==$id || !$x['enabled']) continue;
            $path=pd_path($x);if (!is_file($path)) break;
            $fh=fopen($path,'rb');if (!$fh) break;
            header('Content-Type: '.['jpg'=>'image/jpeg','png'=>'image/png','mp4'=>'video/mp4'][$x['ext']]);
            header('Content-Length: '.filesize($path));
            fpassthru($fh);fclose($fh);exit;
        }
        http_response_code(404);exit;
    }
    $shop=$_GET['shop']??'';
    if (!is_string($shop) || !array_key_exists($shop,PD_STORES)) {http_response_code(400);header('Content-Type: application/json');echo '{"error":"shop"}';exit;}
    $items=[];$now=time();
    foreach ($list as $x) {
        if (!$x['enabled'] || !in_array($shop,$x['stores'],true) || ($x['end']!==null && $x['end']<=$now)) continue;
        if (!is_file(pd_path($x))) continue;
        $items[]=array_intersect_key($x,array_flip(['id','ext','bytes','sha256','duration','sort','start','end']));
    }
    usort($items,static fn($a,$b)=>[$a['sort'],$a['id']]<=>[$b['sort'],$b['id']]);
    header('Content-Type: application/json; charset=utf-8');
    echo json_encode(['version'=>1,'shop'=>$shop,'items'=>$items],JSON_UNESCAPED_UNICODE|JSON_THROW_ON_ERROR);
} catch(Throwable $e) { error_log('Pivland display feed: '.$e->getMessage()); http_response_code(503);header('Content-Type: application/json');echo '{"error":"unavailable"}'; }
