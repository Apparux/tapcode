// 前五項照搬 codeg fork 的 src/lib/fork/zh-tw/settings.test.ts（鍵換成 tap-code.zhtw.）；
// 最後一組是 Tap-Code 新增的「发送前自动转为繁体」各 CLI 預設值。
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

import {
  addPersonalRule,
  convertOnSend,
  personalSetting,
  previewSetting,
  recordPick,
  removePersonalRule,
  resetZhTwSettingsCache,
  sendDefaultsSetting,
  sessionOverride,
  setSendDefault,
  styleSetting,
} from './settings';

class MemoryStorage {
  private data = new Map<string, string>();
  get length() {
    return this.data.size;
  }
  key(index: number) {
    return [...this.data.keys()][index] ?? null;
  }
  getItem(key: string) {
    return this.data.get(key) ?? null;
  }
  setItem(key: string, value: string) {
    this.data.set(key, String(value));
  }
  removeItem(key: string) {
    this.data.delete(key);
  }
  clear() {
    this.data.clear();
  }
}

beforeEach(() => {
  vi.stubGlobal('localStorage', new MemoryStorage());
  resetZhTwSettingsCache();
});
afterEach(() => vi.unstubAllGlobals());

describe('zh-tw settings', () => {
  it('defaults to everyday wording with the preview off on fresh storage and on for existing storage', () => {
    expect(styleSetting.get()).toBe('everyday');
    expect(previewSetting.get()).toBe(false);
    expect(personalSetting.get().size).toBe(0);

    // 既有環境已有其他設定項、未存過 preview 鍵時，維持開啟。
    localStorage.setItem('tap-code.zhtw.style', 'formal');
    resetZhTwSettingsCache();
    expect(previewSetting.get()).toBe(true);
  });

  it('remembers changes on this device', () => {
    styleSetting.set('formal');
    previewSetting.set(true);
    addPersonalRule('项目', '項目');
    resetZhTwSettingsCache();
    expect(styleSetting.get()).toBe('formal');
    expect(previewSetting.get()).toBe(true);
    expect([...personalSetting.get()]).toEqual([['项目', '項目']]);
    expect(localStorage.getItem('tap-code.zhtw.style')).toBe('formal');
    expect(localStorage.getItem('tap-code.zhtw.preview')).toBe('1');

    styleSetting.set('everyday');
    previewSetting.set(false);
    removePersonalRule('项目');
    expect(previewSetting.get()).toBe(false);
    expect(localStorage.getItem('tap-code.zhtw.preview')).toBe('0');
  });

  it('ignores stored data it cannot read', () => {
    localStorage.setItem('tap-code.zhtw.personal', '{not json');
    localStorage.setItem('tap-code.zhtw.style', 'fancy');
    expect(personalSetting.get().size).toBe(0);
    expect(styleSetting.get()).toBe('everyday');

    localStorage.setItem(
      'tap-code.zhtw.personal',
      JSON.stringify([['原生态', '道地'], ['', '空的'], [1, 2], 'x']),
    );
    resetZhTwSettingsCache();
    expect([...personalSetting.get()]).toEqual([['原生态', '道地']]);
  });

  it('keeps the same dictionary object until it changes', () => {
    const first = personalSetting.get();
    expect(personalSetting.get()).toBe(first);
    addPersonalRule('原生态', '道地');
    expect(personalSetting.get()).not.toBe(first);
  });

  it('counts how often a wording was picked for the same original', () => {
    expect(recordPick('项目', '項目')).toBe(1);
    expect(recordPick('项目', '項目')).toBe(2);
    expect(recordPick('项目', '計畫')).toBe(1);
    expect(recordPick('类型', '型別')).toBe(1);
  });
});

describe('发送前自动转为繁体：各 CLI 的預設值', () => {
  it('預設都關，Claude Code 與 Codex 各自記住，關回去就不留紀錄', () => {
    expect(sendDefaultsSetting.get()).toEqual({ claude: false, codex: false });

    setSendDefault('claude', true);
    resetZhTwSettingsCache();
    expect(sendDefaultsSetting.get()).toEqual({ claude: true, codex: false });
    expect(JSON.parse(localStorage.getItem('tap-code.zhtw.convertOnSend')!)).toEqual({
      claude: true,
      codex: false,
    });

    setSendDefault('codex', true);
    setSendDefault('claude', false);
    expect(sendDefaultsSetting.get()).toEqual({ claude: false, codex: true });
    setSendDefault('codex', false);
    expect(localStorage.getItem('tap-code.zhtw.convertOnSend')).toBeNull();
  });

  it('讀不懂的舊值當成都關', () => {
    localStorage.setItem('tap-code.zhtw.convertOnSend', '{broken');
    expect(sendDefaultsSetting.get()).toEqual({ claude: false, codex: false });
    localStorage.setItem(
      'tap-code.zhtw.convertOnSend',
      JSON.stringify({ claude: 'yes', codex: 1 }),
    );
    resetZhTwSettingsCache();
    expect(sendDefaultsSetting.get()).toEqual({ claude: false, codex: false });
  });

  it('會話一開始跟著這種 CLI 的預設，沒切換過的會話也跟著預設變', () => {
    const defaults = { claude: true, codex: false };
    expect(convertOnSend('claude', defaults, null)).toBe(true);
    expect(convertOnSend('codex', defaults, null)).toBe(false);
    expect(convertOnSend('claude', { claude: false, codex: false }, null)).toBe(false);
  });

  it('在會話裡切換過就照會話的，不受預設影響', () => {
    expect(convertOnSend('codex', { claude: false, codex: false }, true)).toBe(true);
    expect(convertOnSend('claude', { claude: true, codex: true }, false)).toBe(false);
  });

  it('shell 與其他 CLI 一律不轉', () => {
    const on = { claude: true, codex: true };
    expect(convertOnSend('shell', on, null)).toBe(false);
    expect(convertOnSend('shell', on, true)).toBe(false);
    expect(convertOnSend('aider', on, true)).toBe(false);
  });

  it('會話切換過的值：同一個會話的輸入卡與小欄位共用，切換時通知每一個', () => {
    expect(sessionOverride.get('s1')).toBeNull();
    const seen: (boolean | null)[] = [];
    const stop = sessionOverride.subscribe(() => seen.push(sessionOverride.get('s1')));
    sessionOverride.set('s1', true);
    expect(sessionOverride.get('s1')).toBe(true);
    // 別的會話照設定裡的預設。
    expect(sessionOverride.get('s2')).toBeNull();
    sessionOverride.set('s1', false);
    expect(seen).toEqual([true, false]);
    stop();
    sessionOverride.set('s1', true);
    expect(seen).toEqual([true, false]);
    // 不送上伺服器，也不存進這台裝置：只在這個頁面裡。
    expect(localStorage.length).toBe(0);
  });
});
