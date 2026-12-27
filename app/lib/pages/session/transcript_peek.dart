// 唯讀看一段對話紀錄（從 subagent_preview.dart 的 `_Chat` 抽出）：子代理的過程（`.subagent-chat`）與團隊頁
// 成員的過程（pages/team/team_member_process.dart）共用。讀不到紀錄時寫一句說明，不然是跟主對話一樣的對話視圖（它收到的
// 指示、每一步工具與回覆），沒有輸入卡。
import 'package:flutter/widgets.dart';

import '../../logic/subagents.dart';
import '../../state/transcript_feed.dart';
import '../../theme/theme.dart';
import '../../ui/markdown.dart';
import '../../ui/ui_scale.dart';
import '../../widgets/team_system_message.dart' show sessionSystemRailText, sessionSystemUserItem;
import 'conversation.dart';

class TranscriptPeek extends StatefulWidget {
  const TranscriptPeek({
    super.key,
    required this.feed,
    required this.cli,
    required this.running,
    required this.onMissing,
    required this.onSubagent,
    required this.onPreview,
    this.failed,
    this.failedText = '读不到这个子代理的记录',
    this.search = false,
    this.stepTarget,
    this.typed,
  });

  final TranscriptSource feed;

  /// 讀不到紀錄（第一次讀就失敗、之後也沒推來任何一段）；沒給時當成讀得到。
  final bool Function()? failed;
  final String failedText;
  final String cli;
  final bool running;
  final ValueChanged<String> onMissing;
  final ValueChanged<Subagent>? onSubagent;
  final void Function(String path, String? uuid, String? cwd) onPreview;

  /// 對話內搜尋的圓鈕（子代理的過程不放：會蓋住第一則提示）。
  final bool search;

  /// 跳到某一項（成員的過程打開時捲到任務開始的那一則）。
  final ValueNotifier<StepTarget?>? stepTarget;

  /// 使用者自行輸入文字的比對回呼（如成員的團隊時間線 `user_msg`）；未提供時仍以嚴格系統結構辨識避免誤收。
  final bool Function(String body)? typed;

  @override
  State<TranscriptPeek> createState() => _TranscriptPeekState();
}

class _TranscriptPeekState extends State<TranscriptPeek> {
  late var _failed = widget.failed?.call() ?? false;

  @override
  void initState() {
    super.initState();
    widget.feed.addListener(_changed);
  }

  @override
  void didUpdateWidget(TranscriptPeek old) {
    super.didUpdateWidget(old);
    if (old.feed != widget.feed) {
      old.feed.removeListener(_changed);
      widget.feed.addListener(_changed);
      _failed = widget.failed?.call() ?? false;
    }
  }

  @override
  void dispose() {
    widget.feed.removeListener(_changed);
    super.dispose();
  }

  /// 對話視圖自己聽著紀錄；這裡只在讀不讀得到換了時重畫。
  void _changed() {
    final failed = widget.failed?.call() ?? false;
    if (failed != _failed) setState(() => _failed = failed);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    if (_failed) {
      // `.subagent-empty`：上下 40、左右 16，置中，字 13（觸控縮放後 12.0714）、--muted-fg。
      return Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: 40 * px, horizontal: 16 * px),
          child: Text(
            widget.failedText,
            textAlign: TextAlign.center,
            style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg),
          ),
        ),
      );
    }
    return StepFiles(
      onPreview: widget.onPreview,
      child: Conversation(
        feed: widget.feed,
        agent: widget.cli,
        live: widget.running,
        running: widget.running,
        search: widget.search,
        stepsOpen: true,
        stepTarget: widget.stepTarget,
        onMissing: widget.onMissing,
        onSubagent: widget.onSubagent,
        userItem: (item) =>
            sessionSystemUserItem(item, typed: widget.typed, onFile: (path) => widget.onPreview(path, null, null)),
        promptText: (text, at, {origin}) => sessionSystemRailText(text, origin: origin, typed: widget.typed),
        reply: (text, image) => Builder(
          builder: (context) {
            final origin = ReplyOrigin.of(context);
            return MarkdownView(
              text,
              image: image,
              codeBlockTools: true,
              onFile: (path) => widget.onPreview(path, origin?.uuid, origin?.cwd),
            );
          },
        ),
      ),
    );
  }
}
