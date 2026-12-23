// 「比较方案」（lib/pages/compare_sheet.dart）與狀態列的「方案 A」（status_row.dart 的 PlanChip）：截圖跟網頁端量的 compare
// 情境比（app/tool/spec/pages.mjs，同一份資料：正在看的是方案 A，另有方案 B 與統籌），各個動作照回報的與假的後端收到的
// 請求比。
import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/worktree.dart' show WorktreeKind;
import 'package:tap_code/pages/compare_sheet.dart';
import 'package:tap_code/pages/session/status_row.dart' show PlanChip;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart';

final _now = DateTime(2026, 11, 12, 10, 30).millisecondsSinceEpoch;
const _group = 'cmp-1112';

Map<String, Object?> _tree(String name) => {
  'name': name,
  'path': '/var/tmp/tap-preview/flutter-pages/p/.tap-code/worktrees/$name',
  'branch': 'tap/$name',
  'base': 'main',
  'baseCommit': 'abc1234',
};

Session _plan(String id, String letter, Map<String, Object?> fields) => pagesSession(id, {
  'createdAt': _now - 600000,
  'topic': null,
  'compare': {'id': _group, 'plan': letter, 'plans': 2},
  'worktree': _tree('plan-1112-${letter.isEmpty ? 'lead' : letter.toLowerCase()}'),
  'cli': {
    'state': 'idle',
    'since': _now - 60000,
    'workedMs': 185000,
    'step': {'text': '改好了，测试都通过'},
  },
  'activity': {'lastOutputAt': _now - 60000},
  ...fields,
});

List<Session> compareSessions({bool lead = true, bool brief = false}) => [
  _plan('s1', 'A', {'name': '登录页加上密码校验'}),
  _plan('plan-b', 'B', {
    'name': '登录页加上密码校验',
    'agent': 'codex',
    'cli': {'state': 'busy', 'since': _now - 125000, 'workingSince': _now - 125000},
  }),
  if (lead)
    _plan('plan-lead', '', {
      'name': '统筹：登录页加上密码校验',
      'compare': {'id': _group, 'plan': '', 'plans': 2, 'lead': true, 'brief': ?(brief ? '比较各方案' : null)},
      'createdAt': _now - 610000,
      if (brief) 'cli': {'state': 'idle', 'since': _now - 600000},
    }),
];

Map<String, Object?> _file(String path, int added, int removed) => {
  'path': path,
  'status': 'modified',
  'added': added,
  'removed': removed,
};

PagesApi compareApi() => PagesApi({
  'GET /sessions/s1/worktree/changes': (uri, body) => {
    'base': 'main',
    'commits': 2,
    'truncated': false,
    'files': [
      _file('src/login/form.tsx', 96, 8),
      _file('src/login/form.test.tsx', 24, 0),
      _file('src/login/validate.ts', 31, 0),
      _file('package.json', 1, 1),
      _file('README.md', 6, 2),
    ],
  },
  'GET /sessions/plan-b/worktree/changes': (uri, body) => {
    'base': 'main',
    'commits': 0,
    'truncated': false,
    'files': <Object>[],
  },
  'GET /sessions/plan-lead/worktree/changes': (uri, body) => {
    'base': 'main',
    'commits': 1,
    'truncated': false,
    'files': [_file('src/login.ts', 14, 3)],
  },
  'POST /sessions/plan-lead/brief': (uri, body) => {'ok': true},
});

/// 按了什麼：打開、看改動、worktree 的哪一種畫面。
class CompareTaps {
  final opened = <String>[];
  final changes = <String>[];
  final worktree = <(String, WorktreeKind)>[];
}

Future<(PagesWorkspace, CompareTaps)> openCompare(
  WidgetTester tester,
  PagesApi api, {
  List<Session>? sessions,
  Brightness brightness = Brightness.light,
  bool desktop = false,
}) async {
  final workspace = PagesWorkspace(api, sessions: sessions ?? compareSessions());
  final taps = CompareTaps();
  Widget opener() => Opener(
    open: (context) => showCompareSheet(
      context,
      space: workspace.space,
      group: _group,
      activeId: () => 's1',
      onOpen: taps.opened.add,
      onChanges: taps.changes.add,
      onWorktree: (id, kind) => taps.worktree.add((id, kind)),
    ),
  );
  if (desktop) {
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
        home: opener(),
      ),
    );
  } else {
    await phone1x(tester);
    await tester.pumpWidget(pagesApp(opener(), brightness));
  }
  await tester.pumpAndSettle();
  return (workspace, taps);
}

