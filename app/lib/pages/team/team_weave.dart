// 「按时间」的織布頁：左邊是團隊這段時間織出來的布，右邊的文字照布對齊，由上往下、由新到舊。
//
// - 最上面是織機：每位成員一束經線，正在工作的那一束有梭子來回；右邊列出正在進行的任務。等你決定的事是一條琥珀色的線，
//   從那位成員的布裡垂出來，拉動圓珠或按「去处理」都一樣。
// - 點一塊織紋或一列文字：布在原處展開，中間露出派工、續派與回報；其餘褪成底色。點上方的成員只留他那一束。
// - 往右拖布（或按「展开布面」）：紗線跟著放大到整頁寬。
// - 「重播」：把這段時間從頭織一遍，織機上的成員、時間與正在進行的任務都照當時的紀錄。
// - 布只是圖，讀屏與鍵盤走右邊的文字。裝置畫不出布時整頁換回一般的清單（[fallback]）。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter/widgets.dart';

import '../../logic/team_timeline.dart';
import '../../logic/team_weave.dart';
import '../../logic/team_weave_input.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show TapButton;
import '../../ui/form.dart' show cssPx;
import '../../ui/title_tip.dart';
import '../../ui/weave/loom.dart';
import '../../ui/weave/rope.dart';
import '../../ui/weave/strand.dart';
import '../../ui/weave/yarn_bolt.dart';
import '../../ui/weave/yarn_cloth.dart';
import 'team_member_avatar.dart' show TeamSeatAvatar;
import 'team_tap.dart';

/// 織進花邊的像素角色；讀過一次就留著。
Map<String, WeaveMotif>? _motifs;
Future<Map<String, WeaveMotif>> _loadMotifs() async {
  final out = <String, WeaveMotif>{};
  // 一起讀：網頁版每一個都要連一次網路，一個接一個會讓布晚好幾秒才織
  await Future.wait([
    for (final name in {for (final poses in weaveMotifPoses.values) ...poses})
      rootBundle
          .loadString('assets/mascots/$name.svg')
          .then((svg) {
            final motif = WeaveMotif.parse(svg);
            if (motif != null) out[name] = motif;
          })
          .catchError((_) {}), // 少一個角色只是花邊上少一個圖樣
  ]);
  return _motifs = out;
}

class TeamWeaveView extends StatefulWidget {
  const TeamWeaveView({
    super.key,
    required this.snapshot,
    required this.nowMs,
    required this.tzOffsetMinutes,
    required this.wide,
    required this.fallback,
    required this.detail,
    this.memberId,
    this.onMember,
    this.expandedId,
    this.onExpand,
    this.onOpenWait,
    this.onOpenVerify,
  });

  final TimelineSnapshot snapshot;
  final int nowMs;
  final int tzOffsetMinutes;
  final bool wide;

  /// 裝置畫不出布，或這段時間沒有成員的工作時顯示的清單。
  final WidgetBuilder fallback;

  /// 一項任務展開後的內容。
  final Widget Function(BuildContext context, TimelineTaskRun run) detail;

  /// 只看這位成員；null 是全部。
  final String? memberId;
  final ValueChanged<String?>? onMember;

  /// 展開的任務（[TimelineTaskRun.id]）。
  final String? expandedId;
  final ValueChanged<String>? onExpand;
  final ValueChanged<TimelineWait>? onOpenWait;
  final ValueChanged<String>? onOpenVerify;

  @override
  State<TeamWeaveView> createState() => _TeamWeaveViewState();
}

class _TeamWeaveViewState extends State<TeamWeaveView> with TickerProviderStateMixin {
  late final _reveal = AnimationController(vsync: this, duration: const Duration(milliseconds: 260));
  late final _fade = AnimationController(vsync: this, duration: const Duration(milliseconds: 220));
  late final _zoomMotion = AnimationController.unbounded(vsync: this, value: 1);
  late final _opened = CurvedAnimation(parent: _reveal, curve: Curves.easeOutCubic, reverseCurve: Curves.easeInCubic);
  late final _replay = AnimationController(vsync: this)..addListener(_replayed);
  final _viewport = ValueNotifier<(double, double)>((0, 900));

  /// 重播走到的時刻，以五分鐘計；null 是沒有在重播。
  final _moment = ValueNotifier<int?>(null);
  double _headHeight = 0;
  final _beat = ValueNotifier(0);
  final _stageKey = GlobalKey(), _headKey = GlobalKey(), _bodyKey = GlobalKey(), _beadKey = GlobalKey();
  final _rope = WeaveRopeController();

  YarnBolt<WeaveGrid>? _bolt;
  WeaveLayout? _layout;
  Map<String, TimelineTaskRun> _runs = const {};
  bool _unsupported = false;
  int _token = 0;
  Object? _woven;

  /// 布裡展開的那一項與它的高度；和 [TeamWeaveView.expandedId] 不同時正在換。
  String? _detailId;
  double _detailHeight = 0;
  double _bakeZoom = 1;
  ScrollPosition? _scroll;
  double _origin = 0;

  /// 線頭掛著的那件事；決定之後線要先收回去才消失。
  TimelineWait? _tied;
  Offset? _bead;

  double get _zoom => _zoomMotion.value;
  bool get _calm => MediaQuery.disableAnimationsOf(context);

