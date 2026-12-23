// 「搜索所有对话」（lib/pages/search_sheet.dart）：截圖跟網頁端量的 search 情境比（app/tool/spec/pages.mjs，QUERY=测试：一段
// 對話、兩處符合），換範圍、點結果照假的後端收到的請求與打開的對話比。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/agent_kinds.dart' show cliNames;
import 'package:tap_code/pages/search_sheet.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'pages_fakes.dart';

PagesApi searchApi() => PagesApi({
  'GET /search': (uri, body) => {
    'conversations': uri.queryParameters['scope'] == 'files'
        ? []
        : [
            {
              'agent': 'claude',
              'agentSessionId': 'c1',
              'cwd': '/var/tmp/tap-preview/flutter-pages/p',
              'title': '跑一下测试，看看哪里有问题',
              'updatedAt': pagesNow - 20000,
              'projectId': 'p1',
              'tapSessionId': 's1',
              'hits': [
                {'kind': 'prompt', 'snippet': '跑一下测试，看看哪里有问题', 'start': 3, 'length': 2, 'uuid': 'u1'},
                {
                  'kind': 'reply',
                  'snippet': '测试结果：  - **12 项通过** - 1 项失败：`login.test.ts` ```ts expect(token).toBeDefined()```',
                  'start': 0,
                  'length': 2,
                  'uuid': 'u2',
                },
              ],
              'total': 2,
            },
          ],
    'truncated': false,
    'indexed': 4,
  },
});

Future<List<(String, String?)>> openSearch(
  WidgetTester tester,
  PagesApi api, {
  Brightness brightness = Brightness.light,
  String initial = '测试',
  bool settle = true,
}) async {
  final opened = <(String, String?)>[];
  await phone1x(tester);
  await tester.pumpWidget(
    pagesApp(
      Opener(
        open: (context) => showSearchSheet(
          context,
          space: PagesSpace(api),
          projects: [
            Project.fromJson({'id': 'p1', 'name': 'web-app', 'path': '/var/tmp/tap-preview/flutter-pages/p'}),
          ],
          initial: initial,
          onOpen: (conversation, hit) => opened.add((conversation.agentSessionId, hit?.uuid)),
        ),
      ),
      brightness,
    ),
  );
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    // 推入的那一頁滑進來（250ms 左右）。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
  }
  return opened;
}

