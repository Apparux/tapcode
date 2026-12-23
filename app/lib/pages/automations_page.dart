// 「定时任务」一頁（會話欄的「定时任务」打開）：收件箱列出定時任務開的會話（最新的在前，做完了沒看的有圓點），任務列出
// 排好的定時任務（什麼時候跑、下一次、上一次怎麼樣、開關、立即运行），點進去改；新建是另一頁。改既有的照設定頁的規矩：
// 選的馬上存，打字的離開輸入框或按回車存，不放「保存」。對應 web/src/AutomationsPage.tsx，樣式照 automations.css；數字照
// 網頁端手機版量的（app/tool/spec/pages.mjs 的 automations 情境）。純邏輯在 lib/logic/automations.dart。定時任務只屬於
// 本機那台（網頁端也只看本機的專案與會話）。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../cli/index.dart' show clis, startArgs;
import '../cli/options.dart' show StartOptions;
import '../logic/agent_kinds.dart';
import '../logic/automations.dart';
import '../logic/dispatch.dart' show changeTotals, taskStatus, taskTitle;
import '../logic/format.dart' hide clock;
import '../logic/git.dart' show BranchChanges;
import '../logic/worktree.dart';
import '../platform/time_zone.dart';
import '../state/session_requests.dart';
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/agent_icon.dart';
import '../ui/agent_pages.dart' show DocScroll, SaveState, StatusLine, showLevel;
import '../ui/context_menu.dart';
import '../ui/controls.dart';
import '../ui/form.dart' show TapSwitch, cssPx, FormNote;
import '../ui/glyph.dart';
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/metric_cards.dart' show BentoCard;
import '../ui/press_fill.dart';
import '../ui/pull_up.dart';
import '../ui/sheet.dart';
import '../ui/theme_part.dart';
import '../ui/time_field.dart';
import '../ui/ui_scale.dart';
import 'session/inspector_parts.dart' show InspIconButton;
import 'settings/parts.dart' show SettingsCard, SettingsSeg, SettingSwitch;

/// 打開「定时任务」：[space] 是本機那台。[onOpen] 打開一次跑出來的會話（這一頁跟著關掉），[onChanges]「看改动」，
/// [onMerge]「合并…」（worktree 的合併畫面）。
Future<void> showAutomationsPage(
  BuildContext context, {
  required ServerSpace space,
  required ValueChanged<String> onOpen,
  required ValueChanged<String> onChanges,
  required ValueChanged<String> onMerge,
  String? timeZone,
}) async {
  final navigator = Navigator.of(context);
  final base = ModalRoute.of(context);
  void closeAll() => navigator.popUntil((route) => route == base || route.isFirst);
  final model = AutomationsModel(space);
  await showSheet<void>(
    context,
    title: '定时任务',
    builder: (context) => AutomationsPage(
      model: model,
      onOpen: (id) {
        closeAll();
        onOpen(id);
      },
      onChanges: (id) {
        SessionRequests.instance.requestPanel(id, PanelRequest.changes);
        closeAll();
        onChanges(id);
      },
      onMerge: onMerge,
      closeAll: closeAll,
      timeZone: timeZone,
    ),
  );
  Timer(const Duration(milliseconds: 400), model.dispose);
}

/// 定時任務的清單（這一頁與編輯頁共用）：打開時讀一次，之後照事件連線送來的換（任何一台改了、跑了一次）。
class AutomationsModel extends ChangeNotifier {
  AutomationsModel(this.space) {
    space.listen(_message);
    unawaited(load());
  }

  final ServerSpace space;
  List<Automation> list = const [];
  var loading = true;
  var _disposed = false;

  Api get api => space.api;

  Future<void> load() async {
    try {
      list = automationsOf(await api.get<Map<String, dynamic>>('/automations'));
    } on ApiError {
      // 讀不到：清單是空的，可以再打開一次。
    }
    loading = false;
    _notify();
  }

  void _message(Map<String, dynamic> message) {
    if (message['type'] != 'automations' || message['automations'] is! List) return;
    list = automationsOf(message);
    _notify();
  }

  /// 改好了、新增了：先放進清單（事件連線之後會再送一份）。
  void put(Automation item) {
    list = list.any((entry) => entry.id == item.id)
        ? [for (final entry in list) entry.id == item.id ? item : entry]
        : [...list, item];
    _notify();
  }

  void drop(String id) {
    list = [
      for (final entry in list)
        if (entry.id != id) entry,
    ];
    _notify();
  }

  String path(String id) => '/automations/${Uri.encodeComponent(id)}';

  Future<Automation> update(String id, Map<String, Object?> patch) async {
    final saved = Automation.fromJson(await api.patch<Map<String, dynamic>>(path(id), patch));
    put(saved);
    return saved;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    space.unlisten(_message);
    super.dispose();
  }
}

class AutomationsPage extends StatefulWidget {
  const AutomationsPage({
    super.key,
    required this.model,
    required this.onOpen,
    required this.onChanges,
    required this.onMerge,
    required this.closeAll,
    this.timeZone,
  });

  /// 測試用：固定這台裝置的時區（新建時記下的）。
  final String? timeZone;

  final AutomationsModel model;
  final ValueChanged<String> onOpen;
  final ValueChanged<String> onChanges;
  final ValueChanged<String> onMerge;
  final VoidCallback closeAll;

  @override
  State<AutomationsPage> createState() => _AutomationsPageState();
}

enum _Tab { inbox, tasks }

class _AutomationsPageState extends State<AutomationsPage> {
  _Tab? _tab;
  Timer? _tick;

  ServerSpace get _space => widget.model.space;

  @override
  void initState() {
    super.initState();
    widget.model.addListener(_changed);
    _space.addListener(_changed);
    // 「今天 09:00」「工作中 · 9 分钟」每分鐘重算。
    _tick = Timer.periodic(const Duration(minutes: 1), (_) => _changed());
  }

