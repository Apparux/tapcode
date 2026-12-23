// 手機頂欄的標題：左右滑動切到會話欄裡相鄰的會話（像 Safari 滑網址列切分頁），往左是下一個、往右是上一個，滑回去
// 就回到剛才那個。標題跟著手指走，相鄰的標題從另一邊跟著滑進來，標題的範圍兩邊淡出；只有從標題開始、以水平為主的
// 滑動才算（門檻見 lib/logic/title_swipe.dart），標題離螢幕邊緣夠遠，不和拉出會話欄的手勢搶。系統設了減少動態效果
// 時標題不移動，只用淡出表示，放手就切換。
// 對應 web/src/TopbarNav.tsx 的 SwipeTitle、Ghost 與 sidebarNav.css 的 .title-swipe、.title-swipe-track、.title-ghost。
// 網頁端放手後交給 CSS 的過場（切過去 200 毫秒、彈回 260 毫秒）；這裡照放手時手指的速度用物理彈簧接著走，
// 甩得快就到得快。切過去時相鄰的標題剛好停在標題原本的位置才換會話
// （網頁端多走 2，換過去的那一刻跳一下）。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show SelectionArea;

import '../../api/models.dart';
import '../../logic/format.dart';
import '../../logic/title.dart';
import '../../logic/title_swipe.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/glyph.dart';
import '../../ui/icon.dart';
import '../../ui/sheet.dart';
import '../../ui/swipe_yield.dart';
import '../../ui/toast.dart';
import '../../ui/ui_scale.dart';
import 'composer.dart' show agentName;
import 'topbar.dart' show TopbarTitleLines;

/// 由工作區提供：手機頂欄的標題左右滑動時切到相鄰的會話（網頁端 TopbarNav.tsx 的 TopbarNav）。
class TopbarNav {
  const TopbarNav({required this.neighbours, required this.projects, required this.go});

  /// 會話欄裡這個會話上面、下面那一列（看得到的列，與 Alt＋↑／↓ 同一個順序）：開始滑動時才問。
  final Neighbours Function(String id) neighbours;

  /// 相鄰標題的第二行寫它的項目名稱。
  final List<Project> projects;

  /// 切到那個會話。
  final ValueChanged<String> go;
}

/// 標題左右滑換會話要的：這是哪個會話的標題、相鄰的會話從哪裡來。
typedef TitleSwipe = ({String id, TopbarNav nav});

/// 切過去：臨界阻尼（不晃），停住才放手時約 0.2 秒到位（網頁端 200 毫秒的過場）。
final _commitSpring = SpringDescription.withDampingRatio(mass: 1, stiffness: 1600);

/// 彈回：臨界阻尼，停住才放手時約 0.2 秒到位（網頁端 260 毫秒的過場，前段一樣快、尾巴短一點）。
final _backSpring = SpringDescription.withDampingRatio(mass: 1, stiffness: 900);

/// 彈簧停在差不到半像素的地方就算到了（再小的移動看不出來，切過去不必多等）。
const _tolerance = Tolerance(distance: 0.5, velocity: 20);

/// 滑動時標題範圍兩邊淡出的寬度（`mask-image` 從透明漸到不透明的 14px）。
const _fadeWidth = 14.0;

/// `.topbar-title` 左邊留的空白（手機）。
const _inset = 2.0;

/// 團隊成員會話優先在同隊成員（含統籌）之間左右切換；非團隊成員或同隊不足兩人時退回一般側欄順序。
Neighbours teamFirstNeighbours(List<Session> sessions, String id, Neighbours Function(String id) fallback) {
  final current = sessions.where((s) => s.id == id).firstOrNull;
  final teamId = current?.teamId;
  if (current == null || teamId == null || teamId.isEmpty) return fallback(id);
  if (current.teamRole == 'leader' || current.teamRole == 'acting_leader') return fallback(id);
  final leaders = <Session>[];
  final members = <Session>[];
  for (final session in sessions) {
    if (session.teamId != teamId || session.aside) continue;
    if (session.teamRole == 'leader' || session.teamRole == 'acting_leader') {
      leaders.add(session);
    } else {
      members.add(session);
    }
  }
  final peers = [...leaders, ...members];
  if (peers.length < 2) return fallback(id);
  final index = peers.indexWhere((s) => s.id == id);
  if (index < 0) return fallback(id);
  return (prev: index > 0 ? peers[index - 1] : null, next: index + 1 < peers.length ? peers[index + 1] : null);
}

