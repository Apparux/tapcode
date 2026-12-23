// 繁體轉換（語言轉換插件）的設定。以伺服器上的為準（plugin-data/lang-convert/settings.json，
// 手機與電腦共用，見 ../sync.ts）；這台裝置的 localStorage 存一份（鍵都以
// tap-code.zhtw. 開頭），打開頁面不必等網路。同一頁裡的每個輸入卡、設定面板，以及其他分頁
// （storage 事件）都即時跟著變。每個設定照 Tap-Code 的 Setting 介面（plugins/tap-plugin.d.ts），
// 設定頁的草稿（tap.ui.useDraftSetting）直接用。
// 前四項照搬 codeg fork 的 src/lib/fork/zh-tw/settings.ts：
//
// - 寫法：日常（台、優化、打開，預設）或正式（臺、最佳化、開啟）
// - 同步預覽：草稿有簡體時，在輸入框下方顯示轉換後的樣子（新安裝預設關閉，既有未存過設定時維持開啟）
// - 個人詞庫：簡體原文 → 寫法，優先於其他所有規則
// - 點選紀錄：同一個詞選了別的寫法幾次，用來提議加進個人詞庫
//
// Tap-Code 另外加上「发送前自动转为繁体」的預設值：Claude Code、Codex 各一個，
// 預設都關。它只是每個會話一開始的值；在輸入卡裡切換只影響那個會話，不會改這裡
// （見 convertOnSend）。shell 會話一律不轉換，也沒有開關。
//
// 這個模組跟著插件的入口一起載入（設定頁、輸入卡都用），所以只能放設定本身：不要從這裡
// import 引擎或字典（型別除外），那是獨立的 chunk，要用時才載入。
import { useSyncExternalStore } from 'react';
import type { Setting } from '../../../../tap-plugin';
import type { ZhTwStyle } from './engine';
import { DEFAULT_PAIR, isVariant, samePair, type Pair } from './variants';

export type { Setting };

const PREFIX = 'tap-code.zhtw.';

/** 同步插件設定只需要的部分：存起來的樣子、換成伺服器上的值。 */
export type SyncedSetting = Pick<Setting<unknown>, 'raw' | 'load'>;

// 這台裝置改了設定（不是從伺服器載入的）：插件設定的同步據此把設定送上伺服器。
const changeListeners = new Set<() => void>();
export function onLocalChange(listener: () => void): () => void {
  changeListeners.add(listener);
  return () => {
    changeListeners.delete(listener);
  };
}

function localSetting<T>(
  key: string,
  parse: (raw: string | null) => T,
  serialize: (value: T) => string | null,
): Setting<T> {
  const listeners = new Set<() => void>();
  const fallback = parse(null);
  let cached: { value: T } | null = null;

  const read = (): T => {
    try {
      return parse(localStorage.getItem(key));
    } catch {
      return fallback;
    }
  };
  const get = () => (cached ??= { value: read() }).value;
  const store = (value: T, raw: string | null) => {
    cached = { value };
    try {
      if (raw === null) localStorage.removeItem(key);
      else localStorage.setItem(key, raw);
    } catch {
      // 存不了（隱私模式等）就只在這次開啟期間有效
    }
    for (const listener of listeners) listener();
  };
  const set = (value: T) => {
    store(value, serialize(value));
    for (const listener of changeListeners) listener();
  };
  const load = (raw: string | null) => {
    if (raw === serialize(get())) return;
    store(parse(raw), raw);
  };
  const subscribe = (listener: () => void) => {
    listeners.add(listener);
    const onStorage = (event: StorageEvent) => {
      if (event.key !== key && event.key !== null) return;
      cached = null;
      listener();
    };
    window.addEventListener('storage', onStorage);
    return () => {
      listeners.delete(listener);
      window.removeEventListener('storage', onStorage);
    };
  };
  return {
    get,
    set,
    subscribe,
    encode: serialize,
    raw: () => serialize(get()),
    load,
    use: () => useSyncExternalStore(subscribe, get, () => fallback),
    reset: () => {
      cached = null;
    },
  };
}

/** 轉換方向：來源與目標各選一種寫法（預設簡體轉臺灣用語）。 */
export const pairSetting = localSetting<Pair>(
  `${PREFIX}pair`,
  (raw) => {
    try {
      const value = raw ? (JSON.parse(raw) as Partial<Record<keyof Pair, unknown>> | null) : null;
      return value && isVariant(value.from) && isVariant(value.to) && value.from !== value.to
        ? { from: value.from, to: value.to }
        : DEFAULT_PAIR;
    } catch {
      return DEFAULT_PAIR;
    }
  },
  (value) => (samePair(value, DEFAULT_PAIR) ? null : JSON.stringify(value)),
);

/** 兩種寫法與它們的例子（輸入卡的選項與設定面板共用） */
export const STYLE_OPTIONS: readonly { value: ZhTwStyle; label: string; hint: string }[] = [
  { value: 'everyday', label: '日常', hint: '台、優化、打開' },
  { value: 'formal', label: '正式', hint: '臺、最佳化、開啟' },
];

export const styleSetting = localSetting<ZhTwStyle>(
  `${PREFIX}style`,
  (raw) => (raw === 'formal' ? 'formal' : 'everyday'),
  (value) => (value === 'formal' ? 'formal' : null),
);

const LEGACY_KEYS = [
  'tap-code.zhtw.synced',
  `${PREFIX}pair`,
  `${PREFIX}style`,
  `${PREFIX}personal`,
  `${PREFIX}picks`,
  `${PREFIX}convertOnSend`,
];

