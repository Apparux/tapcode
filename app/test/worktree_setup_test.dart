// Worktree 環境準備（共享目錄 `link`、複製環境文件 `copy`、信任門控初始化命令 `setup`）的解析、校驗與元件測試。
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/cli/session.dart' show LastSettings;
import 'package:tap_code/logic/worktree_setup.dart';
import 'package:tap_code/pages/actions_sheet.dart';
import 'package:tap_code/pages/dispatch_sheet.dart';
import 'package:tap_code/pages/new_draft.dart';
import 'package:tap_code/pages/new_session.dart';
import 'package:tap_code/pages/session/worktree_setup_note.dart';
import 'package:tap_code/pages/worktree_setup_sheet.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';

import 'pages_fakes.dart';
import 'test_now.dart';

class _TimedWorktreeApi extends Api {
  _TimedWorktreeApi(this.handler) : super('http://fake');

  final Future<Object?> Function(String method, Uri uri, Object? body, Duration wait) handler;
  final recorded = <(String method, String path, Object? body, Duration wait)>[];

  Future<T> _run<T>(String method, String path, Object? body, Duration wait) async {
    recorded.add((method, path, body, wait));
    final uri = Uri.parse(path);
    final answer = await handler(method, uri, body, wait);
    return jsonDecode(jsonEncode(answer)) as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _run<T>('GET', path, null, wait);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) =>
      _run<T>('POST', path, body ?? const {}, wait);

  @override
  Future<T> put<T>(String path, [Object? body]) => _run<T>('PUT', path, body ?? const {}, Api.timeout);
}

class _TimedSpace extends ServerSpace {
  _TimedSpace(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final _TimedWorktreeApi fake;

  @override
  Api get api => fake;
}

class _TimedWorkspace extends Workspace {
  _TimedWorkspace(_TimedWorktreeApi api) : space = _TimedSpace(api), super(Servers(MemoryStore())) {
    space
      ..projects = [
        Project.fromJson({'id': 'p1', 'name': 'web-app', 'path': '/tmp/web-app'}),
      ]
      ..agents = [
        {'id': 'claude', 'name': 'Claude Code', 'available': true},
      ]
      ..capabilities = const {'worktreeSetup': true}
      ..loaded = true;
    space.addListener(notifyListeners);
  }

  final _TimedSpace space;

  @override
  List<ServerSpace> get spaces => [space];

  @override
  bool get settled => space.settled;

