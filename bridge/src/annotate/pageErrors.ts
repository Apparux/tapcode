// 標注腳本收集的頁面報錯（bridge/tapBridge.ts 一載入就開始記）：未接住的錯誤、沒處理的 Promise 拒絕、
// 資源載入失敗、console.error 與失敗的請求（fetch、XMLHttpRequest 回 4xx、5xx 或連不上）。只記這一頁打開
// 以來的，最近 20 條，每條最多 300 個字；同一條連著出現只加次數。標注時跟記號一起寫進送出的那段話。
export type PageErrorKind = 'error' | 'rejection' | 'resource' | 'console' | 'request';

export interface PageError {
  kind: PageErrorKind;
  text: string;
  /** 同一條連著出現幾次。 */
  count: number;
}

export const ERROR_LIMIT = 20;
export const ERROR_TEXT = 300;

/** 一個值寫成一行字（錯誤取名稱與訊息，物件取 JSON，太長的截掉）。 */
export function textOf(value: unknown): string {
  if (value instanceof Error) return `${value.name}: ${value.message}`;
  if (typeof value === 'string') return value;
  try {
    const json = JSON.stringify(value);
    return json === undefined ? String(value) : json;
  } catch {
    return String(value);
  }
}

/** 只留檔名與行列（網址太長，CLI 照檔名就找得到）。 */
export function shortSource(url: string, line?: number, column?: number): string {
  if (!url) return '';
  let name = url;
  try {
    const parsed = new URL(url);
    name = parsed.pathname.split('/').filter(Boolean).pop() ?? parsed.pathname;
  } catch {
    name = url.split('/').pop() ?? url;
  }
  // 網址就是頁面本身（根路徑）時寫「页面」。
  name = name.replace(/\?.*$/, '').replace(/^\/$/, '') || '页面';
  return `${name}${line ? `:${line}${column ? `:${column}` : ''}` : ''}`;
}

/** 記一條：跟最後一條一樣時只加次數；超過上限時丟掉最舊的。 */
export function recordError(list: PageError[], kind: PageErrorKind, raw: string): PageError[] {
  const text = raw.replace(/\s+/g, ' ').trim().slice(0, ERROR_TEXT);
  if (!text) return list;
  const last = list[list.length - 1];
  if (last && last.kind === kind && last.text === text)
    return [...list.slice(0, -1), { ...last, count: last.count + 1 }];
  return [...list, { kind, text, count: 1 }].slice(-ERROR_LIMIT);
}

/** 送出的那段話裡的報錯（最多 `limit` 條，最新的在後面；沒有時是空的）。 */
export function errorLines(list: readonly PageError[], limit = 8): string[] {
  if (!list.length) return [];
  const shown = list.slice(-limit);
  const label: Record<PageErrorKind, string> = {
    error: '报错',
    rejection: '未处理的 Promise 拒绝',
    resource: '加载失败',
    console: 'console.error',
    request: '请求失败',
  };
  return [
    `页面报错（${list.length > limit ? `最近 ${limit} 条，一共 ${list.length} 条` : `${list.length} 条`}）：`,
    ...shown.map(
      (item) =>
        `- ${label[item.kind]}：${item.text}${item.count > 1 ? `（${item.count} 次）` : ''}`,
    ),
  ];
}
