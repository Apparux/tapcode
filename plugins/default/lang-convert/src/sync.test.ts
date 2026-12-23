import { afterEach, describe, expect, it, vi } from 'vitest';
import { mergePersonal, startSync } from './sync';
import { previewSetting, resetZhTwSettingsCache } from './zhtw/settings';

describe('設定同步', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
    resetZhTwSettingsCache();
  });

  it('第一次同步：兩台裝置的個人詞庫合併，同一個詞以伺服器上的為準', () => {
    const server = JSON.stringify([
      ['软件', '軟體'],
      ['视频', '影片'],
    ]);
    const local = JSON.stringify([
      ['视频', '視頻'],
      ['屏幕', '螢幕'],
    ]);
    expect(JSON.parse(mergePersonal(server, local)!)).toEqual([
      ['视频', '影片'],
      ['屏幕', '螢幕'],
      ['软件', '軟體'],
    ]);
    expect(mergePersonal(undefined, null)).toBeNull();
    expect(mergePersonal('壞掉的', local)).toBe(local);
  });

  it('伺服器載入：明確的 preview: 0 為關；非 null 無 preview 鍵（含空物件 {}）依舊語意為開', async () => {
    const store = new Map<string, string>();
    vi.stubGlobal('localStorage', {
      getItem: (k: string) => store.get(k) ?? null,
      setItem: (k: string, v: string) => store.set(k, String(v)),
      removeItem: (k: string) => store.delete(k),
    });
    vi.stubGlobal('window', {
      addEventListener: () => {},
      removeEventListener: () => {},
      setTimeout,
      clearTimeout,
    });

    let remote: Record<string, string> | null = { preview: '0' };
    let notifyRemote = () => {};
    const stop = startSync({
      load: async () => remote,
      save: async (next) => {
        remote = next;
      },
      onRemoteChange: (cb) => {
        notifyRemote = cb;
        return () => {};
      },
    });

    await new Promise((r) => setTimeout(r, 20));
    expect(previewSetting.get()).toBe(false);

    // 舊版用戶端開啟預覽時移除 preview 鍵留下 `{}`：同步後應視為開啟。
    remote = {};
    notifyRemote();
    await new Promise((r) => setTimeout(r, 20));
    expect(previewSetting.get()).toBe(true);

    stop();
  });
});
