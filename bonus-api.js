import {hasBonusAccess} from './section-access.js';
import {uploadPortalImage} from './portal-image.js';
import {randomInt} from 'node:crypto';
import {replayRange} from './range-rules.mjs';

const keys = ['simple','bronze','silver','gold','police','mythic','epic','legendary','money','loyal'];
const statuses = ['pending','issued','void'];
const kinds = ['item','money','pardon','perk'];
const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;

function positiveId(value) {
  return Number.isSafeInteger(value) && value > 0;
}

function readCatalog(items, HttpError) {
  if (!Array.isArray(items) || items.length !== keys.length) throw new HttpError(400,'Нужны настройки всех десяти кейсов');
  let total = 0;
  const cases = keys.map(key => {
    const item = items.find(row => row?.key === key);
    if (!Number.isInteger(item?.chance) || item.chance < 1 || item.chance > 90)
      throw new HttpError(400,'Шанс должен быть от 1 до 90%');
    total += item.chance;
    return {key,chance:item.chance};
  });
  if (total !== 100) throw new HttpError(400,'Сумма шансов должна быть ровно 100%');
  return cases;
}

function parsePrize(prize, HttpError) {
  const {tier,hp,armor,sort_order,kind,amount,case_keys,is_enabled,uses_scratch} = prize;
  const name = typeof prize.name === 'string' ? prize.name.trim() : '';
  const description = typeof prize.description === 'string' ? prize.description.trim() : '';
  const icon = typeof prize.icon === 'string' ? prize.icon.trim() : '';
  let image_url = '';
  if (prize.image_url) {
    try {
      if (typeof prize.image_url !== 'string' || prize.image_url.length > 1500) throw Error();
      const url = new URL(prize.image_url);
      if (url.protocol !== 'https:' || url.username || url.password) throw Error();
      image_url = url.href;
    } catch { throw new HttpError(400,'Укажите HTTPS-ссылку на изображение'); }
  }
  if (!name || name.length > 80 || description.length > 1000 || icon.length > 20 ||
      !['easy','medium','hard'].includes(tier) || !Number.isInteger(hp) || hp<1 || hp>200 ||
      !Number.isInteger(armor) || armor<0 || armor>200 ||
      !Number.isInteger(sort_order) || sort_order<0 || sort_order>99999 ||
      typeof is_enabled !== 'boolean' || typeof uses_scratch !== 'boolean')
    throw new HttpError(400,'Проверьте название, описание и параметры тира');
  if (!kinds.includes(kind) || (kind === 'money' && (!positiveId(amount) || amount > 1_000_000_000)))
    throw new HttpError(400,'Проверьте тип приза и сумму в виртах');
  if (!Array.isArray(case_keys) || case_keys.length > keys.length ||
      new Set(case_keys).size !== case_keys.length || !case_keys.every(key => keys.includes(key)) ||
      (case_keys.includes('money') && kind !== 'money') ||
      (case_keys.includes('loyal') && !['pardon','perk'].includes(kind)))
    throw new HttpError(400,'Денежный кейс принимает только деньги, Лояльный — снятие наказания и бонусы');
  return {name,description,tier,hp,armor,sort_order,kind,amount:kind==='money'?amount:null,
    case_keys,is_enabled,uses_scratch,image_url,icon:icon||'🎁'};
}

