// 標注層（標注腳本在預覽頁裡用，Tap-Code 標注自己的畫面時也用）：在頁面最上面蓋一層點得穿的記號——點的
// 元素一個紅框、框的一塊一個紅框、手繪一條紅線，每個記號旁一個編號。元素的框跟著元素走（捲動、改版面時
// 重算），框與筆跡記在整頁上、跟著頁面捲動。工具開著時頁面本身的點擊、拖動不作用（點連結不會跳走）；
// 觸控時框與手繪不讓頁面捲動。點元素用滑鼠時照 click 標；用手指或筆時點了一下（沒移動就放開）在放開時標，
// 不等瀏覽器合成的 click（iOS 只替可點的元素合成），那個 click 照樣擋下、不再標一次；手指拖動照常捲頁面。
// 截圖照這一屏，再照記號現在的位置畫上去。
import { domToCanvas } from 'modern-screenshot';
import {
  addTap,
  bigEnough,
  boxOf,
  isTap,
  movedPress,
  overlaps,
  pathBox,
  pressOf,
  round,
  shiftPath,
  simplifyPath,
  takeEcho,
  type Box,
  type MarkInfo,
  type MarkTool,
  type Press,
  type Tapped,
} from './marks';

const RED = '#e5484d';
const HOVER = '#7c5cff';
const FONT = '-apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif';
const SVG = 'http://www.w3.org/2000/svg';

export interface MarkerOptions {
  /** 這一層自己畫的東西都帶這個屬性：點選、找字、截圖時跳過。 */
  attribute: string;
  /** 另外不能點、不截進去的（Tap-Code 標注自己時的標注面板）。 */
  ignore?: (element: Element) => boolean;
  /** 做好一個記號。 */
  onMark: (mark: MarkInfo) => void;
  /** 按 Esc 收起了工具。 */
  onToolOff?: () => void;
  /** 記號這一層的疊放順序（預設最上面；Tap-Code 標注自己時讓工具列與面板在它上面）。 */
  zIndex?: number;
}

export interface Marker {
  setTool: (tool: MarkTool | null) => void;
  /** 先藏起記號（寫說明那一頁蓋在畫面上時），再顯示。 */
  setHidden: (hidden: boolean) => void;
  remove: (index: number) => void;
  clear: () => void;
  /** 重新載入後畫回去：元素照選擇器找，框與筆跡照整頁上的位置；傳回畫得回去的編號。 */
  restore: (marks: readonly MarkInfo[]) => number[];
  /** 照下這一屏，畫上記號。 */
  capture: () => Promise<{ blob: Blob; width: number; height: number }>;
  destroy: () => void;
}

/** 夠認得出來就好的選擇器：從元素往上最多四層，有 id 的就停。 */
export function selectorOf(element: Element): string {
  const parts: string[] = [];
  let node: Element | null = element;
  while (node && node !== document.documentElement && parts.length < 4) {
    let part = node.tagName.toLowerCase();
    if (node.id && /^[A-Za-z][\w-]*$/.test(node.id)) {
      parts.unshift(`${part}#${node.id}`);
      break;
    }
    // 類名：前兩個看起來是人寫的（不是 CSS-in-JS 的雜湊）。
    const classes = [...node.classList]
      .filter((name) => /^[A-Za-z][\w-]{0,30}$/.test(name) && !/^(css|sc|jsx|svelte)-/.test(name))
      .slice(0, 2);
    if (classes.length) part += `.${classes.join('.')}`;
    parts.unshift(part);
    node = node.parentElement;
  }
  return parts.join(' > ');
}

const clientBox = (rect: DOMRect): Box => ({
  x: round(rect.left),
  y: round(rect.top),
  width: round(rect.width),
  height: round(rect.height),
});

function element<K extends keyof HTMLElementTagNameMap>(
  tag: K,
  attribute: string,
  name: string,
  css: string,
): HTMLElementTagNameMap[K] {
  const node = document.createElement(tag);
  node.setAttribute(attribute, name);
  node.style.cssText = css;
  return node;
}

