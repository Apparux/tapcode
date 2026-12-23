#!/usr/bin/env node
// 各处搜索框的连续输入（电脑 1280×860／手机 390×844 × 浅色／深色）：打开读屏树后逐字输入英文词（逐键）与中文词（插入文字），
// 检查每个字之后焦点仍在输入栏、输入栏里是完整的词、输入栏的元素未被移出或移入页面（网页引擎移动元素时浏览器会让它失焦，
// 第二个字起就打不进去）。
// 用法：node scripts/preview/search-focus-scan.mjs --server <tap-code-server> --app app/build/web --out <目录>
import fs from 'node:fs';
import path from 'node:path';
import {
  click,
  enableSemantics,
  fill,
  find,
  nodes,
  openSettings,
  openTeamPage,
  run,
  takeInputHere,
  waitText,
} from './kit.mjs';

const WORDS = ['Codex', '设置'];

/// 照占位字（優先）或讀屏名稱找到讀屏樹裡的輸入欄，回傳它的中心點，找不到時是 null。外層另包
/// `Semantics(textField: true)` 的欄位在讀屏樹裡有兩個輸入元素，只有占位字相符的那個連著編輯。
async function locate(page, label) {
  return page.evaluate((want) => {
    const all = [...document.querySelectorAll('flt-semantics input, flt-semantics textarea')];
    const input =
      all.find((i) => (i.getAttribute('placeholder') || '').includes(want)) ??
      all.find((i) => (i.getAttribute('aria-label') || '').includes(want));
    if (!input) return null;
    window.__fieldSemantic = input;
    const r = input.getBoundingClientRect();
    return { x: r.left + r.width / 2, y: r.top + r.height / 2 };
  }, label);
}

/// 以目前聚焦的輸入元素為準（電腦版有的頁面經 `<form>` 裡的元素編輯，不是讀屏樹的那個），觀察它與祖先是否被移出或
/// 移入 DOM、何時失焦；讀屏樹的輸入欄被移動但不是正在編輯的元素時另外記下。回傳是否聚焦在輸入元素上。
async function watch(page) {
  return page.evaluate(() => {
    window.__fieldObserver?.disconnect();
    const editing = document.activeElement;
    if (!editing || !['INPUT', 'TEXTAREA'].includes(editing.tagName)) return false;
    const moves = [];
    const semanticMoves = [];
    const chain = (start) => {
      const set = new Set();
      for (let el = start; el; el = el.parentElement) set.add(el);
      return set;
    };
    const watched = chain(editing);
    const semantic =
      window.__fieldSemantic && window.__fieldSemantic !== editing
        ? chain(window.__fieldSemantic)
        : new Set();
    const tree = (el) => {
      const node = el?.closest?.('flt-semantics');
      const parent = node?.parentElement?.closest('flt-semantics');
      if (!parent) return '';
      const box = parent.querySelector(':scope > flt-semantics-container') || parent;
      return `${parent.id}: ${[...box.children].map((c) => `${c.id}[${(c.getAttribute('aria-label') || c.getAttribute('role') || c.textContent || '').trim().slice(0, 10)}]`).join(' ')}`;
    };
    window.__fieldTree = () => {
      const out = [];
      for (let el = editing, i = 0; el && i < 4; i++) {
        out.push(tree(el));
        el = el.closest('flt-semantics')?.parentElement;
      }
      return out.filter(Boolean);
    };
    window.__fieldTreeBefore = window.__fieldTree();
    window.__fieldRecords = [];
    window.__fieldObserver = new MutationObserver((list) => {
      for (const m of list) {
        for (const n of [...m.removedNodes, ...m.addedNodes]) {
          const text = `${n.id || n.tagName}（${m.target.id || m.target.tagName}）`;
          if (watched.has(n)) moves.push(text);
          if (watched.has(m.target) && n.tagName === 'FLT-SEMANTICS')
            (window.__fieldRecords ??= []).push(
              `${m.removedNodes.length ? '移出' : '加入'} ${n.id}[${(n.getAttribute('aria-label') || n.getAttribute('role') || '').slice(0, 8)}] ${m.target.id}`,
            );
          else if (semantic.has(n)) semanticMoves.push(text);
        }
      }
    });
    window.__fieldObserver.observe(document.body, { childList: true, subtree: true });
    editing.addEventListener('blur', () => moves.push('失焦'));
    window.__fieldInput = editing;
    window.__fieldMoves = moves;
    window.__fieldSemanticMoves = semanticMoves;
    return true;
  });
}

