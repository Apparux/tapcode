// iOS 不啟動本機服務；測試後端只監聽模擬器回環位址，用真正的 HTTP 紀錄維護請求。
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
import 'package:tap_code/platform/local_service.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/ui/icon.dart' show preloadMascots;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('iOS 只维护当前已授权的远端服务：查版本、下载、应用、确认重启', (tester) async {
    HttpOverrides.global = null;
    final core = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final events = <WebSocket>[];
    final writes = <String>[];
    final denied = <String>[];
    var version = '1.0.0';
    var checked = false, ready = false;
    Map<String, Object?> status() => {
      'available': true,
      'canRestart': true,
      'channel': 'stable',
      'installed': {'version': version, 'server': version == '1.0.0' ? '101' : '102'},
      'download': ready ? {'state': 'ready', 'version': '1.0.1', 'restart': true} : {'state': 'idle'},
      if (checked) 'latest': {'version': '1.0.1', 'newer': version != '1.0.1', 'restart': true},
    };
    core.listen((request) async {
      if (WebSocketTransformer.isUpgradeRequest(request)) {
        final socket = await WebSocketTransformer.upgrade(request);
        events.add(socket);
        socket.listen((data) {
          if (jsonDecode(data as String)['type'] == 'auth') {
            socket.add(jsonEncode({'type': 'sessions', 'sessions': []}));
            socket.add(jsonEncode({'type': 'projects', 'projects': []}));
          }
        });
        return;
      }
      final path = request.uri.path.replaceFirst('/api/v1', '');
      final method = request.method;
      if (method == 'POST' || method == 'PUT') {
        if (request.headers.value(HttpHeaders.authorizationHeader) != 'Bearer fixture-token') {
          denied.add(path);
          request.response.statusCode = HttpStatus.unauthorized;
        } else {
          writes.add(path);
          switch (path) {
            case '/system/update/check':
              checked = true;
            case '/system/update/download':
              ready = true;
            case '/system/update/apply':
              ready = false;
              version = '1.0.1';
          }
        }
      }
      final Object body = switch (path) {
        '/info' => {
          'backendId': 'fixture-A',
          'host': '模拟远端 A',
          'version': version,
          'protocolVersion': 1,
          'system': {'os': 'linux', 'arch': 'x86_64'},
          'agents': [],
          'capabilities': {'coreServiceStop': true, 'coreServiceUninstall': true},
        },
        '/sessions' || '/projects' || '/history' || '/servers' || '/parsers' => [],
        '/plugins' => {'plugins': []},
        '/themes' => {'themes': []},
        _ when path.startsWith('/system/update') || path == '/system/service/restart' => status(),
        _ => {},
      };
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(body));
      await request.response.close();
    });
    final server = Server(
      id: 'fixture-A',
      name: '模拟远端 A',
      address: 'http://127.0.0.1:${core.port}',
      token: 'fixture-token',
    );
    final servers = Servers(MemoryStore([server]));
    await servers.load();
    final prefs = Prefs.memory({'sidebar': true});
    prefs.drafts.watch(servers);
    final workspace = Workspace(servers);
    final key = GlobalKey();
    Future<void> until(bool Function() ready) async {
      for (var i = 0; i < 160 && !ready(); i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(ready(), isTrue);
      await tester.pump(const Duration(milliseconds: 300));
    }

    Future<void> tap(Finder finder) async {
      await until(() => finder.evaluate().isNotEmpty);
      await tester.ensureVisible(finder.last);
      await tester.tap(finder.last);
      await tester.pump(const Duration(milliseconds: 500));
    }

    Future<void> shot(String name) async {
      final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await boundary.toImage(pixelRatio: tester.view.devicePixelRatio);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      final dir = Directory('${Directory.systemTemp.path}/manager-acceptance')..createSync(recursive: true);
      File('${dir.path}/$name.png').writeAsBytesSync(data!.buffer.asUint8List());
    }

    try {
      await preloadMascots(rootBundle);
      await tester.pumpWidget(
        RepaintBoundary(
          key: key,
          child: TapApp(servers: servers, workspace: workspace, prefs: prefs),
        ),
      );
      await until(() => workspace.spaces.first.link == Link.online);
      if (find.byType(Sidebar).hitTestable().evaluate().isEmpty) {
        await tap(find.bySemanticsLabel(RegExp(r'^查看会话')));
      }
      await tap(find.bySemanticsLabel('设置'));
      await tap(find.text('执行内核'));
      await until(() => find.text('v101').evaluate().isNotEmpty);
      expect(LocalService.supported, isFalse);
      for (final label in ['本机执行内核', '安装内核', '停止内核', '卸载内核', '停止执行内核', '卸载并保留数据', '停止…', '卸载…']) {
        expect(find.text(label), findsNothing);
      }
      await shot('01-status');
      await tap(find.text('检查更新'));
      await tap(find.text('下载更新'));
      await tap(find.text('重新启动以应用'));
      expect(writes.contains('/system/update/apply'), isFalse);
      await tester.pump(const Duration(milliseconds: 700));
      await tap(find.text('确定重启'));
      await until(() => find.text('v102').evaluate().isNotEmpty);
      await tap(find.text('重启'));
      expect(writes.contains('/system/service/restart'), isFalse);
      await shot('02-restart-confirm');
      await tester.pump(const Duration(milliseconds: 700));
      await tap(find.text('确定重启'));
      await until(() => writes.contains('/system/service/restart'));
      expect(denied, isEmpty);
      expect(writes.where((path) => path.startsWith('/system/')), [
        '/system/update/check',
        '/system/update/download',
        '/system/update/apply',
        '/system/service/restart',
      ]);
      await shot('03-updated');
    } finally {
      await tester.pumpWidget(const SizedBox());
      workspace.dispose();
      prefs.dispose();
      servers.dispose();
      for (final socket in events) {
        await socket.close();
      }
      await core.close(force: true);
    }
  }, skip: !Platform.isIOS);
}
