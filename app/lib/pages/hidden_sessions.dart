// 「已隐藏的会话」：隱藏的會話不在會話欄、搜尋與提醒裡出現，收在這裡。選一個或多個「取消隐藏」就回到原來的資料夾；
// 「删除」只移除 Tap-Code 的紀錄與輸出回放。CLI 自己的對話一直都在，也可以從歷史對話接著做。最近隱藏的在前。對應
// web/src/HiddenSessions.tsx，樣式照 styles.css 的 `.hidden-*`；數字照網頁端手機版量的（app/tool/spec/pages.mjs 的
// hidden 情境）。動作列跟會話欄的同一個（selection_bar.dart），整列都是勾選框（電腦上 Shift 點選一段）。
import 'dart:async';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../api/models.dart';
import '../logic/agent_kinds.dart';
import '../logic/format.dart';
import '../logic/session_order.dart' show lastActive;
import '../logic/selection.dart';
import '../logic/session_list.dart';
import '../logic/team_session.dart' show excludeTeamSessions;
import '../logic/title.dart';
import '../state/session_ops.dart';
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/agent_icon.dart';
import '../ui/controls.dart' show Spinner, TouchHitPad, mix;
import '../ui/css_lines.dart';
import '../ui/cursor_blink.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/sheet.dart';
import '../ui/title_tip.dart';
import '../ui/ui_scale.dart';
import 'selection_bar.dart';
import '../ui/key_focus.dart';

VoidCallback? _dismissPreviewBanner;

/// 打開「已隐藏的会话」（會話欄最下面的「已隐藏 N 个」、搜尋的「已隐藏的会话」）。
Future<void> showHiddenSessions(
  BuildContext context, {
  required Workspace workspace,
  ValueChanged<Set<String>>? onRemoved,
  ValueChanged<Session>? onPreview,
}) {
  _dismissPreviewBanner?.call();
  final rootOverlay = Overlay.maybeOf(context, rootOverlay: true);
  final theme = TapTheme.of(context);
  final ops = SessionOps(workspace, onRemoved: onRemoved);
  return showSheet<void>(
    context,
    title: '已隐藏的会话',
    builder: (sheetContext) => HiddenSessions(
      workspace: workspace,
      ops: ops,
      onPreview: onPreview == null
          ? null
          : (session) {
              Navigator.of(sheetContext).pop();
              onPreview(session);
              if (rootOverlay != null) {
                _showHiddenPreviewBanner(
                  overlay: rootOverlay,
                  theme: theme,
                  workspace: workspace,
                  ops: ops,
                  session: session,
                  onReturn: (overlayContext) => showHiddenSessions(
                    overlayContext,
                    workspace: workspace,
                    onRemoved: onRemoved,
                    onPreview: onPreview,
                  ),
                );
              }
            },
    ),
  );
}

void _showHiddenPreviewBanner({
  required OverlayState overlay,
  required TapTheme theme,
  required Workspace workspace,
  required SessionOps ops,
  required Session session,
  required Future<void> Function(BuildContext context) onReturn,
}) {
  _dismissPreviewBanner?.call();
  late OverlayEntry entry;
  var closed = false;
  void close() {
    if (closed) return;
    closed = true;
    if (_dismissPreviewBanner == close) _dismissPreviewBanner = null;
    if (entry.mounted) entry.remove();
  }

  _dismissPreviewBanner = close;
  entry = OverlayEntry(
    builder: (overlayContext) {
      final live = TapTheme.liveOf(overlayContext, theme);
      return TapTheme(
        colors: live.colors,
        shadows: live.shadows,
        dark: live.dark,
        tones: live.tones,
        look: live.look,
        child: _HiddenPreviewBanner(
          workspace: workspace,
          ops: ops,
          session: session,
          onClose: close,
          onReturn: () {
            close();
            unawaited(onReturn(overlayContext));
          },
        ),
      );
    },
  );
  overlay.insert(entry);
}

class HiddenSessions extends StatefulWidget {
  const HiddenSessions({super.key, required this.workspace, required this.ops, this.onPreview, this.now});

  final Workspace workspace;
  final SessionOps ops;

  /// 點擊查看回放：先檢視內容再決定是否取消隱藏或刪除。
  final ValueChanged<Session>? onPreview;

  /// 測試用：固定「現在」（相對時間）。
  final int? now;

  @override
  State<HiddenSessions> createState() => _HiddenSessionsState();
}

