import test from 'node:test';
import assert from 'node:assert/strict';
import sharp from 'sharp';
import {handleExamRequest,selectExamQuestions} from './exams-api.js';

class HttpError extends Error {
  constructor(status,message){super(message);this.status=status;}
}
const supabaseUrl='https://example.supabase.co';
const imageBase=supabaseUrl+'/storage/v1/object/public/pd-portal-pictures/';
const imageUrl=imageBase+'exam-questions/'+'a'.repeat(32)+'.webp';
const id='11111111-1111-4111-8111-111111111111';
const item=(id,chapter,rp_steps=[])=>({id,chapter,rp_steps,title:id,description:'Начальная ситуация',answer_mode:rp_steps.length?'text':'single',options:rp_steps.length?[]:[{id:'yes',text:'Да',correct:true}]});

test('each chapter uses its own quota and fixed questions follow bank order',()=>{
  const bank=[item('q1',1),item('q2',1),item('q3',1),item('q4',2,['Новое условие']),item('q5',2,['Второе условие']),item('q6',2)];
  const chosen=selectExamQuestions(bank,[{count:2},{count:1,rp:true,random:true}],HttpError);
  assert.deepEqual(chosen.slice(0,2).map(q=>q.id),['q1','q2']);
  assert.ok(['q4','q5'].includes(chosen[2].id));
  assert.throws(()=>selectExamQuestions(bank,[{count:4}],HttpError),{status:409});
});

test('RP stages lock answers and a pending exam is resolved only after manual marks',async()=>{
  const exam={slug:'attestation',active:true,pass_percent:80,chapters:[{count:1},{count:1,rp:true}]};
  const bank=[item('q1',1),item('q2',2,['Следующий этап','Последний этап'])];
  bank[1].image_url=imageUrl;
  let session,attempt;
  const supabase=async(method,path,body)=>{
    if(path.startsWith('pd_exams?'))return [exam];
    if(path.startsWith('pd_exam_questions?'))return bank;
    if(path.startsWith('pd_exam_sessions?')){
      if(method==='DELETE')return null;
      if(method==='POST'){session={...body,id,progress:{},version:0};return [{id}];}
      if(method==='PATCH'){Object.assign(session,body);return [{id}];}
      return [session];
    }
    if(path.startsWith('pd_exam_attempts?')){
      if(method==='GET')return attempt?.status==='pending_review'?[attempt]:[];
      if(method==='POST'){attempt={...body,id};return [attempt];}
      Object.assign(attempt,body);return [{id}];
    }
    throw Error(path);
  };
  const request=async(method,path,data,role='developer',login='qa_review')=>{
    let result;
    await handleExamRequest({req:{method,socket:{remoteAddress:'exam-test'}},res:{},url:new URL('https://example.test/api/exams'+path),
      supabase,identity:async()=>{
        if(!login)throw new HttpError(401,'Sign in required');
        return {login,role};
      },bodyJson:async()=>data,send:(_res,_code,body)=>{result=body;},HttpError});
    return result;
  };
  await assert.rejects(request('POST','/attestation/start',{nickname:'QA_Officer'},'officer',null),{status:401});
  const start=await request('POST','/attestation/start',{nickname:'QA_Officer',profile_login:'another_account'});
  assert.equal(session.profile_login,'qa_review');
  assert.equal(start.questions[1].rp_stage.prompt,'Начальная ситуация');
  assert.equal(start.questions[0].options[0].correct,undefined);
  assert.equal(start.questions[1].rp_steps,undefined);
  assert.equal(start.questions[0].image_url,null);
  assert.equal(start.questions[1].image_url,imageUrl);
  const step={session_id:id,question_id:'q2',answer:'Ответ на этапе'};
  await assert.rejects(request('POST','/attestation/step',{...step,index:0},'officer','another_account'),{status:403});
  await assert.rejects(request('POST','/attestation/step',{...step,index:1}),{status:409});
  const first=await request('POST','/attestation/step',{...step,index:0});
  assert.equal(first.stage.prompt,'Следующий этап');
  assert.deepEqual(await request('POST','/attestation/step',{...step,index:0}),first);
  await assert.rejects(request('POST','/attestation/step',{...step,index:0,answer:'Попытка правки'}),{status:409});
  await request('POST','/attestation/step',{...step,index:1});
  assert.equal((await request('POST','/attestation/step',{...step,index:2})).stage,null);
  const submission={session_id:id,answers:{q1:{choice_ids:['yes']},q2:{}}};
  await assert.rejects(request('POST','/attestation/submit',submission,'officer','another_account'),{status:403});
  const {result:submitted}=await request('POST','/attestation/submit',{...submission,profile_login:'another_account'});
  assert.equal(submitted.profile_login,'qa_review');
  assert.equal(attempt.profile_login,'qa_review');
  assert.equal(attempt.nickname,'QA_Officer');
  assert.equal(attempt.status,'pending_review');
  assert.equal(attempt.score,1);
  assert.equal(attempt.review[1].stages.length,3);
  assert.equal(attempt.review[1].image_url,imageUrl);
  const result='/admin/attempts/'+id;
  await assert.rejects(request('PATCH',result,{status:'passed',marks:{q2:true}},'leader'),{status:403});
  await assert.rejects(request('PATCH',result,{status:'passed',marks:{}}),{status:400});
  await request('PATCH',result,{status:'passed',marks:{q2:true}});
  assert.equal(attempt.status,'passed');
  assert.equal(attempt.score,2);
  assert.equal(attempt.reviewed_by,'qa_review');
  await assert.rejects(request('PATCH',result,{status:'failed',marks:{q2:false}}),{status:409});
});

