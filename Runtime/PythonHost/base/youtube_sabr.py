"""Transport isolation for the reviewed youtube-sabr1023 source revision.

FFmpeg opens every DASH representation while reading the header. That source
interprets an inactive itag request as a global track switch and enables Direct
mode. Give each declared pair its own source transport state instead. The MPD,
selection, accounts and original SABR/Direct implementation stay source-owned.
"""
from collections import OrderedDict
import copy
from hashlib import sha256
import threading
import types
from uuid import uuid4


SOURCE_SHA256 = 'b6d0122cb232a934c929741f556060d69d365ea9cd78e65abe0f479da2bbb179'
TOKEN = '_yx_sabr'


def for_source(spider, path, check_cancelled):
    """Unknown revisions and unrelated sources keep their normal proxy behavior."""
    required = ('_proxy_sabr', '_proxy_sabr_mpd', '_activate_sabr_itag',
                '_sabr_reload_session', 'getCache', 'setCache')
    if not all(callable(getattr(spider, name, None)) for name in required):
        return None
    if not callable(getattr(getattr(spider, 'yt', None), 'sabr_get_segment', None)):
        return None
    try:
        with open(path, 'rb') as stream:
            digest = sha256(stream.read()).hexdigest()
    except (OSError, TypeError):
        return None
    return SABRProxy(spider, check_cancelled) if digest == SOURCE_SHA256 else None


def _media_bytes(value, seen=None):
    """Count retained buffers, counting shared immutable bytes only once."""
    seen = set() if seen is None else seen
    if id(value) in seen:
        return 0
    seen.add(id(value))
    if isinstance(value, (bytes, bytearray, memoryview)):
        return len(value)
    if isinstance(value, dict):
        return sum(_media_bytes(item, seen) for item in tuple(value.values()))
    if isinstance(value, (list, tuple)):
        return sum(_media_bytes(item, seen) for item in value)
    return 0


class _Track:
    def __init__(self, owner, generation, video):
        self.owner = owner
        self.busy = 0
        self.retired = False
        self.generation = generation
        self.spider = clone = copy.copy(owner.spider)
        clone.yt = copy.copy(owner.spider.yt)
        clone.yt.sabr_state = {}
        clone.header = dict(owner.spider.header)
        clone.sabr_switch_lock = threading.RLock()
        clone._dcont_lock = threading.RLock()
        clone._refresh_url_lock = threading.RLock()
        clone._dwebm_locks_guard = threading.Lock()
        clone._dwebm_track_locks = {}
        clone._dwebm_seg_cache = _MediaCache(self)
        clone._dwebm_inflight = set()
        data = copy.deepcopy(generation['data'])
        data['video_item'] = copy.deepcopy(video)
        audio = data['audio_item']
        self.video_itag = int(video['itag'])
        self.audio_itag = int(audio['itag'])
        vid = generation['vid']
        data['state_key'] = f'{vid}:sabr:{video.get("client") or "VISIONOS"}:{self.video_itag}:{self.audio_itag}'
        data['sabr_candidates'] = [candidate for candidate in data.get('sabr_candidates', [])
            if self.exact(candidate.get('video_item')) and self.exact(candidate.get('audio_item'))]
        data['active_index'] = 0
        self.cache = clone._local_cache = {'yt_sabr_' + vid: data}

        def get_cache(_, key):
            return self.cache.get(key) if key.startswith('yt_sabr_') else owner.spider.getCache(key)

        def set_cache(_, key, value):
            if key.startswith('yt_sabr_'):
                with owner.condition:
                    if not self.retired:
                        self.cache[key] = value
            else:
                owner.spider.setCache(key, value)

        clone.getCache = types.MethodType(get_cache, clone)
        clone.setCache = types.MethodType(set_cache, clone)
        clone.yt.sabr_reload_hook = clone._sabr_reload_session
        # Source reload/Direct builders otherwise fall back to their first format
        # when the requested itag is unavailable. Never serve another codec or HDR
        # format under this representation's existing initialization/metadata.
        extract = clone.yt.extract

        def exact_extract(*args, **kwargs):
            result = dict(extract(*args, **kwargs))
            for name in ('formats', 'sabr_formats'):
                result[name] = [item for item in result.get(name, []) if self.exact(item)]
            return result

        clone.yt.extract = exact_extract
        # Existing source background tasks must pin their buffers too. A task
        # queued just before eviction is harmless when it eventually starts.
        self._pin_method('_build_direct_webm_cont', None)
        self._pin_method('_serve_direct_webm_segment', (None, {'error': 'SABR context retired'}))

    def exact(self, item):
        if not isinstance(item, dict):
            return False
        wanted = self.audio_itag if item.get('vcodec') == 'none' else self.video_itag
        return int(item.get('itag') or 0) == wanted

    def _pin_method(self, name, expired):
        method = getattr(self.spider, name)

        def pinned(*args, **kwargs):
            with self.owner.condition:
                if self.retired or self.owner.closed:
                    return expired
                self.busy += 1
            try:
                return method(*args, **kwargs)
            finally:
                self.owner.release(self)

        setattr(self.spider, name, pinned)

    def size(self):
        return _media_bytes((self.cache, self.spider.yt.sabr_state, self.spider._dwebm_seg_cache))

    def retire(self):
        self.retired = True
        self.cache.clear()
        self.spider.yt.sabr_state.clear()
        self.spider._dwebm_seg_cache.clear()
        self.spider._dwebm_track_locks.clear()


