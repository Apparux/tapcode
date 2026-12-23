// 文字輸入欄位的平台差異設定：
// Flutter 在 Android 上會將 `enableSuggestions: false` 對應為可見密碼欄位
// （TYPE_TEXT_VARIATION_VISIBLE_PASSWORD），導致 Gboard 只剩英文鍵盤、無法輸入中文。
// 集中由此函式控制：可輸入中文的欄位在 Android 上保留建議（仍可關閉 autocorrect），
// iOS、macOS、Windows、Linux 與網頁版維持原狀；英文／數字／密碼專用欄位各平台皆關閉建議。
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/services.dart' show TextInputType;

/// 一般可輸入中文的文字或搜尋欄位是否保留輸入法建議。
bool platformEnableSuggestions({TextInputType? keyboard, bool asciiOnly = false, TargetPlatform? platform}) {
  if (asciiOnly) return false;
  if (keyboard == TextInputType.url || keyboard == TextInputType.number || keyboard == TextInputType.visiblePassword) {
    return false;
  }
  if (kIsWeb) return false;
  return (platform ?? defaultTargetPlatform) == TargetPlatform.android;
}
