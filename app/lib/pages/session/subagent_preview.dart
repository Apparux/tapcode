// 子代理的過程（web/src/SubagentPreview.tsx 的 SubagentBody、SubagentSheet、AgentTime，subagents.css 的 .subagent-meta、
// .subagent-chat、.subagent-empty）：點對話裡子代理卡片的「查看过程」打開。手機上是從右側推入的一頁，電腦上是置中的
// 寬對話框（高 760）；標題是子代理的說明，沒有時寫「子代理」。上面一行：機器人圖示、類型、狀態、用了幾次工具、跑了多久
// （進行中時每秒更新）、在背景跑的寫「后台」；下面是它的對話，跟主對話用同一個對話視圖（它收到的指示、每一步工具與
// 最後交回的結果），不放搜尋的圓鈕（會蓋住第一則提示；過程不長，捲動即可看完）。
// 還在做時跟著更新：狀態、工具次數照會話的子代理清單（事件連線推來的），過程照 SubagentFeed（紀錄一寫入就推來）。
// 手機量到的（402 寬，measure.mjs 的 subproc 情境）：那一行在標題列正下方，左右留 20，高 17.8（狀態膠囊撐的），元素之間
// 隔 10（換行時上下隔 4），底下隔 8；對話區上緣一條接縫，左右各縮 4（網頁端是 sheet-body 的 20 減掉 16），一直到畫面
// 底部。電腦上那一行一樣，對話區佔滿對話框的寬、到底部。固定的 CSS 像素在電腦上乘 desktopPx。
// 對話底下的工作小卡（`.chat-tasks`，正在跑的命令與任務）與空白處的浮水印跟主對話一樣由對話視圖畫：小卡照接在輸入卡上的
// 樣子畫在最下面（網頁端這裡下面沒有輸入卡，一樣是那個樣子）。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../../cli/index.dart' show clis;
import '../../logic/subagents.dart';
import '../../logic/transcript.dart' show duration;
import '../../state/subagent_feed.dart';
import '../../state/transcript_feed.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/controls.dart' show TapTextButton, TouchHitPad;
import '../../ui/form.dart' show hitOf;
import '../../ui/icon.dart';
import '../../ui/markdown.dart' show parsePreviewTarget;
import '../../ui/page_sheet.dart' show showPageSheet;
import '../../ui/sheet.dart';
import '../../ui/theme_surface.dart';
import '../../ui/toast.dart';
import '../../ui/ui_scale.dart';
import '../../ui/view_prefs.dart' show ChatColumn;
import 'files_panel.dart' show FilePreview, showFilePreviewSheet;
import 'inspector_parts.dart' show splitPath;
import 'subagent_state.dart';
import 'transcript_peek.dart';

/// 打開子代理的過程。[list] 提供主會話的子代理清單，媒體取自開啟的那份子代理紀錄。
Future<void> openSubagent(
  BuildContext context, {
  required ServerSpace space,
  required String session,
  required Subagent agent,
  required TranscriptSource list,
  required ValueChanged<String> onMissing,
  int depth = 0,
  VoidCallback? onBackToChat,
}) {
  final title = agent.description.isNotEmpty ? agent.description : '子代理';
  final mobile = UiScale.mobileOf(context);
  final nav = Navigator.of(context);
  final origin = ModalRoute.of(context);
  final backToChat =
      onBackToChat ??
      (mobile && origin != null ? () => nav.popUntil((route) => identical(route, origin) || route.isFirst) : null);
  Widget buildPage(BuildContext context) => _SubagentPage(
    space: space,
    session: session,
    agent: agent.id,
    list: list,
    onMissing: onMissing,
    depth: depth,
    onBackToChat: backToChat,
  );
  if (mobile && depth > 0) {
    return showPageSheet<void>(context, title: title, back: '子代理', onClose: backToChat, builder: buildPage);
  }
  return showSheet<void>(context, title: title, wide: true, height: 760, builder: buildPage);
}

/// 打開的那一頁：開著時看著這個子代理的紀錄，收起時停止。
class _SubagentPage extends StatefulWidget {
  const _SubagentPage({
    required this.space,
    required this.session,
    required this.agent,
    required this.list,
    required this.onMissing,
    this.depth = 0,
    this.onBackToChat,
  });

  final ServerSpace space;
  final String session;
  final String agent;
  final TranscriptSource list;
  final ValueChanged<String> onMissing;
  final int depth;
  final VoidCallback? onBackToChat;

  @override
  State<_SubagentPage> createState() => _SubagentPageState();
}

class _SubagentPageState extends State<_SubagentPage> {
  late final SubagentFeed _feed;

