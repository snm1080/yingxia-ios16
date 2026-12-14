import fs from 'node:fs/promises';
import path from 'node:path';
import { isIP } from 'node:net';
import { createHash, randomBytes } from 'node:crypto';
import { once } from 'node:events';
import proto from './vendor/teleproto.cjs';

const { TelegramClient, StringSession, Api, utils, Logger } = proto;
// Same public application credentials as the user's supplied TG reference.
const credentials = { apiId: 6627460, apiHash: '27a53a0965e486a2bc1b1fcde473b1c4' };
const publicFailure = Symbol('telegram-public-error');
const fail = (message, statusCode = 400) => Object.assign(new Error(message), { statusCode, [publicFailure]: true });
const cancelled = () => fail('Telegram 操作已取消', 409);
const className = value => value?.className || value?.constructor?.name;
const mediaDocument = message => message?.media?.document || message?.media?.webpage?.document;
const accountName = user => [...([user?.firstName, user?.lastName].filter(Boolean).join(' ') || user?.username || 'Telegram')].slice(0, 200).join('');

export function telegramSessionDocument(value) {
  if (!value || value.version !== 1 || typeof value.session !== 'string' || value.session.length > 4096 ||
      !/^1[A-Za-z0-9+/]+={0,2}$/.test(value.session) || typeof value.displayName !== 'string' ||
      [...value.displayName].length > 200 || Object.keys(value).some(key => !['version', 'session', 'displayName'].includes(key)))
    throw fail('Telegram 登录信息格式无效，请重新扫码登录');
  try {
    const session = new StringSession(value.session), bytes = Buffer.from(value.session.slice(1), 'base64');
    const length = bytes.readUInt16BE(1);
    const prefix = value.session.length - 1 === 352 ? 7 : length > 100 ? 19 : 5 + length;
    if (!session.dcId || !isIP(session.serverAddress) || !session.port || bytes.length !== prefix + 256) throw new Error();
  } catch { throw fail('Telegram 登录信息格式无效，请重新扫码登录'); }
  return { version: 1, session: value.session, displayName: value.displayName };
}

function importedSession(input) {
  if (typeof input !== 'string' || input.length > 8192) throw fail('请输入 Telegram 会话 Token 或 session.json 的内容');
  const text = input.trim();
  try {
    if (text.startsWith('{')) return telegramSessionDocument(JSON.parse(text));
    // The supplied reference exports StringSession, including URL-safe base64.
    return telegramSessionDocument({ version: 1, session: text.replace(/-/g, '+').replace(/_/g, '/'), displayName: '' });
  } catch { throw fail('Telegram 登录信息格式无效，请使用会话 Token 或 session.json'); }
}

export function telegramPlayableLink(address) {
  try {
    const url = new URL(address);
    if (!['http:', 'https:'].includes(url.protocol)) return false;
    if (/\.(?:mp4|mkv|mov|m4v|webm|avi|ts|m2ts|flv|wmv|mpeg|mpg|m3u8|mpd)$/i.test(url.pathname)) return true;
    if (['t.me', 'telegram.me', 'telegram.dog', 'www.t.me'].includes(url.hostname.toLowerCase()))
      return /^\/(?:c\/\d+|[a-z][\w]{3,31})\/\d+\/?$/i.test(url.pathname);
    return ['pan.quark.cn', 'drive.uc.cn', 'www.alipan.com', 'www.aliyundrive.com', 'pan.baidu.com', '115.com', '115cdn.com', 'www.123pan.com', 'www.123684.com'].includes(url.hostname.toLowerCase());
  } catch { return false; }
}

function publicError(error) {
  if (error?.[publicFailure]) return error.message;
  const code = String(error?.errorMessage || ''), seconds = Number(error?.seconds || code.match(/FLOOD_(?:PREMIUM_)?WAIT_(\d+)/)?.[1]);
  if (/FLOOD/.test(code)) return `Telegram 请求过于频繁，请等待 ${seconds || 30} 秒后重试`;
  return ({ PASSWORD_HASH_INVALID: '两步验证密码错误，请重新输入', SESSION_PASSWORD_NEEDED: '请输入 Telegram 两步验证密码',
    AUTH_KEY_UNREGISTERED: 'Telegram 登录已失效，请重新扫码', SESSION_REVOKED: 'Telegram 登录已撤销，请重新扫码',
    CHANNEL_PRIVATE: '无法读取该频道，请确认当前账号已经加入', USERNAME_NOT_OCCUPIED: '频道不存在',
    API_ID_INVALID: 'Telegram 应用配置无效', MSG_ID_INVALID: '消息不存在或已删除' })[code]
    || 'Telegram 连接失败，请检查网络后重试';
}

