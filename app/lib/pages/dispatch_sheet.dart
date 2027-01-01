// 「派给新会话」：把一件事交給新的會話做，你留在這個會話（見 lib/logic/dispatch.dart）。寫要它做什麼（帶著輸入卡裡的
// 草稿）、挑 CLI、要不要在自己的 worktree 裡做（有提交的 git 倉庫才有，預設開著：不碰你現在的工作區，做完了合併回來）。
// 模型、審批模式與思考強度照這個會話最後用的。派出去之後新會話在背景開、收到這句話，這個會話的輸入卡上方列著它在做
// 什麼、做完了改了什麼（lib/pages/session/dispatch_dock.dart）。對應 web/src/DispatchSheet.tsx，樣式照 dispatch.css；
// 數字照網頁端手機版量的（app/tool/spec/pages.mjs 的 dispatch 情境）。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../cli/session.dart' show LastSettings;
import '../logic/agent_kinds.dart';
import '../logic/dispatch.dart';
import '../logic/worktree.dart';
import '../logic/worktree_setup.dart';
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart' show CardFrame, DocScroll, SettingSwitch;
import '../ui/controls.dart';
import '../ui/form.dart' show FormNote, cssPx;
import '../ui/icon.dart';
import '../ui/sheet.dart';
import 'settings/parts.dart' show SettingsSeg;

/// 打開「派给新会话」（輸入卡「+」的「派给新会话…」）。[draft] 是輸入卡裡的草稿，[last] 是這個會話最後用的模型、審批
/// 模式與思考強度；派出去了呼叫 [onDispatched]（清掉草稿）。那句話排不進新會話的佇列時交給 [onUnqueued]（存成新會話的
/// 草稿，網頁端的 saveDraft）。
Future<void> showDispatchSheet(
  BuildContext context, {
  required ServerSpace space,
  required Session session,
  required String draft,
  required LastSettings Function() last,
  required ValueChanged<Session> onDispatched,
  void Function(String session, String text)? onUnqueued,
}) {
  final navigator = Navigator.of(context);
  final base = ModalRoute.of(context);
  return showSheet<void>(
    context,
    title: '派给新会话',
    builder: (context) => DispatchSheet(
      space: space,
      session: session,
      draft: draft,
      last: last,
      onUnqueued: onUnqueued,
      onDispatched: (created) {
        navigator.popUntil((route) => route == base || route.isFirst);
        onDispatched(created);
      },
    ),
  );
}

class DispatchSheet extends StatefulWidget {
  const DispatchSheet({
    super.key,
    required this.space,
    required this.session,
    required this.draft,
    required this.last,
    required this.onDispatched,
    this.onUnqueued,
    this.worktreeName,
  });

  final ServerSpace space;

  /// 從這個會話派出去。
  final Session session;
  final String draft;
  final LastSettings Function() last;
  final ValueChanged<Session> onDispatched;

  /// 那句話排不進新會話的佇列：新會話與那句話（存成它的草稿，打開時在輸入卡裡）。
  final void Function(String session, String text)? onUnqueued;

  /// 測試用：固定 worktree 的名稱。
  final String Function()? worktreeName;

  @override
  State<DispatchSheet> createState() => _DispatchSheetState();
}

class _DispatchSheetState extends State<DispatchSheet> {
  late final _text = TextEditingController(text: widget.draft);
  late String _agent;
  WorktreeBases? _bases;
  var _loading = true;
  var _isolated = true;
  var _busy = false;
  var _error = '';
  var _pendingNotice = '';
  var _preparingWorktree = false;
  Timer? _worktreeHintTimer;

  /// 派出去的會話在同一台：列那台裝了的、有對話紀錄的 CLI。
  List<String> get _agents => [
    for (final item in widget.space.agents)
      if (item['available'] == true && item['id'] is String && hasTranscript(item['id'] as String))
        item['id'] as String,
  ];

  @override
  void initState() {
    super.initState();
    final agents = _agents;
    _agent = agents.contains(widget.session.agent) ? widget.session.agent : (agents.firstOrNull ?? '');
    _text.addListener(_typed);
    unawaited(_readBases());
  }

  @override
  void dispose() {
    _worktreeHintTimer?.cancel();
    _text.dispose();
    super.dispose();
  }

  void _typed() => setState(() {});

