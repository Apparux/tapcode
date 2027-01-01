// 「改动」一鍵跳轉目標行編輯、保存即時刷新 GitFeed，以及「文件」面板內建「新建文件」測試。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/files.dart' show normalizeNewFilePath, validateNewFilePath;
import 'package:tap_code/logic/inspector.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/files_panel.dart' show clearFileListings;
import 'package:tap_code/pages/session/inspector.dart';
import 'package:tap_code/state/git_feed.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/code_editor.dart';

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed;
import 'flutter_test_config.dart' show testSans;
import 'test_now.dart';

class _EditApi extends Api {
  _EditApi() : super('http://fake');

  final requests = <(String, String, Object?)>[];
  var statusCalls = 0;
  final files = <String, String>{
    'src/login.ts': '${List<String>.generate(20, (i) => 'const line${i + 1} = ${i + 1};').join('\n')}\n',
  };
  var listing = <String>['README.md', 'src/login.ts'];

  static const hunkAtLine12 = '''diff --git a/src/login.ts b/src/login.ts
--- a/src/login.ts
+++ b/src/login.ts
@@ -10,3 +12,4 @@
 const line10 = 10;
-const line11 = 11;
+const line12 = 120;
+const line13 = 130;
 const line14 = 14;
''';

  Map<String, Object?> gitStatus() => {
    'repo': true,
    'branch': 'feat/edit-loop',
    'ahead': 0,
    'behind': 0,
    'head': 'a09cf76aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    'files': [
      {'path': 'src/login.ts', 'kind': 'modified', 'added': 2, 'removed': 1},
    ],
  };

  Object? _reply(String method, String path, [Object? body]) {
    final uri = Uri.parse(path);
    requests.add((method, path, body));
    if (method == 'GET' && (uri.path == '/sessions/s1/git' || uri.path == '/sessions/s1/git/status')) {
      statusCalls++;
      return gitStatus();
    }
    if (method == 'GET' && uri.path == '/sessions/s1/git/diff') {
      return {'text': hunkAtLine12, 'truncated': false};
    }
    if (method == 'GET' && uri.path == '/sessions/s1/git/pr') {
      return {'available': false, 'reason': 'gh unavailable'};
    }
    if (method == 'GET' && uri.path == '/projects/p1/files') {
      return {'files': listing, 'truncated': false};
    }
    if (method == 'POST' && uri.path == '/sessions/s1/preview') {
      final p = (body as Map)['path'] as String;
      final text = files[p] ?? '';
      return {
        'kind': 'text',
        'url': '/api/v1/preview/p1/$p',
        'size': utf8.encode(text).length,
        'name': p.split('/').last,
        'mime': 'text/plain',
      };
    }
    if (method == 'GET' && uri.path == '/sessions/s1/file') {
      final p = uri.queryParameters['path']!;
      return {'path': p, 'content': files[p] ?? '', 'etag': 'etag-$p', 'readonly': false};
    }
    if (method == 'PUT' && uri.path == '/sessions/s1/file') {
      final req = (body! as Map).cast<String, dynamic>();
      final p = req['path'] as String;
      files[p] = req['content'] as String;
      if (!listing.contains(p)) listing = [...listing, p]..sort();
      return {'etag': 'etag-$p-next'};
    }
    return const {'ok': true};
  }

  Future<T> _call<T>(String method, String path, [Object? body]) async =>
      jsonDecode(jsonEncode(_reply(method, path, body))) as T;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _call<T>('GET', path);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) => _call<T>('POST', path, body);

  @override
  Future<T> put<T>(String path, [Object? body]) => _call<T>('PUT', path, body);
}

class _EditSpace extends ServerSpace {
  _EditSpace(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't')) {
    capabilities = const {'fileCreate': true};
  }

  final _EditApi fake;

  @override
  Api get api => fake;
}

Widget _wrap(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
  builder: (context, inner) => TapThemeScope(brightness: Brightness.light, child: inner!),
  home: DefaultTextStyle.merge(
    style: const TextStyle(fontFamily: testSans, leadingDistribution: TextLeadingDistribution.even),
    child: child,
  ),
);

