#!/usr/bin/env node
// 網頁版資料夾（tap-code-web：app-web/、bridge/、plugins/、themes/、web-release.json）裡每個檔只留一份。
//
// 用法：node scripts/web-bundle.mjs pack|unpack <資料夾>
// - pack：有 .br 的大檔只留 .br，刪掉原檔與 .gz；給 Linux 單獨更新的網頁版包（scripts/package-release.sh --web）。
//   web-release.json 記下每個原檔的大小與雜湊，並標明需要能提供 .br 的執行內核（server/src/compat.rs 的
//   PACKED_WEB_LEVEL），原本的等級另外留著。
// - unpack：只留原檔，刪掉 .br 與 .gz；給 Mac、Windows 用戶端附帶的網頁版與過渡格式的執行內核包，任何版本的執行內核
//   都能提供。只有 .br 的還原成原檔並核對大小與雜湊，等級改回原本的。建置出來三份都有的資料夾也收。
//
// 直接改給的資料夾，做到一半失敗時資料夾不能再用。要 Node（內建 brotli），不必另外安裝工具；Linux、macOS、Windows 都能跑。
import { createHash } from 'node:crypto';
import { chmodSync, createReadStream, createWriteStream, existsSync, lstatSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join, relative, sep } from 'node:path';
import { Writable } from 'node:stream';
import { pipeline } from 'node:stream/promises';
import { fileURLToPath } from 'node:url';
import { createBrotliDecompress } from 'node:zlib';

/** 一定留原檔的：執行內核直接從磁碟讀（換版時的完整性檢查、fonts.txt），或每次開啟都要先讀。都很小。 */
const KEEP = new Set(['index.html', 'version.json', 'flutter_bootstrap.js', 'flutter.js', 'fonts.txt']);

const fail = (message) => {
  console.error(`web-bundle: ${message}`);
  process.exit(1);
};

/** app-web/ 底下所有的檔（以 / 分隔的相對路徑）；有連結或特殊檔就拒絕。 */
function listFiles(root) {
  const found = [];
  const walk = (dir) => {
    for (const name of readdirSync(dir).sort()) {
      const path = join(dir, name);
      const stat = lstatSync(path);
      if (stat.isDirectory()) walk(path);
      else if (stat.isFile()) found.push(relative(root, path).split(sep).join('/'));
      else fail(`${path} 不是一般檔案`);
    }
  };
  walk(root);
  return found;
}

/** 讀完 `streams` 串起來的內容，算出大小與 SHA-256；`target` 有給時同時寫進去。 */
async function digest(streams, target) {
  const hash = createHash('sha256');
  let size = 0;
  const count = new Writable({
    write(chunk, _encoding, done) {
      hash.update(chunk);
      size += chunk.length;
      if (target) target.write(chunk, done);
      else done();
    },
    final(done) {
      if (target) target.end(done);
      else done();
    },
  });
  await pipeline(...streams, count);
  return { size, sha256: hash.digest('hex') };
}

const plain = (path) => digest([createReadStream(path)]);
const unpacked = (path, target) => digest([createReadStream(path), createBrotliDecompress()], target);
const same = (a, b) => a.size === b.size && a.sha256 === b.sha256;

/** 只有 .br 的網頁版需要的執行內核等級（唯一的來源是後端的常數）。 */
function packedLevel() {
  const source = join(dirname(fileURLToPath(import.meta.url)), '../server/src/compat.rs');
  const level = /^pub const PACKED_WEB_LEVEL: u32 = (\d+);$/m.exec(readFileSync(source, 'utf8'))?.[1];
  if (!level) fail(`${source} 裡沒有 PACKED_WEB_LEVEL`);
  return Number(level);
}

