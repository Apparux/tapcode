#!/usr/bin/env node
// 只聽本機的 Release 暫存服務：打包 macOS 與 Windows 執行內核的腳本（macos-release.sh、windows-release.sh）從
// Release 拿 Linux 包、換上自己的執行檔再上傳。公開倉庫的流程要到簽章核准之後才建 Release，打包時還沒有，所以在這裡
// 提供它們用得到的那幾個接口，檔案放在資料夾裡。不連 GitHub，也不需要權杖。
// 用法：staging-server.mjs <標籤> <資料夾> <記下網址的檔案>
//   資料夾裡已有的檔案就是這個 Release 的附件，上傳的檔案也寫進去。結束時由呼叫的腳本終止。
import { createServer } from 'node:http';
import { readdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const [tag, dir, urlFile] = process.argv.slice(2);
if (!tag || !dir || !urlFile) {
  console.error('usage: staging-server.mjs TAG DIR URL_FILE');
  process.exit(2);
}
const release = { id: 1, tag_name: tag, name: tag, body: '', draft: true, prerelease: true };
const ids = new Map();
const idOf = (name) => {
  if (!ids.has(name)) ids.set(name, ids.size + 1);
  return ids.get(name);
};

const server = createServer((req, res) => {
  const url = new URL(req.url, 'http://127.0.0.1');
  const chunks = [];
  req.on('data', (chunk) => chunks.push(chunk));
  req.on('end', () => {
    const body = Buffer.concat(chunks);
    const base = `http://127.0.0.1:${server.address().port}`;
    const send = (status, value) => {
      res.writeHead(status, { 'Content-Type': 'application/json' });
      res.end(value === undefined ? '' : JSON.stringify(value));
    };
    const match = /^(\/repos\/[^/]+\/[^/]+)\/releases(?:\/(.*))?$/.exec(url.pathname);
    if (!match) return send(404, { message: 'Not Found' });
    const [, prefix, rest = ''] = match;
    const asset = (name) => ({
      id: idOf(name),
      name,
      state: 'uploaded',
      url: `${base}${prefix}/releases/assets/${idOf(name)}`,
      browser_download_url: `${base}${prefix}/releases/assets/${idOf(name)}`,
    });
    const view = () => ({ ...release, assets: readdirSync(dir).sort().map(asset) });
    const assetName = () => {
      const id = Number(/^assets\/(\d+)$/.exec(rest)?.[1]);
      return readdirSync(dir).find((name) => ids.get(name) === id);
    };

    if (req.method === 'GET' && rest === '') {
      return send(200, Number(url.searchParams.get('page') ?? 1) === 1 ? [view()] : []);
    }
    if (req.method === 'GET' && rest === `tags/${tag}`) return send(200, view());
    if (req.method === 'GET' && rest === `${release.id}/assets`) return send(200, view().assets);
    if (req.method === 'PATCH' && rest === String(release.id)) {
      Object.assign(release, JSON.parse(body.toString('utf8')));
      return send(200, view());
    }
    if (req.method === 'POST' && rest === `${release.id}/assets`) {
      const name = url.searchParams.get('name') ?? '';
      if (!/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(name)) return send(422, { message: 'invalid name' });
      if (readdirSync(dir).includes(name)) return send(422, { message: 'already_exists' });
      const partial = join(dir, `.${name}.partial`);
      writeFileSync(partial, body);
      renameSync(partial, join(dir, name));
      return send(201, asset(name));
    }
    if (rest.startsWith('assets/')) {
      const name = assetName();
      if (!name) return send(404, { message: 'Not Found' });
      if (req.method === 'GET') {
        res.writeHead(200, { 'Content-Type': 'application/octet-stream' });
        return res.end(readFileSync(join(dir, name)));
      }
      if (req.method === 'DELETE') {
        unlinkSync(join(dir, name));
        return send(204);
      }
    }
    return send(404, { message: 'Not Found' });
  });
});
server.listen(0, '127.0.0.1', () => {
  // 先寫暫存檔再改名：等待的腳本看到檔案時，內容一定是完整的。
  writeFileSync(`${urlFile}.tmp`, `http://127.0.0.1:${server.address().port}`);
  renameSync(`${urlFile}.tmp`, urlFile);
});
