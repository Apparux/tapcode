// 設定 → Agent → CLI 總覽頁的官方登入帳號卡片單元與元件測試：
// 涵蓋清單、第一次收錄（含取消）、完全未登入、終端新增帳號（未收錄先收錄、已收錄直接開終端並帶入 agy acp --login、
// 無專案時用家目錄、回來偵測到新登入提示收錄、同身分顯示此账号已收录）、即時切換帳號（有會話也能送出、沿用 account-switches
// 顯示各會話重連狀態與 restartExternal 外部重啟提示、無 watchStatus 正常收尾）、改名、刪除、needs_manual 解除與人工確認文案、
// 以及確認舊短期登入工作流程已移除。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart' show Project, Session;
import 'package:tap_code/logic/agent_accounts.dart';
import 'package:tap_code/logic/agent_profiles.dart' show AccountSessionStatus, AccountSwitch;
import 'package:tap_code/logic/backend_info.dart';
import 'package:tap_code/pages/settings/account_switch.dart' show AccountSwitchRun;
import 'package:tap_code/pages/settings/agent_accounts.dart';
import 'package:tap_code/pages/settings/agent_detail.dart';
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show TapButton;
import 'package:tap_code/ui/option_menu.dart' show DangerButton;
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'login_test.dart' show wrap;
import 'pages_fakes.dart' show phone1x;
import 'settings_test.dart' show FakeApi, FakeWorkspace;
import 'test_now.dart';

Map<String, Object?> _acct({
  required String id,
  required String name,
  String status = 'parked',
  bool active = false,
  int? lastSeenAt,
}) => {
  'id': id,
  'cli': 'agy',
  'name': name,
  'status': status,
  'active': active,
  'formatVersion': 1,
  'createdAt': testNow - 7200000,
  'lastSeenAt': lastSeenAt ?? testNow - 1800000,
  'updatedAt': testNow - 1800000,
};

class AccountsApi extends FakeApi {
  AccountsApi({
    this.agentAccountsCap = const ['agy'],
    this.agentAccountProfilesCap,
    this.agentAccountSwitchesCap = const ['agy'],
    this.extraCapabilities = const {},
    this.homePath = '/home/dev',
    bool? riskAcknowledged = true,
    Map<String, Object?>? initialList,
  }) : listState = {
         'riskAcknowledged': ?riskAcknowledged,
         ...?initialList,
         if (initialList == null) ...{
           'cli': 'agy',
           'supported': true,
           'activeAccountId': null,
           'generation': 0,
           'locked': false,
           'slot': {
             'loggedIn': true,
             'captured': false,
             'needsCapture': true,
             'identityKnown': true,
             'identityStatus': 'unregistered',
             'backend': 'file',
           },
           'accounts': <Map<String, Object?>>[],
         },
       };

  final List<String>? agentAccountsCap;
  final List<String>? agentAccountProfilesCap;
  final List<String>? agentAccountSwitchesCap;
  final Map<String, Object?> extraCapabilities;
  final String homePath;
  Map<String, Object?> listState;
  Completer<void>? switchHold;
  ApiError? switchError;
  ApiError? resolveError;
  ApiError? riskAckError;
  Map<String, Object?>? statusOverride;
  List<Map<String, Object?>>? filesResponse;
  bool captureReturnsExisting = false;
  var _seq = 1;
  var _projSeq = 1;
  var _sessSeq = 1;

  /// 新切換接口（`POST /agents/agy/account-switches` + `GET …/{op}`）的假進度佇列。
  final List<Map<String, Object?>> switchProgress = <Map<String, Object?>>[];
  var _switchPollIdx = 0;

  List<Map<String, Object?>> get _accounts => [
    for (final raw in listState['accounts']! as List) Map<String, Object?>.from((raw as Map).cast<String, Object?>()),
  ];

  void _setAccounts(List<Map<String, Object?>> next, {String? activeId, bool? locked, String? lockReason}) {
    listState = {
      ...listState,
      'activeAccountId': activeId,
      'locked': ?locked,
      if (locked == false) 'lockReason': null else 'lockReason': ?lockReason,
      'accounts': next,
    };
  }

  Object? _handleSync(String method, String path, Object? body) {
    if (method == 'GET' && path == '/info') {
      return {
        'backendId': 'b1',
        'host': 'test',
        'agents': [
          {'id': 'agy', 'name': 'Antigravity', 'available': true, 'executable': '/usr/bin/agy'},
          {'id': 'claude', 'name': 'Claude Code', 'available': true, 'executable': '/usr/bin/claude'},
          {'id': 'codex', 'name': 'Codex', 'available': true, 'executable': '/usr/bin/codex'},
        ],
        'capabilities': {
          'agentChecks': true,
          'agentAccounts': ?agentAccountsCap,
          'agentAccountProfiles': ?agentAccountProfilesCap,
          'agentAccountSwitches': ?agentAccountSwitchesCap,
          ...extraCapabilities,
        },
      };
    }
    if (method == 'GET' && RegExp(r'^/agents/[^/]+/status$').hasMatch(path)) {
      return statusOverride ??
          {
            'version': '1.5.23',
            'auth': {'ok': true, 'text': '已登录'},
          };
    }
    if (method == 'GET' && RegExp(r'^/agents/[^/]+/files$').hasMatch(path) && filesResponse != null) {
      return filesResponse;
    }
    if (method == 'GET' && RegExp(r'^/agents/[^/]+/files/settings$').hasMatch(path) && filesResponse != null) {
      return {
        'path': '~/.gemini/antigravity-cli/settings.json',
        'content': '',
        'etag': '',
        'exists': false,
        'format': 'json',
      };
    }
    if (method == 'GET' && RegExp(r'^/agents/[^/]+/current$').hasMatch(path) && filesResponse != null) {
      return {
        'file': {'path': '~/.gemini/antigravity-cli/settings.json', 'exists': false},
        'items': <Object?>[],
        'env': <Object?>[],
        'inherited': <Object?>[],
        'providers': <Object?>[],
        'profiles': <Object?>[],
      };
    }
    if (method == 'GET' && RegExp(r'^/agents/[^/]+/accounts$').hasMatch(path)) {
      return listState;
    }
    if (method == 'POST' && RegExp(r'^/agents/[^/]+/accounts$').hasMatch(path)) {
      final cli = path.split('/')[2];
      final map = (body! as Map).cast<String, Object?>();
      final name = (map['name']! as String).trim();
      final id = 'acct-prof-${_seq++}';
      final profileDir = '/var/lib/tap-code/accounts/$cli/$id/profile';
      final login = {
        'args': ['acp', '--gemini-dir', profileDir, '--login'],
        'env': {'AGY_CLI_FORCE_FILE_TOKEN_STORAGE': '1', 'AGY_CLI_DISABLE_AUTO_UPDATE': 'true'},
        'profileDir': profileDir,
      };
      final item = {
        ..._acct(id: id, name: name, status: 'needs_login', active: false),
        'storageMode': 'profile',
        'loginArgs': login['args'],
        'loginEnv': login['env'],
      };
      _setAccounts([..._accounts, item], activeId: listState['activeAccountId'] as String?);
      return {'account': item, 'login': login};
    }
    if (method == 'POST' && RegExp(r'^/agents/[^/]+/accounts/[^/]+/login$').hasMatch(path)) {
      final parts = path.split('/');
      final cli = parts[2];
      final accountId = Uri.decodeComponent(parts[4]);
      final existing = _accounts.firstWhere((a) => a['id'] == accountId);
      final isDefault = existing['storageMode'] == 'default';
      final profileDir = isDefault ? null : '/var/lib/tap-code/accounts/$cli/$accountId/profile';
      final login = {
        'args': isDefault ? ['acp', '--login'] : ['acp', '--gemini-dir', profileDir!, '--login'],
        'env': {if (!isDefault) 'AGY_CLI_FORCE_FILE_TOKEN_STORAGE': '1', 'AGY_CLI_DISABLE_AUTO_UPDATE': 'true'},
        'profileDir': ?profileDir,
      };
      return {'account': existing, 'login': login};
    }
    if (method == 'POST' && RegExp(r'^/agents/[^/]+/accounts/cleanup-legacy$').hasMatch(path)) {
      final next = [
        for (final item in _accounts)
          if (item['status'] == 'needs_confirm')
            {...item, 'status': 'active', 'active': true, 'needsConfirm': false, 'reloginNotice': null}
          else
            item,
      ];
      listState = {...listState, 'hasLegacyFiles': false, 'migrationNotice': null, 'accounts': next};
      return listState;
    }
    if (method == 'PUT' && RegExp(r'^/agents/[^/]+/accounts/risk-ack$').hasMatch(path)) {
      if (riskAckError != null) throw riskAckError!;
      final cli = path.split('/')[2];
      listState = {...listState, 'riskAcknowledged': true};
      return {'cli': cli, 'riskAcknowledged': true};
    }
    if (method == 'GET' && path == '/fs/list') {
      return {'path': homePath, 'entries': const <Object?>[]};
    }
    if (method == 'POST' && path == '/projects') {
      final map = (body! as Map).cast<String, Object?>();
      final id = 'proj-${_projSeq++}';
      return {'id': id, 'name': map['name'] ?? '主目录', 'path': map['path'] ?? homePath};
    }
    if (method == 'POST' && path == '/sessions') {
      final map = (body! as Map).cast<String, Object?>();
      final id = 'sess-${_sessSeq++}';
      return {
        'id': id,
        'projectId': map['projectId'] ?? 'p1',
        'agent': map['agent'] ?? 'shell',
        'title': map['title'] ?? '终端',
        'status': 'running',
        'createdAt': testNow,
        'updatedAt': testNow,
      };
    }
    if (method == 'POST' && RegExp(r'^/agents/[^/]+/accounts/capture$').hasMatch(path)) {
      final map = (body! as Map).cast<String, Object?>();
      final name = (map['name']! as String).trim();
      if (captureReturnsExisting && _accounts.isNotEmpty) {
        final existing = _accounts.first;
        return {
          'account': existing,
          'activeAccountId': existing['id'],
          'generation': listState['generation'],
          'created': false,
        };
      }
      final id = 'acct-${_seq++}';
      final created = _acct(id: id, name: name, status: 'active', active: true);
      final updated = [
        for (final item in _accounts)
          {...item, 'active': false, 'status': item['status'] == 'active' ? 'parked' : item['status']},
        created,
      ];
      listState = {
        ...listState,
        'activeAccountId': id,
        'generation': (listState['generation']! as int) + 1,
        'slot': {
          ...(listState['slot']! as Map).cast<String, Object?>(),
          'loggedIn': true,
          'captured': true,
          'needsCapture': false,
          'identityKnown': true,
          'identityStatus': 'matched',
        },
        'accounts': updated,
      };
      return {'account': created, 'activeAccountId': id, 'generation': listState['generation'], 'created': true};
    }
    if (method == 'GET' && RegExp(r'^/agents/[^/]+/account-switches/').hasMatch(path)) {
      if (switchProgress.isEmpty) {
        return {
          'operationId': path.split('/').last,
          'phase': 'committed',
          'slotStatus': 'switched',
          'activeAccountId': listState['activeAccountId'],
          'externalAction': 'restartExternal',
          'sessions': const <Object?>[],
        };
      }
      final idx = _switchPollIdx < switchProgress.length ? _switchPollIdx++ : switchProgress.length - 1;
      return switchProgress[idx];
    }
    final renameMatch = method == 'PATCH' ? RegExp(r'^/agents/agy/accounts/([^/]+)$').firstMatch(path) : null;
    if (renameMatch != null) {
      final id = Uri.decodeComponent(renameMatch.group(1)!);
      final name = ((body! as Map)['name']! as String).trim();
      Map<String, Object?>? changed;
      final next = [
        for (final item in _accounts)
          if (item['id'] == id) changed = {...item, 'name': name} else item,
      ];
      _setAccounts(next, activeId: listState['activeAccountId'] as String?);
      return {'account': changed!};
    }
    final delMatch = method == 'DELETE' ? RegExp(r'^/agents/agy/accounts/([^/]+)$').firstMatch(path) : null;
    if (delMatch != null) {
      final id = Uri.decodeComponent(delMatch.group(1)!);
      final next = [
        for (final item in _accounts)
          if (item['id'] != id) item,
      ];
      _setAccounts(next, activeId: listState['activeAccountId'] as String?);
      return {'deleted': true, 'id': id};
    }
    if (method == 'POST' && path == '/agents/agy/accounts/resolve') {
      if (resolveError != null) throw resolveError!;
      final map = (body! as Map).cast<String, Object?>();
      final action = map['action'] as String?;
      switch (action) {
        case 'bind' || 'replace':
          final targetId = map['accountId']! as String;
          final next = [
            for (final item in _accounts)
              if (item['id'] == targetId)
                {...item, 'active': true, 'status': 'active'}
              else
                {...item, 'active': false, 'status': item['status'] == 'active' ? 'parked' : item['status']},
          ];
          listState = {
            ...listState,
            'activeAccountId': targetId,
            'locked': false,
            'lockReason': null,
            'slot': {
              'loggedIn': true,
              'captured': true,
              'needsCapture': false,
              'identityKnown': true,
              'identityStatus': 'matched',
              'backend': 'file',
            },
            'accounts': next,
          };
          return listState;
        case 'capture':
          final name = (map['name']! as String).trim();
          final id = 'acct-${_seq++}';
          final created = _acct(id: id, name: name, status: 'active', active: true);
          final next = [
            for (final item in _accounts)
              {...item, 'active': false, 'status': item['status'] == 'active' ? 'parked' : item['status']},
            created,
          ];
          listState = {
            ...listState,
            'activeAccountId': id,
            'locked': false,
            'lockReason': null,
            'slot': {
              'loggedIn': true,
              'captured': true,
              'needsCapture': false,
              'identityKnown': true,
              'identityStatus': 'matched',
              'backend': 'file',
            },
            'accounts': next,
          };
          return listState;
        case 'empty' || 'discard':
          final next = [
            for (final item in _accounts)
              {...item, 'active': false, 'status': item['status'] == 'active' ? 'logged_out' : item['status']},
          ];
          listState = {
            ...listState,
            'activeAccountId': null,
            'locked': false,
            'lockReason': null,
            'slot': {
              'loggedIn': false,
              'captured': false,
              'needsCapture': false,
              'identityKnown': false,
              'identityStatus': 'empty',
              'backend': 'file',
            },
            'accounts': next,
          };
          return listState;
      }
    }
    return null;
  }

