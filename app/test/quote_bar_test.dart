// 對話裡選字的小工具列（pages/session/quote_bar.dart 接在 conversation.dart）：選好一段字浮出「引用」「顺便问」；
// 觸控時在選取範圍下方，電腦上（滑鼠拖選）在上方；按「引用」交出整理過的字（整段在程式碼裡時標成程式碼）並取消選取；
// 沒有輸入卡也不能分叉時不出現。位置規則照網頁端 QuoteBar 的 measure。
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/quote_bar.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed;
import 'login_test.dart' show wrap;

final _events = [
  UserEvent(uuid: 'u1', at: 1000, text: '看一下'),
  AssistantEvent(uuid: 'a1', at: 1100, text: 'Hello quoting world\n\n```\nnpm test --watch\n```'),
];

typedef _Picked = ({String text, bool code});

Widget _view(
  TranscriptSource feed, {
  void Function(String, bool)? onQuote,
  void Function(String, bool)? onAside,
  bool? touch,
}) => Builder(
  builder: (context) => UiScale(
    touch: touch,
    child: ColoredBox(
      color: TapTheme.colorsOf(context).bg,
      child: Conversation(
        feed: feed,
        agent: 'claude',
        live: false,
        onMissing: (_) {},
        reply: (text, image) => MarkdownView(text, image: image),
        onQuote: onQuote,
        onAside: onAside,
      ),
    ),
  ),
);

/// 長按選一個字（觸控），等選好。
Future<void> _longPress(WidgetTester tester, Offset at) async {
  await tester.longPressAt(at);
  await tester.pumpAndSettle();
}

/// 一段字在畫面上的位置（RichText 的第一個字附近）。
Offset _wordIn(WidgetTester tester, String text, {double dx = 12}) {
  final rect = tester.getRect(
    find.byWidgetPredicate((widget) => widget is RichText && widget.text.toPlainText().contains(text)).first,
  );
  return Offset(rect.left + dx, rect.center.dy);
}

void main() {
  testWidgets('觸控：長按選字，工具列在選取範圍下方；「引用」交出選到的字並取消選取', (tester) async {
    await phone(tester);
    final picked = <_Picked>[];
    await tester.pumpWidget(
      wrap(
        _view(
          Fixed(_events),
          onQuote: (text, code) => picked.add((text: text, code: code)),
          onAside: (_, _) {},
          touch: true,
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(QuoteBar), findsNothing);
    final at = _wordIn(tester, 'Hello quoting world');
    await _longPress(tester, at);
    expect(find.byType(QuoteBar), findsOneWidget);
    expect(find.text('引用'), findsOneWidget);
    expect(find.text('顺便问'), findsOneWidget);
    // 下方：工具列的上緣在選的那一行底下 30 以外（讓開選取把手）。
    final bar = tester.getRect(find.text('引用'));
    expect(bar.top, greaterThan(at.dy + 20));
    await tester.tap(find.text('引用'));
    await tester.pumpAndSettle();
    expect(picked, [(text: 'Hello', code: false)]);
    expect(find.byType(QuoteBar), findsNothing);
  });

  testWidgets('整段在程式碼區塊裡選的字標成程式碼（引用時照原樣包在 ``` 裡）', (tester) async {
    await phone(tester);
    final picked = <_Picked>[];
    await tester.pumpWidget(
      wrap(
        _view(Fixed(_events), onQuote: (text, code) => picked.add((text: text, code: code)), touch: true),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await _longPress(tester, _wordIn(tester, 'npm test --watch', dx: 8));
    expect(find.text('顺便问'), findsNothing);
    await tester.tap(find.text('引用'));
    await tester.pumpAndSettle();
    expect(picked, [(text: 'npm', code: true)]);
  });

  testWidgets('電腦：滑鼠拖選，放開後工具列在選取範圍上方 8', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final picked = <_Picked>[];
    await tester.pumpWidget(
      wrap(
        _view(Fixed(_events), onQuote: (text, code) => picked.add((text: text, code: code)), touch: false),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    final line = tester.getRect(
      find
          .byWidgetPredicate((widget) => widget is RichText && widget.text.toPlainText().contains('Hello quoting'))
          .first,
    );
    final gesture = await tester.startGesture(Offset(line.left + 1, line.center.dy), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await gesture.moveTo(Offset(line.left + 60, line.center.dy));
    await tester.pump();
    // 拖選中還不出現。
    expect(find.byType(QuoteBar), findsNothing);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('引用'), findsOneWidget);
    final bar = tester.getRect(find.byType(QuoteBar).first);
    expect(tester.getRect(find.text('引用')).bottom, lessThan(line.top));
    expect(bar, isNotNull);
    await tester.tap(find.text('引用'));
    await tester.pumpAndSettle();
    expect(picked.single.text, startsWith('Hello'));
  });

  testWidgets('沒有輸入卡也不能分叉時，選字不出現工具列', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(_view(Fixed(_events), touch: true), Brightness.light));
    await tester.pumpAndSettle();
    await _longPress(tester, _wordIn(tester, 'Hello quoting world'));
    expect(find.byType(QuoteBar), findsNothing);
  });

  test('位置：觸控在下方（放不下時貼底），電腦在上方（放不下時在下方）', () {
    expect(quotePlace(top: 100, bottom: 120, center: 200, height: 700, touch: true), (
      center: 200.0,
      top: 150.0,
      above: false,
    ));
    expect(quotePlace(top: 600, bottom: 660, center: 200, height: 700, touch: true), (
      center: 200.0,
      top: 692.0,
      above: true,
    ));
    expect(quotePlace(top: 100, bottom: 120, center: 200, height: 700, touch: false), (
      center: 200.0,
      top: 92.0,
      above: true,
    ));
    expect(quotePlace(top: 40, bottom: 60, center: 200, height: 700, touch: false), (
      center: 200.0,
      top: 68.0,
      above: false,
    ));
  });
}
