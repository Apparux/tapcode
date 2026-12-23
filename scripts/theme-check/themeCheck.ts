// 主題的驗證與過濾（docs/extensions/themes.md 的 T-xx 規則）。前端套用主題時用它：不合規則的設計變數
// 與樣式一律不套；scripts/ext-check.mjs 也用同一份檢查主題資料夾。只用 postcss 解析，不依賴瀏覽器，
// Node 也能直接跑（所以這個檔案不 import 其他 .ts，設計變數的清單由呼叫的一方傳進來）。
// 獨立於舊 React 前端：
// scripts/ext-check.mjs 與 App 的產生工具（app/tool/spec/theme-css.mjs、theme-tokens.mjs）都用它，postcss 那幾個套件
// 也寫在根目錄的 package.json，拿掉 React 之後仍然能跑。App 套用主題的是 Dart 版（app/lib/logic/theme_check.dart）。
//
// 掛勾（[data-part="…"]）是公開的名稱，核心元件不必真的有這個屬性：載入時換成 :is(核心實際的選擇器)，
// 核心改了 class 只要改這裡的對照表，主題不受影響。每條規則再排除受保護的畫面（[data-protected]）。
import postcss, {
  type AtRule,
  type ChildNode,
  type Declaration,
  type Root,
  type Rule,
} from 'postcss';
import selectorParser from 'postcss-selector-parser';
import valueParser from 'postcss-value-parser';

export interface TokenSpec {
  name: string;
  type: string;
  themeable?: boolean;
  status?: string;
  light?: string | null;
  dark?: string | null;
}

export type Level = 'error' | 'warning';

export interface Problem {
  /** 規則編號（T-xx、S-xx），對照 docs/extensions/themes.md。 */
  rule: string;
  level: Level;
  message: string;
}

export interface ThemeInput {
  /** 資料夾的名稱（等於 theme.json 的 id）。 */
  id: string;
  manifest: unknown;
  /** theme.json 的 css 指到的樣式檔內容。 */
  css?: string | null;
  /** 資料夾裡有的檔案（相對路徑）；有給才檢查檔案在不在（ext-check 會給）。 */
  files?: string[];
  /** docs/extensions/tokens.json 的 tokens。 */
  tokens: TokenSpec[];
  /** 可以各寫一組顏色的 harness（docs/extensions/tokens.json 的 harnesses：有適配器的 CLI 的 ID）。 */
  harnesses: string[];
  /** 主題檔案的網址（字體與圖檔）；沒有時不改寫網址。 */
  fileUrl?: (relative: string) => string;
}

export type Scheme = 'light' | 'dark';

export interface ThemeOutput {
  /** 沒有錯誤（警告不算）。 */
  ok: boolean;
  /** 清單本身能用（id、名稱、版本、變體都對）：不能用的主題不能選，能用但有錯的只套通過的部分。 */
  usable: boolean;
  problems: Problem[];
  name: string;
  /** 主題有的深淺色。 */
  schemes: Scheme[];
  /** 帶了終端配色（--term-* 裡底色、邊框以外的）的那幾套：主題頁有「终端配色」開關。 */
  terminal: Scheme[];
  /** 套用用的樣式：設計變數、字體、過濾並改寫好的掛勾樣式。 */
  style: string;
  /** 主題商店小預覽的顏色（清單有寫的，或從設計變數取）。 */
  preview: Record<string, string>;
}

// ---------- 掛勾 ----------

interface PartSpec {
  /** 核心實際的選擇器（可以是選擇器清單）。 */
  selector: string;
  /** 狀態（[data-state~="…"]）：`&` 開頭的加在選擇器後面，否則是整個換掉的選擇器。 */
  states?: Record<string, string>;
  /** 變化（[data-variant="…"]），寫法同上。 */
  variants?: Record<string, string>;
}

/** 公開的掛勾（docs/extensions/themes.md 的「掛勾」）→ 核心實際的元件。 */
export const PARTS: Record<string, PartSpec> = {
  app: { selector: '.app' },
  main: { selector: '.main' },
  sidebar: { selector: '.sidebar' },
  'sidebar-head': { selector: '.sidebar-head' },
  'sidebar-row': {
    selector: '.nav-row',
    states: { active: '&.is-active', selected: '&.is-selected', ended: '&.is-ended' },
  },
  topbar: { selector: '.topbar' },
  'topbar-title': { selector: '.topbar-title h1' },
  tabbar: { selector: '.tabbar' },
  tab: { selector: '.tab', states: { active: '&.is-active' } },
  'tab-indicator': { selector: '.tab-indicator' },
  // 右側欄（電腦）是欄裡的一張卡片：外觀改在卡片上，四周露出的底色照核心的。
  panel: { selector: '.inspector > .insp' },
  sheet: { selector: '.sheet' },
  menu: { selector: '.context-menu, .option-menu' },
  popover: {
    selector: '.status-pop, .share-menu, .turn-list, .turn-detail, .turn-pick, .turn-pick-detail',
  },
  toast: { selector: '.toast' },
  // CLI 的卡片（設定 → Agent）也是設定頁的卡片，跟其他卡片一起換。
  card: { selector: '.settings-card, .agent-paths' },
  button: {
    selector: '.button',
    variants: {
      primary: '&.is-primary',
      danger: '&.is-quiet-danger',
      'danger-fill': '&.is-danger',
      small: '&.is-small',
      large: '&.is-large',
    },
  },
  'icon-button': { selector: '.icon-button' },
  chip: { selector: '.option-chip', states: { open: '&[aria-expanded="true"]' } },
  'pill-button': { selector: '.chip, .git-branch-button' },
  'status-chip': {
    selector: '.option-usage, .option-context, .option-limit, .ws-chip, .status-changes',
  },
  switch: { selector: "input[role='switch']", states: { checked: '&:checked' } },
  segment: { selector: '.segment, .settings-seg label', states: { selected: '&.is-selected' } },
  'float-button': {
    selector: '.steer-button, .chat-find-open, .chat-older > button, .viewer-close, .viewer-zoom',
  },
  notice: {
    selector: '.link-pill, .reader-note, .shell-hint, .settings-saved, .pinch-badge, .git-notice',
  },
  'handoff-card': { selector: '.handoff-card' },
  chat: { selector: '.chat' },
  'bubble-user': {
    selector: '.chat-user .bubble',
    states: { queued: '.chat-user.is-queued .bubble' },
  },
  reply: { selector: '.chat-assistant' },
  markdown: { selector: '.md' },
  'code-block': { selector: '.md pre' },
  'work-fold': { selector: '.chat-work' },
  step: { selector: '.step', states: { error: '&.is-error' } },
  'turn-footer': { selector: '.chat-turn' },
  'turn-meta': { selector: '.turn-meta' },
  label: {
    selector: '.turn-row-meta, .turn-detail-head, .turn-pick-n, .turn-pick-meta, .work-model',
  },
  time: { selector: '.steps-time, .live-time, .nav-row time' },
  'live-capsule': { selector: '.chat-live' },
  'jump-button': { selector: '.jump-button' },
  composer: {
    selector: '.composer',
    states: { focused: '&:focus-within', blocked: '&.is-blocked' },
  },
  'send-button': {
    selector: '.send-button',
    states: { working: '&.is-stop', blocked: '.composer.is-blocked .send-button' },
  },
  'work-dock': { selector: '.chat-tasks' },
  draft: { selector: '.draft' },
  greeting: { selector: '.draft-hello' },
  'settings-title': { selector: '.settings-title' },
  'nav-label': { selector: '.nav-label' },
  'term-card': { selector: '.term-card' },
  badge: {
    selector:
      '.subagent-state, .plan-state, .plugin-status, .git-tag, .history-badge, .folder-count, .cred-badge, .git-ref',
  },
};

