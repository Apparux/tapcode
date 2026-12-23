// 「账号池额度 (CPA)」：實際連網、密鑰加密保存與額度快取由後端 server/src/cpa.rs 負責；
// 啟用此預設插件後，前端與 Flutter 客戶端會在 Agent 設定頁、狀態列額度小框與右側「详情」開啟對應介面。
import type { TapPageApi } from '../../../tap-plugin';

export function activate(_tap: TapPageApi) {
  // 宿主以插件啟用狀態控制對應介面與後端查詢。
}
