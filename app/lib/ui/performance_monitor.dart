// 原生保留 Flutter 官方圖表；各端共用以畫格時間戳量出的幀率、處理耗時與拖曳位置。
import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' show FramePhase;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import '../platform/platform.dart' show browserFrameRate;
import 'app_shot.dart' show AppShotHidden;
import 'ui_scale.dart';

class PerformanceMonitor extends StatefulWidget {
  const PerformanceMonitor({super.key, required this.enabled, this.compact = false, required this.child});

  final bool enabled;
  final bool compact;
  final Widget child;

  @override
  State<PerformanceMonitor> createState() => _PerformanceMonitorState();
}

class _PerformanceMonitorState extends State<PerformanceMonitor> {
  Offset? _position;
  ({Offset pointer, Offset panel})? _drag;

  // 浮窗包在 AppShotHidden 裡：「标注这个画面…」截下的 App 畫面裡沒有它（見 app_shot.dart）。
  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      widget.child,
      if (widget.enabled && widget.compact)
        Positioned(
          top: MediaQuery.viewPaddingOf(context).top + 4,
          right: MediaQuery.viewPaddingOf(context).right + 6,
          child: const AppShotHidden(
            child: IgnorePointer(child: RepaintBoundary(child: _FrameReadout(compact: true))),
          ),
        )
      else if (widget.enabled)
        Positioned.fill(
          child: AppShotHidden(
            child: SafeArea(
              minimum: const EdgeInsets.all(8),
              child: LayoutBuilder(
                builder: (context, box) {
                  const height = kIsWeb ? 76.0 : 218.0;
                  final width = math.min(kIsWeb ? 210.0 : 360.0, box.maxWidth);
                  if (width <= 0 || box.maxHeight < height) return const SizedBox.shrink();
                  final extent = Offset(box.maxWidth - width, box.maxHeight - height);
                  Offset clamp(Offset point) => Offset(point.dx.clamp(0.0, extent.dx), point.dy.clamp(0.0, extent.dy));
                  final position = clamp(_position ?? Offset(extent.dx, extent.dy - 92));
                  return Stack(
                    children: [
                      Positioned(
                        left: position.dx,
                        top: position.dy,
                        width: width,
                        height: height,
                        child: _MonitorPanel(
                          onDragStart: (details) => _drag = (pointer: details.globalPosition, panel: position),
                          onDrag: (details) {
                            final drag = _drag;
                            if (drag == null) return;
                            final delta = (details.globalPosition - drag.pointer) / UiScale.scaleOf(context);
                            final next = clamp(drag.panel + delta);
                            if (next != position) setState(() => _position = next);
                          },
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
    ],
  );
}

class _MonitorPanel extends StatelessWidget {
  const _MonitorPanel({required this.onDragStart, required this.onDrag});

  final GestureDragStartCallback onDragStart;
  final GestureDragUpdateCallback onDrag;

  @override
  Widget build(BuildContext context) {
    final colors = TapTheme.colorsOf(context);
    return RepaintBoundary(
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colors.surface.withValues(alpha: 0.78),
          border: Border.all(color: colors.border.withValues(alpha: 0.8)),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              label: '拖动性能监看',
              container: true,
              child: MouseRegion(
                cursor: SystemMouseCursors.move,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onPanStart: onDragStart,
                  onPanUpdate: onDrag,
                  child: const SizedBox(height: kIsWeb ? 76 : 58, child: _FrameReadout()),
                ),
              ),
            ),
            if (!kIsWeb)
              Expanded(
                child: IgnorePointer(child: Opacity(opacity: 0.7, child: PerformanceOverlay.allEnabled())),
              ),
          ],
        ),
      ),
    );
  }
}

class _FrameReadout extends StatefulWidget {
  const _FrameReadout({this.compact = false});

  final bool compact;

  @override
  State<_FrameReadout> createState() => _FrameReadoutState();
}

class _FrameReadoutState extends State<_FrameReadout> {
  static const _windowMicros = Duration.microsecondsPerSecond;
  late final Timer _timer;
  StreamSubscription<double?>? _browserFrames;
  int? _browserRate;
  final _frames = Queue<({int at, int build, int raster})>();
  int? _lastFrameAt;
  int _newFrames = 0;
  int _quietTicks = 0;
  ({int fps, String times})? _reading;

  @override
  void initState() {
    super.initState();
    SchedulerBinding.instance.addTimingsCallback(_record);
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _publish());
    _watchBrowser();
  }

  void _watchBrowser() {
    _browserFrames?.cancel();
    _browserFrames = kIsWeb && !widget.compact
        ? browserFrameRate().listen((value) {
            final rate = value?.round();
            if (mounted && rate != _browserRate) setState(() => _browserRate = rate);
          })
        : null;
  }

  @override
  void didUpdateWidget(_FrameReadout oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.compact != widget.compact) _watchBrowser();
  }

