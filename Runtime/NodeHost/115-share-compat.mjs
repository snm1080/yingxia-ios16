import { createHash } from 'node:crypto';

// Serialized into one reviewed subscription revision. These functions retain
// its network/account/crypto bindings; only error transport/visibility changes.
export async function request115WithDiagnostics(dependencies, url, method="GET", headers=null, data=null, { signal } = {}) {
  const { httpRequest, httpsRequest, acquireInflightGate, releaseInflightGate } = dependencies;
  const urlp = new URL(url);
  await acquireInflightGate();
  let released = false;
  const releaseOnce = () => {
    if (released) return;
    released = true;
    try { releaseInflightGate(); } catch { /* noop */ }
  };
  try {
    return await new Promise((resolve, reject) => {
      const options = {
        hostname: urlp.hostname,
        path: `${urlp.pathname}${urlp.search}`,
        method: method,
        headers,
      };

      let settled = false, timer;
      let status = 0, contentType = '';
      const finish = (error, value) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        signal?.removeEventListener('abort', cancel);
        error ? reject(error) : resolve(value);
      };
      const failure = (stage, code) => Object.assign(new Error('115 share request failed'), {
        stage, httpStatus: status, contentType,
        transportCode: typeof code === 'string' && /^[A-Z0-9_]{1,64}$/.test(code) ? code : 'ERR_NETWORK',
      });
      const cancel = () => { finish(failure('request', 'ABORT_ERR')); req.destroy(); };
      const transport = urlp.protocol === 'https:' ? httpsRequest : httpRequest;
      const req = transport(options, (res) => {
        status = Number(res.statusCode) || 0;
        const mime = String(res.headers?.['content-type'] || '').split(';')[0].trim().toLowerCase();
        contentType = mime.length <= 128 && /^[a-z0-9.+-]+\/[a-z0-9.+-]+$/.test(mime) ? mime : '';
        const chunks = [];
        let bytes = 0;
        res.on("data", (chunk) => {
          if (settled) return;
          const part = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
          bytes += part.length;
          if (bytes > 256 * 1024) {
            finish(failure('response-limit', 'ERR_RESPONSE_TOO_LARGE'));
            res.destroy(); req.destroy();
            return;
          }
          chunks.push(part);
        });
        res.on('aborted', () => finish(failure('response-aborted', 'ECONNRESET')));
        res.on('error', error => finish(failure('response-aborted', error?.code)));
        res.on('close', () => { if (!res.complete) finish(failure('response-aborted', 'ECONNRESET')); });
        res.on("end", () => {
          if (settled) return;
          try {
            finish(null, { status, contentType, body: JSON.parse(Buffer.concat(chunks).toString('utf8')) });
          } catch {
            // Never reject with a raw HTML/JSON body: it may contain credentials.
            finish(failure('response-json', 'ERR_INVALID_JSON'));
          }
        });
      });
      req.on('error', error => finish(failure('request', error?.code)));
      const timeout = () => { finish(failure('request', 'ETIMEDOUT')); req.destroy(); };
      req.setTimeout(10000, timeout);
      timer = setTimeout(timeout, 10000);
      signal?.addEventListener('abort', cancel, { once: true });
      if (signal?.aborted) { cancel(); return; }

      if (data) {
        req.write(data);
      }
      req.end();
    });
  } finally {
    releaseOnce();
  }
}

