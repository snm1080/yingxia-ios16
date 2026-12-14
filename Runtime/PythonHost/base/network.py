"""Synchronous CatVod crawler resources for the embedded Python host."""

import base64
from concurrent.futures import ThreadPoolExecutor
from contextvars import ContextVar
import json
import os
from pathlib import Path
import socket
import tempfile
import threading
import time
from weakref import WeakSet

import requests
from urllib3.exceptions import HTTPError


_disk_locks = [threading.RLock() for _ in range(32)]
_active_deadline = ContextVar('crawler_call_deadline', default=None)
_USER_AGENT = (
    'Mozilla/5.0 (iPhone; CPU iPhone OS 16_2 like Mac OS X) '
    'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.2 Mobile/15E148 Safari/604.1'
)


class JSONStore:
    """An atomic file shared by sessions of the same installed source."""

    def __init__(self, path):
        self.path = Path(path)
        self.lock = _disk_locks[hash(str(self.path)) % len(_disk_locks)]

    def _read(self):
        try:
            return json.loads(self.path.read_text(encoding='utf-8'))
        except FileNotFoundError:
            return {}

    def get(self, key, default=None):
        with self.lock:
            return self._read().get(key, default)

    def set(self, key, value):
        with self.lock:
            values = self._read()
            values[key] = value
            self._write(values)

    def delete(self, key):
        with self.lock:
            values = self._read()
            if key in values:
                del values[key]
                self._write(values)

    def clear(self):
        with self.lock:
            self.path.unlink(missing_ok=True)

    def _write(self, values):
        text = json.dumps(values, ensure_ascii=False, allow_nan=False)
        self.path.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', dir=self.path.parent, delete=False) as stream:
            path = Path(stream.name)
            try:
                stream.write(text)
                stream.close()
                path.replace(self.path)
            finally:
                path.unlink(missing_ok=True)


class _CallDeadline:
    def __init__(self, seconds):
        self.until = time.monotonic() + seconds
        self.lock = threading.Lock()
        self.responses = WeakSet()
        self.stopped = False
        self.timer = threading.Timer(seconds, self.expire)
        self.timer.daemon = True
        self.timer.start()

    def track(self, response, interrupt):
        with self.lock:
            self.responses.add(response)
            self.interrupt = interrupt
            stopped = self.stopped
        if stopped:
            interrupt(response)
            self.check()

    def expire(self):
        with self.lock:
            self.stopped = True
            responses = list(self.responses)
        for response in responses:
            self.interrupt(response)

    def check(self):
        if self.stopped or time.monotonic() >= self.until:
            raise requests.Timeout('The HTTP call exceeded callTimeout')

    def close(self):
        self.timer.cancel()
        with self.lock:
            self.responses.clear()


def track_http_deadline(response, interrupt):
    deadline = _active_deadline.get()
    if deadline is not None:
        deadline.track(response, interrupt)


class StreamReader:
    def __init__(self, response, client, deadline):
        self.response = response
        self.client = client
        self.deadline = deadline
        self.closed = False

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def read(self, size=65536):
        if type(size) is not int or not 1 <= size <= 1048576:
            raise ValueError('size must be an integer from 1 to 1048576')
        return self._read(size, decode_content=False)

    def decoded_chunks(self):
        while chunk := self._read(65536, decode_content=True):
            yield chunk

    def _read(self, size, decode_content):
        if self.closed:
            return None
        try:
            if self.deadline:
                self.deadline.check()
            chunk = self.response.raw.read(size, decode_content=decode_content)
            if self.deadline:
                self.deadline.check()
        except BaseException:
            self.close()
            raise
        if not chunk:
            self.close()
            return None
        return chunk

    def close(self):
        if not self.closed:
            self.closed = True
            try:
                self.response.close()
            finally:
                self.client.close()
                if self.deadline:
                    self.deadline.close()

    def stop(self):
        # Interrupt the socket before closing a reader that may be blocked on it.
        try:
            self.response.raw._fp.fp.raw._sock.shutdown(socket.SHUT_RDWR)
        except (AttributeError, OSError):
            pass
        self.close()


def _generator_chunks(body):
    try:
        for chunk in body:
            if isinstance(chunk, memoryview) and chunk.contiguous:
                yield chunk.tobytes()
            elif isinstance(chunk, (bytes, bytearray)):
                yield chunk
            else:
                raise TypeError('Stream chunks must be bytes, bytearray or contiguous memoryview')
    finally:
        close = getattr(body, 'close', None)
        if close:
            close()


def _options(options):
    if options is None:
        return {}
    if not isinstance(options, dict):
        raise TypeError('options must be a dictionary')
    return options


def _number(value, name, minimum=0):
    if type(value) is not int or value < minimum:
        raise ValueError(f'{name} must be an integer greater than or equal to {minimum}')
    return value


def _form_text(value):
    if value is None:
        return ''
    if isinstance(value, str):
        return value.strip()
    return json.dumps(value, ensure_ascii=False, separators=(',', ':'), allow_nan=False)


