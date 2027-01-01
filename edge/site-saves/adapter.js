import {Buffer} from 'node:buffer';
import './site-save-routes.js';

const allowedOrigins = new Set(['https://police-department.ru','https://www.police-department.ru']);
const bearerSession = /^Bearer [a-f0-9]{64}$/i;
const methods = 'POST, PUT, PATCH, DELETE, OPTIONS';
const prefix = '/site-saves';

export function siteSaveHandler(app) {
  return async request => {
    const url = new URL(request.url);
    // The gateway may retain or strip /functions/v1 before forwarding.
    const path = url.pathname.replace(/^\/functions\/v1(?=\/)/,'');
    const route = path.startsWith(prefix+'/') ? path.slice(prefix.length) : '';
    const origin = request.headers.get('origin');
    const allowedOrigin = allowedOrigins.has(origin);
    const headers = new Headers({
      'Cache-Control':'no-store',
      'Content-Type':'application/json; charset=utf-8',
      'Vary':'Origin, Access-Control-Request-Method, Access-Control-Request-Headers'
    });
    if (allowedOrigin) {
      headers.set('Access-Control-Allow-Origin',origin);
      headers.set('Access-Control-Allow-Methods',methods);
      headers.set('Access-Control-Allow-Headers','Authorization, Content-Type, apikey');
    }
    const reply = (status,error) => new Response(JSON.stringify({ok:false,error}),{status,headers});
    if (origin && !allowedOrigin) return reply(403,'Этот сайт не может отправлять запросы');
    if (request.method === 'GET' && route === '/health') {
      return new Response(JSON.stringify({ok:true,service:'site-saves'}),{headers});
    }
    if (request.method === 'OPTIONS' && globalThis.PoliceSiteSaveRoutes(
      request.headers.get('Access-Control-Request-Method'),route
    )) return new Response(null,{status:204,headers});
    if (!globalThis.PoliceSiteSaveRoutes(request.method,route)) return reply(404,'Действие недоступно');
    if (!bearerSession.test(request.headers.get('authorization')||'')) return reply(401,'Требуется авторизация');

    const req = {
      url:route+url.search,
      method:request.method,
      headers:Object.fromEntries(request.headers),
      socket:{remoteAddress:request.headers.get('x-forwarded-for')?.split(',').at(-1)?.trim()||'edge'},
      async *[Symbol.asyncIterator]() {
        if (request.body) {
          for await (const bytes of request.body) yield Buffer.from(bytes);
        }
      }
    };
    let status, payload;
    const res = {
      headersSent:false,
      setHeader(name,value) { headers.set(name,value); },
      writeHead(code,values) {
        status=code;
        for (const [key,value] of Object.entries(values)) headers.set(key,value);
        this.headersSent=true;
      },
      end(data) { payload=data; }
    };
    await app(req,res);
    if (!status) return reply(502,'Не удалось получить ответ от сервера');
    return new Response(status===204?null:payload,{status,headers});
  };
}
