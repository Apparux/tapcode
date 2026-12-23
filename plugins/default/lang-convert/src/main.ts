// 「语言转换」：在輸入卡把文字轉成另一種中文寫法（簡體、繁體臺灣用語、香港、OpenCC 標準與日文
// 新字體之間），發送前自動轉換、同步預覽，設定頁裡選方向、寫法與個人詞庫，對話搜尋時簡繁視為相同。
// 引擎與 OpenCC 字典很大（獨立的 chunk），要用時才載入（見 ./zhtw/load.ts）。
//
// 透過 tap 接上核心（plugins/tap-plugin.d.ts）：
// - tap.composer.register：每個輸入卡的按鈕、同步預覽、提示與傳送前的轉換（./ZhTwComposer.tsx）
// - tap.settings.registerPage：設定 → 插件 → 语言转换（./ZhTwSettings.tsx）
// - tap.settings.load、save、onRemoteChange：設定與個人詞庫跟伺服器同步（./sync.ts）
// - tap.search.setFolding：對話搜尋的簡繁對照（./folding.ts）
import type { TapPageApi } from '../../../tap-plugin';
import { loadFolding } from './folding';
import { setTap } from './host';
import { startSync } from './sync';
import { useLangConvert } from './ZhTwComposer';
import { ZhTwSettings } from './ZhTwSettings';
import {
  pairSetting,
  personalSetting,
  previewSetting,
  sendDefaultsSetting,
  styleSetting,
  type SendAgent,
} from './zhtw/settings';
import { variant } from './zhtw/variants';

const AGENTS: readonly SendAgent[] = ['claude', 'codex'];

export async function activate(tap: TapPageApi) {
  setTap(tap);
  // 樣式載好再放上按鈕與預覽，不會先閃一下沒有樣式的樣子。
  await tap.addStylesheet('dist/lang-convert.css');

  tap.composer.register(useLangConvert);

  tap.settings.registerPage({
    title: '语言转换',
    keywords: 'zhtw traditional chinese fanti 繁體 繁体 简体 语言 转换',
    items: [
      {
        id: 'zhtw-pair',
        label: '转换语言',
        keywords: '源语言 目标语言 简体 繁体 台湾 香港 日文 language',
      },
      { id: 'zhtw-auto', label: '发送前自动转换', keywords: 'claude codex auto 自动 繁体' },
      { id: 'zhtw-style', label: '繁体写法', keywords: 'style 日常 正式 台 臺' },
      { id: 'zhtw-preview', label: '同步预览', keywords: 'preview 预览 繁体' },
      { id: 'zhtw-dict', label: '个人词库', keywords: 'dictionary personal 词库 词' },
    ],
    // 轉換方向、哪些 CLI 發送前自動轉換、個人詞庫有幾個詞
    summary: () => {
      const pair = pairSetting.get();
      const defaults = sendDefaultsSetting.get();
      const auto = AGENTS.filter((agent) => defaults[agent]);
      const words = personalSetting.get().size;
      return [
        `${variant(pair.from).short} → ${variant(pair.to).short}`,
        auto.length ? `${auto.map((agent) => tap.agentName(agent)).join('、')} 自动` : '手动转换',
        ...(words ? [`${words} 个词`] : []),
      ];
    },
    drafts: [
      { setting: pairSetting, item: 'zhtw-pair' },
      { setting: sendDefaultsSetting, item: 'zhtw-auto' },
      { setting: styleSetting, item: 'zhtw-style' },
      { setting: previewSetting, item: 'zhtw-preview' },
      { setting: personalSetting, item: 'zhtw-dict' },
    ],
    Page: ZhTwSettings,
  });

  tap.search.setFolding(loadFolding);

  // 輸入卡、設定頁與對話搜尋由宿主在停用時拿掉；同步自己停。
  return startSync(tap.settings);
}
