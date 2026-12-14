import { providerJson } from './parity/lib/provider-http.mjs';
import { skipPreferences } from './parity/lib/media-identity.mjs';
import { titleKey } from './parity/lib/tmdb-matching.mjs';

const finite = value => typeof value === 'number' && Number.isFinite(value);
const versionTolerance = duration => Math.max(2, Math.min(10, duration * .005));
function segment(kind, start, end, duration, source) {
  if (!finite(start) || !finite(end) || !finite(duration) || duration <= 0 || start < 0 || end <= start + (source === '手动' ? 0 : 1) ||
    end > duration + .5 || end - start > (source === '手动' ? 3600 : 600) || start >= duration) return null;
  if (source !== '手动' && (duration < 120 ||
    kind === 'opening' && start > Math.min(600, duration / 3) ||
    kind === 'ending' && start < Math.max(duration * .75, duration - 600))) return null;
  return { kind, start, end: Math.min(end, duration), source };
}
function addSafeSegment(segments, row, duration) {
  if (segments.some(item => item.start < row.end && row.start < item.end)) return;
  if (segments.reduce((total, item) => total + item.end - item.start, row.end - row.start) > duration * .4) return;
  segments.push(row);
}

export function chapterSegments(chapters, duration) {
  if (!Array.isArray(chapters) || !finite(duration) || duration <= 0) return [];
  const rows = chapters.filter(row => row && finite(row.time) && row.time >= 0).slice(0, 2000).sort((a, b) => a.time - b.time);
  return rows.flatMap((row, index) => {
    const title = String(row.title || '').trim();
    const kind = /^(?:op|opening|intro|片头)(?:\s*\d+)?(?:\s*[-:：].*)?$/i.test(title) ? 'opening'
      : /^(?:ed|ending|outro|credits|end credits|片尾)(?:\s*\d+)?(?:\s*[-:：].*)?$/i.test(title) ? 'ending' : '';
    if (!kind || kind === 'opening' && row.time > Math.min(600, duration / 3) || kind === 'ending' && row.time < duration / 2) return [];
    const result = segment(kind, row.time, finite(row.end) ? row.end : rows[index + 1]?.time ?? duration, duration, '章节');
    return result ? [result] : [];
  });
}

export function providerSegments(data, duration, provider) {
  if (!data || typeof data !== 'object' || Array.isArray(data)) return [];
  const references = [['group_duration_ms', 1000], ['duration_ms', 1000], ['runtime_ms', 1000], ['duration_sec', 1], ['runtime_sec', 1]];
  for (const [field, scale] of references) {
    if (data[field] === undefined || data[field] === null) continue;
    if (!finite(data[field]) || data[field] <= 0 || Math.abs(data[field] / scale - duration) > versionTolerance(duration)) return [];
  }
  const result = [];
  for (const [field, kind] of [['intro', 'opening'], [provider === 'theintrodb' ? 'credits' : 'outro', 'ending']]) {
    if (data[kind === 'opening' ? 'no_intro' : 'no_outro'] === true) continue;
    const rows = Array.isArray(data[field]) ? data[field] : data[field] ? [data[field]] : [];
    for (const row of rows.slice(0, 30)) {
      if (!row || typeof row !== 'object') continue;
      if (row.confidence !== undefined && (!finite(row.confidence) || row.confidence < .5 || row.confidence > 1)) continue;
      if (['start', 'end'].some(field => finite(row[`${field}_ms`]) && finite(row[`${field}_sec`]) &&
        Math.abs(row[`${field}_ms`] / 1000 - row[`${field}_sec`]) > .002)) continue;
      let start = finite(row.start_ms) ? row.start_ms / 1000 : row.start_sec;
      let end = finite(row.end_ms) ? row.end_ms / 1000 : row.end_sec;
      // TheIntroDB explicitly uses null for an opening at file start and
      // credits continuing to EOF. Missing or invalid numeric fields stay invalid.
      if (provider === 'theintrodb') {
        if (kind === 'opening' && row.start_ms === null) start = 0;
        if (kind === 'ending' && row.end_ms === null) end = duration;
      }
      // Durations select a release; they are not evidence that a different cut has
      // a constant offset. Never move a credit start earlier to fit the file.
      if (kind === 'ending' && data.post_credits) {
        const sceneStart = finite(data.post_credits.start_ms) ? data.post_credits.start_ms / 1000 : data.post_credits.start_sec;
        if (finite(sceneStart) && sceneStart > start && sceneStart < end) end = sceneStart;
      }
      const item = segment(kind, start, end, duration, provider === 'theintrodb' ? 'TheIntroDB' : 'IntroDB');
      if (item && (kind !== 'opening' || item.start <= Math.min(600, duration / 3)) &&
        (kind !== 'ending' || item.start >= duration / 2)) result.push(item);
    }
  }
  return result;
}

