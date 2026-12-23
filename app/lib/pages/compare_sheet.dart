// 「比较方案」：同時做的幾個方案放在一起看——各用哪個 CLI、做到哪裡、改了幾個檔案與加減幾行（從 base 開出來之後，還沒
// 提交的也算），以及「打开」「看改动」「采用这个方案…」（合併回 base，沿用 worktree 的合併畫面）、「删除…」（不要的方案連
// worktree 一起清掉）。有統籌會話時它排在最上面：各方案做完後由它比較、吸收各自的長處，做出最終版本（「采用最终版本…」）。
// 對應 web/src/CompareSheet.tsx 的 CompareSheets 與 PlanCard，樣式照 plans.css；數字照網頁端量的（app/tool/spec/pages.mjs
// 的 compare 情境：手機 402×874 一欄，電腦的對話框 760 寬、並排）。狀態列的「方案 A」在 session/status_row.dart 的 PlanChip。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../logic/agent_kinds.dart' show agentNameOf;
import '../logic/diff.dart';
import '../logic/dispatch.dart' show changeTotals;
import '../logic/format.dart' show RowTone;
import '../logic/git.dart' show BranchChanges, GitFile;
import '../logic/plans.dart';
import '../logic/title.dart';
import '../logic/worktree.dart';
import '../state/git_runner.dart' show gitBase, gitGet;
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/agent_icon.dart';
import '../ui/agent_pages.dart' show CardFrame, DocScroll;
import '../ui/controls.dart';
import '../ui/form.dart' show FormNote, RadioDot, cssPx, hitOf;
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/sheet.dart';
import '../ui/toast.dart';
import '../ui/ui_scale.dart';
import 'session/diff_view.dart';
import 'worktree_sheets.dart' show showWorktreeSheet;

/// 每個方案列出幾個檔案（其餘寫「还有 N 个文件」）。
const _filesShown = 4;

/// 打開「比较方案」：[group] 是那一組的 compare.id，[activeId] 是正在看的會話（那一張寫「正在看」）。
/// - [onOpen] 打開那個方案的會話（先收起本頁）；
/// - [onChanges] 打開並切至它的「改动」（先收起本頁）；
/// - 單個檔案與衝突檔案可直接在比較頁上方疊開 Diff，關閉後停留在原頁；
/// - 刪除落選方案停留在本頁就地刷新；
/// - 傳入 [workspace] 時，「采用…」提供「合并后一并清理其余 N 个方案的 worktree」選項。
Future<void> showCompareSheet(
  BuildContext context, {
  Workspace? workspace,
  required ServerSpace space,
  required String group,
  required String? Function() activeId,
  required ValueChanged<String> onOpen,
  required ValueChanged<String> onChanges,
  required void Function(String id, WorktreeKind kind) onWorktree,
}) {
  final host = context;
  return showSheet<void>(
    context,
    title: '比较方案',
    wide: true,
    builder: (context) => CompareSheet(
      workspace: workspace,
      space: space,
      group: group,
      activeId: activeId(),
      onOpen: onOpen,
      onChanges: onChanges,
      onWorktree: onWorktree,
      onHostToast: (text, {({String label, VoidCallback run})? action}) {
        if (!host.mounted) return;
        showToast(host, text, success: true, duration: const Duration(seconds: 8), close: '关闭提示', action: action);
      },
      onHostRemoveWorktree: workspace == null
          ? null
          : (id) {
              if (!host.mounted) return;
              unawaited(showWorktreeSheet(host, workspace: workspace, sessionId: id, kind: WorktreeKind.remove));
            },
    ),
  );
}

class CompareSheet extends StatefulWidget {
  const CompareSheet({
    super.key,
    this.workspace,
    required this.space,
    required this.group,
    required this.activeId,
    required this.onOpen,
    required this.onChanges,
    required this.onWorktree,
    this.onHostToast,
    this.onHostRemoveWorktree,
  });

  final Workspace? workspace;
  final ServerSpace space;
  final String group;
  final String? activeId;
  final ValueChanged<String> onOpen;
  final ValueChanged<String> onChanges;
  final void Function(String id, WorktreeKind kind) onWorktree;
  final void Function(String text, {({String label, VoidCallback run})? action})? onHostToast;
  final ValueChanged<String>? onHostRemoveWorktree;

  @override
  State<CompareSheet> createState() => _CompareSheetState();
}

class _CompareSheetState extends State<CompareSheet> {
  Timer? _tick;
  var _closed = false;

  @override
  void initState() {
    super.initState();
    widget.space.addListener(_changed);
    // 「工作中 · 2 分钟」每半分鐘重算。
    _tick = Timer.periodic(const Duration(seconds: 30), (_) => _changed());
  }

