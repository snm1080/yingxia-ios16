import { createHash } from 'node:crypto';

async function check115ED2KTask({ get, headers, parseLink }, target, signal) {
  signal?.throwIfAborted();
  const budget = Date.now() + 4000;
  for (let page = 1; page <= 3 && Date.now() < budget; page++) {
    let response;
    try {
      response = await get('https://115.com/web/lixian/?ct=lixian&ac=task_lists&page=' + page, {
        headers, signal, timeout: Math.max(1, budget - Date.now()), maxRedirects: 0,
      });
    } catch (error) {
      signal?.throwIfAborted();
      if (['ERR_CANCELED', 'ABORT_ERR', 'API_CANCELLED'].includes(error?.code)) throw error;
      return null;
    }
    signal?.throwIfAborted();
    const body = response?.data, result = body?.data?.tasks ? body.data : body;
    if (response.status !== 200 || ![true, 1].includes(body?.state) || !Array.isArray(result?.tasks)) return null;
    for (const row of result.tasks) {
      const raw = String(row?.url || row?.source_url || row?.ed2k_url || row?.ed2k || '').trim();
      let address = raw;
      if (/^ed2k%3a/i.test(raw)) { try { address = decodeURIComponent(raw); } catch { continue; } }
      const link = parseLink(address);
      const explicit = String(row?.md4 || row?.ed2k_hash || '').toLowerCase();
      if (link ? link.hash !== target.hash || link.size !== target.size
        : explicit !== target.hash || Number(row?.size ?? row?.file_size) !== target.size) continue;
      if (explicit && explicit !== target.hash) continue;
      const status = Number(row.status);
      if (![0, 1, 2].includes(status)) continue;
      return { complete: status === 2 && Number(row.percentDone ?? row.percent_done ?? row.percent) === 100,
        fileID: String(row.file_id || ''), pick: String(row.pick_code || row.pc || '') };
    }
    if (page >= (Number(result.page_count ?? body.page_count) || 1)) break;
  }
  return null;
}

async function confirm115ED2KFile({ download, get, ua, isMedia }, target, fileID, pick, signal) {
  signal?.throwIfAborted();
  if (!/^[1-9]\d*$/.test(fileID) || !/^[\w-]+$/.test(pick)) return null;
  const file = await download(pick, { signal });
  signal?.throwIfAborted();
  if (!file?.url || file.pickCode !== pick) return null;
  let size = Number(file.fileSize);
  if (!Number.isSafeInteger(size) || size <= 0) {
    let response;
    try {
      response = await get(file.url, { signal, responseType: 'stream', timeout: 5000, maxRedirects: 0,
        validateStatus: () => true, headers: { 'User-Agent': ua, Cookie: file.cookie,
          Referer: 'https://115.com/', Origin: 'https://115.com', Range: 'bytes=0-0', 'Accept-Encoding': 'identity' } });
      const range = /^bytes 0-0\/(\d+)$/i.exec(String(response.headers?.['content-range'] || ''));
      if (response.status !== 206 || !range) return null;
      let bytes = 0;
      for await (const part of response.data) { bytes += part.length; if (bytes > 1) return null; }
      if (bytes !== 1) return null;
      size = Number(range[1]);
    } catch (error) {
      signal?.throwIfAborted();
      if (['ERR_CANCELED', 'ABORT_ERR', 'API_CANCELLED'].includes(error?.code)) throw error;
      return null;
    } finally { response?.data?.destroy?.(); }
  }
  signal?.throwIfAborted();
  if (!Number.isSafeInteger(size) || size <= 0) return null;
  // The task's pick code selects the actual playback object. Some tasks report
  // another ID namespace: a wrong-size object can be rejected even then.
  if (size !== target.size) throw Object.assign(new Error('115 离线任务的实际文件与 ED2K 大小不符：链接要求 ' +
    target.size + ' 字节，实际文件为 ' + size + ' 字节'), { code: 'ED2K_NOT_READY' });
  if (String(file.fileId) !== fileID) return null;
  const name = file.fileName || target.name;
  if (!isMedia(name)) return null;
  return { file_id: fileID, pick_code: pick, file_name: name, file_size: size };
}

