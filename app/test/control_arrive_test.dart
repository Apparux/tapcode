// 打開會話、這一頁自動申請輸入權（初次開啟、原持有者重新接上）時，等後端回覆的期間不算「在別台」：輸入區不變灰、不浮出
// 「切换到这台」、輸入框不失焦，拿到之後也不亮「剛切過來」的紫光；只有別台握著時按「切换到这台」確認之後才亮
// （logic/control_reclaim.dart 的 acquiringAfter、controlAway、arrivedFromOther；網頁端 SessionView.tsx 的 away、arrived）。
// 假的後端照 server/src/stream.rs 的順序：接上先送 attached、size、接上那一刻的 control（不是你的）、status，處理完 acquire
// 才送新的 control；acquire 只拿空著的，takeover 一定拿到，連線斷了就放掉它握著的輸入權。`gate` 讓 acquire 先不處理，
// 看得到等回覆的那一段（網路慢時這一段更長）。`vanish` 是網路斷掉：這一頭的連線已中斷，後端還以為它連著、仍握著輸入權；
// `replacesPages` 照 sessions.rs 的 `Runtime::attend`，同一頁（登入時帶的 page）重新連上時把輸入權交給新的連線。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/control_reclaim.dart' show acquireWait, reclaimWait;
import 'package:tap_code/pages/session/composer.dart';
import 'package:tap_code/pages/session/handoff.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;

/// 另一台裝置（握著輸入權時 [_Backend.owner] 是它）。
const _other = 'other';

class _Backend {
  late HttpServer _http;
  final _sockets = <String, WebSocket>{};

  /// 收到的訊息（`<連線>:<type>`）。
  final commands = <String>[];
  String? owner;
  var _sequence = 0;

  /// 不是 null 時，acquire 等它完成才處理。
  Completer<void>? gate;

  /// 照後端認得同一頁：登入時帶的 page 跟還握著輸入權的那一條一樣時，輸入權交給新的連線（舊版的後端不認得）。
  var replacesPages = false;

  /// 每一條連線登入時帶的 page（照連線的順序）。
  final pages = <String?>[];
  final _pageOf = <String, String?>{};

  /// 網路斷掉的連線：這一頭已經中斷，後端還以為它連著（不放掉它握著的輸入權）。
  final _vanished = <String>{};

  Future<void> start(WidgetTester tester) async {
    _http = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
    _http.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      final id = 'p${_sequence++}';
      socket.listen(
        (data) {
          if (data is! String) return;
          final message = jsonDecode(data) as Map<String, dynamic>;
          final type = message['type'] as String?;
          commands.add('$id:$type');
          switch (type) {
            case 'auth':
              _sockets[id] = socket;
              final page = message['page'] as String?;
              pages.add(page);
              _pageOf[id] = page;
              if (replacesPages && page != null && owner != null && owner != id && _pageOf[owner] == page) {
                owner = id;
              }
              socket
                ..add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': id, 'latest': 0}))
                ..add(jsonEncode({'type': 'size', 'cols': 80, 'rows': 24}));
              _control(id, socket);
              socket.add(jsonEncode({'type': 'status', 'status': 'running'}));
            case 'acquire':
              final wait = gate;
              if (wait == null) {
                _acquire(id);
              } else {
                unawaited(wait.future.then((_) => _acquire(id)));
              }
            case 'takeover':
              owner = id;
              broadcast();
          }
        },
        onDone: () {
          _sockets.remove(id);
          if (_vanished.contains(id)) return;
          if (owner == id) {
            owner = null;
            broadcast();
          }
        },
      );
    });
  }

  String get address => 'http://127.0.0.1:${_http.port}';

  int get connections => _sequence;

  /// 第 [index] 條連線送了幾次 acquire。
  int acquires(int index) => commands.where((command) => command == 'p$index:acquire').length;

  void _acquire(String id) {
    owner ??= id;
    broadcast();
  }

  void _control(String id, WebSocket socket) {
    if (socket.readyState != WebSocket.open) return;
    socket.add(jsonEncode({'type': 'control', 'mine': owner == id, 'occupied': owner != null}));
  }

  void broadcast() {
    for (final entry in _sockets.entries) {
      _control(entry.key, entry.value);
    }
  }

  /// 伺服器這一邊把第 [index] 條連線關掉（網路斷了一下）。
  Future<void> drop(WidgetTester tester, int index) async {
    await tester.runAsync(() async => _sockets['p$index']?.close());
  }

  /// 第 [index] 條連線的網路斷掉：App 那一頭已中斷，後端還以為它連著、仍握著輸入權（要等 TCP 逾時）。
  Future<void> vanish(WidgetTester tester, int index) async {
    _vanished.add('p$index');
    await tester.runAsync(() async => _sockets['p$index']?.close());
  }

  Future<void> close(WidgetTester tester) async {
    final open = _sockets.values.toList();
    _sockets.clear();
    await tester.runAsync(() async {
      for (final socket in open) {
        await socket.close();
      }
      await _http.close(force: true);
    });
  }
}