function hasExistingLocalState(): boolean {
  try {
    return LEGACY_KEYS.some((key) => localStorage.getItem(key) !== null);
  } catch {
    return false;
  }
}

export function parsePreviewSetting(raw: string | null, hasExisting = false): boolean {
  if (raw === '1') return true;
  if (raw === '0') return false;
  return hasExisting;
}

export const previewSetting = localSetting<boolean>(
  `${PREFIX}preview`,
  (raw) => parsePreviewSetting(raw, hasExistingLocalState()),
  (value) => (value ? '1' : '0'),
);

/** 個人詞庫。同一個 Map 會一直沿用到內容改變（引擎依此判斷要不要重建）。 */
export const personalSetting = localSetting<ReadonlyMap<string, string>>(
  `${PREFIX}personal`,
  (raw) => {
    if (!raw) return new Map();
    try {
      const pairs = JSON.parse(raw) as unknown;
      if (!Array.isArray(pairs)) return new Map();
      return new Map(
        pairs.filter(
          (p): p is [string, string] =>
            Array.isArray(p) && typeof p[0] === 'string' && typeof p[1] === 'string' && p[0] !== '',
        ),
      );
    } catch {
      return new Map();
    }
  },
  (value) => (value.size ? JSON.stringify([...value]) : null),
);

export function addPersonalRule(source: string, text: string) {
  const next = new Map(personalSetting.get());
  next.set(source, text);
  personalSetting.set(next);
}

export function removePersonalRule(source: string) {
  const next = new Map(personalSetting.get());
  if (next.delete(source)) personalSetting.set(next);
}

type Picks = Readonly<Record<string, Readonly<Record<string, number>>>>;

const picksSetting = localSetting<Picks>(
  `${PREFIX}picks`,
  (raw) => {
    try {
      const value = raw ? (JSON.parse(raw) as unknown) : null;
      return value && typeof value === 'object' ? (value as Picks) : {};
    } catch {
      return {};
    }
  },
  (value) => (Object.keys(value).length ? JSON.stringify(value) : null),
);

/** 記下「原文選了某個非預設的寫法」，回傳這是第幾次。 */
export function recordPick(source: string, text: string): number {
  const picks = picksSetting.get();
  const count = (picks[source]?.[text] ?? 0) + 1;
  picksSetting.set({ ...picks, [source]: { ...picks[source], [text]: count } });
  return count;
}

/** 有「发送前自动转为繁体」的 CLI；shell 不在其中。 */
export type SendAgent = 'claude' | 'codex';
export type SendDefaults = Readonly<Record<SendAgent, boolean>>;

export function canConvertOnSend(agent: string): agent is SendAgent {
  return agent === 'claude' || agent === 'codex';
}

export const sendDefaultsSetting = localSetting<SendDefaults>(
  `${PREFIX}convertOnSend`,
  (raw) => {
    try {
      const value = raw ? (JSON.parse(raw) as Partial<Record<SendAgent, unknown>> | null) : null;
      return { claude: value?.claude === true, codex: value?.codex === true };
    } catch {
      return { claude: false, codex: false };
    }
  },
  (value) =>
    value.claude || value.codex
      ? JSON.stringify({ claude: value.claude, codex: value.codex })
      : null,
);

export function setSendDefault(agent: SendAgent, on: boolean) {
  sendDefaultsSetting.set({ ...sendDefaultsSetting.get(), [agent]: on });
}

/**
 * 各會話切換過的「发送前自动转为繁体」（會話 ID → 開或關），存在這個頁面的記憶體裡，不送上
 * 伺服器。同一個會話的輸入卡與送給 CLI 的小欄位（提問的「其他」、拒绝并说明）共用：在哪裡切換，
 * 其他的跟著變。頁面最多同時掛著幾個會話，較早的會被卸載，重新打開時才找得回來。
 */
const sessionOverrides = new Map<string, boolean>();
const overrideListeners = new Set<() => void>();
export const sessionOverride = {
  /** 沒切換過時是 null（照設定裡的預設）。 */
  get: (sessionId: string): boolean | null => sessionOverrides.get(sessionId) ?? null,
  set(sessionId: string, on: boolean) {
    sessionOverrides.set(sessionId, on);
    for (const listener of overrideListeners) listener();
  },
  subscribe(listener: () => void) {
    overrideListeners.add(listener);
    return () => {
      overrideListeners.delete(listener);
    };
  },
};

/**
 * 這個會話傳送前要不要自動轉成繁體。在輸入卡裡切換過（override 不是 null）就照會話
 * 自己的；沒切換過就跟著這種 CLI 的預設，所以在設定裡改預設，還沒切換過的會話也會
 * 跟著變。shell 等其他 CLI 一律不轉。
 */
export function convertOnSend(
  agent: string,
  defaults: SendDefaults,
  override: boolean | null,
): boolean {
  if (!canConvertOnSend(agent)) return false;
  return override ?? defaults[agent];
}

/**
 * 語言轉換插件存在伺服器上的設定（plugin-data/lang-convert/settings.json）：鍵是伺服器上的
 * 名稱，值是這台裝置 localStorage 裡存的樣子。手機與電腦共用同一份。
 */
export const zhtwSyncedSettings: Readonly<Record<string, SyncedSetting>> = {
  pair: pairSetting,
  style: styleSetting,
  preview: previewSetting,
  convertOnSend: sendDefaultsSetting,
  personal: personalSetting,
  picks: picksSetting,
};

/** 測試用 */
export function resetZhTwSettingsCache() {
  pairSetting.reset();
  styleSetting.reset();
  previewSetting.reset();
  personalSetting.reset();
  picksSetting.reset();
  sendDefaultsSetting.reset();
  sessionOverrides.clear();
}
