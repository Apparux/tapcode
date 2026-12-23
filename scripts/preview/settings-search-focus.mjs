#!/usr/bin/env node
// 设置的搜索框连续输入（电脑 1280×860／手机 390×844 × 浅色／深色）：打开读屏树后逐字输入英文词（逐键）与中文词（插入文字），
// 1. 每个字之后焦点仍在搜索框；
// 2. 搜索框里是完整的词，并列出对应的设置项；
// 3. 输入栏的元素未被移出或移入页面（网页引擎移动元素时浏览器会让它失焦）。
// 用法：node scripts/preview/settings-search-focus.mjs --server <tap-code-server> --app app/build/web --out <目录>
import { fill, nodes, openSettings, run } from './kit.mjs';

const WORDS = ['Codex', '界面字体'];

/// 觀察搜尋框所在的讀屏節點與它的祖先是否被移出或移入 DOM，以及輸入欄何時失焦；回傳是否找到輸入欄。
async function watch(page) {
  return page.evaluate(() => {
    window.__searchObserver?.disconnect();
    const input = [...document.querySelectorAll('flt-semantics input')].find(
      (i) => i.placeholder === '搜索设置',
    );
    if (!input) return false;
    const moves = [];
    const watched = new Set();
    for (let el = input; el; el = el.parentElement) watched.add(el);
    window.__searchObserver = new MutationObserver((list) => {
      for (const m of list) {
        for (const n of [...m.removedNodes, ...m.addedNodes]) {
          if (watched.has(n))
            moves.push(`${n.id || n.tagName}（${m.target.id || m.target.tagName}）`);
        }
      }
    });
    window.__searchObserver.observe(document.body, { childList: true, subtree: true });
    input.addEventListener('blur', () => moves.push('失焦'));
    window.__searchInput = input;
    window.__searchMoves = moves;
    return true;
  });
}

await run(async ({ eachView }) => {
  await eachView(async ({ page, view, shoot, check }) => {
    await openSettings(page, view);
    for (const [n, word] of WORDS.entries()) {
      await fill(page, view, '搜索设置', '');
      check(`「${word}」：找到搜索框的输入栏`, await watch(page));
      const lost = [];
      for (const [i, ch] of [...word].entries()) {
        await page.keyboard.type(ch, { delay: 20 });
        await page.waitForTimeout(250);
        if (!(await page.evaluate(() => document.activeElement === window.__searchInput)))
          lost.push(`第 ${i + 1} 个字「${ch}」之后`);
      }
      const state = await page.evaluate(() => ({
        value: window.__searchInput?.value ?? '',
        moves: window.__searchMoves ?? [],
      }));
      check(`「${word}」：逐字输入时焦点一直在搜索框`, lost.length === 0, lost.join('、'));
      check(`「${word}」：搜索框里是完整的词`, state.value === word, `实际为「${state.value}」`);
      check(`「${word}」：输入栏的元素未被移动`, state.moves.length === 0, state.moves.join('、'));
      await page.waitForTimeout(400);
      const list = await nodes(page);
      check(
        `「${word}」：列出对应的设置项`,
        !list.some((node) => node.label.includes('未找到匹配的设置项')) &&
          list.some((node) => node.label.includes(word)),
      );
      await shoot(`${n + 1}-typed`);
    }
  });
});
