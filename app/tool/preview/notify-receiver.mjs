// 通知渠道（設定 → 通知）的假接收端：模擬 Bark（bark-server）、企業微信、釘釘、飛書的群機器人與通用 JSON 的接收端，照路徑
// 回各家成功或失敗的樣子，每一則請求記成 notify-requests.jsonl 的一行（路徑、查詢、內容、簽名對不對），不碰任何真的外部服務。
// 測試後端（backend.mjs）的渠道網址填 http://127.0.0.1:<埠>/…：
//   /bark/<key>（Bark，成功）、/badbark/<key>（Bark 找不到裝置，回帶著 key 的 400）、/robot/send?access_token=…（釘釘，
//   加簽時驗證 timestamp、sign）、/cgi-bin/webhook/send?key=…（企業微信）、/open-apis/bot/v2/hook/…（飛書，驗證簽名），
//   其他路徑當通用 JSON（204）。釘釘、飛書的密鑰是下面兩個（只在這裡用）。
// 用法：PREVIEW_DIR=<資料夾> node app/tool/preview/notify-receiver.mjs [埠]（預設 9447）；GET /log 傳回記下的全部，
// DELETE /log 清空。
import { createServer } from 'node:http';
import { appendFileSync, readFileSync, writeFileSync, existsSync } from 'node:fs';
import { createHmac } from 'node:crypto';
import { join } from 'node:path';

const base = process.env.PREVIEW_DIR ?? '/var/tmp/tap-preview/flutter';
const log = join(base, 'notify-requests.jsonl');
const port = Number(process.argv[2] ?? 9447);
// 預覽裡填的密鑰（只在這台的假接收端用）。
const DING_SECRET = 'SECd0b6f0c3ab8e6a2c';
const LARK_SECRET = 'hEtAa3hE5uQ0nIfp3yvLdb';
const sign = (key, message) => createHmac('sha256', key).update(message).digest('base64');

const reply = (response, status, body) => {
  response.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8' });
  response.end(typeof body === 'string' ? body : JSON.stringify(body));
};

createServer((request, response) => {
  const url = new URL(request.url, `http://127.0.0.1:${port}`);
  if (url.pathname === '/log') {
    if (request.method === 'DELETE') writeFileSync(log, '');
    const lines = existsSync(log) ? readFileSync(log, 'utf8').split('\n').filter(Boolean) : [];
    return reply(response, 200, `[${lines.join(',')}]`);
  }
  const chunks = [];
  request.on('data', (chunk) => chunks.push(chunk));
  request.on('end', () => {
    const text = Buffer.concat(chunks).toString('utf8');
    let body = null;
    try {
      body = JSON.parse(text);
    } catch {}
    const path = url.pathname;
    const entry = { at: Date.now(), method: request.method, path, query: url.search, type: request.headers['content-type'], body };
    let status = 200;
    let answer = {};
    if (path.startsWith('/bark/')) {
      answer = { code: 200, message: 'success', timestamp: Math.floor(Date.now() / 1000) };
    } else if (path.startsWith('/badbark/')) {
      // bark-server 找不到裝置時回的原因帶著 key（後端要先拿掉）。
      status = 400;
      answer = { code: 400, message: `failed to get device token: failed to get [${path.split('/')[2]}] device token from database`, timestamp: 1 };
    } else if (path.startsWith('/robot/send')) {
      const timestamp = url.searchParams.get('timestamp');
      if (timestamp) entry.signOk = url.searchParams.get('sign') === sign(DING_SECRET, `${timestamp}\n${DING_SECRET}`);
      answer = entry.signOk === false ? { errcode: 310000, errmsg: 'sign not match' } : { errcode: 0, errmsg: 'ok' };
    } else if (path.startsWith('/cgi-bin/webhook/send')) {
      answer = { errcode: 0, errmsg: 'ok' };
    } else if (path.startsWith('/open-apis/bot/v2/hook/')) {
      if (body?.timestamp) entry.signOk = body.sign === sign(`${body.timestamp}\n${LARK_SECRET}`, '');
      answer = entry.signOk === false ? { code: 19021, msg: 'sign match fail or timestamp is not within one hour from current time' } : { code: 0, msg: 'success', data: {} };
    } else {
      status = 204;
      answer = '';
    }
    appendFileSync(log, JSON.stringify(entry) + '\n');
    reply(response, status, answer);
  });
}).listen(port, '127.0.0.1', () => console.log(`receiver http://127.0.0.1:${port}`));
