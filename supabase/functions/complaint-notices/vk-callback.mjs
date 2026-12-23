const profile = 'https://police-department.ru/profile.html#settings-complaints';
const warning = '🔔 Оставь сообщения от группы разрешёнными. Если запретить их, уведомления о жалобах перестанут приходить.';

export function vkReply(reply) {
  switch (reply.kind) {
    case 'instructions':
      return '🔔 Уведомления о жалобах\n\n'
        + '1. Открой профиль на сайте → Настройки → Жалобы.\n'
        + '2. Нажми «Сгенерировать код для группы».\n'
        + '3. Скопируй код и отправь его сюда целиком. Код действует 1 минуту.\n\n'
        + profile;
    case 'linked':
      return '✅ Уведомления о жалобах подключены\n\n'
        + 'Подтвердил твой логин: '+reply.login+'\n'
        + 'Привязал игровой ник: '+reply.nickname+'\n\n'
        + 'Я напишу, если на тебя появится новая жалоба в разделе «Жалобы на игроков в гос. фракциях».\n\n'
        + warning;
    case 'already_linked':
      return 'Этот аккаунт VK уже подключён к другому профилю. Отключи уведомления в том профиле и попробуй снова.';
    default:
      return 'Код уже использован, истёк или введён с ошибкой. Сгенерируй новый код в профиле и отправь его сюда в течение минуты.\n\n'+profile;
  }
}

export async function sendVk({token,recipient,randomId,message},fetchImpl=fetch) {
  const response=await fetchImpl('https://api.vk.com/method/messages.send',{
    method:'POST',redirect:'error',signal:AbortSignal.timeout(4000),
    body:new URLSearchParams({v:'5.199',access_token:token,user_id:String(recipient),
      random_id:String(randomId),message})
  });
  const data=await response.json();
  const entry=Array.isArray(data.response) && data.response.find(row=>String(row.peer_id)===String(recipient));
  if (response.ok && ((Number.isInteger(data.response) && data.response>0) ||
    (entry && !entry.error && (entry.message_id>0 || entry.conversation_message_id>0)))) return 'sent';
  const error=data.error?.error_code ?? entry?.error?.error_code;
  return [900,901,902,917].includes(error) ? 'blocked' : 'retry';
}

export async function handleVk(request,rpc,send=sendVk) {
  if (request.method!=='POST') return new Response(null,{status:405});
  const reader=request.body?.getReader();
  if (!reader) return new Response(null,{status:400});
  let bytes=0;
  const chunks=[];
  while (true) {
    const {value,done}=await reader.read();
    if (done) break;
    bytes+=value.length;
    if (bytes>80_000) {
      await reader.cancel();
      return new Response(null,{status:413});
    }
    chunks.push(value);
  }
  const payload=await new Blob(chunks).text().then(JSON.parse).catch(()=>null);
  if (!payload || !Number.isSafeInteger(payload.group_id) || !/^[a-f0-9]{48}$/.test(payload.secret||'')) {
    return new Response(null,{status:403});
  }
  const message=payload.object?.message;
  const recipient=message && !message.out && Number.isSafeInteger(message.from_id) && message.from_id>0 &&
    message.from_id===message.peer_id ? message.from_id : null;
  const text=recipient && typeof message.text==='string' && message.text.length<=60 ? message.text.trim() : '';
  const eventKey=recipient && (Number.isSafeInteger(message.conversation_message_id) && message.conversation_message_id>0
    ? recipient+':'+message.conversation_message_id : payload.event_id);
  const data=await rpc('pd_complaint_vk_event',{p_group:payload.group_id,p_secret:payload.secret,
    p_type:typeof payload.type==='string'?payload.type.slice(0,40):'',
    p_event_key:typeof eventKey==='string'?eventKey:null,p_recipient:recipient,p_text:text});
  if (!data) return new Response(null,{status:403});
  if (data.confirmation) return new Response(data.confirmation);
  if (data.reply && await send({token:data.token,recipient,randomId:data.random_id,message:vkReply(data.reply)})==='retry') {
    return new Response(null,{status:503});
  }
  return new Response('ok');
}
