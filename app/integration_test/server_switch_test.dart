// 在私有原生 App 驗證真實 HTTP／WebSocket 與側欄操作；兩台暫時後端只存活於本測試。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/main.dart';
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/platform/socket.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/ui/icon.dart' show preloadMascots;

class _Backend {
  _Backend(this.id);
  final String id;
  late HttpServer server;
  final sockets = <WebSocket>{};
  final paths = <String>[];
  void Function()? onAuth;
  bool session = false;
  List<Map<String, Object?>> get sessions => session
      ? [
          {
            'id': '$id-session',
            'projectId': '$id-project',
            'title': '$id 的会话',
            'agent': 'claude',
            'createdAt': 1,
            'status': 'running',
            'cli': {'state': 'idle', 'since': 1},
          },
        ]
      : [];
  String get address => 'http://127.0.0.1:${server.port}';
  Server get saved => Server(id: id, name: '测试$id', address: address, token: 'test-$id');

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final path = request.uri.path.replaceFirst('/api/v1', '');
      paths.add(path);
      if (WebSocketTransformer.isUpgradeRequest(request)) {
        final socket = await WebSocketTransformer.upgrade(request);
        sockets.add(socket);
        socket.listen((data) {
          if ((jsonDecode(data as String) as Map)['type'] == 'auth') {
            onAuth?.call();
            if (path.endsWith('/stream')) {
              socket.add(
                jsonEncode({'type': 'attached', 'latest': 0, 'attachmentId': 'test-$id', 'session': sessions.first}),
              );
              socket.add(jsonEncode({'type': 'size', 'cols': 80, 'rows': 24}));
              socket.add(jsonEncode({'type': 'control', 'mine': true, 'occupied': false}));
              socket.add(jsonEncode({'type': 'status', 'status': 'running'}));
              return;
            }
            socket.add(jsonEncode({'type': 'sessions', 'sessions': sessions}));
            socket.add(jsonEncode({'type': 'projects', 'projects': []}));
          }
        }, onDone: () => sockets.remove(socket));
        return;
      }
      final Object body = switch (path) {
        '/info' => {
          'backendId': id,
          'host': '测试$id',
          'version': '0.1.0',
          'protocolVersion': 1,
          'system': {'os': 'linux', 'arch': 'x86_64'},
          'agents': [
            {'id': 'claude', 'name': 'Claude Code', 'available': true},
          ],
          'capabilities': <String, Object>{},
        },
        '/sessions' => sessions,
        '/projects' =>
          session
              ? [
                  {'id': '$id-project', 'name': '测试项目', 'path': '/tmp'},
                ]
              : [],
        '/servers' || '/history' => [],
        '/plugins' => {'plugins': []},
        '/themes' => {'themes': []},
        _ => <String, Object>{},
      };
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(body));
      await request.response.close();
    });
  }

  Future<void> close() async {
    for (final socket in [...sockets]) {
      await socket.close();
    }
    await server.close(force: true);
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final shotKey = GlobalKey();

  Future<void> until(WidgetTester tester, bool Function() ready) async {
    for (var i = 0; i < 200 && !ready(); i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(ready(), isTrue);
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder.first);
    await tester.tap(finder.first);
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> sidebar(WidgetTester tester) async {
    if (find.byType(Sidebar).hitTestable().evaluate().isNotEmpty) return;
    await tap(tester, find.bySemanticsLabel(RegExp(r'^查看会话')));
  }

  Future<void> switchTo(WidgetTester tester, String target, {bool confirm = true}) async {
    await sidebar(tester);
    await tap(tester, find.bySemanticsLabel(RegExp(r'^切换服务器：')));
    await tap(tester, find.text(target));
    await tap(tester, find.text(confirm ? '确认切换' : '取消'));
    if (!confirm) {
      expect(find.text('当前工作区', findRichText: true), findsOneWidget);
      await tester.state<NavigatorState>(find.byType(Navigator).first).maybePop();
      await tester.pump(const Duration(milliseconds: 500));
    }
  }

  Future<void> shot(WidgetTester tester, String name) async {
    await tester.pump(const Duration(milliseconds: 100));
    final boundary = shotKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: tester.view.devicePixelRatio);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    final directory = Directory('${Directory.systemTemp.path}/tap-switch-shots')..createSync(recursive: true);
    File('${directory.path}/$name.png').writeAsBytesSync(bytes!.buffer.asUint8List());
    debugPrint('SWITCH_SHOT $name');
  }

  for (final brightness in Brightness.values) {
    testWidgets('原生 ${brightness.name}：取消、确认、离线回切、分区草稿与设置返回', (tester) async {
      HttpOverrides.global = null;
      await preloadMascots(rootBundle);
      if (Platform.isMacOS) {
        await const MethodChannel('tap-code/debug').invokeMethod<void>('resize', {'width': 1280, 'height': 860});
      }
      final a = _Backend('A'), b = _Backend('B');
      await a.start();
      await b.start();
      final dead = _Backend('离线');
      await dead.start();
      final offline = dead.saved;
      await dead.close();
      final servers = Servers(MemoryStore([a.saved, b.saved, offline]));
      await servers.load();
      final prefs = Prefs.memory({'themeVariant': brightness.name, 'sidebar': true});
      prefs.drafts.watch(servers);
      final workspace = Workspace(servers);
      await tester.pumpWidget(
        RepaintBoundary(
          key: shotKey,
          child: TapApp(servers: servers, workspace: workspace, prefs: prefs),
        ),
      );
      await until(tester, () => workspace.spaces.first.link == Link.online);
      await sidebar(tester);
      expect(b.paths, isEmpty);
      await shot(tester, '${brightness.name}-sidebar');
      await switchTo(tester, '测试B', confirm: false);
      expect(servers.active!.id, 'A');
      expect(b.paths, isEmpty);
      final field = find.bySemanticsLabel('第一句话');
      // 輸入使用真原生 EditableText，切換前先收合，避免系統鍵盤覆蓋側欄按鈕。
      if (find.byType(Sidebar).hitTestable().evaluate().isNotEmpty && !Platform.isMacOS) {
        await tap(tester, find.bySemanticsLabel('关闭会话列表'));
      }
      await tester.enterText(field, 'draft A');
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump(const Duration(milliseconds: 500));
      var overlapped = false;
      b.onAuth = () => overlapped = overlapped || a.sockets.isNotEmpty;
      await switchTo(tester, '测试B');
      await until(
        tester,
        () => !workspace.switching && servers.active!.id == 'B' && workspace.spaces.first.link == Link.online,
      );
      expect(overlapped, isFalse);
      expect(prefs.drafts.text('new'), '');
      if (find.byType(Sidebar).hitTestable().evaluate().isNotEmpty && !Platform.isMacOS) {
        await tap(tester, find.bySemanticsLabel('关闭会话列表'));
      }
      await tester.enterText(field, 'draft B');
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump(const Duration(milliseconds: 500));
      await switchTo(tester, '测试A');
      await until(
        tester,
        () => !workspace.switching && servers.active!.id == 'A' && workspace.spaces.first.link == Link.online,
      );
      expect(prefs.drafts.text('new'), 'draft A');
      await sidebar(tester);
      await tap(tester, find.bySemanticsLabel('设置'));
      await tester.pump(const Duration(seconds: 1));
      // 設定內重新登入會更新目前憑據；根更換必須立即收掉設定與其控制器，再重連同一台。
      await servers.add(a.saved.copyWith(token: 'refreshed'), remember: true);
      await until(tester, () => !workspace.switching && workspace.spaces.first.link == Link.online);
      expect(find.bySemanticsLabel('关闭').hitTestable(), findsNothing);
      await switchTo(tester, '测试离线');
      await until(tester, () => !workspace.switching && workspace.spaces.first.link == Link.offline);
      expect(a.sockets, isEmpty);
      expect(b.sockets, isEmpty);
      await shot(tester, '${brightness.name}-offline');
      await tap(tester, find.text('管理服务器'));
      await tester.pump(const Duration(seconds: 1));
      await tap(tester, find.bySemanticsLabel('关闭').last);
      await tap(tester, find.text('切换服务器').last);
      await tap(tester, find.text('测试B'));
      await tap(tester, find.text('确认切换'));
      await until(
        tester,
        () => !workspace.switching && servers.active!.id == 'B' && workspace.spaces.first.link == Link.online,
      );
      expect(prefs.drafts.text('new'), 'draft B');
      await shot(tester, '${brightness.name}-returned');
      await tester.pumpWidget(const SizedBox());
      workspace.dispose();
      await SocketClosures.drain();
      prefs.drafts.flush();
      servers.dispose();
      prefs.dispose();
      await a.close();
      await b.close();
    });
  }

  testWidgets('原生真会话串流与根事件连接全部关闭后才连接目标服务器', (tester) async {
    HttpOverrides.global = null;
    await preloadMascots(rootBundle);
    final a = _Backend('A')..session = true;
    final b = _Backend('B')..session = true;
    await a.start();
    await b.start();
    final servers = Servers(MemoryStore([a.saved, b.saved]));
    await servers.load();
    final prefs = Prefs.memory({'sidebar': true});
    prefs.drafts.watch(servers);
    final workspace = Workspace(servers);
    await tester.pumpWidget(
      RepaintBoundary(
        key: shotKey,
        child: TapApp(servers: servers, workspace: workspace, prefs: prefs),
      ),
    );
    await until(tester, () => a.sockets.length >= 2 && find.byType(SessionScreen).evaluate().isNotEmpty);
    var overlapped = false;
    b.onAuth = () => overlapped = overlapped || a.sockets.isNotEmpty;
    await switchTo(tester, '测试B');
    await until(
      tester,
      () => !workspace.switching && b.sockets.length >= 2 && find.byType(SessionScreen).evaluate().isNotEmpty,
    );
    expect(overlapped, isFalse);
    expect(a.sockets, isEmpty);
    await shot(tester, 'session-streams-switched');
    await tester.pumpWidget(const SizedBox());
    workspace.dispose();
    await SocketClosures.drain();
    prefs.drafts.flush();
    servers.dispose();
    prefs.dispose();
    await a.close();
    await b.close();
  });
}
