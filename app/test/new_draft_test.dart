// 新會話的首頁：打招呼、項目目錄與 CLI、第一句話寫了才能開始；終端不用寫第一句話；開始時的審批模式、模型、思考強度
// 與配置；同時做幾個方案與統籌；更多选项；接着之前的对话；輸入卡的插件槽（繁體轉換的預覽、「转为繁体」與提示、開始
// 會話前的轉換）。
// 淺色、深色的截圖跟網頁端量的 draft 情境比（`scripts/limit.sh -- node app/tool/spec/measure.mjs draft phone light`，
// 加 TAG、PLANS、SELECT、MORE、RECENT、PROFILES、TEXT 這些見 measure.mjs 的說明）。語言轉換的引擎在測試開始前建好
// （真的字典）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/composer.dart' show stagedUploadPath;
import 'package:tap_code/pages/new_draft.dart';
import 'package:tap_code/pages/session/composer_pills.dart' show ComposerAttachmentBar, ComposerPill;
import 'package:tap_code/pages/session/topbar.dart' show CountBadge, UpdateDot;
import 'package:tap_code/platform/drop_files.dart';
import 'package:tap_code/platform/paste_files.dart';
import 'package:tap_code/plugins/composer_addons.dart';
import 'package:tap_code/plugins/lang_convert/composer_addon.dart';
import 'package:tap_code/plugins/lang_convert/load.dart';
import 'package:tap_code/state/draft_store.dart' show newSessionDraft;
import 'package:tap_code/state/notice_feeds.dart' show UpdateFeed;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/agent_icon.dart';
import 'package:tap_code/ui/icon.dart' show TapIconView;
import 'package:tap_code/ui/pet.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'composer_test.dart' show phone;
import 'field_semantics.dart';
import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'login_test.dart' show enabled, wrap;
import 'press_test.dart' show fillOf, pressOn, textOf;
import 'reconnect_test.dart' show FakeApi;
import 'sidebar_rest_test.dart' show summaryOf;

/// 假的後端：模型清單、倉庫資訊、歷史對話、開會話、排進佇列、改名稱。記下每一個請求。
class DraftApi extends Api {
  DraftApi() : super('http://fake', 't');

  final requests = <(String, String, Object?)>[];

  /// 項目是倉庫、有提交。
  var repo = true;
  var commits = true;

  /// Claude Code 的歷史對話（`/history?agent=claude`）。
  var history = <Map<String, dynamic>>[];

  /// 這個方案（A、B、C）開不成。
  String? failPlan;

  /// 第一句話排不進新會話的佇列。
  var failQueue = false;

  /// 附件上傳失敗（模擬磁碟空間不足或網路中斷，驗證空會話原子回滾）。
  var failUpload = false;
  final uploads = <({String session, String name, Uint8List bytes, String? type})>[];
  var _uploadSeq = 0;

  /// 語言轉換插件的設定（`/plugins/lang-convert/settings` 的 settings；null 是讀不到，照預設）。
  Map<String, String>? zhtw;

  /// 額外加入 Claude Code 清單的模型（測試超長名稱在手機窄寬下的截斷）。
  List<Map<String, dynamic>> extraClaudeModels = const [];
  var _next = 0;

  /// 開會話的請求（照順序）。
  List<Map> get launches => [
    for (final (method, path, body) in requests)
      if (method == 'POST' && path == '/sessions') body! as Map,
  ];

  Object? _answer(String method, String path, Object? body) {
    final uri = Uri.parse(path);
    switch ((method, uri.path)) {
      case ('GET', '/agents/claude/models'):
        return {
          'models': [
            {'id': 'default', 'name': 'Default (recommended)', 'description': 'Sonnet 5.5 · Efficient', 'efforts': []},
            {
              'id': 'opus',
              'name': 'Opus',
              'description': 'Opus 5.5 · Best for everyday, complex tasks',
              'efforts': [],
              'speeds': [
                {'id': 'fast', 'name': 'Fast'},
              ],
            },
            {'id': 'sonnet', 'name': 'Sonnet', 'description': 'Sonnet 5.5 · Efficient', 'efforts': []},
            ...extraClaudeModels,
          ],
          'default': {'model': null, 'speed': null},
        };
      case ('GET', '/agents/codex/models'):
        return {
          'models': [
            {
              'id': 'gpt-6.1-sol',
              'name': 'GPT-6.1 Sol',
              'efforts': [
                {'id': 'low'},
                {'id': 'medium'},
                {'id': 'high'},
              ],
              'defaultEffort': 'medium',
            },
          ],
          'default': {'model': 'gpt-6.1-sol', 'modelName': 'GPT-6.1 Sol'},
        };
      case ('GET', '/agents/agy/models'):
        return {
          'models': [
            {
              'id': 'gemini-4-neon',
              'name': 'Gemini 4 Neon',
              'efforts': [
                {'id': 'low'},
                {'id': 'high'},
                {'id': 'max'},
              ],
              'defaultEffort': 'high',
            },
          ],
          'default': {'model': 'gemini-4-neon', 'modelName': 'Gemini 4 Neon'},
        };
      case ('GET', '/projects/p1/worktree/bases'):
        return {
          'repo': repo,
          'commits': commits,
          'branch': 'main',
          'branches': ['main', 'dev'],
        };
      case ('GET', '/history'):
        return {'items': uri.queryParameters['agent'] == 'claude' ? history : []};
      case ('GET', '/projects/p1/commands'):
        return {
          'commands': [
            if (uri.queryParameters['agent'] == 'codex') {'name': r'$build', 'description': '项目技能', 'source': 'skill'},
          ],
        };
      case ('POST', '/sessions'):
        final request = body! as Map;
        final compare = request['compare'] as Map?;
        if (failPlan != null && compare?['plan'] == failPlan) throw const ApiError('worktree 已存在', 409);
        final worktree = request['worktree'] as Map?;
        final name = worktree?['name'];
        return {
          'id': 'new-${++_next}',
          'projectId': request['projectId'],
          'title': '',
          'agent': request['agent'],
          'createdAt': 1,
          'status': 'running',
          if (worktree != null)
            'worktree': {
              'name': name,
              'path': '/srv/web-app/.tap-code/worktrees/$name',
              'branch': 'tap/$name',
              'base': worktree['base'] ?? 'main',
              'baseCommit': 'abc1234',
            },
          'compare': ?compare,
        };
      case ('POST', '/projects'):
        final request = body! as Map;
        return {'id': 'p-new', 'name': request['name'], 'path': request['path']};
      case ('POST', final at) when at.endsWith('/queue'):
        if (failQueue) throw const ApiError('会话还没准备好', 409);
        return {'id': 'q1', 'text': (body! as Map)['text'], 'at': 1};
      case ('PATCH', _):
        return {'ok': true};
      case ('DELETE', _):
        return {'ok': true};
      case ('GET', '/plugins/lang-convert/settings') when zhtw != null:
        return {'settings': zhtw};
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

  @override
  Future<T> patch<T>(String path, [Object? body]) => _call<T>('PATCH', path, body ?? const {});

  @override
  Future<T> delete<T>(String path) => _call<T>('DELETE', path, null);

  @override
  Future<({String path, String relative})> uploadPaths(
    String session,
    String name,
    List<int> bytes, {
    String? type,
  }) async {
    final data = Uint8List.fromList(bytes);
    requests.add(('UPLOAD', '/sessions/$session/uploads', {'name': name, 'size': data.length, 'type': type}));
    if (failUpload) throw const ApiError('磁盘空间不足', 507);
    uploads.add((session: session, name: name, bytes: data, type: type));
    final tag = (++_uploadSeq).toRadixString(16).padLeft(12, '0');
    final staged = stagedUploadPath(name);
    final relative = staged.replaceFirst(RegExp(r'-[0-9a-f]{12}(?=(\.[^.]+)?$)'), '-$tag');
    return (path: '/srv/web-app/$relative', relative: relative);
  }
}

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 's1', name: '本机', address: 'http://fake', token: 't'));

  final Api? fake;

  @override
  Api get api => fake ?? super.api;
}

/// Claude Code 的兩組配置（預設是「中转站」：Opus）。
const profiles = {
  'defaultProfile': 'relay',
  'profiles': [
    {'id': 'default', 'name': '默认'},
    {
      'id': 'relay',
      'name': '中转站',
      'env': ['ANTHROPIC_BASE_URL', 'ANTHROPIC_AUTH_TOKEN'],
      'model': 'opus',
    },
  ],
};

/// 不連後端的工作區：一台伺服器、一個項目目錄、三個 CLI，有歷史對話的功能。給了 [api] 時請求都由它回答。
class FakeWorkspace extends Workspace {
  FakeWorkspace({bool project = true, Api? api, bool relay = false, bool agy = false})
    : space = _Space(api),
      super(Servers(MemoryStore())) {
    space
      ..projects = [
        if (project) Project.fromJson({'id': 'p1', 'name': 'web-app', 'path': '/srv/web-app'}),
      ]
      ..agents = [
        {'id': 'claude', 'name': 'Claude Code', 'available': true, if (relay) ...profiles},
        {'id': 'codex', 'name': 'Codex', 'available': true},
        if (agy) {'id': 'agy', 'name': 'Antigravity', 'available': true},
        {'id': 'shell', 'name': '终端', 'available': true},
      ]
      // 那台有歷史對話的功能：首頁有「历史对话」。
      ..capabilities = {'history': true};
  }

  final ServerSpace space;

  @override
  List<ServerSpace> get spaces => [space];

  @override
  List<Project> get projects => space.projects;
}

/// 語言轉換的引擎（真的字典，測試開始前建好）：首頁的插件用它，不讀 App 的資源檔。
late ZhTwLoader loader;

/// 首頁上的插件：語言轉換（用上面建好的引擎）。
List<ComposerPlugin> get langPlugins => [(context) => LangConvertAddon(context, loader: loader)];

Widget draft(
  FakeWorkspace workspace,
  TextEditingController text, {
  DraftConfig? config,
  String? agent,
  List<String>? missing,
  List<Session>? created,
  Prefs? prefs,
  List<ComposerPlugin>? plugins,
}) => NewDraft(
  workspace: workspace,
  text: text,
  config: config,
  agent: agent,
  projectId: null,
  waiting: 0,
  onMenu: () {},
  onCreated: (session) => created?.add(session),
  onMissing: (feature) => missing?.add(feature),
  // 截圖不跟著跑測試的時段變；預填的 worktree 名稱固定。
  hello: '夜深了',
  suggestName: () => 'wt-1112-1e96',
  prefs: prefs,
  plugins: plugins ?? langPlugins,
);

/// 記下自己怎麼被建、有沒有收掉的插件：送出前照 [answer] 處理，送出鍵左邊一顆「探针」。
class ProbeAddon extends ComposerAddon {
  ProbeAddon(this.host, this.log, {this.answer});

  final ComposerContext host;
  final List<ProbeAddon> log;

  /// 送出前傳回的；null 是不送。
  final String? Function(String text)? answer;
  var disposed = false;
  final seen = <String>[];

  @override
  Widget? action(BuildContext context) =>
      Semantics(button: true, label: '探针', child: const SizedBox(width: 20, height: 20));

  @override
  Future<String?> prepareSend(String text) async {
    seen.add(text);
    return answer == null ? text : answer!(text);
  }

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }
}

/// 打開一顆膠囊的選單、選一項。
Future<void> pick(WidgetTester tester, String chip, String option) async {
  await tester.tap(find.bySemanticsLabel(chip));
  await tester.pumpAndSettle();
  await tester.tap(find.bySemanticsLabel(option));
  await tester.pumpAndSettle();
}

/// 寫第一句話。
Future<void> type(WidgetTester tester, String text) async {
  await tester.enterText(find.byType(EditableText).first, text);
  await tester.pump();
}

/// 點畫面上方的空白（收起選單，滑桿照挑的換）。
Future<void> away(WidgetTester tester) async {
  await tester.tapAt(const Offset(200, 120));
  await tester.pumpAndSettle();
}

/// 滑桿（思考強度的選單）。
final track = find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.slider == true);

