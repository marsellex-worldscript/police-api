import { load } from 'cheerio';

const origin = 'https://forum.gta-samp.ru';
const departments = { LSPD: 319, SFPD: 320, LVPD: 321 };
const limit = 20;
const freshFor = 3 * 60_000;
const staleFor = 30 * 60_000;

function forumPath(url) {
  return decodeURIComponent(url.pathname === '/index.php' ? url.search.slice(1).split('&')[0] : url.pathname);
}

function forumUrl(value, pattern) {
  if (!value) return null;
  try {
    const url = new URL(value, origin);
    return url.origin === origin && !url.username && !url.password && pattern.test(forumPath(url)) ? url : null;
  } catch {
    return null;
  }
}

export function parseComplaints(html, forumId) {
  const $ = load(html);
  const section = new RegExp('^/forum/' + forumId + '(?:-[^/]+)?/(?:page/\\d+/)?$');
  const canonical = forumUrl($('link[rel="canonical"]').attr('href'), section);
  const list = $('[data-tableID="topics"]');
  if (!canonical || !list.length) throw new Error('Unexpected forum section markup');

  const entries = [];
  let unpinned = 0;
  list.find('[data-controller="forums.front.forum.topicRow"][data-rowid]').each((_, element) => {
    const row = $(element);
    const heading = row.find('h4.ipsDataItem_title');
    const link = heading.find('.ipsType_break a').first();
    const id = row.attr('data-rowid');
    if (!/^\d+$/.test(id)) return;
    const url = forumUrl(link.attr('href'), new RegExp('^/topic/' + id + '(?:-[^/]+)?/?$'));
    const title = link.text().trim().replace(/\s+/g, ' ');
    // Announcements sometimes appear in the same forum as complaints.
    const pinned = Boolean(heading.find('.fa-thumb-tack').length);
    if (!url || !title || (pinned && !/^жалоба(?![\p{L}])/iu.test(title))) return;
    const date = Date.parse(row.find('.ipsDataItem_main .ipsDataItem_meta time[datetime]').first().attr('datetime'));
    if (!Number.isFinite(date)) return;

    if (!pinned) unpinned++;
    const closed = Boolean(heading.find('.fa-lock').length);
    const lastReply = row.find('.ipsDataItem_lastPoster a.ipsType_break').first();
    const replyDate = Date.parse(row.find('.ipsDataItem_lastPoster time[datetime]').first().attr('datetime'));
    entries.push({
      id, title, url: url.href, submitted_at: new Date(date).toISOString(), closed,
      last_reply_by: closed && replyDate > date ? lastReply.text().trim() || null : null,
    });
  });

  return {
    entries, unpinned,
    next: forumUrl($('link[rel="next"]').attr('href'), section)?.href ?? null,
  };
}

async function readForumPage(fetchImpl, url, signal, cookies) {
  for (let attempt = 0; attempt < 4; attempt++) {
    const response = await fetchImpl(url, {
      redirect: 'error',
      signal,
      headers: {
        Accept: 'text/html',
        'Cache-Control': 'no-cache',
        'User-Agent': 'PoliceDepartment/1.0 (+https://police-department.ru)',
        ...(cookies.size && { Cookie: [...cookies.values()].join('; ') }),
      },
    });
    for (const value of response.headers.getSetCookie?.() ?? []) {
      const pair = value.split(';')[0];
      if (/^[\w-]+=[^\r\n]*$/.test(pair)) cookies.set(pair.split('=')[0], pair);
    }
    const reader = response.body?.getReader();
    if (!response.ok || !reader) {
      await reader?.cancel();
      throw new Error('Forum HTTP ' + response.status);
    }
    let size = 0;
    const chunks = [];
    try {
      while (true) {
        const { value, done } = await reader.read();
        if (done) break;
        size += value.length;
        if (size > 2 * 1024 * 1024) throw new Error('Forum response too large');
        chunks.push(value);
      }
    } catch (error) {
      await reader.cancel().catch(() => {});
      throw error;
    }
    if (size) return Buffer.concat(chunks).toString('utf8');
    if (!/^0\s*;?$/.test(response.headers.get('refresh') ?? '') || !cookies.size) break;
  }
  throw new Error('Empty forum response');
}

export function forumComplaints(fetchImpl = fetch) {
  const cache = new Map();
  const pending = new Map();

  async function loadDepartment(department, id) {
    const cookies = new Map();
    const signal = AbortSignal.timeout(12_000);
    const slug = encodeURIComponent('сотрудники-' + department.toLowerCase());
    let url = origin + '/index.php?/forum/' + id + '-' + slug + '/&sortby=start_date&sortdirection=desc';
    const rows = new Map();
    let unpinned = 0;
    for (let page = 0; page < 3 && url; page++) {
      const result = parseComplaints(await readForumPage(fetchImpl, url, signal, cookies), id);
      for (const entry of result.entries) rows.set(entry.id, entry);
      unpinned += result.unpinned;
      if (unpinned >= limit) break;
      url = result.next;
    }
    const items = [...rows.values()]
      .sort((a, b) => b.submitted_at.localeCompare(a.submitted_at) || Number(b.id) - Number(a.id))
      .slice(0, limit);
    const result = { department, items, updated_at: new Date().toISOString() };
    cache.set(department, result);
    return result;
  }

  async function getDepartment(department, id) {
    const cached = cache.get(department);
    if (cached && Date.now() - Date.parse(cached.updated_at) < freshFor) return cached;
    if (!pending.has(department)) {
      pending.set(department, loadDepartment(department, id).catch(error => {
        console.warn('Police complaints forum unavailable', department, error.message);
        if (cached && Date.now() - Date.parse(cached.updated_at) < staleFor) return { ...cached, stale: true };
        return { department, unavailable: true };
      }).finally(() => pending.delete(department)));
    }
    return pending.get(department);
  }

  return () => Promise.all(Object.entries(departments).map(([department, id]) => getDepartment(department, id)));
}
