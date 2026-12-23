// 輸入卡草稿（textarea 的純文字）的繁體轉換，以及同步預覽的內容。改寫自 codeg fork
// 的 src/lib/fork/composer-to-traditional.ts 與 src/components/fork/traditional-preview.tsx
// 裡的 buildPreview：那邊是 TipTap 文件，這裡是字串。
//
// 反引號裡的程式碼不轉——整段 ``` 區塊（含圍欄那兩行）與行內 `x`——路徑、識別字、
// 字串常值改了就錯；檔案引用（@路徑、上傳的檔案）也不轉，轉了就找不到檔案。有選取時
// 只轉選取的範圍（傳送前的自動轉換例外，一律轉整則）。
//
// 切段與 codeg 相同：codeg 的段落與換行都會把文字節點切開，一段文字不會跨行；這裡
// 也在換行切開，同一行裡、反引號外的連續文字算一段，每段各轉一次。所以結果與 codeg
// 逐字相同，同步預覽也與按「转为繁体」、傳送前的自動轉換逐字相同。
//
// 每段轉換前後逐字比對，只記下實際不同的字（DraftEdit），所以游標與選取範圍能對應到
// 轉換後的位置（mapSelection）：游標旁邊的字沒變，游標就留在原處。codeg 一段只記
// 一處（去掉頭尾相同的部分），游標在一行中間時會跳到最後一個被換的字之後，這裡改得
// 更細。位置都以 UTF-16 計，與 textarea 的 selectionStart / selectionEnd 相同。
import type { ConvertOptions, Piece, ZhTwEngine } from './engine';
import { taiwanPunctuation } from './taiwan-punctuation';

const HAN = /\p{Script=Han}/u;

/** 草稿裡有沒有漢字——沒有就沒什麼可轉。 */
export const hasHan = (text: string) => HAN.test(text);

/** 斜線命令（/compact 這類）原樣交給 CLI，傳送前不自動轉換。 */
export const isSlashCommand = (text: string) => text.trimStart().startsWith('/');

/**
 * 檔案引用：`@` 開頭的（Claude Code 的 @路徑）與上傳的檔案（`.tap-code/uploads/…` 或 `.tap-code\uploads\…`，
 * Codex 照原樣放路徑），到空白為止。輸入框裡上傳的小膠囊交給插件時也是這樣的路徑文字。
 * 跟 App 的 lib/plugins/lang_convert/text.dart 的 _fileRef 一樣。
 */
const FILE_REF = /@\S+|\.tap-code[\\/]uploads[\\/]\S*/g;

/**
 * 標出不轉的字元（1）：反引號包住的程式碼與檔案引用。以 ``` 開頭的行切換圍欄區塊
 * （圍欄行本身也不轉）；區塊外，同一行裡成對的反引號（長度相同）之間是行內程式碼。
 * 沒有配對的反引號照一般文字處理。檔案引用的路徑轉了就找不到檔案（標注過的圖片上傳後
 * 是「…-标注-….png」，以前繁體預覽把它轉成「標註」）。
 */
export function codeMask(text: string): Uint8Array {
  const mask = new Uint8Array(text.length);
  let inFence = false;
  let lineStart = 0;
  for (const line of text.split('\n')) {
    const lineEnd = lineStart + line.length;
    if (line.trimStart().startsWith('```')) {
      mask.fill(1, lineStart, lineEnd);
      inFence = !inFence;
    } else if (inFence) {
      mask.fill(1, lineStart, lineEnd);
    } else {
      let i = 0;
      while (i < line.length) {
        if (line[i] !== '`') {
          i++;
          continue;
        }
        let j = i;
        while (j < line.length && line[j] === '`') j++;
        const close = line.indexOf(line.slice(i, j), j);
        if (close === -1) {
          i = j;
          continue;
        }
        const end = close + (j - i);
        mask.fill(1, lineStart + i, lineStart + end);
        i = end;
      }
    }
    lineStart = lineEnd + 1;
  }
  for (const match of text.matchAll(FILE_REF)) {
    const start = match.index ?? 0;
    mask.fill(1, start, start + match[0].length);
  }
  return mask;
}

/** 草稿的一段：要轉的文字（convert）、原樣的程式碼，或換行 */
export type DraftSegment = { kind: 'text'; text: string; convert: boolean } | { kind: 'break' };