function createClient(session) {
  class MobileTelegramClient extends TelegramClient {
    invoke(request, sender, options) { return super.invoke(request, sender, { timeout: 20_000, ...options }); }
  }
  return new MobileTelegramClient(new StringSession(session), credentials.apiId, credentials.apiHash, {
    baseLogger: new Logger('none'), timeout: 12, connectionRetries: 2, reconnectRetries: 2, requestRetries: 2,
    retryDelay: 750, autoReconnect: true, floodSleepThreshold: 0,
    deviceModel: 'Yingxia iOS', systemVersion: 'iOS', appVersion: '1.8.13', langCode: 'zh', systemLangCode: 'zh-CN',
  });
}

export function telegramRange(header, size) {
  const bad = { status: 416, start: 0, end: 0, length: 0 };
  if (!Number.isSafeInteger(size) || size < 1) return bad;
  if (!header) return { status: 200, start: 0, end: size - 1, length: size };
  const match = /^bytes=(\d*)-(\d*)$/i.exec(String(header).trim());
  if (!match || !match[1] && !match[2]) return bad;
  let start = match[1] ? Number(match[1]) : null, end = match[2] ? Number(match[2]) : null;
  if (start !== null && !Number.isSafeInteger(start) || end !== null && !Number.isSafeInteger(end)) return bad;
  if (start === null) { if (!end) return bad; start = Math.max(0, size - end); end = size - 1; }
  if (start >= size || end !== null && end < start) return bad;
  end = Math.min(end ?? size - 1, size - 1);
  return { status: 206, start, end, length: end - start + 1 };
}

function videoInfo(message) {
  const document = mediaDocument(message), attributes = document?.attributes || [];
  const filename = attributes.find(item => className(item) === 'DocumentAttributeFilename')?.fileName || '';
  const size = Number(document?.size?.toString() || 0);
  if (!document?.id || !Number.isSafeInteger(size) || size < 1 ||
      !/^video\//.test(document.mimeType || '') && !attributes.some(item => className(item) === 'DocumentAttributeVideo') &&
      !/\.(?:mp4|mkv|mov|m4v|webm|avi|ts|m2ts|flv|wmv|mpeg|mpg)$/i.test(filename)) return null;
  const extension = filename.match(/\.([a-z0-9]+)$/i)?.[1]?.toLowerCase();
  const format = /^(mp4|mkv|mov|m4v|webm|avi|ts|m2ts|flv|wmv|mpeg|mpg)$/.test(extension || '') ? extension
    : ({ 'video/mp4': 'mp4', 'video/x-matroska': 'mkv', 'video/webm': 'webm', 'video/quicktime': 'mov', 'video/mp2t': 'ts' })[document.mimeType] || '';
  return { document, size, filename, format, mime: /^video\/[\w.+-]+$/.test(document.mimeType || '') ? document.mimeType : 'application/octet-stream' };
}

function thumbnailInfo(message) {
  const document = mediaDocument(message), photo = message?.media?.photo;
  const source = document || photo, sizes = document?.thumbs || photo?.sizes || [];
  let fallback;
  for (const thumb of sizes) {
    if (!Buffer.isBuffer(thumb.bytes) || thumb.bytes.length > 128 * 1024) continue;
    const bytes = className(thumb) === 'PhotoCachedSize' ? thumb.bytes
      : className(thumb) === 'PhotoStrippedSize' ? utils.strippedPhotoToJpg(thumb.bytes) : null;
    if (bytes?.length && bytes[0] === 0xff && bytes[1] === 0xd8) { fallback = bytes; break; }
  }
  const remote = sizes.flatMap(thumb => {
    if (!['PhotoSize', 'PhotoSizeProgressive'].includes(className(thumb)) || typeof thumb.type !== 'string' || !thumb.type) return [];
    const byteSize = className(thumb) === 'PhotoSizeProgressive' ? Math.max(...thumb.sizes || []) : thumb.size;
    if (!Number.isSafeInteger(byteSize) || byteSize < 1 || byteSize > 2 * 1024 * 1024) return [];
    // The pinned document downloader falls back to the entire video size for
    // PhotoSizeProgressive (which has no .size). Pass an explicit bounded
    // PhotoSize object so BufferTarget allocates only the thumbnail bytes.
    return [new Api.PhotoSize({ type: thumb.type, w: thumb.w, h: thumb.h, size: byteSize })];
  }).sort((a, b) => b.w * b.h - a.w * a.h)[0];
  return { source, remote, fallback };
}

