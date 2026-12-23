// 「图表与公式」插件的公式（plugins/default/diagrams/src/main.ts 的 setMath）：`$…$` 這類 TeX 畫成數學式。網頁端用 KaTeX
// （throwOnError: false、strict: 'ignore'），這裡用 flutter_math_fork（KaTeX 的 Dart 版，用 KaTeX 的字型自己排版）。
// - 大小：diagrams.css 的 `.md-math .katex { font-size: 1.08em }`，是周圍字級的 1.08 倍；顏色跟著周圍的字。
// - 單獨成段的照 KaTeX 的 displayMode（MathStyle.display），附橫向捲動、右側微漸隱遮罩與「复制 TeX」輕按鈕；
//   行內的照 text，超窄屏以 FittedBox(scaleDown) 保護不右溢裁切。
// - 寫法有誤、或 flutter_math_fork 不支援的命令：照原文顯示，使用主題的 destructive 錯誤色。
// - 網頁版由 web_optimize.py 將 20 個 KaTeX 字型自首屏 FontManifest.json 抽離至 assets/math_fonts.json，首次渲染公式時
//   才透過 FontLoader 按需載入，避免無公式頁面在啟動時下載 20 個額外字型。
// 語法辨識（哪些算公式）在 lib/ui/markdown.dart 的 _MathInline、_MathBlock（照 web/src/markdown.ts）。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData, FontLoader, rootBundle;
import 'package:flutter/widgets.dart';
import 'package:flutter_math_fork/flutter_math.dart';

import '../../theme/theme.dart';
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/markdown.dart' show BlockFenceScope;
import '../../ui/no_select_tap.dart';
import '../../ui/ui_scale.dart';

/// 公式解析失敗時原文的預設錯誤色（對齊預設主題 `destructive`；有 [TapTheme] 時動態取用當前主題 `c.destructive`）。
final Color mathErrorColor = TapColors.light.destructive;

Future<void>? _katexLoading;
var _katexReady = !kIsWeb;

/// 網頁版首次顯示公式時載入被抽離首屏的 KaTeX 字型，只載一次；失敗也標記完成，不阻斷畫面。
Future<void> _ensureKatexFonts() {
  if (_katexReady) return Future<void>.value();
  return _katexLoading ??= () async {
    try {
      final raw = await rootBundle.loadString('math_fonts.json');
      final entries = (jsonDecode(raw) as List<Object?>).whereType<Map<String, Object?>>();
      await Future.wait([
        for (final entry in entries)
          if (entry['family'] case final String family)
            () async {
              final fonts = entry['fonts'];
              if (fonts is! List) return;
              final loader = FontLoader(family);
              var added = false;
              for (final item in fonts.whereType<Map<String, Object?>>()) {
                if (item['asset'] case final String asset) {
                  loader.addFont(rootBundle.load(asset));
                  added = true;
                }
              }
              if (added) await loader.load();
            }(),
      ]);
    } catch (_) {
      // 非建置後優化目錄（例如 dev server）或離線時：照引擎既有字型繪製。
    }
    _katexReady = true;
  }();
}

/// 一個公式（交給 Markdown 的 MathBuilder）。
Widget mathView(String tex, {required bool display, required TextStyle style}) {
  if (_katexReady) return _MathBody(tex: tex, display: display, style: style);
  return _LazyMath(tex: tex, display: display, style: style);
}

Widget _renderTex(BuildContext context, String tex, {required bool display, required TextStyle style}) {
  final size = (style.fontSize ?? 14) * 1.08;
  final errorColor = context.dependOnInheritedWidgetOfExactType<TapTheme>()?.colors.destructive ?? mathErrorColor;
  return Semantics(
    // 讀螢幕的工具念原文（網頁端的 KaTeX 另外帶 MathML）。
    label: tex,
    excludeSemantics: true,
    child: Math.tex(
      tex,
      mathStyle: display ? MathStyle.display : MathStyle.text,
      textStyle: TextStyle(fontSize: size, color: style.color),
      onErrorFallback: (error) => Text(tex, style: style.copyWith(color: errorColor)),
    ),
  );
}

class _MathBody extends StatelessWidget {
  const _MathBody({required this.tex, required this.display, required this.style});

  final String tex;
  final bool display;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    if (!display) {
      // 行內公式：超窄屏以 FittedBox(scaleDown) 保護不右溢裁切。
      return FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: _renderTex(context, tex, display: false, style: style),
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        if (!constraints.hasTightWidth) {
          return FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: _renderTex(context, tex, display: true, style: style),
          );
        }
        return _DisplayMathBlock(tex: tex, style: style, width: constraints.maxWidth);
      },
    );
  }
}

/// 塊級公式容器：置中並支援橫向捲動、超出時右側顯示微漸隱遮罩，並提供「复制 TeX」輕按鈕。
class _DisplayMathBlock extends StatefulWidget {
  const _DisplayMathBlock({required this.tex, required this.style, required this.width});

  final String tex;
  final TextStyle style;
  final double width;

