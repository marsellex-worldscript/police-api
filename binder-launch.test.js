import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';
import http from 'node:http';
import { createApp } from './server.js';

const sessionToken = 'a'.repeat(64);
const payload = {
  character_name: 'Marsello_Nelson', binder_version: '2.19',
  event_id: 'af35188e-5d02-4f08-a89c-bdd3eecbb68b', consent: true
};
const reserved = {
  status: 'reserved', character_name: 'Marsello Nelson',
  accepted_at: '2026-12-29T21:48:00Z', random_id: -42
};

async function withApp(run, { reserve = () => reserved, vk = () => Response.json({ response: 123 }), env = {} } = {}) {
  const database = [];
  const guestDatabase = [];
  const messages = [];
  const fetchImpl = async (input, options) => {
    if (input === 'https://example.supabase.co/rest/v1/rpc/pd_reserve_binder_launch') {
      const body = JSON.parse(options.body);
      database.push(body);
      return Response.json(await reserve(body));
    }
    if (input === 'https://example.supabase.co/rest/v1/rpc/pd_reserve_guest_binder_launch') {
      const body = JSON.parse(options.body);
      guestDatabase.push(body);
      return Response.json(await reserve(body));
    }
    assert.equal(input, 'https://api.vk.com/method/messages.send');
    assert.equal(options.method, 'POST');
    messages.push(Object.fromEntries(options.body));
    return vk();
  };
  const app = createApp({
    env: {
      SUPABASE_URL: 'https://example.supabase.co', SUPABASE_SECRET_KEY: 'sb_secret_local_test_only_key',
      PS_VK_TOKEN: 'vk_test_token', PS_VK_PEER_ID: '2000000001', PS_VK_CHAT_ID: '987654321', ...env
    },
    fetchImpl
  });
  const server = http.createServer(app);
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const request = async (body = payload, authorization = `Bearer ${sessionToken}`, contentType = 'application/json', suffix = '') => {
    const headers = { 'Content-Type': contentType };
    if (authorization) headers.Authorization = authorization;
    const response = await fetch(`http://127.0.0.1:${server.address().port}/api/binder/launch${suffix}`, {
      method: 'POST', headers,
      body: JSON.stringify(body)
    });
    return { status: response.status, body: await response.json(), retryAfter: response.headers.get('Retry-After') };
  };
  try {
    const guestRequest = body => request(body, '', 'application/json', '/guest');
    await run({ request, guestRequest, database, guestDatabase, messages });
  } finally {
    await new Promise(resolve => server.close(resolve));
  }
}

test('sends one VK message with the verified profile name, server time and configured peer', () => withApp(
  async ({ request, database, messages }) => {
    const response = await request();
    assert.equal(response.status, 200);
    assert.deepEqual(response.body, { ok: true, status: 'sent' });
    assert.deepEqual(database, [{
      p_session_hash: createHash('sha256').update(sessionToken).digest('hex'),
      p_event_id: payload.event_id, p_character_name: 'Marsello Nelson'
    }]);
    assert.deepEqual(messages, [{
      v: '5.199', access_token: 'vk_test_token', peer_id: '2000000001', random_id: '-42',
      message: '⚒️ Marsello_Nelson запустил PS версии 2.19 30/12, в 00:48 МСК'
    }]);
  },
  { vk: () => Response.json({ response: [{ peer_id: 2000000001, message_id: 0, conversation_message_id: 44 }] }) }
));

test('rejects missing authorization, disabled consent and malformed or extra fields without side effects', () => withApp(
  async ({ request, database, messages }) => {
    assert.equal((await request(payload, '')).status, 401);
    assert.equal((await request({ ...payload, consent: false })).status, 403);
    for (const patch of [
      { consent: 'true' }, { event_id: 'invalid' }, { binder_version: '2.19 promo' },
      { character_name: 'Marsello\nNelson' }, { character_name: 'Marsello' }, { hwid: 'extra' }
    ]) {
      assert.equal((await request({ ...payload, ...patch })).status, 400);
    }
    assert.equal((await request(payload, `Bearer ${sessionToken}`, 'text/plain')).status, 415);
    assert.equal(database.length, 0);
    assert.equal(messages.length, 0);
  }
));