function sameIdentity(data, identity, imdb) {
  if (!data || typeof data !== 'object' || Array.isArray(data)) return false;
  const exactNumber = (value, expected) => (typeof value === 'number' || typeof value === 'string' && /^\d+$/.test(value)) && Number(value) === expected;
  return (data.tmdb_id === undefined || exactNumber(data.tmdb_id, identity.tmdbId)) &&
    (data.imdb_id === undefined || !imdb || data.imdb_id === imdb) &&
    (data.type === undefined || data.type === identity.mediaType) &&
    (data.media_type === undefined || data.media_type === identity.mediaType) &&
    (data.is_movie === undefined || data.is_movie === (identity.mediaType === 'movie')) &&
    (identity.mediaType !== 'tv' || (data.season === undefined || exactNumber(data.season, identity.season)) &&
      (data.episode === undefined || exactNumber(data.episode, identity.episode)));
}

function otherDBSegments(data, duration, identity, metadata) {
  if (!Array.isArray(data?.items) || data.has_more === true) return [];
  const aliases = Array.isArray(metadata?.titleAliases) ? metadata.titleAliases.slice(0, 12) : [];
  const titles = new Set([metadata?.title, metadata?.originalTitle, ...aliases].filter(value => typeof value === 'string').map(titleKey).filter(Boolean));
  if (!titles.size) return [];
  const versions = data.items.filter(row => {
    if (!row || row.video_type !== identity.mediaType || row.base_video_list?.video_type !== identity.mediaType ||
      !titles.has(titleKey(row.base_video_list?.video_title)) || !finite(row.version_runtime) || row.version_runtime <= 0 ||
      Math.abs(row.version_runtime - duration) > versionTolerance(duration)) return false;
    const yearMatches = (date, expected) => {
      const year = /^(\d{4})-/.exec(typeof date === 'string' ? date : '')?.[1];
      return !year || !Number.isSafeInteger(expected) || Number(year) === expected;
    };
    if (!yearMatches(row.base_video_list?.date_air, metadata?.year)) return false;
    if (identity.mediaType === 'tv' && (row.base_video_season?.season_number !== identity.season ||
      row.base_video_episode?.episode_number !== identity.episode)) return false;
    if (identity.mediaType === 'tv') {
      // TODB publishes dates on the season/episode objects. TMDB's series year
      // must never be compared with later-season or later-episode premiere years.
      if (!yearMatches(row.base_video_season?.date_air, metadata?.seasonYear) ||
          !yearMatches(row.base_video_episode?.date_air, metadata?.episodeYear)) return false;
    }
    if (identity.mediaType === 'movie' && (row.base_video_season != null || row.base_video_episode != null)) return false;
    return sameIdentity(row, identity, metadata?.imdbId);
  }).sort((a, b) => Math.abs(a.version_runtime - duration) - Math.abs(b.version_runtime - duration));
  if (!versions.length) return [];
  const extract = version => {
    const markers = Array.isArray(version.marker) ? version.marker.slice(0, 200) : [], result = [];
    for (const row of markers) {
      const kind = row?.marker_type === 'intro' ? 'opening' : row?.marker_type === 'credits' ? 'ending' : null;
      if (!kind) continue;
      // TheOtherDB documents nullable marker ends but no EOF meaning. An
      // unbounded credit marker may precede a scene, so require its actual end.
      let end = row.time_end;
      const scene = markers.filter(item => item?.marker_type === 'post_credits' && finite(item.time_start) && item.time_start > row.time_start)
        .sort((a, b) => a.time_start - b.time_start)[0];
      if (scene && finite(end)) end = Math.min(end, scene.time_start);
      const item = segment(kind, row.time_start, end, duration, 'TheOtherDB');
      if (item) addSafeSegment(result, item, duration);
    }
    return result.sort((a, b) => a.start - b.start);
  };
  const chosen = extract(versions[0]), signature = JSON.stringify(chosen);
  const distance = Math.abs(versions[0].version_runtime - duration);
  if (versions.some(row => Math.abs(row.version_runtime - duration) <= distance + 1 && JSON.stringify(extract(row)) !== signature)) return [];
  return chosen;
}

