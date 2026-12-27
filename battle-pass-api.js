import {hasBattlePassAccess} from './section-access.js';
import {uploadPortalImage} from './portal-image.js';
const root='/api/portal/battle-pass/';
const writeActions=new Set(['submit','reroll','claim','open','choose','review']);
const catalogActions=new Set(['create-task','update-task','delete-task','toggle-task']);
const prizeActions=new Set(['prizes','save-reward','save-case','prize-image']);
const adminActions=new Set(['task-window','adjust-xp']);
const uuid=/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;
const numberId=value=>Number.isSafeInteger(value)&&value>0&&value<=2147483647;
const taskArt=new Set(['patrol','detention','assignment']);
const taskDifficulty=new Set(['Лёгкое','Среднее','Сложное']);
const errors={
  PT400:'Проверьте данные операции',PT403:'Нет прав на эту операцию',
  PT404:'Запись не найдена',PT409:'Действие больше недоступно. Обновите данные пропуска.',
  PT422:'Своё задание проверяет другой администратор',PT423:'Приём заданий закрыт'
};

function readWindow(input,startKey,endKey,HttpError){
  const window={};
  for(const key of [startKey,endKey]){
    if(!Object.hasOwn(input,key))continue;
    const value=input[key];
    if(value!==null&&(typeof value!=='string'||value.length>30||!Number.isFinite(Date.parse(value))||
      new Date(value).toISOString()!==value))
      throw new HttpError(400,'Проверьте даты и время');
    window[key]=value;
  }
  if(window[startKey]&&window[endKey]&&window[startKey]>=window[endKey])
    throw new HttpError(400,'Окончание должно быть позже начала');
  return window;
}

