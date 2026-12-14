// Rebuild the committed, offline-ready Node 24 Telegram bundle from the pinned npm lock.
import fs from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire, builtinModules } from 'node:module';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
const root = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
const source = path.join(root, 'Runtime/NodeHost/vendor/telegram');
const work = path.join(root, 'build/TelegramBundle');
await fs.mkdir(work, { recursive: true });
for (const file of ['package.json', 'package-lock.json', 'entry.cjs']) await fs.copyFile(path.join(source, file), path.join(work, file));
const install = spawnSync('npm', ['ci', '--ignore-scripts', '--no-audit', '--no-fund', '--cache', path.join(work, 'npm-cache')], { cwd: work, stdio: 'inherit' });
if (install.status !== 0) throw new Error('Pinned Telegram dependency install failed');
const require = createRequire(path.join(work, 'package.json'));
const esbuild = require('esbuild');
const output = path.join(root, 'Runtime/NodeHost/vendor/teleproto.cjs');
const igeSource = path.join(source, 'mobile-ige.cjs');
let replacedIGE = false;
const result = await esbuild.build({ absWorkingDir: work, entryPoints: ['entry.cjs'], outfile: output, bundle: true,
  platform: 'node', target: 'node24', format: 'cjs', minify: true, legalComments: 'inline', metafile: true,
  plugins: [{ name: 'ios-node-crypto-ige', setup(build) {
    build.onLoad({ filter: /[\\/]teleproto[\\/]crypto[\\/]IGE\.js$/ }, async () => {
      replacedIGE = true;
      return { contents: await fs.readFile(igeSource, 'utf8'), loader: 'js', resolveDir: source };
    });
  } }],
  define: { 'process.env.CIFRANTE_NATIVE': '"0"' } });
if (!replacedIGE) throw new Error('Telegram IGE module was not replaced with the iOS Node crypto adapter');
const imports = [...new Set(Object.values(result.metafile.outputs).flatMap(output => output.imports.map(item => item.path)))];
if (imports.some(name => !builtinModules.includes(name) && !builtinModules.includes(name.replace(/^node:/, '')))) throw new Error('Bundle has an external non-core import');
const lock = JSON.parse(await fs.readFile(path.join(work, 'package-lock.json'), 'utf8'));
const packages = [...new Set(Object.keys(result.metafile.inputs).filter(name => name.startsWith('node_modules/')).map(name => name.split('/')[1]))].sort();
const sections = [], dependencies = [];
const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');
for (const name of packages) {
  const directory = path.join(work, 'node_modules', name), pkg = JSON.parse(await fs.readFile(path.join(directory, 'package.json'), 'utf8'));
  const licenseFile = (await fs.readdir(directory)).find(file => /^(?:license|copying)(?:\.\w+)?$/i.test(file));
  let license = licenseFile ? await fs.readFile(path.join(directory, licenseFile), 'utf8') : '';
  if (!license && name === 'imurmurhash') {
    const readme = await fs.readFile(path.join(directory, 'README.md'), 'utf8');
    license = readme.slice(readme.indexOf('License (MIT)'));
  }
  if (!license && name === 'store2') {
    // store2's npm archive supplies its MIT copyright in dist/store2.js but omits a LICENSE file.
    const notice = (await fs.readFile(path.join(directory, 'dist/store2.js'), 'utf8')).match(/Copyright[^\n]+/)?.[0];
    if (!notice || pkg.license !== 'MIT') throw new Error('store2 license changed');
    license = notice + '\n\n' + (await fs.readFile(path.join(work, 'node_modules/teleproto/LICENSE'), 'utf8')).slice((await fs.readFile(path.join(work, 'node_modules/teleproto/LICENSE'), 'utf8')).indexOf('Permission is hereby granted'));
  }
  if (!license) throw new Error(`Missing bundled license for ${name}`);
  sections.push(`${name} ${pkg.version} (${pkg.license})\n${license.trim()}`);
  const locked = lock.packages[`node_modules/${name}`];
  dependencies.push({ name, version: pkg.version, license: pkg.license, tarball: locked.resolved, integrity: locked.integrity });
}
await fs.writeFile(path.join(source, 'LICENSES.txt'), sections.join('\n\n------------------------------------------------------------\n\n') + '\n');
const provenance = { bundle: '../teleproto.cjs', sha256: sha256(await fs.readFile(output)), bytes: (await fs.stat(output)).size,
  nodeTarget: 24, builder: { name: 'esbuild', version: esbuild.version }, nativeCifrante: false,
  localPatches: [{ module: 'teleproto/crypto/IGE.js', source: 'mobile-ige.cjs', sha256: sha256(await fs.readFile(igeSource)) }],
  externalImports: imports.sort(), dependencies, lockSHA256: sha256(await fs.readFile(path.join(source, 'package-lock.json'))) };
await fs.writeFile(path.join(source, 'provenance.json'), JSON.stringify(provenance, null, 2) + '\n');
console.log(JSON.stringify({ sha256: provenance.sha256, bytes: provenance.bytes, bundledPackages: dependencies.length }, null, 2));
