import { load } from 'cheerio';

const origin = 'https://forum.gta-samp.ru';
const section = '/forum/35-' + encodeURIComponent('жалобы-на-игроков-в-гос-фракциях') + '/';

function safeUrl(href, pattern) {
  if (!href) return null;
  try {
    const url = new URL(href, origin);
    const path = decodeURIComponent(url.pathname === '/index.php' ? url.search.slice(1).split('&')[0] : url.pathname);
    return url.origin === origin && !url.username && !url.password && pattern.test(path) ? url : null;
  } catch { return null; }
}

export function readList(html) {
  const $ = load(html);
  const forum = /^\/forum\/35(?:-[^/]+)?\/(?:page\/\d+\/)?$/;
  const list = $('[data-tableID="topics"]');
  if (!safeUrl($('link[rel=canonical]').attr('href'), forum) || !list.length) throw Error('Unexpected forum section');
  const topics = [];
  list.find('[data-controller="forums.front.forum.topicRow"][data-rowid]').each((_, element) => {
    const row = $(element);
    const id = row.attr('data-rowid');
    const heading = row.find('h4.ipsDataItem_title');
    const link = heading.find('.ipsType_break a').first();
    const title = link.text().trim().replace(/\s+/g,' ');
    if (!/^\d{1,12}$/.test(id) || !title || heading.find('.fa-thumb-tack').length) return;
    const url = safeUrl(link.attr('href'),new RegExp('^/topic/'+id+'(?:-[^/]+)?/?$'));
    const meta = row.find('.ipsDataItem_main .ipsDataItem_meta');
    const timestamp = Date.parse(meta.find('time[datetime]').first().attr('datetime'));
    if (!url || !Number.isFinite(timestamp)) return;
    topics.push({id,title,url:url.href,author:meta.find('a').first().text().trim(),timestamp});
  });
  return {topics,next:safeUrl($('link[rel=next]').attr('href'),forum)?.href};
}

function nicknameCandidates(value) {
  return value.normalize('NFKC')
    .split(/[,;|]|\s+(?:[/+&]|и|and)\s+/iu)
    .map(name=>name.trim())
    .filter(name=>name.length<=80 && /\p{L}/u.test(name) && /^[\p{L}\p{M}\p{N}\p{P}\p{S}\s]+$/u.test(name));
}

export function readAccusedNicknames(html, id) {
  const $ = load(html);
  const topic = new RegExp('^/topic/'+id+'(?:-[^/]+)?/?$');
  const post = $('article [data-role=commentContent]').first();
  if (!safeUrl($('link[rel=canonical]').attr('href'),topic) || !post.length) throw Error('Unexpected complaint topic');
  post.find('blockquote,script,style,.ipsQuote,.ipsSpoiler').remove();
  post.find('br').replaceWith('\n');
  post.find('p,div,li').each((_, el)=>$(el).append('\n'));
  const lines = post.text().split(/\n/).map(line=>line.trim()).filter(Boolean);
  const label = /^\s*(?:3[).:\-]\s*)?(?:[\p{L}]+\s+)?ник(?:и|неймы?)?\s+(?:нарушител(?:я|ей)|лидера(?:\s*\/\s*министра)?|сотрудник(?:а|ов)(?:\s+полиции)?|обвиняем(?:ого|ых))\s*(?:\([^)]{0,80}\)\s*)?[:：—-]\s*/iu;
  const labeled = lines.flatMap((line,index)=>label.test(line)
    ? nicknameCandidates(line.replace(label,'') || lines[index+1] || '') : []);
  if (lines.some(line=>label.test(line))) return [...new Set(labeled)].slice(0,20);
  const accountNumber = /^\d{3,16}$/;
  if (accountNumber.test(lines[1] || '') && accountNumber.test(lines[3] || '') && nicknameCandidates(lines[0]).length) {
    return nicknameCandidates(lines[2]).slice(0,20);
  }
  const plainPairs = lines.slice(0,2).map(line=>/^(.+?)\s+(\d{3,16})$/.exec(line));
  if (plainPairs.length === 2 && plainPairs[0] && plainPairs[1] && nicknameCandidates(plainPairs[0][1]).length) {
    return nicknameCandidates(plainPairs[1][1]).slice(0,20);
  }
  return [];
}

export async function scanForum(from, until, fetchImpl=fetch) {
  const cookies = new Map();
  async function read(url) {
    for (let attempt=0; attempt<4; attempt++) {
      const response = await fetchImpl(url,{
        redirect:'error',signal:AbortSignal.timeout(10_000),
        headers:{Accept:'text/html','Cache-Control':'no-cache',
          'User-Agent':'PoliceDepartment/1.0 (+https://police-department.ru)',
          ...(cookies.size && {Cookie:[...cookies.values()].join('; ')})}
      });
      for (const cookie of response.headers.getSetCookie?.() || []) {
        const item = cookie.split(';')[0];
        if (/^[\w-]+=[^\r\n]*$/.test(item)) cookies.set(item.split('=')[0],item);
      }
      if (!response.ok) throw Error('Forum HTTP '+response.status);
      const reader = response.body.getReader();
      const chunks = [];
      let bytes = 0;
      try {
        while (true) {
          const {value,done}=await reader.read();
          if (done) break;
          bytes+=value.length;
          if (bytes>2_000_000) throw Error('Forum response limit');
          chunks.push(value);
        }
      } catch (error) {
        await reader.cancel().catch(()=>{});
        throw error;
      }
      if (bytes) return new TextDecoder().decode(await new Blob(chunks).arrayBuffer());
      if (!/^0\s*;?$/.test(response.headers.get('refresh')||'') || !cookies.size) break;
      const next = new URL(url);
      url = next.href + '&pd_refresh=' + Date.now() + '-' + attempt;
    }
    throw Error('Empty forum response');
  }

  const all = new Map();
  let url = origin+'/index.php?'+section+'&sortby=start_date&sortdirection=desc';
  for (let page=0; url && page<5; page++) {
    const {topics,next}=readList(await read(url));
    for (const topic of topics) {
      if (topic.timestamp>from && topic.timestamp<=until) all.set(topic.id,topic);
    }
    url = topics.some(topic=>topic.timestamp<=from) ? null : next;
  }
  if (url) throw Error('Complaint poll did not reach its previous checkpoint');
  const entries=[...all.values()];
  const matched=[];
  for (let i=0;i<entries.length;i+=3) {
    const batch=await Promise.all(entries.slice(i,i+3).map(async topic=>{
      const nicknames=readAccusedNicknames(await read(topic.url),topic.id);
      return nicknames.length ? {...topic,nicknames,created_at:new Date(topic.timestamp).toISOString()} : null;
    }));
    matched.push(...batch.filter(Boolean));
  }
  return matched;
}
