import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import {randomBytes} from 'node:crypto';
import sharp from 'sharp';
import { createApp } from './server.js';

const TOKEN = 'a'.repeat(64);
const UID = '31bf20da-3c21-401f-a229-12d6cf7a9d33';
function fakeDatabase({role = 'senior', move, saveChief, saveHandbook, saveBinderGuide, saveLeadership, saveBinder, binderRow, uploadImage, saveNews, saveNewsAsset, savePersonnel, siteVersion, profileRequest, saveAvatar, lockedSlots, saveActivity, changeRole} = {}) {
  const records = [];
  const request = async (url, options) => {
    const u = new URL(url);
    if (u.pathname.startsWith('/storage/v1/object/') && uploadImage) return uploadImage(u, options);
    const path = u.pathname.replace('/rest/v1/', '');
    const body = options.body ? JSON.parse(options.body) : null;
    let code = 200, response;
    if (path === 'rpc/pd_portal_login') response = {ok:true,session_token:TOKEN,expires_at:new Date(Date.now()+259200000).toISOString()};
    else if (path === 'rpc/ws_admin_access_state') response = { ok: 1, login: 'tester', nickname: 'Tester', department: 'LSPD' };
    else if (path === 'rpc/ws_profile_logout') response = { ok: 1 };
    else if (path === 'rpc/pd_site_session_check') response = {login:'tester'};
    else if (path === 'pd_ws_roles') response = [{ role, department: 'LSPD' }];
    else if (path === 'rpc/pd_ws_change_role' && changeRole) response = changeRole(body);
    else if (path === 'rpc/pd_minister_locked_slots' && lockedSlots) response = lockedSlots(body);
    else if (path === 'pd_portal_chiefs' && saveActivity && options.method === 'GET') response = [{account_number:'522501'}];
    else if (path === 'pd_chief_ao_daily' && saveActivity) response = saveActivity(body);
    else if ((path === 'rpc/pd_self_reset_password' || path === 'pd_portal_user_links' ||
              path === 'pd_profile_visits' || path === 'pd_profile_range_rounds' || path === 'pd_range_prizes') && profileRequest)
      response = profileRequest(path,body);
    else if (path === 'rpc/pd_move_leadership_slot' && move) response = move(body);
    else if (path === 'rpc/pd_save_leadership_chief' && saveChief) response = saveChief(body);
    else if (path === 'rpc/pd_save_binder_guide' && saveBinderGuide) response = saveBinderGuide(body);
    else if (path === 'pd_handbook_sections' && options.method === 'PATCH' && saveHandbook) response = saveHandbook(u,body,options.headers);
    else if (path === 'pd_portal_leadership' && options.method === 'PATCH' && saveLeadership) response = saveLeadership(u,body);
    else if (path === 'pd_portal_admin_events' && options.method === 'POST' && saveLeadership) response = null;
    else if (path === 'pd_homepage_binder' && options.method === 'GET' && binderRow) response = [binderRow];
    else if (path === 'pd_homepage_binder' && options.method === 'PATCH' && saveBinder) response = saveBinder(u,body,options.headers);
    else if (path === 'pd_news_editor_assets' && saveNewsAsset) response = saveNewsAsset(u, options, body);
    else if (path === 'pd_site_versions' && siteVersion) response = siteVersion(u,options.method,body);
    else if (path === 'pd_personnel_files' && savePersonnel) response = savePersonnel(u, options, body);
    else if (path === 'pd_news_posts' && saveNews) response = saveNews(u, options, body);
    else if (path === 'ws_profiles') response = options.method === 'PATCH' && saveAvatar ? saveAvatar(u,body) : [];
    else if (path === 'pd_access') response = [{ department: 'LSPD', role: 'editor' }];
    else if (path === 'pd_punishments' && options.method === 'POST') {
      const item = { ...body, id: UID, version: 1 };
      assert.equal(item.created_role,role);
      records.push(item);
      const {created_role, ...published} = item;
      response = [published];
    } else if (path === 'rpc/pd_punishment_update') {
      const item = records.find(x => x.id === body.p_id);
      assert.equal(body.p_actor,'tester');
      if (!item || item.status !== 'active' || item.version !== body.p_version) {
        code=409; response={code:'PT409'};
      } else {
        Object.assign(item, body.p_patch, { version: item.version + 1 });
        response={...item};
      }
    } else if (path === 'pd_punishments') {
      const id = u.searchParams.get('id')?.slice(3);
      const dep = u.searchParams.get('department')?.slice(3);
      response = records.filter(x => (!id || x.id === id) && (!dep || x.department === dep));
    } else { code=404; response = { message: 'not found' }; }
    return { ok: code < 400, status: code, text: async () => JSON.stringify(response), json: async () => response };
  };
  return request;
}
async function withApp(fn, overrides = {}, database = fakeDatabase()) {
  const app = createApp({
    env: { SUPABASE_URL: 'https://example.supabase.co', SUPABASE_SECRET_KEY: 'sb_secret_very_long_TEST_KEY', ALLOWED_ORIGINS: 'https://marsellex.ru', ...overrides },
    fetchImpl: database
  });
  const server = http.createServer(app);
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const base = `http://127.0.0.1:${server.address().port}`;
  try { await fn(base); } finally { await new Promise(resolve => server.close(resolve)); }
}
async function api(base,path,method='GET',data,token) {
  const r = await fetch(base+path, { method, headers: { Origin: 'https://marsellex.ru', ...(data ? {'Content-Type':'application/json'} : {}), ...(token ? { Authorization: `Bearer ${token}` } : {}) }, ...(data ? {body: JSON.stringify(data)} : {}) });
  return [r.status,await r.json()];
}
test('health route, including querystring',async()=>withApp(async base=>{
  const [status,data] = await api(base,'/health?utm_source=example');
  assert.equal(status,200);assert.equal(data.ok,true);
}));
test('protected writes require a World Script session',async()=>withApp(async base=>{
  const [status] = await api(base,'/api/punishments','POST',{ department:'LSPD' });
  assert.equal(status,401);
}));
test('login, permission checks, create, list, pay, conflict',async()=>withApp(async base=>{
  const [loginStatus,login] = await api(base,'/api/auth/login','POST',{login:'tester',password:'abc'});
  assert.equal(loginStatus,200);assert.equal(login.session_token,TOKEN);
  const [meStatus,me]=await api(base,'/api/auth/me','GET',undefined,TOKEN);
  assert.equal(meStatus,200);assert.deepEqual(me.user.editable_departments,['LSPD']);
  const record={ department:'LSPD',nickname:'Player_Name',account_number:'1234',punishment_type:'Выговор',article:'УК 1.1',reason:'Тест',issued_by:'Admin_Name' };
  const [forbidden]=await api(base,'/api/punishments','POST',{...record,department:'LVPD'},TOKEN);
  assert.equal(forbidden,403);
  const [createStatus,created]=await api(base,'/api/punishments','POST',record,TOKEN);
  assert.equal(createStatus,201);assert.equal(created.item.version,1);assert.ok(!('created_role' in created.item));
  const [readStatus,listed]=await api(base,'/api/punishments?department=LSPD');
  assert.equal(readStatus,200);assert.equal(listed.count,1);
  const [paidStatus,paid]=await api(base,`/api/punishments/${UID}`,'PATCH',{action:'pay',expected_version:1},TOKEN);
  assert.equal(paidStatus,200);assert.equal(paid.item.status,'paid');
  const [conflict]=await api(base,`/api/punishments/${UID}`,'PATCH',{action:'pay',expected_version:1},TOKEN);
  assert.equal(conflict,409);
}));
test('reject cross-site writes',async()=>withApp(async base=>{
  const r = await fetch(base+'/api/auth/login',{method:'POST',headers:{Origin:'https://attacker.example','Content-Type':'application/json'},body:JSON.stringify({login:'x',password:'y'})});
  assert.equal(r.status,403);
}));


