// 新会话頁（lib/pages/new_session.dart 與 history_list.dart、worktree_fields.dart）：
// 截圖跟網頁端量的 nsess 情境比（app/tool/spec/measure.mjs：歷史對話、新会话，手機淺色與深色；電腦是置中的
// 對話框），位置照量到的數字比；點了發生什麼（開會話、恢復歷史對話、打開開著的、導向添加專案獨立頁、worktree）照
// 假的後端收到的請求比。
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/add_project_page.dart';
import 'package:tap_code/pages/history_list.dart';
import 'package:tap_code/pages/new_draft.dart';
import 'package:tap_code/pages/new_session.dart';
import 'package:tap_code/pages/team/team_member_options.dart' show clearTeamModelCaches;
import 'package:tap_code/pages/workspace.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/form.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'field_semantics.dart';
import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'login_test.dart' show enabled, phone, wrap;
import 'test_now.dart';

/// 假的後端：照路徑回固定的資料，記下收到的請求。
class FakeApi extends Api {
  FakeApi() : super('http://fake');

  final requests = <(String, String, Object?)>[];
  var _next = 0;
  var _nextProject = 0;

  /// 項目是倉庫（「在新的 worktree 里」出現）。
  var repo = true;

  /// 開會話失敗時的原因。
  String? failLaunch;

  static int get _now => testNow;

  static Map<String, dynamic> history(String agent, {String? project}) => {
    'items': agent != 'claude'
        ? []
        : [
            for (final (id, ago) in [('s1', 5000), ('s2', 10 * 60000), ('s3', 8 * 3600000)])
              {
                'agent': 'claude',
                'agentSessionId': 'c-$id',
                'cwd': '/var/tmp/tap-preview/flutter/p',
                'prompt': '跑一下测试，看看哪里有问题',
                'updatedAt': _now - ago,
                'size': 100,
                'projectId': 'p1',
                'tapSessionId': id,
              },
            {
              'agent': 'claude',
              'agentSessionId': 'c-old',
              'cwd': '/srv/old-site',
              'prompt': '整理一下首页的样式',
              'updatedAt': _now - 3 * 86400000,
              'size': 100,
            },
          ].where((item) => project == null || item['projectId'] == project).toList(),
  };

  Object? _answer(String method, String path, Object? body) {
    final uri = Uri.parse(path);
    switch ((method, uri.path)) {
      case ('GET', '/history'):
        return history(uri.queryParameters['agent']!, project: uri.queryParameters['projectId']);
      case ('GET', '/fs/suggest'):
        return {
          'home': '/root',
          'recent': [
            {'path': '/root', 'name': 'root', 'source': 'claude', 'lastUsed': _now - 1000},
            {'path': '/home/me/code/notes', 'name': 'notes', 'source': 'codex', 'lastUsed': _now - 86400000 - 1000},
          ],
          'repos': [
            for (final name in ['api-server', 'mobile-app', 'design-system', 'docs-site'])
              {'name': name, 'path': '/home/me/code/$name', 'git': true},
            {'name': 'web-app', 'path': '/var/tmp/tap-preview/flutter/p', 'git': true},
          ],
        };
      case ('GET', '/fs/list'):
        final at = uri.queryParameters['path']!;
        return {
          'path': at.endsWith('/') && at.length > 1 ? at.substring(0, at.length - 1) : at,
          'parent': at == '/' ? null : '/',
          'entries': [
            for (final name in ['code', 'Downloads', 'notes'])
              {
                'name': name,
                'path': '${at == '/' ? '' : at.replaceAll(RegExp(r'/+$'), '')}/$name',
                'git': name == 'notes',
              },
          ],
        };
      case ('GET', '/projects/p1/worktree/bases'):
        return {
          'repo': repo,
          'commits': true,
          'branch': 'main',
          'branches': ['main', 'dev'],
        };
      case ('POST', '/sessions'):
        if (failLaunch != null) throw ApiError(failLaunch!, 400);
        final request = body! as Map;
        return {
          'id': 'new-${++_next}',
          'projectId': request['projectId'],
          'title': '',
          'agent': request['agent'],
          'createdAt': _now,
          'status': 'running',
        };
      case ('POST', '/projects'):
        final request = body! as Map;
        final n = ++_nextProject;
        return {'id': n == 1 ? 'p-new' : 'p-new-$n', 'name': request['name'], 'path': request['path']};
    }
    if (method == 'GET' && uri.path.endsWith('/worktree/bases')) {
      return {
        'repo': repo,
        'commits': true,
        'branch': 'main',
        'branches': ['main', 'dev'],
      };
    }
    if (method == 'GET' && uri.path.endsWith('/models')) {
      return {'models': const <Object?>[]};
    }
    if (method == 'GET' && uri.path.endsWith('/commands')) {
      return {'commands': const <Object?>[]};
    }
    if (method == 'GET' && uri.path == '/teams') {
      return {'teams': const <Object?>[]};
    }
    if (method == 'GET' && uri.path == '/plugins') {
      return {'plugins': const <Object?>[]};
    }
    throw ApiError('没有这个接口：$method $path', 404);
  }