/** [data-part="markdown"] 裡面可以再選的標籤。 */
export const MARKDOWN_TAGS = new Set([
  'h1',
  'h2',
  'h3',
  'h4',
  'h5',
  'h6',
  'p',
  'a',
  'strong',
  'em',
  'ul',
  'ol',
  'li',
  'blockquote',
  'table',
  'th',
  'td',
  'hr',
  'code',
  'pre',
  'kbd',
]);

const PROTECTED = ':not([data-protected], [data-protected] *)';

// ---------- 值 ----------

const FORBIDDEN = /expression\s*\(|javascript:|[@{};\\<>]|\/\*|\*\/|!/i;
const COLOR_FUNCTIONS = new Set([
  'rgb',
  'rgba',
  'hsl',
  'hsla',
  'hwb',
  'lab',
  'lch',
  'oklab',
  'oklch',
  'color',
  'color-mix',
  'light-dark',
]);
const GRADIENTS = new Set([
  'linear-gradient',
  'radial-gradient',
  'conic-gradient',
  'repeating-linear-gradient',
  'repeating-radial-gradient',
  'repeating-conic-gradient',
]);
const GENERIC_FONTS = new Set([
  'sans-serif',
  'serif',
  'monospace',
  'system-ui',
  'ui-sans-serif',
  'ui-serif',
  'ui-monospace',
  'cursive',
]);
const DURATION_LIMITS: Record<string, number> = {
  '--dur-fast': 200,
  '--dur': 400,
  '--dur-panel': 600,
};
/** 有範圍的長度（px；em、rem 照 16px 算）：超出範圍會影響版面或看不清楚。 */
const LENGTH_LIMITS: Record<string, [number, number]> = {
  '--focus-ring-width': [1, 4],
  '--focus-ring-offset': [0, 4],
  '--greeting-size': [18, 36],
  '--quote-pad': [0, 16],
  '--ui-letter-spacing': [-0.8, 1.6],
  ...Object.fromEntries(
    ['xs', 'sm', 'md', 'lg', 'xl', 'pill'].map((step) => [`--radius-${step}`, [0, 9999]]),
  ),
};

type Nodes = valueParser.Node[];
const meaningful = (nodes: Nodes) =>
  nodes.filter((node) => node.type !== 'space' && node.type !== 'comment');

/** 一個值裡用到的 var(--…)。 */
function references(value: string): string[] {
  const found: string[] = [];
  valueParser(value).walk((node) => {
    if (node.type === 'function' && node.value.toLowerCase() === 'var') {
      const first = node.nodes.find((child) => child.type === 'word');
      if (first) found.push(first.value);
    }
  });
  return found;
}

const isVar = (node: valueParser.Node) =>
  node.type === 'function' && node.value.toLowerCase() === 'var';

/** 函式裡有沒有字串（顏色從來不會有；核心有些地方把顏色寫進 HTML，帶引號的值不能放行）。 */
function hasString(node: valueParser.Node): boolean {
  return (
    node.type === 'string' ||
    (node.type === 'function' && node.nodes.some((child) => hasString(child)))
  );
}

function isColorNode(node: valueParser.Node): boolean {
  if (isVar(node)) return true;
  if (node.type === 'word')
    return (
      /^#([0-9a-f]{3,4}|[0-9a-f]{6}|[0-9a-f]{8})$/i.test(node.value) || /^[a-z]+$/i.test(node.value)
    );
  return (
    node.type === 'function' && COLOR_FUNCTIONS.has(node.value.toLowerCase()) && !hasString(node)
  );
}

const LENGTH = /^-?(\d+\.?\d*|\.\d+)(px|rem|em)$/;
const isLength = (node: valueParser.Node) =>
  isVar(node) || (node.type === 'word' && (node.value === '0' || LENGTH.test(node.value)));

/** 字體清單：最後要是通用字體。 */
function checkFontFamily(value: string): string | null {
  const parts = value
    .split(',')
    .map((part) => part.trim())
    .filter(Boolean);
  if (!parts.length) return '字体清单是空的';
  if (parts.some((part) => !/^("[^"]{1,60}"|'[^']{1,60}'|[A-Za-z0-9 _-]{1,60})$/.test(part)))
    return '字体名称只能是引号里的名称或简单的名称';
  if (!GENERIC_FONTS.has(parts[parts.length - 1].toLowerCase()))
    return '字体清单最后要接通用字体（sans-serif、serif 或 monospace）';
  return null;
}

/** 照型別檢查設計變數的值；合格傳回 null，否則傳回原因。`assets` 是主題列出的圖檔。 */
export function checkValue(
  type: string,
  value: string,
  assets: Set<string>,
  name = '',
): string | null {
  const text = value.trim();
  if (!text) return '值是空的';
  if (text.length > 400) return '值太长';
  if (FORBIDDEN.test(text)) return '值里有不允许的字符（@ { } ; \\ < > ! 或注释）';
  const urls: string[] = [];
  valueParser(text).walk((node) => {
    if (node.type === 'function' && node.value.toLowerCase() === 'url')
      urls.push(
        valueParser
          .stringify(node.nodes)
          .trim()
          .replace(/^['"]|['"]$/g, ''),
      );
  });
  if (urls.length) {
    if (type !== 'paint') return '只有 paint 类型的变量能用 url()';
    for (const url of urls) {
      const path = url.replace(/^\.\//, '');
      if (!assets.has(path)) return `url() 只能指向 assets 里列出的图档：${url}`;
    }
  }
  const nodes = meaningful(valueParser(text).nodes);
  const single = nodes.length === 1 ? nodes[0] : null;
  switch (type) {
    case 'color':
      return single && isColorNode(single) ? null : '要是一个颜色';
    case 'paint': {
      if (text === 'none') return null;
      // 最多 4 層，用逗號分開；只有最後一層能是顏色（跟 background 一樣）。
      const layers: Nodes[] = [[]];
      for (const node of nodes)
        if (node.type === 'div' && node.value === ',') layers.push([]);
        else layers[layers.length - 1].push(node);
      if (layers.length > 4) return '最多 4 层';
      for (const [index, layer] of layers.entries()) {
        const [only, ...extra] = layer;
        const image =
          only?.type === 'function' &&
          (GRADIENTS.has(only.value.toLowerCase()) || only.value.toLowerCase() === 'url');
        const color = only && isColorNode(only) && index === layers.length - 1;
        if (extra.length || !(image || color))
          return '要是颜色、渐层或主题自己的图档（最多 4 层，颜色只能放最后一层）';
      }
      return null;
    }
    case 'shadow': {
      if (text === 'none') return null;
      const layers = text.split(/,(?![^(]*\))/);
      if (layers.length > 4) return '阴影最多 4 层';
      for (const layer of layers) {
        const parts = meaningful(valueParser(layer).nodes);
        if (
          !parts.length ||
          parts.some(
            (node) =>
              !(
                isLength(node) ||
                isColorNode(node) ||
                (node.type === 'word' && node.value === 'inset')
              ),
          )
        )
          return '阴影只能有长度、颜色与 inset';
      }
      return null;
    }
    case 'length': {
      if (!single || !isLength(single)) return '要是 0，或带 px、rem、em 的数字';
      const limit = LENGTH_LIMITS[name];
      const match = /^(-?[\d.]+)(px|rem|em)?$/.exec(text);
      if (!limit || !match) return null;
      const px = Number(match[1]) * (match[2] && match[2] !== 'px' ? 16 : 1);
      return px < limit[0] || px > limit[1] ? `要在 ${limit[0]}px 到 ${limit[1]}px 之间` : null;
    }
    case 'font-family':
      return checkFontFamily(text);
    case 'font-weight':
      return /^[1-9]00$/.test(text) || (single && isVar(single)) ? null : '要是 100 到 900';
    case 'text-transform':
      return ['none', 'uppercase', 'lowercase', 'capitalize'].includes(text)
        ? null
        : '只能是 none、uppercase、lowercase、capitalize';
    case 'duration': {
      const match = /^(\d+\.?\d*)(ms|s)$/.exec(text);
      if (!match) return single && isVar(single) ? null : '要是带 ms 或 s 的时间';
      const ms = Number(match[1]) * (match[2] === 's' ? 1000 : 1);
      const limit = DURATION_LIMITS[name];
      return limit && ms > limit ? `不能超过 ${limit}ms（T-15）` : null;
    }
    case 'easing':
      return /^(ease|linear|ease-in|ease-out|ease-in-out)$/.test(text) ||
        /^cubic-bezier\(\s*-?[\d.]+\s*,\s*-?[\d.]+\s*,\s*-?[\d.]+\s*,\s*-?[\d.]+\s*\)$/.test(text)
        ? null
        : '要是 ease 一类的关键字或 cubic-bezier()';
    case 'backdrop': {
      if (text === 'none') return null;
      for (const node of nodes) {
        if (
          node.type !== 'function' ||
          !['blur', 'saturate', 'brightness', 'contrast'].includes(node.value.toLowerCase())
        )
          return '只能是 blur()、saturate()、brightness()、contrast() 的组合';
        if (node.value.toLowerCase() === 'blur') {
          const px = Number(
            /^(\d+\.?\d*)px$/.exec(valueParser.stringify(node.nodes).trim())?.[1] ?? NaN,
          );
          if (!(px <= 40)) return 'blur 不能超过 40px';
        }
      }
      return null;
    }
    default:
      return null;
  }
}

// ---------- 顏色（對比度、色相） ----------

type Rgb = [number, number, number];

const clamp = (value: number) => Math.min(1, Math.max(0, value));
const toLinear = (channel: number) =>
  channel <= 0.04045 ? channel / 12.92 : ((channel + 0.055) / 1.055) ** 2.4;
const fromLinear = (channel: number) =>
  channel <= 0.0031308 ? channel * 12.92 : 1.055 * channel ** (1 / 2.4) - 0.055;

/** 具體的顏色換成 sRGB（0–1）；var()、color-mix 這類算不出來的傳回 null。不管透明度。 */
export function parseColor(value: string): Rgb | null {
  return parseRgba(value)?.rgb ?? null;
}

/**
 * 具體的顏色換成 sRGB 與透明度（0–1）。`color-mix(in …, <顏色> N%, transparent)` 當成
 * 那個顏色的 N% 透明度；其他 var()、color-mix 這類算不出來的傳回 null。
 */
export function parseRgba(value: string): { rgb: Rgb; alpha: number } | null {
  const text = value.trim().toLowerCase();
  const mix = /^color-mix\(\s*in\s+[a-z-]+\s*,\s*(.+?)\s+(\d+\.?\d*)%\s*,\s*transparent\s*\)$/.exec(
    text,
  );
  if (mix) {
    const inner = parseRgba(mix[1]);
    return inner ? { rgb: inner.rgb, alpha: inner.alpha * clamp(Number(mix[2]) / 100) } : null;
  }
  const hex = /^#([0-9a-f]{3,4}|[0-9a-f]{6}|[0-9a-f]{8})$/.exec(text);
  if (hex) {
    let digits = hex[1];
    if (digits.length <= 4) digits = [...digits].map((d) => d + d).join('');
    const rgb = [0, 2, 4].map((at) => parseInt(digits.slice(at, at + 2), 16) / 255) as Rgb;
    return { rgb, alpha: digits.length === 8 ? parseInt(digits.slice(6), 16) / 255 : 1 };
  }
  if (text === 'white') return { rgb: [1, 1, 1], alpha: 1 };
  if (text === 'black') return { rgb: [0, 0, 0], alpha: 1 };
  const call = /^(rgba?|hsla?|oklch)\(([^()]*)\)$/.exec(text);
  if (!call) return null;
  const args = call[2].split(/[\s,/]+/).filter(Boolean);
  const number = (arg: string, scale = 1) =>
    arg.endsWith('%') ? (Number(arg.slice(0, -1)) / 100) * scale : Number(arg);
  const alpha = args[3] === undefined ? 1 : clamp(number(args[3]));
  if (Number.isNaN(alpha)) return null;
  const rgb = channels(call[1], args, number);
  return rgb ? { rgb, alpha } : null;
}

function channels(
  kind: string,
  args: string[],
  number: (arg: string, scale?: number) => number,
): Rgb | null {
  if (kind.startsWith('rgb')) {
    const rgb = args
      .slice(0, 3)
      .map((arg) => (arg.endsWith('%') ? number(arg) : Number(arg) / 255));
    return rgb.some(Number.isNaN) ? null : (rgb.map(clamp) as Rgb);
  }
  if (kind.startsWith('hsl')) {
    const h = Number(args[0].replace(/deg$/, ''));
    const s = number(args[1]);
    const l = number(args[2]);
    if ([h, s, l].some(Number.isNaN)) return null;
    const k = (n: number) => (n + h / 30) % 12;
    const a = s * Math.min(l, 1 - l);
    const f = (n: number) => l - a * Math.max(-1, Math.min(k(n) - 3, 9 - k(n), 1));
    return [f(0), f(8), f(4)].map(clamp) as Rgb;
  }
  // oklch(L C H)：L 是 0–1 或百分比。
  const lightness = number(args[0]);
  const chroma = Number(args[1]);
  const hue = (Number(args[2]?.replace(/deg$/, '')) * Math.PI) / 180;
  if ([lightness, chroma, hue].some(Number.isNaN)) return null;
  const a = chroma * Math.cos(hue);
  const b = chroma * Math.sin(hue);
  const l = (lightness + 0.3963377774 * a + 0.2158037573 * b) ** 3;
  const m = (lightness - 0.1055613458 * a - 0.0638541728 * b) ** 3;
  const s = (lightness - 0.0894841775 * a - 1.291485548 * b) ** 3;
  const linear = [
    4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
    -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
    -0.0041960863 * l - 0.7034186147 * m + 1.707614701 * s,
  ];
  return linear.map((channel) => clamp(fromLinear(clamp(channel)))) as Rgb;
}

const luminance = ([r, g, b]: Rgb) =>
  0.2126 * toLinear(r) + 0.7152 * toLinear(g) + 0.0722 * toLinear(b);

export function contrast(a: Rgb, b: Rgb): number {
  const [light, dark] = [luminance(a), luminance(b)].sort((x, y) => y - x);
  return (light + 0.05) / (dark + 0.05);
}

/** sRGB 的 HSL 色相（0–360）；灰色傳回 null。 */
export function hue([r, g, b]: Rgb): number | null {
  const max = Math.max(r, g, b);
  const min = Math.min(r, g, b);
  if (max - min < 0.05) return null;
  const d = max - min;
  const h = max === r ? ((g - b) / d) % 6 : max === g ? (b - r) / d + 2 : (r - g) / d + 4;
  return (h * 60 + 360) % 360;
}

const CONTRAST_PAIRS: [string, string, number][] = [
  ['--fg', '--bg', 4.5],
  ['--fg', '--surface', 4.5],
  ['--fg-2', '--bg', 4.5],
  ['--brand-fg', '--brand-fill', 4.5],
  ['--primary-fg', '--primary', 4.5],
  ['--bubble-fg', '--bubble', 4.5],
  ['--code-fg', '--code-bg', 4.5],
  ['--muted-fg', '--bg', 3],
  ['--link', '--bg', 4.5],
  ['--fg', '--inline-code-bg', 4.5],
  ['--greeting-fg', '--bg', 3],
  ['--term-fg', '--term-bg', 4.5],
  ...[
    'keyword',
    'string',
    'number',
    'comment',
    'function',
    'type',
    'attr',
    'meta',
    'add',
    'del',
  ].map((scope) => [`--hl-${scope}`, '--code-bg', 3] as [string, string, number]),
];

const HUES: Record<string, [number, number][]> = {
  '--destructive': [
    [0, 40],
    [330, 360],
  ],
  '--destructive-fill': [
    [0, 40],
    [330, 360],
  ],
  '--success': [[90, 175]],
  '--warning': [[20, 75]],
};

// ---------- 樣式 ----------

const ALLOWED_PROPERTIES = new Set([
  'color',
  'background',
  'background-color',
  'background-image',
  'border-radius',
  'border-top-left-radius',
  'border-top-right-radius',
  'border-bottom-left-radius',
  'border-bottom-right-radius',
  'box-shadow',
  'outline',
  'outline-color',
  'outline-style',
  'outline-width',
  'outline-offset',
  'font-family',
  'font-weight',
  'font-style',
  'letter-spacing',
  'text-transform',
  'text-decoration',
  'text-decoration-color',
  'text-decoration-line',
  'text-decoration-style',
  'text-decoration-thickness',
  'text-underline-offset',
  'font-variant-numeric',
  'accent-color',
  'caret-color',
  'backdrop-filter',
  '-webkit-backdrop-filter',
  'opacity',
  'transition',
  'transform',
]);
const BORDER =
  /^border(-(top|right|bottom|left|block|inline)(-(start|end))?)?(-(color|style|width))?$/;
const ALLOWED_MEDIA = /^[\s()a-z0-9:.,-]*$/i;
const MEDIA_FEATURES = new Set([
  'prefers-color-scheme',
  'prefers-reduced-motion',
  'hover',
  'pointer',
  'min-width',
  'max-width',
]);
const MEDIA_WORDS = new Set(['and', 'not', 'only', 'screen', 'all', 'or']);
const ALLOWED_PSEUDO = new Set([':hover', ':focus-visible', ':active', ':disabled']);
const ALLOWED_ELEMENTS = new Set(['::placeholder', '::selection']);
const RULE_LIMIT = 400;
const CSS_LIMIT = 64 * 1024;

interface CssContext {
  id: string;
  /** 主題有哪幾套深淺：分深淺的規則（[data-scheme]、prefers-color-scheme）照它檢查。 */
  schemes?: Scheme[];
  assets: Set<string>;
  tokens: Map<string, TokenSpec>;
  fileUrl?: (relative: string) => string;
  report: (rule: string, message: string, level?: Level) => void;
}

/** 選擇器檢查並改寫成核心實際的選擇器；不合規則傳回 null。`interactive`：主體有 :hover 這類狀態。 */
function rewriteSelector(
  selector: string,
  context: CssContext,
): { text: string; interactive: boolean } | null {
  let failure: string | null = null;
  let interactive = false;
  let rewritten = '';
  const fail = (message: string) => {
    failure ??= message;
  };
  const transform = (selectors: selectorParser.Root) => {
    if (selectors.nodes.length !== 1) return fail('一次只改写一个选择器');
    const nodes = selectors.nodes[0].nodes;
    // 照組合子切成一段一段的複合選擇器。
    const compounds: selectorParser.Node[][] = [[]];
    const combinators: string[] = [];
    for (const node of nodes) {
      if (node.type === 'combinator') {
        const value = node.value.trim() || ' ';
        if (value !== ' ' && value !== '>')
          return fail(`只能用后代（空白）与子元素（>）组合，不能用「${value}」`);
        combinators.push(value);
        compounds.push([]);
      } else compounds[compounds.length - 1].push(node);
    }
    const [head, ...rest] = compounds;
    // 開頭：:root[data-theme="<id>"]，要分深淺時再接 [data-scheme="light|dark"]（這台裝置用的那一套）。
    const unquote = (value: string | undefined) => value?.replace(/^['"]|['"]$/g, '');
    const scheme =
      head.length === 3 &&
      head[2].type === 'attribute' &&
      head[2].attribute === 'data-scheme' &&
      head[2].operator === '='
        ? unquote(head[2].value)
        : null;
    const rootOk =
      (head.length === 2 || (head.length === 3 && (scheme === 'light' || scheme === 'dark'))) &&
      head[0].type === 'pseudo' &&
      head[0].value === ':root' &&
      head[1].type === 'attribute' &&
      head[1].attribute === 'data-theme' &&
      head[1].operator === '=' &&
      unquote(head[1].value) === context.id;
    if (!rootOk)
      return fail(
        `选择器要以 :root[data-theme="${context.id}"] 开头，分深浅时再接 [data-scheme="light"] 或 [data-scheme="dark"]（T-20）`,
      );
    if (scheme && context.schemes && !context.schemes.includes(scheme as Scheme))
      context.report(
        'T-20',
        `这个主题没有 ${scheme} 这一套，这条规则用不到：${selector}`,
        'warning',
      );
    if (!rest.length) return fail('选择器要选到挂勾（T-21）');
    let insideMarkdown = false;
    let insideBubble = false;
    const output: string[] = [];
    // 偽元素（::selection 這類）只能放在最後一段的最後；受保護畫面的排除要接在它前面才有效。
    let element = '';
    for (const [index, compound] of rest.entries()) {
      let part: string | null = null;
      let state: string | null = null;
      let variant: string | null = null;
      let tag: string | null = null;
      const classes: string[] = [];
      const negations: selectorParser.Pseudo[] = [];
      for (const node of compound) {
        if (element) return fail(`${element} 要放在选择器的最后`);
        if (node.type === 'attribute') {
          const value = node.value?.replace(/^['"]|['"]$/g, '') ?? '';
          if (node.attribute === 'data-part' && node.operator === '=') {
            if (part) return fail('一段选择器只能有一个挂勾');
            if (!Object.hasOwn(PARTS, value)) return fail(`没有这个挂勾：${value}（T-21）`);
            part = value;
          } else if (
            node.attribute === 'data-state' &&
            (node.operator === '~=' || node.operator === '=')
          ) {
            if (state) return fail('一段选择器只能有一个状态');
            state = value;
          } else if (node.attribute === 'data-variant' && node.operator === '=') {
            if (variant) return fail('一段选择器只能有一个变化');
            variant = value;
          } else return fail(`不能用这个属性选择器：${String(node)}（T-21）`);
        } else if (node.type === 'pseudo') {
          const name = node.value.toLowerCase();
          if (ALLOWED_ELEMENTS.has(name)) {
            if (index !== rest.length - 1) return fail(`${name} 要放在选择器的最后`);
            element = name;
          } else if (name === ':not') negations.push(node);
          else if (ALLOWED_PSEUDO.has(name)) {
            if (name !== ':disabled') interactive = true;
            classes.push(name);
          } else return fail(`不能用 ${name}（T-21）`);
        } else if (node.type === 'tag') {
          const name = node.value.toLowerCase();
          if (!(insideMarkdown && MARKDOWN_TAGS.has(name)) && !(insideBubble && name === 'a'))
            return fail(
              `只有在 [data-part="markdown"] 里面能选正文的标签、[data-part="bubble-user"] 里面能选 a：${node.value}（T-21）`,
            );
          tag = name;
        } else
          return fail(`不能用 ${String(node).trim() || node.type}（class、id、* 都不行，T-21）`);
      }
      if (tag && (part || state || variant)) return fail('标签不能跟挂勾写在同一段');
      if (!tag && !part) return fail('每一段都要选一个挂勾（[data-part="…"]）（T-21）');
      const spec = part ? PARTS[part] : null;
      const apply = (
        base: string,
        extra: string | undefined,
        kind: string,
        name: string | null,
      ) => {
        if (!name) return base;
        if (!extra) {
          fail(`挂勾 ${part} 没有${kind}「${name}」`);
          return base;
        }
        return extra.startsWith('&')
          ? base
              .split(',')
              .map((piece) => piece.trim() + extra.slice(1))
              .join(', ')
          : extra;
      };
      const select = (stateName: string | null, variantName: string | null) => {
        let base = apply(spec!.selector, spec!.states?.[stateName ?? ''], '状态', stateName);
        base = apply(base, spec!.variants?.[variantName ?? ''], '变化', variantName);
        return base;
      };
      // :not() 裡只能寫狀態：:hover 這類，或這個挂勾的 data-state、data-variant。
      for (const negation of negations) {
        const options: string[] = [];
        for (const option of negation.nodes) {
          let notState: string | null = null;
          let notVariant: string | null = null;
          const pseudo: string[] = [];
          for (const inner of option.nodes) {
            const value =
              inner.type === 'attribute' ? (inner.value?.replace(/^['"]|['"]$/g, '') ?? '') : '';
            if (inner.type === 'pseudo' && ALLOWED_PSEUDO.has(inner.value.toLowerCase()))
              pseudo.push(inner.value.toLowerCase());
            else if (
              spec &&
              inner.type === 'attribute' &&
              inner.attribute === 'data-state' &&
              (inner.operator === '~=' || inner.operator === '=') &&
              !notState
            )
              notState = value;
            else if (
              spec &&
              inner.type === 'attribute' &&
              inner.attribute === 'data-variant' &&
              inner.operator === '=' &&
              !notVariant
            )
              notVariant = value;
            else
              return fail(
                `:not() 里只能写 :hover、:active、:focus-visible、:disabled 与这个挂勾的状态、变化：${String(negation)}（T-21）`,
              );
          }
          if (!pseudo.length && !notState && !notVariant)
            return fail(`:not() 不能是空的：${String(negation)}（T-21）`);
          const states = notState || notVariant ? `:is(${select(notState, notVariant)})` : '';
          options.push(states + pseudo.join(''));
        }
        classes.push(`:not(${options.join(', ')})`);
      }
      const last = index === rest.length - 1;
      const guard = last ? PROTECTED : '';
      if (tag) {
        output.push(tag + classes.join('') + guard + element);
        continue;
      }
      if (part === 'markdown') insideMarkdown = true;
      if (part === 'bubble-user') insideBubble = true;
      output.push(`:is(${select(state, variant)})${classes.join('')}${guard}${element}`);
    }
    let text = `:root[data-theme="${context.id}"]${scheme ? `[data-scheme="${scheme}"]` : ''}`;
    output.forEach((piece, index) => {
      text += `${combinators[index] === '>' ? ' > ' : ' '}${piece}`;
    });
    rewritten = text;
  };
  try {
    selectorParser(transform).processSync(selector);
  } catch (error) {
    fail(`选择器读不懂：${(error as Error).message}`);
  }
  if (failure) {
    context.report('T-21', `${failure}：${selector}`);
    return null;
  }
  return { text: rewritten, interactive };
}

/** 一條宣告合不合規則（T-22、T-23、T-25）；合格時傳回要輸出的值（url 已改寫）。 */
function checkDeclaration(
  declaration: Declaration,
  interactive: boolean,
  context: CssContext,
): string | null {
  const property = declaration.prop.toLowerCase();
  const value = declaration.value;
  const where = `${property}: ${value}`;
  if (declaration.important) {
    context.report('T-23', `不能用 !important：${where}`);
    return null;
  }
  if (property.startsWith('--')) {
    const spec = context.tokens.get(property);
    if (!spec || spec.themeable === false) {
      context.report('T-10', `不能设定这个变量：${property}`);
      return null;
    }
    // 終端的配色只能寫在 theme.json：那一段這台裝置可以在主題頁整段關掉（「终端配色」）。
    if (property.startsWith('--term-')) {
      context.report('T-10', `终端的配色只能写在 theme.json 的 variants 里：${property}`);
      return null;
    }
    const problem = checkValue(spec.type, value, context.assets, property);
    if (problem) {
      context.report('T-11', `${property}：${problem}`);
      return null;
    }
    return rewriteUrls(value, context);
  }
  if (!ALLOWED_PROPERTIES.has(property) && !BORDER.test(property)) {
    context.report('T-23', `不能用这个属性：${property}`);
    return null;
  }
  if (FORBIDDEN.test(value.replace(/!important$/i, ''))) {
    context.report('T-11', `值里有不允许的字符：${where}`);
    return null;
  }
  let urlProblem: string | null = null;
  valueParser(value).walk((node) => {
    if (node.type !== 'function' || node.value.toLowerCase() !== 'url') return;
    const target = valueParser
      .stringify(node.nodes)
      .trim()
      .replace(/^['"]|['"]$/g, '')
      .replace(/^\.\//, '');
    if (!context.assets.has(target)) urlProblem = `url() 只能指向 assets 里列出的图档：${target}`;
  });
  if (urlProblem) {
    context.report('T-25', urlProblem);
    return null;
  }
  if (property === 'opacity' && !(Number(value) >= 0.6)) {
    context.report('T-22', `opacity 不能低于 0.6：${where}`);
    return null;
  }
  if (property === 'font-family') {
    const problem = checkFontFamily(value);
    if (problem) {
      context.report('T-22', `${problem}：${where}`);
      return null;
    }
  }
  if (property === 'backdrop-filter' || property === '-webkit-backdrop-filter') {
    const problem = checkValue('backdrop', value, context.assets);
    if (problem) {
      context.report('T-22', `${problem}：${where}`);
      return null;
    }
  }
  if (property === 'transition') {
    for (const item of value.split(/,(?![^(]*\))/)) {
      const words = meaningful(valueParser(item).nodes).map((node) => valueParser.stringify(node));
      const target = words.find(
        (word) =>
          /^[a-z-]+$/.test(word) &&
          !/^(ease|linear|ease-in|ease-out|ease-in-out|step-start|step-end)$/.test(word),
      );
      if (target && target !== 'all' && !ALLOWED_PROPERTIES.has(target) && !BORDER.test(target)) {
        context.report('T-22', `transition 只能是允许的外观属性：${where}`);
        return null;
      }
      for (const word of words) {
        const time = /^(\d+\.?\d*)(ms|s)$/.exec(word);
        if (time && Number(time[1]) * (time[2] === 's' ? 1000 : 1) > 400) {
          context.report('T-22', `transition 的时间不能超过 400ms：${where}`);
          return null;
        }
      }
    }
  }
  if (property === 'transform' && value.trim().toLowerCase() !== 'none') {
    if (!interactive) {
      context.report('T-22', `transform 只能放在 :hover、:active、:focus-visible 里：${where}`);
      return null;
    }
    for (const node of meaningful(valueParser(value).nodes)) {
      const name = node.type === 'function' ? node.value.toLowerCase() : '';
      const args =
        node.type === 'function'
          ? node.nodes.filter((child) => child.type === 'word').map((child) => child.value)
          : [];
      const ok =
        (/^translate(x|y)?$/.test(name) &&
          args.every((arg) => /^(-?\d*\.?\d+px|0)$/.test(arg) && Math.abs(parseFloat(arg)) <= 4)) ||
        (/^scale(x|y)?$/.test(name) &&
          args.every((arg) => Number(arg) >= 0.95 && Number(arg) <= 1.05));
      if (!ok) {
        context.report(
          'T-22',
          `transform 只能是 ±4px 以内的 translate 与 0.95–1.05 的 scale：${where}`,
        );
        return null;
      }
    }
  }
  return rewriteUrls(value, context);
}

function rewriteUrls(value: string, context: CssContext): string {
  if (!context.fileUrl || !/url\(/i.test(value)) return value;
  const parsed = valueParser(value);
  parsed.walk((node) => {
    if (node.type !== 'function' || node.value.toLowerCase() !== 'url') return;
    const target = valueParser
      .stringify(node.nodes)
      .trim()
      .replace(/^['"]|['"]$/g, '')
      .replace(/^\.\//, '');
    node.nodes = [
      { type: 'string', value: context.fileUrl!(target), quote: '"' } as valueParser.StringNode,
    ];
  });
  return valueParser.stringify(parsed.nodes);
}

/** 過濾樣式檔：只留合規則的規則與宣告，掛勾改寫成核心的選擇器。 */
function sanitizeCss(css: string, context: CssContext): string {
  if (css.length > CSS_LIMIT) {
    context.report('T-04', `样式档超过 ${CSS_LIMIT / 1024} KB`);
    return '';
  }
  let root: Root;
  try {
    root = postcss.parse(css);
  } catch (error) {
    context.report('T-21', `样式档读不懂：${(error as Error).message}`);
    return '';
  }
  let rules = 0;
  const visit = (nodes: ChildNode[], insideAtRule: boolean): string[] => {
    const out: string[] = [];
    for (const node of nodes) {
      if (node.type === 'comment') continue;
      if (node.type === 'atrule') {
        const at = node as AtRule;
        const name = at.name.toLowerCase();
        if ((name === 'media' || name === 'supports') && !insideAtRule) {
          const params = at.params;
          const ok =
            name === 'media'
              ? ALLOWED_MEDIA.test(params) &&
                [...params.matchAll(/\(\s*([a-z-]+)/gi)].every((match) =>
                  MEDIA_FEATURES.has(match[1].toLowerCase()),
                ) &&
                params
                  .replace(/\([^)]*\)/g, ' ')
                  .split(/[\s,]+/)
                  .filter(Boolean)
                  .every((word) => MEDIA_WORDS.has(word.toLowerCase()))
              : !FORBIDDEN.test(params) && !/url\(/i.test(params);
          if (!ok) {
            context.report('T-24', `@${name} 的条件不允许：${params}`);
            continue;
          }
          if (
            name === 'media' &&
            /prefers-color-scheme/i.test(params) &&
            (context.schemes?.length ?? 0) > 1
          )
            context.report(
              'T-24',
              `两套都有的主题由这台设备选用哪一套，不一定跟系统一样；分深浅请用 :root[data-theme="${context.id}"][data-scheme="…"]：@media ${params}`,
              'warning',
            );
          const inner = visit(at.nodes ?? [], true);
          if (inner.length) out.push(`@${name} ${params} {\n${inner.join('\n')}\n}`);
          continue;
        }
        context.report('T-24', `不能用 @${name}`);
        continue;
      }
      if (node.type !== 'rule') continue;
      const rule = node as Rule;
      rules += 1;
      if (rules > RULE_LIMIT) {
        if (rules === RULE_LIMIT + 1) context.report('T-04', `样式最多 ${RULE_LIMIT} 条规则`);
        continue;
      }
      if (rule.nodes.some((child) => child.type === 'rule' || child.type === 'atrule')) {
        context.report('T-21', `不能用嵌套的写法：${rule.selector}`);
        continue;
      }
      const selectors = rule.selectors
        .map((selector) => rewriteSelector(selector, context))
        .filter((selector): selector is { text: string; interactive: boolean } => !!selector);
      if (!selectors.length) continue;
      const interactive = selectors.every((selector) => selector.interactive);
      const declarations = rule.nodes
        .filter((child): child is Declaration => child.type === 'decl')
        .map((declaration) => {
          const value = checkDeclaration(declaration, interactive, context);
          return value === null ? null : `  ${declaration.prop}: ${value};`;
        })
        .filter((line): line is string => line !== null);
      if (declarations.length)
        out.push(
          `${selectors.map((selector) => selector.text).join(',\n')} {\n${declarations.join('\n')}\n}`,
        );
    }
    return out;
  };
  return visit(root.nodes, false).join('\n');
}

// ---------- 清單 ----------

const ID = /^[a-z0-9][a-z0-9-]{0,38}[a-z0-9]$/;
const SEMVER = /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/;
const HEX6 = /^#[0-9a-fA-F]{6}$/;
const MANIFEST_KEYS = new Set([
  '$schema',
  'id',
  'name',
  'version',
  'apiVersion',
  'author',
  'license',
  'summary',
  'description',
  'homepage',
  'source',
  'tags',
  'variants',
  'defaultVariant',
  'css',
  'fonts',
  'assets',
  'preview',
]);
const PREVIEW_KEYS = ['bg', 'surface', 'fg', 'muted', 'accent', 'bubble', 'border'];

const isObject = (value: unknown): value is Record<string, unknown> =>
  typeof value === 'object' && value !== null && !Array.isArray(value);

export function checkTheme(input: ThemeInput): ThemeOutput {
  const problems: Problem[] = [];
  const report = (rule: string, message: string, level: Level = 'error') =>
    problems.push({ rule, level, message });
  const manifest = isObject(input.manifest) ? input.manifest : {};
  const tokens = new Map(input.tokens.map((token) => [token.name, token]));
  const files = input.files ? new Set(input.files) : null;
  const text = (key: string) =>
    typeof manifest[key] === 'string' ? (manifest[key] as string) : '';

  // T-01、T-02：清單的欄位。
  let usable = true;
  const broken = (rule: string, message: string) => {
    usable = false;
    report(rule, message);
  };
  if (!isObject(input.manifest)) broken('T-02', 'theme.json 要是一个 JSON 对象');
  for (const key of Object.keys(manifest))
    if (!MANIFEST_KEYS.has(key)) report('T-02', `theme.json 有不认得的栏位：${key}`);
  const id = text('id');
  if (!ID.test(id) || ['light', 'dark', 'system', 'default'].includes(id))
    broken('T-01', 'id 要是 2–40 个小写英文、数字与连字号，而且不是 light、dark、system、default');
  else if (id !== input.id) broken('T-01', `id 要等于文件夹的名称 ${input.id}`);
  const name = text('name');
  if (!name || name.length > 40) broken('T-02', 'name 要是 1–40 个字');
  if (!SEMVER.test(text('version'))) broken('T-02', 'version 要是 MAJOR.MINOR.PATCH 的版本');
  if (manifest.apiVersion !== 1) broken('T-02', 'apiVersion 要是 1');
  if (!text('license') || text('license').length > 40)
    report('T-02', 'license 要写授权（SPDX 代号，例如 MIT）');
  for (const key of ['author', 'summary', 'description', 'homepage', 'source'])
    if (manifest[key] !== undefined && typeof manifest[key] !== 'string')
      report('T-02', `${key} 要是文字`);
  for (const key of ['homepage', 'source'])
    if (typeof manifest[key] === 'string' && !(manifest[key] as string).startsWith('https://'))
      report('T-02', `${key} 要是 https:// 开头的网址`);

  // 圖檔與字體。
  const assets = new Set<string>();
  if (manifest.assets !== undefined) {
    if (!Array.isArray(manifest.assets)) report('T-35', 'assets 要是阵列');
    else
      for (const asset of manifest.assets) {
        if (
          typeof asset !== 'string' ||
          !/^assets\/[a-z0-9][a-z0-9._-]*\.(png|webp|jpg|svg)$/.test(asset)
        )
          report('T-35', `assets 只能列 assets/ 里的 png、webp、jpg、svg：${String(asset)}`);
        else if (files && !files.has(asset)) report('T-35', `找不到 ${asset}`);
        else assets.add(asset);
      }
  }
  const fontFaces: string[] = [];
  const families = new Set<string>();
  if (manifest.fonts !== undefined) {
    if (!Array.isArray(manifest.fonts) || manifest.fonts.length > 8)
      report('T-30', 'fonts 要是最多 8 项的阵列');
    else
      for (const font of manifest.fonts) {
        if (!isObject(font)) {
          report('T-30', 'fonts 的每一项要是对象');
          continue;
        }
        const family = typeof font.family === 'string' ? font.family : '';
        const src = typeof font.src === 'string' ? font.src : '';
        const weight = typeof font.weight === 'string' ? font.weight : '400';
        const style = font.style === 'italic' ? 'italic' : 'normal';
        if (!/^[A-Za-z0-9][A-Za-z0-9 _-]{0,59}$/.test(family))
          report('T-30', `字体名称不合格：${family}`);
        else if (!/^fonts\/[A-Za-z0-9][A-Za-z0-9._-]*\.woff2$/.test(src))
          report('T-30', `字体只收 fonts/ 里的 woff2：${src}`);
        else if (!/^[1-9]00( [1-9]00)?$/.test(weight))
          report('T-30', `字体的 weight 不合格：${weight}`);
        else if (typeof font.license !== 'string' || !font.license)
          report('T-30', `字体要写授权：${family}`);
        else if (files && !files.has(src)) report('T-30', `找不到 ${src}`);
        else {
          families.add(family);
          const url = input.fileUrl ? input.fileUrl(src) : src;
          fontFaces.push(
            `@font-face {\n  font-family: "${family}";\n  src: url("${url}") format("woff2");\n  font-weight: ${weight};\n  font-style: ${style};\n  font-display: swap;\n}`,
          );
        }
      }
  }

  // T-03、T-10–T-16：變體與設計變數。
  const variants = isObject(manifest.variants) ? manifest.variants : null;
  const schemes: Scheme[] = [];
  if (!variants) broken('T-03', 'variants 要有 light 或 dark');
  else {
    for (const key of Object.keys(variants))
      if (key !== 'light' && key !== 'dark') report('T-03', `variants 只能有 light、dark：${key}`);
    for (const scheme of ['light', 'dark'] as const)
      if (isObject(variants[scheme])) schemes.push(scheme);
    if (!schemes.length) broken('T-03', 'variants 至少要有 light 或 dark');
  }
  // 兩套都有時，這台裝置還沒選過用哪一套（不跟系統）。
  const preferred = manifest.defaultVariant;
  if (preferred !== undefined) {
    if (preferred !== 'light' && preferred !== 'dark')
      report('T-03', 'defaultVariant 只能是 light 或 dark');
    else if (!schemes.includes(preferred))
      report('T-03', `defaultVariant 是 ${preferred}，可是 variants 里没有这一套`);
    else if (schemes.length < 2) report('T-03', '只有一套深浅时不用写 defaultVariant', 'warning');
  }
  const blocks: string[] = [];
  const preview: Record<string, string> = {};
  const terminal: Scheme[] = [];
  /** 一組設計變數裡合規的（T-10、T-11、T-12 的引用）；`where` 寫在報告裡，例如「light」「light 的 codex」。 */
  const acceptTokens = (
    where: string,
    given: Record<string, unknown>,
    terminalAllowed: boolean,
  ) => {
    const accepted: Record<string, string> = {};
    for (const [token, raw] of Object.entries(given)) {
      const spec = tokens.get(token);
      if (!spec) {
        report('T-10', `没有这个设计变数：${token}`);
        continue;
      }
      if (spec.themeable === false) {
        report('T-10', `${token} 属于核心，主题不能改`);
        continue;
      }
      if (!terminalAllowed && token.startsWith('--term-')) {
        report('T-10', `${where}：终端的配色不能跟着 CLI 换，写在 variants 的 tokens 里：${token}`);
        continue;
      }
      if (typeof raw !== 'string') {
        report('T-11', `${token} 的值要是文字`);
        continue;
      }
      const problem = checkValue(spec.type, raw, assets, token);
      if (problem) {
        report(problem.includes('T-15') ? 'T-15' : 'T-11', `${where} 的 ${token}：${problem}`);
        continue;
      }
      const missing = references(raw).find((name) => !tokens.has(name));
      if (missing) {
        report('T-12', `${where} 的 ${token} 引用了不存在的变数 ${missing}`);
        continue;
      }
      accepted[token] = raw.trim();
    }
    return accepted;
  };
  /** 官方在這一套深淺的寫法（深色沒另外寫的照浅色，跟 styles.css 的 `:root[data-scheme='dark']` 一樣只蓋掉幾個）。 */
  const officialOf = (scheme: Scheme) => {
    const values: Record<string, string> = {};
    for (const [name, spec] of tokens) {
      const value = scheme === 'dark' ? (spec.dark ?? spec.light) : spec.light;
      if (typeof value === 'string') values[name] = value;
    }
    return values;
  };
  /**
   * T-12：循環引用。照底下那一層（`base`：官方的寫法；harness 那一組是官方加上這一套深淺寫的）加上 `own` 一起找：
   * 主題寫的 `--brand: var(--link)` 會跟官方的 `--link: var(--brand)` 成圈，瀏覽器裡兩個都失效。只報、只拿掉 `own` 裡的
   * （照寫的順序，在圈裡的那一個）；拿掉之後那個變數照底下那一層，再找下一個圈。`under` 寫在報告裡（底下那一層是什麼）。
   */
  const dropCycles = (
    where: string,
    under: string,
    base: Record<string, string>,
    own: Record<string, string>,
  ) => {
    const merged: Record<string, string> = { ...base, ...own };
    /** 從 `start` 的引用出發走得回 `start` 時的那一圈（頭尾都是 `start`，取最短的）；不在圈裡是 null。 */
    const cycleOf = (start: string): string[] | null => {
      const parent = new Map<string, string>();
      const queue: string[] = [];
      const visit = (from: string) => {
        for (const next of references(merged[from] ?? ''))
          if (next in merged && !parent.has(next)) {
            parent.set(next, from);
            queue.push(next);
          }
      };
      visit(start);
      for (let index = 0; index < queue.length; index++) {
        const token = queue[index];
        if (token === start) {
          const path = [start];
          for (let at = parent.get(start)!; at !== start; at = parent.get(at)!) path.unshift(at);
          return [start, ...path];
        }
        visit(token);
      }
      return null;
    };
    for (const token of Object.keys(own)) {
      const cycle = cycleOf(token);
      if (!cycle) continue;
      const inherited = [...new Set(cycle.filter((name) => !(name in own)))];
      report(
        'T-12',
        `${where} 的设计变数互相引用成一个圈：${cycle.join(' → ')}${inherited.length ? `（${inherited.join('、')} 沿用${under}）` : ''}`,
      );
      delete own[token];
      if (token in base) merged[token] = base[token];
      else delete merged[token];
    }
  };
  /** T-13、T-14：對比度與語意顏色（照官方的值補上沒寫的，算得出來才算；只看 `touched` 有寫到的）。 */
  const checkColors = (
    where: string,
    scheme: Scheme,
    accepted: Record<string, string>,
    touched: Set<string>,
  ) => {
    const value = (token: string, depth = 0): string | null => {
      const raw =
        accepted[token] ??
        (scheme === 'dark' ? tokens.get(token)?.dark : tokens.get(token)?.light) ??
        null;
      if (!raw || depth > 8) return null;
      const only = /^var\(\s*(--[a-z0-9-]+)\s*\)$/.exec(raw.trim());
      return only ? value(only[1], depth + 1) : raw;
    };
    const rgba = (token: string) => {
      const raw = value(token);
      return raw ? parseRgba(raw) : null;
    };
    // 半透明的顏色疊在底下的顏色上（瀏覽器在 sRGB 裡混）；底色是半透明的，先疊在 --bg 上。
    const over = (top: { rgb: Rgb; alpha: number }, under: Rgb): Rgb =>
      top.rgb.map((channel, index) => channel * top.alpha + under[index] * (1 - top.alpha)) as Rgb;
    const page = rgba('--bg');
    const solid = (token: string, under: Rgb | null): Rgb | null => {
      const found = rgba(token);
      if (!found) return null;
      if (found.alpha >= 1) return found.rgb;
      return under ? over(found, under) : null;
    };
    for (const [foreground, background, minimum] of CONTRAST_PAIRS) {
      if (!touched.has(foreground) && !touched.has(background)) continue;
      if (foreground === '--greeting-fg' && '--greeting-paint' in accepted) {
        report('T-13', `${where} 的问候用了 --greeting-paint，要目测看不看得清楚`, 'warning');
        continue;
      }
      const base = page && page.alpha >= 1 ? page.rgb : null;
      const bg = background === '--bg' ? base : solid(background, base);
      const fg = bg ? solid(foreground, bg) : null;
      if (!fg || !bg) {
        report(
          'T-13',
          `${where} 的 ${foreground} 对 ${background} 算不出对比度，要目测`,
          'warning',
        );
        continue;
      }
      const ratio = contrast(fg, bg);
      if (ratio < minimum)
        report(
          'T-13',
          `${where} 的 ${foreground} 对 ${background} 只有 ${ratio.toFixed(2)}:1，至少要 ${minimum}:1`,
        );
    }
    for (const [token, ranges] of Object.entries(HUES)) {
      if (!touched.has(token)) continue;
      const raw = value(token);
      const rgb = raw ? parseColor(raw) : null;
      const angle = rgb ? hue(rgb) : null;
      if (angle === null) {
        report('T-14', `${where} 的 ${token} 算不出色相，要目测它还是原本的意思`, 'warning');
        continue;
      }
      if (!ranges.some(([from, to]) => angle >= from && angle <= to))
        report('T-14', `${where} 的 ${token} 色相 ${Math.round(angle)}° 不像原本的意思（S-25）`);
    }
    return value;
  };
  const declare = (entries: [string, string][]) =>
    entries
      .map(
        ([token, raw]) =>
          `  ${token}: ${rewriteUrls(raw, { id, assets, tokens, fileUrl: input.fileUrl, report })};`,
      )
      .join('\n');
  for (const scheme of schemes) {
    const variant = variants![scheme] as Record<string, unknown>;
    const given = isObject(variant.tokens) ? variant.tokens : {};
    if (!isObject(variant.tokens) || !Object.keys(given).length)
      report('T-03', `variants.${scheme}.tokens 要有设计变数`);
    for (const key of Object.keys(variant))
      if (key !== 'tokens' && key !== 'harness')
        report('T-03', `variants.${scheme} 只能有 tokens、harness：${key}`);
    const accepted = acceptTokens(scheme, given, true);
    dropCycles(scheme, '官方写法', officialOf(scheme), accepted);
    // 程式碼區塊沒寫自己的底色、邊框時跟著終端（官方的 --code-bg 是 var(--term-bg)）。終端的配色另外
    // 放一段、可以被這台裝置關掉（見下面），這裡把主題寫的值直接給程式碼區塊，開關不動到它。
    for (const [code, source] of [
      ['--code-bg', '--term-bg'],
      ['--code-border', '--term-border'],
    ])
      if (source in accepted && !(code in accepted)) accepted[code] = accepted[source];
    const value = checkColors(scheme, scheme, accepted, new Set(Object.keys(accepted)));
    const root = `:root[data-theme="${input.id}"][data-scheme="${scheme}"]`;
    const entries = Object.entries(accepted);
    const general = entries.filter(([token]) => !token.startsWith('--term-'));
    // 終端的配色（--term-*）：這台裝置在主題頁關掉「终端配色」時，核心在根元素寫 data-terminal="native"，
    // 這一段就不套，終端照舊是原生的深色（theme.ts、terminalPalette.ts）。
    const term = entries.filter(([token]) => token.startsWith('--term-'));
    if (general.length) blocks.push(`${root} {\n${declare(general)}\n}`);
    if (term.length) blocks.push(`${root}:not([data-terminal="native"]) {\n${declare(term)}\n}`);
    if (term.some(([token]) => token !== '--term-bg' && token !== '--term-border'))
      terminal.push(scheme);
    // 跟著 CLI 換的配色（harness）：每個有適配器的 CLI 一組，蓋過上面的。核心在根元素寫現在的 harness
    // （正在看的會話、新会话頁選的 CLI），會話欄的每一列、分頁與會話畫面也各自寫自己的（harness.ts），
    // 所以同一個畫面裡 Claude Code 的會話是一組顏色、Codex 的是另一組。
    if (variant.harness !== undefined) {
      if (!isObject(variant.harness)) report('T-03', `variants.${scheme}.harness 要是对象`);
      else
        for (const [kind, block] of Object.entries(variant.harness)) {
          const where = `${scheme} 的 ${kind}`;
          if (!input.harnesses.includes(kind)) {
            report(
              'T-03',
              `variants.${scheme}.harness 只能有 ${input.harnesses.join('、')}：${kind}`,
            );
            continue;
          }
          if (!isObject(block) || !isObject(block.tokens) || !Object.keys(block.tokens).length) {
            report('T-03', `variants.${scheme}.harness.${kind} 要有 tokens`);
            continue;
          }
          const own = acceptTokens(where, block.tokens, false);
          dropCycles(where, '整套设计变数或官方写法', { ...officialOf(scheme), ...accepted }, own);
          const merged = { ...accepted, ...own };
          checkColors(where, scheme, merged, new Set(Object.keys(own)));
          const pairs = Object.entries(own);
          if (pairs.length)
            blocks.push(
              `${root}[data-harness="${kind}"],\n${root} [data-harness="${kind}"] {\n${declare(pairs)}\n}`,
            );
        }
    }
    if (scheme === schemes[0]) {
      const pick = (token: string) => {
        const raw = value(token);
        const rgb = raw ? parseColor(raw) : null;
        return rgb
          ? `#${rgb
              .map((channel) =>
                Math.round(channel * 255)
                  .toString(16)
                  .padStart(2, '0'),
              )
              .join('')}`
          : null;
      };
      const derived: Record<string, string | null> = {
        bg: pick('--bg'),
        surface: pick('--surface'),
        fg: pick('--fg'),
        muted: pick('--muted-fg'),
        accent: pick('--brand'),
        bubble: pick('--bubble'),
        border: pick('--border'),
      };
      for (const [key, hex] of Object.entries(derived)) if (hex) preview[key] = hex;
    }
  }
  if (isObject(manifest.preview))
    for (const key of PREVIEW_KEYS) {
      const hex = manifest.preview[key];
      if (typeof hex === 'string' && HEX6.test(hex)) preview[key] = hex;
      else if (hex !== undefined) report('T-02', `preview.${key} 要是 #rrggbb`);
    }

  // T-20–T-25：第二層的樣式。
  let css = '';
  const cssName = manifest.css;
  if (cssName !== undefined) {
    if (typeof cssName !== 'string' || !/^[a-z0-9][a-z0-9._-]*\.css$/.test(cssName))
      report('T-02', 'css 要是这个文件夹里的 .css 文件名');
    else if (files && !files.has(cssName)) report('T-02', `找不到 ${cssName}`);
    else if (input.css)
      css = sanitizeCss(input.css, {
        id: input.id,
        schemes,
        assets,
        tokens,
        fileUrl: input.fileUrl,
        report,
      });
  }

  // T-04：說明與授權（只有檢查資料夾時才知道）。
  if (files) {
    if (!files.has('README.md')) report('T-04', '缺少 README.md');
    if (![...files].some((file) => /^LICENSE(\.md|\.txt)?$/.test(file)))
      report('T-04', '缺少 LICENSE');
  }

  return {
    ok: !problems.some((problem) => problem.level === 'error'),
    usable,
    problems,
    name,
    schemes,
    terminal,
    style: [...fontFaces, ...blocks, css].filter(Boolean).join('\n\n'),
    preview,
  };
}