test('a rejected session, mismatched profile and rate-limited account never call VK', () => {
  const outcomes = {
    'Expired Session': ['unauthorized', 401, null],
    'Other Character': ['character_mismatch', 403, null],
    'Rate Limited': ['rate_limited', 429, '30']
  };
  return withApp(async ({ request, messages }) => {
    for (const [character_name, [, status, retryAfter]] of Object.entries(outcomes)) {
      const response = await request({ ...payload, character_name });
      assert.equal(response.status, status);
      assert.equal(response.retryAfter, retryAfter);
    }
    assert.equal(messages.length, 0);
  }, {
    reserve: ({ p_character_name }) => ({
      status: outcomes[p_character_name][0], retry_after: 30
    })
  });
});

test('concurrent retries of the same reserved event send only one message', () => {
  const events = new Set();
  return withApp(async ({ request, messages }) => {
    const responses = await Promise.all([request(), request()]);
    assert.deepEqual(responses.map(response => response.body.status).sort(), ['duplicate', 'sent']);
    assert.equal(messages.length, 1);
  }, {
    reserve: ({ p_event_id }) => {
      if (events.has(p_event_id)) return { status: 'duplicate' };
      events.add(p_event_id);
      return reserved;
    }
  });
});

test('returns a sanitized VK error and skips an already reserved event', () => {
  let claimed = false;
  return withApp(async ({ request, messages }) => {
    const response = await request();
    assert.equal(response.status, 502);
    assert.deepEqual(response.body, { ok: false, error: 'VK delivery could not be confirmed', vk_error_code: 901 });
    assert.deepEqual((await request()).body, { ok: true, status: 'duplicate' });
    assert.equal(messages.length, 1);
  }, {
    reserve: () => {
      if (claimed) return { status: 'duplicate' };
      claimed = true;
      return reserved;
    },
    vk: () => Response.json({ error: { error_code: 901, request_params: [{ value: 'vk_test_token' }] } })
  });
});

test('VK transport failures are bounded and missing settings do not consume an event', async () => {
  await withApp(async ({ request }) => {
    const response = await request({ ...payload, event_id: randomUUID() });
    assert.equal(response.status, 502);
    assert.deepEqual(response.body, { ok: false, error: 'VK delivery could not be confirmed' });
  }, { vk: () => { throw new Error('connection failed'); } });

  await withApp(async ({ request, database, messages }) => {
    assert.equal((await request()).status, 503);
    assert.equal(database.length, 0);
    assert.equal(messages.length, 0);
  }, { env: { PS_VK_TOKEN: '' } });
});

test('guest launch accepts a nickname without authorization and marks it unverified', () => withApp(
  async ({ guestRequest, guestDatabase, database, messages }) => {
    const response = await guestRequest(payload);
    assert.equal(response.status, 200);
    assert.deepEqual(response.body, { ok: true, status: 'sent' });
    assert.equal(database.length, 0);
    assert.deepEqual(guestDatabase, [{
      p_event_id: payload.event_id, p_character_name: 'Marsello Nelson'
    }]);
    assert.equal(messages[0].message, '⚒️ Marsello_Nelson запустил PS версии 2.19 30/12, в 00:48 МСК (ник не подтверждён)');
  }
));

test('guest launches require consent and honor the guest quota', () => withApp(
  async ({ guestRequest, guestDatabase, messages }) => {
    assert.equal((await guestRequest({ ...payload, consent: false })).status, 403);
    assert.equal(guestDatabase.length, 0);
    const response = await guestRequest(payload);
    assert.equal(response.status, 429);
    assert.equal(response.retryAfter, '300');
    assert.equal(messages.length, 0);
  },
  { reserve: () => ({ status: 'rate_limited', retry_after: 300 }) }
));