  @override
  void dispose() {
    widget.space.removeListener(_changed);
    _tick?.cancel();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  /// 先收起這一頁再做（網頁端的 closeCompare 加上動作）。
  void _then(VoidCallback action) {
    if (_closed) return;
    _closed = true;
    Navigator.of(context).pop();
    action();
  }

  /// 直接在比較頁上方疊開單檔 Diff，返回後停留在比較頁。
  void _openFileDiff(Session session, String path) {
    unawaited(_showCompareDiffSheet(context, space: widget.space, session: session, path: path));
  }

  /// 刪除落選方案：不收起比較頁，確認刪除後停留在本頁就地刷新。
  Future<void> _removePlan(Session session) async {
    final workspace = widget.workspace;
    if (workspace == null) {
      widget.onWorktree(session.id, WorktreeKind.remove);
      return;
    }
    await showWorktreeSheet(context, workspace: workspace, sessionId: session.id, kind: WorktreeKind.remove);
    if (mounted) unawaited(widget.space.refresh());
  }

  /// 採用方案：傳入 workspace 時開啟帶「一併清理其餘方案」與衝突直開 Diff 的確認框。
  void _adoptPlan(Session session, List<Session> allGroupSessions) {
    final workspace = widget.workspace;
    if (workspace == null) {
      _then(() => widget.onWorktree(session.id, WorktreeKind.merge));
      return;
    }
    final others = [
      for (final other in allGroupSessions)
        if (other.id != session.id && liveWorktree(other) != null) other,
    ];
    unawaited(
      _showCompareAdoptSheet(
        context,
        workspace: workspace,
        space: widget.space,
        session: session,
        others: others,
        onDone: (text, {required bool removeNext}) {
          if (mounted && !_closed) {
            _closed = true;
            Navigator.of(context).pop();
          }
          final remove = widget.onHostRemoveWorktree;
          widget.onHostToast?.call(
            text,
            action: removeNext && remove != null ? (label: '删除 worktree…', run: () => remove(session.id)) : null,
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final sessions = widget.space.sessions;
    final plans = planGroup(sessions, widget.group, widget.activeId);
    final lead = groupLead(sessions, widget.group, widget.activeId);
    // 這一組都不在了（刪掉、隱藏）：這一頁自己收起來。
    if (plans.isEmpty && lead == null) {
      if (!_closed) {
        _closed = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) Navigator.of(context).maybePop();
        });
      }
      return const SizedBox.shrink();
    }
    final groupAll = <Session>[?lead, ...plans];
    final base = compareBase(groupAll);
    Widget card(Session session) => _PlanCard(
      key: ValueKey(session.id),
      space: widget.space,
      session: session,
      current: session.id == widget.activeId,
      onOpen: () => _then(() => widget.onOpen(session.id)),
      onChanges: () => _then(() => widget.onChanges(session.id)),
      onFileDiff: (path) => _openFileDiff(session, path),
      onWorktree: (kind) {
        if (kind == WorktreeKind.remove) {
          unawaited(_removePlan(session));
        } else {
          _adoptPlan(session, groupAll);
        }
      },
    );
    return DocScroll(
      top: 14,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12 * k,
          children: [
            Text(
              '同一句话，${plans.length} 个方案各在自己的 worktree 里做。'
              '${lead != null ? '统筹会话在各方案做完后比较它们、吸收各自的长处，做出最终版本；满意就把它合并回$base。也可以直接挑一个方案合并。' : '挑一个合并回$base，其他的可以删除。'}',
              style: TapText.sans(12.0714, height: 19.3143, color: c.mutedFg),
            ),
            // `.compare-grid`：放得下幾欄就並排幾欄（每欄至少 210），空的欄收掉；統籌的那張在格線外面獨佔一列（`.compare-cards`）；
            // 同一列的卡片一樣高。
            LayoutBuilder(
              builder: (context, box) {
                final gap = 10 * k;
                final columns = compareColumns(box.maxWidth, plans.length, min: 210 * k, gap: gap);
                final width = (box.maxWidth - gap * (columns - 1)) / columns;
                // 卡片的按鈕靠底（Spacer），每一列都要給定高度：照最高的那張（IntrinsicHeight）。
                final rows = <Widget>[
                  if (lead != null) IntrinsicHeight(child: card(lead)),
                  for (var start = 0; start < plans.length; start += columns)
                    IntrinsicHeight(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: gap,
                        children: [
                          for (final session in plans.skip(start).take(columns))
                            SizedBox(width: width, child: card(session)),
                        ],
                      ),
                    ),
                ];
                return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: gap, children: rows);
              },
            ),
          ],
        ),
      ],
    );
  }
}

/// 一個方案（或統籌）的卡片（`.cmp-card`）。
class _PlanCard extends StatefulWidget {
  const _PlanCard({
    super.key,
    required this.space,
    required this.session,
    required this.current,
    required this.onOpen,
    required this.onChanges,
    required this.onFileDiff,
    required this.onWorktree,
  });

  final ServerSpace space;
  final Session session;

  /// 正在看的那一個：框是淡品牌色，右上寫「正在看」。
  final bool current;
  final VoidCallback onOpen;
  final VoidCallback onChanges;
  final ValueChanged<String> onFileDiff;
  final ValueChanged<WorktreeKind> onWorktree;

  @override
  State<_PlanCard> createState() => _PlanCardState();
}

class _PlanCardState extends State<_PlanCard> {
  BranchChanges? _changes;
  String? _error;
  var _reading = false;
  Timer? _poll;
  String? _followedId;

  /// 上一次讀的時候會話的樣子：變了（開始做、做完了）就重新讀（僅舊後端降級輪詢用）。
  String _stage = '';

  var _starting = false;
  var _problem = '';
  var _showAllFiles = false;

  Session get _session => widget.session;
  bool get _useWs => widget.space.wsWorktreeChanges;

  @override
  void initState() {
    super.initState();
    _syncWatch();
    _refresh();
  }

  @override
  void didUpdateWidget(_PlanCard old) {
    super.didUpdateWidget(old);
    if (old.space != widget.space || old.session.id != widget.session.id) {
      _unwatch(old.space);
      _syncWatch();
    } else if (_followedId == null && _useWs && liveWorktree(_session) != null) {
      _syncWatch();
    }
    _refresh();
  }

  @override
  void dispose() {
    _unwatch(widget.space);
    _poll?.cancel();
    super.dispose();
  }

  void _syncWatch() {
    if (!_useWs || liveWorktree(_session) == null) return;
    if (_followedId == _session.id) return;
    _followedId = _session.id;
    widget.space.listen(_onEvent);
    widget.space.onReady(_sendFollow);
    _sendFollow();
  }

  void _sendFollow() {
    final id = _followedId;
    if (mounted && id != null && _useWs) {
      widget.space.send({'type': 'follow', 'id': id, 'worktree': true});
    }
  }

  void _unwatch(ServerSpace space) {
    final id = _followedId;
    if (id == null) return;
    _followedId = null;
    space.unlisten(_onEvent);
    space.offReady(_sendFollow);
    space.send({'type': 'unfollow', 'id': id, 'worktree': true});
  }

