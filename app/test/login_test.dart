// 登入頁的截圖（淺色、深色，402×874），跟網頁端用 app/tool/spec/measure.mjs 量的 login 情境比；「记住此设备」的說明分
// 網頁版與原生版；配對中核對數字那一行的位置。
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/pair_link.dart' show scannedLoopbackNeedsLanMessage;
import 'package:tap_code/pages/login.dart';
import 'package:tap_code/pages/qr_scan.dart' show debugPairScanner;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show BrandMark;

import 'flutter_test_config.dart';
import 'golden_tones.dart';

Widget wrap(Widget page, Brightness brightness) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  home: TapThemeScope(
    brightness: brightness,
    child: DefaultTextStyle.merge(
      style: const TextStyle(fontFamily: testSans),
      child: page,
    ),
  ),
);

Future<void> phone(WidgetTester tester) async {
  tester.view.physicalSize = const Size(402 * 3, 874 * 3);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
}

/// 按鈕按不按得下（無障礙語意的 enabled）。
bool enabled(WidgetTester tester, String label) =>
    tester.getSemantics(find.bySemanticsLabel(label)).flagsCollection.isEnabled.toString().endsWith('isTrue');

void main() {
  for (final brightness in lightOnly) {
    testWidgets('登入頁（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(LoginPage(onConnect: (_, _) {}), brightness));
      await tester.pumpAndSettle();
      expect(find.text('Tap Code'), findsOneWidget);
      await expectLater(find.byType(LoginPage), matchesGoldenFile('goldens/login_${brightness.name}.png'));
    });
  }

  testWidgets('沒填憑據時「连接」按不下；填了網址與憑據才送出', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(LoginPage(onConnect: (_, _) {}), Brightness.light));
    await tester.pumpAndSettle();
    expect(enabled(tester, '连接'), isFalse);
    await tester.enterText(find.byType(EditableText).at(1), 'secret-token');
    await tester.pump();
    expect(enabled(tester, '连接'), isTrue);
    // 網址沒填：送出時說要填網址。
    await tester.tap(find.bySemanticsLabel('连接'));
    await tester.pumpAndSettle();
    expect(find.text('请输入网址'), findsOneWidget);
  });

  testWidgets('憑據裡有放不進請求標頭的字：直接說格式有誤，不去連', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(LoginPage(onConnect: (_, _) {}), Brightness.light));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).at(0), '127.0.0.1:1');
    await tester.enterText(find.byType(EditableText).at(1), '令牌 abc');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('连接'));
    await tester.pumpAndSettle();
    expect(find.text('访问凭据格式有误'), findsOneWidget);
  });

  testWidgets('用配对码登录：配對碼滿 8 位才能「配对」，可以改回訪問憑據', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(LoginPage(onConnect: (_, _) {}), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(find.text('用配对码登录'));
    await tester.pumpAndSettle();
    expect(find.text('配对码'), findsOneWidget);
    await tester.enterText(find.byType(EditableText).at(1), 'abcd-234');
    await tester.pump();
    for (final ch in ['A', 'B', 'C', 'D', '2', '3', '4']) {
      expect(find.text(ch), findsWidgets);
    }
    expect(enabled(tester, '配对'), isFalse);
    await tester.enterText(find.byType(EditableText).at(1), 'abcd-2345');
    await tester.pump();
    expect(enabled(tester, '配对'), isTrue);
    await expectLater(find.byType(LoginPage), matchesGoldenFile('goldens/login_pair_light.png'));
    await tester.tap(find.text('改用访问凭据登录'));
    await tester.pumpAndSettle();
    expect(find.text('访问凭据'), findsOneWidget);
  });

  // 核對登入頁整體縱向位置。「还没有 token？」那一塊的命令那一行在網頁端是外層 div 的字（13、行高 1.5）
  // 裡的行內 code，行框被撐到 20.4；App 以前只有等寬字自己的 17.4，卡片矮 3、置中之後往下 1.6。網頁端量的（402×874）：
  // 卡片 195.1 起、483.9 高（上下置中）；那一塊 594.9 起、84 高，命令的字框 610.9 起。
  testWidgets('登入頁：「还没有 token？」那一塊 84 高，命令的字框在塊頂下 16（命令那一行照外層的字撐高）', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(LoginPage(onConnect: (_, _) {}), Brightness.light));
    await tester.pumpAndSettle();
    final command = find.textContaining('tap-code token create', findRichText: true);
    final hint = tester.getRect(find.ancestor(of: command, matching: find.byType(Container)).first);
    expect(hint.height, closeTo(84, 0.6));
    final paragraph = tester.renderObject<RenderParagraph>(command);
    final glyphs = paragraph
        .getBoxesForSelection(const TextSelection(baseOffset: 0, extentOffset: 1))
        .first
        .toRect()
        .shift(paragraph.localToGlobal(Offset.zero));
    expect(glyphs.top - hint.top, closeTo(16, 0.6));
    // 原生版多一欄「网址」，卡片照樣上下置中。
    final card = tester.getRect(find.byType(BrandMark)).top;
    expect(card + (hint.bottom - card) / 2, closeTo(874 / 2, 0.5));
  });

  // 網頁版說明寫「这个浏览器」，原生版說明寫「这台设备」。
  testWidgets('「记住此设备」的說明：網頁版照網頁端寫「这个浏览器」，原生版寫「这台设备」', (tester) async {
    expect(rememberNote(web: true), '凭据与未发送的草稿保存在这个浏览器，可随时在设置中清除');
    expect(rememberNote(web: false), '凭据与未发送的草稿保存在这台设备，可随时在设置中清除');
    // 測試跑的是原生版。
    await phone(tester);
    await tester.pumpWidget(wrap(LoginPage(onConnect: (_, _) {}), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.text('凭据与未发送的草稿保存在这台设备，可随时在设置中清除'), findsOneWidget);
  });

  // 核對驗證碼數字的縱向位置（行高多出來的照比例分配，大半放在上面）。網頁端量的（402×874）：那一行
  // 446.8 起 47.4 高（上面隔 4），數字的字框上緣（行高多出來的上下各一半之後）離行框 7.1，墨 461–481。
  testWidgets('配對中的核對數字：上面隔 4、行框 47.4，數字的字框照 CSS 的上下各一半', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(const Center(child: PairCheck('4457')), Brightness.light));
    final box = tester.getRect(find.byType(PairCheck));
    final paragraph = tester.renderObject<RenderParagraph>(find.text('4457'));
    final origin = paragraph.localToGlobal(Offset.zero);
    final glyphs = paragraph
        .getBoxesForSelection(const TextSelection(baseOffset: 0, extentOffset: 4))
        .first
        .toRect()
        .shift(origin);
    expect(origin.dy - box.top, closeTo(4, 0.01));
    expect(paragraph.size.height, closeTo(47.4, 0.5));
    expect(glyphs.top - origin.dy, closeTo(7.1, 0.5));
    expect(find.bySemanticsLabel('核对数字 4457'), findsOneWidget);
  });

  testWidgets('已填局域网网址后扫到 127.0.0.1 二维码：保留已填局域网网址进入配对，可点「取消 / 修改地址」返回修改', (tester) async {
    debugPairScanner = (_) async => (address: 'http://127.0.0.1:3001', code: '0123456789abcdef0123456789abcdef');
    addTearDown(() => debugPairScanner = null);

    await phone(tester);
    await tester.pumpWidget(wrap(LoginPage(onConnect: (_, _) {}), Brightness.light));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(EditableText).at(0), '192.168.31.18:3001');
    await tester.pump();
    await tester.tap(find.text('扫描二维码'));
    await tester.pump();

    expect(find.byType(PairPhone), findsOneWidget);
    expect(find.text('正在连接 http://192.168.31.18:3001 …'), findsOneWidget);
    expect(find.textContaining('127.0.0.1'), findsNothing);

    await tester.tap(find.text('取消 / 修改地址'));
    await tester.pumpAndSettle();
    expect(find.byType(PairPhone), findsNothing);
    final urlField = tester.widget<EditableText>(find.byType(EditableText).at(0));
    expect(urlField.controller.text, 'http://192.168.31.18:3001');
  });

  testWidgets('未填网址时扫到 127.0.0.1 二维码：不盲目连接本机回环，提示填入局域网地址并聚焦网址栏', (tester) async {
    debugPairScanner = (_) async => (address: 'http://127.0.0.1:3001', code: '0123456789abcdef0123456789abcdef');
    addTearDown(() => debugPairScanner = null);

    await phone(tester);
    await tester.pumpWidget(wrap(LoginPage(onConnect: (_, _) {}), Brightness.light));
    await tester.pumpAndSettle();

    await tester.tap(find.text('扫描二维码'));
    await tester.pumpAndSettle();

    expect(find.byType(PairPhone), findsNothing);
    expect(find.text(scannedLoopbackNeedsLanMessage), findsOneWidget);
    final urlField = tester.widget<EditableText>(find.byType(EditableText).at(0));
    expect(urlField.controller.text, isEmpty);
    expect(urlField.focusNode.hasFocus, isTrue);
    expect(enabled(tester, '配对'), isFalse);

    await tester.enterText(find.byType(EditableText).at(0), '10.0.0.8:3001');
    await tester.pump();
    expect(enabled(tester, '配对'), isTrue);
  });
}
