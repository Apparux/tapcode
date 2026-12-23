// 控制權切換會保留輸入框與鍵盤連線，收起鍵盤後輸入卡、狀態列回到正常位置。
// 用真的 WebSocket 走 SessionScreen 的接管流程，避免直接改 canInput 漏掉焦點與下一格重建的先後順序。
// TakeoverHarness 也給 iOS integration_test 使用；螢幕鍵盤的高度由各測試自己控制。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/composer.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/status_row.dart';
import 'package:tap_code/pages/team/team_lead.dart' show TeamLeadSetup;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/keyboard_bar.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'reconnect_test.dart' show FakeApi;

class _Space extends ServerSpace {
  _Space(String address) : super(Server(id: 'local', name: '本机', address: address, token: 'test')) {
    projects = const [Project(id: 'p1', name: 'web-app', path: '/srv/web-app')];
  }

  final fake = FakeApi();

  @override
  Api get api => fake;
}

/// 接管測試共用的後端與完整會話頁：只有收到 takeover 才把控制權交給本頁。
class TakeoverHarness {
  TakeoverHarness._(this._server, this._mine) : _space = _Space('http://127.0.0.1:${_server.port}');

  final HttpServer _server;
  final _Space _space;
  ServerSpace get space => _space;
  FakeApi get api => _space.fake;
  final _prefs = Prefs.memory({'swipeHinted': true});
  final _sockets = <WebSocket>[];
  final _connections = <StreamSubscription<dynamic>>[];
  late final StreamSubscription<HttpRequest> _requests;
  bool _mine;
  var _closed = false;
  var takeovers = 0;

  /// 收到的送出（`submit` 的字）；[ackSubmits] 時回 input_ack，會話畫面當成送成了（不回時要等 10 秒逾時）。
  final submitted = <String>[];
  var ackSubmits = false;
  final views = <({int cols, int rows})>[];
  var echoSize = false;
  var _sequence = 0;

