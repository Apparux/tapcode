// 標注記號的資料與算位置的純函式（畫在頁面上的那一層見 marker.ts）：三種記號——點的元素、框的一塊、
// 手繪的筆跡——都有編號、做記號時在畫面上的位置；框與筆跡另外記著在整頁上的位置，預覽重新載入後照它
// 畫回去。
export type MarkTool = 'element' | 'region' | 'draw';

export interface Box {
  x: number;
  y: number;
  width: number;
  height: number;
}

/** 一個記號的描述：標注腳本傳回 Tap-Code、存進草稿、寫進送出的那段話。 */
export interface MarkInfo {
  index: number;
  /** 沒有時是元素（舊的草稿）。 */
  kind?: MarkTool;
  /** 元素的選擇器；框與筆跡是它們中間那個元素的（給 CLI 一點上下文）。 */
  selector: string;
  tag: string;
  /** 元素（或框、筆跡圍起來的地方）的字，最多 80 個。 */
  text: string;
  /** 做記號時在畫面上的位置。 */
  rect: Box;
  /** 元素的幾個樣式（字號、顏色、邊距…）；框與筆跡沒有。 */
  styles: Record<string, string>;
  /** 框與筆跡在整頁上的位置（加上當時捲動的距離）。 */
  page?: Box;
  /** 筆跡：整頁上的座標，依序 [x0, y0, x1, y1, …]。 */
  path?: number[];
}

/** 筆跡最多留幾個點（太密的先抽掉，存進草稿不會太大）。 */
export const PATH_POINTS = 400;
/** 小於這個大小的框、筆跡不算（手抖、只是點了一下）。 */
export const MIN_SIZE = 6;

export const round = (value: number) => Math.round(value);

/** 兩點之間的框（拖的方向不拘）。 */
export function boxOf(ax: number, ay: number, bx: number, by: number): Box {
  return {
    x: round(Math.min(ax, bx)),
    y: round(Math.min(ay, by)),
    width: round(Math.abs(bx - ax)),
    height: round(Math.abs(by - ay)),
  };
}

/** 筆跡圍起來的框。 */
export function pathBox(path: readonly number[]): Box {
  let left = Infinity;
  let top = Infinity;
  let right = -Infinity;
  let bottom = -Infinity;
  for (let index = 0; index + 1 < path.length; index += 2) {
    left = Math.min(left, path[index]);
    right = Math.max(right, path[index]);
    top = Math.min(top, path[index + 1]);
    bottom = Math.max(bottom, path[index + 1]);
  }
  if (!Number.isFinite(left)) return { x: 0, y: 0, width: 0, height: 0 };
  return boxOf(left, top, right, bottom);
}

/** 夠大才算一個記號（框、筆跡至少有一邊不小於 MIN_SIZE）。 */
export const bigEnough = (box: Box) => Math.max(box.width, box.height) >= MIN_SIZE;

/**
 * 筆跡抽點：跟上一個留下的點距離不到 `gap` 的不留，最後一點一定留；還是太多時平均抽到 `limit` 個。
 * 座標取整數。
 */
export function simplifyPath(path: readonly number[], gap = 3, limit = PATH_POINTS): number[] {
  const kept: number[] = [];
  for (let index = 0; index + 1 < path.length; index += 2) {
    const x = round(path[index]);
    const y = round(path[index + 1]);
    const last = kept.length - 2;
    const isEnd = index + 3 >= path.length;
    if (last >= 0 && Math.hypot(x - kept[last], y - kept[last + 1]) < gap && !isEnd) continue;
    kept.push(x, y);
  }
  const points = kept.length / 2;
  if (points <= limit) return kept;
  const out: number[] = [];
  for (let step = 0; step < limit; step++) {
    const at = Math.round((step * (points - 1)) / (limit - 1)) * 2;
    out.push(kept[at], kept[at + 1]);
  }
  return out;
}

/** 平移一條筆跡（整頁座標 ↔ 畫面座標）。 */
export function shiftPath(path: readonly number[], dx: number, dy: number): number[] {
  return path.map((value, index) => value + (index % 2 === 0 ? dx : dy));
}

/** 兩個框有沒有重疊。 */
export const overlaps = (a: Box, b: Box) =>
  a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height;

// ---------- 「点元素」用手指或筆點了一下 ----------
// 滑鼠照舊靠 click 標元素；手指與筆不等 click：iOS 的 WebKit 只替可點的元素（連結、按鈕、掛了點擊監聽的）
// 合成 click，點標題、段落時等不到它。所以手指按下後沒有移動就放開，放開時直接標；瀏覽器接著合成的那個
// click 照樣擋下頁面自己的動作，但不再標一次。手指拖動時瀏覽器開始捲動、送 pointercancel，不標。