  void _onEvent(Map<String, dynamic> message) {
    if (!mounted ||
        message['type'] != 'worktree-changes' ||
        message['id'] != _session.id ||
        message['changes'] is! Map) {
      return;
    }
    _poll?.cancel();
    _poll = null;
    setState(() {
      _changes = BranchChanges.fromJson((message['changes'] as Map).cast<String, dynamic>());
      _error = null;
    });
  }

  bool get _working {
    final state = _session.cli?.state;
    return _session.status == 'running' && (state == 'busy' || state == 'background');
  }

  void _refresh() {
    if (liveWorktree(_session) == null) return;
    if (_useWs) {
      _poll?.cancel();
      _poll = null;
      return;
    }
    final cli = _session.cli;
    final stage = '${_session.status}:${cli?.state ?? ''}:${cli?.since ?? ''}';
    if (stage != _stage) {
      _stage = stage;
      unawaited(_read());
    }
    // CLI 在工作時每 5 秒重讀（舊後端降級；支援 wsWorktreeChanges 時由 inotify 事件推送）。
    if (_working && _poll == null) {
      _poll = Timer.periodic(const Duration(seconds: 5), (_) => unawaited(_read()));
    } else if (!_working && _poll != null) {
      _poll!.cancel();
      _poll = null;
    }
  }

  Future<void> _read() async {
    if (_reading) return;
    _reading = true;
    try {
      final json = await widget.space.api.get<Map<String, dynamic>>(
        '/sessions/${Uri.encodeComponent(_session.id)}/worktree/changes',
      );
      if (mounted) {
        setState(() {
          _changes = BranchChanges.fromJson(json);
          _error = null;
        });
      }
    } on ApiError catch (failure) {
      if (mounted) setState(() => _error = failure.message);
    } finally {
      _reading = false;
    }
  }

  /// 「现在开始统筹」：不等各方案做完，現在就把統籌會話等著的那段話排進它的佇列。
  Future<void> _start() async {
    setState(() {
      _starting = true;
      _problem = '';
    });
    try {
      await widget.space.api.post<Object?>('/sessions/${Uri.encodeComponent(_session.id)}/brief');
    } on ApiError catch (failure) {
      if (mounted) setState(() => _problem = failure.message);
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final session = _session;
    final compare = session.compare;
    final leading = compare?.lead ?? false;
    final letter = leading ? '统' : (compare?.plan ?? '');
    final waiting = leading && (compare?.brief ?? '').isNotEmpty && session.status == 'running';
    final worktree = liveWorktree(session);
    final state = planState(session, clock.now().millisecondsSinceEpoch);
    final title = displayTitle(session);
    final data = worktree != null ? _changes : null;
    final totals = data != null ? changeTotals(data) : null;
    final muted = c.mutedFg;
    final tone = waiting ? RowTone.attention : state.tone;
    final stateColor = switch (tone) {
      RowTone.busy => c.brand,
      RowTone.done => c.fg2,
      RowTone.attention => mix(c.warning, 0.75, c.fg),
      RowTone.idle => muted,
    };
    final small = TapText.sans(11.1429, height: 16.7143, color: muted);
    Widget changes() {
      if (_error case final error?) return _Note(text: error);
      if (data == null || totals == null) return const _Note(text: '正在读取改动…', spin: true);
      if (totals.files == 0) return _Note(text: leading ? '还没有做出最终版本' : '还没有改动');
      final add = TextStyle(color: c.success, fontWeight: tapWeight(FontWeight.w500));
      final del = TextStyle(color: c.destructive, fontWeight: tapWeight(FontWeight.w500));
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // `.cmp-totals`：一行排不下時換行（行距 2、字間 7），照基線對齊；下面留 4。
          Padding(
            padding: EdgeInsets.only(bottom: 4 * k),
            child: Wrap(
              spacing: 7 * k,
              runSpacing: 2 * k,
              crossAxisAlignment: WrapCrossAlignment.end,
              children: [
                Text(
                  '改了 ${totals.files}${data.truncated ? '+' : ''} 个文件',
                  style: TapText.sans(12.0714, height: 18.1071, color: c.fg),
                ),
                if (totals.added > 0)
                  Text('+${totals.added}', style: TapText.sans(12.0714, height: 18.1071).merge(add)),
                if (totals.removed > 0)
                  Text('−${totals.removed}', style: TapText.sans(12.0714, height: 18.1071).merge(del)),
                Text(
                  data.commits > 0 ? '${data.commits} 个提交' : '还没提交',
                  style: TapText.sans(10.6786, height: 16.0179, color: muted),
                ),
              ],
            ),
          ),
          // `.cmp-files`：一列一個檔案，路徑放不下時截掉，加減行數靠右；點擊直接疊開該檔 Diff，關閉停在比較頁。
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 2 * k,
            children: [
              for (final file in _showAllFiles ? data.files : data.files.take(_filesShown))
                _FileDiffRow(file: file, small: small, add: add, del: del, onTap: () => widget.onFileDiff(file.path)),
              if (data.files.length > _filesShown)
                _MoreFilesToggle(
                  label: _showAllFiles
                      ? '收起其余 ${data.files.length - _filesShown} 个文件'
                      : '还有 ${data.files.length - _filesShown}${data.truncated ? '+' : ''} 个文件',
                  style: small,
                  onTap: () => setState(() => _showAllFiles = !_showAllFiles),
                ),
            ],
          ),
        ],
      );
    }

    final border = leading
        ? mix(c.brand, 0.30, c.border)
        : widget.current
        ? mix(c.brand, 0.45, c.border)
        : c.border;
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6 * k,
      children: [
        // `.cmp-head`：字母、CLI 的圖示與名稱，正在看的右邊寫「正在看」。
        Row(
          spacing: 7 * k,
          children: [
            ExcludeSemantics(
              child: Container(
                width: 22 * 13 / 14,
                height: 22 * 13 / 14,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: leading ? c.brandFill : c.brandSoft,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                ),
                child: Text(
                  letter,
                  style: TapText.sans(
                    11.6071,
                    height: 17.4107,
                    weight: FontWeight.w600,
                    color: leading ? c.brandFg : c.brand,
                  ),
                ),
              ),
            ),
            AgentIcon(session.agent, size: 15 * k),
            Expanded(
              child: Text(
                agentNameOf(session.agent, widget.space.agents),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.fg),
              ),
            ),
            if (widget.current) Text('正在看', style: TapText.sans(10.6786, height: 16.0179, color: muted)),
          ],
        ),
        Text(waiting ? '等各方案做完，会自动开始统筹' : state.text, style: TapText.sans(11.1429, height: 16.7143, color: stateColor)),
        if (!leading)
          Text(
            title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TapText.sans(12.0714, height: 18.1071, color: c.fg),
          ),
        if (waiting)
          Wrap(
            spacing: 8 * k,
            runSpacing: 8 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TapButton(
                label: '现在开始统筹',
                icon: TapIcon.play,
                iconSize: 13 * k,
                small: true,
                spin: _starting,
                onPressed: _starting ? null : () => unawaited(_start()),
              ),
              if (_problem.isNotEmpty)
                Text(_problem, style: TapText.sans(11.1429, height: 16.7143, color: c.destructive)),
            ],
          ),
        if (worktree != null)
          Row(
            spacing: 4 * k,
            children: [
              TapIconView(TapIcon.gitBranch, size: 12 * k, color: muted),
              Expanded(
                child: Text(
                  worktree.branch,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.mono(11.1429, height: 16.7143, color: muted),
                ),
              ),
            ],
          )
        else
          Text('worktree 已经删除', style: small),
        if (worktree != null)
          Container(
            padding: EdgeInsets.only(top: 8 * k),
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(color: c.border, width: k),
              ),
            ),
            child: changes(),
          ),
        // 按鈕對齊在卡片底部（並排時各個方案的按鈕在同一高度，`.cmp-actions` 的 margin-top: auto）：剩下的高度給這一塊、
        // 按鈕靠下（用 Spacer 的話它自己也算一項，上下多出兩個間距）。
        Expanded(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.end,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: EdgeInsets.only(top: 6 * k),
                child: Row(
                  spacing: 6 * k,
                  children: [
                    TapButton(label: '打开', small: true, onPressed: widget.onOpen),
                    TapButton(label: '看改动', small: true, onPressed: (totals?.files ?? 0) > 0 ? widget.onChanges : null),
                    const Spacer(),
                    if (worktree != null)
                      TapTextButton(
                        label: '删除…',
                        icon: TapIcon.folderX,
                        iconSize: 14 * k,
                        height: hitOf(context),
                        color: muted,
                        onPressed: () => widget.onWorktree(WorktreeKind.remove),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        if (worktree != null)
          TapButton(
            label: leading ? '采用最终版本…' : '采用这个方案…',
            icon: TapIcon.gitMerge,
            iconSize: 14 * k,
            small: true,
            primary: true,
            block: true,
            onPressed: () => widget.onWorktree(WorktreeKind.merge),
          ),
      ],
    );
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: leading ? '统筹' : '方案 $letter',
      child: !leading && !widget.current
          ? CardFrame(padding: EdgeInsets.all(12 * k), child: body)
          : Container(
              padding: EdgeInsets.all(12 * k),
              decoration: BoxDecoration(
                color: leading ? mix(c.brand, 0.04, c.panelBg) : c.panelBg,
                border: Border.all(color: border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
              ).shadowed(TapTheme.of(context).shadows.cardShadow, TapTheme.of(context).shadows.cardInset, scale: k),
              child: body,
            ),
    );
  }
}

