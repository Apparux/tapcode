// 前半改寫自 codeg fork 的 src/lib/fork/composer-to-traditional.test.ts：用小型的假轉換器
// 驗證「怎麼套用到草稿」，不是字典內容（字典見 ./engine.test.ts）。後半用真的引擎與
// 字典，驗證同步預覽與實際轉換逐字相同（改寫自 traditional-preview.test.tsx）。
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';

import type { ZhTwEngine } from './engine';
import { draftConverter, draftOptions, getLoadedZhTw, loadZhTw } from './load';
import { resetZhTwSettingsCache, styleSetting } from './settings';
import {
  buildPreview,
  codeMask,
  convertDraft,
  draftSegments,
  hasHan,
  isSlashCommand,
  mapSelection,
  type PreviewNode,
} from './text';

// 「U盘」→「隨身碟」用來測長度改變。
const MAP: Record<string, string> = {
  这: '這',
  简: '簡',
  体: '體',
  数: '數',
  据: '據',
  说: '說',
};
const fake = (s: string) =>
  s.replace(/U盘/g, '隨身碟').replace(/[这简体数据说]/g, (c) => MAP[c] ?? c);

describe('convertDraft', () => {
  it('converts the draft and keeps the line breaks', () => {
    expect(convertDraft('看这个 说明\n简体\n数据', fake).text).toBe('看這个 說明\n簡體\n數據');
  });

  it('never converts code between backticks', () => {
    const draft = [
      '改 `src/数据.ts` 里的说明',
      '```',
      'const 说明 = 1',
      '```',
      '这里 ``a`数`b`` 不变',
    ].join('\n');
    expect(convertDraft(draft, fake).text).toBe(
      '改 `src/数据.ts` 里的說明\n```\nconst 说明 = 1\n```\n這里 ``a`数`b`` 不变',
    );
  });

  it('檔案引用的路徑不轉（轉了就找不到檔案）：@路徑與上傳的檔案，到空白為止', () => {
    // Claude Code 的 @路徑、Codex 照原樣放的上傳路徑；後面的字照轉。
    expect(
      convertDraft('看这个 @src/数据.ts 说明\n.tap-code/uploads/说明-数据.png 这张', fake).text,
    ).toBe('看這个 @src/数据.ts 說明\n.tap-code/uploads/说明-数据.png 這张');
  });

  it('converts only the selection when there is one, and keeps it selected', () => {
    // 選取「说这」
    const result = convertDraft('这里说这个', fake, { start: 2, end: 4 });
    expect(result.text).toBe('这里說這个');
    const { start, end } = mapSelection(result.edits, { start: 2, end: 4 });
    expect(result.text.slice(start, end)).toBe('說這');
  });

  it('converts the whole draft when there is only a caret', () => {
    expect(convertDraft('这里说这个', fake, { start: 2, end: 2 }).text).toBe('這里說這个');
    expect(convertDraft('这里说这个', fake, null).text).toBe('這里說這个');
  });

  it('handles conversions that change the length', () => {
    expect(convertDraft('插U盘再说', fake).text).toBe('插隨身碟再說');
  });

  it('replaces only the characters that change', () => {
    const result = convertDraft('插U盘再说', fake);
    expect(result.edits).toEqual([
      { from: 1, to: 3, text: '隨身碟' },
      { from: 4, to: 5, text: '說' },
    ]);
  });

  it('reports no change and returns the same text when nothing converts', () => {
    const draft = '已經是繁體 and English';
    const result = convertDraft(draft, fake);
    expect(result.edits).toEqual([]);
    expect(result.text).toBe(draft);
  });
});