async function pack(app, meta) {
  if (meta.originals) fail('這份網頁版已經只留 .br');
  const files = listFiles(app);
  const names = new Set(files);
  const originals = {};
  for (const name of files.filter((file) => file.endsWith('.br'))) {
    const base = name.slice(0, -3);
    if (!names.has(base)) fail(`${name} 沒有對應的原檔`);
    const original = await plain(join(app, base));
    // 過期或壓壞的 .br 留下來就再也沒有原檔可以比。
    const inside = await unpacked(join(app, name)).catch((error) => fail(`${name} 解不開（${error.message}）`));
    if (!same(inside, original)) fail(`${name} 與原檔的內容不同`);
    if (KEEP.has(base)) {
      rmSync(join(app, name));
      continue;
    }
    originals[base] = original;
    rmSync(join(app, base));
  }
  for (const name of files.filter((file) => file.endsWith('.gz') && names.has(file.slice(0, -3)))) rmSync(join(app, name));
  const next = { ...meta };
  if (Object.keys(originals).length > 0) {
    const level = packedLevel();
    if (!(Number(meta.minCoreLevel) >= level)) {
      // 原本的說明（minCoreVersion）配的是原本的等級：拿掉，要給使用者看時照 minCore。
      next.unpackedMinCoreLevel = meta.minCoreLevel;
      next.unpackedMinCoreVersion = meta.minCoreVersion;
      next.minCoreLevel = level;
      delete next.minCoreVersion;
    }
    next.originals = originals;
  }
  return next;
}

async function unpack(app, meta) {
  const { originals = {}, unpackedMinCoreLevel, unpackedMinCoreVersion, ...next } = meta;
  const files = listFiles(app);
  const names = new Set(files);
  for (const name of files.filter((file) => file.endsWith('.br'))) {
    const base = name.slice(0, -3);
    const path = join(app, base);
    if (names.has(base)) {
      const inside = await unpacked(join(app, name)).catch((error) => fail(`${name} 解不開（${error.message}）`));
      if (!same(inside, await plain(path))) fail(`${name} 與原檔的內容不同`);
    } else {
      const original = Object.hasOwn(originals, base) ? originals[base] : null;
      if (!original) fail(`${name} 沒有原檔，web-release.json 也沒有記它的雜湊`);
      const target = createWriteStream(path);
      const inside = await unpacked(join(app, name), target).catch((error) => fail(`${name} 解不開（${error.message}）`));
      if (!same(inside, original)) fail(`${name} 還原後與打包前的內容不同`);
      chmodSync(path, lstatSync(join(app, name)).mode & 0o777);
    }
    rmSync(join(app, name));
  }
  for (const name of files.filter((file) => file.endsWith('.gz') && names.has(file.slice(0, -3)))) rmSync(join(app, name));
  for (const name of Object.keys(originals)) if (!existsSync(join(app, name))) fail(`缺少 ${name}`);
  if (unpackedMinCoreLevel !== undefined) next.minCoreLevel = unpackedMinCoreLevel;
  if (unpackedMinCoreVersion !== undefined) next.minCoreVersion = unpackedMinCoreVersion;
  return next;
}

const [mode, dir, ...rest] = process.argv.slice(2);
const convert = { pack, unpack }[mode];
if (!convert || !dir || rest.length > 0) {
  console.error('usage: web-bundle.mjs pack|unpack DIR');
  process.exit(2);
}
const app = join(dir, 'app-web');
if (!existsSync(join(app, 'index.html'))) fail(`${dir} 裡沒有 app-web/index.html`);
const metaPath = join(dir, 'web-release.json');
const before = existsSync(metaPath) ? readFileSync(metaPath, 'utf8') : null;
if (before === null && mode === 'pack') fail(`${dir} 裡沒有 web-release.json`);
const after = await convert(app, before === null ? {} : JSON.parse(before));
if (before !== null) writeFileSync(metaPath, `${JSON.stringify(after, null, 2)}\n`);
const files = listFiles(app);
const total = files.reduce((sum, name) => sum + lstatSync(join(app, name)).size, 0);
console.log(`web-bundle: ${mode} ${dir}：${files.length} 個檔，${(total / 1048576).toFixed(1)} MB`);