void main() {
  setUpAll(() async {
    loader = ZhTwLoader(read: () => File('assets/zhtw/zhtw.json').readAsString());
    await loader.load();
  });

  // 輸入卡上的像素寵物照固定的亂數走：截圖每次一樣。
  setUp(() {
    Pet.debugRandom = () => math.Random(1);
    clearDraftCaches();
  });
  tearDown(() => Pet.debugRandom = null);

  test('照時段打招呼', () {
    expect(greeting(6), '早上好');
    expect(greeting(12), '中午好');
    expect(greeting(15), '下午好');
    expect(greeting(20), '晚上好');
    expect(greeting(2), '夜深了');
  });

  testWidgets('項目選單的搜尋欄逐字輸入時，輸入欄在讀屏樹裡的位置不變', (tester) async {
    final handle = tester.ensureSemantics();
    try {
      await phone(tester);
      // 兩個以上的項目才有搜尋欄。
      final workspace = FakeWorkspace(api: DraftApi());
      workspace.space.projects = [
        ...workspace.space.projects,
        Project.fromJson({'id': 'p2', 'name': 'api-server', 'path': '/srv/api-server'}),
      ];
      await tester.pumpWidget(wrap(draft(workspace, TextEditingController()), Brightness.light));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('项目目录：web-app'));
      await tester.pumpAndSettle();
      final search = find.descendant(
        of: find.byWidgetPredicate((widget) => widget is CupertinoTextField && widget.placeholder == '搜索项目…'),
        matching: find.byType(EditableText),
      );
      expect(search, findsOneWidget);
      await expectFieldStaysPut(tester, search, ['a', 'api', '']);
    } finally {
      handle.dispose();
    }
  });

  for (final brightness in lightOnly) {
    testWidgets('新會話的首頁（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(draft(FakeWorkspace(api: DraftApi()), TextEditingController()), brightness));
      await tester.pumpAndSettle();
      // 底行留高頻項：項目、CLI、審批模式與模型、思考強度；「＋ 方案」收在「更多选项」內。
      expect(find.bySemanticsLabel('项目目录：web-app'), findsOneWidget);
      expect(find.bySemanticsLabel('CLI：Claude Code'), findsOneWidget);
      expect(find.bySemanticsLabel('审批模式：默认'), findsOneWidget);
      expect(find.bySemanticsLabel('模型：默认模型'), findsOneWidget);
      expect(find.bySemanticsLabel('思考强度：默认'), findsOneWidget);
      await expectLater(find.byType(NewDraft), matchesGoldenFile('goldens/new_draft_${brightness.name}.png'));
    });

    testWidgets('同時做兩個方案（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(draft(FakeWorkspace(api: DraftApi()), TextEditingController()), brightness));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('更多选项'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('添加方案'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('更多选项'));
      await tester.pumpAndSettle();
      await expectLater(find.byType(NewDraft), matchesGoldenFile('goldens/new_draft_plans_${brightness.name}.png'));
    });
  }

  // 手機頂欄的選單鈕（網頁端 App.tsx 的 NewDraft menu：WaitingBadge 加 updateDot）：沒有在等你、本機有新版可以更新時右上角
  // 一個品牌色的小點；有在等你的會話時改畫數字。網頁端量的（measure.mjs 的 `home` 加 `NEW=1 UPDATE=available`）：
  // 按鈕 [2, 5.7] 31.6 見方、圖示 19；小點在 (19.6, 11.7)、8 見方；「新会话」從 x=37.6 起。
  NewDraft header(FakeWorkspace workspace, {required int waiting, String? update}) => NewDraft(
    workspace: workspace,
    text: TextEditingController(),
    agent: null,
    projectId: null,
    waiting: waiting,
    onMenu: () {},
    onCreated: (_) {},
    onMissing: (_) {},
    hello: '夜深了',
    suggestName: () => 'wt-1112-1e96',
    plugins: langPlugins,
    updates: update == null
        ? null
        : UpdateFeed(FakeApi()..answer = (method, path) => path == '/system/update/summary' ? summaryOf(update) : null),
  );

  testWidgets('手機的選單鈕：有新版可以更新時一個小點；有在等你的會話時改畫數字', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      wrap(header(FakeWorkspace(api: DraftApi()), waiting: 0, update: 'available'), Brightness.light),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.bySemanticsLabel('查看会话（可以更新执行内核）'), findsOneWidget);
    final dot = tester.getRect(find.byType(UpdateDot));
    expect(dot.left, closeTo(19.6, 0.01));
    expect(dot.top, closeTo(11.7, 0.01));
    expect(tester.getRect(find.text('新会话').first).left, closeTo(37.6, 0.01));

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      wrap(header(FakeWorkspace(api: DraftApi()), waiting: 2, update: 'available'), Brightness.light),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.bySemanticsLabel('查看会话（2 个在等你）'), findsOneWidget);
    expect(find.byType(CountBadge), findsOneWidget);
    expect(find.byType(UpdateDot), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  for (final brightness in lightOnly) {
    testWidgets('截圖：選單鈕上「可以更新」的小點（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(
        wrap(header(FakeWorkspace(api: DraftApi()), waiting: 0, update: 'available'), brightness),
      );
      await tester.pumpAndSettle();
      await expectLater(find.byType(NewDraft), matchesGoldenFile('goldens/new_draft_update_${brightness.name}.png'));
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('截圖：三個方案、選中統籌；更多选项；兩個方案的更多选项；接着之前的对话；配置', (tester) async {
    await phone(tester);
    Future<void> shot(String name) =>
        expectLater(find.byType(NewDraft), matchesGoldenFile('goldens/new_draft_$name.png'));

    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: DraftApi()), TextEditingController()), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('添加方案'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('添加方案').first);
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(RegExp('^统筹：')));
    await tester.pumpAndSettle();
    await shot('lead');

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: DraftApi()), TextEditingController()), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    await shot('more');

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: DraftApi()), TextEditingController()), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('添加方案'));
    await tester.pumpAndSettle();
    await shot('more_plans');

    clearDraftCaches();
    final now = clock.now().millisecondsSinceEpoch;
    const hour = 3600 * 1000;
    final api = DraftApi()
      ..history = [
        {
          'agent': 'claude',
          'agentSessionId': 'recent-1',
          'cwd': '/srv/web-app',
          'title': '登录页加上“记住我”',
          'updatedAt': now - 3 * hour,
          'projectId': 'p1',
        },
        {
          'agent': 'claude',
          'agentSessionId': 'recent-2',
          'cwd': '/srv/web-app',
          'prompt': '把 token 的生成改成 crypto.randomUUID',
          'updatedAt': now - 26 * hour,
        },
        {'agent': 'claude', 'agentSessionId': 'recent-3', 'cwd': '/srv/web-app', 'updatedAt': now - 120 * hour},
      ];
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: api), TextEditingController()), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.text('3小时'), findsOneWidget);
    await shot('recent');

    clearDraftCaches();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      wrap(draft(FakeWorkspace(api: DraftApi(), relay: true), TextEditingController()), Brightness.light),
    );
    await tester.pumpAndSettle();
    await shot('profile');
  });

  testWidgets('寫了第一句話才能開始；預設選項目目錄與 Claude Code，審批模式與思考強度直接在底行', (tester) async {
    await phone(tester);
    final text = TextEditingController();
    await tester.pumpWidget(wrap(draft(FakeWorkspace(), text), Brightness.light));
    expect(find.bySemanticsLabel('项目目录：web-app'), findsOneWidget);
    expect(find.bySemanticsLabel('CLI：Claude Code'), findsOneWidget);
    expect(find.bySemanticsLabel('审批模式：默认'), findsOneWidget);
    expect(find.bySemanticsLabel('模型：默认模型'), findsOneWidget);
    expect(find.bySemanticsLabel('思考强度：默认'), findsOneWidget);
    expect(enabled(tester, '开始会话'), isFalse);
    await type(tester, '修好登录页');
    expect(enabled(tester, '发送并开始会话'), isTrue);
  });

  testWidgets('首句斜线建议使用所选项目的技能；选中只填入草稿', (tester) async {
    await phone(tester);
    final text = TextEditingController();
    addTearDown(text.dispose);
    final api = DraftApi();
    await tester.pumpWidget(
      wrap(
        draft(
          FakeWorkspace(api: api),
          text,
          agent: 'codex',
          plugins: const [],
        ),
        Brightness.light,
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    await type(tester, '/bui');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.bySemanticsLabel(r'$build 项目技能'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(text.text, r'$build ');
    expect(api.launches, isEmpty);
    expect(api.requests, contains(('GET', '/projects/p1/commands?agent=codex', null)));
  });

  testWidgets('終端不用寫第一句話，直接打開；沒有審批模式、模型，也不能做幾個方案', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      wrap(draft(FakeWorkspace(api: DraftApi()), TextEditingController(), agent: 'shell'), Brightness.light),
    );
    await tester.pumpAndSettle();
    expect(find.text('终端不用写第一句话，在项目目录里直接打开。'), findsOneWidget);
    expect(find.byType(EditableText), findsNothing);
    expect(enabled(tester, '打开终端'), isTrue);
    expect(find.bySemanticsLabel('审批模式：默认'), findsNothing);
    expect(find.bySemanticsLabel('模型：默认模型'), findsNothing);
    expect(find.bySemanticsLabel('添加方案'), findsNothing);
  });

  testWidgets('沒有項目目錄：寫出來，開始按不下', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(draft(FakeWorkspace(project: false), TextEditingController()), Brightness.light));
    expect(find.text('还没有项目目录。'), findsOneWidget);
    expect(find.bySemanticsLabel('项目目录：选择项目目录'), findsOneWidget);
    await tester.pumpAndSettle();
  });

  testWidgets('「历史对话」還沒接上時先提示', (tester) async {
    await phone(tester);
    final missing = <String>[];
    await tester.pumpWidget(wrap(draft(FakeWorkspace(), TextEditingController(), missing: missing), Brightness.light));
    await tester.tap(find.bySemanticsLabel('历史对话'));
    expect(missing, ['历史对话']);
  });

  testWidgets('第一句話排不進新會話的佇列：存成新會話的草稿，首頁的輸入框清空；沒有偏好可存時留在首頁', (tester) async {
    await phone(tester);
    final api = DraftApi()..failQueue = true;
    final created = <Session>[];
    final text = TextEditingController();
    final prefs = Prefs.memory();
    await tester.pumpWidget(
      wrap(
        draft(
          FakeWorkspace(api: api),
          text,
          created: created,
          prefs: prefs,
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await type(tester, '修好登录页');
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pumpAndSettle();
    expect([for (final session in created) session.id], ['new-1']);
    expect(prefs.drafts.text('new-1'), '修好登录页');
    expect(text.text, isEmpty);
    // 沒有偏好（測試）：留在首頁的輸入框裡，不會丟。
    final kept = TextEditingController();
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: api), kept, created: created), Brightness.light));
    await tester.pumpAndSettle();
    await type(tester, '再试一次');
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    // 首頁有字時寵物一直在唱歌，等不完：照時間推。
    await tester.pump(const Duration(seconds: 1));
    expect(created, hasLength(2));
    expect(kept.text, '再试一次');
  });

  testWidgets('開始時的審批模式、模型、快速模式與思考強度：不點更多选项即可直接選，送出時帶上啟動參數', (tester) async {
    await phone(tester);
    final api = DraftApi();
    final created = <Session>[];
    final text = TextEditingController();
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: api), text, created: created), Brightness.light));
    await tester.pumpAndSettle();
    await pick(tester, '审批模式：默认', 'Plan mode');
    expect(find.bySemanticsLabel('审批模式：Plan mode'), findsOneWidget);
    // 模型照 Claude Code 自己的清單：名稱後面是它的說明，最後是「Opus 规划 + Sonnet 执行」。
    await pick(tester, '模型：默认模型', 'Opus');
    expect(find.bySemanticsLabel('模型：Opus'), findsOneWidget);
    // 快速模式：只有 Opus 能開；開了模型後面有快轉。
    await tester.tap(find.bySemanticsLabel('模型：Opus'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('快速模式'));
    await tester.pumpAndSettle();
    await away(tester);
    // 思考強度是滑桿：點中間那一格（High），點了外面照挑的換。
    await tester.tap(find.bySemanticsLabel('思考强度：默认'));
    await tester.pumpAndSettle();
    await tester.tapAt(tester.getRect(track).center);
    await tester.pumpAndSettle();
    await away(tester);
    expect(find.bySemanticsLabel('思考强度：High'), findsOneWidget);
    // 「更多选项」收起時不再重複列出已選的審批模式與思考強度。
    final more = find.bySemanticsLabel('更多选项');
    expect(find.descendant(of: more, matching: find.textContaining('Plan')), findsNothing);
    expect(find.descendant(of: more, matching: find.textContaining('思考')), findsNothing);
    await type(tester, '修好登录页');
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pumpAndSettle();
    expect(api.launches.single['args'], [
      '--permission-mode',
      'plan',
      '--model',
      'opus',
      '--effort',
      'high',
      '--fast-mode',
      'on',
    ]);
    expect(api.launches.single.containsKey('worktree'), isFalse);
    expect(api.launches.single.containsKey('compare'), isFalse);
    expect(api.requests.where((request) => request.$2 == '/sessions/new-1/queue').single.$3, {'text': '修好登录页'});
    expect([for (final session in created) session.id], ['new-1']);
    expect(text.text, isEmpty);
  });

  testWidgets('換了 CLI：開始的設定回到預設；Codex 的權限照它 /permissions 的名稱，Full access 先確認', (tester) async {
    await phone(tester);
    final api = DraftApi();
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: api), TextEditingController()), Brightness.light));
    await tester.pumpAndSettle();
    await pick(tester, '模型：默认模型', 'Opus');
    await pick(tester, 'CLI：Claude Code', 'Codex');
    expect(find.bySemanticsLabel('模型：默认模型'), findsOneWidget);
    // Codex 的「默认模型」寫照 config.toml 的哪一個。
    await tester.tap(find.bySemanticsLabel('模型：默认模型'));
    await tester.pumpAndSettle();
    expect(find.text('照 Codex 的设置：GPT-6.1 Sol'), findsOneWidget);
    await away(tester);
    await pick(tester, '审批模式：默认', 'Full access');
    // 危險的選項先在選單裡確認。
    expect(find.text('切换到Full access？'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('取消'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Approve for me'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('审批模式：Approve for me'), findsOneWidget);
    await type(tester, '跑一下测试');
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pumpAndSettle();
    expect(api.launches.single['agent'], 'codex');
    expect(api.launches.single['args'], ['--approve-for-me']);
  });

  testWidgets('配置：兩組以上才有；「默认」照那一組；選了送出時帶上', (tester) async {
    await phone(tester);
    final api = DraftApi();
    await tester.pumpWidget(
      wrap(draft(FakeWorkspace(api: api, relay: true), TextEditingController()), Brightness.light),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    // 預設的那一組設了 Opus：模型膠囊寫 Opus，「默认模型」寫照配置。
    expect(find.bySemanticsLabel('配置：中转站'), findsOneWidget);
    expect(find.bySemanticsLabel('模型：Opus'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('配置：中转站'));
    await tester.pumpAndSettle();
    expect(find.text('中转站（默认）'), findsOneWidget);
    expect(find.text('ANTHROPIC_BASE_URL、ANTHROPIC_AUTH_TOKEN · Opus'), findsOneWidget);
    await away(tester);
    await type(tester, '修好登录页');
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pumpAndSettle();
    expect(api.launches.single['profile'], 'relay');
    expect(api.launches.single['args'], isEmpty);
  });

  testWidgets('換一組配置：「默认」照那一組寫', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      wrap(draft(FakeWorkspace(api: DraftApi(), relay: true), TextEditingController()), Brightness.light),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    await pick(tester, '配置：中转站', '默认');
    expect(find.bySemanticsLabel('配置：默认'), findsOneWidget);
    expect(find.bySemanticsLabel('模型：默认模型'), findsOneWidget);
  });

  testWidgets('同時做幾個方案：每個方案各開一個 worktree，統籌最後開，等各方案做完才送出那段說明', (tester) async {
    await phone(tester);
    final api = DraftApi();
    final created = <Session>[];
    await tester.pumpWidget(
      wrap(draft(FakeWorkspace(api: api), TextEditingController(), created: created), Brightness.light),
    );
    await tester.pumpAndSettle();
    await pick(tester, '模型：默认模型', 'Opus');
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('添加方案'));
    await tester.pumpAndSettle();
    // 新增的方案沿用方案 A 的設定並設為選中；下方那一排設定它。
    expect(find.text('方案 B'), findsOneWidget);
    expect(find.bySemanticsLabel('方案 B：Claude Code · Opus'), findsOneWidget);
    expect(find.text('给 2 个方案的第一句话…'), findsOneWidget);
    // 方案 B 換成 Codex：開始的設定照 Codex 的預設，下方那一排換成它的。
    await pick(tester, 'CLI：Claude Code', 'Codex');
    expect(find.bySemanticsLabel('方案 B：Codex'), findsOneWidget);
    expect(find.bySemanticsLabel('方案 A：Claude Code · Opus'), findsOneWidget);
    await pick(tester, '审批模式：默认', 'Read only');
    await type(tester, '登录失败时自动重试');
    await tester.tap(find.bySemanticsLabel('发送并开始 2 个方案'));
    await tester.pumpAndSettle();
    final [a, b, lead] = api.launches;
    final group = (a['compare'] as Map)['id'] as String;
    expect(group, matches(RegExp(r'^[A-Za-z0-9-]{1,64}$')));
    expect(a['agent'], 'claude');
    expect(a['args'], ['--model', 'opus']);
    expect(a['worktree'], {'name': 'wt-1112-1e96-a'});
    expect(a['compare'], {'id': group, 'plan': 'A', 'plans': 2});
    expect(b['agent'], 'codex');
    expect(b['args'], ['--sandbox', 'read-only', '--ask-for-approval', 'on-request']);
    expect(b['worktree'], {'name': 'wt-1112-1e96-b'});
    expect(b['compare'], {'id': group, 'plan': 'B', 'plans': 2});
    // 統籌：自己的 worktree（你填的名稱），帶著等各方案做完才送出的那段說明；名稱改成「统筹：任務」。
    expect(lead['agent'], 'claude');
    expect(lead['args'], ['--model', 'opus']);
    expect(lead['worktree'], {'name': 'wt-1112-1e96'});
    final compare = lead['compare'] as Map;
    expect((compare['id'], compare['plan'], compare['plans'], compare['lead']), (group, '', 2, true));
    final brief = compare['brief'] as String;
    expect(brief, contains('任务：\n登录失败时自动重试'));
    expect(
      brief,
      contains('- 方案 A（Claude Code · Opus）：目录 /srv/web-app/.tap-code/worktrees/wt-1112-1e96-a，分支 tap/wt-1112-1e96-a'),
    );
    // 交給統籌的說明只寫 CLI、模型、強度與速度（審批模式不寫）。
    expect(brief, contains('- 方案 B（Codex）：目录 /srv/web-app/.tap-code/worktrees/wt-1112-1e96-b，分支 tap/wt-1112-1e96-b'));
    expect(brief, contains('分支 tap/wt-1112-1e96，从 main 开出来'));
    expect(brief, contains('`git diff abc1234`'));
    final patch = api.requests.where((request) => request.$1 == 'PATCH').single;
    expect(patch.$2, '/sessions/new-3');
    expect(patch.$3, {'name': '统筹：登录失败时自动重试'});
    // 同一句話排進兩個方案的佇列（統籌不排，等後端送那段說明）。
    expect(
      [
        for (final request in api.requests)
          if (request.$2.endsWith('/queue')) request.$2,
      ],
      ['/sessions/new-1/queue', '/sessions/new-2/queue'],
    );
    expect([for (final session in created) session.id], ['new-1']);
  });

  testWidgets('移除方案與統籌：沒有統籌時不開統籌的會話；剩一個方案時回到一般的新會話', (tester) async {
    await phone(tester);
    final api = DraftApi();
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: api), TextEditingController()), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('添加方案'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('移除统筹'));
    await tester.pumpAndSettle();
    // 下方那一排回到方案 A；可以再加上統籌。
    expect(find.text('方案 B'), findsOneWidget);
    expect(find.bySemanticsLabel('统筹'), findsOneWidget);
    await type(tester, '修好登录页');
    await tester.tap(find.bySemanticsLabel('发送并开始 2 个方案'));
    await tester.pumpAndSettle();
    expect([for (final launch in api.launches) (launch['compare'] as Map)['plan']], ['A', 'B']);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: api), TextEditingController()), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('添加方案'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('移除方案 B'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(RegExp('^方案 A：')), findsNothing);
    expect(find.text('第一句话…'), findsOneWidget);
    expect(find.bySemanticsLabel('添加方案'), findsOneWidget);
  });

  testWidgets('有的方案沒開成：已經開始的照樣打開，上方寫出哪一個沒開成', (tester) async {
    await phone(tester);
    final api = DraftApi()..failPlan = 'B';
    final created = <Session>[];
    // 提示畫在最上層的 Overlay（Navigator 的）：主題要包在它外面。
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, child) => TapThemeScope(brightness: Brightness.light, child: child!),
        home: draft(FakeWorkspace(api: api), TextEditingController(), created: created),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('添加方案'));
    await tester.pumpAndSettle();
    await type(tester, '修好登录页');
    await tester.tap(find.bySemanticsLabel('发送并开始 2 个方案'));
    await tester.pumpAndSettle();
    expect(find.text('方案 B 没能开始：worktree 已存在'), findsOneWidget);
    // 只有一個方案開成：不開統籌。
    expect(api.launches.length, 2);
    expect([for (final session in created) session.id], ['new-1']);
    await tester.pump(const Duration(seconds: 7));
  });

  testWidgets('更多选项：继续最近的对话（可以不写第一句话）、启动参数、在新的 worktree 里；收起時旁邊寫出選了什麼', (tester) async {
    await phone(tester);
    final api = DraftApi();
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: api), TextEditingController()), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    expect(find.text('由 Claude Code 恢复这个项目最近一次对话，第一句话可以不写'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('继续最近的对话'));
    await tester.pump();
    // 接著最近的對話時可以不寫第一句話。
    expect(enabled(tester, '开始会话'), isTrue);
    final args = find.descendant(
      of: find.bySemanticsLabel('启动参数（原生 CLI 参数，一行一个）'),
      matching: find.byType(EditableText),
    );
    await tester.enterText(args, '--add-dir /data\n\n --verbose ');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    expect(find.text('继续最近的对话 · 2 个启动参数'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('开始会话'));
    await tester.pumpAndSettle();
    expect(api.launches.single['args'], ['--continue', '--add-dir /data', '--verbose']);
    // 沒寫第一句話：不排進佇列。
    expect(api.requests.where((request) => request.$2.endsWith('/queue')), isEmpty);

    // 在新的 worktree 里：新的 worktree 裡沒有對話可以接著，「继续最近的对话」停用。
    await tester.pumpWidget(const SizedBox());
    final api2 = DraftApi();
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: api2), TextEditingController()), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('继续最近的对话'));
    await tester.tap(find.bySemanticsLabel('在新的 worktree 里'));
    await tester.pumpAndSettle();
    expect(find.text('新的 worktree 里还没有对话可以接着'), findsOneWidget);
    // 「更多选项」展開很多：標題區縮成 0，整頁捲動。
    await tester.ensureVisible(find.bySemanticsLabel('基于分支 main'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('基于分支 main'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.bySemanticsLabel('dev'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('dev'));
    await tester.pumpAndSettle();
    await type(tester, '修好登录页');
    // 寫了字，輸入卡上的寵物在唱歌（一直在動）：不等它停。
    await tester.ensureVisible(find.bySemanticsLabel('发送并开始会话'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pumpAndSettle();
    expect(api2.launches.single['args'], isEmpty);
    expect(api2.launches.single['worktree'], {'name': 'wt-1112-1e96', 'base': 'dev'});
  });

  // 網頁端「更多选项」「历史对话」（`.draft-actions .text-button`）按住時是滑過的樣子，觸控也有：品牌色薄染的底
  // （`.text-button:active`，淺色 oklch(0.54 0.2 280 / 0.09)）、字與圖示從說明灰換成 --fg（`.draft-actions .text-button:active`，
  // 淺色 oklch(0.145 0.014 285.82)）；收起時旁邊寫的「选了什么」照舊是品牌色。以前按著完全沒有回饋。
  for (final touch in [true, false]) {
    testWidgets('「更多选项」「历史对话」按著時品牌色薄染、字與圖示換成 --fg（${touch ? '手機' : '電腦'}）', (tester) async {
      const c = TapColors.light;
      tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans),
          builder: (context, child) => UiScale(
            touch: touch,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: draft(FakeWorkspace(api: DraftApi()), TextEditingController(), prefs: Prefs.memory()),
        ),
      );
      await tester.pumpAndSettle();
      // 選一項再收起：旁邊寫出「继续最近的对话」。
      await tester.tap(find.bySemanticsLabel('更多选项'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('继续最近的对话'));
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('更多选项'));
      await tester.pumpAndSettle();
      Finder button(String label) =>
          find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.label == label);
      List<Color> icons(Finder of) => [
        for (final icon in tester.widgetList<TapIconView>(find.descendant(of: of, matching: find.byType(TapIconView))))
          icon.color,
      ];
      final more = button('更多选项');
      expect(textOf(tester, more, '继续最近的对话'), c.brand);
      expect(fillOf(tester, more), isNull);
      expect(textOf(tester, more, '更多选项'), c.mutedFg);
      expect(icons(more), [c.mutedFg, c.mutedFg]);
      var gesture = await pressOn(tester, more, touch: touch);
      expect(fillOf(tester, more), c.brandSoft);
      expect(textOf(tester, more, '更多选项'), c.fg);
      expect(icons(more), [c.fg, c.fg]);
      expect(textOf(tester, more, '继续最近的对话'), c.brand);
      // 手指滑走（取消）：不展開，底色與字色退回。
      await gesture.cancel();
      if (!touch) await gesture.removePointer();
      await tester.pump();
      expect(fillOf(tester, more), isNull);
      expect(textOf(tester, more, '更多选项'), c.mutedFg);
      expect(find.text('由 Claude Code 恢复这个项目最近一次对话，第一句话可以不写'), findsNothing);
      final history = button('历史对话');
      gesture = await pressOn(tester, history, touch: touch);
      expect(fillOf(tester, history), c.brandSoft);
      expect(textOf(tester, history, '历史对话'), c.fg);
      expect(icons(history), [c.fg]);
      await gesture.cancel();
      if (!touch) await gesture.removePointer();
      await tester.pump();
      expect(fillOf(tester, history), isNull);
      expect(textOf(tester, history, '历史对话'), c.mutedFg);
      // 圓角是文字按鈕的 7 個 CSS 像素。
      final frame = tester
          .widgetList<Container>(find.descendant(of: more, matching: find.byType(Container)))
          .firstWhere((box) => box.decoration is BoxDecoration);
      expect(
        ((frame.decoration! as BoxDecoration).borderRadius! as BorderRadius).topLeft.x,
        moreOrLessEquals(7 * (touch ? 1 : desktopPx)),
      );
    });
  }

  testWidgets('worktree 的名稱不合規則：寫出原因，開始按不下', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: DraftApi()), TextEditingController()), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('在新的 worktree 里'));
    await tester.pumpAndSettle();
    final name = find.descendant(of: find.bySemanticsLabel('名称'), matching: find.byType(EditableText));
    await tester.enterText(name, '-bad');
    await tester.pump();
    await type(tester, '修好登录页');
    // 「更多选项」裡寫出原因（名稱欄失焦後，欄位底下也寫一次，跟網頁端一樣）。
    expect(find.text('名称只能用英文字母、数字和 . _ -，以字母或数字开头'), findsWidgets);
    expect(enabled(tester, '发送并开始会话'), isFalse);
  });

  testWidgets('倉庫還沒有提交：「＋ 方案」按不下；不是倉庫時沒有', (tester) async {
    await phone(tester);
    final api = DraftApi()..commits = false;
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: api), TextEditingController()), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    expect(enabled(tester, '添加方案'), isFalse);

    clearDraftCaches();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      wrap(draft(FakeWorkspace(api: DraftApi()..repo = false), TextEditingController()), Brightness.light),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('添加方案'), findsNothing);
  });

  testWidgets('接着之前的对话：列出這個項目還沒開著的，點了用 CLI 自己的恢復參數接著做', (tester) async {
    await phone(tester);
    final now = clock.now().millisecondsSinceEpoch;
    final api = DraftApi()
      ..history = [
        {'agent': 'claude', 'agentSessionId': 'open', 'cwd': '/srv/web-app', 'prompt': '开着的', 'updatedAt': now},
        {
          'agent': 'claude',
          'agentSessionId': 'c-1',
          'cwd': '/srv/web-app',
          'title': '登录页加上“记住我”',
          'updatedAt': now - 3 * 3600 * 1000,
          'projectId': 'p1',
          'tapSessionId': 'old-1',
        },
        {'agent': 'claude', 'agentSessionId': 'c-2', 'cwd': '/srv/other', 'prompt': '别的项目', 'updatedAt': now},
      ];
    final workspace = FakeWorkspace(api: api);
    workspace.space.sessions = [
      Session.fromJson({
        'id': 's-open',
        'projectId': 'p1',
        'title': '开着的',
        'agent': 'claude',
        'createdAt': 1,
        'status': 'running',
        'agentSessionId': 'open',
      }),
    ];
    final created = <Session>[];
    await tester.pumpWidget(wrap(draft(workspace, TextEditingController(), created: created), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.text('接着之前的对话'), findsOneWidget);
    expect(find.text('开着的'), findsNothing);
    expect(find.text('别的项目'), findsNothing);
    await tester.tap(find.bySemanticsLabel('登录页加上“记住我”'));
    await tester.pumpAndSettle();
    expect(api.launches.single, {
      'projectId': 'p1',
      'agent': 'claude',
      'args': ['--resume', 'c-1'],
      'replaces': 'old-1',
    });
    expect([for (final session in created) session.id], ['new-1']);
  });

  testWidgets('電腦：會話欄開著時不列「接着之前的对话」（會話欄裡本來就有）；收起時列在「更多选项」下面', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final api = DraftApi()
      ..history = [
        {
          'agent': 'claude',
          'agentSessionId': 'c-1',
          'cwd': '/srv/web-app',
          'title': '登录页加上“记住我”',
          'updatedAt': clock.now().millisecondsSinceEpoch,
        },
      ];
    final prefs = Prefs.memory();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: draft(FakeWorkspace(api: api), TextEditingController(), prefs: prefs),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('接着之前的对话'), findsNothing);
    // 滑鼠操作：方案的按鈕收在「更多选项」中，照滑鼠的高（28），不是觸控的 36。
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.bySemanticsLabel('添加方案')).height, moreOrLessEquals(28 * 13 / 14));
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    prefs.sidebar = false;
    await tester.pumpAndSettle();
    expect(find.text('接着之前的对话'), findsOneWidget);
    expect(tester.getRect(find.text('接着之前的对话')).top, greaterThan(tester.getRect(find.bySemanticsLabel('更多选项')).bottom));
  });

  testWidgets('電腦：招呼與輸入卡在畫面中間、最寬 720；選項與送出同一排；一打開輸入框就有焦點', (tester) async {
    tester.view.physicalSize = const Size(1008, 860);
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
        home: draft(FakeWorkspace(api: DraftApi()), TextEditingController(), prefs: Prefs.memory()),
      ),
    );
    await tester.pumpAndSettle();
    // 網頁端在 1280×860（會話區 1008 寬）量的：輸入卡 416–1136（這裡少了左邊的會話欄，是 144–864）、400–516。
    final field = tester.getRect(find.bySemanticsLabel('第一句话'));
    expect(field.left, moreOrLessEquals(145, epsilon: 1.5));
    expect(field.right, moreOrLessEquals(863, epsilon: 1.5));
    final project = tester.getRect(find.bySemanticsLabel(RegExp('^项目目录')));
    final start = tester.getRect(find.bySemanticsLabel('开始会话'));
    expect((start.center.dy - project.center.dy).abs(), lessThan(3));
    // 招呼在輸入卡上面。
    final hello = tester.getRect(find.textContaining('想做点什么？'));
    expect(hello.bottom, lessThan(field.top));
    // CLI 膠囊上的圖示是 14 個 CSS 像素（`<AgentIcon size={14} />`），跟项目目录膠囊的資料夾圖示一樣大（以前沒乘 desktopPx，15.1）。
    final cliIcon = tester.getRect(
      find.descendant(of: find.bySemanticsLabel(RegExp('^CLI：')), matching: find.byType(AgentIcon)),
    );
    expect(cliIcon.width, moreOrLessEquals(14, epsilon: 0.01));
    expect(
      tester
          .getRect(
            find.descendant(of: find.bySemanticsLabel(RegExp('^项目目录')), matching: find.byType(TapIconView)).first,
          )
          .width,
      moreOrLessEquals(14, epsilon: 0.01),
    );
    // 滑鼠操作：一打開輸入框就有焦點。
    final editable = tester.widget<EditableText>(
      find.descendant(of: find.bySemanticsLabel('第一句话'), matching: find.byType(EditableText)),
    );
    expect(editable.focusNode.hasFocus, isTrue);
  });

  // 電腦版的方案按鈕、「更多选项」那一排與最近的對話：網頁端寫死的 CSS 像素（內距、間隔、圖示、框線）在
  // 電腦上乘 desktopPx，跟著字級的（28u 的高、字級）照觸控的數寫。預期值是網頁端 1280×860 量的（measure.mjs 的 draft 情境：
  // TAG=one、PLANS=2 TAG=plans、PLANS=3 NOLEAD=1 TAG=nolead、RECENT=1 RAIL=1 TAG=recent）：
  //   button.draft-plan-start-button [744,477 60×28] p=0px 8px gap=4px，＋ 14
  //   div.draft-plan-tabs p=8px 8px 6px gap=6px；span.draft-plan-tab [425,386.5 129×30]（框 1），裡面的 button
  //   [426,387.5 127×28] p=0px 10px gap=5px、AgentIcon 13；方案 B 的 button [561 128×28]、button.draft-plan-remove
  //   [683,387.5 24×28] p=0px 8px 0px 4px、× [687,395.5 12×12]；button.draft-plan-add [714,387.5 31×28]（虛線框 1）、
  //   ＋ [723,395 13×13]；button.draft-plan-add.is-lead「统筹」[867,387.5 61×28]、＋ 876
  //   button.text-button.draft-more-toggle [310,452 107×32] p=0px 8px gap=6px、圖示 14
  //   section.draft-recent [304,512]（「更多选项」下面 28）：h3 18 高 p=0px 10px、下面 4；一列 [304,534 720×34] p=0px 10px
  //   gap=10px、圖示 [314,543.5 15×15]、time 的右緣離列的右緣 10
  group('電腦版的方案按鈕、「更多选项」與最近的對話照 CSS 像素', () {
    Future<void> show(WidgetTester tester, DraftApi api, {Prefs? prefs}) async {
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
          home: draft(FakeWorkspace(api: api), TextEditingController(), prefs: prefs ?? Prefs.memory()),
        ),
      );
      await tester.pumpAndSettle();
    }

    Rect rect(WidgetTester tester, Finder finder) => tester.getRect(finder);
    Finder inside(Object label, Finder matching) => find.descendant(
      of: label is RegExp ? find.bySemanticsLabel(label) : find.bySemanticsLabel(label as String),
      matching: matching,
    );

    testWidgets('「＋ 方案」28 高、左右 8、＋ 14、隔 4；「更多选项」「历史对话」32 高、左右 8、圖示 14、隔 6', (tester) async {
      await show(tester, DraftApi());
      await tester.tap(find.bySemanticsLabel('更多选项'));
      await tester.pumpAndSettle();
      final start = rect(tester, find.bySemanticsLabel('添加方案'));
      final plus = rect(tester, inside('添加方案', find.byType(TapIconView)));
      final text = rect(tester, inside('添加方案', find.text('方案')));
      expect(start.height, moreOrLessEquals(28, epsilon: 0.01));
      expect(plus.left - start.left, moreOrLessEquals(8, epsilon: 0.01));
      expect(plus.width, moreOrLessEquals(14, epsilon: 0.01));
      expect(text.left - plus.right, moreOrLessEquals(4, epsilon: 0.01));
      expect(start.right - text.right, moreOrLessEquals(8, epsilon: 0.01));
      for (final (label, text) in [('更多选项', '更多选项'), ('历史对话', '历史对话')]) {
        final button = rect(tester, find.bySemanticsLabel(label));
        final icon = rect(tester, inside(label, find.byType(TapIconView)).first);
        expect(button.height, moreOrLessEquals(32, epsilon: 0.01), reason: label);
        expect(icon.left - button.left, moreOrLessEquals(8, epsilon: 0.01), reason: label);
        expect(icon.width, moreOrLessEquals(14, epsilon: 0.01), reason: label);
        expect(rect(tester, inside(label, find.text(text))).left - icon.right, moreOrLessEquals(6, epsilon: 0.01));
      }
    });

    testWidgets('方案標籤：一排上 8 下 6、隔 6；標籤 30 高（框 1）、左右 10、隔 5、圖示 13；× 12；「＋」31 寬、「＋ 统筹」', (tester) async {
      await show(tester, DraftApi());
      await tester.tap(find.bySemanticsLabel('更多选项'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('添加方案'));
      await tester.pumpAndSettle();
      final a = rect(tester, find.bySemanticsLabel(RegExp('^方案 A：')));
      final letter = rect(tester, inside(RegExp('^方案 A：'), find.text('A')));
      final icon = rect(tester, inside(RegExp('^方案 A：'), find.byType(AgentIcon)));
      final name = rect(tester, inside(RegExp('^方案 A：'), find.text('Claude Code')));
      expect(a.height, moreOrLessEquals(28, epsilon: 0.01));
      expect(letter.left - a.left, moreOrLessEquals(10, epsilon: 0.01));
      expect(icon.left - letter.right, moreOrLessEquals(5, epsilon: 0.01));
      expect(icon.width, moreOrLessEquals(13, epsilon: 0.01));
      expect(name.left - icon.right, moreOrLessEquals(5, epsilon: 0.01));
      expect(a.right - name.right, moreOrLessEquals(10, epsilon: 0.01));
      // 一排的內距：標籤的框（比按鈕多 1）離上緣 8、下緣 6。
      final row = rect(
        tester,
        find.ancestor(of: find.bySemanticsLabel(RegExp('^方案 A：')), matching: find.byType(SingleChildScrollView)).first,
      );
      expect(a.top - 1 - row.top, moreOrLessEquals(8, epsilon: 0.01));
      expect(row.bottom - (a.bottom + 1), moreOrLessEquals(6, epsilon: 0.01));
      expect(a.left - 1 - row.left, moreOrLessEquals(8, epsilon: 0.01));
      // 方案 B：隔 6（加上兩邊的框各 1）；移除鍵 24 寬、× 12 離左緣 4。
      final b = rect(tester, find.bySemanticsLabel(RegExp('^方案 B：')));
      expect(b.left - a.right, moreOrLessEquals(1 + 6 + 1, epsilon: 0.01));
      final remove = rect(tester, find.bySemanticsLabel('移除方案 B'));
      final x = rect(tester, inside('移除方案 B', find.byType(TapIconView)));
      expect(remove.left, moreOrLessEquals(b.right, epsilon: 0.01));
      expect(remove.width, moreOrLessEquals(24, epsilon: 0.01));
      expect(x.left - remove.left, moreOrLessEquals(4, epsilon: 0.01));
      expect(x.width, moreOrLessEquals(12, epsilon: 0.01));
      // 「＋」：31×28（虛線框 1、左右 8、＋ 13），離方案 B 的框 6。
      final add = rect(tester, find.bySemanticsLabel('添加方案'));
      final plus = rect(tester, inside('添加方案', find.byType(TapIconView)));
      expect(add.left - (remove.right + 1), moreOrLessEquals(6, epsilon: 0.01));
      expect(add.width, moreOrLessEquals(31, epsilon: 0.01));
      expect(add.height, moreOrLessEquals(28, epsilon: 0.01));
      expect(plus.left - add.left, moreOrLessEquals(9, epsilon: 0.01));
      expect(plus.width, moreOrLessEquals(13, epsilon: 0.01));
      // 移除統籌之後是「＋ 统筹」：＋ 離左緣 9、字離 ＋ 4、字離右緣 9。
      await tester.tap(find.bySemanticsLabel('移除统筹'));
      await tester.pumpAndSettle();
      final lead = rect(tester, find.bySemanticsLabel('统筹'));
      final leadPlus = rect(tester, inside('统筹', find.byType(TapIconView)));
      final leadText = rect(tester, inside('统筹', find.text('统筹')));
      expect(lead.height, moreOrLessEquals(28, epsilon: 0.01));
      expect(leadPlus.left - lead.left, moreOrLessEquals(9, epsilon: 0.01));
      expect(leadText.left - leadPlus.right, moreOrLessEquals(4, epsilon: 0.01));
      expect(lead.right - leadText.right, moreOrLessEquals(9, epsilon: 0.01));
    });

    testWidgets('接着之前的对话：在「更多选项」下面 28；標題左右 10、下面 4；一列 34 高、左右 10、圖示 15、隔 10', (tester) async {
      final api = DraftApi()
        ..history = [
          {
            'agent': 'claude',
            'agentSessionId': 'c-1',
            'cwd': '/srv/web-app',
            'title': '登录页加上“记住我”',
            'updatedAt': clock.now().millisecondsSinceEpoch,
          },
        ];
      await show(tester, api, prefs: Prefs.memory()..sidebar = false);
      final more = rect(tester, find.bySemanticsLabel('更多选项'));
      final head = rect(tester, find.text('接着之前的对话'));
      final row = rect(tester, find.bySemanticsLabel('登录页加上“记住我”'));
      // 標題的行高（18）在 Flutter 取整數（放大前 16.7 排成 17）：上下各差 0.2 以內。
      expect(head.top - more.bottom, moreOrLessEquals(28, epsilon: 0.25));
      expect(row.top - head.bottom, moreOrLessEquals(4, epsilon: 0.25));
      expect(head.left - row.left, moreOrLessEquals(10, epsilon: 0.01));
      expect(row.height, moreOrLessEquals(34, epsilon: 0.01));
      final icon = rect(tester, inside('登录页加上“记住我”', find.byType(AgentIcon)));
      expect(icon.left - row.left, moreOrLessEquals(10, epsilon: 0.01));
      expect(icon.width, moreOrLessEquals(15, epsilon: 0.01));
      expect(icon.top - row.top, moreOrLessEquals(9.5, epsilon: 0.01));
      final texts = inside('登录页加上“记住我”', find.byType(Text));
      expect(rect(tester, texts.first).left - icon.right, moreOrLessEquals(10, epsilon: 0.01));
      expect(row.right - rect(tester, texts.last).right, moreOrLessEquals(10, epsilon: 0.01));
    });
  });

  testWidgets('插件：寫了字時輸入框下方是轉成繁體的預覽，空著時沒有；「转为繁体」轉好後上方浮出提示，「撤销」還原', (tester) async {
    await phone(tester);
    final api = DraftApi()..zhtw = {'preview': '1'};
    final text = TextEditingController();
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: api), text), Brightness.light));
    await tester.pumpAndSettle();
    // 空著：首頁只在寫了字時放預覽的位置；「转为繁体」收在「更多选项」中，空著時按不下。
    expect(find.text('输入的文字会在这里显示成繁体'), findsNothing);
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    expect(enabled(tester, '转为繁体'), isFalse);
    await type(tester, '这个项目的代码有问题,帮我看看');
    await tester.pump(const Duration(milliseconds: 300));
    // 可以換寫法的詞帶著無障礙名稱：比的是畫出來的字。
    expect(
      find.byWidgetPredicate(
        (widget) => widget is RichText && widget.text.toPlainText(includeSemanticsLabels: false) == '這個專案的程式碼有問題，幫我看看',
      ),
      findsOneWidget,
    );
    // 預覽在輸入框下方 2，左右離框 10（跟會話的輸入卡同一個預覽；名稱在框裡的圖示上，量它外面那一層）。
    final field = tester.getRect(find.bySemanticsLabel('第一句话'));
    final preview = tester.getRect(
      find.ancestor(of: find.bySemanticsLabel('转成繁体后的样子'), matching: find.byType(SingleChildScrollView)).first,
    );
    expect(preview.top - field.bottom, moreOrLessEquals(2, epsilon: 0.5));
    expect(preview.left - field.left, moreOrLessEquals(10, epsilon: 0.5));
    await expectLater(find.byType(NewDraft), matchesGoldenFile('goldens/new_draft_text.png'));
    await tester.tap(find.bySemanticsLabel('转为繁体'));
    // 提示那一層在下一格才浮出（插件通知 → 重畫 → 畫完再打開那一層）。
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(text.text, '這個專案的程式碼有問題，幫我看看');
    expect(find.text('已转为繁体'), findsOneWidget);
    // 提示浮在輸入卡的右上方：在輸入框上面，右緣在框裡面。
    final note = tester.getRect(find.text('已转为繁体'));
    expect(note.bottom, lessThan(field.top));
    expect(note.right, lessThan(field.right));
    await tester.tap(find.bySemanticsLabel('撤销'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(text.text, '这个项目的代码有问题,帮我看看');
  });

  testWidgets('開始會話前照順序交給插件：發送前自動轉為繁體時，排進佇列的是轉好的', (tester) async {
    await phone(tester);
    final api = DraftApi()..zhtw = {'convertOnSend': '{"claude":true}'};
    final text = TextEditingController();
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: api), text), Brightness.light));
    await tester.pumpAndSettle();
    await type(tester, '这个项目的代码有问题,帮我看看');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pumpAndSettle();
    expect(api.launches.single['agent'], 'claude');
    expect(api.requests.where((request) => request.$2 == '/sessions/new-1/queue').single.$3, {
      'text': '這個專案的程式碼有問題，幫我看看',
    });
    expect(text.text, isEmpty);
  });

  testWidgets('插件說不送：不開會話，草稿留著；送出的是插件處理過的', (tester) async {
    await phone(tester);
    final api = DraftApi();
    final log = <ProbeAddon>[];
    final text = TextEditingController();
    String? answer(String draft) => draft.contains('不要') ? null : '${draft.trim()}（已检查）';
    await tester.pumpWidget(
      wrap(
        draft(
          FakeWorkspace(api: api),
          text,
          plugins: [(context) => ProbeAddon(context, log, answer: answer)..also(log.add)],
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await type(tester, '不要送出');
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    // 草稿還在，輸入卡上的寵物在唱歌（一直在動）：不等它停。
    await tester.pump(const Duration(milliseconds: 300));
    expect(log.single.seen, ['不要送出']);
    expect(api.launches, isEmpty);
    expect(text.text, '不要送出');
    expect(enabled(tester, '发送并开始会话'), isTrue);
    await type(tester, '修好登录页 ');
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pumpAndSettle();
    expect(api.requests.where((request) => request.$2 == '/sessions/new-1/queue').single.$3, {'text': '修好登录页（已检查）'});
  });

  testWidgets('換到別台的項目、換 CLI 時重建插件；首頁沒有會話 ID；終端沒有插件的位置；收起首頁時插件收掉', (tester) async {
    await phone(tester);
    final api = DraftApi();
    final remote = DraftApi();
    final log = <ProbeAddon>[];
    await tester.pumpWidget(
      wrap(
        draft(
          TwoServerWorkspace(api: api, remote: remote),
          TextEditingController(),
          plugins: [(context) => ProbeAddon(context, log)..also(log.add)],
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    expect(log.single.host.agent, 'claude');
    expect(log.single.host.sessionId, isNull);
    expect(identical(log.single.host.api, api), isTrue);
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('探针'), findsOneWidget);
    // 選了另一台的項目：插件讀設定照那台。
    await pick(tester, '项目目录：web-app', 'api-server');
    expect(log.length, 2);
    expect(log.first.disposed, isTrue);
    expect(identical(log.last.host.api, remote), isTrue);
    // 那台讀不到倉庫資訊（不是倉庫、連不上）：當成不是倉庫，15 秒內不再問（不會每畫一次就問一次）。
    expect(remote.requests.where((request) => request.$2 == '/projects/p2/worktree/bases').length, 1);
    expect(find.bySemanticsLabel('添加方案'), findsNothing);
    await pick(tester, 'CLI：Claude Code', 'Codex');
    expect(
      [for (final addon in log) (addon.host.agent, addon.disposed)],
      [('claude', true), ('claude', true), ('codex', false)],
    );
    expect(find.bySemanticsLabel('探针'), findsOneWidget);
    // 終端：網頁端不放插件的位置（工具鍵、預覽、提示）。
    await pick(tester, 'CLI：Codex', '终端');
    expect(log.last.host.agent, 'shell');
    expect(find.bySemanticsLabel('探针'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    expect(log.every((addon) => addon.disposed), isTrue);
  });

  testWidgets('送出期間在後方補打新字或組字：會話建立成功後只去掉已送出開頭，保留新字與組字範圍', (tester) async {
    await phone(tester);
    final api = DraftApi();
    final gate = Completer<String?>();
    final text = TextEditingController();
    await tester.pumpWidget(
      wrap(draft(FakeWorkspace(api: api), text, plugins: [(context) => _GatedSendAddon(gate)]), Brightness.light),
    );
    await tester.pumpAndSettle();
    await type(tester, '第一句原文');
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pump();

    // 送出等待期間使用者在後方繼續補打新字並處於輸入法組字中。
    text.value = const TextEditingValue(
      text: '第一句原文补打zhong',
      selection: TextSelection.collapsed(offset: 12),
      composing: TextRange(start: 7, end: 12),
    );
    await tester.pump();

    gate.complete('第一句原文');
    // 保留的新字仍在草稿中，輸入卡上的寵物會持續動畫，用固定步進取代 pumpAndSettle。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(text.text, '补打zhong');
    expect(text.value.selection, const TextSelection.collapsed(offset: 7));
    expect(text.value.composing, const TextRange(start: 2, end: 7));
  });

  testWidgets('DraftConfig 在重建 NewDraft 後完整保留項目、CLI、模型、審批與 Worktree 設定，送出後清空', (tester) async {
    await phone(tester);
    final api = DraftApi();
    final config = DraftConfig();
    final text = TextEditingController();
    final workspace = FakeWorkspace(api: api);
    Widget buildDraft() => wrap(
      NewDraft(
        workspace: workspace,
        text: text,
        config: config,
        agent: null,
        projectId: null,
        waiting: 0,
        onMenu: () {},
        onCreated: (_) {},
        onMissing: (_) {},
        hello: '夜深了',
        suggestName: () => 'wt-keep',
        plugins: const [],
      ),
      Brightness.light,
    );
    await tester.pumpWidget(buildDraft());
    await tester.pumpAndSettle();
    await pick(tester, '模型：默认模型', 'Opus');
    await pick(tester, '审批模式：默认', 'Plan mode');
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('在新的 worktree 里'));
    await tester.pumpAndSettle();
    // 模擬切去其他會話（卸載 NewDraft）再切回來。
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(buildDraft());
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('模型：Opus'), findsOneWidget);
    expect(find.bySemanticsLabel('审批模式：Plan mode'), findsOneWidget);
    expect(config.worktreeOn, isTrue);
    expect(config.worktreeName, 'wt-keep');
    // 送出後單次草稿欄位（Worktree、模型）自動清空；X6(4) 按 CLI 記憶的常用審批模式保留於 cliPrefs。
    await type(tester, '开始任务');
    await tester.ensureVisible(find.bySemanticsLabel('发送并开始会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pumpAndSettle();
    expect(config.worktreeOn, isFalse);
    expect(config.worktreeName, isEmpty);
    expect(config.setup.start.model, 'default');
    expect(config.cliPrefs['claude']?.mode, 'plan');
    expect(config.setup.start.mode, 'plan');
  });

  testWidgets('三個 CLI（Claude Code、Codex、Antigravity）不打開「更多选项」都看得到審批模式與思考強度', (tester) async {
    await phone(tester);
    final api = DraftApi();
    final text = TextEditingController();
    addTearDown(text.dispose);
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: api, agy: true), text, plugins: const []), Brightness.light));
    await tester.pumpAndSettle();

    // 1. Claude Code（收起「更多选项」）
    expect(find.bySemanticsLabel('审批模式：默认'), findsOneWidget);
    expect(find.bySemanticsLabel('思考强度：默认'), findsOneWidget);

    // 2. Codex（收起「更多选项」）
    await pick(tester, 'CLI：Claude Code', 'Codex');
    expect(find.bySemanticsLabel('审批模式：默认'), findsOneWidget);
    expect(find.bySemanticsLabel('思考强度：默认'), findsOneWidget);

    // 3. Antigravity（收起「更多选项」，直接選審批模式與思考強度並送出）
    await pick(tester, 'CLI：Codex', 'Antigravity');
    expect(find.bySemanticsLabel('审批模式：默认'), findsOneWidget);
    expect(find.bySemanticsLabel('思考强度：默认'), findsOneWidget);
    await pick(tester, '审批模式：默认', 'Plan mode');
    await tester.tap(find.bySemanticsLabel('思考强度：默认'));
    await tester.pumpAndSettle();
    final slider = tester.getRect(track);
    await tester.tapAt(Offset(slider.right - 2, slider.center.dy));
    await tester.pumpAndSettle();
    await away(tester);
    expect(find.bySemanticsLabel('审批模式：Plan mode'), findsOneWidget);
    expect(find.bySemanticsLabel('思考强度：Max'), findsOneWidget);
    // 收起狀態的「更多选项」不重複顯示審批模式或思考強度。
    final more = find.bySemanticsLabel('更多选项');
    expect(find.descendant(of: more, matching: find.textContaining('Plan')), findsNothing);
    expect(find.descendant(of: more, matching: find.textContaining('思考')), findsNothing);
    await type(tester, '检查项目配置');
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pumpAndSettle();
    expect(api.launches.single['agent'], 'agy');
    expect(api.launches.single['args'], ['--mode', 'plan', '--effort', 'max']);
  });

  testWidgets('多方案時審批模式與思考強度跟著目前選中的方案（方案 A、方案 B、統籌）走', (tester) async {
    await phone(tester);
    final api = DraftApi();
    final text = TextEditingController();
    addTearDown(text.dispose);
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: api), text, plugins: const []), Brightness.light));
    await tester.pumpAndSettle();
    // 方案 A 選 Plan mode 與 High
    await pick(tester, '审批模式：默认', 'Plan mode');
    await tester.tap(find.bySemanticsLabel('思考强度：默认'));
    await tester.pumpAndSettle();
    await tester.tapAt(tester.getRect(track).center);
    await tester.pumpAndSettle();
    await away(tester);
    expect(find.bySemanticsLabel('思考强度：High'), findsOneWidget);
    // 加方案 B（沿用方案 A）再收起「更多选项」
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('添加方案'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    // 方案 B 換成 Codex 並改審批模式與思考強度
    await pick(tester, 'CLI：Claude Code', 'Codex');
    await pick(tester, '审批模式：默认', 'Read only');
    await tester.tap(find.bySemanticsLabel('思考强度：默认'));
    await tester.pumpAndSettle();
    final sliderB = tester.getRect(track);
    await tester.tapAt(Offset(sliderB.right - 2, sliderB.center.dy));
    await tester.pumpAndSettle();
    await away(tester);
    expect(find.bySemanticsLabel('审批模式：Read only'), findsOneWidget);
    expect(find.bySemanticsLabel('思考强度：High'), findsOneWidget);
    // 切回統籌：看到方案 A 沿用的 Plan mode 與 High；改統籌的審批模式不影響方案 A 與方案 B。
    await tester.tap(find.bySemanticsLabel(RegExp('^统筹：')));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('审批模式：Plan mode'), findsOneWidget);
    expect(find.bySemanticsLabel('思考强度：High'), findsOneWidget);
    await pick(tester, '审批模式：Plan mode', 'Accept edits');
    // 切回方案 A：仍保留 Plan mode 與 High。
    await tester.tap(find.bySemanticsLabel(RegExp('^方案 A：')));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('审批模式：Plan mode'), findsOneWidget);
    expect(find.bySemanticsLabel('思考强度：High'), findsOneWidget);
    await type(tester, '对比两种实现');
    await tester.tap(find.bySemanticsLabel('发送并开始 2 个方案'));
    await tester.pumpAndSettle();
    final [a, b, lead] = api.launches;
    expect(a['args'], ['--permission-mode', 'plan', '--effort', 'high']);
    expect(b['args'], [
      '--sandbox',
      'read-only',
      '--ask-for-approval',
      'on-request',
      '-c',
      'model_reasoning_effort="high"',
    ]);
    expect(lead['args'], ['--permission-mode', 'acceptEdits', '--effort', 'high']);
  });

  testWidgets('手機 390 寬與極長模型名：底行保持單排截斷省略，發送鍵不縮且留在輸入卡內', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final api = DraftApi()
      ..extraClaudeModels = [
        {'id': 'claude-ultra-long-preview', 'name': 'Claude Ultra Long Preview Enterprise Edition 2026', 'efforts': []},
      ];
    final text = TextEditingController();
    addTearDown(text.dispose);
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: api), text, plugins: const []), Brightness.light));
    await tester.pumpAndSettle();
    await pick(tester, '审批模式：默认', 'Plan mode');
    await pick(tester, '模型：默认模型', 'Claude Ultra Long Preview Enterprise Edition 2026');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final fieldRect = tester.getRect(find.bySemanticsLabel('第一句话'));
    final projectRect = tester.getRect(find.bySemanticsLabel('项目目录：web-app'));
    final modeRect = tester.getRect(find.bySemanticsLabel('审批模式：Plan mode'));
    final modelRect = tester.getRect(find.bySemanticsLabel('模型：Claude Ultra Long Preview Enterprise Edition 2026'));
    final effortRect = tester.getRect(find.bySemanticsLabel('思考强度：默认'));
    final sendRect = tester.getRect(find.bySemanticsLabel('开始会话'));

    // 同一橫排（不換成兩行）
    expect((projectRect.center.dy - sendRect.center.dy).abs(), lessThan(4));
    expect((modeRect.center.dy - sendRect.center.dy).abs(), lessThan(4));
    expect((modelRect.center.dy - sendRect.center.dy).abs(), lessThan(4));
    expect((effortRect.center.dy - sendRect.center.dy).abs(), lessThan(4));
    // 發送鍵維持原尺寸、不與思考強度重疊、完全留在輸入卡內
    expect(sendRect.width, moreOrLessEquals(31.6, epsilon: 0.2));
    expect(sendRect.height, moreOrLessEquals(31.6, epsilon: 0.2));
    expect(effortRect.right, lessThanOrEqualTo(sendRect.left + 0.5));
    expect(modeRect.right, lessThanOrEqualTo(modelRect.left + 0.5));
    expect(sendRect.right, lessThanOrEqualTo(fieldRect.right + 1));
    expect(projectRect.left, greaterThanOrEqualTo(fieldRect.left - 1));
  });

  testWidgets('手機 390 寬：審批模式僅顯示 32px 盾牌圖示並保留完整無障礙與提示，項目 Tap-Code 與 Claude Code／Antigravity 名稱完整顯示', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final api = DraftApi();
    final workspace = FakeWorkspace(api: api, agy: true);
    workspace.space.projects = [
      Project.fromJson({'id': 'p1', 'name': 'Tap-Code', 'path': '/srv/Tap-Code'}),
    ];
    final text = TextEditingController();
    addTearDown(text.dispose);
    await tester.pumpWidget(wrap(draft(workspace, text, plugins: const []), Brightness.light));
    await tester.pumpAndSettle();

    void expectTextNotTruncated(Finder chipFinder, String expected) {
      final textFinder = find.descendant(of: chipFinder, matching: find.text(expected));
      expect(textFinder, findsOneWidget);
      final widget = tester.widget<Text>(textFinder);
      final painter = TextPainter(
        text: TextSpan(text: expected, style: widget.style),
        maxLines: 1,
        textDirection: TextDirection.ltr,
      )..layout();
      final actualWidth = tester.getSize(textFinder).width;
      expect(
        actualWidth,
        greaterThanOrEqualTo(painter.width - 0.5),
        reason: '「$expected」不應被截斷（渲染寬度 $actualWidth < 完整文字寬度 ${painter.width}）',
      );
      painter.dispose();
    }

    // 1. Claude Code：項目「Tap-Code」與 CLI「Claude Code」完整顯示，審批模式僅 32×32 盾牌圖示，模型入口仍可見可點
    final projectChip = find.bySemanticsLabel('项目目录：Tap-Code');
    final claudeChip = find.bySemanticsLabel('CLI：Claude Code');
    final modeChip = find.bySemanticsLabel('审批模式：默认');
    final modelChip = find.bySemanticsLabel('模型：默认模型');
    expectTextNotTruncated(projectChip, 'Tap-Code');
    expectTextNotTruncated(claudeChip, 'Claude Code');
    expect(tester.getSize(modeChip).width, moreOrLessEquals(32, epsilon: 0.2));
    expect(tester.getSize(modeChip).height, moreOrLessEquals(32, epsilon: 0.2));
    expect(tester.getSize(modelChip).width, greaterThanOrEqualTo(30));
    expect(find.descendant(of: modeChip, matching: find.byType(Text)), findsNothing);
    final tip = tester.widget<Tooltip>(find.descendant(of: modeChip, matching: find.byType(Tooltip)));
    expect(tip.message, '审批模式：默认');

    // 打開思考強度滑桿選單：底部說明行套用省略號截斷，不被選單邊緣直接切掉
    await tester.tap(find.bySemanticsLabel('思考强度：默认'));
    await tester.pumpAndSettle();
    final descFinder = find.textContaining('照 Claude Code 的默认');
    expect(descFinder, findsOneWidget);
    final descWidget = tester.widget<Text>(descFinder);
    expect(descWidget.maxLines, 1);
    expect(descWidget.overflow, TextOverflow.ellipsis);
    await away(tester);

    // 2. 切到 Antigravity：項目「Tap-Code」與 CLI「Antigravity」同樣完整顯示，審批模式仍為 32×32 盾牌圖示
    await pick(tester, 'CLI：Claude Code', 'Antigravity');
    final agyChip = find.bySemanticsLabel('CLI：Antigravity');
    expectTextNotTruncated(projectChip, 'Tap-Code');
    expectTextNotTruncated(agyChip, 'Antigravity');
    expect(tester.getSize(find.bySemanticsLabel('审批模式：默认')).width, moreOrLessEquals(32, epsilon: 0.2));
  });

  testWidgets('單方案首句啟動：新後端 POST /sessions 已回傳 queue 時省去第二次 /queue 請求；舊後端回落後仍帶樂觀佇列', (tester) async {
    await phone(tester);
    final singleRttApi = _SingleRttDraftApi();
    final createdNew = <Session>[];
    final textNew = TextEditingController();
    addTearDown(textNew.dispose);

    await tester.pumpWidget(
      wrap(
        draft(
          FakeWorkspace(api: singleRttApi),
          textNew,
          created: createdNew,
          plugins: const [],
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await type(tester, '一步建立并入队');
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pumpAndSettle();

    expect(singleRttApi.launches.single['initialPrompt'], '一步建立并入队');
    expect(singleRttApi.requests.where((req) => req.$2.endsWith('/queue')), isEmpty);
    expect(createdNew.single.queue.map((q) => q.text), ['一步建立并入队']);

    // 舊後端（POST /sessions 回傳無 queue）：自動回落呼叫 /queue，並為回傳 Session 附上樂觀首句供會話頁第 0 幀顯示。
    await tester.pumpWidget(const SizedBox());
    final legacyApi = DraftApi();
    final createdLegacy = <Session>[];
    final textLegacy = TextEditingController();
    addTearDown(textLegacy.dispose);

    await tester.pumpWidget(
      wrap(
        draft(
          FakeWorkspace(api: legacyApi),
          textLegacy,
          created: createdLegacy,
          plugins: const [],
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await type(tester, '兼容旧后端首句');
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pumpAndSettle();

    expect(legacyApi.launches.single['initialPrompt'], '兼容旧后端首句');
    expect(legacyApi.requests.where((req) => req.$2 == '/sessions/new-1/queue'), hasLength(1));
    expect(createdLegacy.single.queue.map((q) => q.text), ['兼容旧后端首句']);
  });

  testWidgets('剪貼簿 Ctrl+V 貼上圖片與檔案：未選專案前即可暫存，選好專案或切換 CLI／多方案後建立會話並上傳解析引用', (tester) async {
    const pasteChannel = MethodChannel('tap-code/paste');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    PasteFiles.reset();
    addTearDown(() {
      messenger.setMockMethodCallHandler(pasteChannel, null);
      PasteFiles.reset();
    });
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final logBytes = Uint8List.fromList(utf8.encode('panic at line 42\n'));
    Map<String, Object?> clip = {
      'text': '',
      'files': [
        {'name': 'shot.png', 'type': 'image/png', 'data': _tinyPng},
        {'name': 'build.log', 'type': 'text/plain', 'data': logBytes},
      ],
    };
    messenger.setMockMethodCallHandler(pasteChannel, (call) async => call.method == 'read' ? clip : null);

    Future<void> pressPaste() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
    }

    // 1. 尚未建立／選擇專案時即可 Ctrl+V 貼上圖片與日誌，暫存於記憶體並渲染小膠囊，不發起任何後端請求。
    final api = DraftApi();
    final workspace = FakeWorkspace(project: false, api: api);
    final config = DraftConfig();
    final created = <Session>[];
    final text = TextEditingController();
    addTearDown(text.dispose);

    await tester.pumpWidget(
      wrap(draft(workspace, text, config: config, created: created, plugins: const []), Brightness.light),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(EditableText).first);
    await tester.pump();
    await pressPaste();

    expect(api.uploads, isEmpty);
    expect(config.stagedUploads, hasLength(2));
    expect(find.byType(ComposerPill), findsNWidgets(2));
    expect(enabled(tester, '发送并开始会话'), isFalse);

    // 補上專案後即可送出：先以 initialPrompt: null 建立會話，上傳暫存位元組，再將 Claude Code 的 @相對路徑排入佇列。
    workspace.space.projects = [
      Project.fromJson({'id': 'p1', 'name': 'web-app', 'path': '/srv/web-app'}),
    ];
    workspace.notifyListeners();
    await tester.pumpAndSettle();
    expect(enabled(tester, '发送并开始会话'), isTrue);

    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pumpAndSettle();

    expect(api.launches, hasLength(1));
    expect(api.launches.single.containsKey('initialPrompt'), isFalse);
    expect(api.uploads, hasLength(2));
    expect(api.uploads[0].session, 'new-1');
    expect(api.uploads[0].name, 'shot.png');
    expect(api.uploads[0].bytes, _tinyPng);
    expect(api.uploads[1].name, 'build.log');
    expect(api.uploads[1].bytes, logBytes);
    final queued1 = api.requests.singleWhere((r) => r.$1 == 'POST' && r.$2 == '/sessions/new-1/queue').$3! as Map;
    expect(queued1['text'], '@.tap-code/uploads/shot-000000000001.png @.tap-code/uploads/build-000000000002.log');
    expect(created.single.id, 'new-1');
    expect(text.text, isEmpty);
    expect(config.stagedUploads, isEmpty);

    // 2. 在 Claude Code 下貼圖後切換 CLI 為 Codex 再送出：佇列文字自動改用不帶 @ 的相對路徑。
    clip = {
      'text': '',
      'files': [
        {'name': 'screen.png', 'type': 'image/png', 'data': _tinyPng},
      ],
    };
    await tester.pumpWidget(const SizedBox());
    final codexApi = DraftApi();
    final codexText = TextEditingController();
    addTearDown(codexText.dispose);
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: codexApi), codexText, plugins: const []), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(EditableText).first);
    await tester.pump();
    await pressPaste();
    expect(codexText.text, startsWith('@.tap-code/uploads/screen-'));

    await pick(tester, 'CLI：Claude Code', 'Codex');
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pumpAndSettle();

    final queuedCodex =
        codexApi.requests.singleWhere((r) => r.$1 == 'POST' && r.$2 == '/sessions/new-1/queue').$3! as Map;
    expect(queuedCodex['text'], '.tap-code/uploads/screen-000000000001.png');

    // 3. 多方案（方案 A：Claude Code、方案 B：Codex）加統籌（Codex）純圖片送出：各方案獨立上傳，統籌引用方案 A 絕對路徑並命名「统筹：查看附件」。
    await tester.pumpWidget(const SizedBox());
    final planApi = DraftApi();
    final planText = TextEditingController();
    addTearDown(planText.dispose);
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: planApi), planText, plugins: const []), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(EditableText).first);
    await tester.pump();
    await pressPaste();

    await tester.tap(find.bySemanticsLabel('更多选项'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('添加方案'));
    await tester.pumpAndSettle();
    // 此時正在設定方案 B：換成 Codex，並切到統籌分頁換成 Codex。
    await pick(tester, 'CLI：Claude Code', 'Codex');
    await tester.tap(find.bySemanticsLabel(RegExp('^统筹：')));
    await tester.pumpAndSettle();
    await pick(tester, 'CLI：Claude Code', 'Codex');

    await tester.tap(find.bySemanticsLabel('发送并开始 2 个方案'));
    await tester.pumpAndSettle();

    expect(planApi.uploads.map((u) => u.session).toList(), ['new-1', 'new-2']);
    final planAQueue =
        planApi.requests.singleWhere((r) => r.$1 == 'POST' && r.$2 == '/sessions/new-1/queue').$3! as Map;
    final planBQueue =
        planApi.requests.singleWhere((r) => r.$1 == 'POST' && r.$2 == '/sessions/new-2/queue').$3! as Map;
    expect(planAQueue['text'], '@.tap-code/uploads/screen-000000000001.png');
    expect(planBQueue['text'], '.tap-code/uploads/screen-000000000002.png');
    final leadLaunch = planApi.launches[2];
    final leadBriefText = (leadLaunch['compare'] as Map)['brief'] as String;
    expect(leadBriefText, contains('/srv/web-app/.tap-code/uploads/screen-000000000001.png'));
    final leadPatch = planApi.requests.singleWhere((r) => r.$1 == 'PATCH' && r.$2 == '/sessions/new-3').$3! as Map;
    expect(leadPatch['name'], '统筹：查看附件');
  });

  testWidgets('拖放檔案（tap-code/drop）：懸停顯示 DropHint、放下產生小膠囊、超過 25 MB 報「文件太大」、資料夾 4 秒自動收起', (tester) async {
    const dropChannel = MethodChannel('tap-code/drop');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    DropFiles.reset();
    PasteFiles.reset();
    final sentCalls = <MethodCall>[];
    messenger.setMockMethodCallHandler(dropChannel, (call) async {
      sentCalls.add(call);
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(dropChannel, null);
      DropFiles.reset();
      PasteFiles.reset();
    });

    Future<void> sendDropEvent(String method, [Object? arguments]) async {
      await messenger.handlePlatformMessage(
        'tap-code/drop',
        const StandardMethodCodec().encodeMethodCall(MethodCall(method, arguments)),
        (_) {},
      );
      await tester.pump();
    }

    await phone(tester);
    final api = DraftApi();
    final text = TextEditingController();
    addTearDown(text.dispose);
    await tester.pumpWidget(wrap(draft(FakeWorkspace(api: api), text, plugins: const []), Brightness.light));
    await tester.pumpAndSettle();

    expect(DropFiles.receiver, isNotNull);
    expect(sentCalls.any((c) => c.method == 'zones'), isTrue);

    const middle = Offset(195, 500);
    await sendDropEvent('over', {'x': middle.dx, 'y': middle.dy});
    expect(find.text('松开即可加到输入框'), findsOneWidget);
    expect(find.text('移到这里取消'), findsOneWidget);

    await sendDropEvent('leave');
    await sendDropEvent('drop', {
      'x': middle.dx,
      'y': middle.dy,
      'text': '',
      'files': [
        {'name': 'diagram.png', 'type': 'image/png', 'data': _tinyPng},
      ],
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('松开即可加到输入框'), findsNothing);
    expect(find.byType(ComposerPill), findsOneWidget);
    expect(text.text, matches(RegExp(r'^@\.tap-code/uploads/diagram-[0-9a-f]{12}\.png $')));

    // 超過 25 MB（原生未附 bytes）：顯示「文件太大」，既有小膠囊不受影響。
    await sendDropEvent('drop', {
      'x': middle.dx,
      'y': middle.dy,
      'text': '',
      'files': [
        {'name': 'big.mov', 'type': 'video/quicktime'},
      ],
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('big.mov：文件太大'), findsOneWidget);
    expect(find.byType(ComposerPill), findsOneWidget);

    // 拖入資料夾：提示「不支持上传文件夹」，4 秒後自動清除。
    await sendDropEvent('drop', {
      'x': middle.dx,
      'y': middle.dy,
      'text': '',
      'files': [
        {'name': 'docs', 'type': '', 'directory': true},
      ],
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('不支持上传文件夹'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    expect(find.text('不支持上传文件夹'), findsNothing);
  });

  testWidgets('「添加附件」選單與手機端附件橫條：選圖／選檔、讀取前攔截超大檔與空檔、附件橫條移除膠囊', (tester) async {
    final previousPicker = FilePickerPlatform.instance;
    final picker = _MockDraftFilePicker();
    FilePickerPlatform.instance = picker;
    addTearDown(() => FilePickerPlatform.instance = previousPicker);

    await phone(tester);
    final api = DraftApi();
    final config = DraftConfig();
    final text = TextEditingController();
    addTearDown(text.dispose);
    await tester.pumpWidget(
      wrap(
        draft(
          FakeWorkspace(api: api),
          text,
          config: config,
          plugins: const [],
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.bySemanticsLabel('添加附件'), findsOneWidget);

    // 切換到「终端」時隱藏「添加附件」，切回 Claude Code 恢復顯示。
    await pick(tester, 'CLI：Claude Code', '终端');
    expect(find.bySemanticsLabel('添加附件'), findsNothing);
    await pick(tester, 'CLI：终端', 'Claude Code');
    expect(find.bySemanticsLabel('添加附件'), findsOneWidget);

    // 1. 超過 25 MB 的檔案在讀取位元組前直接拒絕（不觸發 readAsBytes）。
    var bytesReadAttempted = false;
    picker.nextFiles = [
      _FakePlatformFile(
        name: 'huge.bin',
        size: DraftConfig.maxSingleUploadBytes + 1,
        onReadBytes: () {
          bytesReadAttempted = true;
          return Uint8List(0);
        },
      ),
    ];
    await tester.tap(find.bySemanticsLabel('添加附件'));
    await tester.pumpAndSettle();
    // 觸控端同時顯示「拍照上传」「上传图片」「上传文件」。
    expect(find.bySemanticsLabel('拍照上传'), findsOneWidget);
    expect(find.bySemanticsLabel('上传图片'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('上传文件'));
    await tester.pumpAndSettle();
    expect(bytesReadAttempted, isFalse);
    expect(find.text('huge.bin：文件太大'), findsOneWidget);

    // 2. 空檔案回報「文件是空的」。
    picker.nextFiles = [_FakePlatformFile(name: 'empty.txt', size: 0, bytes: Uint8List(0))];
    await tester.tap(find.bySemanticsLabel('添加附件'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('上传文件'));
    await tester.pumpAndSettle();
    expect(find.text('empty.txt：文件是空的'), findsOneWidget);

    // 3. 選取有效圖片：手機端同時渲染上方 ComposerAttachmentBar 與行內 ComposerPill，點「移除 图片 1」一鍵移除。
    picker.nextFiles = [_FakePlatformFile(name: 'photo.png', size: _tinyPng.length, bytes: _tinyPng)];
    await tester.tap(find.bySemanticsLabel('添加附件'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('上传图片'));
    await tester.pumpAndSettle();

    expect(picker.lastType, FileType.image);
    expect(find.byType(ComposerAttachmentBar), findsOneWidget);
    expect(find.byType(ComposerPill), findsOneWidget);
    expect(config.stagedUploads, hasLength(1));

    await tester.tap(find.bySemanticsLabel('移除 图片 1'));
    await tester.pumpAndSettle();
    expect(find.byType(ComposerAttachmentBar), findsNothing);
    expect(find.byType(ComposerPill), findsNothing);
    expect(text.text, isEmpty);
  });

  testWidgets('DraftStore 持久化剝離虛擬引用、記憶體上限治理，以及上傳失敗時原子刪除空會話並保留草稿重試', (tester) async {
    // 1. DraftConfig.withoutStagedRefs 與記憶體治理（上限 20 筆與 pruneUnreferenced）。
    final unitCfg = DraftConfig();
    final stagedPath = stagedUploadPath('mock.png', random: math.Random(9));
    unitCfg.stageUpload(
      StagedUpload(virtualPath: stagedPath, name: 'mock.png', bytes: _tinyPng, type: 'image/png'),
      currentDraft: '',
    );
    expect(unitCfg.withoutStagedRefs('先看草稿 @$stagedPath 后面文字'), '先看草稿 后面文字');
    unitCfg.pruneUnreferenced('纯文字无附件');
    expect(unitCfg.stagedUploads, isEmpty);

    var draftForCap = '';
    for (var i = 0; i < DraftConfig.maxTotalStagedCount; i++) {
      final p = stagedUploadPath('f$i.txt', random: math.Random(100 + i), existing: unitCfg.stagedUploads.keys.toSet());
      unitCfg.stageUpload(
        StagedUpload(virtualPath: p, name: 'f$i.txt', bytes: Uint8List.fromList([i + 1])),
        currentDraft: draftForCap,
      );
      draftForCap = '$draftForCap$p ';
    }
    expect(
      () => unitCfg.stageUpload(
        StagedUpload(
          virtualPath: stagedUploadPath('overflow.txt', random: math.Random(999)),
          name: 'overflow.txt',
          bytes: Uint8List.fromList([1]),
        ),
        currentDraft: draftForCap,
      ),
      throwsA(isA<ApiError>().having((e) => e.message, 'message', '待发送附件过多，请先发送或移除部分附件')),
    );

    // 2. 上傳失敗原子回滾：刪除空會話、移出 workspace.space.sessions、保留文字與圖片膠囊，恢復後重試成功。
    final previousPicker = FilePickerPlatform.instance;
    final picker = _MockDraftFilePicker()
      ..nextFiles = [_FakePlatformFile(name: 'retry.png', size: _tinyPng.length, bytes: _tinyPng)];
    FilePickerPlatform.instance = picker;
    addTearDown(() => FilePickerPlatform.instance = previousPicker);

    await phone(tester);
    final api = DraftApi()..failUpload = true;
    final workspace = FakeWorkspace(api: api);
    final prefs = Prefs.memory();
    final config = DraftConfig();
    final created = <Session>[];
    final text = TextEditingController();
    addTearDown(() {
      text.removeListener(() {});
      text.dispose();
    });
    // 模擬 WorkspacePage._saveDraftText 監聽：寫入 DraftStore 的內容永不含未上傳的虛擬路徑。
    text.addListener(() => prefs.drafts.change(newSessionDraft, config.withoutStagedRefs(text.text)));

    await tester.pumpWidget(
      wrap(draft(workspace, text, config: config, created: created, prefs: prefs, plugins: const []), Brightness.light),
    );
    await tester.pumpAndSettle();

    await type(tester, '修复布局问题');
    await tester.tap(find.bySemanticsLabel('添加附件'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('上传图片'));
    await tester.pumpAndSettle();

    expect(prefs.drafts.text(newSessionDraft).trim(), '修复布局问题');
    expect(prefs.drafts.text(newSessionDraft), isNot(contains('.tap-code/uploads/')));

    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pumpAndSettle();

    // 第一次送出：POST /sessions 建立 new-1（無 initialPrompt），上傳拋出 507，立即 DELETE /sessions/new-1 回滾。
    expect(api.launches, hasLength(1));
    expect(api.launches.single.containsKey('initialPrompt'), isFalse);
    expect(api.requests.any((r) => r.$1 == 'DELETE' && r.$2 == '/sessions/new-1'), isTrue);
    expect(workspace.space.sessions, isEmpty);
    expect(created, isEmpty);
    expect(find.text('磁盘空间不足'), findsOneWidget);
    expect(find.byType(ComposerPill), findsOneWidget);
    expect(text.text, contains('修复布局问题'));
    expect(config.stagedUploads, hasLength(1));

    // 解除上傳故障後直接點擊重試：建立 new-2、上傳成功、排入佇列並進入新會話。
    api.failUpload = false;
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pumpAndSettle();

    expect(created, hasLength(1));
    expect(created.single.id, 'new-2');
    expect(api.uploads.single.session, 'new-2');
    final retriedQueue = api.requests.singleWhere((r) => r.$1 == 'POST' && r.$2 == '/sessions/new-2/queue').$3! as Map;
    expect(retriedQueue['text'], '修复布局问题 @.tap-code/uploads/retry-000000000001.png');
    expect(text.text, isEmpty);
    expect(config.stagedUploads, isEmpty);
  });
}

class _SingleRttDraftApi extends DraftApi {
  @override
  Object? _answer(String method, String path, Object? body) {
    final base = super._answer(method, path, body);
    if (method == 'POST' && path == '/sessions' && base is Map && body is Map) {
      final initial = body['initialPrompt'] as String?;
      if (initial != null && initial.isNotEmpty) {
        return {
          ...base,
          'queue': [
            {'id': 'q-init', 'text': initial, 'at': 1, 'state': 'pending', 'source': 'user'},
          ],
        };
      }
    }
    return base;
  }
}

class _GatedSendAddon extends ComposerAddon {
  _GatedSendAddon(this.gate);

  final Completer<String?> gate;

  @override
  Future<String?> prepareSend(String text) => gate.future;
}

/// 另一台伺服器（本機設定的「服务器」連上的那類）：一個項目 api-server。
class _RemoteSpace extends ServerSpace {
  _RemoteSpace(this.fake) : super(const Server(id: 's2', name: '构建机', address: 'http://fake-2', token: 't'));

  final Api fake;

  @override
  Api get api => fake;
}

/// 兩台伺服器的工作區：本機的 web-app，另一台的 api-server。
class TwoServerWorkspace extends FakeWorkspace {
  TwoServerWorkspace({required super.api, required Api remote}) : other = _RemoteSpace(remote) {
    other
      ..projects = [
        Project.fromJson({'id': 'p2', 'name': 'api-server', 'path': '/srv/api-server'}),
      ]
      ..agents = space.agents
      ..capabilities = {'history': true};
  }

  final ServerSpace other;

  @override
  List<ServerSpace> get spaces => [space, other];

  @override
  List<Project> get projects => [...space.projects, ...other.projects];
}

final Uint8List _tinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
);

final class _FakePlatformFile extends PlatformFile {
  _FakePlatformFile({required this.name, required this.size, Uint8List? bytes, this.onReadBytes})
    : _bytes = bytes ?? Uint8List(0);

  @override
  final String name;
  final int size;
  final Uint8List _bytes;
  final Uint8List Function()? onReadBytes;

  @override
  Uri get uri => Uri.parse('memory:///$name');

  @override
  Never get xFile => throw UnimplementedError();

  @override
  int? lengthSync() => size;

  @override
  Future<int?> length() async => size;

  @override
  Future<Uint8List> readAsBytes() async => onReadBytes != null ? onReadBytes!() : _bytes;

  @override
  Stream<Uint8List> readAsByteStream() async* {
    yield await readAsBytes();
  }
}

class _MockDraftFilePicker extends FilePickerPlatform {
  List<PlatformFile> nextFiles = const [];
  FileType? lastType;

  @override
  Future<List<PlatformFile>> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    lastType = type;
    return nextFiles;
  }
}

extension on ProbeAddon {
  /// 建好之後順便做一件事（記到清單裡）。
  ProbeAddon also(void Function(ProbeAddon addon) then) {
    then(this);
    return this;
  }
}
