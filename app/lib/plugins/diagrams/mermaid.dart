// 「图表与公式」插件的 Mermaid 圖表（plugins/default/diagrams/src/main.ts 的 addBlock('mermaid')，核心的放法照
// web/src/richMarkdown.ts 與 styles.css 的 `.md-block-figure`）：回覆裡的 ```mermaid 畫成流程圖、時序圖這類。
// - 網頁端用 mermaid.js（securityLevel strict、深淺色各用 mermaid 的 default 與 dark 主題、不加陰影、字型照頁面）；這裡用
//   mermaid_flutter（MIT，mermaid.js 的 Dart 版：mermaid_core 解析與排版，Flutter 自己畫，不經 WebView），主題用它搬的同一套
//   default、dark，字型是 App 打包的內文字。
// - 圖放在卡片上（頂部微工具列提供源码/图表切換、复制、全屏；圖區點擊或按全屏開啟無損向量 InteractiveViewer，支援 0.5×–8× 縮放與平移）。
// - 串流未閉合或實時增長時，有上一幀合法圖表則保留並角標「更新中…」，否則溫和展示「正在生成图表…」；真正語法錯誤時保留「复制源码」與簡明錯誤資訊。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:mermaid_core/mermaid_core.dart' as core;
import 'package:mermaid_flutter/mermaid_flutter.dart';

import '../../theme/theme.dart';
import '../../ui/code_tones.dart' show codeTones;
import '../../ui/controls.dart' show Spinner;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/markdown.dart' show BlockFenceScope;
import '../../ui/no_select_tap.dart';
import '../../ui/ui_scale.dart';

/// 圖用的主題：沿用目前主題色票（避免淺色出現預設薰衣草紫），字型換成 App 內文字。
core.MermaidTheme mermaidTheme({required bool dark, TapColors? colors}) {
  final base = dark ? core.MermaidTheme.darkTheme : core.MermaidTheme.defaultTheme;
  final family = '"${TapText.sansFamily}", ${TapText.sansFallback.map((family) => '"$family"').join(', ')}';
  if (colors == null) return base.copyWith(fontFamily: family);
  core.Color m(Color color) => core.Color(color.toARGB32());
  return base.copyWith(
    fontFamily: family,
    background: m(colors.bg),
    mainBkg: m(colors.surface),
    primaryColor: m(colors.surface),
    primaryTextColor: m(colors.fg),
    primaryBorderColor: m(colors.borderStrong),
    secondaryColor: m(colors.muted),
    lineColor: m(colors.mutedFg),
    arrowheadColor: m(colors.fg2),
    textColor: m(colors.fg),
    nodeBorder: m(colors.borderStrong),
    clusterBkg: m(colors.panelBg),
    clusterBorder: m(colors.border),
    titleColor: m(colors.fg),
  );
}

/// 交給 Markdown 的圍欄區塊畫法（BlockBuilder）。
Widget mermaidBlock(String source, {required bool dark, required double size}) =>
    MermaidFigure(source: source, dark: dark, size: size);

/// 畫好的圖（原文、深淺、主題色 → 排好的場景，或寫法有誤時的錯誤），最近用過的留著（網頁端 richMarkdown.ts 的 blockCache）：
/// 對話一直在重畫，不必每次重新解析、排版。
final _scenes = <(String, bool, int, int), Object>{};
const _keep = 64;

/// 供測試核對真正觸發同步解析與排版的次數（命中快取或輸出中略過時不遞增）。
@visibleForTesting
int debugMermaidRenderCount = 0;

@visibleForTesting
void debugResetMermaidSceneCache() {
  _scenes.clear();
  debugMermaidRenderCount = 0;
}

Object _sceneOf(String source, bool dark, TapColors colors) {
  final key = (source, dark, colors.surface.toARGB32(), colors.borderStrong.toARGB32());
  final cached = _scenes.remove(key);
  if (cached != null) return _scenes[key] = cached;
  debugMermaidRenderCount++;
  Object result;
  try {
    result = core.Mermaid(
      measurer: const FlutterTextMeasurer(),
      theme: mermaidTheme(dark: dark, colors: colors),
    ).render(source);
  } catch (error) {
    result = error;
  }
  _scenes[key] = result;
  if (_scenes.length > _keep) _scenes.remove(_scenes.keys.first);
  return result;
}

