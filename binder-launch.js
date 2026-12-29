import { createHash } from 'node:crypto';

const eventIdPattern = /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/i;
const namePattern = /^[\p{L}\p{N}]+(?:[ '-][\p{L}\p{N}]+)+$/u;
const versionPattern = /^\d{1,4}\.\d{1,4}(?:\.\d{1,4})?$/;
const fields = ['character_name', 'binder_version', 'event_id', 'consent'];
const moscowDate = new Intl.DateTimeFormat('en-GB', {
  timeZone: 'Europe/Moscow', day: '2-digit', month: '2-digit'
});
const moscowTime = new Intl.DateTimeFormat('ru-RU', {
  timeZone: 'Europe/Moscow', hour: '2-digit', minute: '2-digit', hourCycle: 'h23'
});

function normalizeName(value) {
  return value.trim().replace(/[ _]+/g, ' ');
}

async function sendLaunchToVk({ fetchImpl, token, peerId, reservation, version, guest }) {
  const acceptedAt = new Date(reservation.accepted_at);
  const nickname = reservation.character_name.replaceAll(' ', '_');
  const verification = guest ? ' (ник не подтверждён)' : '';
  const message = `⚒️ ${nickname} запустил PS версии ${version} ${moscowDate.format(acceptedAt)}, в ${moscowTime.format(acceptedAt)} МСК${verification}`;
  const response = await fetchImpl('https://api.vk.com/method/messages.send', {
    method: 'POST',
    body: new URLSearchParams({
      v: '5.199',
      access_token: token,
      peer_id: peerId,
      random_id: String(reservation.random_id),
      message
    }),
    redirect: 'error',
    signal: AbortSignal.timeout(4500)
  });
  const data = await response.json().catch(() => null);
  const entry = Array.isArray(data?.response)
    ? data.response.find(item => String(item?.peer_id) === peerId)
    : null;
  const code = data?.error?.error_code ?? entry?.error?.error_code;
  const sent = response.ok && !data?.error && (
    (Number.isSafeInteger(data?.response) && data.response > 0) ||
    (entry && !entry.error && (entry.message_id > 0 || entry.conversation_message_id > 0))
  );
  return { sent, status: response.status, code: Number.isInteger(code) ? code : undefined };
}

export function createBinderLaunchHandler({ env, fetchImpl, rpc, bodyJson, tokenFrom, send, HttpError, guest = false }) {
  let pending = 0;

  return async (req, res) => {
    const token = guest ? null : tokenFrom(req);
    const input = await bodyJson(req, 1024);
    const { character_name: name, binder_version: version, event_id: id, consent } = input;
    const characterName = typeof name === 'string' && name.length <= 64 ? normalizeName(name) : '';
    if (Object.keys(input).some(key => !fields.includes(key)) ||
        !namePattern.test(characterName) || typeof version !== 'string' || !versionPattern.test(version) ||
        typeof id !== 'string' || !eventIdPattern.test(id) || typeof consent !== 'boolean') {
      throw new HttpError(400, 'Invalid binder launch payload');
    }
    if (!consent) throw new HttpError(403, 'Launch statistics consent required');

    const vkToken = env.PS_VK_TOKEN?.trim();
    const peerId = env.PS_VK_PEER_ID?.trim();
    if (!vkToken || !peerId || !/^-?[1-9]\d{0,14}$/.test(peerId)) {
      console.warn('[binder-launch] VK configuration unavailable');
      throw new HttpError(503, 'Launch notifications unavailable');
    }
    if (pending >= (guest ? 4 : 16)) {
      res.setHeader('Retry-After', '60');
      throw new HttpError(429, 'Too many launch requests');
    }

    pending++;
    try {
      const event = { p_event_id: id, p_character_name: characterName };
      const reservation = guest
        ? await rpc('pd_reserve_guest_binder_launch', event)
        : await rpc('pd_reserve_binder_launch', {
          ...event, p_session_hash: createHash('sha256').update(token).digest('hex')
        });
      switch (reservation?.status) {
        case 'unauthorized':
          throw new HttpError(401, 'Session expired');
        case 'character_mismatch':
          throw new HttpError(403, 'Character does not match the World Script profile');
        case 'duplicate':
          return send(res, 200, { ok: true, status: 'duplicate' });
        case 'rate_limited':
          res.setHeader('Retry-After', String(reservation.retry_after));
          throw new HttpError(429, 'Too many launch requests');
        case 'reserved':
          break;
        default:
          throw new HttpError(503, 'Launch notifications unavailable');
      }

      const delivery = await sendLaunchToVk({ fetchImpl, token: vkToken, peerId, reservation, version, guest })
        .catch(() => null);
      if (!delivery?.sent) {
        console.warn('[binder-launch] VK delivery failed', {
          httpStatus: delivery?.status, vkCode: delivery?.code
        });
        return send(res, 502, {
          ok: false, error: 'VK delivery could not be confirmed',
          ...(delivery?.code !== undefined ? { vk_error_code: delivery.code } : {})
        });
      }
      console.info('[binder-launch] VK delivery confirmed');
      return send(res, 200, { ok: true, status: 'sent' });
    } finally {
      pending--;
    }
  };
}