/// 焦點所在的元素（除錯用）與頁面上所有輸入元素的值。
async function inputs(page) {
  return page.evaluate(() => ({
    active: (() => {
      const el = document.activeElement;
      return el
        ? `${el.tagName.toLowerCase()} ${el.getAttribute('placeholder') || el.getAttribute('aria-label') || ''}`
        : '无';
    })(),
    list: [...document.querySelectorAll('input, textarea')].map(
      (i) =>
        `${i.closest('flt-semantics')?.id || i.parentElement?.tagName.toLowerCase()}｜${i.getAttribute('placeholder') || ''}｜${i.getAttribute('aria-label') || ''}｜「${i.value}」${i === document.activeElement ? '｜焦点' : ''}`,
    ),
  }));
}

/// 點擊輸入欄、清空後逐字輸入每個詞，每個詞記一項檢查，打完原地清空。
async function typeEach(page, view, check, name, label) {
  for (const word of WORDS) {
    const at = await locate(page, label);
    if (!at) {
      check(`${name}：找到输入栏`, false, `找不到占位字或名称含「${label}」的输入栏`);
      return;
    }
    await page.mouse.click(at.x, at.y);
    await page.waitForTimeout(300);
    await page.keyboard.press('Control+A');
    await page.keyboard.press('Backspace');
    await page.waitForTimeout(300);
    if (!(await watch(page))) {
      check(`${name}：点击后聚焦输入栏`, false, JSON.stringify(await inputs(page)));
      return;
    }
    const lost = [];
    for (const [i, ch] of [...word].entries()) {
      await page.keyboard.type(ch, { delay: 20 });
      await page.waitForTimeout(250);
      if (!(await page.evaluate(() => document.activeElement === window.__fieldInput)))
        lost.push(`第 ${i + 1} 个字「${ch}」之后`);
    }
    const state = await page.evaluate(() => ({
      value: window.__fieldInput?.value ?? '',
      moves: window.__fieldMoves ?? [],
      semantic: window.__fieldSemanticMoves ?? [],
      before: window.__fieldTreeBefore ?? [],
      after: window.__fieldTree?.() ?? [],
      records: window.__fieldRecords ?? [],
    }));
    // 電腦版有的頁面經 `<form>` 裡的元素編輯，引擎每打一個字都會觸發一次失焦再聚焦回來：只要焦點還在、值完整、元素未被
    // 移動就不算失焦，失焦事件的次數記在說明裡。
    const moved = state.moves.filter((move) => move !== '失焦');
    const blurs = state.moves.length - moved.length;
    const ok = lost.length === 0 && state.value === word && moved.length === 0;
    const notes = [
      blurs ? `失焦事件 ${blurs} 次（焦点随即回到输入栏）` : '',
      state.semantic.length
        ? `读屏输入栏移动（不是正在编辑的元素）：${state.semantic.join('、')}`
        : '',
    ].filter(Boolean);
    check(
      `${name}：逐字输入「${word}」`,
      ok,
      [
        ok
          ? ''
          : `失焦：${lost.join('、') || '无'}；值「${state.value}」；元素移动：${moved.join('、') || '无'}`,
        ...notes,
      ]
        .filter(Boolean)
        .join('；'),
    );
    if (process.env.SCAN_DEBUG && moved.length)
      console.log(
        name,
        view.id,
        JSON.stringify({
          before: state.before,
          after: state.after,
          records: state.records.slice(0, 30),
        }),
      );
    // 焦點還在輸入欄：原地清空，下一個詞才找得到占位字。
    await page.keyboard.press('Control+A');
    await page.keyboard.press('Backspace');
    await page.waitForTimeout(300);
  }
}

/// 重新載入頁面（給了 `hash` 時打開該頁），等主畫面出現並打開讀屏樹；打開會話時取得輸入權。
async function reload(page, view, backend, hash = '') {
  await page.goto(`${backend.url}/${hash}`);
  await page.reload();
  await page.waitForSelector('flutter-view', { timeout: 30000 });
  await enableSemantics(page);
  await page.waitForTimeout(1500);
  await enableSemantics(page);
  if (hash) await takeInputHere(page, view);
}

