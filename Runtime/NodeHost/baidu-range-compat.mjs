import { createHash } from 'node:crypto';

// Error visibility for one verified subscription revision. Account/URL/byte ownership remains with the source.
export function baiduRangeStreamWithDiagnostics(dependencies, inReq, outResp, size, options) {
  const { PassThrough, Readable, once, req, parseRangeHeader } = dependencies;
  const head = inReq.method === 'HEAD';
  const range = head ? null : inReq.headers.range;
  const parsed = range ? parseRangeHeader(range, size) : { start: 0, end: size - 1 };
  if (!parsed || parsed.unsatisfied) {
    return outResp.code(416).headers({ 'content-range': `bytes */${size}`, 'accept-ranges': 'bytes' }).send();
  }
  const { start, end } = parsed;
  outResp.code(range ? 206 : 200).headers({
    'accept-ranges': 'bytes', 'cache-control': 'no-store',
    'content-length': String(end - start + 1),
    ...(range ? { 'content-range': `bytes ${start}-${end}/${size}` } : {}),
  });
  // Fastify's automatic HEAD hook overwrites Content-Length for an undefined
  // payload. An empty stream preserves the known length without fetching data.
  if (head) return outResp.send(Readable.from([]));

  const controller = new AbortController();
  const active = new Set();
  const abortError = () => Object.assign(new Error('百度播放请求已取消'), { name: 'AbortError' });
  let stream;
  const stop = () => {
    controller.abort();
    for (const entry of active) entry.cancel();
  };
  const cancel = () => {
    stop();
    stream?.destroy();
  };
  inReq.raw?.once?.('aborted', cancel);
  outResp.raw?.once?.('close', cancel);
  const detach = () => {
    inReq.raw?.removeListener?.('aborted', cancel);
    outResp.raw?.removeListener?.('close', cancel);
  };
  if (inReq.raw?.aborted || outResp.raw?.destroyed) { cancel(); detach(); return; }

  const chunkSize = options.chunkSize;
  const poolSize = Math.max(1, Math.min(options.poolSize, Math.floor(options.maxCacheBytes / chunkSize)));
  const initialSize = Math.min(chunkSize, options.initialChunkSize);
  const startupPool = Math.min(poolSize, options.startupPoolSize);
  const maxAttempts = 4;
  const safeError = (status, code, serviceCode) => {
    const denied = code === 'BAIDU_DLNA_ACCESS_DENIED';
    return Object.assign(new Error(denied
      ? '百度拒绝此资源的 DLNA 读取（403 / 31329），请检查网盘授权或使用其他可用线路。'
      : `百度分段读取失败（HTTP ${status}），请重新播放或切换线路。`),
    { statusCode: status, code, ...(serviceCode ? { serviceCode } : {}) });
  };

  function open(from, to) {
    const output = new PassThrough({ highWaterMark: to - from + 1 });
    // Prefetch can fail before the ordered reader attaches its iterator.
    output.on('error', () => {});
    const local = new AbortController();
    let response;
    const entry = {
      from, to, output,
      cancel() { local.abort(); response?.data?.destroy(); output.destroy(abortError()); },
    };
    active.add(entry);
    output.once('close', () => {
      active.delete(entry);
      local.abort();
      response?.data?.destroy();
    });
    (async () => {
      let cursor = from;
      for (let attempt = 0; cursor <= to; attempt++) {
        let source, released = false;
        const release = async (result) => {
          if (released) return;
          released = true;
          await source?.release?.(result);
        };
        const requestStart = cursor;
        try {
          controller.signal.throwIfAborted();
          source = await options.resolveUrl();
          controller.signal.throwIfAborted();
          response = await req.get(source.url, {
            responseType: 'stream', signal: local.signal, timeout: options.timeout,
            validateStatus: () => true, maxContentLength: Infinity, maxBodyLength: Infinity,
            headers: { ...source.headers, Range: `bytes=${requestStart}-${to}`, 'Accept-Encoding': 'identity' },
          });
          controller.signal.throwIfAborted();
          const contentRange = /^bytes (\d+)-(\d+)\/(\d+)$/i.exec(String(response.headers['content-range'] || ''));
          const length = response.headers['content-length'];
          if (response.status >= 400) {
            // Only inspect a bounded error prefix. Raw response text and
            // authentication/signed addresses never leave this source.
            let body = Buffer.alloc(0);
            if (response.status === 403) {
              try {
                for await (const bytes of response.data) {
                  body = Buffer.concat([body, Buffer.from(bytes).subarray(0, 4096 - body.length)]);
                  if (body.length >= 4096) break;
                }
              } catch {
                controller.signal.throwIfAborted();
                // Keep the established HTTP status even if its optional
                // error description is truncated. Incomplete JSON cannot
                // establish a service-specific denial.
                body = Buffer.alloc(0);
              }
            }
            let serviceCode;
            try { serviceCode = JSON.parse(body.toString('utf8')).error_code; } catch {}
            if (response.status === 403 && Number(serviceCode) === 31329)
              throw safeError(403, 'BAIDU_DLNA_ACCESS_DENIED', 31329);
            throw safeError(response.status, 'BAIDU_UPSTREAM_HTTP');
          }
          if (response.status !== 206 || !contentRange || Number(contentRange[1]) !== requestStart
            || Number(contentRange[2]) !== to || Number(contentRange[3]) !== size
            || (length !== undefined && Number(length) !== to - requestStart + 1)) {
            throw safeError(502, 'BAIDU_INVALID_RANGE');
          }
          for await (const bytes of response.data) {
            controller.signal.throwIfAborted();
            if (cursor + bytes.length > to + 1) throw new Error('百度分段响应过长');
            cursor += bytes.length;
            if (!output.write(bytes)) await once(output, 'drain', { signal: local.signal });
          }
          if (cursor !== to + 1) throw new Error('百度分段响应不完整');
          await release({ ok: true, status: response.status, bytes: cursor - requestStart,
            responseUrl: response.request?.res?.responseUrl || source.url,
            canceled: controller.signal.aborted });
        } catch (error) {
          const canceled = controller.signal.aborted;
          response?.data?.destroy();
          await release({ ok: false, status: error.statusCode || response?.status || 0, canceled }).catch(() => {});
          if (canceled) throw abortError();
          if (error.code === 'BAIDU_DLNA_ACCESS_DENIED') throw error;
          if (cursor <= to && attempt + 1 >= maxAttempts)
            throw ['BAIDU_UPSTREAM_HTTP', 'BAIDU_INVALID_RANGE'].includes(error.code)
              ? error : safeError(502, 'BAIDU_RANGE_READ_FAILED');
          // Keep already written bytes in the bounded stream, including bytes
          // awaiting the ordered reader. Resume only the remaining suffix.
        }
      }
      output.end();
    })().catch(error => {
      local.abort();
      // Raw Axios errors carry account headers and signed URLs.
      output.destroy(controller.signal.aborted ? abortError()
        : ['BAIDU_DLNA_ACCESS_DENIED', 'BAIDU_UPSTREAM_HTTP', 'BAIDU_INVALID_RANGE', 'BAIDU_RANGE_READ_FAILED'].includes(error.code)
          ? error : safeError(502, 'BAIDU_RANGE_READ_FAILED'));
    });
    return entry;
  }

  async function* read() {
    const queue = [];
    let next = start, first = true, window = startupPool;
    const fill = () => {
      while (!controller.signal.aborted && queue.length < window && next <= end) {
        const last = Math.min(end, next + (first ? initialSize : chunkSize) - 1);
        first = false;
        queue.push(open(next, last));
        next = last + 1;
      }
    };
    try {
      fill();
      while (queue.length) {
        const entry = queue[0];
        for await (const bytes of entry.output) {
          controller.signal.throwIfAborted();
          yield bytes;
        }
        queue.shift();
        window = poolSize;
        fill();
      }
    } finally {
      stop();
      detach();
    }
  }
  stream = Readable.from(read(), { objectMode: false, highWaterMark: 64 * 1024 });
  // Readable.from may wait for a pending iterator.next() before emitting close.
  // Abort that pending read synchronously, including direct stream.destroy().
  const destroy = stream._destroy;
  stream._destroy = function (error, callback) {
    stop();
    detach();
    destroy.call(this, error, callback);
  };
  stream.once('close', () => { cancel(); detach(); });
  return stream;
}
const bundleHash = '859dde7536c49ac68bef1fdda220aed30de2c966a72279258ac204b4ea13ab6c';
const methodHash = '0f6c00b485c00ef5cf36ce95e1658a04792a7e0baeef34457705b6e55233a8e8';
const methodLength = 3324;
export function adaptBaiduRangeDiagnostics(original, source = original) {
  if (createHash('sha256').update(original).digest('hex') !== bundleHash) return { source, applied: false };
  const marker = 'function xNr(';
  const start = source.indexOf(marker);
  if (start < 0 || source.indexOf(marker, start + marker.length) >= 0) return { source, applied: false };
  const before = source.slice(start, start + methodLength);
  if (createHash('sha256').update(before).digest('hex') !== methodHash) return { source, applied: false };
  const after = 'function xNr(e,t,r,n){return (' + baiduRangeStreamWithDiagnostics.toString()
    + ')({PassThrough:TG.PassThrough,Readable:TG.Readable,once:lNr.once,req:Ge,parseRangeHeader:Zs},e,t,r,n)}';
  return { source: source.slice(0, start) + after + source.slice(start + methodLength), applied: true };
}
