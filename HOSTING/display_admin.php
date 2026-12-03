<?php
if (session_status()===PHP_SESSION_NONE) session_start();
if (($_SESSION['user']['role']??null)!=='admin') {header('Location: admin.php');exit;}
require_once __DIR__.'/display_common.php';
header('Cache-Control: no-store');header('X-Content-Type-Options: nosniff');
if (empty($_SESSION['pd_csrf'])) $_SESSION['pd_csrf']=bin2hex(random_bytes(32));
$csrf=$_SESSION['pd_csrf'];$error='';
try {
 pd_boot();
 if ($_SERVER['REQUEST_METHOD']==='POST') {
    if (!is_string($_POST['csrf']??null) || !hash_equals($csrf,$_POST['csrf'])) throw new RuntimeException('Запрос отклонён. Обновите страницу. Если загружали видео, проверьте post_max_size.');
    $action=$_POST['action']??'';
    if ($action==='add') {
        $fields=pd_fields($_POST);$new=null;
        try {
            pd_change(function($list)use($fields,&$new){
                if (count($list)>=PD_MAX_ITEMS) throw new RuntimeException('Достигнут лимит 60 материалов.');
                if (array_sum(array_column($list,'bytes'))+PD_MAX_BYTES>1073741824) throw new RuntimeException('Лимит хранилища 1 ГиБ. Удалите старые материалы.');
                $new=pd_upload($_FILES['media']??[]);$list[]=array_merge($new,$fields);return $list;
            });
        } catch(Throwable $e){if($new) @unlink(pd_path($new));throw $e;}
    } elseif ($action==='edit' || $action==='delete') {
        $id=$_POST['id']??'';if (!pd_id($id)) throw new RuntimeException('Неверный ID.');
        $fields=$action==='edit'?pd_fields($_POST):[];$deleted=null;
        pd_change(function($list)use($id,$action,$fields,&$deleted){
            foreach($list as $i=>$x){if($x['id']!==$id)continue;if($action==='delete'){$deleted=$x;unset($list[$i]);}else{$list[$i]=array_merge($x,$fields);}return $list;}
            throw new RuntimeException('Материал не найден.');
        });
        if($deleted) @unlink(pd_path($deleted));
    } else throw new RuntimeException('Неизвестная операция.');
    header('Location: display_admin.php?ok=1');exit;
 }
 $list=pd_read();usort($list,static fn($a,$b)=>[$a['sort'],$a['id']]<=>[$b['sort'],$b['id']]);
} catch(Throwable $e) { $error=$e instanceof RuntimeException?$e->getMessage():'Ошибка хранения. Проверьте журнал PHP.';error_log('Pivland display admin: '.$e->getMessage());try{$list=pd_read();}catch(Throwable $ignored){$list=[];} }
function pd_form_fields(array $x): void { ?>
<div class="fields"><label>Название<input name="title" maxlength="100" required value="<?=pd_h($x['title'])?>"></label><label>Порядок<input type="number" name="sort" min="0" max="9999" required value="<?=pd_h($x['sort'])?>"></label><label>Секунд показа (0 = авто)<input type="number" name="duration" min="0" max="600" required value="<?=pd_h($x['duration'])?>"></label><label>Начало показа (МСК)<input type="datetime-local" name="start" value="<?=pd_h(pd_date_value($x['start']))?>"></label><label>Окончание (МСК)<input type="datetime-local" name="end" value="<?=pd_h(pd_date_value($x['end']))?>"></label><label class="check"><input type="checkbox" name="enabled" <?=$x['enabled']?'checked':''?>> Включено</label></div>
<fieldset><legend>Магазины</legend><div class="stores"><?php foreach(PD_STORES as $id=>$name):?><label class="check"><input type="checkbox" name="stores[]" value="<?=pd_h($id)?>" <?=in_array($id,$x['stores'],true)?'checked':''?>><?=pd_h($name)?></label><?php endforeach;?></div></fieldset>
<?php } ?>
<!doctype html><html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Пивляндия · Экраны покупателей</title><style>
*{box-sizing:border-box}body{margin:0;background:#090909;color:#f8fafc;font:16px/1.5 system-ui,sans-serif}main{max-width:1220px;margin:auto;padding:28px 18px 70px}a{color:#fbbf24}h1{font-size:clamp(25px,4vw,36px);margin:8px 0;color:#fbbf24}h2{font-size:20px;margin:0 0 16px}.sub{color:#a1a1aa;margin:0 0 20px}.card{background:#121212;border:1px solid #392912;border-radius:20px;padding:20px;margin:18px 0}.fields{display:grid;grid-template-columns:repeat(auto-fit,minmax(185px,1fr));gap:12px}label{display:flex;flex-direction:column;gap:6px;color:#d4d4d8;font-size:14px}input:not([type=checkbox]){width:100%;border:1px solid #46403a;background:#090909;color:white;border-radius:9px;padding:11px;font:inherit;color-scheme:dark}input[type=checkbox]{accent-color:#f59e0b;width:17px;height:17px}.check{flex-direction:row;align-items:center}fieldset{border:1px solid #333;border-radius:12px;margin:15px 0;padding:12px}legend{color:#a1a1aa}.stores{display:flex;flex-wrap:wrap;gap:12px 20px}button{background:#f59e0b;border:0;border-radius:10px;padding:11px 20px;font-weight:700;color:#111;cursor:pointer}.danger{background:#382020;color:#fca5a5}.head{display:flex;align-items:center;gap:16px;flex-wrap:wrap}.preview{width:120px;height:75px;object-fit:contain;background:#080808;border-radius:9px}.ok{color:#34d399}.err{color:#fca5a5}.actions{display:flex;gap:12px;flex-wrap:wrap;margin-top:12px}small{color:#a1a1aa}details summary{cursor:pointer;color:#fbbf24;margin:14px 0}.pd-tabs{display:flex;flex-wrap:wrap;gap:12px;margin:20px 0}.pd-tabs a,.pd-tabs span{padding:10px 15px;border:1px solid #553916;border-radius:12px;text-decoration:none}.pd-tabs span{background:#33230c;color:#fbbf24}</style></head><body><main><a href="admin.php">← Панель управления</a><h1>Экраны покупателей</h1><nav class="pd-tabs" aria-label="Экраны покупателей"><span aria-current="page">Реклама в ожидании</span><a href="display_features.php">Функции во время покупки</a></nav><p class="sub">Единый плейлист для 7 магазинов · <?=count($list)?> / <?=PD_MAX_ITEMS?> материалов</p>
<?php if($error):?><p class="err"><?=pd_h($error)?></p><?php elseif(isset($_GET['ok'])):?><p class="ok">Изменения сохранены.</p><?php endif;?>
<section class="card"><h2>Добавить материал</h2><form method="post" enctype="multipart/form-data"><input type="hidden" name="csrf" value="<?=pd_h($csrf)?>"><input type="hidden" name="action" value="add"><label>Файл JPG / PNG / MP4 (до 50 МиБ)<input type="file" name="media" accept="image/jpeg,image/png,video/mp4" required></label><p><small>MP4: H.264, звук отключён. Изображения до 4096×4096. 0 секунд: фото 10 сек., видео до конца (максимум 10 мин.). Пустые даты — без ограничения.</small></p><?php pd_form_fields(['title'=>'','sort'=>100,'duration'=>0,'start'=>null,'end'=>null,'enabled'=>true,'stores'=>array_keys(PD_STORES)]);?><button>Загрузить и сохранить</button></form></section>
<h2>Материалы</h2><?php if(!$list):?><p class="sub">Плейлист пуст. На кассах будет приветственный экран.</p><?php endif;?>
<?php foreach($list as $x):$now=time();$status=!$x['enabled']?'Отключено':(($x['start']!==null && $x['start']>$now)?'Запланировано':(($x['end']!==null && $x['end']<=$now)?'Завершено':'В эфире'));?><section class="card"><div class="head"><?php if($x['enabled']&&$x['ext']!=='mp4'):?><img class="preview" src="display_feed.php?media=<?=pd_h($x['id'])?>" alt=""><?php endif;?><div><strong><?=pd_h($x['title'])?></strong><br><small><?=pd_h(strtoupper($x['ext']))?> · <?=number_format($x['bytes']/1048576,1,',',' ')?> МиБ · <?=count($x['stores'])?> маг. · <?=pd_h($status)?></small></div></div><details><summary>Настроить показ</summary><form method="post"><input type="hidden" name="csrf" value="<?=pd_h($csrf)?>"><input type="hidden" name="action" value="edit"><input type="hidden" name="id" value="<?=pd_h($x['id'])?>"><?php pd_form_fields($x);?><button>Сохранить</button></form><form method="post" class="actions" onsubmit="return confirm('Удалить материал из плейлиста и с хостинга?')"><input type="hidden" name="csrf" value="<?=pd_h($csrf)?>"><input type="hidden" name="action" value="delete"><input type="hidden" name="id" value="<?=pd_h($x['id'])?>"><button class="danger">Удалить материал</button></form></details></section><?php endforeach;?>
<p class="sub">Материалы общедоступны по ссылкам; не загружайте личные данные. Изменения поступают на кассы после синхронизации, не мгновенно при отсутствии интернета.</p></main></body></html>
