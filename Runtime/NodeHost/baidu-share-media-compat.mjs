import { createHash } from 'node:crypto';

// Matches catpawopen's shared VIDEO_EXTENSIONS; only category6 needs fallback.
export function baiduShareMedia(item) {
  if (!item || Number(item.isdir) === 1) return false;
  if (item.category === '1' || item.category === 1) return true;
  const name = item.server_filename || item.path?.split('/').pop() || '';
  return Number(item.category) === 6 && /\.(mp4|mkv|avi|mov|flv|wmv|m3u8|ts|rmvb|webm|m4v|mpg|mpeg|3gp|f4v|vob|rm|iso|asf|divx|m2ts)$/i.test(name);
}

const bundleHash = '859dde7536c49ac68bef1fdda220aed30de2c966a72279258ac204b4ea13ab6c';
const methods = [
  {
    "name": "loadShareList",
    "length": 3329,
    "sha256": "2be9297a08db9d9b10aa5d49a724040f03d12c85d48143546869de22475a489c",
    "before": "if(x.category===\"1\"||x.category===1)",
    "parameter": "x"
  },
  {
    "name": "getSharepath",
    "length": 1655,
    "sha256": "3b4a1b6c8c765bf46d3bef3a703cfa9f6771fc83953e50ff0fc3e289b2c29ce5",
    "before": "if(u.category===\"1\"||u.category===1)",
    "parameter": "u"
  }
];

export function adaptBaiduShareMedia(original, source = original) {
  if (createHash('sha256').update(original).digest('hex') !== bundleHash) return { source, applied: false };
  const replacements = [];
  for (const method of methods) {
    const marker = 'async ' + method.name + '(';
    const start = source.indexOf(marker);
    if (start < 0 || source.indexOf(marker, start + marker.length) >= 0) return { source, applied: false };
    const before = source.slice(start, start + method.length);
    if (createHash('sha256').update(before).digest('hex') !== method.sha256 || before.split(method.before).length !== 2)
      return { source, applied: false };
    const after = before.replace(method.before, () => 'if((' + baiduShareMedia.toString() + ')(' + method.parameter + '))');
    replacements.push({ start, length: method.length, after });
  }
  for (const { start, length, after } of replacements.sort((a,b) => b.start-a.start))
    source = source.slice(0,start) + after + source.slice(start+length);
  return { source, applied: true };
}
