// Antigravity Auto 模式前端提示與協助開啟測試：
// 涵蓋主動查詢與衝突擋掉（膠囊＋詳情頁）、Shift+Tab 輪詢複查與逾時、
// 系統限制（root 驗證寫入新會話＋技術細節無術語、非 root 複製命令與重新檢查）、
// 排定重連自動偵測接替會話驗證與取消重連、帳號不支援、原因不明、409／500／403 失敗處理、
// 中轉連線各步驟停用、Claude／Codex 不呼叫此接口，以及純函式對照。
import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart' show Session;
import 'package:tap_code/api/stream.dart';
import 'package:tap_code/cli/agy_auto_mode.dart';
import 'package:tap_code/logic/details.dart' show cliSettings;
import 'package:tap_code/logic/team.dart' show TeamMember, resolveMemberMetrics;
import 'package:tap_code/pages/session/session_options.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/team/team_member_detail.dart';
import 'package:tap_code/pages/team/team_member_status.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/float_portal.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;
import 'test_now.dart' show testNow;

class _AgyApi extends FakeApi {
  final getCalls = <String>[];
  final postCalls = <({String path, Object? body})>[];
  final deleteCalls = <String>[];

  FutureOr<Object?> Function(String path)? onGet;
  FutureOr<Object?> Function(String path, Object? body)? onPost;
  FutureOr<Object?> Function(String path)? onDelete;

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

  @override
  Future<T> delete<T>(String path) async {
    deleteCalls.add(path);
    final res = await onDelete?.call(path);
    if (res is Exception) throw res;
    if (res != null) return res as T;
    return super.delete<T>(path);
  }
}

class _Space extends ServerSpace {
  _Space(this.fake, {super.relay}) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't')) {
    capabilities = const {'agentAutoMode': true};
  }

  final _AgyApi fake;

  @override
  Api get api => fake;

  void emitSessions(List<Session> next) {
    sessions = next;
    notifyListeners();
  }
}

class _FakeStream extends SessionStream {
  _FakeStream(this.terminal, {required super.session})
    : super(address: 'http://fake', token: 'test', onChanged: () {}) {
    close();
  }

  final SessionTerminal terminal;
  final keysSent = <String>[];
  String footerMode = 'manual';

  @override
  Future<void> send(List<int> data) async {
    final text = utf8.decode(data);
    keysSent.add(text);
    if (text == '\x1b[Z') {
      const cycle = ['manual', 'accept-edits', 'auto', 'plan'];
      final idx = cycle.indexOf(footerMode);
      footerMode = cycle[(idx + 1) % cycle.length];
      final line = footerMode == 'manual' ? '? for shortcuts' : '$footerMode · ? for shortcuts';
      terminal.write(Uint8List.fromList(utf8.encode('\x1b[2J\x1b[H$line\r\n')));
    }
  }
}

Widget _host(Widget child, {bool touch = false}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, inner) => UiScale(
    touch: touch,
    child: TapThemeScope(
      brightness: Brightness.light,
      child: FloatHost(child: inner!),
    ),
  ),
  home: Scaffold(body: Center(child: child)),
);

Future<void> _mountChip(
  WidgetTester tester, {
  required SessionOptions options,
  required ValueNotifier<OptionValues> values,
  List<String> args = const [],
  Size size = const Size(1280, 860),
  bool touch = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    _host(
      ListenableBuilder(
        listenable: Listenable.merge([options, values]),
        builder: (context, _) =>
            options.modeChip(context, options.apply(values.value), args: args, disabled: false) ??
            const SizedBox.shrink(),
      ),
      touch: touch,
    ),
  );
  await tester.pump();
}

Session _agySession(String id, {String? replaces}) => Session.fromJson({
  'id': id,
  'agent': 'agy',
  'projectId': 'p1',
  'title': 'Antigravity',
  'status': 'running',
  'createdAt': testNow,
  'replaces': ?replaces,
});

