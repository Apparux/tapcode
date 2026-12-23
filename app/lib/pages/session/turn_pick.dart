// 手機上長按跳轉點打開的清單（web/src/turnPick.ts、TurnRail.tsx 的 PickPanel 與 turnRail.css 的 `.turn-pick*`）：
// - 按住刻度 260 毫秒（手指沒動），刻度左邊浮出每一輪一列的清單，按住的那條刻度那一輪對著手指；
// - 手指上下滑，游標（一條底色）滑到手指高度的那一列，碰到清單上下緣時清單跟著捲；
// - 游標在同一列停 550 毫秒，才浮出那一輪的詳情（在那一列上面，放不下才放下面）；
// - 放開跳到游標那一輪。游標沒動過、也還沒浮出詳情就放開，只是關掉；往左拖遠了（超過畫面寬度一半）放開是取消；
//   最上面「读取更早的对话」那一列放開是讀更早的對話。清單不接觸控（手指一直在刻度上）。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../logic/format.dart' show clock;
import '../../logic/transcript.dart' show duration;
import '../../logic/turn_rail.dart';
import '../../logic/usage.dart' show formatUsd;
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/controls.dart' show Spinner;
import '../../ui/theme_surface.dart';
import 'turn_rail.dart' show RailModel;

/// 清單的狀態：游標在哪一輪（-1 是最上面「读取更早的对话」那一列）、放開時做什麼。
enum PickMode { pick, cancel, older }

/// [moved]：游標離開過一開始那一列；沒離開過、也沒浮出詳情，放開只是關掉。[detail]：游標在這一列停夠久了。
typedef RailPick = ({int index, PickMode mode, bool moved, bool detail});

/// 刻度與清單之間的聯絡：刻度收到長按、移動、放開時交給清單（[TurnPickLayer]）；清單打開時刻度換成按住的樣子。
class TurnPickHandle extends ChangeNotifier {
  RailPick? _pick;
  _TurnPickLayerState? _layer;

  /// 清單開著時的游標（刻度照它畫游標那一條）。
  RailPick? get pick => _pick;

  void start(Offset global, int row) => _layer?._start(global, row);
  void move(Offset global) => _layer?._move(global);
  void end() => _layer?._end();
  void cancel() => _layer?._close();

  void _set(RailPick? pick) {
    if (pick == _pick) return;
    _pick = pick;
    notifyListeners();
  }
}

/// 一列的高（40u）與捲動區的內距。
const _row = 40 * 13 / 14;
const _pad = 4.0;

/// 底下的提示（內距 7 8、一行 16.7、上面一條接縫）；加上清單框（上下各 1）是捲動區以外的高度。
const _hint = 7 + 16.7143 + 8 + 1;
const _chrome = 2 + _hint;

/// 網頁端每一幀（60Hz）捲的量照這個時間換算：螢幕更新率高時一樣快，只是更平滑。
const _frame = Duration(microseconds: 16667);

/// 長按刻度打開的清單與詳情：蓋住整個對話區（不接觸控），清單在刻度左邊（離右邊 34）。
class TurnPickLayer extends StatefulWidget {
  const TurnPickLayer({
    super.key,
    required this.handle,
    required this.model,
    required this.detail,
    required this.onPick,
    required this.onOlder,
  });

  final TurnPickHandle handle;
  final RailModel model;

  /// 某一輪的詳情（停住時才算）。
  final RailDetail? Function(String key) detail;

  /// 放開跳到第幾輪（清單的第幾列）；放開讀更早的對話。
  final ValueChanged<int> onPick;
  final VoidCallback onOlder;

  @override
  State<TurnPickLayer> createState() => _TurnPickLayerState();
}

class _TurnPickLayerState extends State<TurnPickLayer> with SingleTickerProviderStateMixin {
  RailPick? _pick;

  /// 手指現在的位置（對話區裡的座標；[_screenX] 是畫面上的橫坐標）、打開時的位置；打開之後手指動過了沒（沒動過
  /// 之前碰到上下緣不捲）。
  var _finger = Offset.zero;
  var _screenX = 0.0;
  var _origin = Offset.zero;
  var _stirred = false;
  var _initial = 0;

