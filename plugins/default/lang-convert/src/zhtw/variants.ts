// 語言轉換外掛支援的寫法：簡體、繁體（臺灣用語、香港、OpenCC 標準）與日文新字體。
// 來源與目標在設定裡各選一種；簡體轉臺灣用語用自己的引擎（./engine：臺灣的說法、日常與
// 正式寫法、預覽裡點選換寫法、個人詞庫），其他方向用 OpenCC 的轉換（./variant-engine）。

export type VariantId = 'cn' | 'tw' | 'hk' | 't' | 'jp';

export interface Variant {
  id: VariantId;
  /** 設定裡的名稱 */
  label: string;
  /** 按鈕、提示裡的短名稱（「转为繁体」） */
  short: string;
  /** OpenCC 從這種寫法轉出時的地區代碼 */
  from: string;
  /** OpenCC 轉成這種寫法時的地區代碼 */
  to: string;
  /** 轉成這種寫法時半形標點換成全形（臺灣、香港與繁體的寫法） */
  fullwidth: boolean;
}

export const VARIANTS: readonly Variant[] = [
  { id: 'cn', label: '简体中文', short: '简体', from: 'cn', to: 'cn', fullwidth: false },
  {
    id: 'tw',
    label: '繁体中文（台湾用语）',
    short: '繁体',
    from: 'twp',
    to: 'twp',
    fullwidth: true,
  },
  { id: 'hk', label: '繁体中文（香港）', short: '港式繁体', from: 'hk', to: 'hk', fullwidth: true },
  {
    id: 't',
    label: '繁体中文（OpenCC 标准）',
    short: '标准繁体',
    from: 't',
    to: 't',
    fullwidth: true,
  },
  { id: 'jp', label: '日文新字体', short: '日文新字体', from: 'jp', to: 'jp', fullwidth: false },
];

export interface Pair {
  from: VariantId;
  to: VariantId;
}

export const DEFAULT_PAIR: Pair = { from: 'cn', to: 'tw' };

export function isVariant(value: unknown): value is VariantId {
  return VARIANTS.some((variant) => variant.id === value);
}

export function variant(id: VariantId): Variant {
  return VARIANTS.find((item) => item.id === id) ?? VARIANTS[0];
}

export function pairKey(pair: Pair): string {
  return `${pair.from}>${pair.to}`;
}

export function samePair(a: Pair, b: Pair): boolean {
  return a.from === b.from && a.to === b.to;
}

/** 簡體轉臺灣用語：用自己的引擎（寫法、預覽點選、個人詞庫都只在這個方向）。 */
export function isTaiwanPair(pair: Pair): boolean {
  return pair.from === 'cn' && pair.to === 'tw';
}

/** 「简体中文 → 繁体中文（台湾用语）」 */
export function pairLabel(pair: Pair): string {
  return `${variant(pair.from).label} → ${variant(pair.to).label}`;
}
