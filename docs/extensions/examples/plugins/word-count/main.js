// @ts-check
// 字數統計（範例插件）：輸入卡的「+」與回覆的「更多」各多一項，算字數：中文、日文、韓文照字，其他照詞。
// 規範見 docs/extensions/plugins.md；這裡示範 composerActions 與 messageActions，只在你按了才拿到文字。

const CJK = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]/gu;
const WORD = /[\p{L}\p{N}]+(?:['’-][\p{L}\p{N}]+)*/gu;

/** @param {string} text */
function count(text) {
  const cjk = (text.match(CJK) ?? []).length;
  const words = (text.replace(CJK, ' ').match(WORD) ?? []).length;
  return `${[...text].length} 个字符：中日韩文字 ${cjk} 个、其他 ${words} 个词`;
}

tap.composer.onAction('count', ({ draft }) => ({ notice: draft ? count(draft) : '输入框是空的' }));

tap.messages.onAction('count-reply', ({ reply }) => ({
  show: { title: '这则回复的字数', text: count(reply) },
}));