  Future<T> _call<T>(String method, String path, Object? body) async {
    requests.add((method, path, body));
    // 照真的後端一樣經過 JSON，型別才會是 Map<String, dynamic>。
    return jsonDecode(jsonEncode(_answer(method, path, body))) as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _call<T>('GET', path, null);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) =>
      _call<T>('POST', path, body ?? const {});
}

class FakeSpace extends ServerSpace {
  FakeSpace(this.fake, {String id = 's1', String name = '本机'})
    : super(Server(id: id, name: name, address: 'http://fake', token: 't'));

  final FakeApi fake;

  @override
  Api get api => fake;
}

/// 不連後端的工作區：一台伺服器、一個項目、三個 CLI、三個開著的會話（歷史對話的前三段）。
class FakeWorkspace extends Workspace {
  FakeWorkspace({bool history = true, bool project = true, bool withSessions = true}) : super(Servers(MemoryStore())) {
    space
      ..projects = [
        if (project) Project.fromJson({'id': 'p1', 'name': 'web-app', 'path': '/var/tmp/tap-preview/flutter/p'}),
      ]
      ..agents = [
        {'id': 'claude', 'name': 'Claude Code', 'available': true, 'executable': '/usr/bin/claude'},
        {'id': 'codex', 'name': 'Codex', 'available': true, 'executable': '/usr/bin/codex'},
        {'id': 'shell', 'name': '终端', 'available': true, 'executable': '/bin/bash'},
      ]
      ..capabilities = {'history': history, 'browse': true, 'browseCreate': true}
      ..sessions = [
        if (withSessions)
          for (final id in ['s1', 's2', 's3'])
            Session.fromJson({
              'id': id,
              'projectId': 'p1',
              'title': '',
              'agent': 'claude',
              'createdAt': 0,
              'status': 'running',
            }),
      ];
    space.addListener(notifyListeners);
  }

  final api = FakeApi();
  late final space = FakeSpace(api);

  @override
  List<ServerSpace> get spaces => [space];

  @override
  List<Project> get projects => space.projects;
}

/// 打開新会话頁的首頁：一打開就推進那一頁。
class _Opener extends StatefulWidget {
  const _Opener({required this.open});

  final Future<void> Function(BuildContext context) open;

  @override
  State<_Opener> createState() => _OpenerState();
}

class _OpenerState extends State<_Opener> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => widget.open(context));
  }

  @override
  Widget build(BuildContext context) => ColoredBox(color: TapTheme.colorsOf(context).sessionBg);
}

/// 結果：開好的會話、打開的會話。
class Outcome {
  final created = <Session>[];
  final opened = <String>[];
  var closed = false;
}