/** 草稿依序切成段，切法與 convertDraft 相同。 */
export function draftSegments(draft: string): DraftSegment[] {
  const mask = codeMask(draft);
  const segments: DraftSegment[] = [];
  for (let i = 0; i < draft.length;) {
    if (draft[i] === '\n') {
      segments.push({ kind: 'break' });
      i++;
      continue;
    }
    const convert = mask[i] === 0;
    let end = i;
    while (end < draft.length && draft[end] !== '\n' && (mask[end] === 0) === convert) end++;
    segments.push({ kind: 'text', text: draft.slice(i, end), convert });
    i = end;
  }
  return segments;
}

/** 一處替換：原文的 [from, to) 換成 text */
export interface DraftEdit {
  from: number;
  to: number;
  text: string;
}

export interface DraftConversion {
  text: string;
  /** 依位置排序、互不重疊；沒有任何字被換掉時是空的 */
  edits: DraftEdit[];
}

export interface TextRange {
  start: number;
  end: number;
}

/** 逐字比對的上限（中間不同的部分，前後字數相乘）；超過就只去掉頭尾相同的部分 */
const DIFF_LIMIT = 250_000;

/** 每個字（code point）在字串裡的 UTF-16 位置，最後多一個總長 */
function unitOffsets(chars: readonly string[]): number[] {
  const offsets = [0];
  for (const ch of chars) offsets.push(offsets[offsets.length - 1] + ch.length);
  return offsets;
}

/**
 * 一段文字轉換前後實際不同的地方（位置從 base 起算）。先去掉頭尾相同的字；中間字數
 * 一樣就逐字對照（簡轉繁大多一字對一字），不一樣（「U盘」→「隨身碟」）就用最長共同
 * 子序列找出沒變的字。
 */
function diff(original: string, converted: string, base: number): DraftEdit[] {
  const a = Array.from(original);
  const b = Array.from(converted);
  let head = 0;
  while (head < a.length && head < b.length && a[head] === b[head]) head++;
  let tail = 0;
  while (
    tail < a.length - head &&
    tail < b.length - head &&
    a[a.length - 1 - tail] === b[b.length - 1 - tail]
  ) {
    tail++;
  }
  const n = a.length - head - tail;
  const m = b.length - head - tail;

  // 沒變的字：[i, j] 表示 a[head + i] 與 b[head + j] 是同一個字
  const kept: [number, number][] = [];
  if (n === m) {
    for (let k = 0; k < n; k++) if (a[head + k] === b[head + k]) kept.push([k, k]);
  } else if (n * m <= DIFF_LIMIT) {
    // lcs[i * width + j]：a[head + i..] 與 b[head + j..] 的最長共同子序列長度
    const width = m + 1;
    const lcs = new Uint16Array((n + 1) * width);
    for (let i = n - 1; i >= 0; i--) {
      for (let j = m - 1; j >= 0; j--) {
        lcs[i * width + j] =
          a[head + i] === b[head + j]
            ? lcs[(i + 1) * width + j + 1] + 1
            : Math.max(lcs[(i + 1) * width + j], lcs[i * width + j + 1]);
      }
    }
    for (let i = 0, j = 0; i < n && j < m;) {
      if (a[head + i] === b[head + j]) {
        kept.push([i, j]);
        i++;
        j++;
      } else if (lcs[(i + 1) * width + j] >= lcs[i * width + j + 1]) i++;
      else j++;
    }
  }

  const unitsA = unitOffsets(a);
  const unitsB = unitOffsets(b);
  const edits: DraftEdit[] = [];
  let i = 0;
  let j = 0;
  for (const [nextI, nextJ] of [...kept, [n, m]]) {
    if (nextI > i || nextJ > j) {
      edits.push({
        from: base + unitsA[head + i],
        to: base + unitsA[head + nextI],
        text: converted.slice(unitsB[head + j], unitsB[head + nextJ]),
      });
    }
    i = nextI + 1;
    j = nextJ + 1;
  }
  return edits;
}

/**
 * 轉換草稿。selection 是選取範圍；沒給或只是游標時轉整則草稿。
 * convert 是一段文字的轉換（見 ./load 的 draftConverter）。
 */
export function convertDraft(
  draft: string,
  convert: (text: string) => string,
  selection?: TextRange | null,
): DraftConversion {
  const mask = codeMask(draft);
  const range = selection && selection.start !== selection.end ? selection : null;
  const convertible = (k: number) =>
    draft[k] !== '\n' && mask[k] === 0 && (range === null || (k >= range.start && k < range.end));

  const edits: DraftEdit[] = [];
  for (let i = 0; i < draft.length;) {
    if (!convertible(i)) {
      i++;
      continue;
    }
    let j = i;
    while (j < draft.length && convertible(j)) j++;
    const original = draft.slice(i, j);
    const converted = convert(original);
    if (converted !== original) edits.push(...diff(original, converted, i));
    i = j;
  }

  if (edits.length === 0) return { text: draft, edits };
  let text = '';
  let last = 0;
  for (const edit of edits) {
    text += draft.slice(last, edit.from) + edit.text;
    last = edit.to;
  }
  return { text: text + draft.slice(last), edits };
}

