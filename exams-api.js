import {randomInt} from 'node:crypto';
import {uploadPortalImage} from './portal-image.js';
// Police Department electronic examinations API. Server-only module.
const SLUGS = new Set(['private', 'captain', 'attestation']);
const NICK_RE = /^[A-Za-z0-9_]{3,32}$/;
const ID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const MODE = new Set(['single', 'multiple', 'text']);
const EXAM_ROLES = new Set(['officer','swat_commander','fbi_hrt_director','senior','leader','minister','admin','developer']);
const MAX_OPTIONS = 12;
const ipAttempts = new Map();

function validateQuestion(input, HttpError, supabaseUrl) {
  const title = String(input.title || '').trim();
  const description = String(input.description || '').trim();
  const exam_slug = String(input.exam_slug || '').trim();
  const answer_mode = String(input.answer_mode || 'single');
  const allow_custom = Boolean(input.allow_custom);
  const question_order = Number(input.question_order || 0);
  const chapter=Number(input.chapter??1);
  const rp_steps=Array.isArray(input.rp_steps)?input.rp_steps.map(step=>String(step).trim()):[];
  const chapterCount=exam_slug==='captain'?3:5;
  const practical=exam_slug==='attestation'&&chapter===5;
  if(!Number.isInteger(chapter)||chapter<1||chapter>chapterCount||
    (practical?(answer_mode!=='text'||rp_steps.length<1||rp_steps.length>5||!rp_steps.every(step=>step&&step.length<=1000)):rp_steps.length>0))
    throw new HttpError(400,'Проверьте главу и условия RP: от 1 до 5 новых условий');
  const options = Array.isArray(input.options) ? input.options : [];
  const accepted_text = (Array.isArray(input.accepted_text) ? input.accepted_text : [])
    .map(x => String(x).trim()).filter(Boolean);
  if (!SLUGS.has(exam_slug) || title.length < 3 || title.length > 500 || description.length > 3000 ||
      !MODE.has(answer_mode) || !Number.isInteger(question_order) || question_order < 0 || question_order > 10000 ||
      accepted_text.length > 20 || accepted_text.some(x => x.length > 250)) {
    throw new HttpError(400, 'Неверные данные вопроса');
  }
  if (answer_mode === 'text' && (allow_custom || options.length)) {
    throw new HttpError(400, 'Для свободного ответа не нужны варианты выбора');
  }
  if (answer_mode !== 'text') {
    if (options.length < 2 || options.length > MAX_OPTIONS) throw new HttpError(400, 'Нужно от 2 до 12 вариантов ответа');
    const ids = new Set(); let correct = 0;
    for (const option of options) {
      if (!option || typeof option.id !== 'string' || !/^[a-zA-Z0-9_-]{1,40}$/.test(option.id) ||
          typeof option.text !== 'string' || !option.text.trim() || option.text.length > 400 || ids.has(option.id)) {
        throw new HttpError(400, 'Неверный или повторяющийся вариант ответа');
      }
      ids.add(option.id);
      if (option.correct === true) correct++;
    }
    if (!correct || (answer_mode === 'single' && correct !== 1)) {
      throw new HttpError(400, 'Отметь правильные варианты ответа');
    }
  }
  const image = {};
  if (Object.hasOwn(input,'image_url')) {
    const prefix = supabaseUrl + '/storage/v1/object/public/pd-portal-pictures/exam-questions/';
    const url = input.image_url;
    if (url !== null && (typeof url !== 'string' || !url.startsWith(prefix) ||
        !/^[a-f0-9]{32}\.webp$/.test(url.slice(prefix.length)))) {
      throw new HttpError(400,'Загрузите иллюстрацию с компьютера');
    }
    image.image_url = url;
  }
  return {
    ...image, exam_slug, title, description, answer_mode, allow_custom: answer_mode !== 'text' && allow_custom,
    question_order,chapter,rp_steps,
    options: answer_mode === 'text' ? [] : options.map(o => ({ id:o.id, text:o.text.trim(), correct:o.correct === true })),
    accepted_text: accepted_text.map(x => x.slice(0,250))
  };
}

