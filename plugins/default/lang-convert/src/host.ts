// 宿主交給 activate 的 tap：元件與 hook 從這裡取（設定頁的零件、草稿、CLI 名稱）。
import type { TapPageApi } from '../../../tap-plugin';

let current: TapPageApi | null = null;

export function setTap(tap: TapPageApi | null) {
  current = tap;
}

export function tap(): TapPageApi {
  if (!current) throw new Error('语言转换插件还没有启用');
  return current;
}
