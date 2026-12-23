// 對話區有多寬（網頁端 `.session` 是 inline-size 的容器，`@container (max-width: …)` 照它的內容寬判斷；右側欄並排時會話
// 用內距讓出那一欄，所以是扣掉右側欄之後的寬）。對話視圖（conversation.dart）在清單外面量好放進來，裡面的元件照它換排法：
// 等你的卡片寬於 540 時是內容寬的小按鈕一列（approval.dart），收尾列在 480 以下、有交付或改動行數時不寫輸出速度。
import 'package:flutter/widgets.dart';

class ChatPane extends InheritedWidget {
  const ChatPane({super.key, required this.width, required super.child});

  /// 對話區的寬，CSS 像素（電腦上已經除掉 desktopPx）。
  final double width;

  /// 外面沒有對話區時（單獨畫的卡片、測試）是 null。
  static double? widthOf(BuildContext context) => context.dependOnInheritedWidgetOfExactType<ChatPane>()?.width;

  @override
  bool updateShouldNotify(ChatPane old) => old.width != width;
}
