import { normalizePlayResult, normalizeHeaders } from './parity/lib/playback.mjs';

// Keep the desktop normalizer intact. Mobile additionally carries companion
// track headers and the source's transport hints through the native boundary.
function payload(input) {
  let value = input;
  for (let depth = 0; depth < 4; depth++) {
    if (typeof value === 'string') {
      try { value = JSON.parse(value); } catch { return { url: value }; }
    }
    if (Array.isArray(value)) value = value[0];
    let nested;
    for (const name of ['data', 'result', 'play']) {
      let candidate = value?.[name];
      if (typeof candidate === 'string') {
        try { candidate = JSON.parse(candidate); } catch { continue; }
      }
      if (Array.isArray(candidate) && candidate.length) {
        const urls = candidate.every(item => item && typeof item === 'object' &&
          ['url', 'urls', 'play_url', 'playUrl', 'link', 'src', 'm3u8'].some(key => item[key] !== undefined));
        nested = urls || typeof candidate[0] !== 'object' ? { url: value.url ?? candidate } : candidate[0];
        break;
      }
      if (candidate && typeof candidate === 'object') { nested = candidate; break; }
    }
    if (!nested) break;
    // Remove consumed outer wrappers before merging: inner wrapper fields are
    // the next layer, not stale aliases of the layer already visited.
    const outer = { ...value };
    for (const name of ['data', 'result', 'play']) delete outer[name];
    value = { ...outer, ...nested };
  }
  return value || {};
}

// Keep the source worker available between /play and the player's first read.
// Sources can return one URL, name/URL pairs, named qualities or separate audio.
export function usesBundlePlayback(input, ports) {
  const result = payload(input);
  const addresses = ['url', 'urls', 'play_url', 'playUrl', 'link', 'src', 'm3u8', 'audio', 'audioUrl', 'audio_url'];
  function owned(value) {
    if (Array.isArray(value)) return value.some(owned);
    if (value && typeof value === 'object') {
      const keys = addresses.filter(key => Object.hasOwn(value, key));
      return keys.length ? keys.some(key => owned(value[key])) : Object.values(value).some(item => typeof item === 'string' && owned(item));
    }
    if (typeof value !== 'string' || !/^https?:\/\/(?:127\.0\.0\.1|localhost|\[::1\]):/i.test(value)) return false;
    try { return ports.includes(Number(new URL(value).port)); } catch { return false; }
  }
  return addresses.some(key => owned(result[key])) || ['audio', 'audioUrl', 'audio_url'].some(key => owned(result.extra?.[key]));
}

export async function normalizeMobilePlayback(params, signal) {
  signal?.throwIfAborted();
  const raw = payload(params.result), extra = raw.extra || {};
  let baseURL = params.baseURL;
  // Bundle proxy origins differ from the control server and from the original
  // subscription URL. Recognize their own origin without rewriting signed URLs.
  const first = typeof raw.url === 'string' ? raw.url : Array.isArray(raw.url) ? raw.url.find(x => typeof x === 'string' && /^https?:/.test(x)) : '';
  try { const u = new URL(first); if (['127.0.0.1', 'localhost'].includes(u.hostname)) baseURL = u.origin; } catch {}
  const session = normalizePlayResult(raw, { baseUrl: baseURL, title: params.title, episodeName: params.episodeName, request: params.request });
  // The subscription's live route is known before an extensionless HTTP/FLV
  // dispatcher can enter playback.prepare and its finite-file cache.
  if (params.isLive === true || params.request?.isLive === true) session.isLive = true;
  const audioHeaders = normalizeHeaders(raw.audioHeaders || raw.audio_header || extra.audioHeaders);
  session.qualities = session.qualities.map(quality => ({ ...quality, audioUrl: quality.audioUrl || session.audioUrl,
    audioHeaders: { ...quality.headers, ...audioHeaders, ...quality.audioHeaders } }));
  const threads = Number(raw.threads ?? raw.thread ?? raw.threadCount ?? extra.threads ?? extra.thread);
  session.threadCount = Number.isSafeInteger(threads) && threads > 0 ? threads : null;
  session.proxy = typeof raw.proxy === 'string' ? raw.proxy : typeof extra.proxy === 'string' ? extra.proxy : '';
  signal?.throwIfAborted();
  return session;
}
