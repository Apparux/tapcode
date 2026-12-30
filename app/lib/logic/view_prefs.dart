// 設定頁存的偏好裡，畫面要照著畫的那幾項（網頁端 storage.ts 的 Prefs：chatSize、chatFont、enterSends、keybar、
// mascots、chatWidth、shellDock），與照它們算出來的數字。跟畫面分開以便測試；往下傳的元件在 lib/ui/view_prefs.dart。

/// 可選的字體（web/src/fonts.ts 的 FONTS）：介面、對話與等寬各自挑。
typedef FontChoice = ({String id, String name, String kind, String note});

const fonts = <FontChoice>[
  (id: 'system', name: '系统', kind: 'sans', note: '苹方、SF Pro、微软雅黑'),
  (id: 'inter', name: 'Inter', kind: 'sans', note: '界面常用，小字清楚'),
  (id: 'geist', name: 'Geist', kind: 'sans', note: '利落的几何感'),
  (id: 'plex-sans', name: 'IBM Plex Sans', kind: 'sans', note: '人文感，有个性'),
  (id: 'serif', name: '宋体', kind: 'serif', note: '适合读长文'),
  (id: 'system-mono', name: '系统等宽', kind: 'mono', note: 'SF Mono、Consolas'),
  (id: 'jetbrains', name: 'JetBrains Mono', kind: 'mono', note: '为代码设计，字面大'),
  (id: 'geist-mono', name: 'Geist Mono', kind: 'mono', note: '干净克制'),
  (id: 'fira', name: 'Fira Code', kind: 'mono', note: '带连字'),
  (id: 'plex-mono', name: 'IBM Plex Mono', kind: 'mono', note: '印刷感强'),
  (id: 'maple', name: 'Maple Mono', kind: 'mono', note: '圆润，久看不累'),
  (id: 'inconsolata', name: 'Inconsolata', kind: 'mono', note: '窄字宽：手机终端多显示约两成的列，中文也对得齐'),
];

FontChoice? fontOf(String id) => fonts.where((font) => font.id == id).firstOrNull;

/// 字體選擇頁那一項下面的說明：照網頁端（設定「外观」能選的字體都打包了，見 lib/theme/fonts.dart）。「系统」「系统
/// 等宽」只有 iOS、macOS、Windows 的原生版用得到（[system]）：用不到的平台寫明以哪一種顯示（網頁版 [web] 與其他平台
/// 分開寫）；用得到時，Windows 寫實際使用的 Segoe UI／微軟雅黑與 Cascadia Mono／Consolas，Apple 平台寫 SF Mono 與 Menlo。
String fontNote(FontChoice font, {required bool system, required bool web, bool windows = false}) {
  if (font.id != 'system' && font.id != 'system-mono') return font.note;
  final drawn = font.id == 'system' ? 'Inter' : 'Inconsolata';
  if (!system) return web ? '网页版无法使用系统字体，以 $drawn 显示' : '此平台无法使用系统字体，以 $drawn 显示';
  if (windows) return font.id == 'system-mono' ? 'Cascadia Mono、Consolas' : 'Segoe UI、微软雅黑';
  return font.id == 'system-mono' ? 'SF Mono、Menlo' : font.note;
}

/// 對話正文在 App 裡的字級。網頁端的 `--chat-text` 是固定的像素（不跟著介面字號縮放）；App 整個畫面照
/// 介面字號／13 放大（見 lib/ui/ui_scale.dart），除回去之後螢幕上剛好是那個像素。
double chatTextSize(int chatSize, int uiSize) => chatSize * 13 / uiSize;

/// 對話欄多寬（styles.css 的 `--column`）：[session] 是 `.session` 的內容寬度（不含並排的右側欄與預覽），[px] 是一個
/// CSS 像素在這裡多大（滑鼠操作時是 13/14）。跟隨頁面（full）取會話區的 78%，至少 760、最寬 1180；適中 760；較寬 1040。
/// 對話、輸入卡再各自跟自己的寬度取小的（CSS 的 `min(100%, …)`）。
double chatColumn(double session, String width, {double px = 1}) => switch (width) {
  'readable' => 760 * px,
  'wide' => 1040 * px,
  _ => (session * 0.78).clamp(760 * px, 1180 * px),
};

