// 私密寫入 `.env` 卡片與會話畫面整合測試：
// 涵蓋新舊內核能力判斷、新增與覆寫鍵、草稿追加不覆蓋且零自動發送、未忽略檔案勾選 .gitignore、
// 非加密非本機連線停用保存、切換會話清空記憶體 vs 退到背景保留記憶體並自動重遮、手機軟鍵盤收起聊天輸入框、409 輸入權交接。
import 'dart:convert';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/rendering.dart' show SemanticsNode;
import 'package:flutter/services.dart' show LogicalKeyboardKey, MethodCall, SystemChannels;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/backend_info.dart';
import 'package:tap_code/logic/secret_env.dart';
import 'package:tap_code/pages/session/composer.dart' show Composer;
import 'package:tap_code/pages/session/secret_env_card.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/away_store.dart';
import 'package:tap_code/state/draft_store.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show TapButton;
import 'package:tap_code/ui/secret_eye.dart' show SecretController, SecretEye;
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'settings_test.dart' show fakeInfo;
import 'test_now.dart';

int get _now => testNow;

class _TestSecretApi extends Api {
  _TestSecretApi(String address, {String base = '/api/v1', this.handler}) : super(address, 'test-token', base);

  final Object? Function(String method, String path, Object? body)? handler;
  final requests = <(String, String, Object?)>[];

  Object? _reply(String method, String path, Object? body) {
    requests.add((method, path, body));
    if (handler != null) {
      final res = handler!(method, path, body);
      if (res is ApiError) throw res;
      if (res != null) return res;
    }
    if (method == 'GET' && path.endsWith('/transcript')) {
      return {'available': true, 'agentSessionId': 'c1', 'start': 0, 'cursor': 0, 'more': false, 'events': []};
    }
    if (method == 'GET' && path.contains('/commands')) return {'commands': []};
    if (method == 'GET' && path.endsWith('/git')) return {'repo': true, 'branch': 'main', 'files': []};
    return const <String, Object?>{};
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async => _reply('GET', path, null) as T;

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async =>
      _reply('POST', path, body ?? const {}) as T;

  @override
  Future<T> put<T>(String path, [Object? body]) async => _reply('PUT', path, body ?? const {}) as T;

  @override
  Future<T> patch<T>(String path, [Object? body]) async => _reply('PATCH', path, body ?? const {}) as T;

  @override
  Future<T> delete<T>(String path) async => _reply('DELETE', path, null) as T;
}

class _SecretSpace extends ServerSpace {
  _SecretSpace(String address, this.fake, {required BackendInfo info})
    : super(Server(id: 'local', name: '本机', address: address, token: 'test-token')) {
    projects = const [Project(id: 'p1', name: 'DemoProj', path: '/srv/demo')];
    this.info = info;
    capabilities = info.capabilities;
  }

  final _TestSecretApi fake;

  @override
  Api get api => fake;
}

Session _makeSession({String id = 's1', String agent = 'claude'}) => Session.fromJson({
  'id': id,
  'projectId': 'p1',
  'title': '接入接口测试',
  'name': '接入接口测试',
  'topic': '接入接口测试',
  'agent': agent,
  'executable': '/usr/local/bin/$agent',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 1},
});

Future<({HttpServer server, List<int> granted, List<Map<String, dynamic>> submits})> _serveStream(
  WidgetTester tester,
) async {
  final server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
  final granted = <int>[];
  final submits = <Map<String, dynamic>>[];
  server.listen((request) async {
    final socket = await WebSocketTransformer.upgrade(request);
    socket.listen((data) {
      if (data is! String) return;
      final message = jsonDecode(data) as Map<String, dynamic>;
      if (message['type'] == 'auth') {
        socket.add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'me', 'latest': 0}));
        socket.add(jsonEncode({'type': 'size', 'cols': 120, 'rows': 36}));
        socket.add(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}));
        socket.add(jsonEncode({'type': 'status', 'status': 'running'}));
        granted.add(1);
        return;
      }
      if (message['type'] == 'submit') {
        submits.add(message);
      }
    });
  });
  return (server: server, granted: granted, submits: submits);
}

Future<void> _unmountScreen(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 11));
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump();
}

Future<void> _waitStreamReady(WidgetTester tester, List<int> granted) async {
  for (var i = 0; i < 300; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
    final composerFinder = find.byType(Composer);
    if (granted.isNotEmpty &&
        composerFinder.evaluate().isNotEmpty &&
        tester.widget<Composer>(composerFinder).canInput) {
      return;
    }
  }
  fail('等待會話串流取得輸入權逾時');
}

