"""The CatVod Python spider base class that TVBox subscriptions import as `base.spider`.

Method names and defaults follow the TVBox pyramid contract so existing spiders run unmodified.
The host (`host.py`) installs the proxy URL, cache file, and module loader through `_runtime`, or per
source through a spider's `_tvbox_runtime` when one interpreter runs many sources (iOS and tvOS).
"""
import base64
import hashlib
import json
import os
import re
import time
from abc import ABCMeta
from contextvars import ContextVar
from importlib.machinery import SourceFileLoader
from urllib.parse import urlencode

import requests


class _Runtime:
    proxy_url = 'http://127.0.0.1:-1/proxy?do=py'
    cache_file = None
    load_module = None


_runtime = _Runtime()
_constructing = ContextVar('crawler_constructor_runtime', default=None)


def _runtime_of(spider):
    return getattr(spider, '_tvbox_runtime', None) or _constructing.get() or _runtime


class _Resource:
    def __init__(self, name):
        self.name = name

    def __get__(self, instance, owner):
        if instance is None:
            return self
        runtime = _runtime_of(instance)
        return runtime if self.name == 'runtime' else getattr(runtime, self.name)


class _UnavailableJavaScript:
    def eval(self, source, options=None):
        raise NotImplementedError('Yingxia has no Python-to-QuickJS bridge')


def _read_cache(runtime):
    try:
        with open(runtime.cache_file, encoding='utf-8') as stream:
            return json.load(stream)
    except (OSError, TypeError, ValueError):
        return {}


def _write_cache(runtime, values):
    if not runtime.cache_file:
        return
    temporary = runtime.cache_file + '.tmp'
    with open(temporary, 'w', encoding='utf-8') as stream:
        json.dump(values, stream, ensure_ascii=False)
    os.replace(temporary, runtime.cache_file)


class Spider(metaclass=ABCMeta):
    runtime = _Resource('runtime')
    net = _Resource('net')
    local = _Resource('local')
    js = _UnavailableJavaScript()

    def __init__(self):
        self.extend = ''

    def init(self, extend=''):
        pass

    def homeContent(self, filter):
        return {'class': []}

    def homeVideoContent(self):
        return {'list': []}

    def categoryContent(self, tid, pg, filter, extend):
        return {'list': []}

    def detailContent(self, ids):
        return {'list': []}

    def searchContent(self, key, quick, pg='1'):
        return {'list': []}

    def searchContentPage(self, key, quick, pg):
        return self.searchContent(key, quick, pg)

    def playerContent(self, flag, id, vipFlags):
        return {}

    def liveContent(self, url):
        return ''

    def localProxy(self, param):
        return [404, 'text/plain', '']

    def proxy(self, params):
        return [404, 'text/plain', '']

    def isVideoFormat(self, url):
        return False

    def manualVideoCheck(self):
        return False

    def action(self, action):
        return {}

    def destroy(self):
        pass

    def getName(self):
        return ''

    def getDependence(self):
        return []

    def setExtendInfo(self, extend):
        self.extend = extend

    def loadSpider(self, name):
        runtime = _runtime_of(self)
        token = _constructing.set(runtime)
        try:
            spider = self.loadModule(name).Spider()
        finally:
            _constructing.reset(token)
        spider._tvbox_runtime = runtime
        return spider

    def loadModule(self, name):
        runtime = _runtime_of(self)
        if runtime.load_module:
            return runtime.load_module(name)
        path = os.path.join('..', 'plugin', name + '.py')
        return SourceFileLoader(name, path).load_module()

    def regStr(self, reg, src, group=1):
        match = re.search(reg, src)
        return match.group(group) if match else ''

    def removeHtmlTags(self, src):
        return re.sub('<.*?>', '', src)

    def cleanText(self, src):
        return re.sub('[\U0001F600-\U0001F64F\U0001F300-\U0001F5FF\U0001F680-\U0001F6FF\U0001F1E0-\U0001F1FF]', '', src)

    def fetch(self, url, params=None, cookies=None, headers=None, timeout=5, verify=True, stream=False, allow_redirects=True):
        response = requests.get(url, params=params, cookies=cookies, headers=headers, timeout=timeout,
                                verify=verify, stream=stream, allow_redirects=allow_redirects)
        response.encoding = 'utf-8'
        return response

    def post(self, url, params=None, data=None, json=None, cookies=None, headers=None, timeout=5, verify=True, stream=False, allow_redirects=True):
        response = requests.post(url, params=params, data=data, json=json, cookies=cookies, headers=headers, timeout=timeout,
                                 verify=verify, stream=stream, allow_redirects=allow_redirects)
        response.encoding = 'utf-8'
        return response

    def html(self, content):
        from lxml import etree
        return etree.HTML(content)

    def str2json(self, text):
        return json.loads(text)

    def json2str(self, value):
        return json.dumps(value, ensure_ascii=False)

    def e64(self, text):
        return base64.b64encode(str(text).encode('utf-8')).decode('utf-8')

    def d64(self, text):
        return base64.b64decode(str(text).encode('utf-8')).decode('utf-8')

    def md5(self, text):
        return hashlib.md5(str(text).encode('utf-8')).hexdigest()

    def getProxyUrl(self, local=True):
        return _runtime_of(self).proxy_url

    def proxyUrl(self, params=None, local=True):
        if type(local) is not bool:
            raise TypeError('local must be a boolean')
        if params is None:
            params = {}
        if not isinstance(params, dict) or any(not isinstance(key, str) or not isinstance(value, str)
                                               for key, value in params.items()):
            raise TypeError('proxyUrl parameters must have string keys and values')
        if 'do' in params or 'siteKey' in params:
            raise ValueError('do and siteKey are reserved proxy parameters')
        if not local:
            raise NotImplementedError('Yingxia Python proxy is available on this device via loopback')
        runtime = _runtime_of(self)
        query = urlencode({'do': 'py', 'siteKey': runtime.site_key, **params})
        return runtime.proxy_url.split('?', 1)[0] + '?' + query

    def dialog(self, options, callback=None):
        raise NotImplementedError('Yingxia has no Python crawler dialog bridge')

    def danmakuUrl(self, id):
        raise NotImplementedError('Yingxia has no Python crawler danmaku callback route')

    def log(self, message):
        print(json.dumps(message, ensure_ascii=False) if isinstance(message, (dict, list)) else message, flush=True)

    def getCache(self, key):
        value = _read_cache(_runtime_of(self)).get(key)
        if isinstance(value, dict) and 'expiresAt' in value and value['expiresAt'] < int(time.time()):
            self.delCache(key)
            return None
        return value

    def setCache(self, key, value):
        runtime = _runtime_of(self)
        values = _read_cache(runtime)
        values[key] = str(value) if isinstance(value, (int, float)) else value
        _write_cache(runtime, values)
        return 'succeed'

    def delCache(self, key):
        runtime = _runtime_of(self)
        values = _read_cache(runtime)
        values.pop(key, None)
        _write_cache(runtime, values)
        return 'succeed'
