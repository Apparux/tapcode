// 統籌頁「待处理」置頂提醒與成員啟動提示／終端等待卡片：
// - [TeamMemberWaitingCard]：呈現在統籌頁可直接處理的成員啟動信任提示（資料夾信任、hook 信任），以及需打開成員會話
//   處理的啟動選擇（版本更新、登入、MCP、配色、條款）與終端等待（原生選單、terminalOnly 審批）。樣式與核心審批卡
//   及 [TeamApprovalCard] 一致（ThemeProtected、1px 柔邊、中性微影、右上 MetricPill）。
// - [TeamPendingPinnedBar]：固定在「团队动态」分頁頂部的置頂提醒，列出目前所有待處理項目（成員名稱、事項、已等待時間）；
//   點擊單項可就地展開處理卡片或定位到對應時間線卡片，全部處理完成後自動消失。手機與電腦皆就地展開，不從底部彈出。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../cli/index.dart' show cliOf;
import '../../logic/team_pending.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/metric_cards.dart' show MetricPill, MetricTone;
import '../../ui/no_select_tap.dart';
import '../../ui/theme_part.dart' show ThemeProtected;
import '../../ui/ui_scale.dart';
import '../session/composer.dart' show agentName;

/// 統籌頁內的成員啟動提示與終端等待卡片：
/// - `startupTrust`：提供「信任此文件夹」直接呼叫 `/sessions/{sid}/trust` 與「打开成员会话」；
/// - `startupHooks`：提供「信任并继续」直接呼叫 `/sessions/{sid}/trust-hooks` 與「打开成员会话」；
/// - `startupChoice`：不自動按任何選項，寫明原因並提供「打开成员会话」；
/// - `terminalWaiting`：寫明無法在統籌頁直接處理的原因並提供「打开成员会话」。
class TeamMemberWaitingCard extends StatelessWidget {
  const TeamMemberWaitingCard({
    super.key,
    required this.item,
    this.workPath,
    this.trusting = false,
    this.onTrust,
    required this.onOpenSession,
  });

  final TeamPendingItem item;

  /// 成員工作目錄（`startupTrust` 時顯示，方便使用者確認信任的資料夾路徑）。
  final String? workPath;

  /// 是否正在送出信任確認（送出時按鈕轉圈並防重複點擊）。
  final bool trusting;

  /// 點擊「信任此文件夹」或「信任并继续」的回呼（僅 `startupTrust`／`startupHooks` 提供）。
  final VoidCallback? onTrust;

  /// 打開成員會話（`terminalOnly` 與 `startupChoice`／`terminalWaiting` 的主要動作）。
  final VoidCallback onOpenSession;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final accent = c.warning;
    final iconBg = mix(accent, dark ? 0.18 : 0.12, c.surface, space: MixSpace.oklab);
    final cliName = agentName(item.agent.isEmpty ? 'claude' : item.agent);
    final canTrust = item.kind == TeamPendingKind.startupTrust || item.kind == TeamPendingKind.startupHooks;
    final screenApprovals = item.session?.cli?.screenApprovals ?? false;

    final title = switch (item.kind) {
      TeamPendingKind.startupTrust => '$cliName 等待确认是否信任文件夹',
      TeamPendingKind.startupHooks => '$cliName 等待确认是否信任新的 hook',
      TeamPendingKind.startupChoice => '$cliName 启动时有选项等待确认',
      TeamPendingKind.terminalWaiting => '$cliName 终端中有待处理项',
      _ => '$cliName 等待处理',
    };
    final badgeText = switch (item.kind) {
      TeamPendingKind.startupTrust || TeamPendingKind.startupHooks => '待确认',
      TeamPendingKind.startupChoice || TeamPendingKind.terminalWaiting => '需打开会话',
      _ => '待处理',
    };
    final description = switch (item.kind) {
      TeamPendingKind.startupTrust => '首次在此文件夹启动时需确认信任。信任后可读取、修改并执行该目录中的文件。',
      TeamPendingKind.startupHooks => () {
        final prompt = cliOf(item.agent)?.hooksTrust?.prompt ?? '';
        return prompt.isNotEmpty ? prompt : '首次启用该工具的 hook 时需确认信任，确认后将继续执行。';
      }(),
      TeamPendingKind.startupChoice => '当前可能停在版本更新、登录、MCP 或初始化设置提示。为避免误操作，不会自动选择，请打开成员会话查看并手动处理。',
      TeamPendingKind.terminalWaiting =>
        screenApprovals ? '终端中的确认提示未生成审批卡片，或已改为在终端中处理，请打开成员会话查看。' : '终端中有交互菜单或提示正在等待选择，请在成员会话的终端中查看并处理。',
      _ => item.summary,
    };
    final footerRule = switch (item.kind) {
      TeamPendingKind.startupTrust => '在此期间发送的消息将加入队列，完成选择后发出；如不信任，请在终端里选择退出，会话将结束。',
      TeamPendingKind.startupHooks => '${cliOf(item.agent)?.hooksTrust?.rule ?? ''}在此期间发送的消息将加入队列，完成选择后发出。',
      _ => null,
    };
    final icon = switch (item.kind) {
      TeamPendingKind.startupTrust => TapIcon.folder,
      TeamPendingKind.startupChoice || TeamPendingKind.terminalWaiting => TapIcon.squareTerminal,
      _ => TapIcon.shieldQuestion,
    };