// This function runs inside the subscription. Its parser, directory request,
// media extensions and polling interval come from the imported revision.
async function resolve115ED2K({ parseLink, basename, isMedia, listPage, sleep, verify }, target, taskFiles, savePath, attempts, interval, signal, completedPick) {
  function candidate(row, fromTask, scan) {
    const name = basename(row?.n || row?.name || row?.file_name);
    const bytes = Number(row?.s ?? row?.size ?? row?.file_size);
    if (!isMedia(name) || !Number.isSafeInteger(bytes) || bytes <= 0) return;
    const sameName = name === target.name;
    if (bytes !== target.size) {
      if (!fromTask && sameName) scan.wrongSize ??= bytes;
      return;
    }
    let declaredHash = false, separateDigest = false;
    for (const value of [row.md4, row.ed2k_hash, row.ed2k]) {
      if (value == null || value === '') continue;
      const text = String(value).trim();
      const link = /^ed2k:/i.test(text) ? parseLink(text) : null;
      const rawDigest = /^[\da-f]{32}$/i.test(text);
      const digest = rawDigest ? text.toLowerCase() : link?.hash;
      if (digest !== target.hash || (link && link.size !== target.size)) {
        if (!fromTask && sameName) scan.digestMismatch = true;
        return;
      }
      declaredHash = true;
      separateDigest ||= rawDigest;
    }
    const fileID = String(row.fid ?? row.file_id ?? '');
    const pick = row.pc || row.pick_code;
    if (typeof pick !== 'string' || !/^[\w-]+$/.test(pick)) return;
    if (!fromTask && completedPick !== undefined) {
      if (pick !== completedPick && !separateDigest) return;
    } else if (!declaredHash && !sameName) return;
    // Some add responses contain seed entries. An ordinal or an echoed input
    // link is insufficient to bind one of those entries to a playable file.
    if (fromTask && (!separateDigest || !/^[1-9]\d*$/.test(fileID))) return;
    return { file_name: name, file_size: bytes, file_id: fileID, pick_code: pick };
  }

  for (const row of Array.isArray(taskFiles) ? taskFiles : []) {
    const file = candidate(row, true);
    if (file) {
      const actual = await verify(file.file_id, file.pick_code);
      if (actual) return [actual];
    }
  }

  const limit = Number.isFinite(Number(attempts)) ? Math.max(0, Math.trunc(attempts)) : 0;
  let scan;
  for (let attempt = 0; attempt <= limit; attempt++) {
    signal?.throwIfAborted();
    if (attempt) await sleep(interval);
    signal?.throwIfAborted();
    scan = {};
    const folders = [String(savePath || '0')], visited = new Set(folders);
    for (const folder of folders) {
      let read = 0;
      for (let page = 1; page <= 30; page++) {
        signal?.throwIfAborted();
        const response = await listPage(folder, page);
        signal?.throwIfAborted();
        if (response.failed) {
          const status = Number(response.httpStatus);
          const apiCode = String(response.apiCode ?? '');
          const reason = [];
          if (Number.isInteger(status) && status >= 100 && status <= 599) reason.push('HTTP ' + status);
          if (/^-?\d{1,12}$/.test(apiCode)) reason.push('错误码 ' + apiCode);
          throw new Error('115 保存目录读取失败' + (reason.length ? '（' + reason.join('，') + '）' : ''));
        }
        const { list, count } = response;
        for (const row of list) {
          if (Number(row?.fc) === 0 && row.cid) {
            const child = String(row.cid);
            if (!visited.has(child)) { visited.add(child); folders.push(child); }
          } else if (Number(row?.fc) === 1) {
            const file = candidate(row, false, scan);
            if (file) return [file];
          }
        }
        read += list.length;
        if (!list.length || read >= count) break;
        if (page === 30) scan.incomplete = true;
      }
    }
  }
  let message = '115 保存目录尚未找到与该 ED2K 匹配的文件';
  if (scan?.wrongSize != null)
    message += '：链接要求 ' + target.size + ' 字节，查到的同名文件为 ' + scan.wrongSize + ' 字节';
  else if (scan?.digestMismatch)
    message += '：同名文件的 MD4 校验信息与链接不符';
  if (scan?.incomplete) message += '（目录分页未查完）';
  throw Object.assign(new Error(message), { code: 'ED2K_NOT_READY' });
}

async function existing115ED2K(findTask, verify, scan, readOnly, previousPick) {
  const task = await findTask();
  if (!task && !readOnly) return null;
  const completedPick = task?.complete ? task.pick : previousPick;
  try {
    if (task?.complete) {
      const actual = await verify(task.fileID, task.pick);
      if (actual) return [actual];
    }
    return await scan(readOnly || task?.complete, completedPick);
  }
  catch (error) {
    if (error?.code === 'ED2K_NOT_READY' && completedPick !== undefined) error.ed2kTaskPick = completedPick;
    if (!readOnly && task && !task.complete && error?.code === 'ED2K_NOT_READY') {
      const latest = await findTask();
      if (latest?.complete) {
        error.ed2kTaskPick = latest.pick;
        try {
          const actual = await verify(latest.fileID, latest.pick);
          if (actual) return [actual];
        } catch (verificationError) {
          if (verificationError?.code === 'ED2K_NOT_READY') verificationError.ed2kTaskPick = latest.pick;
          throw verificationError;
        }
      }
    }
    throw error;
  }
}