test('leadership order writes validate privilege, version and the session actor', async () => {
  const route = '/api/portal/admin/leadership/order';
  const move = {slot:'swat_commander', neighbor:'swat_deputy', version:1, actor:'untrusted'};
  await withApp(async base => {
    assert.equal((await api(base,route,'POST',move))[0],401);
    assert.equal((await api(base,route,'POST',move,TOKEN))[0],403);
  });

  const calls = [];
  const database = fakeDatabase({role:'admin', move: args => {
    calls.push(args);
    return calls.length === 1 ? {ok:true,slots:['swat_deputy','swat_commander'],version:2} :
      {ok:false,conflict:true,slots:['swat_deputy','swat_commander'],version:2};
  }});
  await withApp(async base => {
    assert.equal((await api(base,route,'POST',{...move,version:0},TOKEN))[0],400);
    assert.equal(calls.length,0);
    const [status, data] = await api(base,route,'POST',move,TOKEN);
    assert.equal(status,200);
    assert.equal(data.version,2);
    assert.deepEqual(calls[0],{p_slot:move.slot,p_neighbor:move.neighbor,p_version:1,p_actor:'tester'});
    const [stale, conflict] = await api(base,route,'POST',move,TOKEN);
    assert.equal(stale,409);
    assert.deepEqual(conflict.slots,data.slots);
  },{},database);
});


test('chief leadership writes persist identity and appointment together with the session actor', async () => {
  const route = '/api/portal/admin/leadership/leader_sfpd';
  const body = {nickname:'Officer_Test',avatar_url:'',vk_url:'',forum_url:'',gender:'male',
    account_number:'99881',appointed_on:'2026-10-21',actor:'ignored'};
  await withApp(async base => {
    assert.equal((await api(base,route,'PUT',body))[0],401);
    assert.equal((await api(base,route,'PUT',body,TOKEN))[0],403);
  });
  const calls = [];
  const database = fakeDatabase({role:'admin',saveChief:args=>{
    calls.push(args);
    return {ok:true,item:{slot:args.p_slot},chief:{appointed_on:args.p_appointed_on}};
  }});
  await withApp(async base => {
    assert.equal((await api(base,route,'PUT',{...body,appointed_on:'2026-02-30'},TOKEN))[0],400);
    assert.equal((await api(base,route,'PUT',{...body,account_number:'invalid'},TOKEN))[0],400);
    assert.equal((await api(base,'/api/portal/admin/leadership/minister','PUT',body,TOKEN))[0],400);
    assert.equal(calls.length,0);
    const [status,result] = await api(base,route,'PUT',body,TOKEN);
    assert.equal(status,200);
    assert.equal(result.chief.appointed_on,body.appointed_on);
    assert.deepEqual(calls[0],{p_slot:'leader_sfpd',p_nickname:body.nickname,p_avatar_url:'',p_vk_url:'',
      p_forum_url:'',p_gender:'male',p_account_number:'99881',p_appointed_on:'2026-10-21',p_actor:'tester'});
    assert.equal((await api(base,route,'PUT',{...body,appointed_on:null},TOKEN))[0],200);
    assert.equal(calls.at(-1).p_appointed_on,null);
  },{},database);
});

