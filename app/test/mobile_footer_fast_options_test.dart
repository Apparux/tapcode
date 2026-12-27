// 前端行為測試：
// - 看守 awaitingInstruction 文案與非嚴重警示色
// - 手機端對話單輪收尾列（完成時刻／用時／花費／改動行數與窄螢幕自動換行無溢位）
// - Codex 模型選單快速模式開關與「新会话」彈窗啟動選項
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/cli/codex_options.dart';
import 'package:tap_code/cli/codex_session.dart';
import 'package:tap_code/cli/index.dart' show StartOptions;
import 'package:tap_code/cli/session.dart';
import 'package:tap_code/logic/cli_menu.dart';
import 'package:tap_code/logic/new_draft.dart' show StartMenus;
import 'package:tap_code/logic/new_session.dart' show launchArgs;
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_pending.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/new_session.dart';
import 'package:tap_code/pages/session/turn_outcome.dart' show TrailingWrap;
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/team/team_member_options.dart' show clearTeamModelCaches;
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/option_menu.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'conversation_test.dart' show Fixed;
import 'flutter_test_config.dart' show testSans;
import 'test_now.dart';

class _FakeDriver extends SessionDriver {
  _FakeDriver({List<String>? screenLines}) : _screen = screenLines ?? const ['gpt-5.4 medium Fast · /work/app'];

  List<String> _screen;
  final sent = <String>[];
  final notices = <String>[];
  final flashes = <String>[];
  final remembered = <OptionOverride>[];
  final menusOpened = <String>[];

  @override
  void run(String command) => sent.add('run:$command');

  @override
  Future<bool> send(String command) async {
    sent.add(command);
    if (command == '/fast') {
      final wasFast = _screen.any((line) => line.contains('Fast'));
      _screen = [wasFast ? 'gpt-5.4 medium · /work/app' : 'gpt-5.4 medium Fast · /work/app'];
    }
    return true;
  }

  @override
  void drive(String command, MenuItem? Function(CliMenu menu) pick, bool sessionOnly) {}

  @override
  void menu(String command) => menusOpened.add(command);

  @override
  Future<void> keys(String data) async {}

  @override
  List<String> screen() => _screen;

  @override
  bool get sessionOnly => true;

  @override
  void remember(OptionOverride patch, {bool clearModeText = false}) => remembered.add(patch);

  @override
  void notice(String text) => notices.add(text);

  @override
  void flash(String text) => flashes.add(text);

  @override
  void settle() {}

  @override
  Future<void> reconnectWith({String? model, String? effort}) async {}
}

class _NewSessionApi extends Api {
  _NewSessionApi() : super('http://fake-b18');

  final requests = <(String, String, Object?)>[];
  Map<String, dynamic> codexModelsJson = {
    'models': [
      {
        'id': 'gpt-5.4',
        'name': 'GPT-5.4',
        'description': '通用主力模型',
        'efforts': [
          {'id': 'low', 'description': '低'},
          {'id': 'medium', 'description': '中'},
          {'id': 'high', 'description': '高'},
        ],
        'defaultEffort': 'medium',
      },
      {
        'id': 'gpt-5.4-mini',
        'name': 'GPT-5.4 Mini',
        'description': '轻量模型',
        'efforts': [
          {'id': 'low', 'description': '低'},
          {'id': 'medium', 'description': '中'},
        ],
        'defaultEffort': 'low',
      },
    ],
    'defaults': {'model': 'gpt-5.4'},
  };

