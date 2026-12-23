// 工作目錄頁：遠端讀取、逐層瀏覽、確認切換、忙碌排定與錯誤；不呼叫修改專案的接口。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/worktree.dart';
import 'package:tap_code/pages/session_directory.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/status_row.dart';
import 'package:tap_code/logic/git.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/ui/controls.dart' show TapButton;

import 'login_test.dart' show phone, wrap;

class _Api extends Api {
  _Api() : super('http://relay', 'test', '/api/v1/servers/remote/api');
  final requests = <(String, String, Object?)>[];
  bool pending = false;
  String? failure;
  String? readFailure;
  bool gitRepo = false;
  final waits = <Duration>[];

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    requests.add(('GET', path, null));
    if (path.endsWith('/directory')) {
      if (readFailure != null) throw ApiError(readFailure!, 503);
      return {'path': '/srv/site'} as T;
    }
    if (path == '/fs/suggest') return {'home': '/home/remote', 'recent': [], 'repos': []} as T;
    if (path.endsWith('/git')) return {'repo': gitRepo, 'branch': gitRepo ? 'feature' : null, 'files': []} as T;
    if (path.startsWith('/fs/list')) {
      final at = Uri.parse(path).queryParameters['path'];
      return {
        'path': at,
        'parent': '/srv',
        'entries': at == '/srv/site'
            ? [
                {'name': 'web', 'path': '/srv/site/web'},
              ]
            : [],
      } as T;
    }
    throw ApiError('没有这个接口', 404);
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    requests.add(('POST', path, body));
    waits.add(wait);
    if (failure != null) throw ApiError(failure!, 400);
    return {
      'path': '/srv/site/web',
      'pending': pending,
      if (!pending)
        'session': {
          'id': 'next',
          'projectId': 'p1',
          'agent': 'codex',
          'status': 'running',
          'createdAt': 1,
          'directory': '/srv/site/web',
        },
    } as T;
  }
}

class _Space extends ServerSpace {
  _Space(this.fake)
    : super(
        const Server(id: 'remote', name: '远程', address: 'http://relay', token: 'test'),
        relay: 'remote',
      );
  final _Api fake;
  @override
  Api get api => fake;
}

final _session = Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'agent': 'codex',
  'status': 'running',
  'createdAt': 1,
});