/// 一塊寬 [width] 的區域裡，內容限寬 [column]、置中時左右各留多少（至少 [least]，沒有限寬時就是它）。
double columnInset(double width, double? column, {double least = 0}) {
  if (column == null) return least;
  final side = (width - column) / 2;
  return side > least ? side : least;
}

/// 畫面照著畫的偏好。沒有存過的照網頁端 defaultPrefs：觸控與滑鼠的預設不同。
class ViewPrefsData {
  const ViewPrefsData({
    required this.uiSize,
    required this.chatSize,
    this.chatFont = 'ui',
    required this.enterSends,
    required this.keybar,
    this.mascots = true,
    this.weave = false,
    this.weaveCloth = true,
    this.chatWidth = 'readable',
    this.shellDock = 'side',
    this.agentDefaultContextWindows = const {},
  });

  /// 沒有設定過時（網頁端 storage.ts 的 defaultPrefs）。
  const ViewPrefsData.defaults({required bool touch, bool weave = false, bool weaveCloth = true})
    : this(
        uiSize: touch ? 13 : 14,
        chatSize: touch ? 14 : 15,
        enterSends: !touch,
        keybar: touch,
        weave: weave,
        weaveCloth: weaveCloth,
      );

  /// 介面字號與對話字號（網頁端的像素）。
  final int uiSize;
  final int chatSize;

  /// 對話的字體（fonts 的 id，或跟隨介面的 'ui'）。
  final String chatFont;

  /// 回車直接發送；顯示終端按鍵；像素小圖。
  final bool enterSends;
  final bool keybar;
  final bool mascots;

  /// 织线（設定「外观」）。[weave]：對話裡每輪工作上面多一條織帶，預設關——每輪的步驟平時只佔一行小字，帶子會搶走
  /// 回答的位置。[weaveCloth]：團隊流程「按时间」畫成布，預設開——那一頁看的就是誰在什麼時候做了什麼。
  final bool weave;
  final bool weaveCloth;

  /// 電腦上對話欄的寬度（readable、wide、full）與另開的終端放哪裡（side、bottom）。
  final String chatWidth;
  final String shellDock;

  /// 各 CLI 在設定頁保存的預設上下文上限（例如 `{'agy': 500000}`）。
  final Map<String, int> agentDefaultContextWindows;

  /// 對話正文在 App 裡的字級。
  double get chatText => chatTextSize(chatSize, uiSize);

  static bool _sameIntMap(Map<String, int> a, Map<String, int> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (b[entry.key] != entry.value) return false;
    }
    return true;
  }

  @override
  bool operator ==(Object other) =>
      other is ViewPrefsData &&
      other.uiSize == uiSize &&
      other.chatSize == chatSize &&
      other.chatFont == chatFont &&
      other.enterSends == enterSends &&
      other.keybar == keybar &&
      other.mascots == mascots &&
      other.weave == weave &&
      other.weaveCloth == weaveCloth &&
      other.chatWidth == chatWidth &&
      other.shellDock == shellDock &&
      _sameIntMap(other.agentDefaultContextWindows, agentDefaultContextWindows);

  @override
  int get hashCode => Object.hash(
    uiSize,
    chatSize,
    chatFont,
    enterSends,
    keybar,
    mascots,
    weave,
    weaveCloth,
    chatWidth,
    shellDock,
    Object.hashAllUnordered(agentDefaultContextWindows.entries.map((e) => Object.hash(e.key, e.value))),
  );
}

/// 電腦上輸入框提示裡怎麼送出（網頁端 SessionView.tsx、NewDraft.tsx 的 hint）：[mac] 是蘋果的裝置（⌘），其餘是 Ctrl。
String sendHint({required bool enterSends, required bool mac}) =>
    enterSends ? '回车发送 · Shift+回车换行' : '${mac ? '⌘' : 'Ctrl'}+回车发送';

/// 會話輸入卡的提示後面接的那一段（網頁端 Composer.tsx 的 placeholder）：排隊時把「发送」換成「排队」。
String composerHint(String hint, {required bool queueing}) => '（${queueing ? hint.replaceFirst('发送', '排队') : hint}）';