class _HiddenSessionsState extends State<HiddenSessions> {
  var _selected = <String>{};
  String? _anchor;
  Timer? _clock;
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  var _query = '';

  @override
  void initState() {
    super.initState();
    _searchFocus.addListener(() {
      if (mounted) setState(() {});
    });
    _search.addListener(() {
      if (_query != _search.text) setState(() => _query = _search.text);
    });
    // 時間（「3分钟」）30 秒重畫一次（網頁端的 useNow(30_000)）。
    _clock = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _searchFocus.dispose();
    _search.dispose();
    _clock?.cancel();
    super.dispose();
  }

  void _toggle(List<Session> list, String id, bool range) {
    final on = !_selected.contains(id);
    final order = [for (final session in list) session.id];
    final targets = range ? rangeBetween(order, _anchor, id) : [id];
    setState(() {
      final next = {..._selected};
      for (final item in targets) {
        on ? next.add(item) : next.remove(item);
      }
      _selected = next;
      _anchor = id;
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final searchFocused = _searchFocus.hasFocus;
    final safeBottom = UiScale.mobileOf(context) ? MediaQuery.paddingOf(context).bottom : 0.0;
    final keyboardBottom = MediaQuery.viewInsetsOf(context).bottom;
    final bottom = math.max(safeBottom, keyboardBottom);
    return ListenableBuilder(
      listenable: widget.workspace,
      builder: (context, _) {
        final workspace = widget.workspace;
        final sessions = workspace.sessions;
        final allHidden = excludeTeamSessions(hiddenSessions(sessions), workspace.teamIndex);
        String? serverNameOf(Session session) => session.server == null
            ? null
            : workspace.groups.where((space) => space.group == session.server).firstOrNull?.remote?.name;
        final q = _query.trim().toLowerCase();
        final list = q.isEmpty
            ? allHidden
            : [
                for (final session in allHidden)
                  if (displayTitle(session).toLowerCase().contains(q) ||
                      (workspace.projects.where((item) => item.id == session.projectId).firstOrNull?.name ?? '')
                          .toLowerCase()
                          .contains(q) ||
                      (serverNameOf(session) ?? '').toLowerCase().contains(q) ||
                      agentNameOf(
                        session.agent,
                        workspace.spaceOf(session.id)?.agents ?? const [],
                      ).toLowerCase().contains(q))
                    session,
              ];
        // 搜索生效時嚴格僅對當前可見篩選項計算已選與批量目標，杜絕盲刪畫面外的隱藏會話。
        final visibleIds = {for (final session in list) session.id};
        final chosen = [
          for (final session in list)
            if (_selected.contains(session.id)) session,
        ];
        final ids = [for (final session in chosen) session.id];
        final everything = list.isNotEmpty && list.every((session) => _selected.contains(session.id));
        final now = widget.now ?? DateTime.now().millisecondsSinceEpoch;
        final items = [
          BarItem(action: BatchAction.unhide, label: '取消隐藏', ids: ids),
          BarItem(
            action: BatchAction.delete,
            label: '删除',
            danger: true,
            // 連同它代表的舊紀錄一起刪，舊的才不會冒出來。
            ids: withLineage(sessions, null, ids),
            confirm: batchConfirm(BatchAction.delete, chosen.length, 0),
          ),
        ];
        // 只佔內容的高：電腦上的對話框照內容的高置中（網頁端的 hidden 情境量到 249 高），不撐到視窗高；清單太長時捲動，
        // 動作列留在下面。
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(12 * k, 12 * k, 12 * k, allHidden.isEmpty ? 20 * k + bottom : 10 * k),
                child: DefaultTextStyle.merge(
                  style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: EdgeInsets.symmetric(horizontal: 8 * k),
                        child: CssLines(
                          lineHeight: 17.8286,
                          child: Text(
                            '不在会话栏、搜索和提醒里显示，名称和输出回放均已保留。取消隐藏后回到原来的项目文件夹，也可从「历史对话」继续。',
                            style: TapText.sans(11.1429, height: 17.8286, color: c.mutedFg),
                          ),
                        ),
                      ),
                      if (allHidden.isNotEmpty) ...[
                        SizedBox(height: 10 * k),
                        Padding(
                          padding: EdgeInsets.symmetric(horizontal: 8 * k),
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: _searchFocus.requestFocus,
                            child: AnimatedContainer(
                              duration: TapMotion.fast,
                              height: 34 * k,
                              padding: EdgeInsets.symmetric(horizontal: 10 * k),
                              decoration: BoxDecoration(
                                color: c.panelBg,
                                border: Border.all(color: searchFocused ? c.brand : c.border, width: k),
                                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                                boxShadow: [
                                  if (searchFocused)
                                    BoxShadow(color: c.brand.withValues(alpha: 0.14), spreadRadius: 3 * k),
                                ],
                              ),
                              child: Row(
                                spacing: 8 * k,
                                children: [
                                  TapIconView(TapIcon.search, size: 14 * k, color: c.mutedFg),
                                  Expanded(
                                    child: Semantics(
                                      label: '搜索已隐藏的会话',
                                      textField: true,
                                      child: CupertinoTextField(
                                        cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                                        controller: _search,
                                        focusNode: _searchFocus,
                                        placeholder: '搜索已隐藏的会话…',
                                        padding: EdgeInsets.zero,
                                        decoration: null,
                                        cursorColor: c.brand,
                                        style: TapText.sans(12.0714, height: 18.1071, color: c.fg),
                                        placeholderStyle: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg),
                                      ),
                                    ),
                                  ),
                                  if (_query.isNotEmpty)
                                    TouchHitPad(
                                      minWidth: 40,
                                      minHeight: 40,
                                      child: FocusTap(
                                        onTap: _search.clear,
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
                                            onTap: _search.clear,
                                            child: Padding(
                                              padding: EdgeInsets.all(4 * k),
                                              child: TapIconView(TapIcon.x, size: 13 * k, color: c.mutedFg),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                      SizedBox(height: 10 * k),
                      if (allHidden.isEmpty)
                        Padding(
                          padding: EdgeInsets.symmetric(vertical: 16 * k, horizontal: 12 * k),
                          child: Text('没有隐藏的会话。', style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
                        )
                      else if (list.isEmpty)
                        Padding(
                          padding: EdgeInsets.symmetric(vertical: 16 * k, horizontal: 12 * k),
                          child: Text('未找到匹配的已隐藏会话。', style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
                        )
                      else
                        // `.hidden-list`：列與列之間隔 2（左右各往外 8：外面的留白少 8，說明另外補回來）。
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: 2 * k,
                          children: [
                            for (final session in list)
                              _HiddenRow(
                                session: session,
                                serverName: serverNameOf(session),
                                project: workspace.projects
                                    .where((item) => item.id == session.projectId)
                                    .firstOrNull
                                    ?.name,
                                agents: workspace.spaceOf(session.id)?.agents ?? const [],
                                now: now,
                                on: _selected.contains(session.id),
                                onTap: (range) => _toggle(list, session.id, range),
                                onPreview: widget.onPreview == null ? null : () => widget.onPreview!(session),
                              ),
                          ],
                        ),
                    ],
                  ),
                ),
              ),
            ),
            if (allHidden.isNotEmpty)
              // 動作列貼在面板底部（`.hidden-foot`）：上 8、左右 20、下至少 14（或 Home 指示條）。
              ColoredBox(
                color: c.bg,
                child: SelectionBar(
                  count: chosen.length,
                  everything: everything,
                  onAll: () => setState(() {
                    if (everything) {
                      _selected = {
                        for (final id in _selected)
                          if (!visibleIds.contains(id)) id,
                      };
                    } else if (q.isNotEmpty) {
                      _selected = {...visibleIds};
                    } else {
                      _selected = {..._selected, ...visibleIds};
                    }
                  }),
                  items: items,
                  run: widget.ops.batch,
                  padding: EdgeInsets.fromLTRB(20 * k, 8 * k, 20 * k, bottom > 14 * k ? bottom : 14 * k),
                  onDone: (action, result) {
                    // 做完的會話離開清單；失敗的留著選中，錯誤留在動作列上。
                    final failed = {for (final failure in result.failed) failure.id};
                    final acted = ids.toSet();
                    setState(
                      () => _selected = {
                        for (final id in _selected)
                          if (!acted.contains(id) || failed.contains(id)) id,
                      },
                    );
                  },
                ),
              ),
          ],
        );
      },
    );
  }
}

/// 一列（`.hidden-row`）：勾選框、CLI 圖示、標題與「[伺服器 · ]專案 · CLI」、最右邊查看回放與多久以前；選中的是淡品牌底，圓角 10。
class _HiddenRow extends StatelessWidget {
  const _HiddenRow({
    required this.session,
    this.serverName,
    required this.project,
    required this.agents,
    required this.now,
    required this.on,
    required this.onTap,
    this.onPreview,
  });

  final Session session;
  final String? serverName;
  final String? project;
  final List<Map<String, dynamic>> agents;
  final int now;
  final bool on;

  /// 點了（[range]：按著 Shift，選一段）。
  final ValueChanged<bool> onTap;

  /// 檢視該會話的輸出回放。
  final VoidCallback? onPreview;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final title = displayTitle(session);
    final active = lastActive(session);
    final detail = [
      if ((serverName ?? '').isNotEmpty) serverName!,
      (project ?? '').isNotEmpty ? project! : '已删除的项目',
      agentNameOf(session.agent, agents),
    ].join(' · ');
    final previewBtn = onPreview == null
        ? null
        : TouchHitPad(
            minWidth: 40,
            minHeight: 40,
            child: FocusTap(
              onTap: onPreview,
              radius: TapSizes.radiusSm * k,
              unit: k,
              child: Semantics(
                container: true,
                button: true,
                label: '查看「$title」的回放',
                excludeSemantics: true,
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: onPreview,
                    child: Container(
                      width: 28 * k,
                      height: 28 * k,
                      alignment: Alignment.center,
                      child: TapIconView(TapIcon.eye, size: 15 * k, color: c.mutedFg),
                    ),
                  ),
                ),
              ),
            ),
          );
    return AnimatedContainer(
      duration: TapMotion.fast,
      constraints: const BoxConstraints(minHeight: 48 * 13 / 14),
      decoration: BoxDecoration(
        color: on ? c.brandSoft : c.brandSoft.withValues(alpha: 0),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Row(
        children: [
          Expanded(
            child: FocusTap(
              onTap: () => onTap(HardwareKeyboard.instance.isShiftPressed),
              radius: TapSizes.radiusMd * k,
              unit: k,
              child: Semantics(
                container: true,
                checked: on,
                label: title,
                hint: detail,
                onTap: () => onTap(false),
                excludeSemantics: true,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => onTap(HardwareKeyboard.instance.isShiftPressed),
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(10 * k, 6 * k, previewBtn == null ? 10 * k : 4 * k, 6 * k),
                    child: Row(
                      spacing: 10 * k,
                      children: [
                        SelectBox(on ? Check.on : Check.off),
                        SizedBox(
                          width: 18 * k,
                          height: 18 * k,
                          child: Center(child: AgentIcon(session.agent, size: 15 * k)),
                        ),
                        Expanded(
                          // 名稱與說明照網頁端的小數行高佔高（一列 47.3；Flutter 取整數的行高會多 0.7，兩列下來選取列低 2）。
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            spacing: 1 * k,
                            children: [
                              CssLines(
                                lineHeight: 17.55,
                                child: Text(
                                  title,
                                  maxLines: 1,
                                  softWrap: false,
                                  overflow: TextOverflow.ellipsis,
                                  style: TapText.sans(12.5357, height: 17.55, weight: FontWeight.w500, color: c.fg),
                                ),
                              ),
                              CssLines(
                                lineHeight: 16.7143,
                                child: Text(
                                  detail,
                                  maxLines: 1,
                                  softWrap: false,
                                  overflow: TextOverflow.ellipsis,
                                  style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
                                ),
                              ),
                            ],
                          ),
                        ),
                        Text(
                          relativeTime(active, now),
                          style: TapText.sans(
                            10.6786,
                            height: 16.0179,
                            color: c.mutedFg,
                          ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (previewBtn != null)
            Padding(
              padding: EdgeInsets.only(right: 6 * k),
              child: Overlay.maybeOf(context) != null ? TitleTip(message: '查看回放', child: previewBtn) : previewBtn,
            ),
        ],
      ),
    );
  }
}

/// 預覽隱藏會話時的頂欄橫幅：顯示「取消隐藏 · 返回列表」，方便預覽後一鍵恢復或返回隱藏清單。
class _HiddenPreviewBanner extends StatefulWidget {
  const _HiddenPreviewBanner({
    required this.workspace,
    required this.ops,
    required this.session,
    required this.onClose,
    required this.onReturn,
  });

  final Workspace workspace;
  final SessionOps ops;
  final Session session;
  final VoidCallback onClose;
  final VoidCallback onReturn;

  @override
  State<_HiddenPreviewBanner> createState() => _HiddenPreviewBannerState();
}

class _HiddenPreviewBannerState extends State<_HiddenPreviewBanner> {
  var _busy = false;
  var _error = '';

  @override
  void initState() {
    super.initState();
    widget.workspace.addListener(_checkStillHidden);
  }

  @override
  void dispose() {
    widget.workspace.removeListener(_checkStillHidden);
    super.dispose();
  }

  void _checkStillHidden() {
    final current = widget.workspace.session(widget.session.id);
    if (current == null || current.hiddenAt == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onClose();
      });
    }
  }

  Future<void> _unhide() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final result = await widget.ops.batch(BatchAction.unhide, [widget.session.id]);
      if (!mounted) return;
      if (result.failed.isEmpty) {
        widget.onClose();
      } else {
        setState(() {
          _busy = false;
          _error = result.failed.first.error.isNotEmpty ? result.failed.first.error : '取消隐藏失败';
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '$error';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final top = MediaQuery.paddingOf(context).top + (UiScale.mobileOf(context) ? 52 * k : 56 * k);
    final title = displayTitle(widget.session);
    return Positioned(
      top: top,
      left: 10 * k,
      right: 10 * k,
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 640 * k),
          child: DefaultTextStyle(
            style: TapText.sans(12.0714, height: 17.5, color: c.fg),
            child: Container(
              padding: EdgeInsets.fromLTRB(12 * k, 8 * k, 8 * k, 8 * k),
              decoration: BoxDecoration(
                color: c.panelBg,
                border: Border.all(color: mix(c.brand, 0.45, c.border), width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
              ).shadowed(theme.shadows.shadowOverlay, theme.shadows.overlayInset, scale: k),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 4 * k,
                children: [
                  Row(
                    spacing: 8 * k,
                    children: [
                      TapIconView(TapIcon.eyeOff, size: 14 * k, color: c.brand),
                      Expanded(
                        child: Text(
                          '正在预览已隐藏会话：$title',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(11.6071, height: 16.5, weight: FontWeight.w500, color: c.fg),
                        ),
                      ),
                      TouchHitPad(
                        minWidth: 38,
                        minHeight: 38,
                        child: FocusTap(
                          onTap: _busy ? null : () => unawaited(_unhide()),
                          radius: TapSizes.radiusSm * k,
                          unit: k,
                          child: Semantics(
                            button: true,
                            enabled: !_busy,
                            label: '取消隐藏',
                            excludeSemantics: true,
                            onTap: _busy ? null : () => unawaited(_unhide()),
                            child: MouseRegion(
                              cursor: _busy ? SystemMouseCursors.basic : SystemMouseCursors.click,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: _busy ? null : () => unawaited(_unhide()),
                                child: Padding(
                                  padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 4 * k),
                                  child: _busy
                                      ? Spinner(size: 12 * k, color: c.brand)
                                      : Text(
                                          '取消隐藏',
                                          style: TapText.sans(
                                            11.6071,
                                            height: 16.5,
                                            weight: FontWeight.w600,
                                            color: c.brand,
                                          ),
                                        ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      Text('·', style: TapText.sans(11.6071, height: 16.5, color: c.mutedFg)),
                      TouchHitPad(
                        minWidth: 38,
                        minHeight: 38,
                        child: FocusTap(
                          onTap: _busy ? null : widget.onReturn,
                          radius: TapSizes.radiusSm * k,
                          unit: k,
                          child: Semantics(
                            button: true,
                            enabled: !_busy,
                            label: '返回列表',
                            excludeSemantics: true,
                            onTap: _busy ? null : widget.onReturn,
                            child: MouseRegion(
                              cursor: _busy ? SystemMouseCursors.basic : SystemMouseCursors.click,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: _busy ? null : widget.onReturn,
                                child: Padding(
                                  padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 4 * k),
                                  child: Text(
                                    '返回列表',
                                    style: TapText.sans(11.6071, height: 16.5, weight: FontWeight.w500, color: c.fg2),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      TouchHitPad(
                        minWidth: 36,
                        minHeight: 36,
                        child: FocusTap(
                          onTap: widget.onClose,
                          radius: TapSizes.radiusSm * k,
                          unit: k,
                          child: Semantics(
                            button: true,
                            label: '关闭提示',
                            excludeSemantics: true,
                            onTap: widget.onClose,
                            child: MouseRegion(
                              cursor: SystemMouseCursors.click,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: widget.onClose,
                                child: Padding(
                                  padding: EdgeInsets.all(4 * k),
                                  child: TapIconView(TapIcon.x, size: 13 * k, color: c.mutedFg),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (_error.isNotEmpty)
                    Text(
                      _error,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(10.6786, height: 15.5, color: c.destructive),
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
