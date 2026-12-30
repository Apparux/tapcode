import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/cli/claude_pages.dart';
import 'package:tap_code/cli/codex_pages.dart';
import 'package:tap_code/cli/index.dart' show StartOptions, StartPatch, resolveLaunchContextWindow, startArgs;
import 'package:tap_code/logic/agent_files.dart';
import 'package:tap_code/logic/agent_native.dart';
import 'package:tap_code/logic/context_detail.dart';
import 'package:tap_code/logic/limits.dart';
import 'package:tap_code/logic/machine.dart';
import 'package:tap_code/logic/team.dart' show TeamDraftMember, leaderLeaveLaunchPayload, leaderLeaveStartIntentKey;
import 'package:tap_code/pages/session/reconnect_note.dart' show reconnectWait;
import 'package:tap_code/logic/transcript.dart' show CliStatus, ContextParts;
import 'package:tap_code/pages/new_draft.dart' show clearDraftCaches;
import 'package:tap_code/pages/new_session.dart';
import 'package:tap_code/pages/session/context_panel.dart';
import 'package:tap_code/pages/session/machine_panel.dart';
import 'package:tap_code/pages/session/overview_panel.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/team/team_member_options.dart'
    show ContextWindowMenuFooter, clearTeamModelCaches, ensureTeamModels, teamModelsOf;
import 'package:tap_code/state/config_doc.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/float_portal.dart';
import 'package:tap_code/ui/key_focus.dart' show FocusTap;
import 'package:tap_code/ui/metric_cards.dart' show BarSegment, BentoCard, SegmentedBar;
import 'package:tap_code/ui/status_popover.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;

class _DelayedQuotaApi extends Api {
  _DelayedQuotaApi(this.quotaCompleter) : super('http://127.0.0.1:1', 't');

  final Completer<Map<String, dynamic>> quotaCompleter;
  final requests = <(String, String, Object?)>[];

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    requests.add(('GET', path, null));
    if (path == '/quota') {
      return await quotaCompleter.future as T;
    }
    throw ApiError('未处理 GET $path', 404);
  }
}

class _QuotaSpace extends ServerSpace {
  _QuotaSpace(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://127.0.0.1:1', token: 't'));

  final Api fake;

  @override
  Api get api => fake;
}

class _DualServerApi extends Api {
  _DualServerApi(this.serverTag, this.modelIds, {this.defaultContextWindow = 200000}) : super('http://$serverTag', 't');

  final String serverTag;
  final List<String> modelIds;
  final int? defaultContextWindow;
  final posts = <(String, Object?)>[];

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (path.contains('/models')) {
      return {
        'models': [
          for (final id in modelIds) {'id': id, 'name': id, 'contextWindow': 500000},
        ],
        'default': {'model': modelIds.first, if (defaultContextWindow != null) 'contextWindow': defaultContextWindow},
      } as T;
    }
    if (path.contains('/worktree/bases')) {
      return {'repo': false, 'commits': false, 'branch': '', 'branches': const <String>[]} as T;
    }
    if (path.contains('/info')) {
      return {'profiles': const <Object?>[]} as T;
    }
    return <String, dynamic>{} as T;
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    posts.add((path, body));
    if (path == '/sessions') {
      final map = body as Map? ?? const {};
      return {
        'id': 's-$serverTag',
        'projectId': map['projectId'] ?? 'p1',
        'agent': map['agent'] ?? 'claude',
        'title': '',
        'name': '测试会话',
        'status': 'running',
        'createdAt': 1700000000000,
        'contextWindow': map['contextWindow'],
      } as T;
    }
    return <String, dynamic>{} as T;
  }
}

class _DualSpace extends ServerSpace {
  _DualSpace(String id, String name, this.fakeApi, List<Project> projects)
    : super(Server(id: id, name: name, address: 'http://$id', token: 't')) {
    this.projects = projects;
    agents = const [
      {'id': 'claude', 'name': 'Claude Code', 'available': true, 'executable': '/usr/bin/claude'},
      {'id': 'codex', 'name': 'Codex', 'available': true, 'executable': '/usr/bin/codex'},
      {'id': 'agy', 'name': 'Antigravity', 'available': true, 'executable': '/usr/bin/agy'},
    ];
    loaded = true;
  }

  final _DualServerApi fakeApi;

  @override
  Api get api => fakeApi;
}

class _DualWorkspace extends Workspace {
  _DualWorkspace(List<_DualSpace> spaces) : super(Servers(MemoryStore())) {
    _items = spaces;
  }

  late final List<_DualSpace> _items;

  @override
  List<ServerSpace> get spaces => _items;

  @override
  List<Project> get projects => [for (final s in _items) ...s.projects];
}

Widget _app(Widget child, {bool desktop = true, Brightness brightness = Brightness.light}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, body) => UiScale(
    touch: !desktop,
    child: TapThemeScope(
      brightness: brightness,
      child: DefaultTextStyle.merge(
        style: const TextStyle(fontFamily: testSans),
        child: FloatHost(child: body!),
      ),
    ),
  ),
  home: Scaffold(body: Center(child: child)),
);

