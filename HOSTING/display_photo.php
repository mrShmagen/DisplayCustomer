<?php
// Pivland Display: public catalog thumbnails only. No sessions or mutations.
ini_set('display_errors', '0');
header('X-Content-Type-Options: nosniff');
function pd_fail($status) { http_response_code($status); header('Cache-Control: no-store'); exit; }
if (($_SERVER['REQUEST_METHOD'] ?? '') !== 'GET') { header('Allow: GET'); pd_fail(405); }
$sku = $_GET['sku'] ?? null;
if (!is_string($sku) || !preg_match('/\A[\p{L}\p{N}_.-]{1,64}\z/u', $sku)) pd_fail(400);
try {
    require __DIR__.'/pass.php';
    mysqli_report(MYSQLI_REPORT_ERROR | MYSQLI_REPORT_STRICT);
    $db = mysqli_init();
    $db->options(MYSQLI_OPT_CONNECT_TIMEOUT, 3);
    $db->real_connect(DB_HOST, DB_USER, DB_PASS, DB_NAME, 3306);
    $db->set_charset('utf8mb4');
    $stmt = $db->prepare('SELECT p.id FROM products p LEFT JOIN categories c ON c.id=p.category_id WHERE p.sku=? AND (c.is_visible=1 OR c.id IS NULL) LIMIT 2');
    $stmt->bind_param('s', $sku); $stmt->execute(); $stmt->store_result();
    if ($stmt->num_rows !== 1) pd_fail(404); // do not guess if duplicate
    $stmt->bind_result($id); $stmt->fetch(); $stmt->close(); $db->close();
    $path = null;
    foreach (['webp','jpg','jpeg','png'] as $ext) {
        $candidate = __DIR__.'/images/image-'.(int)$id.'.'.$ext;
        if (is_file($candidate) && is_readable($candidate)) { $path=$candidate; break; }
    }
    if ($path===null) pd_fail(404);
    if (filesize($path)>16*1024*1024) pd_fail(503);
    $info=@getimagesize($path);
    if (!$info || $info[0]<1 || $info[1]<1 || $info[0]*$info[1]>20000000) pd_fail(503);
    if (!function_exists('imagecreatefromstring')) pd_fail(503);
    $src=@imagecreatefromstring(file_get_contents($path));
    if (!$src) pd_fail(503);
    $ratio=min(1, 320/max($info[0],$info[1]));
    $w=max(1,(int)round($info[0]*$ratio)); $h=max(1,(int)round($info[1]*$ratio));
    $thumb=imagecreatetruecolor($w,$h);
    imagefill($thumb,0,0,imagecolorallocate($thumb,22,22,22));
    imagealphablending($thumb,true);
    imagecopyresampled($thumb,$src,0,0,0,0,$w,$h,$info[0],$info[1]);
    ob_start(); $ok=imagejpeg($thumb,null,85); $bytes=ob_get_clean();
    imagedestroy($src); imagedestroy($thumb);
    if (!$ok || !$bytes) pd_fail(503);
    header('Content-Type: image/jpeg'); header('Cache-Control: public, max-age=3600'); header('Content-Length: '.strlen($bytes)); echo $bytes;
} catch (Throwable $e) { error_log('Pivland display photo: '.$e->getMessage()); pd_fail(503); }