// Native title/episode resolution sends only public metadata to these providers.
export class IntroSkip {
  constructor({ fetchJson = (url, signal, json) => providerJson(url, {
    signal, json, maxBytes: 512 * 1024, timeoutMs: 6000, label: '片头片尾信息',
  }) } = {}) { this.fetchJson = fetchJson; this.cache = new Map(); }
  async lookup(url, signal, json) {
    if (signal?.aborted) throw signal.reason;
    const key = String(url) + (json ? '\n' + JSON.stringify(json) : ''), cached = this.cache.get(key);
    if (cached && cached.expires > Date.now()) return cached.value;
    let value;
    try { value = await this.fetchJson(String(url), signal, json); }
    catch (error) {
      if (error.httpStatus !== 404) throw error;
      value = null; // A missing episode is a valid empty result, not an outage.
    }
    if (signal?.aborted) throw signal.reason;
    this.cache.set(key, { value, expires: Date.now() + 3600_000 });
    while (this.cache.size > 128) this.cache.delete(this.cache.keys().next().value);
    return value;
  }
  async plan(session, { duration, chapters = [] }, signal, resolveIdentity) {
    const preferences = skipPreferences(session.preferences);
    if (session.isLive || session.request?.isLive || session.request?.music || !finite(duration) || duration <= 0) return { segments: [], message: '需要时长已知的点播媒体' };
    const opening = preferences.openingOverride || 0, ending = preferences.endingOverride || 0;
    if (opening + ending >= duration) return { segments: [], message: '片头与片尾总时长不能覆盖正片' };
    const manual = [segment('opening', 0, opening, duration, '手动'), segment('ending', duration - ending, duration, duration, '手动')].filter(Boolean);
    const segments = [...manual];
    for (const row of chapterSegments(chapters, duration)) if (!manual.some(item => item.kind === row.kind)) addSafeSegment(segments, row, duration);
    segments.sort((a,b)=>a.start-b.start);
    if (segments.some(item => item.kind === 'opening') && segments.some(item => item.kind === 'ending')) return { segments };
    const { identity, metadata } = resolveIdentity ? await resolveIdentity(segments) : session;
    const tv = identity?.mediaType === 'tv';
    const known = identity && ['movie', 'tv'].includes(identity.mediaType) && Number.isSafeInteger(identity.tmdbId) && identity.tmdbId > 0 && (!tv || Number.isSafeInteger(identity.season) && identity.season > 0 && Number.isSafeInteger(identity.episode) && identity.episode > 0);
    if (!known) return { segments, message: segments.length ? '' : '未识别到片头片尾，可切换手动时长' };
    const requests = [];
    if (Number.isSafeInteger(identity.tmdbId) && identity.tmdbId > 0) {
      const url = new URL('https://api.theintrodb.org/v4/media');
      url.searchParams.set('tmdb_id', identity.tmdbId);
      if (tv) { url.searchParams.set('season', identity.season); url.searchParams.set('episode', identity.episode); }
      url.searchParams.set('duration_ms', Math.round(duration * 1000));
      url.searchParams.set('details', 'true');
      requests.push({ url, provider: 'theintrodb' });
    }
    const imdb = metadata?.imdbId || metadata?.externalIds?.imdb_id;
    if (/^tt\d{5,12}$/.test(imdb || '')) {
      const url = new URL('https://api.introdb.app/segments');
      url.searchParams.set('imdb_id', imdb);
      if (tv) { url.searchParams.set('season', identity.season); url.searchParams.set('episode', identity.episode); }
      else url.searchParams.set('is_movie', 'true');
      requests.push({ url, provider: 'introdb' });
    }
    if ([metadata?.title, metadata?.originalTitle].some(value => typeof value === 'string' && value.trim())) {
      requests.push({ url: new URL('https://playback.theotherdb.org/api/metadata'), provider: 'theotherdb', json: {
        platform_type: `tmdb_id_${identity.mediaType}`, platform_value: String(identity.tmdbId),
        ...(tv ? { season_number: identity.season, episode_number: identity.episode } : {}),
        includes: ['base_video_list', 'base_video_season', 'base_video_episode', 'marker'], page: 1, page_size: 30,
      } });
    }
    const results = await Promise.allSettled(requests.map(async request => {
      let data = await this.lookup(request.url, signal, request.json);
      if (request.provider === 'theotherdb') {
        if (data?.has_more === true) {
          const next = await this.lookup(request.url, signal, { ...request.json, page: 2 });
          data = Array.isArray(data.items) && Array.isArray(next?.items)
            ? { ...next, items: [...data.items, ...next.items] } : null;
        }
        return otherDBSegments(data, duration, identity, metadata);
      }
      // An incorrect provider/cache episode is never a usable match. Older responses omit these keys.
      if (!sameIdentity(data, identity, imdb)) return [];
      return providerSegments(data, duration, request.provider);
    }));
    if (signal?.aborted) throw signal.reason;
    for (const result of results) if (result.status === 'fulfilled') {
      // Keep all intervals of the selected provider, without mixing release
      // variants from a second provider into the same kind of segment.
      const filled = new Set(segments.map(item => item.kind));
      for (const row of result.value) if (!filled.has(row.kind)) addSafeSegment(segments, row, duration);
    }
    segments.sort((a, b) => a.start - b.start);
    const unavailable = results.some(result => result.status === 'rejected');
    const complete = segments.some(row => row.kind === 'opening') && segments.some(row => row.kind === 'ending');
    return { segments, retryable: unavailable && !complete,
      message: unavailable && !complete ? '在线片头片尾信息暂不可用，已保留本地或已匹配时间'
        : segments.length ? '' : '没有匹配的片头片尾数据，可使用手动时长' };
  }
}