  Map<String, dynamic> claudeModelsJson = {
    'models': [
      {'id': 'default', 'name': '默认模型', 'description': 'Opus 5.5'},
      {'id': 'sonnet', 'name': 'Sonnet', 'description': 'Sonnet 5.5'},
      {'id': 'opus', 'name': 'Opus', 'description': 'Opus 5.5'},
    ],
  };

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    requests.add(('GET', path, null));
    if (path == '/agents/codex/models') {
      return jsonDecode(jsonEncode(codexModelsJson)) as T;
    }
    if (path == '/agents/claude/models') {
      return jsonDecode(jsonEncode(claudeModelsJson)) as T;
    }
    if (path.endsWith('/worktree/bases')) {
      return jsonDecode(jsonEncode({'repo': false, 'commits': false, 'branch': '', 'branches': const <String>[]})) as T;
    }
    return <String, dynamic>{} as T;
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    requests.add(('POST', path, body));
    if (path == '/sessions') {
      final map = (body! as Map).cast<String, Object?>();
      return jsonDecode(
        jsonEncode({
          'id': 'sess-b18-1',
          'projectId': map['projectId'],
          'title': '',
          'agent': map['agent'],
          'createdAt': testNow,
          'status': 'running',
        }),
      ) as T;
    }
    return <String, dynamic>{} as T;
  }
}

class _FakeSpace extends ServerSpace {
  _FakeSpace(this.fake, {required String id, required String name})
    : super(Server(id: id, name: name, address: 'http://fake-$id', token: 't'));

  final _NewSessionApi fake;

  @override
  Api get api => fake;
}

class _FakeWorkspace extends Workspace {
  _FakeWorkspace() : super(Servers(MemoryStore())) {
    space
      ..projects = [
        Project.fromJson({'id': 'p1', 'name': 'tap-app', 'path': '/srv/tap-app'}),
      ]
      ..agents = [
        {
          'id': 'claude',
          'name': 'Claude Code',
          'available': true,
          'executable': '/usr/bin/claude',
          'defaultProfile': 'prof-default',
          'profiles': [
            {'id': 'prof-default', 'name': '官方默认', 'model': 'opus'},
            {'id': 'prof-relay', 'name': '中转高速', 'model': 'sonnet', 'effort': 'high'},
          ],
        },
        {
          'id': 'codex',
          'name': 'Codex',
          'available': true,
          'executable': '/usr/bin/codex',
          'defaultProfile': 'cx-default',
          'profiles': [
            {'id': 'cx-default', 'name': '官方', 'mode': 'auto'},
            {'id': 'cx-proxy', 'name': '自建代理', 'mode': 'read-only'},
          ],
        },
        {'id': 'shell', 'name': '终端', 'available': true, 'executable': '/bin/bash'},
      ]
      ..capabilities = {'history': false};
    space.addListener(notifyListeners);
  }

  final api = _NewSessionApi();
  late final space = _FakeSpace(api, id: 's1', name: '本机');

  @override
  List<ServerSpace> get spaces => [space];

  @override
  List<Project> get projects => space.projects;
}

Widget _app(Widget child, {bool mobile = true, double textScale = 1.0}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, inner) => MediaQuery(
    data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
    child: UiScale(
      touch: mobile,
      child: TapThemeScope(brightness: Brightness.light, child: inner!),
    ),
  ),
  home: child,
);

