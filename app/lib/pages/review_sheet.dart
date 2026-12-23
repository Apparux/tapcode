// 「交叉审查」：請另一個 CLI 唯讀地看一個會話的改動（見 lib/logic/cross_review.dart）。挑用哪個 CLI、可以寫要它重點看
// 什麼；開出來的審查會話在被審查的會話的目錄裡、掛在它底下（輸入卡上方的「派出去的任务」列著），你留在原處。對應
// web/src/ReviewSheet.tsx，樣式照 dispatch.css；數字照網頁端手機版量的（app/tool/spec/pages.mjs 的 review 情境）。
// 做完了讀意見、變成「改动」裡的行內評論、一鍵交回去修在 session/dispatch_dock.dart 與 lib/state/review_outcomes.dart。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../logic/agent_kinds.dart';
import '../logic/cross_review.dart';
import '../logic/title.dart';
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart' show CardFrame, DocScroll;
import '../ui/controls.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/sheet.dart';
import 'settings/parts.dart' show SettingsSeg;

/// 打開「交叉审查」（「派出去的任务」的「审查」、右側欄「改动」的「交叉审查」）：審查 [session]。
Future<void> showReviewSheet(BuildContext context, {required ServerSpace space, required Session session}) {
  final navigator = Navigator.of(context);
  final base = ModalRoute.of(context);
  return showSheet<void>(
    context,
    title: '交叉审查',
    builder: (context) => ReviewSheet(
      space: space,
      session: session,
      onStarted: (_) => navigator.popUntil((route) => route == base || route.isFirst),
    ),
  );
}

class ReviewSheet extends StatefulWidget {
  const ReviewSheet({super.key, required this.space, required this.session, required this.onStarted});

  /// 審查的會話開在同一台。
  final ServerSpace space;

  /// 要審查的會話。
  final Session session;

  /// 開出來了：審查的會話（那句話一起排著）。
  final ValueChanged<Session> onStarted;

  @override
  State<ReviewSheet> createState() => _ReviewSheetState();
}

class _ReviewSheetState extends State<ReviewSheet> {
  final _focus = TextEditingController();
  late String _agent = reviewerFor(widget.session.agent, _agents) ?? '';
  var _busy = false;
  var _error = '';

  /// 那台裝了的、有對話紀錄的 CLI。
  List<String> get _agents => [
    for (final item in widget.space.agents)
      if (item['available'] == true && item['id'] is String && canReview(item['id'] as String)) item['id'] as String,
  ];

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    if (_agent.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _error = '';
    });
    final session = widget.session;
    try {
      final created = await widget.space.createSession(
        projectId: session.projectId,
        agent: _agent,
        args: reviewArgs(_agent),
        extra: {'reviewOf': session.id},
      );
      await widget.space.api.post<Object?>('/sessions/${Uri.encodeComponent(created.id)}/queue', {
        'text': reviewPrompt(scopeOf(session), _focus.text),
      });
      widget.onStarted(created);
    } on ApiError catch (failure) {
      if (mounted) {
        setState(() {
          _error = failure.message.isNotEmpty ? failure.message : '没能开始审查';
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
    final agents = _agents;
    final note = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    String name(String id) => agentNameOf(id, widget.space.agents);
    return DocScroll(
      top: 14,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 14 * k,
          children: [
            Text(
              '请另一个 CLI 只读地看一遍改动，找出会出问题的地方。意见会变成「改动」里的行内评论，再一键交回去修。',
              style: TapText.sans(12.0714, height: 19.3143, color: c.fg2),
            ),
            // `.settings-card.dispatch-options`：上下留 2，兩段說明之間一條整寬的線（`.dispatch-note + .dispatch-note`）。
            CardFrame(
              padding: EdgeInsets.symmetric(vertical: 2 * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (index, text) in [
                    '审查${scopeText(scopeOf(session))}：在「${displayTitle(session)}」的目录里看，不改任何文件。',
                    cliOf(_agent)?.notes.review ?? '这台机器上没有能审查的 CLI',
                  ].indexed)
                    Container(
                      padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 10 * k),
                      decoration: BoxDecoration(
                        border: index > 0
                            ? Border(
                                top: BorderSide(color: c.border, width: k),
                              )
                            : null,
                      ),
                      child: Text(text, style: note),
                    ),
                ],
              ),
            ),
            if (agents.length > 1)
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 6 * k,
                children: [
                  ExcludeSemantics(
                    child: Text(
                      '用哪个 CLI 审查',
                      style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
                    ),
                  ),
                  SettingsSeg<String>(
                    label: '用哪个 CLI 审查',
                    value: _agent,
                    stretch: true,
                    options: [for (final id in agents) (id, id == session.agent ? '${name(id)}（同一个）' : name(id))],
                    onChanged: (id) => setState(() => _agent = id),
                  ),
                ],
              ),
            LabeledField(
              label: '重点看什么（可以不填）',
              controller: _focus,
              maxLength: 500,
              placeholder: '例如：并发、错误处理、有没有漏掉测试',
              onSubmitted: (_) => unawaited(_start()),
            ),
            if (_error.isNotEmpty) FormError(_error),
            TapButton(
              label: _busy ? '正在开始…' : '开始审查',
              icon: TapIcon.scanSearch,
              iconSize: 16 * k,
              primary: true,
              block: true,
              spin: _busy,
              onPressed: _agent.isEmpty || _busy ? null : () => unawaited(_start()),
            ),
          ],
        ),
      ],
    );
  }
}
