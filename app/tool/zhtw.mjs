// 產生 App 的繁體轉換資料（lib/plugins/lang_convert/ 的引擎用）：把語言轉換插件的資料 plugins/default/lang-convert/data/ 的
// OpenCC 字典（簡體轉臺灣用語用到的七本）、用語規則（rules.ts）、Taiwan.md 用語（taiwan-md.ts）與多義字的候選
// （candidates.ts）照原樣寫進一個 JSON：app/assets/zhtw/zhtw.json。授權文件一起複製到同一個資料夾（散布時要附上）。
// data/ 只保留轉換資料，移除舊 React 插件後此工具仍可直接讀取。
// 插件的資料改了（換 OpenCC 版本、改用語規則）就重跑：
//   node app/tool/zhtw.mjs
// Node 22.6 以上直接讀 .ts（去掉型別）；這台的 Node 24 不必另外裝東西。
import { copyFileSync, mkdirSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const repo = join(dirname(fileURLToPath(import.meta.url)), '../..');
const source = join(repo, 'plugins/default/lang-convert/data');
const out = join(repo, 'app/assets/zhtw');
const rules = await import(join(source, 'rules.ts'));
const taiwanMd = await import(join(source, 'taiwan-md.ts'));
const { CHAR_CANDIDATES } = await import(join(source, 'candidates.ts'));
const dicts = await import(join(source, 'opencc/dicts.js'));
const DICTS = [
  'CJK_Compatibility_Ideographs',
  'STCharacters',
  'STPhrases',
  'STPhrases_GeneratedFromRegionalPhrases',
  'TWPhrases',
  'TWVariants',
  'TWVariantsPhrases',
];
const data = {
  dicts: Object.fromEntries(DICTS.map((name) => [name, dicts[name]])),
  rules: {
    TW_PHRASES_DROPPED: rules.TW_PHRASES_DROPPED,
    TW_PHRASES_OPTIONAL: rules.TW_PHRASES_OPTIONAL,
    TW_PHRASES_FORMAL: rules.TW_PHRASES_FORMAL,
    ADDED_TERMS: rules.ADDED_TERMS,
    OPTIONAL_TERMS: rules.OPTIONAL_TERMS,
    NOT_AT_CLAUSE_END: rules.NOT_AT_CLAUSE_END,
    GUARDS: rules.GUARDS,
    CHAR_PREFERENCES: rules.CHAR_PREFERENCES,
    TAIWAN_MD_REQUIRED: taiwanMd.TAIWAN_MD_REQUIRED,
    TAIWAN_MD_SUGGESTED: taiwanMd.TAIWAN_MD_SUGGESTED,
    TAIWAN_MD_EXCLUDED: rules.TAIWAN_MD_EXCLUDED,
  },
  candidates: CHAR_CANDIDATES,
};
for (const name of DICTS) if (typeof data.dicts[name] !== 'string') throw new Error(`字典 ${name} 不見了`);
mkdirSync(out, { recursive: true });
const text = JSON.stringify(data);
writeFileSync(join(out, 'zhtw.json'), text);
// 授權：OpenCC 字典（Apache-2.0）、opencc-js（MIT）；用語資料的出處與授權（Taiwan.md 是 CC BY-SA 4.0）。
copyFileSync(join(source, 'opencc/LICENSE'), join(out, 'LICENSE-opencc-js.txt'));
copyFileSync(join(source, 'opencc/LICENSE-Apache-2.0.txt'), join(out, 'LICENSE-Apache-2.0.txt'));
copyFileSync(join(source, 'THIRD_PARTY_LICENSES.md'), join(out, 'THIRD_PARTY_LICENSES.md'));
console.log(`寫好 ${join(out, 'zhtw.json')}（${(Buffer.byteLength(text) / 1024).toFixed(0)} KB）`);