  @override
  State<_DisplayMathBlock> createState() => _DisplayMathBlockState();
}

class _DisplayMathBlockState extends State<_DisplayMathBlock> {
  final _controller = ScrollController();
  var _showRightFade = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_sync);
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void didUpdateWidget(_DisplayMathBlock old) {
    super.didUpdateWidget(old);
    if (old.tex != widget.tex || old.width != widget.width) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
    }
  }

  @override
  void dispose() {
    _controller
      ..removeListener(_sync)
      ..dispose();
    super.dispose();
  }

  void _sync() {
    if (!mounted || !_controller.hasClients) return;
    final position = _controller.position;
    final show = position.maxScrollExtent > 1 && position.pixels < position.maxScrollExtent - 1;
    if (show != _showRightFade) setState(() => _showRightFade = show);
  }

  void _scheduleSync() {
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
    } else {
      _sync();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.dependOnInheritedWidgetOfExactType<TapTheme>()?.colors ?? TapColors.light;
    final showTools = BlockFenceScope.toolsOf(context);
    final body = Stack(
      children: [
        NotificationListener<ScrollMetricsNotification>(
          onNotification: (_) {
            _scheduleSync();
            return false;
          },
          child: SingleChildScrollView(
            controller: _controller,
            scrollDirection: Axis.horizontal,
            child: ConstrainedBox(
              constraints: BoxConstraints(minWidth: widget.width),
              child: Center(child: _renderTex(context, widget.tex, display: true, style: widget.style)),
            ),
          ),
        ),
        if (_showRightFade)
          Positioned(
            top: 0,
            right: 0,
            bottom: 0,
            width: 26,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(colors: [c.bg.withValues(alpha: 0), c.bg.withValues(alpha: 0.92)]),
                ),
              ),
            ),
          ),
      ],
    );
    if (!showTools) return body;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        SelectionContainer.disabled(
          child: Align(
            alignment: AlignmentDirectional.centerEnd,
            child: _CopyTexButton(tex: widget.tex, colors: c),
          ),
        ),
        const SizedBox(height: 4),
        body,
      ],
    );
  }
}

class _CopyTexButton extends StatefulWidget {
  const _CopyTexButton({required this.tex, required this.colors});

  final String tex;
  final TapColors colors;

  @override
  State<_CopyTexButton> createState() => _CopyTexButtonState();
}

class _CopyTexButtonState extends State<_CopyTexButton> {
  var _copied = false;
  var _hover = false;
  Timer? _reset;

  @override
  void dispose() {
    _reset?.cancel();
    super.dispose();
  }

  void _copy() {
    unawaited(Clipboard.setData(ClipboardData(text: widget.tex)));
    _reset?.cancel();
    setState(() => _copied = true);
    _reset = Timer(const Duration(milliseconds: 1800), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final c = widget.colors;
    final fg = _copied ? c.success : (_hover ? c.fg : c.mutedFg);
    return FocusTap(
      onTap: _copy,
      radius: TapSizes.radiusXs * px,
      unit: px,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: Semantics(
          container: true,
          button: true,
          label: _copied ? '已复制 TeX' : '复制 TeX',
          onTap: _copy,
          excludeSemantics: true,
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTap: _copy,
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: touch ? 32 : 0),
              child: Center(
                widthFactor: 1,
                child: AnimatedContainer(
                  duration: TapMotion.fast,
                  padding: EdgeInsets.symmetric(horizontal: 7 * px, vertical: touch ? 4 : 2.5 * px),
                  decoration: BoxDecoration(
                    color: _copied
                        ? c.success.withValues(alpha: 0.12)
                        : _hover
                        ? c.surface
                        : const Color(0x00000000),
                    border: Border.all(
                      color: _copied
                          ? c.success.withValues(alpha: 0.35)
                          : _hover
                          ? c.border
                          : const Color(0x00000000),
                      width: px,
                    ),
                    borderRadius: BorderRadius.circular(TapSizes.radiusXs * px),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 4 * px,
                    children: [
                      TapIconView(
                        _copied ? TapIcon.check : TapIcon.copy,
                        size: 11.5 * px,
                        stroke: _copied ? 2.1 : 1.75,
                        color: fg,
                      ),
                      Text(
                        _copied ? '已复制' : '复制 TeX',
                        style: TapText.sans(
                          10.5 * px,
                          height: 14.5 * px,
                          weight: FontWeight.w500,
                          color: fg,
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

class _LazyMath extends StatefulWidget {
  const _LazyMath({required this.tex, required this.display, required this.style});

  final String tex;
  final bool display;
  final TextStyle style;

  @override
  State<_LazyMath> createState() => _LazyMathState();
}

class _LazyMathState extends State<_LazyMath> {
  @override
  void initState() {
    super.initState();
    if (!_katexReady) {
      _ensureKatexFonts().then((_) {
        if (mounted) setState(() {});
      });
    }
  }

  @override
  Widget build(BuildContext context) => _MathBody(tex: widget.tex, display: widget.display, style: widget.style);
}