void main() {
  setUp(clearTeamModelCaches);

  group('上下文实际大小与分母优先级', () {
    test('模型与会话 JSON 正确解析 contextWindow', () {
      final session = Session.fromJson({
        'id': 's1',
        'projectId': 'p1',
        'agent': 'claude',
        'title': '',
        'name': '测试',
        'status': 'running',
        'createdAt': 1,
        'contextWindow': 500000,
      });
      expect(session.contextWindow, 500000);

      final models = AgentModels.fromJson({
        'models': [
          {'id': 'claude-opus-4-6', 'name': 'Opus 4.6', 'contextWindow': 1000000},
        ],
        'defaults': {'model': 'claude-opus-4-6', 'contextWindow': 1000000},
      });
      expect(models.models.single.contextWindow, 1000000);
      expect(models.defaults?.contextWindow, 1000000);
    });

    test('Claude Code 分子取 current_usage 合计而非累计 total_input_tokens', () {
      final line = {
        'at': 1000,
        'model': {'id': 'claude-opus-4-6'},
        'context_window': {
          'context_window_size': 1000000,
          'total_input_tokens': 820000,
          'used_percentage': 15,
          'current_usage': {
            'cache_read_input_tokens': 140000,
            'cache_creation_input_tokens': 10000,
            'input_tokens': 2000,
          },
        },
      };
      final detail = contextDetail(line);
      expect(detail, isNotNull);
      expect(detail!.tokens, 152000);
      expect(detail.window, 1000000);
      expect(detail.percent, 15);
      expect(detail.parts?.cacheRead, 140000);
      expect(detail.parts?.cacheWrite, 10000);
      expect(detail.parts?.input, 2000);
    });

    test('Antigravity 保留 total_input_tokens 作为分子', () {
      final line = {
        'at': 1000,
        'product': 'antigravity',
        'context_window': {'context_window_size': 1000000, 'total_input_tokens': 185000, 'used_percentage': 19},
      };
      final detail = contextDetail(line);
      expect(detail, isNotNull);
      expect(detail!.tokens, 185000);
      expect(detail.window, 1000000);
      expect(detail.percent, 19);
    });

    test('四级分母优先级：单会话设定 > statusLine/记录 > 模型目录 > 模型名兜底，并同步重算百分比', () {
      const models = AgentModels(
        models: [AgentModel(id: 'gpt-5-codex', name: 'GPT-5 Codex', contextWindow: 272000)],
        defaults: AgentDefaults(model: 'gpt-5-codex', contextWindow: 272000),
      );
      final status = CliStatus(
        model: 'gpt-5-codex',
        contextTokens: 152000,
        contextUsage: ContextParts(input: 10000, cacheRead: 140000, cacheWrite: 2000, output: 0),
      );

      // 无 statusLine 视窗大小时，第 3 级取模型目录的 272K。
      final fromCatalog = contextDetailFor(status: status, models: models);
      expect(fromCatalog!.window, 272000);
      expect(fromCatalog.tokens, 152000);
      expect(fromCatalog.percent, 56);

      // 有单会话设定 500K 时，第 1 级覆盖模型目录与 statusLine，并重算百分比 152K/500K = 30%。
      final line = {
        'at': 1000,
        'model': {'id': 'claude-opus-4-6'},
        'context_window': {
          'context_window_size': 1000000,
          'used_percentage': 15,
          'current_usage': {
            'cache_read_input_tokens': 140000,
            'cache_creation_input_tokens': 10000,
            'input_tokens': 2000,
          },
        },
      };
      final overridden = contextDetailFor(line: line, staleLine: line, sessionContextWindow: 500000, models: models);
      expect(overridden!.window, 500000);
      expect(overridden.tokens, 152000);
      expect(overridden.percent, 30);

      // 第 4 级兜底：opus-4-6 / opus-5 / 1M 为 1M，其他小用量默认 200K。
      final opusStatus = CliStatus(model: 'claude-opus-4-6', contextTokens: 152000);
      expect(contextDetail(null, opusStatus)!.window, 1000000);
      final sonnetStatus = CliStatus(model: 'claude-sonnet-4-5', contextTokens: 52000);
      expect(contextDetail(null, sonnetStatus)!.window, 200000);
    });
  });

  group('单会话、默认与新会话上下文上限', () {
    test('startArgs 为 Codex 与 Claude Code 附带上下文上限启动参数', () {
      expect(
        startArgs('codex', const StartOptions(contextWindow: 500000)),
        containsAllInOrder(['-c', 'model_context_window=500000']),
      );
      expect(
        startArgs('claude', const StartOptions(contextWindow: 500000)),
        containsAllInOrder(['--autocompact', '500000']),
      );
      const base = StartOptions(contextWindow: 500000);
      expect(base.apply(const StartPatch(clearContextWindow: true)).contextWindow, isNull);
    });

    test('withTomlTopInt 写入不带引号的顶层整数并支持清空', () {
      final written = withTomlTopInt('model = "gpt-5"\n', 'model_context_window', 500000);
      expect(written, contains('model_context_window = 500000'));
      expect(written, isNot(contains('"500000"')));
      expect(tomlTop(written, 'model_context_window'), '500000');

      final cleared = withTomlTopInt(written, 'model_context_window', null);
      expect(cleared, isNot(contains('model_context_window')));
    });

    test('Prefs 持久化单会话与 Agent 默认上下文上限', () {
      final prefs = Prefs.memory();
      prefs.setSessionContextWindow('s1', 500000);
      prefs.setAgentDefaultContextWindow('agy', 1000000);
      expect(prefs.sessionContextWindow('s1'), 500000);
      expect(prefs.agentDefaultContextWindow('agy'), 1000000);

      prefs.setSessionContextWindow('s1', null);
      prefs.setAgentDefaultContextWindow('agy', null);
      expect(prefs.sessionContextWindow('s1'), isNull);
      expect(prefs.agentDefaultContextWindow('agy'), isNull);
    });

    testWidgets('CodexModelPage 选择默认上下文上限后写入整数 model_context_window', (tester) async {
      var content = 'model = "gpt-5"\n';
      var rev = 1;
      final doc = ConfigDoc(
        DocSource(
          load: () async => AgentFileOpened(path: '/tmp/config.toml', exists: true, content: content, etag: 'v$rev'),
          save: (next, _) async {
            content = next;
            return 'v${++rev}';
          },
        ),
      );
      await tester.pumpWidget(
        _app(
          SingleChildScrollView(
            child: SizedBox(width: 520, child: CodexModelPage(doc: doc)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('默认上下文上限'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel(RegExp('默认上下文上限')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('500K'));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(content, contains('model_context_window = 500000'));
    });

    testWidgets('ClaudeModelPage 选择 200K 与 1M 同步更新 tapCodeContextWindow 与 CLAUDE_CODE_DISABLE_1M_CONTEXT', (
      tester,
    ) async {
      var content = '{}';
      var rev = 1;
      final doc = ConfigDoc(
        DocSource(
          load: () async => AgentFileOpened(path: '/tmp/settings.json', exists: true, content: content, etag: 'v$rev'),
          save: (next, _) async {
            content = next;
            return 'v${++rev}';
          },
        ),
      );
      await tester.pumpWidget(
        _app(
          SingleChildScrollView(
            child: SizedBox(width: 520, child: ClaudeModelPage(doc: doc)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.bySemanticsLabel(RegExp('默认上下文上限')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('200K'));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      var saved = jsonDecode(content) as Map<String, dynamic>;
      expect(saved['tapCodeContextWindow'], 200000);
      expect((saved['env'] as Map)['CLAUDE_CODE_DISABLE_1M_CONTEXT'], '1');

      await tester.tap(find.bySemanticsLabel(RegExp('默认上下文上限')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('1M'));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      saved = jsonDecode(content) as Map<String, dynamic>;
      expect(saved['tapCodeContextWindow'], 1000000);
      expect((saved['env'] as Map?)?['CLAUDE_CODE_DISABLE_1M_CONTEXT'], isNull);
    });

    testWidgets('ContextPanel 分段切换上下文上限回调与一体式布局', (tester) async {
      int? picked = -1;
      final detail = ContextDetail(
        percent: 15,
        tokens: 152000,
        window: 1000000,
        parts: ContextParts(cacheRead: 140000, cacheWrite: 10000, input: 2000, output: 0),
      );
      await tester.pumpWidget(
        _app(
          SizedBox(
            width: 304,
            child: ContextPanel(
              detail: detail,
              agent: 'claude',
              canAct: true,
              nativeWindow: 1000000,
              sessionContextWindow: null,
              onSetContextWindow: (value) => picked = value,
              onCompact: () {},
              onDetails: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('会话上下文'), findsOneWidget);
      expect(find.text('152k / 1M'), findsOneWidget);
      expect(find.text('剩余可用'), findsOneWidget);
      expect(find.text('当前会话上下文上限'), findsOneWidget);
      expect(find.text('自动 1M'), findsOneWidget);
      expect(find.text('/compact'), findsOneWidget);
      // 一體式浮層不包含內層 BentoCard 框中框。
      expect(find.byType(BentoCard), findsNothing);

      await tester.tap(find.byKey(const ValueKey('context-limit-500000')));
      await tester.pump();
      expect(picked, 500000);
      expect(find.text('达到此上限时，Antigravity 会自动压缩对话。'), findsNothing);

      // Antigravity 會話顯示壓縮作用說明，版面維持一體式無內層卡片。
      await tester.pumpWidget(
        _app(
          SizedBox(
            width: 304,
            child: ContextPanel(
              detail: detail,
              agent: 'agy',
              canAct: true,
              nativeWindow: 512000,
              sessionContextWindow: 200000,
              onSetContextWindow: (value) => picked = value,
              onCompact: () {},
              onDetails: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('达到此上限时，Antigravity 会自动压缩对话。'), findsOneWidget);
      expect(find.byType(BentoCard), findsNothing);
    });

    test('团队成员与临时统筹为 Antigravity 传递显式或默认上下文上限', () {
      const explicitMember = TeamDraftMember(
        displayName: '后端成员',
        agent: 'agy',
        start: StartOptions(contextWindow: 500000),
      );
      expect(explicitMember.toJson()['contextWindow'], 500000);
      expect(explicitMember.toJson(defaultContextWindows: const {'agy': 200000})['contextWindow'], 500000);

      const defaultMember = TeamDraftMember(displayName: '架构师', agent: 'agy');
      expect(defaultMember.toJson().containsKey('contextWindow'), isFalse);
      expect(defaultMember.toJson(defaultContextWindows: const {'agy': 500000})['contextWindow'], 500000);

      const claudeMember = TeamDraftMember(displayName: '前端主力', agent: 'claude');
      expect(claudeMember.toJson(defaultContextWindows: const {'agy': 500000}).containsKey('contextWindow'), isFalse);

      final explicitLeave = leaderLeaveLaunchPayload(agent: 'agy', start: const StartOptions(contextWindow: 200000));
      expect(explicitLeave['contextWindow'], 200000);

      final fallbackLeave = leaderLeaveLaunchPayload(
        agent: 'agy',
        start: const StartOptions(),
        defaultContextWindows: const {'agy': 1000000},
      );
      expect(fallbackLeave['contextWindow'], 1000000);

      expect(
        leaderLeaveStartIntentKey(
          until: null,
          agent: 'agy',
          profileId: null,
          start: const StartOptions(contextWindow: 200000),
          noteText: '',
        ),
        isNot(
          leaderLeaveStartIntentKey(
            until: null,
            agent: 'agy',
            profileId: null,
            start: const StartOptions(contextWindow: 500000),
            noteText: '',
          ),
        ),
      );
    });

    testWidgets('NewSession 切换服务器后不兼容的非默认模型自动回落，并随 POST /sessions 带上 contextWindow', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final apiA = _DualServerApi('srv-a', ['claude-alpha']);
      final apiB = _DualServerApi('srv-b', ['claude-beta']);
      final spaceA = _DualSpace('local', '本机', apiA, [const Project(id: 'pa', name: '项目A', path: '/repo/a')]);
      final spaceB = _DualSpace('remote', '远端', apiB, [const Project(id: 'pb', name: '项目B', path: '/repo/b')]);
      final workspace = _DualWorkspace([spaceA, spaceB]);
      addTearDown(workspace.dispose);
      final prefs = Prefs.memory();

      await tester.pumpWidget(
        _app(
          SizedBox(
            width: 520,
            height: 680,
            child: NewSession(
              workspace: workspace,
              initialMode: NewSessionMode.create,
              initialProject: 'pa',
              initialAgent: 'claude',
              prefs: prefs,
              onOpen: (_) {},
              onCreated: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 在服务器 A 选定仅 A 有的模型 claude-alpha 以及 500K 上下文上限。
      await tester.tap(find.bySemanticsLabel(RegExp('^模型：')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('claude-alpha'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel(RegExp('^模型：')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('start-context-limit-500000')));
      await tester.pumpAndSettle();
      // 点击外部空白处收起模型选单后再点击项目列表。
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      // 切换到服务器 B 的项目：B 的模型目录不含 claude-alpha，应自动回落为默认模型。
      await tester.tap(find.textContaining('项目B'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('开始会话'));
      await tester.pumpAndSettle();

      expect(apiB.posts, isNotEmpty);
      final createdBody = apiB.posts.last.$2 as Map<String, dynamic>;
      expect(createdBody['projectId'], 'pb');
      expect(createdBody['contextWindow'], 500000);
      final args = (createdBody['args'] as List).cast<String>();
      expect(args, isNot(contains('claude-alpha')));
      expect(args, containsAllInOrder(['--autocompact', '500000']));
    });
  });

  group('一体式双刻度零跳动状态浮层', () {
    test('limitTimeShare 按时间窗已流逝比例计算游标位置', () {
      const nowMs = 1700000000 * 1000;
      const fiveHour = Limit(kind: 'five_hour', usedPercent: 38, resetsAt: 1700000000 + 150 * 60, windowMinutes: 300);
      expect(limitTimeShare(fiveHour, nowMs), closeTo(0.5, 1e-6));

      const weekly = Limit(kind: 'seven_day', usedPercent: 64, resetsAt: 1700000000 + 5 * 86400, windowMinutes: 10080);
      expect(limitTimeShare(weekly, nowMs), closeTo(2 / 7, 1e-6));

      expect(limitTimeShare(fiveHour.restarted(), nowMs), isNull);
    });

    testWidgets('OverviewPanel 零跳动：/quota 延迟返回前后高度完全一致，并渲染双刻度游标与单行底栏', (tester) async {
      final completer = Completer<Map<String, dynamic>>();
      final api = _DelayedQuotaApi(completer);
      final space = _QuotaSpace(api);
      addTearDown(space.dispose);
      final fixedNow = DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000);

      final initialWindows = [
        const Pace(
          agent: 'claude',
          kind: 'five_hour',
          usedPercent: 38,
          resetsAt: 1700000000 + 2 * 3600 + 14 * 60,
          windowMinutes: 300,
          lasts: true,
          at: 1700000000 * 1000,
          spentUsd: 1.84,
        ),
        const Pace(
          agent: 'claude',
          kind: 'seven_day',
          usedPercent: 64,
          resetsAt: 1700000000 + 4 * 86400 + 6 * 3600,
          windowMinutes: 10080,
          runsOutAt: 1700000000 + 3 * 86400,
          lasts: false,
          at: 1700000000 * 1000,
          spentUsd: 24.10,
        ),
      ];

      await tester.pumpWidget(
        _app(
          SizedBox(
            width: 308,
            child: StatusPopover(
              name: '整体状况',
              width: 308,
              flush: true,
              open: true,
              onClose: () {},
              builder: (context, close) => OverviewPanel(
                space: space,
                agent: 'claude',
                limits: initialWindows,
                windows: initialWindows,
                sessions: const [
                  Session(
                    id: 's1',
                    projectId: 'p1',
                    agent: 'claude',
                    title: '',
                    name: 'A',
                    status: 'running',
                    createdAt: 1,
                    cli: CliState(state: 'busy', since: 1700000000000),
                  ),
                ],
                costUsd: 4.82,
                now: () => fixedNow,
                onSelect: (_) {},
                onUsage: () {},
              ),
              child: const SizedBox(width: 40, height: 24),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      final beforeHeight = tester.getSize(find.byType(OverviewPanel)).height;
      expect(find.byType(BentoCard), findsNothing);
      expect(find.text('Claude Code 额度'), findsOneWidget);
      expect(find.text('1 个工作中'), findsOneWidget);
      expect(find.text('5 小时窗口'), findsOneWidget);
      expect(find.text('本周窗口'), findsOneWidget);
      expect(find.text('低于时间进度（重置前用不完）'), findsOneWidget);
      expect(find.text('已花费 \$1.84'), findsOneWidget);
      expect(find.byKey(const ValueKey('bar-time-marker')), findsNWidgets(2));

      // 延迟返回的 /quota 到达后（即使更新花费数字），浮层高度必须严格零变化。
      completer.complete({
        'windows': [
          {
            'agent': 'claude',
            'kind': 'five_hour',
            'usedPercent': 38,
            'resetsAt': 1700000000 + 2 * 3600 + 14 * 60,
            'windowMinutes': 300,
            'lasts': true,
            'at': 1700000000 * 1000,
            'spentUsd': 2.15,
          },
          {
            'agent': 'claude',
            'kind': 'seven_day',
            'usedPercent': 64,
            'resetsAt': 1700000000 + 4 * 86400 + 6 * 3600,
            'windowMinutes': 10080,
            'runsOutAt': 1700000000 + 3 * 86400,
            'lasts': false,
            'at': 1700000000 * 1000,
            'spentUsd': 24.60,
          },
        ],
      });
      await tester.pumpAndSettle();

      final afterHeight = tester.getSize(find.byType(OverviewPanel)).height;
      expect(afterHeight, equals(beforeHeight));
      expect(find.text('已花费 \$2.15'), findsOneWidget);
    });

    testWidgets('MachinePanel 采用无框中框一体化布局', (tester) async {
      clearMachineHistory();
      await tester.pumpWidget(
        _app(
          SizedBox(
            width: 280,
            child: MachinePanel(
              label: '本机',
              machine: const MachineSummary(
                at: 1700000000000,
                cores: 8,
                cpu: 42,
                memory: (used: 12 * 1024 * 1024 * 1024, total: 32 * 1024 * 1024 * 1024),
              ),
              onDetail: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(BentoCard), findsNothing);
      expect(find.text('本机'), findsOneWidget);
      expect(find.text('8 核'), findsOneWidget);
      expect(find.text('CPU'), findsOneWidget);
      expect(find.text('内存'), findsOneWidget);
      expect(find.text('各会话的占用'), findsOneWidget);
    });
  });

  group('上下文上限设定边界与回归', () {
    test('[O1] Claude Code /clear 无 current_usage 且 used_percentage=0 时分子为 0，sonnet-5 兜底 1M', () {
      final cleared = contextDetail({
        'at': 1000,
        'model': {'id': 'claude-opus-4-6'},
        'context_window': {'context_window_size': 1000000, 'total_input_tokens': 820000, 'used_percentage': 0},
      });
      expect(cleared, isNotNull);
      expect(cleared!.tokens, 0);
      expect(cleared.percent, 0);

      final sonnet5 = CliStatus(model: 'claude-sonnet-5', contextTokens: 120000);
      expect(contextDetail(null, sonnet5)!.window, 1000000);
    });

    test('resolveLaunchContextWindow 为 Claude 默认上下文上限注入 --autocompact，手动已写时不重复注入', () {
      const models = AgentModels(
        models: [AgentModel(id: 'claude-opus-4-6', name: 'Opus 4.6', contextWindow: 1000000)],
        defaults: AgentDefaults(model: 'claude-opus-4-6', contextWindow: 500000),
      );
      final auto = resolveLaunchContextWindow(agent: 'claude', start: const StartOptions(), models: models);
      expect(auto.contextWindow, 500000);
      expect(startArgs('claude', auto.start), containsAllInOrder(['--autocompact', '500000']));

      // 手动启动参数已有 --autocompact 时保留 contextWindow 统计分母，不重复拼装 --autocompact。
      final manual = resolveLaunchContextWindow(
        agent: 'claude',
        start: const StartOptions(),
        extraArgs: const ['--autocompact', '300000'],
        models: models,
      );
      expect(manual.contextWindow, 500000);
      expect(startArgs('claude', manual.start), isNot(contains('--autocompact')));
    });

    testWidgets('[O2] CodexModelPage 读取含下划线的 TOML 整数 500_000 正确显示 500K', (tester) async {
      var content = 'model = "gpt-5"\nmodel_context_window = 500_000\n';
      final doc = ConfigDoc(
        DocSource(
          load: () async => AgentFileOpened(path: '/tmp/config.toml', exists: true, content: content, etag: 'v1'),
          save: (next, _) async {
            content = next;
            return 'v2';
          },
        ),
      );
      await tester.pumpWidget(
        _app(
          SingleChildScrollView(
            child: SizedBox(width: 520, child: CodexModelPage(doc: doc)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('500K'), findsOneWidget);
    });

    testWidgets('NewSession 使用 Claude 模型目录 defaults.contextWindow 并在旧内核同步写入 Prefs，且保存设定后清缓存', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final api = _DualServerApi('srv-claude', ['claude-opus-4-6'], defaultContextWindow: 500000);
      final space = _DualSpace('local', '本机', api, [const Project(id: 'p1', name: '项目A', path: '/repo/a')]);
      final workspace = _DualWorkspace([space]);
      addTearDown(workspace.dispose);
      final prefs = Prefs.memory();

      await tester.pumpWidget(
        _app(
          SizedBox(
            width: 520,
            height: 680,
            child: NewSession(
              workspace: workspace,
              initialMode: NewSessionMode.create,
              initialProject: 'p1',
              initialAgent: 'claude',
              prefs: prefs,
              onOpen: (_) {},
              onCreated: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 不手动选择上下文上限，直接点开始会话，应自动带入 Claude defaults.contextWindow = 500000。
      await tester.tap(find.text('开始会话'));
      await tester.pumpAndSettle();

      expect(api.posts, isNotEmpty);
      final body = api.posts.last.$2 as Map<String, dynamic>;
      expect(body['contextWindow'], 500000);
      expect((body['args'] as List).cast<String>(), containsAllInOrder(['--autocompact', '500000']));
      // 舊內核未宣告 sessionContextWindow 時同步寫入本機偏好。
      expect(prefs.sessionContextWindow('s-srv-claude'), 500000);

      // ClaudeModelPage 修改預設上下文上限後清理團隊與草稿模型快取。
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      ensureTeamModels(space, 'claude', () {});
      await tester.pumpAndSettle();
      expect(teamModelsOf(space, 'claude'), isNotNull);

      var settings = '{}';
      final doc = ConfigDoc(
        DocSource(
          load: () async => AgentFileOpened(path: '/tmp/settings.json', exists: true, content: settings, etag: 'v1'),
          save: (next, _) async {
            settings = next;
            return 'v2';
          },
        ),
      );
      await tester.pumpWidget(
        _app(
          SingleChildScrollView(
            child: SizedBox(width: 520, child: ClaudeModelPage(doc: doc)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel(RegExp('默认上下文上限')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('1M'));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(teamModelsOf(space, 'claude'), isNull);
    });

    testWidgets('直角主题 (--radius-sm: 0) 下 ContextPanel 与 ContextWindowMenuFooter 无负圆角崩溃且包含 FocusTap', (tester) async {
      // innerRadius 在外圆角为 0 时安全归零，不产生负半径。
      expect(innerRadius(0, 2), 0);
      expect(innerRadius(0, 1.5), 0);

      final detail = ContextDetail(
        percent: 25,
        tokens: 50000,
        window: 200000,
        parts: ContextParts(cacheRead: 40000, cacheWrite: 5000, input: 5000, output: 0),
      );
      await tester.pumpWidget(
        _app(
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 304,
                child: ContextPanel(
                  detail: detail,
                  agent: 'claude',
                  canAct: true,
                  nativeWindow: 200000,
                  sessionContextWindow: 500000,
                  onSetContextWindow: (_) {},
                  onCompact: () {},
                  onDetails: () {},
                ),
              ),
              SizedBox(width: 260, child: ContextWindowMenuFooter(value: 500000, onChanged: (_) {})),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: find.byType(ContextWindowMenuFooter), matching: find.byType(FocusTap)),
        findsNWidgets(4),
      );
    });

    testWidgets('[S3] SegmentedBar(reserveMarkerSpace: true) 在有无时间游标时高度严格一致，OverviewPanel 出现游标前后高度差为 0', (
      tester,
    ) async {
      await tester.pumpWidget(
        _app(
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                key: const ValueKey('bar-no-marker'),
                width: 240,
                child: SegmentedBar(
                  segments: const [BarSegment(key: 'u', value: 40, color: Color(0xFF3366FF))],
                  total: 100,
                  height: 6.5,
                  reserveMarkerSpace: true,
                ),
              ),
              SizedBox(
                key: const ValueKey('bar-with-marker'),
                width: 240,
                child: SegmentedBar(
                  segments: const [BarSegment(key: 'u', value: 40, color: Color(0xFF3366FF))],
                  total: 100,
                  height: 6.5,
                  markerRatio: 0.5,
                  reserveMarkerSpace: true,
                ),
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.getSize(find.byKey(const ValueKey('bar-no-marker'))).height,
        equals(tester.getSize(find.byKey(const ValueKey('bar-with-marker'))).height),
      );

      // 首帧自定义时间窗无 windowMinutes（尚无游标），/quota 补回 startsAt 后出现游标，浮层高度必须 0 变化。
      final completer = Completer<Map<String, dynamic>>();
      final api = _DelayedQuotaApi(completer);
      final space = _QuotaSpace(api);
      addTearDown(space.dispose);
      final fixedNow = DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000);
      const customInitial = [
        Pace(
          agent: 'claude',
          kind: 'custom_burst',
          usedPercent: 30,
          resetsAt: 1700000000 + 3600,
          lasts: true,
          at: 1700000000 * 1000,
        ),
      ];
      await tester.pumpWidget(
        _app(
          SizedBox(
            width: 308,
            child: OverviewPanel(
              space: space,
              agent: 'claude',
              limits: customInitial,
              windows: customInitial,
              sessions: const [],
              costUsd: 1.0,
              now: () => fixedNow,
              onSelect: (_) {},
              onUsage: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final hBefore = tester.getSize(find.byType(OverviewPanel)).height;
      expect(find.byKey(const ValueKey('bar-time-marker')), findsNothing);

      completer.complete({
        'windows': [
          {
            'agent': 'claude',
            'kind': 'custom_burst',
            'usedPercent': 30,
            'startsAt': 1700000000 - 3600,
            'resetsAt': 1700000000 + 3600,
            'lasts': true,
            'at': 1700000000 * 1000,
            'spentUsd': 0.85,
          },
        ],
      });
      await tester.pumpAndSettle();
      final hAfter = tester.getSize(find.byType(OverviewPanel)).height;
      expect(find.byKey(const ValueKey('bar-time-marker')), findsOneWidget);
      expect(hAfter, equals(hBefore));
    });

    testWidgets('SessionScreen PUT /context-window 携带 page/ownerKey 与 40s 超时、无输入权禁用、排定重连取消后清除覆写', (tester) async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var mine = true;
      var authed = false;
      final server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
      addTearDown(() => tester.runAsync(() => server.close(force: true)));
      WebSocket? activeSocket;
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        activeSocket = socket;
        socket.listen((data) {
          if (data is! String) return;
          final msg = jsonDecode(data) as Map<String, dynamic>;
          if (msg['type'] == 'auth') {
            socket
              ..add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'att-1', 'latest': 1}))
              ..add(jsonEncode({'type': 'size', 'cols': 80, 'rows': 24}))
              ..add(jsonEncode({'type': 'control', 'mine': mine, 'occupied': true}))
              ..add(jsonEncode({'type': 'status', 'status': 'running'}));
            authed = true;
          }
        });
      });

      final putCalls = <({String path, Object? body, Duration wait})>[];
      var nextPutResponse = <String, dynamic>{
        'ok': true,
        'reconnected': false,
        'pendingReconnect': true,
        'session': {
          'id': 's1',
          'projectId': 'p1',
          'title': '测试会话',
          'agent': 'claude',
          'createdAt': 1,
          'status': 'running',
        },
      };
      ApiError? putError;

      final api = _SessionContextApi(
        'http://127.0.0.1:${server.port}',
        onPutWithin: (path, body, wait) async {
          putCalls.add((path: path, body: body, wait: wait));
          if (putError != null) throw putError;
          return nextPutResponse;
        },
      );
      final space = _SessionContextSpace('http://127.0.0.1:${server.port}', api);
      addTearDown(space.dispose);
      final prefs = Prefs.memory();

      Session makeSession({SessionReconnect? reconnect, int? contextWindow}) => Session(
        id: 's1',
        projectId: 'p1',
        title: '测试会话',
        agent: 'claude',
        createdAt: 1,
        status: 'running',
        cli: const CliState(state: 'busy', since: 1),
        reconnect: reconnect,
        contextWindow: contextWindow,
      );

      final sessionNotifier = ValueNotifier<Session>(makeSession());
      addTearDown(sessionNotifier.dispose);

      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans),
          builder: (context, child) => ViewPrefs(
            data: const ViewPrefsData(uiSize: 14, chatSize: 15, enterSends: true, keybar: false, mascots: false),
            child: UiScale(
              touch: false,
              child: TapThemeScope(
                brightness: Brightness.light,
                child: DefaultTextStyle.merge(
                  style: const TextStyle(fontFamily: testSans),
                  child: FloatHost(child: child!),
                ),
              ),
            ),
          ),
          home: ValueListenableBuilder<Session>(
            valueListenable: sessionNotifier,
            builder: (context, session, _) => SessionScreen(
              key: const ValueKey('s1'),
              space: space,
              session: session,
              now: 10,
              waiting: 0,
              visible: true,
              prefs: prefs,
              onMissing: (_) {},
              onMenu: () {},
            ),
          ),
        ),
      );

      // 等 WebSocket 连上取得输入权且上下文圈出现。
      for (var i = 0; i < 80 && (!authed || find.bySemanticsLabel(RegExp('^上下文已用')).evaluate().isEmpty); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump();
      expect(authed, isTrue);
      expect(find.bySemanticsLabel(RegExp('^上下文已用')), findsOneWidget);

      // 打开上下文浮层并点击 500K -> 应经 putWithin(reconnectWait) 送出 page 与 ownerKey。
      await tester.tap(find.bySemanticsLabel(RegExp('^上下文已用')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.byKey(const ValueKey('context-limit-500000')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(putCalls, hasLength(1));
      expect(putCalls.single.path, '/sessions/s1/context-window');
      expect(putCalls.single.wait, reconnectWait);
      final reqBody = putCalls.single.body as Map<String, dynamic>;
      expect(reqBody['contextWindow'], 500000);
      expect(reqBody['applyCli'], true);
      expect(reqBody['page'], isA<String>());
      expect((reqBody['page'] as String).isNotEmpty, isTrue);
      // 排定重连期间显示 152k / 500k。
      expect(find.text('152k / 500k'), findsOneWidget);

      // 模擬後端推送排定重連後使用者取消重連（pending 從 true 變 false），樂觀覆寫應清除回 1M，且可再次點擊 500K。
      sessionNotifier.value = makeSession(reconnect: const SessionReconnect(pending: true));
      await tester.pump();
      expect(find.text('152k / 500k'), findsOneWidget);

      sessionNotifier.value = makeSession(reconnect: null);
      await tester.pump();
      expect(find.text('152k / 1M'), findsOneWidget);

      // 验证收到 409 input_control_required 时回退覆写并给出输入权提示。
      putError = const ApiError('输入在另一台设备上', 409, {'code': 'input_control_required'});
      await tester.tap(find.byKey(const ValueKey('context-limit-500000')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(putCalls, hasLength(2));
      expect(find.text('152k / 1M'), findsOneWidget);
      expect(find.textContaining('切换到这台输入'), findsOneWidget);

      // 當連線轉為唯讀分頁（mine = false）時，分段控制禁用，再次點擊 500K 不送出請求。
      putError = null;
      mine = false;
      activeSocket?.add(jsonEncode({'type': 'control', 'mine': false, 'occupied': true}));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      await tester.tap(find.byKey(const ValueKey('context-limit-500000')));
      await tester.pump();
      expect(putCalls, hasLength(2));
      clearDraftCaches();
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() => server.close(force: true));
      await tester.pump(const Duration(seconds: 11));
    });
  });
}

class _SessionContextApi extends Api {
  _SessionContextApi(String address, {required this.onPutWithin}) : super(address, 't');

  final Future<Map<String, dynamic>> Function(String path, Object? body, Duration wait) onPutWithin;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (path.startsWith('/sessions/s1/transcript')) {
      return {
        'available': true,
        'agentSessionId': 'c1',
        'start': 0,
        'cursor': 2,
        'size': 2,
        'statusLine': {
          'at': DateTime.now().millisecondsSinceEpoch,
          'model': {'id': 'claude-opus-4-6'},
          'context_window': {
            'context_window_size': 1000000,
            'used_percentage': 15,
            'current_usage': {
              'cache_read_input_tokens': 140000,
              'cache_creation_input_tokens': 10000,
              'input_tokens': 2000,
            },
          },
        },
        'events': [
          {'kind': 'user', 'uuid': 'u1', 'at': 1000, 'text': '你好'},
          {'kind': 'assistant', 'uuid': 'a1', 'at': 2000, 'text': '已收到'},
        ],
      } as T;
    }
    if (path.contains('/commands')) return {'commands': const <Object?>[]} as T;
    if (path.contains('/git')) return {'repo': false} as T;
    if (path.contains('/models')) return {'models': const <Object?>[]} as T;
    if (path == '/quota') return {'windows': const <Object?>[]} as T;
    return <String, dynamic>{} as T;
  }

  @override
  Future<T> putWithin<T>(String path, Object? body, Duration wait) async => await onPutWithin(path, body, wait) as T;
}

class _SessionContextSpace extends ServerSpace {
  _SessionContextSpace(String address, this.fake)
    : super(Server(id: 'local', name: '本机', address: address, token: 't')) {
    projects = const [Project(id: 'p1', name: 'web-app', path: '/srv/web-app')];
    capabilities = {'sessionContextWindow': true};
  }

  final _SessionContextApi fake;

  @override
  Api get api => fake;
}
