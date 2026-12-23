// 鍵帽列的方向鍵送到會話串流的位元組（確保點擊虛擬鍵盤方向鍵能正確切回歷史命令）：終端會話在
// 手機上按「上方向键」「下方向键」，假的 WebSocket 伺服器收到 `ESC [ A`、`ESC [ B`；CLI 開了應用游標模式（`ESC [ ? 1 h`，
// 全螢幕的程式、部分 shell 的設定）時送 `ESC O A`。shell 收到後叫不叫得出上一條命令由後端用哪個殼層決定，見
// server/tests/shell_history.rs。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;

class _Space extends ServerSpace {
  _Space(String address) : super(Server(id: 'local', name: '本机', address: address, token: 't')) {
    projects = const [Project(id: 'p1', name: 'web-app', path: '/srv/web-app')];
  }

  final fake = FakeApi();

  @override
  Api get api => fake;
}

/// 假的會話串流：登入後就給輸入權；收到的按鍵（0x01、4 位元組編號、內容）記下來並回 input_ack；[output] 送一段終端輸出。
class _Stream {
  late HttpServer server;
  final keys = <String>[];
  final sockets = <WebSocket>[];
  var sequence = 0;

  void output(String text) {
    final data = utf8.encode(text);
    final frame = Uint8List(9 + data.length)..[0] = 0x11;
    ByteData.sublistView(frame, 1, 9).setUint32(4, ++sequence);
    frame.setRange(9, frame.length, data);
    for (final socket in sockets) {
      socket.add(frame);
    }
  }
}

Future<_Stream> _serve(WidgetTester tester) async {
  final stream = _Stream();
  stream.server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
  stream.server.listen((request) async {
    final socket = await WebSocketTransformer.upgrade(request);
    socket.listen((data) {
      if (data is List<int>) {
        if (data.isEmpty || data[0] != 1) return;
        final id = ByteData.sublistView(Uint8List.fromList(data), 1, 5).getUint32(0);
        stream.keys.add(utf8.decode(data.sublist(5)));
        socket.add(jsonEncode({'type': 'input_ack', 'id': id}));
        return;
      }
      final message = jsonDecode(data as String) as Map<String, dynamic>;
      if (message['type'] != 'auth') return;
      stream.sockets.add(socket);
      socket.add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'me', 'latest': 0}));
      socket.add(jsonEncode({'type': 'size', 'cols': 62, 'rows': 40}));
      socket.add(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}));
    });
  });
  return stream;
}

/// 讓真的連線與計時器跑一下，再畫幾格。
Future<void> _settle(WidgetTester tester, {bool Function()? until}) async {
  for (var i = 0; i < 300 && !(until?.call() ?? false); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
    if (until == null && i >= 10) break;
  }
}

void main() {
  // 測試的 binding 讓 HttpClient 一律回 400：這裡要真的連假的伺服器。
  setUpAll(() => HttpOverrides.global = null);

  testWidgets('終端會話的鍵帽列：↑ 送 ESC [ A、↓ 送 ESC [ B；應用游標模式時送 ESC O A', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final stream = await _serve(tester);
    final space = _Space('http://127.0.0.1:${stream.server.port}');
    final session = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': 'web-app · 终端',
      'agent': 'shell',
      'executable': '/bin/bash',
      'createdAt': 1,
      'status': 'running',
    });
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, child) => UiScale(
          touch: true,
          child: ViewPrefs(
            data: const ViewPrefsData(uiSize: 13, chatSize: 14, enterSends: false, keybar: true, mascots: false),
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
        ),
        home: SessionScreen(
          session: session,
          space: space,
          now: 10,
          waiting: 0,
          visible: true,
          prefs: Prefs.memory({'swipeHinted': true}),
          onMenu: () {},
          onNew: () {},
          onMissing: (_) {},
        ),
      ),
    );
    await _settle(tester, until: () => stream.sockets.isNotEmpty);
    await _settle(tester);
    stream.output('\$ ');
    await _settle(tester);
    expect(find.bySemanticsLabel('上方向键'), findsOneWidget);
    Future<void> press(String label) async {
      final before = stream.keys.length;
      await tester.tap(find.bySemanticsLabel(label));
      await _settle(tester, until: () => stream.keys.length > before);
    }

    await press('上方向键');
    await press('上方向键');
    await press('下方向键');
    expect(stream.keys, ['\x1b[A', '\x1b[A', '\x1b[B']);
    // 應用游標模式（DECCKM）：方向鍵改送 SS3。
    stream.output('\x1b[?1h');
    await _settle(tester);
    await press('上方向键');
    expect(stream.keys.last, '\x1bOA');

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => stream.server.close(force: true));
    await tester.pump(const Duration(seconds: 11));
  });
}