function publicQuestion(q) {
  return { id:q.id, exam_slug:q.exam_slug, question_order:q.question_order, title:q.title,
    description:q.description, image_url:q.image_url??null, answer_mode:q.answer_mode, allow_custom:q.allow_custom,chapter:q.chapter,
    rp_stage:q.rp_steps?.length?{index:0,total:q.rp_steps.length+1,prompt:q.description||q.title}:null,
    options:(q.options || []).map(o => ({ id:o.id,text:o.text })) };
}

function throttle(req, HttpError) {
  // This is a small process-local safeguard; the network edge should enforce distributed limits.
  const ip = String(req.socket.remoteAddress || 'unknown').slice(0,80);
  const now=Date.now();
  if (ipAttempts.size > 5000) ipAttempts.clear();
  const entry = ipAttempts.get(ip) || { start:now, count:0 };
  if(now-entry.start>10*60*1000){entry.count=0;entry.start=now;}
  entry.count++;
  ipAttempts.set(ip,entry);
  if(entry.count>12) throw new HttpError(429,'Слишком много попыток. Повтори позже');
}

function reviewQuestion(q,a,stages){
 const chosen=Array.isArray(a?.choice_ids)?a.choice_ids:[];
 const free=typeof a?.free_text==='string'?a.free_text.trim():'';
 const accepted=Array.isArray(q.accepted_text)?q.accepted_text:[];
 const opts=Array.isArray(q.options)?q.options:[];
 const right=opts.filter(o=>o.correct===true).map(o=>o.id);
 let is_correct=false;
 if(stages||free)is_correct=null;
 else if(q.answer_mode==='text')is_correct=false;
 else is_correct=chosen.length===right.length&&chosen.every(id=>right.includes(id));
 return {question_id:q.id,title:q.title,description:q.description||'',image_url:q.image_url??null,answer_mode:q.answer_mode,
   options:opts.map(o=>({id:o.id,text:o.text,correct:o.correct===true})),
   accepted_text:accepted,selected_ids:chosen,free_text:free,is_correct,manual:is_correct===null,
   chapter:q.chapter,...(stages?{stages:stages.map((answer,i)=>({prompt:i===0?q.description||q.title:q.rp_steps[i-1],answer}))}:{})};
}
function grade(questions, answers, progress, HttpError) {
 let score=0;const review=[];
 if(!answers||typeof answers!=='object'||Array.isArray(answers))throw new HttpError(400,'Ответы отсутствуют');
 if(Object.keys(answers).length!==questions.length)throw new HttpError(400,'Ответь на все вопросы');
 const known=new Set(questions.map(q=>q.id));
 if(Object.keys(answers).some(k=>!known.has(k)))throw new HttpError(400,'Обнаружен неизвестный вопрос');
 for(const q of questions){
  if(q.rp_steps?.length){
   const stages=progress[q.id];
   if(!Array.isArray(stages)||stages.length!==q.rp_steps.length+1)throw new HttpError(400,'Заверши все этапы RP-ситуации');
   review.push(reviewQuestion(q,null,stages));
   continue;
  }
  const a=answers[q.id];
  if(!a||typeof a!=='object'||Array.isArray(a))throw new HttpError(400,'Не указан ответ на вопрос');
  const choice=Array.isArray(a.choice_ids)?a.choice_ids:[];
  const free=typeof a.free_text==='string'?a.free_text.trim():'';
  if(free.length>1000||choice.length>MAX_OPTIONS||new Set(choice).size!==choice.length)throw new HttpError(400,'Некорректный ответ');
  const ids=new Set((q.options||[]).map(o=>o.id));
  if(choice.some(id=>typeof id!=='string'||!ids.has(id)))throw new HttpError(400,'Выбран неизвестный вариант ответа');
  if(q.answer_mode==='text'){
   if(choice.length||!free)throw new HttpError(400,'Введи свободный ответ');
  }else if(free){
   if(!q.allow_custom||choice.length)throw new HttpError(400,'Свой ответ недоступен для этого вопроса');
  }else if(!choice.length||(q.answer_mode==='single'&&choice.length!==1)){
   throw new HttpError(400,'Выбери вариант ответа');
  }
  const info=reviewQuestion(q,a);if(info.is_correct)score++;review.push(info);
 }
 return {score,review};
}