void main() {
  Future<void> fixed(Future<void> Function() body) =>
      withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(_now)), body);

  for (final brightness in Brightness.values) {
    testWidgets('比较方案：統籌、正在看的方案 A、還在做的方案 B（${brightness.name}）', (tester) async {
      await fixed(() async {
        await openCompare(tester, compareApi(), brightness: brightness);
        expect(
          find.text('同一句话，2 个方案各在自己的 worktree 里做。统筹会话在各方案做完后比较它们、吸收各自的长处，做出最终版本；满意就把它合并回 main。也可以直接挑一个方案合并。'),
          findsOneWidget,
        );
        expect(find.text('改了 5 个文件'), findsOneWidget);
        expect(find.text('还有 1 个文件'), findsOneWidget);
        expect(find.text('正在看'), findsOneWidget);
        expect(find.text('工作中 · 2 分钟'), findsOneWidget);
        expect(find.text('还没有改动'), findsOneWidget);
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/compare_${brightness.name}.png'));
      });
    });
  }

  testWidgets('比较方案：電腦上並排', (tester) async {
    await fixed(() async {
      await openCompare(tester, compareApi(), desktop: true);
      // 統籌佔整列，方案 A、B 並排各佔一半：統籌在格線外面，空的欄收掉（以前是三欄裡的兩欄，右邊空一欄）。
      final lead = tester.getRect(find.bySemanticsLabel('统筹'));
      final a = tester.getRect(find.bySemanticsLabel('方案 A'));
      final b = tester.getRect(find.bySemanticsLabel('方案 B'));
      expect(a.top, b.top);
      expect(a.height, b.height);
      expect(a.left, lead.left);
      expect(b.right, closeTo(lead.right, 0.01));
      expect(a.width, closeTo(b.width, 0.01));
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/compare_desktop_light.png'));
    });
  });

  testWidgets('打开、看改动、删除…、采用…：先收起這一頁再回報', (tester) async {
    await fixed(() async {
      final (_, taps) = await openCompare(tester, compareApi());
      await tester.tap(named('打开').first);
      await tester.pumpAndSettle();
      expect(taps.opened, ['plan-lead']);
      expect(find.byType(CompareSheet), findsNothing);
    });
  });

  testWidgets('看改动、删除…、采用这个方案…；沒有改動的方案按不下看改动', (tester) async {
    await fixed(() async {
      final api = compareApi();
      var (_, taps) = await openCompare(tester, api);
      await tester.tap(named('看改动').at(1));
      await tester.pumpAndSettle();
      expect(taps.changes, ['s1']);

      await tester.pumpWidget(const SizedBox());
      (_, taps) = await openCompare(tester, compareApi());
      // 方案 B 還沒有改動：看改动按不下。
      await tester.ensureVisible(named('看改动').last);
      await tester.pumpAndSettle();
      await tester.tap(named('看改动').last, warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(taps.changes, isEmpty);
      await tester.tap(named('删除…').last);
      await tester.pumpAndSettle();
      expect(taps.worktree, [('plan-b', WorktreeKind.remove)]);

      await tester.pumpWidget(const SizedBox());
      (_, taps) = await openCompare(tester, compareApi());
      await tester.tap(named('采用这个方案…').first);
      await tester.pumpAndSettle();
      expect(taps.worktree, [('s1', WorktreeKind.merge)]);
    });
  });

  testWidgets('統籌還在等各方案做完：现在开始统筹；沒有統籌時挑一個合併', (tester) async {
    await fixed(() async {
      final api = compareApi();
      await openCompare(tester, api, sessions: compareSessions(brief: true));
      expect(find.text('等各方案做完，会自动开始统筹'), findsOneWidget);
      await tester.tap(named('现在开始统筹'));
      await tester.pumpAndSettle();
      expect(api.sent('POST', '/sessions/plan-lead/brief'), hasLength(1));

      await tester.pumpWidget(const SizedBox());
      await openCompare(tester, compareApi(), sessions: compareSessions(lead: false));
      expect(find.text('同一句话，2 个方案各在自己的 worktree 里做。挑一个合并回 main，其他的可以删除。'), findsOneWidget);
      expect(named('采用最终版本…'), findsNothing);
    });
  });

  testWidgets('這一組都不在了：自己收起來', (tester) async {
    await fixed(() async {
      final (workspace, _) = await openCompare(tester, compareApi());
      workspace.space.settle('delete', {'s1', 'plan-b', 'plan-lead'}, _now);
      await tester.pumpAndSettle();
      expect(find.byType(CompareSheet), findsNothing);
    });
  });

  testWidgets('狀態列的「方案 A」、統籌與等各方案做完', (tester) async {
    var taps = 0;
    Future<void> chip(Compare compare) async {
      await tester.pumpWidget(
        pagesApp(
          Center(
            child: PlanChip(compare: compare, onTap: () => taps += 1),
          ),
          Brightness.light,
        ),
      );
    }

    await chip(const Compare(id: _group, plan: 'A', plans: 2));
    expect(find.text('方案 A'), findsOneWidget);
    expect(named('方案 A，共 2 个方案，打开比较'), findsOneWidget);
    await tester.tap(named('方案 A'));
    expect(taps, 1);
    await chip(const Compare(id: _group, plan: '', plans: 3, lead: true, brief: '比较'));
    expect(find.text('统筹 · 等各方案做完'), findsOneWidget);
    expect(named('统筹 3 个方案，打开比较'), findsOneWidget);
  });
}
