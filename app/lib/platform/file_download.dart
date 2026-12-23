// 預覽檔案的「下载」交給各平台的那一步（型別與純邏輯在 logic/file_download.dart）：
// - 網頁版（file_download_web.dart）：瀏覽器原生的下載（`<a download>` 點下載網址），內容不經頁面的記憶體，大檔案也不會撐爆
//   分頁；進度與存到哪裡由瀏覽器顯示。
// - iOS（file_download_native.dart）：串流寫進暫存資料夾，接著打開系統的分享面板（「存储到文件」、傳給別的 App），面板收起後
//   刪掉暫存。
// - macOS：串流寫進「下载」資料夾，檔名重複時照 Finder 加編號，提示裡可以「在访达中显示」。
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../logic/file_download.dart';
import 'file_download_native.dart' if (dart.library.js_interop) 'file_download_web.dart' as impl;

export '../logic/file_download.dart';

/// 測試換成假的平台動作；null 時照這台的平台。
@visibleForTesting
FileDownloader? debugFileDownloader;

/// 這台用的下載方式。
FileDownloader get fileDownloader => debugFileDownloader ?? impl.platformDownloader;