class _MediaCache(dict):
    """A source prefetch may publish once more after its inner serve returns."""
    def __init__(self, context):
        self.context = context

    def __setitem__(self, key, value):
        with self.context.owner.condition:
            if not self.context.retired:
                super().__setitem__(key, value)


class SABRProxy:
    # Six video pairs cover the reviewed HDR manifest. Other declared tracks can
    # be recreated on demand; these are transport caches, never the track catalog.
    max_contexts = 6
    max_generations = 4
    max_cached_bytes = 48 * 1024 * 1024

    def __init__(self, spider, check_cancelled):
        self.spider = spider
        self.check_cancelled = check_cancelled
        self.condition = threading.Condition(threading.RLock())
        self.generations = OrderedDict()
        self.contexts = OrderedDict()
        self.closed = False

    def manifest(self, params, legacy):
        vid = params.get('vid')
        cache_key = 'yt_sabr_' + str(vid)
        data = self.spider.getCache(cache_key)
        if not data:
            result = legacy(params)  # Preserve the source's cache-miss extraction.
            if not result or result[0] != 200:
                return result
            data = self.spider.getCache(cache_key)
        if not isinstance(data, dict) or not data.get('video_item') or not data.get('audio_item'):
            return legacy(params)
        data = copy.deepcopy(data)
        # Render from the same snapshot that owns the child requests. A concurrent
        # playerContent call can replace the source cache between either read.
        renderer = copy.copy(self.spider)
        renderer.getCache = lambda key: data if key == cache_key else self.spider.getCache(key)
        result = list(renderer._proxy_sabr_mpd(params))
        body = result[2]
        if not isinstance(body, str) or '&amp;type=sabr&amp;' not in body:
            return result
        token = uuid4().hex
        with self.condition:
            if self.closed:
                return [410, 'text/plain', 'SABR session closed']
            self.generations[token] = {'vid': vid, 'data': data}
            while len(self.generations) > self.max_generations:
                self.generations.popitem(last=False)
            self._trim()
        result[2] = body.replace('&amp;type=sabr&amp;', '&amp;type=sabr&amp;' + TOKEN + '=' + token + '&amp;')
        return result

    def dispatch(self, params, legacy):
        if params.get('do') != 'py':
            return legacy(params)
        if params.get('type') == 'sabr_mpd':
            return self.manifest(params, legacy)
        if params.get('type') != 'sabr':
            return legacy(params)
        token = params.get(TOKEN)
        with self.condition:
            generation = self.generations.get(token)
            if self.closed or not generation or params.get('vid') != generation['vid']:
                return [410, 'text/plain', 'SABR playback expired; reopen the manifest']
            data = generation['data']
            track = params.get('track') or 'video'
            if track not in ('video', 'audio'):
                return [400, 'text/plain', 'Invalid SABR track']
            try:
                itag = int(params.get('itag') or data['video_item']['itag']) if track == 'video' else int(data['video_item']['itag'])
            except (ValueError, TypeError):
                return [400, 'text/plain', 'Invalid SABR itag']
            video = next((item for item in [data['video_item']] + data.get('sabr_video_options', [])
                          if int(item.get('itag') or 0) == itag), None)
            if video is None:
                return [404, 'text/plain', 'SABR representation unavailable']
            key = (token, itag)
            while key not in self.contexts and len(self.contexts) >= self.max_contexts:
                if self._evict_one():
                    continue
                self.condition.wait(.05)
                self.check_cancelled()
                if self.closed or token not in self.generations:
                    return [410, 'text/plain', 'SABR playback expired']
            context = self.contexts.get(key)
            if context is None:
                context = self.contexts[key] = _Track(self, generation, video)
            self.contexts.move_to_end(key)
            context.busy += 1
        try:
            self.check_cancelled()
            return context.spider.localProxy(params)
        finally:
            self.release(context)

    def _evict_one(self):
        for key, context in self.contexts.items():
            if not context.busy:
                del self.contexts[key]
                context.retire()
                return True
        return False

    def _trim(self):
        for key, context in tuple(self.contexts.items()):
            if not context.busy and (self.closed or key[0] not in self.generations):
                del self.contexts[key]
                context.retire()
        while sum(context.size() for context in self.contexts.values()) > self.max_cached_bytes:
            if not self._evict_one():
                break  # Active requests release their buffers at the next completion.

    def release(self, context):
        with self.condition:
            context.busy -= 1
            self._trim()
            self.condition.notify_all()

    def close(self):
        with self.condition:
            self.closed = True
            self.generations.clear()
            self._trim()
            self.condition.notify_all()
