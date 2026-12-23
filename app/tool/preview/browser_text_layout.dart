// Flutter 3.50 瀏覽器文字排版驗收：真實對話、縮放、選取、中文與延遲載入字型，不連後端。
// --wasm --target tool/preview/browser_text_layout.dart；?browserTextLayout=1 走明確的預覽入口。
import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrintSynchronously;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'web_font_weights.dart';

const _mixed = '中英混排 alpha e\u0301 😀 👩🏽‍💻 中文结束';

class _Feed extends ChangeNotifier implements TranscriptSource {
  _Feed(List<TranscriptEvent> list) : events = EventLog.of(list), timeline = buildTimeline(list);
  @override
  bool get loaded => true;
  @override
  String? get reason => null;
  @override
  bool get more => false;
  @override
  bool get older => false;
  @override
  final EventLog events;
  @override
  final Timeline timeline;
  @override
  List<Subagent> get subagents => const [];
  @override
  Future<void> loadOlder() async {}
  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) => Future.error(StateError('预览没有图片'));
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(Uri.base.queryParameters['fontWeights'] == '1' ? const WebFontWeights() : const _Probe());
}

class _Probe extends StatefulWidget {
  const _Probe();
  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe> {
  final pane = GlobalKey();
  late final feed = _Feed([
    AssistantEvent(
      uuid: 'text-layout',
      at: 1,
      text: [for (var i = 0; i < 120; i++) 'ROW_${i.toString().padLeft(3, '0')} **$_mixed**'].join('\n\n'),
    ),
  ]);
  var family = 'Inter';
  var loaded = false;
  bool scheduled = false;

  void report() {
    // 效能量測時停用逐段幾何診斷，避免量測本身佔用捲動畫格。
    if (Uri.base.queryParameters['geometry'] == '0') return;
    if (!mounted || scheduled) return;
    scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      scheduled = false;
      final context = pane.currentContext;
      if (context is! Element) return;
      final rows = <Map<String, Object>>[];
      final seen = <RenderParagraph>{};
      void visit(Element element) {
        final object = element.renderObject;
        if (object is RenderParagraph && object.attached && object.hasSize && seen.add(object)) {
          final text = object.text.toPlainText();
          final match = RegExp(r'ROW_\d{3}').firstMatch(text);
          if (match != null) {
            final boxes = object.getBoxesForSelection(TextSelection(baseOffset: match.start, extentOffset: match.end));
            if (boxes.isNotEmpty) {
              final rect = MatrixUtils.transformRect(object.getTransformTo(null), boxes.first.toRect());
              if (rect.bottom > 90 &&
                  rect.top < View.of(context).physicalSize.height / View.of(context).devicePixelRatio - 80) {
                rows.add({
                  'text': text,
                  'font': object.text.style?.fontFamily ?? '',
                  'x': rect.left,
                  'y': rect.top,
                  'width': rect.width,
                  'height': rect.height,
                });
              }
            }
          }
        }
        element.visitChildren(visit);
      }

      visit(context);
      final painter = TextPainter(
        textDirection: TextDirection.ltr,
        text: TextSpan(
          text: 'WWWiii $_mixed',
          style: TextStyle(fontFamily: family, fontSize: 20),
        ),
      )..layout();
      debugPrintSynchronously(
        'TEXT_LAYOUT_PROBE ${jsonEncode({'rows': rows, 'font': family, 'loaded': loaded, 'width': painter.width})}',
      );
      painter.dispose();
    });
  }

  Future<void> loadFont() async {
    // 網頁專用清單不打包額外字型；以另一個名字登記已打包字重，保留延遲載入的量測。
    ByteData data;
    try {
      data = await rootBundle.load('assets/fonts/web/Inter-700.woff2');
    } catch (_) {
      // 直接用原生 pubspec 建此工具時，沿用原本的字型資產。
      data = await rootBundle.load('assets/fonts/Inter-700.ttf');
    }
    await (FontLoader('BrowserLayoutLate')..addFont(Future.value(data))).load();
    if (!mounted) return;
    setState(() {
      family = 'BrowserLayoutLate';
      loaded = true;
    });
    report();
  }

  @override
  void dispose() {
    feed.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final query = Uri.base.queryParameters;
    final touch = query['touch'] == '1';
    final dark = query['dark'] == '1';
    report();
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      builder: (context, child) => UiScale(
        touch: touch,
        size: int.tryParse(query['size'] ?? '') ?? 14,
        child: TapThemeScope(brightness: dark ? Brightness.dark : Brightness.light, child: child!),
      ),
      home: Builder(
        builder: (context) => Material(
          color: TapTheme.colorsOf(context).bg,
          child: Column(
            children: [
              SizedBox(
                height: 90,
                child: Column(
                  children: [
                    TextButton(onPressed: loadFont, child: const Text('加载测试字体')),
                    Text(
                      'FONT-LATE WWWiii 中文',
                      style: TextStyle(fontFamily: family, fontSize: 20, color: TapTheme.colorsOf(context).fg),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: NotificationListener<ScrollNotification>(
                  onNotification: (_) {
                    report();
                    return false;
                  },
                  child: SizedBox.expand(
                    key: pane,
                    child: DefaultTextStyle.merge(
                      style: TextStyle(fontFamily: family),
                      child: Conversation(
                        feed: feed,
                        agent: 'codex',
                        live: false,
                        onMissing: (_) {},
                        onQuote: (_, _) {},
                        reply: (text, image) => ChatText(
                          size: 14,
                          face: TapFace(family, fallback: const ['NotoSansSC']),
                          child: MarkdownView(text, image: image),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 80),
            ],
          ),
        ),
      ),
    );
  }
}
