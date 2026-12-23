// 帳號切換前端測試：配置綁定帳號、「使用此配置」立即換帳號，以及本機登入與各會話重新連接的進度
// （lib/pages/settings/account_switch.dart、agent_profiles_page.dart、profile_sheet.dart）。以假的接口覆蓋能力 `agentAccountSwitches`、
// `POST /agents/agy/account-switches`、`GET …/{operationId}`。
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart' show Session;
import 'package:tap_code/logic/agent_profiles.dart';
import 'package:tap_code/logic/team.dart' show TeamSummary;
import 'package:tap_code/pages/settings/account_switch.dart' show AccountSwitchPanel;
import 'package:tap_code/pages/settings/agent_detail.dart';
import 'package:tap_code/pages/settings/agent_profiles_page.dart' show ProfileCard;
import 'package:tap_code/pages/settings/parts.dart' show IconSquare;
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'settings_test.dart' show FakeApi, FakeWorkspace;

/// 三組：工作账号（正在用，綁工作账号）、个人账号（綁个人账号）、中转站（沒綁）。
List<Map<String, Object?>> _summaries() => [
  {'id': 'work', 'name': '工作账号', 'env': [], 'args': [], 'accountId': 'acc_work'},
  {'id': 'personal', 'name': '个人账号', 'env': [], 'args': [], 'accountId': 'acc_personal'},
  {'id': 'relay', 'name': '中转站', 'env': [], 'args': []},
];

class _AgyApi extends FakeApi {
  /// 後端能不能替 agy 立即換帳號（`capabilities.agentAccountSwitches`）。
  var capable = true;
  var defaultProfile = 'work';

  /// 本機現在登入的帳號（換帳號成功後換成那一組綁的）。
  var activeAccount = 'acc_work';

  /// 伺服器設定中的 Antigravity 風險確認狀態（既有切換測試預設已確認）。
  var riskAcknowledged = true;

  /// 換帳號的 POST 等它完成才回；[switchError] 給了時回失敗。
  Completer<void>? hold;
  ApiError? switchError;
  Map<String, Object?> accepted = {
    'operationId': 'op1',
    'phase': 'committed',
    'slotStatus': 'switched',
    'activeAccountId': 'acc_personal',
    'generation': 4,
  };

  /// 查進度一次回一個，用完了照最後一個回。
  final progress = <Map<String, Object?>>[];
  var _read = 0;

  /// 查進度回 404（操作已不在）。
  var gone = false;

  Map<String, Object?> _agent() => {
    'id': 'agy',
    'name': 'Antigravity',
    'available': true,
    'executable': '/usr/bin/agy',
    'profiles': _summaries(),
    'defaultProfile': defaultProfile,
  };

