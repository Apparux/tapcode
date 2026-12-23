// 預覽與量規格用的測試圖（只用 Node 內建的 zlib 編 PNG，不另裝套件）。三種形狀對應網頁端縮圖的三種排法
// （web/src/thumb.ts 的 thumbShape）：一般、很扁（寬高比超過 2.2）、很長（高寬比超過 2.6，像長截圖）。
// decodePng 反過來把 Playwright 的截圖解成 RGBA（spec/theme-draft.mjs、theme-app.mjs 照它取點）。
import { deflateSync, inflateSync } from 'node:zlib';

const table = Array.from({ length: 256 }, (_, n) => {
  let c = n;
  for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
  return c >>> 0;
});
const crc32 = (buffer) => {
  let c = 0xffffffff;
  for (const byte of buffer) c = table[(c ^ byte) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
};
const chunk = (type, data) => {
  const length = Buffer.alloc(4);
  length.writeUInt32BE(data.length);
  const body = Buffer.concat([Buffer.from(type, 'ascii'), data]);
  const crc = Buffer.alloc(4);
  crc.writeUInt32BE(crc32(body));
  return Buffer.concat([length, body, crc]);
};

/** 一張 RGB 的 PNG：`pixel(x, y)` 傳回 [r, g, b]。 */
export function png(width, height, pixel) {
  const raw = Buffer.alloc((width * 3 + 1) * height);
  for (let y = 0; y < height; y++) {
    const row = y * (width * 3 + 1);
    raw[row] = 0;
    for (let x = 0; x < width; x++) {
      const [r, g, b] = pixel(x, y);
      raw[row + 1 + x * 3] = r;
      raw[row + 2 + x * 3] = g;
      raw[row + 3 + x * 3] = b;
    }
  }
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width, 0);
  header.writeUInt32BE(height, 4);
  header[8] = 8; // 每個顏色 8 位元
  header[9] = 2; // RGB
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk('IHDR', header),
    chunk('IDAT', deflateSync(raw)),
    chunk('IEND', Buffer.alloc(0)),
  ]);
}

/** 一般的圖（640×360）：藍到紫的漸層，中間一塊白色方框。 */
export const normal = () =>
  png(640, 360, (x, y) => {
    const inside = x > 240 && x < 400 && y > 120 && y < 240;
    const edge = inside && (x < 248 || x > 392 || y < 128 || y > 232);
    if (edge) return [255, 255, 255];
    return [40 + Math.round((x / 640) * 80), 70, 160 + Math.round((y / 360) * 80)];
  });

/** 很扁的圖（1200×300）：橫幅，左右三段顏色。 */
export const wide = () =>
  png(1200, 300, (x) => (x < 400 ? [230, 120, 80] : x < 800 ? [240, 200, 90] : [90, 170, 120]));

/** 很長的圖（300×1000）：長截圖，淺灰底，每 40 一條深灰的「文字列」。 */
export const tall = () =>
  png(300, 1000, (x, y) => (y % 40 > 12 && y % 40 < 22 && x > 20 && x < 260 - ((y * 7) % 90) ? [90, 90, 100] : [236, 236, 240]));

/** Playwright 的 PNG（8 位元、RGB 或 RGBA、不交錯）解成 RGBA。 */
export function decodePng(buffer) {
  let at = 8;
  let width = 0;
  let height = 0;
  let type = 0;
  const data = [];
  while (at < buffer.length) {
    const length = buffer.readUInt32BE(at);
    const name = buffer.toString('latin1', at + 4, at + 8);
    const body = buffer.subarray(at + 8, at + 8 + length);
    if (name === 'IHDR') {
      width = body.readUInt32BE(0);
      height = body.readUInt32BE(4);
      if (body[8] !== 8 || body[12] !== 0) throw new Error('只解 8 位元、不交錯的 PNG');
      type = body[9];
    } else if (name === 'IDAT') {
      data.push(body);
    }
    at += 12 + length;
  }
  const channels = type === 6 ? 4 : type === 2 ? 3 : 0;
  if (!channels) throw new Error(`不認得的 PNG 色彩類型 ${type}`);
  const raw = inflateSync(Buffer.concat(data));
  const stride = width * channels;
  const rgba = Buffer.alloc(width * height * 4);
  let previous = Buffer.alloc(stride);
  for (let y = 0; y < height; y++) {
    const filter = raw[y * (stride + 1)];
    const line = Buffer.from(raw.subarray(y * (stride + 1) + 1, (y + 1) * (stride + 1)));
    for (let x = 0; x < stride; x++) {
      const left = x >= channels ? line[x - channels] : 0;
      const up = previous[x];
      const corner = x >= channels ? previous[x - channels] : 0;
      let add = 0;
      if (filter === 1) add = left;
      else if (filter === 2) add = up;
      else if (filter === 3) add = (left + up) >> 1;
      else if (filter === 4) {
        const p = left + up - corner;
        const pa = Math.abs(p - left);
        const pb = Math.abs(p - up);
        const pc = Math.abs(p - corner);
        add = pa <= pb && pa <= pc ? left : pb <= pc ? up : corner;
      }
      line[x] = (line[x] + add) & 255;
    }
    for (let x = 0; x < width; x++) {
      for (let c = 0; c < 4; c++) rgba[(y * width + x) * 4 + c] = c < channels ? line[x * channels + c] : 255;
    }
    previous = line;
  }
  return { width, height, rgba };
}