Widget _hostApp({
  required Widget home,
  required bool touch,
  Brightness brightness = Brightness.light,
  EdgeInsets viewInsets = EdgeInsets.zero,
}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, body) {
    final mq = MediaQuery.of(context);
    return MediaQuery(
      data: mq.copyWith(viewInsets: viewInsets),
      child: UiScale(
        touch: touch,
        child: TapThemeScope(brightness: brightness, child: body!),
      ),
    );
  },
  home: home,
);

void main() {
  testWidgets('舊版內核隱藏「私密写入 .env」選單項，新版內核顯示並完成新增／覆寫與草稿追加（零外洩、零自動送出）', (tester) async {
    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prevOverrides);
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final (:server, :granted, :submits) = await _serveStream(tester);
    final address = 'http://127.0.0.1:${server.port}';
    const fakeCanary = 'FAKE_UNIT_TEST_SECRET_0000_DO_NOT_PERSIST';
    Map<String, dynamic>? postedPayload;

    final api = _TestSecretApi(
      address,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/sessions/s1/secret-env') {
          return {
            'available': true,
            'reason': null,
            'isGit': true,
            'files': [
              {
                'name': '.env',
                'exists': true,
                'keys': ['EXISTING_KEY'],
                'duplicateKeys': <String>[],
                'ignored': true,
                'available': true,
                'reason': null,
              },
              {
                'name': '.env.local',
                'exists': true,
                'keys': ['LOCAL_EXISTING'],
                'duplicateKeys': <String>[],
                'ignored': true,
                'available': true,
                'reason': null,
              },
            ],
          };
        }
        if (method == 'POST' && path == '/sessions/s1/secret-env') {
          postedPayload = (body! as Map).cast<String, dynamic>();
          return {'status': 'replaced', 'file': postedPayload!['file'], 'name': postedPayload!['name']};
        }
        return null;
      },
    );

    final drafts = DraftStore.memory({'s1': '先保留这段草稿'});
    final prefs = Prefs.memory(null, AwayStore.memory(), drafts);
    final oldSpace = _SecretSpace(address, api, info: BackendInfo.fromJson(fakeInfo()));
    final newSpace = _SecretSpace(
      address,
      api,
      info: BackendInfo.fromJson(fakeInfo(capabilities: {'secretEnv': true})),
    );
    addTearDown(() async {
      oldSpace.dispose();
      newSpace.dispose();
      prefs.dispose();
      await server.close(force: true);
    });

    // 1. 舊版內核：打開「+」選單時不出現「私密写入 .env」。
    await tester.pumpWidget(
      _hostApp(
        touch: false,
        home: SessionScreen(
          session: _makeSession(),
          space: oldSpace,
          now: _now,
          waiting: 0,
          visible: true,
          onMenu: () {},
          onMissing: (_) {},
          prefs: prefs,
        ),
      ),
    );
    await _waitStreamReady(tester, granted);
    await tester.tap(find.bySemanticsLabel('更多输入方式'));
    await _settle(tester);
    expect(find.text('直接键入'), findsOneWidget);
    expect(find.text('私密写入 .env'), findsNothing);

    // 關閉選單，換成支援 secretEnv 的新版內核。
    await tester.tapAt(const Offset(20, 20));
    await _settle(tester);
    granted.clear();

    await tester.pumpWidget(
      _hostApp(
        touch: false,
        home: SessionScreen(
          key: const ValueKey('new-space-screen'),
          session: _makeSession(),
          space: newSpace,
          now: _now,
          waiting: 0,
          visible: true,
          onMenu: () {},
          onMissing: (_) {},
          prefs: prefs,
        ),
      ),
    );
    await _waitStreamReady(tester, granted);

    // 2. 新版內核：「+」選單出現「私密写入 .env」，點擊展開卡片。
    await tester.tap(find.bySemanticsLabel('更多输入方式'));
    await _settle(tester);
    expect(find.text('私密写入 .env'), findsOneWidget);
    await tester.tap(find.text('私密写入 .env'));
    await _settle(tester);

    expect(find.byType(SecretEnvCard), findsOneWidget);
    // 邊界說明只寫一次，且不含已刪除的冗長句或 AI 用途區塊。
    expect(find.text(secretEnvBoundaryNotice), findsOneWidget);
    expect(find.textContaining('AI 填写的用途'), findsNothing);
    expect(find.textContaining('粘贴时自动去除首尾空白'), findsNothing);

    // 檢查兩個輸入框皆已關閉自動校正、建議、自動填充與輸入法個人化學習，且密鑰欄不用 obscureText。
    final cardFields = tester
        .widgetList<CupertinoTextField>(
          find.descendant(of: find.byType(SecretEnvCard), matching: find.byType(CupertinoTextField)),
        )
        .toList();
    expect(cardFields.length, 2);
    for (final tf in cardFields) {
      expect(tf.autocorrect, isFalse);
      expect(tf.enableSuggestions, isFalse);
      expect(tf.enableIMEPersonalizedLearning, isFalse);
      expect(tf.autofillHints, isNull);
      expect(tf.obscureText, isFalse);
    }
    final secretCtrl = cardFields[1].controller! as SecretController;
    expect(secretCtrl.masked, isTrue);

    // 輸入小寫新鍵名 → 自動轉大寫並顯示「新增键」；改成既有鍵名 → 顯示「覆写已有键」。
    final cardEditables = find.descendant(of: find.byType(SecretEnvCard), matching: find.byType(EditableText));
    await tester.enterText(cardEditables.at(0), 'openai_api_key');
    await tester.pump();
    expect(cardFields[0].controller!.text, 'OPENAI_API_KEY');
    expect(find.text('新增键'), findsOneWidget);

    // 切換目標檔案至 .env.local 並輸入其中的既有鍵 LOCAL_EXISTING。
    await tester.tap(find.text('.env'));
    await _settle(tester);
    await tester.tap(find.text('.env.local'));
    await _settle(tester);

    await tester.enterText(cardEditables.at(0), 'local_existing');
    await tester.pump();
    expect(find.text('覆写已有键'), findsOneWidget);

    // 輸入假金鑰內容並切換一次顯示／隱藏，確認過程中 DraftStore 絕不含私密值。
    await tester.enterText(cardEditables.at(1), fakeCanary);
    await tester.pump();
    expect(drafts.text('s1'), isNot(contains(fakeCanary)));

    await tester.tap(find.byType(SecretEye));
    await tester.pump();
    expect(secretCtrl.masked, isFalse);
    await tester.tap(find.byType(SecretEye));
    await tester.pump();
    expect(secretCtrl.masked, isTrue);

    // 點擊「保存」：送出 POST、收起卡片、把回執另起一行接在既有草稿後面、不自動送出。
    await tester.tap(find.widgetWithText(TapButton, '保存'));
    await _settle(tester);

    expect(find.byType(SecretEnvCard), findsNothing);
    expect(postedPayload, isNotNull);
    expect(postedPayload!['file'], '.env.local');
    expect(postedPayload!['name'], 'LOCAL_EXISTING');
    expect(postedPayload!['value'], fakeCanary);
    expect(postedPayload!['expect'], 'replace');
    expect(drafts.text('s1'), '先保留这段草稿\n已写入 LOCAL_EXISTING → .env.local');
    expect(drafts.text('s1'), isNot(contains(fakeCanary)));
    expect(submits, isEmpty);
    await _unmountScreen(tester);
  });

  testWidgets('未忽略檔案須勾選加入 .gitignore 才可保存，非加密非本機 HTTP 連線停用保存並說明原因', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    Map<String, dynamic>? posted;
    final localApi = _TestSecretApi(
      'http://127.0.0.1:3001',
      handler: (method, path, body) {
        if (method == 'GET' && path == '/sessions/s1/secret-env') {
          return {
            'available': true,
            'reason': null,
            'isGit': true,
            'files': [
              {
                'name': '.env',
                'exists': false,
                'keys': <String>[],
                'duplicateKeys': <String>[],
                'ignored': false,
                'available': true,
                'reason': null,
              },
            ],
          };
        }
        if (method == 'POST' && path == '/sessions/s1/secret-env') {
          posted = (body! as Map).cast<String, dynamic>();
          return {'status': 'added', 'file': '.env', 'name': 'OPENAI_API_KEY'};
        }
        return null;
      },
    );

    SecretEnvSaved? savedResult;
    await tester.pumpWidget(
      _hostApp(
        touch: false,
        home: Scaffold(
          body: SecretEnvCard(
            api: localApi,
            sessionId: 's1',
            online: true,
            page: 'p1',
            onSaved: (s) => savedResult = s,
            onCancel: () {},
            onControlDenied: (_) {},
          ),
        ),
      ),
    );
    await _settle(tester);

    expect(find.textContaining('尚未被 Git 忽略'), findsOneWidget);
    expect(find.text('同时将 .env 加入 .gitignore'), findsOneWidget);

    final fields = find.byType(EditableText);
    await tester.enterText(fields.at(0), 'OPENAI_API_KEY');
    await tester.enterText(fields.at(1), 'FAKE_GITIGNORE_TEST_0000');
    await tester.pump();

    // 未勾選前，「保存」按鈕為停用狀態。
    TapButton saveBtn() => tester.widget<TapButton>(find.widgetWithText(TapButton, '保存'));
    expect(saveBtn().onPressed, isNull);

    // 勾選後可保存，且請求帶 addToGitignore: true。
    await tester.tap(find.text('同时将 .env 加入 .gitignore'));
    await tester.pump();
    expect(saveBtn().onPressed, isNotNull);

    await tester.tap(find.widgetWithText(TapButton, '保存'));
    await _settle(tester);
    expect(posted?['addToGitignore'], isTrue);
    expect(savedResult?.name, 'OPENAI_API_KEY');

    // 換成局域網明文 HTTP（192.168.1.20）：停用保存並顯示未加密說明。
    final lanApi = _TestSecretApi(
      'http://192.168.1.20:3001',
      handler: (method, path, body) {
        if (method == 'GET' && path == '/sessions/s1/secret-env') {
          return {
            'available': true,
            'reason': null,
            'isGit': false,
            'files': [
              {
                'name': '.env',
                'exists': false,
                'keys': <String>[],
                'duplicateKeys': <String>[],
                'ignored': true,
                'available': true,
                'reason': null,
              },
            ],
          };
        }
        return null;
      },
    );

    await tester.pumpWidget(
      _hostApp(
        touch: false,
        home: Scaffold(
          body: SecretEnvCard(
            key: const ValueKey('lan-card'),
            api: lanApi,
            sessionId: 's1',
            online: true,
            page: 'p1',
            onSaved: (_) {},
            onCancel: () {},
            onControlDenied: (_) {},
          ),
        ),
      ),
    );
    await _settle(tester);
    expect(find.textContaining('未加密的 HTTP'), findsOneWidget);
    expect(saveBtn().onPressed, isNull);
  });

  testWidgets('App 退到背景再返回時保留記憶體中的輸入並自動重新遮蔽（零磁碟寫入）；前景切換會話則立即清空收起', (tester) async {
    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prevOverrides);
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      final current = WidgetsBinding.instance.lifecycleState;
      if (current == AppLifecycleState.paused) {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      } else if (current == AppLifecycleState.hidden) {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      } else if (current == AppLifecycleState.inactive) {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
      tester.view.reset();
    });

    final (:server, :granted, submits: _) = await _serveStream(tester);
    final address = 'http://127.0.0.1:${server.port}';
    const bgCanary = 'FAKE_BG_PASSWORD_MANAGER_0000';

    final api = _TestSecretApi(
      address,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/sessions/s1/secret-env') {
          return {
            'available': true,
            'reason': null,
            'isGit': false,
            'files': [
              {
                'name': '.env',
                'exists': false,
                'keys': <String>[],
                'duplicateKeys': <String>[],
                'ignored': true,
                'available': true,
                'reason': null,
              },
            ],
          };
        }
        return null;
      },
    );

    final drafts = DraftStore.memory();
    final prefs = Prefs.memory(null, AwayStore.memory(), drafts);
    final space = _SecretSpace(address, api, info: BackendInfo.fromJson(fakeInfo(capabilities: {'secretEnv': true})));
    addTearDown(() async {
      space.dispose();
      prefs.dispose();
      await server.close(force: true);
    });

    Widget buildScreen({required bool current}) => _hostApp(
      touch: false,
      home: SessionScreen(
        session: _makeSession(),
        space: space,
        now: _now,
        waiting: 0,
        visible: current,
        current: current,
        onMenu: () {},
        onMissing: (_) {},
        prefs: prefs,
      ),
    );

    await tester.pumpWidget(buildScreen(current: true));
    await _waitStreamReady(tester, granted);

    await tester.tap(find.bySemanticsLabel('更多输入方式'));
    await _settle(tester);
    await tester.tap(find.text('私密写入 .env'));
    await _settle(tester);

    final cardEditables = find.descendant(of: find.byType(SecretEnvCard), matching: find.byType(EditableText));
    await tester.enterText(cardEditables.at(0), 'OPENAI_API_KEY');
    await tester.enterText(cardEditables.at(1), bgCanary);
    await tester.pump();

    // 切換為明文顯示後模擬 App 退到背景去密碼管理器複製再切回。
    await tester.tap(find.byType(SecretEye));
    await tester.pump();
    SecretController currentSecretCtrl() =>
        tester
                .widgetList<CupertinoTextField>(
                  find.descendant(of: find.byType(SecretEnvCard), matching: find.byType(CupertinoTextField)),
                )
                .toList()[1]
                .controller!
            as SecretController;
    expect(currentSecretCtrl().masked, isFalse);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pumpWidget(buildScreen(current: false));
    await tester.pump();

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(buildScreen(current: true));
    await tester.pump();

    // 卡片仍在、輸入值仍在記憶體中、眼睛已自動重新遮蔽，且草稿儲存零殘留。
    expect(find.byType(SecretEnvCard), findsOneWidget);
    expect(currentSecretCtrl().text, bgCanary);
    expect(currentSecretCtrl().masked, isTrue);
    expect(drafts.text('s1'), isEmpty);

    // 在前景切換到其他會話分頁（current: false 且不在背景）：立即關閉卡片並清空私密值。
    await tester.pumpWidget(buildScreen(current: false));
    await tester.pump();
    await tester.pumpWidget(buildScreen(current: true));
    await tester.pump();

    expect(find.byType(SecretEnvCard), findsNothing);

    // 再次打開卡片時欄位完全空白。
    await tester.tap(find.bySemanticsLabel('更多输入方式'));
    await _settle(tester);
    await tester.tap(find.text('私密写入 .env'));
    await _settle(tester);
    expect(currentSecretCtrl().text, isEmpty);
    await _unmountScreen(tester);
  });

  testWidgets('手機軟鍵盤彈起時暫時收起聊天輸入框，檔案、名稱、內容與按鈕同時可見；409 觸發輸入權交接', (tester) async {
    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prevOverrides);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final (:server, :granted, submits: _) = await _serveStream(tester);
    final address = 'http://127.0.0.1:${server.port}';

    final api = _TestSecretApi(
      address,
      handler: (method, path, body) {
        if (method == 'GET' && path == '/sessions/s1/secret-env') {
          return {
            'available': true,
            'reason': null,
            'isGit': false,
            'files': [
              {
                'name': '.env',
                'exists': true,
                'keys': <String>[],
                'duplicateKeys': <String>[],
                'ignored': true,
                'available': true,
                'reason': null,
              },
            ],
          };
        }
        if (method == 'POST' && path == '/sessions/s1/secret-env') {
          return const ApiError('另一台设备正在控制此会话', 409, {'code': 'input_control_required', 'error': '另一台设备正在控制此会话'});
        }
        return null;
      },
    );

    final drafts = DraftStore.memory({'s1': '手机草稿保留'});
    final prefs = Prefs.memory(null, AwayStore.memory(), drafts);
    final space = _SecretSpace(address, api, info: BackendInfo.fromJson(fakeInfo(capabilities: {'secretEnv': true})));
    addTearDown(() async {
      space.dispose();
      prefs.dispose();
      await server.close(force: true);
    });

    Widget buildPhone({required double keyboardBottom}) => _hostApp(
      touch: true,
      viewInsets: EdgeInsets.only(bottom: keyboardBottom),
      home: SessionScreen(
        session: _makeSession(),
        space: space,
        now: _now,
        waiting: 0,
        visible: true,
        onMenu: () {},
        onMissing: (_) {},
        prefs: prefs,
      ),
    );

    await tester.pumpWidget(buildPhone(keyboardBottom: 0));
    await _waitStreamReady(tester, granted);
    expect(find.byType(Composer), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('更多输入方式'));
    await _settle(tester);
    await tester.tap(find.text('私密写入 .env'));
    await _settle(tester);

    // 軟鍵盤尚未彈起時，卡片與聊天輸入框皆在。
    expect(find.byType(SecretEnvCard), findsOneWidget);
    expect(find.byType(Composer), findsOneWidget);

    // 模擬手機軟鍵盤彈起（300px）且輸入 120 字元長金鑰（自動展開為兩行高）：
    // 聊天輸入框暫時收進 Offstage，卡片所有欄位與保存按鈕仍完全在可視區內（< 844 - 300 = 544）。
    final cardEditables = find.descendant(of: find.byType(SecretEnvCard), matching: find.byType(EditableText));
    final long120 = 'FAKE_LONG_SECRET_120_${'A1B2C3D4E5' * 9}_END_0000';
    expect(long120.length, 120);
    await tester.enterText(cardEditables.at(0), 'OPENAI_API_KEY');
    await tester.enterText(cardEditables.at(1), long120);
    await tester.pumpWidget(buildPhone(keyboardBottom: 300));
    await _settle(tester);

    expect(find.byType(Composer), findsNothing);
    expect(find.byType(SecretEnvCard), findsOneWidget);
    final phoneValueBox = tester.getRect(find.byKey(const ValueKey('secret-env-value-box')));
    expect(phoneValueBox.height, greaterThan(45.0), reason: '120 字元在手機上應展開為兩行高度');
    final visibleBottom = 844.0 - 300.0;
    for (final finder in [
      find.text('.env'),
      find.widgetWithText(TapButton, '取消'),
      find.widgetWithText(TapButton, '保存'),
    ]) {
      expect(finder, findsOneWidget);
      final rect = tester.getRect(finder);
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(visibleBottom));
    }
    // 既有手機草稿仍完好保留。
    expect(drafts.text('s1'), '手机草稿保留');

    // 收起鍵盤並送出觸發 409 input_control_required → 切換為等待接管輸入權狀態（「切换到这台」）。
    await tester.pumpWidget(buildPhone(keyboardBottom: 0));
    await _settle(tester);
    expect(find.byType(Composer), findsOneWidget);

    await tester.enterText(cardEditables.at(1), 'FAKE_PHONE_TEST_0000');
    await tester.pump();
    await tester.tap(find.widgetWithText(TapButton, '保存'));
    await _settle(tester);

    expect(find.text('切换到这台'), findsOneWidget);
    await _unmountScreen(tester);
  });

  testWidgets('貼上多行顯示換行拒絕說明、遮蔽時讀屏與複製剪下零明文外洩、othersReadable 提醒與 409 自動重新讀取狀態', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final semanticsHandle = tester.ensureSemantics();

    // 攔截系統剪貼簿以驗證貼上、複製與剪下行為。
    var mockClipboardText = 'INITIAL_CLIPBOARD_SAFE';
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (MethodCall call) async {
      if (call.method == 'Clipboard.getData') {
        return <String, dynamic>{'text': mockClipboardText};
      }
      if (call.method == 'Clipboard.setData') {
        final args = call.arguments as Map<dynamic, dynamic>?;
        mockClipboardText = args?['text'] as String? ?? '';
        return null;
      }
      if (call.method == 'Clipboard.hasStrings') {
        return <String, dynamic>{'value': mockClipboardText.isNotEmpty};
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

    var getCount = 0;
    var remoteHasTargetKey = false;
    final postedPayloads = <Map<String, dynamic>>[];

    final api = _TestSecretApi(
      'http://127.0.0.1:3001',
      handler: (method, path, body) {
        if (method == 'GET' && path == '/sessions/s1/secret-env') {
          getCount += 1;
          return {
            'available': true,
            'reason': null,
            'isGit': true,
            'files': [
              {
                'name': '.env',
                'exists': true,
                'keys': [if (remoteHasTargetKey) 'OPENAI_API_KEY'],
                'duplicateKeys': <String>[],
                'ignored': true,
                'othersReadable': false,
                'available': true,
                'reason': null,
              },
              {
                'name': '.env.local',
                'exists': true,
                'keys': ['LOCAL_KEY'],
                'duplicateKeys': <String>[],
                'ignored': true,
                'othersReadable': true,
                'available': true,
                'reason': null,
              },
            ],
          };
        }
        if (method == 'POST' && path == '/sessions/s1/secret-env') {
          final payload = (body! as Map).cast<String, dynamic>();
          postedPayloads.add(payload);
          if (payload['expect'] == 'add' && remoteHasTargetKey) {
            return const ApiError('文件中已存在同名键 OPENAI_API_KEY，已刷新文件状态，请确认覆写后再保存', 409, {
              'code': 'key_state_changed',
              'error': '文件中已存在同名键 OPENAI_API_KEY，已刷新文件状态，请确认覆写后再保存',
            });
          }
          return {
            'status': payload['expect'] == 'replace' ? 'replaced' : 'added',
            'file': payload['file'],
            'name': payload['name'],
          };
        }
        return null;
      },
    );

    SecretEnvSaved? savedResult;
    await tester.pumpWidget(
      _hostApp(
        touch: false,
        home: Scaffold(
          body: SecretEnvCard(
            api: api,
            sessionId: 's1',
            online: true,
            page: 'p1',
            onSaved: (s) => savedResult = s,
            onCancel: () {},
            onControlDenied: (_) {},
          ),
        ),
      ),
    );
    await _settle(tester);
    expect(getCount, 1);

    // 1. `.env` 的 othersReadable 為 false 時不顯示提醒；切換至 `.env.local`（othersReadable=true）時顯示「本机其他账号也可读取该文件」。
    expect(find.text(secretEnvOthersReadableNotice), findsNothing);
    await tester.tap(find.text('.env'));
    await _settle(tester);
    await tester.tap(find.text('.env.local'));
    await _settle(tester);
    expect(find.text(secretEnvOthersReadableNotice), findsOneWidget);

    // 切回 `.env` 測試多行貼上、遮蔽讀屏與複製／剪下防護。
    await tester.tap(find.text('.env.local'));
    await _settle(tester);
    await tester.tap(find.text('.env'));
    await _settle(tester);
    expect(find.text(secretEnvOthersReadableNotice), findsNothing);

    final fields = find.byType(EditableText);
    await tester.enterText(fields.at(0), 'OPENAI_API_KEY');
    await tester.pump();
    expect(find.text('新增键'), findsOneWidget);

    // 2. 貼上含換行的多行假內容：不可悄悄濾除換行，必須立即顯示「内容不能包含换行，请改用文件编辑」且停用保存與 Enter 送出。
    const fakePem = 'FAKE_MULTILINE_HEADER_0000\nFAKE_MULTILINE_BODY_0000_NOT_REAL\nFAKE_MULTILINE_FOOTER_0000';
    mockClipboardText = fakePem;
    await tester.tap(fields.at(1));
    await tester.pump();
    final valueState = tester.state<EditableTextState>(fields.at(1));
    final focusCtx = valueState.widget.focusNode.context!;
    Actions.invoke(focusCtx, const PasteTextIntent(SelectionChangedCause.keyboard));
    await _settle(tester);

    expect(valueState.textEditingValue.text, fakePem);
    expect(find.text('内容不能包含换行，请改用文件编辑'), findsOneWidget);
    TapButton saveBtn() => tester.widget<TapButton>(find.widgetWithText(TapButton, '保存'));
    expect(saveBtn().onPressed, isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(postedPayloads, isEmpty);

    // 3. 遮蔽狀態下：讀屏語意樹不含任何明文片段，且複製／剪下不得把原文寫入剪貼簿或刪動欄位；選單亦不含複製／剪下。
    const maskedCanary = 'FAKE_MASKED_READER_CLIPBOARD_0000';
    await tester.enterText(fields.at(1), maskedCanary);
    await tester.pump();

    bool semanticsTreeContains(SemanticsNode node, String needle) {
      final data = node.getSemanticsData();
      for (final text in [data.label, data.value, data.increasedValue, data.decreasedValue, data.hint, data.tooltip]) {
        if (text.contains(needle)) return true;
      }
      var found = false;
      node.visitChildren((child) {
        if (semanticsTreeContains(child, needle)) found = true;
        return !found;
      });
      return found;
    }

    final rootSem = tester.getSemantics(find.byType(MaterialApp));
    expect(semanticsTreeContains(rootSem, maskedCanary), isFalse, reason: '遮蔽狀態下讀屏語意樹不得含任何原文');
    final fieldSem = tester.getSemantics(find.bySemanticsLabel('密钥内容'));
    expect(fieldSem.getSemanticsData().flagsCollection.isObscured, isTrue);

    mockClipboardText = 'CLIPBOARD_UNCHANGED';
    valueState.userUpdateTextEditingValue(
      valueState.textEditingValue.copyWith(
        selection: const TextSelection(baseOffset: 0, extentOffset: maskedCanary.length),
      ),
      SelectionChangedCause.keyboard,
    );
    await tester.pump();

    Actions.invoke(focusCtx, CopySelectionTextIntent.copy);
    await tester.pump();
    expect(mockClipboardText, 'CLIPBOARD_UNCHANGED', reason: '遮蔽時複製不得取得明文');

    Actions.invoke(focusCtx, const CopySelectionTextIntent.cut(SelectionChangedCause.keyboard));
    await tester.pump();
    expect(mockClipboardText, 'CLIPBOARD_UNCHANGED', reason: '遮蔽時剪下不得取得明文');
    expect(valueState.textEditingValue.text, maskedCanary, reason: '遮蔽時剪下不得刪動文字');

    // 4. 外部在開卡期間已新增同名鍵：按 Enter 觸發保存，帶 expect="add" 收到 409 key_state_changed 後自動重讀狀態切換為「覆写已有键」並顯示提示；
    //    再次按 Enter 則帶 expect="replace" 成功保存。
    remoteHasTargetKey = true;
    await tester.tap(fields.at(1));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);

    expect(postedPayloads.length, 1);
    expect(postedPayloads.first['expect'], 'add');
    expect(savedResult, isNull);
    expect(getCount, 2, reason: '收到 409 key_state_changed 後應自動重讀檔案狀態');
    expect(find.text('覆写已有键'), findsOneWidget);
    expect(find.textContaining('已存在同名键 OPENAI_API_KEY'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _settle(tester);
    expect(postedPayloads.length, 2);
    expect(postedPayloads.last['expect'], 'replace');
    expect(savedResult?.replaced, isTrue);
    semanticsHandle.dispose();
  });

  testWidgets('內容欄在單行時維持原高度，120 字元長金鑰自動長高為兩行且超過兩行封頂無捲軸、眼睛圖示上下置中', (tester) async {
    tester.view.physicalSize = const Size(760, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final api = _TestSecretApi(
      'http://127.0.0.1:3001',
      handler: (method, path, body) {
        if (method == 'GET' && path == '/sessions/s1/secret-env') {
          return {
            'available': true,
            'reason': null,
            'isGit': false,
            'files': [
              {
                'name': '.env',
                'exists': true,
                'keys': <String>[],
                'duplicateKeys': <String>[],
                'ignored': true,
                'othersReadable': false,
                'available': true,
                'reason': null,
              },
            ],
          };
        }
        return null;
      },
    );

    await tester.pumpWidget(
      _hostApp(
        touch: false,
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 620,
              child: SecretEnvCard(
                api: api,
                sessionId: 's1',
                online: true,
                page: 'p1',
                onSaved: (_) {},
                onCancel: () {},
                onControlDenied: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await _settle(tester);

    final boxFinder = find.byKey(const ValueKey('secret-env-value-box'));
    final fields = find.byType(EditableText);
    final nameBoxFinder = find.ancestor(of: fields.at(0), matching: find.byType(AnimatedContainer)).first;
    // 電腦版經 UiScale 放大 14/13 後，36 * k 對應螢幕像素正好為 36.0（與單行固定高「名稱」框完全一致）。
    final expectedSingleHeight = tester.getRect(nameBoxFinder).height;
    expect(expectedSingleHeight, closeTo(36.0, 0.05));

    // 1. 空白與短單行內容：框高與原本 36 * k 完全一致。
    final emptyRect = tester.getRect(boxFinder);
    expect(emptyRect.height, closeTo(expectedSingleHeight, 0.05));

    await tester.enterText(fields.at(1), 'FAKE_SHORT_SINGLE_LINE_0000');
    await _settle(tester);
    final singleRect = tester.getRect(boxFinder);
    expect(singleRect.height, closeTo(expectedSingleHeight, 0.05));

    // 2. 120 字元長金鑰：框高自動展開為兩行，眼睛圖示在兩行框內上下置中，且不出現任何捲軸元件。
    final long120 = 'FAKE_LONG_SECRET_120_${'A1B2C3D4E5' * 9}_END_0000';
    expect(long120.length, 120);
    await tester.enterText(fields.at(1), long120);
    await _settle(tester);

    final twoLineRect = tester.getRect(boxFinder);
    expect(twoLineRect.height, greaterThan(singleRect.height + 14.0));
    final eyeRect = tester.getRect(find.byType(SecretEye));
    expect((eyeRect.center.dy - twoLineRect.center.dy).abs(), lessThanOrEqualTo(0.6));
    expect(find.descendant(of: find.byType(SecretEnvCard), matching: find.byType(RawScrollbar)), findsNothing);

    // 3. 超過兩行（260 字元）：高度封頂於兩行，不再繼續長高，亦不顯示捲軸。
    final overTwoLines = 'FAKE_VERY_LONG_SECRET_${'A1B2C3D4E5' * 23}_END_0000';
    expect(overTwoLines.length, 261);
    await tester.enterText(fields.at(1), overTwoLines);
    await _settle(tester);

    final cappedRect = tester.getRect(boxFinder);
    expect(cappedRect.height, closeTo(twoLineRect.height, 0.05));
    expect(find.descendant(of: find.byType(SecretEnvCard), matching: find.byType(RawScrollbar)), findsNothing);
  });
}