  Future<T>? _mine<T>(String method, String path, Object? body) {
    if (method == 'POST' && RegExp(r'^/agents/[^/]+/account-switches$').hasMatch(path)) {
      final map = (body! as Map).cast<String, Object?>();
      final targetId = (map['accountId'] as String?) ?? '';
      requests.add((method, path, body));
      return () async {
        await switchHold?.future;
        if (switchError != null) throw switchError!;
        final next = [
          for (final item in _accounts)
            if (item['id'] == targetId)
              {...item, 'active': true, 'status': 'active'}
            else
              {...item, 'active': false, 'status': item['status'] == 'active' ? 'parked' : item['status']},
        ];
        final gen = (listState['generation']! as int) + 1;
        listState = {
          ...listState,
          'activeAccountId': targetId,
          'generation': gen,
          'slot': {
            'loggedIn': true,
            'captured': true,
            'needsCapture': false,
            'identityKnown': true,
            'identityStatus': 'matched',
            'backend': 'file',
          },
          'accounts': next,
        };
        return jsonDecode(
          jsonEncode({
            'operationId': 'op-switch-1',
            'phase': 'committed',
            'slotStatus': 'switched',
            'activeAccountId': targetId,
            'generation': gen,
            'externalAction': 'restartExternal',
          }),
        ) as T;
      }();
    }
    final switchMatch = method == 'POST' ? RegExp(r'^/agents/agy/accounts/([^/]+)/switch$').firstMatch(path) : null;
    if (switchMatch != null) {
      final targetId = Uri.decodeComponent(switchMatch.group(1)!);
      requests.add((method, path, body));
      return () async {
        await switchHold?.future;
        if (switchError != null) throw switchError!;
        final next = [
          for (final item in _accounts)
            if (item['id'] == targetId)
              {...item, 'active': true, 'status': 'active'}
            else
              {...item, 'active': false, 'status': item['status'] == 'active' ? 'parked' : item['status']},
        ];
        final gen = (listState['generation']! as int) + 1;
        listState = {
          ...listState,
          'activeAccountId': targetId,
          'generation': gen,
          'slot': {
            'loggedIn': true,
            'captured': true,
            'needsCapture': false,
            'identityKnown': true,
            'identityStatus': 'matched',
            'backend': 'file',
          },
          'accounts': next,
        };
        return jsonDecode(jsonEncode({'activeAccountId': targetId, 'generation': gen, 'accounts': next})) as T;
      }();
    }
    try {
      final answer = _handleSync(method, path, body);
      if (answer == null) return null;
      requests.add((method, path, body));
      return Future.value(jsonDecode(jsonEncode(answer)) as T);
    } on ApiError catch (err) {
      requests.add((method, path, body));
      return Future<T>.error(err);
    }
  }

  List<(String, String, Object?)> sent(String method, String path) => [
    for (final request in requests)
      if (request.$1 == method && request.$2 == path) request,
  ];

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _mine<T>('GET', path, null) ?? super.get<T>(path);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) =>
      _mine<T>('POST', path, body ?? const {}) ?? super.post<T>(path, body);

  @override
  Future<T> put<T>(String path, [Object? body]) => _mine<T>('PUT', path, body ?? const {}) ?? super.put<T>(path, body);

  @override
  Future<T> patch<T>(String path, [Object? body]) =>
      _mine<T>('PATCH', path, body ?? const {}) ?? super.patch<T>(path, body);

  @override
  Future<T> delete<T>(String path) => _mine<T>('DELETE', path, null) ?? super.delete<T>(path);
}

class _AccountsWorkspace extends FakeWorkspace {
  _AccountsWorkspace(
    super.servers,
    this.mine, {
    List<Project> initialProjects = const [Project(id: 'p1', name: 'Tap-Code', path: '/work/tap-code')],
    List<Session> initialSessions = const [],
  }) {
    space
      ..projects = initialProjects
      ..sessions = initialSessions;
  }

  final AccountsApi mine;

  @override
  FakeApi get api => mine;

  @override
  List<Session> get sessions => space.sessions;
}

class _Opener extends StatefulWidget {
  const _Opener({required this.open});

