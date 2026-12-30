// 標籤頁總覽畫面：將目前開著的標籤頁攤開成卡片網格（電腦）或單欄清單（手機），直接在卡片上批准命令、回答單選提問、
// 拖動排序、停留合併分組、向上快速拋出／左滑關閉並撤銷。
// 同時匯出獨立入口元件 [TabOverviewButton]（供電腦標籤列右側放入）、[MobileTabCountButton] 與 [TopbarPullOpenDetector]（手機頂欄）。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../api/api.dart' show ApiError;
import '../api/models.dart';
import '../cli/index.dart' show cliOf;
import '../logic/approval_flow.dart';
import '../logic/tab_overview.dart';
import '../state/prefs.dart';
import '../state/session_digest.dart';
import '../state/session_handles.dart';
import '../state/session_requests.dart';
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/cursor_blink.dart';
import '../ui/notch_frame.dart' show NotchScope;
import '../ui/controls.dart' show TouchHitPad;
import '../ui/float_portal.dart' show RouteBackScope;
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/theme_part.dart';
import '../ui/title_tip.dart';
import '../ui/toast.dart' show showToast;
import '../ui/ui_scale.dart';

double _overviewPx(BuildContext context, {required bool mobile}) =>
    mobile ? 1.0 : (UiScale.touchOf(context) ? 1.0 : desktopPx);

double _smoothStep(double edge0, double edge1, double value) {
  final t = ((value - edge0) / (edge1 - edge0)).clamp(0.0, 1.0);
  return t * t * (3.0 - 2.0 * t);
}

/// 以實際字型、字級與寬度排版，檢查文字在 [maxLines] 行內是否能完整顯示而無任何省略截斷（含顯式換行）。
bool doesCardTextFit({
  required String text,
  required TextStyle style,
  required double maxWidth,
  required int maxLines,
  TextDirection textDirection = TextDirection.ltr,
  TextScaler textScaler = TextScaler.noScaling,
}) {
  if (maxWidth <= 0 || maxLines <= 0) return false;
  // 先以不限行數排版計算實際折行數與總高，再核對帶省略號的限制行數排版，確保原生 Skia 與 WebAssembly（Skwasm）一致。
  final fullPainter = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: textDirection,
    textScaler: textScaler,
  )..layout(maxWidth: maxWidth);
  final lineCount = fullPainter.computeLineMetrics().length;
  final fullHeight = fullPainter.height;
  fullPainter.dispose();
  if (lineCount > maxLines) return false;

  final clampedPainter = TextPainter(
    text: TextSpan(text: text, style: style),
    maxLines: maxLines,
    ellipsis: '\u2026',
    textDirection: textDirection,
    textScaler: textScaler,
  )..layout(maxWidth: maxWidth);
  final fits = !clampedPainter.didExceedMaxLines && fullHeight <= clampedPainter.height + 0.5;
  clampedPainter.dispose();
  return fits;
}

/// 往下傳遞標籤頁總覽的開關狀態、開啟數量與下拉手勢進度，讓頂欄入口按鈕無需逐層透傳回呼即可接線。
class TabOverviewScope extends InheritedWidget {
  const TabOverviewScope({
    super.key,
    required this.open,
    required this.tabCount,
    required this.waitingCount,
    required this.mac,
    required this.toggle,
    required this.openOverview,
    required this.closeOverview,
    required this.updatePull,
    required this.endPull,
    required super.child,
  });

  final bool open;
  final int tabCount;
  final int waitingCount;
  final bool mac;
  final VoidCallback toggle;
  final VoidCallback openOverview;
  final VoidCallback closeOverview;
  final ValueChanged<double> updatePull;
  final void Function(double dy, double vyPxPerSec) endPull;

  static TabOverviewScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<TabOverviewScope>();

  @override
  bool updateShouldNotify(TabOverviewScope oldWidget) =>
      oldWidget.open != open ||
      oldWidget.tabCount != tabCount ||
      oldWidget.waitingCount != waitingCount ||
      oldWidget.mac != mac;
}

/// 電腦標籤列右側的「总览全部标签页」獨立入口元件。
/// 整合進標籤列時可直接放置 `const TabOverviewButton()`，亦支援明確傳入 [open] 與 [onTap]。
class TabOverviewButton extends StatefulWidget {
  const TabOverviewButton({super.key, this.open, this.onTap, this.mac});

  final bool? open;
  final VoidCallback? onTap;
  final bool? mac;

  @override
  State<TabOverviewButton> createState() => _TabOverviewButtonState();
}

