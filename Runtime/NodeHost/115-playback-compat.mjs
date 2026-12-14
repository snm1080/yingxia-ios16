import { createHash } from 'node:crypto';

export const supported115PlaybackBundleHash = '859dde7536c49ac68bef1fdda220aed30de2c966a72279258ac204b4ea13ab6c';
const targetFunction = {
  name: 'VKr',
  length: 3055,
  sha256: 'ce66f7db1f056f37ae1479032d6ab65ef196f5ede4d6fdda122ab577ad529396',
};

// Serialized into one verified subscription revision. Keeps the subscription's
// own auth/transport/range primitives, adds short-lived per-account download
// source caching with immediate eviction on 401/403/410 retries, and enlarges
// chunk/buffer sizes so Blu-ray ISO page reads and 16-64 MiB windows sustain
// full throughput without repeated downurl RTTs or 256 KiB backpressure stalls.
export async function proxy115OwnFileOptimized(deps, inReq, outResp, options = {}) {
  const {
    getCache, getOwnDownload, waitForDownload, OWN_DOWN_UA, req,
    CONTENT_TYPES, parseRangeHeader, Readable, createRangeStream, cacheStore,
  } = deps;
  const TTL_MS = 120 * 1000;
  const MAX_ENTRIES = 32;
  const pickCode = String(options.pickCode || '').trim();
  const mode = String(options.mode || 'down');
  if (!pickCode || !['down', 'subt'].includes(mode)) return outResp.code(400).send('115播放参数错误');
  outResp.headers({
    'Access-Control-Allow-Origin': '*',
    'Access-Control-Allow-Headers': 'Range, Content-Type',
    'Access-Control-Expose-Headers': 'Content-Length, Content-Range, Accept-Ranges',
    'Cache-Control': 'no-store',
  });

  const controller = new AbortController();
  const cancel = () => controller.abort();
  inReq.raw?.once?.('aborted', cancel);
  outResp.raw?.once?.('close', cancel);
  if (inReq.raw?.aborted || outResp.raw?.destroyed) cancel();
  let stream;
  const finish = () => {
    cancel();
    inReq.raw?.removeListener?.('aborted', cancel);
    outResp.raw?.removeListener?.('close', cancel);
  };
  const resolver = options.resolveDownload || getOwnDownload;
  let store = cacheStore.get(resolver);
  if (!store) {
    store = { entries: new Map(), flights: new Map() };
    cacheStore.set(resolver, store);
  }
  let source;
  const resolveSource = async (context = {}) => {
    controller.signal.throwIfAborted();
    const cookie = await getCache(inReq.server);
    controller.signal.throwIfAborted();
    const cacheKey = `${cookie || ''}\0${pickCode}`;
    if (context.attempt && context.previousSource) {
      if (source === context.previousSource) source = null;
      if (store.entries.get(cacheKey)?.source === context.previousSource) store.entries.delete(cacheKey);
    }
    if (source && (!context.attempt || source !== context.previousSource)) return source;
    const now = Date.now();
    const cached = store.entries.get(cacheKey);
    if (cached) {
      if (cached.expiresAt > now) {
        store.entries.delete(cacheKey);
        store.entries.set(cacheKey, cached);
        source = cached.source;
        return source;
      }
      store.entries.delete(cacheKey);
    }
    let flight = store.flights.get(cacheKey);
    if (!flight) {
      const flightController = new AbortController();
      flight = { controller: flightController, waiters: 0, settled: false, promise: null };
      flight.promise = (async () => {
        const download = await waitForDownload(
          resolver(cookie, pickCode, { signal: flightController.signal }),
          flightController.signal,
        );
        flightController.signal.throwIfAborted();
        if (!download?.url) throw new Error('115未返回下载地址');
        const resolved = {
          url: download.url,
          fileSize: Number(download.fileSize || 0),
          headers: {
            'User-Agent': OWN_DOWN_UA,
            Cookie: download.cookie || cookie,
            Referer: 'https://115.com/',
            Origin: 'https://115.com',
          },
        };
        const stamped = Date.now();
        for (const [k, entry] of store.entries) {
          if (entry.expiresAt <= stamped) store.entries.delete(k);
        }
        while (store.entries.size >= MAX_ENTRIES) {
          const oldest = store.entries.keys().next().value;
          if (oldest === undefined) break;
          store.entries.delete(oldest);
        }
        store.entries.set(cacheKey, { source: resolved, expiresAt: stamped + TTL_MS });
        return resolved;
      })().finally(() => {
        flight.settled = true;
        if (store.flights.get(cacheKey) === flight) store.flights.delete(cacheKey);
      });
      flight.promise.catch(() => {});
      store.flights.set(cacheKey, flight);
    }
    flight.waiters++;
    try {
      source = await waitForDownload(flight.promise, controller.signal);
      return source;
    } finally {
      flight.waiters--;
      if (flight.waiters === 0 && !flight.settled) flight.controller.abort();
    }
  };
  const fetchCurrent = async (requestOptions) => {
    for (let attempt = 0; attempt < 2; attempt++) {
      const current = await resolveSource();
      const response = await req.get(current.url, {
        ...requestOptions, signal: controller.signal, timeout: 15000,
        maxRedirects: 5, validateStatus: () => true,
        headers: { ...current.headers, ...requestOptions.headers, 'Accept-Encoding': 'identity' },
      });
      if (![401, 403, 410].includes(response.status) || attempt) return response;
      response.data?.destroy?.();
      await resolveSource({ attempt: 1, previousSource: current });
    }
  };

  try {
    const ext = String(options.fileName || '').split('.').pop().toLowerCase();
    if (mode === 'subt') {
      const response = await fetchCurrent({ responseType: 'arraybuffer', maxContentLength: 8 * 1024 * 1024 });
      if (response.status !== 200) return outResp.code(response.status >= 400 ? response.status : 502).send('115字幕读取失败');
      outResp.header('Content-Type', CONTENT_TYPES[ext] || 'text/plain; charset=utf-8');
      return response.data;
    }

    let size = Number(options.fileSize || 0);
    if (!Number.isSafeInteger(size) || size <= 0) size = (await resolveSource()).fileSize;
    if (!Number.isSafeInteger(size) || size <= 0) {
      const response = await fetchCurrent({ responseType: 'stream', headers: { Range: 'bytes=0-0' } });
      response.data?.destroy?.();
      const match = /^bytes 0-0\/(\d+)$/i.exec(String(response.headers?.['content-range'] || ''));
      if (response.status !== 206 || !match) throw new Error('115文件大小探测失败');
      size = Number(match[1]);
    }
    if (!Number.isSafeInteger(size) || size <= 0) throw new Error('115文件大小无效');
    const range = String(inReq.headers?.range || '');
    const parsed = range ? parseRangeHeader(range, size) : { start: 0, end: size - 1 };
    if (!parsed || parsed.unsatisfied) {
      return outResp.code(416).headers({ 'Content-Range': `bytes */${size}`, 'Accept-Ranges': 'bytes' }).send();
    }
    outResp.code(range ? 206 : 200).headers({
      'Accept-Ranges': 'bytes',
      'Content-Type': CONTENT_TYPES[ext] || 'application/octet-stream',
      'Content-Length': String(parsed.end - parsed.start + 1),
      ...(range ? { 'Content-Range': `bytes ${parsed.start}-${parsed.end}/${size}` } : {}),
    });
    if (inReq.method === 'HEAD') return Readable.from([]);
    const length = parsed.end - parsed.start + 1;
    const discRange = ext === 'iso' && /^bytes=\d+-\d+$/i.test(range) &&
      length >= 1024 * 1024 && length <= 64 * 1024 * 1024;
    const chunkSize = 4 * 1024 * 1024;
    stream = createRangeStream({
      ...parsed, size, signal: controller.signal, label: '115',
      chunkSize, initialChunkSize: discRange ? Math.min(length, chunkSize) : 128 * 1024,
      poolSize: 2, bufferSize: 2 * 1024 * 1024, prefetchAfterBytes: 1,
      maxAttempts: 3, requestOptions: { timeout: 15000 }, resolveSource,
    });
    stream.once('close', finish);
    return stream;
  } catch (_) {
    if (controller.signal.aborted) return;
    return outResp.code(502).send('115播放请求失败，请重试');
  } finally {
    if (!stream) finish();
  }
}

export function adapt115Playback(original, source = original, hash = createHash('sha256').update(original).digest('hex')) {
  if (hash !== supported115PlaybackBundleHash) return { source, applied: false };
  const marker = `async function ${targetFunction.name}(`;
  const index = source.indexOf(marker);
  if (index < 0 || source.indexOf(marker, index + marker.length) >= 0) return { source, applied: false };
  const before = source.slice(index, index + targetFunction.length);
  if (createHash('sha256').update(before).digest('hex') !== targetFunction.sha256) return { source, applied: false };
  const after = `async function VKr(...args){return (${proxy115OwnFileOptimized.toString()})({getCache:Qo,getOwnDownload:typeof pZe==="function"?pZe:null,waitForDownload:RWa,OWN_DOWN_UA:uK,req:Ge,CONTENT_TYPES:$Kr,parseRangeHeader:Zs,Readable:jKr.Readable,createRangeStream:h1,cacheStore:VKr.__yxCache||(VKr.__yxCache=new WeakMap())},...args)}`;
  return { source: source.slice(0, index) + after + source.slice(index + targetFunction.length), applied: true };
}
