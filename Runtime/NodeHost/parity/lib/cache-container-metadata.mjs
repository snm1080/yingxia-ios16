// Retention hints derived only from bytes already acquired by normal playback.
// They never make a missing range readable and never initiate an origin read.
import { open as fsOpen } from 'node:fs/promises';

const maxElements = 256, maxRanges = 128, maxMetadataBytes = 32 * 1024 ** 2, maxSeekHead = 64 * 1024;
const EBML = 0x1a45dfa3, SEGMENT = 0x18538067, SEEK_HEAD = 0x114d9b74, CLUSTER = 0x1f43b675;
const retainedEBML = new Set([SEEK_HEAD, 0x1549a966, 0x1654ae6b, 0x1c53bb6b]); // SeekHead, Info, Tracks, Cues

function retain(state, start, end) {
  if (end <= start || end - start > maxMetadataBytes) return;
  const ranges = [];
  for (const range of [...state.ranges, [start, end]].sort((a, b) => a[0] - b[0])) {
    const last = ranges.at(-1);
    if (last && range[0] <= last[1]) last[1] = Math.max(last[1], range[1]); else ranges.push([...range]);
  }
  const bytes = ranges.reduce((sum, [from, to]) => sum + to - from, 0);
  if (ranges.length <= maxRanges && bytes <= maxMetadataBytes) { state.ranges = ranges; state.bytes = bytes; }
}
function integer(bytes) {
  let value = 0;
  for (const byte of bytes) { value = value * 256 + byte; if (!Number.isSafeInteger(value)) return null; }
  return value;
}
function vint(bytes, offset, id = false) {
  const first = bytes[offset]; if (!first) return null;
  let length = 1, mask = 0x80;
  while (!(first & mask)) { length++; mask >>= 1; }
  if (length > (id ? 4 : 8) || offset + length > bytes.length) return null;
  let value = id ? first : first & (mask - 1), unknown = !id && value === mask - 1;
  for (let index = 1; index < length; index++) {
    value = value * 256 + bytes[offset + index]; unknown &&= bytes[offset + index] === 255;
  }
  return unknown ? { length, value: null } : Number.isSafeInteger(value) ? { length, value } : null;
}
function element(bytes, offset, absolute, limit) {
  const id = vint(bytes, offset, true); if (!id) return null;
  const size = vint(bytes, offset + id.length); if (!size) return null;
  const header = id.length + size.length, end = size.value === null ? limit : absolute + header + size.value;
  return Number.isSafeInteger(end) && end <= limit && end >= absolute + header
    ? { id: id.value, start: absolute, body: absolute + header, end, unknown: size.value === null } : null;
}
function seekTargets(bytes, absolute, limit) {
  const result = [];
  for (let cursor = 0, count = 0; cursor < bytes.length && count++ < maxElements;) {
    const entry = element(bytes, cursor, absolute + cursor, absolute + bytes.length); if (!entry || entry.unknown) break;
    if (entry.id === 0x4dbb) { // Seek
      let id, position;
      for (let child = entry.body - absolute; child < entry.end - absolute;) {
        const item = element(bytes, child, absolute + child, entry.end); if (!item || item.unknown) break;
        const payload = bytes.subarray(item.body - absolute, item.end - absolute);
        if (payload.length <= 8) {
          if (item.id === 0x53ab) id = integer(payload);
          if (item.id === 0x53ac) position = integer(payload);
        }
        child = item.end - absolute;
      }
      if (retainedEBML.has(id) && Number.isSafeInteger(position) && position >= 0 && position < limit) result.push({ id, position });
    }
    cursor = entry.end - absolute;
  }
  return result;
}