describe('mapSelection', () => {
  // 「插U盘再说」→「插隨身碟再說」：U盘（1–3）變成三個字，後面的位置都往後移一格
  const { edits } = convertDraft('插U盘再说', fake);
  const caret = (at: number) => mapSelection(edits, { start: at, end: at }).start;

  it('leaves a caret before the changes where it was', () => {
    expect(caret(0)).toBe(0);
    expect(caret(1)).toBe(1);
  });

  it('moves a caret after a change by the change in length', () => {
    expect(caret(3)).toBe(4);
    expect(caret(4)).toBe(5);
    expect(caret(5)).toBe(6);
  });

  it('puts a caret inside a replaced word after the new word', () => {
    expect(caret(2)).toBe(4);
  });

  it('stretches a selection to cover the words it touched', () => {
    expect(mapSelection(edits, { start: 2, end: 5 })).toEqual({ start: 1, end: 6 });
  });

  it('keeps a caret in the middle of a line where it was', () => {
    // codeg 一段只記一處替換，游標會跳到「这样说」之後；這裡留在「很」前面
    const draft = '这个说法很好，这样说';
    const at = draft.indexOf('很');
    const result = convertDraft(draft, fake);
    expect(mapSelection(result.edits, { start: at, end: at }).start).toBe(at);
  });

  it('still converts a very long line correctly when it stops comparing character by character', () => {
    const draft = `${'这'.repeat(600)}U盘${'说'.repeat(600)}`;
    const result = convertDraft(draft, fake);
    expect(result.text).toBe(`${'這'.repeat(600)}隨身碟${'說'.repeat(600)}`);
    expect(result.edits).toHaveLength(1);
  });
});

describe('draft helpers', () => {
  it('knows when the draft holds Chinese characters', () => {
    expect(hasHan('only english')).toBe(false);
    expect(hasHan('有中文')).toBe(true);
  });

  it('knows slash commands', () => {
    expect(isSlashCommand('/compact 保留重点')).toBe(true);
    expect(isSlashCommand('  /model')).toBe(true);
    expect(isSlashCommand('看看 /tmp 里的文件')).toBe(false);
  });

  it('masks inline code and fenced blocks, not unmatched backticks', () => {
    const masked = (s: string) => [...codeMask(s)].map((m, i) => (m ? s[i] : '_')).join('');
    expect(masked('a `b` c')).toBe('__`b`__');
    expect(masked('a ` b')).toBe('_____');
    // 換行本身不屬於任何一行，不標
    expect(masked('```\nx\n```\ny')).toBe('```_x_```__');
  });

  it('splits the draft at line breaks and code', () => {
    expect(draftSegments('这个 `x`\n好')).toEqual([
      { kind: 'text', text: '这个 ', convert: true },
      { kind: 'text', text: '`x`', convert: false },
      { kind: 'break' },
      { kind: 'text', text: '好', convert: true },
    ]);
  });
});

// 以下用真的引擎：預覽必須跟實際轉換逐字相同。
class MemoryStorage {
  private data = new Map<string, string>();
  get length() {
    return this.data.size;
  }
  key(index: number) {
    return [...this.data.keys()][index] ?? null;
  }
  getItem(key: string) {
    return this.data.get(key) ?? null;
  }
  setItem(key: string, value: string) {
    this.data.set(key, String(value));
  }
  removeItem(key: string) {
    this.data.delete(key);
  }
  clear() {
    this.data.clear();
  }
}

let zh: ZhTwEngine;
beforeAll(async () => {
  zh = await loadZhTw();
}, 60_000);
beforeEach(() => {
  vi.stubGlobal('localStorage', new MemoryStorage());
  resetZhTwSettingsCache();
});
afterEach(() => vi.unstubAllGlobals());

const NONE: ReadonlyMap<string, string> = new Map();
const shown = (nodes: PreviewNode[]) =>
  nodes.map((node) => (node.kind === 'break' ? '\n' : node.text)).join('');
const preview = (draft: string, choices = NONE) =>
  buildPreview(zh, draft, draftOptions(zh, draft, choices));
const converted = (draft: string, choices = NONE) =>
  convertDraft(draft, draftConverter(zh, draft, choices)).text;