String? _briefError(Object error) {
  final raw = error.toString().replaceFirst(RegExp(r'^[A-Za-z_][A-Za-z0-9_]*Exception:\s*'), '').trim();
  if (raw.isEmpty) return null;
  final firstLine = raw.split('\n').first.trim();
  if (firstLine.isEmpty) return null;
  return firstLine.length > 140 ? '${firstLine.substring(0, 140)}…' : firstLine;
}

class MermaidFigure extends StatefulWidget {
  const MermaidFigure({
    super.key,
    required this.source,
    required this.dark,
    required this.size,
    this.streaming = false,
  });

  final String source;
  final bool dark;

  /// 正文的字級（寫法有誤時原文與說明照它）。
  final double size;

  /// 是否正在串流更新：為真時解析未完成會保留上一幀合法圖表或顯示「正在生成图表…」。
  final bool streaming;

  @override
  State<MermaidFigure> createState() => _MermaidFigureState();
}

class _MermaidFigureState extends State<MermaidFigure> {
  static const _liveSettleDelay = Duration(milliseconds: 1200);

  var _showSource = false;
  var _copied = false;
  var _liveGrowing = false;
  var _fenceInitialized = false;
  var _fenceUnclosed = false;
  core.RenderScene? _lastScene;
  Timer? _copyReset;
  Timer? _liveSettle;

  void _armLiveSettle() {
    _liveGrowing = true;
    _liveSettle?.cancel();
    _liveSettle = Timer(_liveSettleDelay, () {
      if (mounted) setState(() => _liveGrowing = false);
    });
  }

  void _cancelLiveSettle() {
    _liveSettle?.cancel();
    _liveSettle = null;
    _liveGrowing = false;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextUnclosed = BlockFenceScope.unclosedOf(context);
    if (!_fenceInitialized) {
      _fenceInitialized = true;
      _fenceUnclosed = nextUnclosed;
      // 首次掛載且缺結尾圍欄時先等待一小段靜止視窗：正在串流時可避免半截語法同步重算或閃出錯誤，
      // 回覆已結束只是缺結尾圍欄時則在靜止後自動嘗試繪製。
      if (nextUnclosed) _armLiveSettle();
      return;
    }
    if (nextUnclosed != _fenceUnclosed) {
      _fenceUnclosed = nextUnclosed;
      if (nextUnclosed) {
        _armLiveSettle();
      } else if (!widget.streaming) {
        // 結尾圍欄抵達時立即結束等待，當幀直接算圖。
        _cancelLiveSettle();
      }
    }
  }

  @override
  void didUpdateWidget(MermaidFigure old) {
    super.didUpdateWidget(old);
    if (widget.source != old.source) {
      final growingPrefix = widget.source.length > old.source.length && widget.source.startsWith(old.source);
      if (_fenceUnclosed || widget.streaming || growingPrefix) {
        _armLiveSettle();
      } else {
        _cancelLiveSettle();
      }
    } else if (old.streaming && !widget.streaming && !_fenceUnclosed) {
      _cancelLiveSettle();
    }
  }

  @override
  void dispose() {
    _copyReset?.cancel();
    _liveSettle?.cancel();
    super.dispose();
  }

