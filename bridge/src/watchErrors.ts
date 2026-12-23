// 標注腳本的報錯監聽（記的是什麼見 annotate/pageErrors.ts）。後端在預覽頁的 <head> 最前面先插一支很小、不 defer 的
// 記錄腳本（early.ts 建成的 tap-bridge-early.js），後面才是 defer 的標注腳本（server devproxy.rs 的 inject_script）：頁面
// 自己在 <head> 裡同步執行的腳本（inline 或外部的）比 defer 的標注腳本先跑，丟的錯只有前面那一支記得到。標注腳本載入後
// 接手它記的（adoptErrors），之後的照舊一起記；記錄腳本沒有載入時（頁面的 CSP 擋下、舊版的後端沒有插），標注腳本自己從
// 載入的那一刻開始記（頁面的模組腳本比它晚跑，照舊記得到）。
import {
  recordError,
  shortSource,
  textOf,
  type PageError,
  type PageErrorKind,
} from './annotate/pageErrors';

/** 用到的瀏覽器接口：預設是 window，測試換成假的。 */
export interface ErrorScope {
  parent: unknown;
  addEventListener(type: string, listener: (event: Event) => void, capture?: boolean): void;
  setTimeout(handler: () => void, timeout: number): number;
  console: { error: (...args: unknown[]) => void };
  fetch?: typeof fetch;
  XMLHttpRequest?: typeof XMLHttpRequest;
  location: { href: string; origin: string };
}

/** 記錄腳本留給標注腳本接手的：讀到現在記的、之後有新的時通知誰。 */
interface EarlyErrors {
  read: () => PageError[];
  listen: (changed: (list: PageError[]) => void) => void;
}

/** 記錄腳本放在 window 上的位置：兩支腳本各自建置，Symbol.for 拿到的是同一個；不會跟頁面自己的變數撞名。 */
const EARLY = Symbol.for('tap-code.page-errors');

const earlyOf = (scope: ErrorScope) =>
  (scope as unknown as Record<symbol, EarlyErrors | undefined>)[EARLY];

/**
 * 記錄腳本（early.ts）：在 Tap-Code 的預覽裡（iframe）一載入就開始記，留給標注腳本接手；在新分頁裡直接打開時
 * 什麼都不做（跟標注腳本一樣）。載入兩次也只記一份。
 */
export function startEarly(scope: ErrorScope = window): void {
  if (scope.parent === scope || earlyOf(scope)) return;
  let listener: ((list: PageError[]) => void) | null = null;
  const read = watchErrors((list) => listener?.(list), scope);
  (scope as unknown as Record<symbol, EarlyErrors>)[EARLY] = {
    read,
    listen: (changed) => {
      listener = changed;
    },
  };
}

/**
 * 標注腳本：記錄腳本在的話接手它記的（不再另外監聽，同一條不記兩次），之後有新的時呼叫 `changed`；不在時自己從
 * 現在開始記。傳回讀現在的清單的函式。
 */
export function adoptErrors(
  changed: (list: PageError[]) => void,
  scope: ErrorScope = window,
): () => PageError[] {
  const early = earlyOf(scope);
  if (!early) return watchErrors(changed, scope);
  early.listen(changed);
  return early.read;
}

/**
 * 開始記這一頁的報錯；有新的時呼叫 `changed`（同一輪的幾條合成一次）。fetch、XMLHttpRequest 與
 * console.error 包一層：照常做原本的事，只是失敗時記一筆。
 */
export function watchErrors(
  changed: (list: PageError[]) => void,
  scope: ErrorScope = window,
): () => PageError[] {
  let list: PageError[] = [];
  let pending = 0;
  const note = (kind: PageErrorKind, text: string) => {
    list = recordError(list, kind, text);
    if (!pending) pending = scope.setTimeout(() => ((pending = 0), changed(list)), 300);
  };
  scope.addEventListener(
    'error',
    (event) => {
      const target = event.target as (HTMLElement & { src?: string; href?: string }) | null;
      if (target && target !== (scope as unknown) && target.tagName) {
        const url = target.src || target.href || '';
        note('resource', `${target.tagName.toLowerCase()} ${url}`);
        return;
      }
      const error = event as ErrorEvent;
      const where = shortSource(error.filename, error.lineno, error.colno);
      note(
        'error',
        `${error.error ? textOf(error.error) : error.message}${where ? `（${where}）` : ''}`,
      );
    },
    true,
  );
  scope.addEventListener('unhandledrejection', (event) =>
    note('rejection', textOf((event as PromiseRejectionEvent).reason)),
  );
  const consoleError = scope.console.error.bind(scope.console);
  scope.console.error = (...args: unknown[]) => {
    note('console', args.map(textOf).join(' '));
    consoleError(...args);
  };
  const fetchOriginal = scope.fetch?.bind(scope);
  if (fetchOriginal)
    scope.fetch = async (input: RequestInfo | URL, init?: RequestInit) => {
      const request = typeof Request !== 'undefined' && input instanceof Request ? input : null;
      const method = (init?.method ?? request?.method ?? 'GET').toUpperCase();
      const url = request ? request.url : String(input);
      try {
        const response = await fetchOriginal(input, init);
        if (response.status >= 400)
          note('request', `${method} ${pathOf(url, scope)} → ${response.status}`);
        return response;
      } catch (error) {
        // 頁面自己取消的請求（換頁、重新整理資料時）不算錯。
        if (!(error instanceof DOMException && error.name === 'AbortError'))
          note('request', `${method} ${pathOf(url, scope)} → 连不上（${textOf(error)}）`);
        throw error;
      }
    };
  const Xhr = scope.XMLHttpRequest;
  if (Xhr) {
    const open = Xhr.prototype.open;
    const send = Xhr.prototype.send;
    const requests = new WeakMap<XMLHttpRequest, string>();
    Xhr.prototype.open = function (
      this: XMLHttpRequest,
      method: string,
      url: string | URL,
      ...rest: unknown[]
    ) {
      requests.set(this, `${String(method).toUpperCase()} ${pathOf(String(url), scope)}`);
      return (open as (...args: unknown[]) => void).call(this, method, url, ...rest);
    } as typeof Xhr.prototype.open;
    Xhr.prototype.send = function (this: XMLHttpRequest, ...args: unknown[]) {
      this.addEventListener('loadend', () => {
        const label = requests.get(this);
        if (!label) return;
        if (this.status >= 400) note('request', `${label} → ${this.status}`);
        else if (this.status === 0) note('request', `${label} → 连不上`);
      });
      return (send as (...args: unknown[]) => void).apply(this, args);
    } as typeof Xhr.prototype.send;
  }
  return () => list;
}

/** 請求的網址只留路徑與查詢（同一個網站的不必寫主機）。 */
function pathOf(url: string, scope: ErrorScope): string {
  try {
    const parsed = new URL(url, scope.location.href);
    return parsed.origin === scope.location.origin
      ? `${parsed.pathname}${parsed.search}`
      : parsed.href;
  } catch {
    return url;
  }
}
