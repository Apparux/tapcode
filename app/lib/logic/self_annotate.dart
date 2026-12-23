// 標注 Tap-Code 自己的畫面（「标注这个画面…」）：那段話裡寫的是哪個畫面（web/src/selfAnnotate.ts 的 screenOf）。那段話本身與
// 放進輸入卡的放法跟預覽、HTML 檔的標注共用 logic/preview_feedback.dart 的 feedbackText、withFeedback 與 ComposerFeedback。
// App 先截下自己的畫面，再在圖上用圖片標注畫記號（lib/pages/self_annotate.dart）：沒有網頁端「点元素」「框一块」「手绘」
// 記下的那幾處（選擇器與位置）、每處的說明與頁面的報錯，那段話就是網頁端這幾項都是空的時候寫的那幾行，一字不差。

/// 「Tap-Code /s/abc，深色」：網址的路由（# 後面）與深淺色（screenOf）。
String screenOf(String hash, String? scheme) {
  final route = hash.replaceFirst(RegExp('^#'), '');
  return 'Tap-Code ${route.isEmpty ? '/' : route}，${scheme == 'dark' ? '深色' : '浅色'}';
}

/// 會話畫面的路由：網頁端打開一個會話時網址是 `#/s/<會話>`（其他伺服器的會話也一樣，網址不帶伺服器）。
String sessionHash(String session) => '#/s/$session';