/// 改動那一塊的說明（`.cmp-note`）：讀取中前面轉圈。
class _Note extends StatelessWidget {
  const _Note({required this.text, this.spin = false});

  final String text;
  final bool spin;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Row(
      spacing: 6 * k,
      children: [
        if (spin) Spinner(size: 13 * k, color: c.mutedFg),
        Flexible(
          child: Text(text, style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
        ),
      ],
    );
  }
}

/// 方案卡片內的可點擊改動檔案列：平時保持既有緊湊外觀，懸停高亮、點擊疊開單檔 Diff。
class _FileDiffRow extends StatefulWidget {
  const _FileDiffRow({
    required this.file,
    required this.small,
    required this.add,
    required this.del,
    required this.onTap,
  });

  final GitFile file;
  final TextStyle small;
  final TextStyle add;
  final TextStyle del;
  final VoidCallback onTap;

  @override
  State<_FileDiffRow> createState() => _FileDiffRowState();
}

class _FileDiffRowState extends State<_FileDiffRow> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final file = widget.file;
    return FocusTap(
      onTap: widget.onTap,
      radius: 3 * k,
      unit: k,
      child: Semantics(
        button: true,
        container: true,
        label: '查看 ${file.path} 差异',
        excludeSemantics: true,
        onTap: widget.onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              height: 16.7143,
              decoration: _hover ? BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(3 * k)) : null,
              child: Row(
                spacing: 6 * k,
                children: [
                  Expanded(
                    child: Text(
                      file.path,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.mono(10.6786, height: 16.7143, color: _hover ? c.fg : c.fg2).copyWith(
                        decoration: _hover ? TextDecoration.underline : TextDecoration.none,
                        decorationColor: c.mutedFg,
                      ),
                    ),
                  ),
                  if (file.added > 0) Text('+${file.added}', style: widget.small.merge(widget.add)),
                  if (file.removed > 0) Text('−${file.removed}', style: widget.small.merge(widget.del)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 展開／收起其餘改動檔案清單。
class _MoreFilesToggle extends StatefulWidget {
  const _MoreFilesToggle({required this.label, required this.style, required this.onTap});

  final String label;
  final TextStyle style;
  final VoidCallback onTap;

  @override
  State<_MoreFilesToggle> createState() => _MoreFilesToggleState();
}

class _MoreFilesToggleState extends State<_MoreFilesToggle> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return FocusTap(
      onTap: widget.onTap,
      radius: 3 * k,
      unit: k,
      child: Semantics(
        button: true,
        container: true,
        label: widget.label,
        excludeSemantics: true,
        onTap: widget.onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Text(widget.label, style: _hover ? widget.style.copyWith(color: c.fg) : widget.style),
          ),
        ),
      ),
    );
  }
}

