// CLI 自己保存的歷史對話（Claude Code 或 Codex）：一列一段，標題、（列所有目錄時）在哪個項目、多久以前；點了用 CLI
// 自己的恢復參數在原目錄接著做，已經在 Tap-Code 裡開著的直接打開（列上寫「运行中」），不重複啟動。
// 對應 web/src/HistoryList.tsx 與 styles.css 的 .history-list、.history-text、.history-meta、.history-badge、
// .history-empty。網頁端只畫看得到的幾列（TanStack Virtual）；這裡是捲動區裡的 SliverList，一樣只建看得到的。
// 讀過的清單留 30 秒（網頁端 TanStack Query 的 staleTime）：過期或開了新會話、加了項目之後先畫舊的、背景重讀。
import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../logic/format.dart';
import '../logic/new_session.dart';
import '../logic/team.dart' show TeamSummary;
import '../logic/team_session.dart' show teamInfoForRecord, teamSessionIndex;
import '../theme/theme.dart';
import '../ui/controls.dart';
import '../ui/cursor_blink.dart';
import '../ui/form.dart';
import '../ui/icon.dart';
import '../ui/ui_scale.dart';
import '../ui/key_focus.dart';

/// 讀過的清單：`位址|CLI|項目或 all` → 內容與讀到的時間（最多保留最近 12 筆）。
const _maxHistoryCache = 12;
final _cache = <String, ({List<HistoryItem> items, int at})>{};

/// 開了新會話、加了項目：對話對應到的會話與項目變了，立即釋放舊清單，下次看清單時重讀。
void invalidateHistory() => _cache.clear();

int historyCacheCount() => _cache.length;

/// 清掉讀過的清單（測試用）。
void clearHistoryCache() => _cache.clear();

({List<HistoryItem> items, int at})? _readHistoryCache(String key) {
  final hit = _cache.remove(key);
  if (hit != null) _cache[key] = hit;
  return hit;
}

void _writeHistoryCache(String key, List<HistoryItem> items, int at) {
  _cache.remove(key);
  _cache[key] = (items: items, at: at);
  while (_cache.length > _maxHistoryCache) {
    _cache.remove(_cache.keys.first);
  }
}

class HistoryList extends StatefulWidget {
  const HistoryList({
    super.key,
    required this.api,
    required this.agent,
    required this.name,
    required this.projectId,
    required this.projects,
    required this.sessions,
    this.teams = const [],
    this.server,
    required this.onResume,
    required this.onOpen,
  });

  /// 列哪一台的歷史對話（其他伺服器的項目列那台的）。
  final Api api;
  final String agent;

  /// CLI 給人看的名稱（「正在读取 Claude Code 的历史对话…」）。
  final String name;

  /// null 是列出所有目錄。
  final String? projectId;
  final List<Project> projects;
  final List<Session> sessions;
  final List<TeamSummary> teams;

  /// 目前所看歷史對話對應的伺服器群組 ID（本機為 null），供精準對應團隊標籤。
  final String? server;

  /// 恢復這一段：失敗時丟出錯誤（寫在清單的位置）。
  final Future<void> Function(HistoryItem item) onResume;

  /// 已經開著的：打開那個會話。
  final ValueChanged<String> onOpen;

  @override
  State<HistoryList> createState() => _HistoryListState();
}

class _HistoryListState extends State<HistoryList> {
  List<HistoryItem>? _items;
  String _error = '';

  /// 恢復失敗的原因（顯示於頂部可關閉內聯提示，不鎖定清單，可重試）。
  String _failure = '';

  /// 正在恢復的那一段（這時別的列按不下）。
  String? _busy;
  var _refreshing = false;
  var _load = 0;
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  var _query = '';

  String get _key => '${widget.api.address}|${widget.agent}|${widget.projectId ?? 'all'}';

  @override
  void initState() {
    super.initState();
    _search.addListener(() {
      if (_query != _search.text) setState(() => _query = _search.text);
    });
    _read();
  }

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(HistoryList old) {
    super.didUpdateWidget(old);
    if (old.api.address != widget.api.address || old.agent != widget.agent || old.projectId != widget.projectId) {
      _failure = '';
      _read();
    }
  }