function prizeAppearance(input,HttpError){
  const title=typeof input.title==='string'?input.title.trim():'';
  const text_color=input.text_color;
  const image_url=input.image_url||null;
  if(!title||title.length>120||!/^#[a-f0-9]{6}$/i.test(text_color))
    throw new HttpError(400,'Проверьте название и цвет приза');
  if(image_url!==null){
    try{
      if(typeof image_url!=='string'||image_url.length>1500)throw Error();
      const address=new URL(image_url);
      if(address.protocol!=='https:'||address.username||address.password)throw Error();
    }catch{throw new HttpError(400,'Нужна HTTPS-ссылка на картинку');}
  }
  return {title,text_color,image_url};
}

function prizeData(action,input,HttpError){
  if(action==='prizes')return {};
  const data=prizeAppearance(input,HttpError);
  if(typeof input.enabled!=='boolean')throw new HttpError(400,'Выберите статус');
  data.enabled=input.enabled;
  if(action==='save-reward'){
    const {level,coins}=input;
    if(!numberId(level)||level>100||!Number.isInteger(coins)||coins<0||coins>1_000_000)
      throw new HttpError(400,'Проверьте уровень и количество монет');
    return {...data,level,coins};
  }
  const {id,cost,milestone,drops}=input;
  if((id!==null&&!numberId(id))||!numberId(cost)||cost>1_000_000||typeof milestone!=='boolean'||
    !Array.isArray(drops)||drops.length>30||(id===null&&!drops.length))
    throw new HttpError(400,'Проверьте стоимость и список призов кейса');
  return {...data,id,cost,milestone,drops:drops.map(drop=>{
    if(!drop||!['coins','xp','item'].includes(drop.kind)||!numberId(drop.weight)||drop.weight>100||
      (drop.kind!=='item'&&(!numberId(drop.amount)||drop.amount>100_000)))
      throw new HttpError(400,'Проверьте тип, вес и сумму приза');
    return {...prizeAppearance(drop,HttpError),kind:drop.kind,weight:drop.weight,
      amount:drop.kind==='item'?0:drop.amount};
  })};
}

export async function handleBattlePass({req,res,url,identity,rpc,bodyJson,send,HttpError,storageUpload}){
  if(!url.pathname.startsWith(root))return false;
  const action=url.pathname.slice(root.length);
  if(req.method!=='POST'||!(writeActions.has(action)||catalogActions.has(action)||adminActions.has(action)||prizeActions.has(action)||action==='heartbeat'))throw new HttpError(404,'Действие не найдено');
  const user=await identity(req);
  if(!hasBattlePassAccess(user))throw new HttpError(403,'Боевой пропуск доступен сотрудникам полиции');
  if(prizeActions.has(action)){
    if(!user.is_admin)throw new HttpError(403,'Недостаточно прав');
    res.setHeader('Cache-Control','no-store, private');
    if(action==='prize-image'){
      const image=await uploadPortalImage({req,bodyJson,HttpError,storageUpload,folder:'battle-pass',size:{width:960,height:700}});
      send(res,200,{ok:true,...image});
    }else{
      const input=await bodyJson(req,65_000);
      if(!input||typeof input!=='object'||Array.isArray(input))throw new HttpError(400,'Проверьте данные операции');
      const result=await rpc('pd_bp_edit_prizes',{
        p_actor:user.login,p_action:action==='prizes'?'read':action,p_data:prizeData(action,input,HttpError)
      },{errors:{...errors,PT409:action==='save-case'?'Кейс назначен за уровни, уже есть у игроков или сезон завершён.':'Нет активного сезона'}});
      send(res,200,result);
    }
    return true;
  }
  if(action==='heartbeat'){
    const result=await rpc('pd_battle_pass_heartbeat',{p_login:user.login});
    res.setHeader('Cache-Control','no-store, private');
    send(res,200,result);
    return true;
  }
  if((action==='review'||catalogActions.has(action)||adminActions.has(action))&&!user.is_admin)throw new HttpError(403,'Недостаточно прав');
  const input=await bodyJson(req,catalogActions.has(action)?10000:4500);
  if(!input||typeof input!=='object'||Array.isArray(input))throw new HttpError(400,'Проверьте данные операции');
  if(adminActions.has(action)){
    let data;
    if(action==='task-window'){
      if(!numberId(input.season)||!numberId(input.revision))throw new HttpError(400,'Выберите сезон');
      data={season:input.season,revision:input.revision,...readWindow(input,'starts_at','ends_at',HttpError)};
    }else{
      const login=typeof input.login==='string'?input.login.trim().toLowerCase():'';
      const {delta,request}=input;
      if(!/^[a-z0-9_.-]{3,32}$/.test(login)||!Number.isInteger(delta)||!delta||Math.abs(delta)>100000||
        typeof request!=='string'||!uuid.test(request))
        throw new HttpError(400,'Укажите логин и изменение XP от −100 000 до +100 000');
      data={login,delta,request};
    }
    const result=await rpc('pd_battle_pass_admin_control',{p_login:user.login,p_action:action,p_data:data},{errors:{
      ...errors,...(action==='adjust-xp'?{PT404:'Пользователь не найден',PT422:'Итоговый XP должен быть не ниже нуля'}:{}),
      PT409:action==='task-window'?'Период уже изменился. Обновите список.':'Нет активного сезона или операция уже выполнена'
    }});
    res.setHeader('Cache-Control','no-store, private');
    send(res,200,result);
    return true;
  }
  if(catalogActions.has(action)){
    const {id,revision,art,difficulty,mode,xp,request,enabled}=input;
    const creating=action==='create-task';
    if(!creating&&(!numberId(id)||!numberId(revision)))
      throw new HttpError(400,'Выберите задание из списка');
    const data={id,revision};
    if(action==='toggle-task'){
      if(typeof enabled!=='boolean')throw new HttpError(400,'Укажите состояние задания');
      data.enabled=enabled;
    }
    if(creating||action==='update-task'){
      const title=typeof input.title==='string'?input.title.trim():'';
      const details=typeof input.details==='string'?input.details.trim():'';
      if(!title||title.length>120||!details||details.length>1200||!taskArt.has(art)||
        !taskDifficulty.has(difficulty)||!Number.isInteger(xp)||xp<1||xp>10000)
        throw new HttpError(400,'Проверьте название, описание, сложность и XP задания');
      Object.assign(data,{title,details,art,difficulty,xp},readWindow(input,'active_from','active_until',HttpError));
    }
    if(creating){
      if(!['daily','reserve'].includes(mode)||typeof request!=='string'||!uuid.test(request))
        throw new HttpError(400,'Выберите, где появится задание');
      Object.assign(data,{mode,request});
    }
    const result=await rpc('pd_battle_pass_manage_task',{p_login:user.login,p_action:action,p_data:data},{errors:{
      ...errors,PT409:creating?'Нет активного сезона':'Задание уже изменилось. Обновите список.'
    }});
    res.setHeader('Cache-Control','no-store, private');
    send(res,creating?201:200,result);
    return true;
  }
  let data;
  if(action==='review'){
    if(typeof input.id!=='string'||!uuid.test(input.id)||!['approved','rejected','withdrawn'].includes(input.choice)||typeof input.revision!=='string'||
      input.revision.length>40||!Number.isFinite(Date.parse(input.revision)))throw new HttpError(400,'Выберите заявку и решение');
    const note=typeof input.note==='string'?input.note.trim().slice(0,500):'';
    if(input.choice==='rejected'&&!note)throw new HttpError(400,'Укажите причину отклонения');
    data={id:input.id,choice:input.choice,revision:input.revision,note};
  }else{
    if(!numberId(input.season))throw new HttpError(400,'Выберите сезон');
    data={season:input.season};
    if(action==='submit'||action==='reroll'){
      if(!numberId(input.slot)||input.slot>7||!numberId(input.task)||
         typeof input.day!=='string'||!/^\d{4}-\d{2}-\d{2}$/.test(input.day)||!Number.isFinite(Date.parse(input.day)))
        throw new HttpError(400,'Выберите задание');
      Object.assign(data,{slot:input.slot,task:input.task,day:input.day});
      if(action==='submit'){
        try{
          if(typeof input.evidence!=='string'||input.evidence.length>1500)throw Error();
          const proof=new URL(input.evidence);
          if(proof.protocol!=='https:'||proof.username||proof.password||proof.href.length>1500)throw Error();
          data.evidence=proof.href;
        }catch{throw new HttpError(400,'Укажите корректную HTTPS-ссылку на доказательства');}
      }
    }
    if(action==='claim'||action==='open'){
      if(!numberId(input.id))throw new HttpError(400,'Выберите награду');
      data.id=input.id;
    }
    if(action==='open'){
      if(!uuid.test(input.request))throw new HttpError(400,'Неверный номер открытия');
      data.request=input.request;
    }
    if(action==='choose'){
      if(!uuid.test(input.id)||!['coins','xp'].includes(input.choice))throw new HttpError(400,'Выберите награду');
      Object.assign(data,{id:input.id,choice:input.choice});
    }
  }
  const result=await rpc('pd_battle_pass_write',{p_login:user.login,p_action:action,p_data:data},{errors});
  res.setHeader('Cache-Control','no-store, private');
  send(res,200,result);
  return true;
}