/// 疊開在比較頁或採用確認框之上的單檔 Diff，關閉後返回原頁。
Future<void> _showCompareDiffSheet(
  BuildContext context, {
  required ServerSpace space,
  required Session session,
  required String path,
}) => showSheet<void>(
  context,
  title: path,
  wide: true,
  height: 680,
  builder: (context) => _CompareDiffSheet(space: space, session: session, path: path),
);

class _CompareDiffSheet extends StatefulWidget {
  const _CompareDiffSheet({required this.space, required this.session, required this.path});

  final ServerSpace space;
  final Session session;
  final String path;

  @override
  State<_CompareDiffSheet> createState() => _CompareDiffSheetState();
}

class _CompareDiffSheetState extends State<_CompareDiffSheet> {
  ({String text, bool truncated})? _diff;
  String? _error;
  var _loading = true;
  var _split = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final encoded = Uri.encodeQueryComponent(widget.path);
    final base = gitBase(widget.session.id);
    try {
      var json = await gitGet<Map<String, dynamic>>(widget.space, '$base/diff?path=$encoded&base=branch');
      var text = json['text'] as String? ?? '';
      var truncated = json['truncated'] == true;
      // 分支對比無內容時（例如未提交的衝突或暫存檔），自動降級讀取工作目錄 Diff。
      if (text.trim().isEmpty) {
        try {
          final fallback = await gitGet<Map<String, dynamic>>(widget.space, '$base/diff?path=$encoded');
          final altText = fallback['text'] as String? ?? '';
          if (altText.trim().isNotEmpty) {
            text = altText;
            truncated = fallback['truncated'] == true;
          }
        } catch (_) {}
      }
      if (!mounted) return;
      setState(() {
        _diff = (text: text, truncated: truncated);
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = '$error';
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final compare = widget.session.compare;
    final leading = compare?.lead ?? false;
    final badge = leading ? '统' : (compare?.plan ?? '');
    final worktree = liveWorktree(widget.session);
    return LayoutBuilder(
      builder: (context, box) {
        final wide = box.maxWidth / k >= splitMinWidth;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: EdgeInsets.symmetric(horizontal: 16 * k, vertical: 8 * k),
              decoration: BoxDecoration(
                color: c.panelBg,
                border: Border(
                  bottom: BorderSide(color: c.border, width: k),
                ),
              ),
              child: Row(
                spacing: 8 * k,
                children: [
                  if (badge.isNotEmpty)
                    Container(
                      padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 2 * k),
                      decoration: BoxDecoration(
                        color: leading ? c.brandFill : c.brandSoft,
                        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                      ),
                      child: Text(
                        leading ? '统筹' : '方案 $badge',
                        style: TapText.sans(
                          11.1429,
                          height: 16,
                          weight: FontWeight.w600,
                          letterSpacing: noSpacing,
                          color: leading ? c.brandFg : c.brand,
                        ),
                      ),
                    ),
                  Expanded(
                    child: Text(
                      worktree != null ? '${worktree.branch} → ${worktree.base}' : displayTitle(widget.session),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.mono(11.1429, height: 16.7143, color: c.mutedFg),
                    ),
                  ),
                  if (!UiScale.mobileOf(context))
                    SplitToggle(split: _split, onSplit: (v) => setState(() => _split = v), narrow: !wide),
                ],
              ),
            ),
            Expanded(child: _buildBody(context, c, k, wide)),
          ],
        );
      },
    );
  }

  Widget _buildBody(BuildContext context, TapColors c, double k, bool wide) {
    if (_loading) {
      return Center(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 8 * k,
          children: [
            Spinner(size: 16 * k, color: c.mutedFg),
            Text('正在读取差异…', style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
          ],
        ),
      );
    }
    if (_error case final error?) {
      return Padding(
        padding: EdgeInsets.all(16 * k),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 12 * k,
          children: [
            FormError(error),
            TapButton(label: '重试', icon: TapIcon.refreshCw, small: true, onPressed: () => unawaited(_load())),
          ],
        ),
      );
    }
    final diff = _diff;
    final parsed = parseUnifiedDiff(diff?.text ?? '');
    if (parsed.binary) {
      return Center(
        child: Text('二进制文件，无法显示差异', style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
      );
    }
    if (parsed.hunks.isEmpty) {
      return Center(
        child: Text('无差异内容', style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
      );
    }
    final bottom = MediaQuery.paddingOf(context).bottom;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(12 * k, 12 * k, 12 * k, 16 * k + bottom),
      child: Container(
        decoration: BoxDecoration(
          border: Border.all(color: c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusSm, 1) * k),
          child: DiffView(hunks: parsed.hunks, truncated: diff?.truncated ?? false, split: _split && wide),
        ),
      ),
    );
  }
}

typedef _AdoptDone = void Function(String text, {required bool removeNext});

