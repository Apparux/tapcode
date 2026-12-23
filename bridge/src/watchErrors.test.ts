import { describe, expect, it, vi } from 'vitest';
import { adoptErrors, startEarly, watchErrors, type ErrorScope } from './watchErrors';

/** 假的 window：記下掛上的監聽、排著的計時器與真的 console.error 收到的。 */
function fakePage({ framed = true } = {}) {
  const listeners = new Map<string, ((event: Event) => void)[]>();
  const timers: (() => void)[] = [];
  const printed: unknown[][] = [];
  const scope: ErrorScope = {
    parent: null,
    addEventListener: (type, listener) => {
      listeners.set(type, [...(listeners.get(type) ?? []), listener]);
    },
    setTimeout: (handler) => timers.push(handler),
    console: { error: (...args) => void printed.push(args) },
    location: { href: 'http://p5173.localhost/report.html', origin: 'http://p5173.localhost' },
  };
  scope.parent = framed ? {} : scope;
  return {
    scope,
    printed,
    /** 頁面上發生一件事（送給掛上的每一個監聽）。 */
    fire: (type: string, event: object) =>
      listeners.get(type)?.forEach((listener) => listener(event as Event)),
    /** 跑完排著的計時器（有新的報錯時合成一次通知）。 */
    flush: () => timers.splice(0).forEach((timer) => timer()),
    listening: (type: string) => listeners.get(type)?.length ?? 0,
  };
}

/** 頁面腳本丟的錯（ErrorEvent，target 是 window）。 */
const thrown = (scope: ErrorScope, message: string, line: number) => ({
  target: scope,
  error: new Error(message),
  message: `Uncaught Error: ${message}`,
  filename: 'http://p5173.localhost/report.html',
  lineno: line,
  colno: 9,
});

describe('一載入就記報錯，標注腳本接手', () => {
  it('<head> 裡同步執行的腳本丟的錯在標注腳本載入前就記下，接手後同一條不記兩次', () => {
    const page = fakePage();
    startEarly(page.scope);
    // 標注腳本載入之前：inline 腳本丟錯、外部腳本載入失敗、console.error。
    page.fire('error', thrown(page.scope, '同步报错', 3));
    page.fire('error', { target: { tagName: 'SCRIPT', src: 'http://p5173.localhost/missing.js' } });
    page.scope.console.error('早期的', { a: 1 });
    expect(page.printed).toEqual([['早期的', { a: 1 }]]);
    page.flush();
    // 標注腳本接手：拿到之前記的，不另外掛監聽。
    const changed = vi.fn();
    const read = adoptErrors(changed, page.scope);
    expect(page.listening('error')).toBe(1);
    expect(page.listening('unhandledrejection')).toBe(1);
    expect(read()).toEqual([
      { kind: 'error', text: 'Error: 同步报错（report.html:3:9）', count: 1 },
      { kind: 'resource', text: 'script http://p5173.localhost/missing.js', count: 1 },
      { kind: 'console', text: '早期的 {"a":1}', count: 1 },
    ]);
    expect(changed).not.toHaveBeenCalled();
    // 之後的照舊記，有新的時告訴標注腳本。
    page.fire('error', thrown(page.scope, '之后的', 12));
    page.fire('unhandledrejection', { reason: new TypeError('没处理') });
    page.flush();
    expect(changed).toHaveBeenCalledTimes(1);
    expect(changed.mock.calls[0][0].map((item: { text: string }) => item.text)).toEqual([
      'Error: 同步报错（report.html:3:9）',
      'script http://p5173.localhost/missing.js',
      '早期的 {"a":1}',
      'Error: 之后的（report.html:12:9）',
      'TypeError: 没处理',
    ]);
    expect(read()).toHaveLength(5);
  });

  it('記錄腳本沒有載入時（頁面的 CSP 擋下），標注腳本自己從載入起記', () => {
    const page = fakePage();
    const changed = vi.fn();
    const read = adoptErrors(changed, page.scope);
    expect(page.listening('error')).toBe(1);
    page.fire('error', thrown(page.scope, '模块里的', 1));
    page.flush();
    expect(changed).toHaveBeenCalledTimes(1);
    expect(read()).toEqual([
      { kind: 'error', text: 'Error: 模块里的（report.html:1:9）', count: 1 },
    ]);
  });

  it('不在 Tap-Code 的預覽裡（直接在新分頁打開）不記；載入兩次只記一份', () => {
    const tab = fakePage({ framed: false });
    startEarly(tab.scope);
    expect(tab.listening('error')).toBe(0);
    const page = fakePage();
    startEarly(page.scope);
    startEarly(page.scope);
    expect(page.listening('error')).toBe(1);
    page.scope.console.error('一次');
    expect(adoptErrors(() => {}, page.scope)()).toEqual([
      { kind: 'console', text: '一次', count: 1 },
    ]);
  });

  it('請求失敗照常記下，請求本身照原樣做', async () => {
    const page = fakePage();
    const fetched = vi.fn(async () => new Response('', { status: 404 }));
    page.scope.fetch = fetched;
    const read = watchErrors(() => {}, page.scope);
    const response = await page.scope.fetch!('missing.json', { method: 'post' });
    expect(response.status).toBe(404);
    expect(fetched).toHaveBeenCalledWith('missing.json', { method: 'post' });
    expect(read()).toEqual([{ kind: 'request', text: 'POST /missing.json → 404', count: 1 }]);
  });
});
