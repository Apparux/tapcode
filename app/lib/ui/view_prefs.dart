// 往下傳設定頁存的、畫面要照著畫的偏好（網頁端 App.tsx 把 prefs 一路傳給各元件；這裡用 InheritedWidget，改了哪一項
// 只有讀它的元件重畫）。main.dart 包在整個 App 外面；沒有包的地方（元件測試）照網頁端沒設定過時的預設。
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../logic/view_prefs.dart';
import '../state/prefs.dart';
import '../theme/theme.dart';
import 'ui_scale.dart';

export '../logic/view_prefs.dart' show ViewPrefsData;

class ViewPrefs extends InheritedWidget {
  const ViewPrefs({super.key, required this.data, required super.child});

  /// 照存著的偏好（[touch]：觸控為主的裝置，沒存過的項目照它挑預設）。
  ViewPrefs.from(Prefs prefs, {super.key, required bool touch, required super.child})
    : data = ViewPrefsData(
        uiSize: prefs.uiSize(touch: touch),
        chatSize: prefs.chatSize(touch: touch),
        chatFont: prefs.chatFont,
        enterSends: prefs.enterSends(touch: touch),
        keybar: prefs.keybar(touch: touch),
        mascots: prefs.mascots,
        weave: prefs.weave,
        weaveCloth: prefs.weaveCloth,
        chatWidth: prefs.chatWidth,
        shellDock: prefs.shellDock,
        agentDefaultContextWindows: prefs.agentDefaultContextWindows,
      );

  final ViewPrefsData data;

  static ViewPrefsData of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ViewPrefs>()?.data ??
      ViewPrefsData.defaults(touch: UiScale.touchOf(context));

  /// 像素小圖開著嗎（設定「外观」的「像素小图」；網頁端根元素的 data-mascots）。
  static bool mascotsOf(BuildContext context) => of(context).mascots;

  /// 對話的織帶、團隊流程的布面開著嗎（設定「外观」的「织线」）。
  static bool weaveOf(BuildContext context) => of(context).weave;
  static bool weaveClothOf(BuildContext context) => of(context).weaveCloth;

  /// 提示裡的修飾鍵寫 ⌘ 嗎（網頁端照 navigator.platform 的 Mac、iPhone、iPad）。
  static bool get mac => defaultTargetPlatform == TargetPlatform.macOS || defaultTargetPlatform == TargetPlatform.iOS;

  @override
  bool updateShouldNotify(ViewPrefs old) => old.data != data;
}

/// 對話正文的字（網頁端 Conversation.tsx 設在 `.chat` 上的 `--chat-text`、`--chat-family`）：氣泡與回覆照它畫。
/// 對話視圖在自己外面包一層；沒有包的地方（「复制为图片」的卡片、右側欄的計畫）照 14 與介面字體，跟網頁端的後備值一樣。
class ChatText extends InheritedWidget {
  const ChatText({super.key, required this.size, this.face, required super.child});

  /// 照偏好：字級除掉介面的縮放，螢幕上剛好是設定的像素；字體照設定的對話字體（「跟随界面」照介面字體）。外面有
  /// TapFonts（main.dart）時照它（字型載好才換），沒有時（元件測試）照偏好的 id 直接挑。
  ChatText.fromPrefs(BuildContext context, {super.key, required super.child})
    : size = ViewPrefs.of(context).chatText,
      face =
          TapFonts.maybeOf(context)?.chat ??
          (ViewPrefs.of(context).chatFont == 'ui'
              ? TapText.ui
              : faceFor(ViewPrefs.of(context).chatFont, system: systemFontsUsable));

  final double size;

  /// 對話字體（null 是介面字體）。
  final TapFace? face;

  static double sizeOf(BuildContext context) => context.dependOnInheritedWidgetOfExactType<ChatText>()?.size ?? 14;

  /// 正文用的字體：沒有包、或沒有另外挑時是介面字體。
  static TapFace faceOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ChatText>()?.face ?? TapText.ui;

  /// 選了等寬的字體。
  static bool monoOf(BuildContext context) => faceOf(context).mono;

  /// 正文的樣式：[height] 是行高的倍數（氣泡與回覆都是 1.6）。
  static TextStyle style(
    BuildContext context, {
    required double height,
    FontWeight weight = FontWeight.w400,
    Color? color,
  }) {
    final size = sizeOf(context);
    return faceOf(context).style(size, height: size * height, weight: weight, color: color);
  }

  @override
  bool updateShouldNotify(ChatText old) => old.size != size || old.face != face;
}

/// 對話欄的寬度（styles.css 的 `--column`，設在 `.session` 上）：對話清單、輸入卡照它限寬、置中。會話畫面包一層；沒有包
/// 的地方（子代理的過程）不限寬。
class ChatColumn extends InheritedWidget {
  const ChatColumn({super.key, required this.width, required super.child});

  final double width;

  static double? of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<ChatColumn>()?.width;

  @override
  bool updateShouldNotify(ChatColumn old) => old.width != width;
}