    final outerRadius = TapSizes.radiusLg * k;
    return ThemeProtected(
      child: Semantics(
        container: true,
        liveRegion: true,
        explicitChildNodes: true,
        child: Container(
          decoration: BoxDecoration(
            color: c.panelBg,
            border: Border.all(color: c.border, width: k),
            borderRadius: BorderRadius.circular(outerRadius),
            boxShadow: scaledShadows(theme.shadows.shadowFloat, k),
          ).withInset(scaledShadows(theme.shadows.floatInset, k)),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(innerRadius(outerRadius, k)),
            child: Stack(
              fit: StackFit.passthrough,
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(16 * k, 12 * k, 14 * k, 13 * k),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    spacing: 10 * k,
                    children: [
                      Row(
                        spacing: 8 * k,
                        children: [
                          Container(
                            width: 24 * k,
                            height: 24 * k,
                            decoration: BoxDecoration(
                              color: iconBg,
                              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                            ),
                            alignment: Alignment.center,
                            child: TapIconView(icon, size: 14 * k, color: accent),
                          ),
                          Expanded(
                            child: Text(
                              title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(12.2, height: 16.5, weight: FontWeight.w700, color: c.fg),
                            ),
                          ),
                          ExcludeSemantics(
                            child: MetricPill(text: badgeText, tone: MetricTone.warning, compact: true),
                          ),
                        ],
                      ),
                      if (item.kind == TeamPendingKind.startupTrust && workPath != null && workPath!.isNotEmpty)
                        Container(
                          padding: EdgeInsets.symmetric(horizontal: 9 * k, vertical: 6 * k),
                          decoration: BoxDecoration(
                            color: dark ? c.bg : c.surface,
                            border: Border.all(color: c.border, width: k),
                            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                          ),
                          child: Text(workPath!, style: TapText.mono(11.2, height: 16.5, color: c.fg2)),
                        ),
                      Text(description, style: TapText.sans(11.8, height: 18.0, color: c.fg2)),
                      Wrap(
                        spacing: 8 * k,
                        runSpacing: 8 * k,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (canTrust && onTrust != null)
                            TapButton(
                              label: item.kind == TeamPendingKind.startupHooks ? '信任并继续' : '信任此文件夹',
                              small: true,
                              primary: true,
                              busy: trusting,
                              icon: TapIcon.check,
                              iconSize: 14 * k,
                              iconStroke: 2,
                              gap: 5 * k,
                              onPressed: trusting ? null : onTrust,
                            ),
                          TapButton(
                            label: '打开成员会话',
                            small: true,
                            primary: !(canTrust && onTrust != null),
                            icon: TapIcon.externalLink,
                            iconSize: 13 * k,
                            gap: 5 * k,
                            onPressed: onOpenSession,
                          ),
                        ],
                      ),
                      if (footerRule != null && footerRule.isNotEmpty)
                        Text(footerRule, style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
                    ],
                  ),
                ),
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  width: 3.5 * k,
                  child: IgnorePointer(
                    child: DecoratedBox(decoration: BoxDecoration(color: accent)),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 「团队动态」分頁頂部的置頂待處理提醒：
/// 固定在捲動區上方，列出目前所有待處理（成員名稱、事項、已等待多久），點一項就地展開處理或定位到該卡片；
/// 全部處理完自動消失。
///
/// 螢幕鍵盤與高度保護策略：
/// - 由上層 `LayoutBuilder` 傳入 [maxHeight] 與 [keyboardOpen]；
/// - 手機鍵盤打開且未展開處理卡（焦點在底部輸入卡）時，自動收合列表為單行摘要以保留對話與輸入空間；
/// - 手機鍵盤打開且正在展開卡內輸入（例如「拒绝并说明…」或提問「其他」）時，隱藏其餘列表項、只保留單行標題列與
///   可捲動的展開卡片，並將整個置頂提醒盒嚴格限制在 [maxHeight] 之內，避免 RenderFlex 溢出或輸入欄被遮擋。
class TeamPendingPinnedBar extends StatefulWidget {
  const TeamPendingPinnedBar({
    super.key,
    required this.items,
    required this.nowMs,
    required this.cardBuilder,
    required this.onLocate,
    this.maxHeight,
    this.keyboardOpen = false,
    this.initialCollapsed = false,
    this.focusMemberSessionId,
    this.focusNonce = 0,
    this.workPathOf,
    this.onTrustAll,
  });

  final List<TeamPendingItem> items;
  final int nowMs;

  /// 由上層依剩餘可視高度提供的高度上限（像素）；空值時採預設展開上限。
  final double? maxHeight;

  /// 目前是否開啟螢幕鍵盤（手機版用以自動收合多餘列表並優先保留展開卡輸入空間）。
  final bool keyboardOpen;

  /// 是否以單行折疊態啟動（供「对话」分頁捲離底部時的 32px 緊湊待處理條使用）。
  final bool initialCollapsed;

  /// 從面板點擊具體成員時直接展開該成員的待處理審批卡（搭配遞增 [focusNonce] 避免收起後重複觸發）。
  final String? focusMemberSessionId;
  final int focusNonce;

  /// 取得待處理條目對應的工作目錄（用於識別 ≥2 條同目錄啟動信任，提供「全部信任（N）」）。
  final String? Function(TeamPendingItem item)? workPathOf;

  /// 批量信任同目錄多個成員啟動信任提示。
  final Future<void> Function(List<({String sessionId, String startup})> targets)? onTrustAll;

  /// 為可就地處理的待處理項目建構完整卡片（與「对话」分頁底部卡片共用同一份建構函式）。
  final Widget? Function(BuildContext context, TeamPendingItem item) cardBuilder;

  /// 點擊不可就地展開的項目（看守異常、統籌無法接收通知、畫面統籌自身審批）時定位到對應卡片或操作區域。
  final ValueChanged<TeamPendingItem> onLocate;

  @override
  State<TeamPendingPinnedBar> createState() => _TeamPendingPinnedBarState();
}

class _TeamPendingPinnedBarState extends State<TeamPendingPinnedBar> {
  /// 是否收合成單行摘要（多項時可收起節省空間）。
  late var _collapsed = widget.initialCollapsed;

  /// 超過 3 項時是否展開全部條目（預設露前 2 項，避免佔據過多垂直空間）。
  var _showAll = false;

  /// 目前在置頂提醒內就地展開處理卡片的項目 ID。
  String? _expandedId;

  /// 上一次已套用的成員直展序號。
  int _appliedFocusNonce = 0;

  /// 處理完當前展開條後順延下一條的防誤觸短暫停頓計時器（避免 0ms 瞬移造成連點誤批）。
  Timer? _autoAdvanceTimer;

  /// 批量信任進行中旗標。
  var _batchTrusting = false;

  @override
  void initState() {
    super.initState();
    _applyFocusMember();
  }

  @override
  void dispose() {
    _autoAdvanceTimer?.cancel();
    super.dispose();
  }

  void _applyFocusMember() {
    final sid = widget.focusMemberSessionId;
    if (sid == null || sid.isEmpty || widget.focusNonce == 0 || widget.focusNonce == _appliedFocusNonce) return;
    _appliedFocusNonce = widget.focusNonce;
    final target = widget.items.where((item) => item.sessionId == sid && item.expandableInBar).firstOrNull;
    if (target != null) {
      _autoAdvanceTimer?.cancel();
      _collapsed = false;
      _expandedId = target.id;
    }
  }

  void _scheduleAutoAdvance(String? nextId) {
    _autoAdvanceTimer?.cancel();
    _autoAdvanceTimer = null;
    if (nextId == null) return;
    _autoAdvanceTimer = Timer(const Duration(milliseconds: 280), () {
      _autoAdvanceTimer = null;
      if (!mounted || _collapsed || _expandedId != null) return;
      if (!widget.items.any((item) => item.id == nextId && item.expandableInBar)) return;
      setState(() => _expandedId = nextId);
    });
  }

  @override
  void didUpdateWidget(TeamPendingPinnedBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_expandedId != null && !widget.items.any((item) => item.id == _expandedId)) {
      final oldIdx = oldWidget.items.indexWhere((item) => item.id == _expandedId);
      _expandedId = null;
      final remaining = widget.items.where((item) => item.expandableInBar).toList();
      if (remaining.isNotEmpty) {
        final pickIdx = oldIdx < 0 ? 0 : (oldIdx < remaining.length ? oldIdx : 0);
        _scheduleAutoAdvance(remaining[pickIdx].id);
      } else {
        _autoAdvanceTimer?.cancel();
      }
    }
    if (widget.items.isEmpty) {
      _autoAdvanceTimer?.cancel();
      _collapsed = widget.initialCollapsed;
      _showAll = false;
      _expandedId = null;
    } else if (widget.items.length <= 3) {
      _showAll = false;
    }
    _applyFocusMember();
  }

  Color _toneColor(TapColors c, TeamPendingTone tone) => switch (tone) {
    TeamPendingTone.waiting => c.warning,
    TeamPendingTone.question => c.brand,
    TeamPendingTone.critical => c.destructive,
  };

  void _toggleItem(TeamPendingItem item) {
    _autoAdvanceTimer?.cancel();
    if (!item.expandableInBar) {
      widget.onLocate(item);
      return;
    }
    setState(() {
      _collapsed = false;
      _expandedId = _expandedId == item.id ? null : item.id;
    });
  }

  void _stepExpanded(List<TeamPendingItem> expandable, int delta) {
    if (expandable.length < 2 || _expandedId == null) return;
    _autoAdvanceTimer?.cancel();
    final idx = expandable.indexWhere((item) => item.id == _expandedId);
    if (idx < 0) return;
    final nextIdx = (idx + delta + expandable.length) % expandable.length;
    setState(() {
      _collapsed = false;
      _expandedId = expandable[nextIdx].id;
    });
  }

  /// 找出同工作目錄下 ≥2 條可一鍵信任的啟動信任項目（依同目錄最大組回傳）。
  List<({String sessionId, String startup})> _sameDirTrustBatch() {
    if (widget.onTrustAll == null || widget.workPathOf == null) return const [];
    final groups = <String, List<({String sessionId, String startup})>>{};
    for (final item in widget.items) {
      final sid = item.sessionId;
      if (sid == null || sid.isEmpty) continue;
      if (item.kind != TeamPendingKind.startupTrust && item.kind != TeamPendingKind.startupHooks) continue;
      final path = widget.workPathOf!(item)?.trim();
      if (path == null || path.isEmpty) continue;
      final startup = item.kind == TeamPendingKind.startupHooks ? 'hooks' : 'trust';
      (groups['$startup\u0000$path'] ??= []).add((sessionId: sid, startup: startup));
    }
    List<({String sessionId, String startup})> best = const [];
    for (final list in groups.values) {
      if (list.length >= 2 && list.length > best.length) best = list;
    }
    return best;
  }

  Future<void> _runBatchTrust(List<({String sessionId, String startup})> targets) async {
    final run = widget.onTrustAll;
    if (run == null || _batchTrusting || targets.isEmpty) return;
    setState(() => _batchTrusting = true);
    try {
      await run(targets);
    } finally {
      if (mounted) setState(() => _batchTrusting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.items.isEmpty) return const SizedBox.shrink();
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final mobile = UiScale.mobileOf(context);
    final hasCritical = widget.items.any((item) => item.tone == TeamPendingTone.critical);
    final hasWaiting = widget.items.any((item) => item.tone == TeamPendingTone.waiting);
    final accent = hasCritical
        ? c.destructive
        : hasWaiting
        ? c.warning
        : c.brand;
    final divider = c.border;
    final count = widget.items.length;
    final single = count == 1;
    final previewNames = widget.items.map((e) => e.memberName).toSet().take(3).join('、');

    final expandedItem = _expandedId == null ? null : widget.items.where((item) => item.id == _expandedId).firstOrNull;
    final expandedCard = expandedItem == null ? null : widget.cardBuilder(context, expandedItem);
    final expandableItems = widget.items.where((item) => item.expandableInBar).toList();
    final expandedIndex = expandedItem == null ? -1 : expandableItems.indexWhere((item) => item.id == expandedItem.id);
    final sameDirTrust = _sameDirTrustBatch();

    final visibleItems = (!_showAll && count > 3) ? widget.items.take(2).toList() : widget.items;
    final hiddenCount = count - visibleItems.length;
    final keyboardCompact = widget.keyboardOpen && mobile;
    // 手機鍵盤打開且未展開卡片時自動收起列表（留出對話與輸入卡空間，點標題會主動收起鍵盤並展開清單）；
    // 電腦與手機展開任一處理卡片時均暫時隱藏其餘條目，讓矮視口（如 1280×720）或高審批卡的「允许／拒绝」按鈕
    // 直接完整可見、免在小捲動區內二次捲動。
    final keyboardCollapsedList = keyboardCompact && expandedCard == null;
    final effectiveCollapsed = _collapsed || keyboardCollapsedList;
    final expandedFocus = expandedCard != null;
    final showListRows = !effectiveCollapsed && !expandedFocus;
    final rowH = touch ? 40.0 : 28.0 * k;
    final headerH = widget.initialCollapsed && effectiveCollapsed ? 32.0 * k : (touch ? 40.0 : 28.0 * k);
    final estimatedListH = visibleItems.length * rowH + (visibleItems.length > 1 ? visibleItems.length - 1 : 0) * k;
    final listNeedsScroll =
        (_showAll && count > 3) || (widget.maxHeight != null && headerH + estimatedListH + 4 * k > widget.maxHeight!);

    void onHeaderTap() {
      _autoAdvanceTimer?.cancel();
      if (expandedFocus) {
        setState(() => _expandedId = null);
        return;
      }
      if (keyboardCollapsedList) {
        FocusManager.instance.primaryFocus?.unfocus();
        setState(() => _collapsed = false);
        return;
      }
      setState(() => _collapsed = !_collapsed);
    }

    final headerLabel = expandedFocus
        ? '收起当前待处理卡片'
        : keyboardCollapsedList
        ? '收起键盘并展开 $count 项待处理提醒'
        : (effectiveCollapsed ? '展开 $count 项待处理提醒' : '收起 $count 项待处理提醒');

    Widget listColumn() => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < visibleItems.length; i++) ...[
          if (i > 0) Container(height: k, color: divider.withValues(alpha: 0.6)),
          _buildRow(context, c, k, touch, visibleItems[i], expanded: visibleItems[i].id == _expandedId),
        ],
      ],
    );

    Widget stepButton(TapIcon icon, String label, VoidCallback onTap) => TouchHitPad(
      enabled: touch,
      minWidth: 36,
      minHeight: 36,
      child: FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: NoSelectTap(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Semantics(
            container: true,
            button: true,
            label: label,
            excludeSemantics: true,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 3 * k),
              child: TapIconView(icon, size: 13 * k, color: c.fg2),
            ),
          ),
        ),
      ),
    );

    final Widget headerOrSingle = single && !widget.initialCollapsed
        ? _buildRow(
            context,
            c,
            k,
            touch,
            widget.items.first,
            expanded: widget.items.first.id == _expandedId,
            prefix: '待处理 (1)',
          )
        : Container(
            constraints: BoxConstraints(minHeight: headerH),
            padding: EdgeInsets.fromLTRB(12 * k, 3 * k, 8 * k, 3 * k),
            child: Row(
              spacing: 6 * k,
              children: [
                Expanded(
                  child: FocusTap(
                    onTap: onHeaderTap,
                    radius: TapSizes.radiusSm * k,
                    unit: k,
                    child: NoSelectTap(
                      behavior: HitTestBehavior.opaque,
                      onTap: onHeaderTap,
                      child: Semantics(
                        button: true,
                        label: headerLabel,
                        excludeSemantics: true,
                        child: Row(
                          spacing: 7 * k,
                          children: [
                            Container(
                              width: 7 * k,
                              height: 7 * k,
                              decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
                            ),
                            Text(
                              '待处理 ($count)',
                              style: TapText.sans(11.6, height: 15.5, weight: FontWeight.w600, color: c.fg),
                            ),
                            Expanded(
                              child: Text(
                                expandedFocus
                                    ? '${expandedItem!.memberName} · ${expandedItem.summary}'
                                    : keyboardCollapsedList
                                    ? '点击收起键盘查看列表'
                                    : effectiveCollapsed
                                    ? previewNames
                                    : '点击条目就地处理或定位',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TapText.sans(10.8, height: 14.5, color: c.mutedFg),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                if (expandedFocus && expandableItems.length >= 2 && expandedIndex >= 0) ...[
                  Text(
                    '${expandedIndex + 1}/${expandableItems.length}',
                    key: const ValueKey('team-pending-stepper-index'),
                    style: TapText.mono(10.4, height: 14.5, weight: FontWeight.w600, color: c.mutedFg),
                  ),
                  stepButton(TapIcon.chevronLeft, '上一条待处理', () => _stepExpanded(expandableItems, -1)),
                  stepButton(TapIcon.chevronRight, '下一条待处理', () => _stepExpanded(expandableItems, 1)),
                ],
                if (!expandedFocus && !effectiveCollapsed && sameDirTrust.length >= 2)
                  TouchHitPad(
                    enabled: touch,
                    minWidth: 36,
                    minHeight: 36,
                    child: FocusTap(
                      onTap: _batchTrusting ? null : () => unawaited(_runBatchTrust(sameDirTrust)),
                      radius: TapSizes.radiusSm * k,
                      unit: k,
                      child: NoSelectTap(
                        behavior: HitTestBehavior.opaque,
                        onTap: _batchTrusting ? null : () => unawaited(_runBatchTrust(sameDirTrust)),
                        child: Semantics(
                          container: true,
                          button: true,
                          label: '全部信任 ${sameDirTrust.length} 项',
                          excludeSemantics: true,
                          child: Container(
                            padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 3 * k),
                            decoration: BoxDecoration(
                              color: mix(c.brand, 0.12, c.bg),
                              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                            ),
                            child: Text(
                              _batchTrusting ? '信任中…' : '全部信任（${sameDirTrust.length}）',
                              style: TapText.sans(10.6, height: 14.5, weight: FontWeight.w600, color: c.brand),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                if (showListRows && count > 3)
                  TouchHitPad(
                    enabled: touch,
                    minWidth: 36,
                    minHeight: 36,
                    child: FocusTap(
                      onTap: () => setState(() => _showAll = !_showAll),
                      radius: TapSizes.radiusSm * k,
                      unit: k,
                      child: NoSelectTap(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => setState(() => _showAll = !_showAll),
                        child: Semantics(
                          container: true,
                          button: true,
                          label: _showAll ? '收起多余待处理项' : '展开其余 $hiddenCount 项待处理',
                          excludeSemantics: true,
                          child: Container(
                            constraints: BoxConstraints(minHeight: touch ? 36 : 0),
                            alignment: Alignment.center,
                            padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: touch ? 6 : 2 * k),
                            child: Text(
                              _showAll ? '仅看前 2 项' : '展开全部 (+$hiddenCount)',
                              style: TapText.sans(10.8, height: 14.5, weight: FontWeight.w500, color: c.brand),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                TouchHitPad(
                  enabled: touch,
                  minWidth: 36,
                  minHeight: 36,
                  child: FocusTap(
                    onTap: onHeaderTap,
                    radius: TapSizes.radiusSm * k,
                    unit: k,
                    child: NoSelectTap(
                      behavior: HitTestBehavior.opaque,
                      onTap: onHeaderTap,
                      child: Semantics(
                        container: true,
                        button: true,
                        label: headerLabel,
                        excludeSemantics: true,
                        child: Container(
                          constraints: BoxConstraints(minWidth: touch ? 36 : 0, minHeight: touch ? 36 : 0),
                          alignment: Alignment.center,
                          padding: EdgeInsets.all(touch ? 6 : 2 * k),
                          child: TapIconView(
                            effectiveCollapsed ? TapIcon.chevronDown : TapIcon.chevronUp,
                            size: 14 * k,
                            color: c.mutedFg,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );

    // 有展開卡片時：其餘清單列已隱藏，僅由單行標題列＋受限高度的可捲動展開卡片構成，
    // 確保在電腦矮視口（1280×720）或手機鍵盤彈起時按鈕優先露出且總高度嚴格不超過 maxHeight。
    final bodyChildren = <Widget>[
      headerOrSingle,
      if ((!single || widget.initialCollapsed) && showListRows && expandedCard == null) ...[
        Container(height: k, color: divider),
        if (listNeedsScroll)
          Flexible(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: (mobile ? 160 : 148) * k),
              child: SingleChildScrollView(child: listColumn()),
            ),
          )
        else
          listColumn(),
      ],
      if (!effectiveCollapsed && expandedItem != null && expandedCard != null) ...[
        Container(height: k, color: divider),
        Flexible(
          child: SingleChildScrollView(
            child: Container(
              key: ValueKey('team-pending-expanded:${expandedItem.id}'),
              color: dark ? c.bg : c.surface,
              padding: EdgeInsets.fromLTRB(12 * k, 10 * k, 10 * k, 10 * k),
              child: expandedCard,
            ),
          ),
        ),
      ],
    ];

    final effectiveMaxHeight = widget.maxHeight ?? (expandedCard != null ? (mobile ? 360.0 : 480.0) * k : null);
    final outerRadius = TapSizes.radiusLg * k;

    return ThemeProtected(
      child: Semantics(
        container: true,
        explicitChildNodes: true,
        child: Container(
          key: const ValueKey('team-pending-pinned-bar'),
          constraints: effectiveMaxHeight == null ? null : BoxConstraints(maxHeight: effectiveMaxHeight),
          decoration: BoxDecoration(
            color: c.panelBg,
            border: Border.all(color: c.border, width: k),
            borderRadius: BorderRadius.circular(outerRadius),
            boxShadow: scaledShadows(theme.shadows.shadowFloat, k),
          ).withInset(scaledShadows(theme.shadows.floatInset, k)),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(innerRadius(outerRadius, k)),
            child: Stack(
              fit: StackFit.passthrough,
              children: [
                Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: bodyChildren,
                ),
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  width: 3.5 * k,
                  child: IgnorePointer(
                    child: DecoratedBox(decoration: BoxDecoration(color: accent)),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildRow(
    BuildContext context,
    TapColors c,
    double k,
    bool touch,
    TeamPendingItem item, {
    required bool expanded,
    String? prefix,
  }) {
    final dot = _toneColor(c, item.tone);
    final waited = teamPendingWaitText(item.sinceMs, nowMs: widget.nowMs);
    final directAction = item.expandableInBar && !item.terminalOnly;
    final actionHint = item.expandableInBar ? (expanded ? '收起' : (item.terminalOnly ? '查看' : '处理')) : '查看';
    final semLabel = [
      ?prefix,
      item.memberName,
      item.summary,
      if (waited.isNotEmpty) '已等待 $waited',
      actionHint,
    ].join('，');
    return FocusTap(
      onTap: () => _toggleItem(item),
      radius: 0,
      unit: k,
      child: NoSelectTap(
        behavior: HitTestBehavior.opaque,
        onTap: () => _toggleItem(item),
        child: Semantics(
          button: true,
          label: semLabel,
          excludeSemantics: true,
          child: Container(
            key: ValueKey('team-pending-row:${item.id}'),
            constraints: BoxConstraints(minHeight: touch ? 40 : 28 * k),
            padding: EdgeInsets.fromLTRB(12 * k, 3 * k, 10 * k, 3 * k),
            color: expanded ? dot.withValues(alpha: 0.10) : null,
            child: Row(
              spacing: 7 * k,
              children: [
                Container(
                  width: 6 * k,
                  height: 6 * k,
                  decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
                ),
                if (prefix != null)
                  Text(
                    prefix,
                    style: TapText.sans(11.4, height: 15.5, weight: FontWeight.w600, color: dot),
                  ),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: 112 * k),
                  child: Text(
                    item.memberName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(11.4, height: 15.5, weight: FontWeight.w600, color: c.fg),
                  ),
                ),
                Expanded(
                  child: Text(
                    item.summary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(11.2, height: 15.5, color: c.fg2),
                  ),
                ),
                if (waited.isNotEmpty)
                  Text(
                    waited,
                    style: TapText.sans(
                      10.6,
                      height: 15.0,
                      color: c.mutedFg,
                    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                  ),
                Text(
                  actionHint,
                  style: TapText.sans(11.0, height: 15.0, weight: FontWeight.w500, color: directAction ? dot : c.brand),
                ),
                TapIconView(
                  item.expandableInBar ? (expanded ? TapIcon.chevronUp : TapIcon.chevronDown) : TapIcon.chevronRight,
                  size: 13 * k,
                  color: c.mutedFg,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