  final void Function(BuildContext context) open;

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

Future<void> _openAgentDetail(
  WidgetTester tester,
  AccountsApi api, {
  String cliId = 'agy',
  bool desktop = true,
  Brightness brightness = Brightness.light,
  Prefs? prefs,
  List<Project> projects = const [Project(id: 'p1', name: 'Tap-Code', path: '/work/tap-code')],
  List<Session> sessions = const [],
  void Function(Session)? onOpenSession,
}) async {
  final workspace = _AccountsWorkspace(
    Servers(MemoryStore()),
    api,
    initialProjects: projects,
    initialSessions: sessions,
  );
  final controller = SettingsController(
    workspace: workspace,
    prefs: prefs ?? Prefs.memory(),
    servers: Servers(MemoryStore()),
    touch: !desktop,
  )..onOpenSession = onOpenSession;
  addTearDown(controller.dispose);
  await tester.pump();
  final scope = agentScopeOf(controller, cliId);
  Widget rooted(Widget child) => SettingsScope(controller: controller, child: child);
  if (desktop) {
    tester.view.physicalSize = const Size(1280, 900);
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
        home: rooted(
          ColoredBox(
            color: brightness == Brightness.dark ? TapColors.dark.panelBg : TapColors.light.panelBg,
            child: AgentDetail(scope: scope),
          ),
        ),
      ),
    );
  } else {
    await phone1x(tester);
    await tester.pumpWidget(
      wrap(
        rooted(
          _Opener(
            open: (context) => openLevel(
              context,
              title: scope.name,
              back: 'Agent',
              builder: (_) => AgentDetail(scope: scope),
            ),
          ),
        ),
        brightness,
      ),
    );
  }
  await tester.pumpAndSettle();
}