export async function share115WithDiagnostics(dependencies, share_code, receive_code, file_id, cookie, options = {}) {
  const { request115, encrypt, decrypt, OWN_DOWN_UA, hostBridge } = dependencies;
  let httpStatus = 0, contentType = '';
  const failed = (stage, message, raw = {}, transportCode) => {
    const value = raw.errno ?? raw.errcode ?? raw.code ?? (typeof raw.error === 'number' ? raw.error : undefined);
    const apiCode = value !== undefined && /^-?\d{1,16}$/.test(String(value)) ? String(value) : undefined;
    let safe = String(message || '115 分享取流失败');
    for (const item of String(cookie || '').split(';')) {
      const index = item.indexOf('=');
      const secret = index >= 0 ? item.slice(index + 1).trim() : '';
      if (secret.length >= 4) safe = safe.split(secret).join('[已隐藏]');
    }
    safe = safe.replace(/https?:\/\/[^\s"'<>]+/gi, '[地址已隐藏]')
      .replace(/\b(?:UID|CID|SEID|cookie|token|authorization)\s*[=:]\s*[^;\s,]+/gi, '[凭据已隐藏]')
      .replace(/[A-Za-z0-9_+/=-]{32,}/g, '[已隐藏]').slice(0, 240);
    const diagnostic = { provider: '115', stage, httpStatus, contentType,
      ...(apiCode ? { apiCode } : {}), ...(transportCode ? { transportCode } : {}) };
    const codes = [httpStatus ? `HTTP ${httpStatus}` : '', apiCode ? `错误码 ${apiCode}` : '', transportCode || ''].filter(Boolean);
    const msg = `${safe}${codes.length ? `（${codes.join('；')}）` : ''}`;
    console.warn('[115 share][down]', JSON.stringify(diagnostic));
    return options.legacyString ? null : { url: '', msg, diagnostic };
  };
  if (!cookie) return failed('cookie', '115 Cookie 缺失');
  if (!share_code || !receive_code || !file_id) return failed('parameters', '115 分享播放参数错误');
  try {
    const data = `data=${encodeURIComponent(
      encrypt(`{"share_code":"${share_code}","receive_code":"${receive_code}","file_id":"${file_id}"}`)
    )}`;

    const transport = await request115(
      "https://proapi.115.com/app/share/downurl",
      "POST",
      {
        "Content-Type": "application/x-www-form-urlencoded",
        "Content-Length": Buffer.byteLength(data),
        "Cookie": cookie,
        "User-Agent": OWN_DOWN_UA,
        "Referer": "https://115.com/",
        "Origin": "https://115.com",
      },
      data, { signal: options.signal }
    );
    httpStatus = transport.status; contentType = transport.contentType;
    const response = transport.body;
    const apiMessage = response && typeof response === 'object'
      ? [response.error, response.msg, response.message, response.error_msg].find(value => typeof value === 'string' && value.trim()) : '';
    if (httpStatus < 200 || httpStatus >= 300) return failed('http', apiMessage || '115 分享接口 HTTP 请求失败', response || {});
    if (response?.error || response?.state === false || response?.state === 0) {
      if (apiMessage?.includes("登录")) {
        hostBridge.toast('115盘登录失败，请前往【配置】站源进行配置', { duration: 5 });
      }
      return failed('business', apiMessage || '115 分享接口拒绝请求', response);
    }
    if (!response || typeof response !== 'object') {
      return failed('response-data', '115 分享接口响应异常');
    }
    if (!response.data) {
      return failed('response-data', apiMessage || '115 分享接口未返回 data 字段', response);
    }
    let resData;
    try { resData = JSON.parse(decrypt(response.data)); }
    catch { return failed('decrypt', '115 分享响应解密失败', response); }
    const firstKey = resData && typeof resData === 'object' ? Object.keys(resData).find((key) => /^\d+$/.test(key)) : '';
    const entry = firstKey ? resData[firstKey] : resData;
    const directUrl = entry?.url?.url || resData?.url?.url || '';
    if (!directUrl) {
      return failed('download-url', resData?.error || '115 未返回下载地址', resData || {});
    }
    const result = {
      url: directUrl,
      cookie,
      fileId: firstKey || String(entry?.file_id || entry?.fid || file_id || ''),
      fileName: String(entry?.file_name || entry?.name || ''),
      fileSize: Number(entry?.file_size || entry?.size || 0),
      pickCode: String(entry?.pick_code || entry?.pickcode || entry?.pc || ''),
      sha1: String(entry?.sha1 || entry?.sha || entry?.file_sha1 || '').toLowerCase(),
    };
    return options.legacyString ? directUrl : result;
  } catch (err) {
    httpStatus = Number(err?.httpStatus) || 0;
    contentType = err?.contentType || '';
    const stage = err?.stage || 'request';
    const transportCode = /^[A-Z0-9_]{1,64}$/.test(String(err?.transportCode || '')) ? err.transportCode : 'ERR_NETWORK';
    const message = transportCode === 'ETIMEDOUT' ? '115 分享请求超时'
      : transportCode === 'ABORT_ERR' ? '115 分享请求已取消'
      : stage === 'response-json' ? '115 分享接口返回非 JSON 响应'
      : stage === 'response-limit' ? '115 分享接口响应过大'
      : stage === 'response-aborted' ? '115 分享响应中断' : '115 分享网络请求失败';
    return failed(stage, message, {}, transportCode);
  }
}

export const supported115ShareBundleHash = '859dde7536c49ac68bef1fdda220aed30de2c966a72279258ac204b4ea13ab6c';
const functions = [
  {
    "name": "M1a",
    "length": 537,
    "sha256": "e47e8a6e62f713a13f9d950b1a456539a9c9c1ba41f8e356e5c7ed86656fc546"
  },
  {
    "name": "fZe",
    "length": 1625,
    "sha256": "69bd85e9c8e90cfadc8f9842875a3d58539a30ac3841bab7d6b5e92c909797d2"
  },
  {
    "name": "uxe",
    "length": 1968,
    "sha256": "95ff46b798e210b2094ea7916f8bc94f1c8ad4955e4af92a3d30b791ca8c979f"
  }
];

export function adapt115ShareDiagnostics(original, source = original) {
  if (createHash('sha256').update(original).digest('hex') !== supported115ShareBundleHash)
    return { source, applied: false };
  const replacements = [];
  for (const { name, length, sha256 } of functions) {
    const marker = `async function ${name}(`;
    const index = source.indexOf(marker);
    if (index < 0 || source.indexOf(marker, index + marker.length) >= 0) return { source, applied: false };
    const before = source.slice(index, index + length);
    if (createHash('sha256').update(before).digest('hex') !== sha256) return { source, applied: false };
    let after;
    if (name === 'M1a') {
      after = `async function M1a(...args){return (${request115WithDiagnostics.toString()})({httpRequest:sTr.request,httpsRequest:oTr.request,acquireInflightGate:qqe,releaseInflightGate:Wqe},...args)}`;
    } else if (name === 'uxe') {
      after = `async function uxe(...args){return (${share115WithDiagnostics.toString()})({request115:M1a,encrypt:fTr,decrypt:pTr,OWN_DOWN_UA:uK,hostBridge:Ka},...args)}`;
    } else {
      const call = String.raw`u=await gTr(i,s,o,n);if(!u)return an("115 \u83B7\u53D6\u64AD\u653E\u94FE\u63A5\u5931\u8D25");`;
      if (before.split(call).length !== 2 || before.includes('__yx115Download')) return { source, applied: false };
      after = before.replace(call, String.raw`__yx115Download=await uxe(i,s,o,n),u=__yx115Download.url;if(!u)return an(__yx115Download.msg||"115 \u83B7\u53D6\u64AD\u653E\u94FE\u63A5\u5931\u8D25",{diagnostic:__yx115Download.diagnostic});`);
    }
    replacements.push({ index, length, after });
  }
  // Verify every old function before changing any bytes. Offsets are measured
  // in the composed source, so earlier independent adapters remain intact.
  for (const { index, length, after } of replacements.sort((a, b) => b.index - a.index))
    source = source.slice(0, index) + after + source.slice(index + length);
  return { source, applied: true };
}