  @override
  List<Project> get projects => space.projects;
}

void main() {
  group('Worktree 模型與純邏輯校驗', () {
    test('Worktree.fromJson 解析 linked、copied、setupState 與 setupError，缺省時維持安全空值', () {
      final legacy = Worktree.fromJson(const {
        'name': 'feat-a',
        'branch': 'tap/wt-feat-a',
        'path': '/tmp/wt-feat-a',
        'base': 'main',
      });
      expect(legacy.linked, isEmpty);
      expect(legacy.copied, isEmpty);
      expect(legacy.setupState, isNull);
      expect(legacy.setupError, isNull);

      final full = Worktree.fromJson(const {
        'name': 'issue-42',
        'branch': 'tap/wt-issue-42',
        'path': '/tmp/wt-issue-42',
        'base': 'main',
        'linked': ['node_modules', '.venv'],
        'copied': ['.env'],
        'setupState': 'failed',
        'setupError': 'npm ERR! code ELIFECYCLE',
      });
      expect(full.linked, ['node_modules', '.venv']);
      expect(full.copied, ['.env']);
      expect(full.setupState, 'failed');
      expect(full.setupError, 'npm ERR! code ELIFECYCLE');
    });

    test('相對路徑、重疊路徑、單行命令與摘要規則與後端一致', () {
      expect(validateWorktreeSetupPath(''), isNotNull);
      expect(validateWorktreeSetupPath('/etc/passwd'), isNotNull);
      expect(validateWorktreeSetupPath('C:/temp'), isNotNull);
      expect(validateWorktreeSetupPath('../node_modules'), isNotNull);
      expect(validateWorktreeSetupPath('a/./b'), isNotNull);
      expect(validateWorktreeSetupPath('.git/hooks'), isNotNull);
      expect(validateWorktreeSetupPath('.tap-code/local'), isNotNull);
      expect(validateWorktreeSetupPath('node_modules'), isNull);
      expect(validateWorktreeSetupPath('packages/web/.env.local'), isNull);

      expect(validateWorktreeSetupOverlap(const ['node_modules'], const ['node_modules']), isNotNull);
      expect(validateWorktreeSetupOverlap(const ['packages/web'], const ['packages/web/.env']), isNotNull);
      expect(validateWorktreeSetupOverlap(const ['node_modules'], const ['.env']), isNull);

      expect(validateWorktreeSetupCommand(''), isNotNull);
      expect(validateWorktreeSetupCommand('echo a\necho b'), isNotNull);
      expect(validateWorktreeSetupCommand('npm run prepare'), isNull);

      const cfg = WorktreeSetupConfig(link: ['node_modules', 'target'], copy: ['.env'], setup: ['npm run prepare']);
      expect(validateWorktreeSetupConfig(cfg), isNull);
      expect(worktreeSetupSummary(cfg), '共享 2 · 复制 1 · 命令 1');
      expect(worktreeSetupSummary(const WorktreeSetupConfig()), isNull);
    });
  });

  testWidgets('WorktreeSetupSheet：勾選候選晶片、新增自訂路徑與初始化命令、攔截重疊並以 trustSetup 保存', (tester) async {
    var savedBody = <String, dynamic>{};
    final api = PagesApi({
      'GET /projects/p1/worktree/setup': (uri, body) => {
        'config': {'link': <String>[], 'copy': <String>[], 'setup': <String>[]},
        'candidates': {
          'link': ['node_modules', '.venv'],
          'copy': ['.env', '.env.local'],
        },
        'trusted': true,
        'commandsHash': 'h0',
      },
      'PUT /projects/p1/worktree/setup': (uri, body) {
        savedBody = (body! as Map).cast<String, dynamic>();
        return {
          'config': {'link': savedBody['link'], 'copy': savedBody['copy'], 'setup': savedBody['setup']},
          'candidates': {
            'link': ['node_modules', '.venv'],
            'copy': ['.env', '.env.local'],
          },
          'trusted': true,
          'commandsHash': 'h1',
        };
      },
    });

    await phone1x(tester);
    WorktreeSetupState? returned;
    await tester.pumpWidget(
      pagesApp(
        Opener(
          open: (context) async {
            returned = await showWorktreeSetupSheet(context, api: api, projectId: 'p1');
          },
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('共享目录（软链接）'), findsOneWidget);
    expect(find.text('复制环境文件'), findsOneWidget);
    expect(find.text('初始化命令'), findsOneWidget);

    await tester.tap(named('共享目录 node_modules'));
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('复制文件 .env'));
    await tester.pump();

    // 在自訂複製框輸入已勾選為共享目錄的路徑，應被重疊規則攔截。
    final fields = find.byType(EditableText);
    await tester.enterText(fields.at(1), 'node_modules');
    await tester.ensureVisible(named('添加复制文件'));
    await tester.tap(named('添加复制文件'));
    await tester.pump();
    expect(find.textContaining('不能重叠'), findsOneWidget);

    // 清空錯誤輸入，改新增自訂共享路徑與一條初始化命令。
    await tester.enterText(fields.at(1), '');
    await tester.enterText(fields.at(0), 'packages/ui/node_modules');
    await tester.tap(named('添加共享目录'));
    await tester.pump();

    await tester.enterText(fields.at(2), 'npm run prepare');
    await tester.tap(named('添加初始化命令'));
    await tester.pump();
    expect(find.text('npm run prepare'), findsOneWidget);

    await tester.ensureVisible(named('保存'));
    await tester.tap(named('保存'));
    await tester.pumpAndSettle();

    expect(savedBody['link'], ['node_modules', 'packages/ui/node_modules']);
    expect(savedBody['copy'], ['.env']);
    expect(savedBody['setup'], ['npm run prepare']);
    expect(savedBody['trustSetup'], isTrue);
    expect(returned?.trusted, isTrue);
    expect(returned?.config.link, ['node_modules', 'packages/ui/node_modules']);
  });

  testWidgets('未授權初始化命令橫幅（WorktreeSetupNote）：查看並允許會帶上 sessionId 呼叫 setup-trust，失敗態可一鍵交給它修', (tester) async {
    Map<String, dynamic>? trustBody;
    var refreshed = 0;
    final filled = <String>[];
    final api = PagesApi({
      'GET /projects/p1/worktree/setup': (uri, body) => {
        'config': {
          'link': ['node_modules'],
          'copy': ['.env'],
          'setup': ['npm run codegen'],
        },
        'candidates': {
          'link': ['node_modules'],
          'copy': ['.env'],
        },
        'trusted': false,
        'commandsHash': 'hash-abc',
      },
      'POST /projects/p1/worktree/setup-trust': (uri, body) {
        trustBody = (body! as Map).cast<String, dynamic>();
        return {'trusted': true, 'setupState': 'ok', 'setupError': null};
      },
    });

    final untrustedSession = pagesSession('s1', {
      'worktree': {
        'name': 'issue-42',
        'branch': 'tap/wt-issue-42',
        'path': '/tmp/wt-issue-42',
        'base': 'main',
        'setupState': 'untrusted',
      },
    });

    var dismissed = false;
    await phone1x(tester);
    await tester.pumpWidget(
      pagesApp(
        StatefulBuilder(
          builder: (context, setState) => Column(
            children: [
              WorktreeSetupNote(
                session: untrustedSession,
                api: api,
                capabilityEnabled: true,
                dismissed: dismissed,
                onDismiss: () => setState(() => dismissed = true),
                onRefresh: () => refreshed++,
                onFillComposer: filled.add,
              ),
            ],
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('此 Worktree 包含未授权的初始化命令（tap-code.json）'), findsOneWidget);
    await tester.tap(find.text('查看并允许'));
    await tester.pumpAndSettle();

    expect(find.text('npm run codegen'), findsAtLeastNWidgets(1));
    expect(find.text('允许并在此 Worktree 执行'), findsOneWidget);
    await tester.tap(named('允许并在此 Worktree 执行'));
    await tester.pumpAndSettle();

    expect(trustBody, {'commandsHash': 'hash-abc', 'sessionId': 's1'});
    expect(refreshed, 1);

    // 切換為初始化失敗態，驗證錯誤展示與「交给它修」填入回呼。
    final failedSession = pagesSession('s2', {
      'worktree': {
        'name': 'issue-43',
        'branch': 'tap/wt-issue-43',
        'path': '/tmp/wt-issue-43',
        'base': 'main',
        'setupState': 'failed',
        'setupError': 'missing prisma binary',
      },
    });
    await tester.pumpWidget(
      pagesApp(
        Column(
          children: [
            WorktreeSetupNote(
              session: failedSession,
              api: api,
              capabilityEnabled: true,
              dismissed: false,
              onDismiss: () {},
              onFillComposer: filled.add,
            ),
          ],
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('missing prisma binary'), findsOneWidget);
    await tester.tap(find.text('交给它修'));
    await tester.pump();
    expect(filled.single, contains('missing prisma binary'));
  });

  testWidgets('ActionsSheet 在啟用 worktreeSetup 時提供「Worktree 环境准备…」入口並顯示摘要', (tester) async {
    final api = PagesApi({
      'GET /sessions/s1/settings/actions': (uri, body) => {
        'path': '/tmp/p/tap-code.json',
        'content':
            '{"actions":[{"name":"测试","command":"npm test"}],"worktree":{"link":["node_modules"],"copy":[".env"]}}',
        'etag': 'e1',
        'exists': true,
        'format': 'json',
      },
      'GET /projects/p1/worktree/setup': (uri, body) => {
        'config': {
          'link': ['node_modules'],
          'copy': ['.env'],
          'setup': <String>[],
        },
        'candidates': {
          'link': ['node_modules'],
          'copy': ['.env'],
        },
        'trusted': true,
        'commandsHash': 'h1',
      },
    });

    await phone1x(tester);
    await tester.pumpWidget(
      pagesApp(
        Opener(
          open: (context) => showActionsSheet(context, api: api, sessionId: 's1', projectId: 'p1', worktreeSetup: true),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Worktree 环境准备…'), findsOneWidget);
    expect(find.text('共享 1 · 复制 1'), findsOneWidget);
    await tester.tap(named('Worktree 环境准备…'));
    await tester.pumpAndSettle();
    expect(find.text('共享目录（软链接）'), findsOneWidget);
  });

  test('shouldTrustWorktreeSetupOnSave 覆盖五种信任判定情境', () {
    // 1. 未信任且命令不变 -> false
    expect(
      shouldTrustWorktreeSetupOnSave(
        loadedTrusted: false,
        loadedSetup: const ['npm run codegen'],
        savedSetup: const ['npm run codegen'],
      ),
      isFalse,
    );
    // 2. 未信任且新增一条（原本未允许的命令仍在其中） -> false
    expect(
      shouldTrustWorktreeSetupOnSave(
        loadedTrusted: false,
        loadedSetup: const ['npm run codegen'],
        savedSetup: const ['npm run codegen', 'npm run prepare'],
      ),
      isFalse,
    );
    // 3. 未信任且全部换成自己填写的（原本未允许的命令一条都不在其中） -> true
    expect(
      shouldTrustWorktreeSetupOnSave(
        loadedTrusted: false,
        loadedSetup: const ['npm run codegen'],
        savedSetup: const ['npm run prepare'],
      ),
      isTrue,
    );
    // 4. 已信任且修改 -> true
    expect(
      shouldTrustWorktreeSetupOnSave(
        loadedTrusted: true,
        loadedSetup: const ['npm run codegen'],
        savedSetup: const ['npm run codegen', 'npm run prepare'],
      ),
      isTrue,
    );
    // 5. 没有命令 -> false
    expect(
      shouldTrustWorktreeSetupOnSave(
        loadedTrusted: false,
        loadedSetup: const ['npm run codegen'],
        savedSetup: const <String>[],
      ),
      isFalse,
    );
    expect(
      shouldTrustWorktreeSetupOnSave(loadedTrusted: true, loadedSetup: const <String>[], savedSetup: const <String>[]),
      isFalse,
    );
  });

  testWidgets('WorktreeSetupSheet：未信任初始化命令时仅勾选共享目录并保存会传 trustSetup:false 并提示尚未允许执行', (tester) async {
    var savedBody = <String, dynamic>{};
    Duration? trustWait;
    final api = _TimedWorktreeApi((method, uri, body, wait) async {
      if (method == 'GET' && uri.path == '/projects/p1/worktree/setup') {
        return {
          'config': {
            'link': <String>[],
            'copy': <String>[],
            'setup': ['npm run codegen'],
          },
          'candidates': {
            'link': ['node_modules'],
            'copy': ['.env'],
          },
          'trusted': false,
          'commandsHash': 'hash-untrusted',
        };
      }
      if (method == 'PUT' && uri.path == '/projects/p1/worktree/setup') {
        savedBody = (body! as Map).cast<String, dynamic>();
        return {
          'config': {'link': savedBody['link'], 'copy': savedBody['copy'], 'setup': savedBody['setup']},
          'candidates': {
            'link': ['node_modules'],
            'copy': ['.env'],
          },
          'trusted': savedBody['trustSetup'] == true,
          'commandsHash': 'hash-untrusted',
        };
      }
      if (method == 'POST' && uri.path == '/projects/p1/worktree/setup-trust') {
        trustWait = wait;
        return {'trusted': true, 'setupState': 'ok', 'setupError': null};
      }
      throw const ApiError('not found', 404);
    });

    await phone1x(tester);
    WorktreeSetupState? returned;
    await tester.pumpWidget(
      pagesApp(
        Opener(
          open: (context) async {
            returned = await showWorktreeSetupSheet(context, api: api, projectId: 'p1');
          },
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    // 未信任時顯示唯一的允許按鈕，僅勾選共享目錄後保存不得夾帶信任。
    expect(find.text('信任此初始化命令'), findsOneWidget);
    await tester.tap(named('共享目录 node_modules'));
    await tester.pump();

    await tester.ensureVisible(named('保存'));
    await tester.tap(named('保存'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(savedBody['link'], ['node_modules']);
    expect(savedBody['setup'], ['npm run codegen']);
    expect(savedBody['trustSetup'], isFalse);
    expect(find.text('已保存，初始化命令尚未允许执行'), findsOneWidget);
    await tester.pumpAndSettle(const Duration(seconds: 5));
    expect(returned?.trusted, isFalse);

    // 明確點擊允許入口時才呼叫 setup-trust，且等待上限同步為 180 秒。
    await tester.pumpWidget(
      pagesApp(
        Opener(
          key: const ValueKey('reopen-trust'),
          open: (context) => showWorktreeSetupSheet(context, api: api, projectId: 'p1'),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(named('信任此初始化命令'));
    await tester.pumpAndSettle(const Duration(seconds: 5));
    expect(trustWait, worktreeCreateTimeout);
  });

  test('createSession 带 worktree 使用 180 秒超时，504 或断线时重读会话清单认领新会话，找不到时提示环境准备时间较长且不重送', () async {
    var sessionsList = <Map<String, Object?>>[
      // 既有但已移除同名的歷史 worktree 會話，不得被誤認領。
      {
        'id': 's-removed',
        'projectId': 'p1',
        'title': 'old removed',
        'agent': 'claude',
        'createdAt': testNow - 90000,
        'status': 'exited',
        'worktree': {
          'name': 'feat-slow',
          'branch': 'tap/feat-slow',
          'path': '/tmp/wt-old',
          'base': 'main',
          'removedAt': testNow - 30000,
        },
      },
    ];
    var postCalls = 0;
    var mode = 'normal';
    final api = _TimedWorktreeApi((method, uri, body, wait) async {
      if (method == 'GET' && uri.path == '/sessions') {
        if (mode == 'offline_both_fail') {
          throw const ApiError('无法连接执行内核', 0);
        }
        return sessionsList;
      }
      if (method == 'POST' && uri.path == '/sessions') {
        postCalls++;
        if (mode == 'normal') {
          return {
            'id': 's-plain',
            'projectId': 'p1',
            'title': 'plain',
            'agent': 'claude',
            'createdAt': testNow,
            'status': 'running',
          };
        }
        if (mode == 'proxy504_created') {
          sessionsList = [
            {
              'id': 's-adopted',
              'projectId': 'p1',
              'title': 'adopted worktree',
              'agent': 'claude',
              'createdAt': DateTime.now().millisecondsSinceEpoch,
              'status': 'running',
              'worktree': {'name': 'feat-slow', 'branch': 'tap/feat-slow', 'path': '/tmp/wt-feat-slow', 'base': 'main'},
            },
            ...sessionsList,
          ];
          throw const ApiError('Gateway Timeout', 504);
        }
        if (mode == 'timeout_get_ok') {
          throw TimeoutException('POST /sessions timed out', worktreeCreateTimeout);
        }
        if (mode == 'offline_both_fail') {
          throw const ApiError('无法连接执行内核', 0);
        }
        if (mode == 'explicit400') {
          throw const ApiError('分支 tap/feat-slow 已经存在', 400);
        }
      }
      throw const ApiError('not found', 404);
    });

    final space = _TimedSpace(api)..sessions = [Session.fromJson(sessionsList.first)];

    // 1. 不帶 worktree 時維持預設逾時。
    await space.createSession(projectId: 'p1', agent: 'claude');
    expect(api.recorded.last.$4, Api.timeout);

    // 2. 帶 worktree 時等待上限為 180 秒；中間代理回 504 但後端已建好時，重讀 /sessions 認領新會話且不重送 POST。
    mode = 'proxy504_created';
    postCalls = 0;
    final adopted = await space.createSession(
      projectId: 'p1',
      agent: 'claude',
      worktree: (name: 'feat-slow', base: 'main'),
    );
    expect(postCalls, 1);
    final postRecord = api.recorded.firstWhere(
      (r) => r.$1 == 'POST' && r.$2 == '/sessions' && (r.$3 as Map)['worktree'] != null,
    );
    expect(postRecord.$4, worktreeCreateTimeout);
    expect(adopted.id, 's-adopted');
    expect(space.sessions.any((s) => s.id == 's-adopted'), isTrue);

    // 3. POST 逾時但 GET /sessions 成功且仍未見到新會話（僅有舊的已移除同名會話）時，拋出等待提示而非連線失敗，且不自動重送。
    mode = 'timeout_get_ok';
    postCalls = 0;
    sessionsList = [sessionsList.last];
    space.sessions = [Session.fromJson(sessionsList.single)];
    await expectLater(
      () => space.createSession(projectId: 'p1', agent: 'claude', worktree: (name: 'feat-slow', base: 'main')),
      throwsA(isA<WorktreeCreatePendingException>().having((e) => e.message, 'message', '环境准备时间较长，完成后会话会显示在列表中')),
    );
    expect(postCalls, 1);

    // 4. 離線或連不上執行內核（POST 與 GET /sessions 均失敗，且事件連線未推入新會話）時，原樣拋出原本的連線錯誤。
    mode = 'offline_both_fail';
    postCalls = 0;
    await expectLater(
      () => space.createSession(projectId: 'p1', agent: 'claude', worktree: (name: 'feat-slow', base: 'main')),
      throwsA(isA<ApiError>().having((e) => e.message, 'message', '无法连接执行内核')),
    );
    expect(postCalls, 1);

    // 5. 後端明確傳回的錯誤照原樣拋出。
    mode = 'explicit400';
    await expectLater(
      () => space.createSession(projectId: 'p1', agent: 'claude', worktree: (name: 'feat-slow', base: 'main')),
      throwsA(isA<ApiError>().having((e) => e.message, 'message', '分支 tap/feat-slow 已经存在')),
    );
  });

  testWidgets('NewSession、DispatchSheet 与 NewDraft 建立带 worktree 会话等待超过 3 秒显示「正在准备 Worktree 环境…」，超时未见会话时提示等待而不报错', (
    tester,
  ) async {
    var postCompleter = Completer<Object?>();
    var postCount = 0;
    final api = _TimedWorktreeApi((method, uri, body, wait) async {
      if (method == 'GET' && uri.path == '/projects/p1/worktree/bases') {
        return {
          'repo': true,
          'commits': true,
          'branch': 'main',
          'branches': ['main'],
        };
      }
      if (method == 'GET' && uri.path == '/projects/p1/worktree/setup') {
        return {
          'config': {
            'link': <String>[],
            'copy': <String>[],
            'setup': ['npm ci'],
          },
          'candidates': {'link': <String>[], 'copy': <String>[]},
          'trusted': true,
          'commandsHash': 'h1',
        };
      }
      if (method == 'GET' && uri.path == '/projects/p1/commands') {
        return {'commands': <Object>[]};
      }
      if (method == 'GET' && uri.path == '/sessions') {
        return <Object>[];
      }
      if (method == 'POST' && uri.path == '/sessions') {
        postCount++;
        return postCompleter.future;
      }
      return const {'ok': true};
    });

    await phone1x(tester);
    final ws = _TimedWorkspace(api);

    // 1. NewSession
    await tester.pumpWidget(
      pagesApp(
        NewSession(workspace: ws, initialProject: 'p1', initialAgent: 'claude', onCreated: (_) {}, onOpen: (_) {}),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('在新的 worktree 里'));
    await tester.tap(find.text('在新的 worktree 里'));
    await tester.pumpAndSettle();

    final wtNameField = find.byType(EditableText).first;
    await tester.enterText(wtNameField, 'feat-prep');
    await tester.pump();

    await tester.ensureVisible(find.text('开始会话'));
    await tester.tap(find.text('开始会话'));
    await tester.pump(const Duration(seconds: 1));
    expect(postCount, 1);
    expect(find.text('正在准备 Worktree 环境…'), findsNothing);

    await tester.pump(const Duration(seconds: 3));
    expect(find.text('正在准备 Worktree 环境…'), findsOneWidget);

    // 等待期間再次點擊提交按鈕不得重複送出 POST /sessions。
    await tester.tap(find.text('正在启动'), warnIfMissed: false);
    await tester.pump();
    expect(postCount, 1);

    postCompleter.completeError(const ApiError('Gateway Timeout', 524));
    await tester.pumpAndSettle();
    expect(find.text('环境准备时间较长，完成后会话会显示在列表中'), findsOneWidget);
    expect(find.textContaining('Gateway Timeout'), findsNothing);
    expect(postCount, 1);

    // 2. DispatchSheet
    postCompleter = Completer<Object?>();
    postCount = 0;
    await tester.pumpWidget(
      pagesApp(
        DispatchSheet(
          space: ws.space,
          session: pagesSession('s1'),
          draft: '修好登录流程',
          last: () => const LastSettings(),
          worktreeName: () => 'dispatch-wt',
          onDispatched: (_) {},
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('派出去'));
    await tester.tap(find.text('派出去'));
    await tester.pump(const Duration(seconds: 4));
    expect(find.text('正在准备 Worktree 环境…'), findsOneWidget);
    expect(postCount, 1);
    postCompleter.completeError(const ApiError('Bad Gateway', 502));
    await tester.pumpAndSettle();
    expect(find.text('环境准备时间较长，完成后会话会显示在列表中'), findsOneWidget);
    expect(postCount, 1);

    // 3. NewDraft
    postCompleter = Completer<Object?>();
    postCount = 0;
    final draftText = TextEditingController(text: '初始化新分支功能');
    addTearDown(draftText.dispose);
    final draftCfg = DraftConfig()
      ..projectId = 'p1'
      ..agent = 'claude'
      ..more = true
      ..worktreeOn = true
      ..worktreeName = 'draft-wt';
    await tester.pumpWidget(
      pagesApp(
        NewDraft(
          workspace: ws,
          text: draftText,
          config: draftCfg,
          projectId: 'p1',
          agent: 'claude',
          waiting: 0,
          onMenu: () {},
          onCreated: (_) {},
          onMissing: (_) {},
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(named('发送并开始会话'));
    await tester.pump(const Duration(seconds: 4));
    expect(find.text('正在准备 Worktree 环境…'), findsOneWidget);
    expect(postCount, 1);
    postCompleter.completeError(const ApiError('Service Unavailable', 503));
    await tester.pumpAndSettle();
    expect(find.text('环境准备时间较长，完成后会话会显示在列表中'), findsOneWidget);
    expect(postCount, 1);

    // 4. 離線連不上（POST 與 GET /sessions 均失敗）時，界面照原樣顯示連線錯誤，不誤顯等待提示。
    final offlineApi = _TimedWorktreeApi((method, uri, body, wait) async {
      if (method == 'GET' && uri.path == '/projects/p1/worktree/bases') {
        return {
          'repo': true,
          'commits': true,
          'branch': 'main',
          'branches': ['main'],
        };
      }
      if (method == 'GET' && uri.path == '/projects/p1/commands') {
        return {'commands': <Object>[]};
      }
      if (method == 'GET' && uri.path == '/sessions') {
        throw const ApiError('无法连接执行内核', 0);
      }
      if (method == 'POST' && uri.path == '/sessions') {
        throw const ApiError('无法连接执行内核', 0);
      }
      return const {'ok': true};
    });
    final offlineWs = _TimedWorkspace(offlineApi);
    final offlineDraft = TextEditingController(text: '离线建立会话');
    addTearDown(offlineDraft.dispose);
    final offlineCfg = DraftConfig()
      ..projectId = 'p1'
      ..agent = 'claude'
      ..more = true
      ..worktreeOn = true
      ..worktreeName = 'offline-wt';
    await tester.pumpWidget(
      pagesApp(
        NewDraft(
          key: const ValueKey('offline-draft'),
          workspace: offlineWs,
          text: offlineDraft,
          config: offlineCfg,
          projectId: 'p1',
          agent: 'claude',
          waiting: 0,
          onMenu: () {},
          onCreated: (_) {},
          onMissing: (_) {},
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(named('发送并开始会话'));
    await tester.pumpAndSettle();
    expect(find.text('无法连接执行内核'), findsOneWidget);
    expect(find.text('环境准备时间较长，完成后会话会显示在列表中'), findsNothing);
  });

  testWidgets('ActionsSheet：无可用 worktree 的会话打开环境准备时不传 sessionId（仅信任不执行），有可用 worktree 时才传 sessionId', (tester) async {
    Map<String, dynamic>? trustBody;
    final api = PagesApi({
      'GET /sessions/s1/settings/actions': (uri, body) => {
        'path': '/tmp/p/tap-code.json',
        'content': '{"actions":[],"worktree":{"setup":["npm run codegen"]}}',
        'etag': 'e1',
        'exists': true,
        'format': 'json',
      },
      'GET /projects/p1/worktree/setup': (uri, body) => {
        'config': {
          'link': <String>[],
          'copy': <String>[],
          'setup': ['npm run codegen'],
        },
        'candidates': {'link': <String>[], 'copy': <String>[]},
        'trusted': false,
        'commandsHash': 'hash-no-wt',
      },
      'POST /projects/p1/worktree/setup-trust': (uri, body) {
        trustBody = (body! as Map).cast<String, dynamic>();
        return {'trusted': true, 'setupState': null, 'setupError': null};
      },
    });

    await phone1x(tester);
    await tester.pumpWidget(
      pagesApp(
        Opener(
          open: (context) => showActionsSheet(
            context,
            api: api,
            sessionId: 's1',
            projectId: 'p1',
            worktreeSetup: true,
            hasWorktree: false,
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(named('Worktree 环境准备…'));
    await tester.pumpAndSettle();

    expect(find.text('信任此初始化命令'), findsOneWidget);
    expect(find.text('允许并在此 Worktree 执行'), findsNothing);
    await tester.tap(named('信任此初始化命令'));
    await tester.pumpAndSettle(const Duration(seconds: 5));
    expect(trustBody, {'commandsHash': 'hash-no-wt'});
  });
}
