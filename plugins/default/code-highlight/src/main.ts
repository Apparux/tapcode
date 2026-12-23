// 「代码高亮」：回覆、檔案預覽裡的程式碼照語言上色（highlight.js，約 40 種語言）。顏色由核心的
// CSS 變數決定（--hl-*，主題可以改），這裡只標上 hljs-* 的 class。
import type { TapPageApi } from '../../../tap-plugin';
import { highlight } from './highlight';

export function activate(tap: TapPageApi) {
  tap.markdown.setHighlighter(highlight);
}