  @override
  void dispose() {
    widget.model.removeListener(_changed);
    _space.removeListener(_changed);
    _tick?.cancel();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  /// 編輯一個（[id] 是 null 時是新建）：推進下一層，存好或刪掉了回到任務那一頁。
  Future<void> _edit(String? id) async {
    final automation = id == null ? null : widget.model.list.where((item) => item.id == id).firstOrNull;
    final done = await showLevel<bool>(
      context,
      title: automation?.name ?? '新建定时任务',
      back: '定时任务',
      onClose: widget.closeAll,
      wide: false,
      builder: (context) => AutomationEditor(model: widget.model, automation: automation, timeZone: widget.timeZone),
    );
    if (done == true && mounted) setState(() => _tab = _Tab.tasks);
  }

  /// 歸檔：隱藏那個會話（CLI 還開著的一起結束）。
  Future<void> _hide(Session session) async {
    try {
      await _space.api.post<Object?>('/sessions/batch', {
        'action': 'hide',
        'ids': [session.id],
      });
      _space.settle('hide', {session.id}, clock.now().millisecondsSinceEpoch);
    } on ApiError {
      // 沒歸檔：那一列留著，可以再按一次。
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final model = widget.model;
    final list = model.list;
    final (:runs, :archived) = inbox(_space.sessions);
    final unread = runs.where(needsLook).length;
    // 打開時：收件箱有東西、或還沒有任務時先看收件箱。清單還在讀時先不定。
    final tab = _tab ?? (model.loading || runs.isNotEmpty || list.isEmpty ? _Tab.inbox : _Tab.tasks);
    return DocScroll(
      top: 14,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 14 * k,
          children: [
            Text(
              '排好时间，自动开一个新会话做一件事（有提交的仓库在自己的 worktree 里做）。做完的结果进收件箱；没发现什么的自动归档。',
              style: TapText.sans(12.0714, height: 19.3143, color: c.fg2),
            ),
            SettingsSeg<_Tab>(
              label: '定时任务',
              value: tab,
              stretch: true,
              options: [
                (_Tab.inbox, unread > 0 ? '收件箱 $unread' : '收件箱'),
                (_Tab.tasks, list.isNotEmpty ? '任务 ${list.length}' : '任务'),
              ],
              onChanged: (next) => setState(() => _tab = next),
            ),
            if (tab == _Tab.inbox)
              _Inbox(
                space: _space,
                runs: runs,
                archived: archived,
                automations: list,
                onOpen: widget.onOpen,
                onChanges: widget.onChanges,
                onMerge: widget.onMerge,
                onHide: (session) => unawaited(_hide(session)),
                onNew: () => unawaited(_edit(null)),
              )
            else
              _Tasks(
                model: model,
                onEdit: (id) => unawaited(_edit(id)),
                onNew: () => unawaited(_edit(null)),
                onGoInbox: () => setState(() => _tab = _Tab.inbox),
              ),
          ],
        ),
      ],
    );
  }
}

TextStyle _note(BuildContext context) =>
    TapText.sans(11.6071, height: 18.5714, color: TapTheme.colorsOf(context).mutedFg);

/// 圓角的清單框（`.auto-list`、`.auto-tasks`）：`c.panelBg` 底、1 的框、圓角 12 與內圓角裁切，列與列之間一條線。
class _ListBox extends StatelessWidget {
  const _ListBox({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final radius = TapSizes.radiusLg * k;
    return Container(
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(radius),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(innerRadius(radius, k)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (index, child) in children.indexed) ...[
              if (index > 0) Container(height: k, color: c.border),
              child,
            ],
          ],
        ),
      ),
    );
  }
}

class _Inbox extends StatefulWidget {
  const _Inbox({
    required this.space,
    required this.runs,
    required this.archived,
    required this.automations,
    required this.onOpen,
    required this.onChanges,
    required this.onMerge,
    required this.onHide,
    required this.onNew,
  });

  final ServerSpace space;
  final List<Session> runs;
  final List<Session> archived;
  final List<Automation> automations;
  final ValueChanged<String> onOpen;
  final ValueChanged<String> onChanges;
  final ValueChanged<String> onMerge;
  final ValueChanged<Session> onHide;
  final VoidCallback onNew;

  @override
  State<_Inbox> createState() => _InboxState();
}

class _InboxState extends State<_Inbox> {
  var _showArchived = false;

  String? _nameOf(Session session) {
    final id = automationOf(session);
    return widget.automations.where((item) => item.id == id).firstOrNull?.name;
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final runs = widget.runs;
    final archived = widget.archived;
    if (runs.isEmpty && archived.isEmpty) {
      return BentoCard(
        padding: EdgeInsets.all(14 * k),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 10 * k,
          children: [
            Text('还没有定时任务跑过。', style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
            TapButton(label: '新建定时任务', icon: TapIcon.plus, iconSize: 16 * k, primary: true, onPressed: widget.onNew),
          ],
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 14 * k,
      children: [
        if (runs.isNotEmpty)
          _ListBox(
            children: [
              for (final session in runs)
                _RunRow(
                  key: ValueKey(session.id),
                  space: widget.space,
                  session: session,
                  name: _nameOf(session),
                  onOpen: () => widget.onOpen(session.id),
                  onChanges: () {
                    SessionRequests.instance.requestPanel(session.id, PanelRequest.changes);
                    widget.onChanges(session.id);
                  },
                  onMerge: () => widget.onMerge(session.id),
                  onHide: () => widget.onHide(session),
                ),
            ],
          )
        else
          BentoCard(
            padding: EdgeInsets.all(14 * k),
            child: Text('收件箱是空的：跑出来的都看过、归档了。', style: _note(context)),
          ),
        if (archived.isNotEmpty)
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8 * k,
            children: [
              _TextAction(
                label: _showArchived ? '收起' : '已归档 ${archived.length} 个',
                color: c.mutedFg,
                pad: 4,
                tall: false,
                expanded: _showArchived,
                onPressed: () => setState(() => _showArchived = !_showArchived),
              ),
              if (_showArchived)
                Opacity(
                  opacity: 0.85,
                  child: _ListBox(
                    children: [
                      for (final session in archived.take(30))
                        _RunRow(
                          key: ValueKey(session.id),
                          space: widget.space,
                          session: session,
                          name: _nameOf(session),
                          onOpen: () => widget.onOpen(session.id),
                        ),
                    ],
                  ),
                ),
            ],
          ),
      ],
    );
  }
}

/// 收件箱的一列：哪個定時任務、什麼時候跑的、做到哪裡（做完了寫最後說的話）、改了什麼。已歸檔的沒有動作。
class _RunRow extends StatefulWidget {
  const _RunRow({
    super.key,
    required this.space,
    required this.session,
    required this.name,
    required this.onOpen,
    this.onChanges,
    this.onMerge,
    this.onHide,
  });