interface Placed {
  info: MarkInfo;
  /** 點的元素（重新載入後找不到的是 null，不畫）。 */
  target: Element | null;
  /** 元素與框是紅框（編號在左上）；筆跡只有編號。 */
  box: HTMLDivElement | null;
  line: SVGPolylineElement | null;
}

export function createMarker(options: MarkerOptions): Marker {
  const { attribute } = options;
  const ours = (node: Element) => !!node.closest(`[${attribute}]`) || !!options.ignore?.(node);
  const layer = element(
    'div',
    attribute,
    'layer',
    `position:fixed;inset:0;pointer-events:none;z-index:${options.zIndex ?? 2147483647};contain:layout style`,
  );
  const svg = document.createElementNS(SVG, 'svg');
  svg.setAttribute(attribute, 'ink');
  svg.style.cssText =
    'position:absolute;inset:0;width:100%;height:100%;overflow:visible;pointer-events:none';
  const group = document.createElementNS(SVG, 'g');
  svg.append(group);
  const hover = element(
    'div',
    attribute,
    'hover',
    `position:fixed;display:none;border:2px solid ${HOVER};border-radius:3px;background:rgba(124,92,255,.08);pointer-events:none;box-sizing:border-box`,
  );
  const draft = element(
    'div',
    attribute,
    'draft',
    `position:fixed;display:none;border:2px dashed ${RED};border-radius:3px;background:rgba(229,72,77,.06);pointer-events:none;box-sizing:border-box`,
  );
  const draftLine = document.createElementNS(SVG, 'polyline');
  for (const [name, value] of [
    ['fill', 'none'],
    ['stroke', RED],
    ['stroke-width', '3'],
    ['stroke-linecap', 'round'],
    ['stroke-linejoin', 'round'],
  ])
    draftLine.setAttribute(name, value);
  layer.append(svg, hover, draft);
  document.documentElement.append(layer);

  const placed: Placed[] = [];
  let tool: MarkTool | null = null;
  /** 拖著的框或筆跡（畫面座標）。 */
  let drag: { x: number; y: number; points: number[] } | null = null;
  /** 點元素時手指或筆按下的地方（滑鼠照舊靠 click）。 */
  let press: Press | null = null;
  /** 手指點了一下、已經標好的（等瀏覽器接著合成的 click：擋下它、不再標一次）。 */
  let taps: Tapped[] = [];

  const badge = (box: HTMLDivElement) => {
    const label = document.createElement('span');
    label.style.cssText = `position:absolute;left:-2px;top:-22px;min-width:20px;height:20px;padding:0 5px;border-radius:10px;background:${RED};color:#fff;font:600 12px/20px ${FONT};text-align:center;box-sizing:border-box`;
    box.append(label);
  };
  const outline = () => {
    const box = element(
      'div',
      attribute,
      'mark',
      `position:fixed;border:2px solid ${RED};border-radius:3px;pointer-events:none;box-sizing:border-box`,
    );
    badge(box);
    layer.append(box);
    return box;
  };
  const pin = () => {
    const box = element('div', attribute, 'mark', 'position:fixed;width:0;height:0');
    badge(box);
    layer.append(box);
    return box;
  };
  const stroke = (path: readonly number[]) => {
    const line = document.createElementNS(SVG, 'polyline');
    for (const [name, value] of [
      ['fill', 'none'],
      ['stroke', RED],
      ['stroke-width', '3'],
      ['stroke-linecap', 'round'],
      ['stroke-linejoin', 'round'],
    ])
      line.setAttribute(name, value);
    line.setAttribute('points', pointsOf(path));
    group.append(line);
    return line;
  };
  const place = (box: HTMLElement, rect: Box) => {
    box.style.left = `${rect.x}px`;
    box.style.top = `${rect.y}px`;
    box.style.width = `${rect.width}px`;
    box.style.height = `${rect.height}px`;
  };

  /** 記號現在在畫面上的位置（元素重算；框與筆跡照整頁位置減掉捲動）。 */
  const where = (mark: Placed): Box | null => {
    const kind = mark.info.kind ?? 'element';
    if (kind === 'element')
      return mark.target ? clientBox(mark.target.getBoundingClientRect()) : null;
    const page = mark.info.page;
    if (!page) return null;
    return { ...page, x: page.x - window.scrollX, y: page.y - window.scrollY };
  };

  function redraw() {
    group.setAttribute('transform', `translate(${-window.scrollX} ${-window.scrollY})`);
    placed.forEach((mark, index) => {
      const label = mark.box?.firstChild as HTMLElement | null;
      if (label) label.textContent = String(index + 1);
      const box = where(mark);
      if (!box || !mark.box) return;
      if ((mark.info.kind ?? 'element') === 'draw' && mark.info.path) {
        mark.box.style.left = `${mark.info.path[0] - window.scrollX}px`;
        mark.box.style.top = `${mark.info.path[1] - window.scrollY}px`;
      } else place(mark.box, box);
    });
  }
  let frame = 0;
  const follow = () => {
    if (frame) return;
    frame = requestAnimationFrame(() => {
      frame = 0;
      redraw();
    });
  };

  /** 畫面上這一點底下的頁面元素（跳過這一層與不算的地方）。 */
  const elementAt = (x: number, y: number) =>
    document.elementsFromPoint(x, y).find((found) => !ours(found)) ?? null;

  /** 框（畫面座標）裡看得到的字，最多 80 個。 */
  const textIn = (box: Box) => {
    if (!document.body) return '';
    const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
    const range = document.createRange();
    let text = '';
    let visited = 0;
    for (let node = walker.nextNode(); node && visited < 3000; node = walker.nextNode()) {
      visited++;
      const value = node.textContent?.replace(/\s+/g, ' ').trim();
      const parent = node.parentElement;
      if (!value || !parent || ours(parent)) continue;
      range.selectNodeContents(node);
      const rect = range.getBoundingClientRect();
      if (!rect.width && !rect.height) continue;
      if (!overlaps(box, clientBox(rect))) continue;
      text = text ? `${text} ${value}` : value;
      if (text.length >= 80) break;
    }
    return text.slice(0, 80);
  };

  const add = (mark: Placed) => {
    placed.push(mark);
    mark.info = { ...mark.info, index: placed.length };
    redraw();
    options.onMark(mark.info);
  };

  const addElement = (target: Element) => {
    const rect = target.getBoundingClientRect();
    const style = getComputedStyle(target);
    add({
      info: {
        index: 0,
        kind: 'element',
        selector: selectorOf(target),
        tag: target.tagName.toLowerCase(),
        text: (target.textContent ?? '').replace(/\s+/g, ' ').trim().slice(0, 80),
        rect: clientBox(rect),
        styles: {
          fontSize: style.fontSize,
          fontWeight: style.fontWeight,
          color: style.color,
          background: style.backgroundColor,
          margin: style.margin,
          padding: style.padding,
        },
      },
      target,
      box: outline(),
      line: null,
    });
  };

  /** 框與筆跡：中間那個元素給上下文，框裡看得到的字。 */
  const context = (box: Box) => {
    const found = elementAt(box.x + box.width / 2, box.y + box.height / 2);
    return {
      selector: found ? selectorOf(found) : '',
      tag: found?.tagName.toLowerCase() ?? '',
      text: textIn(box),
    };
  };

  const addRegion = (box: Box) => {
    add({
      info: {
        index: 0,
        kind: 'region',
        ...context(box),
        rect: box,
        styles: {},
        page: { ...box, x: round(box.x + window.scrollX), y: round(box.y + window.scrollY) },
      },
      target: null,
      box: outline(),
      line: null,
    });
  };

  const addDraw = (points: number[]) => {
    const path = simplifyPath(shiftPath(points, window.scrollX, window.scrollY));
    const box = pathBox(points);
    add({
      info: {
        index: 0,
        kind: 'draw',
        ...context(box),
        rect: box,
        styles: {},
        page: pathBox(path),
        path,
      },
      target: null,
      box: pin(),
      line: stroke(path),
    });
  };

  // ---------- 工具 ----------
  const target = (event: Event) => {
    const found = event.target as Element | null;
    return found && found.nodeType === 1 && !ours(found) ? found : null;
  };
  function onMove(event: PointerEvent) {
    if (tool === 'element') {
      if (press) press = movedPress(press, event);
      const found = target(event);
      if (!found) return;
      place(hover, clientBox(found.getBoundingClientRect()));
      hover.style.display = 'block';
      return;
    }
    if (!drag) return;
    event.preventDefault();
    if (tool === 'region') {
      place(draft, boxOf(drag.x, drag.y, event.clientX, event.clientY));
      draft.style.display = 'block';
    } else if (tool === 'draw') {
      drag.points.push(event.clientX, event.clientY);
      draftLine.setAttribute(
        'points',
        pointsOf(shiftPath(drag.points, window.scrollX, window.scrollY)),
      );
    }
  }
  function onDown(event: PointerEvent) {
    if (tool === 'element') {
      // 手指或筆：記下按下的地方，放開時沒移動就標（onUp）。第二根手指按下時前一根不算點了一下。
      press = target(event) ? pressOf(event) : null;
      return;
    }
    if (!tool || event.button !== 0 || !target(event)) return;
    event.preventDefault();
    event.stopPropagation();
    drag = { x: event.clientX, y: event.clientY, points: [event.clientX, event.clientY] };
    if (tool === 'draw') {
      draftLine.setAttribute('points', '');
      group.append(draftLine);
    }
  }
  function onUp(event: PointerEvent) {
    if (tool === 'element') {
      const pressed = press;
      press = null;
      // 手指放開之後沒有「滑過」，外框收起。
      if (event.pointerType !== 'mouse') hover.style.display = 'none';
      const found = isTap(pressed, event) ? target(event) : null;
      if (!found) return;
      taps = addTap(taps, { x: event.clientX, y: event.clientY, time: performance.now() });
      addElement(found);
      return;
    }
    const done = drag;
    drag = null;
    draft.style.display = 'none';
    draftLine.remove();
    if (!done || !tool) return;
    event.preventDefault();
    event.stopPropagation();
    if (tool === 'region') {
      const box = boxOf(done.x, done.y, event.clientX, event.clientY);
      if (bigEnough(box)) addRegion(box);
    } else if (tool === 'draw') {
      done.points.push(event.clientX, event.clientY);
      if (bigEnough(pathBox(done.points))) addDraw(done.points);
    }
  }
  function onCancel(event?: PointerEvent) {
    drag = null;
    press = null;
    draft.style.display = 'none';
    draftLine.remove();
    // 手指拖動變成捲動（瀏覽器送 pointercancel）：不算點了一下，滑過的外框收起。
    if (event && event.pointerType !== 'mouse') hover.style.display = 'none';
  }
  function onClick(event: MouseEvent) {
    const found = target(event);
    if (!found) return;
    // 工具開著時點東西不觸發頁面本身的動作（連結、按鈕、表單）。
    event.preventDefault();
    event.stopPropagation();
    if (tool !== 'element') return;
    // 手指點了一下已經在放開時標好：瀏覽器接著合成的這個 click 只擋下，不再標一次。
    const echo = takeEcho(taps, { x: event.clientX, y: event.clientY, time: performance.now() });
    taps = echo.rest;
    if (!echo.echo) addElement(found);
  }
  function onKey(event: KeyboardEvent) {
    if (event.key !== 'Escape') return;
    setTool(null);
    options.onToolOff?.();
  }
  function swallow(event: Event) {
    if (target(event)) {
      event.preventDefault();
      event.stopPropagation();
    }
  }
  // 框與手繪：手指拖動只做記號，頁面自己的觸控手勢（例如從左緣拉出側欄）不跟著動。
  // 點元素時照常，可以先拉出側欄再點裡面的東西。
  function swallowTouch(event: TouchEvent) {
    if ((tool !== 'region' && tool !== 'draw') || !target(event)) return;
    event.stopPropagation();
    // 頁面裡自己會捲的區塊（對話、輸入框）不管外層的 touch-action：拖動不擋下的話瀏覽器當成捲動，這一劃就斷了。
    if (event.type === 'touchmove' && event.cancelable) event.preventDefault();
  }
  const root = document.documentElement;
  const saved = { cursor: '', touch: '', select: '' };
  function setTool(next: MarkTool | null) {
    if (tool === next) return;
    const was = tool;
    tool = next;
    onCancel();
    hover.style.display = 'none';
    if (!was && next) {
      saved.cursor = root.style.cursor;
      saved.touch = root.style.touchAction;
      saved.select = root.style.userSelect;
      window.addEventListener('pointermove', onMove, true);
      window.addEventListener('pointerdown', onDown, true);
      window.addEventListener('pointerup', onUp, true);
      window.addEventListener('pointercancel', onCancel, true);
      window.addEventListener('click', onClick, true);
      window.addEventListener('mousedown', swallow, true);
      window.addEventListener('touchstart', swallowTouch, { capture: true, passive: true });
      window.addEventListener('touchmove', swallowTouch, { capture: true, passive: false });
      window.addEventListener('keydown', onKey, true);
    }
    if (was && !next) {
      window.removeEventListener('pointermove', onMove, true);
      window.removeEventListener('pointerdown', onDown, true);
      window.removeEventListener('pointerup', onUp, true);
      window.removeEventListener('pointercancel', onCancel, true);
      window.removeEventListener('click', onClick, true);
      window.removeEventListener('mousedown', swallow, true);
      window.removeEventListener('touchstart', swallowTouch, true);
      window.removeEventListener('touchmove', swallowTouch, true);
      window.removeEventListener('keydown', onKey, true);
      root.style.cursor = saved.cursor;
      root.style.touchAction = saved.touch;
      root.style.userSelect = saved.select;
      return;
    }
    // 框與手繪：觸控拖動不捲頁面、不選字。
    root.style.cursor = 'crosshair';
    root.style.touchAction = next === 'element' ? saved.touch : 'none';
    root.style.userSelect = next === 'element' ? saved.select : 'none';
  }

  window.addEventListener('scroll', follow, true);
  window.addEventListener('resize', follow);

  const drop = (mark: Placed) => {
    mark.box?.remove();
    mark.line?.remove();
  };

  return {
    setTool,
    setHidden(hidden) {
      layer.style.display = hidden ? 'none' : '';
    },
    remove(index) {
      const [removed] = placed.splice(index - 1, 1);
      if (removed) drop(removed);
      redraw();
    },
    clear() {
      placed.splice(0).forEach(drop);
    },
    restore(marks) {
      placed.splice(0).forEach(drop);
      const found: number[] = [];
      marks.forEach((info, at) => {
        const kind = info.kind ?? 'element';
        if (kind === 'element') {
          let match: Element | null = null;
          try {
            match = document.querySelector(info.selector);
          } catch {
            match = null;
          }
          placed.push({ info, target: match, box: match ? outline() : null, line: null });
          if (match) found.push(at + 1);
        } else if (kind === 'region' && info.page) {
          placed.push({ info, target: null, box: outline(), line: null });
          found.push(at + 1);
        } else if (kind === 'draw' && info.path?.length) {
          placed.push({ info, target: null, box: pin(), line: stroke(info.path) });
          found.push(at + 1);
        } else placed.push({ info, target: null, box: null, line: null });
      });
      redraw();
      return found;
    },
    async capture() {
      hover.style.display = 'none';
      const width = window.innerWidth;
      const height = window.innerHeight;
      const scrolled = window.scrollX !== 0 || window.scrollY !== 0;
      // 自己畫的記號不進去（固定定位的東西在截圖裡位置會偏），截好再畫。
      const restore = opaqueSandboxes();
      const canvas = await domToCanvas(document.documentElement, {
        width,
        height,
        scale: Math.min(2, window.devicePixelRatio || 1),
        backgroundColor: pageColor(),
        style: scrolled
          ? {
              transform: `translate(${-window.scrollX}px, ${-window.scrollY}px)`,
              transformOrigin: 'top left',
            }
          : undefined,
        filter: (node) => !(node instanceof Element && ours(node)),
      }).finally(restore);
      const context = canvas.getContext('2d');
      if (context) drawMarks(context, canvas.width / width, placed.map(where), placed);
      const blob = await new Promise<Blob>((resolve, reject) =>
        canvas.toBlob(
          (result) => (result ? resolve(result) : reject(new Error('截图失败'))),
          'image/png',
        ),
      );
      return { blob, width, height };
    },
    destroy() {
      setTool(null);
      window.removeEventListener('scroll', follow, true);
      window.removeEventListener('resize', follow);
      cancelAnimationFrame(frame);
      layer.remove();
    },
  };
}