  Object? _own(String method, String path, Object? body) {
    switch ((method, path)) {
      case ('GET', '/info'):
        return {
          'backendId': 'b1',
          'host': 'test',
          'agents': [_agent()],
          'capabilities': {
            'agentChecks': true,
            'profileApply': true,
            if (capable) 'agentAccountSwitches': ['agy'],
          },
        };
      case ('GET', '/agents/agy/accounts'):
        return {
          'cli': 'agy',
          'supported': true,
          'activeAccountId': activeAccount,
          'generation': 3,
          'locked': false,
          'riskAcknowledged': riskAcknowledged,
          'slot': {'loggedIn': true, 'captured': true, 'needsCapture': false},
          'accounts': [
            for (final (id, name) in [('acc_work', '工作账号'), ('acc_personal', '个人账号')])
              {
                'id': id,
                'cli': 'agy',
                'name': name,
                'status': id == activeAccount ? 'active' : 'parked',
                'active': id == activeAccount,
              },
          ],
        };
      case ('PUT', '/agents/agy/accounts/risk-ack'):
        riskAcknowledged = true;
        return {'cli': 'agy', 'riskAcknowledged': true};
      case ('GET', final p) when p.startsWith('/agents/agy/profiles/'):
        final id = p.split('/').last;
        final summary = _summaries().firstWhere((item) => item['id'] == id);
        return {...summary, 'env': const []};
      case ('PUT', final p) when RegExp(r'^/agents/agy/profiles/[^/]+$').hasMatch(p):
        return _agent();
      case ('PUT', final p) when p.endsWith('/default'):
        defaultProfile = p.split('/')[4];
        return _agent();
    }
    return null;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) {
    if (path.startsWith('/agents/agy/account-switches/')) {
      requests.add(('GET', path, null));
      if (gone) return Future.error(const ApiError('没有这个操作', 404));
      final answer = progress[_read < progress.length ? _read++ : progress.length - 1];
      return Future.value(jsonDecode(jsonEncode(answer)) as T);
    }
    final own = _own('GET', path, null);
    if (own == null) return super.get<T>(path);
    requests.add(('GET', path, null));
    return Future.value(jsonDecode(jsonEncode(own)) as T);
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    if (path == '/agents/agy/account-switches') {
      requests.add(('POST', path, body));
      await hold?.future;
      if (switchError case final error?) throw error;
      defaultProfile = (body! as Map)['profileId'] as String;
      activeAccount = _summaries().firstWhere((item) => item['id'] == defaultProfile)['accountId']! as String;
      return jsonDecode(jsonEncode(accepted)) as T;
    }
    return super.post<T>(path, body);
  }

  @override
  Future<T> put<T>(String path, [Object? body]) {
    final own = _own('PUT', path, body);
    if (own == null) return super.put<T>(path, body);
    requests.add(('PUT', path, body));
    return Future.value(jsonDecode(jsonEncode(own)) as T);
  }

  List<(String, String, Object?)> sent(String method, String path) => [
    for (final request in requests)
      if (request.$1 == method && request.$2 == path) request,
  ];
}

class _AgyWorkspace extends FakeWorkspace {
  _AgyWorkspace(super.servers);

  final _AgyApi mine = _AgyApi();

  @override
  FakeApi get api => mine;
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

Session _session(String id, String title, {String profile = 'work'}) => Session.fromJson({
  'id': id,
  'projectId': 'p1',
  'title': title,
  'agent': 'agy',
  'createdAt': 1,
  'status': 'running',
  'profile': profile,
});

/// 打開 agy 的「多组配置」那一頁（推入的一頁；手機 390×844，[desktop] 時 1280×860）。
Future<(_AgyApi, Prefs)> _open(
  WidgetTester tester, {
  void Function(_AgyWorkspace workspace)? setup,
  Prefs? prefs,
  bool desktop = false,
  Brightness brightness = Brightness.light,
}) async {
  final workspace = _AgyWorkspace(Servers(MemoryStore()));
  setup?.call(workspace);
  workspace.space
    ..sessions = [
      _session('s1', '登录页重构'),
      _session('s2', '登录与设置重构组-后端开发'),
      _session('s3', '设置页'),
      _session('s4', '文档整理'),
    ]
    ..teams = [
      TeamSummary.fromJson({
        'id': 'team_1',
        'name': '登录与设置重构组',
        'projectId': 'p1',
        'members': [
          {'sessionId': 's2', 'displayName': '后端开发', 'role': 'member'},
        ],
      }),
    ];
  final stored = prefs ?? Prefs.memory();
  final controller = SettingsController(
    workspace: workspace,
    prefs: stored,
    servers: Servers(MemoryStore()),
    touch: !desktop,
  );
  addTearDown(controller.dispose);
  await tester.pump();
  final scope = agentScopeOf(controller, 'agy');
  tester.view
    ..physicalSize = desktop ? const Size(1280, 860) : const Size(390, 844)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  // 主題包在導覽器外面：下拉選單的浮層也拿得到。
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: brightness),
      builder: (context, child) => UiScale(
        touch: !desktop,
        child: TapThemeScope(
          brightness: brightness,
          child: DefaultTextStyle.merge(
            style: const TextStyle(fontFamily: testSans),
            child: child!,
          ),
        ),
      ),
      home: SettingsScope(
        controller: controller,
        child: _Opener(
          open: (context) => openLevel(
            context,
            title: '多组配置',
            back: 'Antigravity',
            builder: (_) => AgentSubpage(scope: scope, page: 'profiles'),
          ),
        ),
      ),
    ),
  );
  await _settle(tester);
  return (workspace.mine, stored);
}