/// 手機上側欄收著時點左上角按鈕展開側欄。
async function openDrawer(page, view) {
  if (!view.mobile) return;
  if ((await nodes(page)).some((n) => n.role === 'button' && n.label === '设置')) return;
  const corner = (await nodes(page))
    .filter((n) => n.role === 'button' && n.x < 70 && n.y < 80)
    .sort((a, b) => a.x + a.y - (b.x + b.y))[0];
  if (corner) {
    await page.mouse.click(corner.x, corner.y);
    await page.waitForTimeout(700);
  }
}

async function openPalette(page, view) {
  if (view.mobile) {
    await openDrawer(page, view);
    await click(page, view, '搜索', { role: 'button', exact: true });
  } else {
    await page.keyboard.press('Control+K');
  }
  await page.waitForTimeout(600);
  await find(page, field('搜索会话、项目或操作'), { nth: 0 });
}

/// 打開右邊那一欄並切到某一頁（「文件」「Git」「团队」；有數字時名稱是「文件 3」）。
async function openRight(page, view, tab) {
  const opened = (await nodes(page)).some((n) => n.role === 'button' && n.label === '收起右侧栏');
  if (!opened) {
    await click(page, view, view.mobile ? '打开右侧栏' : '展开右侧栏', { role: 'button' });
    await page.waitForTimeout(800);
  }
  await click(
    page,
    view,
    (n) => n.role === 'button' && (n.label === tab || new RegExp(`^${tab} \\d+$`).test(n.label)),
  );
  await page.waitForTimeout(800);
}

/// 點擊占位字或名稱相符的輸入欄，清空後輸入（不檢查焦點，用於打開路徑上的步驟）。
async function typeInto(page, label, text) {
  const at = await locate(page, label);
  if (!at) throw new Error(`找不到占位字或名称含「${label}」的输入栏`);
  await page.mouse.click(at.x, at.y);
  await page.waitForTimeout(300);
  await page.keyboard.press('Control+A');
  await page.keyboard.press('Backspace');
  await page.keyboard.type(text, { delay: 20 });
  await page.waitForTimeout(500);
}

const field = (label) => (n) =>
  ['input', 'textarea', 'textbox'].includes(n.role) &&
  `${n.label} ${n.placeholder}`.includes(label);

const PROBES = [
  {
    name: '命令面板',
    label: '搜索会话、项目或操作',
    open: async ({ page, view }) => openPalette(page, view),
  },
  {
    name: '历史对话',
    label: '搜索历史对话',
    open: async ({ page, view }) => {
      await openPalette(page, view);
      await typeInto(page, '搜索会话、项目或操作', '历史');
      await click(page, view, '历史对话', { role: 'button', exact: true });
    },
  },
  {
    name: '搜索所有对话',
    label: '提问或回复里的字',
    open: async ({ page, view }) => {
      if (view.mobile) {
        await openPalette(page, view);
        await click(page, view, '搜索所有对话', { role: 'button', exact: true });
      } else {
        await page.keyboard.press('Control+Shift+F');
      }
    },
  },
  {
    name: '已隐藏的会话',
    label: '搜索已隐藏的会话',
    open: async ({ page, view }) => {
      await openDrawer(page, view);
      await click(page, view, (n) => n.role === 'button' && n.label.startsWith('已隐藏'));
    },
  },
  {
    name: '斜杠命令',
    label: '搜索命令或说明',
    hash: ({ session }) => `#/s/${session.id}`,
    open: async ({ page, view }) => {
      await click(page, view, '更多输入方式', { role: 'button', exact: true });
      await click(page, view, '斜杠命令', { role: 'button' });
    },
  },
  {
    name: '新会话的项目',
    label: '搜索项目',
    open: async ({ page, view }) => {
      await openDrawer(page, view);
      await click(page, view, '新会话', { role: 'button', exact: true });
      await page.waitForTimeout(800);
      await click(page, view, (n) => n.role === 'button' && n.label.startsWith('项目目录'));
    },
  },
  {
    name: '文件面板',
    label: '搜索文件',
    hash: ({ session }) => `#/s/${session.id}`,
    open: async ({ page, view }) => openRight(page, view, '文件'),
  },
  {
    name: '分支菜单',
    label: '搜索分支和操作',
    hash: ({ session }) => `#/s/${session.id}`,
    open: async ({ page, view }) => {
      await openRight(page, view, 'Git');
      await click(
        page,
        view,
        (n) =>
          n.role === 'button' &&
          n.label.startsWith('分支：') &&
          (view.mobile || n.x > view.width / 2),
      );
    },
  },
  {
    name: '提交搜索',
    label: '搜索说明、作者、hash',
    hash: ({ session }) => `#/s/${session.id}`,
    open: async ({ page, view }) => {
      await openRight(page, view, 'Git');
      await click(page, view, '搜索提交', { role: 'button', exact: true });
    },
  },
  {
    name: '对话内搜索',
    label: '搜索对话',
    hash: ({ session }) => `#/s/${session.id}`,
    open: async ({ page, view }) => click(page, view, '搜索对话', { role: 'button', exact: true }),
  },
  {
    name: '团队任务',
    label: '搜索编号、标题、成员或批次',
    hash: ({ team }) => `#/s/${team.leaderId}`,
    open: async ({ page, view }) => openRight(page, view, '团队'),
  },
  {
    name: '团队流程',
    label: '搜索需求、任务、步骤或成员',
    open: async ({ page, view }) => {
      await openTeamPage(page, view, { teamName: '预览团队', tab: '流程' });
      await page.waitForTimeout(800);
      if (!(await nodes(page)).some(field('搜索需求'))) {
        await click(page, view, '流程', { role: 'button', exact: true });
      }
    },
  },
  {
    name: '日志',
    label: '搜索日志',
    open: async ({ page, view }) => {
      if (view.mobile) return openSettings(page, view, '日志');
      await openSettings(page, view);
      await typeInto(page, '搜索设置', '日志');
      await click(page, view, (n) => n.role === 'button' && n.label.startsWith('日志'));
    },
  },
  {
    name: '共享文件夹预览',
    label: '搜索路径',
    open: async ({ page, view, shareDir }) => {
      await openSettings(page, view);
      await click(page, view, '共享文件夹', { role: 'button' });
      await waitText(page, '本机共享出去');
      await click(page, view, '共享本地文件夹');
      await waitText(page, '本机文件夹路径');
      await fill(page, view, '本机文件夹路径', shareDir);
      await click(page, view, '下一步：预览共享内容', { role: 'button' });
      await waitText(page, '共享前请了解历史记录边界', { timeout: 20000 });
    },
  },
];