  /// 照快取先畫，沒有或過期（或手動強制刷新）才向後端重讀。
  void _read({bool force = false}) {
    final key = _key;
    final cached = _readHistoryCache(key);
    _items = cached?.items;
    _error = '';
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!force && cached != null && now - cached.at < 30000) {
      _refreshing = false;
      return;
    }
    _refreshing = true;
    final load = ++_load;
    unawaited(_fetch(key, load));
  }

  void _refresh() {
    if (_refreshing) return;
    setState(() {
      _failure = '';
      _read(force: true);
    });
  }

  Future<void> _fetch(String key, int load) async {
    try {
      final agent = widget.agent;
      final query = Uri(queryParameters: {'agent': agent, if (widget.projectId != null) 'projectId': widget.projectId!})
          .query;
      final json = await widget.api.get<Object?>('/history?$query');
      final items = historyItems(json, agent);
      _writeHistoryCache(key, items, DateTime.now().millisecondsSinceEpoch);
      if (!mounted || load != _load) return;
      setState(() {
        _items = items;
        _error = '';
        _refreshing = false;
      });
    } catch (error) {
      if (!mounted || load != _load) return;
      setState(() {
        _error = error.toString();
        _refreshing = false;
      });
    }
  }

  Future<void> _tap(HistoryItem item, Session? running) async {
    if (running != null) {
      widget.onOpen(running.id);
      return;
    }
    setState(() {
      _busy = item.agentSessionId;
      _failure = '';
    });
    try {
      await widget.onResume(item);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _failure = error.toString();
        _busy = null;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final items = _items;
    if (items == null) {
      if (_error.isNotEmpty) {
        return SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8 * k,
            children: [
              FormError(_error),
              Align(
                alignment: Alignment.centerLeft,
                child: TouchHitPad(
                  minWidth: 38,
                  minHeight: 38,
                  child: TapButton(
                    label: '重试',
                    icon: TapIcon.rotateCw,
                    iconSize: 13 * k,
                    small: true,
                    onPressed: _refresh,
                  ),
                ),
              ),
            ],
          ),
        );
      }
      return SliverToBoxAdapter(
        child: _Empty(
          children: [
            Spinner(size: 15 * k, color: c.mutedFg),
            Flexible(child: Text('正在读取 ${widget.name} 的历史对话…')),
          ],
        ),
      );
    }
    if (items.isEmpty) {
      return SliverToBoxAdapter(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8 * k,
          children: [
            if (_error.isNotEmpty) _InlineErrorBanner(message: _error, onDismiss: () => setState(() => _error = '')),
            _Empty(
              children: [
                Expanded(child: Text(historyEmpty(widget.name, project: widget.projectId != null))),
                _RefreshButton(busy: _refreshing, onPressed: _refresh),
              ],
            ),
          ],
        ),
      );
    }
    final inlineError = _failure.isNotEmpty ? _failure : _error;
    final now = DateTime.now().millisecondsSinceEpoch;
    final teamIndex = teamSessionIndex(widget.sessions, widget.teams);
    final q = _query.trim().toLowerCase();
    final filtered = q.isEmpty
        ? items
        : [
            for (final item in items)
              if (_matches(item, q)) item,
          ];
    return SliverMainAxisGroup(
      slivers: [
        if (inlineError.isNotEmpty)
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.only(bottom: 10 * k),
              child: _InlineErrorBanner(
                message: inlineError,
                onDismiss: () => setState(() {
                  _failure = '';
                  _error = '';
                }),
              ),
            ),
          ),
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.only(bottom: 10 * k),
            child: Row(
              spacing: 8 * k,
              children: [
                Expanded(
                  child: _HistorySearchBar(
                    controller: _search,
                    focusNode: _searchFocus,
                    hasText: _query.isNotEmpty,
                    onClear: _search.clear,
                  ),
                ),
                _RefreshButton(busy: _refreshing, onPressed: _refresh),
              ],
            ),
          ),
        ),
        if (filtered.isEmpty)
          const SliverToBoxAdapter(
            child: _Empty(children: [Flexible(child: Text('未找到匹配的历史对话。'))]),
          )
        else
          SliverList.builder(
            itemCount: filtered.length,
            itemBuilder: (context, index) {
              final item = filtered[index];
              final running = runningSessionOf(item, widget.sessions);
              final project = widget.projects.where((entry) => entry.id == item.projectId).firstOrNull;
              final teamInfo = teamInfoForRecord(
                tapSessionId: item.tapSessionId,
                agentSessionId: item.agentSessionId,
                agent: item.agent,
                teamId: item.teamId,
                teamName: item.teamName,
                memberName: item.memberName,
                server: widget.server,
                sessions: widget.sessions,
                teams: widget.teams,
                index: teamIndex,
              );
              final dirName = basename(item.cwd);
              final projectName = project?.name.trim() ?? '';
              final place = widget.projectId != null
                  ? null
                  : projectName.isNotEmpty
                  ? projectName
                  : (dirName.isNotEmpty ? dirName : item.cwd);
              return Padding(
                // 每列底下 2×縮放（網頁端 li 的 pb-0.5）。
                padding: const EdgeInsets.only(bottom: 1.8571),
                child: _Row(
                  item: item,
                  teamLabel: teamInfo?.label,
                  place: place,
                  ago: relativeTime(item.updatedAt, now),
                  running: running != null,
                  busy: _busy == item.agentSessionId,
                  onTap: _busy == null ? () => _tap(item, running) : null,
                ),
              );
            },
          ),
      ],
    );
  }

  bool _matches(HistoryItem item, String q) {
    if (item.heading.toLowerCase().contains(q)) return true;
    if ((item.prompt ?? '').toLowerCase().contains(q)) return true;
    if (item.cwd.toLowerCase().contains(q)) return true;
    final project = widget.projects.where((entry) => entry.id == item.projectId).firstOrNull;
    if (project != null && project.name.toLowerCase().contains(q)) return true;
    if ((item.teamName ?? '').toLowerCase().contains(q)) return true;
    if ((item.memberName ?? '').toLowerCase().contains(q)) return true;
    return false;
  }
}