class _Space extends ServerSpace {
  _Space(String address) : super(Server(id: 'local', name: '本机', address: address, token: 't')) {
    projects = const [Project(id: 'p1', name: 'web-app', path: '/srv/web-app')];
  }

  final fake = FakeApi();

  @override
  Api get api => fake;
}

Widget _screen(ServerSpace space) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, child) => UiScale(
    touch: true,
    child: ViewPrefs(
      data: const ViewPrefsData(uiSize: 13, chatSize: 14, enterSends: false, keybar: true, mascots: false),
      child: TapThemeScope(
        brightness: Brightness.light,
        child: DefaultTextStyle.merge(
          style: const TextStyle(fontFamily: testSans),
          child: child!,
        ),
      ),
    ),
  ),
  home: SessionScreen(
    session: Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '修好登录页的报错',
      'agent': 'claude',
      'executable': 'claude',
      'createdAt': 1,
      'status': 'running',
      'cli': {'state': 'idle', 'since': 1},
    }),
    space: space,
    now: 10,
    waiting: 0,
    visible: true,
    prefs: Prefs.memory({'swipeHinted': true}),
    onMenu: () {},
    onNew: () {},
    onMissing: (_) {},
  ),
);

/// 這一格輸入區的樣子：變灰（`_AwayScope` 的透明度）、浮出切換的入口、亮紫光、能不能輸入、輸入框有沒有焦點。
typedef _Look = ({bool grey, bool handoff, bool arrived, bool canInput, bool focused});

_Look _look(WidgetTester tester) {
  final composer = tester.widget<Composer>(find.byType(Composer));
  final fade = tester.widget<AnimatedOpacity>(
    find.ancestor(of: find.byType(Composer), matching: find.byType(AnimatedOpacity)).first,
  );
  return (
    grey: fade.opacity < 1,
    handoff: find.byType(HandoffLayer).evaluate().isNotEmpty,
    arrived: composer.arrived,
    canInput: composer.canInput,
    focused: composer.focusNode.hasFocus,
  );
}

/// 讓出時間給真的 socket，再畫一格；每一格都記下輸入區的樣子。
Future<void> _step(WidgetTester tester, List<_Look> looks) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
  await tester.pump(Duration.zero);
  if (find.byType(Composer).evaluate().isNotEmpty) looks.add(_look(tester));
}

/// 一格一格等到條件成立（最多 3 秒的真實時間），每一格都記下來。
Future<void> _until(WidgetTester tester, List<_Look> looks, bool Function() test, String reason) async {
  for (var i = 0; i < 300 && !test(); i++) {
    await _step(tester, looks);
  }
  expect(test(), isTrue, reason: reason);
}

/// 收掉：拆掉畫面、關掉假的後端，讓串流的計時（連線逾時、重連）走完。
Future<void> _finish(WidgetTester tester, _Backend backend) async {
  await tester.pumpWidget(const SizedBox());
  await backend.close(tester);
  await tester.pump(const Duration(seconds: 11));
}

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(402, 874);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