await run(async ({ backend, eachView }) => {
  // 對話紀錄（历史对话、对话内搜索要有內容）、已隐藏的会话、第二個專案（新会话的專案清單有兩個以上才有搜尋框）、
  // 團隊、共享文件夾預覽用的資料夾。
  const session = await backend.startSession({ agent: 'claude' });
  await backend.api('POST', `/sessions/${session.id}/queue`, { text: '你好' });
  const hidden = await backend.startSession({ agent: 'claude' });
  await backend.api('POST', `/sessions/${hidden.id}/queue`, { text: '隐藏的会话' });
  await new Promise((resolve) => setTimeout(resolve, 3000));
  await backend.api('POST', '/sessions/batch', { action: 'terminate', ids: [hidden.id] });
  await backend.api('POST', '/sessions/batch', { action: 'hide', ids: [hidden.id] });
  const second = path.join(backend.root, 'second');
  fs.mkdirSync(second, { recursive: true });
  await backend.api('POST', '/projects', { name: 'second', path: second });
  const team = await backend.createTeam({ name: '预览团队' });
  const shareDir = path.join(backend.root, 'share');
  fs.mkdirSync(path.join(shareDir, 'docs'), { recursive: true });
  for (const name of ['README.md', 'docs/a.md', 'docs/b.md'])
    fs.writeFileSync(path.join(shareDir, name), `${name}\n`);

  await eachView(async ({ page, view, shoot, check }) => {
    const only = process.env.SCAN_ONLY?.split(',').filter(Boolean);
    for (const [i, probe] of PROBES.entries()) {
      if (only && !only.includes(probe.name)) continue;
      const ctx = { page, view, session, team, shareDir };
      try {
        await reload(page, view, backend, probe.hash?.(ctx) ?? '');
        await probe.open(ctx);
        await page.waitForTimeout(600);
        await find(page, field(probe.label), { timeout: 15000, nth: 0 });
      } catch (error) {
        check(`${probe.name}：打开`, false, String(error?.message ?? error).slice(0, 600));
        await shoot(`${String(i + 1).padStart(2, '0')}-open-failed`).catch(() => {});
        continue;
      }
      try {
        await typeEach(page, view, check, probe.name, probe.label);
      } catch (error) {
        check(`${probe.name}：输入`, false, String(error?.message ?? error).slice(0, 600));
      }
      await shoot(`${String(i + 1).padStart(2, '0')}-${probe.name}`).catch(() => {});
    }
  });
});