export async function handleBonusRequest({req,res,url,identity,rpc,supabase,bodyJson,send,HttpError,storageUpload}) {
  const routes = {
    '/api/portal/profile/bonus/open':'POST',
    '/api/portal/profile/bonus/scratch':'POST',
    '/api/portal/profile/bonus/seen':'POST',
    '/api/portal/profile/bonus/range/start':'POST',
    '/api/portal/profile/bonus/range/finish':'POST',
    '/api/portal/admin/bonus/config':'PUT',
    '/api/portal/admin/bonus/status':'PUT',
    '/api/portal/admin/bonus/prize':['POST','PUT','DELETE'],
    '/api/portal/admin/bonus/image':'POST'
  };
  if (![routes[url.pathname]].flat().includes(req.method)) return false;
  const user = await identity(req);
  if (url.pathname.startsWith('/api/portal/admin/') && !['admin','developer'].includes(user.role))
    throw new HttpError(403,'Недостаточно прав');
  const action = url.pathname.split('/').at(-1);
  if (url.pathname.startsWith('/api/portal/admin/bonus/') && ['config','prize','image'].includes(action) && user.role !== 'developer')
    throw new HttpError(403,'Недостаточно прав');
  if (['open','scratch','start','finish'].includes(action) && !hasBonusAccess(user))
    throw new HttpError(403,'У вас нет прав для перехода в раздел бонусов');
  res.setHeader('Cache-Control','no-store, private');

  let result;
  if (action === 'open') {
    result = await rpc('pd_open_case',{p_login:user.login,p_roll:randomInt(100),p_prize_roll:0},
      {errors:{PT409:"Кейс уже открыт сегодня или ещё настраивается"}});
  }
  if (action === 'scratch') {
    result = await rpc('pd_open_scratch',{p_login:user.login},
      {errors:{PT409:'Скретч уже открыт сегодня или ещё настраивается'}});
  }
  if (action === 'image') {
    const image = await uploadPortalImage({req,bodyJson,HttpError,storageUpload,folder:'prizes',size:{width:1200,height:1200}});
    result = image.url;
  }
  if (action === 'prize') {
    const prize = await bodyJson(req,8500);
    if (req.method === 'POST') {
      [result] = await supabase('POST','pd_range_prizes',[{...parsePrize(prize,HttpError),updated_by:user.login}],
        {prefer:'return=representation'});
    } else {
      if (typeof prize.id !== 'string' || !uuid.test(prize.id) || !positiveId(prize.version) || prize.version>=2147483647)
        throw new HttpError(400,'Некорректная версия приза');
      const filters = new URLSearchParams({id:'eq.'+prize.id,version:'eq.'+prize.version});
      const changes = req.method === 'PUT' ? {...parsePrize(prize,HttpError),updated_by:user.login,
        version:prize.version+1,updated_at:new Date().toISOString()} : undefined;
      [result] = await supabase(req.method === 'PUT'?'PATCH':'DELETE','pd_range_prizes?'+filters,changes,
        {prefer:'return=representation'});
      if (!result) throw new HttpError(409,'Приз изменился. Обновите список.');
    }
  }
  if (action === 'start') {
    result = await rpc('pd_start_prize_range',{p_login:user.login},{errors:{PT409:'В тире пока нет призов'}});
    result.remaining_ms = Math.max(0,Date.parse(result.started_at)+result.duration*1000-Date.now());
  }
  if (action === 'finish') {
    const {id,shots} = await bodyJson(req,135000);
    if (!uuid.test(id) || !Array.isArray(shots) || shots.length > 1900)
      throw new HttpError(400,'Неверный результат тира');
    const query = new URLSearchParams({select:'id,started_at,duration,speed,targets,finished',id:'eq.'+id,login:'eq.'+user.login});
    const [round] = await supabase('GET','pd_range_sessions?'+query);
    if (!round) throw new HttpError(409,'Раунд уже завершён');
    const slots = replayRange(round,shots);
    if (!slots) throw new HttpError(400,'Не удалось подтвердить попадания');
    result = await rpc('pd_finish_prize_range',{p_login:user.login,p_id:id,p_slots:slots},{errors:{PT409:'Раунд больше недоступен или ещё не завершён'}});
  }
  if (action === 'seen') {
    const {ids} = await bodyJson(req,1024);
    if (!Array.isArray(ids) || !ids.length || ids.length > 25 || !ids.every(positiveId))
      throw new HttpError(400,'Некорректные номера уведомлений');
    const filters = new URLSearchParams({login:'eq.'+user.login,id:'in.('+ids.join(',')+')',seen:'is.false'});
    await supabase('PATCH','pd_bonus_notices?'+filters,{seen:true},{prefer:'return=minimal'});
  }
  if (action === 'config') {
    const {cases,version} = await bodyJson(req,480000);
    if (!positiveId(version)) throw new HttpError(400,'Некорректная версия настроек');
    const [saved] = await supabase('PATCH','pd_case_settings?id=eq.1&version=eq.'+version,
      {cases:readCatalog(cases,HttpError),version:version+1},{prefer:'return=representation'});
    if (!saved) throw new HttpError(409,'Настройки уже изменились. Откройте раздел заново');
    result = saved;
  }
  if (action === 'status') {
    const {id,version,status} = await bodyJson(req,512);
    if (!positiveId(id) || !positiveId(version) || !statuses.includes(status))
      throw new HttpError(400,'Некорректный статус приза');
    result = await rpc('pd_bonus_status',{p_id:id,p_version:version,p_status:status,p_admin:user.login},
      {errors:{PT404:'Приз не найден',PT409:'Статус изменился. Обновите список'}});
  }
  send(res,200,{ok:true,result});
  return true;
}
