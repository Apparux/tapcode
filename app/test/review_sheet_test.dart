// 「交叉审查」（lib/pages/review_sheet.dart）：淺色、深色的截圖跟網頁端量的 dock 情境加 REVIEW=1 比（審查「补上登录页的
// 测试」那個在 worktree 裡的任務），開始審查照假的後端收到的請求比。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/review_sheet.dart';

import 'pages_fakes.dart';

Session task() => pagesSession('task-done', {
  'name': '补上登录页的测试',
  'origin': 's1',
  'worktree': {
    'name': 'task-1112-p7q2',
    'path': '/var/tmp/tap-preview/flutter-pages/p/.tap-code/worktrees/task-1112-p7q2',
    'branch': 'tap/task-1112-p7q2',
    'base': 'main',
    'baseCommit': 'abc1234',
  },
});

PagesApi reviewApi({Object? created}) => PagesApi({
  'POST /sessions': (uri, body) =>
      created ??
      {
        'id': 'rev1',
        'projectId': 'p1',
        'title': 'web-app · codex',
        'agent': (body! as Map)['agent'],
        'createdAt': pagesNow,
        'status': 'running',
        'reviewOf': 'task-done',
      },
  'POST /sessions/rev1/queue': (uri, body) => {'id': 'q1', 'text': (body! as Map)['text'], 'state': 'queued'},
});

Future<void> openReview(WidgetTester tester, PagesApi api, {Brightness brightness = Brightness.light}) async {
  final target = task();
  final workspace = PagesWorkspace(api, sessions: [pagesSession('s1'), target]);
  await phone1x(tester);
  await tester.pumpWidget(
    pagesApp(
      Opener(
        open: (context) => showReviewSheet(context, space: workspace.space, session: target),
      ),
      brightness,
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('審查一個在 worktree 裡的任務（${brightness.name}）', (tester) async {
      await openReview(tester, reviewApi(), brightness: brightness);
      expect(find.text('审查分支 tap/task-1112-p7q2 相对 main 的改动（包括还没提交的）：在「补上登录页的测试」的目录里看，不改任何文件。'), findsOneWidget);
      // 預設用另一個 CLI。
      expect(find.text('Codex 用只读沙盒，不会停下来问你'), findsOneWidget);
      expect(find.text('Claude Code（同一个）'), findsOneWidget);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/review_${brightness.name}.png'));
    });
  }

  testWidgets('開始審查：唯讀地開在同一台、記著審查哪一個，那句話排進它的佇列', (tester) async {
    final api = reviewApi();
    await openReview(tester, api);
    await tester.enterText(find.byType(EditableText), '并发');
    await tester.pump();
    await tester.tap(named('开始审查'));
    await tester.pumpAndSettle();
    final body = api.sent('POST', '/sessions').single.$3! as Map;
    expect(body['agent'], 'codex');
    expect(body['reviewOf'], 'task-done');
    expect(body['args'], ['--sandbox', 'read-only', '--ask-for-approval', 'never']);
    final prompt = (api.sent('POST', '/sessions/rev1/queue').single.$3! as Map)['text'] as String;
    expect(prompt, contains('git diff main...HEAD'));
    expect(prompt, contains('重点看：并发'));
    expect(find.byType(ReviewSheet), findsNothing);
  });

  testWidgets('換成同一個 CLI 審查；開不成寫原因', (tester) async {
    final api = reviewApi(created: const ApiError('会话已达上限', 400));
    await openReview(tester, api);
    await tester.tap(named('Claude Code（同一个）'));
    await tester.pumpAndSettle();
    expect(find.text('Claude Code 不能改文件，看改动的 git 命令直接放行'), findsOneWidget);
    await tester.tap(named('开始审查'));
    await tester.pumpAndSettle();
    expect((api.sent('POST', '/sessions').single.$3! as Map)['agent'], 'claude');
    expect(find.text('会话已达上限'), findsOneWidget);
    expect(find.byType(ReviewSheet), findsOneWidget);
  });
}