  @override
  void initState() {
    super.initState();
    if (_motifs == null) unawaited(_loadMotifs().then((_) => mounted ? _weave() : null));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scroll = Scrollable.maybeOf(context)?.position;
    if (scroll != _scroll) {
      _scroll?.removeListener(_scrolled);
      _scroll = scroll?..addListener(_scrolled);
    }
  }

  @override
  void didUpdateWidget(TeamWeaveView old) {
    super.didUpdateWidget(old);
    if (old.expandedId != widget.expandedId) _expand(widget.expandedId);
    if (old.memberId != widget.memberId) {
      if (widget.memberId != null || widget.expandedId != null) {
        _fade.forward(from: _calm ? 1 : 0);
      } else {
        _fade.reverse(from: _calm ? 0 : 1);
      }
    }
    final merged = old.snapshot.marks.where((m) => m.kind == 'batchMerged').length;
    if (widget.snapshot.marks.where((m) => m.kind == 'batchMerged').length > merged) _beat.value++;
  }

  @override
  void dispose() {
    _token++;
    _scroll?.removeListener(_scrolled);
    _bolt?.dispose();
    _opened.dispose();
    _reveal.dispose();
    _fade.dispose();
    _zoomMotion.dispose();
    _replay.dispose();
    _moment.dispose();
    _viewport.dispose();
    _beat.dispose();
    super.dispose();
  }

  // ── 織 ──

  double _clothWidth(double width) =>
      widget.wide ? (width * 0.42).clamp(270.0, 450.0) ~/ 3 * 3 : math.min(132, width * 0.38) ~/ 2 * 2;

  WeaveMetrics _metrics(double width) {
    final k = cssPx(context), cloth = _clothWidth(width);
    return (widget.wide ? WeaveMetrics(width: cloth) : WeaveMetrics.compact(width: cloth)).scaleRows(k);
  }

  double _width = 0;

  /// 需要時重新織：紀錄、寬度、主題或展開的那一段變了。時間只往前走時每五分鐘重織一次。
  void _weave() {
    final figures = _motifs;
    if (_width <= 0) return;
    final theme = TapTheme.of(context), snap = widget.snapshot;
    final key = (
      (snap.teamId, snap.digest, snap.revision, snap.lastSeq, snap.from),
      widget.nowMs ~/ 300000,
      _metrics(_width).warps,
      cssPx(context),
      theme.dark,
      theme.colors.brand.toARGB32(),
      _detailId,
      _detailHeight,
    );
    if (key == _woven) return;
    if (figures != null) _woven = key;
    final input = weaveInputOf(snap, now: widget.nowMs);
    final layout = layoutWeave(input, _metrics(_width), detailKey: _detailId, detailHeight: _detailHeight);
    _runs = {for (final run in mergeTimelineTaskRuns(snap.segments)) run.id: run};
    _layout ??= layout;
    if (layout.columns.isEmpty) _layout = layout;
    // 花邊上的角色還沒讀到：先把版面排好，讀到再織，只織一次
    if (layout.columns.isEmpty || figures == null) return;
    final dyes = WeaveDyes(dark: theme.dark, brand: theme.colors.brand.toARGB32() & 0xFFFFFF);
    final token = ++_token;
    unawaited(
      YarnBolt.weave(weaveCloth(layout, dyes, motifs: figures)).then((bolt) {
        if (!mounted || token != _token) {
          bolt?.dispose();
          return;
        }
        final old = _bolt;
        setState(() {
          _bolt = bolt;
          _layout = layout;
          _unsupported = bolt == null;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) => old?.dispose());
        if (_detailId != null && _detailHeight > 0 && _reveal.isDismissed) {
          _calm ? _reveal.value = 1 : _reveal.forward();
        }
      }),
    );
  }

  void _expand(String? id) {
    final run = id == null ? null : _runs[id];
    void open() {
      setState(() {
        // 進行中的任務在織機旁展開，不插進布裡
        _detailId = run == null || run.inProgress ? null : id;
        _detailHeight = 0;
      });
      _weave();
      if (id != null || widget.memberId != null) {
        _calm ? _fade.value = 1 : _fade.forward();
      }
    }

    if (id == null && widget.memberId == null) _calm ? _fade.value = 0 : _fade.reverse();
    if (_detailId == null || _calm || _reveal.isDismissed) {
      _reveal.value = 0;
      open();
      return;
    }
    _reveal.reverse().whenComplete(() {
      if (mounted && widget.expandedId == id) open();
    });
  }

  void _measured(Size size) {
    if (_detailId == null || (size.height - _detailHeight).abs() < 1) return;
    setState(() => _detailHeight = size.height);
    _weave();
  }

  // ── 捲動、展開布面 ──

  void _scrolled() {
    final scroll = _scroll, cut = (_layout == null ? 0.0 : _cut(_layout!)) * _zoom;
    final placed = scroll != null && scroll.hasPixels && scroll.hasViewportDimension;
    final top = (placed ? scroll.pixels - _origin : 0.0) + cut;
    _viewport.value = (top, top + (placed ? scroll.viewportDimension : 900));
    _rope.sway(0);
  }

  // ── 重播 ──

  bool get _replaying => _moment.value != null;

  /// 重播時織口在布上的哪裡：上面的還沒織出來。
  double _cut(WeaveLayout layout) => _replaying ? layout.height * (1 - _replay.value) : 0;