void main() {
  setUp(clearAllPendingTerminalAccountAdds);
  tearDown(clearAllPendingTerminalAccountAdds);

  group('agent_accounts 纯逻辑', () {
    test('BackendInfo 解析 agentAccounts 并兼容旧后端', () {
      final modern = BackendInfo.fromJson({
        'capabilities': {
          'agentAccounts': ['agy'],
        },
      });
      expect(modern.supportsAgentAccounts('agy'), isTrue);
      expect(modern.supportsAgentAccounts('claude'), isFalse);

      final legacy = BackendInfo.fromJson({'capabilities': const <String, Object?>{}});
      expect(legacy.agentAccounts, isEmpty);
      expect(legacy.supportsAgentAccounts('agy'), isFalse);
    });

    test('validateAccountName、suggestAccountName 与 accountLoginShellArgs', () {
      expect(validateAccountName(''), isNotNull);
      expect(validateAccountName('   '), isNotNull);
      expect(validateAccountName('工作\n账号'), isNotNull);
      expect(validateAccountName('a' * 61), isNotNull);
      expect(validateAccountName('工作账号'), isNull);

      expect(suggestAccountName(const []), '账号 1');
      expect(
        suggestAccountName([const AgentAccount(id: 'a1', cli: 'agy', name: '账号 1', status: 'active', active: true)]),
        '账号 2',
      );

      expect(accountLoginCommandText('agy'), 'agy acp --login');
      expect(accountLoginShellArgs('agy'), ['-c', 'agy acp --login']);
      expect(accountLoginShellArgs('agy', executable: '/usr/local/bin/agy'), [
        '-c',
        "'/usr/local/bin/agy' acp --login",
      ]);
      expect(accountLoginShellArgs('agy', executable: "/opt/it's/agy"), ['-c', "'/opt/it'\\''s/agy' acp --login"]);
    });

    test('AccountSwitch 简化后端不回 watchStatus 时按 polled 区分初次 POST 与 GET 进度，已换号伴随 error 不判为未切换', () {
      final accepted = AccountSwitch.fromJson({
        'operationId': 'op1',
        'phase': 'committed',
        'slotStatus': 'switched',
        'activeAccountId': 'a2',
        'externalAction': 'restartExternal',
      });
      // 剛收到 POST、尚未查過 GET 進度：仍需查一次。
      expect(accepted.polled, isFalse);
      expect(accepted.done, isFalse);
      expect(accepted.busy, isTrue);

      final running = accepted.merge(
        AccountSwitch.fromJson({
          'phase': 'committed',
          'slotStatus': 'switched',
          'externalAction': 'restartExternal',
          'sessions': [
            {'oldId': 's1', 'status': 'scheduled'},
          ],
        }, polled: true),
      );
      expect(running.polled, isTrue);
      expect(running.done, isFalse);
      expect(running.busy, isTrue);

      final settled = running.merge(
        AccountSwitch.fromJson({
          'phase': 'committed',
          'slotStatus': 'switched',
          'externalAction': 'restartExternal',
          'error': '未能将配置设为默认',
          'sessions': [
            {'oldId': 's1', 'newId': 's1b', 'status': 'reconnected'},
          ],
        }, polled: true),
      );
      expect(settled.sessions.single.status, AccountSessionStatus.reconnected);
      expect(settled.switched, isTrue);
      expect(settled.failed, isFalse);
      expect(settled.error, '未能将配置设为默认');
      expect(settled.done, isTrue);
      expect(settled.busy, isFalse);

      // 沒有會話的成功操作，第一次 GET 就收尾。
      final emptyDone = accepted.merge(
        AccountSwitch.fromJson({
          'phase': 'committed',
          'slotStatus': 'switched',
          'externalAction': 'restartExternal',
          'sessions': const <Object?>[],
        }, polled: true),
      );
      expect(emptyDone.done, isTrue);
      expect(emptyDone.busy, isFalse);
    });

    test('availableManualActions 仅在登录文件损坏时提供 replace 与 discard', () {
      const a1 = AgentAccount(id: 'a1', cli: 'agy', name: '账号 1', status: 'parked', active: false);
      final validMatched = AgentAccountsState(
        cli: 'agy',
        locked: true,
        lockReason: '账号切换需要人工确认',
        slot: const AgentAccountSlotStatus(loggedIn: true, identityKnown: true, identityStatus: 'mismatch'),
        accounts: const [a1],
      );
      expect(availableManualActions(validMatched), [ManualResolveAction.bind, ManualResolveAction.capture]);

      final validUnknown = AgentAccountsState(
        cli: 'agy',
        locked: true,
        lockReason: '账号切换需要人工确认',
        slot: const AgentAccountSlotStatus(loggedIn: true, identityKnown: false, identityStatus: 'unknown_identity'),
        accounts: const [a1],
      );
      expect(availableManualActions(validUnknown), [ManualResolveAction.capture]);

      final empty = AgentAccountsState(
        cli: 'agy',
        locked: true,
        lockReason: '账号切换需要人工确认',
        slot: const AgentAccountSlotStatus(loggedIn: false, identityStatus: 'empty'),
        accounts: const [a1],
      );
      expect(availableManualActions(empty), [ManualResolveAction.empty]);

      final corruptWithParked = AgentAccountsState(
        cli: 'agy',
        locked: true,
        lockReason: '账号切换需要人工确认：登录文件损坏',
        slot: const AgentAccountSlotStatus(loggedIn: false, identityStatus: 'error', error: 'JSON 损坏'),
        accounts: const [a1],
      );
      expect(availableManualActions(corruptWithParked), [ManualResolveAction.replace, ManualResolveAction.discard]);

      final corruptNoParked = AgentAccountsState(
        cli: 'agy',
        locked: true,
        lockReason: '账号切换需要人工确认：登录文件损坏',
        slot: const AgentAccountSlotStatus(loggedIn: false, identityStatus: 'error', error: 'JSON 损坏'),
        accounts: const [],
      );
      expect(availableManualActions(corruptNoParked), [ManualResolveAction.discard]);
    });

    test('formatManualLockReason 去除重复标题前缀与「请通过设置页」提示', () {
      const withPrefixAndHint =
          '账号切换需要人工确认：外部改写了登录文件（请通过设置页或调用 POST /api/v1/agents/agy/accounts/resolve 确认当前本机登录以解除锁定）';
      final cleaned1 = formatManualLockReason(withPrefixAndHint);
      expect(cleaned1, '外部改写了登录文件。请选择下方的处理方式。');
      expect(cleaned1, isNot(contains('账号切换需要人工确认')));
      expect(cleaned1, isNot(contains('请通过设置页')));
      expect(cleaned1, isNot(contains('/accounts/resolve')));

      const withCliAndOp =
          'agy 账号切换需要人工确认（op-42）：写入目标账号后校验指纹不一致，已锁定切换，请人工确认（请通过设置页或调用 POST /api/v1/agents/agy/accounts/resolve 确认当前本机登录以解除锁定）';
      final cleaned2 = formatManualLockReason(withCliAndOp);
      expect(cleaned2, '写入目标账号后校验指纹不一致，已锁定切换。请选择下方的处理方式。');

      const fallbackNone = '上次账号切换未完成，账号切换需要人工确认（请通过设置页或调用 POST /api/v1/agents/agy/accounts/resolve 确认当前本机登录以解除锁定）';
      expect(formatManualLockReason(fallbackNone), '上次账号切换未完成。请选择下方的处理方式。');
      expect(formatManualLockReason(null), '上次账号切换未完成，请选择下方的处理方式。');
    });
  });

  group('AgentAccountsSection 元件测试', () {
    testWidgets('没有 agentAccounts 能力或 CLI 不在清单时不显示账号区块，也不发请求', (tester) async {
      final legacyApi = AccountsApi(agentAccountsCap: null);
      await _openAgentDetail(tester, legacyApi, cliId: 'agy');
      expect(find.byType(AgentAccountsSection), findsNothing);
      expect(find.text('登录账号'), findsNothing);
      expect(legacyApi.sent('GET', '/agents/agy/accounts'), isEmpty);

      final claudeApi = AccountsApi(agentAccountsCap: const ['agy']);
      await _openAgentDetail(tester, claudeApi, cliId: 'claude');
      expect(find.byType(AgentAccountsSection), findsNothing);
      expect(claudeApi.sent('GET', '/agents/claude/accounts'), isEmpty);
    });

    testWidgets('完全未登录时不提供创建空账号入口，但保留终端新增账号入口', (tester) async {
      final api = AccountsApi(
        initialList: {
          'cli': 'agy',
          'supported': true,
          'activeAccountId': null,
          'generation': 0,
          'locked': false,
          'slot': {
            'loggedIn': false,
            'captured': false,
            'needsCapture': false,
            'identityKnown': false,
            'identityStatus': 'empty',
            'backend': 'file',
          },
          'accounts': <Map<String, Object?>>[],
        },
      );
      await _openAgentDetail(tester, api);
      expect(find.text('尚未检测到已登录的账号'), findsOneWidget);
      expect(find.widgetWithText(TapButton, '收录当前登录'), findsNothing);
      expect(find.widgetWithText(TapButton, '新增账号'), findsOneWidget);
    });

    testWidgets('第一次收录：预填中性名称，取消不收录，确认后送出 capture 并刷新列表', (tester) async {
      final api = AccountsApi();
      await _openAgentDetail(tester, api, desktop: false);

      expect(find.text('本机已登录，尚未收录为账号'), findsOneWidget);
      await tester.tap(find.widgetWithText(TapButton, '收录当前登录'));
      await tester.pumpAndSettle();

      final input = find.descendant(of: find.bySemanticsLabel('账号名称'), matching: find.byType(EditableText));
      expect(tester.widget<EditableText>(input).controller.text, '账号 1');
      await tester.tap(find.widgetWithText(TapButton, '取消'));
      await tester.pumpAndSettle();
      expect(api.sent('POST', '/agents/agy/accounts/capture'), isEmpty);

      await tester.tap(find.widgetWithText(TapButton, '收录当前登录'));
      await tester.pumpAndSettle();
      await tester.enterText(input, '工作账号');
      await tester.tap(find.widgetWithText(TapButton, '确认收录'));
      await tester.pumpAndSettle();

      final sent = api.sent('POST', '/agents/agy/accounts/capture');
      expect(sent, hasLength(1));
      expect((sent.single.$3! as Map)['name'], '工作账号');
      expect(find.text('工作账号'), findsOneWidget);
      expect(find.text('当前使用'), findsOneWidget);
      expect(find.widgetWithText(TapButton, '删除'), findsNothing);
    });

    testWidgets('新增账号（本机未收录）：先说明并要求命名收录，取消不继续，收录成功后开终端跑 agy acp --login 并切到终端', (tester) async {
      final api = AccountsApi();
      final openedSessions = <Session>[];
      await _openAgentDetail(tester, api, desktop: false, onOpenSession: openedSessions.add);

      await tester.tap(find.widgetWithText(TapButton, '新增账号'));
      await tester.pumpAndSettle();

      expect(find.text('将在终端中登录另一个账号。登录完成后，本机所有 Antigravity 会话将改用新账号；原来的账号会先保存，之后可以切换回来。'), findsOneWidget);
      expect(find.text('终端运行命令：agy acp --login'), findsOneWidget);

      // 點擊繼續 → 先要求命名並收錄目前登入；取消則不收錄也不開終端。
      await tester.tap(find.widgetWithText(TapButton, '先收录并继续'));
      await tester.pumpAndSettle();
      expect(find.text('先收录当前登录'), findsOneWidget);
      await tester.tap(find.widgetWithText(TapButton, '取消'));
      await tester.pumpAndSettle();
      expect(api.sent('POST', '/agents/agy/accounts/capture'), isEmpty);
      expect(api.sent('POST', '/sessions'), isEmpty);
      expect(openedSessions, isEmpty);

      // 再次點擊並確認收錄 → 先 capture 再開終端帶入登入命令並切到終端會話。
      await tester.tap(find.widgetWithText(TapButton, '新增账号'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TapButton, '先收录并继续'));
      await tester.pumpAndSettle();
      final input = find.descendant(of: find.bySemanticsLabel('账号名称'), matching: find.byType(EditableText));
      await tester.enterText(input, '原主力号');
      await tester.tap(find.widgetWithText(TapButton, '确认收录'));
      await tester.pumpAndSettle();

      expect(api.sent('POST', '/agents/agy/accounts/capture'), hasLength(1));
      final launches = api.sent('POST', '/sessions');
      expect(launches, hasLength(1));
      final launchBody = launches.single.$3! as Map;
      expect(launchBody['projectId'], 'p1');
      expect(launchBody['agent'], 'shell');
      expect(launchBody['args'], ['-c', "'/usr/bin/agy' acp --login"]);
      expect(openedSessions, hasLength(1));
      expect(openedSessions.single.agent, 'shell');
      expect(hasPendingTerminalAccountAdd(null, 'agy'), isTrue);
    });

    testWidgets('新增账号（已收录且无既有项目）：不重复收录，自动取家目录创建项目并开终端，旧短期登入面板不再出现', (tester) async {
      final api = AccountsApi(
        // 即使後端仍殘留舊欄位，也不走舊短期登入停用或手機貼碼面板。
        extraCapabilities: {
          'agentAccountLogins': ['agy'],
        },
        initialList: {
          'cli': 'agy',
          'supported': true,
          'activeAccountId': 'a1',
          'generation': 1,
          'locked': false,
          'login': {'loginSupported': false, 'reason': '旧短期登入停用原因不应出现'},
          'slot': {
            'loggedIn': true,
            'captured': true,
            'needsCapture': false,
            'identityKnown': true,
            'identityStatus': 'matched',
            'backend': 'file',
          },
          'accounts': [_acct(id: 'a1', name: '工作账号', status: 'active', active: true)],
        },
      );
      final openedSessions = <Session>[];
      await _openAgentDetail(tester, api, projects: const [], onOpenSession: openedSessions.add);

      expect(find.text('旧短期登入停用原因不应出现'), findsNothing);
      await tester.tap(find.widgetWithText(TapButton, '新增账号'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TapButton, '打开终端登录'), findsOneWidget);
      await tester.tap(find.widgetWithText(TapButton, '打开终端登录'));
      await tester.pumpAndSettle();

      // 不走舊 /logins，也不重複 capture；透過 /fs/list 取家目錄建立專案再開終端。
      expect(api.requests.where((r) => r.$2.contains('/logins')), isEmpty);
      expect(api.sent('POST', '/agents/agy/accounts/capture'), isEmpty);
      expect(api.sent('GET', '/fs/list'), hasLength(1));
      expect(api.sent('POST', '/projects'), hasLength(1));
      final launches = api.sent('POST', '/sessions');
      expect(launches, hasLength(1));
      expect((launches.single.$3! as Map)['agent'], 'shell');
      expect((launches.single.$3! as Map)['args'], ['-c', "'/usr/bin/agy' acp --login"]);
      expect(openedSessions, hasLength(1));
    });

    testWidgets('终端登录返回账号页：检测到新登录提示「检测到新的登录，请命名并收录」，同身份显示「此账号已收录」', (tester) async {
      // 1. 偵測到新登入（needsCapture == true）。
      markPendingTerminalAccountAdd(null, 'agy');
      final newLoginApi = AccountsApi(
        initialList: {
          'cli': 'agy',
          'supported': true,
          'activeAccountId': 'a1',
          'generation': 1,
          'locked': false,
          'slot': {
            'loggedIn': true,
            'captured': false,
            'needsCapture': true,
            'identityKnown': true,
            'identityStatus': 'unregistered',
            'backend': 'file',
          },
          'accounts': [_acct(id: 'a1', name: '工作账号', status: 'parked', active: false)],
        },
      );
      await _openAgentDetail(tester, newLoginApi);
      expect(find.text('检测到新的登录，请命名并收录'), findsOneWidget);
      expect(hasPendingTerminalAccountAdd(null, 'agy'), isFalse);

      await tester.tap(find.widgetWithText(TapButton, '收录当前登录'));
      await tester.pumpAndSettle();
      final input = find.descendant(of: find.bySemanticsLabel('账号名称'), matching: find.byType(EditableText));
      await tester.enterText(input, '个人账号');
      await tester.tap(find.widgetWithText(TapButton, '确认收录'));
      await tester.pumpAndSettle();
      expect(find.text('个人账号'), findsOneWidget);

      // 2. 身分與已收錄相同（matched）。
      markPendingTerminalAccountAdd(null, 'agy');
      final existingApi = AccountsApi(
        initialList: {
          'cli': 'agy',
          'supported': true,
          'activeAccountId': 'a1',
          'generation': 2,
          'locked': false,
          'slot': {
            'loggedIn': true,
            'captured': true,
            'needsCapture': false,
            'identityKnown': true,
            'identityStatus': 'matched',
            'backend': 'file',
          },
          'accounts': [
            _acct(id: 'a1', name: '工作账号', status: 'active', active: true),
            _acct(id: 'a2', name: '个人账号', status: 'parked', active: false),
          ],
        },
      );
      await _openAgentDetail(tester, existingApi);
      expect(find.textContaining('此账号已收录'), findsWidgets);
      expect(find.byKey(const ValueKey('account-existing:a1')), findsOneWidget);
      expect(hasPendingTerminalAccountAdd(null, 'agy'), isFalse);
    });

    testWidgets('切换账号（有运行中会话也可切换）：确认文案准确、送出中停用其他操作、显示各会话重连状态与外部重启提示', (tester) async {
      final api = AccountsApi(
        initialList: {
          'cli': 'agy',
          'supported': true,
          'activeAccountId': 'a1',
          'generation': 1,
          'locked': false,
          'slot': {
            'loggedIn': true,
            'captured': true,
            'needsCapture': false,
            'identityKnown': true,
            'identityStatus': 'matched',
            'backend': 'file',
          },
          'accounts': [
            _acct(id: 'a1', name: '工作账号', status: 'active', active: true),
            _acct(id: 'a2', name: '个人账号', status: 'parked', active: false),
          ],
        },
      );
      api.switchProgress.addAll([
        {
          'operationId': 'op-switch-1',
          'phase': 'committed',
          'slotStatus': 'switched',
          'activeAccountId': 'a2',
          'externalAction': 'restartExternal',
          'sessions': [
            {'oldId': 's1', 'newId': 's1b', 'status': 'reconnected'},
            {'oldId': 's2', 'status': 'scheduled'},
          ],
        },
        {
          'operationId': 'op-switch-1',
          'phase': 'committed',
          'slotStatus': 'switched',
          'activeAccountId': 'a2',
          'externalAction': 'restartExternal',
          'sessions': [
            {'oldId': 's1', 'newId': 's1b', 'status': 'reconnected'},
            {'oldId': 's2', 'newId': 's2b', 'status': 'reconnected'},
          ],
        },
      ]);
      final hold = Completer<void>();
      api.switchHold = hold;

      await _openAgentDetail(
        tester,
        api,
        sessions: const [
          Session(id: 's1', projectId: 'p1', agent: 'agy', title: '前端重构', createdAt: 1, status: 'running'),
          Session(id: 's2', projectId: 'p1', agent: 'agy', title: '设置页优化', createdAt: 1, status: 'running'),
        ],
      );
      final a2Card = find.byKey(const ValueKey('account:a2'));
      final a1Card = find.byKey(const ValueKey('account:a1'));
      expect(find.descendant(of: a1Card, matching: find.widgetWithText(TapButton, '删除')), findsNothing);
      expect(find.descendant(of: a2Card, matching: find.widgetWithText(TapButton, '删除')), findsOneWidget);

      await tester.tap(find.descendant(of: a2Card, matching: find.widgetWithText(TapButton, '切换到此账号')));
      await tester.pumpAndSettle();
      expect(find.text('切换后本机所有 Antigravity 会话将改用该账号；正在运行的会话会在本轮结束后重新连接，外部终端中的 Antigravity 需要重新启动。'), findsOneWidget);
      expect(find.textContaining('暂不能切换'), findsNothing);
      expect(find.textContaining('切换将被拒绝'), findsNothing);

      await tester.tap(find.widgetWithText(TapButton, '确认切换'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
      await tester.pump(const Duration(milliseconds: 50));

      // 送出中：切換鈕轉圈且其餘操作停用。
      expect(find.widgetWithText(TapButton, '正在切换…'), findsOneWidget);
      final renameBtn = tester.widget<TapButton>(
        find.descendant(of: a1Card, matching: find.widgetWithText(TapButton, '改名')),
      );
      expect(renameBtn.onPressed, isNull);
      final deleteBtn = tester.widget<TapButton>(
        find.descendant(of: a2Card, matching: find.widgetWithText(TapButton, '删除')),
      );
      expect(deleteBtn.onPressed, isNull);

      hold.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final switchPosts = api.sent('POST', '/agents/agy/account-switches');
      expect(switchPosts, hasLength(1));
      expect((switchPosts.single.$3! as Map)['accountId'], 'a2');
      expect(find.text('本机登录已切换到「个人账号」。'), findsOneWidget);
      expect(find.text('请重新启动外部 agy：终端或编辑器中已打开的 agy 仍在使用原账号。'), findsOneWidget);

      // 第一次輪詢：顯示各會話重連進度（一個已重連、一個已排定）。
      await tester.pump(AccountSwitchRun.busyEvery);
      await tester.pump();
      expect(find.bySemanticsLabel('前端重构：已重新连接'), findsOneWidget);
      expect(find.bySemanticsLabel('设置页优化：已排定，这一轮结束后重新连接'), findsOneWidget);

      // 第二次輪詢：全部重連完成（無 watchStatus），自動停止輪詢。
      await tester.pump(AccountSwitchRun.busyEvery);
      await tester.pump();
      expect(find.text('2 个会话均已重新连接。'), findsOneWidget);
      final polledCount = api.sent('GET', '/agents/agy/account-switches/op-switch-1').length;
      await tester.pump(const Duration(seconds: 10));
      expect(api.sent('GET', '/agents/agy/account-switches/op-switch-1'), hasLength(polledCount));

      expect(find.descendant(of: a2Card, matching: find.text('当前使用')), findsOneWidget);
      expect(find.descendant(of: a1Card, matching: find.widgetWithText(TapButton, '切换到此账号')), findsOneWidget);
    });

    testWidgets('改名与删除非当前账号（删除需确认且说明不注销官方账号）', (tester) async {
      final api = AccountsApi(
        initialList: {
          'cli': 'agy',
          'supported': true,
          'activeAccountId': 'a1',
          'generation': 1,
          'locked': false,
          'slot': {
            'loggedIn': true,
            'captured': true,
            'needsCapture': false,
            'identityKnown': true,
            'identityStatus': 'matched',
            'backend': 'file',
          },
          'accounts': [
            _acct(id: 'a1', name: '工作账号', status: 'active', active: true),
            _acct(id: 'a2', name: '备用账号', status: 'parked', active: false),
          ],
        },
      );
      await _openAgentDetail(tester, api);

      final a1Card = find.byKey(const ValueKey('account:a1'));
      await tester.tap(find.descendant(of: a1Card, matching: find.widgetWithText(TapButton, '改名')));
      await tester.pumpAndSettle();
      final input = find.descendant(of: find.bySemanticsLabel('账号名称'), matching: find.byType(EditableText));
      await tester.enterText(input, '主力工作号');
      await tester.tap(find.widgetWithText(TapButton, '保存名称'));
      await tester.pumpAndSettle();
      expect((api.sent('PATCH', '/agents/agy/accounts/a1').single.$3! as Map)['name'], '主力工作号');
      expect(find.text('主力工作号'), findsOneWidget);

      final a2Card = find.byKey(const ValueKey('account:a2'));
      await tester.tap(find.descendant(of: a2Card, matching: find.widgetWithText(TapButton, '删除')));
      await tester.pumpAndSettle();
      expect(find.textContaining('仅删除本机保存的登录记录，不会注销该官方账号'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 650));
      await tester.tap(find.byType(DangerButton));
      await tester.pumpAndSettle();

      expect(api.sent('DELETE', '/agents/agy/accounts/a2'), hasLength(1));
      expect(find.byKey(const ValueKey('account:a2')), findsNothing);
    });

    testWidgets('needs_manual（本机登录有效）：仅显示 bind 与 capture，不显示 replace/discard，并可解除', (tester) async {
      final api = AccountsApi(
        initialList: {
          'cli': 'agy',
          'supported': true,
          'activeAccountId': null,
          'generation': 2,
          'locked': true,
          'lockReason': '账号切换需要人工确认：外部改写了登录文件',
          'slot': {
            'loggedIn': true,
            'captured': false,
            'needsCapture': true,
            'identityKnown': true,
            'identityStatus': 'mismatch',
            'backend': 'file',
          },
          'accounts': [_acct(id: 'a1', name: '工作账号', status: 'parked', active: false)],
        },
      );
      await _openAgentDetail(tester, api);
      expect(find.text('账号切换需要人工确认'), findsOneWidget);
      expect(find.widgetWithText(TapButton, '绑定到已有账号'), findsOneWidget);
      expect(find.widgetWithText(TapButton, '收录为新账号'), findsOneWidget);
      expect(find.widgetWithText(TapButton, '改用已有账号'), findsNothing);
      expect(find.widgetWithText(TapButton, '清除损坏文件'), findsNothing);

      await tester.tap(find.widgetWithText(TapButton, '绑定到已有账号'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TapButton, '确认绑定'));
      await tester.pumpAndSettle();
      expect(api.sent('POST', '/agents/agy/accounts/resolve').single.$3, {'action': 'bind', 'accountId': 'a1'});
      expect(find.text('账号切换需要人工确认'), findsNothing);

      final captureApi = AccountsApi(
        initialList: {
          'cli': 'agy',
          'supported': true,
          'activeAccountId': null,
          'generation': 2,
          'locked': true,
          'lockReason': '账号切换需要人工确认：本机登录身份未识别',
          'slot': {
            'loggedIn': true,
            'captured': false,
            'needsCapture': true,
            'identityKnown': false,
            'identityStatus': 'unknown_identity',
            'backend': 'file',
          },
          'accounts': [_acct(id: 'a1', name: '工作账号', status: 'parked', active: false)],
        },
      );
      await _openAgentDetail(tester, captureApi);
      expect(find.widgetWithText(TapButton, '绑定到已有账号'), findsNothing);
      expect(find.widgetWithText(TapButton, '收录为新账号'), findsOneWidget);
      await tester.tap(find.widgetWithText(TapButton, '收录为新账号'));
      await tester.pumpAndSettle();
      final input = find.descendant(of: find.bySemanticsLabel('账号名称'), matching: find.byType(EditableText));
      await tester.enterText(input, '新识别账号');
      await tester.tap(find.widgetWithText(TapButton, '确认收录并解除'));
      await tester.pumpAndSettle();
      expect(captureApi.sent('POST', '/agents/agy/accounts/resolve').single.$3, {'action': 'capture', 'name': '新识别账号'});
      expect(find.text('账号切换需要人工确认'), findsNothing);
    });

    testWidgets('needs_manual（本机未登录）：仅显示 empty 并可解除', (tester) async {
      final api = AccountsApi(
        initialList: {
          'cli': 'agy',
          'supported': true,
          'activeAccountId': null,
          'generation': 2,
          'locked': true,
          'lockReason': '账号切换需要人工确认：本机登录已被外部清除',
          'slot': {
            'loggedIn': false,
            'captured': false,
            'needsCapture': false,
            'identityKnown': false,
            'identityStatus': 'empty',
            'backend': 'file',
          },
          'accounts': [_acct(id: 'a1', name: '工作账号', status: 'parked', active: false)],
        },
      );
      await _openAgentDetail(tester, api);
      expect(find.widgetWithText(TapButton, '确认本机已登出'), findsOneWidget);
      expect(find.widgetWithText(TapButton, '改用已有账号'), findsNothing);
      expect(find.widgetWithText(TapButton, '清除损坏文件'), findsNothing);

      await tester.tap(find.widgetWithText(TapButton, '确认本机已登出'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TapButton, '确认解除锁定'));
      await tester.pumpAndSettle();
      expect(api.sent('POST', '/agents/agy/accounts/resolve').single.$3, {'action': 'empty'});
      expect(find.text('账号切换需要人工确认'), findsNothing);
    });

    testWidgets('人工确认标题下方不重复标题前缀，也不出现「请通过设置页」', (tester) async {
      final api = AccountsApi(
        initialList: {
          'cli': 'agy',
          'supported': true,
          'activeAccountId': null,
          'generation': 2,
          'locked': true,
          'lockReason': '账号切换需要人工确认：外部改写了登录文件（请通过设置页或调用 POST /api/v1/agents/agy/accounts/resolve 确认当前本机登录以解除锁定）',
          'slot': {
            'loggedIn': true,
            'captured': false,
            'needsCapture': true,
            'identityKnown': true,
            'identityStatus': 'mismatch',
            'backend': 'file',
          },
          'accounts': [_acct(id: 'a1', name: '工作账号', status: 'parked', active: false)],
        },
      );
      await _openAgentDetail(tester, api);
      expect(find.text('账号切换需要人工确认'), findsOneWidget);
      expect(find.textContaining('账号切换需要人工确认'), findsOneWidget);
      expect(find.text('外部改写了登录文件。请选择下方的处理方式。'), findsOneWidget);
      expect(find.textContaining('请通过设置页'), findsNothing);
      expect(find.textContaining('/accounts/resolve'), findsNothing);
    });

    testWidgets('needs_manual（登录文件损坏）：显示 replace 与 discard，分别送出正确 action', (tester) async {
      Map<String, Object?> corruptState() => {
        'cli': 'agy',
        'supported': true,
        'activeAccountId': null,
        'generation': 3,
        'locked': true,
        'lockReason': '账号切换需要人工确认：无法解析损坏的登录文件',
        'slot': {
          'loggedIn': false,
          'captured': false,
          'needsCapture': false,
          'identityKnown': false,
          'identityStatus': 'error',
          'backend': 'file',
          'error': 'antigravity-oauth-token JSON 格式损坏',
        },
        'accounts': [_acct(id: 'a1', name: '工作账号', status: 'parked', active: false)],
      };

      final replaceApi = AccountsApi(initialList: corruptState());
      await _openAgentDetail(tester, replaceApi);
      expect(find.widgetWithText(TapButton, '改用已有账号'), findsOneWidget);
      expect(find.widgetWithText(TapButton, '清除损坏文件'), findsOneWidget);
      expect(find.widgetWithText(TapButton, '绑定到已有账号'), findsNothing);
      expect(find.widgetWithText(TapButton, '收录为新账号'), findsNothing);

      await tester.tap(find.widgetWithText(TapButton, '改用已有账号'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TapButton, '确认替换并解除'));
      await tester.pumpAndSettle();
      expect(replaceApi.sent('POST', '/agents/agy/accounts/resolve').single.$3, {
        'action': 'replace',
        'accountId': 'a1',
      });
      expect(find.text('账号切换需要人工确认'), findsNothing);

      final discardApi = AccountsApi(initialList: corruptState());
      await _openAgentDetail(tester, discardApi);
      await tester.tap(find.widgetWithText(TapButton, '清除损坏文件'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 650));
      await tester.tap(find.byType(DangerButton));
      await tester.pumpAndSettle();
      expect(discardApi.sent('POST', '/agents/agy/accounts/resolve').single.$3, {'action': 'discard'});
      expect(find.text('账号切换需要人工确认'), findsNothing);
    });
  });

  group('Antigravity 帳號風險提示與首次確認', () {
    test('純函式只對 agy 要求風險提示與確認，Claude Code 與 Codex 不要求', () {
      expect(requiresAccountRiskNotice('agy'), isTrue);
      expect(requiresAccountRiskNotice('claude'), isFalse);
      expect(requiresAccountRiskNotice('codex'), isFalse);
      expect(requiresAccountRiskNotice('custom'), isFalse);

      final parsed = AgentAccountsState.fromJson({
        'cli': 'agy',
        'supported': true,
        'riskAcknowledged': true,
        'slot': const {'loggedIn': false},
        'accounts': const <Object?>[],
      });
      expect(parsed.riskAcknowledged, isTrue);
      expect(parsed.hasServerRiskAck, isTrue);

      final legacy = AgentAccountsState.fromJson({
        'cli': 'agy',
        'supported': true,
        'slot': const {'loggedIn': false},
        'accounts': const <Object?>[],
      });
      expect(legacy.riskAcknowledged, isFalse);
      expect(legacy.hasServerRiskAck, isFalse);
    });

    testWidgets('風險說明橫幅只在 Antigravity 顯示，Claude Code 與 Codex 不顯示', (tester) async {
      final agyApi = AccountsApi(agentAccountsCap: const ['agy', 'claude', 'codex'], riskAcknowledged: false);
      await _openAgentDetail(tester, agyApi, cliId: 'agy');
      expect(find.byKey(const ValueKey('account-risk-notice:agy')), findsOneWidget);
      expect(find.text('Antigravity 账号功能风险提示'), findsOneWidget);
      expect(find.text(antigravityAccountRiskNotice), findsOneWidget);

      final claudeApi = AccountsApi(
        agentAccountsCap: const ['agy', 'claude', 'codex'],
        riskAcknowledged: false,
        initialList: {
          'cli': 'claude',
          'supported': true,
          'activeAccountId': null,
          'generation': 0,
          'locked': false,
          'slot': {
            'loggedIn': true,
            'captured': false,
            'needsCapture': true,
            'identityKnown': true,
            'identityStatus': 'unregistered',
            'backend': 'file',
          },
          'accounts': const <Object?>[],
        },
      );
      await _openAgentDetail(tester, claudeApi, cliId: 'claude');
      expect(find.text('Antigravity 账号功能风险提示'), findsNothing);
      expect(find.text(antigravityAccountRiskNotice), findsNothing);

      final codexApi = AccountsApi(
        agentAccountsCap: const ['agy', 'claude', 'codex'],
        riskAcknowledged: false,
        initialList: {
          'cli': 'codex',
          'supported': true,
          'activeAccountId': null,
          'generation': 0,
          'locked': false,
          'slot': {
            'loggedIn': true,
            'captured': false,
            'needsCapture': true,
            'identityKnown': true,
            'identityStatus': 'unregistered',
            'backend': 'file',
          },
          'accounts': const <Object?>[],
        },
      );
      await _openAgentDetail(tester, codexApi, cliId: 'codex');
      expect(find.text('Antigravity 账号功能风险提示'), findsNothing);
      expect(find.text(antigravityAccountRiskNotice), findsNothing);
    });

    testWidgets('Antigravity 首次收錄前須確認風險，取消不收錄；確認寫入伺服器後跨裝置不再詢問', (tester) async {
      final api = AccountsApi(riskAcknowledged: false);
      await _openAgentDetail(tester, api, cliId: 'agy');

      // 首次點「收录当前登录」：先彈風險確認，取消不送任何寫入請求。
      await tester.tap(find.widgetWithText(TapButton, '收录当前登录'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TapButton, '我已知晓风险，继续'), findsOneWidget);
      await tester.tap(find.widgetWithText(TapButton, '取消'));
      await tester.pumpAndSettle();
      expect(api.sent('PUT', '/agents/agy/accounts/risk-ack'), isEmpty);
      expect(api.sent('POST', '/agents/agy/accounts/capture'), isEmpty);

      // 再次點擊並確認風險：寫入伺服器設定，接著打開命名面板並完成收錄。
      await tester.tap(find.widgetWithText(TapButton, '收录当前登录'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TapButton, '我已知晓风险，继续'));
      await tester.pumpAndSettle();
      expect(api.sent('PUT', '/agents/agy/accounts/risk-ack'), hasLength(1));
      expect(find.widgetWithText(TapButton, '确认收录'), findsOneWidget);

      await tester.tap(find.widgetWithText(TapButton, '确认收录'));
      await tester.pumpAndSettle();
      expect(api.sent('POST', '/agents/agy/accounts/capture'), hasLength(1));

      // 模擬換裝置重開（全新 SettingsController 與空本機 Prefs，共用同一伺服器 api 狀態）：不再詢問風險確認。
      api.listState = {
        ...api.listState,
        'accounts': [
          _acct(id: 'a1', name: '账号 1', status: 'active', active: true),
          _acct(id: 'a2', name: '账号 2', status: 'parked', active: false),
        ],
        'activeAccountId': 'a1',
      };
      await _openAgentDetail(tester, api, cliId: 'agy');
      await tester.tap(find.widgetWithText(TapButton, '切换到此账号'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TapButton, '我已知晓风险，继续'), findsNothing);
      expect(find.widgetWithText(TapButton, '确认切换'), findsOneWidget);
      expect(api.sent('PUT', '/agents/agy/accounts/risk-ack'), hasLength(1));
    });

    testWidgets('Antigravity 首次直接切換前須確認風險；寫入伺服器失敗時顯示錯誤不放行', (tester) async {
      final api = AccountsApi(
        riskAcknowledged: false,
        initialList: {
          'cli': 'agy',
          'supported': true,
          'activeAccountId': 'a1',
          'generation': 1,
          'locked': false,
          'slot': {
            'loggedIn': true,
            'captured': true,
            'needsCapture': false,
            'identityKnown': true,
            'identityStatus': 'matched',
            'backend': 'file',
          },
          'accounts': [
            _acct(id: 'a1', name: '工作账号', status: 'active', active: true),
            _acct(id: 'a2', name: '个人账号', status: 'parked', active: false),
          ],
        },
      );
      api.riskAckError = const ApiError('保存风险确认状态失败', 500);
      await _openAgentDetail(tester, api, cliId: 'agy');

      await tester.tap(find.widgetWithText(TapButton, '切换到此账号'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TapButton, '我已知晓风险，继续'));
      await tester.pumpAndSettle();
      expect(find.text('保存风险确认状态失败'), findsOneWidget);
      expect(find.widgetWithText(TapButton, '确认切换'), findsNothing);
      expect(api.sent('POST', '/agents/agy/account-switches'), isEmpty);

      // 清除錯誤重試：成功保存後進入切換確認。
      api.riskAckError = null;
      await tester.tap(find.widgetWithText(TapButton, '我已知晓风险，继续'));
      await tester.pumpAndSettle();
      expect(api.sent('PUT', '/agents/agy/accounts/risk-ack'), hasLength(2));
      expect(find.widgetWithText(TapButton, '确认切换'), findsOneWidget);
    });

    testWidgets('Claude Code 與 Codex 首次收錄不詢問風險確認', (tester) async {
      for (final cli in ['claude', 'codex']) {
        final api = AccountsApi(
          agentAccountsCap: [cli],
          agentAccountSwitchesCap: [cli],
          riskAcknowledged: false,
          initialList: {
            'cli': cli,
            'supported': true,
            'activeAccountId': null,
            'generation': 0,
            'locked': false,
            'slot': {
              'loggedIn': true,
              'captured': false,
              'needsCapture': true,
              'identityKnown': true,
              'identityStatus': 'unregistered',
              'backend': 'file',
            },
            'accounts': const <Object?>[],
          },
        );
        await _openAgentDetail(tester, api, cliId: cli);
        final captureButton = find.widgetWithText(TapButton, '收录当前登录');
        await tester.ensureVisible(captureButton);
        await tester.pumpAndSettle();
        await tester.tap(captureButton);
        await tester.pumpAndSettle();
        expect(find.widgetWithText(TapButton, '我已知晓风险，继续'), findsNothing);
        expect(find.widgetWithText(TapButton, '确认收录'), findsOneWidget);
        expect(api.sent('PUT', '/agents/$cli/accounts/risk-ack'), isEmpty);
        await tester.tap(find.widgetWithText(TapButton, '取消'));
        await tester.pumpAndSettle();
      }
    });

    test('A1 純函式：精準區分舊後端 405／無體 404 與新後端 404 或業務錯誤 404', () {
      const legacyState = AgentAccountsState(cli: 'agy', hasServerRiskAck: false);
      const modernState = AgentAccountsState(cli: 'agy', hasServerRiskAck: true);

      // 舊後端：清單無 riskAcknowledged，PUT 回 405 或無 JSON body 的 404 才允許降級本機。
      expect(isLegacyRiskAckUnsupported(const ApiError('', 405), legacyState), isTrue);
      expect(isLegacyRiskAckUnsupported(const ApiError('', 404), legacyState), isTrue);
      // 舊後端若回結構化 JSON 業務錯誤 404 或 500：不降級。
      expect(isLegacyRiskAckUnsupported(const ApiError('账号不存在', 404, {'error': '账号不存在'}), legacyState), isFalse);
      expect(isLegacyRiskAckUnsupported(const ApiError('服务错误', 500), legacyState), isFalse);

      // 新後端（清單含 riskAcknowledged）與尚未讀到清單（null）：任何 404/405 皆不降級。
      expect(isLegacyRiskAckUnsupported(const ApiError('未找到', 404), modernState), isFalse);
      expect(isLegacyRiskAckUnsupported(const ApiError('', 405), modernState), isFalse);
      expect(isLegacyRiskAckUnsupported(const ApiError('', 404), null), isFalse);
      expect(isLegacyRiskAckUnsupported(const ApiError('', 405), null), isFalse);
    });

    testWidgets('A1 舊後端退路：清單缺少 riskAcknowledged 且 PUT 回 405 時降級本機放行，重開頁面不再詢問', (tester) async {
      final prefs = Prefs.memory();
      final api = AccountsApi(riskAcknowledged: null)..riskAckError = const ApiError('', 405);
      await _openAgentDetail(tester, api, cliId: 'agy', prefs: prefs);

      await tester.tap(find.widgetWithText(TapButton, '收录当前登录'));
      await tester.pumpAndSettle();
      expect(find.textContaining('仅保存在当前设备'), findsOneWidget);

      await tester.tap(find.widgetWithText(TapButton, '我已知晓风险，继续'));
      await tester.pumpAndSettle();
      // 405 降級記本機並放行至命名面板。
      expect(api.sent('PUT', '/agents/agy/accounts/risk-ack'), hasLength(1));
      expect(prefs.accountRiskAcked['|agy'], isTrue);
      expect(find.widgetWithText(TapButton, '确认收录'), findsOneWidget);

      // 關閉命名面板，以同一台裝置的 prefs 重新開啟頁面：不再詢問風險確認。
      await tester.tap(find.widgetWithText(TapButton, '取消'));
      await tester.pumpAndSettle();
      await _openAgentDetail(tester, api, cliId: 'agy', prefs: prefs);
      await tester.tap(find.widgetWithText(TapButton, '收录当前登录'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TapButton, '我已知晓风险，继续'), findsNothing);
      expect(find.widgetWithText(TapButton, '确认收录'), findsOneWidget);
      expect(api.sent('PUT', '/agents/agy/accounts/risk-ack'), hasLength(1));
    });

    testWidgets('A1 對照組：新後端（清單含 riskAcknowledged）PUT 回 404 時顯示錯誤且不放行', (tester) async {
      final prefs = Prefs.memory();
      final api = AccountsApi(riskAcknowledged: false)..riskAckError = const ApiError('接口不存在', 404);
      await _openAgentDetail(tester, api, cliId: 'agy', prefs: prefs);

      await tester.tap(find.widgetWithText(TapButton, '收录当前登录'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TapButton, '我已知晓风险，继续'));
      await tester.pumpAndSettle();

      expect(api.sent('PUT', '/agents/agy/accounts/risk-ack'), hasLength(1));
      expect(find.text('接口不存在'), findsOneWidget);
      expect(find.widgetWithText(TapButton, '确认收录'), findsNothing);
      expect(prefs.accountRiskAcked, isEmpty);
    });
  });

  group('独立配置目录多账号（agentAccountProfiles）', () {
    test('BackendInfo 支持 agentAccountProfiles 并在旧 agentAccounts 为空时显示', () {
      final info = BackendInfo.fromJson({
        'capabilities': {
          'agentAccounts': <Object?>[],
          'agentAccountProfiles': ['agy'],
        },
      });
      expect(info.agentAccounts, isEmpty);
      expect(info.agentAccountProfiles, ['agy']);
      expect(info.supportsAgentAccountProfiles('agy'), isTrue);
      expect(info.supportsAgentAccounts('agy'), isTrue);
      expect(info.supportsAgentAccounts('claude'), isFalse);
    });

    test('accountLoginShellArgsFromLaunch 正确处理引号、空格与 env 环境变量', () {
      const launch = AgentAccountLoginLaunch(
        args: ['acp', '--gemini-dir', "/tmp/my 'profile' dir/agy", '--login'],
        env: {'AGY_CLI_FORCE_FILE_TOKEN_STORAGE': '1', 'AGY_CLI_DISABLE_AUTO_UPDATE': 'true', 'BAD-KEY': 'ignored'},
      );
      final args = accountLoginShellArgsFromLaunch('agy', launch, executable: '/opt/my agy/bin/agy');
      expect(args.first, '-c');
      expect(
        args[1],
        "env AGY_CLI_DISABLE_AUTO_UPDATE='true' AGY_CLI_FORCE_FILE_TOKEN_STORAGE='1' "
        "'/opt/my agy/bin/agy' 'acp' '--gemini-dir' '/tmp/my '\\''profile'\\'' dir/agy' '--login'",
      );
    });

    testWidgets('新增账号调用 POST /accounts 并按 login.args 与 login.env 启动终端登录', (tester) async {
      final api = AccountsApi(
        agentAccountsCap: const [],
        agentAccountProfilesCap: const ['agy'],
        agentAccountSwitchesCap: const ['agy'],
        initialList: {
          'cli': 'agy',
          'supported': true,
          'mode': 'profile_dir',
          'activeAccountId': 'a-def',
          'generation': 0,
          'locked': false,
          'slot': {
            'loggedIn': true,
            'captured': true,
            'needsCapture': false,
            'identityKnown': true,
            'identityStatus': 'matched',
            'backend': 'profile-dir',
          },
          'accounts': [
            {..._acct(id: 'a-def', name: '个人默认', status: 'active', active: true), 'storageMode': 'default'},
          ],
        },
      );
      await _openAgentDetail(tester, api, cliId: 'agy');
      expect(find.text('默认目录'), findsOneWidget);

      await tester.tap(find.widgetWithText(TapButton, '新增账号'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TapButton, '创建并前往登录'), findsOneWidget);

      await tester.tap(find.widgetWithText(TapButton, '创建并前往登录'));
      await tester.pumpAndSettle();

      // 走 POST /accounts，不覆写默认 ~/.gemini。
      expect(api.sent('POST', '/agents/agy/accounts'), hasLength(1));
      expect(api.sent('POST', '/agents/agy/accounts/capture'), isEmpty);
      final createdSessions = api.sent('POST', '/sessions');
      expect(createdSessions, hasLength(1));
      final sessionBody = createdSessions.single.$3! as Map;
      expect(sessionBody['agent'], 'shell');
      final shellArgs = (sessionBody['args']! as List).cast<String>();
      expect(shellArgs[0], '-c');
      expect(shellArgs[1], contains("AGY_CLI_FORCE_FILE_TOKEN_STORAGE='1'"));
      expect(shellArgs[1], contains("'--gemini-dir'"));
      expect(shellArgs[1], contains("'--login'"));
    });

    testWidgets('需重新登录账号显示状态与「重新登录」，迁移卡片支持「清理旧版文件」，切换确认不提外部重启', (tester) async {
      final api = AccountsApi(
        agentAccountsCap: const [],
        agentAccountProfilesCap: const ['agy'],
        agentAccountSwitchesCap: const ['agy'],
        initialList: {
          'cli': 'agy',
          'supported': true,
          'mode': 'profile_dir',
          'activeAccountId': 'a-def',
          'generation': 2,
          'locked': false,
          'hasLegacyFiles': true,
          'migrationNotice': '多账号管理已改为独立配置目录，不再保管登录令牌，请通过官方登录重新验证账号「旧备用号」',
          'slot': {
            'loggedIn': true,
            'captured': true,
            'needsCapture': false,
            'identityKnown': true,
            'identityStatus': 'matched',
            'backend': 'profile-dir',
          },
          'accounts': [
            {..._acct(id: 'a-def', name: '默认主号', status: 'active', active: true), 'storageMode': 'default'},
            {..._acct(id: 'a-work', name: '工作账号', status: 'parked', active: false), 'storageMode': 'profile'},
            {
              ..._acct(id: 'a-old', name: '旧备用号', status: 'needs_relogin', active: false),
              'storageMode': 'legacy',
              'needsRelogin': true,
              'reloginNotice': '多账号管理已改为独立配置目录，不再保管登录令牌，请通过官方登录重新验证账号「旧备用号」',
            },
          ],
        },
      );
      await _openAgentDetail(tester, api, cliId: 'agy');

      // 迁移提示与旧账号状态。
      expect(find.byKey(const ValueKey('account-migration-card')), findsOneWidget);
      expect(find.text('需重新登录'), findsOneWidget);
      expect(find.widgetWithText(TapButton, '重新登录'), findsOneWidget);

      // 切换确认文案统一使用 Antigravity 显示名且不要求重启外部终端。
      await tester.tap(find.widgetWithText(TapButton, '切换到此账号'));
      await tester.pumpAndSettle();
      expect(find.textContaining('新启动与重新连接的 Antigravity 会话'), findsOneWidget);
      expect(find.textContaining('外部终端中的 Antigravity 不受影响'), findsOneWidget);
      expect(find.textContaining('agy 会话'), findsNothing);
      await tester.tap(find.widgetWithText(TapButton, '取消'));
      await tester.pumpAndSettle();

      // 点击旧账号「重新登录」调用 POST /accounts/a-old/login 并打开终端。
      await tester.tap(find.widgetWithText(TapButton, '重新登录'));
      await tester.pumpAndSettle();
      expect(api.sent('POST', '/agents/agy/accounts/a-old/login'), hasLength(1));
      final shellArgs = ((api.sent('POST', '/sessions').last.$3! as Map)['args']! as List).cast<String>();
      expect(shellArgs[1], contains('/accounts/agy/a-old/profile'));
      expect(shellArgs[1], contains("AGY_CLI_FORCE_FILE_TOKEN_STORAGE='1'"));
    });

    testWidgets('从终端完成新增或重新登录并重开设置页后，自动清除「待返回」提示并显示登录完成通知', (tester) async {
      final api = AccountsApi(
        agentAccountsCap: const [],
        agentAccountProfilesCap: const ['agy'],
        agentAccountSwitchesCap: const ['agy'],
        initialList: {
          'cli': 'agy',
          'supported': true,
          'mode': 'profile_dir',
          'activeAccountId': 'a-def',
          'generation': 0,
          'locked': false,
          'slot': {
            'loggedIn': true,
            'captured': true,
            'needsCapture': false,
            'identityKnown': true,
            'identityStatus': 'matched',
            'backend': 'profile-dir',
          },
          'accounts': [
            {..._acct(id: 'a-def', name: '默认主号', status: 'active', active: true), 'storageMode': 'default'},
          ],
        },
      );
      Session? launchedSession;
      await _openAgentDetail(tester, api, cliId: 'agy', onOpenSession: (session) => launchedSession = session);

      // 1) 點擊新增帳號 -> 命名並開啟終端（觸發 onOpenSession，模擬關閉設定頁跳轉至終端）。
      await tester.tap(find.widgetWithText(TapButton, '新增账号'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TapButton, '创建并前往登录'));
      await tester.pumpAndSettle();
      expect(launchedSession, isNotNull);
      expect(hasPendingTerminalAccountAdd(null, 'agy'), isTrue);

      // 徹底卸載設定頁（模擬設定對話框已關閉，原 _AgentAccountsSectionState 已被 dispose）。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      // 2) 尚未在終端完成登入（status 仍為 needs_login）就先重開設定頁：應保留待返回提示。
      await _openAgentDetail(tester, api, cliId: 'agy');
      expect(find.text('如已在终端完成登录，请点击「刷新」查看账号登录状态。'), findsOneWidget);
      expect(hasPendingTerminalAccountAdd(null, 'agy'), isTrue);

      // 再次卸載設定頁，模擬使用者回到終端完成官方登入（後端狀態變為 parked），隨後重開設定頁。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      api.listState = {
        ...api.listState,
        'accounts': [
          for (final item in (api.listState['accounts']! as List).cast<Map<String, Object?>>())
            if (item['id'] == 'acct-prof-1') {...item, 'status': 'parked'} else item,
        ],
      };

      // 3) 重新打開設定頁後：「待返回」提示立即清除，並顯示登入完成提示與「切换到此账号」按鈕。
      await _openAgentDetail(tester, api, cliId: 'agy');
      expect(hasPendingTerminalAccountAdd(null, 'agy'), isFalse);
      expect(find.text('如已在终端完成登录，请点击「刷新」查看账号登录状态。'), findsNothing);
      expect(find.text('为新账号创建独立配置目录并在终端完成官方登录，不影响当前默认登录。'), findsOneWidget);
      expect(find.text('账号「账号 1」已完成登录，现在可以切换使用。'), findsOneWidget);
      expect(find.widgetWithText(TapButton, '切换到此账号'), findsOneWidget);

      // 4) 若再次新增待登入帳號但未登入、直接重開設定頁將其刪除，待返回提示亦一併清除。
      await tester.tap(find.widgetWithText(TapButton, '新增账号'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TapButton, '创建并前往登录'));
      await tester.pumpAndSettle();
      expect(hasPendingTerminalAccountAdd(null, 'agy'), isTrue);

      await _openAgentDetail(tester, api, cliId: 'agy');
      expect(find.text('如已在终端完成登录，请点击「刷新」查看账号登录状态。'), findsOneWidget);
      final deleteButtons = find.widgetWithText(TapButton, '删除');
      await tester.tap(deleteButtons.last);
      await tester.pumpAndSettle();
      // 防連點武裝按鈕：先點一次進入武裝，等待後第二次確認刪除。
      final confirmDelete = find.widgetWithText(DangerButton, '确认删除');
      await tester.tap(confirmDelete);
      await tester.pump(const Duration(milliseconds: 650));
      await tester.tap(confirmDelete);
      await tester.pumpAndSettle();
      expect(hasPendingTerminalAccountAdd(null, 'agy'), isFalse);
      expect(find.text('如已在终端完成登录，请点击「刷新」查看账号登录状态。'), findsNothing);
    });

    testWidgets('Antigravity 总览顶部副标题与未创建 settings.json 文案采用书面语', (tester) async {
      final api =
          AccountsApi(
              agentAccountsCap: const [],
              agentAccountProfilesCap: const ['agy'],
              agentAccountSwitchesCap: const ['agy'],
              extraCapabilities: const {'agentFiles': true},
            )
            ..statusOverride = const {'version': '1.5.23'}
            ..filesResponse = const [
              {
                'id': 'settings',
                'label': 'settings.json',
                'path': '~/.gemini/antigravity-cli/settings.json',
                'format': 'json',
                'note': 'Antigravity CLI 的模型、权限与终端设置',
                'exists': false,
              },
            ];

      await _openAgentDetail(tester, api, cliId: 'agy');
      expect(find.text('已检测到'), findsOneWidget);
      expect(find.text('找到了'), findsNothing);
      expect(find.text('尚未创建，点击新建'), findsOneWidget);
      expect(find.textContaining('还没有，点了新建'), findsNothing);
    });
  });
}
