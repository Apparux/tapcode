// 以 codeg 自己的介面字串把關轉換品質（照搬 codeg fork 的 src/lib/fork/zh-tw/corpus.test.ts）：
// zh-CN.json 是簡體原文，zh-TW.json 是人工在地化的臺灣繁體（約 5,900 條，程式與介面
// 用語）。
//
// 這份語料屬於 codeg，沒有複製進 Tap-Code：預設讀旁邊的 codeg fork
// （../codeg/codeg-web-fork/src/i18n/messages），或由環境變數 ZHTW_CORPUS_DIR 指定；
// 都找不到時整組略過。
//
// - 分數：轉 zh-CN 的結果跟 zh-TW 完全一致的比例、字元錯誤率（CER）。門檻是 codeg
//   調好規則時的分數，改規則不能讓它變差。OpenCC 原本的 s2twp 是 60.6%／9.87%。
//   介面字串偏正式，所以日常寫法的分數本來就低一些。
// - 繁體原樣：zh-TW 的字串交給轉換器，一個字都不能變（zh-TW.json 裡還沒翻譯、仍是
//   簡體的少數字串除外）。
// - 不留簡體、轉兩次跟轉一次一樣。
import { describe, expect, it } from 'vitest';

import * as dicts from '../../data/opencc/dicts';
import { createEngine, type ZhTwStyle } from './engine';

// Tap-Code 沒有裝 @types/node：用動態 import 取得 node 的檔案 API（測試只在 vitest 裡跑）。
const fs = (await import('node:fs' as string)) as {
  existsSync(path: URL): boolean;
  readFileSync(path: URL, encoding: 'utf8'): string;
};
const env = (globalThis as { process?: { env?: Record<string, string | undefined> } }).process?.env;

/** codeg 的介面字串所在的目錄（ZHTW_CORPUS_DIR，或旁邊的 codeg fork）；找不到時為 null */
function corpusDir(): URL | null {
  const custom = env?.ZHTW_CORPUS_DIR;
  const dir = custom
    ? new URL(`file://${custom.replace(/\/?$/, '/')}`)
    : new URL('../../../../../../codeg/codeg-web-fork/src/i18n/messages/', import.meta.url);
  return fs.existsSync(new URL('zh-CN.json', dir)) && fs.existsSync(new URL('zh-TW.json', dir))
    ? dir
    : null;
}

const dir = corpusDir();

function strings(locale: string): Record<string, string> {
  const out: Record<string, string> = {};
  if (!dir) return out;
  const walk = (node: Record<string, unknown>, prefix: string) => {
    for (const [key, value] of Object.entries(node)) {
      if (value && typeof value === 'object')
        walk(value as Record<string, unknown>, `${prefix}${key}.`);
      else if (typeof value === 'string') out[prefix + key] = value;
    }
  };
  walk(JSON.parse(fs.readFileSync(new URL(`${locale}.json`, dir), 'utf8')), '');
  return out;
}

const engine = createEngine(dicts);
const cn = strings('zh-CN');
const tw = strings('zh-TW');
const keys = Object.keys(cn).filter((k) => k in tw && /\p{Script=Han}/u.test(cn[k]));

function distance(a: string, b: string): number {
  const A = Array.from(a);
  const B = Array.from(b);
  let prev = Array.from({ length: B.length + 1 }, (_, j) => j);
  for (let i = 1; i <= A.length; i++) {
    const cur = [i];
    for (let j = 1; j <= B.length; j++) {
      cur[j] = Math.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (A[i - 1] === B[j - 1] ? 0 : 1));
    }
    prev = cur;
  }
  return prev[B.length];
}

function score(style: ZhTwStyle) {
  let exact = 0;
  let edits = 0;
  let chars = 0;
  for (const key of keys) {
    const out = engine.convert(cn[key], { style, assumeSimplified: true });
    if (out === tw[key]) exact++;
    edits += distance(out, tw[key]);
    chars += Array.from(tw[key]).length;
  }
  return { exact: exact / keys.length, cer: edits / chars };
}

describe.skipIf(!dir)("zh-tw engine on codeg's own strings", () => {
  it('has the corpus it was tuned on', () => {
    expect(keys.length).toBeGreaterThan(5000);
  });

  it('matches the human Taiwan localization at least as well as when the rules were tuned', () => {
    const everyday = score('everyday');
    const formal = score('formal');
    expect(everyday.exact).toBeGreaterThanOrEqual(0.64);
    expect(everyday.cer).toBeLessThanOrEqual(0.0905);
    expect(formal.exact).toBeGreaterThanOrEqual(0.65);
    expect(formal.cer).toBeLessThanOrEqual(0.0865);
  }, 60_000);

  it('leaves Traditional text exactly as written', () => {
    const changed = keys
      .filter((key) => !engine.hasSimplified(tw[key]))
      .filter((key) => engine.convert(tw[key]) !== tw[key])
      .map((key) => `${tw[key]} → ${engine.convert(tw[key])}`);
    expect(changed).toEqual([]);
  });

  it('leaves no Simplified characters behind, and converting again changes nothing', () => {
    const leftovers: string[] = [];
    const unstable: string[] = [];
    for (const key of keys) {
      const out = engine.convert(cn[key], { assumeSimplified: true });
      if (engine.hasSimplified(out)) leftovers.push(out);
      if (engine.convert(out) !== out) unstable.push(out);
    }
    expect(leftovers).toEqual([]);
    expect(unstable).toEqual([]);
  });
});