void main() {
  testWidgets('Auto 可用：Shift+Tab 后轮询等待状态列更新，首次仍回报 manual 时不误报未能切换', (tester) async {
    final api = _AgyApi();
    var postCycleChecks = 0;
    var cycling = false;
    api.onGet = (path) {
      if (path.startsWith('/agents/agy/auto-mode')) {
        if (!cycling) {
          return <String, dynamic>{
            'available': true,
            'reason': 'none',
            'message': '可用',
            'canEnable': false,
            'executable': '/usr/local/bin/agy',
            'mode': 'manual',
            'restartRequired': false,
            'command': null,
          };
        }
        postCycleChecks++;
        // 第一次點選前先查 1 次（manual），Shift+Tab 後第 1 次複查仍為舊狀態 manual，第 2 次更新為 auto。
        return <String, dynamic>{
          'available': true,
          'reason': 'none',
          'message': '可用',
          'canEnable': false,
          'executable': '/usr/local/bin/agy',
          'mode': postCycleChecks >= 3 ? 'auto' : 'manual',
          'restartRequired': false,
          'command': null,
        };
      }
      return null;
    };
    final space = _Space(api);
    final terminal = SessionTerminal(cols: 80, rows: 24);
    terminal.write(Uint8List.fromList(utf8.encode('? for shortcuts\r\n')));
    final stream = _FakeStream(terminal, session: 's1');
    final flashes = <String>[];
    final notices = <String>[];
    final options = SessionOptions(
      space: space,
      agent: 'agy',
      stream: stream,
      terminal: terminal,
      prefs: null,
      onRun: (_) async => true,
      onNotice: notices.add,
      onFlash: flashes.add,
      onSettle: () {},
      agyPollInterval: const Duration(milliseconds: 10),
      agyPollAttempts: 4,
    );
    final values = ValueNotifier<OptionValues>((mode: 'manual', model: 'Gemini 4', effort: null, fast: false));
    addTearDown(() {
      values.dispose();
      options.dispose();
      terminal.dispose();
      space.dispose();
    });

    await _mountChip(tester, options: options, values: values);
    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')));
    await tester.pumpAndSettle();

    // 打開選單時先預查一次。
    expect(api.getCalls.where((p) => p == '/agents/agy/auto-mode?sessionId=s1'), isNotEmpty);

    cycling = true;
    await tester.tap(find.bySemanticsLabel('Auto mode'));
    await tester.pumpAndSettle();

    expect(postCycleChecks, 3);
    expect(flashes, contains('已切换：Auto mode'));
    expect(options.overrides.mode, 'auto');
    expect(notices, isEmpty);
  });

  testWidgets('Shift+Tab 轮询超时但提示列已是 auto：显示等待回报提示，不写回旧模式 Default', (tester) async {
    final api = _AgyApi();
    api.onGet = (_) => <String, dynamic>{
      'available': true,
      'reason': 'none',
      'message': '可用',
      'canEnable': false,
      'executable': '/usr/local/bin/agy',
      'mode': 'manual',
      'restartRequired': false,
      'command': null,
    };
    final space = _Space(api);
    final terminal = SessionTerminal(cols: 80, rows: 24);
    terminal.write(Uint8List.fromList(utf8.encode('? for shortcuts\r\n')));
    final stream = _FakeStream(terminal, session: 's1');
    final flashes = <String>[];
    final notices = <String>[];
    final options = SessionOptions(
      space: space,
      agent: 'agy',
      stream: stream,
      terminal: terminal,
      prefs: null,
      onRun: (_) async => true,
      onNotice: notices.add,
      onFlash: flashes.add,
      onSettle: () {},
      agyPollInterval: const Duration(milliseconds: 5),
      agyPollAttempts: 2,
    );
    final values = ValueNotifier<OptionValues>((mode: 'manual', model: 'Gemini 4', effort: null, fast: false));
    addTearDown(() {
      values.dispose();
      options.dispose();
      terminal.dispose();
      space.dispose();
    });

    await _mountChip(tester, options: options, values: values);
    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Auto mode'));
    await tester.pumpAndSettle();

    expect(flashes, contains('已发送切换请求，正在等待程序回报实际审批模式'));
    expect(notices, isEmpty);
    expect(options.overrides.mode, isNot('manual'));
  });

  testWidgets('系统限制（root）：主界面与技术细节均不含术语，验证结果写入接替新会话而非旧会话', (tester) async {
    final api = _AgyApi();
    var phase = 'restricted';
    api.onGet = (path) {
      if (path == '/agents/agy/auto-mode?sessionId=s1') {
        return <String, dynamic>{
          'available': false,
          'reason': 'system',
          'message': 'AppArmor userns restriction blocked sandbox',
          'canEnable': true,
          'executable': '/root/.local/bin/agy',
          'mode': 'manual',
          'restartRequired': false,
          'command': null,
        };
      }
      if (path == '/agents/agy/auto-mode?sessionId=s2') {
        return <String, dynamic>{
          'available': phase == 'ready',
          'reason': 'none',
          'message': 'Auto 模式可用',
          'canEnable': false,
          'executable': '/root/.local/bin/agy',
          'mode': phase == 'ready' ? 'auto' : null,
          'restartRequired': false,
          'command': null,
        };
      }
      return null;
    };
    api.onPost = (path, body) {
      if (path != '/agents/agy/auto-mode') return null;
      final map = body as Map<String, dynamic>;
      if (map['action'] == 'enable') {
        expect(map['confirmed'], isTrue);
        expect(map['executable'], '/root/.local/bin/agy');
        return <String, dynamic>{
          'available': false,
          'reason': 'none',
          'message': '已加载系统规则，请重新连接会话',
          'canEnable': false,
          'executable': '/root/.local/bin/agy',
          'mode': null,
          'restartRequired': true,
          'command': null,
        };
      }
      if (map['action'] == 'restart') {
        expect(map['confirmed'], isTrue);
        expect(map['sessionId'], 's1');
        expect(map['executable'], '/root/.local/bin/agy');
        phase = 'ready';
        return <String, dynamic>{
          'available': true,
          'reason': 'none',
          'message': '已重新连接',
          'canEnable': false,
          'executable': '/root/.local/bin/agy',
          'mode': null,
          'restartRequired': false,
          'command': null,
          'session': {
            'id': 's2',
            'agent': 'agy',
            'projectId': 'p1',
            'title': 'Antigravity',
            'status': 'running',
            'createdAt': testNow,
            'replaces': 's1',
          },
        };
      }
      return null;
    };

    final space = _Space(api);
    final t1 = SessionTerminal(cols: 80, rows: 24);
    final s1Stream = _FakeStream(t1, session: 's1');
    final t2 = SessionTerminal(cols: 80, rows: 24);
    final s2Stream = _FakeStream(t2, session: 's2');
    SessionOptions? s2Options;
    late final SessionOptions s1Options;
    s1Options = SessionOptions(
      space: space,
      agent: 'agy',
      stream: s1Stream,
      terminal: t1,
      prefs: null,
      onRun: (_) async => true,
      onNotice: (_) {},
      onFlash: (_) {},
      onSettle: () {},
      onReplaced: (next) {
        // 模擬 WorkspacePage 以 ValueKey(session.id) 建立全新 SessionScreen 與 SessionOptions。
        s2Options = SessionOptions(
          space: space,
          agent: next.agent,
          sessionId: next.id,
          stream: s2Stream,
          terminal: t2,
          prefs: null,
          onRun: (_) async => true,
          onNotice: (_) {},
          onFlash: (_) {},
          onSettle: () {},
        );
      },
      agyPollInterval: const Duration(milliseconds: 5),
      agyPollAttempts: 4,
    );
    final values = ValueNotifier<OptionValues>((mode: 'manual', model: 'Gemini 4', effort: null, fast: false));
    addTearDown(() {
      values.dispose();
      s1Options.dispose();
      s2Options?.dispose();
      t1.dispose();
      t2.dispose();
      space.dispose();
    });

    await _mountChip(tester, options: s1Options, values: values);
    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')));
    await tester.pumpAndSettle();

    await tester.tap(find.bySemanticsLabel('Auto mode'));
    await tester.pumpAndSettle();

    expect(s1Stream.keysSent, isEmpty);
    expect(find.text('开启 Auto 模式'), findsOneWidget);
    expect(find.textContaining('当前系统限制了运行隔离环境'), findsOneWidget);
    expect(find.textContaining('AppArmor'), findsNothing);
    expect(find.textContaining('userns'), findsNothing);

    // 展開技術細節：顯示路徑與「重新连接会话」，且完全不含 AppArmor／userns／用户命名空间／重启会话。
    await tester.tap(find.bySemanticsLabel('查看技术细节'));
    await tester.pumpAndSettle();
    expect(find.textContaining('/root/.local/bin/agy'), findsOneWidget);
    expect(find.textContaining('重新连接会话'), findsWidgets);
    expect(find.textContaining('AppArmor'), findsNothing);
    expect(find.textContaining('userns'), findsNothing);
    expect(find.textContaining('用户命名空间'), findsNothing);
    expect(find.textContaining('重启会话'), findsNothing);

    // 點擊「同意并开启」：自動送 enable → restart → 輪詢新會話 s2，驗證結果寫進新會話 s2 的 SessionOptions。
    await tester.tap(find.text('同意并开启'));
    await tester.pumpAndSettle();

    expect(api.postCalls.map((c) => (c.body as Map)['action']).toList(), ['enable', 'restart']);
    expect(api.getCalls, contains('/agents/agy/auto-mode?sessionId=s2'));
    expect(find.textContaining('Auto 模式已开启'), findsWidgets);
    expect(s2Options, isNotNull);
    expect(s2Options!.agyAutoStatus?.isAutoActive, isTrue);
    expect(s2Options!.overrides.mode, 'auto');
    expect(s1Options.overrides.mode, isNot('auto'));
  });

  testWidgets('系统限制（非 root，手机推入页面）：显示可复制命令，「已执行，重新检查」生效后重开验证', (tester) async {
    final copied = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          final args = call.arguments as Map?;
          if (args?['text'] is String) copied.add(args!['text'] as String);
        }
        return null;
      },
    );
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    const sudoCmd =
        "sudo install -m 0644 /dev/stdin /etc/apparmor.d/tap-antigravity <<'TAP_CODE_RULE'\nrule\nTAP_CODE_RULE";
    var ruleApplied = false;
    final api = _AgyApi();
    api.onGet = (path) {
      if (path == '/agents/agy/auto-mode?sessionId=s1') {
        return <String, dynamic>{
          'available': false,
          'reason': ruleApplied ? 'none' : 'system',
          'message': ruleApplied ? '已加载系统规则' : '系统安全设置阻止沙箱',
          'canEnable': !ruleApplied,
          'executable': '/home/u/.local/bin/agy',
          'mode': 'manual',
          'restartRequired': ruleApplied,
          'command': null,
        };
      }
      if (path == '/agents/agy/auto-mode?sessionId=s2') {
        return <String, dynamic>{
          'available': true,
          'reason': 'none',
          'message': '可用',
          'canEnable': false,
          'executable': '/home/u/.local/bin/agy',
          'mode': 'auto',
          'restartRequired': false,
          'command': null,
        };
      }
      return null;
    };
    api.onPost = (path, body) {
      if (path != '/agents/agy/auto-mode') return null;
      final map = body as Map<String, dynamic>;
      if (map['action'] == 'enable') {
        return <String, dynamic>{
          'available': false,
          'reason': 'system',
          'message': '请在终端运行命令',
          'canEnable': true,
          'executable': '/home/u/.local/bin/agy',
          'mode': null,
          'restartRequired': false,
          'command': sudoCmd,
        };
      }
      if (map['action'] == 'restart') {
        return <String, dynamic>{
          'available': true,
          'reason': 'none',
          'message': '已重新连接',
          'canEnable': false,
          'executable': '/home/u/.local/bin/agy',
          'mode': null,
          'restartRequired': false,
          'command': null,
          'session': {
            'id': 's2',
            'agent': 'agy',
            'projectId': 'p1',
            'title': 'Antigravity',
            'status': 'running',
            'createdAt': testNow,
            'replaces': 's1',
          },
        };
      }
      return null;
    };

    final space = _Space(api);
    final terminal = SessionTerminal(cols: 80, rows: 24);
    final stream = _FakeStream(terminal, session: 's1');
    final options = SessionOptions(
      space: space,
      agent: 'agy',
      stream: stream,
      terminal: terminal,
      prefs: null,
      onRun: (_) async => true,
      onNotice: (_) {},
      onFlash: (_) {},
      onSettle: () {},
      agyPollInterval: const Duration(milliseconds: 5),
      agyPollAttempts: 3,
    );
    final values = ValueNotifier<OptionValues>((mode: 'manual', model: 'Gemini 4', effort: null, fast: false));
    addTearDown(() {
      values.dispose();
      options.dispose();
      terminal.dispose();
      space.dispose();
    });

    await _mountChip(tester, options: options, values: values, size: const Size(390, 844), touch: true);
    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Auto mode'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('同意并开启'));
    await tester.pumpAndSettle();

    expect(find.textContaining('sudo install -m 0644'), findsOneWidget);
    expect(find.text('已执行，重新检查'), findsOneWidget);

    await tester.tap(find.text('复制命令'));
    await tester.pump();
    expect(copied, [sudoCmd]);
    expect(find.text('已复制'), findsOneWidget);

    await tester.tap(find.text('已执行，重新检查'));
    await tester.pumpAndSettle();
    expect(find.textContaining('尚未检测到已生效的系统安全规则'), findsOneWidget);

    ruleApplied = true;
    await tester.tap(find.text('已执行，重新检查'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Auto 模式已开启'), findsWidgets);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('排定重连后接替会话出现时自动对新会话调用 GET 复查并交付结果', (tester) async {
    final api = _AgyApi();
    api.onGet = (path) {
      if (path == '/agents/agy/auto-mode?sessionId=s1') {
        return <String, dynamic>{
          'available': false,
          'reason': 'none',
          'message': '规则已就绪',
          'canEnable': false,
          'executable': '/root/.local/bin/agy',
          'mode': 'manual',
          'restartRequired': true,
          'command': null,
        };
      }
      if (path == '/agents/agy/auto-mode?sessionId=s2') {
        return <String, dynamic>{
          'available': true,
          'reason': 'none',
          'message': '可用',
          'canEnable': false,
          'executable': '/root/.local/bin/agy',
          'mode': 'auto',
          'restartRequired': false,
          'command': null,
        };
      }
      return null;
    };
    api.onPost = (path, body) => <String, dynamic>{
      'available': true,
      'reason': 'none',
      'message': '已排定重连',
      'canEnable': false,
      'executable': '/root/.local/bin/agy',
      'mode': 'manual',
      'restartRequired': false,
      'command': null,
      'pendingReconnect': true,
    };

    final space = _Space(api)..sessions = [_agySession('s1')];
    final t1 = SessionTerminal(cols: 80, rows: 24);
    final s1Stream = _FakeStream(t1, session: 's1');
    final t2 = SessionTerminal(cols: 80, rows: 24);
    final s2Stream = _FakeStream(t2, session: 's2');
    SessionOptions? s2Options;
    final options = SessionOptions(
      space: space,
      agent: 'agy',
      stream: s1Stream,
      terminal: t1,
      prefs: null,
      onRun: (_) async => true,
      onNotice: (_) {},
      onFlash: (_) {},
      onSettle: () {},
      onReplaced: (next) {
        s2Options = SessionOptions(
          space: space,
          agent: next.agent,
          sessionId: next.id,
          stream: s2Stream,
          terminal: t2,
          prefs: null,
          onRun: (_) async => true,
          onNotice: (_) {},
          onFlash: (_) {},
          onSettle: () {},
        );
      },
      agyPollInterval: const Duration(milliseconds: 5),
      agyPollAttempts: 3,
    );
    final values = ValueNotifier<OptionValues>((mode: 'manual', model: 'Gemini 4', effort: null, fast: false));
    addTearDown(() {
      values.dispose();
      options.dispose();
      s2Options?.dispose();
      t1.dispose();
      t2.dispose();
      space.dispose();
    });

    await _mountChip(tester, options: options, values: values);
    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Auto mode'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('重新连接并开启'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已排定在本轮结束后重新连接会话'), findsOneWidget);

    // 本輪結束、後端推送接替會話 s2（replaces: s1）：面板自動對 s2 查 GET 並寫入 s2 的 SessionOptions。
    space.emitSessions([_agySession('s1'), _agySession('s2', replaces: 's1')]);
    await tester.pumpAndSettle();

    expect(api.getCalls, contains('/agents/agy/auto-mode?sessionId=s2'));
    expect(find.textContaining('Auto 模式已开启'), findsWidgets);
    expect(s2Options, isNotNull);
    expect(s2Options!.agyAutoStatus?.isAutoActive, isTrue);
    expect(s2Options!.overrides.mode, 'auto');
  });

  testWidgets('回合进行中重开返回 pendingReconnect，点击「取消重连」调用 DELETE /sessions/{id}/reconnect', (tester) async {
    final api = _AgyApi();
    api.onGet = (path) => <String, dynamic>{
      'available': false,
      'reason': 'none',
      'message': '规则已就绪',
      'canEnable': false,
      'executable': '/root/.local/bin/agy',
      'mode': 'manual',
      'restartRequired': true,
      'command': null,
    };
    api.onPost = (path, body) => <String, dynamic>{
      'available': true,
      'reason': 'none',
      'message': '已排定重连',
      'canEnable': false,
      'executable': '/root/.local/bin/agy',
      'mode': 'manual',
      'restartRequired': false,
      'command': null,
      'pendingReconnect': true,
    };
    api.onDelete = (path) => <String, dynamic>{'cancelled': true};

    final space = _Space(api);
    final terminal = SessionTerminal(cols: 80, rows: 24);
    final stream = _FakeStream(terminal, session: 's1');
    final options = SessionOptions(
      space: space,
      agent: 'agy',
      stream: stream,
      terminal: terminal,
      prefs: null,
      onRun: (_) async => true,
      onNotice: (_) {},
      onFlash: (_) {},
      onSettle: () {},
    );
    final values = ValueNotifier<OptionValues>((mode: 'manual', model: 'Gemini 4', effort: null, fast: false));
    addTearDown(() {
      values.dispose();
      options.dispose();
      terminal.dispose();
      space.dispose();
    });

    await _mountChip(tester, options: options, values: values);
    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Auto mode'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('重新连接并开启'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已排定在本轮结束后重新连接会话'), findsOneWidget);

    await tester.tap(find.text('取消重连'));
    await tester.pumpAndSettle();
    expect(api.deleteCalls, ['/sessions/s1/reconnect']);
    expect(find.textContaining('已取消排定的重新连接'), findsOneWidget);
  });

  testWidgets('账号不支持（reason=account）：Auto 选项显示不可用且不提供开启', (tester) async {
    final api = _AgyApi();
    api.onGet = (path) => <String, dynamic>{
      'available': false,
      'reason': 'account',
      'message': '当前账号暂未开放或不支持 Auto 模式',
      'canEnable': false,
      'executable': '/usr/local/bin/agy',
      'mode': 'plan',
      'restartRequired': false,
      'command': null,
    };

    final space = _Space(api);
    final terminal = SessionTerminal(cols: 80, rows: 24);
    final stream = _FakeStream(terminal, session: 's1');
    final options = SessionOptions(
      space: space,
      agent: 'agy',
      stream: stream,
      terminal: terminal,
      prefs: null,
      onRun: (_) async => true,
      onNotice: (_) {},
      onFlash: (_) {},
      onSettle: () {},
    );
    final values = ValueNotifier<OptionValues>((mode: 'plan', model: 'Gemini 4', effort: null, fast: false));
    addTearDown(() {
      values.dispose();
      options.dispose();
      terminal.dispose();
      space.dispose();
    });

    await _mountChip(tester, options: options, values: values);
    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')));
    await tester.pumpAndSettle();

    expect(find.text('暂不支持'), findsOneWidget);
    expect(find.text('当前账号尚不支持 Auto 模式'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('Auto mode'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(stream.keysSent, isEmpty);
    expect(find.text('同意并开启'), findsNothing);
    expect(api.postCalls, isEmpty);
  });

  testWidgets('原因不明、enable 409（账号不支持与路径变化）、restart 失败与轮询超时及查询失败处理', (tester) async {
    final api = _AgyApi();
    var modeResp = <String, dynamic>{
      'available': false,
      'reason': 'unknown',
      'message': '路径权限不安全，无法确认是否支持',
      'canEnable': false,
      'executable': '/tmp/agy',
      'mode': 'accept-edits',
      'restartRequired': false,
      'command': null,
    };
    api.onGet = (_) => modeResp;

    final space = _Space(api);
    final terminal = SessionTerminal(cols: 80, rows: 24);
    final stream = _FakeStream(terminal, session: 's1');
    final notices = <String>[];
    final options = SessionOptions(
      space: space,
      agent: 'agy',
      stream: stream,
      terminal: terminal,
      prefs: null,
      onRun: (_) async => true,
      onNotice: notices.add,
      onFlash: (_) {},
      onSettle: () {},
      agyPollInterval: const Duration(milliseconds: 5),
      agyPollAttempts: 2,
    );
    final values = ValueNotifier<OptionValues>((mode: 'accept-edits', model: 'Gemini 4', effort: null, fast: false));
    addTearDown(() {
      values.dispose();
      options.dispose();
      terminal.dispose();
      space.dispose();
    });

    await _mountChip(tester, options: options, values: values);
    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Auto mode'));
    await tester.pumpAndSettle();

    expect(find.text('Auto 模式暂不可用'), findsOneWidget);
    expect(find.textContaining('当前实际审批模式：Accept edits'), findsOneWidget);
    expect(find.text('同意并开启'), findsNothing);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    // enable 409：程序路徑變更，重新查詢刷新 executable 後重試應送出新路徑。
    modeResp = <String, dynamic>{
      'available': false,
      'reason': 'system',
      'message': '系统安全设置阻止沙箱',
      'canEnable': true,
      'executable': '/usr/bin/agy-old',
      'mode': 'manual',
      'restartRequired': false,
      'command': null,
    };
    var postCount = 0;
    api.onPost = (_, body) {
      postCount++;
      final map = body as Map<String, dynamic>;
      if (postCount == 1) {
        modeResp = {...modeResp, 'executable': '/usr/bin/agy-new'};
        return const ApiError('程序路径已更改，请重新检查并确认', 409);
      }
      if (map['action'] == 'enable') {
        expect(map['executable'], '/usr/bin/agy-new');
        return <String, dynamic>{
          'available': false,
          'reason': 'none',
          'message': '已加载',
          'canEnable': false,
          'executable': '/usr/bin/agy-new',
          'mode': null,
          'restartRequired': true,
          'command': null,
        };
      }
      // restart 失敗回 500。
      return const ApiError('重新连接会话失败', 500);
    };

    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Auto mode'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('同意并开启'));
    await tester.pumpAndSettle();
    expect(find.text('程序路径已更改，请重新检查并确认'), findsOneWidget);

    await tester.tap(find.text('同意并开启'));
    await tester.pumpAndSettle();
    expect(find.text('重新连接会话失败'), findsOneWidget);

    // 重開成功但輪詢逾時（mode 一直是 null）：應顯示「程序尚未回报实际审批模式」。
    api.onGet = (path) => path.endsWith('s2')
        ? <String, dynamic>{
            'available': true,
            'reason': 'none',
            'message': '等待回报',
            'canEnable': false,
            'executable': '/usr/bin/agy-new',
            'mode': null,
            'restartRequired': false,
            'command': null,
          }
        : modeResp;
    api.onPost = (_, _) => <String, dynamic>{
      'available': true,
      'reason': 'none',
      'message': '已重新连接',
      'canEnable': false,
      'executable': '/usr/bin/agy-new',
      'mode': null,
      'restartRequired': false,
      'command': null,
      'session': {
        'id': 's2',
        'agent': 'agy',
        'projectId': 'p1',
        'title': 'Antigravity',
        'status': 'running',
        'createdAt': testNow,
        'replaces': 's1',
      },
    };
    await tester.tap(find.text('重新连接并开启'));
    await tester.pumpAndSettle();
    expect(find.textContaining('程序尚未回报实际审批模式'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    // enable 409（帳號不支援）：自動切換至帳號不支援畫面。
    modeResp = <String, dynamic>{
      'available': false,
      'reason': 'system',
      'message': '系统安全设置阻止沙箱',
      'canEnable': true,
      'executable': '/usr/bin/agy-new',
      'mode': 'manual',
      'restartRequired': false,
      'command': null,
    };
    api.onGet = (_) => modeResp;
    api.onPost = (_, _) {
      modeResp = {...modeResp, 'reason': 'account', 'canEnable': false};
      return const ApiError('当前账号不支持 Auto 模式', 409);
    };
    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Auto mode'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('同意并开启'));
    await tester.pumpAndSettle();
    expect(find.textContaining('当前账号尚不支持 Auto 模式'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    // 查詢失敗／離線（新會話尚未快取為帳號停用）：不送鍵且顯示無英文例外細節的中文提示。
    final offlineApi = _AgyApi()..onGet = (_) => Exception('SocketException: offline');
    final offlineSpace = _Space(offlineApi);
    final offlineNotices = <String>[];
    final offlineOptions = SessionOptions(
      space: offlineSpace,
      agent: 'agy',
      stream: stream,
      terminal: terminal,
      prefs: null,
      onRun: (_) async => true,
      onNotice: offlineNotices.add,
      onFlash: (_) {},
      onSettle: () {},
    );
    addTearDown(() {
      offlineOptions.dispose();
      offlineSpace.dispose();
    });
    await _mountChip(tester, options: offlineOptions, values: values);
    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Auto mode'));
    await tester.pumpAndSettle();
    expect(stream.keysSent, isEmpty);
    expect(offlineNotices, ['未能检查 Auto 模式可用性，请稍后重试']);
  });

  testWidgets('中转连接：prompt、restartReady 与 command 均提示执行机器且禁用 POST；直连 403 区分重新连接文案', (tester) async {
    final api = _AgyApi();
    var modeResp = <String, dynamic>{
      'available': false,
      'reason': 'system',
      'message': '系统安全设置阻止沙箱',
      'canEnable': true,
      'executable': '/usr/local/bin/agy',
      'mode': 'manual',
      'restartRequired': false,
      'command': null,
    };
    api.onGet = (_) => modeResp;

    final relayedSpace = _Space(api, relay: 'remote-1');
    final terminal = SessionTerminal(cols: 80, rows: 24);
    final stream = _FakeStream(terminal, session: 's1');
    final options = SessionOptions(
      space: relayedSpace,
      agent: 'agy',
      stream: stream,
      terminal: terminal,
      prefs: null,
      onRun: (_) async => true,
      onNotice: (_) {},
      onFlash: (_) {},
      onSettle: () {},
    );
    final values = ValueNotifier<OptionValues>((mode: 'manual', model: 'Gemini 4', effort: null, fast: false));
    addTearDown(() {
      values.dispose();
      options.dispose();
      terminal.dispose();
      relayedSpace.dispose();
    });

    await _mountChip(tester, options: options, values: values);

    // 1. prompt 步驟（中轉）：不寫「本机安全规则」，停用「同意并开启」。
    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Auto mode'));
    await tester.pumpAndSettle();
    expect(find.textContaining('当前通过中转连接，无法在该执行机器上开启 Auto 模式'), findsOneWidget);
    expect(find.textContaining('本机安全规则'), findsNothing);
    await tester.tap(find.text('同意并开启'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(api.postCalls, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    // 2. restartReady 步驟（中轉）：顯示提示條且停用「重新连接并开启」。
    modeResp = {...modeResp, 'canEnable': false, 'restartRequired': true, 'reason': 'none'};
    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Auto mode'));
    await tester.pumpAndSettle();
    expect(find.textContaining('当前通过中转连接，无法在该执行机器上开启 Auto 模式'), findsOneWidget);
    await tester.tap(find.text('重新连接并开启'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(api.postCalls, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    // 3. command 步驟（中轉）：顯示提示條且停用「已执行，重新检查」。
    modeResp = {...modeResp, 'canEnable': true, 'restartRequired': false, 'reason': 'system', 'command': 'sudo cmd'};
    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Auto mode'));
    await tester.pumpAndSettle();
    expect(find.textContaining('当前通过中转连接，无法在该执行机器上开启 Auto 模式'), findsOneWidget);
    await tester.tap(find.text('已执行，重新检查'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(api.postCalls, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    // 4. 直連空間呼叫 restart 回 403：顯示針對重新連接的 403 說明。
    final directApi = _AgyApi();
    directApi.onGet = (_) => <String, dynamic>{
      'available': false,
      'reason': 'none',
      'message': '规则已就绪',
      'canEnable': false,
      'executable': '/usr/local/bin/agy',
      'mode': 'manual',
      'restartRequired': true,
      'command': null,
    };
    directApi.onPost = (_, _) => const ApiError('forbidden', 403);
    final directSpace = _Space(directApi);
    final directOptions = SessionOptions(
      space: directSpace,
      agent: 'agy',
      stream: stream,
      terminal: terminal,
      prefs: null,
      onRun: (_) async => true,
      onNotice: (_) {},
      onFlash: (_) {},
      onSettle: () {},
    );
    addTearDown(() {
      directOptions.dispose();
      directSpace.dispose();
    });
    await _mountChip(tester, options: directOptions, values: values);
    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Auto mode'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重新连接并开启'));
    await tester.pumpAndSettle();
    expect(find.textContaining('无法在此执行机器上重新连接会话'), findsOneWidget);
  });

  testWidgets('状态列回报 cycle_mode=auto 但后端判定不可用：首次查询前与返回后（mode=auto）胶囊与详情页均不显示 Auto', (tester) async {
    await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(testNow)), () async {
      final api = _AgyApi();
      final autoCheckGate = Completer<Map<String, dynamic>>();
      api.onGet = (path) {
        if (path.startsWith('/sessions/s_conflict/transcript')) {
          return <String, dynamic>{
            'available': true,
            'agentSessionId': 'conv-1',
            'start': 0,
            'cursor': 0,
            'size': 0,
            'items': const <Object>[],
            'statusLine': <String, dynamic>{
              'at': testNow,
              'product': 'antigravity',
              'cycle_mode': 'auto',
              'permission_mode': 'auto',
              'model': {'id': 'demo', 'display_name': 'Gemini 4'},
            },
          };
        }
        if (path == '/agents/agy/auto-mode?sessionId=s_conflict') {
          return autoCheckGate.future;
        }
        if (path.startsWith('/sessions/s_conflict/git') || path.startsWith('/sessions/s_conflict/shells')) {
          return <String, dynamic>{'available': false};
        }
        if (path == '/agents/agy/models') {
          return <String, dynamic>{'models': const <Object>[]};
        }
        return null;
      };
      final space = _Space(api);
      final prefs = Prefs.memory()..inspector = true;
      final session = _agySession('s_conflict');
      space.sessions = [session];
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
            session: session,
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

      // 第一次查詢尚未回來前，即使狀態列已報 cycle_mode=auto，膠囊與詳情頁也不先顯示 Auto。
      expect(api.getCalls, contains('/agents/agy/auto-mode?sessionId=s_conflict'));
      expect(find.bySemanticsLabel('审批模式：Auto'), findsNothing);
      expect(find.bySemanticsLabel('审批模式：审批'), findsOneWidget);
      expect(find.text('Auto mode'), findsNothing);

      // 後端依實際行為照原樣回傳狀態列模式 auto，同時以 available=false 表達衝突。
      autoCheckGate.complete(<String, dynamic>{
        'available': false,
        'reason': 'account',
        'message': '当前账号不支持 Auto 模式',
        'canEnable': false,
        'executable': '/usr/local/bin/agy',
        'mode': 'auto',
        'restartRequired': false,
        'command': null,
      });
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      // 查詢回來後：膠囊維持中性「审批」（不顯示 Auto），詳情頁亦不顯示 Auto mode。
      expect(find.bySemanticsLabel('审批模式：Auto'), findsNothing);
      expect(find.bySemanticsLabel('审批模式：审批'), findsOneWidget);
      expect(find.text('Auto mode'), findsNothing);
    });
  });

  testWidgets('Auto 生效后经菜单或终端切回 Default，关闭再打开同一会话不得沿用旧缓存显示 Auto', (tester) async {
    Future<void> verifyReopen({required bool viaTerminal}) async {
      var backendMode = 'auto';
      final api = _AgyApi()
        ..onGet = (path) => path.startsWith('/agents/agy/auto-mode')
            ? <String, dynamic>{
                'available': true,
                'reason': 'none',
                'message': '系统支持 Auto 模式，实际审批模式以程序回报为准',
                'canEnable': false,
                'executable': '/usr/local/bin/agy',
                'mode': backendMode,
                'restartRequired': false,
                'command': null,
              }
            : null;
      final space = _Space(api);
      addTearDown(space.dispose);

      // 1. 初次開啟 s1：CLI 為 auto，打開選單查到已生效。
      final t1 = SessionTerminal(cols: 80, rows: 24)
        ..write(Uint8List.fromList(utf8.encode('auto · ? for shortcuts\r\n')));
      final s1 = _FakeStream(t1, session: 's1')..footerMode = 'auto';
      final o1 = SessionOptions(
        space: space,
        agent: 'agy',
        stream: s1,
        terminal: t1,
        prefs: null,
        onRun: (_) async => true,
        onNotice: (_) {},
        onFlash: (_) {},
        onSettle: () {},
      );
      final v1 = ValueNotifier<OptionValues>((mode: 'auto', model: 'Gemini 4', effort: null, fast: false));
      await _mountChip(tester, options: o1, values: v1);
      await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')));
      await tester.pumpAndSettle();
      expect(o1.agyAutoStatus?.isAutoActive, isTrue);

      // 2. 切回 Default：經選單點 Default mode，或在終端按兩次 Shift+Tab。
      if (viaTerminal) {
        await s1.send(utf8.encode('\x1b[Z'));
        await s1.send(utf8.encode('\x1b[Z'));
        expect(s1.footerMode, 'manual');
        backendMode = 'manual';
      } else {
        backendMode = 'manual';
        await tester.tap(find.bySemanticsLabel('Default mode'));
        await tester.pumpAndSettle();
        expect(o1.overrides.mode, 'manual');
      }

      // 3. 關閉會話畫面並銷毀舊控制器。
      await tester.pumpWidget(const SizedBox.shrink());
      o1.dispose();
      v1.dispose();
      t1.dispose();

      // 4. 再次打開同一會話 s1：新 SessionOptions 不得帶入舊 overrides=auto，且模式顯示為 Default。
      final t2 = SessionTerminal(cols: 80, rows: 24)..write(Uint8List.fromList(utf8.encode('? for shortcuts\r\n')));
      final s2 = _FakeStream(t2, session: 's1')..footerMode = 'manual';
      final o2 = SessionOptions(
        space: space,
        agent: 'agy',
        stream: s2,
        terminal: t2,
        prefs: null,
        onRun: (_) async => true,
        onNotice: (_) {},
        onFlash: (_) {},
        onSettle: () {},
      );
      addTearDown(() {
        o2.dispose();
        t2.dispose();
      });
      o2.observe(null);
      final v2 = ValueNotifier<OptionValues>((mode: 'manual', model: 'Gemini 4', effort: null, fast: false));
      addTearDown(v2.dispose);
      await _mountChip(tester, options: o2, values: v2);
      await tester.pump(const Duration(milliseconds: 50));

      expect(o2.overrides.mode, isNull, reason: 'viaTerminal=$viaTerminal');
      expect(o2.apply(v2.value).mode, 'manual', reason: 'viaTerminal=$viaTerminal');
      expect(find.bySemanticsLabel(RegExp('^审批模式：Auto')), findsNothing, reason: 'viaTerminal=$viaTerminal');
      expect(find.bySemanticsLabel('审批模式：Default'), findsOneWidget, reason: 'viaTerminal=$viaTerminal');

      // 詳情頁亦不顯示 Auto mode。
      final detail = cliSettings(
        {'at': testNow, 'product': 'antigravity', 'cycle_mode': 'manual'},
        null,
        overrides: o2.overrides,
        now: testNow,
        agent: 'agy',
        agyAutoStatus: o2.agyAutoStatus,
        awaitBackendCheck: true,
        modeName: (id) => id == 'auto' ? 'Auto mode' : 'Default mode',
      );
      expect(detail.mode, 'Default mode');
    }

    await verifyReopen(viaTerminal: false);
    await verifyReopen(viaTerminal: true);
  });

  testWidgets('后端 auto-mode 查询持续失败时依退避节流，多次记录或空间变动只打一次接口', (tester) async {
    var fakeTime = DateTime.fromMillisecondsSinceEpoch(testNow);
    await withClock(Clock(() => fakeTime), () async {
      final api = _AgyApi();
      var autoGets = 0;
      api.onGet = (path) {
        if (path == '/agents/agy/auto-mode?sessionId=s_fail') {
          autoGets++;
          return const ApiError('无法读取系统的沙箱安全设置', 400);
        }
        if (path.startsWith('/sessions/s_fail/transcript')) {
          return <String, dynamic>{
            'available': true,
            'agentSessionId': 'conv-fail',
            'start': 0,
            'cursor': 0,
            'size': 0,
            'items': const <Object>[],
            'statusLine': <String, dynamic>{
              'at': testNow,
              'product': 'antigravity',
              'cycle_mode': 'auto',
              'model': {'id': 'demo', 'display_name': 'Gemini 4'},
            },
          };
        }
        if (path.startsWith('/sessions/s_fail/git') || path.startsWith('/sessions/s_fail/shells')) {
          return <String, dynamic>{'available': false};
        }
        if (path == '/agents/agy/models') {
          return <String, dynamic>{'models': const <Object>[]};
        }
        return null;
      };
      final space = _Space(api);
      final session = _agySession('s_fail');
      space.sessions = [session];
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.reset();
        space.dispose();
      });

      await tester.pumpWidget(
        _host(
          SessionScreen(
            session: session,
            space: space,
            now: testNow,
            waiting: 0,
            visible: true,
            onMenu: null,
            onMissing: (_) {},
          ),
        ),
      );
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(autoGets, 1);

      // 連續觸發多次空間變動：30 秒退避期內不得重打接口。
      for (var i = 0; i < 5; i++) {
        space.emitSessions([session]);
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(autoGets, 1);

      // 以 SessionOptions 直接驗證 30 秒→60 秒指數退避與打開選單強制重試（force: true）。
      var optGets = 0;
      final optApi = _AgyApi()
        ..onGet = (path) {
          if (path == '/agents/agy/auto-mode?sessionId=s_backoff') {
            optGets++;
            return const ApiError('无法读取系统的沙箱安全设置', 400);
          }
          return null;
        };
      final optSpace = _Space(optApi);
      final terminal = SessionTerminal(cols: 80, rows: 24);
      final stream = _FakeStream(terminal, session: 's_backoff');
      final options = SessionOptions(
        space: optSpace,
        agent: 'agy',
        stream: stream,
        terminal: terminal,
        prefs: null,
        onRun: (_) async => true,
        onNotice: (_) {},
        onFlash: (_) {},
        onSettle: () {},
      );
      addTearDown(() {
        options.dispose();
        terminal.dispose();
        optSpace.dispose();
      });

      await options.ensureAgyAutoMode();
      expect(optGets, 1);
      // 退避期（30 秒）內多次呼叫不重打接口。
      for (var i = 0; i < 5; i++) {
        await options.ensureAgyAutoMode();
      }
      expect(optGets, 1);
      // 滿 30 秒後重試 1 次，接著退避延長為 60 秒（40 秒內不再重打）。
      fakeTime = fakeTime.add(const Duration(seconds: 30));
      await options.ensureAgyAutoMode();
      expect(optGets, 2);
      fakeTime = fakeTime.add(const Duration(seconds: 40));
      await options.ensureAgyAutoMode();
      expect(optGets, 2);
      // 打開選單（force: true）不受退避限制，立即重試。
      await options.ensureAgyAutoMode(force: true);
      expect(optGets, 3);
    });
  });

  testWidgets('团队页成员状态卡与成员详情对回报 auto 但后端不可用的 Antigravity 成员不显示 Auto mode', (tester) async {
    await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(testNow)), () async {
      final api = _AgyApi();
      var autoGets = 0;
      api.onGet = (path) {
        if (path == '/agents/agy/auto-mode?sessionId=s_team_agy') {
          autoGets++;
          return <String, dynamic>{
            'available': false,
            'reason': 'account',
            'message': '当前账号不支持 Auto 模式',
            'canEnable': false,
            'executable': '/usr/local/bin/agy',
            'mode': 'auto',
            'restartRequired': false,
            'command': null,
          };
        }
        return null;
      };
      final space = _Space(api);
      final member = TeamMember.fromJson({
        'sessionId': 's_team_agy',
        'displayName': '前端成员',
        'role': 'member',
        'agent': 'agy',
        'status': 'running',
        'cliStatus': {'model': 'Gemini 4', 'permissionMode': 'auto'},
      });
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.reset();
        space.dispose();
      });

      await tester.pumpWidget(
        _host(
          TeamMemberQuotaScope(
            api: api,
            space: space,
            child: Column(
              children: [
                TeamMemberStatusInline(member: member, now: () => testNow),
                Expanded(
                  child: TeamMemberDetail(
                    member: member,
                    quota: const [],
                    waking: false,
                    onBack: () {},
                    onOpenSession: (_) {},
                    onWakeMember: (_, {openAfter = false}) {},
                    onRemoveMember: (_) {},
                    onSaveRolePrompt: (_) async => true,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 去重後僅呼叫一次 GET，且成員詳情與狀態卡都不顯示 Auto mode。
      expect(autoGets, 1);
      expect(find.text('Auto mode'), findsNothing);
    });
  });

  testWidgets('成员卡片只读缓存核对 mode==auto、5 分钟时效与模式变更作废：曾查过 manual 后切到 auto 冲突时重查且不显示 Auto', (tester) async {
    var fakeTime = DateTime.fromMillisecondsSinceEpoch(testNow);
    await withClock(Clock(() => fakeTime), () async {
      var available = true;
      var backendMode = 'manual';
      var memberGets = 0;
      final api = _AgyApi()
        ..onGet = (path) {
          if (path == '/agents/agy/auto-mode?sessionId=m1') {
            memberGets++;
            return <String, dynamic>{
              'available': available,
              'reason': available ? 'none' : 'account',
              'message': available ? '可用' : '当前账号不支持 Auto 模式',
              'canEnable': false,
              'executable': '/usr/local/bin/agy',
              'mode': backendMode,
              'restartRequired': false,
              'command': null,
            };
          }
          return null;
        };
      final space = _Space(api);
      addTearDown(space.dispose);

      // 1. 成員會話畫面打開過一次：當時為 manual 且 available=true，寫入成員快取。
      final t = SessionTerminal(cols: 80, rows: 24);
      final o = SessionOptions(
        space: space,
        agent: 'agy',
        stream: _FakeStream(t, session: 'm1'),
        terminal: t,
        prefs: null,
        onRun: (_) async => true,
        onNotice: (_) {},
        onFlash: (_) {},
        onSettle: () {},
      );
      await o.ensureAgyAutoMode(force: true);
      await tester.pump();
      o.dispose();
      t.dispose();

      // manual 時查得的快取不得被團隊卡片當成已確認的 auto 狀態。
      expect(cachedAgyMemberAutoStatus(space, 'm1'), isNull);

      // 2. 之後後端改判為不可用（衝突：mode='auto', available=false），成員狀態列回報 auto。
      available = false;
      backendMode = 'auto';
      final before = memberGets;
      ensureAgyMemberAutoStatus(space: space, api: api, sessionId: 'm1', onUpdated: () {});
      await tester.pump();
      expect(memberGets - before, 1, reason: '快取 mode 非 auto 時必須重查一次');

      final autoMember = TeamMember.fromJson({
        'sessionId': 'm1',
        'displayName': '成员',
        'role': 'member',
        'agent': 'agy',
        'status': 'running',
        'cliStatus': {'model': 'Gemini 4', 'permissionMode': 'auto'},
      });
      final conflictShown = resolveMemberMetrics(
        autoMember,
        agyAutoStatus: cachedAgyMemberAutoStatus(space, 'm1'),
        awaitAgyAutoCheck: true,
      ).mode;
      expect(conflictShown, isNull, reason: '衝突情況團隊卡片不得顯示 Auto mode');

      // 3. 時效內（4 分鐘）不重複查詢；超過 5 分鐘時效後重新查詢並反映最新可用性。
      fakeTime = fakeTime.add(const Duration(minutes: 4));
      final beforeWithinTtl = memberGets;
      ensureAgyMemberAutoStatus(space: space, api: api, sessionId: 'm1', onUpdated: () {});
      await tester.pump();
      expect(memberGets - beforeWithinTtl, 0);

      available = true;
      backendMode = 'auto';
      fakeTime = fakeTime.add(const Duration(minutes: 2));
      expect(cachedAgyMemberAutoStatus(space, 'm1'), isNull, reason: '超過 5 分鐘時效快取失效');
      ensureAgyMemberAutoStatus(space: space, api: api, sessionId: 'm1', onUpdated: () {});
      await tester.pump();
      expect(memberGets - beforeWithinTtl, 1);
      expect(
        resolveMemberMetrics(
          autoMember,
          agyAutoStatus: cachedAgyMemberAutoStatus(space, 'm1'),
          awaitAgyAutoCheck: true,
        ).mode,
        'Auto mode',
      );

      // 4. 成員回報模式由 auto 切回 manual 再切回 auto 時，元件 didUpdateWidget 作廢快取並重查。
      final manualMember = TeamMember.fromJson({
        'sessionId': 'm1',
        'displayName': '成员',
        'role': 'member',
        'agent': 'agy',
        'status': 'running',
        'cliStatus': {'model': 'Gemini 4', 'permissionMode': 'manual'},
      });
      final memberNotifier = ValueNotifier<TeamMember>(autoMember);
      addTearDown(memberNotifier.dispose);
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        _host(
          TeamMemberQuotaScope(
            api: api,
            space: space,
            child: ValueListenableBuilder<TeamMember>(
              valueListenable: memberNotifier,
              builder: (_, m, _) => TeamMemberStatusInline(member: m, now: () => fakeTime.millisecondsSinceEpoch),
            ),
          ),
        ),
      );
      await tester.pump();

      final getsBeforeFlip = memberGets;
      available = false;
      backendMode = 'auto';
      memberNotifier.value = manualMember;
      await tester.pump();
      expect(cachedAgyMemberAutoStatus(space, 'm1'), isNull);
      memberNotifier.value = autoMember;
      await tester.pump();
      expect(memberGets - getsBeforeFlip, 1, reason: '模式變更後重回 auto 應重新向後端核對');
      expect(
        resolveMemberMetrics(
          autoMember,
          agyAutoStatus: cachedAgyMemberAutoStatus(space, 'm1'),
          awaitAgyAutoCheck: true,
        ).mode,
        isNull,
      );
    });
  });

  testWidgets('_restartAndVerify 缺少程序路径提早返回时复原 _busy，按钮不停在停用态', (tester) async {
    final api = _AgyApi();
    api.onGet = (_) => <String, dynamic>{
      'available': false,
      'reason': 'none',
      'message': '规则已就绪',
      'canEnable': false,
      'executable': null,
      'mode': 'manual',
      'restartRequired': true,
      'command': null,
    };
    final space = _Space(api);
    final terminal = SessionTerminal(cols: 80, rows: 24);
    final stream = _FakeStream(terminal, session: 's1');
    final options = SessionOptions(
      space: space,
      agent: 'agy',
      stream: stream,
      terminal: terminal,
      prefs: null,
      onRun: (_) async => true,
      onNotice: (_) {},
      onFlash: (_) {},
      onSettle: () {},
    );
    final values = ValueNotifier<OptionValues>((mode: 'manual', model: 'Gemini 4', effort: null, fast: false));
    addTearDown(() {
      values.dispose();
      options.dispose();
      terminal.dispose();
      space.dispose();
    });

    await _mountChip(tester, options: options, values: values);
    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Auto mode'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('重新连接并开启'));
    await tester.pumpAndSettle();
    expect(find.textContaining('未能获取 Antigravity 程序路径'), findsOneWidget);

    // 取消按鈕仍可點擊（代表 _busy 已復原為 false），面板能正常關閉。
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('重新连接并开启'), findsNothing);
  });

  for (final agent in ['claude', 'codex']) {
    testWidgets('带 agentAutoMode 能力的 $agent 会话不呼叫 agy auto-mode 接口', (tester) async {
      final api = _AgyApi();
      final space = _Space(api);
      final terminal = SessionTerminal(cols: 80, rows: 24);
      final stream = _FakeStream(terminal, session: 's_$agent');
      final options = SessionOptions(
        space: space,
        agent: agent,
        stream: stream,
        terminal: terminal,
        prefs: null,
        onRun: (_) async => true,
        onNotice: (_) {},
        onFlash: (_) {},
        onSettle: () {},
      );
      final values = ValueNotifier<OptionValues>((mode: 'default', model: 'Model', effort: null, fast: false));
      addTearDown(() {
        values.dispose();
        options.dispose();
        terminal.dispose();
        space.dispose();
      });

      await _mountChip(tester, options: options, values: values);
      final chip = find.bySemanticsLabel(RegExp('^审批模式：'));
      expect(chip, findsOneWidget);
      await tester.tap(chip);
      await tester.pumpAndSettle();
      expect(api.getCalls.where((p) => p.contains('/agents/agy/auto-mode')), isEmpty, reason: 'agent=$agent');
      expect(api.postCalls.where((c) => c.path.contains('/agents/agy/auto-mode')), isEmpty, reason: 'agent=$agent');
    });
  }

  test('纯函数对照：agyDisplayMode、agyAutoModeOptionState、cliSettings 与 resolveMemberMetrics', () {
    const blockedStatus = AgyAutoStatus(
      available: false,
      reason: AgyAutoReason.account,
      message: '不支持',
      canEnable: false,
      mode: 'manual',
    );
    const blockedNoFallback = AgyAutoStatus(
      available: false,
      reason: AgyAutoReason.system,
      message: '受限',
      canEnable: true,
      mode: 'auto',
    );
    const activeStatus = AgyAutoStatus(
      available: true,
      reason: AgyAutoReason.none,
      message: '可用',
      canEnable: false,
      mode: 'auto',
    );

    // 1. agyDisplayMode：衝突時不顯示 auto；無 statusLine 時用 autoStatus；auto_mode_available=false 時擋掉 auto。
    expect(
      agyDisplayMode(
        reportedMode: 'auto',
        autoStatus: blockedStatus,
        statusLine: {'product': 'antigravity', 'cycle_mode': 'auto'},
      ),
      'manual',
    );
    expect(
      agyDisplayMode(
        reportedMode: 'auto',
        autoStatus: blockedNoFallback,
        statusLine: {'product': 'antigravity', 'cycle_mode': 'auto'},
      ),
      isNull,
    );
    expect(agyDisplayMode(reportedMode: null, autoStatus: activeStatus, statusLine: null), 'auto');
    expect(
      agyDisplayMode(
        reportedMode: 'auto',
        autoStatus: activeStatus,
        statusLine: {'product': 'antigravity', 'cycle_mode': 'auto', 'auto_mode_available': false},
      ),
      isNull,
    );
    expect(
      agyDisplayMode(
        reportedMode: 'auto',
        autoStatus: null,
        statusLine: {'product': 'antigravity', 'cycle_mode': 'auto'},
        awaitBackendCheck: true,
      ),
      isNull,
    );

    // 一次性交接快取：讀到即刪除。
    final handoffSpace = Object();
    publishAgyAutoHandoff(handoffSpace, 's_next', activeStatus);
    expect(takeAgyAutoHandoff(handoffSpace, 's_next')?.isAutoActive, isTrue);
    expect(takeAgyAutoHandoff(handoffSpace, 's_next'), isNull);

    // 2. agyAutoModeOptionState 各種標記對照。
    expect(agyAutoModeOptionState(null).tag, isNull);
    expect(agyAutoModeOptionState(blockedStatus), (disabled: true, tag: '暂不支持', description: '当前账号尚不支持 Auto 模式'));
    expect(agyAutoModeOptionState(blockedNoFallback).tag, '需开启');
    expect(
      agyAutoModeOptionState(
        const AgyAutoStatus(
          available: false,
          reason: AgyAutoReason.none,
          message: '',
          canEnable: false,
          restartRequired: true,
        ),
      ).tag,
      '需重连',
    );
    expect(
      agyAutoModeOptionState(
        const AgyAutoStatus(available: false, reason: AgyAutoReason.unknown, message: '', canEnable: false),
      ).tag,
      '暂不可用',
    );
    expect(agyAutoModeOptionState(activeStatus).tag, isNull);

    // 3. 團隊成員卡片：啟動參數帶 --mode auto 但尚未收到狀態列回報時不顯示 Auto mode。
    final member = TeamMember.fromJson({
      'sessionId': 's_agy',
      'displayName': '前端',
      'role': 'member',
      'agent': 'agy',
      'args': ['--mode', 'auto'],
      'status': 'running',
    });
    expect(resolveMemberMetrics(member).mode, isNull);

    // 4. 會話詳情 cliSettings：statusLine 回報 cycle_mode=auto 但 agyAutoStatus 判定不可用時不顯示 auto。
    final conflictSettings = cliSettings(
      {'at': testNow, 'product': 'antigravity', 'cycle_mode': 'auto', 'permission_mode': 'auto'},
      null,
      now: testNow,
      agent: 'agy',
      agyAutoStatus: blockedStatus,
      modeName: (id) => id == 'auto'
          ? 'Auto mode'
          : id == 'manual'
          ? 'Default mode'
          : id,
    );
    expect(conflictSettings.mode, 'Default mode');

    final flagBlockedSettings = cliSettings(
      {
        'at': testNow,
        'product': 'antigravity',
        'cycle_mode': 'auto',
        'permission_mode': 'auto',
        'auto_mode_available': false,
      },
      null,
      now: testNow,
      modeName: (id) => id == 'auto' ? 'Auto mode' : id,
    );
    expect(flagBlockedSettings.mode, isNull);
  });
}
