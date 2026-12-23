// 「管理会话」（lib/pages/session_manage.dart、session_pages.dart、lib/cli/claude_rules.dart、codex_rules.dart）：淺色、深色的
// 截圖跟網頁端量的 manage 情境比（app/tool/spec/pages.mjs：總覽、权限、本项目 · 只给自己、删除的確認，手機 402×874），位置照
// 量到的數字比；改名、置頂、刪除、加減規則照假的後端收到的請求比。資料跟量的時候同一份（測試後端的專案設定檔）。
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/cli/claude_rules.dart' show PermissionRules;
import 'package:tap_code/pages/session_manage.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/agent_pages.dart' show Entry;
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'pages_fakes.dart';

const _dir = '/var/tmp/tap-preview/flutter-pages/p';

const _local = '''{
  "permissions": {
    "allow": [
      "Bash(npm run test:*)",
      "Bash(git status)",
      "Read(./docs/**)"
    ],
    "additionalDirectories": [
      "/data/shared"
    ]
  }
}
''';

const _project = '''{
  "permissions": {
    "deny": [
      "Read(./.env)"
    ]
  }
}
''';

Map<String, dynamic> _file(String id, String label, String note, {bool exists = true, String format = 'json'}) => {
  'id': id,
  'label': label,
  'path': '$_dir/$label',
  'format': format,
  'note': note,
  'exists': exists,
  if (exists) 'modified': DateTime(2026, 11, 12, 15, 10).millisecondsSinceEpoch,
};

/// 假的後端：會話 s1 的設定、兩個專案設定檔（存了就換內容）、全域設定、用量，與改名、置頂、刪除這些操作。
PagesApi manageApi() {
  final files = {'local': _local, 'project': _project};
  final etags = {'local': 'e1', 'project': 'p1'};
  late final PagesApi api;
  api = PagesApi({
    'GET /sessions/s1/settings': (uri, body) => {
      'agent': 'claude',
      'dir': _dir,
      'running': true,
      'granted': [],
      'files': [
        _file('local', '.claude/settings.local.json', '这个项目只给自己的设置：在这个项目选「不再询问」批准的操作记在这里，不提交 git'),
        _file('project', '.claude/settings.json', '这个项目共享的设置：会提交到 git，项目里所有人都用'),
        _file('memory', 'CLAUDE.md', '项目说明：这个项目的对话一开始都会读到', format: 'markdown'),
        _file('memory-local', 'CLAUDE.local.md', '只给自己的项目说明，不提交 git', exists: false, format: 'markdown'),
      ],
    },
    for (final id in ['local', 'project']) ...{
      'GET /sessions/s1/settings/$id': (uri, body) => {
        'path': '$_dir/.claude/${id == 'local' ? 'settings.local.json' : 'settings.json'}',
        'content': files[id],
        'etag': etags[id],
        'exists': true,
        'format': 'json',
      },
      'PUT /sessions/s1/settings/$id': (uri, body) {
        final request = body! as Map;
        if (request['etag'] != etags[id]) return const ApiError('文件已被修改', 409);
        files[id] = request['content'] as String;
        etags[id] = '${etags[id]}+';
        return {'etag': etags[id]};
      },
    },
    'GET /agents/claude/files/settings': (uri, body) => {
      'path': '~/.claude/settings.json',
      'content': jsonEncode({
        'permissions': {
          'allow': ['WebFetch(domain:github.com)'],
          'ask': ['Bash(git push:*)'],
        },
      }),
      'etag': 'g1',
      'exists': true,
      'format': 'json',
    },
    'GET /sessions/s1/usage': (uri, body) => {
      'generatedAt': pagesNow,
      'total': {'input': 1800, 'output': 80, 'cacheRead': 0, 'cacheWrite': 0, 'costUsd': 0.0088},
      'byModel': [
        {
          'agent': 'claude',
          'model': 'claude-opus-5-5',
          'input': 1800,
          'output': 80,
          'cacheRead': 0,
          'cacheWrite': 0,
          'messages': 2,
          'costUsd': 0.0088,
        },
      ],
      'conversations': [],
      'costPartial': false,
    },
    'PATCH /sessions/s1': (uri, body) => {},
    'PUT /sessions/s1/pin': (uri, body) => {},
    'DELETE /sessions/s1/pin': (uri, body) => {},
    'POST /sessions/s1/terminate': (uri, body) => {},
    'POST /sessions/batch': (uri, body) => {'done': (body! as Map)['ids'], 'failed': []},
  });
  return api;
}

