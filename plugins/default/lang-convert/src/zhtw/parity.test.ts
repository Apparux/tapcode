// 引擎是照 opencc-js 的 s2twp 演算法重寫的（為了記下每段的來源與可換的寫法）。規則
// 全部清空時，結果必須跟內嵌的 opencc-js（./opencc/core.js，原封不動的官方程式）逐字
// 相同。改寫自 codeg fork 的 src/lib/fork/zh-tw/parity.test.ts：
//
// - codeg 拿自己的簡體介面字串逐筆比對；那份語料沒有複製進 Tap-Code，找得到 codeg
//   fork（或 ZHTW_CORPUS_DIR）時才比，否則略過。
// - 另外自備一份語料，不依賴 codeg：從字典本身取詞，用固定的種子隨機串成句子，涵蓋
//   分詞、簡轉繁與臺灣用語三個階段。TWPhrases 的鍵是繁體，先用 STCharacters 反查回
//   簡體再放進去。STPhrases 的鍵偶爾含繁體專用字（譆譆出出、坛騞），這種句子會走
//   引擎刻意加上的「混寫閘門」（繁體與旁邊的字不動），本來就不比；codeg 的 zh-CN
//   字串裡沒有這種字。
import { describe, expect, it } from 'vitest';

import { ConverterBuilder } from './opencc/core';
import * as dicts from '../../data/opencc/dicts';
import { createEngine, type ZhTwRules } from './engine';

const NO_RULES: ZhTwRules = {
  TW_PHRASES_DROPPED: [],
  TW_PHRASES_OPTIONAL: [],
  TW_PHRASES_FORMAL: [],
  ADDED_TERMS: [],
  OPTIONAL_TERMS: [],
  NOT_AT_CLAUSE_END: [],
  GUARDS: [],
  CHAR_PREFERENCES: {},
  TAIWAN_MD_REQUIRED: [],
  TAIWAN_MD_SUGGESTED: [],
  TAIWAN_MD_EXCLUDED: [],
};

const opencc = ConverterBuilder({
  from: { cn: [[dicts.STPhrases, dicts.STCharacters]] },
  to: { twp: [[dicts.TWPhrases], [dicts.TWVariantsPhrases, dicts.TWVariants]] },
  configs: {
    s2twp: {
      normalizationChain: [[dicts.CJK_Compatibility_Ideographs]],
      segmentation: [dicts.STPhrases, dicts.STPhrases_GeneratedFromRegionalPhrases],
      conversionChain: [
        [dicts.STPhrases, dicts.STPhrases_GeneratedFromRegionalPhrases, dicts.STCharacters],
        [dicts.TWPhrases, dicts.TWVariantsPhrases, dicts.TWVariants],
      ],
    },
  },
})({ from: 'cn', to: 'twp' });

const engine = createEngine(dicts, NO_RULES);

/** 規則清空的引擎與 opencc-js 結果不同的字串（前 10 筆） */
function differences(texts: readonly string[]): string[] {
  return texts
    .filter((t) => engine.convert(t, { style: 'formal', assumeSimplified: true }) !== opencc(t))
    .slice(0, 10)
    .map(
      (t) =>
        `${t}\n  engine ${engine.convert(t, { style: 'formal', assumeSimplified: true })}\n  opencc ${opencc(t)}`,
    );
}

/** 跟 codeg 的比對一樣，只比 OpenCC 轉得乾淨（沒留下簡體）、含漢字的字串。 */
const comparable = (t: string) => !engine.hasSimplified(opencc(t)) && /\p{Script=Han}/u.test(t);

/** 繁體專用字：只出現在 STCharacters 的結果、本身不是鍵的字（與引擎的定義相同） */
const traditionalOnly = (() => {
  const pairs = dicts.STCharacters.split('|').map((line) => line.split(' '));
  const keys = new Set(pairs.map(([source]) => source));
  return new Set(pairs.flatMap(([, target]) => Array.from(target)).filter((ch) => !keys.has(ch)));
})();
const allSimplified = (t: string) => !Array.from(t).some((ch) => traditionalOnly.has(ch));

/** 固定種子的亂數（mulberry32），每次跑出同一份語料 */
function seeded(seed: number): () => number {
  return () => {
    seed = (seed + 0x6d2b79f5) | 0;
    let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function generatedTexts(count: number): string[] {
  const random = seeded(0x2f6b);
  const pick = <T>(list: readonly T[]) => list[Math.floor(random() * list.length)];
  const entries = (dict: string) =>
    dict
      .split('|')
      .map((line) => [line.slice(0, line.indexOf(' ')), line.slice(line.indexOf(' ') + 1)]);
  const toSimplified = new Map<string, string>();
  for (const [source, target] of entries(dicts.STCharacters)) {
    if (!toSimplified.has(target)) toSimplified.set(target, source);
  }
  const simplify = (text: string) => Array.from(text, (ch) => toSimplified.get(ch) ?? ch).join('');
  const pools = [
    entries(dicts.STPhrases).map(([source]) => source),
    entries(dicts.STPhrases_GeneratedFromRegionalPhrases).map(([source]) => source),
    entries(dicts.TWPhrases).map(([source]) => simplify(source)),
    entries(dicts.TWVariantsPhrases).map(([source]) => simplify(source)),
    entries(dicts.STCharacters).map(([source]) => source),
  ];
  const glue = ['', '', '', '', '的', '了', '，', '。', ' ', 'app', '3'];
  const texts: string[] = [];
  for (let n = 0; n < count; n++) {
    let text = '';
    const words = 2 + Math.floor(random() * 7);
    for (let w = 0; w < words; w++) text += pick(pick(pools)) + pick(glue);
    texts.push(text);
  }
  return texts;
}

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

function zhCnStrings(dir: URL): string[] {
  const out: string[] = [];
  const walk = (node: Record<string, unknown>) => {
    for (const value of Object.values(node)) {
      if (value && typeof value === 'object') walk(value as Record<string, unknown>);
      else if (typeof value === 'string') out.push(value);
    }
  };
  walk(JSON.parse(fs.readFileSync(new URL('zh-CN.json', dir), 'utf8')));
  return out;
}

const dir = corpusDir();

describe('zh-tw engine without its rules', () => {
  it('converts exactly like opencc-js s2twp (generated text)', () => {
    const texts = generatedTexts(6000).filter((t) => allSimplified(t) && comparable(t));
    expect(texts.length).toBeGreaterThan(4000);
    expect(differences(texts)).toEqual([]);
  }, 60_000);

  it.skipIf(!dir)(
    "converts exactly like opencc-js s2twp (codeg's zh-CN strings)",
    () => {
      const texts = zhCnStrings(dir!).filter(comparable);
      expect(texts.length).toBeGreaterThan(5000);
      expect(differences(texts)).toEqual([]);
    },
    60_000,
  );
});