  Future<void> _play() async {
    if (widget.expandedId case final id?) {
      widget.onExpand?.call(id);
      await Future<void>.delayed(const Duration(milliseconds: 320));
    }
    final layout = _layout;
    if (!mounted || layout == null || _replaying) return;
    _headHeight = (_headKey.currentContext?.findRenderObject() as RenderBox?)?.size.height ?? 0;
    // 布織出來的速度固定，太短或太長的時段各有上下限
    _replay
      ..duration = Duration(seconds: (layout.height / 55).round().clamp(10, 40))
      ..value = 0;
    setState(() => _moment.value = _minutesAt(layout));
    unawaited(_replay.forward().orCancel.then((_) => _stopReplay(), onError: (_) {}));
  }

  void _stopReplay() {
    if (!mounted || !_replaying) return;
    _replay.stop();
    setState(() => _moment.value = null);
    _scrolled();
  }

  static const _momentStep = 5 * 60000;
  int _minutesAt(WeaveLayout layout) => layout.timeAt(_cut(layout)) ~/ _momentStep;

  void _replayed() {
    final layout = _layout, last = _moment.value;
    if (layout == null || last == null) return;
    final now = _minutesAt(layout);
    if (layout.input.merges.any((b) => b.at > last * _momentStep && b.at <= now * _momentStep)) _beat.value++;
    _moment.value = now;
    _scrolled();
  }

  void _placed() {
    if (!mounted) return;
    final body = _bodyKey.currentContext?.findRenderObject() as RenderBox?;
    if (body != null && body.hasSize) {
      final view = RenderAbstractViewport.maybeOf(body);
      if (view != null) _origin = view.getOffsetToReveal(body, 0).offset;
      _scrolled();
    }
    final stage = _stageKey.currentContext?.findRenderObject() as RenderBox?;
    final bead = _beadKey.currentContext?.findRenderObject() as RenderBox?;
    final at = stage == null || bead == null || !bead.hasSize
        ? null
        : bead.localToGlobal(bead.size.center(Offset.zero), ancestor: stage);
    if (at != _bead) setState(() => _bead = at);
  }

  double get _zoomMax => math.max(1, _width / math.max(1, _clothWidth(_width)));

  void _zoomTo(double value) {
    final to = value.clamp(1.0, _zoomMax);
    if (to > 1 && widget.expandedId != null) widget.onExpand?.call(widget.expandedId!);
    if (_calm) {
      _zoomMotion.value = to;
      setState(() => _bakeZoom = to);
      return;
    }
    _zoomMotion.animateTo(to, duration: const Duration(milliseconds: 320), curve: Curves.easeOutCubic).whenComplete(() {
      if (mounted) setState(() => _bakeZoom = to);
    });
  }

  void _stretch(DragUpdateDetails d) {
    _zoomMotion.value = (_zoom + d.delta.dx / math.max(1, _clothWidth(_width))).clamp(1.0, _zoomMax);
  }

  void _stretched(DragEndDetails d) {
    final fast = d.primaryVelocity ?? 0;
    _zoomTo(
      fast.abs() > 300
          ? (fast > 0 ? _zoomMax : 1)
          : _zoom > 1 + (_zoomMax - 1) * 0.4
          ? _zoomMax
          : 1,
    );
  }