/**
 * 轉換前的位置在轉換後落在哪裡。落在被換掉的字中間時，assoc < 0 靠到新字之前、
 * 否則之後；剛好在換掉的範圍邊上時留在原來那一側。
 */
export function mapOffset(edits: readonly DraftEdit[], offset: number, assoc: -1 | 1 = 1): number {
  let delta = 0;
  for (const { from, to, text } of edits) {
    if (offset < from) break;
    if (offset > to) {
      delta += text.length - (to - from);
      continue;
    }
    const side = from === to ? assoc : offset === from ? -1 : offset === to ? 1 : assoc;
    return from + delta + (side < 0 ? 0 : text.length);
  }
  return offset + delta;
}

/** 轉換後的選取範圍：選取的仍選著轉換後的那段；只有游標時，游標停在原來那個字之後。 */
export function mapSelection(edits: readonly DraftEdit[], selection: TextRange): TextRange {
  if (selection.start === selection.end) {
    const at = mapOffset(edits, selection.start, 1);
    return { start: at, end: at };
  }
  return {
    start: mapOffset(edits, selection.start, -1),
    end: mapOffset(edits, selection.end, 1),
  };
}

export type PreviewNode =
  | { kind: 'text'; text: string }
  | { kind: 'code'; text: string }
  | { kind: 'choice'; text: string; piece: Piece }
  | { kind: 'break' };

/** 預覽的純文字（換行還原成 \n）：跟草稿一模一樣就是不用轉。 */
export function previewText(nodes: readonly PreviewNode[]): string {
  return nodes.map((node) => (node.kind === 'break' ? '\n' : node.text)).join('');
}

export interface DraftPreview {
  nodes: PreviewNode[];
  /** 引擎換掉了字或詞，也就是草稿裡有要轉的簡體（只換標點不算） */
  converted: boolean;
}

/**
 * joined（標點轉換前）每個位置在 final（標點轉換後）裡的位置。標點轉換只換標點、
 * 偶爾刪掉全形標點後面的一個半形空格，所以逐字對得起來。
 */
function alignPunctuation(joined: string, final: string): number[] {
  const map = new Array<number>(joined.length + 1);
  let j = 0;
  for (let i = 0; i < joined.length; i++) {
    map[i] = j;
    if (joined[i] === final[j]) j++;
    else if (joined[i] === ' ')
      continue; // 被刪掉的空格
    else j++; // 被換掉的標點
  }
  map[joined.length] = final.length;
  return map;
}

/**
 * 草稿轉成繁體後的樣子，給同步預覽用：跟 convertDraft（整則、同樣的 options）的結果
 * 逐字相同，另外標出引擎拿不準、或有別的說法、可以點選換寫法的地方（choice）。
 */
export function buildPreview(
  zh: ZhTwEngine,
  draft: string,
  options: ConvertOptions,
  /** 轉換後的標點（見 ./load 的 targetPunctuation）；預設換成臺灣的全形標點。 */
  punctuate: (text: string) => string = taiwanPunctuation,
): DraftPreview {
  const nodes: PreviewNode[] = [];
  let converted = false;
  for (const segment of draftSegments(draft)) {
    if (segment.kind === 'break') {
      nodes.push(segment);
      continue;
    }
    if (!segment.convert) {
      nodes.push({ kind: 'code', text: segment.text });
      continue;
    }
    const pieces = zh.pieces(segment.text, options);
    if (pieces.some((piece) => piece.text !== piece.source)) converted = true;
    const joined = pieces.map((piece) => piece.text).join('');
    const final = punctuate(joined);
    const map = alignPunctuation(joined, final);
    let offset = 0;
    let cursor = 0;
    for (const piece of pieces) {
      const start = map[offset];
      const end = map[offset + piece.text.length];
      offset += piece.text.length;
      if (!piece.options) continue;
      if (start > cursor) nodes.push({ kind: 'text', text: final.slice(cursor, start) });
      nodes.push({ kind: 'choice', text: final.slice(start, end), piece });
      cursor = end;
    }
    if (cursor < final.length) nodes.push({ kind: 'text', text: final.slice(cursor) });
  }
  return { nodes, converted };
}
