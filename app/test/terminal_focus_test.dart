// 電腦上拿到輸入權就直接鍵入（pages/session/session_screen.dart）：只給眼前的會話。保持掛載、藏起來的終端會話重畫時
// 不能把焦點拿走，不然 ⌘1 這類快捷鍵與打的字都進到看不到的終端（避免切離終端會話後焦點又被拿回）。
// 會話串流連一個假的 WebSocket 伺服器（照 test/stream_test.dart），登入後就給輸入權。
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/ui/ui_scale.dart';

import 'login_test.dart' show wrap;
import 'reconnect_test.dart' show FakeApi;

class _Space extends ServerSpace {
  _Space(String address, this.fake) : super(Server(id: 'local', name: '本机', address: address, token: 't'));

  final FakeApi fake;

  @override
  Api get api => fake;
}

final _shell = Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': 'web-app · 终端',
  'agent': 'shell',
  'createdAt': 1,
  'status': 'running',
});

void main() {
  // 測試的 binding 讓 HttpClient 一律回 400：這裡要真的連假的伺服器。
  setUpAll(() => HttpOverrides.global = null);

  testWidgets('藏起來的終端會話拿到輸入權也不拿焦點；換到眼前才直接鍵入', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
    var granted = 0;
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.listen((data) {
        if (data is! String) return;
        final message = jsonDecode(data) as Map<String, dynamic>;
        if (message['type'] == 'auth') {
          socket.add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'me', 'latest': 0}));
          socket.add(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}));
          granted++;
        }
      });
    });
    final space = _Space('http://127.0.0.1:${server.port}', FakeApi());
    Widget screen(bool visible) => wrap(
      UiScale(
        touch: false,
        child: SessionScreen(
          session: _shell,
          space: space,
          now: 10,
          waiting: 0,
          visible: visible,
          onMenu: () {},
          onMissing: (_) {},
        ),
      ),
      Brightness.light,
    );
    String? focused() => FocusManager.instance.primaryFocus?.debugLabel;

    await tester.pumpWidget(screen(false));
    // 等串流連上、拿到輸入權，再多畫幾格（直接鍵入的焦點在畫完那一格之後才要）。
    for (var i = 0; i < 200 && granted == 0; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(granted, 1);
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(focused(), isNot('terminal'), reason: '藏起來的終端不拿焦點');

    await tester.pumpWidget(screen(true));
    await tester.pump();
    await tester.pump();
    expect(focused(), 'terminal', reason: '換到眼前：直接鍵入，焦點在終端');

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => server.close(force: true));
    // 會話串流的計時（連線逾時、重連）走完。
    await tester.pump(const Duration(seconds: 11));
  });
}