  @override
  void initState() {
    super.initState();
    _feed = SubagentFeed(widget.space, widget.session, widget.agent, parent: widget.list);
  }

  @override
  void dispose() {
    _feed.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SubagentBody(
    space: widget.space,
    session: widget.session,
    id: widget.agent,
    list: widget.list,
    feed: _feed,
    onMissing: widget.onMissing,
    depth: widget.depth,
    onBackToChat: widget.onBackToChat,
    // 過程裡又開了子代理（對得上清單時）：再推入它的那一頁，保留回到對話的捷徑。
    onSubagent: (agent) => openSubagent(
      context,
      space: widget.space,
      session: widget.session,
      agent: agent,
      list: widget.list,
      onMissing: widget.onMissing,
      depth: widget.depth + 1,
      onBackToChat: widget.onBackToChat,
    ),
  );
}

/// 一個子代理的過程：上面一行類型、狀態、工具次數與用時，下面是它的對話。預覽與右側欄的「子代理」共用（網頁端的
/// SubagentBody；右側欄的排法見 [inspector]）。
class SubagentBody extends StatelessWidget {
  const SubagentBody({
    super.key,
    required this.space,
    required this.session,
    required this.id,
    required this.list,
    required this.feed,
    required this.onMissing,
    this.onSubagent,
    this.inspector = false,
    this.depth = 0,
    this.onBackToChat,
  });

  /// 放在右側欄的「子代理」裡（`.agents-detail`）：那一行上 10、左右 16、下 8，對話區撐滿寬度、不縮。右側欄自己是容器
  /// （`.insp` 的 inline-size）：對話的捲動區照 `@container (max-width: 880px)`，右側欄不到 880 寬時（平常都是）上面留 46，
  /// 電腦也是；清單不限對話欄的寬（右側欄裡沒有 `--column`）。
  final bool inspector;

  /// 手機端巢狀子代理的深度（> 0 表示深層預覽，提供「回到对话」捷徑）。
  final int depth;

  /// 手機深層預覽直接跳回主對話的回呼。
  final VoidCallback? onBackToChat;
  final ServerSpace space;
  final String session;

  /// 子代理的 ID。
  final String id;

  /// 會話的對話（子代理清單在它的 [TranscriptSource.subagents]）。
  final TranscriptSource list;

  /// 這個子代理的紀錄。
  final SubagentSource feed;
  final ValueChanged<String> onMissing;

  /// 過程裡又開的子代理的卡片被點了。
  final ValueChanged<Subagent>? onSubagent;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final mobile = UiScale.mobileOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final hostRoute = ModalRoute.of(context);
    VoidCallback? backToChatOf(BuildContext ctx) {
      if (onBackToChat != null) return onBackToChat;
      if (!mobile || hostRoute == null || !hostRoute.canPop) return null;
      return () {
        final nav = Navigator.of(ctx);
        nav.popUntil((route) => identical(route, hostRoute) || route.isFirst);
        if (nav.canPop()) nav.pop();
      };
    }