  // ── 畫面 ──

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      if (box.maxWidth != _width) {
        _width = box.maxWidth;
      }
      _weave();
      final layout = _layout;
      if (_unsupported || layout == null || layout.columns.isEmpty) return widget.fallback(context);
      WidgetsBinding.instance.addPostFrameCallback((_) => _placed());
      return AnimatedBuilder(
        animation: _zoomMotion,
        builder: (context, _) => Stack(
          key: _stageKey,
          clipBehavior: Clip.none,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ValueListenableBuilder(
                  key: _headKey,
                  valueListenable: _moment,
                  builder: (context, moment, _) => _head(context, layout, moment),
                ),
                KeyedSubtree(key: _bodyKey, child: _body(context, layout)),
              ],
            ),
            if (_tied case final wait? when _bead != null && _zoom <= 1.02 && !_replaying)
              Positioned.fill(child: _thread(layout, wait)),
          ],
        ),
      );
    },
  );

  /// 右側文字的透明度：布展開時讓開。
  double get _words => (1 - (_zoom - 1) / 0.22).clamp(0.0, 1.0);
  double get _gap => (widget.wide ? 60 : 20) * cssPx(context);

  /// [moment] 是重播走到的時刻；null 時顯示現在。
  Widget _head(BuildContext context, WeaveLayout layout, int? moment) {
    final theme = TapTheme.of(context), c = theme.colors, k = cssPx(context), wide = widget.wide;
    final snap = widget.snapshot, cloth = layout.metrics.warps * layout.metrics.thread;
    final open = [
      for (final run in _runs.values)
        if (run.inProgress && layout.columnOf(run.sessionId) >= 0) run,
    ]..sort((a, b) => b.start.compareTo(a.start));
    final waits = [
      for (final wait in snap.waits)
        if (wait.open) wait,
    ];
    _syncTie(waits.firstOrNull);
    final heads = (wide ? 50.0 : 32.0) * k;
    final then = moment == null ? null : moment * _momentStep;
    final past = then == null
        ? null
        : [
            for (final t in layout.input.tasks)
              if (t.rounds.any((round) => round.$1 <= then && then < round.$2)) t,
          ];
    final replay = _calm
        ? null
        : TapButton(
            key: const ValueKey('weave-replay'),
            label: past == null ? '重播' : '停止重播',
            small: true,
            onPressed: past == null ? _play : _stopReplay,
          );
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Opacity(
          opacity: _words,
          child: IgnorePointer(
            ignoring: _words < 0.5,
            child: Container(
              // 重播時任務有多有少，上方的高度固定，布才不會跟著上下跳
              constraints: past == null
                  ? BoxConstraints(minHeight: (wide ? 212 : 158) * k)
                  : BoxConstraints.tightFor(height: _headHeight),
              padding: EdgeInsets.only(left: cloth + _gap, bottom: (wide ? 26 : 18) * k),
              child: past != null
                  ? _headThen(context, layout, then!, past, replay!)
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                open.isEmpty ? '当前没有进行中的任务' : '正在进行 ${open.length} 项',
                                style: TapText.sans(wide ? 17 : 14.5, weight: FontWeight.w600, color: c.fg),
                              ),
                            ),
                            ?replay,
                            if (wide) SizedBox(width: 8 * k),
                            if (wide)
                              TapButton(
                                key: const ValueKey('weave-zoom'),
                                label: '展开布面',
                                small: true,
                                onPressed: () => _zoomTo(_zoomMax),
                              ),
                          ],
                        ),
                        SizedBox(height: 6 * k),
                        for (final run in open) _openRow(context, layout, run),
                        for (final wait in waits) ...[
                          SizedBox(height: 12 * k),
                          _waitRow(context, wait, tied: wait.id == _tied?.id),
                        ],
                      ],
                    ),
            ),
          ),
        ),
        Positioned(
          left: 0,
          top: 0,
          bottom: 0,
          width: cloth * _zoom,
          child: LayoutBuilder(
            builder: (context, box) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(height: heads, child: _faces(context, layout)),
                WeaveLoom(
                  layout: layout,
                  dyes: WeaveDyes(dark: theme.dark, brand: c.brand.toARGB32() & 0xFFFFFF),
                  height: math.max(60, box.maxHeight - heads),
                  zoom: _zoom,
                  active: past != null
                      ? {for (final t in past) t.memberId}
                      : {
                          for (final run in open)
                            if (run.hasOpenSegment) run.sessionId,
                        },
                  focus: widget.memberId ?? _runs[widget.expandedId]?.sessionId,
                  beat: _beat,
                ),
              ],
            ),
          ),
        ),
        if (_zoom > 1.02)
          Positioned(
            right: 0,
            // 放大後成員分布在整頁寬，按鈕放在名字底下、綜絖上方
            top: heads + 6 * k,
            child: Opacity(
              opacity: 1 - _words,
              child: Row(
                spacing: 8 * k,
                children: [
                  if (then != null)
                    Padding(
                      padding: EdgeInsets.only(right: 8 * k),
                      child: Text(_clockThen(then), style: _clockStyle(c)),
                    ),
                  ?replay,
                  TapButton(
                    key: const ValueKey('weave-unzoom'),
                    label: '收起布面',
                    small: true,
                    onPressed: () => _zoomTo(1),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  String _clockThen(int at) =>
      formatTimelineClock(at, tzOffsetMinutes: widget.tzOffsetMinutes, nowMs: widget.nowMs, showCrossDayDate: true);

  TextStyle _clockStyle(TapColors c) => TapText.sans(
    widget.wide ? 17 : 14.5,
    weight: FontWeight.w600,
    color: c.fg,
  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);

  /// 重播時的上方：當時的時間，與當時正在進行的任務。
  Widget _headThen(BuildContext context, WeaveLayout layout, int at, List<WeaveTask> tasks, Widget stop) {
    final theme = TapTheme.of(context), c = theme.colors, k = cssPx(context), wide = widget.wide;
    final dyes = WeaveDyes(dark: theme.dark, brand: c.brand.toARGB32() & 0xFFFFFF);
    return ClipRect(
      child: OverflowBox(
        alignment: Alignment.topLeft,
        maxHeight: double.infinity,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(child: Text(_clockThen(at), style: _clockStyle(c))),
                stop,
              ],
            ),
            SizedBox(height: 6 * k),
            for (final t in tasks)
              Padding(
                padding: EdgeInsets.symmetric(vertical: 4 * k),
                child: Row(
                  spacing: (wide ? 11 : 8) * k,
                  children: [
                    Container(
                      width: 9 * k,
                      height: 9 * k,
                      decoration: BoxDecoration(
                        color: yarnColor(dyes.memberYarn(layout.columns[layout.columnOf(t.memberId)].colorIndex)),
                        borderRadius: BorderRadius.circular(2 * k),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        t.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(wide ? 14.2 : 13.2, height: 19, weight: FontWeight.w500, color: c.fg),
                      ),
                    ),
                    if (wide)
                      Text(
                        layout.columns[layout.columnOf(t.memberId)].name,
                        style: TapText.sans(11.4, color: c.mutedFg),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 每一束經線的最上面站著那位成員；點擊只看他的部分。
  Widget _faces(BuildContext context, WeaveLayout layout) {
    final c = TapTheme.colorsOf(context), k = cssPx(context), thread = layout.metrics.thread * _zoom;
    final named = widget.wide || _zoom > 1.3;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        for (final (i, m) in layout.columns.indexed)
          if (layout.warpRange(i) case (final from, final to))
            Positioned(
              left: from * thread,
              width: (to - from) * thread,
              top: 0,
              bottom: 0,
              child: AnimatedOpacity(
                opacity: widget.memberId == null || widget.memberId == m.id ? 1 : 0.32,
                duration: _calm ? Duration.zero : const Duration(milliseconds: 180),
                child: TitleTip(
                  message: m.name,
                  child: TeamTap(
                    key: ValueKey('weave-member:${m.id}'),
                    label: widget.memberId == m.id ? '显示所有成员' : '只看 ${m.name}',
                    radius: 6,
                    onTap: () => widget.onMember?.call(widget.memberId == m.id ? null : m.id),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.end,
                      spacing: 4 * k,
                      children: [
                        TeamSeatAvatar(
                          sessionId: m.id,
                          agent: m.agent,
                          team: null,
                          size: math.min((widget.wide ? 25 : 19) * k, (to - from) * thread),
                          colorIndex: m.colorIndex,
                          left: m.colorIndex == null,
                        ),
                        if (named)
                          // 名字比這一束寬或高時縮小，跟旁邊的名字之間留得出空隙且不在桌面縮放字級下溢出。
                          Flexible(
                            child: Padding(
                              padding: EdgeInsets.symmetric(horizontal: 2 * k),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(m.name, maxLines: 1, style: TapText.sans(10.8, height: 14, color: c.fg2)),
                              ),
                            ),
                          ),
                        SizedBox(height: 2 * k),
                      ],
                    ),
                  ),
                ),
              ),
            ),
      ],
    );
  }

  Widget _openRow(BuildContext context, WeaveLayout layout, TimelineTaskRun run) {
    final theme = TapTheme.of(context), c = theme.colors, k = cssPx(context), wide = widget.wide;
    final column = layout.columns[layout.columnOf(run.sessionId)];
    final dyes = WeaveDyes(dark: theme.dark, brand: c.brand.toARGB32() & 0xFFFFFF);
    final spent = formatTimelineDuration(run.totalDurationMs(widget.nowMs));
    final state = run.isPaused
        ? '已暂停'
        : run.isStoppedBetweenRounds
        ? '已停下'
        : null;
    final meta = [column.name, ?state, spent].join(' · ');
    final expanded = widget.expandedId == run.id;
    final title = Text(
      run.displayTitle,
      maxLines: wide ? 1 : 2,
      overflow: TextOverflow.ellipsis,
      style: TapText.sans(wide ? 14.2 : 13.2, height: 19, weight: FontWeight.w500, color: c.fg),
    );
    final note = Text(
      meta,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TapText.sans(11.4, color: c.mutedFg).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
    );
    final swatch = Container(
      width: 9 * k,
      height: 9 * k,
      margin: EdgeInsets.only(top: wide ? 0 : 5 * k),
      decoration: BoxDecoration(
        color: yarnColor(dyes.memberYarn(column.colorIndex)),
        borderRadius: BorderRadius.circular(2 * k),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TeamTap(
          key: ValueKey('weave-open:${run.id}'),
          label: '正在进行，${run.displayTitle}，$meta',
          radius: 6,
          onTap: () => widget.onExpand?.call(run.id),
          child: Padding(
            padding: EdgeInsets.symmetric(vertical: 6 * k),
            child: wide
                ? Row(
                    spacing: 11 * k,
                    children: [
                      swatch,
                      Expanded(child: title),
                      note,
                    ],
                  )
                : Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 8 * k,
                    children: [
                      swatch,
                      Expanded(
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [title, note]),
                      ),
                    ],
                  ),
          ),
        ),
        AnimatedSize(
          duration: _calm ? Duration.zero : const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: expanded ? widget.detail(context, run) : const SizedBox(width: double.infinity),
        ),
      ],
    );
  }

  // ── 等你決定的線頭 ──

  void _syncTie(TimelineWait? wait) {
    if (_tied == null || wait != null && wait.id == _tied!.id) {
      _tied = wait;
      return;
    }
    // 上一件已決定：線收回布裡，再換下一件
    final gone = _tied;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _rope.retract(() {
        if (mounted && _tied == gone) setState(() => _tied = wait);
      });
    });
  }

  Widget _thread(WeaveLayout layout, TimelineWait wait) {
    final c = TapTheme.colorsOf(context), thread = layout.metrics.thread, column = layout.columnOf(wait.sessionId);
    final body = _bodyKey.currentContext?.findRenderObject() as RenderBox?;
    final stage = _stageKey.currentContext?.findRenderObject() as RenderBox?;
    if (body == null || stage == null || !body.hasSize) return const SizedBox.shrink();
    final top = body.localToGlobal(Offset.zero, ancestor: stage).dy;
    final x = column < 0 ? layout.metrics.warps * thread - 7 : (layout.warpRange(column).$2 - 4) * thread;
    return WeaveRope(
      key: ValueKey('weave-rope:${wait.id}'),
      start: Offset(x, top + 9),
      end: _bead!,
      color: c.warning,
      controller: _rope,
      onPull: () => widget.onOpenWait?.call(wait),
    );
  }

  Widget _waitRow(BuildContext context, TimelineWait wait, {required bool tied}) {
    final c = TapTheme.colorsOf(context), k = cssPx(context);
    final who = widget.snapshot.memberBySession(wait.sessionId)?.name ?? '团队';
    final spent = formatTimelineDuration(wait.durationMs(widget.nowMs));
    return Row(
      key: ValueKey('weave-wait:${wait.id}'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 圓珠的位置：線頭另外畫在上層；沒有線頭的那幾件畫一顆靜止的點
        Padding(
          padding: EdgeInsets.only(top: 5 * k, right: 12 * k),
          child: SizedBox(
            key: tied ? _beadKey : null,
            width: 9 * k,
            height: 9 * k,
            child: tied
                ? null
                : DecoratedBox(
                    decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
                  ),
          ),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 2 * k,
            children: [
              Text(
                wait.summary.isEmpty ? wait.kindLabel : wait.summary,
                maxLines: widget.wide ? 2 : 3,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(widget.wide ? 14.2 : 13.2, height: 19, weight: FontWeight.w500, color: c.fg),
              ),
              Text('$who 在等你 · 已等待 $spent', style: TapText.sans(11.4, color: c.fg2)),
              if (!widget.wide && widget.onOpenWait != null)
                Padding(
                  padding: EdgeInsets.only(top: 4 * k),
                  child: _decide(wait),
                ),
            ],
          ),
        ),
        if (widget.wide && widget.onOpenWait != null) _decide(wait),
      ],
    );
  }

  Widget _decide(TimelineWait wait) => TapButton(
    key: ValueKey('weave-wait-open:${wait.id}'),
    label: '去处理',
    small: true,
    primary: true,
    onPressed: () => widget.onOpenWait!(wait),
  );

  // ── 布與文字 ──

  Widget _body(BuildContext context, WeaveLayout layout) {
    final theme = TapTheme.of(context), m = layout.metrics, bolt = _bolt, k = cssPx(context);
    final cloth = m.warps * m.thread, left = cloth - 3, insert = layout.insert;
    final cut = insert == null ? double.infinity : insert.row * m.thread;
    final span = insert == null ? 0.0 : insert.rows * m.thread;
    final upper = <Widget>[], lower = <Widget>[];
    for (final e in layout.entries) {
      final below = e.y > cut + 1;
      (below ? lower : upper).add(
        Positioned(key: ValueKey(e.key), left: left, right: 0, top: e.y, child: _entry(context, layout, e)),
      );
    }
    final detail = _detailId == null ? null : _runs[_detailId];
    final row = insert == null ? null : layout.entries.where((e) => e.task?.key == insert.taskKey).firstOrNull;
    const hem = 40.0;
    return AnimatedBuilder(
      animation: Listenable.merge([_opened, _zoomMotion, _replay]),
      builder: (context, _) {
        final t = insert == null ? 0.0 : _opened.value, hidden = span * (1 - t), z = _zoom;
        final height = layout.height - hidden, cut = _cut(layout);
        return SizedBox(
          height: height * z + hem,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned(
                left: 0,
                top: 0,
                width: cloth * z,
                height: (height - cut) * z,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: yarnColor(weaveRgb(theme.dark ? 0x2B3148 : 0xEBE4D6)),
                    boxShadow: [
                      BoxShadow(
                        color: theme.dark ? const Color(0x8C000000) : const Color(0x333C2D19),
                        offset: const Offset(0, 8),
                        blurRadius: 20,
                      ),
                    ],
                  ),
                  child: bolt == null
                      ? null
                      : ClipRect(
                          clipBehavior: cut > 0 ? Clip.hardEdge : Clip.none,
                          child: Stack(
                            clipBehavior: Clip.none,
                            children: [
                              Positioned(
                                left: 0,
                                right: 0,
                                top: -cut * z,
                                height: height * z,
                                // 第一次織好時淡入；之後換上新織的一塊不再淡入
                                child: TweenAnimationBuilder(
                                  tween: Tween<double>(begin: _calm ? 1 : 0, end: 1),
                                  duration: const Duration(milliseconds: 320),
                                  builder: (context, shown, cloth) => Opacity(opacity: shown, child: cloth),
                                  child: YarnCloth(
                                    bolt: bolt,
                                    viewport: _viewport,
                                    zoom: z,
                                    bakeZoom: _bakeZoom,
                                    keep: _keep(layout, bolt),
                                    fade: _fade,
                                    reveal: _opened,
                                    selected: _runs[widget.expandedId] == null
                                        ? null
                                        : layout.input.tasks.where((t) => t.key == widget.expandedId).firstOrNull,
                                    brand: theme.colors.brand,
                                    onTap: _tapped,
                                    onStretchStart: (_) {},
                                    onStretchUpdate: _stretch,
                                    onStretchEnd: _stretched,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                ),
              ),
              Positioned(
                left: 0,
                top: (height - cut) * z,
                width: cloth * z,
                height: hem,
                child: RepaintBoundary(
                  child: CustomPaint(painter: _HemPainter(layout, theme.dark, theme.colors.brand, z)),
                ),
              ),
              if (_words > 0)
                Positioned.fill(
                  child: IgnorePointer(
                    ignoring: _words < 0.5,
                    child: Opacity(
                      opacity: _words,
                      child: ClipRect(
                        clipBehavior: cut > 0 ? Clip.hardEdge : Clip.none,
                        child: Transform.translate(
                          offset: Offset(0, -cut),
                          child: Stack(
                            clipBehavior: Clip.none,
                            children: [
                              ...upper,
                              if (lower.isNotEmpty)
                                Positioned(
                                  left: 0,
                                  right: 0,
                                  top: -hidden,
                                  height: layout.height,
                                  child: Stack(clipBehavior: Clip.none, children: lower),
                                ),
                              if (detail != null)
                                Positioned(
                                  left: cloth + _gap,
                                  right: 0,
                                  top: (row?.y ?? 0) + (widget.wide ? 40 : 60) * k,
                                  child: IgnorePointer(
                                    ignoring: t < 0.5,
                                    child: Opacity(
                                      opacity: ((t - 0.35) / 0.65).clamp(0, 1),
                                      child: _Measured(onSize: _measured, child: widget.detail(context, detail)),
                                    ),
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
        );
      },
    );
  }

  /// 保留原色的範圍：展開的那一塊，或選的那位成員的整束。
  YarnKeep? _keep(WeaveLayout layout, YarnBolt<WeaveGrid> bolt) {
    final block = bolt.grid.blocks.where((b) => b.task.key == widget.expandedId).firstOrNull;
    final column = widget.memberId == null ? -1 : layout.columnOf(widget.memberId!);
    if (block != null) {
      _lastKeep = (block.left, block.top, block.right, block.bottom);
    } else if (column >= 0) {
      final (from, to) = layout.warpRange(column);
      _lastKeep = (from, 0, to, bolt.grid.height);
    }
    return _lastKeep; // 取消之後顏色慢慢回來，範圍要留到褪色走完
  }

  YarnKeep? _lastKeep;

  void _tapped(WeaveBlock? block) {
    if (_replaying) return _stopReplay();
    if (_zoom > 1.05) {
      _zoomTo(1);
      return;
    }
    if (block != null) {
      widget.onExpand?.call(block.task.key);
    } else if (widget.expandedId != null) {
      widget.onExpand?.call(widget.expandedId!);
    } else if (widget.memberId != null) {
      widget.onMember?.call(null);
    }
  }

  Widget _entry(BuildContext context, WeaveLayout layout, WeaveEntry e) {
    final theme = TapTheme.of(context), c = theme.colors, k = cssPx(context), wide = widget.wide;
    String clock(int at, {bool date = false}) =>
        formatTimelineClock(at, tzOffsetMinutes: widget.tzOffsetMinutes, nowMs: widget.nowMs, showCrossDayDate: date);
    final muted = TapText.sans(11.6, color: c.mutedFg).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    final timeWidth = 42 * k;
    Widget line(Widget child, {double top = 0}) => Padding(
      padding: EdgeInsets.only(left: 3 + _gap, top: top),
      child: child,
    );
    switch (e.kind) {
      case WeaveEntryKind.task:
        final task = e.task!, run = _runs[task.key];
        final member = layout.columns[layout.columnOf(task.memberId)];
        final spent = formatTimelineDuration(run?.totalDurationMs(widget.nowMs) ?? task.workMs);
        final badge = run?.statusBadgeLabel;
        final failed = run?.isFailed ?? false;
        final dim =
            widget.expandedId != null && widget.expandedId != task.key ||
            widget.expandedId == null && widget.memberId != null && widget.memberId != task.memberId;
        final title = Text(
          task.title,
          maxLines: wide ? 1 : 2,
          overflow: TextOverflow.ellipsis,
          style: TapText.sans(wide ? 13.6 : 12.8, height: 17.5, weight: FontWeight.w500, color: c.fg),
        );
        final tag = badge == null
            ? null
            : Text(
                badge,
                style: TapText.sans(11.4, weight: FontWeight.w600, color: failed ? c.destructive : c.mutedFg),
              );
        final color = yarnColor(WeaveDyes(dark: theme.dark, brand: 0).memberYarn(member.colorIndex));
        return AnimatedOpacity(
          opacity: dim ? 0.3 : 1,
          duration: _calm ? Duration.zero : const Duration(milliseconds: 180),
          child: SizedBox(
            height: layout.metrics.task,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned(
                  left: 0,
                  top: 0,
                  width: _gap,
                  height: 30,
                  child: ExcludeSemantics(
                    child: CustomPaint(
                      painter: _FringePainter(color, e.at, wide: wide, dark: theme.dark),
                    ),
                  ),
                ),
                Positioned(
                  left: _gap - 5,
                  right: 0,
                  top: 0,
                  child: TeamTap(
                    key: ValueKey('weave-task:${task.key}'),
                    label: [clock(e.at, date: true), member.name, task.title, ?badge, '用时 $spent'].join('，'),
                    radius: 6,
                    onTap: () => widget.onExpand?.call(task.key),
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(8, (wide ? 6 : 1) * k, 4, (wide ? 6 : 1) * k),
                      child: wide
                          ? Row(
                              spacing: 12 * k,
                              children: [
                                SizedBox(
                                  width: timeWidth,
                                  child: Text(clock(e.at), style: muted),
                                ),
                                Expanded(
                                  child: Row(
                                    spacing: 8 * k,
                                    children: [
                                      Flexible(child: title),
                                      ?tag,
                                    ],
                                  ),
                                ),
                                Text('${member.name} · $spent', style: muted),
                              ],
                            )
                          : Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              spacing: 1 * k,
                              children: [
                                title,
                                Text.rich(
                                  TextSpan(
                                    children: [
                                      TextSpan(text: '${clock(e.at)} · ${member.name}'),
                                      if (badge != null)
                                        TextSpan(
                                          text: ' · $badge',
                                          style: TextStyle(color: failed ? c.destructive : null),
                                        ),
                                    ],
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: muted,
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
      case WeaveEntryKind.merge || WeaveEntryKind.frieze:
        final frieze = e.kind == WeaveEntryKind.frieze;
        final names = [for (final mark in e.merges) mark.title].join('、');
        return line(
          top: (frieze ? (wide ? 24 : 12) : (wide ? 2 : 0)) * k,
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            spacing: 12 * k,
            children: [
              if (wide)
                SizedBox(
                  width: timeWidth,
                  child: Text(clock(e.at), style: muted),
                ),
              Expanded(
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: '已合入',
                        style: TextStyle(fontWeight: FontWeight.w600, color: c.fg),
                      ),
                      TextSpan(text: '  $names'),
                    ],
                  ),
                  maxLines: wide ? 1 : 2,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(wide ? 13 : 12.4, height: 17.5, color: c.fg2),
                ),
              ),
            ],
          ),
        );
      case WeaveEntryKind.fail:
        final id = e.failure!.id;
        final text = Text(
          '${e.failure!.name} 未通过',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TapText.sans(wide ? 13 : 12.4, height: 17.5, weight: FontWeight.w500, color: c.destructive),
        );
        final row = Row(
          spacing: 12 * k,
          children: [
            if (wide)
              SizedBox(
                width: timeWidth,
                child: Text(clock(e.at), style: muted),
              ),
            Expanded(child: text),
          ],
        );
        return line(
          widget.onOpenVerify == null
              ? row
              : TeamTap(
                  key: ValueKey('weave-fail:$id'),
                  label: '${clock(e.at, date: true)}，${e.failure!.name} 未通过，查看日志',
                  radius: 6,
                  onTap: () => widget.onOpenVerify!(id),
                  child: row,
                ),
        );
      case WeaveEntryKind.gap:
        return line(top: (wide ? 14 : 12) * k, Text(formatIdleGap(e.idleMs), style: muted));
    }
  }
}

/// 從布邊飄出來的三根線：把一塊織紋跟右邊那一列字連起來。
class _FringePainter extends CustomPainter {
  _FringePainter(this.color, this.seed, {required this.wide, required this.dark});

  final Color color;
  final int seed;
  final bool wide;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final s = seed % 977, y = wide ? 3.6 : 2.4;
    for (var j = 0; j < 3; j++) {
      final path = Path()
        ..moveTo(0, y + j * 2.4)
        ..cubicTo(
          wide ? 14 : 5,
          y + j * 2.6,
          wide ? 24 : 9,
          y + 7 + j * 2,
          (wide ? 38 : 13) + 5 * weaveNoise(j, s),
          y + (wide ? 12 : 9) + j * 2.2 - 3 * weaveNoise(s, j, 3),
        );
      paintStrand(canvas, path, color, wide ? 1.7 : 1.3, shadow: wide, dark: dark);
    }
  }

  @override
  bool shouldRepaint(_FringePainter old) =>
      old.color != color || old.seed != seed || old.wide != wide || old.dark != dark;
}

/// 布的最下面：經線還沒開始織的那一頭散開。
class _HemPainter extends CustomPainter {
  _HemPainter(this.layout, this.dark, this.brand, this.zoom);

  final WeaveLayout layout;
  final bool dark;
  final Color brand;
  final double zoom;

  @override
  void paint(Canvas canvas, Size size) {
    final m = layout.metrics, thread = m.thread * zoom;
    final dyes = WeaveDyes(dark: dark, brand: brand.toARGB32() & 0xFFFFFF);
    final plain = Path(), edge = Path();
    for (var i = 0; i < m.warps; i++) {
      final x = (i + 0.5) * thread;
      (i < m.selvage ? edge : plain)
        ..moveTo(x, 0)
        ..cubicTo(
          x + 2 * (weaveNoise(i) - 0.5),
          10,
          x + 5 * (weaveNoise(i, 2) - 0.5),
          19,
          x + 7 * (weaveNoise(i, 3) - 0.5),
          22 + 14 * weaveNoise(i, 5),
        );
    }
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = thread * 0.36;
    canvas
      ..drawPath(plain, line..color = yarnColor(dyes.linenA))
      ..drawPath(edge, line..color = yarnColor(dyes.selvage));
  }

  @override
  bool shouldRepaint(_HemPainter old) =>
      old.layout != layout || old.dark != dark || old.brand != brand || old.zoom != zoom;
}

/// 排好之後回報大小（展開的內容有多高，布就在那裡多織多長）。
class _Measured extends SingleChildRenderObjectWidget {
  const _Measured({required this.onSize, super.child});

  final ValueChanged<Size> onSize;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderMeasured(onSize);

  @override
  void updateRenderObject(BuildContext context, _RenderMeasured renderObject) => renderObject.onSize = onSize;
}

class _RenderMeasured extends RenderProxyBox {
  _RenderMeasured(this.onSize);

  ValueChanged<Size> onSize;
  Size? _last;

  @override
  void performLayout() {
    super.performLayout();
    if (size == _last) return;
    _last = size;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (attached) onSize(size);
    });
  }
}