test('question pictures are uploaded only by exam editors and are optional on save',async()=>{
  const png=await sharp({create:{width:32,height:20,channels:3,background:'#74b6ff'}}).png().toBuffer();
  const storageUploads=[],saved=[];
  const request=async(method,path,data,role='developer')=>{
    let result;
    await handleExamRequest({
      req:{method},res:{},url:new URL('https://example.test/api/exams/admin'+path),supabaseUrl,
      identity:async()=>({role,login:'editor'}),bodyJson:async()=>data,
      HttpError,send:(_res,_code,body)=>{result=body;},
      supabase:async(_method,_path,body)=>{saved.push(body);return [{id}];},
      storageUpload:async(path,bytes,type,bucket)=>{
        storageUploads.push({path,format:(await sharp(bytes).metadata()).format,type,bucket});
        return imageBase+path;
      }
    });
    return result;
  };
  const upload={base64:png.toString('base64')};
  for(const role of ['minister','admin']){
    await assert.rejects(request('POST','/question-image',upload,role),{status:403});
    await assert.rejects(request('POST','/questions',{title:'Вопрос'},role),{status:403});
  }
  await assert.rejects(request('POST','/question-image',{base64:'YQ=='}),{status:400});
  const result=await request('POST','/question-image',upload,'developer');
  assert.match(storageUploads[0].path,/^exam-questions\/[a-f0-9]{32}\.webp$/);
  assert.deepEqual(storageUploads,[{path:storageUploads[0].path,format:'webp',type:'image/webp',bucket:'pd-portal-pictures'}]);
  assert.equal(result.image_url,imageBase+storageUploads[0].path);
  const input={title:'Пример вопроса',exam_slug:'attestation',answer_mode:'text'};
  await request('POST','/questions',{...input,image_url:result.image_url});
  await request('PATCH','/questions/'+id,input);
  await request('PATCH','/questions/'+id,{...input,image_url:null});
  await assert.rejects(request('POST','/questions',{...input,image_url:'https://example.test/picture.png'}),{status:400});
  assert.equal(saved[0].image_url,result.image_url);
  assert.equal(Object.hasOwn(saved[1],'image_url'),false);
  assert.equal(saved[2].image_url,null);
});