def _request_arguments(options):
    method = options.get('method', 'GET').upper()
    arguments = {'headers': options.get('headers'), 'allow_redirects': options.get('redirect', 1) != 0}
    if 'params' in options and options['params'] is not None:
        arguments['params'] = options['params']
    has_data, has_body = 'data' in options, 'body' in options
    if has_data and has_body:
        raise ValueError('data and body are mutually exclusive')
    if (has_data or has_body) and method in ('GET', 'HEAD'):
        raise ValueError('GET and HEAD cannot carry a request body')
    if has_body:
        body = options['body']
        arguments['data'] = body.encode('utf-8') if isinstance(body, str) else bytes(body)
    elif has_data:
        data = options['data']
        post_type = options.get('postType', 'json')
        if post_type == 'json':
            arguments['data'] = json.dumps(data, ensure_ascii=False, allow_nan=False).encode('utf-8')
            arguments['headers'] = requests.structures.CaseInsensitiveDict(arguments['headers'] or {})
            arguments['headers'].setdefault('Content-Type', 'application/json')
        elif post_type in ('form', 'form-data'):
            if not isinstance(data, dict):
                raise TypeError(f'{post_type} data must be a dictionary')
            fields = {key: _form_text(value) for key, value in data.items()}
            if post_type == 'form':
                arguments['data'] = fields
            else:
                arguments['files'] = {key: (None, value) for key, value in fields.items()}
        else:
            raise ValueError('Unknown postType')
    return method, arguments


def _response_headers(response, decoded=False):
    ignored = {'content-encoding', 'content-length'} if decoded else set()
    headers = {}
    for name in response.raw.headers:
        if name.lower() not in ignored:
            values = response.raw.headers.getlist(name)
            headers[name] = values[0] if len(values) == 1 else values
    return headers


def _set_cookie(jar, response, request):
    jar.extract_cookies(requests.cookies.MockResponse(response), requests.cookies.MockRequest(request))