test('handbook writes require an administrator and sanitize formatting before versioned publication', async () => {
  const route = '/api/portal/admin/handbook/upd';
  const body = {title:'УПД',version:1,body_html:
    '<details open><summary>Скрытый текст</summary><h3>Глава</h3>' +
    '<p onclick="alert(1)" style="text-align:center;position:fixed">' +
    '<span class="handbook-tab">\t</span><strong>Пункт</strong><a href="#ak">АК</a>' +
    '<a href="javascript:alert(1)">Ссылка</a><img src="https://example.org/logo.png" onerror="alert(1)">' +
    '</p><iframe src="https://example.org/embed/1"></iframe>' +
    '<iframe src="https://www.youtube.com/embed/1"></iframe><script>alert(1)</script></details>'};
  await withApp(async base => {
    assert.equal((await api(base,route,'PUT',body))[0],401);
    assert.equal((await api(base,route,'PUT',body,TOKEN))[0],403);
  });
  let version = 1;
  const database = fakeDatabase({role:'admin',saveHandbook:(url,update,headers) => {
    assert.equal(url.searchParams.get('slug'),'eq.upd');
    assert.equal(headers.Prefer,'return=representation');
    if (url.searchParams.get('version') !== 'eq.' + version) return [];
    version++;
    return [{slug:'upd',...update}];
  }});
  await withApp(async base => {
    assert.equal((await api(base,route,'PUT',{...body,version:0},TOKEN))[0],400);
    assert.equal((await api(base,route,'PUT',{...body,is_important:'true'},TOKEN))[0],400);
    assert.equal((await api(base,route,'PUT',{...body,body_html:'<script>1</script>'},TOKEN))[0],400);
    const [status,data] = await api(base,route,'PUT',body,TOKEN);
    assert.equal(status,200);
    assert.equal(data.section.version,2);
    assert.equal(Object.hasOwn(data.section,'is_important'),false);
    const sanitized = data.section.body_html;
    assert.match(sanitized,/<details><summary>Скрытый текст<\/summary><h3>Глава<\/h3>/);
    assert.match(sanitized,/<p style="text-align:center"><span class="handbook-tab">\t<\/span><strong>Пункт<\/strong><a href="#ak"/);
    assert.match(sanitized,/<iframe src="https:\/\/www\.youtube\.com\/embed\/1"/);
    assert.doesNotMatch(sanitized,/position:fixed|onerror|onclick|javascript:|<script|example\.org\/embed/);
    assert.equal((await api(base,route,'PUT',body,TOKEN))[0],409);
    const [pinStatus,pinned] = await api(base,route,'PUT',{...body,version:2,is_important:true},TOKEN);
    assert.equal(pinStatus,200);
    assert.equal(pinned.section.is_important,true);
    const [unpinStatus,unpinned] = await api(base,route,'PUT',{...body,version:3,is_important:false},TOKEN);
    assert.equal(unpinStatus,200);
    assert.equal(unpinned.section.is_important,false);
  },{},database);
});


test('both special unit directors can be edited by administrators', async () => {
  const fields = {nickname:'Director_Test',avatar_url:'',vk_url:'https://vk.com/id42',
    forum_url:'https://forum.gta-samp.ru/',gender:'male'};
  const database = fakeDatabase({role:'admin',saveLeadership:(url,record) => {
    assert.equal(record.updated_by,'tester');
    return [{...record,slot:url.searchParams.get('slot').slice(3)}];
  }});
  await withApp(async base => {
    for (const slot of ['swat_director','fbi_hrt_director']) {
      const path = '/api/portal/admin/leadership/' + slot;
      assert.equal((await api(base,path,'PUT',fields))[0],401);
      const [status,data] = await api(base,path,'PUT',fields,TOKEN);
      assert.equal(status,200);
      assert.equal(data.item.slot,slot);
      assert.equal(data.item.nickname,fields.nickname);
    }
  },{},database);
});


test('homepage binder settings require admin, validate links and use optimistic versions', async () => {
  const route = '/api/portal/admin/binder';
  const settings = {background_color:'#1b4F9D',background_url:'https://example.org/cover.png',
    links:[{label:'  Биндер  ',url:'https://example.org/binder.zip',background_color:'#A5B6C7',tutorial_url:'https://example.org/tutorial'}],version:1};
  await withApp(async base => {
    assert.equal((await api(base,route,'PUT',settings))[0],401);
    assert.equal((await api(base,route,'PUT',settings,TOKEN))[0],403);
  });
  let current = 1;
  const database = fakeDatabase({role:'admin',saveBinder:(url,body,headers) => {
    assert.equal(url.searchParams.get('id'),'eq.1');
    assert.equal(headers.Prefer,'return=representation');
    if (url.searchParams.get('version') !== 'eq.'+current) return [];
    current = body.version;
    return [body];
  }});
  await withApp(async base => {
    assert.equal((await api(base,route,'PUT',{...settings,links:[{label:'Invalid',url:'javascript:alert(1)'}]},TOKEN))[0],400);
    assert.equal((await api(base,route,'PUT',{...settings,background_url:'https://user:pass@example.org/'},TOKEN))[0],400);
    assert.equal((await api(base,route,'PUT',{...settings,background_color:'transparent'},TOKEN))[0],400);
    assert.equal((await api(base,route,'PUT',{...settings,links:[{...settings.links[0],background_color:'url(bad)'}]},TOKEN))[0],400);
    assert.equal((await api(base,route,'PUT',{...settings,links:[{...settings.links[0],tutorial_url:'http://example.org/'}]},TOKEN))[0],400);
    const [status,body] = await api(base,route,'PUT',settings,TOKEN);
    assert.equal(status,200);
    assert.equal(body.settings.background_color,'#1b4f9d');
    assert.deepEqual(body.settings.links,[{label:'Биндер',url:'https://example.org/binder.zip',background_color:'#a5b6c7',tutorial_url:'https://example.org/tutorial'}]);
    assert.equal(body.settings.version,2);
    assert.equal((await api(base,route,'PUT',settings,TOKEN))[0],409);
    const [legacyStatus] = await api(base,route,'PUT',{...settings,version:2,links:[{label:'Старая запись',url:'https://example.org/'}]},TOKEN);
    assert.equal(legacyStatus,200);
  },{},database);
});