class _TabOverviewButtonState extends State<TabOverviewButton> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final scope = TabOverviewScope.maybeOf(context);
    final onTap = widget.onTap ?? scope?.toggle;
    if (onTap == null) return const SizedBox.shrink();
    final isOpen = widget.open ?? scope?.open ?? false;
    final isMac =
        widget.mac ??
        scope?.mac ??
        switch (defaultTargetPlatform) {
          TargetPlatform.macOS || TargetPlatform.iOS => true,
          _ => false,
        };
    final c = TapTheme.colorsOf(context);
    final fine = !UiScale.touchOf(context);
    final px = fine ? desktopPx : 1.0;
    final side = fine ? 32 * desktopPx : 31.6;
    final lit = _down || (fine && _hover);
    final tip = isMac ? '总览 ⌘E' : '总览 Ctrl E';

    return TitleTip(
      message: tip,
      child: TouchHitPad(
        minWidth: 38,
        minHeight: 38,
        enabled: !fine,
        child: FocusTap(
          onTap: onTap,
          radius: TapSizes.radiusSm * px,
          unit: px,
          onPress: (down) => setState(() => _down = down),
          child: Semantics(
            button: true,
            toggled: isOpen,
            label: '总览全部标签页',
            excludeSemantics: true,
            child: MouseRegion(
              cursor: fine ? SystemMouseCursors.click : MouseCursor.defer,
              onEnter: fine ? (_) => setState(() => _hover = true) : null,
              onExit: fine ? (_) => setState(() => _hover = false) : null,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: (_) => setState(() => _down = true),
                onTapCancel: () => setState(() => _down = false),
                onTapUp: (_) => setState(() => _down = false),
                onTap: onTap,
                child: PartIconBox(
                  width: side,
                  height: side,
                  radius: BorderRadius.circular(TapSizes.radiusSm * px),
                  color: isOpen ? c.brandSoft : (lit ? c.muted : null),
                  ink: isOpen ? c.brand : (lit ? c.fg : c.mutedFg),
                  hover: fine && _hover,
                  active: _down,
                  scale: px,
                  builder: (iconColor) => CustomPaint(
                    size: Size.square(16 * px),
                    painter: _OverviewGridIconPainter(color: iconColor, strokeWidth: 1.4 * px),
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

class _OverviewGridIconPainter extends CustomPainter {
  const _OverviewGridIconPainter({required this.color, required this.strokeWidth});

  final Color color;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width / 16.0;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeJoin = StrokeJoin.round;
    const boxes = [
      Rect.fromLTWH(2.8, 2.8, 4.0, 4.0),
      Rect.fromLTWH(9.2, 2.8, 4.0, 4.0),
      Rect.fromLTWH(2.8, 9.2, 4.0, 4.0),
      Rect.fromLTWH(9.2, 9.2, 4.0, 4.0),
    ];
    for (final box in boxes) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(box.left * s, box.top * s, box.width * s, box.height * s),
          Radius.circular(0.8 * s),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_OverviewGridIconPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.strokeWidth != strokeWidth;
}

/// 手機頂欄的標籤頁數量按鈕：外層觸控熱區至少 42×42，中央為 21×21 圓角方框與等寬數字（對齊原型 `.phone .bar .num`）。
class MobileTabCountButton extends StatefulWidget {
  const MobileTabCountButton({super.key, this.count, this.open, this.onTap});

  final int? count;
  final bool? open;
  final VoidCallback? onTap;

  @override
  State<MobileTabCountButton> createState() => _MobileTabCountButtonState();
}

class _MobileTabCountButtonState extends State<MobileTabCountButton> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final scope = TabOverviewScope.maybeOf(context);
    final onTap = widget.onTap ?? scope?.toggle;
    if (onTap == null) return const SizedBox.shrink();
    final count = math.max(1, widget.count ?? scope?.tabCount ?? 1);
    final isOpen = widget.open ?? scope?.open ?? false;
    final c = TapTheme.colorsOf(context);
    final fg = isOpen ? c.brand : (_down ? c.fg : c.mutedFg);

    return TouchHitPad(
      minWidth: 42,
      minHeight: 42,
      child: FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusSm,
        onPress: (down) => setState(() => _down = down),
        child: Semantics(
          button: true,
          toggled: isOpen,
          label: '总览全部标签页，共 $count 个标签页',
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (_) => setState(() => _down = true),
            onTapCancel: () => setState(() => _down = false),
            onTapUp: (_) => setState(() => _down = false),
            onTap: onTap,
            child: Container(
              width: 34,
              height: 42,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: isOpen ? c.brandSoft : (_down ? c.muted : const Color(0x00000000)),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm),
              ),
              child: Container(
                width: 21,
                height: 21,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: fg, width: 1.5),
                ),
                child: Text(
                  count > 99 ? '99' : '$count',
                  style: TapText.sans(
                    11,
                    height: 11,
                    weight: FontWeight.w600,
                    color: fg,
                    letterSpacing: noSpacing,
                  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 手機頂欄向下拉開啟標籤頁總覽的手勢偵測器。
/// 採用被動指標追蹤（不搶占水平手勢競技場），確保與頂欄標題左右滑換會話（[SwipeTitle]）、按鈕點按及返回手勢零衝突。
class TopbarPullOpenDetector extends StatefulWidget {
  const TopbarPullOpenDetector({super.key, required this.enabled, required this.child});

  final bool enabled;
  final Widget child;

  @override
  State<TopbarPullOpenDetector> createState() => _TopbarPullOpenDetectorState();
}

class _TopbarPullOpenDetectorState extends State<TopbarPullOpenDetector> {
  int? _pointer;
  Offset _start = Offset.zero;
  Offset _last = Offset.zero;
  int _lastMs = 0;
  double _vy = 0;
  bool _pulling = false;
  bool _rejected = false;

  void _reset() {
    _pointer = null;
    _vy = 0;
    _rejected = false;
    if (_pulling) {
      setState(() => _pulling = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scope = widget.enabled ? TabOverviewScope.maybeOf(context) : null;
    if (scope == null || scope.open) return widget.child;

    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (event) {
        if (_pointer != null) return;
        _pointer = event.pointer;
        _start = event.position;
        _last = event.position;
        _lastMs = event.timeStamp.inMilliseconds;
        _vy = 0;
        _pulling = false;
        _rejected = false;
      },
      onPointerMove: (event) {
        if (event.pointer != _pointer || _rejected) return;
        final dx = event.position.dx - _start.dx;
        final dy = event.position.dy - _start.dy;
        final nowMs = event.timeStamp.inMilliseconds;
        final dt = math.max(1, nowMs - _lastMs);
        final instVy = ((event.position.dy - _last.dy) / dt) * 1000.0;
        _vy = _vy * 0.5 + instVy * 0.5;
        _last = event.position;
        _lastMs = nowMs;

        if (!_pulling) {
          // 水平位移先超過門檻時立即讓給頂欄左右滑換會話或抽屜手勢。
          if (dx.abs() > overviewPullDownSlop && dx.abs() >= dy.abs()) {
            _rejected = true;
            return;
          }
          if (dy < -overviewPullDownSlop) {
            _rejected = true;
            return;
          }
          if (!isTopbarPullDownIntent(dx: dx, dy: dy)) return;
          FocusManager.instance.primaryFocus?.unfocus();
          setState(() => _pulling = true);
        }
        scope.updatePull(math.max(0.0, dy - overviewPullDownSlop));
      },
      onPointerUp: (event) {
        if (event.pointer != _pointer) return;
        final wasPulling = _pulling;
        final dy = event.position.dy - _start.dy;
        final idleMs = event.timeStamp.inMilliseconds - _lastMs;
        final vy = idleMs > 220 ? 0.0 : _vy;
        _reset();
        if (wasPulling) {
          scope.endPull(dy, vy);
        }
      },
      onPointerCancel: (event) {
        if (event.pointer != _pointer) return;
        final wasPulling = _pulling;
        _reset();
        if (wasPulling) {
          scope.endPull(0, 0);
        }
      },
      child: AbsorbPointer(absorbing: _pulling, child: widget.child),
    );
  }
}

typedef _ClosedUndoSnapshot = ({
  String closedId,
  String title,
  List<String> previousOrder,
  TabPiles previousPiles,
  String? previousActiveId,
});

/// 包住工作區主畫面（電腦右側主區或手機主畫面）：關閉時直接呈現 [child]；打開時以 ~280ms 將目前頁面縮入自身卡片格位，
/// 其餘標籤卡片原地淡入（開啟「減少動態效果」時直接切換）。
class TabOverviewStage extends StatefulWidget {
  const TabOverviewStage({
    super.key,
    required this.open,
    required this.pullProgress,
    required this.mobile,
    required this.workspace,
    required this.prefs,
    required this.openIds,
    required this.activeId,
    required this.placeOf,
    required this.titleOf,
    required this.onSelect,
    required this.onCloseOverview,
    required this.onSetOrder,
    required this.onCloseTab,
    required this.onRestoreTabs,
    this.bar = 0,
    required this.child,
  });

  final bool open;

  /// 手機頂欄下拉過程中的即時展開比例（0..1）；未下拉時為 null。
  final double? pullProgress;
  final bool mobile;
  final Workspace workspace;
  final Prefs prefs;
  final List<String> openIds;
  final String? activeId;
  final String? Function(Session session) placeOf;
  final String Function(Session session) titleOf;
  final ValueChanged<String> onSelect;
  final VoidCallback onCloseOverview;
  final ValueChanged<List<String>> onSetOrder;
  final ValueChanged<String> onCloseTab;
  final void Function(List<String> ids, String? activeId) onRestoreTabs;

  /// 主畫面最上面標籤列的高；沒有標籤列時是 0。
  final double bar;
  final Widget child;

  @override
  State<TabOverviewStage> createState() => _TabOverviewStageState();
}

class _TabOverviewStageState extends State<TabOverviewStage> with SingleTickerProviderStateMixin {
  final _stageChildKey = GlobalKey(debugLabel: 'tab-overview-stage-child');
  late final AnimationController _controller;

  final _filterController = TextEditingController();
  final _filterFocus = FocusNode(debugLabel: 'tab-overview-filter');
  final _rootFocus = FocusNode(debugLabel: 'tab-overview-root');

  String _query = '';
  String? _selectedId;
  double _scrollCss = 0;

  // ── 電腦拖動與分組狀態 ──
  String? _draggingId;
  int? _dragPointer;
  Offset _dragStartGlobal = Offset.zero;
  Offset _dragLastGlobal = Offset.zero;
  int _dragLastEventMs = 0;
  int _dragLastClockMs = 0;
  double _dragVx = 0;
  double _dragVy = 0;
  Offset _dragDeltaCss = Offset.zero;
  TabOverviewCell? _dragOriginCell;
  List<String>? _dragOrder;
  String? _hoverPileTargetId;
  int _hoverPileSinceMs = 0;
  bool _dragMoved = false;

  // ── 手機左滑／列表捲動狀態 ──
  String? _phoneTouchId;
  int? _phonePointer;
  Offset _phoneStartGlobal = Offset.zero;
  Offset _phoneLastGlobal = Offset.zero;
  int _phoneLastEventMs = 0;
  int _phoneLastClockMs = 0;
  double _phoneVx = 0;
  double _phoneVy = 0;
  String _phoneMode = ''; // '' | 'swipe' | 'scroll'
  double _phoneSwipeDxCss = 0;
  double _phoneScrollStartCss = 0;
  // 拖動或滑動放開瞬間抑制瀏覽器在同一個語意按鈕矩形內合成的幽靈 click，避免左滑／拖動結束時誤打開會話。
  int _suppressCardOpenUntilMs = 0;

  // ── 撤銷提示與計時更新 ──
  _ClosedUndoSnapshot? _undo;
  Timer? _undoTimer;
  Timer? _clockTimer;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 280),
      value: widget.open ? 1.0 : 0.0,
    )..addListener(_onAnimationTick);
    _filterController.addListener(_onFilterChanged);
    if (widget.open) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _onOpened());
    }
  }

  @override
  void didUpdateWidget(covariant TabOverviewStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final reduced = MediaQuery.disableAnimationsOf(context);
    if (widget.pullProgress case final pull?) {
      if (_controller.isAnimating) _controller.stop();
      _controller.value = pull.clamp(0.0, 1.0);
    } else if (widget.open != oldWidget.open || oldWidget.pullProgress != null) {
      if (widget.open && !oldWidget.open) {
        _prepareOpen();
      }
      if (reduced) {
        _controller.value = widget.open ? 1.0 : 0.0;
        if (widget.open && !oldWidget.open) {
          WidgetsBinding.instance.addPostFrameCallback((_) => _onOpened());
        }
      } else if (widget.open) {
        _controller.animateTo(1.0, duration: const Duration(milliseconds: 280), curve: tapEase);
        if (!oldWidget.open) {
          WidgetsBinding.instance.addPostFrameCallback((_) => _onOpened());
        }
      } else {
        _filterFocus.unfocus();
        SessionDigests.instance.cancelPending();
        _controller.animateTo(0.0, duration: const Duration(milliseconds: 240), curve: tapEase);
      }
      if (!widget.open && reduced) {
        SessionDigests.instance.cancelPending();
      }
    }
    _syncClockTimer();
  }

  @override
  void dispose() {
    SessionDigests.instance.cancelPending();
    _undoTimer?.cancel();
    _clockTimer?.cancel();
    _controller.dispose();
    _filterController.dispose();
    _filterFocus.dispose();
    _rootFocus.dispose();
    super.dispose();
  }

  void _onAnimationTick() {
    if (mounted) setState(() {});
  }

  void _prepareOpen() {
    _scrollCss = 0;
    _selectedId = widget.activeId ?? widget.openIds.firstOrNull;
    if (_query.isNotEmpty) {
      _query = '';
      _filterController.clear();
    }
    _clearDragState();
  }

  void _onOpened() {
    if (!mounted || !widget.open) return;
    if (!widget.mobile) {
      _filterFocus.requestFocus();
    } else {
      _rootFocus.requestFocus();
    }
    _syncClockTimer();
  }

  void _clearDragState() {
    _draggingId = null;
    _dragPointer = null;
    _dragDeltaCss = Offset.zero;
    _dragOriginCell = null;
    _dragOrder = null;
    _hoverPileTargetId = null;
    _hoverPileSinceMs = 0;
    _dragMoved = false;
    _phoneTouchId = null;
    _phonePointer = null;
    _phoneMode = '';
    _phoneSwipeDxCss = 0;
  }

  void _onFilterChanged() {
    final next = _filterController.text;
    if (next == _query) return;
    setState(() {
      _query = next;
      final cards = _buildCards(clock.now().millisecondsSinceEpoch);
      final filtered = filterTabOverview(cards: cards, query: _query);
      _selectedId = filtered.selectedId ?? (widget.activeId ?? widget.openIds.firstOrNull);
    });
  }

  void _syncClockTimer() {
    final shouldRun =
        widget.open &&
        widget.openIds.any((id) {
          final s = widget.workspace.session(id);
          return s != null && s.running && s.cli?.state == 'busy';
        });
    if (shouldRun && _clockTimer == null) {
      _clockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted && widget.open) setState(() {});
      });
    } else if (!shouldRun && _clockTimer != null) {
      _clockTimer?.cancel();
      _clockTimer = null;
    }
  }

  List<Session> _resolvedOpenSessions(List<String> ids) => [for (final id in ids) ?widget.workspace.session(id)];

  List<TabCardDigest> _buildCards(int now, [List<String>? customIds]) {
    final digestStore = SessionDigests.instance;
    final resolvedApprovals = SessionHandles.approvals.resolvedIds;
    final workingApprovals = SessionHandles.approvals.workingResolvedIds;
    final sessions = _resolvedOpenSessions(customIds ?? widget.openIds);
    return [
      for (final session in sessions)
        buildTabCardDigest(
          session: session,
          title: widget.titleOf(session),
          place: widget.placeOf(session),
          transcript: switch (digestStore.digestOf(session)) {
            final d? => TranscriptDigest(lastUser: d.ask, lastReply: d.reply),
            null => null,
          },
          streamMounted: SessionHandles.hasDecide(session.id),
          mobile: widget.mobile,
          now: now,
          optimisticallyResolvedApprovalIds: resolvedApprovals,
          optimisticallyWorkingApprovalIds: workingApprovals,
        ),
    ];
  }

  /// 總覽開啟時只對目前視窗內看得到的未快取卡片排入單線尾段讀取；捲動後自動替換為新可視範圍。
  void _scheduleVisibleDigests(TabOverviewLayout layout, double viewportHeightCss) {
    if (!widget.open) return;
    final top = _scrollCss - 20;
    final bottom = _scrollCss + viewportHeightCss + 20;
    final visibleTargets = <({Session session, ServerSpace space})>[];
    for (final unit in layout.units) {
      // 疊放組由最上層往下排入，優先補齊露在正面的那張卡片。
      for (var i = unit.ids.length - 1; i >= 0; i--) {
        final id = unit.ids[i];
        final cell = layout.cells[id];
        if (cell == null || cell.y + cell.h < top || cell.y > bottom) continue;
        final session = widget.workspace.session(id);
        final space = widget.workspace.spaceOf(id);
        if (session != null && space != null && !SessionDigests.instance.isFresh(session)) {
          visibleTargets.add((session: session, space: space));
        }
      }
    }
    if (visibleTargets.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.open) {
          SessionDigests.instance.prefetchVisible(visibleTargets);
        }
      });
    }
  }

  void _openCardSession(String sessionId, {bool openTerminal = false, bool fromKeyboard = false}) {
    if (!fromKeyboard &&
        (_draggingId != null ||
            _dragMoved ||
            _phoneMode.isNotEmpty ||
            clock.now().millisecondsSinceEpoch < _suppressCardOpenUntilMs)) {
      return;
    }
    if (openTerminal) {
      SessionRequests.instance.requestPanel(sessionId, PanelRequest.terminal);
    }
    widget.onSelect(sessionId);
    widget.onCloseOverview();
  }

  void _requestCloseTab(String sessionId) {
    final currentIds = [for (final s in _resolvedOpenSessions(widget.openIds)) s.id];
    if (currentIds.length < 2) {
      showToast(context, '至少保留一个标签页', close: '关闭提示');
      return;
    }
    final session = widget.workspace.session(sessionId);
    final title = session == null ? '会话' : widget.titleOf(session);
    final prevOrder = List<String>.unmodifiable(currentIds);
    final prevPiles = Map<String, String>.unmodifiable(widget.prefs.tabPiles);
    final prevActive = widget.activeId;

    final nextIds = [
      for (final id in currentIds)
        if (id != sessionId) id,
    ];
    widget.prefs.tabPiles = sanitizeTabPiles(prevPiles, nextIds);
    widget.onCloseTab(sessionId);

    _undoTimer?.cancel();
    setState(() {
      if (_selectedId == sessionId) {
        final oldIdx = currentIds.indexOf(sessionId);
        _selectedId = nextIds[math.min(math.max(0, oldIdx), nextIds.length - 1)];
      }
      _undo = (
        closedId: sessionId,
        title: title,
        previousOrder: prevOrder,
        previousPiles: prevPiles,
        previousActiveId: prevActive,
      );
    });
    _undoTimer = Timer(const Duration(milliseconds: 4500), () {
      if (mounted) setState(() => _undo = null);
    });
  }

  void _performUndoClose() {
    final snapshot = _undo;
    if (snapshot == null) return;
    _undoTimer?.cancel();
    setState(() {
      _undo = null;
      _selectedId = snapshot.closedId;
    });
    widget.prefs.tabPiles = sanitizeTabPiles(snapshot.previousPiles, snapshot.previousOrder);
    widget.onRestoreTabs(snapshot.previousOrder, snapshot.previousActiveId);
  }

  /// 在卡片上直接送出批准、拒絕或單選回答：優先走已掛載會話畫面的同一個送出通道，未掛載時以相同規則與防重送鎖送出。
  Future<void> _submitCardDecision({
    required Session session,
    required String approvalId,
    required Decision decision,
    Map<String, Object>? answers,
    int? option,
    bool screen = false,
  }) async {
    final gate = SessionHandles.approvals;
    if (gate.isBusy(approvalId) || gate.isResolved(approvalId)) return;

    try {
      if (SessionHandles.hasDecide(session.id)) {
        await SessionHandles.decide(session.id, approvalId, decision, answers: answers, option: option);
        return;
      }

      final action = option != null ? 'option:$option' : decision.name;
      if (!gate.tryAcquire(approvalId, action)) return;

      final space = widget.workspace.spaceOf(session.id);
      if (space == null) {
        gate.release(approvalId);
        return;
      }
      final cli = cliOf(session.agent);
      final plan = approvalPlan(
        drive: session.approval?.drive ?? false,
        cli: cli,
        decision: decision,
        message: null,
        answered: answers != null,
        screen: screen,
      );
      if (plan.route != ApprovalRoute.handOver || screen) {
        gate.release(approvalId);
        _openCardSession(session.id, openTerminal: plan.route == ApprovalRoute.terminal);
        return;
      }

      var keepBusy = false;
      try {
        await space.api.post<Object?>(
          '/sessions/${Uri.encodeComponent(session.id)}/approvals/${Uri.encodeComponent(approvalId)}',
          approvalBody(decision: decision, answers: answers, option: option, screen: false),
        );
      } on ApiError catch (error) {
        final failure = approvalFailure(error);
        switch (failure.kind) {
          case ApprovalFailureKind.handled:
            gate.markResolved(approvalId, working: false);
            unawaited(space.refresh().catchError((_) {}));
            return;
          case ApprovalFailureKind.inProgress:
            keepBusy = true;
            gate.holdInProgress(approvalId);
            return;
          case ApprovalFailureKind.terminal:
            if (mounted) {
              showToast(
                context,
                failure.message,
                action: (label: '打开处理', run: () => _openCardSession(session.id, openTerminal: true)),
                close: '关闭提示',
              );
            }
          case _:
            if (mounted) showToast(context, failure.message, close: '关闭提示');
        }
        if (!keepBusy) gate.release(approvalId);
        unawaited(space.refresh().catchError((_) {}));
        return;
      } catch (error) {
        gate.release(approvalId);
        if (mounted) showToast(context, '提交失败：$error', close: '关闭提示');
        return;
      }

      gate.markResolved(approvalId, working: decision != Decision.deny);
      unawaited(space.refresh().catchError((_) {}));
    } finally {
      if (mounted) setState(() {});
    }
  }

  void _ensureSelectedVisible(TabOverviewLayout layout, double viewportHeightCss) {
    final id = _selectedId;
    if (id == null) return;
    final cell = layout.cells[id];
    if (cell == null) return;
    final topBound = widget.mobile ? overviewPhoneTopY : overviewTopY;
    if (cell.y - _scrollCss < topBound) {
      _scrollCss = math.max(0.0, cell.y - topBound);
    } else if (cell.y + cell.h - _scrollCss > viewportHeightCss - 24) {
      _scrollCss = math.min(layout.maxScroll, cell.y + cell.h - viewportHeightCss + 24);
    }
  }

  KeyEventResult _handleKeyEvent(
    FocusNode node,
    KeyEvent event, {
    required TabOverviewLayout layout,
    required List<TabCardDigest> cards,
    required Set<String> matchedIds,
    required double viewportHeightCss,
  }) {
    if (!widget.open || event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      if (event is KeyRepeatEvent) return KeyEventResult.handled;
      widget.onCloseOverview();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
      if (event is KeyRepeatEvent) return KeyEventResult.handled;
      // 若焦點正在卡片內的明確按鈕上（例如讀屏／Tab 移到「允许」按鈕），交由該按鈕自身處理。
      final primary = FocusManager.instance.primaryFocus;
      if (primary != null && primary != _filterFocus && primary != _rootFocus) {
        return KeyEventResult.ignored;
      }
      final target =
          _selectedId ??
          filterTabOverview(cards: cards, query: _query).selectedId ??
          widget.activeId ??
          cards.firstOrNull?.id;
      if (target != null) {
        _openCardSession(target, fromKeyboard: true);
      }
      return KeyEventResult.handled;
    }

    final delta = switch (key) {
      LogicalKeyboardKey.arrowRight => 1,
      LogicalKeyboardKey.arrowLeft => -1,
      LogicalKeyboardKey.arrowDown => layout.cols,
      LogicalKeyboardKey.arrowUp => -layout.cols,
      _ => 0,
    };
    if (delta != 0) {
      // 篩選框有輸入文字且處於聚焦狀態時，左右方向鍵保留給輸入框移動游標，上下鍵仍可切換卡片。
      if (_filterFocus.hasFocus && _query.isNotEmpty && delta.abs() == 1) {
        return KeyEventResult.ignored;
      }
      final visualOrder = [for (final unit in layout.units) ...unit.ids];
      final next = moveOverviewSelection(
        order: visualOrder,
        currentId: _selectedId,
        activeSessionId: widget.activeId,
        delta: delta,
        matchedIds: _query.trim().isEmpty ? null : matchedIds,
      );
      if (next != null) {
        setState(() {
          _selectedId = next;
          _ensureSelectedVisible(layout, viewportHeightCss);
        });
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  // ── 電腦拖動處理 ──

  void _onDesktopCardPointerDown(PointerDownEvent event, String id, TabOverviewCell cell) {
    if (event.buttons != 0 && (event.buttons & 1) == 0) return;
    if (_draggingId != null) return;
    _draggingId = id;
    _dragPointer = event.pointer;
    _dragStartGlobal = event.position;
    _dragLastGlobal = event.position;
    _dragLastEventMs = event.timeStamp.inMilliseconds;
    _dragLastClockMs = clock.now().millisecondsSinceEpoch;
    _dragVx = 0;
    _dragVy = 0;
    _dragDeltaCss = Offset.zero;
    _dragOriginCell = cell;
    _dragOrder = [for (final s in _resolvedOpenSessions(widget.openIds)) s.id];
    _hoverPileTargetId = null;
    _hoverPileSinceMs = 0;
    _dragMoved = false;
  }

  void _onDesktopCardPointerMove(
    PointerMoveEvent event, {
    required double px,
    required RenderBox stageBox,
    required Set<String> waitingIds,
    required Set<String> tallPhoneIds,
    required double widthCss,
    required double heightCss,
  }) {
    if (event.pointer != _dragPointer || _draggingId == null) return;
    final scale = UiScale.scaleOf(context);
    final rawDelta = (event.position - _dragStartGlobal) / (px * scale);
    final rawEventMs = event.timeStamp.inMilliseconds;
    final nowClockMs = clock.now().millisecondsSinceEpoch;
    final rawDt = rawEventMs - _dragLastEventMs;
    final dt = math.max(1, rawDt > 0 ? rawDt : nowClockMs - _dragLastClockMs);
    final stepDelta = (event.position - _dragLastGlobal) / (px * scale);
    _dragVx = _dragVx * 0.5 + (stepDelta.dx / dt) * 1000.0 * 0.5;
    _dragVy = _dragVy * 0.5 + (stepDelta.dy / dt) * 1000.0 * 0.5;
    _dragLastGlobal = event.position;
    _dragLastEventMs = rawEventMs;
    _dragLastClockMs = nowClockMs;

    if (!_dragMoved) {
      if (rawDelta.distance < overviewDragSlop) return;
      _dragMoved = true;
    }

    final local = stageBox.globalToLocal(event.position);
    final pointerX = local.dx / px;
    final pointerY = local.dy / px + _scrollCss;

    final currentOrder = _dragOrder ?? widget.openIds;
    final draggingId = _draggingId!;
    final layout = computeTabOverviewLayout(
      ids: currentOrder,
      piles: widget.prefs.tabPiles,
      waitingIds: waitingIds,
      tallPhoneIds: tallPhoneIds,
      width: widthCss,
      viewportHeight: heightCss,
      mobile: false,
    );

    final hit = hitTestPileTarget(draggedId: draggingId, pointerX: pointerX, pointerY: pointerY, layout: layout);

    var nextOrder = currentOrder;
    var nextHover = _hoverPileTargetId;
    var nextSince = _hoverPileSinceMs;
    if (hit != nextHover) {
      nextHover = hit;
      nextSince = hit == null ? 0 : nowClockMs;
    }
    if (hit == null) {
      nextOrder = computeDragReorder(
        openIds: currentOrder,
        draggedId: draggingId,
        pointerX: pointerX,
        pointerY: pointerY,
        cells: layout.cells,
      );
    }

    setState(() {
      _dragDeltaCss = rawDelta;
      _hoverPileTargetId = nextHover;
      _hoverPileSinceMs = nextSince;
      _dragOrder = nextOrder;
    });
  }

  void _onDesktopCardPointerUp(PointerEvent event, {required double px}) {
    if (event.pointer != _dragPointer || _draggingId == null) return;
    final id = _draggingId!;
    final moved = _dragMoved;
    final deltaCss = _dragDeltaCss;
    final rawEventMs = event.timeStamp.inMilliseconds;
    final nowClockMs = clock.now().millisecondsSinceEpoch;
    final rawIdle = rawEventMs - _dragLastEventMs;
    final idleMs = rawIdle > 0 ? rawIdle : nowClockMs - _dragLastClockMs;
    final vy = idleMs > 220 ? 0.0 : _dragVy;
    final hoverTarget = _hoverPileTargetId;
    final heldMs = hoverTarget == null ? 0 : nowClockMs - _hoverPileSinceMs;
    final dragOrder = _dragOrder ?? widget.openIds;

    setState(_clearDragState);

    if (!moved) return;
    _suppressCardOpenUntilMs = nowClockMs + 220;

    if (shouldTossCloseDesktop(dy: deltaCss.dy, vyPxPerSec: vy)) {
      _requestCloseTab(id);
      return;
    }

    final currentOpen = [for (final s in _resolvedOpenSessions(widget.openIds)) s.id];
    if (hoverTarget != null && heldMs >= overviewPileHoldMs) {
      final merged = mergeTabIntoPile(
        openIds: currentOpen,
        piles: widget.prefs.tabPiles,
        draggedId: id,
        targetId: hoverTarget,
        newPileId: 'p${clock.now().millisecondsSinceEpoch}',
      );
      widget.prefs.tabPiles = merged.piles;
      widget.onSetOrder(merged.ids);
      setState(() => _selectedId = null);
    } else {
      final reordered = reorderTabInOverview(
        openIds: currentOpen,
        draggedOrder: dragOrder,
        piles: widget.prefs.tabPiles,
        draggedId: id,
      );
      widget.prefs.tabPiles = reordered.piles;
      widget.onSetOrder(reordered.ids);
      setState(() => _selectedId = null);
    }
  }

  // ── 手機左滑與捲動處理 ──

  void _onPhoneCardPointerDown(PointerDownEvent event, String id) {
    if (_phonePointer != null) return;
    _phoneTouchId = id;
    _phonePointer = event.pointer;
    _phoneStartGlobal = event.position;
    _phoneLastGlobal = event.position;
    _phoneLastEventMs = event.timeStamp.inMilliseconds;
    _phoneLastClockMs = clock.now().millisecondsSinceEpoch;
    _phoneVx = 0;
    _phoneVy = 0;
    _phoneMode = '';
    _phoneSwipeDxCss = 0;
    _phoneScrollStartCss = _scrollCss;
  }

  void _onPhoneCardPointerMove(PointerMoveEvent event, {required double maxScrollCss}) {
    if (event.pointer != _phonePointer || _phoneTouchId == null) return;
    final scale = UiScale.scaleOf(context);
    final raw = (event.position - _phoneStartGlobal) / scale;
    final rawEventMs = event.timeStamp.inMilliseconds;
    final nowClockMs = clock.now().millisecondsSinceEpoch;
    final rawDt = rawEventMs - _phoneLastEventMs;
    final dt = math.max(1, rawDt > 0 ? rawDt : nowClockMs - _phoneLastClockMs);
    final step = (event.position - _phoneLastGlobal) / scale;
    _phoneVx = _phoneVx * 0.5 + (step.dx / dt) * 1000.0 * 0.5;
    _phoneVy = _phoneVy * 0.5 + (step.dy / dt) * 1000.0 * 0.5;
    _phoneLastGlobal = event.position;
    _phoneLastEventMs = rawEventMs;
    _phoneLastClockMs = nowClockMs;

    if (_phoneMode.isEmpty) {
      if (raw.distance < overviewDragSlop) return;
      _phoneMode = raw.dx.abs() > raw.dy.abs() ? 'swipe' : 'scroll';
    }
    setState(() {
      if (_phoneMode == 'swipe') {
        _phoneSwipeDxCss = raw.dx < 0 ? raw.dx : raw.dx * 0.2;
      } else if (_phoneMode == 'scroll') {
        _scrollCss = (_phoneScrollStartCss - raw.dy).clamp(0.0, maxScrollCss);
      }
    });
  }

  void _onPhoneCardPointerUp(PointerEvent event, {required double cardWidthCss}) {
    if (event.pointer != _phonePointer || _phoneTouchId == null) return;
    final id = _phoneTouchId!;
    final mode = _phoneMode;
    final dx = _phoneSwipeDxCss;
    final rawEventMs = event.timeStamp.inMilliseconds;
    final nowClockMs = clock.now().millisecondsSinceEpoch;
    final rawIdle = rawEventMs - _phoneLastEventMs;
    final idleMs = rawIdle > 0 ? rawIdle : nowClockMs - _phoneLastClockMs;
    final vx = idleMs > 220 ? 0.0 : _phoneVx;
    setState(_clearDragState);
    if (mode.isNotEmpty) {
      _suppressCardOpenUntilMs = nowClockMs + 220;
    }

    if (mode == 'swipe' && shouldSwipeCloseMobile(dx: dx, vxPxPerSec: vx, cardWidth: cardWidthCss)) {
      _requestCloseTab(id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = _controller.value;
    // 總覽完全收起且未下拉時，直接回傳原主畫面，零額外圖層與零計時開銷。
    if (p <= 0.0001 && !widget.open && widget.pullProgress == null) {
      return KeyedSubtree(key: _stageChildKey, child: widget.child);
    }

    final c = TapTheme.colorsOf(context);
    final tone = NotchScope.of(context);
    final dark = TapTheme.of(context).dark;
    final reduced = MediaQuery.disableAnimationsOf(context);
    final px = _overviewPx(context, mobile: widget.mobile);
    final topSafeCss = widget.mobile ? MediaQuery.paddingOf(context).top / px : 0.0;
    final bottomSafeCss = widget.mobile ? MediaQuery.paddingOf(context).bottom / px : 0.0;

    return RouteBackScope(
      active: widget.open,
      onPop: widget.onCloseOverview,
      child: ListenableBuilder(
        listenable: Listenable.merge([SessionDigests.instance, SessionHandles.approvals, widget.prefs]),
        builder: (context, _) => LayoutBuilder(
          builder: (context, constraints) {
            final widthCss = constraints.maxWidth / px;
            final heightCss = constraints.maxHeight / px;
            final now = clock.now().millisecondsSinceEpoch;
            final effectiveIds = _dragOrder ?? [for (final s in _resolvedOpenSessions(widget.openIds)) s.id];
            final cards = _buildCards(now, effectiveIds);
            final cardById = {for (final card in cards) card.id: card};
            final waitingIds = {
              for (final card in cards)
                if (card.isWaiting) card.id,
            };
            final tallPhoneIds = {
              for (final card in cards)
                if (card.isTallOnPhone) card.id,
            };

            final layout = computeTabOverviewLayout(
              ids: [for (final card in cards) card.id],
              piles: widget.prefs.tabPiles,
              waitingIds: waitingIds,
              tallPhoneIds: tallPhoneIds,
              width: widthCss,
              viewportHeight: heightCss,
              mobile: widget.mobile,
              topInset: topSafeCss,
            );
            if (_scrollCss > layout.maxScroll) {
              _scrollCss = layout.maxScroll;
            }
            _scheduleVisibleDigests(layout, heightCss);

            final filtered = filterTabOverview(cards: cards, query: _query);
            final matchedIds = filtered.matchedIds;
            final effectiveSelected = _selectedId != null && cardById.containsKey(_selectedId)
                ? _selectedId
                : (filtered.selectedId ?? widget.activeId ?? cards.firstOrNull?.id);

            final activeId = widget.activeId;
            final activeCell = activeId == null ? null : layout.cells[activeId];

            // 主頁縮放過渡：目前正在看的會話從全幅平滑縮入自身卡片位置，並淡出交棒給卡片摘要。
            // 用外框時（ui/notch_frame.dart）主畫面自己沒有底，縮放的這一段補上，不會透出底下的總覽。
            final page = KeyedSubtree(key: _stageChildKey, child: widget.child);
            final stageChild = tone == null
                ? page
                : Stack(
                    fit: StackFit.expand,
                    children: [
                      ColoredBox(color: tone.chrome),
                      Positioned.fill(
                        top: widget.bar,
                        child: ColoredBox(color: tone.page),
                      ),
                      page,
                    ],
                  );
            Widget morphedStage;
            if (p >= 0.995) {
              morphedStage = Offstage(
                offstage: true,
                child: ExcludeFocus(excluding: true, child: TickerMode(enabled: false, child: stageChild)),
              );
            } else if (activeCell == null) {
              morphedStage = IgnorePointer(
                ignoring: widget.open,
                child: Opacity(opacity: (1.0 - p).clamp(0.0, 1.0), child: stageChild),
              );
            } else {
              final targetX = activeCell.x * px;
              final targetY = (activeCell.y - _scrollCss) * px;
              final targetW = activeCell.w * px;
              final targetH = activeCell.h * px;
              final curX = targetX * p;
              final curY = targetY * p;
              final curW = constraints.maxWidth + (targetW - constraints.maxWidth) * p;
              final curH = constraints.maxHeight + (targetH - constraints.maxHeight) * p;
              final scale = constraints.maxWidth > 0 ? curW / constraints.maxWidth : 1.0;
              final stageOpacity = (1.0 - _smoothStep(0.15, 0.58, p)).clamp(0.0, 1.0);
              morphedStage = Positioned(
                left: curX,
                top: curY,
                width: curW,
                height: curH,
                child: IgnorePointer(
                  ignoring: true,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10 * px * (p * 5).clamp(0.0, 1.0)),
                    child: Opacity(
                      opacity: stageOpacity,
                      child: OverflowBox(
                        alignment: Alignment.topLeft,
                        minWidth: constraints.maxWidth,
                        maxWidth: constraints.maxWidth,
                        minHeight: constraints.maxHeight,
                        maxHeight: constraints.maxHeight,
                        child: Transform.scale(scale: scale, alignment: Alignment.topLeft, child: stageChild),
                      ),
                    ),
                  ),
                ),
              );
            }

            final chromeOpacity = _smoothStep(0.32, 0.9, p);
            final backdropOpacity = _smoothStep(0.0, 0.55, p);

            // 繪製順序：底層到頂層；正在拖動的卡片永遠在最頂層。
            final orderedIds = [
              for (final id in layout.drawOrder)
                if (id != _draggingId) id,
              if (_draggingId != null && layout.cells.containsKey(_draggingId)) _draggingId!,
            ];

            return Focus(
              focusNode: _rootFocus,
              onKeyEvent: (node, event) => _handleKeyEvent(
                node,
                event,
                layout: layout,
                cards: cards,
                matchedIds: matchedIds,
                viewportHeightCss: heightCss,
              ),
              child: Builder(
                builder: (stageContext) => Listener(
                  onPointerSignal: (signal) {
                    if (signal is PointerScrollEvent && layout.maxScroll > 0) {
                      setState(() {
                        _scrollCss = (_scrollCss + signal.scrollDelta.dy / px).clamp(0.0, layout.maxScroll);
                      });
                    }
                  },
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      // 總覽底面：使用既有側欄底色變數，與浮起的卡片形成清晰層次，不加額外材質。
                      Positioned.fill(
                        child: IgnorePointer(
                          ignoring: !widget.open && widget.pullProgress == null,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: widget.open ? widget.onCloseOverview : null,
                            child: Opacity(
                              opacity: backdropOpacity,
                              child: ColoredBox(color: tone?.chrome ?? c.sidebarBg),
                            ),
                          ),
                        ),
                      ),
                      if (p < 0.995 && activeCell == null) morphedStage,

                      // 所有標籤卡片
                      for (final id in orderedIds)
                        if (cardById[id] case final card?)
                          if (layout.cells[id] case final cell?)
                            _buildPositionedCard(
                              stageContext: stageContext,
                              card: card,
                              cell: cell,
                              p: p,
                              px: px,
                              c: c,
                              dark: dark,
                              reduced: reduced,
                              isActiveCard: id == activeId,
                              isSelected: id == effectiveSelected && (!widget.mobile || _query.isNotEmpty),
                              isFaint: _query.trim().isNotEmpty && !matchedIds.contains(id),
                              isPileDropTarget: id == _hoverPileTargetId,
                              isDragging: id == _draggingId && _dragMoved,
                              layout: layout,
                              widthCss: widthCss,
                              heightCss: heightCss,
                              waitingIds: waitingIds,
                              tallPhoneIds: tallPhoneIds,
                            ),

                      if (p < 0.995 && activeCell != null) morphedStage,
                      if (p >= 0.995) morphedStage,

                      // 頂部標題與篩選列（#top）
                      Positioned(
                        left: 0,
                        right: 0,
                        top: 0,
                        height: (widget.mobile ? overviewPhoneHeaderHeight + topSafeCss : overviewHeaderHeight) * px,
                        child: IgnorePointer(
                          ignoring: chromeOpacity < 0.6,
                          child: Opacity(
                            opacity: chromeOpacity,
                            child: _OverviewHeader(
                              mobile: widget.mobile,
                              px: px,
                              topInsetCss: topSafeCss,
                              totalCount: cards.length,
                              waitingCount: waitingIds.length,
                              filterController: _filterController,
                              filterFocus: _filterFocus,
                              onClearFilter: () {
                                _filterController.clear();
                                _filterFocus.requestFocus();
                              },
                              onClose: widget.onCloseOverview,
                            ),
                          ),
                        ),
                      ),

                      // 電腦底部操作提示（#hint）
                      if (!widget.mobile && _undo == null)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 14 * px,
                          child: IgnorePointer(
                            child: Opacity(
                              opacity: chromeOpacity,
                              child: Center(
                                child: Text(
                                  '拖动可排序，拖到另一张上可分组，向上快速拖出可关闭',
                                  style: TapText.sans(12 * px, height: 14 * px, color: c.mutedFg),
                                ),
                              ),
                            ),
                          ),
                        ),

                      // 關閉標籤後的底部撤銷列（#toast）
                      if (_undo case final undo?)
                        Positioned(
                          left: 16 * px,
                          right: 16 * px,
                          bottom: (widget.mobile ? math.max(20.0, bottomSafeCss + 12.0) : 24.0) * px,
                          child: Center(
                            child: _OverviewUndoBar(
                              title: undo.title,
                              mobile: widget.mobile,
                              px: px,
                              onUndo: _performUndoClose,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildPositionedCard({
    required BuildContext stageContext,
    required TabCardDigest card,
    required TabOverviewCell cell,
    required double p,
    required double px,
    required TapColors c,
    required bool dark,
    required bool reduced,
    required bool isActiveCard,
    required bool isSelected,
    required bool isFaint,
    required bool isPileDropTarget,
    required bool isDragging,
    required TabOverviewLayout layout,
    required double widthCss,
    required double heightCss,
    required Set<String> waitingIds,
    required Set<String> tallPhoneIds,
  }) {
    final stageW = widthCss * px;
    final stageH = heightCss * px;

    double left;
    double top;
    double width;
    double height;
    double opacity;

    if (isDragging && _dragOriginCell != null) {
      left = (_dragOriginCell!.x + _dragDeltaCss.dx) * px;
      top = (_dragOriginCell!.y - _scrollCss + _dragDeltaCss.dy) * px;
      width = cell.w * px;
      height = cell.h * px;
      opacity = 1.0;
    } else if (widget.mobile && _phoneTouchId == card.id && _phoneMode == 'swipe') {
      left = (cell.x + _phoneSwipeDxCss) * px;
      top = (cell.y - _scrollCss) * px;
      width = cell.w * px;
      height = cell.h * px;
      opacity = (1.0 - (_phoneSwipeDxCss.abs() / (cell.w * 0.9)).clamp(0.0, 0.7)).clamp(0.3, 1.0);
    } else if (isActiveCard && p < 0.995) {
      left = cell.x * px * p;
      top = (cell.y - _scrollCss) * px * p;
      width = stageW + (cell.w * px - stageW) * p;
      height = stageH + (cell.h * px - stageH) * p;
      opacity = _smoothStep(0.28, 0.78, p);
    } else {
      left = cell.x * px;
      top = (cell.y - _scrollCss + (1.0 - p.clamp(0.0, 1.0)) * 18.0) * px;
      width = cell.w * px;
      height = cell.h * px;
      opacity = isActiveCard ? 1.0 : _smoothStep(0.35, 0.92, p);
    }

    final session = widget.workspace.session(card.id);
    final busyAction = session?.approval == null ? null : SessionHandles.approvals.busyAction(session!.approval!.id);

    final cardBody = Listener(
      onPointerDown: (event) {
        if (widget.mobile) {
          _onPhoneCardPointerDown(event, card.id);
        } else {
          _onDesktopCardPointerDown(event, card.id, cell);
        }
      },
      onPointerMove: (event) {
        if (widget.mobile) {
          _onPhoneCardPointerMove(event, maxScrollCss: layout.maxScroll);
        } else {
          final box = stageContext.findRenderObject();
          if (box is RenderBox) {
            _onDesktopCardPointerMove(
              event,
              px: px,
              stageBox: box,
              waitingIds: waitingIds,
              tallPhoneIds: tallPhoneIds,
              widthCss: widthCss,
              heightCss: heightCss,
            );
          }
        }
      },
      onPointerUp: (event) {
        if (widget.mobile) {
          _onPhoneCardPointerUp(event, cardWidthCss: cell.w);
        } else {
          _onDesktopCardPointerUp(event, px: px);
        }
      },
      onPointerCancel: (event) {
        if (widget.mobile) {
          _onPhoneCardPointerUp(event, cardWidthCss: cell.w);
        } else {
          _onDesktopCardPointerUp(event, px: px);
        }
      },
      child: Opacity(
        opacity: opacity.clamp(0.0, 1.0),
        child: Transform.scale(
          scale: isDragging && !reduced ? 1.02 : 1.0,
          child: _TabDigestCard(
            key: ValueKey('tab-card:${card.id}'),
            card: card,
            cell: cell,
            mobile: widget.mobile,
            px: px,
            c: c,
            dark: dark,
            reducedMotion: reduced,
            selected: isSelected,
            faint: isFaint,
            pileDropTarget: isPileDropTarget,
            dragging: isDragging,
            busyAction: busyAction,
            onOpen: () => _openCardSession(card.id),
            onClose: () => _requestCloseTab(card.id),
            onAllow: session == null || card.approval is! TabCardCommandApproval
                ? null
                : () {
                    final cmd = card.approval! as TabCardCommandApproval;
                    unawaited(
                      _submitCardDecision(
                        session: session,
                        approvalId: cmd.approvalId,
                        decision: Decision.allow,
                        option: cmd.allowOption,
                        screen: cmd.screen,
                      ),
                    );
                  },
            onDeny: session == null || card.approval is! TabCardCommandApproval
                ? null
                : () {
                    final cmd = card.approval! as TabCardCommandApproval;
                    unawaited(
                      _submitCardDecision(
                        session: session,
                        approvalId: cmd.approvalId,
                        decision: Decision.deny,
                        option: cmd.denyOption,
                        screen: cmd.screen,
                      ),
                    );
                  },
            onPickOption: session == null || card.approval is! TabCardQuestionApproval
                ? null
                : (choice) {
                    final q = card.approval! as TabCardQuestionApproval;
                    final questionKey = session.approval?.questions.firstOrNull?.question ?? q.question;
                    unawaited(
                      _submitCardDecision(
                        session: session,
                        approvalId: q.approvalId,
                        decision: Decision.answer,
                        answers: {questionKey: choice},
                      ),
                    );
                  },
            onOpenToHandle: card.approval is! TabCardOpenToHandle
                ? null
                : () {
                    final openView = card.approval! as TabCardOpenToHandle;
                    _openCardSession(card.id, openTerminal: openView.openTerminal);
                  },
          ),
        ),
      ),
    );

    final animateLayout =
        !reduced &&
        p >= 0.995 &&
        !isDragging &&
        !(widget.mobile && _phoneTouchId == card.id && (_phoneMode == 'swipe' || _phoneMode == 'scroll'));
    if (animateLayout) {
      return AnimatedPositioned(
        key: ValueKey('tab-pos:${card.id}'),
        duration: const Duration(milliseconds: 220),
        curve: tapEase,
        left: left,
        top: top,
        width: width,
        height: height,
        child: cardBody,
      );
    }
    return Positioned(
      key: ValueKey('tab-pos:${card.id}'),
      left: left,
      top: top,
      width: width,
      height: height,
      child: cardBody,
    );
  }
}

class _OverviewHeader extends StatelessWidget {
  const _OverviewHeader({
    required this.mobile,
    required this.px,
    required this.topInsetCss,
    required this.totalCount,
    required this.waitingCount,
    required this.filterController,
    required this.filterFocus,
    required this.onClearFilter,
    required this.onClose,
  });

  final bool mobile;
  final double px;
  final double topInsetCss;
  final int totalCount;
  final int waitingCount;
  final TextEditingController filterController;
  final FocusNode filterFocus;
  final VoidCallback onClearFilter;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final dark = TapTheme.of(context).dark;
    final waitTextColor = dark ? c.warning : Color.lerp(c.warning, c.fg, 0.38)!;

    return ColoredBox(
      color: NotchScope.of(context)?.chrome ?? c.sidebarBg,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          (mobile ? 16 : overviewPadX) * px,
          topInsetCss * px,
          (mobile ? 8 : overviewPadX) * px,
          0,
        ),
        child: Row(
          children: [
            Semantics(
              container: true,
              header: true,
              label: waitingCount > 0 ? '$totalCount 个标签页，$waitingCount 个待处理' : '$totalCount 个标签页',
              excludeSemantics: true,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Text(
                    '$totalCount 个标签页',
                    style: TapText.sans(
                      16 * px,
                      height: 20 * px,
                      weight: FontWeight.w600,
                      color: c.fg,
                    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                  ),
                  if (waitingCount > 0) ...[
                    SizedBox(width: 12 * px),
                    Text(
                      '$waitingCount 个待处理',
                      style: TapText.sans(
                        13 * px,
                        height: 18 * px,
                        weight: FontWeight.w500,
                        color: waitTextColor,
                      ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                  ],
                ],
              ),
            ),
            const Spacer(),
            if (!mobile)
              _OverviewFilterBox(controller: filterController, focusNode: filterFocus, px: px, onClear: onClearFilter)
            else
              _MobileCloseOverviewButton(onTap: onClose),
          ],
        ),
      ),
    );
  }
}

class _MobileCloseOverviewButton extends StatefulWidget {
  const _MobileCloseOverviewButton({required this.onTap});

  final VoidCallback onTap;

  @override
  State<_MobileCloseOverviewButton> createState() => _MobileCloseOverviewButtonState();
}

class _MobileCloseOverviewButtonState extends State<_MobileCloseOverviewButton> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return TouchHitPad(
      minWidth: 42,
      minHeight: 42,
      child: Semantics(
        button: true,
        label: '关闭标签页总览',
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _down = true),
          onTapCancel: () => setState(() => _down = false),
          onTapUp: (_) => setState(() => _down = false),
          onTap: widget.onTap,
          child: Container(
            width: 42,
            height: 42,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: _down ? c.muted : const Color(0x00000000),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm),
            ),
            child: TapIconView(TapIcon.x, size: 18, color: _down ? c.fg : c.mutedFg),
          ),
        ),
      ),
    );
  }
}

class _OverviewFilterBox extends StatelessWidget {
  const _OverviewFilterBox({
    required this.controller,
    required this.focusNode,
    required this.px,
    required this.onClear,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final double px;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return ListenableBuilder(
      listenable: Listenable.merge([focusNode, controller]),
      builder: (context, _) {
        final focused = focusNode.hasFocus;
        final hasText = controller.text.isNotEmpty;
        return Semantics(
          container: true,
          explicitChildNodes: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: focusNode.requestFocus,
            child: Container(
              width: 240 * px,
              height: 34 * px,
              padding: EdgeInsets.symmetric(horizontal: 10 * px),
              decoration: BoxDecoration(
                color: c.sessionBg,
                borderRadius: BorderRadius.circular(8 * px),
                border: Border.all(color: focused ? c.brand : c.borderStrong, width: px),
                boxShadow: [if (focused) BoxShadow(color: c.brandSoft, spreadRadius: 3 * px)],
              ),
              child: Row(
                children: [
                  TapIconView(TapIcon.search, size: 15 * px, color: c.mutedFg),
                  SizedBox(width: 8 * px),
                  Expanded(
                    child: Semantics(
                      textField: true,
                      label: '筛选标签页',
                      child: CupertinoTextField(
                        cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                        controller: controller,
                        focusNode: focusNode,
                        placeholder: '筛选标签页',
                        placeholderStyle: TapText.sans(
                          13 * px,
                          height: 18 * px,
                          color: c.mutedFg,
                          letterSpacing: noSpacing,
                        ),
                        style: TapText.sans(13 * px, height: 18 * px, color: c.fg, letterSpacing: noSpacing),
                        cursorColor: c.brand,
                        decoration: null,
                        padding: EdgeInsets.zero,
                        maxLines: 1,
                        autocorrect: false,
                      ),
                    ),
                  ),
                  if (hasText)
                    Semantics(
                      container: true,
                      button: true,
                      label: '清除筛选条件',
                      excludeSemantics: true,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: onClear,
                        child: Padding(
                          padding: EdgeInsets.all(4 * px),
                          child: TapIconView(TapIcon.x, size: 13 * px, color: c.mutedFg),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _TabDigestCard extends StatefulWidget {
  const _TabDigestCard({
    super.key,
    required this.card,
    required this.cell,
    required this.mobile,
    required this.px,
    required this.c,
    required this.dark,
    required this.reducedMotion,
    required this.selected,
    required this.faint,
    required this.pileDropTarget,
    required this.dragging,
    required this.busyAction,
    required this.onOpen,
    required this.onClose,
    required this.onAllow,
    required this.onDeny,
    required this.onPickOption,
    required this.onOpenToHandle,
  });

  final TabCardDigest card;
  final TabOverviewCell cell;
  final bool mobile;
  final double px;
  final TapColors c;
  final bool dark;
  final bool reducedMotion;
  final bool selected;
  final bool faint;
  final bool pileDropTarget;
  final bool dragging;
  final String? busyAction;
  final VoidCallback onOpen;
  final VoidCallback onClose;
  final VoidCallback? onAllow;
  final VoidCallback? onDeny;
  final ValueChanged<String>? onPickOption;
  final VoidCallback? onOpenToHandle;

  @override
  State<_TabDigestCard> createState() => _TabDigestCardState();
}

class _TabDigestCardState extends State<_TabDigestCard> {
  bool _hover = false;

  String _semanticsLabel() {
    final card = widget.card;
    final parts = <String>[
      card.title,
      switch (card.mark) {
        TabCardMark.waiting => '等待处理',
        TabCardMark.working => '工作中',
        TabCardMark.unread => '有新回复',
        TabCardMark.none => card.exited ? '已结束' : '',
      },
      if (card.place != null && card.place!.isNotEmpty) '项目 ${card.place}',
      if (widget.cell.pileSize >= 2) '分组第 ${widget.cell.stackIndex + 1} 张，共 ${widget.cell.pileSize} 张',
      card.footerLeft,
      card.footerRight,
    ];
    return parts.where((s) => s.isNotEmpty).join('，');
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.c;
    final px = widget.px;
    final card = widget.card;
    final highlighted = widget.pileDropTarget || widget.selected;
    final cardBg = widget.dark ? Color.lerp(c.sessionBg, c.muted, 0.35)! : c.sessionBg;
    final borderColor = highlighted ? c.brand : (_hover && !widget.mobile ? c.ring : c.borderStrong);
    final borderWidth = (highlighted ? 2.0 : 1.0) * px;

    // 組內底層被蓋住的卡片只露出頂端 40px 標題帶，隱藏下半部避免與上層內容視覺混疊。
    final coveredInPile = !widget.mobile && widget.cell.depth > 0 && !widget.dragging;

    return Semantics(
      container: true,
      button: true,
      selected: widget.selected,
      label: _semanticsLabel(),
      onTap: widget.onOpen,
      child: MouseRegion(
        cursor: widget.dragging ? SystemMouseCursors.grabbing : SystemMouseCursors.click,
        onEnter: widget.mobile ? null : (_) => setState(() => _hover = true),
        onExit: widget.mobile ? null : (_) => setState(() => _hover = false),
        child: GestureDetector(
          excludeFromSemantics: true,
          behavior: HitTestBehavior.opaque,
          onTap: widget.onOpen,
          child: Container(
            decoration: BoxDecoration(
              color: cardBg,
              borderRadius: BorderRadius.circular(10 * px),
              border: Border.all(color: borderColor, width: borderWidth),
            ),
            padding: widget.mobile
                ? EdgeInsets.fromLTRB(14 * px, 11 * px, 14 * px, 10 * px)
                : EdgeInsets.fromLTRB(16 * px, 14 * px, 16 * px, 12 * px),
            child: Opacity(
              opacity: widget.faint ? 0.22 : 1.0,
              child: LayoutBuilder(
                builder: (context, innerBox) => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildHeader(c, px, card),
                    if (!widget.mobile && card.place != null && card.place!.isNotEmpty)
                      Padding(
                        padding: EdgeInsets.only(top: 1 * px),
                        child: Text(
                          card.place!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(12 * px, height: 18 * px, color: c.mutedFg),
                        ),
                      ),
                    if (!coveredInPile) ..._buildBody(context, innerBox, c, px, card),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(TapColors c, double px, TabCardDigest card) {
    final showClose = !widget.mobile && (_hover || widget.selected);
    return SizedBox(
      height: (widget.mobile ? 20 : 22) * px,
      child: Row(
        children: [
          if (card.mark != TabCardMark.none) ...[
            _CardStatusMark(mark: card.mark, px: px, c: c, reducedMotion: widget.reducedMotion),
            SizedBox(width: 7 * px),
          ],
          Expanded(
            child: Text(
              card.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(
                13.5 * px,
                height: (widget.mobile ? 20 : 22) * px,
                weight: FontWeight.w600,
                color: card.exited ? c.mutedFg : c.fg,
              ),
            ),
          ),
          if (widget.mobile && card.place != null && card.place!.isNotEmpty) ...[
            SizedBox(width: 8 * px),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: 132 * px),
              child: Text(
                card.place!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(12 * px, height: 18 * px, color: c.mutedFg),
              ),
            ),
          ],
          if (!widget.mobile)
            ExcludeSemantics(
              excluding: !showClose,
              child: Opacity(
                opacity: showClose ? 1.0 : 0.0,
                child: IgnorePointer(
                  ignoring: !showClose,
                  child: _CardCloseButton(title: card.title, px: px, onTap: widget.onClose),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildOpenToHandleFooter(TapColors c, double px, {VoidCallback? onTap}) => Padding(
    padding: EdgeInsets.only(top: (widget.mobile ? 6 : 8) * px),
    child: Row(
      children: [
        if (widget.mobile)
          Expanded(
            child: _CardActionButton(
              label: '打开处理',
              primary: true,
              mobile: true,
              px: px,
              disabled: false,
              onTap: onTap ?? widget.onOpenToHandle ?? widget.onOpen,
            ),
          )
        else
          _CardActionButton(
            label: '打开处理',
            primary: true,
            mobile: false,
            px: px,
            disabled: false,
            onTap: onTap ?? widget.onOpenToHandle ?? widget.onOpen,
          ),
      ],
    ),
  );

  List<Widget> _buildBody(BuildContext context, BoxConstraints innerBox, TapColors c, double px, TabCardDigest card) {
    final submitting = widget.busyAction != null;
    final textDir = Directionality.of(context);
    final textScaler = MediaQuery.textScalerOf(context);

    if (card.approval case final approval?) {
      return switch (approval) {
        TabCardCommandApproval(:final command, :final reason) => () {
          final showReason = !widget.mobile && reason != null && reason.isNotEmpty && widget.cell.h >= 188;
          final cmdMaxLines = widget.mobile ? 2 : (widget.cell.h < 185 ? 1 : (widget.cell.h < 220 ? 2 : 3));
          final cmdStyle = TapText.mono(
            (widget.mobile ? 12.5 : 13) * px,
            height: (widget.mobile ? 18 : 19) * px,
            color: c.fg,
          );
          final cmdTextWidth = math.max(0.0, innerBox.maxWidth - 22 * px);
          final fitsCompletely = doesCardTextFit(
            text: command,
            style: cmdStyle,
            maxWidth: cmdTextWidth,
            maxLines: cmdMaxLines,
            textDirection: textDir,
            textScaler: textScaler,
          );
          return <Widget>[
            if (showReason) ...[
              SizedBox(height: 6 * px),
              Text(
                reason,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(12.5 * px, height: 18 * px, color: c.fg2),
              ),
            ],
            SizedBox(height: (widget.mobile ? 6 : 8) * px),
            Expanded(
              child: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: double.infinity,
                  child: Container(
                    padding: EdgeInsets.symmetric(horizontal: 10 * px, vertical: (widget.mobile ? 5 : 8) * px),
                    decoration: BoxDecoration(
                      color: c.muted,
                      borderRadius: BorderRadius.circular(8 * px),
                      border: Border.all(color: c.border, width: px),
                    ),
                    child: Text(command, maxLines: cmdMaxLines, overflow: TextOverflow.ellipsis, style: cmdStyle),
                  ),
                ),
              ),
            ),
            // 只有在目前卡片寬度與行數內能一字不漏完整顯示命令時，才提供「允许／拒绝」；有截斷時改為「打开处理」。
            if (fitsCompletely)
              Padding(
                padding: EdgeInsets.only(top: (widget.mobile ? 6 : 8) * px),
                child: Row(
                  children: [
                    if (widget.mobile)
                      Expanded(
                        child: _CardActionButton(
                          label: submitting && widget.busyAction == 'allow' ? '处理中…' : '允许',
                          primary: true,
                          mobile: true,
                          px: px,
                          disabled: submitting,
                          onTap: widget.onAllow,
                        ),
                      )
                    else
                      _CardActionButton(
                        label: submitting && widget.busyAction == 'allow' ? '处理中…' : '允许',
                        primary: true,
                        mobile: false,
                        px: px,
                        disabled: submitting,
                        onTap: widget.onAllow,
                      ),
                    SizedBox(width: 8 * px),
                    _CardActionButton(
                      label: submitting && widget.busyAction == 'deny' ? '处理中…' : '拒绝',
                      primary: false,
                      mobile: widget.mobile,
                      px: px,
                      disabled: submitting,
                      onTap: widget.onDeny,
                    ),
                  ],
                ),
              )
            else
              _buildOpenToHandleFooter(c, px, onTap: widget.onOpen),
          ];
        }(),
        TabCardQuestionApproval(:final question, :final options) => () {
          final qMaxLines = widget.mobile ? 1 : (widget.cell.h < 185 ? 1 : 2);
          final qStyle = TapText.sans(13 * px, height: 19 * px, color: c.fg2);
          final questionFits = doesCardTextFit(
            text: question,
            style: qStyle,
            maxWidth: innerBox.maxWidth,
            maxLines: qMaxLines,
            textDirection: textDir,
            textScaler: textScaler,
          );
          final optStyle = TapText.sans(
            (widget.mobile ? 13.5 : 13) * px,
            height: 19 * px,
            weight: FontWeight.w500,
            color: c.fg,
            letterSpacing: noSpacing,
          );
          final optTextWidth = widget.mobile
              ? (options.isEmpty ? 0.0 : (innerBox.maxWidth - (options.length - 1) * 6 * px) / options.length - 22 * px)
              : innerBox.maxWidth - 37 * px;
          final allOptionsFit =
              options.isNotEmpty &&
              options.every(
                (opt) => doesCardTextFit(
                  text: opt,
                  style: optStyle,
                  maxWidth: optTextWidth,
                  maxLines: 1,
                  textDirection: textDir,
                  textScaler: textScaler,
                ),
              );
          final headerAndPlaceH =
              (widget.mobile ? 20 : 22) * px +
              (!widget.mobile && card.place != null && card.place!.isNotEmpty ? 19 * px : 0.0);
          final verticalFits =
              widget.mobile ||
              (headerAndPlaceH + (6 + qMaxLines * 19 + 6 + options.length * 30) * px <= innerBox.maxHeight + 4 * px);

          if (!questionFits || !allOptionsFit || !verticalFits) {
            return <Widget>[
              SizedBox(height: 6 * px),
              Text(question, maxLines: widget.mobile ? 2 : 3, overflow: TextOverflow.ellipsis, style: qStyle),
              const Spacer(),
              _buildOpenToHandleFooter(c, px, onTap: widget.onOpen),
            ];
          }

          return <Widget>[
            SizedBox(height: 6 * px),
            Text(question, maxLines: qMaxLines, overflow: TextOverflow.ellipsis, style: qStyle),
            if (widget.mobile) ...[
              const Spacer(),
              Row(
                children: [
                  for (final (idx, opt) in options.indexed) ...[
                    if (idx > 0) SizedBox(width: 6 * px),
                    Expanded(
                      child: _CardOptionButton(
                        label: opt,
                        mobile: true,
                        px: px,
                        selected: submitting,
                        disabled: submitting,
                        onTap: widget.onPickOption == null ? null : () => widget.onPickOption!(opt),
                      ),
                    ),
                  ],
                ],
              ),
            ] else ...[
              SizedBox(height: 6 * px),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final opt in options)
                      _CardOptionButton(
                        label: opt,
                        mobile: false,
                        px: px,
                        selected: false,
                        disabled: submitting,
                        onTap: widget.onPickOption == null ? null : () => widget.onPickOption!(opt),
                      ),
                  ],
                ),
              ),
            ],
          ];
        }(),
        TabCardOpenToHandle(:final summary, :final command) => [
          SizedBox(height: 6 * px),
          Text(
            summary,
            maxLines: command != null ? 1 : 2,
            overflow: TextOverflow.ellipsis,
            style: TapText.sans(13 * px, height: 19 * px, color: c.fg2),
          ),
          if (command != null && command.isNotEmpty) ...[
            SizedBox(height: 6 * px),
            Expanded(
              child: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: double.infinity,
                  child: Container(
                    padding: EdgeInsets.symmetric(horizontal: 10 * px, vertical: (widget.mobile ? 5 : 6) * px),
                    decoration: BoxDecoration(
                      color: c.muted,
                      borderRadius: BorderRadius.circular(8 * px),
                      border: Border.all(color: c.border, width: px),
                    ),
                    child: Text(
                      command,
                      maxLines: widget.mobile ? 2 : 2,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.mono(12.5 * px, height: 18 * px, color: c.fg),
                    ),
                  ),
                ),
              ),
            ),
          ] else
            const Spacer(),
          _buildOpenToHandleFooter(c, px),
        ],
      };
    }

    final userMaxLines = widget.mobile || widget.cell.h < 190 ? 1 : 2;
    final replyLines = overviewReplyMaxLines(widget.cell.h, mobile: widget.mobile);

    return [
      if (card.lastUser != null && card.lastUser!.isNotEmpty) ...[
        SizedBox(height: (widget.mobile ? 5 : 10) * px),
        Text(
          card.lastUser!,
          maxLines: userMaxLines,
          overflow: TextOverflow.ellipsis,
          style: TapText.sans(13 * px, height: (widget.mobile ? 18 : 20) * px, weight: FontWeight.w500, color: c.fg),
        ),
      ],
      if (card.lastReply != null && card.lastReply!.isNotEmpty) ...[
        SizedBox(height: (widget.mobile ? 3 : 6) * px),
        Expanded(
          child: Align(
            alignment: Alignment.topLeft,
            child: Text(
              card.lastReply!,
              maxLines: replyLines,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(13 * px, height: (widget.mobile ? 18 : 21) * px, color: c.fg2),
            ),
          ),
        ),
      ] else
        const Spacer(),
      Padding(
        padding: EdgeInsets.only(top: (widget.mobile ? 4 : 8) * px),
        child: Row(
          children: [
            Expanded(
              child: Text(
                card.footerLeft,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(12 * px, height: 16 * px, color: c.mutedFg),
              ),
            ),
            SizedBox(width: 8 * px),
            Text(
              card.footerRight,
              style: TapText.sans(
                12 * px,
                height: 16 * px,
                color: c.mutedFg,
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ],
        ),
      ),
    ];
  }
}

class _CardStatusMark extends StatefulWidget {
  const _CardStatusMark({required this.mark, required this.px, required this.c, required this.reducedMotion});

  final TabCardMark mark;
  final double px;
  final TapColors c;
  final bool reducedMotion;

  @override
  State<_CardStatusMark> createState() => _CardStatusMarkState();
}

class _CardStatusMarkState extends State<_CardStatusMark> with SingleTickerProviderStateMixin {
  AnimationController? _spin;

  @override
  void initState() {
    super.initState();
    _syncSpin();
  }

  @override
  void didUpdateWidget(covariant _CardStatusMark oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncSpin();
  }

  void _syncSpin() {
    final shouldSpin = widget.mark == TabCardMark.working && !widget.reducedMotion;
    if (shouldSpin) {
      _spin ??= AnimationController(vsync: this, duration: const Duration(milliseconds: 1150))..repeat();
    } else {
      _spin?.dispose();
      _spin = null;
    }
  }

  @override
  void dispose() {
    _spin?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final px = widget.px;
    final c = widget.c;
    return switch (widget.mark) {
      TabCardMark.waiting => Container(
        width: 8 * px,
        height: 8 * px,
        decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
      ),
      TabCardMark.unread => Container(
        width: 6 * px,
        height: 6 * px,
        decoration: BoxDecoration(color: c.brand, shape: BoxShape.circle),
      ),
      TabCardMark.working => SizedBox.square(
        dimension: 12 * px,
        child: _spin == null
            ? CustomPaint(
                painter: _WorkArcPainter(trackColor: c.borderStrong, arcColor: c.fg, strokeWidth: 1.5 * px, angle: 0),
              )
            : AnimatedBuilder(
                animation: _spin!,
                builder: (context, _) => CustomPaint(
                  painter: _WorkArcPainter(
                    trackColor: c.borderStrong,
                    arcColor: c.fg,
                    strokeWidth: 1.5 * px,
                    angle: _spin!.value * math.pi * 2,
                  ),
                ),
              ),
      ),
      TabCardMark.none => const SizedBox.shrink(),
    };
  }
}

class _WorkArcPainter extends CustomPainter {
  const _WorkArcPainter({
    required this.trackColor,
    required this.arcColor,
    required this.strokeWidth,
    required this.angle,
  });

  final Color trackColor;
  final Color arcColor;
  final double strokeWidth;
  final double angle;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = (size.width - strokeWidth) / 2;
    final track = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    final arc = Paint()
      ..color = arcColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;
    canvas.drawCircle(center, radius, track);
    canvas.drawArc(Rect.fromCircle(center: center, radius: radius), angle - math.pi / 2, math.pi * 0.62, false, arc);
  }

  @override
  bool shouldRepaint(_WorkArcPainter oldDelegate) =>
      oldDelegate.angle != angle || oldDelegate.trackColor != trackColor || oldDelegate.arcColor != arcColor;
}

class _CardCloseButton extends StatefulWidget {
  const _CardCloseButton({required this.title, required this.px, required this.onTap});

  final String title;
  final double px;
  final VoidCallback onTap;

  @override
  State<_CardCloseButton> createState() => _CardCloseButtonState();
}

class _CardCloseButtonState extends State<_CardCloseButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = widget.px;
    return FocusTap(
      onTap: widget.onTap,
      radius: 5 * px,
      unit: px,
      child: Semantics(
        button: true,
        label: '关闭标签页「${widget.title}」',
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              width: 22 * px,
              height: 22 * px,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: _hover ? c.muted : const Color(0x00000000),
                borderRadius: BorderRadius.circular(5 * px),
              ),
              child: TapIconView(TapIcon.x, size: 12 * px, color: _hover ? c.fg : c.mutedFg),
            ),
          ),
        ),
      ),
    );
  }
}

class _CardActionButton extends StatefulWidget {
  const _CardActionButton({
    required this.label,
    required this.primary,
    required this.mobile,
    required this.px,
    required this.disabled,
    required this.onTap,
  });

  final String label;
  final bool primary;
  final bool mobile;
  final double px;
  final bool disabled;
  final VoidCallback? onTap;

  @override
  State<_CardActionButton> createState() => _CardActionButtonState();
}

class _CardActionButtonState extends State<_CardActionButton> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = widget.px;
    // 手機按鈕至少 42px 高；電腦維持原型緊湊的 30px。
    final height = (widget.mobile ? 42.0 : 30.0) * px;
    final radius = (widget.mobile ? 8.0 : 7.0) * px;
    final enabled = !widget.disabled && widget.onTap != null;

    final bg = widget.primary
        ? (enabled
              ? (_down || _hover ? Color.lerp(c.brandFill, c.fg, 0.08)! : c.brandFill)
              : c.brandFill.withValues(alpha: 0.55))
        : (_down || _hover ? c.muted : c.sessionBg);
    final fg = widget.primary ? c.brandFg : (enabled ? c.fg : c.mutedFg);

    return FocusTap(
      onTap: enabled ? widget.onTap : null,
      radius: radius,
      unit: px,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        button: true,
        enabled: enabled,
        label: widget.label,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
          onEnter: widget.mobile ? null : (_) => setState(() => _hover = true),
          onExit: widget.mobile ? null : (_) => setState(() => _hover = false),
          // 提交中連點第二次時仍由按鈕本身吸收點擊，避免穿透到底層卡片誤觸打開會話。
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: enabled ? (_) => setState(() => _down = true) : null,
            onTapCancel: enabled ? () => setState(() => _down = false) : null,
            onTapUp: enabled ? (_) => setState(() => _down = false) : null,
            onTap: enabled ? widget.onTap : () {},
            child: Container(
              height: height,
              padding: EdgeInsets.symmetric(horizontal: (widget.mobile ? 16 : 12) * px),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(radius),
                border: widget.primary ? null : Border.all(color: c.borderStrong, width: px),
              ),
              child: Text(
                widget.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(
                  (widget.mobile ? 14 : 12.5) * px,
                  height: (widget.mobile ? 18 : 16) * px,
                  weight: FontWeight.w500,
                  color: fg,
                  letterSpacing: noSpacing,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CardOptionButton extends StatefulWidget {
  const _CardOptionButton({
    required this.label,
    required this.mobile,
    required this.px,
    required this.selected,
    required this.disabled,
    required this.onTap,
  });

  final String label;
  final bool mobile;
  final double px;
  final bool selected;
  final bool disabled;
  final VoidCallback? onTap;

  @override
  State<_CardOptionButton> createState() => _CardOptionButtonState();
}

class _CardOptionButtonState extends State<_CardOptionButton> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = widget.px;
    final enabled = !widget.disabled && widget.onTap != null;
    final lit = _hover || _down;

    return FocusTap(
      onTap: enabled ? widget.onTap : null,
      radius: 6 * px,
      unit: px,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        button: true,
        enabled: enabled,
        label: widget.label,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
          onEnter: widget.mobile ? null : (_) => setState(() => _hover = true),
          onExit: widget.mobile ? null : (_) => setState(() => _hover = false),
          // 提交中連點第二次時仍由按鈕本身吸收點擊，避免穿透到底層卡片誤觸打開會話。
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: enabled ? (_) => setState(() => _down = true) : null,
            onTapCancel: enabled ? () => setState(() => _down = false) : null,
            onTapUp: enabled ? (_) => setState(() => _down = false) : null,
            onTap: enabled ? widget.onTap : () {},
            child: Container(
              height: widget.mobile ? 42 * px : null,
              constraints: BoxConstraints(minHeight: (widget.mobile ? 42 : 30) * px),
              padding: EdgeInsets.symmetric(
                horizontal: (widget.mobile ? 10 : 8) * px,
                vertical: (widget.mobile ? 0 : 5) * px,
              ),
              decoration: BoxDecoration(
                color: lit ? c.muted : (widget.mobile ? c.muted.withValues(alpha: 0.55) : const Color(0x00000000)),
                borderRadius: BorderRadius.circular(6 * px),
                border: widget.mobile ? Border.all(color: c.borderStrong, width: px) : null,
              ),
              child: Row(
                mainAxisAlignment: widget.mobile ? MainAxisAlignment.center : MainAxisAlignment.start,
                children: [
                  if (!widget.mobile) ...[
                    Container(
                      width: 12 * px,
                      height: 12 * px,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: _down ? c.brand : c.ring, width: (_down ? 3.5 : 1.5) * px),
                      ),
                    ),
                    SizedBox(width: 9 * px),
                  ],
                  Flexible(
                    child: Text(
                      widget.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(
                        (widget.mobile ? 13.5 : 13) * px,
                        height: 19 * px,
                        weight: FontWeight.w500,
                        color: enabled ? c.fg : c.mutedFg,
                        letterSpacing: noSpacing,
                      ),
                    ),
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

class _OverviewUndoBar extends StatelessWidget {
  const _OverviewUndoBar({required this.title, required this.mobile, required this.px, required this.onUndo});

  final String title;
  final bool mobile;
  final double px;
  final VoidCallback onUndo;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Container(
      constraints: BoxConstraints(minHeight: (mobile ? 44 : 40) * px, maxWidth: 460 * px),
      padding: EdgeInsets.symmetric(horizontal: 14 * px),
      decoration: BoxDecoration(
        color: c.sessionBg,
        borderRadius: BorderRadius.circular(9 * px),
        border: Border.all(color: c.borderStrong, width: px),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Semantics(
              container: true,
              liveRegion: true,
              child: Text(
                '已关闭标签页「$title」，会话继续运行',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(13 * px, height: 20 * px, color: c.fg),
              ),
            ),
          ),
          SizedBox(width: 14 * px),
          TouchHitPad(
            minWidth: 44,
            minHeight: mobile ? 42 : 34,
            child: FocusTap(
              onTap: onUndo,
              radius: 6 * px,
              unit: px,
              child: Semantics(
                container: true,
                button: true,
                label: '撤销关闭标签页',
                excludeSemantics: true,
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: onUndo,
                    child: Container(
                      height: (mobile ? 42 : 32) * px,
                      alignment: Alignment.center,
                      padding: EdgeInsets.symmetric(horizontal: 6 * px),
                      child: Text(
                        '撤销',
                        style: TapText.sans(13 * px, height: 18 * px, weight: FontWeight.w600, color: c.brand),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