void main() {
  setUp(clearTeamModelCaches);

  group('R52 看守 awaitingInstruction 狀態顯示', () {
    test('attentionTitle 與 teamCriticalAttentionKinds 符合契約（非嚴重色）', () {
      const att = TeamAttention(
        id: 'att_1',
        taskId: 'T677',
        attemptId: 'attempt_1',
        sessionId: 's_fe',
        kind: 'awaitingInstruction',
        since: 1700000000000,
        reason: '任务 T677：成员已汇报进度，正在等待统筹指示',
        actions: ['resend', 'remind', 'reassign', 'viewLastReply'],
      );
      expect(attentionTitle(att), '已汇报进度，等待指示');
      expect(teamCriticalAttentionKinds.contains('awaitingInstruction'), isFalse);
      expect(att.isCritical, isFalse);
      expect(attentionSummaryText(att), '已汇报进度，等待指示 · 任务 T677：成员已汇报进度，正在等待统筹指示');
    });

    test('team_pending 待處理清單在 reason 為空時使用 awaitingInstruction 專屬標題', () {
      final summary = TeamSummary.fromJson({
        'id': 'team_1',
        'name': '开发组',
        'projectId': 'p_1',
        'status': 'active',
        'createdAt': testNow - 10000,
        'updatedAt': testNow,
        'members': [
          {
            'sessionId': 's_lead',
            'displayName': '统筹',
            'role': 'leader',
            'agent': 'claude',
            'status': 'running',
            'liveState': 'working',
            'sortOrder': 0,
          },
          {
            'sessionId': 's_fe',
            'displayName': '前端主力',
            'role': 'member',
            'agent': 'claude',
            'status': 'running',
            'liveState': 'idle',
            'sortOrder': 1,
            'attention': {
              'id': 'att_1',
              'taskId': 'T677',
              'attemptId': 'attempt_1',
              'sessionId': 's_fe',
              'kind': 'awaitingInstruction',
              'since': testNow - 60000,
              'reason': '',
              'actions': ['resend', 'remind', 'reassign', 'viewLastReply'],
            },
          },
        ],
      });
      final task = TeamTask.fromJson({
        'id': 'T677',
        'title': '等待指示测试',
        'assigneeSessionId': 's_fe',
        'status': 'running',
        'createdAt': testNow - 120000,
        'updatedAt': testNow - 60000,
        'attention': {
          'id': 'att_1',
          'taskId': 'T677',
          'attemptId': 'attempt_1',
          'sessionId': 's_fe',
          'kind': 'awaitingInstruction',
          'since': testNow - 60000,
          'reason': '',
          'actions': ['resend', 'remind', 'reassign', 'viewLastReply'],
        },
      });
      final items = teamPendingItems(summary: summary, events: const [], tasks: {'T677': task}, watchdogEnabled: true);
      expect(items, hasLength(1));
      expect(items.first.kind, TeamPendingKind.watchdog);
      expect(items.first.summary, '已汇报进度，等待指示');
      expect(items.first.tone, TeamPendingTone.waiting);
    });
  });

  group('R53 手機端對話單輪收尾列補齊時間、花費與改動行數及自動換行', () {
    final fixedDay = DateTime(2026, 12, 14, 15, 30);
    int at(int hour, int minute, [int second = 0]) =>
        DateTime(2026, 12, 14, hour, minute, second).millisecondsSinceEpoch;

    List<TranscriptEvent> turnWithDiff() => [
      UserEvent(uuid: 'u1', at: at(9, 41), text: '调整移动端收尾列'),
      ToolEvent(uuid: 't1', at: at(9, 41, 2), id: 'e1', name: 'Edit', summary: ''),
      ResultEvent(uuid: 'r1', at: at(9, 41, 5), id: 'e1', ok: true, text: 'ok', added: 18, removed: 5),
      AssistantEvent(uuid: 'a1', at: at(9, 41, 10), text: '已调整移动端单轮收尾列并补齐信息。', model: 'claude-opus-5-5'),
      TurnEvent(at: at(9, 41, 12), ms: 12000, cost: 0.08, tps: 54.6),
    ];

    testWidgets('390 寬手機端展示完成時刻、用時、花費（不含 tok/s）與可點擊的改動行數按鈕', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      String? openedChangesPrompt;
      await withClock(Clock.fixed(fixedDay), () async {
        await tester.pumpWidget(
          _app(
            Builder(
              builder: (context) => ColoredBox(
                color: TapTheme.colorsOf(context).bg,
                child: Conversation(
                  feed: Fixed(turnWithDiff()),
                  agent: 'claude',
                  live: false,
                  onMissing: (_) {},
                  onResult: (_) {},
                  onTurnChanges: (prompt) => openedChangesPrompt = prompt,
                  onFork: () async {},
                  onRewind: (_, _) {},
                ),
              ),
            ),
            mobile: true,
          ),
        );
        await tester.pumpAndSettle();

        // 提問的時間也是 09:41（寫在泡泡左邊）：只看收尾列裡的。
        final footer = find.byType(TrailingWrap);
        final finished = find.descendant(of: footer, matching: find.text('09:41'));
        expect(finished, findsOneWidget);
        // 步驟那一行也寫整輪的用時，這裡同樣只看收尾列裡的。
        final spent = find.descendant(of: footer, matching: find.text('12s'));
        expect(spent, findsOneWidget);
        expect(find.text(r'$0.08'), findsOneWidget);
        // 輸出速度留給點開後的統計小框，不直接出現在手機收尾列。
        expect(find.textContaining('tok/s'), findsNothing);

        final changesBtn = find.bySemanticsLabel('这一轮新增 18 行、删除 5 行，查看改动');
        expect(changesBtn, findsOneWidget);
        final files = find.descendant(of: footer, matching: find.text('+18 −5', findRichText: true));
        expect(files, findsOneWidget);

        // 確認順序：花費 -> 用時 -> 完成時刻
        final timeLeft = tester.getRect(finished).left;
        final msLeft = tester.getRect(spent).left;
        final costLeft = tester.getRect(find.text(r'$0.08')).left;
        expect(costLeft, lessThan(msLeft));
        expect(msLeft, lessThan(timeLeft));

        // 確認改動行數配色（新增成功綠、刪除危險紅）與無障礙點擊
        final c = TapTheme.colorsOf(tester.element(files));
        final colors = <String, Color?>{};
        tester.widget<RichText>(files).text.visitChildren((span) {
          if (span is TextSpan && span.text != null) colors[span.text!] = span.style?.color;
          return true;
        });
        expect((colors['+18'], colors['−5']), (c.success, c.destructive));

        expect(tester.getRect(changesBtn).height, greaterThanOrEqualTo(42));
        await tester.tap(changesBtn);
        await tester.pumpAndSettle();
        expect(openedChangesPrompt, 'u-u1');

        // 點開統計小框仍可見輸出速度（tok/s）
        final statsBtn = find.bySemanticsLabel(RegExp(r'^这一轮的用量：用时 12s，花费 \$0\.08'));
        expect(statsBtn, findsOneWidget);
        expect(tester.getRect(statsBtn).height, greaterThanOrEqualTo(42));
        await tester.tap(statsBtn);
        await tester.pumpAndSettle();
        expect(find.textContaining('tok/s'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    });

    testWidgets('320 極窄螢幕與放大字級下自動換行，無溢位且按鈕保持 42px 觸控高度', (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await withClock(Clock.fixed(fixedDay), () async {
        await tester.pumpWidget(
          _app(
            Builder(
              builder: (context) => ColoredBox(
                color: TapTheme.colorsOf(context).bg,
                child: Conversation(
                  feed: Fixed(turnWithDiff()),
                  agent: 'claude',
                  live: false,
                  onMissing: (_) {},
                  onResult: (_) {},
                  onTurnChanges: (_) {},
                  onFork: () async {},
                  onRewind: (_, _) {},
                ),
              ),
            ),
            mobile: true,
            textScale: 1.4,
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final replyLeft = tester.getRect(find.text('已调整移动端单轮收尾列并补齐信息。')).left;
        final copyRect = tester.getRect(find.bySemanticsLabel('复制这一轮的回复'));
        final statsRect = tester.getRect(find.bySemanticsLabel(RegExp(r'^这一轮的用量：')));
        final changesRect = tester.getRect(find.bySemanticsLabel('这一轮新增 18 行、删除 5 行，查看改动'));

        final filesRect = tester.getRect(find.text('+18 −5', findRichText: true));

        // 折行後每一行都從正文的左緣開始，操作按鈕在最後一行、靠右；每一段都有 42 高可以點。
        expect(filesRect.left, closeTo(replyLeft, 2.0));
        expect(copyRect.top, greaterThanOrEqualTo(statsRect.bottom - 1));
        expect(copyRect.top, greaterThanOrEqualTo(changesRect.bottom - 1));
        for (final rect in [statsRect, changesRect, copyRect]) {
          expect(rect.height, greaterThanOrEqualTo(42));
        }
        expect(changesRect.right, lessThanOrEqualTo(320));
      });
    });
  });

  group('R54A Codex 模型選單與啟動選項快速模式開關修復', () {
    const codexSession = CodexSession();
    const codexOptions = CodexOptions();

    AgentModels proxyCatalogWithoutSpeeds() => AgentModels.fromJson({
      'models': [
        {'id': 'gpt-5.4', 'name': 'GPT-5.4', 'description': '代理模型'},
        {'id': 'gpt-5.4-mini', 'name': 'GPT-5.4 Mini', 'description': '轻量代理模型'},
      ],
      'defaults': {'model': 'gpt-5.4'},
    });

    AgentModels officialCatalogWithSpeeds() => AgentModels.fromJson({
      'models': [
        {
          'id': 'gpt-5.4',
          'name': 'GPT-5.4',
          'description': '主力',
          'speeds': [
            {'id': 'fast', 'description': '1.5x faster, 2x credits'},
          ],
        },
        {'id': 'o3-mini', 'name': 'o3-mini', 'description': '仅标准速度'},
      ],
      'defaults': {'model': 'gpt-5.4'},
    });

    test('models 為空時不回傳 fallback，改打開含 FastToggle、sessionOnly、other 與 note 的選單', () async {
      final driver = _FakeDriver(screenLines: const ['gpt-5.4 medium · /work/app']);
      final loadingMenu = codexSession.models(
        driver,
        const SessionNow(
          list: null,
          model: 'GPT-5.4',
          name: 'GPT-5.4',
          override: OptionOverride(),
          fast: false,
          listFailed: false,
        ),
      );
      expect(loadingMenu.fallback, isNull);
      expect(loadingMenu.options, isEmpty);
      expect(loadingMenu.fast, isNotNull);
      expect(loadingMenu.sessionOnly, isTrue);
      expect(loadingMenu.other, '/model');
      expect(loadingMenu.note, contains('正在读取模型列表'));

      final failedMenu = codexSession.models(
        driver,
        const SessionNow(
          list: AgentModels(),
          model: 'GPT-5.4',
          name: 'GPT-5.4',
          override: OptionOverride(),
          fast: false,
          listFailed: true,
        ),
      );
      expect(failedMenu.fallback, isNull);
      expect(failedMenu.fast, isNotNull);
      expect(failedMenu.other, '/model');
      expect(failedMenu.note, contains('未能读取模型列表'));

      failedMenu.fast!.change(true);
      await Future<void>.delayed(Duration.zero);
      expect(driver.sent, ['/fast']);
      expect(driver.flashes, ['已开启快速模式']);
    });

    test('代理目錄無 service_tiers、未匹配模型或已開啟 fast 時均保留 FastToggle，僅明確不支援且未開啟時隱藏', () {
      final driver = _FakeDriver();

      // 1. 代理目錄所有模型均無 speeds → 顯示
      final proxyMenu = codexSession.models(
        driver,
        SessionNow(
          list: proxyCatalogWithoutSpeeds(),
          model: 'GPT-5.4',
          name: 'GPT-5.4',
          override: const OptionOverride(),
          status: CliStatus(model: 'gpt-5.4'),
        ),
      );
      expect(proxyMenu.fast, isNotNull);

      // 2. 有 speeds 元資料但當前自訂路由模型未匹配 (current == null) → 顯示
      final unmatchedMenu = codexSession.models(
        driver,
        SessionNow(
          list: officialCatalogWithSpeeds(),
          model: 'relay/gpt-5.4-custom',
          name: 'relay/gpt-5.4-custom',
          override: const OptionOverride(),
          status: CliStatus(model: 'relay/gpt-5.4-custom'),
        ),
      );
      expect(unmatchedMenu.fast, isNotNull);

      // 3. 明確不支援 fast 的模型，但目前 fast == true → 顯示（允許關閉）
      final alreadyFastMenu = codexSession.models(
        driver,
        SessionNow(
          list: officialCatalogWithSpeeds(),
          model: 'o3-mini',
          name: 'o3-mini',
          override: const OptionOverride(),
          status: CliStatus(model: 'o3-mini'),
          fast: true,
        ),
      );
      expect(alreadyFastMenu.fast, isNotNull);
      expect(alreadyFastMenu.fast!.checked, isTrue);

      // 4. 明確有 speeds 元資料、當前模型匹配且 speeds 為空、且 fast == false → 隱藏
      final unsupportedMenu = codexSession.models(
        driver,
        SessionNow(
          list: officialCatalogWithSpeeds(),
          model: 'o3-mini',
          name: 'o3-mini',
          override: const OptionOverride(),
          status: CliStatus(model: 'o3-mini'),
          fast: false,
        ),
      );
      expect(unsupportedMenu.fast, isNull);
    });

    test('CodexOptions.fastSupported 在代理目錄省略 service_tiers 時回傳 null，不禁用快速模式開關', () {
      final proxyList = proxyCatalogWithoutSpeeds();
      expect(codexOptions.fastSupported(proxyList, 'gpt-5.4'), isNull);
      expect(codexOptions.fastSupported(proxyList, 'default'), isNull);

      final menus = StartMenus(book: (_) => null, listOf: (_) => proxyList);
      final toggle = menus.speedToggle('codex', const StartOptions(model: 'gpt-5.4'));
      expect(toggle.disabled, isFalse);
      expect(toggle.title, isNot(contains('不支持快速模式')));

      final officialList = officialCatalogWithSpeeds();
      expect(codexOptions.fastSupported(officialList, 'gpt-5.4'), isTrue);
      expect(codexOptions.fastSupported(officialList, 'o3-mini'), isFalse);
    });

    testWidgets('空選項 OptionMenu 顯示快速模式開關與其他模型，且最頂端無多餘分隔線', (tester) async {
      var fastOn = false;
      await tester.pumpWidget(
        _app(
          StatefulBuilder(
            builder: (context, setState) => Center(
              child: OptionMenu(
                label: '模型',
                text: 'GPT-5.4',
                compact: true,
                options: const [],
                toggles: [
                  OptionToggle(
                    label: '快速模式',
                    checked: fastOn,
                    stay: true,
                    onChange: (on) => setState(() => fastOn = on),
                  ),
                ],
                actions: [OptionAction(label: '其他模型…', icon: TapIcon.squareTerminal, run: () {})],
                note: '正在读取模型列表…',
              ),
            ),
          ),
          mobile: false,
        ),
      );
      await tester.tap(find.text('GPT-5.4'));
      await tester.pumpAndSettle();

      expect(find.text('快速模式'), findsOneWidget);
      expect(find.text('其他模型…'), findsOneWidget);
      expect(find.text('正在读取模型列表…'), findsOneWidget);
      await tester.tap(find.text('快速模式'));
      await tester.pumpAndSettle();
      expect(fastOn, isTrue);
    });
  });

  group('R54B 「新会话」彈窗啟動選項補齊與命令預覽／建立會話參數傳遞', () {
    test('launchArgs 依序組裝繼續對話、CLI 啟動選項與自訂參數', () {
      expect(
        launchArgs(
          agent: 'codex',
          resume: false,
          extra: '--custom-flag',
          worktree: false,
          start: const StartOptions(mode: 'read-only', model: 'gpt-5.4', effort: 'high', speed: 'fast'),
        ),
        [
          '--sandbox',
          'read-only',
          '--ask-for-approval',
          'on-request',
          '-m',
          'gpt-5.4',
          '-c',
          'model_reasoning_effort="high"',
          '-c',
          'service_tier="fast"',
          '--custom-flag',
        ],
      );
      expect(
        launchArgs(
          agent: 'shell',
          resume: false,
          extra: '-l',
          worktree: false,
          start: const StartOptions(model: 'gpt-5.4', speed: 'fast'),
        ),
        ['-l'],
      );
    });

    testWidgets('「新会话」彈窗支援切換模型／思考強度／快速模式／配置，即時更新命令預覽並送出 args 與 profile，切終端隱藏選項', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final workspace = _FakeWorkspace();
      Session? created;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => Center(
              child: GestureDetector(
                onTap: () => showNewSession(
                  context,
                  workspace: workspace,
                  onCreated: (session) => created = session,
                  onOpen: (_) {},
                ),
                child: const Text('open-new-session'),
              ),
            ),
          ),
          mobile: false,
        ),
      );
      await tester.tap(find.text('open-new-session'));
      await tester.pumpAndSettle();

      // 預設 Claude Code：出現「选项」分組，且因為有 2 組配置出現「配置」選擇器
      expect(find.text('选项'), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('^配置：')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('^审批模式：')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('^模型：')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('^思考强度：')), findsOneWidget);

      // 切到「终端」：選項分組自動隱藏
      await tester.tap(find.text('终端'));
      await tester.pumpAndSettle();
      expect(find.text('选项'), findsNothing);

      // 切到 Codex：載入模型目錄（刻意不含 service_tiers），選項分組重新出現
      await tester.tap(find.text('Codex'));
      await tester.pumpAndSettle();
      expect(find.text('选项'), findsOneWidget);

      // 切換配置為「自建代理」
      await tester.tap(find.bySemanticsLabel(RegExp('^配置：')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('自建代理'));
      await tester.pumpAndSettle();

      // 打開模型選單：選擇 GPT-5.4 並開啟「快速模式」（代理目錄無 service_tiers 時仍可用）
      await tester.tap(find.bySemanticsLabel(RegExp('^模型：')));
      await tester.pumpAndSettle();
      expect(find.text('快速模式'), findsOneWidget);
      await tester.tap(find.text('快速模式'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('GPT-5.4'));
      await tester.pumpAndSettle();

      // 打開思考強度選單，於像素滑桿點選右端（High）並收起選單
      await tester.tap(find.bySemanticsLabel(RegExp('^思考强度：')));
      await tester.pumpAndSettle();
      final slider = find.byType(OptionSliderBody);
      expect(slider, findsOneWidget);
      final sliderRect = tester.getRect(slider);
      await tester.tapAt(Offset(sliderRect.right - 20, sliderRect.top + 48));
      await tester.pumpAndSettle();
      // 點擊背景收起滑桿選單
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      // 命令預覽即時反映模型、思考強度與快速模式參數
      expect(
        find.textContaining('codex -m gpt-5.4 -c model_reasoning_effort="high" -c service_tier="fast"'),
        findsOneWidget,
      );
      // 開啟快速模式後模型膠囊右側顯示閃電標記
      expect(find.byType(FastModeIndicator), findsOneWidget);

      // 點擊「开始会话」送出 POST /sessions，驗證 args 與 profile 均正確帶入
      await tester.tap(find.text('开始会话'));
      await tester.pumpAndSettle();

      expect(created, isNotNull);
      final post = workspace.api.requests.where((req) => req.$1 == 'POST' && req.$2 == '/sessions').single;
      final body = (post.$3! as Map).cast<String, Object?>();
      expect(body['agent'], 'codex');
      expect(body['profile'], 'cx-proxy');
      expect(body['args'], ['-m', 'gpt-5.4', '-c', 'model_reasoning_effort="high"', '-c', 'service_tier="fast"']);
    });
  });
}