bool _mine(WidgetTester tester) =>
    find.byType(Composer).evaluate().isNotEmpty && tester.widget<Composer>(find.byType(Composer)).canInput;

void main() {
  // 測試的 binding 讓 HttpClient 一律回 400：這裡要真的連假的伺服器。
  setUpAll(() => HttpOverrides.global = null);

  testWidgets('打開會話、輸入權空著：等申請的回覆期間不變灰、不浮出切換入口、輸入框不失焦，拿到之後不亮', (tester) async {
    _phone(tester);
    final backend = _Backend()..gate = Completer<void>();
    await backend.start(tester);
    await tester.pumpWidget(_screen(_Space(backend.address)));
    final looks = <_Look>[];
    // 後端收到申請、還沒處理：接上那一刻的狀態（空著、不是你的）已經到了。
    await _until(tester, looks, () => backend.acquires(0) > 0, '沒有送出申請');
    for (var i = 0; i < 20; i++) {
      await _step(tester, looks);
    }
    expect(_look(tester).canInput, isFalse, reason: '還在等申請的回覆');
    // 等回覆的期間點進輸入框：焦點留著（以前這時變灰、點不到，焦點一進來就被收掉）。
    await tester.tap(find.descendant(of: find.byType(Composer), matching: find.byType(EditableText)).first);
    await tester.pump();
    expect(_look(tester).focused, isTrue);
    for (var i = 0; i < 10; i++) {
      await _step(tester, looks);
    }
    backend.gate!.complete();
    await _until(tester, looks, () => _mine(tester), '沒有拿到輸入權');
    for (var i = 0; i < 10; i++) {
      await _step(tester, looks);
    }
    await tester.pump(const Duration(milliseconds: 300));
    looks.add(_look(tester));
    expect(looks.where((look) => look.grey), isEmpty, reason: '打開會話時輸入區變灰過');
    expect(looks.where((look) => look.handoff), isEmpty, reason: '打開會話時浮出過切換入口');
    expect(looks.where((look) => look.arrived), isEmpty, reason: '自己申請到的輸入權亮了紫光');
    expect(_look(tester).focused, isTrue, reason: '拿到輸入權時輸入框失焦');
    expect(find.text('当前设备尚未取得输入权'), findsNothing);
    await _finish(tester, backend);
  });

  testWidgets('別台握著時打開：變灰、浮出「输入权属于其他设备」；按「切换到这台」確認之後才亮，900 毫秒後收起', (tester) async {
    _phone(tester);
    final backend = _Backend()..owner = _other;
    await backend.start(tester);
    await tester.pumpWidget(_screen(_Space(backend.address)));
    final looks = <_Look>[];
    await _until(tester, looks, () => find.text('输入权属于其他设备').evaluate().isNotEmpty, '沒有浮出切換入口');
    // 這一頁照樣申請過（初次開啟），後端不給（別台握著）：不再等，照別台在用顯示。
    await _until(tester, looks, () => backend.acquires(0) > 0, '沒有送出申請');
    for (var i = 0; i < 5; i++) {
      await _step(tester, looks);
    }
    await tester.pump(const Duration(milliseconds: 300));
    expect(_look(tester).grey, isTrue);
    expect(find.text('输入权属于其他设备'), findsOneWidget);
    expect(looks.where((look) => look.arrived), isEmpty);
    await tester.tap(find.bySemanticsLabel('切换到这台'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.bySemanticsLabel('确认切换'));
    await tester.pump();
    looks.clear();
    await _until(tester, looks, () => _look(tester).arrived, '切過來之後沒有亮');
    expect(_look(tester).canInput, isTrue);
    expect(looks.where((look) => look.arrived && !look.canInput), isEmpty, reason: '輸入權還沒到就亮了');
    expect(find.byType(HandoffLayer), findsNothing);
    await tester.pump(const Duration(milliseconds: 950));
    expect(_look(tester).arrived, isFalse, reason: '900 毫秒後收起');
    await _finish(tester, backend);
  });

  testWidgets('申請還沒處理時別台剛好拿走：回到變灰與「输入权属于其他设备」，不亮', (tester) async {
    _phone(tester);
    final backend = _Backend()..gate = Completer<void>();
    await backend.start(tester);
    await tester.pumpWidget(_screen(_Space(backend.address)));
    final looks = <_Look>[];
    await _until(tester, looks, () => backend.acquires(0) > 0, '沒有送出申請');
    for (var i = 0; i < 5; i++) {
      await _step(tester, looks);
    }
    expect(looks.where((look) => look.grey || look.handoff), isEmpty);
    backend
      ..owner = _other
      ..broadcast();
    await _until(tester, looks, () => find.text('输入权属于其他设备').evaluate().isNotEmpty, '被別台拿走後沒有回到變灰');
    // 這時才處理這一頁的申請：別台握著，後端不給。
    backend.gate!.complete();
    for (var i = 0; i < 10; i++) {
      await _step(tester, looks);
    }
    await tester.pump(const Duration(milliseconds: 300));
    expect(_look(tester).grey, isTrue);
    expect(_look(tester).canInput, isFalse);
    expect(looks.where((look) => look.arrived), isEmpty);
    await _finish(tester, backend);
  });

  testWidgets('申請一直沒有回覆：等 3 秒後變灰，顯示「当前设备尚未取得输入权」與切換入口', (tester) async {
    _phone(tester);
    final backend = _Backend()..gate = Completer<void>();
    await backend.start(tester);
    await tester.pumpWidget(_screen(_Space(backend.address)));
    final looks = <_Look>[];
    await _until(tester, looks, () => backend.acquires(0) > 0, '沒有送出申請');
    for (var i = 0; i < 5; i++) {
      await _step(tester, looks);
    }
    await tester.pump(acquireWait - const Duration(milliseconds: 100));
    expect(find.byType(HandoffLayer), findsNothing, reason: '還沒等滿就變灰');
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 300));
    expect(_look(tester).grey, isTrue);
    expect(find.text('当前设备尚未取得输入权'), findsOneWidget);
    expect(looks.where((look) => look.arrived), isEmpty);
    await _finish(tester, backend);
  });

  testWidgets('觀看頁面：別台放掉輸入權後不申請，顯示「当前设备尚未取得输入权」', (tester) async {
    _phone(tester);
    final backend = _Backend()..owner = _other;
    await backend.start(tester);
    await tester.pumpWidget(_screen(_Space(backend.address)));
    final looks = <_Look>[];
    await _until(tester, looks, () => find.text('输入权属于其他设备').evaluate().isNotEmpty, '沒有浮出切換入口');
    // 打開時的那一次申請已被後端處理（別台握著，不給），之後這一頁只是在看。
    await _until(tester, looks, () => backend.acquires(0) > 0, '沒有送出申請');
    for (var i = 0; i < 5; i++) {
      await _step(tester, looks);
    }
    final asked = backend.acquires(0);
    backend
      ..owner = null
      ..broadcast();
    await _until(tester, looks, () => find.text('当前设备尚未取得输入权').evaluate().isNotEmpty, '輸入權空出後沒有顯示');
    for (var i = 0; i < 10; i++) {
      await _step(tester, looks);
    }
    expect(backend.acquires(0), asked, reason: '觀看頁面不參與空位的競爭');
    expect(backend.owner, isNull);
    expect(_look(tester).grey, isTrue);
    await _finish(tester, backend);
  });

  testWidgets('握著輸入權的這一頁斷線一下、重新接上：不變灰、不浮出切換入口、不亮，輸入框不失焦', (tester) async {
    _phone(tester);
    final backend = _Backend();
    await backend.start(tester);
    await tester.pumpWidget(_screen(_Space(backend.address)));
    final looks = <_Look>[];
    await _until(tester, looks, () => _mine(tester), '沒有拿到輸入權');
    await tester.tap(find.descendant(of: find.byType(Composer), matching: find.byType(EditableText)).first);
    await tester.pump();
    expect(_look(tester).focused, isTrue);
    looks.clear();
    await backend.drop(tester, 0);
    await _until(tester, looks, () => !_mine(tester), '斷線後還寫著能輸入');
    // 照 backoff 一秒後重連（假的時間）。
    await tester.pump(const Duration(seconds: 1));
    await _until(tester, looks, () => backend.connections == 2 && _mine(tester), '重新接上後沒有拿回輸入權');
    for (var i = 0; i < 10; i++) {
      await _step(tester, looks);
    }
    expect(backend.owner, 'p1');
    expect(looks.where((look) => look.grey), isEmpty, reason: '重新接上時輸入區變灰過');
    expect(looks.where((look) => look.handoff), isEmpty, reason: '重新接上時浮出過切換入口');
    expect(looks.where((look) => look.arrived), isEmpty, reason: '申請回來的輸入權亮了紫光');
    expect(_look(tester).focused, isTrue, reason: '重新接上時輸入框失焦');
    await _finish(tester, backend);
  });

  testWidgets('握著輸入權的這一頁網路斷掉（後端還以為舊的連著）、重新接上：帶著同一頁的識別碼，一接上就拿回輸入權', (tester) async {
    _phone(tester);
    final backend = _Backend()..replacesPages = true;
    await backend.start(tester);
    await tester.pumpWidget(_screen(_Space(backend.address)));
    final looks = <_Look>[];
    await _until(tester, looks, () => _mine(tester), '沒有拿到輸入權');
    await tester.tap(find.descendant(of: find.byType(Composer), matching: find.byType(EditableText)).first);
    await tester.pump();
    looks.clear();
    await backend.vanish(tester, 0);
    await _until(tester, looks, () => !_mine(tester), '斷線後還寫著能輸入');
    expect(backend.owner, 'p0', reason: '後端還以為舊的連著');
    await tester.pump(const Duration(seconds: 1));
    await _until(tester, looks, () => backend.connections == 2 && _mine(tester), '重新接上後沒有拿回輸入權');
    // 等過接回的 3 秒也一樣：不會浮出「输入权属于其他设备」。
    await tester.pump(acquireWait + const Duration(milliseconds: 300));
    looks.add(_look(tester));
    expect(backend.pages, hasLength(2));
    expect(backend.pages.first, matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(backend.pages.last, backend.pages.first, reason: '重新連線時沿用同一頁的識別碼');
    expect(backend.owner, 'p1');
    expect(looks.where((look) => look.grey), isEmpty, reason: '重新接上時輸入區變灰過');
    expect(looks.where((look) => look.handoff), isEmpty, reason: '重新接上時浮出過切換入口');
    expect(looks.where((look) => look.arrived), isEmpty, reason: '交回來的輸入權亮起紫光');
    expect(_look(tester).focused, isTrue, reason: '重新接上時輸入框失焦');
    await _finish(tester, backend);
  });

  testWidgets('後端不認得同一頁（舊版）：網路斷掉後重新接上，3 秒後照別台在用顯示「输入权属于其他设备」', (tester) async {
    _phone(tester);
    final backend = _Backend();
    await backend.start(tester);
    await tester.pumpWidget(_screen(_Space(backend.address)));
    final looks = <_Look>[];
    await _until(tester, looks, () => _mine(tester), '沒有拿到輸入權');
    await backend.vanish(tester, 0);
    await _until(tester, looks, () => !_mine(tester), '斷線後還寫著能輸入');
    await tester.pump(const Duration(seconds: 1));
    await _until(tester, looks, () => backend.connections == 2 && backend.acquires(1) > 0, '重新接上後沒有申請');
    await tester.pump(reclaimWait + const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    expect(backend.owner, 'p0');
    expect(find.text('输入权属于其他设备'), findsOneWidget);
    expect(_look(tester).grey, isTrue);
    await _finish(tester, backend);
  });
}
