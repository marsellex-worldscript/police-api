import { Buffer } from 'node:buffer';
import {collectChiefManual} from './chief-manual.js';
import {collectChiefOnline} from './chief-online.js';
import {collectStaffOnline} from './staff-online.js';
import {dispatchChiefVk,saveChiefVk} from './chief-vk.js';
import {collectChiefNews,rotateChiefCollector} from './chief-log.js';
import {uploadPortalImage} from './portal-image.js';
import {hasBonusAccess} from './section-access.js';
import {handleBonusRequest} from './bonus-api.js';
// Police Department portal / staff administration. All mutations require an authenticated admin/developer.
import { createHash, randomBytes } from 'node:crypto';
import sharp from 'sharp';
import { handleBattlePass } from './battle-pass-api.js';
import { handleQuestsRequest } from './quests-api.js';
import { cleanHandbookHtml, handbookSlug, handbookBodyLimit } from './handbook-html.js';

const LOGIN = /^[a-z0-9_.-]{3,32}$/i;
const DEPTS = new Set(['LSPD','SFPD','LVPD']);
const SLOTS = new Set(['responsible','curator_lspd','curator_sfpd','curator_lvpd','minister','leader_lspd','leader_sfpd','leader_lvpd','swat_deputy','swat_commander','swat_deputy_2','swat_director','fbi_hrt_director']);
const avatarBase = 'https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/';
function clean(value,max, HttpError) {
  if (typeof value !== 'string' || value.length>max) throw new HttpError(400,'Неверное значение поля');
  return value.trim();
}
function httpsUrl(value,max,HttpError){
  const url=clean(value,max,HttpError);
  if(!url)return '';
  let u;try{u=new URL(url)}catch{throw new HttpError(400,'Укажите корректную HTTPS-ссылку')}
  if(u.protocol!=='https:'||u.username||u.password||!u.hostname)throw new HttpError(400,'Укажите корректную HTTPS-ссылку');
  return u.href;
}
const UUID = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/i;
const NEWS_COLUMNS = 'id,category,category_color,title,image_url,body,body_html,mirror_to_vk,version,created_at';
const MINISTER_SLOTS=new Set(['leader_lspd','leader_sfpd','leader_lvpd','swat_commander','swat_deputy','swat_deputy_2','swat_director','fbi_hrt_director']);
const HOME_TILES=new Set(['registry','exams','thefts','handbook','news','leadership','chiefs','employees','quests','bonuses']);
function personnelDate(value,HttpError){
  if(typeof value!=='string'||!/^\d{4}-\d{2}-\d{2}$/.test(value)||value.startsWith('0000-'))
    throw new HttpError(400,'Укажите корректную дату');
  const timestamp=Date.parse(value+'T00:00:00Z');
  if(!Number.isFinite(timestamp)||new Date(timestamp).toISOString().slice(0,10)!==value)
    throw new HttpError(400,'Укажите корректную дату');
  return value;
}
function personnelDetails(input,HttpError){
  const department=input.department;
  const division=clean(input.division,32,HttpError);
  const nickname=clean(input.nickname,60,HttpError);
  const account_number=clean(input.account_number,16,HttpError);
  const {rank}=input;
  if(!DEPTS.has(department)||!division||!nickname||/[\[\]\u0000-\u001f]/.test(division+nickname)||
     !/^[1-9][0-9]{0,15}$/.test(account_number)||!Number.isInteger(rank)||rank<1||rank>10)
    throw new HttpError(400,'Проверьте департамент, отдел, ник, номер аккаунта и звание');

  if(!Array.isArray(input.promotions)||input.promotions.length>10)
    throw new HttpError(400,'Проверьте историю повышений');
  const seen=new Set();
  const promotions=input.promotions.map(entry=>{
    if(!Number.isInteger(entry?.rank)||entry.rank<1||entry.rank>10||seen.has(entry.rank))
      throw new HttpError(400,'Проверьте звание в истории повышений');
    seen.add(entry.rank);
    const screenshot=httpsUrl(entry.screenshot,1500,HttpError);
    if(!screenshot||screenshot.length>1500)throw new HttpError(400,'Укажите ссылку на скриншот повышения');
    return {rank:entry.rank,date:personnelDate(entry.date,HttpError),screenshot};
  }).sort((a,b)=>a.rank-b.rank);

  return {department,division,nickname,account_number,rank,promotions,
    birth_date:input.birth_date==null||input.birth_date===''?null:personnelDate(input.birth_date,HttpError),
    phone:clean(input.phone??'',40,HttpError),contact:clean(input.contact??'',300,HttpError)};
}
function newsColor(value,HttpError){
  if(typeof value!=='string'||!/^#[0-9a-f]{6}$/i.test(value))
    throw new HttpError(400,'Укажите цвет фона типа новости');
  return value.toLowerCase();
}
function homepageUrl(value,max,HttpError){
  const url=httpsUrl(value??'',max,HttpError);
  if(url.length>max)throw new HttpError(400,'Ссылка слишком длинная');
  return url;
}
function homepageButtonFields(item,HttpError){
  const label=clean(item?.label,80,HttpError);
  const color=item?.background_color;
  if(!label||typeof color!=='string'||!/^#[a-f0-9]{6}$/i.test(color))
    throw new HttpError(400,'Укажите подпись и цвет кнопки');
  return {
    label,background_color:color.toLowerCase(),
    image_url:homepageUrl(item.image_url,700,HttpError),
    background_url:homepageUrl(item.background_url,700,HttpError)
  };
}
function profileVkUrl(value,HttpError){
  if(typeof value!=='string'||!/^https:\/\/vk\.ru\/[a-z0-9_][a-z0-9_.]{0,63}\/?$/i.test(value.trim()))
    throw new HttpError(400,'Укажите ссылку VK, например https://vk.ru/marsellex');
  return value.trim().replace(/\/$/,'');
}
function vkUrl(v,HttpError){
  const s=httpsUrl(v,250,HttpError);if(!s)return '';
  const u=new URL(s);
  if(!['vk.com','m.vk.com','vk.ru'].includes(u.hostname)) throw new HttpError(400,'Укажите ссылку на профиль VK');
  return s;
}
const sorted = arr=>arr.sort((a,b)=>String(a.nickname||'').localeCompare(String(b.nickname||''),'ru'));
// Calendar boundaries are Moscow-local; dates are represented as ISO UTC calendar days.
const isoDate=d=>d.toISOString().slice(0,10);
const addDays=(s,n)=>{const d=new Date(s+'T12:00:00Z');d.setUTCDate(d.getUTCDate()+n);return isoDate(d)};
function activityCalendar(){
  const today=new Intl.DateTimeFormat('sv-SE',{timeZone:'Europe/Moscow',year:'numeric',month:'2-digit',day:'2-digit'}).format(new Date());
  const day=new Date(today+'T12:00:00Z');
  const monday=addDays(today,-((day.getUTCDay()+6)%7));
  const starts=Array.from({length:8},(_,i)=>addDays(monday,(i-7)*7));
  const weeks=starts.map(start=>({start,end:addDays(start,6)}));
  return {today,monday,weeks,start:starts[0]};
}
function sumAo(rows,from,to){
  const records=rows.filter(x=>x.activity_date>=from&&x.activity_date<=to);
  return records.length?records.reduce((sum,x)=>sum+Number(x.ao||0),0):null;
}

export async function handlePortalRequest({ req,res,url,supabase,identity,rpc,bodyJson,send,HttpError,tokenFrom,limitLogin,storageUpload,theftLeaderboard,loadForumComplaints,forumAvatar,fetchImpl }){
  const path=url.pathname;
  if(!path.startsWith('/api/portal/'))return false;
  if (req.method === 'POST' && path === '/api/portal/admin/registrations/review') {
    const user=await identity(req);
    if (!user.is_admin && user.role!=='minister') throw new HttpError(403,'Недостаточно прав');
    const {id,decision}=await bodyJson(req,512);
    if (typeof id!=='string'||!UUID.test(id)||
        !['approved','rejected'].includes(decision))
      throw new HttpError(400,'Выберите заявку и решение');
    const result=await rpc('pd_registration_review',{p_actor:user.login,p_id:id,p_decision:decision},{
      errors:{PT403:'Недостаточно прав',PT404:'Заявка не найдена',PT409:'По заявке уже принято решение',
        PT422:'Логин или игровой ник уже занят'}
    });
    res.setHeader('Cache-Control','no-store, private');
    send(res,200,result);
    return true;
  }

  if(req.method==='POST'&&path==='/api/portal/internal/chief-vk'){
    await dispatchChiefVk({req,res,rpc,send,HttpError,fetchImpl});return true;
  }
  if(req.method==='POST'&&path==='/api/portal/chiefs/collector'){
    await collectChiefNews({req,res,rpc,bodyJson,send,HttpError});return true;
  }
  if((req.method==='GET'||req.method==='POST')&&path==='/api/portal/chiefs/online-collector'){
    await collectChiefOnline({req,res,supabase,rpc,bodyJson,send,HttpError});return true;
  }
  if(req.method==='POST'&&path==='/api/portal/chiefs/staff-online'){
    await collectStaffOnline({req,res,rpc,bodyJson,send,HttpError});return true;
  }
  if(req.method==='POST'&&path==='/api/portal/chiefs/manual-credit'){
    await collectChiefManual({req,res,rpc,bodyJson,send,HttpError});return true;
  }
  if(await handleBonusRequest({req,res,url,identity,rpc,supabase,bodyJson,send,HttpError,storageUpload}))return true;
  if(await handleBattlePass({req,res,url,identity,rpc,bodyJson,send,HttpError,storageUpload}))return true;
  if(await handleQuestsRequest({req,res,url,supabase,identity,rpc,bodyJson,send,HttpError}))return true;
  if(req.method==='POST'&&path==='/api/portal/suggestions'){
    const user=await identity(req);
    if(!user.role)throw new HttpError(403,'Предложения доступны сотрудникам с ролью');
    const input=await bodyJson(req,65000);
    const title=typeof input.title==='string'?input.title.trim():'';
    const html=typeof input.body_html==='string'?input.body_html:'';
    if(title.length<3||title.length>150||Buffer.byteLength(html)>60000)
      throw new HttpError(400,'Проверьте заголовок и текст предложения');
    const body_html=cleanHandbookHtml(html,{inlineImages:true});
    if(Buffer.byteLength(body_html)>60000)
      throw new HttpError(400,'Текст с изображениями превышает допустимый размер. Уберите лишние изображения.');
    if(!body_html.replace(/<[^>]*>/g,'').replace(/&nbsp;/g,' ').trim())
      throw new HttpError(400,'Добавьте текст предложения');
    await supabase('POST','pd_portal_suggestions',{author:user.login,title,body_html},{prefer:'return=minimal'});
    send(res,201,{ok:true});return true;
  }
  const profilePath='/api/portal/profile/';
  if(path.startsWith(profilePath)&&['POST','PUT'].includes(req.method)){
    const action=path.slice(profilePath.length);
    const user=await identity(req);
    const sessionHash=()=>createHash('sha256').update(tokenFrom(req)).digest('hex');
    const ignoreDuplicates={prefer:'resolution=ignore-duplicates,return=minimal'};
    res.setHeader('Cache-Control','no-store, private');

    if(action==='cover'){
      const cover_url=req.method==='POST'
        ? (await uploadPortalImage({req,bodyJson,HttpError,storageUpload,folder:'profile',size:{width:1800,height:1200}})).url
        : homepageUrl((await bodyJson(req,2500)).cover_url,1500,HttpError);
      await supabase('POST','pd_portal_user_links?on_conflict=login',
        {login:user.login,cover_url,updated_by:user.login,updated_at:new Date().toISOString()},
        {prefer:'resolution=merge-duplicates,return=minimal'});
      send(res,200,{ok:true,cover_url});return true;
    }

    if(req.method==='POST'&&action==='avatar'){
      const image=await uploadPortalImage({
        req,bodyJson,HttpError,storageUpload,folder:'profile-avatars',size:{width:512,height:512},
        bucket:'ws-avatars',format:'jpeg'
      });
      const filters=new URLSearchParams({login:'eq.'+user.login,select:'avatar_url'});
      const [profile]=await supabase('PATCH','ws_profiles?'+filters,
        {avatar_url:image.url,avatar_path:image.path},{prefer:'return=representation'});
      if(!profile)throw new HttpError(404,'Профиль не найден');
      send(res,200,{ok:true,avatar_url:profile.avatar_url});return true;
    }

    if(req.method==='PUT'&&action==='details'){
      const input=await bodyJson(req,6000);
      const {account_number,department,bank_account,discord,forum_url,vk_url}=input;
      if(typeof account_number!=='string'||!/^[1-9][0-9]{0,15}$/.test(account_number)||
        !['LSPD','SFPD','LVPD'].includes(department)||
        typeof bank_account!=='string'||!/^[0-9]{0,20}$/.test(bank_account)||
        typeof discord!=='string'||discord.length>100)
        throw new HttpError(400,'Проверьте номер аккаунта, департамент и реквизиты профиля');
      const value={
        account_number,profile_department:department,profile_bank_account:bank_account,discord:discord.trim(),
        forum_url:forum_url?homepageUrl(forum_url,1500,HttpError):'',
        vk_url:vk_url?profileVkUrl(vk_url,HttpError):''
      };
      await supabase('POST','pd_portal_user_links?on_conflict=login',
        {login:user.login,...value,updated_by:user.login,updated_at:new Date().toISOString()},
        {prefer:'resolution=merge-duplicates,return=minimal'});
      send(res,200,{ok:true});return true;
    }
    if(req.method==='PUT'&&action==='vk'){
      const {vk_url}=await bodyJson(req,512);
      const value=profileVkUrl(vk_url,HttpError);
      await supabase('POST','pd_portal_user_links?on_conflict=login',
        {login:user.login,vk_url:value,updated_by:user.login,updated_at:new Date().toISOString()},
        {prefer:'resolution=merge-duplicates,return=minimal'});
      send(res,200,{ok:true,vk_url:value});return true;
    }
    if(req.method==='POST'&&action==='password'){
      limitLogin(req);
      const {current_password,new_password}=await bodyJson(req,2048);
      if(typeof current_password!=='string'||!current_password||Buffer.byteLength(current_password)>72)
        throw new HttpError(400,'Введите текущий пароль');
      if(new_password!==undefined&&(typeof new_password!=='string'||new_password.length<8||
        Buffer.byteLength(new_password)>72||new_password.includes('\0')))
        throw new HttpError(400,'Новый пароль должен быть от 8 символов и не длиннее 72 байт');
      const replacement=new_password??randomBytes(24).toString('base64url');
      if(await rpc('pd_self_reset_password',{
        p_login:user.login,p_session_hash:sessionHash(),p_current:current_password,p_replacement:replacement
      })!==true)throw new HttpError(403,'Текущий пароль неверен или сессия истекла');
      send(res,200,{ok:true,...(new_password===undefined?{temporary_password:replacement}:{})});return true;
    }
    if(req.method==='POST'&&action==='visit'){
      const {kind}=await bodyJson(req,256);
      if(!['site','binder'].includes(kind))throw new HttpError(400,'Неизвестный тип посещения');
      await supabase('POST','pd_profile_visits?on_conflict=login,kind,session_hash',
        {login:user.login,kind,session_hash:sessionHash()},ignoreDuplicates);
      send(res,200,{ok:true});return true;
    }
    if(req.method==='POST'&&action==='range'){
      const {id,prizes}=await bodyJson(req,5500);
      if(typeof id!=='string'||!UUID.test(id)||!Array.isArray(prizes)||prizes.length<1||prizes.length>100||
        prizes.some(prize=>typeof prize!=='string'||!UUID.test(prize)))
        throw new HttpError(400,'Некорректный результат тира');
      const query=new URLSearchParams({select:'id,name',id:'in.('+[...new Set(prizes)].join(',')+')'});
      const rows=await supabase('GET','pd_range_prizes?'+query);
      const names=new Map(rows.map(row=>[row.id,row.name]));
      const recorded=prizes.map(prize=>names.get(prize)).filter(Boolean);
      if(recorded.length)await supabase('POST','pd_profile_range_rounds?on_conflict=login,id',
        {login:user.login,id,prizes:recorded},ignoreDuplicates);
      send(res,200,{ok:true});return true;
    }
  }
  const prefixes='/api/portal/admin/';
  if(req.method==='GET'&&path==='/api/portal/employees/thefts'){
    try{send(res,200,await theftLeaderboard());}
    catch(error){console.error('Police theft leaderboard unavailable',error?.name);throw new HttpError(503,'Источник реагирований полиции временно недоступен. Повторите загрузку.');}
    return true;
  }

  if(req.method==='GET'&&path==='/api/portal/leadership'){
    const items=await supabase('GET','pd_portal_leadership?select=slot,nickname,avatar_url,vk_url,forum_url,gender');
    send(res,200,{ok:true,items});return true;
  }
  if(req.method==='GET'&&path==='/api/portal/chiefs'){
    await identity(req);
    const cal=activityCalendar();
    const [chiefs,allAo]=await Promise.all([
      supabase('GET','pd_portal_chiefs?select=department,nickname,account_number,avatar_url'),
      supabase('GET',`pd_chief_ao_daily?${new URLSearchParams({select:'department,chief_account,activity_date,ao',activity_date:`gte.${cal.start}`,order:'activity_date.asc',limit:'300'})}`)
    ]);
    const items=chiefs.map(chief=>{
      // A new chief must not inherit the previous chief's AO history.
      const rows=allAo.filter(row=>row.department===chief.department&&row.chief_account===String(chief.account_number||''));
      return {...chief,ao_day:sumAo(rows,cal.today,cal.today),ao_week:sumAo(rows,cal.monday,cal.today)};
    });
    const weeks=cal.weeks.map(w=>({
      start:w.start,end:w.end,
      totals:Object.fromEntries(['LSPD','SFPD','LVPD'].map(dept=>{
        const chief=chiefs.find(c=>c.department===dept);
        const rows=allAo.filter(r=>r.department===dept&&r.chief_account===String(chief?.account_number||''));
        return [dept,sumAo(rows,w.start,w.end)];
      }))
    }));
    res.setHeader('Cache-Control','no-store');
    send(res,200,{ok:true,items,activity:{today:cal.today,week_start:cal.monday,weeks}});return true;
  }
  // Public demo configuration; only a privileged account can modify the catalog.
  const RANGE_COLUMNS='id,name,tier,hp,armor,image_url,icon,is_enabled,sort_order';
  if(req.method==='GET'&&path==='/api/portal/range'){
    if(!hasBonusAccess(await identity(req)))throw new HttpError(403,'У вас нет прав для перехода в раздел бонусов');
    const [prizes,settings]=await Promise.all([
      supabase('GET',`pd_range_prizes?select=${RANGE_COLUMNS}&is_enabled=eq.true&order=sort_order.asc&limit=100`),
      supabase('GET','pd_range_settings?select=id,round_seconds,speed_multiplier,bonus_a,bonus_b,bonus_interval,max_extra_seconds&id=eq.1&limit=1')
    ]);
    res.setHeader('Cache-Control','no-store');
    send(res,200,{ok:true,prizes,settings:settings?.[0]||null});return true;
  }
  if(!path.startsWith(prefixes))throw new HttpError(404,'Раздел не найден');
  const user=await identity(req);
  const minister=user.role==='minister';
  const ministerAllowed=(req.method==='PUT'&&(
    /^\/api\/portal\/admin\/(handbook\/[^/]+|binder-guides\/[^/]+|leadership\/[a-z0-9_]+|chiefs\/(LSPD|SFPD|LVPD)\/activity|homepage-panel\/binder)$/.test(path)
  ))||(req.method==='POST'&&/^\/api\/portal\/admin\/(leadership\/(avatar|forum-avatar)|homepage-panel\/image)$/.test(path))||
    (['POST','PUT'].includes(req.method)&&/^\/api\/portal\/admin\/news(?:\/(?:image|categories))?$/.test(path));
  if(!['admin','developer'].includes(user.role)&&!(minister&&ministerAllowed))
    throw new HttpError(403,'Недостаточно прав');
  const developerSettings=path==='/api/portal/admin/site-versions' ||
    path==='/api/portal/admin/binder' ||
    /^\/api\/portal\/admin\/range\/(?:settings|upload|prizes)(?:\/|$)/.test(path) ||
    /^\/api\/portal\/admin\/(?:homepage-panel|binder-guides)(?:\/|$)/.test(path);
  if(user.role==='admin'&&developerSettings)throw new HttpError(403,'Недостаточно прав');
  if(req.method==='GET'&&path==='/api/portal/admin/staff-complaints'){
    const departments=await loadForumComplaints();
    if(departments.every(department=>department.unavailable))
      throw new HttpError(503,'Форум временно недоступен. Повторите загрузку позже.');
    send(res,200,{ok:true,departments});return true;
  }
  if(path==='/api/portal/admin/site-versions'&&['POST','PUT','PATCH','DELETE'].includes(req.method)){
    const input=await bodyJson(req,26000)||{};
    const {id,version,status}=input;
    if(typeof id!=='string'||!UUID.test(id))throw new HttpError(400,'Некорректный номер записи');
    const create=req.method==='POST';
    const edit=req.method==='PUT';
    const changeStatus=req.method==='PATCH';
    const remove=req.method==='DELETE';
    if(!create&&(!Number.isInteger(version)||version<1||version>=2147483647))
      throw new HttpError(400,'Некорректная версия записи');
    const text=create||edit?clean(input.body,4000,HttpError):undefined;
    if((create||edit)&&!text)throw new HttpError(400,'Введите текст изменения');
    if(changeStatus&&!['pending','review','added'].includes(status))
      throw new HttpError(400,'Неизвестный статус записи');
    if(create){
      const params=new URLSearchParams({on_conflict:'id',select:'id'});
      const rows=await supabase('POST','pd_site_versions?'+params,{id,body:text,created_by:user.login},
        {prefer:'resolution=ignore-duplicates,return=representation'});
      if(!rows.length){
        const query=new URLSearchParams({id:'eq.'+id,select:'created_by,body',limit:'1'});
        const [previous]=await supabase('GET','pd_site_versions?'+query);
        if(previous?.created_by!==user.login||previous.body!==text)
          throw new HttpError(409,'Запись уже существует. Обновите список.');
      }
    }else{
      const query=new URLSearchParams({id:'eq.'+id,version:'eq.'+version,select:'id'});
      const changes=remove?undefined:{
        ...(edit?{body:text}:{status}),version:version+1,updated_at:new Date().toISOString()
      };
      const rows=await supabase(remove?'DELETE':'PATCH','pd_site_versions?'+query,changes,
        {prefer:'return=representation'});
      if(!rows.length)throw new HttpError(409,'Запись уже изменилась или удалена. Обновите список.');
    }
    res.setHeader('Cache-Control','no-store, private');
    send(res,create?201:200,{ok:true});return true;
  }
  if(req.method==='PUT'&&path==='/api/portal/admin/chiefs/vk'){
    await saveChiefVk({req,res,rpc,bodyJson,send,HttpError});return true;
  }
  if(req.method==='POST'&&path==='/api/portal/admin/chiefs/collector-key'){
    await rotateChiefCollector({supabase,res,send});return true;
  }
  async function checkLeadership(slots,nickname=null){
    if(!minister)return;
    if(slots.some(slot=>!MINISTER_SLOTS.has(slot)))throw new HttpError(403,'Карточка недоступна министру');
    const locked=await rpc('pd_minister_locked_slots',{p_nickname:nickname});
    if(!Array.isArray(locked?.slots)||locked.protected_name||slots.some(slot=>locked.slots.includes(slot)))
      throw new HttpError(403,'Карточки администраторов доступны только администрации');
  }
  if(path==='/api/portal/admin/personnel-files'&&['POST','PUT','PATCH'].includes(req.method)){
    const input=await bodyJson(req,22000);
    const {id,version}=input;
    if(typeof id!=='string'||!UUID.test(id))throw new HttpError(400,'Неверный номер записи');
    const create=req.method==='POST';
    const archive=req.method==='PATCH';
    const query=new URLSearchParams();
    if(!create){
      if(!Number.isInteger(version)||version<1||version>=2147483647)throw new HttpError(400,'Неверная версия дела');
      query.set('id','eq.'+id);
      query.set('archived_at','is.null');
      query.set('version','eq.'+version);
    }
    const now=new Date().toISOString();
    const item=archive?{archived_at:now}:personnelDetails(input,HttpError);
    const [saved]=await supabase(create?'POST':'PATCH','pd_personnel_files?'+query,{
      ...item,...(create?{id}:{updated_at:now,version:version+1})
    },{prefer:'return=representation',conflictMessage:'Для этого номера аккаунта уже есть активное дело'});
    if(!saved)throw new HttpError(409,'Дело уже изменилось или отправлено в архив. Обновите список.');
    res.setHeader('Cache-Control','no-store');
    send(res,create?201:200,{ok:true,item:saved});return true;
  }
  const panelPath='/api/portal/admin/homepage-panel';
  const newsPath='/api/portal/admin/news';
  async function rememberNewsAsset(kind,value,color=null){
    await supabase('POST','pd_news_editor_assets?on_conflict=kind,asset_key',{
      kind,value,color,touched_at:new Date().toISOString()
    },{prefer:'resolution=merge-duplicates,return=minimal'});
  }

  if(req.method==='POST'&&path===newsPath+'/categories'){
    const {name,color}=await bodyJson(req,1024);
    const value=clean(name,32,HttpError);
    if(!value)throw new HttpError(400,'Укажите тип новости');
    const category={name:value,color:newsColor(color,HttpError)};
    await rememberNewsAsset('category',category.name,category.color);
    send(res,200,{ok:true,category});return true;
  }
  if(req.method==='POST'&&(path===panelPath+'/image'||path===newsPath+'/image')){
    const {base64}=await bodyJson(req,2850000);
    if(typeof base64!=='string'||!/^[A-Za-z0-9+/]+={0,2}$/.test(base64))
      throw new HttpError(400,'Не удалось прочитать файл');
    const maxBytes=2*1024*1024;
    const bytes=Buffer.from(base64,'base64');
    if(!bytes.length)throw new HttpError(400,'Файл пуст или повреждён');
    if(bytes.length>maxBytes)throw new HttpError(413,'Изображение после сжатия превышает 2 МБ');
    const isNews=path===newsPath+'/image';
    const picture=sharp(bytes,{limitInputPixels:16000000});
    let metadata;
    try {
      metadata=await picture.metadata();
    } catch (error) {
      const reason=/pixel limit/i.test(error.message)?'Изображение превышает допустимое разрешение':
        'Файл повреждён или имеет неподдерживаемый формат';
      throw new HttpError(400,reason);
    }
    if(!['jpeg','png','webp'].includes(metadata.format))
      throw new HttpError(400,'Выберите изображение PNG, JPG или WebP');
    const size=isNews?{width:1600,height:1600}:{width:640,height:320};
    let image;
    try {
      const encode=(dimensions,options)=>picture.clone().rotate()
        .resize({...dimensions,fit:'inside',withoutEnlargement:true}).webp(options).toBuffer();
      image=await encode(size,{quality:86});
      if(isNews&&image.length>maxBytes)
        image=await encode(size,{quality:70,alphaQuality:75});
      if(isNews&&image.length>maxBytes)
        image=await encode({width:1100,height:1100},{quality:70,alphaQuality:75});
    } catch {
      throw new HttpError(400,'Не удалось обработать изображение. Проверьте, открывается ли файл.');
    }
    if(isNews&&image.length>maxBytes)throw new HttpError(413,'Изображение после обработки превышает 2 МБ');
    const filename=randomBytes(12).toString('hex')+'.webp';
    let image_url;
    try {
      const bucket=isNews?'pd-news-covers':'pd-binder-images';
      image_url=await storageUpload(filename,image,'image/webp',bucket);
    } catch {
      throw new HttpError(502,'Хранилище не приняло картинку. Повторите загрузку.');
    }
    if(isNews){
      try {
        await rememberNewsAsset('image',image_url);
      } catch {
        send(res,200,{ok:true,image_url,buffer_saved:false});return true;
      }
    }
    send(res,200,{ok:true,image_url});return true;
  }
  if(path===newsPath&&['POST','PUT','DELETE'].includes(req.method)){
    const input=await bodyJson(req,260000);
    const {id,version}=input;
    if(typeof id!=='string'||!UUID.test(id))throw new HttpError(400,'Неверный идентификатор новости');

    const create=req.method==='POST';
    const query=new URLSearchParams({select:NEWS_COLUMNS});
    if(!create){
      if(!Number.isInteger(version)||version<1||version>=2147483647)throw new HttpError(400,'Неверная версия новости');
      query.set('id','eq.'+id);
      query.set('version','eq.'+version);
    }
    if(req.method==='DELETE'){
      query.set('select','id');
      const deleted=await supabase('DELETE','pd_news_posts?'+query,undefined,{prefer:'return=representation'});
      if(!deleted.length)throw new HttpError(409,'Новость уже удалена или изменилась. Обновите список.');
      send(res,200,{ok:true});return true;
    }

    let bodyHtml=null;
    if(input.body_html!=null){
      if(typeof input.body_html!=='string'||Buffer.byteLength(input.body_html)>120000)
        throw new HttpError(400,'Форматированный текст превышает допустимый размер');
      bodyHtml=cleanHandbookHtml(input.body_html);
      if(!bodyHtml||Buffer.byteLength(bodyHtml)>120000)
        throw new HttpError(400,'Проверьте содержимое новости');
    }
    const item={
      category:clean(input.category,32,HttpError),
      ...(input.category_color===undefined?{}:{category_color:newsColor(input.category_color,HttpError)}),
      title:clean(input.title,120,HttpError),
      image_url:httpsUrl(input.image_url,1500,HttpError),
      body:clean(input.body,20000,HttpError),
      body_html:bodyHtml,
      mirror_to_vk:input.mirror_to_vk
    };
    if(!item.category||!item.title||!item.image_url||item.image_url.length>1500||!item.body||
       typeof item.mirror_to_vk!=='boolean')throw new HttpError(400,'Заполните поля новости');
    let rows;
    if(create){
      query.set('on_conflict','id');
      rows=await supabase('POST','pd_news_posts?'+query,{...item,id,published_by:user.login},
        {prefer:'return=representation,resolution=ignore-duplicates'});
      if(!rows.length)throw new HttpError(409,'Новость уже опубликована. Обновите список.');
    }else{
      rows=await supabase('PATCH','pd_news_posts?'+query,{...item,version:version+1},{prefer:'return=representation'});
      if(!rows.length)throw new HttpError(409,'Новость изменилась. Обновите список.');
    }
    send(res,create?201:200,{ok:true,item:rows[0]});return true;
  }
  function normalizeHomepageButtons(buttons){
    return buttons.map(button=>{
      const base=homepageButtonFields(button,HttpError);
      if(button.type==='link'){
        const url=homepageUrl(button.url,1500,HttpError);
        if(!url)throw new HttpError(400,'Укажите ссылку кнопки');
        return {...base,type:'link',url};
      }
      if(button.type!=='list'||!Array.isArray(button.links)||button.links.length<1||button.links.length>12)
        throw new HttpError(400,'Добавьте ссылки в список');
      const links=button.links.map(item=>{
        const fields=homepageButtonFields(item,HttpError);
        const url=homepageUrl(item.url,1500,HttpError);
        if(!url)throw new HttpError(400,'Укажите ссылку в списке');
        if(item.enabled!==undefined&&typeof item.enabled!=='boolean')
          throw new HttpError(400,'Неверный статус ссылки');
        if(item.id!==undefined&&(typeof item.id!=='string'||!UUID.test(item.id)))
          throw new HttpError(400,'Некорректный идентификатор биндера');
        return {...fields,url,...(item.id===undefined?{}:{id:item.id.toLowerCase()}),tutorial_url:homepageUrl(item.tutorial_url,1500,HttpError),
          ...(item.enabled===undefined?{}:{enabled:item.enabled})};
      });
      return {...base,type:'list',links};
    });
  }
  if(req.method==='PUT'&&path===panelPath+'/binder'){
    const {button,version}=await bodyJson(req,85000);
    if(button?.type!=='list'||!Number.isInteger(version)||version<1||version>=2147483647)
      throw new HttpError(400,'Проверьте настройки биндера');
    const [binder]=normalizeHomepageButtons([{...button,label:'Скачать биндер'}]);
    const [current]=await supabase('GET','pd_homepage_binder?select=buttons,version&id=eq.1&limit=1');
    const buttons=current?.buttons||[];
    const index=buttons.findIndex(item=>item.type==='list'&&item.label?.toLocaleLowerCase('ru').includes('биндер'));
    if(index<0)buttons.push(binder);
    else buttons[index]=binder;
    const query=new URLSearchParams({id:'eq.1',version:'eq.'+version,select:'buttons,tile_order,tile_titles,version'});
    const [settings]=await supabase('PATCH','pd_homepage_binder?'+query,{buttons,version:version+1},{prefer:'return=representation'});
    if(!settings)throw new HttpError(409,'Настройки уже изменились. Загрузите сохранённое.');
    send(res,200,{ok:true,settings});return true;
  }
  if(req.method==='PUT'&&path===panelPath){
    const {buttons,tile_order,version,tile_titles}=await bodyJson(req,620000);
    if(!Array.isArray(buttons)||buttons.length>8||!Number.isInteger(version)||version<1||version>=2147483647||
       !Array.isArray(tile_order)||tile_order.length!==HOME_TILES.size||new Set(tile_order).size!==HOME_TILES.size||
       !tile_order.every(key=>HOME_TILES.has(key)))throw new HttpError(400,'Проверьте кнопки и порядок плиток');
    const normalized=normalizeHomepageButtons(buttons);
    let titles;
    if(tile_titles!==undefined){
      if(!tile_titles||typeof tile_titles!=='object'||Array.isArray(tile_titles)||
        Object.keys(tile_titles).some(key=>!HOME_TILES.has(key)))
        throw new HttpError(400,'Проверьте названия плиток');
      titles=Object.fromEntries(Object.entries(tile_titles).map(([key,title])=>{
        const text=clean(title,80,HttpError);
        if(!text)throw new HttpError(400,'Введите название плитки');
        return [key,text];
      }));
    }

    const select='buttons,tile_order,tile_titles,version';
    const query=new URLSearchParams({id:'eq.1',version:'eq.'+version,select});
    const [settings]=await supabase('PATCH','pd_homepage_binder?'+query,{
      buttons:normalized,tile_order,...(titles===undefined?{}:{tile_titles:titles}),version:version+1
    },{prefer:'return=representation'});
    if(!settings)throw new HttpError(409,'Настройки уже изменились. Загрузите сохранённое.');
    send(res,200,{ok:true,settings});return true;
  }
  if(req.method==='PUT'&&path==='/api/portal/admin/binder'){
    const body=await bodyJson(req,80000);
    const {background_color:color,links,version}=body;
    if(typeof color!=='string'||!/^#[0-9a-f]{6}$/i.test(color)||!Array.isArray(links)||
       links.length>12||!Number.isInteger(version)||version<1||version>=2147483647)
      throw new HttpError(400,'Проверьте цвет, список ссылок и версию настроек');
    const background_url=httpsUrl(body.background_url,700,HttpError);
    if(background_url.length>700)throw new HttpError(400,'Ссылка на фон слишком длинная');
    const items=links.map(item=>{
      const label=clean(item?.label,80,HttpError);
      const url=httpsUrl(item?.url,1500,HttpError);
      if(!label||!url||url.length>1500)throw new HttpError(400,'Укажите подпись и HTTPS-ссылку для каждого варианта');
      if(item.id!==undefined&&(typeof item.id!=='string'||!UUID.test(item.id)))
        throw new HttpError(400,'Некорректный идентификатор биндера');
      const link={label,url,...(item.id===undefined?{}:{id:item.id.toLowerCase()})};
      if(item.background_color!==undefined){
        if(typeof item.background_color!=='string'||!/^#[0-9a-f]{6}$/i.test(item.background_color))
          throw new HttpError(400,'Укажите корректный цвет варианта');
        link.background_color=item.background_color.toLowerCase();
      }
      if(item.tutorial_url!==undefined){
        const tutorial=httpsUrl(item.tutorial_url,1500,HttpError);
        if(tutorial.length>1500)throw new HttpError(400,'Ссылка на обучение слишком длинная');
        link.tutorial_url=tutorial;
      }
      return link;
    });
    const fields='background_color,background_url,links,version';
    const query=new URLSearchParams({id:'eq.1',version:'eq.'+version,select:fields});
    const [settings]=await supabase('PATCH','pd_homepage_binder?'+query,{
      background_color:color.toLowerCase(),background_url,links:items,version:version+1
    },{prefer:'return=representation'});
    if(!settings)throw new HttpError(409,'Настройки уже изменились. Загрузите актуальную версию.');
    send(res,200,{ok:true,settings});return true;
  }
  const handbookPath='/api/portal/admin/handbook/';
  const binderGuidePath='/api/portal/admin/binder-guides/';
  const binderGuide=path.startsWith(binderGuidePath);
  if(req.method==='PUT'&&(binderGuide||path.startsWith(handbookPath))){
    const slug=path.slice((binderGuide?binderGuidePath:handbookPath).length);
    if(!(binderGuide?UUID:handbookSlug).test(slug))throw new HttpError(400,'Некорректный раздел');
    const body=await bodyJson(req,handbookBodyLimit*2+2048);
    const title=clean(body.title,120,HttpError);
    if(!title||typeof body.body_html!=='string'||Buffer.byteLength(body.body_html)>handbookBodyLimit||
       (body.is_important!==undefined&&typeof body.is_important!=='boolean')||
       !Number.isInteger(body.version)||body.version<(binderGuide?0:1)||body.version>=2147483647)
      throw new HttpError(400,'Проверьте заголовок, содержимое и версию раздела');
    const bodyHtml=cleanHandbookHtml(body.body_html);
    if(!bodyHtml||Buffer.byteLength(bodyHtml)>handbookBodyLimit)
      throw new HttpError(400,'Раздел пуст или превышает допустимый размер');
    if(binderGuide){
      const section=await rpc('pd_save_binder_guide',{
        p_id:slug,p_title:title,p_body_html:bodyHtml,p_version:body.version,p_is_important:body.is_important===true
      },{errors:{PT404:'Биндер не найден',PT409:'Инструкция уже изменилась. Скопируйте правки и загрузите актуальную версию.'}});
      res.setHeader('Cache-Control','no-store');
      send(res,200,{ok:true,section});return true;
    }
    const query=new URLSearchParams({
      slug:'eq.'+slug,version:'eq.'+body.version,select:'slug,title,body_html,version,is_important'
    });
    const updated=await supabase('PATCH','pd_handbook_sections?'+query,{
      title,body_html:bodyHtml,version:body.version+1,updated_at:new Date().toISOString(),
      ...(body.is_important===undefined?{}:{is_important:body.is_important})
    },{prefer:'return=representation'});
    if(!updated?.length)throw new HttpError(409,'Раздел уже изменился. Скопируйте свои правки и загрузите актуальную версию.');
    res.setHeader('Cache-Control','no-store');
    send(res,200,{ok:true,section:updated[0]});return true;
  }
  // Admin-only range catalog + settings. No database credentials are ever sent to clients.
  const rangeRoot='/api/portal/admin/range';
  const rangeFields=['name','tier','hp','armor','icon','image_url','is_enabled','sort_order'];
  const parseRangePrize=(body)=>{
    const name=clean(body.name,80,HttpError);
    if(!name)throw new HttpError(400,'Введите название приза');
    const tier=String(body.tier||'');if(!['easy','medium','hard'].includes(tier))throw new HttpError(400,'Неизвестная категория');
    const hp=Number(body.hp),armor=Number(body.armor),sort_order=Number(body.sort_order??100);
    if(!Number.isSafeInteger(hp)||hp<1||hp>200)throw new HttpError(400,'HP должно быть от 1 до 200');
    if(!Number.isSafeInteger(armor)||armor<0||armor>200)throw new HttpError(400,'Броня должна быть от 0 до 200');
    if(!Number.isSafeInteger(sort_order)||sort_order<0||sort_order>99999)throw new HttpError(400,'Некорректный порядок');
    const image_url=httpsUrl(String(body.image_url||''),700,HttpError);
    // Do not accept arbitrary images from other hosts. Use an uploaded, public Supabase Storage image.
    const storagePrefix='https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/range-prizes/';
    if(image_url&&!image_url.startsWith(storagePrefix))throw new HttpError(400,'Загрузите изображение через форму администратора');
    const icon=clean(String(body.icon||'🎁'),20,HttpError)||'🎁';
    return {name,tier,hp,armor,image_url,icon,is_enabled:body.is_enabled===true,sort_order,updated_by:user.login,updated_at:new Date().toISOString()};
  };
  if(req.method==='GET'&&path===rangeRoot){
    const [prizes,settings]=await Promise.all([
      supabase('GET',`pd_range_prizes?select=${RANGE_COLUMNS}&order=sort_order.asc&limit=200`),
      supabase('GET','pd_range_settings?select=id,round_seconds,speed_multiplier,bonus_a,bonus_b,bonus_interval,max_extra_seconds&id=eq.1&limit=1')
    ]);
    send(res,200,{ok:true,prizes,settings:settings?.[0]||null});return true;
  }
  if(req.method==='PUT'&&path===rangeRoot+'/settings'){
    const body=await bodyJson(req,2048);
    const constraints={round_seconds:[10,120],speed_multiplier:[0.5,5],bonus_a:[1,60],bonus_b:[1,60],bonus_interval:[3,40],max_extra_seconds:[0,180]};
    const values={id:1,updated_by:user.login,updated_at:new Date().toISOString()};
    for(const [key,[min,max]] of Object.entries(constraints)){
      const num=Number(body[key]);
      if(!Number.isFinite(num)||num<min||num>max||(key!=='speed_multiplier'&&!Number.isSafeInteger(num)))
        throw new HttpError(400,`Недопустимое значение ${key}`);
      values[key]=num;
    }
    const saved=await supabase('POST','pd_range_settings?on_conflict=id&select=id,round_seconds,speed_multiplier,bonus_a,bonus_b,bonus_interval,max_extra_seconds',values,{prefer:'resolution=merge-duplicates,return=representation'});
    send(res,200,{ok:true,settings:saved?.[0]||values});return true;
  }
  if(req.method==='POST'&&path===rangeRoot+'/upload'){
    const body=await bodyJson(req,430000);
    const mime=String(body.mime||''),encoded=String(body.base64||'');
    if(!['image/png','image/jpeg'].includes(mime)||!encoded||encoded.length>410000||!/^[A-Za-z0-9+/]+={0,2}$/.test(encoded))
      throw new HttpError(400,'Разрешён PNG или JPG размером не более 300 КБ');
    const bytes=Buffer.from(encoded,'base64');
    if(!bytes.length||bytes.length>300*1024)throw new HttpError(413,'Размер изображения до 300 КБ');
    const png=bytes.subarray(0,8).equals(Buffer.from([137,80,78,71,13,10,26,10]));
    const jpg=bytes[0]===255&&bytes[1]===216&&bytes[2]===255;
    if((mime==='image/png'&&!png)||(mime==='image/jpeg'&&!jpg))throw new HttpError(400,'Неверный формат изображения');
    const path='range-prizes/'+randomBytes(16).toString('hex')+(png?'.png':'.jpg');
    const image_url=await storageUpload(path,bytes,mime);
    send(res,200,{ok:true,image_url});return true;
  }
  if(req.method==='POST'&&path===rangeRoot+'/prizes'){
    const body=await bodyJson(req,3200);
    const record=parseRangePrize(body);
    const saved=await supabase('POST',`pd_range_prizes?select=${RANGE_COLUMNS}`,[record],{prefer:'return=representation'});
    send(res,201,{ok:true,item:saved[0]});return true;
  }
  const prizeMatch=/^\/api\/portal\/admin\/range\/prizes\/([0-9a-f-]{36})$/.exec(path);
  if(prizeMatch&&req.method==='PUT'){
    const body=await bodyJson(req,3200);
    const record=parseRangePrize(body);
    const rows=await supabase('PATCH',`pd_range_prizes?${new URLSearchParams({id:`eq.${prizeMatch[1]}`,select:RANGE_COLUMNS})}`,record,{prefer:'return=representation'});
    if(!rows?.length)throw new HttpError(404,'Приз не найден');
    send(res,200,{ok:true,item:rows[0]});return true;
  }
  if(prizeMatch&&req.method==='DELETE'){
    const rows=await supabase('DELETE',`pd_range_prizes?${new URLSearchParams({id:`eq.${prizeMatch[1]}`,select:'id'})}`,null,{prefer:'return=representation'});
    if(!rows?.length)throw new HttpError(404,'Приз не найден');
    send(res,200,{ok:true});return true;
  }
  if(req.method==='GET'&&path==='/api/portal/admin/users'){
    const [users,roles,links]=await Promise.all([
      supabase('GET','ws_profiles?select=login,nickname,department,avatar_url,avatar_path&order=nickname.asc&limit=500'),
      supabase('GET','pd_ws_roles?select=login,role&limit=500'),
      supabase('GET','pd_portal_user_links?select=login,vk_url&limit=500')
    ]);
    const roleMap=new Map(roles.map(p=>[String(p.login).toLowerCase(),p.role]));
    const linkMap=new Map(links.map(p=>[String(p.login).toLowerCase(),p.vk_url]));
    const items=sorted(users.filter(p=>p.login).map(p=>({login:p.login,nickname:p.nickname,department:p.department,
      avatar_url:p.avatar_url|| (p.avatar_path ? avatarBase+p.avatar_path.split('/').map(encodeURIComponent).join('/') : ''),
      role:roleMap.get(p.login.toLowerCase())||null,vk_url:linkMap.get(p.login.toLowerCase())||''})));
    send(res,200,{ok:true,items});return true;
  }
  if(req.method==='POST'&&path==='/api/portal/admin/leadership/forum-avatar'){
    const body=await bodyJson(req,2000),slot=String(body.slot||'');
    if(!SLOTS.has(slot))throw new HttpError(400,'Неизвестная должность');
    await checkLeadership([slot]);
    const profileUrl=clean(body.forum_url,700,HttpError);
    let result;try{result=await forumAvatar(profileUrl);}catch(error){throw new HttpError([400,404,413,415,502,504].includes(error.status)?error.status:502,error.message||'Не удалось получить аватар форума');}
    const filename=`leadership/${slot}-${randomBytes(12).toString('hex')}.jpg`;
    const avatar_url=await storageUpload(filename,result.bytes,result.mime);
    send(res,200,{ok:true,avatar_url,mime:result.mime,size:result.bytes.length,width:result.width,height:result.height});return true;
  }
  if(req.method==='POST'&&path==='/api/portal/admin/leadership/avatar'){
    const body=await bodyJson(req,430000);
    const slot=String(body.slot||'');if(!SLOTS.has(slot))throw new HttpError(400,'Неизвестная должность');
    await checkLeadership([slot]);
    const mime=String(body.mime||'');if(!['image/png','image/jpeg'].includes(mime))throw new HttpError(400,'Разрешены PNG и JPG');
    const encoded=String(body.base64||'');if(!/^[A-Za-z0-9+/]+={0,2}$/.test(encoded))throw new HttpError(400,'Повреждённый файл');
    const bytes=Buffer.from(encoded,'base64');
    if(!bytes.length||bytes.length>300*1024)throw new HttpError(413,'Изображение должно быть не более 300 КБ');
    const png=bytes.subarray(0,8).equals(Buffer.from([137,80,78,71,13,10,26,10]));
    const jpg=bytes[0]===255&&bytes[1]===216&&bytes[2]===255;
    if((mime==='image/png'&&!png)||(mime==='image/jpeg'&&!jpg))throw new HttpError(400,'Формат файла не совпадает с содержимым');
    const ext=png?'png':'jpg';const filename=`leadership/${slot}-${randomBytes(12).toString('hex')}.${ext}`;
    const avatar_url=await storageUpload(filename,bytes,mime);
    send(res,200,{ok:true,avatar_url});return true;
  }
  const archiveMatch=/^\/api\/portal\/admin\/users\/([a-z0-9_.-]{3,32})\/archive$/i.exec(path);
  if(req.method==='PUT'&&archiveMatch){
    const body=await bodyJson(req,512);
    if(typeof body?.archived!=='boolean')throw new HttpError(400,'Укажите статус профиля');
    const result=await rpc('pd_manage_profile_archive',{
      p_actor:user.login,p_target:archiveMatch[1].toLowerCase(),p_archived:body.archived
    },{errors:{PT403:'Недостаточно прав',PT404:'Профиль не найден'}});
    send(res,200,result);return true;
  }
  const passwordMatch=/^\/api\/portal\/admin\/users\/([a-z0-9_.-]{3,32})\/password$/i.exec(path);
  if(req.method==='POST'&&passwordMatch){
    const target=passwordMatch[1].toLowerCase();
    const body=await bodyJson(req,512);
    if(body.confirm!==true)throw new HttpError(400,'Подтверди сброс пароля');
    const newPassword=randomBytes(24).toString('base64url');
    const ok=await rpc('pd_portal_admin_reset_password',{p_actor:user.login,p_target:target,p_new_password:newPassword});
    if(ok!==true)throw new HttpError(403,'Смена пароля недоступна для этого пользователя');
    res.setHeader('Cache-Control','no-store, private');
    send(res,200,{ok:true,login:target,temporary_password:newPassword});return true;
  }
  const vkMatch=/^\/api\/portal\/admin\/users\/([a-z0-9_.-]{3,32})\/vk$/i.exec(path);
  if(req.method==='PUT'&&vkMatch){
    const target=vkMatch[1].toLowerCase();const body=await bodyJson(req,1024);
    const vk_url=vkUrl(body.vk_url,HttpError);
    const users=await supabase('GET',`ws_profiles?${new URLSearchParams({select:'login',login:`eq.${target}`,limit:'1'})}`);
    if(!users.length)throw new HttpError(404,'Пользователь не найден');
    await supabase('POST','pd_portal_user_links?on_conflict=login',{login:target,vk_url,updated_by:user.login,updated_at:new Date().toISOString()},{prefer:'resolution=merge-duplicates,return=representation'});
    await supabase('POST','pd_portal_admin_events',{actor:user.login,target,action:'set_vk'});
    send(res,200,{ok:true,vk_url});return true;
  }
  if(req.method==='POST'&&path==='/api/portal/admin/leadership/order'){
    const {slot,neighbor,version}=await bodyJson(req,2048);
    if(!SLOTS.has(slot)||!SLOTS.has(neighbor)||slot===neighbor||!Number.isSafeInteger(version)||version<1||version>2147483647)
      throw new HttpError(400,'Некорректный порядок руководства');
    await checkLeadership([slot,neighbor]);
    const result=await rpc('pd_move_leadership_slot',{p_slot:slot,p_neighbor:neighbor,p_version:version,p_actor:user.login});
    if(result?.conflict){
      send(res,409,{...result,error:'Порядок уже изменился. Проверьте позиции и повторите.'});return true;
    }
    if(result?.ok!==true)throw new HttpError(400,'Можно менять местами соседние карточки в одной линии');
    send(res,200,result);return true;
  }
  const leadershipMatch=/^\/api\/portal\/admin\/leadership\/([a-z0-9_]+)$/.exec(path);
  if(req.method==='PUT'&&leadershipMatch){
    const slot=leadershipMatch[1];if(!SLOTS.has(slot))throw new HttpError(404,'Должность не найдена');
    const body=await bodyJson(req,3000);
    const nickname=clean(body.nickname,64,HttpError),avatar_url=httpsUrl(body.avatar_url,700,HttpError);
    await checkLeadership([slot],nickname);
    const vk_url=vkUrl(body.vk_url,HttpError),forum_url=httpsUrl(body.forum_url||'',700,HttpError);
    const gender=body.gender;if(!['male','female'].includes(gender))throw new HttpError(400,'Неверное обращение');
    if(Object.hasOwn(body,'account_number')||Object.hasOwn(body,'appointed_on')){
      if(!['leader_lspd','leader_sfpd','leader_lvpd'].includes(slot))throw new HttpError(400,'Поля срока доступны лидерам ЛС, СФ и ЛВ');
      const account=clean(body.account_number,20,HttpError);
      if(account&&!/^\d{1,20}$/.test(account))throw new HttpError(400,'Номер аккаунта должен содержать цифры');
      const appointed=body.appointed_on;
      if(appointed!==null&&(!/^\d{4}-\d{2}-\d{2}$/.test(appointed||'')||
        !Number.isFinite(Date.parse(appointed+'T12:00:00Z'))||isoDate(new Date(appointed+'T12:00:00Z'))!==appointed||
        appointed>activityCalendar().today))
        throw new HttpError(400,'Укажите корректную дату назначения');
      if(appointed&&!nickname)throw new HttpError(400,'Для сохранения срока укажите ник шефа');
      const changingSecondTerm=Object.hasOwn(body,'second_appointed_on');
      const second=body.second_appointed_on;
      if(changingSecondTerm&&second!==null&&(
        !/^\d{4}-\d{2}-\d{2}$/.test(second||'') ||
        !Number.isFinite(Date.parse(second+'T12:00:00Z')) || isoDate(new Date(second+'T12:00:00Z'))!==second ||
        !appointed || second<=appointed || second>activityCalendar().today))
        throw new HttpError(400,'Второй срок должен начаться после первого и не позже сегодняшнего дня');
      const result=await rpc(changingSecondTerm?'pd_save_leadership_chief_term':'pd_save_leadership_chief',{
        p_slot:slot,p_nickname:nickname,p_avatar_url:avatar_url,p_vk_url:vk_url,p_forum_url:forum_url,
        p_gender:gender,p_account_number:account,p_appointed_on:appointed,p_actor:user.login,
        ...(changingSecondTerm?{p_second_appointed_on:second}:{})
      },{errors:{PT400:'Проверьте даты первого и второго срока'}});
      send(res,200,result);return true;
    }
    const record={nickname,avatar_url,vk_url,forum_url,gender,updated_by:user.login,updated_at:new Date().toISOString()};
    const items=await supabase('PATCH',`pd_portal_leadership?${new URLSearchParams({slot:`eq.${slot}`,select:'slot,nickname,avatar_url,vk_url,forum_url,gender'})}`,record,{prefer:'return=representation'});
    if(!items?.[0])throw new HttpError(404,'Должность не найдена');
    await supabase('POST','pd_portal_admin_events',{actor:user.login,target:slot,action:'set_leadership'});
    send(res,200,{ok:true,item:items[0]});return true;
  }
  // Manual AO entry is available to portal managers.
  const aoMatch=/^\/api\/portal\/admin\/chiefs\/(LSPD|SFPD|LVPD)\/activity$/.exec(path);
  if(req.method==='PUT'&&aoMatch){
    const department=aoMatch[1];
    await checkLeadership(['leader_'+department.toLowerCase()]);
    const body=await bodyJson(req,2048);
    const date=String(body.date||''),ao=body.ao;
    const cal=activityCalendar();
    if(!/^\d{4}-\d{2}-\d{2}$/.test(date)||!Number.isFinite(Date.parse(date+'T12:00:00Z'))||isoDate(new Date(date+'T12:00:00Z'))!==date)
      throw new HttpError(400,'Некорректная дата');
    if(date>cal.today||date<addDays(cal.today,-365)) throw new HttpError(400,'Дата должна быть за прошедший год, не позднее сегодня (МСК)');
    if(!Number.isSafeInteger(ao)||ao<0||ao>100000)throw new HttpError(400,'АО должно быть целым числом от 0 до 100000');
    const chiefs=await supabase('GET',`pd_portal_chiefs?${new URLSearchParams({select:'account_number',department:`eq.${department}`,limit:'1'})}`);
    const account=String(chiefs[0]?.account_number||'');
    if(!/^\d{1,20}$/.test(account))throw new HttpError(400,'Сначала укажите номер аккаунта шефа в админке');
    const rows=await supabase('POST','pd_chief_ao_daily?on_conflict=department,chief_account,activity_date',
      {department,chief_account:account,activity_date:date,ao,updated_by:user.login,updated_at:new Date().toISOString()},
      {prefer:'resolution=merge-duplicates,return=representation'});
    res.setHeader('Cache-Control','no-store, private');
    send(res,200,{ok:true,item:rows?.[0]||{department,chief_account:account,activity_date:date,ao}});return true;
  }
  const chiefMatch=/^\/api\/portal\/admin\/chiefs\/([A-Z]+)$/.exec(path);
  if(req.method==='PUT'&&chiefMatch){
    const dept=chiefMatch[1];if(!DEPTS.has(dept))throw new HttpError(404,'Департамент не найден');
    const body=await bodyJson(req,3000);
    const nickname=clean(body.nickname,64,HttpError),account_number=clean(body.account_number,32,HttpError),avatar_url=httpsUrl(body.avatar_url,700,HttpError);
    if(account_number && !/^\d{1,20}$/.test(account_number))throw new HttpError(400,'Номер аккаунта должен содержать цифры');
    const items=await supabase('PATCH',`pd_portal_chiefs?${new URLSearchParams({department:`eq.${dept}`,select:'department,nickname,account_number,avatar_url'})}`,
      {nickname,account_number,avatar_url,updated_by:user.login,updated_at:new Date().toISOString()},{prefer:'return=representation'});
    if(!items?.[0])throw new HttpError(404,'Департамент не найден');
    await supabase('POST','pd_portal_admin_events',{actor:user.login,target:dept,action:'set_chief'});
    send(res,200,{ok:true,item:items[0]});return true;
  }
  throw new HttpError(404,'Маршрут не найден');
}