  static Future<TakeoverHarness> start(WidgetTester tester, {bool mine = true}) async {
    final server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
    final harness = TakeoverHarness._(server, mine);
    harness._requests = server.listen((request) async {
      if (harness._closed) return;
      final socket = await WebSocketTransformer.upgrade(request);
      if (harness._closed) {
        unawaited(socket.close());
        return;
      }
      harness._sockets.add(socket);
      harness._connections.add(
        socket.listen((data) {
          if (harness._closed || data is! String || socket.readyState != WebSocket.open) return;
          final message = jsonDecode(data) as Map<String, dynamic>;
          if (message['type'] == 'auth') {
            socket.add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'me', 'latest': 0}));
            socket.add(jsonEncode({'type': 'size', 'cols': 80, 'rows': 24}));
            if (message['page'] != null) {
              harness.control(harness._mine);
            } else {
              socket.add(jsonEncode({'type': 'control', 'mine': false, 'occupied': true}));
            }
          } else if (harness.echoSize && message['type'] == 'view' && message['active'] == true) {
            final size = (cols: message['cols'] as int, rows: message['rows'] as int);
            harness.views.add(size);
            socket.add(jsonEncode({'type': 'size', 'cols': size.cols, 'rows': size.rows}));
          } else if (message['type'] == 'takeover') {
            harness.takeovers++;
            harness.control(true);
          } else if (message['type'] == 'submit') {
            harness.submitted.add(message['text'] as String);
            if (harness.ackSubmits) socket.add(jsonEncode({'type': 'input_ack', 'id': message['id']}));
          }
        }),
      );
    });
    return harness;
  }

  Finder get field => find.descendant(of: find.byType(Composer), matching: find.byType(EditableText)).first;
  Finder get status => find.byType(StatusRow);

  Composer composer(WidgetTester tester) => tester.widget<Composer>(find.byType(Composer));

  /// 串流接上了（收到 auth 之後馬上送出控制權的狀態）。
  bool get connected => _sockets.isNotEmpty;

  void output(String data) {
    final dataBytes = utf8.encode(data);
    final frame = Uint8List(9 + dataBytes.length)..[0] = 0x11;
    ByteData.sublistView(frame, 1, 9).setUint32(4, ++_sequence);
    frame.setRange(9, frame.length, dataBytes);
    for (final socket in _sockets) {
      socket.add(frame);
    }
  }

  Widget app({
    int size = 13,
    bool keyboardBar = true,
    Brightness brightness = Brightness.light,
    String agent = 'claude',
    bool touch = true,
    ValueChanged<String>? onManagePage,
    TeamLeadSetup? teamLead,
    Session? session,
  }) => MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(brightness: brightness),
    builder: (context, child) => UiScale(
      touch: touch,
      size: size,
      child: ViewPrefs(
        data: ViewPrefsData(uiSize: size, chatSize: 14, enterSends: false, keybar: true, mascots: false),
        child: TapThemeScope(
          brightness: brightness,
          child: KeyboardBar(enabled: keyboardBar, child: child!),
        ),
      ),
    ),
    home: SessionScreen(
      session:
          session ??
          Session.fromJson({
            'id': 's1',
            'projectId': 'p1',
            'title': '接管后继续输入',
            'agent': agent,
            'createdAt': 1,
            'status': 'running',
            'cli': {'state': 'idle', 'since': 1},
          }),
      space: _space,
      now: 10,
      waiting: 0,
      visible: true,
      prefs: _prefs,
      onMenu: () {},
      onMissing: (_) {},
      onManagePage: onManagePage,
      teamLead: teamLead,
    ),
  );

  void control(bool mine) {
    if (_closed) return;
    _mine = mine;
    for (final socket in _sockets) {
      if (socket.readyState == WebSocket.open) {
        socket.add(jsonEncode({'type': 'control', 'mine': mine, 'occupied': true}));
      }
    }
  }

  Future<void> waitForControl(WidgetTester tester, bool mine) async {
    for (var i = 0; i < 300; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
      if (_sockets.isNotEmpty && find.byType(Composer).evaluate().isNotEmpty && composer(tester).canInput == mine) {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        return;
      }
    }
    fail('會話串流尚未切至 ${mine ? '本機控制' : '另一台控制'}');
  }

  Future<void> close(WidgetTester tester) async {
    if (_closed) return;
    _closed = true;
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      for (final connection in _connections) {
        await connection.cancel();
      }
      for (final socket in _sockets) {
        unawaited(socket.close());
      }
      await _requests.cancel();
      await _server.close(force: true);
    });
    // 串流的連線逾時、重連與交接動畫都在頁面卸載之後結束。
    await tester.pump(const Duration(seconds: 11));
    _space.dispose();
    _prefs.dispose();
  }
}

void _phone(WidgetTester tester) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 844);
  tester.view.viewPadding = const FakeViewPadding(top: 59, bottom: 34);
  tester.view.padding = const FakeViewPadding(top: 59, bottom: 34);
  addTearDown(tester.view.reset);
}

Future<void> _keyboard(WidgetTester tester, double height) async {
  tester.view.viewInsets = FakeViewPadding(bottom: height);
  tester.view.padding = FakeViewPadding(top: 59, bottom: height > 0 ? 0 : 34);
  await tester.pump(const Duration(milliseconds: 16));
}

