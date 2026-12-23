// 對話右側的跳轉點（web/src/TurnRail.tsx、turnRail.css，參考 ChatGPT）：你的每一則訊息算一輪，一條短橫線，讀到的那條
// 加深加長。長度照整段對話：前面還沒讀進來的幾輪畫成虛線；比對話區的六成還長時這一排自己捲動，跟著讀到的那一輪走。
// 手機上整排是一個按鈕：點擊打開「跳到某一轮」那一頁，列出每一輪（兩行字、第幾輪與時刻），點了跳過去；長按在刻度左邊
// 浮出清單，手指上下滑選一輪、停住看詳情、放開跳過去（turn_pick.dart）。
// 電腦上（[DeskTurnRail]）每一條刻度是一顆按鈕：滑鼠移上來時在左邊浮出提問清單，滑到某一輪浮出它的詳情，點刻度或清單
// 都跳過去；對話欄右邊的留白不足時減少刻度左側空白（網頁端的 is-tight）。
// 讀到哪一輪、跳過去在對話視圖（conversation.dart）。
import 'dart:async';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../logic/format.dart' show clock;
import '../../logic/transcript.dart' show duration;
import '../../logic/turn_rail.dart';
import '../../logic/turn_result.dart' show TestStatus;
import '../../logic/usage.dart' show formatUsd;
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/controls.dart' show Spinner, TouchHitPad, mix;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/theme_surface.dart';
import '../../ui/ui_scale.dart';
import '../../platform/text_input.dart';
import 'turn_pick.dart' show TurnPickHandle;

/// 行動端輪次大綱每輪的濃縮摘要資訊（復用 [RailDetail]，補齊測試狀態與報錯標記）。
typedef TurnOutlineInfo = ({RailDetail? detail, TestStatus tests, bool hasError, int files});

/// 行動端輪次大綱的快捷過濾晶片。
enum _OutlineFilter { all, changed, testFailed, error }

/// 跳轉點這時的樣子（對話視圖每次畫好時更新；清單那一頁照它重畫）。
class RailModel extends ChangeNotifier {
  /// 清單的列：前面 [lead] 列是大綱裡還沒讀進來的那幾輪（[RailPrompt.pending]，點了先往前讀到它），接著是讀進來的
  /// 每一輪（網頁端 TurnRail 的 withOutline）。
  List<RailPrompt> prompts = const [];
  var lead = 0;

  /// 讀進來的那一段之前還有幾輪（後端數的，不知道時是 null）、還有更早的紀錄、正在往前讀。
  int? earlier;
  var more = false;
  var older = false;

  /// 清單要更早的時候先多列大綱（還沒列到最前面；很快），列完了才往前讀對話；正在讀更多的大綱。
  var outlining = false;
  var outlineLoading = false;

  /// 讀到清單的第幾列。
  var reading = 0;

  /// 點了、正在往前讀到它的那一輪（整段對話的第幾輪，從 0 算）：那一列轉圈。
  int? reaching;

  /// 讀進來的那一段之前還沒讀進來幾輪（都讀進來了是 0）；清單第一列是整段對話的第幾輪（從 0 算）；整段對話有幾輪。
  int get before => more ? math.max(0, earlier ?? 0) : 0;
  int get base => before - lead;
  int get total => before + prompts.length - lead;

  /// 清單最上面有「读取更早的对话」（前面還有沒列出來的）；按了之後正在讀（多列大綱，或往前讀對話）。
  bool get listMore => more && base > 0;
  bool get listBusy => outlining ? outlineLoading : older;

  void update({
    required List<RailPrompt> prompts,
    required int lead,
    required int? earlier,
    required bool more,
    required bool older,
    required bool outlining,
    required bool outlineLoading,
    required int reading,
    required int? reaching,
  }) {
    final same = sameRail(prompts, this.prompts);
    if (same &&
        lead == this.lead &&
        earlier == this.earlier &&
        more == this.more &&
        older == this.older &&
        outlining == this.outlining &&
        outlineLoading == this.outlineLoading &&
        reading == this.reading &&
        reaching == this.reaching) {
      return;
    }
    if (!same) this.prompts = prompts;
    this.lead = lead;
    this.earlier = earlier;
    this.more = more;
    this.older = older;
    this.outlining = outlining;
    this.outlineLoading = outlineLoading;
    this.reading = reading;
    this.reaching = reaching;
    notifyListeners();
  }
}

/// 手機上的刻度（`.turn-rail` 加 `.turn-ticks`）：貼著右緣，一輪一條（7 高、橫線 7 寬，讀到的 12 寬、顏色深），
/// 整排是一個按鈕。比 [maxHeight] 長時只露出一段，跟著讀到的那一條捲，上下還有的那一邊淡出。
/// 有 [pick] 時長按交給它（打開清單、滑動、放開）；清單開著時這一排浮出一條底，游標那一輪的刻度是強調色。
class TurnTicks extends StatefulWidget {
  const TurnTicks({super.key, required this.model, required this.maxHeight, required this.onOpen, this.pick});

  final RailModel model;
  final double maxHeight;
  final VoidCallback onOpen;
  final TurnPickHandle? pick;

  @override
  State<TurnTicks> createState() => _TurnTicksState();
}

class _TurnTicksState extends State<TurnTicks> {
  final _scroll = ScrollController();
  var _followed = false;

  /// 跟著捲的那一條：讀到的那一條，按住選的時候是游標那一輪的那一條。
  int? _focus;

  /// 這一次畫的刻度（每一條從第幾輪起）與最上面那一小段虛線的高度：按住時照它找按的是哪一條。
  List<int> _ticks = const [];
  var _lead = 0.0;

  static const _tick = 7.0;
  static const _padTop = 10.0;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// 讀到的那一條留在看得到的地方、離上下緣至少三條；第一次與按住選的時候直接捲到，其他時候平滑地捲。
  void _follow(int active, double lead, {bool instant = false}) {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    if (position.maxScrollExtent <= 0) return;
    final margin = _tick * railFollowMargin;
    final top = _padTop + lead + active * _tick;
    final view = position.pixels;
    final upper = top - margin;
    final lower = top + _tick + margin - position.viewportDimension;
    final target = upper < view
        ? upper
        : lower > view
        ? lower
        : view;
    final clamped = target.clamp(0.0, position.maxScrollExtent);
    if ((clamped - view).abs() < 0.5) return;
    if (_followed && !instant) {
      _scroll.animateTo(clamped, duration: const Duration(milliseconds: 220), curve: tapEase);
    } else {
      _scroll.jumpTo(clamped);
    }
  }