/// 輕點頂欄標題後彈出完整標題預覽與一鍵重命名彈層。
Future<void> showSessionTitleSheet(
  BuildContext context, {
  required String title,
  required String subtitle,
  String? customName,
  Future<void> Function(String? name)? onRename,
}) => showSheet<void>(
  context,
  title: '会话标题',
  builder: (context) =>
      _SessionTitleSheet(title: title, subtitle: subtitle, customName: customName, onRename: onRename),
);

class _SessionTitleSheet extends StatefulWidget {
  const _SessionTitleSheet({required this.title, required this.subtitle, this.customName, this.onRename});

  final String title;
  final String subtitle;
  final String? customName;
  final Future<void> Function(String? name)? onRename;

  @override
  State<_SessionTitleSheet> createState() => _SessionTitleSheetState();
}

class _SessionTitleSheetState extends State<_SessionTitleSheet> {
  late final _controller = TextEditingController(text: widget.customName ?? widget.title);
  var _editing = false;
  var _saving = false;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save({bool reset = false}) async {
    final onRename = widget.onRename;
    if (onRename == null || _saving) return;
    final String? next;
    if (reset) {
      next = null;
    } else {
      final raw = _controller.text;
      if (raw.contains('\n') || raw.contains('\r')) {
        setState(() => _error = '不能包含换行');
        return;
      }
      final trimmed = raw.trim();
      if (trimmed.isEmpty) {
        setState(() => _error = '请输入名称');
        return;
      }
      next = trimmed;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await onRename(next);
      if (!mounted) return;
      showToast(context, '已保存', success: true, duration: const Duration(seconds: 2));
      Navigator.of(context).pop();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '保存失败：$error';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final k = touch ? 1.0 : desktopPx;
    final bottom = MediaQuery.paddingOf(context).bottom;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(16 * k, 14 * k, 16 * k, math.max(16 * k, bottom + 12 * k)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: EdgeInsets.all(14 * k),
            decoration: BoxDecoration(
              color: c.muted,
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              border: Border.all(color: c.border, width: k),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 6 * k,
              children: [
                SelectionArea(
                  child: Text(
                    widget.title,
                    style: TapText.sans(14.5, height: 21, weight: FontWeight.w600, color: c.fg),
                  ),
                ),
                if (widget.subtitle.isNotEmpty)
                  Text(widget.subtitle, style: TapText.mono(11, height: 16, color: c.mutedFg)),
              ],
            ),
          ),
          SizedBox(height: 12 * k),
          if (_editing) ...[
            LabeledField(
              label: '重命名会话',
              controller: _controller,
              placeholder: '请输入名称',
              autofocus: true,
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
              onSubmitted: (_) => unawaited(_save()),
            ),
            if (_error != null) ...[
              SizedBox(height: 6 * k),
              Text(_error!, style: TapText.sans(11.6, color: c.destructive)),
            ],
            SizedBox(height: 12 * k),
            Row(
              children: [
                if (widget.customName != null && widget.customName!.isNotEmpty)
                  TapTextButton(label: '恢复默认', onPressed: _saving ? null : () => unawaited(_save(reset: true))),
                const Spacer(),
                TapButton(label: '取消', small: true, onPressed: _saving ? null : () => setState(() => _editing = false)),
                SizedBox(width: 8 * k),
                TapButton(
                  label: _saving ? '正在保存…' : '保存',
                  small: true,
                  primary: true,
                  busy: _saving,
                  onPressed: _saving ? null : () => unawaited(_save()),
                ),
              ],
            ),
          ] else
            Wrap(
              spacing: 8 * k,
              runSpacing: 8 * k,
              children: [
                TapButton(
                  label: '复制标题',
                  icon: TapIcon.copy,
                  small: true,
                  onPressed: () {
                    unawaited(Clipboard.setData(ClipboardData(text: widget.title)));
                    showToast(context, '已复制标题', success: true, duration: const Duration(seconds: 2));
                  },
                ),
                if (widget.onRename != null)
                  TapButton(
                    label: '重命名',
                    icon: TapIcon.pencilLine,
                    small: true,
                    primary: true,
                    onPressed: () {
                      _controller.text = widget.customName ?? widget.title;
                      _controller.selection = TextSelection(baseOffset: 0, extentOffset: _controller.text.length);
                      setState(() {
                        _editing = true;
                        _error = null;
                      });
                    },
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

class SwipeTitle extends StatefulWidget {
  const SwipeTitle({super.key, required this.swipe, this.onTap, required this.child});

  /// 沒有（電腦版）時只是標題。
  final TitleSwipe? swipe;

  /// 輕點標題（查看完整標題與快速重命名）。
  final VoidCallback? onTap;

  /// 標題本身（兩行）。
  final Widget child;

  @override
  State<SwipeTitle> createState() => _SwipeTitleState();
}

class _SwipeTitleState extends State<SwipeTitle> with SingleTickerProviderStateMixin {
  /// 標題的位移（往左是負的）：拉著時跟著手指，放手後彈簧接著走。減少動態效果時標題不動，照它淡出。
  late final _shift = AnimationController.unbounded(vsync: this);

  /// 這一次的相鄰會話（開始滑動時問工作區）；換過去、彈回原位之後清掉。
  Neighbours? _neighbours;

  /// 畫出相鄰的標題、裁在範圍裡兩邊淡出（網頁端的 peek 與 `.is-moving`）；減少動態效果時不畫。
  var _peek = false;

  /// 手指正拉著；從哪個位置接著拉（彈回的途中又按住時不是 0）。
  var _dragging = false;
  var _from = 0.0;

  /// 標題的寬（含左邊的空白，照它算拉過多少，網頁端的 offsetWidth）：開始滑動時量。
  var _width = 240.0;

  /// build 時記下的螢幕寬與減少動態效果（手勢的回呼裡用）。
  var _screen = 0.0;
  var _still = false;

  @override
  void dispose() {
    _shift.dispose();
    super.dispose();
  }

  /// 離螢幕左右邊緣太近的不算：那裡是拉出會話欄的手勢。
  bool _allowed(Offset position) => position.dx > swipeEdge && position.dx < _screen - swipeEdge;

  /// 按住：切過去、彈回的途中又按住時停在那裡（還沒換過去），之後從那裡接著拉，或放開時照位置走完。
  void _down() => _shift.stop();

  void _start() {
    final swipe = widget.swipe;
    if (swipe == null) return;
    _dragging = true;
    _width = context.size?.width ?? _width;
    final neighbours = _neighbours ??= swipe.nav.neighbours(swipe.id);
    final shift = _shift.value;
    _from = swipeOffset(shift, target: swipeTarget(neighbours, shift) != null);
    // 減少動態效果時標題不移動，旁邊的標題也就不必畫出來。
    if (!_still && !_peek) setState(() => _peek = true);
  }

  void _update(double dx) {
    final neighbours = _neighbours;
    if (!_dragging || neighbours == null) return;
    final offset = _from + dx;
    // 那一邊沒有會話了：越拉越緊，放手彈回來。
    _shift.value = swipeShift(offset, target: swipeTarget(neighbours, offset) != null);
  }

  void _end(double velocity, {bool cancelled = false}) {
    if (!_dragging) return;
    _dragging = false;
    _settle(velocity, cancelled: cancelled);
  }

  /// 沒有拉動就放開（點擊、上下滑）：剛才按住停下的標題照位置走完。
  void _release() {
    if (!_dragging && (_shift.value != 0 || _peek)) _settle(0);
  }

  /// 放手：照位置與手指的速度（px/s）切過去或彈回；系統取消的這一下只彈回。
  void _settle(double velocity, {bool cancelled = false}) {
    final shift = _shift.value;
    final target = swipeTarget(_neighbours ?? (prev: null, next: null), shift);
    final commit =
        !cancelled &&
        target != null &&
        swipeCommits(shift: shift, velocity: velocity / 1000, width: _width, target: true);
    if (_still) {
      commit ? _switch(target) : _reset();
      return;
    }
    if (commit) {
      // 相鄰的標題剛好停在標題原本的位置：裡面那一層的寬（扣掉左邊的空白）加上中間的距離。
      final end = shift.sign * (_width - _inset + titleGap);
      _spring(_commitSpring, end, velocity, () => _switch(target));
    } else {
      _spring(_backSpring, 0, velocity * swipeSlope(shift, target: target != null), _reset);
    }
  }

  void _spring(SpringDescription spring, double end, double velocity, VoidCallback done) {
    final start = _shift.value;
    // 臨界阻尼的彈簧帶著太快的速度會衝過頭再回來（另一邊的相鄰標題會露出來）：往終點的速度最多到剛好不衝過頭。
    final toward = (end - start).sign;
    final limit = (end - start).abs() * math.sqrt(spring.stiffness / spring.mass);
    final speed = velocity.sign == toward && velocity.abs() > limit ? toward * limit : velocity;
    _shift.animateWith(SpringSimulation(spring, start, end, speed, tolerance: _tolerance)).whenCompleteOrCancel(() {
      // 途中又按住（停下）的不算到了。
      if (!mounted || _dragging || _shift.isAnimating || (_shift.value - end).abs() > 1) return;
      _shift.value = end;
      done();
    });
  }

  void _switch(Session target) {
    // 換走的會話藏起來，它的輸入框跟著失去焦點、收起鍵盤（網頁端換過去之後焦點回到頁面本身）。
    FocusManager.instance.primaryFocus?.unfocus();
    HapticFeedback.selectionClick();
    widget.swipe?.nav.go(target.id);
    // 換過去之後這個會話不在眼前了：標題放回原位（下一格畫的已經是換過去的會話，畫面不會跳）。
    if (mounted) _reset();
  }

  void _reset() {
    _shift
      ..stop()
      ..value = 0;
    _neighbours = null;
    _dragging = false;
    if (_peek) setState(() => _peek = false);
  }

  @override
  Widget build(BuildContext context) {
    final swipe = widget.swipe;
    if (swipe == null) {
      final body = Padding(
        padding: const EdgeInsets.only(left: _inset),
        child: widget.child,
      );
      final onTap = widget.onTap;
      if (onTap == null) return body;
      return GestureDetector(behavior: HitTestBehavior.opaque, onTap: onTap, child: body);
    }
    _screen = MediaQuery.sizeOf(context).width;
    _still = MediaQuery.disableAnimationsOf(context);
    final still = _still;
    final neighbours = _peek ? _neighbours : null;
    final onTap = widget.onTap;
    return SwipeYield(
      yields: () => true,
      child: RawGestureDetector(
        behavior: HitTestBehavior.opaque,
        // 不進無障礙語意：拖動的手勢會多出「左右捲動」的動作；換會話另有會話欄。
        excludeFromSemantics: true,
        gestures: {
          _TitleDrag: GestureRecognizerFactoryWithHandlers<_TitleDrag>(
            () => _TitleDrag(debugOwner: this),
            (drag) => drag
              ..allowed = _allowed
              ..onDown = _down
              ..onStart = _start
              ..onUpdate = _update
              ..onEnd = _end
              ..onRelease = _release,
          ),
          if (onTap != null)
            TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
              () => TapGestureRecognizer(debugOwner: this),
              (tap) => tap.onTap = onTap,
            ),
        },
        // 拉著時每一格只換這一層的位置，不重畫頂欄的其他東西、也不重畫標題的字。
        child: RepaintBoundary(
          child: _EdgeFade(
            active: _peek,
            child: Padding(
              padding: const EdgeInsets.only(left: _inset),
              child: AnimatedBuilder(
                animation: _shift,
                builder: (context, child) => Opacity(
                  opacity: still ? swipeFade(_shift.value) : 1,
                  child: Transform.translate(offset: Offset(still ? 0 : _shift.value, 0), child: child),
                ),
                child: RepaintBoundary(
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      widget.child,
                      // 相鄰的標題跟標題一樣寬，隔 [titleGap] 排在兩邊（`.title-ghost.is-prev`、`.is-next`）。
                      if (neighbours?.prev case final prev?)
                        Positioned.fill(child: _Ghost(prev, projects: swipe.nav.projects, side: -1)),
                      if (neighbours?.next case final next?)
                        Positioned.fill(child: _Ghost(next, projects: swipe.nav.projects, side: 1)),
                    ],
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

/// 滑動時從旁邊跟進來的相鄰會話標題，跟頂欄的標題一個樣子（網頁端 TopbarNav.tsx 的 Ghost）：上下置中、靠左；
/// 第二行是「項目 · CLI 的名稱」，沒有連線點（網頁端就是這樣，跟頂欄本身的第二行不同）。
class _Ghost extends StatelessWidget {
  const _Ghost(this.session, {required this.projects, required this.side});

  final Session session;
  final List<Project> projects;

  /// -1 在左邊（上一個）、1 在右邊（下一個）。
  final int side;

  @override
  Widget build(BuildContext context) {
    final project = projects.where((item) => item.id == session.projectId).firstOrNull;
    final state = sessionState(session, DateTime.now().millisecondsSinceEpoch);
    return IgnorePointer(
      child: ExcludeSemantics(
        child: Transform.translate(
          offset: Offset(side * titleGap, 0),
          child: FractionalTranslation(
            translation: Offset(side.toDouble(), 0),
            child: Align(
              alignment: Alignment.centerLeft,
              child: TopbarTitleLines(
                state: GlyphState.values.byName(state.name),
                title: displayTitle(session),
                subtitle: [?project?.name, agentName(session.agent)].where((part) => part.isNotEmpty).join(' · '),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 滑動時把標題裁在自己的範圍裡、左右各 [_fadeWidth] 淡出（`.title-swipe.is-moving` 的 overflow: hidden 與
/// mask-image）；沒在滑時照原樣畫，不多開一層。
class _EdgeFade extends SingleChildRenderObjectWidget {
  const _EdgeFade({required this.active, super.child});

  final bool active;

  @override
  _RenderEdgeFade createRenderObject(BuildContext context) => _RenderEdgeFade(active);

  @override
  void updateRenderObject(BuildContext context, _RenderEdgeFade renderObject) => renderObject.active = active;
}

class _RenderEdgeFade extends RenderProxyBox {
  _RenderEdgeFade(this._active);

  bool _active;
  set active(bool value) {
    if (value == _active) return;
    _active = value;
    markNeedsCompositingBitsUpdate();
    markNeedsPaint();
  }

  final _clip = LayerHandle<ClipRectLayer>();
  final _mask = LayerHandle<ShaderMaskLayer>();

  /// 漸層只跟大小有關：拉著時每一格都重畫這一層，大小沒變就沿用。
  Shader? _shader;
  Size? _shaderSize;

  @override
  bool get alwaysNeedsCompositing => _active && child != null;

  @override
  void paint(PaintingContext context, Offset offset) {
    if (!_active || child == null) {
      _clip.layer = null;
      _mask.layer = null;
      super.paint(context, offset);
      return;
    }
    if (_shaderSize != size) {
      final edge = size.width > 0 ? math.min(_fadeWidth / size.width, 0.5) : 0.0;
      _shader = LinearGradient(
        colors: const [Color(0x00000000), Color(0xff000000), Color(0xff000000), Color(0x00000000)],
        stops: [0, edge, 1 - edge, 1],
      ).createShader(Offset.zero & size);
      _shaderSize = size;
    }
    final mask = _mask.layer ??= ShaderMaskLayer();
    mask
      ..shader = _shader
      ..maskRect = offset & size
      // 只看漸層的透明度：透明的地方擦掉，不透明的照原樣。
      ..blendMode = BlendMode.dstIn;
    _clip.layer = context.pushClipRect(
      needsCompositing,
      offset,
      Offset.zero & size,
      (context, offset) => context.pushLayer(mask, super.paint, offset),
      oldLayer: _clip.layer,
    );
  }

  @override
  void dispose() {
    _clip.layer = null;
    _mask.layer = null;
    super.dispose();
  }
}

/// 標題上的左右滑（網頁端 SwipeTitle 的 pointer 事件）：只認觸控與觸控筆，不認滑鼠（網頁端照 pointerType 分）；只跟
/// 第一根手指，別的手指不理。移出 [titleSlop] 才判斷方向：以上下為主就放手，交給別的手勢。
class _TitleDrag extends OneSequenceGestureRecognizer {
  _TitleDrag({super.debugOwner})
    : super(
        supportedDevices: const {
          PointerDeviceKind.touch,
          PointerDeviceKind.stylus,
          PointerDeviceKind.invertedStylus,
          PointerDeviceKind.unknown,
        },
      );

  /// 按在這裡算不算（離螢幕邊緣太近的不算）。
  bool Function(Offset position)? allowed;
  VoidCallback? onDown;

  /// 判斷出是左右滑：開始切換。
  VoidCallback? onStart;

  /// 手指從開始拉的地方（扣掉判斷方向的那一段）往右移了多少。
  ValueChanged<double>? onUpdate;

  /// 拉過之後放開（速度是 px/s）；系統取消時 [cancelled]。
  void Function(double velocity, {bool cancelled})? onEnd;

  /// 沒有拉動就結束（點擊、上下滑）。
  VoidCallback? onRelease;

  int? _pointer;
  var _downAt = Offset.zero;
  var _origin = 0.0;
  var _moving = false;
  VelocityTracker? _tracker;

  @override
  bool isPointerAllowed(PointerDownEvent event) =>
      _pointer == null && (allowed?.call(event.position) ?? true) && super.isPointerAllowed(event);

  // 別的手指、滑鼠、邊緣：不理（OneSequenceGestureRecognizer 預設會連正在拉的這一下一起放掉）。
  @override
  void handleNonAllowedPointer(PointerDownEvent event) {}

  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    _pointer = event.pointer;
    _downAt = event.position;
    _moving = false;
    _tracker = VelocityTracker.withKind(event.kind)..addPosition(event.timeStamp, event.position);
    invokeCallback<void>('onDown', () => onDown?.call());
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer != _pointer) return;
    if (event is PointerMoveEvent) {
      _tracker?.addPosition(event.timeStamp, event.position);
      if (!_moving) {
        final delta = event.position - _downAt;
        switch (swipeIntent(delta.dx, delta.dy)) {
          case SwipeIntent.undecided:
            return;
          case SwipeIntent.vertical:
            _finish(event.pointer);
            return;
          case SwipeIntent.horizontal:
            _moving = true;
            // 從移出那一段的地方開始算：標題不會一下子跳過那一段。
            _origin = _downAt.dx + delta.dx.sign * titleSlop;
            resolve(GestureDisposition.accepted);
            invokeCallback<void>('onStart', () => onStart?.call());
        }
      }
      invokeCallback<void>('onUpdate', () => onUpdate?.call(event.position.dx - _origin));
    } else if (event is PointerUpEvent) {
      _finish(event.pointer, velocity: _tracker?.getVelocity().pixelsPerSecond.dx ?? 0);
    } else if (event is PointerCancelEvent) {
      _finish(event.pointer, cancelled: true);
    }
  }

  /// 這一下結束了：拉過的照速度放手；沒拉動的（點擊、上下滑）讓給別的手勢。
  void _finish(int pointer, {double velocity = 0, bool cancelled = false}) {
    if (_pointer != pointer) return;
    final moving = _moving;
    // 先記下結束了：放掉時競技場會再叫一次 rejectGesture。
    _pointer = null;
    _moving = false;
    if (!moving) resolve(GestureDisposition.rejected);
    stopTrackingPointer(pointer);
    if (moving) {
      invokeCallback<void>('onEnd', () => onEnd?.call(velocity, cancelled: cancelled));
    } else {
      invokeCallback<void>('onRelease', () => onRelease?.call());
    }
  }

  // 別的手勢贏了：拉到一半的收回。
  @override
  void rejectGesture(int pointer) => _finish(pointer, cancelled: true);

  @override
  void didStopTrackingLastPointer(int pointer) {
    _pointer = null;
    _moving = false;
    _tracker = null;
  }

  @override
  String get debugDescription => 'title swipe';
}
