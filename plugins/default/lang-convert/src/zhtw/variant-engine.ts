// 簡體轉臺灣用語以外的方向：用內嵌的 opencc-js（./opencc/core.js 與字典，原封不動的官方
// 程式與資料）轉換，包成跟自己的引擎一樣的介面，輸入卡的轉換、預覽、傳送前轉換都能共用。
// 獨立的 chunk：選了這些方向才載入（多出約 100 KB 的字典）。
import { ConverterBuilder, type LocalePreset } from './opencc/core';
import * as base from '../../data/opencc/dicts';
import * as extra from './opencc/dicts-extra';
import type { ZhTwEngine } from './engine';
import { variant, type Pair } from './variants';

// 跟 opencc-js 的 preset/full.js 一樣（來源轉到 OpenCC 繁體、再轉到目標；常用的方向有自己的設定）。
const cjk = base.CJK_Compatibility_Ideographs;
const generated = base.STPhrases_GeneratedFromRegionalPhrases;
const PRESET: LocalePreset = {
  from: {
    cn: [[base.STPhrases, base.STCharacters]],
    hk: [[extra.HKVariantsRevPhrases, extra.HKVariantsRev]],
    hkp: [[extra.HKPhrasesRev, extra.HKVariantsRevPhrases, extra.HKVariantsRev]],
    tw: [[extra.TWVariantsRevPhrases, extra.TWVariantsRev]],
    twp: [[extra.TWPhrasesRev, extra.TWVariantsRevPhrases, extra.TWVariantsRev]],
    jp: [[extra.JPShinjitaiPhrases, extra.JPShinjitaiCharacters]],
  },
  to: {
    cn: [[extra.TSPhrases, extra.TSCharacters]],
    hk: [[extra.HKVariantsPhrases, extra.HKVariants]],
    hkp: [[extra.HKPhrases, extra.HKVariantsPhrases, extra.HKVariants]],
    tw: [[base.TWVariantsPhrases, base.TWVariants]],
    twp: [[base.TWPhrases], [base.TWVariantsPhrases, base.TWVariants]],
    jp: [[extra.JPShinjitaiCharactersRev]],
  },
  configs: {
    hk2s: {
      normalizationChain: [[cjk]],
      segmentation: [extra.TSPhrases],
      conversionChain: [
        [extra.HKVariantsRevPhrases, extra.HKVariantsRev],
        [extra.TSPhrases, extra.TSCharacters],
      ],
    },
    hk2t: {
      normalizationChain: [[cjk]],
      conversionChain: [[extra.HKVariantsRevPhrases, extra.HKVariantsRev]],
    },
    jp2t: {
      normalizationChain: [[cjk]],
      conversionChain: [[extra.JPShinjitaiPhrases, extra.JPShinjitaiCharacters]],
    },
    s2hk: {
      normalizationChain: [[cjk]],
      segmentation: [base.STPhrases, generated],
      conversionChain: [
        [base.STPhrases, generated, base.STCharacters],
        [extra.HKVariantsPhrases, extra.HKVariants],
      ],
    },
    s2t: {
      normalizationChain: [[cjk]],
      conversionChain: [[base.STPhrases, generated, base.STCharacters]],
    },
    s2twp: {
      normalizationChain: [[cjk]],
      segmentation: [base.STPhrases, generated],
      conversionChain: [
        [base.STPhrases, generated, base.STCharacters],
        [base.TWPhrases, base.TWVariantsPhrases, base.TWVariants],
      ],
    },
    t2hk: {
      normalizationChain: [[cjk]],
      conversionChain: [[extra.HKVariantsPhrases, extra.HKVariants]],
    },
    t2jp: { normalizationChain: [[cjk]], conversionChain: [[extra.JPShinjitaiCharactersRev]] },
    t2s: { normalizationChain: [[cjk]], conversionChain: [[extra.TSPhrases, extra.TSCharacters]] },
    t2tw: {
      normalizationChain: [[cjk]],
      conversionChain: [[base.TWVariantsPhrases, base.TWVariants]],
    },
    tw2sp: {
      normalizationChain: [[cjk]],
      segmentation: [extra.TSPhrases],
      conversionChain: [
        [extra.TWPhrasesRev, extra.TWVariantsRevPhrases, extra.TWVariantsRev],
        [extra.TSPhrases, extra.TSCharacters],
      ],
    },
    tw2t: {
      normalizationChain: [[cjk]],
      conversionChain: [[extra.TWVariantsRevPhrases, extra.TWVariantsRev]],
    },
  },
};

const build = ConverterBuilder(PRESET);

/** 一個方向的轉換器，介面同 ./engine（沒有可以點選的寫法，也不分簡繁同形的片段）。 */
export function createVariantEngine(pair: Pair): ZhTwEngine {
  const run = build({ from: variant(pair.from).from, to: variant(pair.to).to });
  const convert = (text: string) => run(text);
  return {
    convert,
    pieces: (text) => [{ source: text, text: convert(text) }],
    hasSimplified: (text) => convert(text) !== text,
    leansSimplified: () => true,
  };
}