/// 「采用方案」確認面板：附「合并后一并清理其余 N 个方案的 worktree」勾選，以及可點擊直開 Diff 的衝突檔案列表。
Future<void> _showCompareAdoptSheet(
  BuildContext context, {
  required Workspace workspace,
  required ServerSpace space,
  required Session session,
  required List<Session> others,
  required _AdoptDone onDone,
}) async {
  final worktree = liveWorktree(session);
  if (worktree == null) return;
  final navigator = Navigator.of(context);
  final baseRoute = ModalRoute.of(context);
  void close() => navigator.popUntil((route) => route == baseRoute || route.isFirst);
  final hostContext = context;
  await showSheet<void>(
    context,
    title: '合并回 ${worktree.base}',
    builder: (context) => _CompareAdoptSheet(
      workspace: workspace,
      space: space,
      sessionId: session.id,
      others: others,
      onClose: close,
      onOpenSync: () {
        close();
        if (!hostContext.mounted) return;
        unawaited(showWorktreeSheet(hostContext, workspace: workspace, sessionId: session.id, kind: WorktreeKind.sync));
      },
      onDone: (text, {required bool removeNext}) {
        close();
        onDone(text, removeNext: removeNext);
      },
    ),
  );
}

class _CompareAdoptSheet extends StatefulWidget {
  const _CompareAdoptSheet({
    required this.workspace,
    required this.space,
    required this.sessionId,
    required this.others,
    required this.onClose,
    required this.onOpenSync,
    required this.onDone,
  });

  final Workspace workspace;
  final ServerSpace space;
  final String sessionId;
  final List<Session> others;
  final VoidCallback onClose;
  final VoidCallback onOpenSync;
  final _AdoptDone onDone;

  @override
  State<_CompareAdoptSheet> createState() => _CompareAdoptSheetState();
}

class _CompareAdoptSheetState extends State<_CompareAdoptSheet> {
  WorktreeStatus? _status;
  String? _error;
  var _mode = MergeMode.merge;
  late final TextEditingController _message;
  late final TextEditingController _commitMessage;
  var _commitFirst = true;
  var _cleanupOthers = false;
  var _busy = false;
  var _cleaning = false;
  ApiError? _failure;

  Session? get _session => widget.workspace.session(widget.sessionId);
  String get _path => '/sessions/${Uri.encodeComponent(widget.sessionId)}/worktree';

  @override
  void initState() {
    super.initState();
    final session = _session;
    final worktree = session == null ? null : liveWorktree(session);
    final title = session != null ? displayTitle(session) : '未命名对话';
    final unnamed = title == '未命名对话';
    final branch = worktree?.branch ?? '';
    _message = TextEditingController(text: unnamed ? '合并 $branch' : title);
    _commitMessage = TextEditingController(text: unnamed ? '$branch 的改动' : title);
    _message.addListener(_typed);
    _commitMessage.addListener(_typed);
    unawaited(_read());
  }

  @override
  void dispose() {
    _message.dispose();
    _commitMessage.dispose();
    super.dispose();
  }

  void _typed() {
    if (mounted) setState(() {});
  }

  Future<void> _read() async {
    try {
      final json = await widget.space.api.get<Map<String, dynamic>>(_path);
      if (mounted) {
        setState(() {
          _status = WorktreeStatus.fromJson(json);
          _error = null;
        });
      }
    } on ApiError catch (failure) {
      if (mounted) setState(() => _error = failure.message);
    }
  }

  bool get _committing => _commitFirst && (_status?.changes ?? 0) > 0;
  String get _commitText => _mode == MergeMode.squash ? _message.text : _commitMessage.text;

