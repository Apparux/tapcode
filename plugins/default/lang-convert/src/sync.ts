// 語言轉換的設定跟伺服器同步（plugin-data/lang-convert/settings.json，透過 tap.settings）。
// 伺服器上的才算數，手機與電腦共用：其他裝置改了，宿主通知這裡重讀（onRemoteChange）；這台
// 裝置改了設定（不論在設定頁按了保存，還是在輸入卡切換、記住寫法），稍後整份送上去。送出去之前
// 不拿伺服器上的蓋掉。
import type { PluginSettings, TapPageApi } from '../../../tap-plugin';
import { onLocalChange, zhtwSyncedSettings } from './zhtw/settings';

/** 這台裝置的設定已經跟伺服器合併過（第一次同步時合併個人詞庫） */
const MERGED = 'tap-code.zhtw.synced';
const PUSH_DELAY = 400;

function localSettings(): PluginSettings {
  const settings: PluginSettings = {};
  for (const [key, setting] of Object.entries(zhtwSyncedSettings)) {
    const raw = setting.raw();
    if (raw !== null) settings[key] = raw;
  }
  return settings;
}

function merged(): boolean {
  try {
    return !!localStorage.getItem(MERGED);
  } catch {
    return true;
  }
}

function markMerged() {
  try {
    localStorage.setItem(MERGED, '1');
  } catch {
    // 存不了（隱私模式等）：下次打開再合併一次，結果一樣
  }
}

/** 兩份個人詞庫合併：同一個詞以 primary（伺服器上的）為準。 */
export function mergePersonal(primary: unknown, extra: string | null): string | null {
  const parse = (raw: unknown): [string, string][] => {
    if (typeof raw !== 'string' || !raw) return [];
    try {
      const pairs = JSON.parse(raw) as unknown;
      return Array.isArray(pairs)
        ? pairs.filter(
            (pair): pair is [string, string] =>
              Array.isArray(pair) && typeof pair[0] === 'string' && typeof pair[1] === 'string',
          )
        : [];
    } catch {
      return [];
    }
  };
  const merged = new Map(parse(extra));
  for (const [source, text] of parse(primary)) merged.set(source, text);
  return merged.size ? JSON.stringify([...merged]) : null;
}

/** 開始同步（插件啟用時）；傳回停止的函式。 */
export function startSync(server: TapPageApi['settings']): () => void {
  let stopped = false;
  let timer = 0;
  /** 這台裝置改了、還沒送上去 */
  let dirty = false;
  let pushing: Promise<void> | null = null;

  const push = async (): Promise<void> => {
    if (stopped || !dirty) return;
    if (pushing) {
      await pushing;
      return push();
    }
    dirty = false;
    pushing = server
      .save(localSettings())
      .catch(() => {
        // 沒送成功（離線、還沒登入等）：下次改設定或重讀時再送
        dirty = true;
      })
      .finally(() => {
        pushing = null;
      });
    await pushing;
  };

  const hydrate = async (settings: PluginSettings | null) => {
    if (settings === null) {
      // 伺服器上還沒有（剛升級）：這台裝置的設定就是大家的設定
      markMerged();
      const local = localSettings();
      if (Object.keys(local).length) await server.save(local);
      return;
    }
    let next = settings;
    if (!merged()) {
      // 這台裝置第一次跟伺服器同步：個人詞庫合併進去，其他設定照伺服器上的
      const personal = mergePersonal(settings.personal, zhtwSyncedSettings.personal.raw());
      markMerged();
      if (personal !== (settings.personal ?? null)) {
        next = { ...settings };
        if (personal === null) delete next.personal;
        else next.personal = personal;
        await server.save(next);
      }
    }
    if (stopped || dirty || pushing) return;
    // 新版後端在全新安裝初始化時已明確寫入 `{"preview": "0"}`；當伺服器設定不為 null 但未帶 `preview` 鍵
    // （包含舊版用戶端切回開啟時移除 `preview` 鍵留下的 `{}`），與 Flutter 內建版一致依舊語意視為開啟（`'1'`）。
    // 目前所有用戶端皆執行 Flutter Dart 版，JS 版保留一致的伺服器設定語意。
    for (const [key, setting] of Object.entries(zhtwSyncedSettings)) {
      const raw = next[key];
      if (key === 'preview' && typeof raw !== 'string') {
        setting.load('1');
      } else {
        setting.load(typeof raw === 'string' ? raw : null);
      }
    }
  };

  const refresh = async () => {
    if (stopped) return;
    // 這台裝置有還沒送上去的設定：先送，送完伺服器會再通知
    if (dirty || pushing) {
      void push();
      return;
    }
    try {
      const settings = await server.load();
      if (!stopped) await hydrate(settings);
    } catch {
      // 讀不到（離線、還沒登入）就沿用這台裝置上的
    }
  };

  const stopLocal = onLocalChange(() => {
    dirty = true;
    window.clearTimeout(timer);
    timer = window.setTimeout(() => void push(), PUSH_DELAY);
  });
  const stopRemote = server.onRemoteChange(() => void refresh());
  void refresh();
  return () => {
    stopped = true;
    window.clearTimeout(timer);
    stopLocal();
    stopRemote();
    // 剛改的還沒送上去（例如改完馬上停用插件）：最後送一次，不然下次啟用時會被伺服器上的蓋掉
    if (dirty) void server.save(localSettings()).catch(() => {});
  };
}