// The pinned iterDownload ignores requestTimeout and sends file requests outside
// TelegramClient.invoke. Enforce an idle deadline around each iterator read.
export async function* telegramDownloadChunks(client, media, { signal, idleTimeout = 20_000, ...params } = {}) {
  signal?.throwIfAborted();
  const controller = new AbortController(), forward = () => controller.abort(signal.reason);
  if (signal?.aborted) forward(); else signal?.addEventListener('abort', forward, { once: true });
  const iterator = client.iterDownload(media, { ...params, signal: controller.signal });
  try {
    for (;;) {
      controller.signal.throwIfAborted();
      const timer = setTimeout(() => controller.abort(fail('Telegram 视频下载超时，请重试', 504)), idleTimeout);
      let abort;
      try {
        const stopped = new Promise((_, reject) => {
          abort = () => reject(controller.signal.reason || cancelled());
          controller.signal.addEventListener('abort', abort, { once: true });
        });
        const result = await Promise.race([iterator.next(), stopped]);
        clearTimeout(timer);
        if (result.done) return;
        if (!result.value?.length) throw fail('Telegram 返回了空媒体分片', 502);
        yield result.value;
      } finally { clearTimeout(timer); controller.signal.removeEventListener('abort', abort); }
    }
  } finally {
    controller.abort(); signal?.removeEventListener('abort', forward);
    // A defective transport must not hold the HTTP response open during cleanup.
    Promise.resolve(iterator.return?.()).catch(() => {});
  }
}

