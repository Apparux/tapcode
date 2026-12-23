// 對話裡選字的「引用」要知道選的是不是整段落在程式碼裡（網頁端 QuoteBar 的 closest('pre')）：程式碼區塊與命令輸出
// 各自包一層 QuoteCode，選字時照它們各自選到的那一段比對；整段都在同一塊裡時照原樣包在 ``` 裡。
import 'package:flutter/rendering.dart' show SelectionStatus;
import 'package:flutter/widgets.dart';

import '../logic/aside.dart' show cleanQuote;

/// 這段對話裡的程式碼區塊（QuoteCode 登記進來）。
class QuoteCodeRegistry {
  final _blocks = <_QuoteCodeState>{};

  /// 選到的字是不是整段落在某一塊程式碼裡。
  bool covers(String selected) {
    final wanted = cleanQuote(selected, code: true);
    if (wanted.isEmpty) return false;
    for (final block in _blocks) {
      final part = block.selected;
      if (part != null && cleanQuote(part, code: true) == wanted) return true;
    }
    return false;
  }
}

class QuoteCodeScope extends InheritedWidget {
  const QuoteCodeScope({super.key, required this.registry, required super.child});

  final QuoteCodeRegistry registry;

  static QuoteCodeRegistry? of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<QuoteCodeScope>()?.registry;

  @override
  bool updateShouldNotify(QuoteCodeScope old) => old.registry != registry;
}

/// 一塊程式碼（[text] 是它的字）：聽自己裡面選到哪一段。外面沒有 QuoteCodeScope 時照原樣畫。
class QuoteCode extends StatefulWidget {
  const QuoteCode({super.key, required this.text, required this.child});

  final String text;
  final Widget child;

  @override
  State<QuoteCode> createState() => _QuoteCodeState();
}

class _QuoteCodeState extends State<QuoteCode> {
  final _notifier = SelectionListenerNotifier();
  QuoteCodeRegistry? _registry;

  /// 這一塊裡選到的那一段；沒有選到是 null。
  String? get selected {
    if (!_notifier.registered) return null;
    final details = _notifier.selection;
    final range = details.range;
    if (details.status != SelectionStatus.uncollapsed || range == null) return null;
    final text = widget.text;
    final from = range.startOffset < range.endOffset ? range.startOffset : range.endOffset;
    final to = range.startOffset < range.endOffset ? range.endOffset : range.startOffset;
    if (from < 0 || to > text.length) return null;
    return text.substring(from, to);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final registry = QuoteCodeScope.of(context);
    if (registry == _registry) return;
    _registry?._blocks.remove(this);
    _registry = registry?.._blocks.add(this);
  }

  @override
  void dispose() {
    _registry?._blocks.remove(this);
    _notifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _registry == null ? widget.child : SelectionListener(selectionNotifier: _notifier, child: widget.child);
}
