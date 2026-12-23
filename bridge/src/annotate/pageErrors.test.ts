import { describe, expect, it } from 'vitest';
import {
  ERROR_LIMIT,
  errorLines,
  recordError,
  shortSource,
  textOf,
  type PageError,
} from './pageErrors';

describe('記一條報錯', () => {
  it('跟最後一條一樣時只加次數，不一樣時接在後面', () => {
    let list: PageError[] = [];
    list = recordError(list, 'console', 'Warning:  key  prop');
    list = recordError(list, 'console', 'Warning: key prop');
    list = recordError(list, 'request', 'GET /api/user → 500');
    expect(list).toEqual([
      { kind: 'console', text: 'Warning: key prop', count: 2 },
      { kind: 'request', text: 'GET /api/user → 500', count: 1 },
    ]);
  });

  it('只留最近的幾條，每條截到上限，空的不記', () => {
    let list: PageError[] = [];
    for (let at = 0; at < ERROR_LIMIT + 5; at++) list = recordError(list, 'error', `e${at}`);
    expect(list).toHaveLength(ERROR_LIMIT);
    expect(list[0].text).toBe('e5');
    expect(recordError([], 'error', 'x'.repeat(500))[0].text).toHaveLength(300);
    expect(recordError([], 'error', '   ')).toEqual([]);
  });
});

describe('寫成一行字', () => {
  it('錯誤取名稱與訊息，物件取 JSON，其他照字串', () => {
    expect(textOf(new TypeError('x is undefined'))).toBe('TypeError: x is undefined');
    expect(textOf({ code: 401 })).toBe('{"code":401}');
    expect(textOf(undefined)).toBe('undefined');
    const loop: Record<string, unknown> = {};
    loop.self = loop;
    expect(textOf(loop)).toBe('[object Object]');
  });

  it('來源只留檔名與行列', () => {
    expect(shortSource('http://localhost:5173/src/App.tsx?t=123', 12, 5)).toBe('App.tsx:12:5');
    expect(shortSource('', 1, 1)).toBe('');
    expect(shortSource('https://tap-5173.example.com/', 8, 9)).toBe('页面:8:9');
  });
});

describe('送出的那段話裡的報錯', () => {
  it('寫幾條、每條是什麼、連著出現幾次；太多時只列最近的', () => {
    const list: PageError[] = [
      { kind: 'error', text: 'TypeError: x is undefined（App.tsx:12:5）', count: 1 },
      { kind: 'request', text: 'GET /api/user → 500', count: 3 },
    ];
    expect(errorLines(list)).toEqual([
      '页面报错（2 条）：',
      '- 报错：TypeError: x is undefined（App.tsx:12:5）',
      '- 请求失败：GET /api/user → 500（3 次）',
    ]);
    expect(errorLines(list, 1)).toEqual([
      '页面报错（最近 1 条，一共 2 条）：',
      '- 请求失败：GET /api/user → 500（3 次）',
    ]);
    expect(errorLines([])).toEqual([]);
  });
});