void main() {
  setUp(clearFileListings);
  tearDown(clearFileListings);

  test('新建文件路徑校驗：攔截空值、絕對路徑、.. 與 .git，正規化反斜線與首尾空白', () {
    expect(normalizeNewFilePath(r'  src\utils\math.ts  '), 'src/utils/math.ts');
    expect(validateNewFilePath(''), isNotNull);
    expect(validateNewFilePath('/etc/hosts'), isNotNull);
    expect(validateNewFilePath('src/../secret.ts'), isNotNull);
    expect(validateNewFilePath('.git/config'), isNotNull);
    expect(validateNewFilePath('src/dir/'), isNotNull);
    expect(validateNewFilePath('src/utils/math.ts'), isNull);
  });

  testWidgets('改动 Diff 點擊「编辑文件」直達目標 hunk 起始行編輯器，保存後即時刷新 GitFeed，返回直接回到原改动 Diff', (tester) async {
    await phone(tester);
    final api = _EditApi();
    final space = _EditSpace(api);
    final git = GitFeed(space, 's1')..settle(api.gitStatus());
    final session = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '编辑闭环测试',
      'agent': 'claude',
      'createdAt': testNow - 10000,
      'status': 'running',
      'cli': {'state': 'idle', 'since': 1},
    });
    final view = ValueNotifier(defaultView.patch(tab: InspectorTab.changes, diff: 'src/login.ts'));

    await tester.pumpWidget(
      _wrap(
        Inspector(
          data: InspectorData(
            space: space,
            session: session,
            onMissing: (_) {},
            feed: Fixed([UserEvent(uuid: 'u1', at: 1000, text: '修改 login.ts')]),
            available: true,
            git: git,
            prefs: Prefs.memory(),
          ),
          view: view,
          sheet: true,
          onClose: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();

    expect(find.bySemanticsLabel('编辑文件'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('编辑文件'));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();

    // 已直接進入編輯器（不需再點一次「编辑」），且游標定位於第 12 行起始位點。
    expect(view.value.tab, InspectorTab.files);
    expect(find.text('编辑中'), findsOneWidget);
    expect(find.byType(CodeEditor), findsOneWidget);
    final controller = tester.widget<CodeEditor>(find.byType(CodeEditor)).controller;
    final expectedLine12Offset = api.files['src/login.ts']!.indexOf('const line12 = 12;');
    expect(controller.selection.baseOffset, expectedLine12Offset);

    // 修改並保存，驗證立即觸發 GitFeed.refresh()（GET /sessions/s1/git/status）。
    final statusBeforeSave = api.statusCalls;
    controller.replace(0, controller.text.length, 'export const fixed = true;\n');
    await tester.pump();
    await tester.tap(find.text('保存'));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump();

    expect(find.text('已保存'), findsOneWidget);
    expect(api.statusCalls, greaterThan(statusBeforeSave));

    // 從直接編輯模式點頂欄「返回改动」一步直接回到「改动」原檔案 Diff，而非停留在唯讀預覽。
    expect(find.bySemanticsLabel('返回改动'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('返回改动'));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();

    expect(view.value.tab, InspectorTab.changes);
    expect(view.value.diff, 'src/login.ts');

    await tester.pumpWidget(const SizedBox());
    git.dispose();
  });

  testWidgets('文件分頁「新建文件」：校驗非法路徑、送出 create:true、刷新 GitFeed 並立即進入編輯模式', (tester) async {
    await phone(tester);
    final api = _EditApi();
    final space = _EditSpace(api);
    final git = GitFeed(space, 's1')..settle(api.gitStatus());
    final session = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '新建文件测试',
      'agent': 'claude',
      'createdAt': testNow - 10000,
      'status': 'running',
      'cli': {'state': 'idle', 'since': 1},
    });
    final view = ValueNotifier(defaultView.patch(tab: InspectorTab.files));

    await tester.pumpWidget(
      _wrap(
        Inspector(
          data: InspectorData(
            space: space,
            session: session,
            onMissing: (_) {},
            feed: Fixed([UserEvent(uuid: 'u1', at: 1000, text: '新增工具函数')]),
            available: true,
            git: git,
            prefs: Prefs.memory(),
          ),
          view: view,
          sheet: true,
          onClose: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();

    expect(find.bySemanticsLabel('新建文件'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('新建文件'));
    await tester.pump();

    final pathField = find.byType(EditableText).last;
    await tester.enterText(pathField, '../escape.ts');
    await tester.tap(find.text('创建并编辑'));
    await tester.pump();
    expect(find.textContaining('文件路径不能包含空路径段'), findsOneWidget);
    expect(api.requests.where((r) => r.$1 == 'PUT'), isEmpty);

    final statusBeforeCreate = api.statusCalls;
    await tester.enterText(pathField, 'src/helper.ts');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();

    final createReq = api.requests.where((r) => r.$1 == 'PUT' && r.$2 == '/sessions/s1/file').single;
    expect(createReq.$3, {'path': 'src/helper.ts', 'content': '', 'create': true});
    expect(api.statusCalls, greaterThan(statusBeforeCreate));
    expect(view.value.file?.path, 'src/helper.ts');
    expect(find.text('编辑中'), findsOneWidget);
    expect(find.byType(CodeEditor), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    git.dispose();
  });

  testWidgets('从改动跳转编辑某文件后切换到另一文件，清除上一个文件的直接编辑状态、跳转行与返回改动入口', (tester) async {
    await phone(tester);
    final api = _EditApi()
      ..files['README.md'] = '${List<String>.generate(25, (i) => 'README line ${i + 1}').join('\n')}\n';
    final space = _EditSpace(api);
    final git = GitFeed(space, 's1')..settle(api.gitStatus());
    final session = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '切换文件清除编辑态测试',
      'agent': 'claude',
      'createdAt': testNow - 10000,
      'status': 'running',
      'cli': {'state': 'idle', 'since': 1},
    });
    final view = ValueNotifier(defaultView.patch(tab: InspectorTab.changes, diff: 'src/login.ts'));

    await tester.pumpWidget(
      _wrap(
        Inspector(
          data: InspectorData(
            space: space,
            session: session,
            onMissing: (_) {},
            feed: Fixed([UserEvent(uuid: 'u1', at: 1000, text: '修改 login.ts')]),
            available: true,
            git: git,
            prefs: Prefs.memory(),
          ),
          view: view,
          sheet: true,
          onClose: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();

    await tester.tap(find.bySemanticsLabel('编辑文件'));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();

    expect(view.value.tab, InspectorTab.files);
    expect(view.value.file?.path, 'src/login.ts');
    expect(find.text('编辑中'), findsOneWidget);
    expect(find.bySemanticsLabel('返回改动'), findsOneWidget);

    // 切換到另一個檔案 README.md：不得沿用 src/login.ts 的直接編輯模式、第 12 行跳轉與「返回改动」按鈕。
    view.value = view.value.patch(file: const FileTarget.file('README.md'));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();

    expect(view.value.file?.path, 'README.md');
    expect(find.text('编辑中'), findsNothing);
    expect(find.byType(CodeEditor), findsNothing);
    expect(find.bySemanticsLabel('返回改动'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    git.dispose();
  });
}