class _HistorySearchBar extends StatelessWidget {
  const _HistorySearchBar({
    required this.controller,
    required this.focusNode,
    required this.hasText,
    required this.onClear,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool hasText;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: focusNode.requestFocus,
      child: Container(
        height: 36 * k,
        padding: EdgeInsets.symmetric(horizontal: 10 * k),
        decoration: BoxDecoration(
          color: c.surface,
          border: Border.all(color: c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        child: Row(
          spacing: 8 * k,
          children: [
            TapIconView(TapIcon.search, size: 15 * k, color: c.mutedFg),
            Expanded(
              child: Semantics(
                label: '搜索历史对话',
                textField: true,
                child: CupertinoTextField(
                  cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                  controller: controller,
                  focusNode: focusNode,
                  placeholder: '搜索历史对话…',
                  padding: EdgeInsets.zero,
                  decoration: null,
                  cursorColor: c.brand,
                  style: TapText.sans(12.0714, height: 18.1071, color: c.fg),
                  placeholderStyle: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg),
                ),
              ),
            ),
            if (hasText)
              TouchHitPad(
                minWidth: 36,
                minHeight: 36,
                child: FocusTap(
                  onTap: onClear,
                  radius: TapSizes.radiusSm * k,
                  unit: k,
                  child: Semantics(
                    // 自成節點：不然按鈕標記與名稱會併進包著放大鏡與輸入欄的那一層，有字時整個搜尋框變成「清除」按鈕，
                    // 網頁版因角色改變換一個新元素並搬動輸入欄，正在輸入的欄位隨即失焦。
                    container: true,
                    button: true,
                    label: '清除搜索关键词',
                    excludeSemantics: true,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: onClear,
                      child: Padding(
                        padding: EdgeInsets.all(4 * k),
                        child: TapIconView(TapIcon.x, size: 14 * k, color: c.mutedFg),
                      ),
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

/// 頂部可關閉內聯錯誤提示：單條恢復或重讀失敗時顯示，不鎖定列表，使用者可關閉後重試。
class _InlineErrorBanner extends StatelessWidget {
  const _InlineErrorBanner({required this.message, required this.onDismiss});

  final String message;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final dark = TapTheme.of(context).dark;
    final k = cssPx(context);
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: EdgeInsets.fromLTRB(10 * k, 8 * k, 6 * k, 8 * k),
        decoration: BoxDecoration(
          color: mix(c.destructive, dark ? 0.14 : 0.08, c.panelBg),
          border: Border.all(color: mix(c.destructive, 0.35, c.border), width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8 * k,
          children: [
            Padding(
              padding: EdgeInsets.only(top: 1 * k),
              child: TapIconView(TapIcon.circleAlert, size: 15 * k, color: c.destructive),
            ),
            Expanded(
              child: Text(message, style: TapText.sans(11.6071, height: 17.4107, color: c.fg)),
            ),
            TouchHitPad(
              minWidth: 36,
              minHeight: 36,
              child: FocusTap(
                onTap: onDismiss,
                radius: TapSizes.radiusSm * k,
                unit: k,
                child: Semantics(
                  button: true,
                  label: '关闭错误提示',
                  excludeSemantics: true,
                  onTap: onDismiss,
                  child: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: onDismiss,
                      child: Padding(
                        padding: EdgeInsets.all(4 * k),
                        child: TapIconView(TapIcon.x, size: 14 * k, color: c.mutedFg),
                      ),
                    ),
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

/// 手動刷新按鈕：跳過 30 秒快取直接重讀歷史對話列表。
class _RefreshButton extends StatelessWidget {
  const _RefreshButton({required this.busy, required this.onPressed});

  final bool busy;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return TouchHitPad(
      minWidth: 38,
      minHeight: 38,
      child: FocusTap(
        onTap: busy ? null : onPressed,
        radius: TapSizes.radiusMd * k,
        unit: k,
        child: Semantics(
          button: true,
          enabled: !busy,
          label: '刷新历史对话',
          excludeSemantics: true,
          onTap: busy ? null : onPressed,
          child: MouseRegion(
            cursor: busy ? SystemMouseCursors.basic : SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: busy ? null : onPressed,
              child: Container(
                width: 36 * k,
                height: 36 * k,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: c.surface,
                  border: Border.all(color: c.border, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                ),
                child: busy
                    ? Spinner(size: 14 * k, color: c.mutedFg)
                    : TapIconView(TapIcon.rotateCw, size: 15 * k, color: c.fg2),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 沒有對話、正在讀（`.history-empty`）：灰字，前面可以有轉圈。
class _Empty extends StatelessWidget {
  const _Empty({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 16 * k),
      child: DefaultTextStyle.merge(
        style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg),
        child: Row(spacing: 8 * k, children: children),
      ),
    );
  }
}

/// 一段對話（`.history-list button`）：左邊對話的圖示，中間標題（最多兩行）、第一句話、項目，右邊多久以前與狀態。
class _Row extends StatefulWidget {
  const _Row({
    required this.item,
    this.teamLabel,
    required this.place,
    required this.ago,
    required this.running,
    required this.busy,
    required this.onTap,
  });

  final HistoryItem item;
  final String? teamLabel;
  final String? place;
  final String ago;
  final bool running;
  final bool busy;

  /// 是 null 時按不下（正在恢復某一段）。
  final VoidCallback? onTap;

  @override
  State<_Row> createState() => _RowState();
}

class _RowState extends State<_Row> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final item = widget.item;
    final hover = _hover && widget.onTap != null && !UiScale.touchOf(context);
    final meta = TapText.sans(10.6786, height: 16.0179, color: c.mutedFg);
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusMd * k,
      unit: k,
      child: Semantics(
        button: true,
        enabled: widget.onTap != null,
        label: [
          item.heading,
          if (widget.teamLabel != null) '团队 ${widget.teamLabel!}',
          widget.ago,
          widget.busy
              ? '正在恢复'
              : widget.running
              ? '运行中'
              : '恢复',
        ].join('，'),
        excludeSemantics: true,
        onTap: widget.onTap,
        child: MouseRegion(
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              padding: EdgeInsets.all(8 * k),
              decoration: BoxDecoration(
                color: hover ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 10 * k,
                children: [
                  Padding(
                    padding: EdgeInsets.only(top: 2 * k),
                    child: TapIconView(TapIcon.messagesSquare, size: 16 * k, color: c.mutedFg),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 2 * k,
                      children: [
                        Text(
                          item.heading,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(12.5357, height: 17.55, weight: FontWeight.w500, color: c.fg),
                        ),
                        if (item.title != null && item.prompt != null)
                          Text(
                            item.prompt!,
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
                          ),
                        if (widget.teamLabel case final teamLabel?)
                          Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: Container(
                              margin: EdgeInsets.only(top: 1 * k),
                              padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1 * k),
                              decoration: BoxDecoration(
                                color: c.brandSoft,
                                borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5 * k),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                spacing: 4 * k,
                                children: [
                                  TapIconView(TapIcon.messagesSquare, size: 11 * k, color: c.brand),
                                  Flexible(
                                    child: Text(
                                      teamLabel,
                                      maxLines: 1,
                                      softWrap: false,
                                      overflow: TextOverflow.ellipsis,
                                      style: TapText.sans(10.6786, height: 16.0179, color: c.brand),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        if (widget.place != null)
                          Row(
                            spacing: 4 * k,
                            children: [
                              TapIconView(TapIcon.folder, size: 11 * k, color: c.mutedFg),
                              Flexible(
                                child: Text(
                                  widget.place!,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TapText.mono(10.6786, height: 16.0179, weight: FontWeight.w500, color: c.fg2),
                                ),
                              ),
                            ],
                          ),
                      ],
                    ),
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    spacing: 4 * k,
                    children: [
                      Text(widget.ago, style: meta),
                      if (widget.busy)
                        Spinner(size: 14 * k, color: c.mutedFg)
                      else if (widget.running)
                        Container(
                          padding: EdgeInsets.symmetric(horizontal: 6 * k),
                          decoration: BoxDecoration(
                            color: c.brandSoft,
                            borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            spacing: 2 * k,
                            children: [
                              TapIconView(TapIcon.arrowUpRight, size: 12 * k, stroke: 2, color: c.brand),
                              Text('运行中', style: meta.copyWith(color: c.brand)),
                            ],
                          ),
                        )
                      else
                        TapIconView(TapIcon.rotateCcw, size: 14 * k, color: c.mutedFg),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