class Net:
    def __init__(self, persistent=None, isolated=False):
        self.persistent = persistent
        self.isolated = isolated
        self.cookies = requests.cookies.RequestsCookieJar()
        self.lock = threading.RLock()
        self.cache = {}
        self.loading = {}
        self.children = WeakSet()
        self.readers = WeakSet()
        self.closed = False

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def _check_open(self):
        if self.closed:
            raise RuntimeError('The network session has closed')

    def _open(self, url, options):
        timeout = _number(options.get('timeout', 10000), 'timeout', 1) / 1000
        call_timeout = options.get('callTimeout')
        method, arguments = _request_arguments(options)
        use_cookies = self.isolated or options.get('cookie') is True
        with self.lock:
            self._check_open()
            client = requests.Session()
            if use_cookies:
                client.cookies.update(self.cookies)
        deadline = None
        response = None
        try:
            if call_timeout is not None:
                total = _number(call_timeout, 'callTimeout', 1) / 1000
                deadline = _CallDeadline(total)
                timeout = min(timeout, total)
            token = _active_deadline.set(deadline)
            try:
                response = client.request(method, url, timeout=timeout, stream=True, **arguments)
            finally:
                _active_deadline.reset(token)
            if deadline:
                deadline.check()
            reader = StreamReader(response, client, deadline)
            with self.lock:
                self._check_open()
                if use_cookies:
                    # Merge only cookies sent by servers during this call. Concurrent
                    # batch requests must never overwrite a newer cookie with their snapshot.
                    for transfer in (*response.history, response):
                        message = transfer.raw._original_response
                        if message is not None:
                            _set_cookie(self.cookies, message.msg, transfer.request)
                self.readers.add(reader)
            return reader
        except BaseException:
            if response is not None:
                response.close()
            client.close()
            if deadline:
                deadline.close()
            raise

    def req(self, url, options=None):
        options = _options(options)
        mode = options.get('buffer', 0)
        if type(mode) is not int or not 0 <= mode <= 3:
            raise ValueError('buffer must be an integer from 0 to 3')
        try:
            with self._open(url, options) as reader:
                response = reader.response
                raw = response.content
                if reader.deadline:
                    reader.deadline.check()
                if mode == 0:
                    content = response.text
                elif mode == 1:
                    content = [value - 256 if value >= 128 else value for value in raw]
                elif mode == 2:
                    content = base64.b64encode(raw).decode('ascii')
                else:
                    content = raw
                decoded = response.headers.get('Content-Encoding', '').lower()
                headers = _response_headers(response, any(
                    item.strip() in response.raw.CONTENT_DECODERS for item in decoded.split(',')))
                return {'code': response.status_code, 'content': content, 'headers': headers}
        except (requests.RequestException, HTTPError, OSError) as error:
            return {'code': 0, 'content': b'' if mode == 3 else [] if mode == 1 else '',
                    'headers': {}, 'error': str(error)}

    def json(self, url, options=None):
        result = self.req(url, dict(_options(options), buffer=0))
        if result.get('error'):
            raise RuntimeError(result['error'])
        if not 200 <= result['code'] < 300:
            raise RuntimeError(f"HTTP {result['code']}")
        return json.loads(result['content'])

    def openStream(self, url, options=None):
        return self._open(url, _options(options))

    def stream(self, source, options=None):
        if isinstance(source, str):
            try:
                reader = self.openStream(source, options)
            except (requests.RequestException, HTTPError, OSError) as error:
                return {'code': 0, 'contentType': '', 'headers': {}, 'stream': None, 'error': str(error)}
            response = reader.response
            return {'code': response.status_code, 'headers': _response_headers(response),
                    'contentType': response.headers.get('Content-Type', 'application/octet-stream'),
                    'stream': reader}
        if options is not None:
            raise TypeError('A generated stream does not accept HTTP options')
        return _generator_chunks(iter(source))

    def sleep(self, milliseconds):
        time.sleep(_number(milliseconds, 'milliseconds') / 1000)

    def map(self, items, mapper, concurrency=4):
        workers = min(_number(concurrency, 'concurrency', 1), 4)
        self._check_open()
        with ThreadPoolExecutor(max_workers=workers) as executor:
            return list(executor.map(lambda pair: mapper(pair[1], pair[0]), enumerate(items)))

    def batch(self, entries, concurrency=4):
        return self.map(entries, lambda item, _: self.req(item['url'], item.get('options')), concurrency)

    def getUserAgent(self):
        return _USER_AGENT

    def ws(self, url, options=None):
        raise NotImplementedError('Yingxia has no Python crawler WebSocket bridge')

    def connect(self, url, options, callback):
        raise NotImplementedError('Yingxia has no Python crawler WebSocket bridge')

    def getCookie(self, url):
        request = requests.Request('GET', url).prepare()
        with self.lock:
            self._check_open()
            return requests.cookies.get_cookie_header(self.cookies, request) or ''

    def setCookie(self, url, cookie):
        from email.message import Message
        message = Message()
        message['Set-Cookie'] = cookie
        with self.lock:
            self._check_open()
            _set_cookie(self.cookies, message, requests.Request('GET', url).prepare())

    def session(self):
        with self.lock:
            self._check_open()
            child = Net(isolated=True)
            self.children.add(child)
            return child

    def _cached_entry(self, key):
        return self.cache.get(key) or (self.persistent.get(key) if self.persistent else None)

    def cached(self, key, options, loader):
        ttl, persist = self._cache_options(options)
        if not ttl:
            self._check_open()
            return json.loads(json.dumps(loader(), ensure_ascii=False, allow_nan=False))
        with self.lock:
            self._check_open()
            entry = self._cached_entry(key)
            if entry is not None and entry[0] > time.time():
                return json.loads(entry[1])
            if entry is not None and options.get('stale', True):
                self.refresh(key, options, loader)
                return json.loads(entry[1])
            update = (object(), False)
            self.loading[key] = update
        return self._load(key, ttl, persist, loader, update)

    def cachedText(self, key, options, loader):
        return json.dumps(self.cached(key, options, loader), ensure_ascii=False, allow_nan=False)

    def _cache_options(self, options):
        ttl = _number(options['ttl'], 'ttl')
        persist = options.get('persist', False)
        if persist and self.persistent is None:
            raise ValueError('This session cannot persist its network cache')
        return ttl, persist

    def _load(self, key, ttl, persist, loader, update):
        try:
            text = json.dumps(loader(), ensure_ascii=False, allow_nan=False)
            if ttl:
                entry = (time.time() + ttl / 1000, text)
                with self.lock:
                    self._check_open()
                    if self.loading.get(key) is update:
                        if persist:
                            self.persistent.set(key, entry)
                        self.cache[key] = entry
            return json.loads(text)
        finally:
            with self.lock:
                if self.loading.get(key) is update:
                    self.loading.pop(key, None)

    def refresh(self, key, options, loader):
        ttl, persist = self._cache_options(options)
        with self.lock:
            self._check_open()
            pending = self.loading.get(key)
            if pending is not None and pending[1]:
                return
            update = (object(), True)
            self.loading[key] = update

            def load():
                try:
                    self._load(key, ttl, persist, loader, update)
                except Exception:
                    # Retain the previous entry for a later retry.
                    pass

            try:
                threading.Thread(target=load, daemon=True, name='crawler-cache-refresh').start()
            except BaseException:
                if pending is None:
                    self.loading.pop(key, None)
                else:
                    self.loading[key] = pending
                raise

    def peek(self, key):
        with self.lock:
            self._check_open()
            entry = self._cached_entry(key)
            return json.loads(entry[1]) if entry is not None else None

    def clearCache(self, key=None):
        with self.lock:
            self._check_open()
            if key is None:
                self.cache.clear()
                self.loading.clear()
                if self.persistent:
                    self.persistent.clear()
            else:
                self.cache.pop(key, None)
                self.loading.pop(key, None)
                if self.persistent:
                    self.persistent.delete(key)

    def close(self):
        with self.lock:
            if self.closed:
                return
            self.closed = True
            readers, children = list(self.readers), list(self.children)
            self.cache.clear()
            self.loading.clear()
            self.cookies.clear()
        for reader in readers:
            reader.stop()
        for child in children:
            child.close()