export async function inspectCachedContainer(cache, resource, incoming) {
  const { owner, meta } = resource;
  if (!resource.forwardCache || owner.music || owner.speculative || !meta || !owner.enabled || owner.closed) return;
  const identity = JSON.stringify([owner.cacheRevision, meta.total, meta.validator, meta.representation]);
  let state = resource.containerMetadata;
  if (!state || state.identity !== identity)
    state = resource.containerMetadata = { identity, revision: owner.cacheRevision, ranges: [], bytes: 0, tasks: [{ position: 0 }], seen: new Map(), count: 0 };
  if (!state.tasks.length || state.count >= maxElements) return;
  // A saved cursor avoids scanning the prefix on every media block. Retry only
  // when this write supplies a missing header/body, including split headers.
  const relevant = task => !task.wait || task.wait[0] < incoming.start + incoming.length && task.wait[1] > incoming.start;
  if (!state.tasks.some(relevant)) return;
  const raw = async (start, length, task) => {
    const end = start + length;
    if (end > meta.total) return null;
    const chunks = [];
    for (let position = start; position < end;) {
      // Read stored blocks without incrementing hits or changing their LRU age.
      const block = [...(resource.pages.get(Math.floor(position / cache.blockBytes))?.values() || [])]
        .find(value => value.revision === owner.cacheRevision && value.start <= position && position < value.start + value.length);
      if (!block) { task.wait = [position, end]; return null; }
      const length = Math.min(end, block.start + block.length) - position;
      const handle = await fsOpen(block.file);
      try {
        const data = Buffer.alloc(length), { bytesRead } = await handle.read(data, 0, length, position - block.start);
        if (bytesRead !== length) { task.wait = [position, end]; return null; }
        chunks.push(data); position += length;
      } finally { await handle.close(); }
    }
    task.wait = null; return Buffer.concat(chunks);
  };
  let progress = true;
  while (progress && state.tasks.length && state.count < maxElements) {
    progress = false;
    for (const task of [...state.tasks]) {
      if (state.count >= maxElements) break;
      if (!relevant(task)) continue;
      const position = task.position;
      if (position >= meta.total || state.seen.has(position)) {
        // A SeekHead target may be parsed before the sequential cursor reaches
        // it. Continue past it so later prefix elements/padding remain known.
        const next = state.seen.get(position);
        if (!task.single && next > position && next < meta.total) { task.position = next; progress = true; }
        else state.tasks.splice(state.tasks.indexOf(task), 1);
        continue;
      }
      let header = await raw(position, Math.min(8, meta.total - position), task);
      if (!header) continue;
      if (!state.format) {
        state.format = header.length >= 4 && header.readUInt32BE(0) === EBML ? 'mkv'
          : header.length >= 8 && ['ftyp', 'moov', 'mdat', 'free', 'wide'].includes(header.toString('ascii', 4, 8)) ? 'mp4' : 'unknown';
      }
      if (state.format === 'mp4') {
        if (header.length < 8) { state.tasks = []; return; }
        let size = header.readUInt32BE(0), headerSize = 8;
        const type = header.toString('ascii', 4, 8);
        if (size === 1) {
          if (position + 16 > meta.total) { state.tasks = []; return; }
          header = await raw(position, 16, task); if (!header) continue;
          size = Number(header.readBigUInt64BE(8)); headerSize = 16;
        }
        if (size === 0) size = meta.total - position;
        if (!Number.isSafeInteger(size) || size < headerSize || !Number.isSafeInteger(position + size) || position + size > meta.total) {
          state.tasks = []; return;
        }
        if (['ftyp', 'moov', 'sidx', 'mfra'].includes(type)) retain(state, position, position + size);
        else if (type !== 'moof') retain(state, position, position + headerSize);
        if (type === 'moov') state.movie = true;
        task.position += size;
        if (state.movie && ['mdat', 'moof'].includes(type)) state.tasks = [];
      } else if (state.format === 'mkv') {
        const id = vint(header, 0, true), first = id && header[id.length];
        if (first) {
          let length = 1, mask = 0x80;
          while (!(first & mask)) { length++; mask >>= 1; }
          if (id.length + length > header.length && position + id.length + length <= meta.total) {
            header = await raw(position, id.length + length, task); if (!header) continue;
          }
        }
        const item = element(header, 0, position, meta.total);
        if (!item || task.id && item.id !== task.id || item.unknown && item.id !== SEGMENT && item.id !== CLUSTER) {
          state.tasks.splice(state.tasks.indexOf(task), 1); continue;
        }
        if (item.id === SEEK_HEAD && item.end - item.body <= maxSeekHead) {
          const bytes = await raw(item.body, item.end - item.body, task);
          if (!bytes) continue;
          for (const target of seekTargets(bytes, item.body, meta.total - state.segment)) {
            const offset = state.segment + target.position;
            if (!state.seen.has(offset) && !state.tasks.some(value => value.position === offset) && state.tasks.length < maxRanges)
              state.tasks.push({ position: offset, id: target.id, single: true });
          }
        }
        if (item.id === EBML || retainedEBML.has(item.id)) retain(state, position, item.end);
        else if (item.id === SEGMENT || item.id !== CLUSTER) retain(state, position, item.body);
        if (item.id === CLUSTER && !task.single && !state.firstCluster) {
          // libavformat skips short Void/Tags elements by reading through them.
          // Keep the actual container prefix up to the first Cluster header;
          // sparse structural islands alone cannot complete that initial read.
          retain(state, 0, item.body); state.firstCluster = true;
        }
        if (item.id === SEGMENT) { state.segment = item.body; task.position = item.body; }
        else task.position = item.end;
        if (task.single || item.id === CLUSTER && item.unknown) state.tasks.splice(state.tasks.indexOf(task), 1);
      } else { state.tasks = []; return; }
      state.seen.set(position, task.position); state.count++; progress = true;
    }
  }
}

export function retainedBlockRanges(block) {
  const state = block.resource.containerMetadata;
  if (!state || state.revision !== block.resource.owner.cacheRevision || block.revision !== state.revision) return [];
  const end = block.start + block.length, ranges = [];
  for (const [from, to] of state.ranges) {
    const start = Math.max(from, block.start), finish = Math.min(to, end);
    if (finish > start) ranges.push([start, finish]);
  }
  ranges.sort((a, b) => a[0] - b[0]);
  const merged = [];
  for (const range of ranges) {
    const last = merged.at(-1);
    if (last && range[0] <= last[1]) last[1] = Math.max(last[1], range[1]); else merged.push(range);
  }
  return merged;
}
