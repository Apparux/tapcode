// Antigravity 會話內模型與思考強度切換的前端銜接測試：
// 涵蓋 authenticating 狀態列過渡期忽略全局模型閃爍、接替會話從 --model 旗標推導模型與強度、
// 同空間 SessionOptions 跨重連沿用已載入模型清單、重連進行中停用選單與防重複點擊，
// 以及接替會話靜默回退至其他模型時的明確中文提示。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart' show AgentModels, Session;
import 'package:tap_code/api/stream.dart';
import 'package:tap_code/cli/agy.dart';
import 'package:tap_code/cli/agy_session.dart';
import 'package:tap_code/cli/session.dart' show OptionOverride, SessionDriver, SessionNow;
import 'package:tap_code/logic/transcript.dart' show CliStatus;
import 'package:tap_code/pages/session/reconnect_note.dart';
import 'package:tap_code/pages/session/session_options.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/float_portal.dart';
import 'package:tap_code/ui/option_menu.dart' show OptionMenu;
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;
import 'test_now.dart' show testNow;

class _SwitchApi extends FakeApi {
  final getCalls = <String>[];
  final postCalls = <({String path, Object? body})>[];

  FutureOr<Object?> Function(String path)? onGet;
  FutureOr<Object?> Function(String path, Object? body)? onPost;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    getCalls.add(path);
    final res = await onGet?.call(path);
    if (res is Exception) throw res;
    if (res != null) return res as T;
    return super.get<T>(path, wait: wait);
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    postCalls.add((path: path, body: body));
    final res = await onPost?.call(path, body);
    if (res is Exception) throw res;
    if (res != null) return res as T;
    return super.post<T>(path, body, wait);
  }
}

class _SwitchSpace extends ServerSpace {
  _SwitchSpace(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't')) {
    capabilities = const {'reconnectModel': true};
  }

  final _SwitchApi fake;
  final _pushListeners = <void Function(Map<String, dynamic>)>[];

  @override
  Api get api => fake;

  @override
  void listen(void Function(Map<String, dynamic> message) listener) => _pushListeners.add(listener);

  @override
  void unlisten(void Function(Map<String, dynamic> message) listener) => _pushListeners.remove(listener);

  @override
  void send(Map<String, Object?> message) {}

  void emit(Map<String, dynamic> message) {
    for (final listener in [..._pushListeners]) {
      listener(message);
    }
  }
}

Widget _host(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, inner) => UiScale(
    touch: false,
    child: TapThemeScope(
      brightness: Brightness.light,
      child: FloatHost(child: inner!),
    ),
  ),
  home: Scaffold(body: child),
);

Session _makeAgySession(String id, {String? replaces, List<String> args = const []}) => Session.fromJson({
  'id': id,
  'agent': 'agy',
  'projectId': 'p1',
  'title': 'Antigravity',
  'status': 'running',
  'createdAt': testNow,
  'args': args,
  'replaces': ?replaces,
  'cli': {'state': 'idle', 'since': testNow},
});

const _manifestJson = <String, dynamic>{
  'models': [
    {'id': 'Gemini 4 Neon (High)', 'name': 'Gemini 4 Neon (High)', 'resolved': 'gemini-4-neon-high'},
    {'id': 'Gemini 4 Neon (Medium)', 'name': 'Gemini 4 Neon (Medium)', 'resolved': 'gemini-4-neon-medium'},
    {'id': 'Gemini 4 Carbon (High)', 'name': 'Gemini 4 Carbon (High)', 'resolved': 'gemini-4-carbon-high'},
    {'id': 'Gemini 4 Carbon (Medium)', 'name': 'Gemini 4 Carbon (Medium)', 'resolved': 'gemini-4-carbon-medium'},
    {'id': 'Gemini 4 Carbon (Low)', 'name': 'Gemini 4 Carbon (Low)', 'resolved': 'gemini-4-carbon-low'},
    {'id': 'Claude Opus 5.5 (High)', 'name': 'Claude Opus 5.5 (High)', 'resolved': 'claude-opus-5-5-high'},
  ],
};