test('homepage panel validates types, image uploads and order before saving', async () => {
  const route = '/api/portal/admin/homepage-panel';
  const tile_order = ['bonuses','registry','exams','thefts','handbook','news','leadership','chiefs','employees','quests'];
  const link = {label:'Биндер', url:'https://example.org/binder.zip', background_color:'#1775AB'};
  const settings = {version:4, tile_order, buttons:[
    {...link, type:'link'},
    {type:'list', label:'Другие ссылки', background_color:'#008080', links:[link]}
  ]};
  await withApp(async base => {
    assert.equal((await api(base,route,'PUT',settings))[0],401);
    assert.equal((await api(base,route+'/image','POST',{base64:'test'},TOKEN))[0],403);
  });
  const database = fakeDatabase({
    role:'admin',
    saveBinder:(url,body)=>{
      if (url.searchParams.get('version') !== 'eq.4') return [];
      return [body];
    },
    uploadImage:(url, options)=>{
      assert.match(url.pathname,/^\/storage\/v1\/object\/pd-binder-images\/[a-f0-9]{24}\.webp$/);
      assert.equal(options.headers['Content-Type'],'image/webp');
      assert.equal(options.body.toString('ascii',8,12),'WEBP');
      return new Response('{}');
    }
  });
  await withApp(async base => {
    assert.equal((await api(base,route,'PUT',{...settings,tile_order:tile_order.map(()=>tile_order[0])},TOKEN))[0],400);
    assert.equal((await api(base,route,'PUT',{...settings,buttons:[{...link,type:'list',links:[]}]},TOKEN))[0],400);
    assert.equal((await api(base,route,'PUT',{...settings,buttons:[{...link,type:'link',image_url:'javascript:alert(1)'}]},TOKEN))[0],400);
    settings.buttons[1].links[0].enabled=false;
    assert.equal((await api(base,route,'PUT',{...settings,buttons:[{...settings.buttons[1],links:[{...link,enabled:'false'}]}]},TOKEN))[0],400);
    const [status, reply] = await api(base,route,'PUT',settings,TOKEN);
    assert.equal(reply.settings.buttons[1].links[0].enabled,false);
    assert.equal(status,200);
    assert.equal(reply.settings.version,5);
    assert.deepEqual(reply.settings.tile_order,tile_order);
    assert.equal(reply.settings.buttons[0].background_color,'#1775ab');
    assert.equal(reply.settings.buttons[1].links[0].url,link.url);
    assert.equal((await api(base,route,'PUT',{...settings,version:3},TOKEN))[0],409);

    const png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jPioAAAAASUVORK5CYII=';
    assert.equal((await api(base,route+'/image','POST',{base64:'dGVzdA=='},TOKEN))[0],400);
    const [imageStatus,imageReply] = await api(base,route+'/image','POST',{base64:png},TOKEN);
    assert.equal(imageStatus,200);
    assert.match(imageReply.image_url,/\/object\/public\/pd-binder-images\//);
  },{},database);
});

test('news writes require admin and protect edits and deletes with a version', async () => {
  const route = '/api/portal/admin/news';
  const post = {
    id:UID, category:' Новости ', title:'Заголовок', body:'Первый абзац.\n\nВторой абзац.',
    image_url:'https://example.org/cover.webp', mirror_to_vk:true
  };
  await withApp(async base => {
    assert.equal((await api(base,route,'POST',post))[0],401);
    assert.equal((await api(base,route,'PUT',post,TOKEN))[0],403);
    assert.equal((await api(base,route,'DELETE',{id:UID,version:1}))[0],401);
    assert.equal((await api(base,route,'DELETE',{id:UID,version:1},TOKEN))[0],403);
    assert.equal((await api(base,route+'/image','POST',{base64:'dGVzdA=='},TOKEN))[0],403);
  });

  let current;
  const database = fakeDatabase({role:'admin',saveNews:(url, options, item) => {
    if(options.method==='POST'){
      assert.equal(url.searchParams.get('on_conflict'),'id');
      assert.match(options.headers.Prefer,/resolution=ignore-duplicates/);
      if(current)return [];
      current={...item,version:1};
    }else{
      assert.equal(url.searchParams.get('id'),'eq.'+UID);
      if(!current||url.searchParams.get('version')!=='eq.'+current.version)return [];
      if(options.method==='DELETE'){
        assert.equal(url.searchParams.get('select'),'id');
        assert.equal(options.headers.Prefer,'return=representation');
        current=undefined;
        return [{id:UID}];
      }
      assert.equal(options.method,'PATCH');
      current={...current,...item};
    }
    return [current];
  }});
  await withApp(async base => {
    assert.equal((await api(base,route,'POST',{...post,image_url:'javascript:alert(1)'},TOKEN))[0],400);
    assert.equal((await api(base,route,'POST',{...post,mirror_to_vk:'true'},TOKEN))[0],400);
    const [created, initial] = await api(base,route,'POST',post,TOKEN);
    assert.equal(created,201);
    assert.equal(initial.item.category,'Новости');
    assert.equal(initial.item.body,post.body);
    assert.equal(initial.item.mirror_to_vk,true);
    assert.equal((await api(base,route,'POST',post,TOKEN))[0],409);
    assert.equal((await api(base,route,'PUT',{...post,category_color:'url(bad)',version:1},TOKEN))[0],400);
    const [updated, edited] = await api(base,route,'PUT',{...post,title:'Новый заголовок',category_color:'#12AB34',mirror_to_vk:false,version:1},TOKEN);
    assert.equal(updated,200);
    assert.equal(edited.item.version,2);
    assert.equal(edited.item.title,'Новый заголовок');
    assert.equal(edited.item.mirror_to_vk,false);
    assert.equal(edited.item.category_color,'#12ab34');
    assert.equal((await api(base,route,'PUT',{...post,version:1},TOKEN))[0],409);
    assert.equal((await api(base,route,'DELETE',{id:'invalid',version:2},TOKEN))[0],400);
    assert.equal((await api(base,route,'DELETE',{id:UID},TOKEN))[0],400);
    assert.equal((await api(base,route,'DELETE',{id:UID,version:1},TOKEN))[0],409);
    assert.deepEqual(await api(base,route,'DELETE',{id:UID,version:2},TOKEN),[200,{ok:true}]);
    assert.equal(current,undefined);
    assert.equal((await api(base,route,'DELETE',{id:UID,version:2},TOKEN))[0],409);
  },{},database);
});

test('news media validates uploads and remembers admin assets', async () => {
  const route = '/api/portal/admin/news';
  const assets = [];
  let storageAvailable = true;
  const uploadedSizes = [];
  const png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jPioAAAAASUVORK5CYII=';
  const database = fakeDatabase({
    role:'admin',
    uploadImage:(url, options)=>{
      assert.match(url.pathname,/\/object\/pd-news-covers\/[a-f0-9]+\.webp$/);
      assert.equal(options.headers['Content-Type'],'image/webp');
      assert.ok(options.body.length <= 2 * 1024 * 1024);
      uploadedSizes.push(options.body.length);
      return new Response('{}',{status:storageAvailable?200:502});
    },
    saveNewsAsset:(url, options, asset)=>{
      assert.equal(url.searchParams.get('on_conflict'),'kind,asset_key');
      assert.match(options.headers.Prefer,/resolution=merge-duplicates/);
      assets.push(asset);
      return null;
    }
  });
  await withApp(async base => {
    assert.equal((await api(base,route+'/categories','POST',{name:'Тест',color:'#113355'}))[0],401);
    const [corrupt, failure] = await api(base,route+'/image','POST',{base64:'dGVzdA=='},TOKEN);
    assert.equal(corrupt,400);
    assert.match(failure.error,/повреждён/);
    const [uploaded, image] = await api(base,route+'/image','POST',{base64:png},TOKEN);
    assert.equal(uploaded,200);
    assert.match(image.image_url,/\/object\/public\/pd-news-covers\//);
    assert.equal(assets[0].kind,'image');
    assert.equal(assets[0].value,image.image_url);
    const [saved, reply] = await api(base,route+'/categories','POST',{name:' Объявление ',color:'#DDEEFF'},TOKEN);
    assert.equal(saved,200);
    assert.deepEqual(reply.category,{name:'Объявление',color:'#ddeeff'});
    assert.equal(assets[1].kind,'category');
    assert.equal(assets[1].color,'#ddeeff');
    const cover=await sharp(randomBytes(1000*1000*3),{raw:{width:1000,height:1000,channels:3}})
      .webp({quality:85}).toBuffer();
    assert.equal((await api(base,route+'/image','POST',{base64:cover.toString('base64')},TOKEN))[0],200);
    assert.ok(uploadedSizes[1] > 300 * 1024);
    storageAvailable=false;
    const [status, error] = await api(base,route+'/image','POST',{base64:png},TOKEN);
    assert.equal(status,502);
    assert.match(error.error,/Хранилище/);
    assert.equal(assets.length,3);
  },{},database);
});

test('personnel files enforce administrator access, validate promotion history and archive versioned records', async () => {
  const route = '/api/portal/admin/personnel-files';
  const record = {
    id:UID, department:'LSPD', division:' SWAT ', nickname:'Example_Officer', account_number:'522501',
    birth_date:'2000-02-29', rank:8, phone:'123-456', contact:'Example#1234',
    promotions:[{rank:8,date:'2026-11-30',screenshot:'https://example.org/promotion.webp'}]
  };
  await withApp(async base => {
    assert.equal((await api(base,route,'POST',record))[0],401);
    assert.equal((await api(base,route,'POST',record,TOKEN))[0],403);
    assert.equal((await api(base,route,'PATCH',{id:UID,version:1},TOKEN))[0],403);
  });
  let current;
  const database = fakeDatabase({role:'admin',savePersonnel:(url, options, item) => {
    if(options.method==='POST') current={...item,id:UID,version:1};
    else {
      assert.equal(options.method,'PATCH');
      assert.equal(url.searchParams.get('id'),'eq.'+UID);
      assert.equal(url.searchParams.get('archived_at'),'is.null');
      if(current.archived_at||url.searchParams.get('version')!=='eq.'+current.version)return [];
      current={...current,...item};
    }
    return [current];
  }});
  await withApp(async base => {
    assert.equal((await api(base,route,'POST',{...record,department:'OTHER'},TOKEN))[0],400);
    assert.equal((await api(base,route,'POST',{...record,account_number:'abc'},TOKEN))[0],400);
    assert.equal((await api(base,route,'POST',{...record,birth_date:'2025-02-29'},TOKEN))[0],400);
    assert.equal((await api(base,route,'POST',{...record,promotions:[record.promotions[0],record.promotions[0]]},TOKEN))[0],400);
    assert.equal((await api(base,route,'POST',{...record,promotions:[{...record.promotions[0],screenshot:'javascript:alert(1)'}]},TOKEN))[0],400);
    const [created, initial] = await api(base,route,'POST',record,TOKEN);
    assert.equal(created,201);
    assert.equal(initial.item.division,'SWAT');
    assert.equal(initial.item.version,1);
    assert.deepEqual(initial.item.promotions,record.promotions);
    const [updated, edited] = await api(base,route,'PUT',{...record,department:'LVPD',version:1},TOKEN);
    assert.equal(updated,200);
    assert.equal(edited.item.department,'LVPD');
    assert.equal((await api(base,route,'PATCH',{id:UID,version:1},TOKEN))[0],409);
    const [archived, result] = await api(base,route,'PATCH',{id:UID,version:2},TOKEN);
    assert.equal(archived,200);
    assert.ok(Date.parse(result.item.archived_at));
    assert.equal((await api(base,route,'PUT',{...record,version:3},TOKEN))[0],409);
  },{},database);
});

test('punishment deletion derives the actor from the verified session', async () => {
  const path='/api/punishments/'+UID;
  const data={expected_version:2,actor:'victim',department:'LVPD'};
  await withApp(async base=>{
    assert.equal((await api(base,path,'DELETE',data))[0],401);
    assert.equal((await api(base,path,'DELETE',data,TOKEN))[0],403);
  });
  const database=fakeDatabase({role:'leader'});
  await withApp(async base=>{
    assert.equal((await api(base,path,'DELETE',{...data,expected_version:0},TOKEN))[0],409);
    assert.equal((await api(base,path,'DELETE',data,TOKEN))[0],200);
  },{},async (url,options)=>{
    if(!url.endsWith('rpc/pd_punishment_delete'))return database(url,options);
    assert.deepEqual(JSON.parse(options.body),{p_id:UID,p_actor:'tester',p_version:2});
    return new Response(null,{status:204});
  });
});

test('minister can edit allowed leadership slots and only the binder on the homepage', async () => {
  const root='/api/portal/admin/';
  const activity={date:new Intl.DateTimeFormat('sv-SE',{timeZone:'Europe/Moscow'}).format(new Date()),ao:5};
  const item={nickname:'Officer',avatar_url:'',vk_url:'',forum_url:'',gender:'male'};
  const database=fakeDatabase({
    role:'minister',
    lockedSlots:({p_nickname})=>({slots:['responsible','leader_sfpd'],protected_name:p_nickname==='Admin Officer'}),
    saveLeadership:(_url,body)=>[{...body,slot:'swat_commander'}],
    binderRow:{buttons:[{type:'link',label:'Сторонняя кнопка'}],version:2},
    saveBinder:(url,body)=>{
      assert.equal(url.searchParams.get('version'),'eq.2');
      assert.deepEqual(Object.keys(body),['buttons','version']);
      assert.deepEqual(body.buttons.map(entry=>entry.label),['Сторонняя кнопка','Скачать биндер']);
      return [body];
    },
    saveHandbook:(_url,body)=>[{...body,slug:'ak'}],
    saveActivity:body=>[body],
    saveNews:(_url,_options,body)=>[{...body,id:UID,version:1}]
  });
  await withApp(async base=>{
    assert.equal((await api(base,root+'handbook/ak','PUT',{title:'АК',body_html:'<p>Текст</p>',version:1},TOKEN))[0],200);
    assert.equal((await api(base,root+'leadership/responsible','PUT',item,TOKEN))[0],403);
    for (const slot of ['curator_lspd','curator_sfpd','curator_lvpd','minister']) {
      assert.equal((await api(base,root+'leadership/'+slot,'PUT',item,TOKEN))[0],403);
    }
    assert.equal((await api(base,root+'leadership/swat_commander','PUT',{...item,nickname:'Admin Officer'},TOKEN))[0],403);
    for (const slot of ['swat_director','swat_commander','swat_deputy','swat_deputy_2','fbi_hrt_director']) {
      assert.equal((await api(base,root+'leadership/'+slot,'PUT',item,TOKEN))[0],200);
    }
    assert.equal((await api(base,root+'leadership/order','POST',{},TOKEN))[0],403);
    assert.equal((await api(base,root+'homepage-panel','PUT',{},TOKEN))[0],403);
    const button={type:'list',background_color:'#294564',links:[{label:'Тестовый биндер',url:'https://example.org/',background_color:'#294564'}]};
    assert.equal((await api(base,root+'homepage-panel/binder','PUT',{button,version:2,tile_titles:{registry:'Injected'}},TOKEN))[0],200);
    assert.equal((await api(base,root+'chiefs/SFPD/activity','PUT',activity,TOKEN))[0],403);
    assert.equal((await api(base,root+'chiefs/LSPD/activity','PUT',activity,TOKEN))[0],200);
    const post={id:UID,category:'Новости',title:'Тест',body:'Текст',image_url:'https://example.org/news.webp',mirror_to_vk:false};
    assert.equal((await api(base,root+'news','POST',post,TOKEN))[0],201);
    assert.equal((await api(base,root+'news','PUT',{...post,version:1},TOKEN))[0],200);
    assert.equal((await api(base,root+'news','DELETE',{id:UID,version:1},TOKEN))[0],403);
  },{},database);
});

test('self settings bind changes to the authenticated login and keep generated passwords out of database replies', async () => {
  const root='/api/portal/profile/';
  const calls=[];
  const database=fakeDatabase({profileRequest:(path,body)=>{
    calls.push({path,body});
    if(path==='rpc/pd_self_reset_password') return body.p_current==='current';
    if(path==='pd_range_prizes') return [{id:UID,name:'Тестовый приз'}];
    return null;
  }});
  await withApp(async base=>{
    assert.equal((await api(base,root+'vk','PUT',{vk_url:'https://vk.ru/id42'}))[0],401);
    assert.equal((await api(base,root+'vk','PUT',{vk_url:'https://vk.com/id42'},TOKEN))[0],400);
    assert.equal((await api(base,root+'vk','PUT',{vk_url:'https://vk.ru/id42?next=x'},TOKEN))[0],400);
    assert.equal((await api(base,root+'vk','PUT',{login:'victim',vk_url:'https://vk.ru/id42'},TOKEN))[0],200);
    assert.equal(calls[0].body.login,'tester');
    assert.equal((await api(base,root+'cover','PUT',{login:'victim',cover_url:'http://example.org'},TOKEN))[0],400);
    assert.equal((await api(base,root+'cover','PUT',{login:'victim',cover_url:'https://example.org/cover.webp'},TOKEN))[0],200);
    assert.equal(calls.at(-1).body.login,'tester');
    assert.equal(calls.at(-1).body.cover_url,'https://example.org/cover.webp');
    assert.equal(Object.hasOwn(calls.at(-1).body,'vk_url'),false);
    assert.equal((await api(base,root+'password','POST',{current_password:'incorrect'},TOKEN))[0],403);
    const [reset, reply]=await api(base,root+'password','POST',{login:'victim',current_password:'current'},TOKEN);
    assert.equal(reset,200);
    assert.match(reply.temporary_password,/^[A-Za-z0-9_-]{32}$/);
    assert.equal(calls.at(-1).body.p_login,'tester');
    assert.equal(calls.at(-1).body.p_replacement,reply.temporary_password);
    assert.equal((await api(base,root+'visit','POST',{kind:'site',login:'victim'},TOKEN))[0],200);
    assert.equal(calls.at(-1).body.login,'tester');
    assert.notEqual(calls.at(-1).body.session_hash,TOKEN);
    assert.equal((await api(base,root+'range','POST',{id:UID,prizes:[UID]},TOKEN))[0],200);
    assert.deepEqual(calls.at(-1).body.prizes,['Тестовый приз']);
    assert.equal(calls.at(-1).body.login,'tester');
  },{},database);
});

test('signed-in users can upload only their own profile avatar', async () => {
  const endpoint='/api/portal/profile/avatar';
  const picture=await sharp({create:{width:1024,height:768,channels:4,background:'#22334488'}}).png().toBuffer();
  let uploadedPath;
  let writes=0;
  const database=fakeDatabase({
    role:null,
    uploadImage:async (url,options)=>{
      assert.match(url.pathname,/^\/storage\/v1\/object\/ws-avatars\/profile-avatars\/[a-f0-9]{32}\.jpg$/);
      assert.equal(options.headers['Content-Type'],'image/jpeg');
      const {format,width,height}=await sharp(options.body).metadata();
      assert.deepEqual({format,width,height},{format:'jpeg',width:512,height:384});
      uploadedPath=url.pathname.split('/ws-avatars/')[1];
      return {ok:true,status:200};
    },
    saveAvatar:(url,body)=>{
      writes++;
      assert.equal(url.searchParams.get('login'),'eq.tester');
      assert.deepEqual(body,{
        avatar_path:uploadedPath,
        avatar_url:'https://example.supabase.co/storage/v1/object/public/ws-avatars/'+uploadedPath
      });
      return [{avatar_url:body.avatar_url}];
    }
  });
  await withApp(async base=>{
    const body={login:'victim',base64:picture.toString('base64')};
    assert.equal((await api(base,endpoint,'POST',body))[0],401);
    assert.equal((await api(base,endpoint,'POST',{base64:'YWJj'},TOKEN))[0],400);
    assert.equal(uploadedPath,undefined);
    assert.equal(writes,0);
    const [status,result]=await api(base,endpoint,'POST',body,TOKEN);
    assert.equal(status,200);
    assert.match(result.avatar_url,/\/ws-avatars\/profile-avatars\/[a-f0-9]{32}\.jpg$/);
    assert.equal(writes,1);
  },{},database);
});

test('shared prize editor enforces usage rules and accepts uploaded prize images', async () => {
  const root='/api/portal/admin/bonus/';
  const picture=await sharp({create:{width:8,height:8,channels:3,background:'#223344'}}).png().toBuffer();
  const prize={name:'Приз',kind:'money',amount:250,tier:'easy',hp:1,armor:0,sort_order:3,is_enabled:true,uses_scratch:true,
    case_keys:['money','legendary'],image_url:'https://example.org/art.webp'};
  const database=fakeDatabase({
    role:'admin',
    profileRequest:(_path,body)=>body.map(entry=>({...entry,id:UID,version:1})),
    uploadImage:(url,options)=>{
      assert.match(url.pathname,/pd-portal-pictures\/prizes\/[a-f0-9]{32}\.webp$/);
      assert.equal(options.headers['Content-Type'],'image/webp');
      return {ok:true};
    }
  });
  await withApp(async base=>{
    assert.equal((await api(base,root+'prize','POST',prize))[0],401);
    assert.equal((await api(base,root+'prize','POST',{...prize,kind:'item'},TOKEN))[0],400);
    const [status,data]=await api(base,root+'prize','POST',prize,TOKEN);
    assert.equal(status,200);
    assert.deepEqual(data.result.case_keys,prize.case_keys);
    assert.equal(data.result.uses_scratch,true);
    assert.equal(data.result.is_enabled,true);
    assert.equal((await api(base,root+'image','POST',{base64:picture.toString('base64')},TOKEN))[0],200);
  },{},database);
});

test('minister can create a binder guide with the handbook formatting rules',async()=>{
  const path='/api/portal/admin/binder-guides/'+UID;
  const database=fakeDatabase({role:'minister',saveBinderGuide:body=>{
    assert.equal(body.p_id,UID);
    assert.equal(body.p_version,0);
    assert.equal(body.p_is_important,true);
    assert.match(body.p_body_html,/<details>/);
    assert.match(body.p_body_html,/class="handbook-tab"/);
    assert.doesNotMatch(body.p_body_html,/<script|onerror/);
    return {slug:UID,title:body.p_title,body_html:body.p_body_html,version:1,is_important:true};
  }});
  await withApp(async base=>{
    const draft={title:'Установка',version:0,is_important:true,
      body_html:'<details><summary>Шаги</summary><p><strong>Установка</strong><span class="handbook-tab">\t</span></p></details><script>alert(1)</script><img src="https://example.org/a.png" onerror="alert(1)">'};
    assert.equal((await api(base,path,'PUT',draft))[0],401);
    const [status,data]=await api(base,path,'PUT',draft,TOKEN);
    assert.equal(status,200);
    assert.equal(data.section.version,1);
  },{},database);
  await withApp(async base=>{
    assert.equal((await api(base,path,'PUT',{title:'Guide',body_html:'<p>Text</p>',version:0},TOKEN))[0],403);
  });
});

test('site versions use the authenticated author and guard concurrent edits',async()=>{
  const path='/api/portal/admin/site-versions';
  let row;
  const database=fakeDatabase({role:'admin',siteVersion:(url,method,body)=>{
    if(method==='POST'){
      assert.equal(body.created_by,'tester');
      assert.equal(body.status,undefined);
      if(row)return [];
      row={...body,version:1,status:'pending'};
      return [{id:row.id}];
    }
    if(method==='GET')return row?[row]:[];
    if(!row||url.searchParams.get('version')!=='eq.'+row.version)return [];
    if(method==='DELETE')row=null;
    else Object.assign(row,body);
    return [{id:UID}];
  }});
  await withApp(async base=>{
    const item={id:UID,body:'Обновить раздел',created_by:'arbitrary',status:'added'};
    assert.equal((await api(base,path,'POST',item))[0],401);
    assert.equal((await api(base,path,'POST',item,TOKEN))[0],201);
    assert.equal((await api(base,path,'POST',item,TOKEN))[0],201);
    assert.equal(row.status,'pending');
    assert.equal((await api(base,path,'PATCH',{id:UID,version:1,status:'unknown'},TOKEN))[0],400);
    assert.equal((await api(base,path,'PATCH',{id:UID,version:1,status:'review'},TOKEN))[0],200);
    assert.equal(row.status,'review');
    assert.equal((await api(base,path,'PUT',{id:UID,version:1,body:'Stale'},TOKEN))[0],409);
    assert.equal((await api(base,path,'PUT',{id:UID,version:2,body:'Исправлен текст'},TOKEN))[0],200);
    assert.equal(row.created_by,'tester');
    assert.equal((await api(base,path,'DELETE',{id:UID,version:3},TOKEN))[0],200);
    assert.equal(row,null);
  },{},database);
  await withApp(async base=>{
    assert.equal((await api(base,path,'POST',{id:UID,body:'Изменение'},TOKEN))[0],403);
  },{},fakeDatabase({role:'minister'}));
});

test('role changes use only the authenticated actor and require a role to revoke', async () => {
  const grant={target_id:'employee',role:'swat_commander',department:'ALL',actor:'spoofed'};
  const calls=[];
  await withApp(async base=>{
    assert.equal((await api(base,'/api/roles/assign','POST',grant))[0],401);
    assert.equal((await api(base,'/api/roles/revoke','POST',{target_id:'employee'},TOKEN))[0],400);
    assert.equal((await api(base,'/api/roles/assign','POST',{...grant,department:'LSPD'},TOKEN))[0],400);
    assert.equal((await api(base,'/api/roles/assign','POST',grant,TOKEN))[0],200);
    assert.equal((await api(base,'/api/roles/revoke','POST',{...grant,role:'fbi_hrt_director'},TOKEN))[0],200);
  },{},fakeDatabase({role:'admin',changeRole:body=>{calls.push(body);return {changed:true};}}));
  assert.deepEqual(calls,[
    {p_actor:'tester',p_target:'employee',p_role:'swat_commander',p_dept:'ALL',p_revoke:false},
    {p_actor:'tester',p_target:'employee',p_role:'fbi_hrt_director',p_dept:'ALL',p_revoke:true}
  ]);
  await withApp(async base=>{
    assert.equal((await api(base,'/api/roles/assign','POST',grant,TOKEN))[0],403);
  },{},fakeDatabase({role:'minister'}));
  await withApp(async base=>{
    assert.equal((await api(base,'/api/roles/assign','POST',grant,TOKEN))[0],403);
  },{},fakeDatabase({role:'swat_commander'}));
});

test('only developers can grant administrator, minister and developer roles',async()=>{
  const assignments=[
    ['developer','ALL'],['admin','ALL'],['minister','ALL'],['leader','LVPD'],['senior','SFPD'],
    ['swat_commander','ALL'],['fbi_hrt_director','ALL']
  ];
  const actors={
    developer:assignments.map(([role])=>role),
    admin:['leader','senior','swat_commander','fbi_hrt_director'],
    minister:['leader','senior'],
    leader:[],senior:[]
  };
  for(const [actor,allowed] of Object.entries(actors)){
    const writes=[];
    await withApp(async base=>{
      for(const [role,department] of assignments){
        const [status]=await api(base,'/api/roles/assign','POST',{target_id:'employee',role,department},TOKEN);
        assert.equal(status,allowed.includes(role)?200:403,`${actor} → ${role}`);
      }
      assert.equal((await api(base,'/api/site/developer-bootstrap','POST',{},TOKEN))[0],404);
    },{},fakeDatabase({role:actor,changeRole:body=>{writes.push(body.p_role);return {changed:true};}}));
    assert.deepEqual(writes,allowed);
  }
});

test('staff complaints require admin access and use forum creation time and lock state', async () => {
  const route = '/api/portal/admin/staff-complaints';
  for (const role of ['leader','minister','developer']) {
    let forumRequests = 0;
    const database = fakeDatabase({role});
    const fetchImpl = async (url, options) => {
      if (!url.startsWith('https://forum.gta-samp.ru/')) return database(url, options);
      forumRequests++;
      const canonical = url.split('&')[0];
      return new Response(`
        <link rel="canonical" href="${canonical}">
        <div data-tableID="topics">
          <div data-rowid="123" data-controller="forums.front.forum.topicRow">
            <div class="ipsDataItem_main">
              <h4 class="ipsDataItem_title"><i class="fa-lock"></i><span class="ipsType_break"><a href="/index.php?/topic/123-test/">Жалоба №7</a></span></h4>
              <div class="ipsDataItem_meta"><time datetime="2026-12-01T15:00:00Z"></time></div>
            </div>
            <ul class="ipsDataItem_lastPoster"><li><a class="ipsType_break">Officer Name</a><time datetime="2026-12-02T11:00:00Z"></time></li></ul>
          </div>
        </div>`);
    };
    await withApp(async base => {
      assert.equal((await api(base,route))[0],401);
      const [status,data] = await api(base,route,'GET',undefined,TOKEN);
      assert.equal(status,role === 'developer' ? 200 : 403);
      if (role !== 'developer') return;
      assert.deepEqual(data.departments.map(section => section.department),['LSPD','SFPD','LVPD']);
      assert.deepEqual(data.departments[0].items[0],{
        id:'123',title:'Жалоба №7',url:'https://forum.gta-samp.ru/index.php?/topic/123-test/',
        submitted_at:'2026-12-01T15:00:00.000Z',closed:true,last_reply_by:'Officer Name'
      });
      assert.equal((await api(base,route,'GET',undefined,TOKEN))[0],200);
    },{},fetchImpl);
    assert.equal(forumRequests,role === 'developer' ? 3 : 0);
  }
});

test('suggestions retain embedded WebP images in private content only', async () => {
  const webp = await sharp({create:{width:2,height:2,channels:3,background:'#123456'}}).webp().toBuffer();
  const picture = 'data:image/webp;base64,' + webp.toString('base64');
  const body = {
    title:'Предложение',
    body_html:`<p>Описание <img src="${picture}" onerror="alert(1)"><img src="data:image/svg+xml;base64,AAAA"></p>`
  };
  let saved;
  const database = fakeDatabase();
  await withApp(async base => {
    const route = '/api/portal/suggestions';
    assert.equal((await api(base,route,'POST',body))[0],401);
    assert.equal((await api(base,route,'POST',body,TOKEN))[0],201);
    assert.ok(saved.body_html.includes(picture));
    assert.doesNotMatch(saved.body_html, /onerror|data:image\/svg/);
  },{},(url,options)=>{
    if (url.endsWith('/pd_portal_suggestions')) {
      saved = JSON.parse(options.body);
      return new Response(null,{status:201});
    }
    return database(url,options);
  });
});