async function run115ED2KFlight(run, key, signal, cancelledReply, task) {
  const owner = {};
  let readOnly = false;
  const cancelled = error => signal?.aborted || error?.name === 'AbortError' ||
    ['ERR_CANCELED', 'ABORT_ERR', 'API_CANCELLED'].includes(error?.code);
  while (!signal?.aborted) {
    const work = run(key, async current => {
      const flight = { ...current, signal, readOnly, submitted: false, cancelled };
      try { return await task(flight); }
      catch (error) {
        if (!cancelled(error)) throw error;
        throw Object.assign(new Error('115 请求已取消'), { ed2kOwner: owner, submitted: flight.submitted });
      }
    });
    let onAbort;
    try {
      if (!signal) return await work;
      return await Promise.race([work, new Promise(resolve => {
        onAbort = () => resolve(cancelledReply());
        signal.addEventListener('abort', onAbort, { once: true });
        if (signal.aborted) onAbort();
      })]);
    } catch (error) {
      if (!error.ed2kOwner) throw error;
      if (error.ed2kOwner === owner) return cancelledReply();
      // A remaining subscriber starts under its own iOS HTTP cancellation
      // context. After a potentially delivered POST it can only read.
      readOnly ||= error.submitted;
    } finally { if (onAbort) signal.removeEventListener('abort', onAbort); }
  }
  return cancelledReply();
}

function cache115Failure(write, state, key, message, expiresAt, flight, pending, readOnly, pick) {
  // Keep the initial expiry. Reopening a pending transfer performs a single
  // directory read without resubmitting the cloud job or extending its TTL.
  if (pending && readOnly) {
    const entry = state.errors.get(key);
    if (entry?.ed2kPending) {
      if (pick !== undefined && state.generation === flight.generation) entry.ed2kTaskPick = pick;
      return;
    }
  }
  if (write('115', key, message, expiresAt, flight) && pending) {
    const entry = state.errors.get(key);
    if (entry) { entry.ed2kPending = true; if (pick !== undefined) entry.ed2kTaskPick = pick; }
  }
}

const supported = '859dde7536c49ac68bef1fdda220aed30de2c966a72279258ac204b4ea13ab6c';
const digest = source => createHash('sha256').update(source).digest('hex');