Future<Outcome> open(
  WidgetTester tester,
  FakeWorkspace workspace, {
  Brightness brightness = Brightness.light,
  NewSessionMode mode = NewSessionMode.create,
  String? agent = 'claude',
  bool desktop = false,
}) async {
  final outcome = Outcome();
  Widget opener(BuildContext context) => _Opener(
    open: (context) async {
      await showNewSession(
        context,
        workspace: workspace,
        projectId: 'p1',
        agent: agent,
        mode: mode,
        onCreated: outcome.created.add,
        onOpen: outcome.opened.add,
      );
      outcome.closed = true;
    },
  );
  if (desktop) {
    // 電腦：滑鼠操作（整個畫面放大 14/13），1280×860 是電腦版的對話框。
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
        home: Builder(builder: opener),
      ),
    );
  } else {
    await phone(tester);
    await tester.pumpWidget(wrap(Builder(builder: opener), brightness));
  }
  await tester.pumpAndSettle();
  return outcome;
}

/// 元件的位置（相對於畫面左上角）。
Rect rect(WidgetTester tester, Finder finder) => tester.getRect(finder);

Finder label(String text) => find.bySemanticsLabel(text);

void main() {
  setUp(() {
    clearHistoryCache();
    clearDraftCaches();
    clearTeamModelCaches();
  });

  for (final brightness in lightOnly) {
    testWidgets('历史对话（${brightness.name}）', (tester) async {
      final workspace = FakeWorkspace();
      await open(tester, workspace, brightness: brightness, mode: NewSessionMode.history);
      expect(find.text('跑一下测试，看看哪里有问题'), findsNWidgets(3));
      await expectLater(
        find.byType(NewSession),
        matchesGoldenFile('goldens/new_session_history_${brightness.name}.png'),
      );
    });

    testWidgets('新会话（${brightness.name}）', (tester) async {
      await open(tester, FakeWorkspace(), brightness: brightness);
      expect(find.text('在新的 worktree 里'), findsOneWidget);
      expect(find.text('添加项目…'), findsOneWidget);
      await expectLater(find.byType(NewSession), matchesGoldenFile('goldens/new_session_new_${brightness.name}.png'));
    });
  }

  testWidgets('电脑：置中的对话框（宽 480、圆角 14、标题列 54）', (tester) async {
    await open(tester, FakeWorkspace(), desktop: true);
    // 網頁端 1280×860：對話框 [400,70.5 480×719]，標題列 54 高；放大 14/13 之後照 CSS 像素量。
    final dialog = rect(tester, find.byType(NewSession));
    expect(dialog.width, closeTo(480 - 2, 1));
    expect(dialog.left, closeTo(401, 1));
    expect(label('关闭'), findsOneWidget);
    expect(rect(tester, label('新会话或历史对话')).top - dialog.top, closeTo(14, 1));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/new_session_desktop_light.png'));
    await tester.tap(label('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(NewSession), findsNothing);
  });

  testWidgets('位置照网页端量的（手机 402×874）', (tester) async {
    await open(tester, FakeWorkspace());
    // nsess 情境（MODE=new）：分頁 [20,66 362×33.7]、CLI 的三格 [20,142.4 116.7×53.1]、項目 [20,238.2 362×52.8]、
    // 「添加项目…」[12,299]、開關那一列 [20,348.6]。
    final tabs = rect(tester, label('新会话或历史对话'));
    expect(tabs.top, closeTo(66, 1));
    expect(tabs.left, closeTo(20, 0.5));
    expect(tabs.width, closeTo(362, 0.5));
    expect(tabs.height, closeTo(33.7, 0.5));
    final claude = rect(tester, label('Claude Code claude'));
    expect(claude.top, closeTo(142.4, 1));
    expect(claude.width, closeTo(116.7, 0.5));
    expect(claude.height, closeTo(53.1, 0.5));
    expect(rect(tester, label('Codex codex')).left, closeTo(142.7, 0.5));
    final project = rect(tester, find.byType(ChoiceList<String>));
    expect(project.top, closeTo(238.2, 1));
    expect(project.height, closeTo(52.8, 0.5));
    final add = rect(tester, label('添加项目…'));
    expect(add.top, closeTo(299, 1));
    expect(add.left, closeTo(12, 0.5));
    // 項目下方緊接 CLI 啟動選項分組，再接 worktree 開關列。
    final optionsLegend = rect(tester, find.text('选项'));
    expect(optionsLegend.top, greaterThan(add.bottom));
    expect(rect(tester, label('在新的 worktree 里')).top, greaterThan(optionsLegend.bottom));
    // 開始會話：42 高、撐滿。
    final start = rect(tester, label('开始会话'));
    expect(start.height, 42);
    expect(start.width, closeTo(362, 0.5));
  });

  testWidgets('歷史對話的搜尋欄逐字輸入時，輸入欄在讀屏樹裡的位置不變', (tester) async {
    final handle = tester.ensureSemantics();
    try {
      await open(tester, FakeWorkspace(), mode: NewSessionMode.history);
      await expectFieldStaysPut(tester, find.byType(EditableText), ['跑', '跑一下', '']);
    } finally {
      handle.dispose();
    }
  });

  testWidgets('历史对话的位置：标题为「历史对话」，含搜索过滤栏，每列 53.9 且支持按关键词筛选', (tester) async {
    await open(tester, FakeWorkspace(), mode: NewSessionMode.history);
    // 視窗標題顯示「历史对话」（分頁標籤亦有一處「历史对话」）。
    expect(find.text('历史对话'), findsNWidgets(2));
    expect(rect(tester, label('哪个 CLI 的历史对话')).top, closeTo(117.7, 1));
    final chip = rect(tester, label('web-app'));
    expect(chip.top, closeTo(166.9, 1));
    expect(chip.height, closeTo(26, 0.5));
    // 搜尋欄外框高 36 自 264.8 起，內部 18 高的文字輸入框垂直置中於框內（約 273.8）。
    final search = rect(tester, label('搜索历史对话'));
    expect(search.top, closeTo(273.8, 2));
    final rows = [
      for (final ago in ['刚刚', '10分钟', '8小时']) rect(tester, label('跑一下测试，看看哪里有问题，$ago，运行中')),
    ];
    // 搜尋欄外框 36 + 下留白 10 = 46，第一列自 310.8 起，每列 53.86。
    expect(rows.first.top, closeTo(310.8, 2));
    expect(rows.first.height, closeTo(53.86, 0.5));
    expect(rows[1].top - rows[0].top, closeTo(53.86, 0.5));
    expect(rows.first.left, 20);
    expect(rows.first.width, 362);
    // 關鍵字篩選生效。
    await tester.enterText(find.byType(EditableText), '不存在的关键词');
    await tester.pump();
    expect(find.text('未找到匹配的历史对话。'), findsOneWidget);
  });

  testWidgets('点开着的对话：直接打开那个会话，不重复启动', (tester) async {
    final workspace = FakeWorkspace();
    final outcome = await open(tester, workspace, mode: NewSessionMode.history);
    await tester.tap(label('跑一下测试，看看哪里有问题，10分钟，运行中'));
    await tester.pumpAndSettle();
    expect(outcome.opened, ['s2']);
    expect(outcome.closed, isTrue);
    expect(workspace.api.requests.where((r) => r.$1 == 'POST'), isEmpty);
  });

  testWidgets('所有目录：列出不是项目的目录；点了先建项目，再用 --resume 恢复，取代原来的会话', (tester) async {
    final workspace = FakeWorkspace();
    final outcome = await open(tester, workspace, mode: NewSessionMode.history);
    await tester.tap(label('所有目录'));
    await tester.pumpAndSettle();
    expect(find.text('old-site'), findsOneWidget);
    expect(find.text('web-app'), findsNWidgets(4));
    await tester.tap(label('整理一下首页的样式，3天，恢复'));
    await tester.pumpAndSettle();
    final posts = workspace.api.requests.where((r) => r.$1 == 'POST').toList();
    expect(posts.map((r) => r.$2), ['/projects', '/sessions']);
    expect(posts.first.$3, {'name': 'old-site', 'path': '/srv/old-site'});
    expect(posts.last.$3, {
      'projectId': 'p-new',
      'agent': 'claude',
      'args': ['--resume', 'c-old'],
    });
    expect(outcome.created.single.projectId, 'p-new');
    expect(outcome.closed, isTrue);
  });

  testWidgets('Codex 栏没有对话时说明', (tester) async {
    await open(tester, FakeWorkspace(), mode: NewSessionMode.history);
    await tester.tap(label('Codex'));
    await tester.pumpAndSettle();
    expect(find.text('这个项目目录里还没有 Codex 的历史对话。'), findsOneWidget);
    expect(find.textContaining('codex resume'), findsOneWidget);
  });

  testWidgets('没有历史对话的功能：没有两个分页，直接是新会话', (tester) async {
    await open(tester, FakeWorkspace(history: false), mode: NewSessionMode.history);
    expect(label('新会话或历史对话'), findsNothing);
    expect(find.text('CLI'), findsOneWidget);
  });

  testWidgets('选 Codex、继续最近的对话、启动参数：命令跟着变，开始会话照这些送出', (tester) async {
    final workspace = FakeWorkspace();
    final outcome = await open(tester, workspace);
    expect(find.textContaining(r'$ claude'), findsOneWidget);
    await tester.tap(label('Codex codex'));
    await tester.pump();
    await tester.tap(label('继续最近的对话'));
    await tester.pump();
    expect(find.textContaining('由 Codex 自己恢复该项目最近一次对话'), findsOneWidget);
    await tester.tap(label('启动参数'));
    await tester.pump();
    await tester.enterText(find.byType(EditableText).last, '--search\n\n--model o3');
    await tester.pump();
    expect(find.textContaining(' codex resume --last --search --model o3'), findsOneWidget);
    await tester.tap(label('开始会话'));
    await tester.pumpAndSettle();
    expect(workspace.api.requests.last.$3, {
      'projectId': 'p1',
      'agent': 'codex',
      'args': ['resume', '--last', '--search', '--model o3'],
    });
    expect(outcome.created.single.agent, 'codex');
    expect(outcome.closed, isTrue);
  });

  testWidgets('开会话失败：原因写在按钮上方，页面留着', (tester) async {
    final workspace = FakeWorkspace()..api.failLaunch = '项目目录不存在';
    final outcome = await open(tester, workspace);
    await tester.tap(label('开始会话'));
    await tester.pumpAndSettle();
    expect(find.text('项目目录不存在'), findsOneWidget);
    expect(outcome.closed, isFalse);
  });

  testWidgets('在新的 worktree 里：预填名称、选分支，命令底下的目录跟着变，送出时带上', (tester) async {
    final workspace = FakeWorkspace();
    await open(tester, workspace);
    await tester.tap(label('在新的 worktree 里'));
    await tester.pumpAndSettle();
    // 打開 worktree 時沒有「继续最近的对话」（新的 worktree 裡沒有對話可以接續）。
    expect(find.text('继续最近的对话'), findsNothing);
    final name = tester.widget<EditableText>(find.byType(EditableText).first).controller.text;
    expect(name, matches(RegExp(r'^wt-\d{4}-[0-9a-f]{4}$')));
    expect(find.textContaining('.tap-code/worktrees/$name'), findsWidgets);
    await tester.tap(label('基于分支 main'));
    await tester.pumpAndSettle();
    expect(find.text('主工作目录当前所在的分支'), findsOneWidget);
    await tester.tap(label('dev'));
    await tester.pumpAndSettle();
    expect(find.textContaining('从 dev 现在的提交开出来'), findsOneWidget);
    await tester.enterText(find.byType(EditableText).first, 'fix-login');
    await tester.pump();
    expect(find.textContaining('/var/tmp/tap-preview/flutter/p/.tap-code/worktrees/fix-login'), findsOneWidget);
    // 名稱不合規則：開始會話按不下；失焦之後寫原因。
    await tester.enterText(find.byType(EditableText).first, 'a b');
    await tester.pump();
    expect(enabled(tester, '开始会话'), isFalse);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(find.text('名称只能用英文字母、数字和 . _ -，以字母或数字开头'), findsWidgets);
    await tester.enterText(find.byType(EditableText).first, 'fix-login');
    await tester.pump();
    await tester.ensureVisible(label('开始会话'));
    await tester.pumpAndSettle();
    await tester.tap(label('开始会话'));
    await tester.pumpAndSettle();
    expect(workspace.api.requests.last.$3, {
      'projectId': 'p1',
      'agent': 'claude',
      'args': <String>[],
      'worktree': {'name': 'fix-login', 'base': 'dev'},
    });
  });

  testWidgets('不是仓库：没有 worktree 那一块', (tester) async {
    final workspace = FakeWorkspace()..api.repo = false;
    await open(tester, workspace);
    expect(find.text('在新的 worktree 里'), findsNothing);
  });

  testWidgets('添加项目…：「完成」不改原选择，「在此项目开始会话」选中新项目并聚焦开始按钮', (tester) async {
    final workspace = FakeWorkspace();
    await open(tester, workspace);
    expect(tester.getSemantics(label('web-app')).flagsCollection.isChecked.toString(), contains('isTrue'));

    // 1) 新增「notes」後點擊「完成」：僅關閉分步頁，維持原選中專案 web-app。
    await tester.tap(label('添加项目…'));
    await tester.pumpAndSettle();
    expect(find.byType(AddProjectPage), findsOneWidget);
    expect(enabled(tester, '保存项目'), isFalse);

    await tester.tap(label('notes').first);
    await tester.pumpAndSettle();
    expect(enabled(tester, '保存项目'), isTrue);

    await tester.tap(label('保存项目'));
    await tester.pumpAndSettle();
    expect(workspace.api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/projects').single.$3, {
      'name': 'notes',
      'path': '/home/me/code/notes',
    });
    expect(find.text('已添加'), findsOneWidget);
    await tester.tap(label('完成'));
    await tester.pumpAndSettle();
    expect(find.byType(AddProjectPage), findsNothing);
    expect(tester.getSemantics(label('web-app')).flagsCollection.isChecked.toString(), contains('isTrue'));
    expect(tester.getSemantics(label('notes')).flagsCollection.isChecked.toString(), contains('isFalse'));

    // 2) 再新增「api-server」後點擊「在此项目开始会话」：選中新專案並將焦點移至「开始会话」。
    await tester.tap(label('添加项目…'));
    await tester.pumpAndSettle();
    await tester.tap(label('api-server').first);
    await tester.pumpAndSettle();
    await tester.tap(label('保存项目'));
    await tester.pumpAndSettle();
    await tester.tap(label('在此项目开始会话'));
    await tester.pumpAndSettle();
    expect(find.byType(AddProjectPage), findsNothing);
    expect(tester.getSemantics(label('api-server')).flagsCollection.isChecked.toString(), contains('isTrue'));
    expect(enabled(tester, '开始会话'), isTrue);
    expect(Focus.of(tester.element(label('开始会话'))).hasFocus, isTrue);
  });

  testWidgets('首页入口打开添加项目：「完成」不改原选择，「在此项目开始会话」选中新项目并聚焦首页输入框', (tester) async {
    final workspace = FakeWorkspace(withSessions: false);
    final prefs = Prefs.memory()..lastProject = 'p1';
    await phone(tester);
    await tester.pumpWidget(wrap(WorkspacePage(workspace: workspace, prefs: prefs), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.byType(NewDraft), findsOneWidget);
    expect(find.bySemanticsLabel('项目目录：web-app'), findsOneWidget);

    // 1) 首頁點專案選單「添加项目…」→ 保存 notes → 點「完成」：不更改首頁原選專案 web-app。
    await tester.tap(find.bySemanticsLabel('项目目录：web-app'));
    await tester.pumpAndSettle();
    await tester.tap(label('添加项目…'));
    await tester.pumpAndSettle();
    expect(find.byType(AddProjectPage), findsOneWidget);
    await tester.tap(label('notes').first);
    await tester.pumpAndSettle();
    await tester.tap(label('保存项目'));
    await tester.pumpAndSettle();
    await tester.tap(label('完成'));
    await tester.pumpAndSettle();
    expect(find.byType(AddProjectPage), findsNothing);
    expect(prefs.lastProject, 'p1');
    expect(find.bySemanticsLabel('项目目录：web-app'), findsOneWidget);

    // 2) 再次打開新增 api-server → 點「在此项目开始会话」：首頁切換為 api-server 並聚焦第一句話輸入框。
    await tester.tap(find.bySemanticsLabel('项目目录：web-app'));
    await tester.pumpAndSettle();
    await tester.tap(label('添加项目…'));
    await tester.pumpAndSettle();
    await tester.tap(label('api-server').first);
    await tester.pumpAndSettle();
    await tester.tap(label('保存项目'));
    await tester.pumpAndSettle();
    await tester.tap(label('在此项目开始会话'));
    await tester.pumpAndSettle();
    expect(find.byType(AddProjectPage), findsNothing);
    expect(prefs.lastProject, 'p-new-2');
    expect(find.bySemanticsLabel('项目目录：api-server'), findsOneWidget);
    final draftInput = tester.widget<EditableText>(find.byType(EditableText).first);
    expect(draftInput.focusNode.hasFocus, isTrue);
  });

  testWidgets('还没有项目时显示空状态与「添加项目…」入口，首个项目点「完成」自动选中但不聚焦开始按钮', (tester) async {
    final workspace = FakeWorkspace(project: false);
    await open(tester, workspace);
    expect(find.text('尚未添加项目'), findsOneWidget);
    expect(label('添加项目…'), findsOneWidget);
    expect(enabled(tester, '开始会话'), isFalse);

    await tester.tap(label('添加项目…'));
    await tester.pumpAndSettle();
    expect(find.byType(AddProjectPage), findsOneWidget);

    await tester.tap(label('notes').first);
    await tester.pumpAndSettle();
    await tester.tap(label('保存项目'));
    await tester.pumpAndSettle();
    await tester.tap(label('完成'));
    await tester.pumpAndSettle();

    expect(find.byType(AddProjectPage), findsNothing);
    expect(tester.getSemantics(label('notes')).flagsCollection.isChecked.toString(), contains('isTrue'));
    expect(enabled(tester, '开始会话'), isTrue);
    expect(Focus.of(tester.element(label('开始会话'))).hasFocus, isFalse);
  });

  testWidgets('首页尚无已选项目时添加首个项目并点「完成」：自动选中新项目但不聚焦输入框', (tester) async {
    final workspace = FakeWorkspace(project: false, withSessions: false);
    final prefs = Prefs.memory();
    await phone(tester);
    await tester.pumpWidget(wrap(WorkspacePage(workspace: workspace, prefs: prefs), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.text('还没有项目目录。'), findsOneWidget);

    await tester.tap(label('添加一个'));
    await tester.pumpAndSettle();
    expect(find.byType(AddProjectPage), findsOneWidget);

    await tester.tap(label('notes').first);
    await tester.pumpAndSettle();
    await tester.tap(label('保存项目'));
    await tester.pumpAndSettle();
    await tester.tap(label('完成'));
    await tester.pumpAndSettle();

    expect(find.byType(AddProjectPage), findsNothing);
    expect(prefs.lastProject, 'p-new');
    expect(find.bySemanticsLabel('项目目录：notes'), findsOneWidget);
    final draftInput = tester.widget<EditableText>(find.byType(EditableText).first);
    expect(draftInput.focusNode.hasFocus, isFalse);
  });

  testWidgets('首页 lastProject 未设或已失效但已有项目时，添加新项目点「完成」不改画面上的原选择', (tester) async {
    final workspace = FakeWorkspace(withSessions: false);
    final prefs = Prefs.memory()..lastProject = 'removed-project-id';
    await phone(tester);
    await tester.pumpWidget(wrap(WorkspacePage(workspace: workspace, prefs: prefs), Brightness.light));
    await tester.pumpAndSettle();
    // lastProject 已失效，首頁自動回落顯示第一個專案 web-app。
    expect(find.bySemanticsLabel('项目目录：web-app'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('项目目录：web-app'));
    await tester.pumpAndSettle();
    await tester.tap(label('添加项目…'));
    await tester.pumpAndSettle();
    await tester.tap(label('notes').first);
    await tester.pumpAndSettle();
    await tester.tap(label('保存项目'));
    await tester.pumpAndSettle();
    await tester.tap(label('完成'));
    await tester.pumpAndSettle();

    expect(find.byType(AddProjectPage), findsNothing);
    expect(find.bySemanticsLabel('项目目录：web-app'), findsOneWidget);
    expect(prefs.lastProject, 'removed-project-id');
  });
}
