// 「互动式卡片」預設插件：由 Flutter 用戶端內建 Dart 版（app/lib/plugins/ui_cards/）按需延遲載入並渲染
// `openui` 與 `openui-lang` 圍欄區塊；此入口供預設插件建置與執行內核清單核對使用。
import type { TapPageApi } from '../../../tap-plugin';

export function activate(_tap: TapPageApi) {
  // Flutter 宿主依此插件啟用狀態動態掛載或移除 OpenUI 圍欄渲染器。
}