  Future<void> _readBases() async {
    try {
      final json = await widget.space.api.get<Map<String, dynamic>>(
        '/projects/${Uri.encodeComponent(widget.session.projectId)}/worktree/bases',
      );
      if (mounted) setState(() => _bases = WorktreeBases.fromJson(json));
    } on ApiError {
      // 讀不到：當成不是倉庫，在項目目錄裡做。
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  bool get _repo => _bases?.usable ?? false;

  Future<void> _send() async {
    final task = _text.text.trim();
    if (task.isEmpty || _agent.isEmpty || _busy) return;
    _worktreeHintTimer?.cancel();
    final withWorktree = _repo && _isolated;
    setState(() {
      _busy = true;
      _error = '';
      _pendingNotice = '';
      _preparingWorktree = false;
    });
    if (withWorktree) {
      _worktreeHintTimer = Timer(worktreePrepareHintDelay, () {
        if (mounted && _busy) setState(() => _preparingWorktree = true);
      });
    }
    final session = widget.session;
    try {
      // 派出去的會話跟派它的在同一台（專案屬於那台）。
      final created = await widget.space.createSession(
        projectId: session.projectId,
        agent: _agent,
        args: freshArgs(session, _agent, widget.last()),
        worktree: withWorktree ? (name: (widget.worktreeName ?? dispatchWorktreeName)(), base: null) : null,
        extra: {'origin': session.id},
      );
      // 排進新會話的佇列：CLI 準備好就送進去。
      try {
        await widget.space.api.post<Object?>('/sessions/${Uri.encodeComponent(created.id)}/queue', {'text': task});
      } on ApiError {
        // 排不進去：新會話已經開了，那句話留在它的輸入卡裡，不會丟（網頁端的 saveDraft）。
        widget.onUnqueued?.call(created.id, task);
      }
      widget.onDispatched(created);
    } on WorktreeCreatePendingException catch (pending) {
      if (mounted) {
        setState(() {
          _pendingNotice = pending.message;
          _error = '';
        });
      }
    } on ApiError catch (failure) {
      if (mounted) {
        setState(() {
          _error = failure.message.isNotEmpty ? failure.message : '没能派出去';
        });
      }
    } finally {
      _worktreeHintTimer?.cancel();
      _worktreeHintTimer = null;
      if (mounted) {
        setState(() {
          _busy = false;
          _preparingWorktree = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final agents = _agents;
    final session = widget.session;
    final branch = _bases?.branch ?? '';
    final note = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    Widget noteRow(String text, {bool divided = false}) => Container(
      padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 10 * k),
      decoration: BoxDecoration(
        border: divided
            ? Border(
                top: BorderSide(color: c.border, width: k),
              )
            : null,
      ),
      child: Text(text, style: note),
    );
    return DocScroll(
      top: 14,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 14 * k,
          children: [
            Text(
              '交给一个新的会话去做，你留在这里。它在后台做，做完了在输入卡上方告诉你改了什么。',
              style: TapText.sans(12.0714, height: 19.3143, color: c.fg2),
            ),
            LabeledField(
              label: '要它做什么',
              controller: _text,
              lines: 5,
              autofocus: true,
              // 名稱的 gap 6 加輸入框的 margin-top 6（.dispatch-input）。
              gap: 12,
              placeholder: '例如：把首页的闪烁修好，补上测试',
            ),
            if (agents.length > 1)
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 6 * k,
                children: [
                  ExcludeSemantics(
                    child: Text(
                      '用哪个 CLI',
                      style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
                    ),
                  ),
                  SettingsSeg<String>(
                    label: '用哪个 CLI',
                    value: _agent,
                    stretch: true,
                    options: [for (final id in agents) (id, agentNameOf(id, widget.space.agents))],
                    onChanged: (id) => setState(() => _agent = id),
                  ),
                ],
              ),
            // `.settings-card.dispatch-options`：陰影照主題（--card-shadow）。
            CardFrame(
              padding: EdgeInsets.symmetric(vertical: 2 * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_repo)
                    SettingSwitch(
                      title: '在自己的 worktree 里做',
                      note: _isolated
                          ? '不碰你现在的工作区，做完了可以合并回 ${branch.isNotEmpty ? branch : '原来的分支'}'
                          : '跟这个会话改同一个目录，两边可能改到同一个文件',
                      value: _isolated,
                      onChanged: (value) => setState(() => _isolated = value),
                    )
                  else
                    noteRow(_loading ? '正在看这个项目能不能用 worktree…' : '这个项目不是有提交的 git 仓库，会在项目目录里做（跟这个会话改同一个目录）'),
                  noteRow(
                    _agent == session.agent
                        ? '模型、审批模式与思考强度照这个会话最后用的'
                        : '${agentNameOf(_agent, widget.space.agents)} 用它自己的默认设置',
                    divided: true,
                  ),
                ],
              ),
            ),
            if (_error.isNotEmpty) FormError(_error),
            if (_pendingNotice.isNotEmpty) FormNote([(_pendingNotice, false)]),
            if (_busy && _preparingWorktree)
              Row(
                spacing: 8 * k,
                children: [
                  Spinner(size: 13 * k, color: c.brand),
                  Expanded(
                    child: Semantics(
                      liveRegion: true,
                      child: Text(worktreePreparingHint, style: TapText.sans(12.0714, height: 18.1071, color: c.fg2)),
                    ),
                  ),
                ],
              ),
            TapButton(
              label: _busy ? '正在派出去…' : '派出去',
              icon: TapIcon.forward,
              iconSize: 16 * k,
              primary: true,
              block: true,
              spin: _busy,
              onPressed: _text.text.trim().isEmpty || _agent.isEmpty || _busy || _loading
                  ? null
                  : () => unawaited(_send()),
            ),
          ],
        ),
      ],
    );
  }
}
