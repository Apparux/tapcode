// 截圖基準拍哪幾種深淺色。
//
// 深色只拍有專屬處理的畫面：元件裡照深淺色另外取值（遮罩、選中底色、混色比例）、終端機配色、程式碼高亮、差異底色、
// 圖片與 SVG 的格子底、圖表配色、主題與液態玻璃。其餘畫面的深色只是換一套色票，色票本身由主題的截圖測試
// （theme_store_test 的默认主题、theme_css_screens_test、theme_pack_test）與主題檢查把關，這些畫面只拍淺色。
import 'dart:ui' show Brightness;

/// 深色沒有專屬處理的畫面：只拍淺色。
const lightOnly = [Brightness.light];