export function telegramPost(message, channel) {
  const text = String(message?.message || '').slice(0, 16384), info = videoInfo(message), links = [], seen = new Set();
  const add = (url, name) => {
    if (typeof url !== 'string' || url.length > 4096 || !/^https?:\/\//i.test(url) || seen.has(url)) return;
    seen.add(url); links.push({ name: String(name || url).slice(0, 200), url });
  };
  for (const entity of message?.entities || []) {
    if (className(entity) === 'MessageEntityTextUrl') add(entity.url, text.slice(entity.offset, entity.offset + entity.length));
    if (className(entity) === 'MessageEntityUrl') add(text.slice(entity.offset, entity.offset + entity.length));
  }
  for (const match of text.matchAll(/https?:\/\/[^\s<>"'，。]+/g)) add(match[0]);
  for (const row of message?.replyMarkup?.rows || []) for (const button of row.buttons || []) add(button.url, button.text);
  const title = (text.split('\n').find(line => line.trim() && !/^https?:\/\//.test(line)) || info?.filename || `Telegram ${message.id}`).trim().slice(0, 200);
  return { id: String(message.id), title, text, date: Number(message.date || 0),
    ...(info ? { video: `tg://channel/${channel}/${message.id}` } : {}), links: links.slice(0, 100) };
}

function channelKey(input) {
  let value = String(input || '').trim();
  if (/^(?:peer:)?\d+$/.test(value)) return value.replace(/^peer:/, '');
  if (/^-100\d+$/.test(value)) return value.slice(4);
  const link = /^(?:https?:\/\/)?(?:t\.me|telegram\.me|telegram\.dog)\/(?:s\/)?([^/?#]+)(?:\/([^/?#]+))?/i.exec(value);
  if (link) value = link[1] === 'c' ? link[2] : link[1];
  if (/^\d+$/.test(value)) return value;
  if (/^@?[a-z][a-z0-9_]{3,31}$/i.test(value)) return value.replace(/^@/, '').toLowerCase();
  throw fail('频道标识无效；请先在 Telegram 加入私有频道后再选择');
}

export class TelegramService {
  constructor(directory, baseURL, { clientFactory = createClient } = {}) {
    this.file = path.join(directory, 'telegram', 'session.json');
    this.baseURL = typeof baseURL === 'function' ? baseURL : () => baseURL;
    this.clientFactory = clientFactory; this.generation = 0; this.clients = new Set(); this.streams = new Set();
    this.assets = new Map(); this.videoAssets = new Map(); this.peers = new Map(); this.writes = Promise.resolve(); this.disposals = new Set();
    this.data = null; this.suspended = false; this.ready = this.load();
  }
  check(generation, signal) { signal?.throwIfAborted(); if (generation !== this.generation || this.suspended) throw cancelled(); }
  async load() {
    this.data = null; this.invalidSession = false;
    try {
      const stat = await fs.stat(this.file); if (stat.size > 8192 || !stat.isFile()) throw fail('Telegram 登录信息格式无效');
      this.data = telegramSessionDocument(JSON.parse(await fs.readFile(this.file, 'utf8')));
      this.loadError = '';
    } catch (error) { if (error.code !== 'ENOENT') this.loadError = 'Telegram 登录信息无法读取，请重新扫码登录'; }
  }
  dispose(client) {
    if (!client) return Promise.resolve();
    this.clients.delete(client);
    const pending = Promise.resolve().then(() => client.destroy()).catch(() => {}).finally(() => this.disposals.delete(pending));
    this.disposals.add(pending); return pending;
  }
  invalidate(keepingClient = null) {
    this.generation++; this.auth?.controller?.abort(); this.auth?.passwordWait?.reject(cancelled());
    clearTimeout(this.auth?.timer); this.auth = null;
    for (const controller of this.streams) controller.abort();
    this.streams.clear(); this.assets.clear(); this.videoAssets.clear(); this.peers.clear(); this.dialogsPromise = null; this.dialogsUntil = 0;
    this.client = null; this.connecting = null;
    this.sessionCommit = null;
    for (const client of [...this.clients]) if (client !== keepingClient) this.dispose(client);
  }
  async drain() { await Promise.allSettled([...this.disposals]); await this.writes; }
  persist(data, generation, signal) {
    const task = this.writes.then(async () => {
      this.check(generation, signal);
      await fs.mkdir(path.dirname(this.file), { recursive: true, mode: 0o700 });
      this.check(generation, signal);
      const temporary = `${this.file}.${randomBytes(8).toString('hex')}.tmp`;
      const previous = this.data;
      let replaced = false;
      try {
        await fs.writeFile(temporary, JSON.stringify(telegramSessionDocument(data)), { mode: 0o600 });
        this.check(generation, signal); await fs.rename(temporary, this.file); replaced = true;
        this.check(generation, signal); this.data = data; this.invalidSession = false;
      } catch (error) {
        // Logout/backup writes wait on this queue. If cancellation landed while
        // rename was in flight, restore the old file before allowing them on.
        if (replaced) {
          if (previous) {
            await fs.writeFile(temporary, JSON.stringify(telegramSessionDocument(previous)), { mode: 0o600 });
            await fs.rename(temporary, this.file);
          } else { await fs.rm(this.file, { force: true }); }
        }
        throw error;
      } finally { await fs.rm(temporary, { force: true }); }
    });
    this.writes = task.catch(() => {}); return task;
  }
  authStatus() {
    if (this.auth) return { state: this.auth.state, ...(this.auth.url ? { url: this.auth.url } : {}),
      ...(this.auth.error ? { error: this.auth.error } : {}), ...(this.auth.hint ? { hint: this.auth.hint } : {}), displayName: this.data?.displayName || '' };
    return { state: this.data && !this.invalidSession ? 'authorized' : 'error', error: this.invalidSession ? 'Telegram 登录已失效，请重新扫码' : this.data ? '' : this.loadError || '尚未登录 Telegram', displayName: this.data?.displayName || '' };
  }
  async loginStart(signal) {
    if (this.data && !this.invalidSession) return { state: 'authorized', displayName: this.data.displayName };
    this.invalidate();
    const generation = this.generation, controller = new AbortController();
    const auth = { state: 'qr', url: '', error: '', controller, generation };
    this.auth = auth;
    let first;
    const firstState = new Promise(resolve => { first = resolve; });
    auth.timer = setTimeout(() => { if (this.auth === auth) { this.invalidate(); this.auth = { state: 'error', error: '二维码登录已过期，请重新发起登录' }; } }, 5 * 60_000);
    auth.timer.unref?.();
    const current = () => { this.check(generation, controller.signal); if (this.auth !== auth) throw cancelled(); };
    auth.task = (async () => {
      const client = this.clientFactory(''); this.clients.add(client); auth.client = client;
      try {
        await client.connect(); current();
        const user = await client.signInUserWithQrCode(credentials, {
          abortSignal: controller.signal,
          qrCode: async ({ token }) => { current(); auth.state = 'qr'; auth.url = `tg://login?token=${Buffer.from(token).toString('base64url')}`; auth.error = ''; first(); },
          password: hint => { current(); auth.state = 'password'; auth.url = ''; auth.hint = String(hint || '').slice(0, 200); first();
            return new Promise((resolve, reject) => { auth.passwordWait = { resolve, reject }; }); },
          onError: async error => { if (this.auth !== auth || controller.signal.aborted) return true;
            auth.error = publicError(error); first();
            if (error?.errorMessage === 'PASSWORD_HASH_INVALID') return false;
            auth.state = 'error'; return true; },
        });
        current();
        const displayName = accountName(user);
        await this.persist({ version: 1, session: client.session.save(), displayName }, generation, controller.signal); current();
        this.client = client; auth.state = 'authorized'; auth.url = ''; auth.error = ''; clearTimeout(auth.timer); first();
      } catch (error) {
        if (this.auth === auth && generation === this.generation && !controller.signal.aborted) {
          auth.state = 'error'; auth.url = ''; auth.error ||= publicError(error); clearTimeout(auth.timer); first();
        }
        await this.dispose(client);
      }
    })();
    let timer;
    const aborted = () => first();
    controller.signal.addEventListener('abort', aborted, { once: true });
    signal?.addEventListener('abort', aborted, { once: true });
    try { await Promise.race([firstState, new Promise(resolve => { timer = setTimeout(resolve, 15_000); })]); }
    finally { clearTimeout(timer); controller.signal.removeEventListener('abort', aborted); signal?.removeEventListener('abort', aborted); }
    this.check(generation, signal); return this.authStatus();
  }
  async getClient(signal) {
    const generation = this.generation; this.check(generation, signal);
    if (this.sessionCommit != null) throw fail('Telegram 正在切换账号，请稍后重试', 409);
    if (!this.data || this.invalidSession) throw fail('请先扫码登录 Telegram', 401);
    if (this.client?.connected) return this.client;
    if (!this.connecting) {
      const client = this.client || this.clientFactory(this.data.session); this.clients.add(client);
      const pending = (async () => {
        try {
          await client.connect(); this.check(generation);
          const authorized = await client.isUserAuthorized(); this.check(generation);
          if (!authorized) { this.invalidSession = true; throw fail('Telegram 登录已失效，请重新扫码', 401); }
          this.check(generation); this.client = client; return client;
        } catch (error) { await this.dispose(client); throw error; }
        finally { if (this.connecting === pending) this.connecting = null; }
      })();
      this.connecting = pending;
    }
    const client = await this.connecting; this.check(generation, signal); return client;
  }
  async importSession(input, signal) {
    const data = importedSession(input);
    // Keep the existing persisted account until the replacement is verified.
    this.invalidate();
    let generation = this.generation;
    const client = this.clientFactory(data.session);
    this.clients.add(client);
    try {
      await client.connect(); this.check(generation, signal);
      if (!await client.isUserAuthorized()) throw fail('Telegram 会话 Token 已失效，请重新登录', 401);
      this.check(generation, signal);
      const user = await client.getMe(); this.check(generation, signal);
      // Requests may still be using the old saved account while this candidate
      // is checked. Fence those connections, RPCs, peers and streams again at
      // commit, retaining only the verified candidate. Block old-data connects
      // until the atomic write either publishes the candidate or rolls back.
      this.invalidate(client); generation = this.generation;
      this.sessionCommit = generation;
      await this.persist({ version: 1, session: client.session.save(), displayName: accountName(user) }, generation, signal);
      this.check(generation, signal); this.client = client;
      return this.authStatus();
    } catch (error) {
      await this.dispose(client);
      // A rejected candidate is not evidence that the saved account was revoked.
      this.check(generation, signal);
      throw fail(publicError(error), error?.[publicFailure] ? error.statusCode : 503);
    } finally { if (this.sessionCommit === generation) this.sessionCommit = null; }
  }
  async channels(signal) {
    const generation = this.generation, client = await this.getClient(signal);
    if (!this.dialogsPromise || this.dialogsUntil < Date.now()) {
      const pending = (async () => {
        const result = [], peers = new Map();
        // An omitted limit enumerates all dialogs, including archived ones. The
        // pinned teleproto iterator requests at most 100 dialogs per RPC and
        // advances its date/message/peer cursor past pinned and duplicate rows.
        const iterator = client.iterDialogs({})[Symbol.asyncIterator]();
        for (;;) {
          this.check(generation, signal);
          const { value: dialog, done } = await iterator.next();
          this.check(generation, signal);
          if (done) break;
          const entity = dialog.entity;
          if (!(entity instanceof Api.Channel) || entity.left || entity.kicked || entity.accessHash == null) continue;
          const id = String(entity.id), title = String(entity.title || id), username = entity.username || '';
          if (peers.has(id)) continue;
          const stored = { peer: utils.getInputPeer(entity), title, id, username };
          peers.set(id, stored); if (username) peers.set(username.toLowerCase(), stored);
          result.push({ id, title, ...(username ? { username } : {}) });
        }
        // A failed/canceled scan never publishes a falsely exhaustive prefix.
        this.check(generation, signal);
        // Retain resolved public/discussion peers that are readable without joining.
        for (const [key, peer] of peers) this.peers.set(key, peer);
        this.dialogsUntil = Date.now() + 60_000; return result;
      })().catch(error => { if (this.dialogsPromise === pending) this.dialogsPromise = null; throw error; });
      this.dialogsPromise = pending;
    }
    const result = await this.dialogsPromise; this.check(generation, signal); return result;
  }
  async peer(channel, signal) {
    const generation = this.generation, key = channelKey(channel);
    this.check(generation, signal);
    if (this.peers.has(key)) return this.peers.get(key);
    if (!/^\d+$/.test(key)) {
      const client = await this.getClient(signal), entity = await client.getEntity(key);
      this.check(generation, signal);
      if (!(entity instanceof Api.Channel) || entity.accessHash == null) throw fail('该地址不是可读取的 Telegram 频道');
      const peer = { peer: utils.getInputPeer(entity), title: String(entity.title || key), id: String(entity.id), username: entity.username || key };
      this.peers.set(key, peer); this.peers.set(peer.id, peer); return peer;
    }
    await this.channels(signal);
    const peer = this.peers.get(key);
    if (!peer) throw fail('当前账号尚未加入该频道，请在 Telegram 加入后重试', 403);
    return peer;
  }
  asset(value) {
    const token = randomBytes(24).toString('hex');
    const assets = value.info ? this.videoAssets : this.assets;
    assets.set(token, { ...value, generation: this.generation, expires: Date.now() + 6 * 60 * 60_000 });
    while (assets.size > (value.info ? 64 : 256)) assets.delete(assets.keys().next().value);
    return `${this.baseURL()}/telegram-media/${token}/${value.info ? 'video' : 'poster.jpg'}`;
  }
  activeAsset(pathname) {
    const match = /^\/telegram-media\/([a-f0-9]{48})\/(video|poster\.jpg)$/.exec(pathname);
    const asset = match && (match[2] === 'video' ? this.videoAssets : this.assets).get(match[1]);
    return asset && asset.generation === this.generation && asset.expires > Date.now() && !this.suspended ? asset : null;
  }
  cacheIdentity(address) {
    try {
      const url = new URL(address);
      if (url.origin !== new URL(this.baseURL()).origin) return null;
      return this.activeAsset(url.pathname)?.cacheIdentity ?? null;
    } catch { return null; }
  }
  post(message, peer) {
    const post = telegramPost(message, peer.id);
    const thumbnail = thumbnailInfo(message);
    if (thumbnail.remote) post.poster = this.asset({ poster: true, channel: peer.id, id: message.id, fallback: thumbnail.fallback });
    else if (thumbnail.fallback) post.poster = this.asset({ bytes: thumbnail.fallback });
    return post;
  }
  async message(peer, id, signal) {
    id = Number(id); if (!Number.isSafeInteger(id) || id < 1 || id > 2147483647) throw fail('Telegram 消息编号无效');
    const generation = this.generation, client = await this.getClient(signal);
    const messages = await client.getMessages(peer.peer, { ids: [id] }); this.check(generation, signal);
    const message = messages.find(item => item?.id === id && !(item instanceof Api.MessageEmpty));
    if (!message) throw fail('消息不存在或已删除', 404); return message;
  }
  async resolvePost(peer, message, signal) {
    const generation = this.generation;
    let messages = [message];
    if (message.groupedId && String(message.groupedId) !== '0') {
      const client = await this.getClient(signal);
      // Telegram albums contain at most ten items; include both sides of a
      // selected item, even when the preview page split an album in half.
      const ids = Array.from({ length: 25 }, (_, index) => message.id - 12 + index).filter(id => id > 0);
      const nearby = await client.getMessages(peer.peer, { ids }); this.check(generation, signal);
      messages = nearby.filter(item => item?.id > 0 && String(item.groupedId) === String(message.groupedId)).sort((a, b) => a.id - b.id);
      if (!messages.some(item => item.id === message.id)) messages.push(message);
    }
    const post = this.post(message, peer);
    if (!post.text.trim()) {
      const caption = messages.find(item => item.message?.trim());
      if (caption) {
        const shared = telegramPost(caption, peer.id);
        post.text = shared.text;
        post.links = shared.links;
      }
    }
    // Keep the tapped catalog row as the default video, including album members
    // whose descriptive caption belongs to a different message.
    post.videos = [message, ...messages.filter(item => item.id !== message.id)].flatMap(item => {
      const info = videoInfo(item);
      return info ? [{ name: info.filename || `视频 ${item.id}`, url: `tg://channel/${peer.id}/${item.id}` }] : [];
    });
    post.video = post.videos[0]?.url;
    return post;
  }
  async call(method, params = {}, signal) {
    await this.ready;
    const generation = this.generation;
    try {
      if (method === 'telegram.backup.pause') { this.suspended = true; this.invalidate(); await this.drain(); return { paused: true }; }
      if (method === 'telegram.backup.reload' || method === 'telegram.backup.resume') {
        this.suspended = true; this.invalidate(); await this.drain(); await this.load(); this.suspended = false; return { restored: true };
      }
      this.check(this.generation, signal);
      switch (method) {
        case 'telegram.status': return { authorized: !!this.data && !this.invalidSession, displayName: this.data?.displayName || '' };
        case 'telegram.login.status': return this.authStatus();
        case 'telegram.login.start': return await this.loginStart(signal);
        case 'telegram.login.import': return await this.importSession(params.session, signal);
        case 'telegram.login.password': {
          const waiting = this.auth?.passwordWait;
          if (!waiting || this.auth.state !== 'password') throw fail('当前没有等待输入两步验证密码');
          if (typeof params.password !== 'string' || !params.password || params.password.length > 1024) throw fail('请输入有效的两步验证密码');
          this.auth.passwordWait = null; this.auth.error = ''; waiting.resolve(params.password); return this.authStatus();
        }
        case 'telegram.login.cancel': this.invalidate(); await this.drain(); return { cancelled: true };
        case 'telegram.logout': {
          this.invalidate(); this.data = null; this.invalidSession = false;
          const generation = this.generation;
          const remove = this.writes.then(async () => { this.check(generation); await fs.rm(this.file, { force: true }); });
          this.writes = remove.catch(() => {}); await remove; await this.drain();
          return { authorized: false, displayName: '' };
        }
        case 'telegram.channels': return await this.channels(signal);
        case 'telegram.preview': {
          const generation = this.generation, peer = await this.peer(params.channel, signal), client = await this.getClient(signal);
          const before = params.before == null ? 0 : Number(params.before);
          if (!Number.isSafeInteger(before) || before < 0 || before > 2147483647) throw fail('Telegram 分页编号无效');
          const query = String(params.query || '').trim().slice(0, 200);
          const messages = await client.getMessages(peer.peer, { limit: 30, offsetId: before, ...(query ? { search: query } : {}) });
          this.check(generation, signal);
          const valid = messages.filter(item => item?.id > 0 && !(item instanceof Api.MessageEmpty)), ids = valid.map(item => item.id);
          const posts = valid.map(message => this.post(message, peer)).filter(post => post.video || post.links.some(link => telegramPlayableLink(link.url)));
          return { title: peer.title, posts, ...(ids.length ? { before: String(Math.min(...ids)) } : {}) };
        }
        case 'telegram.resolve': {
          const peer = await this.peer(params.channel, signal); return await this.resolvePost(peer, await this.message(peer, params.id, signal), signal);
        }
        case 'telegram.play': {
          const address = String(params.address || '');
          const match = /^tg:\/\/channel\/([^/]+)\/(\d+)$/.exec(address) || /^https?:\/\/(?:t\.me|telegram\.me|telegram\.dog)\/(?:c\/)?([^/]+)\/(\d+)(?:[?#].*)?$/.exec(address);
          if (!match) throw fail('Telegram 播放地址无效');
          const peer = await this.peer(match[1], signal), message = await this.message(peer, match[2], signal);
          const info = videoInfo(message);
          if (!info) throw fail('该消息没有可播放的视频');
          // The session stays in memory. A capability or a cache entry from a
          // different account cannot reuse these bytes even for the same post.
          const digest = createHash('sha256').update(JSON.stringify([this.data.session, peer.id, String(info.document.id), info.size])).digest('hex');
          return { url: this.asset({ channel: peer.id, id: message.id, info, etag: `"${digest}"`, cacheIdentity: 'tg-document:' + digest }), header: {}, parse: 0, format: info.format,
            ...(peer.username ? { publicPreview: `https://t.me/${peer.username}/${message.id}?embed=1&single=1` } : {}) };
        }
        default: throw fail('未知 Telegram 服务');
      }
    } catch (error) {
      if (generation === this.generation && /^(?:SESSION_REVOKED|AUTH_KEY_UNREGISTERED|AUTH_KEY_INVALID|AUTH_KEY_DUPLICATED)$/.test(error?.errorMessage || '')) {
        this.invalidSession = true; this.invalidate();
      }
      if (signal?.aborted) throw signal.reason;
      throw fail(publicError(error), error?.[publicFailure] ? error.statusCode : 503);
    }
  }
  async *videoBytes(asset, range, signal) {
    const { generation } = asset;
    const client = await this.getClient(signal);
    let sent = 0;
    for (let attempt = 0; attempt < 2; attempt++) {
      this.check(generation, signal);
      try {
        const media = new Api.MessageMediaDocument({ document: asset.info.document });
        for await (const part of telegramDownloadChunks(client, media, {
          offset: range.start + sent, limit: range.length - sent, requestSize: 256 * 1024, signal,
        })) {
          this.check(generation, signal);
          const bytes = part.subarray(0, range.length - sent);
          sent += bytes.length;
          yield bytes;
          if (sent === range.length) return;
        }
        throw fail('Telegram 视频下载中断', 502);
      } catch (error) {
        this.check(generation, signal);
        const expired = /^FILE_REFERENCE_/.test(error?.errorMessage || '');
        const temporary = ['ECONNRESET', 'ETIMEDOUT', 'EPIPE'].includes(error?.code) ||
          ['TIMEOUT', 'RPC_CALL_FAIL'].includes(error?.errorMessage) ||
          (error?.[publicFailure] && [502, 504].includes(error.statusCode));
        if (attempt || !expired && !temporary) throw error;
        if (expired) {
          const peer = await this.peer(asset.channel, signal);
          const fresh = videoInfo(await this.message(peer, asset.id, signal));
          this.check(generation, signal);
          if (!fresh || String(fresh.document.id) !== String(asset.info.document.id) || fresh.size !== asset.info.size)
            throw fail('Telegram 视频附件已更换，请重新打开', 409);
          asset.info = fresh;
        }
      }
    }
  }
  async handle(request, response) {
    const url = new URL(request.url, 'http://127.0.0.1');
    const asset = this.activeAsset(url.pathname);
    if (!asset || !['GET', 'HEAD'].includes(request.method))
      return response.writeHead(404).end();
    if (asset.bytes) {
      response.writeHead(200, { 'Content-Type': 'image/jpeg', 'Content-Length': asset.bytes.length, 'Cache-Control': 'no-store' });
      response.end(request.method === 'HEAD' ? undefined : asset.bytes); return;
    }
    const controller = new AbortController(), generation = this.generation; this.streams.add(controller);
    const abort = () => controller.abort(); response.once('close', abort);
    try {
      if (asset.poster) {
        let bytes = asset.fallback;
        try {
          const peer = await this.peer(asset.channel, controller.signal), message = await this.message(peer, asset.id, controller.signal);
          const thumbnail = thumbnailInfo(message), client = await this.getClient(controller.signal);
          if (thumbnail.remote) {
            const downloaded = await client.downloadMedia(thumbnail.source, {
              thumb: thumbnail.remote, signal: controller.signal, requestTimeout: 20_000,
            });
            if (downloaded?.length > 0 && downloaded.length <= 2 * 1024 * 1024) bytes = Buffer.from(downloaded);
          }
        } catch { this.check(generation, controller.signal); }
        this.check(generation, controller.signal);
        if (!bytes) return response.writeHead(404).end();
        asset.bytes = bytes;
        response.writeHead(200, { 'Content-Type': 'image/jpeg', 'Content-Length': bytes.length, 'Cache-Control': 'no-store' });
        response.end(request.method === 'HEAD' ? undefined : bytes); return;
      }
      const info = asset.info;
      const ifRange = request.headers['if-range'];
      const range = telegramRange(!ifRange || ifRange === asset.etag ? request.headers.range : undefined, info.size);
      const maxAge = Math.max(0, Math.min(300, Math.floor((asset.expires - Date.now()) / 1000)));
      const headers = { 'Accept-Ranges': 'bytes', 'Content-Type': info.mime, ETag: asset.etag, 'Cache-Control': `private, max-age=${maxAge}` };
      if (range.status === 416) return response.writeHead(416, { ...headers, 'Content-Range': `bytes */${info.size}` }).end();
      headers['Content-Length'] = range.length;
      if (range.status === 206) headers['Content-Range'] = `bytes ${range.start}-${range.end}/${info.size}`;
      response.writeHead(range.status, headers); if (request.method === 'HEAD') return response.end();
      for await (const bytes of this.videoBytes(asset, range, controller.signal)) {
        if (!response.write(bytes)) await once(response, 'drain', { signal: controller.signal });
      }
      response.end();
    } catch (error) {
      if (!response.headersSent) response.writeHead(error.statusCode || 502).end(); else response.destroy();
    } finally { controller.abort(); response.removeListener('close', abort); this.streams.delete(controller); }
  }
  async close() { this.suspended = true; this.invalidate(); await this.drain(); }
}