  void _copy() {
    unawaited(Clipboard.setData(ClipboardData(text: widget.source)));
    _copyReset?.cancel();
    setState(() => _copied = true);
    _copyReset = Timer(const Duration(milliseconds: 1800), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  void _openFullscreen(BuildContext context, core.RenderScene scene) {
    final theme = TapTheme.of(context);
    Navigator.of(context).push(
      PageRouteBuilder<void>(
        opaque: false,
        transitionDuration: TapMotion.normal,
        reverseTransitionDuration: TapMotion.fast,
        pageBuilder: (context, animation, _) => TapTheme(
          colors: theme.colors,
          shadows: theme.shadows,
          dark: theme.dark,
          tones: theme.tones,
          look: theme.look,
          child: _MermaidFullscreenViewer(scene: scene, source: widget.source),
        ),
        transitionsBuilder: (context, animation, _, child) => FadeTransition(
          opacity: CurvedAnimation(parent: animation, curve: tapEase, reverseCurve: Curves.easeIn),
          child: child,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final tools = BlockFenceScope.toolsOf(context);
    final outputting = widget.streaming || _liveGrowing;
    // 仍在串流輸出（未閉合圍欄尚在增長或明示 streaming）時不對半截語法執行同步解析與排版；內容靜止後照常嘗試算圖。
    if (outputting) {
      final retained = _lastScene;
      if (retained == null) {
        return _GeneratingCard(source: widget.source, px: px, touch: touch, copied: _copied, onCopy: _copy);
      }
      return _buildCard(context, c: c, px: px, touch: touch, tools: tools, scene: retained, updating: true);
    }
    final result = _sceneOf(widget.source, widget.dark, c);
    if (result is core.RenderScene) {
      _lastScene = result;
      return _buildCard(context, c: c, px: px, touch: touch, tools: tools, scene: result, updating: false);
    }
    return _Broken(
      source: widget.source,
      size: widget.size,
      error: result,
      px: px,
      touch: touch,
      tools: tools,
      copied: _copied,
      onCopy: _copy,
    );
  }

  Widget _buildCard(
    BuildContext context, {
    required TapColors c,
    required double px,
    required bool touch,
    required bool tools,
    required core.RenderScene scene,
    required bool updating,
  }) {
    final code = codeTones(c, dark: TapTheme.of(context).dark);
    final radius = BorderRadius.circular(TapSizes.radiusMd);
    final mono = widget.size * 0.84;
    void open() => _openFullscreen(context, scene);

    if (!tools) {
      return MouseRegion(
        cursor: SystemMouseCursors.click,
        child: FocusTap(
          onTap: open,
          radius: TapSizes.radiusMd,
          child: Semantics(
            container: true,
            button: true,
            label: '放大看图',
            onTap: open,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: open,
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: c.bg,
                  border: Border.all(color: c.border),
                  borderRadius: radius,
                ),
                // 比卡片寬時縮小到放得下（`max-width: 100%; height: auto`），置中。
                child: Center(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: CustomPaint(size: Size(scene.size.width, scene.size.height), painter: ScenePainter(scene)),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: c.bg,
        border: Border.all(color: c.border),
        borderRadius: radius,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusMd, 1)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            SelectionContainer.disabled(
              child: Container(
                padding: EdgeInsets.fromLTRB(12 * px, touch ? 2 : 4 * px, 6 * px, touch ? 2 : 4 * px),
                decoration: BoxDecoration(
                  color: c.fg.withValues(alpha: 0.035),
                  border: Border(
                    bottom: BorderSide(color: c.border.withValues(alpha: 0.75), width: px),
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          Text(
                            'Mermaid',
                            style: TapText.mono(
                              11.0 * px,
                              height: 15.5 * px,
                              weight: FontWeight.w500,
                              color: c.mutedFg,
                            ),
                          ),
                          if (updating) ...[
                            SizedBox(width: 8 * px),
                            Spinner(size: 11 * px, color: c.mutedFg),
                            SizedBox(width: 4 * px),
                            Text(
                              '更新中…',
                              style: TapText.sans(
                                10.5 * px,
                                height: 15.0 * px,
                                color: c.mutedFg,
                                letterSpacing: noSpacing,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 2 * px,
                      children: [
                        _ToolbarButton(
                          px: px,
                          touch: touch,
                          fg: c.fg,
                          icon: _showSource ? TapIcon.eye : TapIcon.codeXml,
                          label: _showSource ? '图表' : '源码',
                          semantics: _showSource ? '查看图表' : '查看源码',
                          onTap: () => setState(() => _showSource = !_showSource),
                        ),
                        _ToolbarButton(
                          px: px,
                          touch: touch,
                          fg: c.fg,
                          activeColor: _copied ? c.success : null,
                          icon: _copied ? TapIcon.check : TapIcon.copy,
                          stroke: _copied ? 2.1 : 1.75,
                          label: _copied ? '已复制' : '复制',
                          semantics: _copied ? '已复制源码' : '复制源码',
                          onTap: _copy,
                        ),
                        _ToolbarButton(
                          px: px,
                          touch: touch,
                          fg: c.fg,
                          icon: TapIcon.maximize2,
                          label: '全屏',
                          semantics: '全屏查看图表',
                          onTap: open,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            if (_showSource)
              Container(
                color: code.codeBg,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                child: Text(
                  widget.source,
                  style: TapText.mono(mono, height: mono * 1.55, color: code.codeFg),
                ),
              )
            else
              MouseRegion(
                cursor: SystemMouseCursors.click,
                child: FocusTap(
                  onTap: open,
                  radius: innerRadius(TapSizes.radiusMd, 1),
                  child: Semantics(
                    container: true,
                    button: true,
                    label: '放大看图',
                    onTap: open,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: open,
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        // 比卡片寬時縮小到放得下（`max-width: 100%; height: auto`），置中。
                        child: Center(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: CustomPaint(
                              size: Size(scene.size.width, scene.size.height),
                              painter: ScenePainter(scene),
                            ),
                          ),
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

/// 串流尚未產出合法圖表時的柔和載入卡片。
class _GeneratingCard extends StatelessWidget {
  const _GeneratingCard({
    required this.source,
    required this.px,
    required this.touch,
    required this.copied,
    required this.onCopy,
  });

  final String source;
  final double px;
  final bool touch;
  final bool copied;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: c.bg,
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusMd, 1)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            SelectionContainer.disabled(
              child: Container(
                padding: EdgeInsets.fromLTRB(12 * px, touch ? 2 : 4 * px, 6 * px, touch ? 2 : 4 * px),
                decoration: BoxDecoration(
                  color: c.fg.withValues(alpha: 0.035),
                  border: Border(
                    bottom: BorderSide(color: c.border.withValues(alpha: 0.75), width: px),
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Mermaid',
                        style: TapText.mono(11.0 * px, height: 15.5 * px, weight: FontWeight.w500, color: c.mutedFg),
                      ),
                    ),
                    if (source.trim().isNotEmpty)
                      _ToolbarButton(
                        px: px,
                        touch: touch,
                        fg: c.fg,
                        activeColor: copied ? c.success : null,
                        icon: copied ? TapIcon.check : TapIcon.copy,
                        stroke: copied ? 2.1 : 1.75,
                        label: copied ? '已复制' : '复制',
                        semantics: copied ? '已复制源码' : '复制源码',
                        onTap: onCopy,
                      ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 20),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                spacing: 8,
                children: [
                  Spinner(size: 14, color: c.mutedFg),
                  Text(
                    '正在生成图表…',
                    style: TapText.sans(12.5, height: 18, color: c.mutedFg, letterSpacing: noSpacing),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 全螢幕無損向量看圖器：以 [InteractiveViewer] 直接包裹 [CustomPaint]（[ScenePainter]），
/// 支援 0.5×–8× 向量縮放、平移、雙擊還原與複製原始碼。
class _MermaidFullscreenViewer extends StatefulWidget {
  const _MermaidFullscreenViewer({required this.scene, required this.source});

  final core.RenderScene scene;
  final String source;

  @override
  State<_MermaidFullscreenViewer> createState() => _MermaidFullscreenViewerState();
}

class _MermaidFullscreenViewerState extends State<_MermaidFullscreenViewer> {
  static const _minScale = 0.5;
  static const _maxScale = 8.0;

  final _controller = TransformationController();
  final _focus = FocusNode(debugLabel: 'mermaid-viewer');
  var _copied = false;
  Timer? _copyReset;
  Size _viewport = Size.zero;

  double get _scale => _controller.value.getMaxScaleOnAxis();

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onTransform);
  }

  void _onTransform() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _copyReset?.cancel();
    _controller
      ..removeListener(_onTransform)
      ..dispose();
    _focus.dispose();
    super.dispose();
  }

  void _close() => Navigator.of(context).maybePop();

  void _reset() => _controller.value = Matrix4.identity();

  void _zoomBy(double factor, [Offset? focal]) {
    final current = _controller.value;
    final scale = current.getMaxScaleOnAxis();
    final next = (scale * factor).clamp(_minScale, _maxScale);
    if ((next - scale).abs() < 0.001) return;
    final ratio = next / scale;
    final anchor = focal ?? _viewport.center(Offset.zero);
    final translation = current.getTranslation();
    _controller.value = Matrix4.identity()
      ..translateByDouble(
        anchor.dx - (anchor.dx - translation.x) * ratio,
        anchor.dy - (anchor.dy - translation.y) * ratio,
        0,
        1,
      )
      ..scaleByDouble(next, next, 1, 1);
  }

  void _doubleTap(TapDownDetails details) {
    if ((_scale - 1.0).abs() > 0.05) {
      _reset();
    } else {
      _zoomBy(2.5, details.localPosition);
    }
  }

  void _copy() {
    unawaited(Clipboard.setData(ClipboardData(text: widget.source)));
    _copyReset?.cancel();
    setState(() => _copied = true);
    _copyReset = Timer(const Duration(milliseconds: 1800), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      if (event is KeyDownEvent) _close();
      return KeyEventResult.handled;
    }
    final ch = event.character;
    if (ch == '+' || ch == '=' || key == LogicalKeyboardKey.numpadAdd) {
      _zoomBy(1.35);
      return KeyEventResult.handled;
    }
    if (ch == '-' || key == LogicalKeyboardKey.numpadSubtract) {
      _zoomBy(1 / 1.35);
      return KeyEventResult.handled;
    }
    if (ch == '0' || key == LogicalKeyboardKey.numpad0) {
      _reset();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final padding = MediaQuery.paddingOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final percent = (_scale * 100).round();
    Offset? doubleTapPos;

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: systemOverlayStyle(dark: theme.dark),
      child: DefaultTextStyle(
        style: TapText.sans(13, color: c.fg).copyWith(decoration: TextDecoration.none),
        child: Focus(
          focusNode: _focus,
          autofocus: true,
          skipTraversal: true,
          onKeyEvent: _onKey,
          child: Semantics(
            scopesRoute: true,
            namesRoute: true,
            explicitChildNodes: true,
            label: '图表全屏查看',
            child: ColoredBox(
              color: c.bg,
              child: Stack(
                children: [
                  Positioned.fill(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        _viewport = constraints.biggest;
                        return GestureDetector(
                          onDoubleTapDown: (details) => doubleTapPos = details.localPosition,
                          onDoubleTap: () {
                            if (doubleTapPos != null) _doubleTap(TapDownDetails(localPosition: doubleTapPos!));
                          },
                          child: InteractiveViewer(
                            transformationController: _controller,
                            minScale: _minScale,
                            maxScale: _maxScale,
                            boundaryMargin: const EdgeInsets.all(double.infinity),
                            child: SizedBox(
                              width: constraints.maxWidth,
                              height: constraints.maxHeight,
                              child: Padding(
                                padding: EdgeInsets.fromLTRB(
                                  20 * px,
                                  math.max(60 * px, padding.top + 48 * px),
                                  20 * px,
                                  math.max(64 * px, padding.bottom + 48 * px),
                                ),
                                child: Center(
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: CustomPaint(
                                      size: Size(widget.scene.size.width, widget.scene.size.height),
                                      painter: ScenePainter(widget.scene),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  Positioned(
                    top: math.max(12 * px, padding.top),
                    right: math.max(12 * px, padding.right),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 8 * px,
                      children: [
                        _ViewerPill(
                          px: px,
                          touch: touch,
                          label: _copied ? '已复制源码' : '复制源码',
                          onTap: _copy,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            spacing: 5 * px,
                            children: [
                              TapIconView(
                                _copied ? TapIcon.check : TapIcon.copy,
                                size: 14 * px,
                                color: _copied ? c.success : c.fg,
                              ),
                              Text(
                                _copied ? '已复制' : '复制源码',
                                style: TapText.sans(
                                  12 * px,
                                  height: 16 * px,
                                  weight: FontWeight.w500,
                                  color: _copied ? c.success : c.fg,
                                  letterSpacing: noSpacing,
                                ).copyWith(decoration: TextDecoration.none),
                              ),
                            ],
                          ),
                        ),
                        _ViewerPill(
                          px: px,
                          touch: touch,
                          square: true,
                          label: '关闭',
                          onTap: _close,
                          child: TapIconView(TapIcon.x, size: 18 * px, color: c.fg),
                        ),
                      ],
                    ),
                  ),
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: math.max(18 * px, padding.bottom),
                    child: Center(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 6 * px,
                        children: [
                          _ViewerPill(
                            px: px,
                            touch: touch,
                            square: true,
                            label: '缩小',
                            onTap: () => _zoomBy(1 / 1.35),
                            child: Text(
                              '−',
                              style: TapText.sans(
                                15 * px,
                                height: 18 * px,
                                weight: FontWeight.w500,
                                color: c.fg,
                              ).copyWith(decoration: TextDecoration.none),
                            ),
                          ),
                          _ViewerPill(
                            px: px,
                            touch: touch,
                            label: '当前缩放 $percent%，点击重置',
                            onTap: _reset,
                            child: Text(
                              '$percent%',
                              style:
                                  TapText.sans(
                                    12 * px,
                                    height: 16 * px,
                                    weight: FontWeight.w500,
                                    color: c.fg,
                                    letterSpacing: noSpacing,
                                  ).copyWith(
                                    decoration: TextDecoration.none,
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                  ),
                            ),
                          ),
                          _ViewerPill(
                            px: px,
                            touch: touch,
                            square: true,
                            label: '放大',
                            onTap: () => _zoomBy(1.35),
                            child: Text(
                              '+',
                              style: TapText.sans(
                                15 * px,
                                height: 18 * px,
                                weight: FontWeight.w500,
                                color: c.fg,
                              ).copyWith(decoration: TextDecoration.none),
                            ),
                          ),
                        ],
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

class _ViewerPill extends StatefulWidget {
  const _ViewerPill({
    required this.px,
    required this.touch,
    required this.label,
    required this.onTap,
    required this.child,
    this.square = false,
  });

  final double px;
  final bool touch;
  final String label;
  final VoidCallback onTap;
  final Widget child;
  final bool square;

  @override
  State<_ViewerPill> createState() => _ViewerPillState();
}

class _ViewerPillState extends State<_ViewerPill> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = widget.px;
    final height = widget.touch ? 38.0 : 32.0 * px;
    final radius = BorderRadius.circular(TapSizes.radiusPill);
    return FocusTap(
      onTap: widget.onTap,
      radius: height / 2,
      unit: px,
      child: Semantics(
        button: true,
        label: widget.label,
        onTap: widget.onTap,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: AnimatedContainer(
              duration: TapMotion.fast,
              width: widget.square ? height : null,
              height: height,
              padding: widget.square ? null : EdgeInsets.symmetric(horizontal: 12 * px),
              decoration: BoxDecoration(
                color: _hover ? c.buttonHoverBg : c.panelBg.withValues(alpha: 0.94),
                border: Border.all(color: c.borderStrong),
                borderRadius: radius,
              ),
              child: Center(widthFactor: widget.square ? null : 1, child: widget.child),
            ),
          ),
        ),
      ),
    );
  }
}

class _ToolbarButton extends StatefulWidget {
  const _ToolbarButton({
    required this.px,
    required this.touch,
    required this.fg,
    required this.icon,
    required this.label,
    required this.semantics,
    required this.onTap,
    this.activeColor,
    this.stroke,
  });

  final double px;
  final bool touch;
  final Color fg;
  final Color? activeColor;
  final TapIcon icon;
  final double? stroke;
  final String label;
  final String semantics;
  final VoidCallback onTap;

  @override
  State<_ToolbarButton> createState() => _ToolbarButtonState();
}

class _ToolbarButtonState extends State<_ToolbarButton> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final px = widget.px;
    final active = widget.activeColor;
    final color = active ?? (_hover ? widget.fg : widget.fg.withValues(alpha: 0.72));
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusXs * px,
      unit: px,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: Semantics(
          container: true,
          button: true,
          label: widget.semantics,
          onTap: widget.onTap,
          excludeSemantics: true,
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: widget.touch ? 34 : 0),
              child: Center(
                widthFactor: 1,
                child: AnimatedContainer(
                  duration: TapMotion.fast,
                  padding: EdgeInsets.symmetric(horizontal: 7 * px, vertical: widget.touch ? 5 : 3 * px),
                  decoration: BoxDecoration(
                    color: active != null
                        ? active.withValues(alpha: 0.14)
                        : _hover
                        ? widget.fg.withValues(alpha: 0.09)
                        : const Color(0x00000000),
                    borderRadius: BorderRadius.circular(TapSizes.radiusXs * px),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 4 * px,
                    children: [
                      TapIconView(widget.icon, size: 12.5 * px, stroke: widget.stroke, color: color),
                      Text(
                        widget.label,
                        style: TapText.sans(
                          11.0 * px,
                          height: 15.0 * px,
                          weight: FontWeight.w500,
                          color: color,
                          letterSpacing: noSpacing,
                        ),
                      ),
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

/// 寫法有誤（`.md-block.is-error`）：原文照程式碼區塊的樣子，附「复制源码」鈕與簡明錯誤資訊。
class _Broken extends StatelessWidget {
  const _Broken({
    required this.source,
    required this.size,
    required this.error,
    required this.px,
    required this.touch,
    required this.tools,
    required this.copied,
    required this.onCopy,
  });

  final String source;
  final double size;
  final Object error;
  final double px;
  final bool touch;
  final bool tools;
  final bool copied;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final c = codeTones(TapTheme.colorsOf(context), dark: TapTheme.of(context).dark);
    final mono = size * 0.84;
    if (!tools) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: c.codeBg,
              border: Border.all(color: c.codeBorder),
              borderRadius: BorderRadius.circular(TapSizes.radiusMd),
            ),
            child: Text(
              source,
              style: TapText.mono(mono, height: mono * 1.55, color: c.codeFg),
            ),
          ),
          Padding(
            // `.md-block-error` 的上外距 4 跟原文（`.md pre`）的下外距 0.7em 合併，取大的（14 號字是 8.2）。
            padding: EdgeInsets.only(top: math.max(4, mono * 0.7)),
            child: Text(
              '写法有误，先显示原文',
              style: TapText.sans(size * 0.85, height: size * 0.85 * 1.6, color: c.mutedFg),
            ),
          ),
        ],
      );
    }
    final detail = _briefError(error);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          decoration: BoxDecoration(
            color: c.codeBg,
            border: Border.all(color: c.codeBorder),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusMd, 1)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                SelectionContainer.disabled(
                  child: Container(
                    padding: EdgeInsets.fromLTRB(12 * px, touch ? 2 : 4 * px, 6 * px, touch ? 2 : 4 * px),
                    decoration: BoxDecoration(
                      color: c.codeFg.withValues(alpha: 0.045),
                      border: Border(
                        bottom: BorderSide(color: c.codeBorder.withValues(alpha: 0.75), width: px),
                      ),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Mermaid',
                            style: TapText.mono(
                              11.0 * px,
                              height: 15.5 * px,
                              weight: FontWeight.w500,
                              color: c.codeFg.withValues(alpha: 0.62),
                            ),
                          ),
                        ),
                        _ToolbarButton(
                          px: px,
                          touch: touch,
                          fg: c.codeFg,
                          activeColor: copied ? c.success : null,
                          icon: copied ? TapIcon.check : TapIcon.copy,
                          stroke: copied ? 2.1 : 1.75,
                          label: copied ? '已复制' : '复制源码',
                          semantics: copied ? '已复制源码' : '复制源码',
                          onTap: onCopy,
                        ),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  child: Text(
                    source,
                    style: TapText.mono(mono, height: mono * 1.55, color: c.codeFg),
                  ),
                ),
              ],
            ),
          ),
        ),
        Padding(
          // `.md-block-error` 的上外距 4 跟原文（`.md pre`）的下外距 0.7em 合併，取大的（14 號字是 8.2）。
          padding: EdgeInsets.only(top: math.max(4, mono * 0.7)),
          child: Text(
            '写法有误，先显示原文',
            style: TapText.sans(size * 0.85, height: size * 0.85 * 1.6, color: c.mutedFg),
          ),
        ),
        if (detail != null)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              detail,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TapText.mono(size * 0.78, height: size * 0.78 * 1.45, color: c.destructive),
            ),
          ),
      ],
    );
  }
}