/// 換帳號時說明塊有轉圈的動畫，等不到畫面停下來：固定推進幾格（共 0.5 秒，比查進度的間隔短）。
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// 推到下一次查進度（間隔 2 秒）之後。
Future<void> _nextPoll(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 1600));
  await _settle(tester);
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await _settle(tester);
  await tester.tap(target);
  await _settle(tester);
}

ProfileCard _card(WidgetTester tester, String name) => tester.widget<ProfileCard>(
  find.byWidgetPredicate((widget) => widget is ProfileCard && widget.profile.name == name),
);

const _sessions = [
  {'oldId': 's1', 'newId': 's1b', 'status': 'reconnected'},
  {'oldId': 's2', 'status': 'failed', 'reason': '原对话无法恢复'},
  {'oldId': 's3', 'status': 'scheduled'},
  {'oldId': 's4', 'status': 'nextLaunch'},
];

/// 結束時收掉頁面（查進度的計時器跟著取消）。
Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump();
}

void main() {
  test('accountSwitchSupported：只认 capabilities.agentAccountSwitches 列出的 CLI', () {
    expect(
      accountSwitchSupported({
        'agentAccountSwitches': ['agy'],
      }, 'agy'),
      isTrue,
    );
    expect(
      accountSwitchSupported({
        'agentAccountSwitches': ['agy'],
      }, 'codex'),
      isFalse,
    );
    expect(accountSwitchSupported({'agentAccountSwitches': true}, 'agy'), isFalse);
    expect(accountSwitchSupported({}, 'agy'), isFalse);
  });

  test('AccountSwitch：部分失败不算全部成功；漂移不算已切换；全部有结果、看守收尾才停止查询', () {
    final partial = AccountSwitch.fromJson({
      'phase': 'committed',
      'slotStatus': 'switched',
      'watchStatus': 'watching',
      'sessions': _sessions,
    }, operationId: 'op1');
    expect((partial.operationId, partial.switched, partial.drifted, partial.done), ('op1', true, false, false));
    expect(accountSessionsSummary(partial, 'Antigravity'), '共 4 个会话：1 个已重新连接，1 个等待重新连接，1 个重新连接失败，1 个下次启动时生效。');
    final drift = partial.merge(AccountSwitch.fromJson({'watchStatus': 'driftDetected', 'sessions': _sessions}));
    expect((drift.switched, drift.drifted), (true, true));
    final finished = AccountSwitch.fromJson({
      'phase': 'committed',
      'slotStatus': 'switched',
      'watchStatus': 'completed',
      'sessions': [
        {'oldId': 's1', 'status': 'reconnected'},
        {'oldId': 's2', 'status': 'reconnected'},
      ],
    });
    expect((finished.done, accountSessionsSummary(finished, 'Antigravity')), (true, '2 个会话均已重新连接。'));
    // 只有 POST 的 202、還沒提交：不算已切換。
    final accepted = AccountSwitch.fromJson({'operationId': 'op2', 'phase': 'switching'});
    expect((accepted.switched, accepted.failed, accepted.busy), (false, false, true));
    expect(AccountSwitch.fromJson({'phase': 'failed', 'error': '目标账号的登录已失效'}).failed, isTrue);
  });

  testWidgets('后端没有这项能力：不读账号、卡片与编辑面板都不显示账号，「使用此配置」照旧只改默认，保存时保留绑定', (tester) async {
    final (api, _) = await _open(tester, setup: (workspace) => workspace.mine.capable = false);
    expect(api.sent('GET', '/agents/agy/accounts'), isEmpty);
    expect(find.text('账号'), findsNothing);
    await _tap(tester, find.bySemanticsLabel(RegExp('^使用配置「个人账号」')).last);
    expect(api.sent('PUT', '/agents/agy/profiles/personal/default'), hasLength(1));
    expect(api.sent('POST', '/agents/agy/account-switches'), isEmpty);
    // 編輯面板：沒有「登录账号」，保存時照讀到的綁定送回。
    await _tap(tester, find.bySemanticsLabel('编辑配置「中转站」').last);
    expect(find.bySemanticsLabel('登录账号'), findsNothing);
    await _close(tester);
  });

  testWidgets('编辑面板绑定账号与解除绑定：存在配置的 accountId', (tester) async {
    final (api, _) = await _open(tester);
    expect(api.sent('GET', '/agents/agy/accounts'), isNotEmpty);
    // 卡片寫綁定的帳號。
    expect(find.text('个人账号'), findsWidgets);
    await _tap(tester, find.bySemanticsLabel('编辑配置「中转站」').last);
    await _tap(tester, find.bySemanticsLabel('登录账号').last);
    expect(find.text('不绑定'), findsWidgets);
    expect(find.text('工作账号（当前登录）'), findsOneWidget);
    // 選了就存（沒有「保存」）。
    await _tap(tester, find.text('个人账号').last);
    final bound = api.sent('PUT', '/agents/agy/profiles/relay');
    expect((bound.single.$3! as Map)['accountId'], 'acc_personal');
    await _tap(tester, find.bySemanticsLabel('返回多组配置').last);

    await _tap(tester, find.bySemanticsLabel('编辑配置「个人账号」').last);
    await _tap(tester, find.bySemanticsLabel('登录账号').last);
    await _tap(tester, find.text('不绑定').last);
    final unbound = api.sent('PUT', '/agents/agy/profiles/personal');
    expect((unbound.single.$3! as Map).containsKey('accountId'), isFalse);
    await _close(tester);
  });

  testWidgets('使用绑了账号的配置：只送一笔换账号，送出中其他卡片停用，换好后分开写本机登录与各会话', (tester) async {
    final (api, prefs) = await _open(tester);
    api
      ..hold = Completer<void>()
      ..progress.add({
        'phase': 'committed',
        'slotStatus': 'switched',
        'activeAccountId': 'acc_personal',
        'generation': 4,
        'watchStatus': 'watching',
        'externalAction': 'restartExternal',
        'sessions': _sessions,
      });
    api.requests.clear();
    await _tap(tester, find.bySemanticsLabel(RegExp('^使用配置「个人账号」')).last);
    // 只送一筆換帳號，不先改預設、不一鍵切換。
    final posts = api.sent('POST', '/agents/agy/account-switches');
    expect(posts, hasLength(1));
    final body = posts.single.$3! as Map;
    expect(body['profileId'], 'personal');
    expect((body['requestId'] as String).length, greaterThanOrEqualTo(16));
    expect(api.requests.where((request) => request.$2.endsWith('/default') || request.$2.endsWith('/apply')), isEmpty);
    // 送出中：說明塊寫正在切換，其他卡片的操作與「收起」都停用。
    expect(find.text('正在切换本机登录到「个人账号」…'), findsOneWidget);
    expect(_card(tester, '中转站').onUse, isNull);
    expect(_card(tester, '中转站').onEdit, isNull);
    expect(_card(tester, '个人账号').switching, isTrue);
    expect(
      tester.widget<IconSquare>(find.byWidgetPredicate((widget) => widget is IconSquare && widget.label == '收起')).onTap,
      isNull,
    );

    api.hold!.complete();
    await _settle(tester);
    expect(prefs.accountSwitches, {'|agy': 'op1'});
    expect(find.text('本机登录已切换到「个人账号」。新会话默认使用「个人账号」。'), findsOneWidget);
    // 換好了：重讀 /info（新會話預設換成這一組）。
    expect(api.sent('GET', '/info'), isNotEmpty);
    expect(_card(tester, '中转站').onUse, isNotNull);

    // 查進度：每個會話一列，部分失敗不寫成全部成功，外部 agy 的提示。
    await _nextPoll(tester);
    expect(api.sent('GET', '/agents/agy/account-switches/op1'), hasLength(1));
    expect(find.bySemanticsLabel('登录页重构：已重新连接'), findsOneWidget);
    expect(find.bySemanticsLabel('登录与设置重构组-后端开发：重新连接失败：原对话无法恢复'), findsOneWidget);
    expect(find.bySemanticsLabel('设置页：已排定，这一轮结束后重新连接'), findsOneWidget);
    expect(find.bySemanticsLabel('文档整理：下次启动时生效'), findsOneWidget);
    expect(find.textContaining('团队成员', findRichText: true), findsOneWidget);
    expect(find.text('共 4 个会话：1 个已重新连接，1 个等待重新连接，1 个重新连接失败，1 个下次启动时生效。'), findsOneWidget);
    expect(find.textContaining('均已重新连接'), findsNothing);
    expect(find.text('请重新启动外部 agy：终端或编辑器中已打开的 agy 仍在使用原账号。'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('换好之后本机登录被改过：写「曾切换成功，目前待确认」，不再写已切换；需要人工确认时另写怎么处理', (tester) async {
    final (api, _) = await _open(tester);
    api.progress
      ..add({'phase': 'committed', 'slotStatus': 'switched', 'watchStatus': 'driftDetected', 'sessions': _sessions})
      ..add({'phase': 'committed', 'slotStatus': 'switched', 'watchStatus': 'needsManual', 'sessions': _sessions});
    await _tap(tester, find.bySemanticsLabel(RegExp('^使用配置「个人账号」')).last);
    await _nextPoll(tester);
    expect(find.text('曾切换成功，目前待确认：本机登录已变化，尚未确认当前账号。'), findsOneWidget);
    expect(find.textContaining('本机登录已切换到'), findsNothing);
    expect(find.text('正在核对当前登录，核对完成前不以该账号启动或重新连接会话。'), findsOneWidget);
    await _nextPoll(tester);
    expect(find.text('已暂停以该账号启动或重新连接会话。请关闭外部仍在运行的 Antigravity，然后再次点击「使用此配置」。'), findsOneWidget);
    // 正在用的那一組也放「使用此配置」（再按一次換回綁定的帳號）。
    expect(_card(tester, '个人账号').useAgain, isTrue);
    await _close(tester);
  });

  testWidgets('换账号失败：写本机登录未切换与原因，卡片恢复可用', (tester) async {
    final (api, prefs) = await _open(tester);
    api.switchError = const ApiError('目标账号的登录已失效，请重新授权', 409);
    await _tap(tester, find.bySemanticsLabel(RegExp('^使用配置「个人账号」')).last);
    expect(find.text('本机登录未切换：目标账号的登录已失效，请重新授权'), findsOneWidget);
    expect(prefs.accountSwitches, isEmpty);
    expect(_card(tester, '中转站').onUse, isNotNull);
    await _close(tester);
  });

  testWidgets('全部接回、看守收尾后不再查询；收起后重新打开页面不再查回', (tester) async {
    final (api, prefs) = await _open(tester);
    api.progress.add({
      'phase': 'committed',
      'slotStatus': 'switched',
      'watchStatus': 'completed',
      'sessions': [
        {'oldId': 's1', 'newId': 's1b', 'status': 'reconnected'},
        {'oldId': 's3', 'newId': 's3b', 'status': 'reconnected'},
      ],
    });
    await _tap(tester, find.bySemanticsLabel(RegExp('^使用配置「个人账号」')).last);
    await _nextPoll(tester);
    expect(find.text('2 个会话均已重新连接。'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    expect(api.sent('GET', '/agents/agy/account-switches/op1'), hasLength(1));
    await _tap(tester, find.bySemanticsLabel('收起').last);
    expect(prefs.accountSwitches, isEmpty);
    expect(find.textContaining('均已重新连接'), findsNothing);
    await _close(tester);
  });

  testWidgets('简化后端不回 watchStatus 时，全部会话接回后立即停止查询并显示外部重启提示', (tester) async {
    final (api, _) = await _open(tester);
    api.progress.add({
      'phase': 'committed',
      'slotStatus': 'switched',
      'externalAction': 'restartExternal',
      'sessions': [
        {'oldId': 's1', 'newId': 's1b', 'status': 'reconnected'},
        {'oldId': 's3', 'newId': 's3b', 'status': 'reconnected'},
      ],
    });
    await _tap(tester, find.bySemanticsLabel(RegExp('^使用配置「个人账号」')).last);
    await _nextPoll(tester);
    expect(find.text('2 个会话均已重新连接。'), findsOneWidget);
    expect(find.text('请重新启动外部 agy：终端或编辑器中已打开的 agy 仍在使用原账号。'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    expect(api.sent('GET', '/agents/agy/account-switches/op1'), hasLength(1));
    await _close(tester);
  });

  testWidgets('简化后端没有会话时第一次 GET 即停止轮询', (tester) async {
    final (api, _) = await _open(tester);
    api.progress.add({
      'phase': 'committed',
      'slotStatus': 'switched',
      'externalAction': 'restartExternal',
      'sessions': const <Object?>[],
    });
    await _tap(tester, find.bySemanticsLabel(RegExp('^使用配置「个人账号」')).last);
    await _nextPoll(tester);
    expect(find.textContaining('没有已连接的'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    expect(api.sent('GET', '/agents/agy/account-switches/op1'), hasLength(1));
    await _close(tester);
  });

  testWidgets('已换号但配置未设为默认或个别会话失败：仍显示已切换到该账号，另列错误与会话失败原因', (tester) async {
    final (api, _) = await _open(tester);
    api.progress.add({
      'phase': 'committed',
      'slotStatus': 'switched',
      'activeAccountId': 'acc_personal',
      'externalAction': 'restartExternal',
      'error': '未能将配置设为默认：配置已删除',
      'sessions': [
        {'oldId': 's1', 'status': 'failed', 'reason': '无法确认原对话，已保留原会话'},
        {'oldId': 's4', 'status': 'nextLaunch'},
      ],
    });
    await _tap(tester, find.bySemanticsLabel(RegExp('^使用配置「个人账号」')).last);
    await _nextPoll(tester);
    expect(find.text('本机登录已切换到「个人账号」。'), findsOneWidget);
    expect(find.textContaining('本机登录未切换'), findsNothing);
    expect(
      find.descendant(of: find.byType(AccountSwitchPanel), matching: find.textContaining('新会话默认使用')),
      findsNothing,
    );
    expect(find.text('未能将配置设为默认：配置已删除'), findsOneWidget);
    expect(find.bySemanticsLabel('登录页重构：重新连接失败：无法确认原对话，已保留原会话'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    expect(api.sent('GET', '/agents/agy/account-switches/op1'), hasLength(1));
    await _close(tester);
  });

  // 設 TAP_ACCOUNT_SHOTS 時另存截圖（不進 test/goldens/）：換號進度（部分失敗、外部提示）、綁定帳號的編輯面板、
  // 換好後本機登入被改過。電腦 1280×860、手機 390×844，淺色與深色。
  if (Platform.environment['TAP_ACCOUNT_SHOTS'] case final dir?) {
    for (final desktop in [true, false]) {
      for (final brightness in Brightness.values) {
        final name = '${desktop ? 'desktop-1280' : 'mobile-390'}-${brightness.name}';
        testWidgets('截图：换号进度、绑定账号、待确认（$name）', (tester) async {
          final (api, _) = await _open(tester, desktop: desktop, brightness: brightness);
          api.progress
            ..add({
              'phase': 'committed',
              'slotStatus': 'switched',
              'activeAccountId': 'acc_personal',
              'watchStatus': 'watching',
              'externalAction': 'restartExternal',
              'sessions': _sessions,
            })
            ..add({
              'phase': 'committed',
              'slotStatus': 'switched',
              'watchStatus': 'needsManual',
              'sessions': _sessions,
            });
          await _tap(tester, find.bySemanticsLabel(RegExp('^使用配置「个人账号」')).last);
          await _nextPoll(tester);
          await tester.pump(const Duration(milliseconds: 300));
          await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/account-progress-$name.png'));
          await _nextPoll(tester);
          await tester.pump(const Duration(milliseconds: 300));
          await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/account-drift-$name.png'));
          await _tap(tester, find.bySemanticsLabel('编辑配置「中转站」').last);
          await tester.pump(const Duration(milliseconds: 600));
          await _tap(tester, find.bySemanticsLabel('登录账号').last);
          await _tap(tester, find.text('工作账号').last);
          // 捲回面板最上面（名稱與「账号」一組都在畫面上）。
          await tester.ensureVisible(find.text('名称').last);
          await tester.pump(const Duration(milliseconds: 600));
          await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/account-bind-$name.png'));
          await _close(tester);
        });
      }
    }
  }

  testWidgets('重新打开页面：照记着的操作 ID 查回进度；操作已不在时不显示', (tester) async {
    final prefs = Prefs.memory()..accountSwitches = {'|agy': 'op9'};
    final (api, _) = await _open(
      tester,
      prefs: prefs,
      setup: (workspace) => workspace.mine
        ..defaultProfile = 'personal'
        ..progress.add({
          'phase': 'committed',
          'slotStatus': 'switched',
          'activeAccountId': 'acc_personal',
          'watchStatus': 'watching',
          'sessions': [
            {'oldId': 's1', 'status': 'reconnecting'},
          ],
        }),
    );
    expect(api.sent('GET', '/agents/agy/account-switches/op9'), hasLength(1));
    expect(find.text('本机登录已切换到「个人账号」。新会话默认使用「个人账号」。'), findsOneWidget);
    expect(find.bySemanticsLabel('登录页重构：正在重新连接…'), findsOneWidget);
    await _close(tester);

    final again = Prefs.memory()..accountSwitches = {'|agy': 'op9'};
    final (gone, _) = await _open(tester, prefs: again, setup: (workspace) => workspace.mine.gone = true);
    expect(gone.sent('GET', '/agents/agy/account-switches/op9'), hasLength(1));
    expect(find.textContaining('本机登录'), findsNothing);
    expect(again.accountSwitches, isEmpty);
    await _close(tester);
  });

  testWidgets('多组配置页切换 Antigravity 绑定账号：首次须确认风险并写入服务器设置，之后不再询问', (tester) async {
    final (api, _) = await _open(
      tester,
      desktop: true,
      setup: (workspace) {
        workspace.mine
          ..riskAcknowledged = false
          ..progress.add({
            'phase': 'committed',
            'slotStatus': 'switched',
            'activeAccountId': 'acc_personal',
            'sessions': const <Object?>[],
          });
      },
    );
    expect(find.byKey(const ValueKey('account-risk-notice:agy')), findsOneWidget);

    // 首次点击绑定账号配置：弹出风险确认，取消时不发起切换。
    await _tap(tester, find.bySemanticsLabel(RegExp('^使用配置「个人账号」')).last);
    expect(find.text('我已知晓风险，继续'), findsOneWidget);
    await _tap(tester, find.text('取消').last);
    expect(api.sent('PUT', '/agents/agy/accounts/risk-ack'), isEmpty);
    expect(api.sent('POST', '/agents/agy/account-switches'), isEmpty);

    // 再次点击并确认风险：写入服务器设置后再发起切换。
    await _tap(tester, find.bySemanticsLabel(RegExp('^使用配置「个人账号」')).last);
    await _tap(tester, find.text('我已知晓风险，继续').last);
    await tester.pumpAndSettle();
    expect(api.sent('PUT', '/agents/agy/accounts/risk-ack'), hasLength(1));
    expect(api.sent('POST', '/agents/agy/account-switches'), hasLength(1));
    await _close(tester);
  });
}