void main() {
  for (final brightness in lightOnly) {
    testWidgets('結果（${brightness.name}）', (tester) async {
      await openSearch(tester, searchApi(), brightness: brightness);
      expect(find.text('web-app · 刚刚'), findsOneWidget);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/search_${brightness.name}.png'));
    });
  }

  final idleNote = '搜索 ${cliNames(' 与 ')} 所有对话里的提问和回复，包括已经结束的、不是在 Tap-Code 开的。';

  testWidgets('還沒打字：寫能搜什麼；換到「改过的文件」換說明', (tester) async {
    final api = searchApi();
    await openSearch(tester, api, initial: '');
    expect(find.text(idleNote), findsOneWidget);
    await tester.tap(named('改过的文件'));
    await tester.pumpAndSettle();
    expect(find.text('找出改过某个文件的那几轮：输入文件名或路径的一部分。'), findsOneWidget);
    expect(api.requests, isEmpty);
    await tester.enterText(find.byType(EditableText), 'styles.css');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(api.requests.single.$2, '/search?q=styles.css&scope=files');
    expect(find.text('在 4 段对话里没有找到「styles.css」'), findsOneWidget);
  });

  // 網頁端 search 情境（還沒打字）：搜尋範圍 [20,106 362×28]，`.search-body` [20,146 362×120] 只給最小
  // 高度，說明 p.search-note [22,154 358×37.4] 照文流靠上（上下 8、左右 2）。以前 App 把說明放在 120 高的區塊裡上下置中，
  // 低 34；正在搜索、沒有找到、搜索失败是同一個說明，一起量。
  group('說明靠上，不在 120 高的區塊裡置中（手機，網頁端 154）', () {
    /// 說明的位置：搜尋範圍那一排的字跟網頁端一樣在 106–134 那一列的中間；說明左緣 22（區塊 20 加左 2，前面有轉圈時再加
    /// 14 與間隔 6）。
    Rect note(WidgetTester tester, String text) {
      expect(find.text(text), findsOneWidget);
      expect(tester.getRect(find.text('提问与回复')).center.dy, moreOrLessEquals(120, epsilon: 1));
      return tester.getRect(find.text(text));
    }

    testWidgets('還沒打字', (tester) async {
      await openSearch(tester, searchApi(), initial: '');
      final rect = note(tester, idleNote);
      expect(rect.left, moreOrLessEquals(22, epsilon: 0.5));
      expect(rect.top, moreOrLessEquals(154, epsilon: 1));
    });

    testWidgets('正在搜索（前面轉圈）', (tester) async {
      final api = searchApi()..hold.add('GET /search');
      // 一直在轉圈，等不到畫面停下來（pumpAndSettle）。
      await openSearch(tester, api, initial: '还在找', settle: false);
      final rect = note(tester, '正在搜索…第一次要先整理所有对话，可能要十几秒');
      expect(rect.left, moreOrLessEquals(22 + 14 + 6, epsilon: 0.5));
      expect(rect.top, moreOrLessEquals(154, epsilon: 1));
    });

    testWidgets('沒有找到', (tester) async {
      await openSearch(tester, searchApi(), initial: '没这个字');
      await tester.tap(named('改过的文件'));
      await tester.pumpAndSettle();
      expect(note(tester, '在 4 段对话里没有找到「没这个字」').top, moreOrLessEquals(154, epsilon: 1));
    });

    testWidgets('搜索失败', (tester) async {
      final api = PagesApi({'GET /search': (uri, body) => ApiError('后端没有回应', 500)});
      await openSearch(tester, api, initial: '会失败');
      expect(note(tester, '搜索失败：后端没有回应').top, moreOrLessEquals(154, epsilon: 1));
    });
  });

  testWidgets('點一段對話、點一處：交給打開的一方（面板先收起）', (tester) async {
    final opened = await openSearch(tester, searchApi());
    await tester.tap(named('回复'));
    await tester.pumpAndSettle();
    expect(opened, [('c1', 'u2')]);
    expect(find.text('搜索所有对话'), findsNothing);
  });

  testWidgets('電腦版（1280×860）：還沒打字時對話框照內容的高（296，置中），不撐到視窗高（網頁端 search 情境量的）', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: Opener(
          open: (context) =>
              showSearchSheet(context, space: PagesSpace(searchApi()), projects: const [], onOpen: (_, _) {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // 網頁端：對話框 [260,285 760×290]，右上角的關閉鍵 [977,296.5 32×32]，搜尋欄 40 高、撐滿（不再沿用會話欄
    // 同名樣式的外距之後量的；以前是 296 高、關閉鍵 293.5）。
    expect(tester.getRect(find.bySemanticsLabel('关闭').last).top, moreOrLessEquals(296.5, epsilon: 1.5));
    expect(tester.getRect(find.text('提问与回复')).top, moreOrLessEquals(394 + 4.6, epsilon: 2));
    // 說明 p.search-note [283,442 714×20.1]：照文流靠上，不在 120 高的區塊裡置中（以前低 43）。
    final note = tester.getRect(find.text(idleNote));
    expect(note.left, moreOrLessEquals(283, epsilon: 0.5));
    expect(note.top, moreOrLessEquals(442, epsilon: 1));
  });

  for (final brightness in lightOnly) {
    testWidgets('電腦版的結果：每一處 32.25 高（留白、小標的外距是固定的 CSS 像素）（${brightness.name}）', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans, brightness: brightness),
          builder: (context, child) => UiScale(
            touch: false,
            child: TapThemeScope(brightness: brightness, child: child!),
          ),
          home: Opener(
            open: (context) => showSearchSheet(
              context,
              space: PagesSpace(searchApi()),
              projects: [
                Project.fromJson({'id': 'p1', 'name': 'web-app', 'path': '/var/tmp/tap-preview/flutter-pages/p'}),
              ],
              initial: '测试',
              onOpen: (_, _) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // 網頁端（QUERY=测试）：「提问」那一處 [304,228 695×32.3]，下一處接著（260.3），留白 6、8 與小標上 1 都是固定的 CSS 像素
      // （以前照觸控的數再放大，一處 33.4）。
      final prompt = tester.getRect(find.bySemanticsLabel(RegExp(r'^提问 ')));
      final reply = tester.getRect(find.bySemanticsLabel(RegExp(r'^回复 ')));
      expect(prompt.height, moreOrLessEquals(32.25, epsilon: 0.3));
      expect(reply.top - prompt.top, moreOrLessEquals(32.25, epsilon: 0.3));
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/search_desktop_${brightness.name}.png'));
    });
  }

  test('stripSearchMarkdown 去除回覆摘要 Markdown 雜訊並精確換算高亮區間', () {
    final res = stripSearchMarkdown('结果：**重要** 见 `login.ts` ```ts code```', 5, 2);
    expect(res.text, '结果：重要 见 login.ts  code');
    final runes = res.text.runes.toList();
    expect(String.fromCharCodes(runes.sublist(res.start, res.start + res.length)), '重要');
    final heading = stripSearchMarkdown('## 标题测试', 3, 2);
    expect(heading.text, '标题测试');
    final hRunes = heading.text.runes.toList();
    expect(String.fromCharCodes(hRunes.sublist(heading.start, heading.start + heading.length)), '标题');
  });
}