  final ServerSpace space;
  final Session session;
  final String? name;
  final VoidCallback onOpen;
  final VoidCallback? onChanges;
  final VoidCallback? onMerge;
  final VoidCallback? onHide;

  @override
  State<_RunRow> createState() => _RunRowState();
}

class _RunRowState extends State<_RunRow> {
  BranchChanges? _changes;
  var _confirming = false;
  var _armed = false;
  Timer? _arm;
  String _stage = '';

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void didUpdateWidget(_RunRow old) {
    super.didUpdateWidget(old);
    _refresh();
  }

  @override
  void dispose() {
    _arm?.cancel();
    super.dispose();
  }

  /// 在自己的 worktree 裡改了什麼：狀態變了（開始做、做完了、結束了）就重新讀。
  void _refresh() {
    final session = widget.session;
    if (liveWorktree(session) == null || (session.hiddenAt ?? 0) != 0) return;
    final stage = '${session.status}:${session.cli?.state}:${session.cli?.since}';
    if (stage == _stage) return;
    _stage = stage;
    unawaited(_read());
  }

  Future<void> _read() async {
    try {
      final json = await widget.space.api.get<Map<String, dynamic>>(
        '/sessions/${Uri.encodeComponent(widget.session.id)}/worktree/changes',
      );
      if (mounted) setState(() => _changes = BranchChanges.fromJson(json));
    } on ApiError {
      // 讀不到：不寫改了什麼。
    }
  }

