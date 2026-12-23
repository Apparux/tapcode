// 「顺便问」：從這段對話分叉出去唯讀地問一件事（見 lib/logic/aside.dart），你留在這個會話。上面是選到的那段字，下面寫要
// 問什麼；問出去之後分出去的會話在背景開、收到這句話，回答寫在這個會話的輸入卡上方（lib/pages/session/dispatch_dock.dart
// 的順便問那一列），原來的對話不受影響。對應 web/src/AsideSheet.tsx，樣式照 dispatch.css 的 .aside-quote、.aside-note；
// 數字照網頁端手機版量的（app/tool/spec/pages.mjs 的 aside 情境）。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../cli/session.dart' show LastSettings;
import '../logic/agent_kinds.dart';
import '../logic/aside.dart';
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart' show CardFrame, DocScroll;
import '../ui/controls.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/sheet.dart';

/// 打開「顺便问」（對話選字工具列的「顺便问」）。[quote] 是選到的那段字（整理過的），[code] 是程式碼或命令輸出；[last]
/// 是這個會話最後用的模型與思考強度（審批模式不沿用，順便問一律唯讀）。
Future<void> showAsideSheet(
  BuildContext context, {
  required ServerSpace space,
  required Session session,
  required String quote,
  required bool code,
  required LastSettings Function() last,
  void Function(String session, String text)? onUnqueued,
}) {
  final navigator = Navigator.of(context);
  final base = ModalRoute.of(context);
  return showSheet<void>(
    context,
    title: '顺便问',
    builder: (context) => AsideSheet(
      space: space,
      session: session,
      quote: quote,
      code: code,
      last: last,
      onUnqueued: onUnqueued,
      onAsked: (_) => navigator.popUntil((route) => route == base || route.isFirst),
    ),
  );
}

class AsideSheet extends StatefulWidget {
  const AsideSheet({
    super.key,
    required this.space,
    required this.session,
    required this.quote,
    required this.code,
    required this.last,
    required this.onAsked,
    this.onUnqueued,
  });

  final ServerSpace space;

  /// 從這個會話分出去問。
  final Session session;
  final String quote;
  final bool code;
  final LastSettings Function() last;

  /// 問出去了：分出去的會話。
  final ValueChanged<Session> onAsked;

  /// 那句話排不進分出去的會話的佇列：那個會話與那句話（存成它的草稿，打開時在輸入卡裡）。
  final void Function(String session, String text)? onUnqueued;

  @override
  State<AsideSheet> createState() => _AsideSheetState();
}

class _AsideSheetState extends State<AsideSheet> {
  final _text = TextEditingController();
  var _busy = false;
  var _error = '';

  @override
  void initState() {
    super.initState();
    _text.addListener(_typed);
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _typed() => setState(() {});

  Future<void> _ask() async {
    final question = _text.text.trim();
    final session = widget.session;
    final args = asideArgs(session, widget.last());
    if (question.isEmpty || _busy) return;
    if (args == null) {
      setState(() => _error = '还对不上这段对话，没法分出去问');
      return;
    }
    setState(() {
      _busy = true;
      _error = '';
    });
    final api = widget.space.api;
    try {
      final name = asideName(question);
      final created = await widget.space.createSession(
        projectId: session.projectId,
        agent: session.agent,
        args: args,
        extra: {'forkOf': session.id, 'origin': session.id, 'aside': true},
      );
      final path = '/sessions/${Uri.encodeComponent(created.id)}';
      unawaited(api.patch<Object?>(path, {'name': name}).catchError((Object _) => null));
      // 排進分出去的會話的佇列：CLI 準備好就送進去。
      final prompt = asidePrompt(widget.quote, question, code: widget.code);
      try {
        await api.post<Object?>('$path/queue', {'text': prompt});
      } on ApiError {
        // 排不進去：分出去的會話已經開了，那句話留在它的輸入卡裡，不會丟（網頁端的 saveDraft）。
        widget.onUnqueued?.call(created.id, prompt);
      }
      widget.onAsked(created);
    } on ApiError catch (failure) {
      if (mounted) {
        setState(() {
          _error = failure.message.isNotEmpty ? failure.message : '没能分出去问';
          _busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final session = widget.session;
    final working = session.status == 'running' && session.cli != null && session.cli!.state != 'idle';
    return DocScroll(
      top: 14,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 14 * k,
          children: [
            Text('从这段对话分出去问，你留在这里。回答写在输入卡上方，这段对话不受影响。', style: TapText.sans(12.0714, height: 19.3143, color: c.fg2)),
            _Quote(text: widget.quote, code: widget.code),
            LabeledField(
              label: '想问什么',
              controller: _text,
              lines: 3,
              autofocus: true,
              // 名稱的 gap 6 加輸入框的 margin-top 6（.dispatch-input）。
              gap: 12,
              placeholder: '例如：这是什么意思？还有别的做法吗？',
            ),
            CardFrame(
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 10 * k),
                child: Text(
                  '${agentNameOf(session.agent, widget.space.agents)} 带着这段对话到现在为止的内容来回答，只读：可以看文件，不会改。'
                  '${working ? '这一轮还在做，分出去的只到现在为止。' : ''}',
                  style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
                ),
              ),
            ),
            if (_error.isNotEmpty) FormError(_error),
            TapButton(
              label: _busy ? '正在分出去…' : '问',
              icon: TapIcon.messageCircleQuestion,
              iconSize: 16 * k,
              primary: true,
              block: true,
              spin: _busy,
              onPressed: _text.text.trim().isEmpty || _busy ? null : () => unawaited(_ask()),
            ),
          ],
        ),
      ],
    );
  }
}

/// 選到的那段字（`.aside-quote`）：引用的樣子（左邊 3 的線、淡底），最多 8 行高、太長的在框裡捲；程式碼照原樣、不換行，
/// 左右捲。
class _Quote extends StatelessWidget {
  const _Quote({required this.text, required this.code});

  final String text;
  final bool code;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    // 字級跟著介面大小（calc(N * var(--u))），不乘 k；最高 8 行（1.6em）照字級，內距、框、圓角是 CSS 像素。
    final size = code ? 11.6071 : 12.0714;
    final line = code ? size * 1.5 : size * 1.6;
    final style = code
        ? TapText.mono(size, height: line, color: c.fg2)
        : TapText.sans(size, height: line, color: c.fg2);
    final words = Text(text, style: style, softWrap: !code);
    final radius = Radius.circular(TapSizes.radiusSm * k);
    return Container(
      constraints: BoxConstraints(maxHeight: 8 * 1.6 * size + 16 * k + 1),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border(
          left: BorderSide(color: mix(c.brand, 0.45, c.borderStrong), width: 3 * k),
        ),
        borderRadius: BorderRadius.only(topRight: radius, bottomRight: radius),
      ),
      child: SingleChildScrollView(
        padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 8 * k),
        child: code ? SingleChildScrollView(scrollDirection: Axis.horizontal, child: words) : words,
      ),
    );
  }
}