  /// 按住的高度（這一排裡的座標）是讀進來的第幾輪：照按住的那一條刻度（這一排可能捲動過）；還沒讀進來的那幾條算
  /// 讀進來的第一輪（網頁端 TurnRail 的 startAt）。
  int _rowAt(double y) {
    final ticks = _ticks;
    final model = widget.model;
    if (ticks.isEmpty) return 0;
    final offset = y + (_scroll.hasClients ? _scroll.offset : 0) - _padTop - _lead;
    final tick = (offset / _tick).floor().clamp(0, ticks.length - 1);
    return (ticks[tick] - model.base).clamp(0, math.max(0, model.prompts.length - 1));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.model, ?widget.pick]),
    builder: (context, _) {
      final c = TapTheme.colorsOf(context);
      final model = widget.model;
      final total = model.total;
      // 清單第一列是第幾輪：列得出的（讀進來的、大綱寫得出的）是實線，再前面的是虛線。
      final base = model.base;
      final ticks = _ticks = buckets(total, railMaxTicks);
      final active = readingAt(ticks, base + model.reading);
      // 按住選的時候：游標那一輪落在哪一條刻度（「读取更早的对话」那一列不算）。
      final pick = widget.pick?.pick;
      final picked = pick != null && pick.index >= 0 ? readingAt(ticks, base + pick.index) : null;
      // 不知道前面還有幾輪（舊的快取）：最上面一小段虛線。
      final unknown = model.more && model.earlier == null;
      final lead = _lead = unknown ? 8.0 : 0.0;
      final focus = picked ?? active;
      if (focus != _focus) {
        _focus = focus;
        final instant = pick != null;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _follow(focus, lead, instant: instant);
          _followed = true;
        });
      }
      final column = Padding(
        padding: const EdgeInsets.fromLTRB(14, _padTop, 3, _padTop),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (unknown)
              Padding(
                padding: const EdgeInsets.fromLTRB(0, 0, 4, 6),
                child: _Dash(width: 10, color: c.fg.withValues(alpha: 0.22)),
              ),
            for (final (index, _) in ticks.indexed)
              SizedBox(
                width: 12,
                height: _tick,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: _TickLine(
                    listed: tickAt(ticks, index, total, base).listed,
                    active: index == active,
                    picking: pick != null,
                    picked: index == picked,
                  ),
                ),
              ),
          ],
        ),
      );
      final height = _padTop * 2 + lead + ticks.length * _tick;
      final overflow = height > widget.maxHeight;
      final handle = widget.pick;
      final side = BorderSide(color: c.border);
      return Semantics(
        container: true,
        button: true,
        label: handle == null ? '跳到某一轮（共 $total 轮），点击打开清单' : '跳到某一轮（共 $total 轮）。点击打开清单；长按打开清单，上下滑动选择一轮，停住查看详情，松手跳转',
        onTap: widget.onOpen,
        excludeSemantics: true,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: {
            TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
              TapGestureRecognizer.new,
              (tap) => tap.onTap = widget.onOpen,
            ),
            if (handle != null)
              _Hold: GestureRecognizerFactoryWithHandlers<_Hold>(
                _Hold.new,
                (hold) => hold
                  ..onLongPressStart = ((details) =>
                      handle.start(details.globalPosition, _rowAt(details.localPosition.dy)))
                  ..onLongPressMoveUpdate = ((details) => handle.move(details.globalPosition))
                  ..onLongPressEnd = ((_) => handle.end())
                  // 還沒打開就放開或移開了；打開之後被系統打斷（來電、系統手勢）也會送來。
                  ..onLongPressCancel = handle.cancel,
              ),
          },
          child: SizedBox(
            height: math.min(height, widget.maxHeight),
            child: Stack(
              children: [
                // 按住選的時候（`.turn-rail.is-picking .turn-ticks`）：浮出一條底（左邊圓角）與左、上、下的細邊。
                Positioned.fill(
                  child: AnimatedOpacity(
                    duration: TapMotion.fast,
                    curve: Curves.ease,
                    opacity: pick != null ? 1 : 0,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: mix(c.fg, 0.05, c.bg),
                        border: Border(left: side, top: side, bottom: side),
                        borderRadius: BorderRadius.horizontal(left: Radius.circular(TapSizes.radiusLg * 14 / 12)),
                      ),
                    ),
                  ),
                ),
                if (!overflow)
                  column
                else
                  _Fade(
                    scroll: _scroll,
                    // 按住選的時候不淡出（整排都看得清楚）。
                    enabled: pick == null,
                    child: SingleChildScrollView(
                      controller: _scroll,
                      physics: const NeverScrollableScrollPhysics(),
                      child: column,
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

/// 長按刻度：按住 260 毫秒、手指移動不超過 8 才算（網頁端 turnPick 的 HOLD、HOLD_SLOP）；打開之後隨便移動。
class _Hold extends LongPressGestureRecognizer {
  _Hold() : super(duration: railPickHold);

  @override
  double? get preAcceptSlopTolerance => 8;
}

/// 一條刻度（`.turn-tick::after`）：讀進來的是 2 高的實線，還沒列出來的是虛線；讀到的那條 12 寬、顏色深。按住選的時候
/// 其他刻度淡到六成，游標那一條是強調色、往左拉長到 1.5 倍。
class _TickLine extends StatelessWidget {
  const _TickLine({required this.listed, required this.active, required this.picking, required this.picked});

  final bool listed;
  final bool active;
  final bool picking;
  final bool picked;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final width = active ? 12.0 : 7.0;
    // 淡到六成乘進顏色（不另開一層不透明度，刻度上千條時也一樣輕）。
    final dim = picking && !picked ? 0.6 : 1.0;
    final line = listed || picked
        ? AnimatedContainer(
            duration: TapMotion.fast,
            curve: tapEase,
            width: width,
            height: 2,
            decoration: BoxDecoration(
              color: picked ? c.brandFill : c.fg.withValues(alpha: (active ? 0.78 : 0.2) * dim),
              borderRadius: BorderRadius.circular(1),
            ),
          )
        : _Dash(
            width: width,
            color: c.fg.withValues(alpha: 0.24 * dim),
          );
    return TweenAnimationBuilder<double>(
      tween: Tween(end: picked ? 1.5 : 1),
      duration: TapMotion.fast,
      curve: tapEase,
      child: line,
      builder: (context, scale, child) =>
          Transform(alignment: Alignment.centerRight, transform: Matrix4.diagonal3Values(scale, 1, 1), child: child),
    );
  }
}

/// 虛線的刻度（還沒讀進來的那幾輪）：2 實 2 空（[unit] 是一個 CSS 像素在這裡多大，電腦上是 desktopPx）。
class _Dash extends StatelessWidget {
  const _Dash({required this.width, required this.color, this.unit = 1});

  final double width;
  final Color color;
  final double unit;

  @override
  Widget build(BuildContext context) => CustomPaint(size: Size(width, 2 * unit), painter: _DashPainter(color, unit));
}

class _DashPainter extends CustomPainter {
  _DashPainter(this.color, this.unit);

  final Color color;
  final double unit;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    for (var x = 0.0; x < size.width; x += 4 * unit) {
      canvas.drawRect(Rect.fromLTWH(x, 0, math.min(2 * unit, size.width - x), size.height), paint);
    }
  }

  @override
  bool shouldRepaint(_DashPainter old) => old.color != color || old.unit != unit;
}

/// 捲動的刻度上下還有沒露出來的：那一邊淡出（28）。
class _Fade extends StatefulWidget {
  const _Fade({required this.scroll, required this.child, this.enabled = true, this.unit = 1});

  final ScrollController scroll;
  final Widget child;
  final bool enabled;

  /// 一個 CSS 像素在這裡多大（淡出的那一段是 28 個 CSS 像素）。
  final double unit;

  @override
  State<_Fade> createState() => _FadeState();
}

class _FadeState extends State<_Fade> {
  // 淡出時外面多包一層：包與不包之間換的時候，捲動區用同一個 key 搬過去，不然會重建、捲到的位置歸零（第一格還量不到
  // 捲動區時不包，下一格才包）。
  final _child = GlobalKey(debugLabel: 'rail-fade');

  @override
  void initState() {
    super.initState();
    widget.scroll.addListener(_changed);
    WidgetsBinding.instance.addPostFrameCallback((_) => _changed());
  }

  @override
  void dispose() {
    widget.scroll.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final scroll = widget.scroll;
    final up = widget.enabled && scroll.hasClients && scroll.position.pixels > 1;
    final down = widget.enabled && scroll.hasClients && scroll.position.pixels < scroll.position.maxScrollExtent - 1;
    final child = KeyedSubtree(key: _child, child: widget.child);
    if (!up && !down) return child;
    return ShaderMask(
      blendMode: BlendMode.dstIn,
      shaderCallback: (bounds) {
        final edge = 28 * widget.unit / math.max(1, bounds.height);
        return LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Color(up ? 0x00000000 : 0xff000000),
            const Color(0xff000000),
            const Color(0xff000000),
            Color(down ? 0x00000000 : 0xff000000),
          ],
          stops: [0, edge, 1 - edge, 1],
        ).createShader(bounds);
      },
      child: child,
    );
  }
}

/// 打開行動端可拖拽半屏／全屏輪次大綱 BottomSheet。
Future<void> showTurnOutlineSheet(
  BuildContext context, {
  required RailModel model,
  required ValueChanged<int> onJump,
  required ValueChanged<String> onJumpTo,
  required ValueChanged<int> onOlder,
  RailDetail? Function(String key)? detail,
  TurnOutlineInfo? Function(String key)? outlineInfo,
  void Function(BuildContext sheetContext)? onContext,
}) => Navigator.of(context).push<void>(
  _TurnOutlineSheetRoute(
    theme: TapTheme.of(context),
    model: model,
    onJump: onJump,
    onJumpTo: onJumpTo,
    onOlder: onOlder,
    detail: detail,
    outlineInfo: outlineInfo,
    onContext: onContext,
  ),
);

class _TurnOutlineSheetRoute extends PopupRoute<void> {
  _TurnOutlineSheetRoute({
    required this.theme,
    required this.model,
    required this.onJump,
    required this.onJumpTo,
    required this.onOlder,
    this.detail,
    this.outlineInfo,
    this.onContext,
  });

  final TapTheme theme;
  final RailModel model;
  final ValueChanged<int> onJump;
  final ValueChanged<String> onJumpTo;
  final ValueChanged<int> onOlder;
  final RailDetail? Function(String key)? detail;
  final TurnOutlineInfo? Function(String key)? outlineInfo;
  final void Function(BuildContext sheetContext)? onContext;

  @override
  Color? get barrierColor => null;

  @override
  bool get barrierDismissible => false;

  @override
  String? get barrierLabel => null;

  @override
  Duration get transitionDuration => const Duration(milliseconds: 240);

  @override
  Duration get reverseTransitionDuration => TapMotion.normal;

  @override
  Widget buildPage(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation) {
    final liveTheme = TapTheme.liveOf(context, theme);
    return TapTheme(
      colors: liveTheme.colors,
      shadows: liveTheme.shadows,
      dark: liveTheme.dark,
      tones: liveTheme.tones,
      look: liveTheme.look,
      child: DefaultTextStyle(
        style: TextStyle(
          color: liveTheme.colors.fg,
          fontSize: 13,
          fontFamily: TapText.sansFamily,
          fontFamilyFallback: TapText.sansFallback,
          decoration: TextDecoration.none,
        ),
        child: _TurnOutlineSheetBody(
          animation: animation,
          model: model,
          onJump: onJump,
          onJumpTo: onJumpTo,
          onOlder: onOlder,
          detail: detail,
          outlineInfo: outlineInfo,
          onContext: onContext,
        ),
      ),
    );
  }
}

class _TurnOutlineSheetBody extends StatefulWidget {
  const _TurnOutlineSheetBody({
    required this.animation,
    required this.model,
    required this.onJump,
    required this.onJumpTo,
    required this.onOlder,
    this.detail,
    this.outlineInfo,
    this.onContext,
  });

  final Animation<double> animation;
  final RailModel model;
  final ValueChanged<int> onJump;
  final ValueChanged<String> onJumpTo;
  final ValueChanged<int> onOlder;
  final RailDetail? Function(String key)? detail;
  final TurnOutlineInfo? Function(String key)? outlineInfo;
  final void Function(BuildContext sheetContext)? onContext;

  @override
  State<_TurnOutlineSheetBody> createState() => _TurnOutlineSheetBodyState();
}

class _TurnOutlineSheetBodyState extends State<_TurnOutlineSheetBody> {
  final _sheetController = DraggableScrollableController();

  @override
  void dispose() {
    _sheetController.dispose();
    super.dispose();
  }

