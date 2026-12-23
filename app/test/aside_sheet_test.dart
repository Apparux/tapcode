// 「顺便问」（lib/pages/aside_sheet.dart）：淺色、深色的截圖跟網頁端量的 aside 情境比（app/tool/spec/pages.mjs：選第一則
// 回覆的第一段「测试结果：」），問出去照假的後端收到的請求比。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/cli/session.dart';
import 'package:tap_code/pages/aside_sheet.dart';

import 'golden_tones.dart';
import 'pages_fakes.dart';

PagesApi asideApi({Object? created}) => PagesApi({
  'POST /sessions': (uri, body) =>
      created ??
      {
        'id': 'ask1',
        'projectId': 'p1',
        'title': 'web-app · claude',
        'agent': 'claude',
        'createdAt': pagesNow,
        'status': 'running',
        'origin': 's1',
        'aside': true,
      },
  'PATCH /sessions/ask1': (uri, body) => <String, Object?>{},
  'POST /sessions/ask1/queue': (uri, body) => {'id': 'q1', 'text': (body! as Map)['text'], 'state': 'queued'},
});

Future<void> openAside(
  WidgetTester tester,
  PagesApi api, {
  String quote = '测试结果：',
  bool code = false,
  Map<String, Object?> session = const {},
  Brightness brightness = Brightness.light,
  void Function(String session, String text)? onUnqueued,
}) async {
  final from = pagesSession('s1', {
    'args': ['--model', 'opus', '--permission-mode', 'acceptEdits'],
    ...session,
  });
  final workspace = PagesWorkspace(api, sessions: [from]);
  await phone1x(tester);
  await tester.pumpWidget(
    pagesApp(
      Opener(
        open: (context) => showAsideSheet(
          context,
          space: workspace.space,
          session: from,
          quote: quote,
          code: code,
          last: () => const LastSettings(effort: 'high'),
          onUnqueued: onUnqueued,
        ),
      ),
      brightness,
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  for (final brightness in lightOnly) {
    testWidgets('選到的字與想问什么（${brightness.name}）', (tester) async {
      await openAside(tester, asideApi(), brightness: brightness);
      expect(find.text('测试结果：'), findsOneWidget);
      expect(find.text('Claude Code 带着这段对话到现在为止的内容来回答，只读：可以看文件，不会改。'), findsOneWidget);
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/aside_${brightness.name}.png'));
    });
  }

  testWidgets('問出去：唯讀地分叉、掛在這個會話底下、取名，那句話排進它的佇列，收起這一頁', (tester) async {
    final api = asideApi();
    await openAside(tester, api);
    // 還沒寫要問什麼：按不下。
    await tester.tap(named('问'), warnIfMissed: false);
    await tester.pump();
    expect(api.sent('POST', '/sessions'), isEmpty);
    await tester.enterText(find.byType(EditableText), '这是什么意思？');
    await tester.pump();
    await tester.tap(named('问'));
    await tester.pumpAndSettle();
    final body = api.sent('POST', '/sessions').single.$3! as Map;
    expect(body['forkOf'], 's1');
    expect(body['origin'], 's1');
    expect(body['aside'], true);
    final args = (body['args'] as List).cast<String>();
    expect(args.sublist(0, 2), ['--resume', '46129a1a-041f-4460-aa37-93dc26ec34ff']);
    expect(args, contains('--fork-session'));
    expect(args[args.indexOf('--permission-mode') + 1], 'default');
    expect(args, isNot(contains('acceptEdits')));
    expect(args[args.indexOf('--effort') + 1], 'high');
    expect(api.sent('PATCH', '/sessions/ask1').single.$3, {'name': '顺便问：这是什么意思？'});
    expect(api.sent('POST', '/sessions/ask1/queue').single.$3, {
      'text': '> 测试结果：\n\n这是什么意思？\n\n（这是顺便问的：只回答这个问题，不用改文件。）',
    });
    expect(find.byType(AsideSheet), findsNothing);
  });

  testWidgets('那句話排不進分出去的會話的佇列：交出去存成它的草稿，照樣收起這一頁', (tester) async {
    final api = asideApi();
    api.routes['POST /sessions/ask1/queue'] = (uri, body) => const ApiError('会话还没准备好', 409);
    final kept = <(String, String)>[];
    await openAside(tester, api, onUnqueued: (session, text) => kept.add((session, text)));
    await tester.enterText(find.byType(EditableText), '这是什么意思？');
    await tester.pump();
    await tester.tap(named('问'));
    await tester.pumpAndSettle();
    expect(kept, [('ask1', '> 测试结果：\n\n这是什么意思？\n\n（这是顺便问的：只回答这个问题，不用改文件。）')]);
    expect(find.byType(AsideSheet), findsNothing);
  });

  testWidgets('程式碼照原樣包在 ``` 裡；這一輪還在做時寫明；分不出去時寫原因', (tester) async {
    final api = asideApi(created: const ApiError('会话已达上限', 400));
    await openAside(
      tester,
      api,
      quote: 'npm test',
      code: true,
      session: {
        'cli': {'state': 'busy', 'since': pagesNow - 1000},
      },
    );
    expect(find.textContaining('这一轮还在做，分出去的只到现在为止。'), findsOneWidget);
    await tester.enterText(find.byType(EditableText), '为什么失败');
    await tester.pump();
    await tester.tap(named('问'));
    await tester.pumpAndSettle();
    expect(find.text('会话已达上限'), findsOneWidget);
    expect(find.byType(AsideSheet), findsOneWidget);
    expect(api.sent('POST', '/sessions/ask1/queue'), isEmpty);
  });

  testWidgets('還對不上這段對話時不分出去', (tester) async {
    final api = asideApi();
    await openAside(tester, api, session: {'agentSessionId': null});
    await tester.enterText(find.byType(EditableText), '问一下');
    await tester.pump();
    await tester.tap(named('问'));
    await tester.pumpAndSettle();
    expect(find.text('还对不上这段对话，没法分出去问'), findsOneWidget);
    expect(api.sent('POST', '/sessions'), isEmpty);
  });
}