  /// 清單的上緣、高度，捲動區捲了多少。
  var _top = 0.0;
  var _height = 0.0;
  var _scroll = 0.0;

  /// 游標換列時滑過去；剛打開時直接放好。
  var _instant = true;
  Timer? _dwell;
  late final Ticker _roll = createTicker(_rollFrame);
  Duration? _rolled;

  @override
  void initState() {
    super.initState();
    widget.handle._layer = this;
    widget.model.addListener(_changed);
  }

  @override
  void didUpdateWidget(TurnPickLayer old) {
    super.didUpdateWidget(old);
    if (old.handle != widget.handle) {
      old.handle._layer = null;
      widget.handle._layer = this;
    }
    if (old.model != widget.model) {
      old.model.removeListener(_changed);
      widget.model.addListener(_changed);
    }
  }

  @override
  void dispose() {
    if (widget.handle._layer == this) widget.handle._layer = null;
    widget.model.removeListener(_changed);
    _dwell?.cancel();
    _roll.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted && _pick != null) setState(() {});
  }

  /// 清單最上面有「读取更早的对话」那一列（前面還有沒讀進來的）。
  bool get _more => widget.model.listMore;

  /// 第幾列（-1 是「读取更早的对话」）在捲動內容裡的上緣。
  double _rowTop(int index) => _pad + (index + (_more ? 1 : 0)) * _row;

  int get _rows => widget.model.prompts.length + (_more ? 1 : 0);
  double get _content => _pad * 2 + _rows * _row;

  /// 捲動區在對話區裡的上下緣。照網頁端算（捲動區的 offsetTop 是 0，從清單框的外緣算起，比畫出來的高 1）：
  /// 手指對著哪一列、詳情放在哪裡都跟網頁端一樣。
  double get _viewTop => _top;
  double get _viewBottom => _top + _height - _chrome;

  Size get _area => (context.findRenderObject() as RenderBox?)?.size ?? Size.zero;

  Offset _local(Offset global) => (context.findRenderObject() as RenderBox?)?.globalToLocal(global) ?? global;

  /// 手指高度（捲動內容的座標）是哪一列：比第一列上面算第一列，比最後一列下面算最後一列。
  int _rowAtY(double y) {
    final first = _more ? -1 : 0;
    final at = ((y - _pad) / _row).floor() + first;
    return at.clamp(first, widget.model.prompts.length - 1);
  }

  void _start(Offset global, int row) {
    final prompts = widget.model.prompts;
    if (prompts.isEmpty) return;
    final area = _area;
    _finger = _origin = _local(global);
    _screenX = global.dx;
    _stirred = false;
    _initial = row.clamp(0, prompts.length - 1);
    // 一開始那一輪對著手指；清單碰到對話區上下緣時，手指對著的那一列才是一開始的游標。位置與高度跟網頁端一樣取整數。
    final place = placePanel(
      finger: _finger.dy,
      area: area.height,
      offset: 0,
      chrome: _chrome,
      content: _content,
      center: _rowTop(_initial) + _row / 2,
      row: _row,
    );
    _top = place.top.roundToDouble();
    _height = place.height.roundToDouble();
    _scroll = place.scroll;
    _initial = _rowAtY(_finger.dy - _viewTop + _scroll);
    HapticFeedback.lightImpact();
    _instant = true;
    _setCursor(_initial, _initial < 0 ? PickMode.older : PickMode.pick, initial: true);
  }

  void _move(Offset global) {
    if (_pick == null) return;
    _finger = _local(global);
    _screenX = global.dx;
    if (!_stirred && (_finger - _origin).distance > 8) _stirred = true;
    _track();
    if (_stirred && !_roll.isActive) {
      _rolled = null;
      _roll.start();
    }
  }

  void _end() {
    final done = _pick;
    _close();
    if (done == null) return;
    if (done.mode == PickMode.older) {
      widget.onOlder();
    } else if (done.mode == PickMode.pick && (done.moved || done.detail)) {
      widget.onPick(done.index);
    }
  }

  void _close() {
    _dwell?.cancel();
    if (_roll.isActive) _roll.stop();
    if (_pick == null) return;
    setState(() => _pick = null);
    widget.handle._set(null);
  }

  /// 手指的位置換成游標：往左拖遠了是取消，其他時候是手指高度的那一列。
  void _track() {
    final current = _pick;
    if (current == null) return;
    if (widget.model.prompts.isEmpty) return _close();
    final width = MediaQuery.sizeOf(context).width;
    if (width - _screenX > width * railPickCancelShare) {
      _setCursor(current.index, PickMode.cancel);
      return;
    }
    final row = _rowAtY(_finger.dy - _viewTop + _scroll);
    _setCursor(row, row < 0 ? PickMode.older : PickMode.pick);
  }

  /// 換游標：換了列就收起詳情、重新計時。
  void _setCursor(int index, PickMode mode, {bool initial = false}) {
    final current = _pick;
    if (!initial && current != null && current.index == index && current.mode == mode) return;
    if (!initial && current != null && mode != current.mode && mode != PickMode.pick) HapticFeedback.selectionClick();
    final next = (
      index: index,
      mode: mode,
      moved: !initial && ((current?.moved ?? false) || index != _initial),
      detail: false,
    );
    setState(() {
      _pick = next;
      _instant = initial;
    });
    widget.handle._set(next);
    _dwell?.cancel();
    if (mode != PickMode.pick) return;
    _dwell = Timer(railPickDwell, () {
      final now = _pick;
      if (!mounted || now == null || now.index != index || now.mode != PickMode.pick) return;
      final shown = (index: now.index, mode: now.mode, moved: now.moved, detail: true);
      setState(() => _pick = shown);
      widget.handle._set(shown);
    });
  }

  /// 手指在捲動區上下緣附近：每一幀捲一點，游標跟著換，捲到底或手指離開邊緣就停。捲的量照這一幀經過的時間換算
  /// （網頁端一幀 1/60 秒）。
  void _rollFrame(Duration elapsed) {
    final current = _pick;
    if (current == null || current.mode == PickMode.cancel) {
      _roll.stop();
      return;
    }
    final last = _rolled;
    _rolled = elapsed;
    final frames = last == null ? 1.0 : ((elapsed - last).inMicroseconds / _frame.inMicroseconds).clamp(0.0, 3.0);
    final speed = edgeSpeed(_finger.dy, _viewTop, _viewBottom);
    final max = math.max(0.0, _content - (_viewBottom - _viewTop));
    final next = (_scroll + speed * frames).clamp(0.0, max);
    if (speed == 0 || next == _scroll) {
      _roll.stop();
      return;
    }
    setState(() => _scroll = next);
    _track();
  }

  @override
  Widget build(BuildContext context) {
    final pick = _pick;
    if (pick == null) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, box) {
        final width = math.max(160.0, math.min(320.0, box.maxWidth - 56));
        final model = widget.model;
        final prompts = model.prompts;
        final row = pick.index >= 0 && pick.index < prompts.length ? prompts[pick.index] : null;
        final info = pick.detail && row != null ? widget.detail(row.key) : null;
        // 不接觸控、不進無障礙語意（網頁端的 pointer-events: none 與 aria-hidden）。
        return IgnorePointer(
          child: ExcludeSemantics(
            child: Stack(
              children: [
                Positioned(
                  right: 34,
                  top: _top,
                  width: width,
                  height: _height,
                  child: _Panel(
                    model: model,
                    pick: pick,
                    more: _more,
                    scroll: _scroll,
                    rowTop: _rowTop,
                    instant: _instant,
                  ),
                ),
                if (pick.detail && row != null)
                  Positioned.fill(
                    child: CustomSingleChildLayout(
                      delegate: _DetailPlace(rowTop: _viewTop + _rowTop(pick.index) - _scroll, right: 40),
                      child: SizedBox(
                        width: math.max(160.0, math.min(308.0, box.maxWidth - 68)),
                        child: _Detail(
                          prompt: row,
                          number: model.base + pick.index + 1,
                          info: info,
                          current: pick.index == model.reading,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 清單（`.turn-pick`）：浮起面、細邊、浮起的陰影，打開時從右邊 10 滑進來、從 97% 放大；捲動區上下還有沒露出來的
/// 列時那一邊淡出（22）；底下一行寫著放開會怎樣。
class _Panel extends StatelessWidget {
  const _Panel({
    required this.model,
    required this.pick,
    required this.more,
    required this.scroll,
    required this.rowTop,
    required this.instant,
  });

  final RailModel model;
  final RailPick pick;
  final bool more;
  final double scroll;
  final double Function(int index) rowTop;
  final bool instant;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final prompts = model.prompts;
    final base = model.base;
    final cancel = pick.mode == PickMode.cancel;
    final armed = pick.moved || pick.detail;
    final hint = switch (pick.mode) {
      PickMode.cancel => '松手取消',
      PickMode.older => model.listBusy ? '正在读取更早的对话…' : '松手读取更早的对话',
      PickMode.pick => armed ? '松手跳到第 ${base + pick.index + 1} 轮' : '上下滑动选择一轮，停住查看详情',
    };
    final meta = TapText.sans(10.6786, color: c.mutedFg).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    final metaLine = _strut(10.6786);
    final list = SizedBox(
      height: rowTop(prompts.length) + _pad,
      child: Stack(
        children: [
          // 游標：一條底色，換列時滑過去。照網頁端放在那一列的 offsetTop、offsetHeight（取整數）。
          AnimatedPositioned(
            duration: instant ? Duration.zero : const Duration(milliseconds: 110),
            curve: tapEase,
            left: _pad,
            right: _pad,
            top: rowTop(pick.index).roundToDouble(),
            height: _row.roundToDouble(),
            child: AnimatedOpacity(
              duration: TapMotion.fast,
              opacity: cancel ? 0 : 1,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: c.brand.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * 9 / 8),
                  border: Border.all(color: c.brand.withValues(alpha: 0.26)),
                ),
              ),
            ),
          ),
          if (more)
            Positioned(
              left: _pad,
              right: _pad,
              top: rowTop(-1),
              height: _row,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                spacing: 6,
                children: [
                  if (model.listBusy) Spinner(size: 13, color: c.mutedFg),
                  Text(
                    model.listBusy ? '正在读取更早的对话…' : '读取更早的对话',
                    strutStyle: _strut(11.6071),
                    style: TapText.sans(11.6071, color: c.mutedFg),
                  ),
                ],
              ),
            ),
          for (var index = 0; index < prompts.length; index++)
            Positioned(
              left: _pad,
              right: _pad,
              top: rowTop(index),
              height: _row,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(6, 0, 10, 0),
                child: Row(
                  spacing: 10,
                  children: [
                    // 第幾輪（`.turn-pick-n`）：至少 2.4 個字寬、靠右；讀到的那一列跟著整列加粗。
                    ConstrainedBox(
                      constraints: const BoxConstraints(minWidth: 10.6786 * 2.4),
                      child: Text(
                        '${base + index + 1}',
                        textAlign: TextAlign.right,
                        strutStyle: metaLine,
                        style: meta.copyWith(fontWeight: index == model.reading ? FontWeight.w600 : null),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        railText(prompts[index].text, limit: 160),
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        strutStyle: _strut(13),
                        style: TapText.sans(
                          13,
                          weight: index == model.reading ? FontWeight.w600 : FontWeight.w400,
                          color: index == model.reading ? c.fg : c.fg2,
                        ),
                      ),
                    ),
                    Text(
                      index == model.reading
                          ? '当前'
                          : prompts[index].at == null
                          ? ''
                          : clock(prompts[index].at!),
                      strutStyle: metaLine,
                      style: index == model.reading ? meta.copyWith(color: c.brand, fontWeight: tapWeight(FontWeight.w500)) : meta,
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
    final view = LayoutBuilder(
      builder: (context, box) {
        final up = scroll > 1;
        final down = scroll < rowTop(prompts.length) + _pad - box.maxHeight - 1;
        final clipped = ClipRect(
          child: OverflowBox(
            alignment: Alignment.topCenter,
            maxHeight: double.infinity,
            child: Transform.translate(offset: Offset(0, -scroll), child: list),
          ),
        );
        // 一直包著遮罩（不淡出時整片不透明）：包與不包之間換的時候裡面會重建，滑到一半的游標直接跳過去。
        return ShaderMask(
          blendMode: BlendMode.dstIn,
          shaderCallback: (bounds) {
            final edge = 22 / math.max(1, bounds.height);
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
          child: clipped,
        );
      },
    );
    // 底照 --panel-bg（主題包可以是漸層、圖檔或半透明，見 ui/theme_surface.dart）。
    final panel = Container(
      decoration: surfaceDecoration(
        context,
        paint: ThemePaints.of(context).panel,
        color: c.panelBg,
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * 14 / 12),
        boxShadow: TapTheme.of(context).shadows.shadowFloat,
        inset: TapTheme.of(context).shadows.floatInset,
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: AnimatedOpacity(duration: TapMotion.fast, opacity: cancel ? 0.45 : 1, child: view),
          ),
          // 固定照網頁端的高（Flutter 的行高會取整數，一行 17）：捲動區的高度、手指對著哪一列才跟網頁端一樣。
          Container(
            height: _hint,
            padding: const EdgeInsets.fromLTRB(12, 7, 12, 8),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: c.border)),
            ),
            child: Text(
              hint,
              textAlign: TextAlign.center,
              maxLines: 1,
              strutStyle: _strut(11.1429),
              style: TapText.sans(
                11.1429,
                weight: cancel || armed || pick.mode == PickMode.older ? FontWeight.w500 : FontWeight.w400,
                color: cancel
                    ? c.destructive
                    : armed || pick.mode == PickMode.older
                    ? c.fg
                    : c.mutedFg,
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ),
        ],
      ),
    );
    // 打開時從右邊 10 滑進來、從 97% 放大（turn-pick-in TapMotion.fast）。主題寫了 --panel-backdrop 時後面是毛玻璃
    // （`.turn-pick`）；淡入放在毛玻璃裡面（見 PanelBackdrop）。
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: TapMotion.fast,
      curve: tapEase,
      child: panel,
      builder: (context, t, child) => Opacity(
        opacity: panelGlass(context) ? 1 : t,
        child: Transform.translate(
          offset: Offset(10 * (1 - t), 0),
          child: Transform.scale(
            scale: 0.97 + 0.03 * t,
            alignment: Alignment.centerRight,
            child: PanelBackdrop(
              borderRadius: BorderRadius.circular(TapSizes.radiusLg * 14 / 12),
              opacity: t,
              child: child!,
            ),
          ),
        ),
      ),
    );
  }
}

/// 詳情放在游標那一列上面（手指與手在下面，會擋住）；上面放不下才放下面；離右邊 [right]。
class _DetailPlace extends SingleChildLayoutDelegate {
  _DetailPlace({required this.rowTop, required this.right});

  final double rowTop;
  final double right;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) => constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size child) {
    final above = rowTop - 6 - child.height;
    final y = above >= railPickMargin
        ? above
        : math.min(rowTop + _row + 6, size.height - child.height - railPickMargin);
    return Offset(size.width - right - child.width, math.max(railPickMargin, y).roundToDouble());
  }

  @override
  bool shouldRelayout(_DetailPlace old) => old.rowTop != rowTop || old.right != right;
}

/// 某一輪的詳情（`.turn-pick-detail`）：第幾輪與時刻、提問（最多五行）、中途插入的話、最後回答的開頭（最多三行）、
/// 工作多久、用了幾次工具、改了幾行與花費。浮起面、深一點的陰影，出現時從下面 4 浮上來。
class _Detail extends StatelessWidget {
  const _Detail({required this.prompt, required this.number, required this.info, required this.current});

  final RailPrompt prompt;
  final int number;
  final RailDetail? info;
  final bool current;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final info = this.info;
    final small = TapText.sans(10.6786, color: c.mutedFg).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    final smallLine = _strut(10.6786);
    final stats = [
      if (info != null) ...[
        if (info.live) '进行中' else if ((info.ms ?? 0) > 0) '工作了 ${duration(info.ms!)}',
        if (info.tools > 0) '${info.tools} 次工具',
        if ((info.added ?? 0) > 0 || (info.removed ?? 0) > 0) '+${info.added ?? 0} −${info.removed ?? 0}',
        if ((info.cost ?? 0) > 0) formatUsd(info.cost!),
      ],
    ];
    // 底照 --panel-bg（主題包可以是漸層、圖檔或半透明，見 ui/theme_surface.dart）。
    final card = Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 11),
      decoration: surfaceDecoration(
        context,
        paint: ThemePaints.of(context).panel,
        color: c.panelBg,
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * 14 / 12),
        boxShadow: TapTheme.of(context).shadows.shadowOverlay,
        inset: TapTheme.of(context).shadows.overlayInset,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(
              ['第 $number 轮', if (prompt.at != null) clock(prompt.at!), if (current) '当前位置'].join(' · '),
              strutStyle: smallLine,
              style: small,
            ),
          ),
          Text(
            prompt.text.length > 1200 ? prompt.text.substring(0, 1200).trim() : prompt.text.trim(),
            maxLines: 5,
            overflow: TextOverflow.ellipsis,
            strutStyle: _strut(12.5357),
            style: TapText.sans(12.5357, color: c.fg),
          ),
          if (prompt.inserts.isNotEmpty)
            Container(
              margin: const EdgeInsets.only(top: 6),
              padding: const EdgeInsets.only(left: 9),
              decoration: BoxDecoration(
                border: Border(left: BorderSide(color: c.border)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final sub in prompt.inserts.take(3))
                    Text(
                      railText(sub.text, limit: 160),
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      strutStyle: _strut(11.6071),
                      style: TapText.sans(11.6071, color: c.fg2),
                    ),
                  if (prompt.inserts.length > 3)
                    Text(
                      '还有 ${prompt.inserts.length - 3} 条中途插入',
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      strutStyle: _strut(11.6071),
                      style: TapText.sans(11.6071, color: c.fg2),
                    ),
                ],
              ),
            ),
          if (info?.reply != null && info!.reply!.isNotEmpty)
            Container(
              margin: const EdgeInsets.only(top: 8),
              padding: const EdgeInsets.only(top: 8),
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: c.border)),
              ),
              child: Text(
                info.reply!,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                strutStyle: _strut(12.5357),
                style: TapText.sans(12.5357, color: c.fg2),
              ),
            ),
          if (stats.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(stats.join(' · '), strutStyle: smallLine, style: small),
            ),
        ],
      ),
    );
    // 浮上來（turn-pick-detail-in TapMotion.fast：從下面 4、98% 開始）。主題寫了 --panel-backdrop 時後面是毛玻璃
    // （`.turn-pick-detail`）；淡入放在毛玻璃裡面（見 PanelBackdrop）。
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: TapMotion.fast,
      curve: tapEase,
      child: card,
      builder: (context, t, child) => Opacity(
        opacity: panelGlass(context) ? 1 : t,
        child: Transform.translate(
          offset: Offset(0, 4 * (1 - t)),
          child: Transform.scale(
            scale: 0.98 + 0.02 * t,
            child: PanelBackdrop(
              borderRadius: BorderRadius.circular(TapSizes.radiusLg * 14 / 12),
              opacity: t,
              child: child!,
            ),
          ),
        ),
      ),
    );
  }
}

/// 照網頁端的行框排字（行高是字級的 1.5 倍）：每一行一樣高、基線照西文字型（Inter）算，後備的中文字型不撐高那一行，
/// 字在固定高的列裡上下的位置也跟網頁端一樣。
StrutStyle _strut(double size) => StrutStyle(
  fontFamily: TapText.sansFamily,
  fontSize: size,
  height: 1.5,
  leadingDistribution: TextLeadingDistribution.even,
  forceStrutHeight: true,
);
