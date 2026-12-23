// 右側欄「改动」在 git 狀態讀不到時的降級行為：
// - 沒有上一次的：寫「无法读取 git 状态：…」與「重试」，不一直停在「正在读取」；
// - 有上一次的：照樣列出，上面寫不是最新的；這時提交、放弃更改、撤销这段都停用（後端放弃更改前會重讀，重讀成功時放弃的是
//   畫面上沒看到的最新改動）；按「重试」讀成功後恢復。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/inspector.dart';
import 'package:tap_code/pages/session/changes_panel.dart';
import 'package:tap_code/state/git_feed.dart';

import 'login_test.dart' show phone, wrap;
import 'pages_fakes.dart' show PagesApi, PagesSpace;

Map<String, Object?> _status() => {
  'repo': true,
  'branch': 'main',
  'ahead': 0,
  'behind': 0,
  'files': [
    {'path': 'src/login.ts', 'kind': 'modified', 'added': 2, 'removed': 1, 'binary': false},
  ],
  'truncated': false,
};

Widget _panel(PagesSpace space, GitFeed feed, String session) => wrap(
  ChangesPanel(
    space: space,
    session: session,
    agent: 'claude',
    timeline: null,
    timelineLoading: false,
    git: feed,
    scope: ChangeScope.git,
    open: null,
    sheet: false,
    working: false,
    compose: 0,
    onScope: (_) {},
    onOpen: (_) {},
    onPreview: (_) {},
    onMissing: (_) {},
  ),
  Brightness.light,
);

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  testWidgets('沒有上一次的：寫出讀不到的原因與「重试」，重試成功後列出改動', (tester) async {
    await phone(tester);
    var fail = true;
    final api = PagesApi({'GET /sessions/s9/git': (_, _) => fail ? ApiError('git 太久没有回应', 400) : _status()});
    final space = PagesSpace(api);
    final feed = GitFeed(space, 's9');
    addTearDown(feed.dispose);
    await tester.pumpWidget(_panel(space, feed, 's9'));
    await tester.runAsync(feed.refresh);
    await _settle(tester);
    expect(find.textContaining('无法读取 git 状态：'), findsOneWidget);
    expect(find.textContaining('正在读取 git 状态'), findsNothing);
    fail = false;
    await tester.tap(find.text('重试'));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await _settle(tester);
    expect(find.textContaining('无法读取'), findsNothing);
    expect(find.text('login.ts'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('有上一次的：照樣列出並注明不是最新的；提交、放弃更改都停用，重試成功後恢復', (tester) async {
    await phone(tester);
    var fail = false;
    final api = PagesApi({'GET /sessions/s1/git': (_, _) => fail ? ApiError('git 太久没有回应', 400) : _status()});
    final space = PagesSpace(api);
    final feed = GitFeed(space, 's1')..settle(_status().cast<String, dynamic>());
    addTearDown(feed.dispose);
    await tester.pumpWidget(_panel(space, feed, 's1'));
    await _settle(tester);
    // 讀得到時：可以提交，檔案的操作裡有「放弃更改…」。
    expect(find.bySemanticsLabel(RegExp('^全部')), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('login.ts 的操作'));
    await _settle(tester);
    expect(find.text('放弃更改…'), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await _settle(tester);

    // 重新讀取失敗：畫面沿用上一次的，寫出不是最新的；提交與放弃更改都不在。
    fail = true;
    await tester.runAsync(feed.refresh);
    await _settle(tester);
    expect(find.textContaining('无法读取最新的 git 状态：'), findsOneWidget);
    expect(find.text('login.ts'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^全部')), findsNothing);
    await tester.tap(find.bySemanticsLabel('login.ts 的操作'));
    await _settle(tester);
    expect(find.text('放弃更改…'), findsNothing);
    // 看的操作照樣在。
    expect(find.text('标为已看'), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await _settle(tester);

    // 按「重试」讀成功：恢復。
    fail = false;
    await tester.tap(find.text('重试'));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await _settle(tester);
    expect(find.textContaining('无法读取最新的'), findsNothing);
    expect(find.bySemanticsLabel(RegExp('^全部')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