export function selectExamQuestions(bank,chapters,HttpError) {
  return chapters.flatMap((rule,index)=>{
    const pool=bank.filter(q=>q.chapter===index+1&&Boolean(q.rp_steps?.length)===Boolean(rule.rp));
    if(pool.length<rule.count)throw new HttpError(409,`Глава ${index+1} ещё не заполнена: ${pool.length} из ${rule.count}`);
    if(rule.random){
      for(let i=0;i<rule.count;i++){
        const j=randomInt(i,pool.length);
        [pool[i],pool[j]]=[pool[j],pool[i]];
      }
    }
    return pool.slice(0,rule.count);
  });
}

export async function handleExamRequest({req,res,url,supabase,identity,bodyJson,send,HttpError,storageUpload,supabaseUrl}) {
  const path=url.pathname;
  if(path!=='/api/exams'&&!path.startsWith('/api/exams/')) return false;
  let examinee;
  if(!path.startsWith('/api/exams/admin/')) {
    examinee=await identity(req);
    if(![examinee.role,...(examinee.roles ?? []).map(entry=>entry.role)].some(role=>EXAM_ROLES.has(role)))
      throw new HttpError(403,'У вас нет прав для просмотра');
  }
  const fields='id,exam_slug,question_order,title,description,image_url,answer_mode,allow_custom,options,accepted_text,chapter,rp_steps,created_at,updated_at';
  const resultFields='id,exam_slug,nickname,profile_login,score,total,pass_percent,status,submitted_at';
  const admin=async()=>{const u=await identity(req);if(!['admin','developer'].includes(u.role))throw new HttpError(403,'Доступно только администратору или разработчику');return u;};
  const questionEditor=async()=>{
    const user=await identity(req);
    if(user.role!=='developer')throw new HttpError(403,'Настройка вопросов доступна только разработчику');
    return user;
  };
  const known=slug=>{if(!SLUGS.has(slug))throw new HttpError(404,'Экзамен не найден');return slug;};
  const getExam=async slug=>{const a=await supabase('GET',`pd_exams?${new URLSearchParams({slug:`eq.${known(slug)}`,select:'slug,title,description,pass_percent,active,chapters',limit:'1'})}`);if(!a?.length)throw new HttpError(404,'Экзамен не найден');return a[0];};
  const getQuestions=slug=>supabase('GET',`pd_exam_questions?${new URLSearchParams({exam_slug:`eq.${known(slug)}`,select:fields,order:'chapter.asc,question_order.asc,created_at.asc,id.asc',limit:'1000'})}`);
  const examMatch=/^\/api\/exams\/(private|captain|attestation)$/.exec(path);
  const startMatch=/^\/api\/exams\/(private|captain|attestation)\/start$/.exec(path);
  const stepMatch=/^\/api\/exams\/(private|captain|attestation)\/step$/.exec(path);
  const submitMatch=/^\/api\/exams\/(private|captain|attestation)\/submit$/.exec(path);
  const manageMatch=/^\/api\/exams\/admin\/(private|captain|attestation)$/.exec(path);
  const questionMatch=/^\/api\/exams\/admin\/questions\/([0-9a-f-]+)$/i.exec(path);

  if(req.method==='POST'&&path==='/api/exams/admin/question-image'){
    await questionEditor();
    const {url:image_url}=await uploadPortalImage({
      bodyJson,req,HttpError,storageUpload,folder:'exam-questions',size:{width:1600,height:1600}
    });
    send(res,201,{ok:true,image_url});return true;
  }
  if(req.method==='GET'&&path==='/api/exams'){
    const [exams,questions]=await Promise.all([
      supabase('GET','pd_exams?select=slug,title,description,pass_percent,active&order=created_at.asc'),
      supabase('GET','pd_exam_questions?select=id,exam_slug&limit=500')]);
    send(res,200,{ok:true,exams:exams.filter(x=>x.active).map(x=>({...x,question_count:questions.filter(q=>q.exam_slug===x.slug).length}))});return true;
  }
  const sessionById=async (id,slug)=>{
    if(!ID_RE.test(id||''))throw new HttpError(400,'Начни экзамен заново');
    const filters=new URLSearchParams({id:'eq.'+id,exam_slug:'eq.'+slug,expires_at:'gt.'+new Date().toISOString(),limit:'1'});
    const [session]=await supabase('GET','pd_exam_sessions?'+filters);
    if(!session)throw new HttpError(404,'Попытка истекла. Начни экзамен заново');
    if(!session.profile_login)throw new HttpError(409,'Начни экзамен заново, чтобы привязать его к профилю');
    if(session.profile_login!==examinee.login)throw new HttpError(403,'Эта попытка привязана к другому профилю');
    return session;
  };
  if(req.method==='GET'&&examMatch){
    const exam=await getExam(examMatch[1]);if(!exam.active)throw new HttpError(404,'Экзамен недоступен');
    send(res,200,{ok:true,exam});return true;
  }
  if(req.method==='POST'&&startMatch){
    throttle(req,HttpError);
    const input=await bodyJson(req,1024),nickname=String(input.nickname||'').trim();
    if(!NICK_RE.test(nickname))throw new HttpError(400,'Укажи игровой ник (3–32 символа)');
    const exam=await getExam(startMatch[1]);if(!exam.active)throw new HttpError(404,'Экзамен недоступен');
    const bank=await getQuestions(exam.slug);
    const questions=selectExamQuestions(bank,exam.chapters,HttpError);
    const now=new Date().toISOString();
    await supabase('DELETE','pd_exam_sessions?'+new URLSearchParams({expires_at:'lt.'+now}));
    const [session]=await supabase('POST','pd_exam_sessions?select=id',{
      exam_slug:exam.slug,nickname,profile_login:examinee.login,questions,pass_percent:exam.pass_percent
    },{prefer:'return=representation'});
    if(!session)throw new HttpError(502,'Не удалось начать экзамен');
    send(res,201,{ok:true,session_id:session.id,exam,questions:questions.map(publicQuestion)});return true;
  }
  if(req.method==='POST'&&stepMatch){
    const input=await bodyJson(req,8000),session=await sessionById(input.session_id,stepMatch[1]);
    const question=session.questions.find(q=>q.id===input.question_id);
    const steps=question?.rp_steps, previous=session.progress[input.question_id]||[];
    const answer=typeof input.answer==='string'?input.answer.trim():'';
    if(!steps?.length||!Number.isInteger(input.index)||!answer||answer.length>1000)
      throw new HttpError(400,'Заполни ответ на этот этап');
    const stageAfter=index=>index>=steps.length?null:{index:index+1,total:steps.length+1,prompt:steps[index]};
    if(input.index===previous.length-1&&previous.at(-1)===answer){
      send(res,200,{ok:true,stage:stageAfter(input.index)});return true;
    }
    if(input.index!==previous.length||input.index>steps.length)
      throw new HttpError(409,'Этот этап уже закрыт или ещё недоступен');
    const progress={...session.progress,[question.id]:[...previous,answer]};
    const filters=new URLSearchParams({id:'eq.'+session.id,version:'eq.'+session.version,select:'id'});
    const changed=await supabase('PATCH','pd_exam_sessions?'+filters,{progress,version:session.version+1},{prefer:'return=representation'});
    if(!changed.length)throw new HttpError(409,'Ответ уже изменился. Повтори действие');
    send(res,200,{ok:true,stage:stageAfter(input.index)});return true;
  }
  if(req.method==='POST'&&submitMatch){
    throttle(req,HttpError);
    const slug=known(submitMatch[1]),input=await bodyJson(req,180000);
    const session=await sessionById(input.session_id,slug);
    const {nickname,profile_login,questions,pass_percent}=session;
    const {score,review}=grade(questions,input.answers,session.progress,HttpError), total=questions.length;
    const status=review.some(row=>row.manual)?'pending_review':score/total*100>=pass_percent?'passed':'failed';
    const out=await supabase('POST','pd_exam_attempts?select='+resultFields,{
      exam_slug:slug,nickname,profile_login,answers:input.answers,review,score,total,pass_percent,status,session_id:session.id
    },{prefer:'return=representation',conflictMessage:'Эта попытка уже отправлена'});
    if(!out?.[0])throw new HttpError(502,'Не удалось сохранить результат');
    send(res,201,{ok:true,result:out[0]});return true;
  }
  // Never expose raw answers, correctness or review snapshots to the public API.
  if(req.method==='GET'&&path==='/api/exams/admin/attempts'){
    await admin();
    const limit=Number(url.searchParams.get('limit')||'20');
    const offset=Number(url.searchParams.get('offset')||'0');
    if(!Number.isInteger(limit)||limit<1||limit>50||!Number.isInteger(offset)||offset<0||offset>100000)throw new HttpError(400,'Некорректная страница');
    const slug=url.searchParams.get('exam_slug')||'';
    const status=url.searchParams.get('status')||'';
    if(slug&&!SLUGS.has(slug))throw new HttpError(400,'Неизвестный экзамен');
    if(status&&!['passed','failed','pending_review'].includes(status))throw new HttpError(400,'Неизвестный статус');
    const q=new URLSearchParams({select:resultFields,order:'submitted_at.desc,id.desc',limit:String(limit+1),offset:String(offset)});
    if(slug)q.set('exam_slug',`eq.${slug}`);
    if(status)q.set('status',`eq.${status}`);
    const rows=await supabase('GET',`pd_exam_attempts?${q}`);
    send(res,200,{ok:true,items:rows.slice(0,limit),has_more:rows.length>limit,next_offset:rows.length>limit?offset+limit:null});return true;
  }
  const detailMatch=/^\/api\/exams\/admin\/attempts\/([0-9a-f-]+)$/i.exec(path);
  if(req.method==='PATCH'&&detailMatch){
    const actor=await admin(),id=detailMatch[1],input=await bodyJson(req,16000);
    if(!ID_RE.test(id)||!['passed','failed'].includes(input.status))throw new HttpError(400,'Выбери решение по экзамену');
    const filters=new URLSearchParams({id:'eq.'+id,status:'eq.pending_review',select:'id,review',limit:'1'});
    const [attempt]=await supabase('GET','pd_exam_attempts?'+filters);
    if(!attempt)throw new HttpError(409,'Эта сдача уже проверена или отсутствует');
    const manual=attempt.review.filter(q=>q.manual);
    const marks=input.marks;
    if(!manual.length||!marks||typeof marks!=='object'||Array.isArray(marks)||
      Object.keys(marks).length!==manual.length||manual.some(q=>typeof marks[q.question_id]!=='boolean'))
      throw new HttpError(400,'Отметь каждый текстовый ответ как верный или неверный');
    const review=attempt.review.map(q=>q.manual?{...q,is_correct:marks[q.question_id]}:q);
    filters.delete('limit');
    filters.set('select','id');
    const rows=await supabase('PATCH','pd_exam_attempts?'+filters,{
      review,score:review.filter(q=>q.is_correct===true).length,status:input.status,
      reviewed_by:actor.login,reviewed_at:new Date().toISOString()
    },{prefer:'return=representation'});
    if(!rows.length)throw new HttpError(409,'Эта сдача уже проверена');
    send(res,200,{ok:true});return true;
  }
  if(req.method==='GET'&&detailMatch){
    await admin();const id=detailMatch[1];
    if(!ID_RE.test(id))throw new HttpError(400,'Неверный ID сдачи');
    const q=new URLSearchParams({id:`eq.${id}`,select:resultFields+',answers,review',limit:'1'});
    const found=await supabase('GET',`pd_exam_attempts?${q}`);
    if(!found.length)throw new HttpError(404,'Результат не найден');
    const attempt=found[0];
    const snapshot_available=Array.isArray(attempt.review)&&attempt.review.length>0;
    let review=attempt.review||[];
    if(!snapshot_available){
      const current=await getQuestions(attempt.exam_slug);
      review=current.filter(q=>attempt.answers&&Object.hasOwn(attempt.answers,q.id)).map(q=>reviewQuestion(q,attempt.answers[q.id]));
    }
    const {answers:privateAnswers,review:privateReview,...publicAttempt}=attempt;
    send(res,200,{ok:true,attempt:publicAttempt,review,snapshot_available});return true;
  }
  if(req.method==='GET'&&manageMatch){
    await questionEditor();const exam=await getExam(manageMatch[1]);const questions=await getQuestions(exam.slug);
    send(res,200,{ok:true,exam,questions});return true;
  }
  if(req.method==='PATCH'&&manageMatch){
    await questionEditor(); const slug=known(manageMatch[1]); const input=await bodyJson(req,5000);
    const patch={updated_at:new Date().toISOString()};
    if(Object.hasOwn(input,'title')){const v=String(input.title||'').trim();if(v.length<3||v.length>160)throw new HttpError(400,'Название должно содержать 3–160 символов');patch.title=v;}
    if(Object.hasOwn(input,'description')){const v=String(input.description||'').trim();if(v.length>2000)throw new HttpError(400,'Описание слишком длинное');patch.description=v;}
    if(Object.hasOwn(input,'pass_percent')){const v=Number(input.pass_percent);if(!Number.isInteger(v)||v<1||v>100)throw new HttpError(400,'Процент сдачи должен быть от 1 до 100');patch.pass_percent=v;}
    if(Object.hasOwn(input,'active'))patch.active=input.active===true;
    await supabase('PATCH',`pd_exams?slug=eq.${slug}`,patch);
    send(res,200,{ok:true});return true;
  }
  if(req.method==='POST'&&path==='/api/exams/admin/questions'){
    const u=await questionEditor();const input=await bodyJson(req,30000);
    const question={...validateQuestion(input,HttpError,supabaseUrl),created_by:u.login,updated_by:u.login};
    const out=await supabase('POST','pd_exam_questions?select=id',question,{prefer:'return=representation'});
    if(!out?.[0])throw new HttpError(502,'Вопрос не создан');
    send(res,201,{ok:true,id:out[0].id});return true;
  }
  if(questionMatch){
    const id=questionMatch[1];if(!ID_RE.test(id))throw new HttpError(400,'Неверный ID вопроса');
    const u=await questionEditor();
    if(req.method==='PATCH'){
      const input=await bodyJson(req,30000);
      const question={...validateQuestion(input,HttpError,supabaseUrl),updated_by:u.login,updated_at:new Date().toISOString()};
      const out=await supabase('PATCH',`pd_exam_questions?${new URLSearchParams({id:`eq.${id}`,select:'id'})}`,question,{prefer:'return=representation'});
      if(!out?.[0])throw new HttpError(404,'Вопрос не найден');
      send(res,200,{ok:true});return true;
    }
    if(req.method==='DELETE'){
      const result=await supabase('DELETE',`pd_exam_questions?${new URLSearchParams({id:`eq.${id}`,select:'id'})}`,undefined,{prefer:'return=representation'});
      if(!result?.[0])throw new HttpError(404,'Вопрос не найден');
      send(res,200,{ok:true});return true;
    }
  }
  throw new HttpError(404,'Маршрут экзаменов не найден');
}