  void _askHide() {
    if (runDone(widget.session)) return widget.onHide!();
    setState(() => _confirming = true);
    _arm = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _armed = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final session = widget.session;
    final now = clock.now().millisecondsSinceEpoch;
    final state = taskStatus(session, now);
    final worktree = liveWorktree(session);
    final changes = _changes;
    final totals = worktree != null && changes != null ? changeTotals(changes) : null;
    final changed = totals != null && totals.files > 0;
    final done = runDone(session);
    final fresh = needsLook(session);
    final title = widget.name ?? taskTitle(session);
    final text = session.status == 'running' ? state.text : (done ? '已结束' : state.text);
    final tone = session.status == 'running' || !done ? state.tone : RowTone.idle;
    final small = TapText.sans(11.1429, height: 16.7143);
    final main = Semantics(
      button: true,
      container: true,
      label: title,
      hint: '打开「$title」',
      onTap: widget.onOpen,
      excludeSemantics: true,
      child: _Pressable(
        onTap: widget.onOpen,
        child: Padding(
          padding: EdgeInsets.fromLTRB(12 * k, 10 * k, 6 * k, 10 * k),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 10 * k,
            children: [
              Padding(
                padding: EdgeInsets.only(top: 2 * k),
                child: _AgentGlyph(session: session, now: now),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 2 * k,
                  children: [
                    // 做完了還沒看的：標題前一個品牌色圓點（上下置中），字加粗一點。
                    Row(
                      spacing: 8 * k,
                      children: [
                        if (fresh)
                          Container(
                            width: 7 * k,
                            height: 7 * k,
                            decoration: BoxDecoration(color: c.brand, shape: BoxShape.circle),
                          ),
                        Flexible(
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.baseline,
                            textBaseline: TextBaseline.alphabetic,
                            spacing: 8 * k,
                            children: [
                              Flexible(
                                child: Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TapText.sans(
                                    12.5357,
                                    height: 18.8036,
                                    weight: fresh ? FontWeight.w600 : FontWeight.w500,
                                    color: c.fg,
                                  ),
                                ),
                              ),
                              Text(
                                whenText(session.createdAt, now),
                                maxLines: 1,
                                style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    Text.rich(
                      TextSpan(
                        text: text,
                        children: [
                          if (changed) ...[
                            TextSpan(text: ' · ${totals.files} 个文件'),
                            if (totals.added > 0)
                              TextSpan(
                                text: ' +${totals.added}',
                                style: TextStyle(color: c.success, fontWeight: tapWeight(FontWeight.w500)),
                              ),
                            if (totals.removed > 0)
                              TextSpan(
                                text: ' −${totals.removed}',
                                style: TextStyle(color: c.destructive, fontWeight: tapWeight(FontWeight.w500)),
                              ),
                          ],
                        ],
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: small.copyWith(color: _toneColor(c, tone)),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    final actions = <Widget>[
      if (widget.onChanges != null && changed) _TextAction(label: '看改动', onPressed: widget.onChanges!),
      if (widget.onMerge != null && worktree != null && done && changed)
        _TextAction(label: '合并…', icon: TapIcon.gitMerge, onPressed: widget.onMerge!),
      if (widget.onHide != null)
        if (_confirming)
          _TextAction(label: '结束并归档', color: c.destructive, enabled: _armed, onPressed: widget.onHide!)
        else
          // `.icon-button.is-small`：26 寬（觸控時 36 高，外包 38×38 透明熱區）、14 的叉；按著時 --muted 的底、
          // --fg 的叉（`.icon-button:active`）。
          TouchHitPad(
            minWidth: 38,
            minHeight: 38,
            child: InspIconButton(
              icon: TapIcon.x,
              label: '归档「$title」',
              hint: '隐藏这个会话，可以在「已归档」里找回',
              small: true,
              size: 14,
              width: 26,
              height: UiScale.touchOf(context) ? 36 : 26,
              onTap: _askHide,
            ),
          ),
    ];
    // 手機（520 以下）動作放到下一行，標題與狀態先寫完整。
    final narrow = MediaQuery.sizeOf(context).width <= 520;
    if (actions.isEmpty) return main;
    final bar = Row(mainAxisSize: MainAxisSize.min, spacing: 2 * k, children: actions);
    if (narrow) {
      return Padding(
        padding: EdgeInsets.only(right: 6 * k),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            main,
            PullUp(
              by: 6 * k,
              child: Padding(
                padding: EdgeInsets.fromLTRB(4 * k, 0, 4 * k, 2 * k),
                child: Align(alignment: Alignment.centerRight, child: bar),
              ),
            ),
          ],
        ),
      );
    }
    return Padding(
      padding: EdgeInsets.only(right: 6 * k),
      child: Row(
        spacing: 6 * k,
        children: [
          Expanded(child: main),
          bar,
        ],
      ),
    );
  }
}

Color _toneColor(TapColors c, RowTone tone) => switch (tone) {
  RowTone.busy => c.brand,
  RowTone.attention => mix(c.warning, 0.75, c.fg),
  RowTone.done => c.fg2,
  RowTone.idle => c.mutedFg,
};

/// CLI 的圖示，右下角疊著會話的狀態點（`.auto-agent`）。
class _AgentGlyph extends StatelessWidget {
  const _AgentGlyph({required this.session, required this.now});

  final Session session;
  final int now;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return SizedBox(
      width: 16 * k,
      height: 16 * k,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          AgentIcon(session.agent, size: 14 * k),
          Positioned(
            right: -3 * k,
            bottom: -2 * k,
            child: Container(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                boxShadow: [BoxShadow(color: c.panelBg, spreadRadius: 2 * k)],
              ),
              child: StateGlyph(GlyphState.values.byName(sessionState(session, now).name)),
            ),
          ),
        ],
      ),
    );
  }
}

/// 按著或滑過時底色 --muted、圓角 8（`.auto-main`、`.auto-task-main`）。
class _Pressable extends StatefulWidget {
  const _Pressable({required this.onTap, required this.child});

  final VoidCallback onTap;
  final Widget child;

  @override
  State<_Pressable> createState() => _PressableState();
}

class _PressableState extends State<_Pressable> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: _hover && !UiScale.touchOf(context) ? c.muted : null,
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

/// 列上的文字按鈕（`.auto-actions .text-button`、`.auto-task > .text-button`）：品牌色、12.5×縮放，觸控時 36 高、滑鼠 30，
/// 左右 6；[pad] 換左右的留白（「已归档」是 4）。[tall] 是 false 時一律 30 高（`.auto-archived .text-button`：窄畫面放大到
/// 36 的那條規則沒有它，以前照 36 畫，「已归档 1 个」比網頁端低）。
class _TextAction extends StatelessWidget {
  const _TextAction({
    required this.label,
    this.icon,
    required this.onPressed,
    this.color,
    this.enabled = true,
    this.busy = false,
    this.pad = 6,
    this.expanded,
    this.tall = true,
  });

  final bool tall;

  final String label;
  final TapIcon? icon;
  final VoidCallback onPressed;
  final Color? color;
  final bool enabled;
  final bool busy;
  final double pad;
  final bool? expanded;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final ink = color ?? c.brand;
    final live = enabled && !busy;
    return Semantics(
      button: true,
      container: true,
      enabled: live,
      expanded: expanded,
      label: label,
      onTap: live ? onPressed : null,
      excludeSemantics: true,
      // `.auto-actions .text-button`：按著時品牌色薄染的底（`.text-button:active`，紅字的「结束并归档」也一樣）。
      child: PressFill(
        onTap: live ? onPressed : null,
        child: AnimatedOpacity(
          duration: TapMotion.normal,
          opacity: enabled ? 1 : 0.4,
          child: Container(
            height: tall && UiScale.touchOf(context) ? 36 : 30 * k,
            padding: EdgeInsets.symmetric(horizontal: pad * k),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 6 * k,
              children: [
                if (busy)
                  Spinner(size: 13 * k, color: ink)
                else if (icon != null)
                  TapIconView(icon!, size: 13 * k, color: ink),
                Text(
                  label,
                  maxLines: 1,
                  style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: ink),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Tasks extends StatefulWidget {
  const _Tasks({required this.model, required this.onEdit, required this.onNew, required this.onGoInbox});

  final AutomationsModel model;
  final ValueChanged<String> onEdit;
  final VoidCallback onNew;
  final VoidCallback onGoInbox;

  @override
  State<_Tasks> createState() => _TasksState();
}

class _TasksState extends State<_Tasks> {
  var _busy = '';
  var _problem = '';
  var _started = '';

  AutomationsModel get _model => widget.model;

  Future<void> _run(Automation automation) async {
    setState(() {
      _busy = automation.id;
      _problem = '';
      _started = '';
    });
    try {
      await _model.api.post<Object?>('${_model.path(automation.id)}/run');
      if (mounted) setState(() => _started = '已开始运行「${automation.name}」');
    } on ApiError catch (failure) {
      if (mounted) setState(() => _problem = '「${automation.name}」没能开始：${failure.message}');
    } finally {
      if (mounted) setState(() => _busy = '');
    }
  }

  Future<void> _toggle(Automation automation, bool enabled) async {
    _model.put(Automation.fromJson({..._raw(automation), 'enabled': enabled}));
    try {
      await _model.update(automation.id, {'enabled': enabled});
    } on ApiError catch (failure) {
      _model.put(automation);
      if (mounted) setState(() => _problem = failure.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final dark = TapTheme.of(context).dark;
    final k = cssPx(context);
    if (_model.loading) return Text('正在读取定时任务…', style: _note(context));
    final list = _model.list;
    final projects = _model.space.projects;
    final now = clock.now().millisecondsSinceEpoch;
    final small = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    final narrow = MediaQuery.sizeOf(context).width <= 520;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 14 * k,
      children: [
        if (_problem.isNotEmpty) FormError(_problem),
        if (_started.isNotEmpty)
          Semantics(
            liveRegion: true,
            child: Container(
              padding: EdgeInsets.fromLTRB(12 * k, 8 * k, 8 * k, 8 * k),
              decoration: BoxDecoration(
                color: mix(c.success, dark ? 0.14 : 0.08, c.panelBg),
                border: Border.all(color: mix(c.success, 0.4, c.border), width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              ),
              child: Row(
                spacing: 8 * k,
                children: [
                  TapIconView(TapIcon.circleCheck, size: 15 * k, color: c.success),
                  Expanded(
                    child: Text(
                      _started,
                      style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg),
                    ),
                  ),
                  _TextAction(label: '前往收件箱', color: c.success, onPressed: widget.onGoInbox),
                ],
              ),
            ),
          ),
        if (list.isNotEmpty)
          _ListBox(
            children: [
              for (final automation in list)
                Builder(
                  key: ValueKey(automation.id),
                  builder: (context) {
                    final main = Semantics(
                      button: true,
                      container: true,
                      label: automation.name,
                      onTap: () => widget.onEdit(automation.id),
                      excludeSemantics: true,
                      child: _Pressable(
                        onTap: () => widget.onEdit(automation.id),
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(12 * k, 10 * k, 6 * k, 10 * k),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            spacing: 10 * k,
                            children: [
                              Padding(
                                padding: EdgeInsets.only(top: 2 * k),
                                child: TapIconView(TapIcon.alarmClock, size: 16 * k, color: c.brand),
                              ),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  spacing: 2 * k,
                                  children: [
                                    Text(
                                      automation.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TapText.sans(
                                        12.5357,
                                        height: 18.8036,
                                        weight: FontWeight.w500,
                                        color: c.fg,
                                      ),
                                    ),
                                    Text(
                                      [
                                        scheduleText(automation.schedule),
                                        automation.enabled && automation.nextRunAt != null
                                            ? '下次 ${whenText(automation.nextRunAt!, now)}'
                                            : '已暂停',
                                        ?projects.where((item) => item.id == automation.projectId).firstOrNull?.name,
                                        agentNameOf(automation.agent, _model.space.agents),
                                      ].join(' · '),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: small,
                                    ),
                                    if (automation.lastError != null || automation.lastRunAt != null)
                                      Text(
                                        automation.lastError != null
                                            ? '上次 ${whenText(automation.lastRunAt ?? now, now)}：${automation.lastError}'
                                            : '上次 ${whenText(automation.lastRunAt!, now)}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: automation.lastError != null
                                            ? small.copyWith(color: mix(c.warning, 0.75, c.fg))
                                            : small,
                                      ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                    final runAction = _TextAction(
                      label: '立即运行',
                      icon: TapIcon.play,
                      busy: _busy == automation.id,
                      onPressed: () => unawaited(_run(automation)),
                    );
                    // 開關（`input[role=switch]`）：獨立 44×40 透明熱區，與操作鈕隔開杜絕誤觸。
                    final switchControl = TouchHitPad(
                      minWidth: 44,
                      minHeight: 40,
                      child: FocusTap.builder(
                        onTap: () => unawaited(_toggle(automation, !automation.enabled)),
                        builder: (context, focused) => SwitchFocus(
                          on: focused,
                          child: Semantics(
                            container: true,
                            toggled: automation.enabled,
                            label: '${automation.name}：${automation.enabled ? '开着' : '已暂停'}',
                            onTap: () => unawaited(_toggle(automation, !automation.enabled)),
                            excludeSemantics: true,
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () => unawaited(_toggle(automation, !automation.enabled)),
                              child: Padding(
                                padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 6 * k),
                                child: TapSwitch(on: automation.enabled),
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                    if (narrow) {
                      return Padding(
                        padding: EdgeInsets.only(right: 6 * k),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              spacing: 6 * k,
                              children: [
                                Expanded(child: main),
                                switchControl,
                              ],
                            ),
                            PullUp(
                              by: 4 * k,
                              child: Padding(
                                padding: EdgeInsets.fromLTRB(4 * k, 0, 4 * k, 2 * k),
                                child: Row(
                                  mainAxisAlignment: MainAxisAlignment.end,
                                  spacing: 4 * k,
                                  children: [
                                    runAction,
                                    _TextAction(
                                      label: '编辑',
                                      color: c.fg2,
                                      onPressed: () => widget.onEdit(automation.id),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    }
                    return Padding(
                      padding: EdgeInsets.only(right: 6 * k),
                      child: Row(
                        spacing: 6 * k,
                        children: [
                          Expanded(child: main),
                          runAction,
                          switchControl,
                        ],
                      ),
                    );
                  },
                ),
            ],
          ),
        TapButton(label: '新建定时任务', icon: TapIcon.plus, iconSize: 16 * k, block: true, onPressed: widget.onNew),
      ],
    );
  }
}

/// 改開關時先換掉清單裡的那一項：照原本的值拼回 JSON。
Map<String, Object?> _raw(Automation automation) => {
  'id': automation.id,
  'name': automation.name,
  'projectId': automation.projectId,
  'agent': automation.agent,
  'prompt': automation.prompt,
  'args': automation.args,
  if (automation.mode != null) 'start': {'mode': automation.mode},
  'schedule': automation.schedule.toJson(),
  'timeZone': automation.timeZone,
  'worktree': automation.worktree,
  'quiet': automation.quiet,
  'enabled': automation.enabled,
  'lastRunAt': ?automation.lastRunAt,
  'lastError': ?automation.lastError,
  'nextRunAt': ?automation.nextRunAt,
};

const _days = [(1, '一'), (2, '二'), (3, '三'), (4, '四'), (5, '五'), (6, '六'), (7, '日')];

/// 新建或改一個定時任務。改既有的：選的馬上存，打字的離開輸入框或按回車存，頂上寫存到哪裡了。新建的：都填好了按「创建」。
/// 存好、刪掉、建立了以 `true` 收起這一頁（回到任務那一頁）。
class AutomationEditor extends StatefulWidget {
  const AutomationEditor({super.key, required this.model, this.automation, this.timeZone});

  final AutomationsModel model;
  final Automation? automation;

  /// 測試用：固定這台裝置的時區。
  final String? timeZone;

  @override
  State<AutomationEditor> createState() => _AutomationEditorState();
}

class _AutomationEditorState extends State<AutomationEditor> {
  late final _name = TextEditingController(text: widget.automation?.name ?? '');
  late final _prompt = TextEditingController(text: widget.automation?.prompt ?? '');
  late final _time = TextEditingController(text: _schedule.kind == 'interval' ? '' : _schedule.time);
  late final _hours = TextEditingController(text: _schedule.kind == 'interval' ? '${_schedule.hours}' : '');
  late Schedule _schedule = widget.automation?.schedule ?? const Schedule.daily('09:00');
  late String _projectId = widget.automation?.projectId ?? (_space.projects.firstOrNull?.id ?? '');
  late String _agent;
  late String _mode = widget.automation?.mode ?? 'auto';
  late bool _worktree = widget.automation?.worktree ?? true;
  late bool _quiet = widget.automation?.quiet ?? true;
  WorktreeBases? _bases;
  ({SaveState state, String text})? _status;
  var _confirmDelete = false;

  /// 改的那一個（照清單裡最新的：存好了、別處改了都跟著換）；新建時是 null。
  Automation? get _automation {
    final id = widget.automation?.id;
    if (id == null) return null;
    return _model.list.where((item) => item.id == id).firstOrNull ?? widget.automation;
  }

  ServerSpace get _space => widget.model.space;
  AutomationsModel get _model => widget.model;

  /// 列那台已安裝且具備已核對排程模式的 CLI。
  List<String> get _agents => [
    for (final item in _space.agents)
      if (item['available'] == true && item['id'] is String && canAutomate(item['id'] as String)) item['id'] as String,
  ];

  String get _zone => _automation?.timeZone ?? widget.timeZone ?? deviceTimeZone();

  @override
  void initState() {
    super.initState();
    _agent = _automation?.agent ?? (_agents.firstOrNull ?? clis.first.id);
    for (final controller in [_name, _prompt]) {
      controller.addListener(_typed);
    }
    _model.addListener(_typed);
    unawaited(_readBases());
    // 新建時照這台裝置的時區：問系統一次（iOS、macOS 的系統設定，網頁版問瀏覽器），問到了換上。
    if (_automation?.timeZone == null && widget.timeZone == null) {
      unawaited(
        loadDeviceTimeZone().then((_) {
          if (mounted) setState(() {});
        }),
      );
    }
  }

  @override
  void dispose() {
    _model.removeListener(_typed);
    for (final controller in [_name, _prompt, _time, _hours]) {
      controller.dispose();
    }
    super.dispose();
  }

  void _typed() => setState(() {});

  Future<void> _readBases() async {
    final id = _projectId;
    if (id.isEmpty) return;
    try {
      final json = await _space.api.get<Map<String, dynamic>>('/projects/${Uri.encodeComponent(id)}/worktree/bases');
      if (mounted && id == _projectId) setState(() => _bases = WorktreeBases.fromJson(json));
    } on ApiError {
      // 讀不到：當成不是倉庫。
    }
  }

  bool get _repo => _bases?.usable ?? false;

  List<String> _args(String agent, String mode) => startArgs(agent, StartOptions(mode: mode));

  /// 改既有的：改了就存。
  Future<void> _save(Map<String, Object?> patch) async {
    final automation = _automation;
    if (automation == null) return;
    setState(() => _status = (state: SaveState.saving, text: '正在保存…'));
    try {
      await _model.update(automation.id, patch);
      if (mounted) setState(() => _status = (state: SaveState.ok, text: '已保存'));
    } on ApiError catch (failure) {
      if (mounted) setState(() => _status = (state: SaveState.error, text: '保存失败：${failure.message}'));
    }
  }

  void _changeSchedule(Schedule next) {
    setState(() => _schedule = next);
    final broken =
        (next.kind != 'interval' && timeProblem(next.time) != null) || (next.kind == 'weekly' && next.days.isEmpty);
    // 離開輸入框時沒改就不存（每隔幾小時改了才從現在重新算起）。
    if (!broken && next != _automation?.schedule) unawaited(_save({'schedule': next.toJson()}));
  }

  /// 換「多久跑一次」：沿用寫好的時間。
  void _kind(String kind) {
    final time = _schedule.kind == 'interval' ? '' : _schedule.time;
    final fallback = time.isEmpty ? '09:00' : time;
    final next = switch (kind) {
      'interval' => const Schedule.interval(6),
      'weekly' => Schedule.weekly(const [1, 2, 3, 4, 5], fallback),
      _ => Schedule.daily(fallback),
    };
    if (next.kind == 'interval') {
      _hours.text = '${next.hours}';
    } else {
      _time.text = next.time;
    }
    _changeSchedule(next);
  }

  /// 時間或小時數的欄位：打字時只改這一頁，離開輸入框或按回車才存。
  Schedule get _typedSchedule => _schedule.kind == 'interval'
      ? Schedule.interval(int.tryParse(_hours.text.trim()) ?? 0)
      : _schedule.kind == 'weekly'
      ? Schedule.weekly(_schedule.days, _time.text.trim())
      : Schedule.daily(_time.text.trim());

  Future<void> _create() async {
    final problem = _problem;
    if (problem != null) return;
    setState(() => _status = (state: SaveState.saving, text: '正在创建…'));
    try {
      final created = Automation.fromJson(
        await _space.api.post<Map<String, dynamic>>('/automations', {
          'name': _name.text.trim(),
          'prompt': _prompt.text,
          'projectId': _projectId,
          'agent': _agent,
          'args': _args(_agent, _mode),
          'start': {'mode': _mode},
          'schedule': _typedSchedule.toJson(),
          'timeZone': _zone,
          'worktree': _repo && _worktree,
          'quiet': _quiet,
          'enabled': true,
        }),
      );
      _model.put(created);
      if (mounted) Navigator.of(context).pop(true);
    } on ApiError catch (failure) {
      if (mounted) setState(() => _status = (state: SaveState.error, text: failure.message));
    }
  }

  Future<void> _delete() async {
    final automation = _automation!;
    try {
      await _space.api.delete<Object?>(_model.path(automation.id));
      _model.drop(automation.id);
      if (mounted) Navigator.of(context).pop(true);
    } on ApiError catch (failure) {
      if (mounted) setState(() => _status = (state: SaveState.error, text: failure.message));
    }
  }

  String? get _problem => !canAutomate(_agent) || _agents.isEmpty
      ? '请选择支持定时任务的 CLI'
      : automationProblem(name: _name.text, prompt: _prompt.text, projectId: _projectId, schedule: _typedSchedule);

  void _pickProject(BuildContext anchor) {
    final rect = overlayRect(anchor);
    showContextMenu(
      anchor,
      x: rect.left,
      y: rect.bottom + 4,
      flipY: rect.top - 4,
      dropdown: true,
      items: [
        for (final project in _space.projects)
          MenuEntry(
            id: project.id,
            label: project.name,
            icon: TapIcon.folder,
            run: () {
              setState(() {
                _projectId = project.id;
                _bases = null;
              });
              unawaited(_readBases());
            },
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final automation = _automation;
    final agents = _agents;
    final modes = automationModesOf(_agent);
    if (modes.isEmpty || agents.isEmpty) {
      return const DocScroll(
        top: 14,
        children: [
          FormNote([('执行机器尚未安装支持定时任务的 CLI。', false)]),
        ],
      );
    }
    final mode = modes.any((item) => item.value == _mode) ? _mode : modes.first.value;
    final status = _status;
    final busy = status?.state == SaveState.saving;
    final label = TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2);
    Widget group(String title, List<Widget> children) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6 * k,
      children: [
        ExcludeSemantics(child: Text(title, style: label)),
        ...children,
      ],
    );
    final project = _space.projects.where((item) => item.id == _projectId).firstOrNull;
    final problem = _problem;
    return DocScroll(
      top: 14,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 14 * k,
          children: [
            if (automation != null)
              StatusLine(state: status?.state ?? SaveState.idle, text: status?.text ?? '更改自动保存')
            else if (status?.state == SaveState.error)
              FormError(status!.text),
            _BlurField(
              onBlur: () {
                final name = _name.text.trim();
                if (automation != null && name.isNotEmpty && name != automation.name) unawaited(_save({'name': name}));
              },
              child: LabeledField(
                label: '名称',
                controller: _name,
                maxLength: 60,
                placeholder: '例如：每天早上巡检',
                onSubmitted: (_) => FocusManager.instance.primaryFocus?.unfocus(),
              ),
            ),
            _BlurField(
              onBlur: () {
                final prompt = _prompt.text;
                if (automation != null && prompt.trim().isNotEmpty && prompt != automation.prompt) {
                  unawaited(_save({'prompt': prompt}));
                }
              },
              child: LabeledField(
                label: '要它做什么',
                controller: _prompt,
                lines: 5,
                // 名稱的 gap 6 加輸入框的 margin-top 6（.dispatch-input）。
                gap: 12,
                placeholder: '例如：跑一遍全部测试和预览，有失败的找出原因并修好，最后写一段总结',
              ),
            ),
            group('时间', [
              SettingsSeg<String>(
                label: '多久跑一次',
                value: _schedule.kind,
                stretch: true,
                options: const [('daily', '每天'), ('weekly', '每周'), ('interval', '每隔几小时')],
                onChanged: _kind,
              ),
            ]),
            if (_schedule.kind == 'weekly')
              PullUp(
                by: 6 * k,
                child: Semantics(
                  container: true,
                  explicitChildNodes: true,
                  child: Wrap(
                    spacing: 6 * k,
                    runSpacing: 6 * k,
                    children: [
                      for (final (day, name) in _days)
                        _DayChip(
                          label: '周$name',
                          on: _schedule.days.contains(day),
                          onTap: () {
                            final on = _schedule.days.contains(day);
                            _changeSchedule(
                              Schedule.weekly(
                                on
                                    ? [
                                        for (final item in _schedule.days)
                                          if (item != day) item,
                                      ]
                                    : ([..._schedule.days, day]..sort()),
                                _schedule.time,
                              ),
                            );
                          },
                        ),
                    ],
                  ),
                ),
              ),
            if (_schedule.kind == 'interval')
              _BlurField(
                onBlur: () => _changeSchedule(_typedSchedule),
                // 跟「几点」同一種框（`.auto-editor input[type='number']`）：40 高、圓角 10。
                child: LabeledField(
                  label: '每隔几小时',
                  controller: _hours,
                  keyboard: TextInputType.number,
                  gap: 12,
                  height: 40 * k,
                  radius: TapSizes.radiusMd * k,
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => FocusManager.instance.primaryFocus?.unfocus(),
                ),
              )
            else
              // 「几点」：點了浮出跟 iOS 系統一樣的時間滾輪（網頁端在 iPhone 上是系統的時間選擇），轉動時只改這一頁，
              // 收起滾輪才存（網頁端離開欄位時存）。
              TimeField(
                label: '几点',
                value: _time.text,
                onChanged: (time) => setState(() => _time.text = time),
                onDone: () => _changeSchedule(_typedSchedule),
              ),
            Text('照 $_zone 的时间；执行内核离线期间错过的任务会在恢复后补跑一次。', style: _note(context)),
            if (automation != null)
              group('所属项目', [
                Container(
                  padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 9 * k),
                  decoration: BoxDecoration(
                    color: c.surface,
                    border: Border.all(color: c.border, width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                  ),
                  child: Row(
                    spacing: 8 * k,
                    children: [
                      TapIconView(TapIcon.folder, size: 14 * k, color: c.mutedFg),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 1 * k,
                          children: [
                            Text(
                              project?.name ?? '未知项目',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(12.5357, height: 18.0, weight: FontWeight.w500, color: c.fg),
                            ),
                            if (project != null && project.path.isNotEmpty)
                              Text(
                                project.path,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TapText.mono(10.6786, height: 15.5, color: c.mutedFg),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ])
            else if (_space.projects.length > 1)
              group('项目', [
                Builder(
                  builder: (context) => FocusTap(
                    onTap: () => _pickProject(context),
                    radius: TapSizes.radiusMd * k,
                    unit: k,
                    child: Semantics(
                      container: true,
                      button: true,
                      label: '项目',
                      value: project?.name ?? '',
                      excludeSemantics: true,
                      onTap: () => _pickProject(context),
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => _pickProject(context),
                        child: Container(
                          height: 40 * k,
                          padding: EdgeInsets.symmetric(horizontal: 12 * k),
                          decoration: BoxDecoration(
                            color: c.bg,
                            border: Border.all(color: c.border, width: k),
                            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  project?.name ?? '',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TapText.sans(13, height: 19.5, color: c.fg),
                                ),
                              ),
                              TapIconView(TapIcon.chevronDown, size: 14 * k, color: c.mutedFg),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ]),
            if (agents.length > 1)
              group('用哪个 CLI', [
                SettingsSeg<String>(
                  label: '用哪个 CLI',
                  value: _agent,
                  stretch: true,
                  options: [for (final id in agents) (id, agentNameOf(id, _space.agents))],
                  onChanged: (next) {
                    final nextMode = automationModesOf(next).first.value;
                    setState(() {
                      _agent = next;
                      _mode = nextMode;
                    });
                    unawaited(
                      _save({
                        'agent': next,
                        'args': _args(next, nextMode),
                        'start': {'mode': nextMode},
                      }),
                    );
                  },
                ),
              ]),
            group('审批模式', [
              SettingsSeg<String>(
                label: '审批模式',
                value: mode,
                stretch: true,
                options: [for (final item in modes) (item.value, item.label)],
                onChanged: (next) {
                  setState(() => _mode = next);
                  unawaited(
                    _save({
                      'args': _args(_agent, next),
                      'start': {'mode': next},
                    }),
                  );
                },
              ),
              Text(
                modeNote(_agent, mode),
                style: TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: c.mutedFg),
              ),
            ]),
            SettingsCard(
              children: [
                if (_repo)
                  SettingSwitch(
                    title: '在自己的 worktree 里做',
                    note: _worktree ? '不碰你的工作区，有改动的话在收件箱里看、合并' : '直接在项目目录里改',
                    value: _worktree,
                    onChanged: (next) {
                      setState(() => _worktree = next);
                      unawaited(_save({'worktree': next}));
                    },
                  )
                else
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 10 * k),
                    child: Text(
                      '这个项目不是有提交的 git 仓库，会在项目目录里做',
                      style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
                    ),
                  ),
                SettingSwitch(
                  title: '没有发现时自动归档',
                  note: '请它没事时只回「无需处理」，这样的结果不进收件箱',
                  value: _quiet,
                  onChanged: (next) {
                    setState(() => _quiet = next);
                    unawaited(_save({'quiet': next}));
                  },
                ),
                if (automation != null)
                  SettingSwitch(
                    title: '开着',
                    note: automation.enabled ? '照排的时间跑' : '已暂停，不会自己跑',
                    value: automation.enabled,
                    onChanged: (next) => unawaited(_save({'enabled': next})),
                  ),
              ],
            ),
            if (automation == null) ...[
              if (problem != null) Text(problem, style: _note(context)),
              TapButton(
                label: '创建',
                icon: TapIcon.alarmClock,
                iconSize: 16 * k,
                primary: true,
                block: true,
                spin: busy,
                onPressed: problem != null || busy ? null : () => unawaited(_create()),
              ),
            ] else
              Container(
                padding: EdgeInsets.only(top: 6 * k),
                decoration: BoxDecoration(
                  border: Border(
                    top: BorderSide(color: c.border, width: k),
                  ),
                ),
                child: _confirmDelete
                    ? Wrap(
                        spacing: 8 * k,
                        runSpacing: 8 * k,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            '删除「${automation.name}」？跑出来的会话照样留着。',
                            style: TapText.sans(12.0714, height: 18.1071, color: c.fg2),
                          ),
                          TapButton(label: '取消', onPressed: () => setState(() => _confirmDelete = false)),
                          _ArmedDelete(onPressed: () => unawaited(_delete())),
                        ],
                      )
                    : Align(
                        alignment: Alignment.centerLeft,
                        child: _TextAction(
                          label: '删除定时任务…',
                          icon: TapIcon.trash2,
                          color: c.destructive,
                          onPressed: () => setState(() => _confirmDelete = true),
                        ),
                      ),
              ),
          ],
        ),
      ],
    );
  }
}

/// 離開輸入框時呼叫 [onBlur]（網頁端的 onBlur）：包住輸入框，看它的焦點。
class _BlurField extends StatelessWidget {
  const _BlurField({required this.onBlur, required this.child});

  final VoidCallback onBlur;
  final Widget child;

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    includeSemantics: false,
    onFocusChange: (focused) {
      if (!focused) onBlur();
    },
    child: child,
  );
}

/// 每週哪幾天的一顆（`.auto-days button`）：膠囊形、1 的框，選了是品牌色的淡底與字；觸控時 36 高、滑鼠 32，至少 44×縮放寬。
class _DayChip extends StatelessWidget {
  const _DayChip({required this.label, required this.on, required this.onTap});

  final String label;
  final bool on;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return FocusTap(
      onTap: onTap,
      radius: TapSizes.radiusPill,
      unit: k,
      child: Semantics(
        button: true,
        container: true,
        toggled: on,
        label: label,
        onTap: onTap,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: AnimatedContainer(
            duration: TapMotion.fast,
            constraints: BoxConstraints(minWidth: 44 * 13 / 14, minHeight: UiScale.touchOf(context) ? 36 : 32 * k),
            padding: EdgeInsets.symmetric(horizontal: 10 * k),
            decoration: BoxDecoration(
              color: on ? c.brandSoft : null,
              border: Border.all(color: on ? mix(c.brand, 0.55, c.border) : c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusPill),
            ),
            // 照字的寬度（不撐滿那一排），上下置中。
            child: Center(
              widthFactor: 1,
              child: Text(
                label,
                style: TapText.sans(
                  11.6071,
                  height: 17.4107,
                  weight: on ? FontWeight.w500 : FontWeight.w400,
                  color: on ? c.brand : c.fg2,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 確認刪除的「删除」（`.button.is-danger` 加 ArmedButton）：出現後 0.6 秒內按不下。
class _ArmedDelete extends StatefulWidget {
  const _ArmedDelete({required this.onPressed});

  final VoidCallback onPressed;

  @override
  State<_ArmedDelete> createState() => _ArmedDeleteState();
}

class _ArmedDeleteState extends State<_ArmedDelete> {
  var _armed = false;
  var _down = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _armed = true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final red = _down ? mix(c.destructiveFill, 0.86, c.bg) : c.destructiveFill;
    return FocusTap(
      onTap: _armed ? widget.onPressed : null,
      radius: TapSizes.radiusSm * k,
      unit: k,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        button: true,
        container: true,
        enabled: _armed,
        label: '删除',
        onTap: _armed ? widget.onPressed : null,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: _armed ? (_) => setState(() => _down = true) : null,
          onTapUp: (_) => setState(() => _down = false),
          onTapCancel: () => setState(() => _down = false),
          onTap: _armed ? widget.onPressed : null,
          child: AnimatedOpacity(
            duration: TapMotion.normal,
            opacity: _armed ? 1 : 0.4,
            // 主題的掛勾樣式（`.button.is-danger`）。
            child: PartButton(
              variants: const {'danger-fill'},
              disabled: !_armed,
              active: _down,
              box: BoxDecoration(color: red, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
              foreground: const Color(0xffffffff),
              scale: k,
              builder: (context, decoration, part, ink) => Container(
                height: UiScale.touchOf(context) ? 42 : 34 * desktopPx,
                padding: EdgeInsets.symmetric(horizontal: 14 * k),
                alignment: Alignment.center,
                decoration: decoration,
                child: Text(
                  PartText.text(part, TapType.buttonCase.apply('删除')),
                  style: PartText.style(
                    part,
                    TapText.sans(
                      12.5357,
                      height: 18.8036,
                      weight: TapType.button,
                      letterSpacing: noSpacing,
                      color: ink,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