    final deepExit = mobile && (depth > 0 || inspector) ? backToChatOf(context) : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _AgentOf(
          list: list,
          id: id,
          select: (agent) => agent == null
              ? null
              : (
                  agent.agentType,
                  agent.nickname,
                  agent.state,
                  agent.tools,
                  agent.startedAt,
                  agent.updatedAt,
                  agent.background,
                ),
          builder: (context, agent) => agent == null
              ? const SizedBox.shrink()
              : Padding(
                  padding: inspector
                      ? EdgeInsets.fromLTRB(16 * px, 10 * px, 16 * px, 8 * px)
                      : EdgeInsets.fromLTRB(20 * px, 0, 20 * px, 8 * px),
                  child: deepExit == null
                      ? _Meta(agent: agent)
                      : Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Expanded(child: _Meta(agent: agent)),
                            SizedBox(width: 8 * px),
                            TouchHitPad(
                              minHeight: 36,
                              child: TapTextButton(label: '回到对话', height: hitOf(context), onPressed: deepExit),
                            ),
                          ],
                        ),
                ),
        ),
        Expanded(
          child: Container(
            margin: EdgeInsets.symmetric(horizontal: mobile && !inspector ? 4 * px : 0),
            // `.session` 的 --session-bg（主題包可以是漸層或圖檔）。
            decoration: surfaceDecoration(
              context,
              paint: ThemePaints.of(context).session,
              color: c.sessionBg,
              border: Border(
                top: BorderSide(color: c.border, width: px),
              ),
            ),
            child: _AgentOf(
              list: list,
              id: id,
              select: (agent) => (agent?.state == SubagentState.running, agent?.cli),
              builder: (context, agent) {
                final chat = TranscriptPeek(
                  feed: feed,
                  failed: () => feed.failed,
                  // 照它是哪一種 CLI 的子代理畫；不知道時用排第一的那一個（網頁端的 DEFAULT_CLI）。
                  cli: agent?.cli ?? clis.first.id,
                  running: agent?.state == SubagentState.running,
                  onPreview: (path, uuid, cwd) async {
                    try {
                      final target = await locateChildFile(space.api, session, id, path, uuid, cwd);
                      if (!context.mounted) return;
                      if (!UiScale.mobileOf(context)) {
                        final parsed = parsePreviewTarget(target);
                        await showSheet<void>(
                          context,
                          title: splitPath(parsed.path).name,
                          wide: true,
                          height: 720,
                          builder: (_) => FilePreview(
                            space: space,
                            session: session,
                            path: parsed.path,
                            initialLine: parsed.line,
                            endLine: parsed.endLine,
                            inset: 20,
                          ),
                        );
                      } else {
                        await showFilePreviewSheet(
                          context,
                          space: space,
                          session: session,
                          path: target,
                          back: '子代理',
                          onClose: backToChatOf(context),
                        );
                      }
                    } catch (error) {
                      if (context.mounted) showToast(context, '无法预览文件', note: error.toString());
                    }
                  },
                  onMissing: onMissing,
                  onSubagent: onSubagent,
                );
                // 對話視圖照 ChatColumn 判斷容器窄不窄、清單限多寬：給一個不限寬的對話欄，容器的寬就是右側欄的寬。
                return inspector ? ChatColumn(width: double.infinity, child: chat) : chat;
              },
            ),
          ),
        ),
      ],
    );
  }
}

/// 只在清單裡這個子代理的 [select] 變了時重畫：會話的對話每推來一段都會通知，大多跟這個子代理無關。
class _AgentOf<T> extends StatefulWidget {
  const _AgentOf({required this.list, required this.id, required this.select, required this.builder});

  final TranscriptSource list;
  final String id;
  final T Function(Subagent? agent) select;
  final Widget Function(BuildContext context, Subagent? agent) builder;

  @override
  State<_AgentOf<T>> createState() => _AgentOfState<T>();
}

class _AgentOfState<T> extends State<_AgentOf<T>> {
  Subagent? _agent;
  late T _seen;

  @override
  void initState() {
    super.initState();
    _read();
    widget.list.addListener(_changed);
  }

  @override
  void didUpdateWidget(_AgentOf<T> old) {
    super.didUpdateWidget(old);
    if (old.list != widget.list) {
      old.list.removeListener(_changed);
      widget.list.addListener(_changed);
    }
    _read();
  }

  @override
  void dispose() {
    widget.list.removeListener(_changed);
    super.dispose();
  }

  void _read() {
    _agent = widget.list.subagents.where((agent) => agent.id == widget.id).firstOrNull;
    _seen = widget.select(_agent);
  }

  void _changed() {
    final before = _seen;
    _read();
    if (_seen != before) setState(() {});
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _agent);
}

/// 上面那一行（`.subagent-meta`）：字 12（觸控縮放後 11.1429）、--muted-fg，類型是 --fg、600。進行中時每秒更新用時
/// （網頁端的 AgentTime；只有這一行重畫，對話不跟著時鐘重畫）。
class _Meta extends StatefulWidget {
  const _Meta({required this.agent});

  final Subagent agent;

  @override
  State<_Meta> createState() => _MetaState();
}

class _MetaState extends State<_Meta> {
  Timer? _clock;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(_Meta old) {
    super.didUpdateWidget(old);
    _sync();
  }

  @override
  void dispose() {
    _clock?.cancel();
    super.dispose();
  }

  void _sync() {
    if (widget.agent.state == SubagentState.running) {
      _clock ??= Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
    } else {
      _clock?.cancel();
      _clock = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final agent = widget.agent;
    final text = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    // 時間用 clock 套件（測試裡跟著假的時間走）；不到一秒不寫。
    final elapsed = agentElapsed(agent, clock.now().millisecondsSinceEpoch);
    return Wrap(
      spacing: 10 * px,
      runSpacing: 4 * px,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        TapIconView(TapIcon.bot, size: 14 * px, color: c.brand),
        Text(
          agentTitle(agent),
          style: text.copyWith(color: c.fg, fontWeight: tapWeight(FontWeight.w600)),
        ),
        SubagentStatePill(state: agent.state),
        Text('${agent.tools} 次工具', style: text),
        if (elapsed >= 1000) Text(duration(elapsed), style: text),
        if (agent.background) Text('后台', style: text),
      ],
    );
  }
}