  @override
  void dispose() {
    _timer.cancel();
    _browserFrames?.cancel();
    SchedulerBinding.instance.removeTimingsCallback(_record);
    super.dispose();
  }

  void _record(List<FrameTiming> timings) {
    for (final timing in timings) {
      // 回報可能一批才到；以各格的垂直同步時間計算。同一時機的多個畫面只算一次。
      final at = timing.timestampInMicroseconds(FramePhase.vsyncStart);
      if (_lastFrameAt case final last? when at <= last) continue;
      _lastFrameAt = at;
      _newFrames++;
      _frames.add((at: at, build: timing.buildDuration.inMicroseconds, raster: timing.rasterDuration.inMicroseconds));
      while (_frames.first.at < at - _windowMicros) {
        _frames.removeFirst();
      }
    }
  }

  void _publish() {
    final newFrames = _newFrames;
    _newFrames = 0;
    final span = _frames.length < 2 ? 0 : _frames.last.at - _frames.first.at;
    // 回報可能跨過更新時刻，連續兩次資料不足才清空。面板自己更新的一格不維持讀數。
    if (newFrames < 2 || _frames.length < 3 || span < _windowMicros ~/ 4) {
      if (++_quietTicks >= 2 && _reading != null) setState(() => _reading = null);
      return;
    }
    _quietTicks = 0;
    final fps = ((_frames.length - 1) * _windowMicros / span).round();
    if (widget.compact && _reading?.fps == fps) return;
    var buildMicros = 0;
    var rasterMicros = 0;
    for (final frame in _frames) {
      buildMicros += frame.build;
      rasterMicros += frame.raster;
    }
    final build = buildMicros / _frames.length / 1000;
    final raster = rasterMicros / _frames.length / 1000;
    final next = (fps: fps, times: '构建 ${build.toStringAsFixed(1)} ms · 绘制 ${raster.toStringAsFixed(1)} ms');
    if (_reading != next) setState(() => _reading = next);
  }

  @override
  Widget build(BuildContext context) {
    final colors = TapTheme.colorsOf(context);
    final fps = _reading?.fps;
    if (widget.compact) {
      // 閒置時沒有可量的幀率，不留底板或占位符。
      if (fps == null) return const SizedBox.shrink();
      return Text(
        '$fps',
        semanticsLabel: '渲染 $fps FPS',
        style: TapText.mono(11, height: 12, weight: FontWeight.w600, color: colors.success),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  fps == null ? '渲染 FPS —' : '渲染 $fps FPS',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(13, weight: FontWeight.w600, color: colors.fg),
                ),
              ),
              Text('拖动', style: TapText.sans(10, color: colors.mutedFg)),
            ],
          ),
          Text(
            _reading?.times ?? '等待画面更新',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TapText.sans(11, color: colors.fg2),
          ),
          if (kIsWeb)
            Text(
              _browserRate == null ? '浏览器回调 —' : '浏览器回调 $_browserRate Hz',
              maxLines: 1,
              style: TapText.sans(11, color: colors.mutedFg),
            ),
        ],
      ),
    );
  }
}