  Future<void> _merge() async {
    final session = _session;
    final worktree = session == null ? null : liveWorktree(session);
    if (session == null || worktree == null) return;
    setState(() {
      _busy = true;
      _cleaning = false;
      _failure = null;
    });
    try {
      final merged = await widget.space.api.post<Map<String, dynamic>>(
        '$_path/merge',
        mergeBody(
          _mode,
          message: _mode == MergeMode.squash ? _message.text : null,
          commit: _committing ? _commitText : null,
        ),
      );
      final commit = '${merged['commit'] ?? ''}';
      final base = worktree.base;
      var text = '已合并至 $base（$commit）';
      if (_cleanupOthers && widget.others.isNotEmpty) {
        if (mounted) setState(() => _cleaning = true);
        var cleaned = 0;
        var failed = 0;
        final query = removeQuery(force: true, deleteBranch: true, forceBranch: true);
        for (final other in widget.others) {
          final current = widget.workspace.session(other.id) ?? other;
          if (liveWorktree(current) == null) continue;
          try {
            if (current.status == 'running') {
              try {
                await widget.space.api.post<Object?>('/sessions/${Uri.encodeComponent(current.id)}/terminate');
              } catch (_) {}
            }
            await widget.space.api.delete<Object?>('/sessions/${Uri.encodeComponent(current.id)}/worktree$query');
            cleaned++;
          } catch (_) {
            failed++;
          }
        }
        unawaited(widget.space.refresh());
        if (failed == 0 && cleaned > 0) {
          text = '已合并至 $base（$commit），已清理其余 $cleaned 个方案的 worktree';
        } else if (failed > 0) {
          text = '已合并至 $base（$commit），已清理 $cleaned 个方案，$failed 个清理失败';
        }
      }
      widget.onDone(text, removeNext: true);
    } on ApiError catch (failure) {
      if (mounted) setState(() => _failure = failure);
      unawaited(_read());
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _cleaning = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final session = _session;
    final worktree = session == null ? null : liveWorktree(session);
    if (session == null || worktree == null) return const SizedBox.shrink();
    final status = _status;
    final base = worktree.base;
    final project = widget.workspace.projects.where((item) => item.id == session.projectId).firstOrNull;
    final code = TapText.mono(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.fg);
    final committing = _committing;
    final working = status != null && status.running && session.status == 'running' && session.cli?.state != 'idle';
    final blocker = status == null ? null : mergeBlocker(status, worktree, committing);
    final failure = _failure;
    final conflict = failure == null ? null : worktreeFailure(failure.body);
    final commits = (status?.ahead ?? 0) + (committing ? 1 : 0);
    final othersCount = widget.others.length;
    final canRun =
        status != null &&
        !_busy &&
        blocker == null &&
        (_mode != MergeMode.squash || _message.text.trim().isNotEmpty) &&
        (!committing || _commitText.trim().isNotEmpty);
    final runLabel = _cleaning
        ? '正在清理其余方案…'
        : committing
        ? '提交并合并至 $base'
        : '合并至 $base';
    final cancelBtn = TapButton(label: '取消', onPressed: _busy ? null : widget.onClose);
    final runBtn = TapButton(
      label: runLabel,
      icon: TapIcon.gitMerge,
      iconSize: 16,
      primary: true,
      spin: _busy,
      onPressed: canRun ? () => unawaited(_merge()) : null,
    );
    return DocScroll(
      top: 14,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 16 * k,
          children: [
            Container(
              padding: EdgeInsets.only(bottom: 12 * k),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(color: c.border, width: k),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 4 * k,
                children: [
                  Wrap(
                    spacing: 6 * k,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      TapIconView(TapIcon.gitBranch, size: 14 * k, color: c.mutedFg),
                      Text(worktree.branch, style: code),
                      ExcludeSemantics(
                        child: Text('→', style: TapText.sans(12.5357, height: 18.8036, color: c.mutedFg)),
                      ),
                      Text(base, style: code),
                    ],
                  ),
                  if (status != null)
                    Text(
                      compareText(status, base) +
                          (status.merging
                              ? (status.conflicts.isNotEmpty
                                    ? '；当前停在合并中，${status.conflicts.length} 个文件存在冲突'
                                    : '；当前停在合并中，冲突已解决、尚未提交')
                              : status.changes > 0
                              ? '；worktree 中存在 ${status.changes} 个未提交改动'
                              : ''),
                      style: TapText.sans(11.6071, height: 17.9911, color: c.mutedFg),
                    ),
                ],
              ),
            ),
            if (status == null)
              if (_error != null)
                FormError(_error!)
              else
                Semantics(
                  liveRegion: true,
                  child: Row(
                    spacing: 8 * k,
                    children: [
                      Spinner(size: 16 * k, color: c.mutedFg),
                      Text('正在读取 worktree 状态…', style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
                    ],
                  ),
                )
            else ...[
              if (status.conflicts.isNotEmpty)
                _AdoptConflicts(
                  files: status.conflicts,
                  base: base,
                  message: '当前 worktree 存在未解决的冲突，可点击下方文件查看差异：',
                  onFileDiff: (path) =>
                      unawaited(_showCompareDiffSheet(context, space: widget.space, session: session, path: path)),
                  onOpenSync: null,
                ),
              if (status.changes > 0)
                _AdoptCheck(
                  value: _commitFirst,
                  onChanged: (value) => setState(() => _commitFirst = value),
                  title: '先提交 worktree 中 ${status.changes} 个未提交改动',
                  note: working ? '该 worktree 的 CLI 仍在运行：建议等待完成后再提交，以免遗漏后续改动' : '使用下方提交信息先提交，再一并合并',
                ),
              if (committing && _mode != MergeMode.squash)
                LabeledField(label: '提交信息', controller: _commitMessage, maxLength: 200),
              if (blocker != null)
                _AdoptWarning(text: blocker)
              else ...[
                _AdoptModes(
                  mode: _mode,
                  onSelect: (mode) => setState(() => _mode = mode),
                  items: [
                    (MergeMode.merge, '合并（保留提交）', 'git merge --no-ff：在 $base 上新增合并提交，保留 $commits 个提交'),
                    (MergeMode.squash, '压缩合并', 'git merge --squash：将全部改动合并为 $base 上的单个新提交'),
                  ],
                ),
                if (_mode == MergeMode.squash) LabeledField(label: '提交信息', controller: _message, maxLength: 200),
                if (status.changes > 0 && !committing)
                  _AdoptWarning(text: 'worktree 中仍有 ${status.changes} 个未提交改动，不会合并进去（请勾选上方「先提交」或先提交后再合并）。'),
              ],
              if (othersCount > 0)
                _AdoptCheck(
                  value: _cleanupOthers,
                  onChanged: (value) => setState(() => _cleanupOthers = value),
                  title: '合并后一并清理其余 $othersCount 个方案的 worktree',
                  note: '合并成功后结束其余方案运行中的会话，并删除对应的 worktree 与分支',
                ),
              FormNote([
                ('在主工作目录 ', false),
                (project?.path ?? '项目目录', true),
                (' 执行', false),
                (status.mainChanges > 0 ? '，当前存在 ${status.mainChanges} 个未提交改动（涉及相同文件时将拒绝合并）。' : '。', false),
                (
                  _cleanupOthers && othersCount > 0
                      ? '所选方案的 worktree 与分支将保留；其余方案的 worktree 与分支将在合并后清理。'
                      : '当前方案的 worktree 与分支将保留，合并后可按需删除。',
                  false,
                ),
              ]),
              if (failure != null && conflict?.code == 'conflict')
                _AdoptConflicts(
                  files: conflict!.files,
                  base: base,
                  message: '合并存在冲突，已还原，$base 未产生改动。可点击下方文件查看差异，或先「从 $base 同步」解决冲突后再合并：',
                  onFileDiff: (path) =>
                      unawaited(_showCompareDiffSheet(context, space: widget.space, session: session, path: path)),
                  onOpenSync: widget.onOpenSync,
                )
              else if (failure != null)
                FormError(failure.message),
              Padding(
                padding: EdgeInsets.only(top: 2 * k),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  spacing: 8 * k,
                  children: touch ? [Expanded(child: cancelBtn), Expanded(child: runBtn)] : [cancelBtn, runBtn],
                ),
              ),
            ],
          ],
        ),
      ],
    );
  }
}

class _AdoptWarning extends StatelessWidget {
  const _AdoptWarning({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final color = mix(c.warning, 0.45, c.fg);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 11 * k, vertical: 9 * k),
      decoration: BoxDecoration(color: c.warningSoft, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8 * k,
        children: [
          Padding(
            padding: EdgeInsets.only(top: 3 * k),
            child: TapIconView(TapIcon.triangleAlert, size: 15 * k, color: mix(c.warning, 0.8, c.fg)),
          ),
          Expanded(
            child: Text(text, style: TapText.sans(11.6071, height: 18.5714, color: color)),
          ),
        ],
      ),
    );
  }
}