/**
 * 沙盒裡（不透明來源，HTML 產出檔的預覽）的網頁：截圖套件為了算各標籤的預設樣式會建一個暫時的 iframe，
 * 那個 iframe 在這裡也是另一個不透明來源、讀它的 document 會丟錯（拿不到時它本來就不算預設樣式）。截圖的
 * 這段時間讓那種暫時 iframe 的 contentWindow 是 null，截完還原。一般的網頁什麼都不改。
 */
function opaqueSandboxes(): () => void {
  if (window.origin !== 'null') return () => {};
  const descriptor = Object.getOwnPropertyDescriptor(HTMLIFrameElement.prototype, 'contentWindow');
  const read = descriptor?.get;
  if (!descriptor || !read) return () => {};
  Object.defineProperty(HTMLIFrameElement.prototype, 'contentWindow', {
    ...descriptor,
    get(this: HTMLIFrameElement) {
      return this.id.startsWith('__SANDBOX__') ? null : read.call(this);
    },
  });
  return () => Object.defineProperty(HTMLIFrameElement.prototype, 'contentWindow', descriptor);
}

const pointsOf = (path: readonly number[]) => {
  const pairs: string[] = [];
  for (let index = 0; index + 1 < path.length; index += 2)
    pairs.push(`${path[index]},${path[index + 1]}`);
  return pairs.join(' ');
};