Future<void> _tap(WidgetTester tester, String text) async {
  await tester.ensureVisible(find.text(text).last);
  await tester.tap(find.text(text).last);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

void main() {
  testWidgets('已結束或不能恢復的會話顯示目前目錄並停用更改', (tester) async {
    await phone(tester);
    final api = _Api();
    final space = _Space(api);
    addTearDown(space.dispose);
    for (final raw in [
      {..._session.raw, 'agent': 'shell'},
      {..._session.raw, 'status': 'exited'},
    ]) {
      await tester.pumpWidget(
        wrap(
          SessionDirectoryPage(space: space, session: Session.fromJson(raw), onChanged: (_, _, _) {}),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      final field = find.byType(EditableText);
      await tester.enterText(field, '/srv/site/web');
      await tester.pumpAndSettle();
      final button = find.widgetWithText(TapButton, '确认更改');
      expect(tester.widget<TapButton>(button).onPressed, isNull);
      expect(find.textContaining(raw['agent'] == 'shell' ? '暂不支持' : '恢复后'), findsOneWidget);
      expect(api.requests.where((request) => request.$1 == 'POST'), isEmpty);
      await tester.pumpWidget(const SizedBox());
    }
  });
  for (final pending in [false, true]) {
    testWidgets('遠端瀏覽子目錄並確認：${pending ? '工作中排定' : '閒置接替'}', (tester) async {
      await phone(tester);
      final api = _Api()..pending = pending;
      final space = _Space(api);
      addTearDown(space.dispose);
      final changed = <(Session?, bool, String)>[];
      await tester.pumpWidget(
        wrap(
          SessionDirectoryPage(space: space, session: _session, onChanged: (s, p, path) => changed.add((s, p, path))),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('/srv/site'), findsNWidgets(2));
      expect(api.base, '/api/v1/servers/remote/api');
      await _tap(tester, '浏览目录');
      await _tap(tester, 'web');
      await _tap(tester, '选这个');
      await _tap(tester, '确认更改');
      final request = api.requests.where((r) => r.$1 == 'POST').single;
      expect((request.$1, request.$2), ('POST', '/sessions/s1/directory'));
      expect(request.$3, {'path': '/srv/site/web'});
      expect(changed.single.$2, pending);
      expect(changed.single.$3, '/srv/site/web');
      expect(changed.single.$1?.id, pending ? null : 'next');
      expect(api.waits.single, const Duration(seconds: 30));
      if (pending) expect(find.text(directoryPendingNote), findsOneWidget);
      expect(api.requests.every((r) => !r.$2.startsWith('/projects')), isTrue);
      await tester.pumpWidget(const SizedBox());
    });
  }

  for (final repo in [false, true]) {
    testWidgets('遠端${repo ? '有分支' : '非 Git'}會話在更多顯示新路徑並連到更改頁', (tester) async {
      await phone(tester);
      final api = _Api()..gitRepo = repo;
      final space = _Space(api)..projects = [const Project(id: 'p1', name: '原项目', path: '/srv/site')];
      final opened = <String>[];
      await tester.pumpWidget(
        wrap(
          SessionScreen(
            session: Session.fromJson({..._session.raw, 'directory': '/srv/site/web'}),
            space: space,
            now: 1,
            waiting: 0,
            visible: true,
            onMenu: () {},
            onMissing: (_) {},
            onManagePage: opened.add,
          ),
          Brightness.light,
        ),
      );
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(milliseconds: 500));
      final chip = find.bySemanticsLabel(RegExp(repo ? '^分支：feature' : '^文件夹：web'));
      expect(chip, findsOneWidget);
      await tester.tap(find.bySemanticsLabel(RegExp('^更多状态：')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('/srv/site/web'), findsOneWidget);
      await _tap(tester, '更改工作目录');
      expect(opened, ['directory']);
      expect(space.api.base, '/api/v1/servers/remote/api');
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 11));
      space.dispose();
    });
  }

  testWidgets('讀取與切換錯誤顯示完整原因，輸入保留供修正', (tester) async {
    await phone(tester);
    final api = _Api()..readFailure = '远程服务器暂时无法连接';
    final space = _Space(api);
    addTearDown(space.dispose);
    var changed = 0;
    await tester.pumpWidget(
      wrap(SessionDirectoryPage(space: space, session: _session, onChanged: (_, _, _) => changed++), Brightness.light),
    );
    await tester.pumpAndSettle();
    expect(find.text('远程服务器暂时无法连接'), findsOneWidget);
    api.readFailure = null;
    await _tap(tester, '重新读取');
    api.failure = '只能选择此工作树内的目录';
    final input = find.byType(EditableText);
    await tester.tap(input);
    await tester.enterText(input, '../other');
    await tester.pumpAndSettle();
    await _tap(tester, '确认更改');
    expect(find.text('只能选择此工作树内的目录'), findsOneWidget);
    expect(tester.widget<EditableText>(input).controller.text, '../other');
    expect(changed, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('更改後的工作目錄優先；資料夾與分支入口仍經過小框包裝', (tester) async {
    await phone(tester);
    final seen = <StatusPart>[];
    for (final repo in [false, true]) {
      await tester.pumpWidget(
        wrap(
          StatusRow(
            git: GitStatus(repo: repo, branch: repo ? 'feature' : null),
            projectName: 'web',
            projectPath: '/srv/site/web',
            onFolder: () => seen.add(StatusPart.folder),
            onBranch: () => seen.add(StatusPart.branch),
            wrap: (part, child) => KeyedSubtree(key: ValueKey(part), child: child),
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      final part = repo ? StatusPart.branch : StatusPart.folder;
      expect(find.byKey(ValueKey(part)), findsOneWidget);
      await tester.tap(find.byKey(ValueKey(part)));
      expect(seen.last, part);
    }
    expect(sessionWorkPath(null, '/srv/site', '/srv/site/web'), '/srv/site/web');
    expect(Session.fromJson({..._session.raw, 'directory': '/srv/site/web'}).withOutput(2).directory, '/srv/site/web');
  });
}
