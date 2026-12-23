// 預覽頁裡的標注腳本（建置成單獨一個檔 tap-bridge.js，見 bridge/vite.config.ts）：只有你在 Tap-Code 的
// 預覽裡按「标注」並同意後，後端才把它加進預覽的頁面（server devproxy.rs）。
//
// 它只用 postMessage 跟打開預覽的那個 Tap-Code 頁面說話（來源寫在 script 的 data-tap-parent，別的
// 來源送來的一律不理）：你在頁面上做記號（點元素、框一塊、手繪，見 annotate/marker.ts）時回傳記號的
// 描述（選擇器、文字、位置與幾個樣式），按截圖時回傳這一屏的圖（記號畫在上面），頁面有報錯時傳回最近幾條
// （watchErrors.ts）。Tap-Code 讀不到這個頁面的 DOM，這個頁面也拿不到 Tap-Code 的登入。
import { createMarker } from './annotate/marker';
import type { MarkInfo, MarkTool } from './annotate/marks';
import { adoptErrors } from './watchErrors';

const PARENT = (document.currentScript as HTMLScriptElement | null)?.dataset.tapParent ?? '';
const TAG = 'tap-bridge';
/** 這段腳本自己畫在頁面上的東西（滑過的外框、記號與編號）：點選、截圖時跳過。 */
const MARK = 'data-tap-bridge';

type Request =
  | { tap: typeof TAG; type: 'hello' }
  | { tap: typeof TAG; type: 'tool'; tool: MarkTool | null }
  /** 舊版的 Tap-Code 頁面：只有點選元素。 */
  | { tap: typeof TAG; type: 'pick'; on: boolean }
  | { tap: typeof TAG; type: 'remove'; index: number }
  | { tap: typeof TAG; type: 'clear' }
  | { tap: typeof TAG; type: 'capture' }
  | { tap: typeof TAG; type: 'restore'; marks?: MarkInfo[]; selectors?: string[] }
  | { tap: typeof TAG; type: 'scroll'; x: number; y: number };

/** 傳回 Tap-Code 的記號描述（元素、框、筆跡；見 annotate/marks.ts）。 */
export type Picked = MarkInfo;

const post = (message: Record<string, unknown>) =>
  window.parent.postMessage({ tap: TAG, ...message }, PARENT);

let marker: ReturnType<typeof createMarker> | null = null;

// 頁面的報錯（見 watchErrors.ts）：只在 Tap-Code 的預覽裡記（在新分頁裡打開時什麼都不做），接手前面那支記錄腳本
// 從頁面一開始記的，有新的就告訴 Tap-Code，標注時一起寫進送出的那段話。
const errors =
  PARENT && window.parent !== window
    ? adoptErrors((list) => post({ type: 'errors', list }))
    : () => [];

function hello() {
  post({
    type: 'ready',
    url: location.href,
    title: document.title,
    viewport: { width: window.innerWidth, height: window.innerHeight },
    scroll: { x: Math.round(window.scrollX), y: Math.round(window.scrollY) },
    errors: errors(),
  });
}

window.addEventListener('message', (event: MessageEvent<Request>) => {
  if (!PARENT || event.origin !== PARENT || event.source !== window.parent) return;
  const message = event.data;
  if (message?.tap !== TAG) return;
  if (!marker) return;
  switch (message.type) {
    case 'hello':
      hello();
      break;
    case 'tool':
      marker.setTool(message.tool);
      break;
    case 'pick':
      marker.setTool(message.on ? 'element' : null);
      break;
    case 'remove':
      marker.remove(message.index);
      break;
    case 'clear':
      marker.clear();
      break;
    case 'restore': {
      // 預覽頁重新載入後照存下來的畫回去（舊版的 Tap-Code 頁面只給選擇器）。
      const marks =
        message.marks ??
        (message.selectors ?? []).map((selector, index) => ({
          index: index + 1,
          kind: 'element' as const,
          selector,
          tag: '',
          text: '',
          rect: { x: 0, y: 0, width: 0, height: 0 },
          styles: {},
        }));
      post({ type: 'restored', found: marker.restore(marks) });
      break;
    }
    case 'scroll':
      window.scrollTo(message.x, message.y);
      break;
    case 'capture':
      marker.capture().then(
        (shot) => post({ type: 'captured', ...shot, url: location.href }),
        (error: unknown) =>
          post({ type: 'error', message: String((error as Error)?.message ?? error) }),
      );
      break;
  }
});

// 網址變了（單頁應用換路由也算）、捲動停下來：告訴 Tap-Code，重新整理、收起再回來時回到同一頁同一處。
let reported = '';
function navigated() {
  if (location.href === reported) return;
  reported = location.href;
  post({ type: 'navigated', url: location.href });
}
let settle = 0;
function scrolled() {
  window.clearTimeout(settle);
  settle = window.setTimeout(
    () => post({ type: 'scrolled', x: Math.round(window.scrollX), y: Math.round(window.scrollY) }),
    300,
  );
}

// 只在 Tap-Code 的預覽裡（iframe、知道是誰打開的）才做事；在新分頁裡打開時什麼都不做。
if (PARENT && window.parent !== window) {
  const mount = () => {
    marker = createMarker({
      attribute: MARK,
      onMark: (mark) => post({ type: 'picked', pick: mark }),
      onToolOff: () => post({ type: 'pick-off' }),
    });
    window.addEventListener('scroll', scrolled, { passive: true });
    window.addEventListener('popstate', navigated);
    window.addEventListener('hashchange', navigated);
    for (const method of ['pushState', 'replaceState'] as const) {
      const original = history[method].bind(history);
      history[method] = (...args: Parameters<History['pushState']>) => {
        original(...args);
        navigated();
      };
    }
    reported = location.href;
    hello();
  };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', mount);
  else mount();
}
