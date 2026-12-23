// 對話內搜尋的標示（web/src/ChatSearch.tsx 的 ::highlight(chat-find)）：搜尋中由對話視圖往下傳關鍵字與目前這一處，
// 畫字的元件（Markdown 的回覆、FindText）照它標示。符合處淡黃底（warning 34%），目前這一處實心的 warning 底、深色字。
import 'package:flutter/widgets.dart';

import '../logic/chat_find.dart';

/// 目前這一處的字色（網頁端 oklch(0.2 0.03 70)）。
const findCurrentFg = Color(0xFF1F1306);

/// 目前這一處畫在哪裡：畫出來時把那一段字的元件掛在 [key] 上、範圍記在 [range]（UTF-16），對話視圖照它捲過去。
/// 對話視圖一直用同一個（畫好的回覆沿用時記下的位置照樣對）。
class FindTarget {
  final key = GlobalKey(debugLabel: 'chat-find-current');
  (int, int)? range;
}

/// 搜尋中的關鍵字（已正規化）與目前這一處（哪一段字的第幾處）。
class ChatFind {
  const ChatFind({required this.query, this.block, this.nth = 0, required this.target, this.markdownCount});

  final String query;
  final String? block;
  final int nth;
  final FindTarget target;
  final int Function(String text)? markdownCount;

  /// 這一段字裡的第 [index] 處是不是目前這一處。
  bool isCurrent(String key, int index) => block == key && nth == index;

  /// 這一段字有沒有符合處（收起來的內容有的話自動展開）。
  bool hits(String text) => query.isNotEmpty && findMatches(text, query).isNotEmpty;

  bool hitsBlock(FindBlock block) =>
      block.markdown && markdownCount != null ? markdownCount!(block.text) > 0 : hits(block.text);
}

class ChatFindScope extends InheritedWidget {
  const ChatFindScope({super.key, required this.find, required super.child});

  final ChatFind? find;

  static ChatFind? of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<ChatFindScope>()?.find;

  @override
  bool updateShouldNotify(ChatFindScope old) =>
      old.find?.query != find?.query || old.find?.block != find?.block || old.find?.nth != find?.nth;
}

/// 這一段 Markdown 是哪一段可以搜尋的字（回覆的 key）：MarkdownView 照它找目前這一處。
class FindBlockScope extends InheritedWidget {
  const FindBlockScope({super.key, required this.block, required super.child});

  final String block;

  static String? of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<FindBlockScope>()?.block;

  @override
  bool updateShouldNotify(FindBlockScope old) => old.block != block;
}