  void _expandFull() {
    if (!_sheetController.isAttached) return;
    if (_sheetController.size < 0.88) {
      _sheetController.animateTo(0.94, duration: const Duration(milliseconds: 200), curve: tapEase);
    }
  }

  @override
  Widget build(BuildContext context) {
    widget.onContext?.call(context);
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final media = MediaQuery.of(context);
    final slide = CurvedAnimation(parent: widget.animation, curve: tapEase, reverseCurve: Curves.easeIn);
    final scrim = theme.dark ? const Color(0x8c000000) : const Color(0x4d141413);
    void close() => unawaited(Navigator.of(context).maybePop());
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): close},
      child: Focus(
        autofocus: true,
        child: Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                excludeFromSemantics: true,
                onTap: close,
                child: FadeTransition(
                  opacity: slide,
                  child: ColoredBox(color: scrim),
                ),
              ),
            ),
            SlideTransition(
              position: Tween<Offset>(begin: const Offset(0, 1), end: Offset.zero).animate(slide),
              child: AnimatedPadding(
                duration: TapMotion.fast,
                curve: tapEase,
                padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
                child: DraggableScrollableSheet(
                  controller: _sheetController,
                  initialChildSize: 0.58,
                  minChildSize: 0.34,
                  maxChildSize: 0.94,
                  snap: true,
                  snapSizes: const [0.58, 0.94],
                  builder: (context, scrollController) => Semantics(
                    scopesRoute: true,
                    namesRoute: true,
                    explicitChildNodes: true,
                    label: '轮次大纲',
                    child: Container(
                      decoration: BoxDecoration(
                        color: c.panelBg,
                        border: Border(top: BorderSide(color: c.border)),
                        borderRadius: BorderRadius.vertical(top: Radius.circular(TapSizes.radiusLg * 14 / 12)),
                        boxShadow: theme.shadows.shadowOverlay,
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          // 頂部拖動把手與標題列。
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onVerticalDragUpdate: (details) {
                              if (!_sheetController.isAttached) return;
                              final h = math.max(1.0, media.size.height - media.viewInsets.bottom);
                              final next = (_sheetController.size - details.delta.dy / h).clamp(0.34, 0.94);
                              _sheetController.jumpTo(next);
                            },
                            onVerticalDragEnd: (details) {
                              if (!_sheetController.isAttached) return;
                              final v = details.primaryVelocity ?? 0;
                              if (v > 650 || (_sheetController.size <= 0.38 && v >= 0)) {
                                close();
                                return;
                              }
                              final target = v < -300 || _sheetController.size > 0.74 ? 0.94 : 0.58;
                              _sheetController.animateTo(
                                target,
                                duration: const Duration(milliseconds: 180),
                                curve: tapEase,
                              );
                            },
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Center(
                                  child: Container(
                                    width: 36,
                                    height: 4,
                                    margin: const EdgeInsets.only(top: 8, bottom: 4),
                                    decoration: BoxDecoration(
                                      color: c.borderStrong,
                                      borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                                    ),
                                  ),
                                ),
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(14, 2, 8, 8),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: ListenableBuilder(
                                          listenable: widget.model,
                                          builder: (context, _) => Row(
                                            spacing: 8,
                                            children: [
                                              Text(
                                                '轮次大纲',
                                                style: TapText.sans(
                                                  14.5,
                                                  height: 20,
                                                  weight: FontWeight.w600,
                                                  color: c.fg,
                                                ),
                                              ),
                                              Text(
                                                '共 ${widget.model.total} 轮',
                                                style: TapText.sans(
                                                  11.5,
                                                  color: c.mutedFg,
                                                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                      TouchHitPad(
                                        minWidth: 40,
                                        minHeight: 40,
                                        child: FocusTap(
                                          onTap: close,
                                          radius: TapSizes.radiusSm,
                                          child: Semantics(
                                            container: true,
                                            button: true,
                                            label: '关闭轮次大纲',
                                            onTap: close,
                                            excludeSemantics: true,
                                            child: GestureDetector(
                                              behavior: HitTestBehavior.opaque,
                                              onTap: close,
                                              child: SizedBox(
                                                width: 32,
                                                height: 32,
                                                child: Center(
                                                  child: TapIconView(TapIcon.x, size: 17, color: c.mutedFg),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Container(height: 1, color: c.border),
                          Expanded(
                            child: TurnList(
                              model: widget.model,
                              onJump: widget.onJump,
                              onJumpTo: widget.onJumpTo,
                              onOlder: widget.onOlder,
                              detail: widget.detail,
                              outlineInfo: widget.outlineInfo,
                              scrollController: scrollController,
                              onFilterFocus: _expandFull,
                            ),
                          ),
                        ],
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

/// 跳轉點的提問清單：手機是可篩選、惰性渲染的輪次大綱（`.turn-list.is-sheet`），電腦是刻度左邊的浮動卡片（[floating]，
/// `.turn-list`）。手機每一輪展示「第 N 轮 · 提问摘要 · +增 −删 · 测试结果 · 助手结论首句」並內置頂部關鍵詞篩選框與快捷過濾晶片；
/// 電腦一列一行（提問、右邊的時刻），讀到的那一輪字深、粗一點，滑過的那一列淡灰底（[hover]：滑到刻度上時清單裡那一列也跟著亮）。
class TurnList extends StatefulWidget {
  const TurnList({
    super.key,
    required this.model,
    required this.onJump,
    required this.onJumpTo,
    required this.onOlder,
    this.floating = false,
    this.hover,
    this.onHover,
    this.rows,
    this.onCentered,
    this.detail,
    this.outlineInfo,
    this.scrollController,
    this.onFilterFocus,
  });

  final RailModel model;

  /// 跳到讀進來的第幾輪；跳到某一則（中途插入的話）。
  final ValueChanged<int> onJump;
  final ValueChanged<String> onJumpTo;

  /// 往前讀到至少這麼多則你的訊息為止。
  final ValueChanged<int> onOlder;

  /// 電腦上刻度左邊的浮動卡片（不是手機那一頁）。
  final bool floating;

  /// 滑鼠在清單的第幾列（-1：滑到還沒讀進來的那幾條刻度，最上面「读取更早的对话」跟著亮）；滑到某一列時 [onHover]。
  final ValueListenable<int?>? hover;
  final ValueChanged<int>? onHover;

  /// 每一列的 key（電腦上詳情卡照它對齊那一列）；沒給時清單自己記。
  final Map<int, GlobalKey>? rows;

  /// 打開時讀到的那一輪捲到中間之後（電腦上的詳情卡照捲好的位置再對齊一次）。
  final VoidCallback? onCentered;

  /// 行動端大綱每輪詳情（復用既有 `railDetail`）。
  final RailDetail? Function(String key)? detail;

  /// 行動端大綱每輪附加摘要（含測試結論、檔案數與報錯標記）。
  final TurnOutlineInfo? Function(String key)? outlineInfo;

  /// 外部提供的捲動控制器（由 `DraggableScrollableSheet` 傳入以聯動半屏／全屏拖拽）。
  final ScrollController? scrollController;

  /// 行動端點按篩選輸入框時通知外層展開至全屏。
  final VoidCallback? onFilterFocus;

  @override
  State<TurnList> createState() => TurnListState();
}

class TurnListState extends State<TurnList> {
  final _ownScroll = ScrollController();
  final _filterInput = TextEditingController();
  final _filterFocus = FocusNode(debugLabel: '轮次筛选');
  var _filter = _OutlineFilter.all;
  var _query = '';
  late final Map<int, GlobalKey> _rows = widget.rows ?? {};

  ScrollController get _scroll => widget.scrollController ?? _ownScroll;

  /// 清單從哪一輪開始顯示（那一輪的 key）：更早的先藏著。
  String? _shownKey;

  /// 正在向後端讀一批（讀了幾次）。
  int? _batch;

  @override
  void initState() {
    super.initState();
    _shownKey = widget.model.prompts.firstOrNull?.key;
    widget.model.addListener(_changed);
    widget.hover?.addListener(_hovered);
    _filterInput.addListener(_filterChanged);
    _filterFocus.addListener(_filterFocusChanged);
    // 打開時把讀到的那一輪捲到中間（手機那一頁推進來之前就排好，電腦的卡片淡入之前就捲好）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (widget.floating) {
        final row = _rows[widget.model.reading]?.currentContext;
        if (row != null && row.mounted) Scrollable.ensureVisible(row, alignment: 0.5);
      } else if (_scroll.hasClients) {
        final reading = widget.model.reading - _start;
        if (reading > 2) {
          final target = (reading * 76.0 - _scroll.position.viewportDimension * 0.4).clamp(
            0.0,
            _scroll.position.maxScrollExtent,
          );
          _scroll.jumpTo(target);
        }
      }
      widget.onCentered?.call();
    });
  }

  @override
  void dispose() {
    widget.model.removeListener(_changed);
    widget.hover?.removeListener(_hovered);
    _filterInput.removeListener(_filterChanged);
    _filterFocus.removeListener(_filterFocusChanged);
    _filterInput.dispose();
    _filterFocus.dispose();
    _ownScroll.dispose();
    super.dispose();
  }

  void _filterChanged() {
    final composing = _filterInput.value.composing;
    if (composing.isValid && !composing.isCollapsed) return;
    final next = _filterInput.text.trim().toLowerCase();
    if (next != _query && mounted) setState(() => _query = next);
  }

  void _filterFocusChanged() {
    if (_filterFocus.hasFocus) widget.onFilterFocus?.call();
    if (mounted) setState(() {});
  }

  TurnOutlineInfo? _infoFor(String key) {
    final custom = widget.outlineInfo?.call(key);
    if (custom != null) return custom;
    final d = widget.detail?.call(key);
    if (d == null) return null;
    return (detail: d, tests: TestStatus.none, hasError: false, files: 0);
  }

  int get _start {
    final at = _shownKey == null ? 0 : widget.model.prompts.indexWhere((prompt) => prompt.key == _shownKey);
    return math.max(0, at);
  }

  void _hovered() {
    if (mounted) setState(() {});
  }

  void _changed() {
    if (!mounted) return;
    final batch = _batch;
    final model = widget.model;
    if (batch != null && !model.listBusy) {
      // 讀到夠一批了（藏著的加上新讀到的），或讀不到更多：一起顯示。
      if (_start < railBatch && model.listMore && batch < railBatchRequests) {
        _batch = batch + 1;
        widget.onOlder(railBatch - _start);
      } else {
        _batch = null;
        _reveal();
      }
    }
    setState(() {});
  }

  /// 多顯示更早的一批：上面多出來的列不推動看到的那幾列（多出來的高度補進捲動的位置）；手機那一頁再往上露出一點新出現
  /// 的，看得出多了。
  void _reveal() {
    final start = _start;
    if (start <= 0) return;
    final before = _scroll.hasClients ? _scroll.position.maxScrollExtent : 0.0;
    setState(() => _shownKey = widget.model.prompts[math.max(0, start - railBatch)].key);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      final added = _scroll.position.maxScrollExtent - before;
      final view = _scroll.position.viewportDimension;
      _scroll.jumpTo(_scroll.position.pixels + (widget.floating ? added : added - math.min(added, view * 0.3)));
    });
  }

  /// 「读取更早的对话」：藏著的夠一批就顯示，不然向後端讀到夠一批。
  void load() {
    final model = widget.model;
    if (_batch != null) return;
    final start = _start;
    if (start >= railBatch || !model.listMore) {
      _reveal();
      return;
    }
    if (model.listBusy) return;
    setState(() => _batch = 1);
    widget.onOlder(railBatch - start);
  }

  /// 電腦：在刻度上滾滾輪時捲這個清單（[dy] 是清單裡的距離）；在頂端還往上滾就多列一批。
  void wheel(double dy) {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    if (dy < 0 && position.pixels <= 0) {
      load();
      return;
    }
    _scroll.jumpTo((position.pixels + dy).clamp(0.0, position.maxScrollExtent));
  }

  /// 讓第 [index] 列看得到（網頁端 scrollIntoView 的 nearest）：在上面就捲到它貼著頂端，在下面就貼著底端。
  void reveal(int index) {
    final box = _rows[index]?.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached || !_scroll.hasClients) return;
    final viewport = RenderAbstractViewport.maybeOf(box);
    if (viewport == null) return;
    final top = viewport.getOffsetToReveal(box, 0).offset;
    final bottom = viewport.getOffsetToReveal(box, 1).offset;
    final now = _scroll.position.pixels;
    final target = now > top
        ? top
        : now < bottom
        ? bottom
        : now;
    if (target != now) _scroll.jumpTo(target.clamp(0.0, _scroll.position.maxScrollExtent));
  }

  @override
  Widget build(BuildContext context) => widget.floating ? _floating(context) : _sheet(context);

  Widget _sheet(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final model = widget.model;
    final prompts = model.prompts;
    final start = _start;
    final base = model.base;
    final bottom = math.max(20.0, MediaQuery.paddingOf(context).bottom);
    final meta = TapText.sans(
      10.6786,
      height: 15.4839,
      color: c.mutedFg,
    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    final filtering = _filter != _OutlineFilter.all || _query.isNotEmpty;
    final visible = <({int index, TurnOutlineInfo? info})>[];
    for (var index = filtering ? 0 : start; index < prompts.length; index++) {
      final prompt = prompts[index];
      final info = prompt.pending ? null : _infoFor(prompt.key);
      final detail = info?.detail;
      final matchesFilter = switch (_filter) {
        _OutlineFilter.all => true,
        _OutlineFilter.changed => (detail?.added ?? 0) > 0 || (detail?.removed ?? 0) > 0 || (info?.files ?? 0) > 0,
        _OutlineFilter.testFailed => info?.tests == TestStatus.fail,
        _OutlineFilter.error => info?.hasError == true,
      };
      if (!matchesFilter) continue;
      if (_query.isNotEmpty) {
        final inPrompt = prompt.text.toLowerCase().contains(_query);
        final inReply = detail?.reply?.toLowerCase().contains(_query) ?? false;
        final inInserts = prompt.inserts.any((sub) => sub.text.toLowerCase().contains(_query));
        if (!inPrompt && !inReply && !inInserts) continue;
      }
      visible.add((index: index, info: info));
    }
    final busy = model.listBusy || _batch != null;
    final showOlder = !filtering && (start > 0 || model.listMore);
    final itemCount = visible.length + (showOlder ? 1 : 0);

    Widget chip(_OutlineFilter kind, String label) {
      final on = _filter == kind;
      return TouchHitPad(
        minHeight: 38,
        child: FocusTap(
          onTap: () => setState(() => _filter = kind),
          radius: TapSizes.radiusPill,
          child: Semantics(
            container: true,
            button: true,
            selected: on,
            label: label,
            onTap: () => setState(() => _filter = kind),
            excludeSemantics: true,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => setState(() => _filter = kind),
              child: Container(
                height: 30,
                padding: const EdgeInsets.symmetric(horizontal: 11),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: on ? c.brandSoft : c.surface,
                  border: Border.all(color: on ? mix(c.brand, 0.45, c.border) : c.border),
                  borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                ),
                child: Text(
                  label,
                  style: TapText.sans(
                    11.6,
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

    Widget badge(String label, Color fg, Color bg) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
      child: Text(
        label,
        style: TapText.sans(
          10.2,
          height: 14,
          weight: FontWeight.w500,
          color: fg,
        ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
      ),
    );

    Widget buildRow(BuildContext context, int pos) {
      if (showOlder && pos == 0) {
        return Padding(
          padding: const EdgeInsets.only(top: 2, bottom: 6),
          child: Center(
            child: TouchHitPad(
              minHeight: 40,
              child: Semantics(
                container: true,
                button: !busy,
                label: busy ? '正在读取更早的对话…' : '读取更早的对话',
                onTap: busy ? null : load,
                excludeSemantics: true,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: busy ? null : load,
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 38),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    alignment: Alignment.center,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 6,
                      children: [
                        if (busy) Spinner(size: 13, color: c.mutedFg),
                        Text(busy ? '正在读取更早的对话…' : '读取更早的对话', style: TapText.sans(11.5, color: c.mutedFg)),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      }
      final entry = visible[pos - (showOlder ? 1 : 0)];
      final index = entry.index;
      final prompt = prompts[index];
      final info = entry.info;
      final detail = info?.detail;
      final active = index == model.reading;
      final spin = model.reaching != null && base + index == model.reaching;
      final roundNum = base + index + 1;
      final promptSummary = railText(prompt.text);
      final added = detail?.added ?? 0;
      final removed = detail?.removed ?? 0;
      final tests = info?.tests ?? TestStatus.none;
      final hasError = info?.hasError ?? false;
      final replyLine = detail?.reply?.trim();
      final testBadge = switch (tests) {
        TestStatus.pass => badge('测试通过', c.success, mix(c.success, 0.12, c.surface)),
        TestStatus.fail => badge('测试未通过', c.destructive, mix(c.destructive, 0.12, c.surface)),
        TestStatus.running => badge('测试运行中', c.mutedFg, c.muted),
        TestStatus.none => null,
      };
      final turnCard = Semantics(
        key: _rows.putIfAbsent(index, GlobalKey.new),
        container: true,
        button: true,
        selected: active,
        label: [
          '第 $roundNum 轮',
          promptSummary,
          if (prompt.at != null) clock(prompt.at!),
          if (added > 0 || removed > 0) '+$added −$removed',
          if (tests == TestStatus.pass) '测试通过' else if (tests == TestStatus.fail) '测试未通过',
          if (hasError) '有报错',
          if (spin) '正在读取这一轮',
        ].join('，'),
        onTap: () => widget.onJump(index),
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => widget.onJump(index),
          child: Container(
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
            decoration: BoxDecoration(
              color: active ? c.brand.withValues(alpha: 0.1) : c.surface,
              border: Border.all(color: active ? mix(c.brand, 0.36, c.border) : c.border),
              borderRadius: BorderRadius.circular(TapSizes.radiusMd),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 4,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '第 $roundNum 轮',
                      style: meta.copyWith(fontWeight: tapWeight(FontWeight.w600), color: active ? c.brand : c.fg2),
                    ),
                    if (prompt.at != null) Text(clock(prompt.at!), style: meta),
                    if (added > 0)
                      Text(
                        '+$added',
                        style: meta.copyWith(color: c.success, fontWeight: tapWeight(FontWeight.w500)),
                      ),
                    if (removed > 0)
                      Text(
                        '−$removed',
                        style: meta.copyWith(color: c.destructive, fontWeight: tapWeight(FontWeight.w500)),
                      ),
                    ?testBadge,
                    if (hasError && tests != TestStatus.fail)
                      badge('报错', c.destructive, mix(c.destructive, 0.12, c.surface)),
                    if (detail?.live == true) badge('进行中', c.brand, c.brandSoft),
                    if (active) badge('当前', c.brand, c.brandSoft),
                    if (spin) Spinner(size: 12, color: c.mutedFg),
                  ],
                ),
                Text(
                  promptSummary,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(
                    13,
                    height: 18.85,
                    weight: active ? FontWeight.w500 : FontWeight.w400,
                    color: prompt.pending ? c.mutedFg : c.fg,
                  ),
                ),
                if (replyLine != null && replyLine.isNotEmpty)
                  Row(
                    spacing: 5,
                    children: [
                      TapIconView(TapIcon.cornerDownLeft, size: 11, color: c.mutedFg),
                      Expanded(
                        child: Text(
                          replyLine,
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(11.6, height: 16.5, color: c.mutedFg),
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      );
      if (prompt.inserts.isEmpty) return turnCard;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          turnCard,
          Container(
            margin: const EdgeInsets.fromLTRB(14, 0, 0, 6),
            padding: const EdgeInsets.only(left: 8),
            decoration: BoxDecoration(
              border: Border(left: BorderSide(color: c.border)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final sub in prompt.inserts)
                  Semantics(
                    container: true,
                    button: true,
                    label: '${railText(sub.text, limit: 160)}，插入',
                    onTap: () => widget.onJumpTo(sub.key),
                    excludeSemantics: true,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => widget.onJumpTo(sub.key),
                      child: Container(
                        constraints: const BoxConstraints(minHeight: 36),
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: 2,
                          children: [
                            Text(
                              railText(sub.text, limit: 160),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(12.2, height: 17, color: c.fg2),
                            ),
                            Text(
                              ['插入', if (sub.at != null) clock(sub.at!)].join(' · '),
                              style: meta.copyWith(fontSize: 10.2143),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 頂部關鍵詞篩選框與快捷過濾晶片。
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              Container(
                height: 38,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: c.surface,
                  border: Border.all(color: _filterFocus.hasFocus ? mix(c.brand, 0.5, c.borderStrong) : c.borderStrong),
                  borderRadius: BorderRadius.circular(TapSizes.radiusMd),
                ),
                child: Row(
                  spacing: 6,
                  children: [
                    TapIconView(TapIcon.search, size: 15, color: _filterFocus.hasFocus ? c.brand : c.mutedFg),
                    Expanded(
                      child: Semantics(
                        label: '筛选轮次',
                        child: CupertinoTextField(
                          controller: _filterInput,
                          focusNode: _filterFocus,
                          decoration: null,
                          padding: EdgeInsets.zero,
                          style: TapText.sans(13, height: 18, color: c.fg),
                          placeholder: '筛选轮次关键词…',
                          placeholderStyle: TapText.sans(13, height: 18, color: c.mutedFg),
                          cursorColor: c.brand,
                          autocorrect: false,
                          enableSuggestions: platformEnableSuggestions(),
                        ),
                      ),
                    ),
                    if (_filterInput.text.isNotEmpty)
                      TouchHitPad(
                        minWidth: 36,
                        minHeight: 36,
                        child: FocusTap(
                          onTap: () {
                            _filterInput.clear();
                            setState(() => _query = '');
                          },
                          radius: TapSizes.radiusSm,
                          child: Semantics(
                            container: true,
                            button: true,
                            label: '清除筛选',
                            onTap: () {
                              _filterInput.clear();
                              setState(() => _query = '');
                            },
                            excludeSemantics: true,
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () {
                                _filterInput.clear();
                                setState(() => _query = '');
                              },
                              child: SizedBox(
                                width: 28,
                                height: 28,
                                child: Center(child: TapIconView(TapIcon.x, size: 14, color: c.mutedFg)),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  spacing: 6,
                  children: [
                    chip(_OutlineFilter.all, '全部'),
                    chip(_OutlineFilter.changed, '有改动'),
                    chip(_OutlineFilter.testFailed, '测试失败'),
                    chip(_OutlineFilter.error, '报错'),
                  ],
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: itemCount == 0
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text('没有符合条件的轮次', style: TapText.sans(12.5, color: c.mutedFg)),
                  ),
                )
              : ListView.builder(
                  controller: _scroll,
                  padding: EdgeInsets.fromLTRB(12, 2, 12, bottom),
                  itemCount: itemCount,
                  itemBuilder: buildRow,
                ),
        ),
      ],
    );
  }

  /// 電腦的浮動卡片（`.turn-list`）的內容：5 的內距，一列一行（`.turn-row`：上下 6、左右 9，提問 13u 一行、右邊隔 12 的
  /// 時刻 11.5u），讀到的那一輪字深、500 粗；滑過的淡灰底、字深；還沒讀進來的那幾輪字淡。
  Widget _floating(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final model = widget.model;
    final prompts = model.prompts;
    final start = _start;
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final hover = widget.hover?.value;
    final busy = model.listBusy || _batch != null;
    final children = <Widget>[
      // 前面還有（藏著的或沒讀進來的）：最上面一列（`.turn-more`，上 2 下 4），滑到還沒讀進來的刻度時跟著亮。
      if (start > 0 || model.listMore)
        Padding(
          padding: EdgeInsets.only(top: 2 * px, bottom: 4 * px),
          child: Center(
            child: _HoverBox(
              lit: hover == -1,
              radius: TapSizes.radiusSm * 7 / 8 * px,
              label: busy ? '正在读取更早的对话…' : '读取更早的对话',
              onTap: busy ? null : load,
              builder: (lit) => Container(
                constraints: const BoxConstraints(minHeight: 26 * 13 / 14),
                padding: EdgeInsets.symmetric(horizontal: 10 * px),
                alignment: Alignment.center,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 6 * px,
                  children: [
                    if (busy) Spinner(size: 13 * px, color: c.mutedFg),
                    Text(
                      busy ? '正在读取更早的对话…' : '读取更早的对话',
                      style: TapText.sans(11.1429, color: lit && !busy ? c.fg : c.mutedFg),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      for (var index = start; index < prompts.length; index++) ...[
        _FloatRow(
          key: _rows.putIfAbsent(index, GlobalKey.new),
          prompt: prompts[index],
          lit: hover == index,
          active: index == model.reading,
          spin: model.reaching != null && model.base + index == model.reaching,
          onEnter: () => widget.onHover?.call(index),
          onTap: () => widget.onJump(index),
        ),
        // 這一輪中途插入的話（`.turn-inserts`：左 15、下 3，左邊一條細線、內距 7）：滑過時那一輪跟著亮，點了跳到那一則。
        if (prompts[index].inserts.isNotEmpty)
          Container(
            margin: EdgeInsets.fromLTRB(15 * px, 0, 0, 3 * px),
            padding: EdgeInsets.only(left: 7 * px),
            decoration: BoxDecoration(
              border: Border(
                left: BorderSide(color: c.border, width: px),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final sub in prompts[index].inserts)
                  _FloatRow(
                    insert: sub,
                    onEnter: () => widget.onHover?.call(index),
                    onTap: () => widget.onJumpTo(sub.key),
                  ),
              ],
            ),
          ),
      ],
    ];
    return NotificationListener<ScrollUpdateNotification>(
      // 往上捲到頂端附近（40 以內）就多列一批，捲回頂端再一批。
      onNotification: (notification) {
        final delta = notification.scrollDelta ?? 0;
        if (notification.depth == 0 && delta < 0 && notification.metrics.pixels < 40 * px) load();
        return false;
      },
      child: Listener(
        // 已經在頂端還往上滾：捲不動，沒有捲動的通知，直接多列一批。
        onPointerSignal: (event) {
          if (event is PointerScrollEvent &&
              event.scrollDelta.dy < 0 &&
              _scroll.hasClients &&
              _scroll.position.pixels <= 0) {
            load();
          }
        },
        child: SingleChildScrollView(
          controller: _scroll,
          padding: EdgeInsets.all(5 * px),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
        ),
      ),
    );
  }
}

/// 電腦清單裡的一列（`.turn-row`）：提問一行（放不下的省略）、右邊的時刻（等寬數字）；[insert] 是中途插入的話（上下 4、
/// 小一號，時刻前面寫「插入」）。滑過的淡灰底、字深（[lit] 是滑到這一輪的刻度或插在底下的話時）。
class _FloatRow extends StatefulWidget {
  const _FloatRow({
    super.key,
    this.prompt,
    this.insert,
    this.lit = false,
    this.active = false,
    this.spin = false,
    required this.onEnter,
    required this.onTap,
  });

  final RailPrompt? prompt;
  final RailInsert? insert;
  final bool lit;
  final bool active;

  /// 點了、正在往前讀到它（時刻後面轉圈）。
  final bool spin;
  final VoidCallback onEnter;
  final VoidCallback onTap;

  @override
  State<_FloatRow> createState() => _FloatRowState();
}

class _FloatRowState extends State<_FloatRow> {
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final insert = widget.insert;
    final prompt = widget.prompt;
    final at = insert?.at ?? prompt?.at;
    final text = insert != null ? railText(insert.text, limit: 160) : railText(prompt!.text);
    final note = insert != null ? ['插入', if (at != null) clock(at)].join(' · ') : (at == null ? '' : clock(at));
    final lit = widget.lit || _over;
    final pending = prompt?.pending ?? false;
    // 字級：提問 13u、時刻 11.5u（插入的話 12u、11u），行高都是 1.45；一列的高照網頁端（上下內距加一行），不讓取整數的行高撐高。
    final size = insert != null ? 11.1429 : 12.0714;
    final metaSize = insert != null ? 10.2143 : 10.6786;
    final pad = (insert != null ? 4 : 6) * px;
    final row = Container(
      height: pad * 2 + size * 1.45,
      padding: EdgeInsets.symmetric(horizontal: 9 * px),
      alignment: Alignment.centerLeft,
      decoration: BoxDecoration(
        color: lit ? c.fg.withValues(alpha: 0.06) : null,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Expanded(
            child: Text(
              text,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(
                size,
                height: size * 1.45,
                weight: widget.active ? FontWeight.w500 : FontWeight.w400,
                color: pending
                    ? c.mutedFg
                    : widget.active || lit
                    ? c.fg
                    : c.mutedFg,
              ),
            ),
          ),
          if (note.isNotEmpty || widget.spin) SizedBox(width: 12 * px),
          if (note.isNotEmpty)
            Text(
              note,
              style: TapText.sans(
                metaSize,
                height: metaSize * 1.45,
                color: c.mutedFg,
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          if (widget.spin) ...[SizedBox(width: 6 * px), Spinner(size: 12 * px, color: c.mutedFg)],
        ],
      ),
    );
    return Semantics(
      container: true,
      button: true,
      selected: widget.active,
      label: [text, if (note.isNotEmpty) note, if (widget.spin) '正在读取这一轮'].join('，'),
      onTap: widget.onTap,
      excludeSemantics: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) {
          setState(() => _over = true);
          widget.onEnter();
        },
        onExit: (_) => setState(() => _over = false),
        child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: widget.onTap, child: row),
      ),
    );
  }
}

/// 滑過時淡灰底的一塊（`.turn-more > button`）：[lit] 時（滑到還沒讀進來的刻度）也亮。
class _HoverBox extends StatefulWidget {
  const _HoverBox({
    required this.lit,
    required this.radius,
    required this.label,
    required this.onTap,
    required this.builder,
  });

  final bool lit;
  final double radius;
  final String label;
  final VoidCallback? onTap;
  final Widget Function(bool lit) builder;

  @override
  State<_HoverBox> createState() => _HoverBoxState();
}

class _HoverBoxState extends State<_HoverBox> {
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final lit = widget.onTap != null && (widget.lit || _over);
    return Semantics(
      container: true,
      button: widget.onTap != null,
      label: widget.label,
      onTap: widget.onTap,
      excludeSemantics: true,
      child: MouseRegion(
        cursor: widget.onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
        onEnter: (_) => setState(() => _over = true),
        onExit: (_) => setState(() => _over = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: lit ? c.fg.withValues(alpha: 0.06) : null,
              borderRadius: BorderRadius.circular(widget.radius),
            ),
            child: widget.builder(lit),
          ),
        ),
      ),
    );
  }
}

/// 電腦上的跳轉點（`.turn-rail`，不在手機時）：貼著對話區右緣 6、上下置中，一輪一條刻度（26×8，橫線 10 寬、靠右留 4；讀到的
/// 16 寬、顏色深；滑過的 16 寬）。滑鼠移上來（或用 Tab 移到刻度上）時在左邊浮出提問清單（[TurnList] 的 floating），兩塊都
/// 移開 160 毫秒後收起；滑到清單的某一列或某一條刻度時，清單左邊浮出那一輪的詳情。點刻度或清單的一列跳過去；鍵盤的上下鍵在
/// 刻度間移動、Enter 跳過去。刻度那一排比對話區的六成長時自己捲動（跟著讀到的那一條，上下還有的那一邊淡出），在上面滾
/// 滾輪慢慢捲（0.35 倍）；捲不動時滾輪打開清單並捲動它。觸控的寬螢幕（平板）照網頁端 `(pointer: coarse)` 的刻度大小，點刻度
/// 直接跳（沒有滑過，不浮出清單）。留白不足時由外面指定緊湊版，保留刻度與清單。
class DeskTurnRail extends StatefulWidget {
  const DeskTurnRail({
    super.key,
    required this.model,
    this.compact = false,
    required this.maxHeight,
    required this.onReach,
    required this.onJump,
    required this.onJumpTo,
    required this.onOlder,
    required this.detail,
  });

  final RailModel model;

  /// 只減少刻度左側的空白，不縮小刻度或改變跳轉行為。
  final bool compact;

  /// 刻度那一排最高多高（對話區的六成）。
  final double maxHeight;

  /// 點刻度：跳到整段對話的第幾輪（從 0 算；還沒讀進來的先往前讀到它）。
  final ValueChanged<int> onReach;

  /// 點清單的第幾列；點中途插入的那一則。
  final ValueChanged<int> onJump;
  final ValueChanged<String> onJumpTo;

  /// 清單要更早的一批（往前讀到至少這麼多則你的訊息）。
  final ValueChanged<int> onOlder;

  /// 某一輪的詳情（滑到那一輪時才算）。
  final RailDetail? Function(String key) detail;

  @override
  State<DeskTurnRail> createState() => _DeskTurnRailState();
}

class _DeskTurnRailState extends State<DeskTurnRail> {
  final _ticksScroll = ScrollController();
  final _focus = FocusNode(debugLabel: '跳转点');
  final _list = GlobalKey<TurnListState>();
  final _rows = <int, GlobalKey>{};
  final _card = GlobalKey(debugLabel: 'turn-detail');

  /// 滑鼠在清單的第幾列（-1：滑到還沒讀進來的刻度）；清單收起時清掉。
  final _hover = ValueNotifier<int?>(null);

  var _open = false;
  Timer? _closing;

  /// 滑鼠在刻度那一排、在清單上（兩塊都離開才收起）。
  var _inTicks = false;
  var _inList = false;

  /// 滑鼠指著的那一條刻度（`:hover`）；鍵盤移到的那一條（`:focus-visible`）。
  int? _mouseTick;
  int? _keyTick;

  /// 這一次畫的刻度與它們的位置（點、滑過時照它找是哪一條）。
  List<int> _ticks = const [];
  var _padTop = 0.0;
  var _padLeft = 0.0;
  var _lead = 0.0;
  var _tickHeight = 8.0;

  /// 跟著捲的那一條、捲過了沒有。
  int? _followTick;
  var _followed = false;

  /// 詳情卡的上緣（這一層的座標）與它對著哪一列；還沒量到時先藏著。
  double? _cardTop;
  int? _cardFor;

  /// 正在往前讀到某一輪（點了還沒讀進來的那一輪）：讀到了、跳過去之後收起清單。
  int? _reaching;

  @override
  void initState() {
    super.initState();
    widget.model.addListener(_modelChanged);
    _focus.addListener(_focusChanged);
  }

  @override
  void didUpdateWidget(DeskTurnRail old) {
    super.didUpdateWidget(old);
    if (old.model != widget.model) {
      old.model.removeListener(_modelChanged);
      widget.model.addListener(_modelChanged);
    }
  }

  @override
  void dispose() {
    widget.model.removeListener(_modelChanged);
    _focus.removeListener(_focusChanged);
    _focus.dispose();
    _ticksScroll.dispose();
    _hover.dispose();
    _closing?.cancel();
    super.dispose();
  }

  void _modelChanged() {
    final reaching = widget.model.reaching;
    // 往前讀到了那一輪、跳過去了（或讀不到、放棄了）：跟跳到讀進來的一樣收起清單。
    if (_reaching != null && reaching == null) _hide(now: true);
    _reaching = reaching;
  }

  void _show() {
    _closing?.cancel();
    _closing = null;
    if (!_open) setState(() => _open = true);
  }

  /// 收起（網頁端的 hide：160 毫秒後，滑回來就不收）；跳過去了直接收起。
  void _hide({bool now = false}) {
    _closing?.cancel();
    void close() {
      _closing = null;
      if (!mounted) return;
      setState(() {
        _open = false;
        _cardTop = null;
        _cardFor = null;
      });
      _hover.value = null;
    }

    if (now) {
      close();
    } else {
      _closing = Timer(const Duration(milliseconds: 160), close);
    }
  }

  void _left() {
    if (!_inTicks && !_inList && !_focus.hasFocus) _hide();
  }

  void _syncKeyHover(int tick) {
    final model = widget.model;
    if (tick < 0 || tick >= _ticks.length) return;
    final at = tickAt(_ticks, tick, model.total, model.base);
    _hover.value = at.listed ? at.target - model.base : -1;
  }

  void _focusChanged() {
    if (_focus.hasFocus) {
      final model = widget.model;
      _keyTick ??= readingAt(_ticks, model.base + model.reading);
      _show();
      if (_keyTick != null) _syncKeyHover(_keyTick!);
    } else {
      _keyTick = null;
      _left();
    }
    setState(() {});
  }

  /// 刻度那一排裡的高度是第幾條刻度（不在刻度上時是 null）。
  int? _tickAt(Offset local) {
    if (_ticks.isEmpty || local.dx < _padLeft) return null;
    final y = local.dy + (_ticksScroll.hasClients ? _ticksScroll.offset : 0) - _padTop - _lead;
    if (y < 0) return null;
    final index = (y / _tickHeight).floor();
    return index < _ticks.length ? index : null;
  }

  void _hoverTicks(Offset local) {
    final tick = _tickAt(local);
    if (tick == _mouseTick) return;
    setState(() => _mouseTick = tick);
    if (tick == null) return;
    // 滑到一條刻度：清單裡那一輪跟著亮（還沒列出來的，最上面「读取更早的对话」那一列跟著亮），浮出它的詳情。
    final model = widget.model;
    final at = tickAt(_ticks, tick, model.total, model.base);
    _hover.value = at.listed ? at.target - model.base : -1;
  }

  /// 點了某一條刻度：跳到它那一輪（還沒讀進來的先往前讀到它，讀到了才跳、才收起）。
  void _pick(int tick) {
    final model = widget.model;
    final target = tickAt(_ticks, tick, model.total, model.base).target;
    widget.onReach(target);
    if (target >= model.before) _hide(now: true);
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      _hide(now: true);
      _focus.unfocus();
      return KeyEventResult.handled;
    }
    final current = _keyTick;
    if (current == null || _ticks.isEmpty) return KeyEventResult.ignored;
    if (key == LogicalKeyboardKey.arrowUp || key == LogicalKeyboardKey.arrowDown) {
      final next = (current + (key == LogicalKeyboardKey.arrowUp ? -1 : 1)).clamp(0, _ticks.length - 1);
      setState(() => _keyTick = next);
      _follow(next, instant: true);
      _syncKeyHover(next);
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent &&
        (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter || key == LogicalKeyboardKey.space)) {
      _pick(current);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// 畫面上一個邏輯像素是這裡的多少（電腦上整個畫面放大過）。
  double get _scale {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return 1;
    return (box.localToGlobal(const Offset(100, 0)) - box.localToGlobal(Offset.zero)).dx / 100;
  }

  /// 滾輪：刻度那一排捲得動時慢慢捲它（不打開清單）；捲不動時打開清單並捲動清單（在頂端往上滾就多列一批）。
  void _wheel(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (event) {
      final dy = (event as PointerScrollEvent).scrollDelta.dy / _scale;
      if (_ticksScroll.hasClients && _ticksScroll.position.maxScrollExtent > 0) {
        final position = _ticksScroll.position;
        _ticksScroll.jumpTo((position.pixels + dy * railWheelRate).clamp(0.0, position.maxScrollExtent));
        return;
      }
      _show();
      _list.currentState?.wheel(dy);
    });
  }

  /// 讀到的那一條（鍵盤移到的那一條）留在看得到的地方、離上下緣至少三條；第一次與鍵盤移動時直接捲到，其他時候平滑地捲。
  void _follow(int tick, {bool instant = false}) {
    if (!_ticksScroll.hasClients) return;
    final position = _ticksScroll.position;
    if (position.maxScrollExtent <= 0) return;
    final margin = _tickHeight * railFollowMargin;
    final top = _padTop + _lead + tick * _tickHeight;
    final view = position.pixels;
    final upper = top - margin;
    final lower = top + _tickHeight + margin - position.viewportDimension;
    final target = upper < view
        ? upper
        : lower > view
        ? lower
        : view;
    final clamped = target.clamp(0.0, position.maxScrollExtent);
    if ((clamped - view).abs() < 0.5) return;
    if (_followed && !instant) {
      _ticksScroll.animateTo(clamped, duration: const Duration(milliseconds: 220), curve: tapEase);
    } else {
      _ticksScroll.jumpTo(clamped);
    }
  }

  /// 詳情卡對齊滑到的那一列（上緣往上 6），整張留在視窗裡（上下至少 8）；那一列在清單外面（從刻度滑過來的）時先捲進來。
  void _placeCard({bool scroll = true}) {
    if (!mounted) return;
    final hover = _hover.value;
    if (hover == null || hover < 0 || !_open) return;
    if (scroll) _list.currentState?.reveal(hover);
    final row = _rows[hover]?.currentContext?.findRenderObject();
    final card = _card.currentContext?.findRenderObject();
    final self = context.findRenderObject();
    if (row is! RenderBox || card is! RenderBox || self is! RenderBox) return;
    if (!row.attached || !card.hasSize || !self.hasSize) return;
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final view = View.of(context);
    final windowHeight = view.physicalSize.height / view.devicePixelRatio;
    final rowTop = self.globalToLocal(row.localToGlobal(Offset.zero)).dy;
    final top = self.globalToLocal(Offset.zero).dy + 8 * px;
    final bottom = self.globalToLocal(Offset(0, windowHeight)).dy - 8 * px;
    final next = math.max(top, math.min(rowTop - 6 * px, bottom - card.size.height));
    if (_cardFor == hover && _cardTop != null && (_cardTop! - next).abs() < 0.5) return;
    setState(() {
      _cardTop = next;
      _cardFor = hover;
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.model, _hover]),
    builder: (context, _) {
      final c = TapTheme.colorsOf(context);
      final touch = UiScale.touchOf(context);
      final px = touch ? 1.0 : desktopPx;
      final media = MediaQuery.sizeOf(context);
      final model = widget.model;
      final total = model.total;
      final base = model.base;
      final ticks = _ticks = buckets(total, railMaxTicks);
      final active = readingAt(ticks, base + model.reading);
      final hover = _hover.value;
      final hoverTick = hover != null && hover >= 0 ? readingAt(ticks, base + hover) : null;
      // 刻度那一排（`.turn-ticks`）：電腦上 8 0 8 12 的內距、一條 26×8；觸控 10 3 10 14、一條 7 高（`(pointer: coarse)`）。
      _padTop = (touch ? 10 : 8) * px;
      _padLeft = (touch ? 14 : (widget.compact ? 0 : 12)) * px;
      _tickHeight = (touch ? 7 : 8) * px;
      // 不知道前面還有幾輪（舊的快取）：最上面一小段虛線（2 高、下面隔 6）。
      final unknown = model.more && model.earlier == null;
      final lead = _lead = unknown ? 8 * px : 0.0;
      final width = _padLeft + (touch ? 15 : 26 * px);
      final height = _padTop * 2 + lead + ticks.length * _tickHeight;
      final shown = math.min(height, widget.maxHeight);
      final focusTick = _focus.hasFocus ? _keyTick : null;
      final follow = focusTick ?? active;
      if (follow != _followTick) {
        _followTick = follow;
        final instant = focusTick != null;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _follow(follow, instant: instant);
          _followed = true;
        });
      }
      final column = Padding(
        padding: EdgeInsets.fromLTRB(_padLeft, _padTop, (touch ? 3 : 0) * px, _padTop),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (unknown)
              Padding(
                padding: EdgeInsets.fromLTRB(0, 0, 4 * px, 6 * px),
                child: _Dash(width: 10 * px, unit: px, color: c.fg.withValues(alpha: 0.22)),
              ),
            for (final (index, round) in ticks.indexed)
              _DeskTick(
                key: ValueKey(round),
                touch: touch,
                listed: tickAt(ticks, index, total, base).listed,
                active: index == active,
                mouse: index == _mouseTick,
                lit: index == hoverTick,
                focused: index == focusTick,
              ),
          ],
        ),
      );
      final overflow = height > widget.maxHeight;
      final ticksBox = SizedBox(
        width: width,
        height: shown,
        child: overflow
            ? _Fade(
                scroll: _ticksScroll,
                unit: px,
                child: SingleChildScrollView(
                  controller: _ticksScroll,
                  physics: const NeverScrollableScrollPhysics(),
                  child: column,
                ),
              )
            : column,
      );
      // 每一條刻度的名稱（網頁端每一條是一顆按鈕）：第幾輪、提問的開頭；還沒讀進來的寫明點了會先讀進來。
      String tickLabel(int index) {
        final at = tickAt(ticks, index, total, base);
        if (!at.listed) return '第 ${at.target + 1} 轮（还没读进来，点一下读取并跳过去）';
        final text = model.prompts[at.target - base].text;
        final head = text.length > 60 ? text.substring(0, 60) : text;
        return at.target < model.before ? '第 ${at.target + 1} 轮：$head（还没读进来，点一下读取并跳过去）' : '第 ${at.target + 1} 轮：$head';
      }

      // 外層不掛名稱（iOS 把有名稱的容器當成一個元素，裡面的刻度點不到）；每一條刻度各有名稱。
      final rail = Semantics(
        container: true,
        explicitChildNodes: true,
        child: Focus(
          focusNode: _focus,
          onKeyEvent: _key,
          child: MouseRegion(
            cursor: _mouseTick != null ? SystemMouseCursors.click : MouseCursor.defer,
            onEnter: (event) {
              _inTicks = true;
              if (!touch) _show();
              _hoverTicks(event.localPosition);
            },
            onHover: (event) => _hoverTicks(event.localPosition),
            onExit: (_) {
              _inTicks = false;
              if (_mouseTick != null) setState(() => _mouseTick = null);
              _left();
            },
            child: Listener(
              onPointerSignal: touch ? null : _wheel,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                excludeFromSemantics: true,
                onTapUp: (details) {
                  final tick = _tickAt(details.localPosition);
                  if (tick != null) _pick(tick);
                },
                child: Stack(
                  children: [
                    ticksBox,
                    // 無障礙：每一條刻度一個節點（照位置疊在刻度上，畫的是底下那一排；節點本身不接指標）。
                    Positioned.fill(
                      child: _TickNodes(
                        count: ticks.length,
                        top: _padTop + lead,
                        height: _tickHeight,
                        scroll: overflow ? _ticksScroll : null,
                        label: tickLabel,
                        onTap: _pick,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      return LayoutBuilder(
        builder: (context, box) {
          // 依實際可用寬度計算清單與詳情卡寬度，防止窄窗或三欄並排時向左溢出。
          final avail = box.maxWidth.isFinite ? box.maxWidth : media.width;
          final edge = 8 * px;
          final listRight = (touch ? 0 : 6 * px) + width - 4 * px;
          final maxList = math.max(160 * px, avail - listRight - edge);
          final listWidth = math.min(320 * px, math.min(avail * 0.56, maxList));
          final detailRight = listRight + listWidth + 8 * px;
          final detailRoom = avail - detailRight - edge;
          final showDetail = detailRoom >= 180 * px;
          final detailWidth = math.min(340 * px, detailRoom);
          final children = <Widget>[
            Positioned(
              right: touch ? 0 : 6 * px,
              top: 0,
              bottom: 0,
              child: Center(child: rail),
            ),
          ];
          if (_open && !touch) {
            // 提問清單（`.turn-list`）：刻度左邊（右緣疊進刻度那一排 4），上下對著刻度的中間；
            // 出現時從右邊 6 淡入（140ms）。
            children.add(
              Positioned(
                right: listRight,
                top: 0,
                bottom: 0,
                child: Center(
                  child: MouseRegion(
                    onEnter: (_) {
                      _inList = true;
                      _show();
                    },
                    onExit: (_) {
                      _inList = false;
                      _left();
                    },
                    child: TweenAnimationBuilder<double>(
                      tween: Tween(begin: 0, end: 1),
                      duration: TapMotion.fast,
                      curve: tapEase,
                      // 主題寫了 --panel-backdrop 時清單後面是毛玻璃（`.turn-list`），淡入改在毛玻璃裡面（見 PanelBackdrop）。
                      builder: (context, t, child) => Opacity(
                        opacity: panelGlass(context) ? 1 : t,
                        child: Transform.translate(
                          offset: Offset(6 * px * (1 - t), 0),
                          child: PanelBackdrop(
                            borderRadius: BorderRadius.circular(TapSizes.radiusLg * px),
                            opacity: t,
                            child: child!,
                          ),
                        ),
                      ),
                      child: Container(
                        width: listWidth,
                        constraints: BoxConstraints(maxHeight: math.min(media.height * 0.6, 480 * px)),
                        clipBehavior: Clip.antiAlias,
                        // 底照 --panel-bg（主題包可以是漸層、圖檔或半透明，見 ui/theme_surface.dart）。
                        decoration: surfaceDecoration(
                          context,
                          paint: ThemePaints.of(context).panel,
                          color: c.panelBg,
                          border: Border.all(color: c.border, width: px),
                          borderRadius: BorderRadius.circular(TapSizes.radiusLg * px),
                          boxShadow: TapTheme.of(context).shadows.shadowFloat,
                          inset: TapTheme.of(context).shadows.floatInset,
                        ),
                        child: TurnList(
                          key: _list,
                          model: model,
                          floating: true,
                          hover: _hover,
                          rows: _rows,
                          onHover: (index) => _hover.value = index,
                          onCentered: () => _placeCard(scroll: false),
                          onJump: (index) {
                            widget.onJump(index);
                            if (index >= model.lead) _hide(now: true);
                          },
                          onJumpTo: (key) {
                            widget.onJumpTo(key);
                            _hide(now: true);
                          },
                          onOlder: widget.onOlder,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
            // 那一輪的詳情（`.turn-detail`）：清單左邊 8、對齊滑到／鍵盤選中的那一列；空間不足時優雅收起不溢出。
            if (showDetail && hover != null && hover >= 0 && hover < model.prompts.length) {
              final prompt = model.prompts[hover];
              WidgetsBinding.instance.addPostFrameCallback((_) => _placeCard());
              children.add(
                Positioned(
                  right: detailRight,
                  top: _cardTop ?? 0,
                  child: IgnorePointer(
                    child: Visibility.maintain(
                      visible: _cardTop != null,
                      child: _DeskDetail(
                        key: _card,
                        prompt: prompt,
                        number: base + hover + 1,
                        info: widget.detail(prompt.key),
                        width: detailWidth,
                      ),
                    ),
                  ),
                ),
              );
            }
          }
          return Stack(clipBehavior: Clip.none, children: children);
        },
      );
    },
  );
}

/// 電腦上的一條刻度（`.turn-tick::after`）：讀進來的是 2 高的實線，還沒列出來的是虛線；讀到的那條 16 寬、78% 的字色，滑過的
/// 16 寬、55%（讀到的又滑過是 100%），鍵盤移到的 16 寬、品牌色；其他 10 寬、20%。寬度與顏色 160ms 變過去。觸控（寬螢幕）
/// 照 `(pointer: coarse)`：7 高、橫線 7 寬，讀到的 12 寬。
class _DeskTick extends StatelessWidget {
  const _DeskTick({
    super.key,
    required this.touch,
    required this.listed,
    required this.active,
    required this.mouse,
    required this.lit,
    required this.focused,
  });

  final bool touch;
  final bool listed;
  final bool active;

  /// 滑鼠指著這一條（`:hover`）；清單裡滑到它那一輪（`.is-hover`）；鍵盤移到這一條（`:focus-visible`）。
  final bool mouse;
  final bool lit;
  final bool focused;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = touch ? 1.0 : desktopPx;
    final hovered = mouse || lit;
    final double width = touch ? (active ? 12 : 7) : (active || hovered || focused ? 16 : 10) * px;
    final Color color = focused
        ? c.brandFill
        : !listed
        ? c.fg.withValues(alpha: hovered ? 0.55 : 0.24)
        : active && hovered
        ? c.fg
        : hovered
        ? c.fg.withValues(alpha: 0.55)
        : c.fg.withValues(alpha: active ? 0.78 : 0.2);
    final line = listed || focused
        ? AnimatedContainer(
            duration: TapMotion.fast,
            curve: tapEase,
            width: width,
            height: 2 * px,
            decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(px)),
          )
        : TweenAnimationBuilder<double>(
            tween: Tween(end: width),
            duration: TapMotion.fast,
            curve: tapEase,
            builder: (context, width, _) => _Dash(width: width, unit: px, color: color),
          );
    return SizedBox(
      width: touch ? null : 26 * px,
      height: (touch ? 7 : 8) * px,
      child: Padding(
        padding: EdgeInsets.only(right: touch ? 0 : 4 * px),
        child: Align(alignment: Alignment.centerRight, widthFactor: touch ? 1 : null, child: line),
      ),
    );
  }
}

/// 刻度的無障礙節點：每一條一個按鈕（名稱寫第幾輪與提問的開頭），疊在刻度上。刻度那一排捲動時跟著捲。
class _TickNodes extends StatelessWidget {
  const _TickNodes({
    required this.count,
    required this.top,
    required this.height,
    required this.scroll,
    required this.label,
    required this.onTap,
  });

  final int count;
  final double top;
  final double height;
  final ScrollController? scroll;
  final String Function(int index) label;
  final ValueChanged<int> onTap;

  @override
  Widget build(BuildContext context) {
    Widget nodes(double offset) => Stack(
      clipBehavior: Clip.hardEdge,
      children: [
        for (var index = 0; index < count; index++)
          Positioned(
            left: 0,
            right: 0,
            top: top + index * height - offset,
            height: height,
            child: Semantics(
              container: true,
              button: true,
              label: label(index),
              onTap: () => onTap(index),
              child: const SizedBox.expand(),
            ),
          ),
      ],
    );
    final scroll = this.scroll;
    if (scroll == null) return nodes(0);
    return ListenableBuilder(listenable: scroll, builder: (context, _) => nodes(scroll.hasClients ? scroll.offset : 0));
  }
}

/// 某一輪的詳情（`.turn-detail`）：第幾輪與時刻、提問（最多八行）、中途插入的話（最多三條）、最後回答的開頭（最多四行，上面
/// 一條接縫）、工作多久、用了幾次工具、改了幾行與花費。寬 min(340, 56vw)，10 12 11 的內距、圓角 12、浮起的陰影。
class _DeskDetail extends StatelessWidget {
  const _DeskDetail({super.key, required this.prompt, required this.number, required this.info, required this.width});

  final RailPrompt prompt;
  final int number;
  final RailDetail? info;
  final double width;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final info = this.info;
    // 13u、行高 1.5；第幾輪與數字那兩行 11.5u（等寬數字）。
    const body = 12.0714;
    const small = 10.6786;
    final smallStyle = TapText.sans(
      small,
      height: small * 1.5,
      color: c.mutedFg,
    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    final stats = [
      if (info != null) ...[
        if (info.live) '进行中' else if ((info.ms ?? 0) > 0) '工作了 ${duration(info.ms!)}',
        if (info.tools > 0) '${info.tools} 次工具',
        if ((info.added ?? 0) > 0 || (info.removed ?? 0) > 0) '+${info.added ?? 0} −${info.removed ?? 0}',
        if ((info.cost ?? 0) > 0) formatUsd(info.cost!),
      ],
    ];
    final text = prompt.text.length > 1200 ? prompt.text.substring(0, 1200) : prompt.text;
    // 底照 --panel-bg，主題寫了 --panel-backdrop 時後面是毛玻璃（`.turn-detail`，見 ui/theme_surface.dart）。
    return GlassContainer(
      width: width,
      padding: EdgeInsets.fromLTRB(12 * px, 10 * px, 12 * px, 11 * px),
      decoration: surfaceDecoration(
        context,
        paint: ThemePaints.of(context).panel,
        color: c.panelBg,
        border: Border.all(color: c.border, width: px),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * px),
        boxShadow: TapTheme.of(context).shadows.shadowFloat,
        inset: TapTheme.of(context).shadows.floatInset,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: EdgeInsets.only(bottom: 4 * px),
            child: Text(['第 $number 轮', if (prompt.at != null) clock(prompt.at!)].join(' · '), style: smallStyle),
          ),
          Text(
            text.trim(),
            maxLines: 8,
            overflow: TextOverflow.ellipsis,
            style: TapText.sans(body, height: body * 1.5, color: c.fg),
          ),
          if (prompt.inserts.isNotEmpty)
            Container(
              margin: EdgeInsets.only(top: 6 * px),
              padding: EdgeInsets.only(left: 9 * px),
              decoration: BoxDecoration(
                border: Border(
                  left: BorderSide(color: c.border, width: px),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final line in [
                    for (final sub in prompt.inserts.take(3)) railText(sub.text, limit: 160),
                    if (prompt.inserts.length > 3) '还有 ${prompt.inserts.length - 3} 条中途插入',
                  ])
                    Text(
                      line,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.6071, height: 11.6071 * 1.5, color: c.fg2),
                    ),
                ],
              ),
            ),
          if (info?.reply case final reply? when reply.isNotEmpty)
            Container(
              margin: EdgeInsets.only(top: 8 * px),
              padding: EdgeInsets.only(top: 8 * px),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: c.border, width: px),
                ),
              ),
              child: Text(
                reply,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(body, height: body * 1.5, color: c.fg2),
              ),
            ),
          if (stats.isNotEmpty)
            Padding(
              padding: EdgeInsets.only(top: 6 * px),
              child: Text(stats.join(' · '), style: smallStyle),
            ),
        ],
      ),
    );
  }
}