describe('loadZhTw', () => {
  it('loads the engine once and keeps it', async () => {
    expect(getLoadedZhTw()).toBe(zh);
    expect(await loadZhTw()).toBe(zh);
  });
});

describe('buildPreview', () => {
  it('shows exactly what converting would produce, punctuation and code included', () => {
    for (const draft of [
      '这个项目的代码有问题,帮我看看\n运行 `npm test` 时报错',
      '他说：“这个——好,对吧?”',
      '```\nconst 说明 = 1\n```\n这台电脑要优化一下。好了, 然后 run.',
      '這個项目的干擾',
    ]) {
      const result = preview(draft);
      expect(shown(result.nodes)).toBe(converted(draft));
      expect(result.converted).toBe(true);
    }
    expect(shown(preview('运行 `npm test` 时报错').nodes)).toContain('`npm test`');
  });

  it('leaves file references as they are, exactly like converting', () => {
    const draft =
      '@src/登录.ts 说明这里的逻辑\n看这张 @.tap-code/uploads/截图-标注-0a0b0c.png 和 .tap-code/uploads/日志-9f8e7d.log';
    const result = preview(draft);
    expect(shown(result.nodes)).toBe(converted(draft));
    expect(shown(result.nodes)).toBe(
      '@src/登录.ts 說明這裡的邏輯\n看這張 @.tap-code/uploads/截图-标注-0a0b0c.png 和 .tap-code/uploads/日志-9f8e7d.log',
    );
    expect(result.nodes).toContainEqual({ kind: 'code', text: '@src/登录.ts' });
  });

  it('agrees with converting on many mixed drafts', () => {
    // 固定種子的亂數，把簡體、繁體、英文、標點、程式碼與換行隨機拼在一起
    let seed = 7;
    const random = () => {
      seed = (seed * 16807) % 2147483647;
      return seed / 2147483647;
    };
    const parts = [
      '这个项目的代码',
      '用户反馈说请求超时',
      '這個項目很重要',
      '打开终端机',
      '刷新一下',
      'U盘',
      '台风来了',
      '“好的”',
      ',',
      '. ',
      '——',
      '`src/数据.ts`',
      '\n',
      '\n```\nconst 说明 = 1\n```\n',
      'run npm test',
      '😀',
    ];
    for (let n = 0; n < 300; n++) {
      let draft = '';
      const count = 1 + Math.floor(random() * 8);
      for (let k = 0; k < count; k++) draft += parts[Math.floor(random() * parts.length)];
      expect(shown(preview(draft).nodes)).toBe(converted(draft));
    }
  });

  it('says a Traditional draft needs no conversion, even when its punctuation would change', () => {
    expect(preview('這個項目已經是繁體').converted).toBe(false);
    expect(preview('你好,世界').converted).toBe(false);
    expect(preview('你好,世界').nodes).toEqual([{ kind: 'text', text: '你好，世界' }]);
  });

  it('marks the words that can be written another way', () => {
    const choices = preview('这个项目的代码').nodes.flatMap((node) =>
      node.kind === 'choice' ? [[node.text, node.piece.source, node.piece.options]] : [],
    );
    expect(choices).toContainEqual(['專案', '项目', ['專案', '項目']]);
  });

  it("uses this draft's choices, and so does converting", () => {
    const choices = new Map([['项目', '項目']]);
    expect(shown(preview('这个项目的代码', choices).nodes)).toBe('這個項目的程式碼');
    expect(converted('这个项目的代码', choices)).toBe('這個項目的程式碼');
  });

  it('follows the wording setting', () => {
    expect(shown(preview('这台电脑要优化一下').nodes)).toBe('這台電腦要優化一下');
    styleSetting.set('formal');
    expect(shown(preview('这台电脑要优化一下').nodes)).toBe('這臺電腦要最佳化一下');
    expect(converted('这台电脑要优化一下')).toBe('這臺電腦要最佳化一下');
  });
});
