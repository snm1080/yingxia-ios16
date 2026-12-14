// The inspected versions of bili_all restore the profile cookie and then
// eagerly fetch all three network prerequisites at every route entry. Their
// API clients already obtain each prerequisite where the request needs it.
const versions = new Map([
    ['e675fd63ad1d3a00799fa3a73ed7782f774034cb9464f639aea6c554601ec44a', ['rk', 'uLr']],
    ['e10425332270688a983e6eec19cbd2dce12b83078f0324f156058de117f9d4a5', ['ek', 'cLr']],
    ['1ab8021d31a0bbcd42ffee16b739772eb55c14584182e9f4f3f6c191a24b1ce3', ['M8', 'EPr']],
    ['992a3990d0261122727d1c91013cd14f39f86eba290eb738902ef15d12fac067', ['L8', '_Pr']],
    ['f3969ba2de5f552d6c2075e7d59b3846cb28c2734b82645a4c0b21944e06de3e', ['L8', 's9r']],
]);

export function adaptBiliStartup(source, digest) {
    const symbols = versions.get(digest);
    if (!symbols) return source;
    const [prepare, account] = symbols;
    const definition = `async function ${prepare}(e=null,{forceServerCookie:t=!1}={}){await ${account}(e,{force:t})`;
    const start = source.indexOf(definition);
    const end = source.indexOf('}async function ', start + definition.length);
    if (start < 0 || end < 0 || end - start > 450 ||
        !source.slice(start, end).includes('await Promise.all(')) return source;
    return source.slice(0, start) + definition + source.slice(end);
}
