// 網頁版的插件綁定：以 Dart deferred loading 延遲載入程式碼高亮、KaTeX 公式與 Mermaid 圖表，
// 避免首屏登入頁、會話清單與純文字對話在開啟頁面時下載數 MB 的語法規則與繪圖引擎。
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import '../ui/markdown_plugins.dart';
import 'code_highlight/highlight.dart' deferred as hl_core;
import 'code_highlight/spans.dart' deferred as hl_spans;
import 'diagrams/math.dart' deferred as math_lib;
import 'diagrams/mermaid.dart' deferred as mermaid_lib;

var _highlightWanted = false;
var _mathWanted = false;

var _highlightReady = false;
Future<void>? _highlightLoading;

var _mathReady = false;
Future<void>? _mathLoading;

var _mermaidReady = false;
Future<void>? _mermaidLoading;

Future<void> _ensureHighlight() {
  if (_highlightReady) return Future<void>.value();
  return _highlightLoading ??= Future.wait([hl_core.loadLibrary(), hl_spans.loadLibrary()]).then((_) {
    _highlightReady = true;
    // 分塊載入完成後重新發佈 MarkdownPlugins，讓已渲染的程式碼區塊立刻套上語法著色。
    if (_highlightWanted) {
      markdownPlugins.value = buildPlatformMarkdownPlugins(highlight: _highlightWanted, math: _mathWanted);
    }
  });
}

Future<void> _ensureMath() {
  if (_mathReady) return Future<void>.value();
  return _mathLoading ??= math_lib.loadLibrary().then((_) => _mathReady = true);
}

Future<void> _ensureMermaid() {
  if (_mermaidReady) return Future<void>.value();
  return _mermaidLoading ??= mermaid_lib.loadLibrary().then((_) => _mermaidReady = true);
}

TextSpan? _highlightCode(String code, String language, TapColors colors, {int? limit}) {
  if (!_highlightReady) {
    _ensureHighlight();
    return null;
  }
  return hl_spans.highlightCode(code, language, colors, limit: limit);
}

Future<TextSpan?> _highlightCodeLater(String code, String language, TapColors colors, {int? limit}) async {
  await _ensureHighlight();
  return hl_spans.highlightCodeLater(code, language, colors, limit: limit);
}

String? _highlightHtml(String code, String language) {
  if (!_highlightReady) {
    _ensureHighlight();
    return null;
  }
  return hl_core.highlightHtml(code, language);
}

Widget _deferredMathView(String tex, {required bool display, required TextStyle style}) {
  if (_mathReady) return math_lib.mathView(tex, display: display, style: style);
  return _DeferredBuilder(
    load: _ensureMath,
    ready: () => _mathReady,
    fallback: Text(tex, style: style),
    builder: () => math_lib.mathView(tex, display: display, style: style),
  );
}

Widget _deferredMermaidBlock(String source, {required bool dark, required double size}) {
  if (_mermaidReady) return mermaid_lib.mermaidBlock(source, dark: dark, size: size);
  return _DeferredBuilder(
    load: _ensureMermaid,
    ready: () => _mermaidReady,
    fallback: Text(source, style: TapText.mono(size)),
    builder: () => mermaid_lib.mermaidBlock(source, dark: dark, size: size),
  );
}

class _DeferredBuilder extends StatefulWidget {
  const _DeferredBuilder({required this.load, required this.ready, required this.fallback, required this.builder});

  final Future<void> Function() load;
  final bool Function() ready;
  final Widget fallback;
  final Widget Function() builder;

  @override
  State<_DeferredBuilder> createState() => _DeferredBuilderState();
}

class _DeferredBuilderState extends State<_DeferredBuilder> {
  @override
  void initState() {
    super.initState();
    if (!widget.ready()) {
      widget.load().then((_) {
        if (mounted) setState(() {});
      });
    }
  }

  @override
  Widget build(BuildContext context) => widget.ready() ? widget.builder() : widget.fallback;
}

MarkdownPlugins buildPlatformMarkdownPlugins({required bool highlight, required bool math}) {
  _highlightWanted = highlight;
  _mathWanted = math;
  return MarkdownPlugins(
    highlight: highlight ? _highlightCode : null,
    highlightLater: highlight ? _highlightCodeLater : null,
    htmlHighlight: highlight ? _highlightHtml : null,
    math: math ? _deferredMathView : null,
    blocks: math ? const {'mermaid': _deferredMermaidBlock} : const {},
  );
}