/// 打開「管理会话」；讀用量的推送沒來，2 秒後用一般請求讀。
Future<({PagesApi api, PagesWorkspace workspace, List<Set<String>> removed})> openManage(
  WidgetTester tester, {
  Brightness brightness = Brightness.light,
  Map<String, Object?> fields = const {},
}) async {
  final api = manageApi();
  final workspace = PagesWorkspace(api, sessions: [pagesSession('s1', fields)]);
  final removed = <Set<String>>[];
  await phone1x(tester);
  await tester.pumpWidget(
    pagesApp(
      Opener(
        open: (context) => showSessionManage(context, workspace: workspace, sessionId: 's1', onRemoved: removed.add),
      ),
      brightness,
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(seconds: 3));
  await tester.pumpAndSettle();
  return (api: api, workspace: workspace, removed: removed);
}

Rect rectOf(WidgetTester tester, Finder finder) => tester.getRect(finder.first);

void main() {
  for (final brightness in lightOnly) {
    testWidgets('總覽（${brightness.name}）', (tester) async {
      await openManage(tester, brightness: brightness);
      expect(find.text('跑一下测试，看看哪里有问题'), findsWidgets);
      expect(find.text('<\$0.01 · 1.88k tokens'), findsOneWidget);
      expect(find.text('本项目 4 条'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (widget) => widget is Entry && widget.value == '.claude/settings.local.json、.claude/settings.json 等 3 个',
        ),
        findsOneWidget,
      );
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/manage_${brightness.name}.png'));
    });

    testWidgets('本项目 · 只给自己（${brightness.name}）', (tester) async {
      await openManage(tester, brightness: brightness);
      await tester.tap(named('权限'));
      await tester.pumpAndSettle();
      if (brightness == Brightness.light) {
        expect(find.text('允许 3'), findsOneWidget);
        expect(find.text('拒绝 1'), findsOneWidget);
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/manage_permissions_light.png'));
      }
      await tester.tap(named('本项目 · 只给自己'));
      await tester.pumpAndSettle();
      expect(find.text('Bash(npm run test:*)'), findsOneWidget);
      expect(find.text('/data/shared'), findsOneWidget);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/manage_local_${brightness.name}.png'));
    });
  }

  testWidgets('總覽的 Bento 頭卡與各區塊依序排列', (tester) async {
    await openManage(tester);
    // 頂部 Bento 狀態頭卡包含 38×38 CLI 圖示框，接著自動保存狀態列、名稱與置頂、工作目錄、設定與紀錄依序排列。
    final icon = rectOf(
      tester,
      find.byWidgetPredicate((widget) => widget is Container && widget.constraints?.minWidth == 38),
    );
    final saveStatus = rectOf(tester, find.text('更改自动保存'));
    final nameLabel = rectOf(tester, find.text('名称'));
    final directory = tester.getRect(find.byWidgetPredicate((widget) => widget is Entry && widget.label == '工作目录'));
    final settingsTitle = rectOf(tester, find.text('设置'));
    final files = tester.getRect(find.byWidgetPredicate((widget) => widget is Entry && widget.label == '项目里的设置文件'));
    final recordsTitle = rectOf(tester, find.text('记录'));
    expect(saveStatus.top, greaterThan(icon.bottom));
    expect(nameLabel.top, greaterThan(saveStatus.bottom));
    expect(directory.top, greaterThan(rectOf(tester, find.text('置顶')).bottom));
    expect(settingsTitle.top, greaterThan(directory.bottom));
    expect(files.top, greaterThan(settingsTitle.bottom));
    expect(recordsTitle.top, greaterThan(files.bottom));
  });

  testWidgets('工作目錄列顯示會話目錄，確認切換後收起管理頁', (tester) async {
    final (:api, :workspace, removed: _) = await openManage(tester, fields: {'directory': '/srv/site/web'});
    api.routes['GET /sessions/s1/directory'] = (_, _) => {'path': '/srv/site/web'};
    api.routes['GET /fs/suggest'] = (_, _) => {'home': '/home/remote', 'recent': [], 'repos': []};
    api.routes['POST /sessions/s1/directory'] = (_, _) => {'path': '/srv/site/web/src', 'pending': false};
    final row = find.byWidgetPredicate((widget) => widget is Entry && widget.label == '工作目录');
    expect(tester.widget<Entry>(row).value, '/srv/site/web');
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.text('更改工作目录'), findsOneWidget);
    final field = find.byType(EditableText).last;
    await tester.tap(field);
    await tester.enterText(field, 'src');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('确认更改'));
    await tester.tap(find.text('确认更改'));
    await tester.pumpAndSettle();
    expect(api.sent('POST', '/sessions/s1/directory').single.$3, {'path': 'src'});
    expect(find.text('管理会话'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    workspace.space.dispose();
    workspace.dispose();
    workspace.servers.dispose();
  });

  testWidgets('改名：離開輸入框就存，「已保存名称」可以撤銷', (tester) async {
    final (:api, workspace: _, removed: _) = await openManage(tester);
    await tester.enterText(find.byType(EditableText).first, '  登录页  ');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(api.sent('PATCH', '/sessions/s1').single.$3, {'name': '登录页'});
    expect(find.text('已保存名称'), findsOneWidget);
    await tester.tap(named('撤销'));
    await tester.pumpAndSettle();
    expect(api.sent('PATCH', '/sessions/s1').last.$3, {'name': null});
    expect(find.text('已撤销'), findsOneWidget);
  });

  testWidgets('置頂：開關先照你按的顯示，送 PUT /pin', (tester) async {
    final (:api, workspace: _, removed: _) = await openManage(tester);
    await tester.tap(named('置顶'));
    await tester.pumpAndSettle();
    expect(api.sent('PUT', '/sessions/s1/pin'), hasLength(1));
    expect(find.text('已置顶'), findsOneWidget);
  });

  testWidgets('刪除：先確認（0.6 秒後才按得下），連同舊紀錄一起刪，刪了收起', (tester) async {
    final (:api, :workspace, :removed) = await openManage(tester);
    await tester.scrollUntilVisible(named('删除会话'), 200, scrollable: find.byType(Scrollable).last);
    await tester.tap(named('删除会话'));
    await tester.pump();
    expect(find.textContaining('删除「跑一下测试，看看哪里有问题」？会先结束 CLI 进程；'), findsOneWidget);
    await tester.tap(named('结束并删除'));
    await tester.pump();
    expect(api.sent('POST', '/sessions/batch'), isEmpty);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump(const Duration(milliseconds: 300));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/manage_delete_light.png'));
    await tester.tap(named('结束并删除'));
    await tester.pumpAndSettle();
    expect(api.sent('POST', '/sessions/batch').single.$3, {
      'action': 'delete',
      'ids': ['s1'],
    });
    expect(removed.single, {'s1'});
    expect(find.text('删除会话'), findsNothing);
  });

  testWidgets('加一條規則、拿掉一條：照最新的內容存回那個檔', (tester) async {
    final (:api, workspace: _, removed: _) = await openManage(tester);
    await tester.tap(named('权限'));
    await tester.pumpAndSettle();
    await tester.tap(named('本项目 · 只给自己'));
    await tester.pumpAndSettle();
    await tester.tap(named('移除允许的 Bash(git status)'));
    await tester.pumpAndSettle();
    final first = api.sent('PUT', '/sessions/s1/settings/local').single.$3! as Map;
    expect(first['etag'], 'e1');
    expect(first['content'], isNot(contains('Bash(git status)')));
    expect(find.text('Bash(git status)'), findsNothing);
    expect(find.text('已保存至 .claude/settings.local.json'), findsOneWidget);
    // 底下的總覽也還在（推進來的一頁不是不透明的）：只找這一頁的輸入框。
    await tester.enterText(
      find.descendant(of: find.byType(PermissionRules), matching: find.byType(EditableText)).first,
      'Bash(ls)',
    );
    await tester.pump();
    await tester.tap(named('添加').first);
    await tester.pumpAndSettle();
    final second = api.sent('PUT', '/sessions/s1/settings/local').last.$3! as Map;
    expect(second['etag'], 'e1+');
    expect(jsonDecode(second['content'] as String), {
      'permissions': {
        'allow': ['Bash(npm run test:*)', 'Read(./docs/**)', 'Bash(ls)'],
        'additionalDirectories': ['/data/shared'],
      },
    });
  });

  testWidgets('已結束的會話：沒有「结束会话」，隱藏不必確認', (tester) async {
    final (:api, workspace: _, removed: _) = await openManage(tester, fields: {'status': 'exited', 'exitCode': 0});
    expect(find.text('结束会话'), findsNothing);
    await tester.scrollUntilVisible(named('隐藏'), 200, scrollable: find.byType(Scrollable).last);
    await tester.tap(named('隐藏'));
    await tester.pumpAndSettle();
    expect(api.sent('POST', '/sessions/batch').single.$3, {
      'action': 'hide',
      'ids': ['s1'],
    });
  });

  testWidgets('電腦版（1280×860）：名稱的輸入框寬到 26em（364）、貼著右邊（網頁端 manage 情境量的）', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final workspace = PagesWorkspace(manageApi(), sessions: [pagesSession('s1')]);
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: Opener(
          open: (context) => showSessionManage(context, workspace: workspace, sessionId: 's1', onRemoved: (_) {}),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    final field = tester.getRect(find.bySemanticsLabel(RegExp('^会话名称')).first);
    expect(field.width, moreOrLessEquals(364, epsilon: 1));
    expect(field.right, moreOrLessEquals(984, epsilon: 1));
  });
}
