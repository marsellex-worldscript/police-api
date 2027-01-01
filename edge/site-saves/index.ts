// createApp authenticates opaque World Script sessions and checks the role before each write.
import {createApp} from './server.js';
import {siteSaveHandler} from './adapter.js';

const url = Deno.env.get('SUPABASE_URL');
const keys = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') || '{}');
const key = keys.default || Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
const legacyJwt = typeof key === 'string' && key.startsWith('eyJ');
const app = createApp({
  env:{SUPABASE_URL:url,SUPABASE_SECRET_KEY:key},
  fetchImpl:(input: string, init: RequestInit) => {
    const headers = new Headers(init?.headers);
    if (legacyJwt && new URL(input).origin === url && headers.get('apikey') === key) {
      headers.set('Authorization','Bearer '+key);
    }
    return fetch(input,{...init,headers});
  }
});

Deno.serve(siteSaveHandler(app));
