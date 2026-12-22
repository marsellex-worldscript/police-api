import { scanForum } from './forum.mjs';

const api= Deno.env.get('SUPABASE_URL');
const role= Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');

async function rpc(name,args={}) {
  const response=await fetch(api+'/rest/v1/rpc/'+name,{
    method:'POST',signal:AbortSignal.timeout(12_000),
    headers:{apikey:role,Authorization:'Bearer '+role,'Content-Type':'application/json'},
    body:JSON.stringify(args)
  });
  if (!response.ok) {
    const error=await response.json().catch(()=>null);
    throw Error(name+' '+response.status+' '+(error?.code||''));
  }
  const content=await response.text();
  return content ? JSON.parse(content) : null;
}

async function deliverVk() {
  const {token,jobs}=await rpc('pd_complaint_vk_claim');
  for (const job of jobs) {
    try {
      const response=await fetch('https://api.vk.com/method/messages.send',{
        method:'POST',redirect:'error',signal:AbortSignal.timeout(4000),
        body:new URLSearchParams({v:'5.199',access_token:token,user_id:String(job.vk_id),
          random_id:String(job.id),message:job.message})
      });
      const data=await response.json();
      const entry=Array.isArray(data.response) && data.response.find(row=>String(row.peer_id)===String(job.vk_id));
      if (response.ok && ((Number.isInteger(data.response) && data.response>0) ||
        (entry && !entry.error && (entry.message_id>0 || entry.conversation_message_id>0)))) {
        await rpc('pd_complaint_vk_done',{p_id:job.id,p_attempt:job.attempts});
      }
    } catch { /* Retry an unconfirmed delivery using the same VK random_id. */ }
    if (jobs.length>1) await new Promise(resolve=>setTimeout(resolve,350));
  }
  return jobs.length;
}

Deno.serve(async request=>{
  const key=request.headers.get('x-complaint-poll-key');
  if (request.method!=='POST' || !key || !/^[a-f0-9]{64}$/.test(key)) return new Response(null,{status:401});
  try {
    const bounds=await rpc('pd_complaint_poll_begin',{p_key:key});
    if (!bounds?.from) return new Response(null,{status:401});
    let result;
    try {
      const from=Date.parse(bounds.from);
      const until=Date.parse(bounds.until);
      const rows=await scanForum(from,until);
      result=await rpc('pd_complaint_poll_finish',{p_from:bounds.from,p_until:bounds.until,p_topics:rows});
    } catch (error) {
      console.error('Complaint poll failed:',error.message);
      await deliverVk().catch(()=>null);
      return Response.json({ok:false,reason:'poll_failed'},{status:503});
    }
    return Response.json({ok:true,...result,vk_jobs:await deliverVk().catch(()=>null)});
  } catch (error) {
    console.error('Complaint worker failed:',error.message);
    return Response.json({ok:false},{status:503});
  }
});
