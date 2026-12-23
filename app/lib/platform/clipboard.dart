// 圖片放進剪貼簿的結果（原生與網頁版共用，見 native.dart、web.dart 的 copyPng）。
enum ImageCopy {
  /// 放進剪貼簿了。
  copied,

  /// 瀏覽器不能放圖片（不是安全的來源、沒有 ClipboardItem、被拒絕），改成下載了（網頁版）。
  saved,
}
