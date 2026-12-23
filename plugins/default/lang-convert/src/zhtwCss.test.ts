// zhtw.css：可以換寫法的詞（.zhtw-choice）滑過的淡底只給滑鼠（@media (hover: hover)）。iPhone 上 :hover 會黏在最後點的
// 那個元素上：點開寫法清單、再點一次收起之後淡底一直留著。打開清單時的淡底（aria-expanded）不限定滑鼠。
// 跟網頁端 web/src/touchHover.test.ts 同一種檢查。
import { describe, expect, it } from 'vitest';

// Tap-Code 沒有裝 @types/node：用動態 import 取得 node 的檔案 API（測試只在 vitest 裡跑）。
const fs = (await import('node:fs' as string)) as {
  readFileSync(path: URL, encoding: 'utf8'): string;
};
const css = fs.readFileSync(new URL('./zhtw.css', import.meta.url), 'utf8');

type Rule = { selector: string; within: string[]; body: string };

/** CSS 裡每一條規則的選擇器、包著它的 @ 規則與宣告（照大括號的層次找；註解先拿掉，宣告的空白併成一格）。 */
function rulesOf(text: string): Rule[] {
  const source = text.replace(/\/\*[\s\S]*?\*\//g, '');
  const rules: Rule[] = [];
  const stack: { prelude: string; rule?: Rule; from: number }[] = [];
  let start = 0;
  for (let index = 0; index < source.length; index += 1) {
    const char = source[index];
    if (char === '{') {
      const prelude = source.slice(start, index).trim();
      const rule = prelude.startsWith('@')
        ? undefined
        : { selector: prelude, within: stack.map((open) => open.prelude), body: '' };
      if (rule) rules.push(rule);
      stack.push({ prelude, rule, from: index + 1 });
      start = index + 1;
    } else if (char === '}') {
      const open = stack.pop();
      if (open?.rule) open.rule.body = source.slice(open.from, index).replace(/\s+/g, ' ').trim();
      start = index + 1;
    } else if (char === ';') {
      start = index + 1;
    }
  }
  return rules;
}

describe('可以換寫法的詞', () => {
  const rules = rulesOf(css);
  const has = (rule: Rule, selector: string) =>
    rule.selector.split(/,\s*(?![^()]*\))/).some((part) => part.trim() === selector);

  it('滑過的淡底包在 @media (hover: hover) 裡', () => {
    const hovers = rules.filter((rule) => has(rule, '.zhtw-choice:hover'));
    expect(hovers.length).toBeGreaterThan(0);
    for (const rule of hovers)
      expect(rule.within, rule.selector).toContain('@media (hover: hover)');
  });

  it('打開寫法清單時的淡底不限定滑鼠，跟滑過的一樣', () => {
    const [open] = rules.filter((rule) => has(rule, ".zhtw-choice[aria-expanded='true']"));
    expect(open.within).not.toContain('@media (hover: hover)');
    const [hover] = rules.filter((rule) => has(rule, '.zhtw-choice:hover'));
    expect(open.body).toBe(hover.body);
  });
});