/** 頁面的底色：body、html 都是透明時是白的（瀏覽器預設的畫布）。 */
function pageColor() {
  for (const node of [document.body, document.documentElement]) {
    const color = node && getComputedStyle(node).backgroundColor;
    if (color && color !== 'transparent' && !/rgba\(.*,\s*0\)$/.test(color)) return color;
  }
  return '#ffffff';
}

/** 在截圖上畫記號：紅框、筆跡與編號（跟畫面上的一樣）。 */
function drawMarks(
  context: CanvasRenderingContext2D,
  ratio: number,
  boxes: (Box | null)[],
  marks: Placed[],
) {
  context.lineWidth = 2 * ratio;
  context.lineCap = 'round';
  context.lineJoin = 'round';
  context.font = `600 ${12 * ratio}px ${FONT}`;
  context.textAlign = 'center';
  context.textBaseline = 'middle';
  marks.forEach((mark, index) => {
    const box = boxes[index];
    if (!box) return;
    let anchor = { x: box.x, y: box.y };
    context.strokeStyle = RED;
    if ((mark.info.kind ?? 'element') === 'draw' && mark.info.path) {
      const path = shiftPath(mark.info.path, -window.scrollX, -window.scrollY);
      context.lineWidth = 3 * ratio;
      context.beginPath();
      for (let at = 0; at + 1 < path.length; at += 2) {
        const x = path[at] * ratio;
        const y = path[at + 1] * ratio;
        if (at === 0) context.moveTo(x, y);
        else context.lineTo(x, y);
      }
      context.stroke();
      context.lineWidth = 2 * ratio;
      anchor = { x: path[0], y: path[1] };
    } else context.strokeRect(box.x * ratio, box.y * ratio, box.width * ratio, box.height * ratio);
    const radius = 10 * ratio;
    const x = Math.max(radius, anchor.x * ratio + radius - 2 * ratio);
    const y = Math.max(radius, anchor.y * ratio - radius - 2 * ratio);
    context.fillStyle = RED;
    context.beginPath();
    context.arc(x, y, radius, 0, Math.PI * 2);
    context.fill();
    context.fillStyle = '#ffffff';
    context.fillText(String(index + 1), x, y + 0.5 * ratio);
  });
}
