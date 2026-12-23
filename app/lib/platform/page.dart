// 網頁版的頁面本身（後端在 TAP_CODE_APP_LISTEN 給的 Flutter 網頁版）：網址的 #、前景與背景、部署的版本、系統推送（Web Push）
// 與頁面診斷用到的瀏覽器接口。網頁版在 page_web.dart；原生版與測試在 page_none.dart（都不做事，照「看得到、沒有網址、不支援推送」回答）。
export 'page_none.dart' if (dart.library.js_interop) 'page_web.dart';