// All changes are confined to the verified version's ED2K branch and the
// opt-in strict result for its existing, authenticated own-directory reader.
const edits = [
  ['PD', 652, '1bc9c5b212ac86ca6fa66a76fb9755a4f28e2673bee702e792118d83b7e13fa5', [
    ['r=1){', 'r=1,strictED2K=false,signal){'],
    ['let o=(await Re.get(i,{headers:{...j1a,Cookie:e},timeout:15e3}))?.data;if(o?.state)',
      'let response=await Re.get(i,{headers:{...j1a,Cookie:e},timeout:15e3,signal}),o=response?.data;if(o?.state&&(!strictED2K||Array.isArray(o.data)))'],
    [';console.warn(', ';if(strictED2K)return{failed:true,httpStatus:response?.status,apiCode:o?.errno??o?.errcode};console.warn('],
    ['catch(s){console.error(', 'catch(s){if(strictED2K&&["ERR_CANCELED","ABORT_ERR","API_CANCELLED"].includes(s?.code))throw s;if(strictED2K)return{failed:true,httpStatus:s?.response?.status,apiCode:s?.response?.data?.errno??s?.response?.data?.errcode};console.error('],
  ]],
  ['NTr', 388, 'c24f2a7eef8b05e0f2a9e80e7d2fba3c872dc0dad0d72a4b455af172ab69f2a9', [
    ['NTr(e){', 'NTr(e,signal){'],
    ['headers:xxe(e),timeout:15e3', 'headers:xxe(e),signal,timeout:15e3'],
  ]],
  ['DTr', 2709, 'becbbc68e2a9a33767cf87ec371d2689b44e5c04a74449673a92501bd74c3985', [
    ['let{sign:c,time:u}=await NTr(e)',
      'const sg=r.signal,get=(...args)=>Re.get(...args),verify=(id,pc)=>(' + confirm115ED2KFile.toString() + ')({download:(pc,opts)=>pZe(e,pc,opts),get,ua:uK,isMedia:lK},s,id,pc,sg),' +
      'findTask=()=>(' + check115ED2KTask.toString() + ')({get,headers:xxe(e),parseLink:LD},s,sg),' +
      'resolveED2K=(files,polls,pick)=>(' + resolve115ED2K.toString() + ')({parseLink:LD,basename:dxe,isMedia:lK,listPage:(folder,page)=>PD(e,folder,page,true,sg),sleep:ITr,verify},s,files,n,polls,i,sg,pick);' +
      'if(s){const existing=await (' + existing115ED2K.toString() + ')(findTask,verify,(once,pick)=>resolveED2K([],once?0:a,pick),r.ed2kReadOnly,r.ed2kTaskPick);if(existing)return existing;sg?.throwIfAborted()}let{sign:c,time:u}=await NTr(e,sg)'],
    ['let x=async()=>(await Re.post(', 'let x=async()=>{sg?.throwIfAborted();if(s)r.onED2KSubmit?.();return (await Re.post('],
    ['timeout:3e4,validateStatus:()=>!0}))?.data,d=await x();', 'timeout:3e4,signal:sg,validateStatus:()=>!0}))?.data},d=await x();sg?.throwIfAborted();'],
    ['let p=[{name:s.name,size:s.size,strictSize:!0}];for(let m=0;m<=a;m++){m&&await ITr(i);let h=await fxe(e,n),g=await gZe(e,h,p);if(g.length)return g}return[]',
      'return resolveED2K(d.files,a)'],
  ]],
  ['g4r', 3877, '328efaa043b14930d0b21dd2cc8f6b669ddf1f4cbf284a4b5f2555c818f2d332', [
    ['iet(o,s,"115",', 'iet(o,r?n.hash+"|"+n.size+"|"+Buffer.from(n.name,"utf8").toString("hex"):s,"115",'],
    ['l=WD("115",u);return l||dba(u,async x=>{let d=WD("115",u);if(d)return d;',
      'l=WD("115",u),pendingED2K=()=>r&&DK("115").errors.get(u)?.ed2kPending===true,userSignal=r?(t?.signal||t?.raw?.signal||t?.raw?.[Symbol.for("yingxia.sourceRequestSignal")]):undefined,saveFailure=(message,error,flight,pending,onlyRead)=>(' + cache115Failure.toString() + ')(CK,DK("115"),u,message,NK(error),flight,pending,onlyRead,error?.ed2kTaskPick),cancelled=()=>Yp("❌ 115 离线请求已取消"),run=r?(key,fn)=>(' + run115ED2KFlight.toString() + ')(dba,key,userSignal,cancelled,fn):dba;if(userSignal?.aborted)return cancelled();return (l&&!pendingED2K()?l:null)||run(u,async x=>{let d=WD("115",u),readOnly=x.readOnly||!!d&&pendingED2K();if(d&&!pendingED2K())return d;'],
    ['pollIntervalMs:p,magnet:e}', 'pollIntervalMs:p,magnet:e,ed2kReadOnly:readOnly,ed2kTaskPick:r?DK("115").errors.get(u)?.ed2kTaskPick:undefined,signal:x.signal,onED2KSubmit:()=>{x.submitted=true}}'],
    ['}catch(h){let g=`\\u274C \\u79BB', '}catch(h){if(x.cancelled?.(h)){if(x.submitted)saveFailure("115 云端任务可能已提交，等待读取目录",h,x,true,true);throw h}let g=`\\u274C \\u79BB'],
    ['CK("115",u,g,NK(h),x),Yp(g)',
      'saveFailure(g,h,x,r&&h?.code==="ED2K_NOT_READY",readOnly),Yp(g)'],
  ]],
];

export function adapt115ED2K(original, source = original, hash = digest(original)) {
  if (hash !== supported) return { source, applied: false };
  const changes = [];
  for (const [name, length, expected, replacements] of edits) {
    const marker = 'async function ' + name + '(';
    const start = source.indexOf(marker);
    if (start < 0 || source.indexOf(marker, start + marker.length) !== -1) return { source, applied: false };
    let text = source.slice(start, start + length);
    if (digest(text) !== expected) return { source, applied: false };
    for (const [before, after] of replacements) {
      if (text.split(before).length !== 2) return { source, applied: false };
      text = text.replace(before, () => after);
    }
    changes.push({ start, length, text });
  }
  for (const { start, length, text } of changes.sort((a, b) => b.start - a.start))
    source = source.slice(0, start) + text + source.slice(start + length);
  return { source, applied: true };
}