/// 衝突檔案警告塊：每個衝突檔案皆可點擊疊開 Diff，返回後停留在合併確認框。
class _AdoptConflicts extends StatefulWidget {
  const _AdoptConflicts({
    required this.files,
    required this.base,
    required this.message,
    required this.onFileDiff,
    required this.onOpenSync,
  });

  final List<String> files;
  final String base;
  final String message;
  final ValueChanged<String> onFileDiff;
  final VoidCallback? onOpenSync;

  @override
  State<_AdoptConflicts> createState() => _AdoptConflictsState();
}

class _AdoptConflictsState extends State<_AdoptConflicts> {
  var _copied = false;
  var _showAll = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final color = mix(c.warning, 0.45, c.fg);
    final files = widget.files;
    final visible = _showAll ? files : files.take(8);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 11 * k, vertical: 9 * k),
      decoration: BoxDecoration(color: c.warningSoft, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8 * k,
        children: [
          Padding(
            padding: EdgeInsets.only(top: 3 * k),
            child: TapIconView(TapIcon.triangleAlert, size: 15 * k, color: mix(c.warning, 0.8, c.fg)),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8 * k,
              children: [
                Text(widget.message, style: TapText.sans(11.6071, height: 18.5714, color: color)),
                if (files.isNotEmpty)
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 2 * k,
                    children: [
                      for (final file in visible) _ConflictFileRow(path: file, onTap: () => widget.onFileDiff(file)),
                      if (files.length > 8)
                        _MoreFilesToggle(
                          label: _showAll ? '收起其余 ${files.length - 8} 个文件' : '展开其余 ${files.length - 8} 个冲突文件',
                          style: TapText.sans(11.1429, height: 18.9429, color: color),
                          onTap: () => setState(() => _showAll = !_showAll),
                        ),
                    ],
                  ),
                Wrap(
                  spacing: 8 * k,
                  runSpacing: 8 * k,
                  children: [
                    if (widget.onOpenSync != null)
                      TapButton(
                        label: '从 ${widget.base} 同步…',
                        small: true,
                        icon: TapIcon.refreshCw,
                        iconSize: 13 * k,
                        onPressed: widget.onOpenSync,
                      ),
                    TapButton(
                      label: _copied ? '已复制' : '复制给 agent 的说明',
                      small: true,
                      icon: _copied ? TapIcon.check : TapIcon.copy,
                      iconSize: 14,
                      iconStroke: _copied ? 2 : 1.75,
                      onPressed: () async {
                        await Clipboard.setData(ClipboardData(text: conflictPrompt(widget.base, files)));
                        if (mounted) setState(() => _copied = true);
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ConflictFileRow extends StatefulWidget {
  const _ConflictFileRow({required this.path, required this.onTap});

  final String path;
  final VoidCallback onTap;

  @override
  State<_ConflictFileRow> createState() => _ConflictFileRowState();
}

class _ConflictFileRowState extends State<_ConflictFileRow> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    return FocusTap(
      onTap: widget.onTap,
      radius: 4 * k,
      unit: k,
      child: Semantics(
        button: true,
        container: true,
        label: '查看冲突文件 ${widget.path} 差异',
        excludeSemantics: true,
        onTap: widget.onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: touch ? 34 : 24 * k),
              padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 2 * k),
              decoration: BoxDecoration(
                color: _hover ? c.panelBg.withValues(alpha: 0.72) : null,
                borderRadius: BorderRadius.circular(4 * k),
              ),
              child: Row(
                spacing: 6 * k,
                children: [
                  TapIconView(TapIcon.fileDiff, size: 12 * k, color: mix(c.warning, 0.75, c.fg)),
                  Expanded(
                    child: Text(
                      widget.path,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.mono(11.1429, height: 18.9429, color: c.fg).copyWith(
                        decoration: _hover ? TextDecoration.underline : TextDecoration.none,
                        decorationColor: c.mutedFg,
                      ),
                    ),
                  ),
                  TapIconView(TapIcon.chevronRight, size: 12 * k, color: c.mutedFg),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AdoptCheck extends StatelessWidget {
  const _AdoptCheck({required this.value, required this.onChanged, required this.title, required this.note});

  final bool value;
  final ValueChanged<bool> onChanged;
  final String title;
  final String note;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return FocusTap(
      onTap: () => onChanged(!value),
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        checked: value,
        container: true,
        label: title,
        excludeSemantics: true,
        onTap: () => onChanged(!value),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => onChanged(!value),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 10 * k,
            children: [
              Padding(
                padding: EdgeInsets.only(top: 2 * k),
                child: TapCheckBox(checked: value),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
                    ),
                    Text(note, style: TapText.sans(11.1429, height: 17.2714, color: c.mutedFg)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AdoptModes extends StatelessWidget {
  const _AdoptModes({required this.mode, required this.items, required this.onSelect});

  final MergeMode mode;
  final List<(MergeMode, String, String)> items;
  final ValueChanged<MergeMode> onSelect;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      decoration: BoxDecoration(
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusMd, 1) * k),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (index, (value, title, note)) in items.indexed)
              Semantics(
                inMutuallyExclusiveGroup: true,
                container: true,
                checked: value == mode,
                label: title,
                excludeSemantics: true,
                onTap: () => onSelect(value),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => onSelect(value),
                  child: Container(
                    constraints: BoxConstraints(minHeight: 50 * k),
                    padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 8 * k),
                    decoration: BoxDecoration(
                      color: value == mode ? c.brandSoft : null,
                      border: index == 0
                          ? null
                          : Border(
                              top: BorderSide(color: c.border, width: k),
                            ),
                    ),
                    child: Row(
                      spacing: 12 * k,
                      children: [
                        RadioDot(on: value == mode),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
                              ),
                              Text(note, style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