Future<void> _claim(WidgetTester tester, TakeoverHarness harness) async {
  final previous = harness.takeovers;
  await tester.tap(find.bySemanticsLabel('切换到这台'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.tap(find.bySemanticsLabel('确认切换'));
  await harness.waitForControl(tester, true);
  expect(harness.takeovers, previous + 1, reason: '必須由介面的雙確認操作送出 takeover');
  expect(find.bySemanticsLabel('切换到这台'), findsNothing);
}

({Rect composer, Rect field, Rect status}) _rects(WidgetTester tester, TakeoverHarness harness) => (
  composer: tester.getRect(find.byType(Composer)),
  field: tester.getRect(harness.field),
  status: tester.getRect(harness.status),
);

void _sameRects(
  ({Rect composer, Rect field, Rect status}) actual,
  ({Rect composer, Rect field, Rect status}) expected, {
  required String reason,
}) {
  expect(actual.composer, rectMoreOrLessEquals(expected.composer, epsilon: 0.05), reason: '$reason：輸入卡');
  expect(actual.field, rectMoreOrLessEquals(expected.field, epsilon: 0.05), reason: '$reason：文字輸入區');
  expect(actual.status, rectMoreOrLessEquals(expected.status, epsilon: 0.05), reason: '$reason：底部狀態列');
}

Future<void> _closeKeyboard(WidgetTester tester) async {
  await _keyboard(tester, 300);
  await tester.tap(find.bySemanticsLabel('收起键盘'));
  await tester.pump();
  for (final height in [120.0, 60.0, 36.0, 20.0, 10.0, 1.0, 0.0]) {
    await _keyboard(tester, height);
  }
  await tester.pump(const Duration(milliseconds: 1000));
}

void main() {
  setUpAll(() => HttpOverrides.global = null);

  for (final size in [12, 13]) {
    for (final text in ['', '保留的草稿']) {
      final name = '字號 $size、${text.isEmpty ? '空草稿' : '已有草稿'}';

      testWidgets('$name：雙確認接管保留輸入框狀態、焦點與鍵盤連線，再次接管亦相同', (tester) async {
        _phone(tester);
        final harness = await TakeoverHarness.start(tester);
        try {
          await tester.pumpWidget(harness.app(size: size));
          await harness.waitForControl(tester, true);
          harness.composer(tester).controller.value = TextEditingValue(
            text: text,
            selection: TextSelection.collapsed(offset: text.length),
          );
          await tester.pump();
          final composerState = tester.state(find.byType(Composer));
          final fieldState = tester.state(harness.field);

          for (var round = 1; round <= 2; round++) {
            harness.control(false);
            await harness.waitForControl(tester, false);
            expect(harness.composer(tester).focusNode.hasFocus, isFalse);
            await _claim(tester, harness);
            expect(tester.state(find.byType(Composer)), same(composerState), reason: '第 $round 次接管不能重建輸入卡');
            expect(tester.state(harness.field), same(fieldState), reason: '第 $round 次接管不能中斷原生輸入連線');
            expect(harness.composer(tester).focusNode.hasPrimaryFocus, isTrue, reason: '接管後可直接輸入');
            expect(tester.testTextInput.isVisible, isTrue, reason: '接管的輸入框必須仍連著螢幕鍵盤');
            expect(harness.composer(tester).controller.text, text);
            await _closeKeyboard(tester);
            expect(harness.composer(tester).focusNode.hasFocus, isFalse);
          }
        } finally {
          await harness.close(tester);
        }
      });

      testWidgets('$name：接管與反向切換後收起鍵盤，輸入卡與狀態列回到正常控制設備的位置', (tester) async {
        _phone(tester);
        final harness = await TakeoverHarness.start(tester);
        try {
          await tester.pumpWidget(harness.app(size: size));
          await harness.waitForControl(tester, true);
          harness.composer(tester).controller.text = text;
          await tester.pump();
          final baseline = _rects(tester, harness);

          for (var round = 1; round <= 2; round++) {
            harness.control(false);
            await harness.waitForControl(tester, false);
            _sameRects(_rects(tester, harness), baseline, reason: '另一台控制時仍保留 Home 安全區');
            await _claim(tester, harness);
            // 焦點已交給輸入框時，沿用既有的「鍵盤升起前先移好」行為；若切換把輸入框拆掉而失焦，
            // 鍵盤仍關閉就必須回到原安全區，不能留下縮減過的 6 像素留白。
            if (!harness.composer(tester).focusNode.hasFocus) {
              _sameRects(_rects(tester, harness), baseline, reason: '第 $round 次接管後鍵盤未開啟且輸入框失焦');
            }
            // 鍵盤尚未升起就離開輸入框，不會再收到 viewInsets 變更；空草稿也必須由焦點變化重排安全區。
            harness.composer(tester).focusNode.unfocus();
            await tester.pump();
            await tester.pump();
            _sameRects(_rects(tester, harness), baseline, reason: '第 $round 次接管後鍵盤尚未升起就取消聚焦');
            harness.composer(tester).focusNode.requestFocus();
            await tester.pump();
            await _closeKeyboard(tester);
            expect(harness.composer(tester).focusNode.hasFocus, isFalse);
            _sameRects(_rects(tester, harness), baseline, reason: '第 $round 次接管後收起鍵盤');
          }
        } finally {
          await harness.close(tester);
        }
      });
    }
  }
}