/** 手指或筆按下後移動在這個距離（CSS 像素）以內放開，算點了一下；超過的是在拖動、捲動。 */
export const TAP_SLOP = 10;
/** 點了一下、標好之後，這段時間（毫秒）內瀏覽器合成的 click 只擋下頁面的動作，不再標一次。 */
export const ECHO_MS = 1000;
/** 合成的 click 離手指放開的地方在這個距離以內才算同一下（WebKit 會把它挪到附近可點的元素上）。 */
export const ECHO_SLOP = 48;

/** 指標事件裡用得到的欄位（PointerEvent 的一部分；測試直接給物件）。 */
export interface PointerPoint {
  pointerId: number;
  pointerType: string;
  isPrimary: boolean;
  button: number;
  clientX: number;
  clientY: number;
}

type PointerAt = Pick<PointerPoint, 'pointerId' | 'clientX' | 'clientY'>;

/** 手指或筆按下的地方。 */
export interface Press {
  pointerId: number;
  x: number;
  y: number;
  /** 移出過 TAP_SLOP（之後移回來也不算點了一下）。 */
  moved: boolean;
}

/**
 * 「点元素」時要不要記下這次按下：觸控與筆的第一根手指、主要按鍵。滑鼠不記（照舊靠 click）；
 * 第二根手指（雙指縮放）傳回 null，前一根手指也就不算點了一下。
 */
export function pressOf(event: PointerPoint): Press | null {
  if (event.pointerType === 'mouse' || !event.isPrimary || event.button !== 0) return null;
  return { pointerId: event.pointerId, x: event.clientX, y: event.clientY, moved: false };
}

/** 手指移動了：同一根手指移出 TAP_SLOP 就不再算點了一下。 */
export function movedPress(press: Press, event: PointerAt, slop = TAP_SLOP): Press {
  if (press.moved || event.pointerId !== press.pointerId) return press;
  const far = Math.hypot(event.clientX - press.x, event.clientY - press.y) > slop;
  return far ? { ...press, moved: true } : press;
}

/** 放開時算不算點了一下：同一根手指，從按下到放開一直沒移出 TAP_SLOP。 */
export const isTap = (press: Press | null, event: PointerAt, slop = TAP_SLOP) =>
  !!press && press.pointerId === event.pointerId && !movedPress(press, event, slop).moved;

/** 點了一下、已經標好的地方與時刻（等瀏覽器接著合成的 click）。 */
export interface Tapped {
  x: number;
  y: number;
  time: number;
}

/** 記下剛標好的這一下；過了 ECHO_MS 的丟掉（點不可點的元素時不會有 click 來抵）。 */
export const addTap = (taps: readonly Tapped[], tap: Tapped, ms = ECHO_MS): Tapped[] => [
  ...taps.filter((old) => tap.time - old.time <= ms),
  tap,
];

/**
 * 這個 click（畫面座標、時刻）是不是前面點了一下之後瀏覽器合成的：在 ECHO_MS 內、離放開的地方
 * ECHO_SLOP 以內。是的話照樣擋下頁面的動作、不再標一次；一下只抵一個 click，過期的丟掉。
 * 傳回是不是，與剩下還在等的。
 */
export function takeEcho(
  taps: readonly Tapped[],
  click: { x: number; y: number; time: number },
  ms = ECHO_MS,
  slop = ECHO_SLOP,
): { echo: boolean; rest: Tapped[] } {
  const live = taps.filter((tap) => click.time >= tap.time && click.time - tap.time <= ms);
  const at = live.findIndex((tap) => Math.hypot(click.x - tap.x, click.y - tap.y) <= slop);
  if (at < 0) return { echo: false, rest: live };
  return { echo: true, rest: live.filter((_, index) => index !== at) };
}

/** 一個記號在送出的那段話裡的寫法（不含編號與說明）：元素寫選擇器與字，框與筆跡寫是什麼、在哪個元素裡。 */
export function markLabel(mark: MarkInfo): string {
  const kind = mark.kind ?? 'element';
  const text = mark.text ? `「${mark.text}」` : '';
  if (kind === 'element') return `${mark.selector}${text}`;
  const what = kind === 'region' ? '框出的一块' : '画出的地方';
  const inside = mark.selector ? `，在 ${mark.selector} 里` : '';
  return `${what}${inside}${text ? `，里面有${text}` : ''}`;
}