void main() {
  test('authenticating 狀態列不覆蓋既有模型與強度，啟動參數可正確抽取 --model 與 --effort', () {
    expect(
      agyModelOfArgs(['--conversation', 'c1', '--model', 'Gemini Carbon (High)', '--settings', '{}']),
      'Gemini Carbon (High)',
    );
    expect(agyModelOfArgs(['--model=Claude Opus 5.5 (High)', '--', '--model', 'ignored']), 'Claude Opus 5.5 (High)');
    expect(agyEffortOfArgs(['--effort=minimal']), 'minimal');

    final authenticatingLine = <String, dynamic>{
      'product': 'antigravity',
      'agent_state': 'authenticating',
      'model': {'id': 'Gemini Carbon (Medium)', 'display_name': 'Gemini Carbon (Medium)'},
    };
    expect(isAgyAuthenticatingStatusLine(authenticatingLine), isTrue);
    final last = agy.session!.lastSettings(
      override: const OptionOverride(),
      line: authenticatingLine,
      status: CliStatus(modelName: 'Claude Opus 5.5 (High)', effort: 'high', permissionMode: 'plan'),
    );
    expect(last.model, 'Claude Opus 5.5 (High)');
    expect(last.effort, 'high');
  });

  test('同一 ServerSpace 下重連建立新 SessionOptions 時，第 0 幀即沿用已載入的 AgentModels 不閃讀取中', () async {
    await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(testNow)), () async {
      final api = _SwitchApi()..onGet = (path) => path == '/agents/agy/models' ? _manifestJson : null;
      final space = _SwitchSpace(api);
      final term1 = SessionTerminal();
      final stream1 = SessionStream(address: 'http://fake', token: 't', session: 's1', onChanged: () {})..close();
      final first = SessionOptions(
        space: space,
        agent: 'agy',
        stream: stream1,
        terminal: term1,
        prefs: null,
        onRun: (_) async => true,
        onNotice: (_) {},
        onFlash: (_) {},
        onSettle: () {},
      );
      await first.ensureModels();
      expect(first.models, isNotNull);
      expect(api.getCalls.where((p) => p == '/agents/agy/models'), hasLength(1));

      final term2 = SessionTerminal();
      final stream2 = SessionStream(address: 'http://fake', token: 't', session: 's2', onChanged: () {})..close();
      final second = SessionOptions(
        space: space,
        agent: 'agy',
        stream: stream2,
        terminal: term2,
        prefs: null,
        onRun: (_) async => true,
        onNotice: (_) {},
        onFlash: (_) {},
        onSettle: () {},
      );
      // 接替會話建立瞬間即具備模型清單，無須等待第二次網路請求。
      expect(second.models, same(first.models));

      first.dispose();
      second.dispose();
      term1.dispose();
      term2.dispose();
      space.dispose();
    });
  });

  test('verifyAgyModelSwitch 在 authenticating 期間等待，完成認證後精確偵測靜默回退並支援跨命名家族匹配', () async {
    await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(testNow)), () async {
      final space = Object();
      recordAgyModelSwitch(space, oldSessionId: 's1', newSessionId: 's2', requestedModel: 'Claude Opus 5.5 (High)');
      final target = peekAgyModelSwitch(space, sessionId: 's2', replacesId: 's1');
      expect(target, isNotNull);

      // 認證過渡期不提前結算。
      final pending = verifyAgyModelSwitch(target!, {
        'product': 'antigravity',
        'agent_state': 'authenticating',
        'model': {'display_name': 'Gemini Carbon (Medium)'},
      });
      expect(pending.settled, isFalse);
      expect(pending.notice, isNull);

      // 靜默回退至其他模型時給出明確提示。
      final fallback = verifyAgyModelSwitch(target, {
        'product': 'antigravity',
        'agent_state': 'idle',
        'model': {'display_name': 'Gemini Carbon (Medium)', 'effort': 'medium'},
      });
      expect(fallback.settled, isTrue);
      expect(fallback.notice, '未能切换到「Claude Opus 5.5 (High)」，当前使用「Gemini Carbon (Medium)」');

      // OAuth 不帶 4 的同家族同強度回報視為切換成功，不誤報。
      final oauthTarget = AgyModelSwitchTarget(
        requestedModel: 'Gemini 4 Carbon (High)',
        recordedAt: DateTime.fromMillisecondsSinceEpoch(testNow),
      );
      final matched = verifyAgyModelSwitch(oauthTarget, {
        'product': 'antigravity',
        'agent_state': 'idle',
        'model': {'display_name': 'Gemini Carbon (High)', 'effort': 'high'},
      });
      expect(matched.settled, isTrue);
      expect(matched.notice, isNull);
      expect(matched.success, '已切换到 Gemini Carbon (High)');
    });
  });

  testWidgets('會話頁重連期間停用模型選單並顯示目標模型；接替會話忽略 authenticating 並在靜默回退時提示', (tester) async {
    await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(testNow)), () async {
      final api = _SwitchApi();
      final reconnectGate = Completer<Map<String, dynamic>>();
      api.onGet = (path) {
        if (path == '/agents/agy/models') return _manifestJson;
        if (path.startsWith('/sessions/s1/transcript')) {
          return <String, dynamic>{
            'available': true,
            'agentSessionId': 'conv-1',
            'start': 0,
            'cursor': 10,
            'size': 10,
            'events': const <Object>[],
            'statusLine': <String, dynamic>{
              'at': testNow,
              'product': 'antigravity',
              'agent_state': 'idle',
              'model': {'id': 'Gemini Carbon (Medium)', 'display_name': 'Gemini Carbon (Medium)', 'effort': 'medium'},
              'effort': {'level': 'medium'},
            },
          };
        }
        if (path.startsWith('/sessions/s2/transcript')) {
          // 接替會話剛啟動時處於 authenticating（暫報全局預設 Gemini Carbon (Medium) 且無 effort），
          // 但 s2 啟動參數帶的是 --model Claude Opus 5.5 (High)。
          return <String, dynamic>{
            'available': true,
            'agentSessionId': 'conv-1',
            'start': 0,
            'cursor': 10,
            'size': 10,
            'events': const <Object>[],
            'statusLine': <String, dynamic>{
              'at': testNow,
              'product': 'antigravity',
              'agent_state': 'authenticating',
              'model': {'id': 'Gemini Carbon (Medium)', 'display_name': 'Gemini Carbon (Medium)'},
            },
          };
        }
        if (path.contains('/git') || path.contains('/shells')) {
          return <String, dynamic>{'available': false};
        }
        return null;
      };
      api.onPost = (path, body) {
        if (path == '/sessions/s1/reconnect') return reconnectGate.future;
        return const {'ok': true};
      };

      final space = _SwitchSpace(api);
      final prefs = Prefs.memory();
      final s1 = _makeAgySession('s1', args: ['--conversation', 'conv-1', '--model', 'Gemini Carbon (Medium)']);
      Session current = s1;
      space.sessions = [s1];

      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.reset();
        prefs.dispose();
        space.dispose();
      });

      late StateSetter setHostState;
      await tester.pumpWidget(
        _host(
          StatefulBuilder(
            builder: (context, setState) {
              setHostState = setState;
              return SessionScreen(
                key: ValueKey(current.id),
                session: current,
                space: space,
                now: testNow,
                waiting: 0,
                visible: true,
                prefs: prefs,
                onMenu: null,
                onMissing: (_) {},
                onReplaced: (next) {
                  space.sessions = [next];
                  setHostState(() => current = next);
                },
              );
            },
          ),
        ),
      );
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      OptionMenu modelMenu() =>
          tester.widget<OptionMenu>(find.byWidgetPredicate((w) => w is OptionMenu && w.label == '模型'));
      OptionMenu effortMenu() =>
          tester.widget<OptionMenu>(find.byWidgetPredicate((w) => w is OptionMenu && w.label == '思考强度'));

      expect(modelMenu().text, 'Gemini Carbon (Medium)');
      expect(effortMenu().text, 'Medium');

      // 透過模型選單回呼切換至 Claude Opus 5.5：重連請求尚未返回期間，膠囊立即顯示目標模型且重複觸發不會送出第二次請求。
      modelMenu().onSelect!('Claude Opus 5.5');
      await tester.pump();
      modelMenu().onSelect!('Gemini 4 Neon');
      await tester.pump();
      expect(api.postCalls.where((c) => c.path == '/sessions/s1/reconnect'), hasLength(1));
      expect(modelMenu().text, 'Claude Opus 5.5 (High)');
      expect(effortMenu().text, 'High');
      expect(modelMenu().disabled, isTrue);
      expect(effortMenu().disabled, isTrue);

      // 完成重連並切換到接替會話 s2。
      final s2 = _makeAgySession(
        's2',
        replaces: 's1',
        args: ['--conversation', 'conv-1', '--model', 'Claude Opus 5.5 (High)'],
      );
      reconnectGate.complete({'session': s2.toJson()});
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      // s2 處於 authenticating 時忽略全局預設模型閃爍，依 s2.args 保持顯示 Claude Opus 5.5 (High) 與 High 強度膠囊。
      expect(current.id, 's2');
      expect(modelMenu().text, 'Claude Opus 5.5 (High)');
      expect(effortMenu().text, 'High');
      expect(find.textContaining('当前账号不支持切换到'), findsNothing);

      // 當 s2 完成認證後 statusLine 靜默回退至 Gemini Carbon (Medium)，自動彈出明確提示並同步實際模型。
      space.emit({
        'type': 'transcript',
        'id': 's2',
        'page': {
          'available': true,
          'agentSessionId': 'conv-1',
          'start': 10,
          'cursor': 10,
          'size': 10,
          'events': const <Object>[],
          'statusLine': {
            'at': testNow + 1000,
            'product': 'antigravity',
            'agent_state': 'idle',
            'model': {'id': 'Gemini Carbon (Medium)', 'display_name': 'Gemini Carbon (Medium)', 'effort': 'medium'},
            'effort': {'level': 'medium'},
          },
        },
      });
      await tester.pump();

      expect(modelMenu().text, 'Gemini Carbon (Medium)');
      expect(effortMenu().text, 'Medium');
      expect(find.text('未能切换到「Claude Opus 5.5 (High)」，当前使用「Gemini Carbon (Medium)」'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });

  test('① 同一家族優先送出 CLI 實際回報過的 display_name 寫法，新舊皆回報過時取最近回報的', () {
    final reconnected = <({String? model, String? effort})>[];
    final driver = _FakeDriver((model, effort) => reconnected.add((model: model, effort: effort)));

    // 情境 A：清單第一個 Neon 是舊名稱 Gemini 4 Neon (High)，但回報過 Gemini Neon (High)（observedAt 非空），
    // 目前模型為 Gemini Carbon (Medium) 時，應沿用實際回報過的 Gemini Neon 家族拼出 Gemini Neon (Medium)。
    final listA = AgentModels.fromJson({
      'models': [
        {'id': 'Gemini 4 Neon (High)', 'name': 'Gemini 4 Neon (High)', 'resolved': 'gemini-4-neon-high'},
        {'id': 'Gemini 4 Neon (Medium)', 'name': 'Gemini 4 Neon (Medium)', 'resolved': 'gemini-4-neon-medium'},
        {'id': 'Gemini Neon (High)', 'name': 'Gemini Neon (High)', 'resolved': 'gemini-neon-high', 'observedAt': 2000},
        {
          'id': 'Gemini Carbon (High)',
          'name': 'Gemini Carbon (High)',
          'resolved': 'gemini-carbon-high',
          'observedAt': 1500,
        },
      ],
    });
    final menuA = agy.session!.models(
      driver,
      SessionNow(
        name: 'Antigravity',
        override: const OptionOverride(),
        model: 'Gemini Carbon (Medium)',
        effort: 'medium',
        list: listA,
        reconnectModel: true,
      ),
    );
    menuA.select(menuA.options.firstWhere((o) => o.value.contains('Neon')).value);
    expect(reconnected.last.model, 'Gemini Neon (Medium)');

    // 情境 B：目前模型不含 4 線索（Claude Opus 5.5 (High)），清單第一個是舊名稱但回報過 Gemini Neon (High) → 送出後者。
    final menuB = agy.session!.models(
      driver,
      SessionNow(
        name: 'Antigravity',
        override: const OptionOverride(),
        model: 'Claude Opus 5.5 (High)',
        effort: 'high',
        list: listA,
        reconnectModel: true,
      ),
    );
    menuB.select(menuB.options.firstWhere((o) => o.value.contains('Neon')).value);
    expect(reconnected.last.model, 'Gemini Neon (High)');

    // 情境 C：同一家族新舊兩種寫法都真的回報過時，取最近回報的（observedAt 較大者）。
    final listC = AgentModels.fromJson({
      'models': [
        {
          'id': 'Gemini 4 Neon (High)',
          'name': 'Gemini 4 Neon (High)',
          'resolved': 'gemini-4-neon-high',
          'observedAt': 3000,
        },
        {'id': 'Gemini Neon (High)', 'name': 'Gemini Neon (High)', 'resolved': 'gemini-neon-high', 'observedAt': 1000},
      ],
    });
    final menuC = agy.session!.models(
      driver,
      SessionNow(
        name: 'Antigravity',
        override: const OptionOverride(),
        model: 'Gemini Carbon (High)',
        effort: 'high',
        list: listC,
        reconnectModel: true,
      ),
    );
    menuC.select(menuC.options.firstWhere((o) => o.value.contains('Neon')).value);
    expect(reconnected.last.model, 'Gemini 4 Neon (High)');

    // 情境 D：切換思考強度時同樣優先沿用同一家族最近實測回報過的命名寫法。
    final effortMenu = agy.session!.efforts(
      driver,
      SessionNow(
        name: 'Antigravity',
        override: const OptionOverride(),
        model: 'Gemini 4 Neon (High)',
        effort: 'high',
        list: listA,
        reconnectModel: true,
      ),
    );
    effortMenu.select('medium');
    expect(reconnected.last.model, 'Gemini Neon (Medium)');
  });

  testWidgets('② 狀態列超過兩小時且參數與實際不同時，仍顯示實際模型，點選參數中的模型會送出切換', (tester) async {
    await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(testNow)), () async {
      final api = _SwitchApi();
      api.onGet = (path) {
        if (path == '/agents/agy/models') {
          return {
            'models': [
              {'id': 'Gemini 4 Neon (High)', 'name': 'Gemini 4 Neon (High)', 'resolved': 'gemini-4-neon-high'},
              {
                'id': 'Gemini Neon (High)',
                'name': 'Gemini Neon (High)',
                'resolved': 'gemini-neon-high',
                'observedAt': testNow - 1000,
              },
              {
                'id': 'Gemini Carbon (High)',
                'name': 'Gemini Carbon (High)',
                'resolved': 'gemini-carbon-high',
                'observedAt': testNow - 2000,
              },
            ],
          };
        }
        if (path.startsWith('/sessions/s-stale/transcript')) {
          return <String, dynamic>{
            'available': true,
            'agentSessionId': 'conv-stale',
            'start': 0,
            'cursor': 10,
            'size': 10,
            'events': const <Object>[],
            // 狀態列是 2 小時前的，實際模型是 Gemini Carbon (High)，但啟動參數寫的是 Gemini Neon (High)。
            'statusLine': <String, dynamic>{
              'at': testNow - 2 * 3600 * 1000,
              'product': 'antigravity',
              'agent_state': 'idle',
              'model': {'id': 'Gemini Carbon (High)', 'display_name': 'Gemini Carbon (High)', 'effort': 'high'},
              'effort': {'level': 'high'},
            },
          };
        }
        if (path.contains('/git') || path.contains('/shells')) return <String, dynamic>{'available': false};
        return null;
      };
      api.onPost = (path, body) => {'pending': true};

      final space = _SwitchSpace(api);
      final prefs = Prefs.memory();
      final sStale = _makeAgySession(
        's-stale',
        args: ['--conversation', 'conv-stale', '--model', 'Gemini Neon (High)'],
      );
      space.sessions = [sStale];

      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.reset();
        prefs.dispose();
        space.dispose();
      });

      await tester.pumpWidget(
        _host(
          SessionScreen(
            key: const ValueKey('s-stale'),
            session: sStale,
            space: space,
            now: testNow,
            waiting: 0,
            visible: true,
            prefs: prefs,
            onMenu: null,
            onMissing: (_) {},
          ),
        ),
      );
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      final modelMenu = tester.widget<OptionMenu>(find.byWidgetPredicate((w) => w is OptionMenu && w.label == '模型'));
      expect(modelMenu.text, 'Gemini Carbon (High)');

      // 點選啟動參數裡的那個模型（Neon）：因目前顯示為實際模型 Carbon，應真的送出 /reconnect！
      modelMenu.onSelect!('Gemini Neon');
      await tester.pump(const Duration(milliseconds: 50));
      final calls = api.postCalls.where((c) => c.path == '/sessions/s-stale/reconnect').toList();
      expect(calls, hasLength(1));
      expect((calls.single.body as Map)['model'], 'Gemini Neon (High)');

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });

  testWidgets('④ 排定中提示條寫明目標並保留取消；核對成功提示「已切换到 …」', (tester) async {
    await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(testNow)), () async {
      final api = _SwitchApi();
      api.onGet = (path) {
        if (path == '/agents/agy/models') {
          return {
            'models': [
              {'id': 'Gemini Neon (High)', 'name': 'Gemini Neon (High)', 'observedAt': testNow - 1000},
              {'id': 'Gemini Carbon (High)', 'name': 'Gemini Carbon (High)', 'observedAt': testNow - 2000},
            ],
          };
        }
        if (path.startsWith('/sessions/s-busy/transcript')) {
          return <String, dynamic>{
            'available': true,
            'agentSessionId': 'conv-busy',
            'start': 0,
            'cursor': 10,
            'size': 10,
            'events': const <Object>[],
            'statusLine': <String, dynamic>{
              'at': testNow,
              'product': 'antigravity',
              'agent_state': 'busy',
              'model': {'id': 'Gemini Carbon (High)', 'display_name': 'Gemini Carbon (High)', 'effort': 'high'},
              'effort': {'level': 'high'},
            },
          };
        }
        if (path.startsWith('/sessions/s-next/transcript')) {
          return <String, dynamic>{
            'available': true,
            'agentSessionId': 'conv-busy',
            'start': 0,
            'cursor': 10,
            'size': 10,
            'events': const <Object>[],
            'statusLine': <String, dynamic>{
              'at': testNow + 1000,
              'product': 'antigravity',
              'agent_state': 'idle',
              'model': {'id': 'Gemini Neon (High)', 'display_name': 'Gemini Neon (High)', 'effort': 'high'},
              'effort': {'level': 'high'},
            },
          };
        }
        if (path.contains('/git') || path.contains('/shells')) return <String, dynamic>{'available': false};
        return null;
      };
      api.onPost = (path, body) => {'pending': true};

      final space = _SwitchSpace(api);
      final prefs = Prefs.memory();
      Session current = Session.fromJson({
        'id': 's-busy',
        'agent': 'agy',
        'projectId': 'p1',
        'title': 'Antigravity',
        'status': 'running',
        'createdAt': testNow,
        'args': ['--conversation', 'conv-busy', '--model', 'Gemini Carbon (High)'],
        'cli': {'state': 'busy', 'since': testNow},
      });
      space.sessions = [current];

      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.reset();
        prefs.dispose();
        space.dispose();
      });

      late StateSetter setHostState;
      await tester.pumpWidget(
        _host(
          StatefulBuilder(
            builder: (context, setState) {
              setHostState = setState;
              return SessionScreen(
                key: ValueKey(current.id),
                session: current,
                space: space,
                now: testNow,
                waiting: 0,
                visible: true,
                prefs: prefs,
                onMenu: null,
                onMissing: (_) {},
              );
            },
          ),
        ),
      );
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      // 忙碌時切換模型 → 後端回排定，更新 session.reconnect.pending=true 後在既有提示條寫明目標並保留「取消」。
      final modelMenu = tester.widget<OptionMenu>(find.byWidgetPredicate((w) => w is OptionMenu && w.label == '模型'));
      modelMenu.onSelect!('Gemini Neon');
      await tester.pump(const Duration(milliseconds: 50));
      setHostState(() {
        current = Session.fromJson({
          'id': 's-busy',
          'agent': 'agy',
          'projectId': 'p1',
          'title': 'Antigravity',
          'status': 'running',
          'createdAt': testNow,
          'args': ['--conversation', 'conv-busy', '--model', 'Gemini Carbon (High)'],
          'cli': {'state': 'busy', 'since': testNow},
          'reconnect': {'pending': true},
        });
        space.sessions = [current];
      });
      await tester.pump();
      expect(
        find.descendant(of: find.byType(ReconnectNote), matching: find.textContaining('当前回合结束后切换到 Gemini Neon (High)')),
        findsOneWidget,
      );
      expect(find.descendant(of: find.byType(ReconnectNote), matching: find.text('取消')), findsOneWidget);

      // 接替會話收到非 authenticating 的 Gemini Neon (High) 狀態列 → 提示「已切换到 Gemini Neon (High)」。
      setHostState(() {
        current = _makeAgySession(
          's-next',
          replaces: 's-busy',
          args: ['--conversation', 'conv-busy', '--model', 'Gemini Neon (High)'],
        );
        space.sessions = [current];
      });
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.text('已切换到 Gemini Neon (High)'), findsOneWidget);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });
}

class _FakeDriver implements SessionDriver {
  _FakeDriver(this._onReconnect);

  final void Function(String? model, String? effort) _onReconnect;

  @override
  Future<void> reconnectWith({String? model, String? effort}) async => _onReconnect(model, effort);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
