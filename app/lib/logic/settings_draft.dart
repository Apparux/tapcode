// 設定頁改的這台裝置的偏好（外觀、輸入）：改了馬上寫進偏好，沒有「保存」（設定控制器的 stage）。

/// 設定頁改的偏好（網頁端 Prefs 裡的那幾項；GPU 加速、虛擬列表這類網頁端特有的 App 沒有）。主題（[theme]）、每個主題的
/// 深淺（[themeVariants]：主題 id → 浅色、深色或跟随系统，含「默认」）與終端配色的開關（[terminalColors]：只記關掉的）跟網頁端
/// 一樣各算一項。
enum DraftPref {
  theme,
  themeVariants,
  terminalColors,
  uiSize,
  uiFont,
  fontWeight,
  chatSize,
  chatFont,
  chatWidth,
  fontSize,
  monoFont,
  shellDock,
  enterSends,
  keybar,
  mascots,
  weave,
  weaveCloth,
}

/// 兩個值一樣（對照照內容比，網頁端照 JSON 比）。
bool sameDraft(Object a, Object b) {
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final MapEntry(:key, :value) in a.entries) {
      if (!b.containsKey(key) || b[key] != value) return false;
    }
    return true;
  }
  return a == b;
}
