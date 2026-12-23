import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart' show Link;
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/pages/settings/update_page.dart';
import 'package:tap_code/pages/sidebar_notices.dart' show UpdateNotice;
import 'package:tap_code/state/notice_feeds.dart' show updateFeedOf;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/service_manager.dart' show ServiceErrorCode;
import 'package:tap_code/state/workspace.dart' show ServerSpace, Workspace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show FieldBox;

import 'login_test.dart' show phone;
import 'settings_test.dart' show FakeApi, FakeWorkspace;

class _TargetApi extends FakeApi {
  Completer<Map<String, dynamic>>? delayed;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (path == '/system/update' && delayed != null) return await delayed!.future as T;
    return super.get<T>(path, wait: wait);
  }
}

/// 支援自訂位址與部署子路徑 base 的測試用假 Core API。
class _WebCoreApi extends Api {
  _WebCoreApi(String address, String base, this.handler) : super(address, 't', base);

  final Object? Function(String method, String path, Object? body) handler;
  final requests = <(String, String, Object?)>[];

  Future<T> _call<T>(String method, String path, Object? body) async {
    requests.add((method, path, body));
    var answer = handler(method, path, body);
    if (answer is Future<Object?>) answer = await answer;
    return jsonDecode(jsonEncode(answer)) as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _call<T>('GET', path, null);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) =>
      _call<T>('POST', path, body ?? const {});

  @override
  Future<T> put<T>(String path, [Object? body]) => _call<T>('PUT', path, body ?? const {});
}

class _CustomSpace extends ServerSpace {
  _CustomSpace(super.server, this._api);

  final Api _api;

  @override
  Api get api => _api;

  void setLink(Link next) {
    link = next;
    notifyListeners();
  }
}

class _CustomWorkspace extends Workspace {
  _CustomWorkspace(super.servers, this.rootSpace);

  final _CustomSpace rootSpace;

  @override
  List<ServerSpace> get spaces => [rootSpace];
}

Map<String, dynamic> _defaultUpdateStatus({String version = '0.9.5', String server = '905'}) => {
  'available': true,
  'canRestart': true,
  'channel': 'preview',
  'installed': {'version': version, 'channel': 'preview', 'server': server, 'web': '510'},
  'download': {'state': 'idle'},
};

/// 「版本与更新」切到「执行内核」標籤頁。
Future<void> openCoreTab(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('update-tab:core')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Mac 从远程工作区选择本机执行内核只调用平台通道，不变更工作区或使用远程凭据', (tester) async {
    const root = Server(id: 'b1', name: '服务器 A', address: 'http://fake', token: 'fixture');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    final space = FakeWorkspace(servers);
    final controller = SettingsController(workspace: space, prefs: Prefs.memory(), servers: servers, touch: true);
    const channel = MethodChannel('tap-code/local-service');
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return {'installed': false, 'running': false, 'canInstall': true};
    });
    try {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      await phone(tester);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: const SingleChildScrollView(child: UpdatePage()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await openCoreTab(tester);
      expect(calls, isEmpty);
      await tester.tap(find.bySemanticsLabel(RegExp('选择管理目标：')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('本机执行内核'));
      await tester.pumpAndSettle();
      expect(calls, ['status']);
      expect(find.text('安装内核'), findsOneWidget);
      expect(find.text('检查更新'), findsNothing);
      expect(servers.active?.id, 'b1');
      expect(space.api.requests.where((request) => request.$1 != 'GET'), isEmpty);
    } finally {
      await tester.pumpWidget(const SizedBox());
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      debugDefaultTargetPlatformOverride = null;
      controller.dispose();
      space.dispose();
    }
  });

  testWidgets('服務管理獨立選擇已存直連；舊請求、重啟確認與憑據失效不跨主機', (tester) async {
    const root = Server(id: 'b1', name: '本机', address: 'http://fake', token: 't');
    const target = Server(id: 'b2', name: '构建机', address: 'http://remote', token: 'other');
    final servers = Servers(MemoryStore([root, target]));
    await servers.load();
    final space = FakeWorkspace(servers);
    final controller = SettingsController(workspace: space, prefs: Prefs.memory(), servers: servers, touch: true);
    final api = _TargetApi();
    String identity = target.id;
    final status = <String, dynamic>{
      'installed': {'version': '0.9.3', 'server': '903'},
      'available': true,
      'canRestart': true,
      'download': {'state': 'idle'},
    };
    api.extra = (method, path, _) {
      if (path == '/info') return {'backendId': identity, 'host': 'remote-host'};
      if (path.startsWith('/system/')) return status;
      return null;
    };
    await phone(tester);
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
        home: SettingsScope(
          controller: controller,
          child: SingleChildScrollView(
            child: UpdatePage(
              directApi: (server) {
                expect((server.id, server.address, server.token), (target.id, target.address, target.token));
                return api;
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await openCoreTab(tester);
    Future<void> select(String name) async {
      await tester.tap(find.bySemanticsLabel(RegExp('选择管理目标：')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text(name).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    Future<void> press(String text) async {
      final found = find.text(text).first;
      await tester.ensureVisible(found);
      await tester.tap(found);
      await tester.pumpAndSettle();
    }

    final held = api.delayed = Completer<Map<String, dynamic>>();
    await select('构建机');
    await select('本机');
    held.complete(status);
    api.delayed = null;
    await tester.pumpAndSettle();
    expect(find.text('v903'), findsNothing);
    await select('构建机');
    expect(find.text('v903'), findsOneWidget);
    expect(find.text('remote-host'), findsOneWidget);
    expect(servers.active?.id, root.id);
    await press('重启');
    await tester.ensureVisible(find.bySemanticsLabel(RegExp('选择管理目标：')));
    await select('本机');
    expect(find.text('确定重启'), findsNothing);
    await select('构建机');
    await press('检查更新');
    expect(api.requests.where((request) => request.$1 == 'POST' && request.$2 == '/system/update/check'), hasLength(1));
    expect(space.api.requests.where((request) => request.$1 == 'POST'), isEmpty);
    identity = 'replacement';
    await press('检查更新');
    expect(find.textContaining('服务器标识与已保存的直连配置不一致'), findsOneWidget);
    expect(api.requests.where((request) => request.$1 == 'POST'), hasLength(1));
    expect(find.text('v903'), findsNothing);
    await servers.remove(target.id);
    await tester.pumpAndSettle();
    expect(find.textContaining('直连配置已移除'), findsOneWidget);
    expect(find.text('重启'), findsNothing);
    expect(space.api.requests.where((request) => request.$1 == 'POST'), isEmpty);
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
    space.dispose();
  });

  testWidgets('iPhone 與 Mac 遠端直連不顯示停止、卸載或安裝，即使 Linux Core 宣告支援', (tester) async {
    for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
      const root = Server(id: 'b1', name: '主力机', address: 'https://linux.example', token: 't');
      final servers = Servers(MemoryStore([root]));
      await servers.load();
      final space = FakeWorkspace(servers);
      space.api.extra = (method, path, _) {
        if (path == '/info') {
          return {
            'backendId': 'b1',
            'host': 'linux-prod',
            'system': {'os': 'linux', 'arch': 'x86_64'},
            'capabilities': {'coreServiceStop': true, 'coreServiceUninstall': true},
          };
        }
        if (path == '/system/update') return _defaultUpdateStatus();
        return null;
      };
      final controller = SettingsController(workspace: space, prefs: Prefs.memory(), servers: servers, touch: true);
      try {
        debugDefaultTargetPlatformOverride = platform;
        await phone(tester);
        await tester.pumpWidget(
          MaterialApp(
            builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
            home: SettingsScope(
              controller: controller,
              child: const SingleChildScrollView(child: UpdatePage(webAppOverride: false)),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await openCoreTab(tester);
        expect(find.text('检查更新'), findsOneWidget);
        expect(find.text('重启'), findsOneWidget);
        expect(find.text('停止执行内核'), findsNothing);
        expect(find.text('卸载并保留数据'), findsNothing);
        expect(find.text('安装内核'), findsNothing);
        expect(find.text('管理其他主机的执行内核'), findsNothing);
        expect(space.api.requests.where((r) => r.$2.startsWith('/system/service/impact')), isEmpty);
      } finally {
        await tester.pumpWidget(const SizedBox());
        debugDefaultTargetPlatformOverride = null;
        controller.dispose();
        space.dispose();
      }
    }
  });

  testWidgets('新 LAN 附近連接入口僅可查看，不提供任何維運寫入操作', (tester) async {
    const nearbyRoute = NearbyServerRoute(
      serviceId: 'lan-svc-1',
      verifiedName: 'tap-lan',
      spkiSha256: 'deadbeef',
      lastAddress: 'https://192.168.1.20:3001',
    );
    final root = Server(
      id: 'b1',
      name: '局域网主机',
      address: '',
      token: 't',
      routes: [nearbyRoute],
      activeRouteKey: nearbyRoute.key,
    );
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    final api = _WebCoreApi('https://192.168.1.20:3001', '/api/v1', (method, path, _) {
      if (path == '/info') {
        return {
          'backendId': 'b1',
          'host': 'lan-box',
          'capabilities': {'coreServiceStop': true, 'coreServiceUninstall': true},
        };
      }
      if (path == '/system/update') return _defaultUpdateStatus();
      return {};
    });
    final rootSpace = _CustomSpace(root, api);
    final workspace = _CustomWorkspace(servers, rootSpace);
    final controller = SettingsController(workspace: workspace, prefs: Prefs.memory(), servers: servers, touch: true);
    try {
      await phone(tester);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: const SingleChildScrollView(child: UpdatePage(webAppOverride: false)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await openCoreTab(tester);
      expect(find.text('0.9.5 · 预览版'), findsOneWidget);
      expect(find.textContaining('当前通过附近连接访问'), findsOneWidget);
      expect(find.text('检查更新'), findsNothing);
      expect(find.text('重启'), findsNothing);
      expect(find.text('停止执行内核'), findsNothing);
      expect(find.text('卸载并保留数据'), findsNothing);
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      workspace.dispose();
    }
  });

  testWidgets('網頁版同源鎖定：部署子路徑、刪除 /manage 入口、異源與同名不同 backendId 拒絕管理', (tester) async {
    // 1. 部署子路徑 + 舊後端（無新旗標）：固定打到同源子路徑，不顯示停止／卸載與 /manage 入口，不試探 impact。
    const root = Server(id: 'b1', name: '主力机', address: 'https://core.example', token: 't');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    final capturedBases = <(String, String)>[];
    late _WebCoreApi legacyApi;
    final workspace = _CustomWorkspace(servers, _CustomSpace(root, FakeApi()));
    final controller = SettingsController(workspace: workspace, prefs: Prefs.memory(), servers: servers, touch: true);
    try {
      await phone(tester);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: SingleChildScrollView(
              child: UpdatePage(
                webAppOverride: true,
                pageUriOverride: Uri.parse('https://core.example/tap/index.html#/settings'),
                webOriginApi: (origin, base, _) {
                  capturedBases.add((origin, base));
                  return legacyApi = _WebCoreApi(origin, base, (method, path, _) {
                    if (path == '/info') return {'backendId': 'b1', 'host': 'linux-old', 'capabilities': {}};
                    if (path == '/system/update') return _defaultUpdateStatus();
                    return {};
                  });
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await openCoreTab(tester);
      expect(capturedBases, [('https://core.example', '/tap/api/v1')]);
      expect(find.text('检查更新'), findsOneWidget);
      expect(find.text('重启'), findsOneWidget);
      expect(find.text('停止执行内核'), findsNothing);
      expect(find.text('卸载并保留数据'), findsNothing);
      expect(find.text('管理其他主机的执行内核'), findsNothing);
      expect(legacyApi.requests.where((r) => r.$2.startsWith('/system/service/impact')), isEmpty);

      // 2. 頁面來源與目前會話伺服器不同源：不顯示任何管理選項。
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: SingleChildScrollView(
              child: UpdatePage(webAppOverride: true, pageUriOverride: Uri.parse('https://other-origin.example/')),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await openCoreTab(tester);
      expect(find.textContaining('网页客户端仅支持管理提供当前页面的执行内核'), findsOneWidget);
      expect(find.text('检查更新'), findsNothing);
      expect(find.text('停止执行内核'), findsNothing);

      // 3. 同名不同 backendId（/info 回傳不同識別碼）：不顯示管理選項。
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: SingleChildScrollView(
              child: UpdatePage(
                webAppOverride: true,
                pageUriOverride: Uri.parse('https://core.example/'),
                webOriginApi: (origin, base, _) => _WebCoreApi(origin, base, (method, path, _) {
                  if (path == '/info') {
                    return {
                      'backendId': 'b-replacement',
                      'host': '主力机',
                      'capabilities': {'coreServiceStop': true, 'coreServiceUninstall': true},
                    };
                  }
                  if (path == '/system/update') return _defaultUpdateStatus();
                  return {};
                }),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await openCoreTab(tester);
      expect(find.textContaining('服务器标识与已保存的直连配置不一致'), findsOneWidget);
      expect(find.text('检查更新'), findsNothing);
      expect(find.text('停止执行内核'), findsNothing);
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      workspace.dispose();
    }
  });

  testWidgets('網頁版停止流程：確認文案、202 收據、WS 斷線不誤判成功、停止後重開恢復', (tester) async {
    const root = Server(id: 'b1', name: '生产机', address: 'https://core.example', token: 't');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    var bootedAt = 1796700000000;
    late _WebCoreApi webApi;
    webApi = _WebCoreApi('https://core.example', '/api/v1', (method, path, body) {
      if (path == '/info') {
        return {
          'backendId': 'b1',
          'host': 'linux-prod',
          'bootedAt': bootedAt,
          'system': {'os': 'linux', 'arch': 'x86_64'},
          'capabilities': {'coreServiceStop': true, 'coreServiceUninstall': true},
        };
      }
      if (path == '/system/update') return _defaultUpdateStatus();
      if (method == 'GET' && path == '/system/service/impact?action=stop') {
        return {
          'backendId': 'b1',
          'instance': 'tap-prod',
          'action': 'stop',
          'runningSessions': 3,
          'heldSessions': 2,
          'unheldSessions': 1,
          'retainData': true,
          'confirmationId': 'conf-stop-1',
          'expiresAt': 1796715000000,
        };
      }
      if (method == 'POST' && path == '/system/service/stop') {
        return {
          'operationId': 'op-stop-9',
          'state': 'accepted',
          'action': 'stop',
          'recovery': 'ssh',
          'unit': 'tap-prod-maint-opstop9.service',
          'statusCommand': 'sudo systemctl status tap-prod-maint-opstop9.service',
          'journalCommand': 'sudo journalctl -u tap-prod-maint-opstop9.service',
          'receiptCommand': "sudo cat -- '/var/lib/tap-code/service-operations/op-stop-9/state'",
        };
      }
      return {};
    });
    final rootSpace = _CustomSpace(root, webApi);
    final workspace = _CustomWorkspace(servers, rootSpace);
    final controller = SettingsController(workspace: workspace, prefs: Prefs.memory(), servers: servers, touch: true);
    try {
      await phone(tester);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: SingleChildScrollView(
              child: UpdatePage(
                webAppOverride: true,
                pageUriOverride: Uri.parse('https://core.example/'),
                webOriginApi: (_, _, _) => webApi,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await openCoreTab(tester);

      final stopBtn = find.text('停止…');
      await tester.ensureVisible(stopBtn);
      await tester.tap(stopBtn);
      await tester.pumpAndSettle();

      // 確認原文、影響會話數，且不帶字面反引號與「服务单元」。
      expect(find.text('停止执行内核？所有设备将断开连接。受保管的会话可以在启动后继续，其他运行中的会话将结束。'), findsOneWidget);
      expect(find.text('可继续的会话 2 个，将结束的会话 1 个。'), findsOneWidget);
      expect(find.text('tap-prod'), findsOneWidget);
      expect(find.text('systemctl --user start tap-prod.service'), findsOneWidget);
      expect(find.text('tap-prod start'), findsNothing);
      expect(find.textContaining('`'), findsNothing);
      expect(find.textContaining('服务单元'), findsNothing);

      // 等 ArmedDangerButton 0.6s 解鎖後送出。
      await tester.pump(const Duration(milliseconds: 650));
      final confirmStop = find.text('停止执行内核').last;
      await tester.ensureVisible(confirmStop);
      await tester.tap(confirmStop);
      await tester.pumpAndSettle();

      // 確認送出 {confirmationId, requestId}。
      final stopPost = webApi.requests.where((r) => r.$1 == 'POST' && r.$2 == '/system/service/stop').single;
      final body = stopPost.$3! as Map<String, Object?>;
      expect(body['confirmationId'], 'conf-stop-1');
      expect((body['requestId'] as String).isNotEmpty, isTrue);

      // 收到 202：顯示已提交、後台任務與後端原樣回傳的三條查詢命令（含 sudo，順序為收據 → 日誌 → 狀態），
      // 因 202 回傳的查詢命令帶 sudo，無 startCommand 時啟動命令推斷為系統級 sudo systemctl start，且絕不寫「已停止」。
      expect(find.text('已提交停止请求，请通过 SSH 确认结果'), findsOneWidget);
      expect(find.text('sudo systemctl start tap-prod.service'), findsOneWidget);
      expect(find.text('tap-prod start'), findsNothing);
      expect(find.text('tap-prod status'), findsNothing);
      expect(find.text('后台任务'), findsOneWidget);
      expect(find.text('外部单元'), findsNothing);
      expect(find.text('tap-prod-maint-opstop9.service'), findsOneWidget);
      expect(find.text('查看操作结果'), findsOneWidget);
      expect(find.text('查看执行日志'), findsOneWidget);
      expect(find.text('查看处理状态（仅在处理期间有效）'), findsOneWidget);
      expect(find.text('sudo systemctl status tap-prod-maint-opstop9.service'), findsOneWidget);
      expect(find.text('sudo journalctl -u tap-prod-maint-opstop9.service'), findsOneWidget);
      expect(find.text("sudo cat -- '/var/lib/tap-code/service-operations/op-stop-9/state'"), findsOneWidget);
      // 驗證顯示順序：收據命令 → 日誌命令 → 狀態命令。
      expect(tester.getTopLeft(find.text('查看操作结果')).dy, lessThan(tester.getTopLeft(find.text('查看执行日志')).dy));
      expect(tester.getTopLeft(find.text('查看执行日志')).dy, lessThan(tester.getTopLeft(find.text('查看处理状态（仅在处理期间有效）')).dy));
      expect(find.text('op-stop-9'), findsOneWidget);
      expect(find.textContaining('已停止，'), findsNothing);
      expect(find.textContaining('`'), findsNothing);
      expect(find.text('已提交停止或卸载请求，确认结果前暂停其他维护操作。'), findsOneWidget);
      await tester.ensureVisible(find.text('检查更新'));
      await tester.tap(find.text('检查更新'));
      await tester.pumpAndSettle();
      expect(webApi.requests.where((r) => r.$2 == '/system/update/check'), isEmpty);

      // 模擬實際網路斷線（Link.offline）：不能把斷線當作成功。
      rootSpace.setLink(Link.offline);
      await tester.pumpAndSettle();
      expect(find.text('已提交停止请求，请通过 SSH 确认结果'), findsOneWidget);
      expect(find.textContaining('已停止，'), findsNothing);

      // 模擬在伺服器執行 `tap-prod start` 重新啟動並恢復連線：清除停止收據、恢復一般管理。
      bootedAt = 1796700999000;
      rootSpace.setLink(Link.online);
      await tester.pumpAndSettle();
      expect(find.text('已提交停止请求，请通过 SSH 确认结果'), findsNothing);
      expect(find.text('停止…'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      workspace.dispose();
    }
  });

  testWidgets('網頁版卸載流程：實例名核對、409 重檢影響、202 收據與回應遺失不重送', (tester) async {
    const root = Server(id: 'b1', name: '测试机', address: 'https://core.example', token: 't');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    var postMode = 'conflict'; // conflict -> accepted -> lost
    var impactCount = 0;
    late _WebCoreApi webApi;
    webApi = _WebCoreApi('https://core.example', '/api/v1', (method, path, body) {
      if (path == '/info') {
        return {
          'backendId': 'b1',
          'host': 'linux-test',
          'system': {'os': 'linux', 'arch': 'x86_64'},
          'capabilities': {'coreServiceStop': true, 'coreServiceUninstall': true},
        };
      }
      if (path == '/system/update') return _defaultUpdateStatus();
      if (method == 'GET' && path == '/system/service/impact?action=uninstall') {
        impactCount++;
        return {
          'backendId': 'b1',
          'instance': 'tap-demo',
          'action': 'uninstall',
          'runningSessions': 2,
          'heldSessions': 1,
          'unheldSessions': 1,
          'retainData': true,
          'confirmationId': 'conf-un-$impactCount',
          'expiresAt': 1796715000000,
        };
      }
      if (method == 'POST' && path == '/system/service/uninstall') {
        if (postMode == 'conflict') throw const ApiError('会话状态已变化，请重新确认。', 409);
        if (postMode == 'lost') throw const ApiError.unreachable();
        return {'operationId': 'op-un-1', 'state': 'accepted', 'action': 'uninstall', 'recovery': 'ssh'};
      }
      return {};
    });
    final rootSpace = _CustomSpace(root, webApi);
    final workspace = _CustomWorkspace(servers, rootSpace);
    final controller = SettingsController(workspace: workspace, prefs: Prefs.memory(), servers: servers, touch: true);
    try {
      await phone(tester);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: SingleChildScrollView(
              child: UpdatePage(
                webAppOverride: true,
                pageUriOverride: Uri.parse('https://core.example/'),
                webOriginApi: (_, _, _) => webApi,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await openCoreTab(tester);

      final uninstallBtn = find.text('卸载…');
      await tester.ensureVisible(uninstallBtn);
      await tester.tap(uninstallBtn);
      await tester.pumpAndSettle();

      // 卸載原文與影響會話數。
      expect(find.text('卸载本机执行内核？此实例的运行中会话将结束。部署设置将移除，项目和执行内核数据将保留。请输入实例名称以确认。'), findsOneWidget);
      expect(find.text('将结束全部 2 个会话。'), findsOneWidget);

      // 輸錯實例名時按確認不送出請求。
      await tester.pump(const Duration(milliseconds: 650));
      final input = find.byType(FieldBox);
      await tester.ensureVisible(input);
      await tester.enterText(input, 'wrong-name');
      await tester.pumpAndSettle();
      await tester.tap(find.text('卸载并保留数据').last);
      await tester.pumpAndSettle();
      expect(webApi.requests.where((r) => r.$2 == '/system/service/uninstall'), isEmpty);

      // 輸入相符實例名，先測 409 衝突：顯示錯誤與「重新检查影响」、清空實例名並停用確認鍵。
      await tester.enterText(input, 'tap-demo');
      await tester.pumpAndSettle();
      await tester.tap(find.text('卸载并保留数据').last);
      await tester.pumpAndSettle();
      expect(find.text('会话状态已变化，请重新确认。'), findsOneWidget);
      expect(find.text('重新检查影响'), findsOneWidget);
      // 即使重新填入實例名，未點「重新检查影响」前舊確認碼已作廢、不可再送出。
      await tester.enterText(input, 'tap-demo');
      await tester.pumpAndSettle();
      await tester.tap(find.text('卸载并保留数据').last);
      await tester.pumpAndSettle();
      expect(webApi.requests.where((r) => r.$2 == '/system/service/uninstall'), hasLength(1));

      // 重新檢查影響後改測回應遺失（status == 0）：不自動重送、保留實例名與復原指示。
      postMode = 'lost';
      await tester.tap(find.text('重新检查影响'));
      await tester.pumpAndSettle();
      expect(impactCount, 2);
      await tester.pump(const Duration(milliseconds: 650));
      await tester.ensureVisible(input);
      await tester.enterText(input, 'tap-demo');
      await tester.pumpAndSettle();
      final confirmBtn = find.text('卸载并保留数据').last;
      await tester.ensureVisible(confirmBtn);
      await tester.tap(confirmBtn);
      await tester.pumpAndSettle();
      expect(find.text('卸载请求已发送，但未收到响应，请通过 SSH 确认结果'), findsOneWidget);
      expect(find.text('卸载后请通过 SSH 重新运行安装脚本。'), findsOneWidget);
      expect(find.text('重新提交'), findsOneWidget);
      expect(find.textContaining('请勿重复提交'), findsNothing);
      expect(find.textContaining('请求编号'), findsNothing);
      expect(webApi.requests.where((r) => r.$2 == '/system/service/uninstall'), hasLength(2));
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      workspace.dispose();
    }
  });

  testWidgets('網頁版卸載流程收到 202：顯示已提交卸載請求與 SSH 重裝指示', (tester) async {
    const root = Server(id: 'b1', name: '测试机', address: 'https://core.example', token: 't');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    late _WebCoreApi webApi;
    webApi = _WebCoreApi('https://core.example', '/api/v1', (method, path, body) {
      if (path == '/info') {
        return {
          'backendId': 'b1',
          'host': 'linux-test',
          'system': {'os': 'linux', 'arch': 'x86_64'},
          'capabilities': {'coreServiceStop': true, 'coreServiceUninstall': true},
        };
      }
      if (path == '/system/update') return _defaultUpdateStatus();
      if (method == 'GET' && path == '/system/service/impact?action=uninstall') {
        return {
          'backendId': 'b1',
          'instance': 'tap-demo',
          'action': 'uninstall',
          'runningSessions': 1,
          'heldSessions': 1,
          'unheldSessions': 0,
          'retainData': true,
          'confirmationId': 'conf-un-202',
          'expiresAt': 1796715000000,
        };
      }
      if (method == 'POST' && path == '/system/service/uninstall') {
        return {'operationId': 'op-un-202', 'state': 'accepted', 'action': 'uninstall', 'recovery': 'ssh'};
      }
      return {};
    });
    final rootSpace = _CustomSpace(root, webApi);
    final workspace = _CustomWorkspace(servers, rootSpace);
    final controller = SettingsController(workspace: workspace, prefs: Prefs.memory(), servers: servers, touch: true);
    try {
      await phone(tester);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: SingleChildScrollView(
              child: UpdatePage(
                webAppOverride: true,
                pageUriOverride: Uri.parse('https://core.example/'),
                webOriginApi: (_, _, _) => webApi,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await openCoreTab(tester);
      final uninstallBtn = find.text('卸载…');
      await tester.ensureVisible(uninstallBtn);
      await tester.tap(uninstallBtn);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 650));
      final input = find.byType(FieldBox);
      await tester.ensureVisible(input);
      await tester.enterText(input, 'tap-demo');
      await tester.pumpAndSettle();
      final confirmBtn = find.text('卸载并保留数据').last;
      await tester.ensureVisible(confirmBtn);
      await tester.tap(confirmBtn);
      await tester.pumpAndSettle();

      final post = webApi.requests.where((r) => r.$1 == 'POST' && r.$2 == '/system/service/uninstall').single;
      final body = post.$3! as Map<String, Object?>;
      expect(body['confirmationId'], 'conf-un-202');
      expect((body['requestId'] as String).isNotEmpty, isTrue);
      expect(find.text('已提交卸载请求，请通过 SSH 确认结果'), findsOneWidget);
      expect(find.text('卸载后请通过 SSH 重新运行安装脚本。'), findsOneWidget);
      expect(find.text('op-un-202'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      workspace.dispose();
    }
  });

  testWidgets('M-1：網頁版使用另建同源 Api 物件時，仍即時接收工作區 WebSocket 更新推送', (tester) async {
    const root = Server(id: 'b1', name: '生产机', address: 'https://core.example', token: 't');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    final workspaceApi = _WebCoreApi('https://core.example', '/api/v1', (method, path, _) => {});
    final separateOriginApi = _WebCoreApi('https://core.example', '/api/v1', (method, path, _) {
      if (path == '/info') {
        return {
          'backendId': 'b1',
          'host': 'linux-prod',
          'capabilities': {'wsUpdate': true, 'coreServiceStop': true},
        };
      }
      if (path == '/system/update') {
        return {
          'available': true,
          'canRestart': true,
          'channel': 'preview',
          'installed': {'version': '0.9.5', 'server': '905'},
          'latest': {'version': '0.9.6', 'newer': true, 'size': 4 * 1024 * 1024},
          'download': {'state': 'running', 'version': '0.9.6', 'received': 1 * 1024 * 1024, 'total': 4 * 1024 * 1024},
        };
      }
      return {};
    });
    final rootSpace = _CustomSpace(root, workspaceApi)..capabilities = {'wsUpdate': true};
    final workspace = _CustomWorkspace(servers, rootSpace);
    final controller = SettingsController(workspace: workspace, prefs: Prefs.memory(), servers: servers, touch: true);
    try {
      await phone(tester);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: SingleChildScrollView(
              child: UpdatePage(
                webAppOverride: true,
                pageUriOverride: Uri.parse('https://core.example/'),
                // 刻意回傳與 workspaceApi 不同的另一個 Api 物件，還原正式網頁行為。
                webOriginApi: (_, _, _) => separateOriginApi,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await openCoreTab(tester);
      expect(identical(workspaceApi, separateOriginApi), isFalse);
      expect(find.text('正在下载 1.0 MB / 4.0 MB'), findsOneWidget);

      // 透過工作區的 space.api feed 推來進度，頁面應即時更新且零額外 HTTP 輪詢。
      updateFeedOf(workspaceApi, backendId: root.id).applyPush({
        'available': true,
        'version': '0.9.5',
        'latest': {'version': '0.9.6', 'newer': true, 'size': 4 * 1024 * 1024},
        'download': {'state': 'running', 'version': '0.9.6', 'received': 3 * 1024 * 1024, 'total': 4 * 1024 * 1024},
        'migrate': false,
      });
      await tester.pump();
      expect(find.text('正在下载 3.0 MB / 4.0 MB'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      expect(separateOriginApi.requests.where((r) => r.$2 == '/system/update'), hasLength(1));
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      workspace.dispose();
    }
  });

  testWidgets('502/504/損壞本文判結果不明並沿用原 requestId 重試、unavailable 收起、會話數缺欄寫无法确认', (tester) async {
    const root = Server(id: 'b1', name: '生产机', address: 'https://core.example', token: 't');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    var stopBehavior = '502'; // 502 -> accepted; 504; corrupt; unavailable
    var missingSessionCounts = true;
    late _WebCoreApi webApi;
    webApi = _WebCoreApi('https://core.example', '/api/v1', (method, path, body) {
      if (path == '/info') {
        return {
          'backendId': 'b1',
          'host': 'linux-prod',
          'capabilities': {'coreServiceStop': true, 'coreServiceUninstall': true},
        };
      }
      if (path == '/system/update') return _defaultUpdateStatus();
      if (method == 'GET' && path == '/system/service/impact?action=stop') {
        return {
          'backendId': 'b1',
          'instance': 'tap-prod',
          'action': 'stop',
          if (!missingSessionCounts) ...{'runningSessions': 1, 'heldSessions': 1, 'unheldSessions': 0},
          'retainData': true,
          'confirmationId': 'conf-s1',
          'expiresAt': 1796715000000,
        };
      }
      if (method == 'POST' && path == '/system/service/stop') {
        switch (stopBehavior) {
          case '502':
            throw const ApiError('执行内核请求失败（502）', 502);
          case '504':
            throw const ApiError('执行内核请求失败（504）', 504);
          case 'corrupt':
            return 'not-a-json-map';
          case 'unavailable':
            throw const ApiError('此平台不支持停止服务', 409, {'code': ServiceErrorCode.serviceActionUnavailable});
          default:
            return {'operationId': 'op-dedup-1', 'state': 'accepted', 'action': 'stop', 'recovery': 'ssh'};
        }
      }
      return {};
    });
    final rootSpace = _CustomSpace(root, webApi);
    final workspace = _CustomWorkspace(servers, rootSpace);
    final prefs = Prefs.memory();
    final controller = SettingsController(workspace: workspace, prefs: prefs, servers: servers, touch: true);
    Widget buildPage() => MaterialApp(
      builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
      home: SettingsScope(
        controller: controller,
        child: SingleChildScrollView(
          child: UpdatePage(
            webAppOverride: true,
            pageUriOverride: Uri.parse('https://core.example/'),
            webOriginApi: (_, _, _) => webApi,
          ),
        ),
      ),
    );
    try {
      await phone(tester);
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();
      await openCoreTab(tester);

      // 會話數缺失時顯示「无法确认会话数量。」，絕不當 0。
      await tester.ensureVisible(find.text('停止…'));
      await tester.tap(find.text('停止…'));
      await tester.pumpAndSettle();
      expect(find.text('无法确认会话数量。'), findsOneWidget);
      expect(find.text('当前没有运行中的会话。'), findsNothing);

      // 502 視為結果不明（保留提交紀錄、收起確認卡、不出現矛盾文案或術語）。
      await tester.pump(const Duration(milliseconds: 650));
      await tester.ensureVisible(find.text('停止执行内核').last);
      await tester.tap(find.text('停止执行内核').last);
      await tester.pumpAndSettle();
      expect(find.text('停止请求已发送，但未收到响应，请通过 SSH 确认结果'), findsOneWidget);
      expect(find.text('重新提交'), findsOneWidget);
      expect(find.textContaining('请勿重复提交'), findsNothing);
      expect(find.textContaining('请求编号'), findsNothing);

      // 沿用原 requestId 重試並收到 202 去重收據。
      stopBehavior = 'accepted';
      await tester.ensureVisible(find.text('重新提交'));
      await tester.tap(find.text('重新提交'));
      await tester.pumpAndSettle();
      final stopPosts = webApi.requests.where((r) => r.$1 == 'POST' && r.$2 == '/system/service/stop').toList();
      expect(stopPosts, hasLength(2));
      expect((stopPosts[0].$3! as Map)['requestId'], (stopPosts[1].$3! as Map)['requestId']);
      expect(find.text('已提交停止请求，请通过 SSH 确认结果'), findsOneWidget);
      expect(find.text('op-dedup-1'), findsOneWidget);

      // 離開頁面再回來，仍看得到提交紀錄與復原指示；按「关闭记录」後可關閉。
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();
      expect(find.text('已提交停止请求，请通过 SSH 确认结果'), findsOneWidget);
      expect(find.text('op-dedup-1'), findsOneWidget);
      await tester.ensureVisible(find.text('关闭记录'));
      await tester.tap(find.text('关闭记录'));
      await tester.pumpAndSettle();
      expect(find.text('已提交停止请求，请通过 SSH 确认结果'), findsNothing);
      expect(find.text('停止…'), findsOneWidget);

      // 504 與 2xx 損壞本文均視為結果不明。
      for (final mode in ['504', 'corrupt']) {
        stopBehavior = mode;
        missingSessionCounts = false;
        await tester.ensureVisible(find.text('停止…'));
        await tester.tap(find.text('停止…'));
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 650));
        await tester.ensureVisible(find.text('停止执行内核').last);
        await tester.tap(find.text('停止执行内核').last);
        await tester.pumpAndSettle();
        expect(find.text('停止请求已发送，但未收到响应，请通过 SSH 确认结果'), findsOneWidget);
        await tester.ensureVisible(find.text('关闭记录'));
        await tester.tap(find.text('关闭记录'));
        await tester.pumpAndSettle();
      }

      // service_action_unavailable 直接收起確認卡、不顯示「重新检查影响」。
      stopBehavior = 'unavailable';
      await tester.ensureVisible(find.text('停止…'));
      await tester.tap(find.text('停止…'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 650));
      await tester.ensureVisible(find.text('停止执行内核').last);
      await tester.tap(find.text('停止执行内核').last);
      await tester.pumpAndSettle();
      expect(find.text('此平台不支持停止服务'), findsOneWidget);
      expect(find.text('重新检查影响'), findsNothing);
      expect(find.text('停止…'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      workspace.dispose();
    }
  });

  testWidgets('網頁版後續讀 /info 失敗隱藏停止卸載按鈕；卸載後同 backendId 重裝自動清除紀錄', (tester) async {
    const root = Server(id: 'b1', name: '生产机', address: 'https://core.example', token: 't');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    var failInfo = false;
    var bootedAt = 1796700000000;
    late _WebCoreApi webApi;
    webApi = _WebCoreApi('https://core.example', '/api/v1', (method, path, body) {
      if (path == '/info') {
        if (failInfo) throw const ApiError('执行内核请求失败（500）', 500);
        return {
          'backendId': 'b1',
          'host': 'linux-prod',
          'bootedAt': bootedAt,
          'capabilities': {'coreServiceStop': true, 'coreServiceUninstall': true},
        };
      }
      if (path == '/system/update') return _defaultUpdateStatus();
      if (method == 'GET' && path == '/system/service/impact?action=uninstall') {
        return {
          'backendId': 'b1',
          'instance': 'tap-prod',
          'action': 'uninstall',
          'runningSessions': 0,
          'heldSessions': 0,
          'unheldSessions': 0,
          'retainData': true,
          'confirmationId': 'conf-un-o3',
          'expiresAt': 1796715000000,
        };
      }
      if (method == 'POST' && path == '/system/service/uninstall') {
        return {'operationId': 'op-un-o3', 'state': 'accepted', 'action': 'uninstall', 'recovery': 'ssh'};
      }
      return {};
    });
    final rootSpace = _CustomSpace(root, webApi);
    final workspace = _CustomWorkspace(servers, rootSpace);
    final controller = SettingsController(workspace: workspace, prefs: Prefs.memory(), servers: servers, touch: true);
    try {
      await phone(tester);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: SingleChildScrollView(
              child: UpdatePage(
                webAppOverride: true,
                pageUriOverride: Uri.parse('https://core.example/'),
                webOriginApi: (_, _, _) => webApi,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await openCoreTab(tester);
      expect(find.text('停止…'), findsOneWidget);
      expect(find.text('卸载…'), findsOneWidget);

      // 後續 /info 讀取 500 失敗時隱藏停止／卸載入口，單純收到更新推送不得恢復，直到重讀 /info 成功。
      failInfo = true;
      await tester.ensureVisible(find.text('检查更新'));
      await tester.tap(find.text('检查更新'));
      await tester.pumpAndSettle();
      expect(find.text('停止…'), findsNothing);
      expect(find.text('卸载…'), findsNothing);

      // 推來更新摘要，不應讓尚未重新驗證 /info 的停止／卸載按鈕重新出現。
      updateFeedOf(webApi, backendId: root.id).applyPush({
        'available': true,
        'version': '0.9.5',
        'download': {'state': 'idle'},
        'migrate': false,
      });
      await tester.pump();
      expect(find.text('停止…'), findsNothing);
      expect(find.text('卸载…'), findsNothing);

      failInfo = false;
      await tester.ensureVisible(find.text('重新读取'));
      await tester.tap(find.text('重新读取'));
      await tester.pumpAndSettle();
      expect(find.text('停止…'), findsOneWidget);
      expect(find.text('卸载…'), findsOneWidget);

      // 卸載提交後，若同 backendId 重裝啟動（bootedAt 改變）重新讀取會自動清除紀錄。
      await tester.ensureVisible(find.text('卸载…'));
      await tester.tap(find.text('卸载…'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 650));
      await tester.ensureVisible(find.byType(FieldBox));
      await tester.enterText(find.byType(FieldBox), 'tap-prod');
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('卸载并保留数据').last);
      await tester.tap(find.text('卸载并保留数据').last);
      await tester.pumpAndSettle();
      expect(find.text('已提交卸载请求，请通过 SSH 确认结果'), findsOneWidget);

      bootedAt = 1796700888000;
      await tester.ensureVisible(find.text('重新检查状态'));
      await tester.tap(find.text('重新检查状态'));
      await tester.pumpAndSettle();
      expect(find.text('已提交卸载请求，请通过 SSH 确认结果'), findsNothing);
      expect(find.text('卸载…'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      workspace.dispose();
    }
  });

  testWidgets('最終錯誤碼分流、預檢未送出、離頁拒收與未知紀錄不長期鎖定、鄰近與側欄鎖定', (tester) async {
    const root = Server(id: 'b1', name: '生产机', address: 'https://core.example', token: 't');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    var infoOffline = false;
    var postBehavior = 'busy'; // busy | changed | job_unavailable | delayed_reject | accepted
    Completer<Object?>? delayedPost;
    late _WebCoreApi webApi;
    webApi = _WebCoreApi('https://core.example', '/api/v1', (method, path, body) {
      if (path == '/info') {
        if (infoOffline) throw const ApiError.unreachable();
        return {
          'backendId': 'b1',
          'host': 'linux-prod',
          'bootedAt': 1796700000000,
          'capabilities': {'coreServiceStop': true, 'coreServiceUninstall': true},
        };
      }
      if (path == '/system/update') return _defaultUpdateStatus();
      if (method == 'GET' && path == '/system/service/impact?action=stop') {
        return {
          'backendId': 'b1',
          'instance': 'tap-prod',
          'action': 'stop',
          'runningSessions': 1,
          'heldSessions': 1,
          'unheldSessions': 0,
          'retainData': true,
          'confirmationId': 'conf-b-1',
          'expiresAt': 1796715090000,
        };
      }
      if (method == 'POST' && path == '/system/service/stop') {
        switch (postBehavior) {
          case 'busy':
            throw const ApiError('其他维护操作正在执行，请稍后重试。', 409, {'code': ServiceErrorCode.serviceBusy});
          case 'changed':
            throw const ApiError('确认已失效或会话状态已变化，请重新查看影响。', 409, {'code': ServiceErrorCode.confirmationChanged});
          case 'job_unavailable':
            throw const ApiError('无法安全提交外部工作，请通过 SSH 检查部署。', 503, {'code': ServiceErrorCode.serviceJobUnavailable});
          case 'delayed_reject':
            return delayedPost!.future;
          default:
            return {'operationId': 'op-b-202', 'state': 'accepted', 'action': 'stop', 'recovery': 'ssh'};
        }
      }
      return {};
    });
    final rootSpace = _CustomSpace(root, webApi);
    final workspace = _CustomWorkspace(servers, rootSpace);
    final prefs = Prefs.memory();
    final controller = SettingsController(workspace: workspace, prefs: prefs, servers: servers, touch: true);
    final feed = updateFeedOf(webApi, backendId: root.id);
    feed.applyPush({
      'available': true,
      'version': '0.9.5',
      'latest': {'version': '0.9.6', 'newer': true, 'size': 4 * 1024 * 1024},
      'download': {'state': 'idle'},
      'migrate': false,
    });
    Widget buildPage() => MaterialApp(
      builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
      home: SettingsScope(
        controller: controller,
        child: SingleChildScrollView(
          child: Column(
            children: [
              UpdateNotice(
                feed: feed,
                sessions: const [],
                now: 1796700000000,
                onOpen: () {},
                prefs: prefs,
                bootedAt: 1796700000000,
                webAppOverride: true,
                pageUriOverride: Uri.parse('https://core.example/'),
              ),
              UpdatePage(
                webAppOverride: true,
                pageUriOverride: Uri.parse('https://core.example/'),
                webOriginApi: (_, _, _) => webApi,
              ),
            ],
          ),
        ),
      ),
    );
    try {
      await phone(tester);
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();
      await openCoreTab(tester);

      // 1. 按確認當下讀 /info 失敗 → POST 0 次、不寫紀錄、不上鎖、不顯示重試鍵。
      await tester.ensureVisible(find.text('停止…'));
      await tester.tap(find.text('停止…'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 650));
      infoOffline = true;
      await tester.ensureVisible(find.text('停止执行内核').last);
      await tester.tap(find.text('停止执行内核').last);
      await tester.pumpAndSettle();
      expect(webApi.requests.where((r) => r.$2 == '/system/service/stop'), isEmpty);
      expect(find.textContaining('请求未发送'), findsOneWidget);
      expect(find.text('停止请求已发送，但未收到响应，请通过 SSH 确认结果'), findsNothing);
      expect(find.text('重新提交'), findsNothing);
      expect(prefs.serviceLifecycleRecord('https://core.example/api/v1|b1'), isNull);
      expect(find.text('部署包 0.9.6 可更新'), findsOneWidget);

      // 2. B 錯誤碼分流：service_job_unavailable（503，服務未變動）、service_busy（409）、confirmation_changed（409）。
      // 確認卡於上次預檢失敗後重新掛載，須等 ArmedDangerButton 0.6 秒保護期滿再按。
      infoOffline = false;
      postBehavior = 'job_unavailable';
      await tester.pump(const Duration(milliseconds: 650));
      await tester.ensureVisible(find.text('停止执行内核').last);
      await tester.tap(find.text('停止执行内核').last);
      await tester.pumpAndSettle();
      expect(find.textContaining('执行内核状态未变动'), findsOneWidget);
      expect(prefs.serviceLifecycleRecord('https://core.example/api/v1|b1'), isNull);
      expect(find.text('部署包 0.9.6 可更新'), findsOneWidget);

      postBehavior = 'busy';
      await tester.pump(const Duration(milliseconds: 650));
      await tester.ensureVisible(find.text('停止执行内核').last);
      await tester.tap(find.text('停止执行内核').last);
      await tester.pumpAndSettle();
      expect(find.text('其他维护操作正在执行，请稍后重试。'), findsOneWidget);
      expect(find.text('重新检查影响'), findsOneWidget);

      await tester.ensureVisible(find.text('重新检查影响'));
      await tester.tap(find.text('重新检查影响'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 650));
      postBehavior = 'changed';
      await tester.ensureVisible(find.text('停止执行内核').last);
      await tester.tap(find.text('停止执行内核').last);
      await tester.pumpAndSettle();
      expect(find.text('确认已失效或会话状态已变化，请重新查看影响。'), findsOneWidget);
      expect(find.text('重新检查影响'), findsOneWidget);

      // 3. 送出後立刻離開頁面，若後端確定拒收（409），Prefs 必須清除不殘留 submitting。
      await tester.ensureVisible(find.text('重新检查影响'));
      await tester.tap(find.text('重新检查影响'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 650));
      postBehavior = 'delayed_reject';
      delayedPost = Completer<Object?>();
      await tester.ensureVisible(find.text('停止执行内核').last);
      await tester.tap(find.text('停止执行内核').last);
      await tester.pump();
      // 尚未收到回應即離開頁面
      await tester.pumpWidget(const SizedBox());
      delayedPost.completeError(
        const ApiError('确认已失效或会话状态已变化，请重新查看影响。', 409, {'code': ServiceErrorCode.confirmationChanged}),
      );
      await tester.pumpAndSettle();
      expect(prefs.serviceLifecycleRecord('https://core.example/api/v1|b1'), isNull);
      expect(prefs.hasTransientLifecycleLock('https://core.example/api/v1|b1'), isFalse);

      // 4. 若本機存在一筆未收到 202 的紀錄，重新打開頁顯示「结果未知」與「关闭记录」，且不鎖住其他維護操作。
      prefs.setServiceLifecycleRecord('https://core.example/api/v1|b1', {
        'action': 'stop',
        'targetLabel': '生产机',
        'backendId': 'b1',
        'instance': 'tap-prod',
        'requestId': 'req-stale-unknown',
        'outcome': 'responseLost',
      });
      await tester.pumpWidget(buildPage());
      await tester.pumpAndSettle();
      expect(find.text('停止结果未知，请通过 SSH 确认结果'), findsOneWidget);
      expect(find.text('关闭记录'), findsOneWidget);
      expect(find.text('部署包 0.9.6 可更新'), findsOneWidget);
      expect(find.text('已提交停止或卸载，确认结果前暂停重启。'), findsNothing);
      await tester.ensureVisible(find.text('关闭记录'));
      await tester.tap(find.text('关闭记录'));
      await tester.pumpAndSettle();

      // 5. 收到 202 後，「重启执行内核」列旁顯示鎖定說明，且側欄 UpdateNotice 同步停用下載並提示。
      postBehavior = 'accepted';
      await tester.ensureVisible(find.text('停止…'));
      await tester.tap(find.text('停止…'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 650));
      await tester.ensureVisible(find.text('停止执行内核').last);
      await tester.tap(find.text('停止执行内核').last);
      await tester.pumpAndSettle();
      expect(find.text('已提交停止请求，请通过 SSH 确认结果'), findsOneWidget);
      expect(find.text('已提交停止或卸载，确认结果前暂停重启。'), findsOneWidget);
      expect(find.text('已提交停止或卸载，暂停更新'), findsOneWidget);
      // 點側欄「下载」不觸發下載請求
      await tester.ensureVisible(find.text('下载'));
      await tester.tap(find.text('下载'));
      await tester.pumpAndSettle();
      expect(webApi.requests.where((r) => r.$2 == '/system/update/download'), isEmpty);

      // 關閉紀錄後，頁內與側欄同步解鎖。
      await tester.ensureVisible(find.text('关闭记录'));
      await tester.tap(find.text('关闭记录'));
      await tester.pumpAndSettle();
      expect(find.text('部署包 0.9.6 可更新'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      workspace.dispose();
    }
  });

  testWidgets('429 confirmation_limit、重送 state 實況（running／completed）與原樣查詢命令顯示', (tester) async {
    const root = Server(id: 'b1', name: '生产机', address: 'https://core.example', token: 't');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    var impactLimit = true;
    var postMode = 'lost'; // lost -> retry_busy -> retry_running | retry_completed | retry_cancelled | retry_failed
    late _WebCoreApi webApi;
    webApi = _WebCoreApi('https://core.example', '/api/v1', (method, path, body) {
      if (path == '/info') {
        return {
          'backendId': 'b1',
          'host': 'linux-prod',
          'bootedAt': 1796700000000,
          'capabilities': {'coreServiceStop': true, 'coreServiceUninstall': true},
        };
      }
      if (path == '/system/update') return _defaultUpdateStatus();
      if (method == 'GET' && path.startsWith('/system/service/impact?action=')) {
        if (impactLimit) {
          throw const ApiError('待确认请求过多，请稍后重试。', 429, {'code': ServiceErrorCode.confirmationLimit});
        }
        final action = path.endsWith('uninstall') ? 'uninstall' : 'stop';
        return {
          'backendId': 'b1',
          'instance': 'tap-prod',
          'action': action,
          'runningSessions': 4,
          'heldSessions': 3,
          'unheldSessions': 1,
          'retainData': true,
          'confirmationId': 'conf-421-$action',
          'expiresAt': 1796715090000,
        };
      }
      if (method == 'POST' && (path == '/system/service/stop' || path == '/system/service/uninstall')) {
        final action = path.endsWith('uninstall') ? 'uninstall' : 'stop';
        switch (postMode) {
          case 'lost':
            throw const ApiError('网关超时', 504);
          case 'retry_busy':
            throw const ApiError('其他维护操作正在执行，请稍后重试。', 409, {'code': ServiceErrorCode.serviceBusy});
          case 'retry_running':
            return {
              'operationId': 'op-421-run',
              'state': 'running',
              'action': action,
              'recovery': 'ssh',
              'unit': 'tap-prod-maint-421run.service',
              'statusCommand': 'systemctl --user status tap-prod-maint-421run.service',
              'journalCommand': 'journalctl --user -u tap-prod-maint-421run.service',
              'receiptCommand': "cat -- '/home/u/.local/share/tap-code/service-operations/421run/state'",
            };
          case 'retry_completed':
            return {
              'operationId': 'op-421-done',
              'state': 'completed',
              'action': action,
              'recovery': 'ssh',
              'unit': 'tap-prod-maint-421done.service',
              'statusCommand': 'systemctl status tap-prod-maint-421done.service',
              'journalCommand': 'journalctl -u tap-prod-maint-421done.service',
              'receiptCommand': "cat -- '/var/lib/tap-code/service-operations/421done/state'",
            };
          case 'retry_cancelled':
            throw const ApiError('确认已失效或会话状态已变化，请重新查看影响。', 409, {'code': ServiceErrorCode.confirmationChanged});
          case 'retry_failed':
            throw const ApiError('无法安全提交外部工作，请通过 SSH 检查部署。', 503, {'code': ServiceErrorCode.serviceJobUnavailable});
          default:
            return {'operationId': 'op-421', 'state': 'accepted', 'action': action, 'recovery': 'ssh'};
        }
      }
      return {};
    });
    final rootSpace = _CustomSpace(root, webApi);
    final workspace = _CustomWorkspace(servers, rootSpace);
    final controller = SettingsController(workspace: workspace, prefs: Prefs.memory(), servers: servers, touch: true);
    try {
      await phone(tester);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: SingleChildScrollView(
              child: UpdatePage(
                webAppOverride: true,
                pageUriOverride: Uri.parse('https://core.example/'),
                webOriginApi: (_, _, _) => webApi,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await openCoreTab(tester);

      // 1. GET /impact 429 confirmation_limit：顯示平實書面語提示，不開確認卡。
      await tester.ensureVisible(find.text('停止…'));
      await tester.tap(find.text('停止…'));
      await tester.pumpAndSettle();
      expect(find.text('待确认的操作过多，请稍后重试。'), findsOneWidget);

      // 2. 恢復後點停止：檢查停止影響摘要、504 結果不明（停止未收到回應提供查看狀態命令），重送遇 409 busy 仍保留重新提交，接著遇 202 running 顯示「已开始处理」與原樣三命令。
      impactLimit = false;
      await tester.ensureVisible(find.text('停止…'));
      await tester.tap(find.text('停止…'));
      await tester.pumpAndSettle();
      expect(find.text('可继续的会话 3 个，将结束的会话 1 个。'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 650));
      await tester.ensureVisible(find.text('停止执行内核').last);
      await tester.tap(find.text('停止执行内核').last);
      await tester.pumpAndSettle();
      expect(find.text('停止请求已发送，但未收到响应，请通过 SSH 确认结果'), findsOneWidget);
      expect(find.text('systemctl --user status tap-prod.service'), findsOneWidget);
      expect(find.text('重新提交'), findsOneWidget);

      postMode = 'retry_busy';
      await tester.ensureVisible(find.text('重新提交'));
      await tester.tap(find.text('重新提交'));
      await tester.pumpAndSettle();
      expect(find.text('其他维护操作正在执行，请稍后重试。'), findsOneWidget);
      expect(find.text('重新提交'), findsOneWidget);

      postMode = 'retry_running';
      await tester.ensureVisible(find.text('重新提交'));
      await tester.tap(find.text('重新提交'));
      await tester.pumpAndSettle();
      expect(find.text('执行内核已开始处理停止请求，请通过 SSH 确认结果'), findsOneWidget);
      expect(find.text('tap-prod-maint-421run.service'), findsOneWidget);
      expect(find.text('systemctl --user status tap-prod-maint-421run.service'), findsOneWidget);
      expect(find.text('journalctl --user -u tap-prod-maint-421run.service'), findsOneWidget);
      expect(find.text("cat -- '/home/u/.local/share/tap-code/service-operations/421run/state'"), findsOneWidget);
      expect(find.text('tap-prod status'), findsNothing);

      // 關閉紀錄，改測卸載流程：影響摘要、重送收到 202 completed 也不宣稱已完成，且顯示原樣三命令。
      await tester.ensureVisible(find.text('关闭记录'));
      await tester.tap(find.text('关闭记录'));
      await tester.pumpAndSettle();

      postMode = 'lost';
      await tester.ensureVisible(find.text('卸载…'));
      await tester.tap(find.text('卸载…'));
      await tester.pumpAndSettle();
      expect(find.text('将结束全部 4 个会话。'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 650));
      await tester.ensureVisible(find.byType(FieldBox));
      await tester.enterText(find.byType(FieldBox), 'tap-prod');
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('卸载并保留数据').last);
      await tester.tap(find.text('卸载并保留数据').last);
      await tester.pumpAndSettle();

      postMode = 'retry_completed';
      await tester.ensureVisible(find.text('重新提交'));
      await tester.tap(find.text('重新提交'));
      await tester.pumpAndSettle();
      expect(find.text('执行内核已开始处理卸载请求，请通过 SSH 确认结果'), findsOneWidget);
      expect(find.textContaining('已卸载'), findsNothing);
      expect(find.text('tap-prod-maint-421done.service'), findsOneWidget);
      expect(find.text('systemctl status tap-prod-maint-421done.service'), findsOneWidget);
      expect(find.text('journalctl -u tap-prod-maint-421done.service'), findsOneWidget);
      expect(find.text("cat -- '/var/lib/tap-code/service-operations/421done/state'"), findsOneWidget);
      expect(find.text('tap-prod status'), findsNothing);

      // 關閉紀錄，再測重送遇到 409 confirmation_changed（已取消未執行，直接清除紀錄並解鎖）與 503 failed（保留紀錄清除重試鈕）。
      await tester.ensureVisible(find.text('关闭记录'));
      await tester.tap(find.text('关闭记录'));
      await tester.pumpAndSettle();

      postMode = 'lost';
      await tester.ensureVisible(find.text('停止…'));
      await tester.tap(find.text('停止…'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 650));
      await tester.ensureVisible(find.text('停止执行内核').last);
      await tester.tap(find.text('停止执行内核').last);
      await tester.pumpAndSettle();

      postMode = 'retry_cancelled';
      await tester.ensureVisible(find.text('重新提交'));
      await tester.tap(find.text('重新提交'));
      await tester.pumpAndSettle();
      expect(find.text('此请求已取消，未执行。'), findsOneWidget);
      expect(find.text('重新提交'), findsNothing);
      expect(find.text('停止…'), findsOneWidget);
      expect(controller.prefs.serviceLifecycleRecord('https://core.example/api/v1|b1'), isNull);

      postMode = 'lost';
      await tester.ensureVisible(find.text('停止…'));
      await tester.tap(find.text('停止…'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 650));
      await tester.ensureVisible(find.text('停止执行内核').last);
      await tester.tap(find.text('停止执行内核').last);
      await tester.pumpAndSettle();

      postMode = 'retry_failed';
      await tester.ensureVisible(find.text('重新提交'));
      await tester.tap(find.text('重新提交'));
      await tester.pumpAndSettle();
      expect(find.textContaining('执行内核状态未变动'), findsOneWidget);
      expect(find.text('重新提交'), findsNothing);
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      workspace.dispose();
    }
  });

  testWidgets('後端 startCommand 與系統級 root 註記、側欄與 Prefs 同鍵重整／子路徑鎖定與重開自動解鎖', (tester) async {
    const root = Server(id: 'b1', name: '生产机', address: 'https://core.example', token: 't');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    var provideStartCommand = true;
    late _WebCoreApi webApi;
    webApi = _WebCoreApi('https://core.example', '/tap/api/v1', (method, path, body) {
      if (path == '/info') {
        return {
          'backendId': 'b1',
          'host': 'linux-prod',
          'user': {'name': 'root', 'root': true},
          'bootedAt': 1796700000000,
          'capabilities': {'coreServiceStop': true, 'coreServiceUninstall': true},
        };
      }
      if (path == '/system/update') return _defaultUpdateStatus();
      if (method == 'GET' && path == '/system/service/impact?action=stop') {
        return {
          'backendId': 'b1',
          'instance': 'tap-prod',
          'action': 'stop',
          'runningSessions': 1,
          'heldSessions': 1,
          'unheldSessions': 0,
          'retainData': true,
          'confirmationId': 'conf-s3-1',
          'expiresAt': 1796715090000,
          if (provideStartCommand) 'startCommand': 'sudo systemctl start tap-prod.service',
        };
      }
      if (method == 'POST' && path == '/system/service/stop') {
        return {
          'operationId': 'op-s3-1',
          'state': 'accepted',
          'action': 'stop',
          'recovery': 'ssh',
          'unit': 'tap-prod-maint-s31.service',
          if (provideStartCommand) 'startCommand': 'sudo systemctl start tap-prod.service',
          'receiptCommand': "sudo cat -- '/var/lib/tap-code/service-operations/s31/state'",
          'journalCommand': 'sudo journalctl -u tap-prod-maint-s31.service',
          'statusCommand': 'sudo systemctl status tap-prod-maint-s31.service',
        };
      }
      return {};
    });
    final rootSpace = _CustomSpace(root, webApi);
    final workspace = _CustomWorkspace(servers, rootSpace);
    final prefs = Prefs.memory();
    final controller = SettingsController(workspace: workspace, prefs: prefs, servers: servers, touch: true);
    final feed = updateFeedOf(webApi, backendId: root.id);
    feed.applyPush({
      'available': true,
      'version': '0.9.5',
      'latest': {'version': '0.9.6', 'newer': true, 'size': 4 * 1024 * 1024},
      'download': {'state': 'idle'},
      'migrate': false,
    });
    try {
      await phone(tester);
      // 1. 新後端帶 startCommand 時照原樣顯示（含 sudo）；不額外註記 root。
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: SettingsScope(
            controller: controller,
            child: SingleChildScrollView(
              child: UpdatePage(
                webAppOverride: true,
                pageUriOverride: Uri.parse('https://core.example/tap/'),
                webOriginApi: (_, _, _) => webApi,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await openCoreTab(tester);
      await tester.ensureVisible(find.text('停止…'));
      await tester.tap(find.text('停止…'));
      await tester.pumpAndSettle();
      expect(find.text('sudo systemctl start tap-prod.service'), findsOneWidget);
      expect(find.textContaining('需以 root 执行'), findsNothing);

      // 取消，改測舊後端缺 startCommand 且 user.root == true：統一退回 sudo systemctl start。
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      provideStartCommand = false;
      await tester.ensureVisible(find.text('停止…'));
      await tester.tap(find.text('停止…'));
      await tester.pumpAndSettle();
      expect(find.text('sudo systemctl start tap-prod.service'), findsOneWidget);
      expect(find.text('tap-prod start'), findsNothing);
      expect(find.textContaining('需以 root 执行'), findsNothing);

      // 提交 202 後寫入子路徑鍵 `https://core.example/tap/api/v1|b1`。
      await tester.pump(const Duration(milliseconds: 650));
      await tester.ensureVisible(find.text('停止执行内核').last);
      await tester.tap(find.text('停止执行内核').last);
      await tester.pumpAndSettle();
      expect(prefs.serviceLifecycleRecord('https://core.example/tap/api/v1|b1'), isNotNull);

      // 2. 不掛載 UpdatePage（模擬重新整理頁面且部署在子路徑 /tap/），僅掛載側欄 UpdateNotice：
      // 必須直接從 Prefs 同鍵讀到鎖定狀態。
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: UpdateNotice(
            feed: feed,
            sessions: const [],
            now: 1796700000000,
            onOpen: () {},
            prefs: prefs,
            bootedAt: 1796700000000,
            webAppOverride: true,
            pageUriOverride: Uri.parse('https://core.example/tap/'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('已提交停止或卸载，暂停更新'), findsOneWidget);

      // 3. 執行內核重開（bootedAt 改變），不必打開設定頁，側欄直接解除鎖定並自動清除 Prefs 舊紀錄。
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: UpdateNotice(
            feed: feed,
            sessions: const [],
            now: 1796700000000,
            onOpen: () {},
            prefs: prefs,
            bootedAt: 1796700999000,
            webAppOverride: true,
            pageUriOverride: Uri.parse('https://core.example/tap/'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('部署包 0.9.6 可更新'), findsOneWidget);
      expect(prefs.serviceLifecycleRecord('https://core.example/tap/api/v1|b1'), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      workspace.dispose();
    }
  });

  testWidgets('頁面開啟期間核心自行重開未重讀時，送出停止紀錄採用剛核對的 bootedAt 不誤清', (tester) async {
    const root = Server(id: 'b1', name: '生产机', address: 'https://core.example', token: 't');
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    var currentBootedAt = 1796700001000;
    late _WebCoreApi webApi;
    webApi = _WebCoreApi('https://core.example', '/api/v1', (method, path, body) {
      if (path == '/info') {
        return {
          'backendId': 'b1',
          'host': 'linux-prod',
          'user': {'name': 'root', 'root': true},
          'bootedAt': currentBootedAt,
          'capabilities': {'coreServiceStop': true, 'coreServiceUninstall': true},
        };
      }
      if (path == '/system/update') return _defaultUpdateStatus();
      if (method == 'GET' && path == '/system/service/impact?action=stop') {
        return {
          'backendId': 'b1',
          'instance': 'tap-prod',
          'action': 'stop',
          'runningSessions': 1,
          'heldSessions': 1,
          'unheldSessions': 0,
          'retainData': true,
          'confirmationId': 'conf-s4-1',
          'expiresAt': 1796715090000,
          'startCommand': 'sudo systemctl start tap-prod.service',
        };
      }
      if (method == 'POST' && path == '/system/service/stop') {
        return {
          'operationId': 'op-s4-1',
          'state': 'accepted',
          'action': 'stop',
          'recovery': 'ssh',
          'unit': 'tap-prod-maint-s41.service',
          'startCommand': 'sudo systemctl start tap-prod.service',
          'receiptCommand': "sudo cat -- '/var/lib/tap-code/service-operations/s41/state'",
          'journalCommand': 'sudo journalctl -u tap-prod-maint-s41.service',
          'statusCommand': 'sudo systemctl status tap-prod-maint-s41.service',
        };
      }
      return {};
    });
    final rootSpace = _CustomSpace(root, webApi);
    final workspace = _CustomWorkspace(servers, rootSpace);
    final prefs = Prefs.memory();
    final controller = SettingsController(workspace: workspace, prefs: prefs, servers: servers, touch: true);
    final feed = updateFeedOf(webApi, backendId: root.id);
    feed.applyPush({
      'available': true,
      'version': '0.9.5',
      'latest': {'version': '0.9.6', 'newer': true, 'size': 4 * 1024 * 1024},
      'download': {'state': 'idle'},
      'migrate': false,
    });
    Widget buildTree(int noticeBootedAt) => MaterialApp(
      builder: (_, child) => TapThemeScope(brightness: Brightness.light, child: child!),
      home: SettingsScope(
        controller: controller,
        child: SingleChildScrollView(
          child: Column(
            children: [
              UpdateNotice(
                feed: feed,
                sessions: const [],
                now: 1796700000000,
                onOpen: () {},
                prefs: prefs,
                bootedAt: noticeBootedAt,
                webAppOverride: true,
                pageUriOverride: Uri.parse('https://core.example/'),
              ),
              UpdatePage(
                webAppOverride: true,
                pageUriOverride: Uri.parse('https://core.example/'),
                webOriginApi: (_, _, _) => webApi,
              ),
            ],
          ),
        ),
      ),
    );
    try {
      await phone(tester);
      // 1. 首次載入頁面時 bootedAt 為 1796700001000。
      await tester.pumpWidget(buildTree(currentBootedAt));
      await tester.pumpAndSettle();
      await openCoreTab(tester);

      // 2. 頁面保持開啟未重讀，期間執行內核自行重開，/info 改回 1796700002000，側欄亦同步到新值。
      currentBootedAt = 1796700002000;
      await tester.pumpWidget(buildTree(currentBootedAt));
      await tester.pumpAndSettle();

      // 3. 使用者接著按停止並收到 202：紀錄必須採用剛核對的 1796700002000，而非舊快照 1796700001000。
      await tester.ensureVisible(find.text('停止…'));
      await tester.tap(find.text('停止…'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 650));
      await tester.ensureVisible(find.text('停止执行内核').last);
      await tester.tap(find.text('停止执行内核').last);
      await tester.pumpAndSettle();

      final saved = prefs.serviceLifecycleRecord('https://core.example/api/v1|b1');
      expect(saved, isNotNull);
      expect(saved!['bootedAtBefore'], 1796700002000);
      expect(find.text('已提交停止请求，请通过 SSH 确认结果'), findsOneWidget);
      expect(find.text('已提交停止或卸载，暂停更新'), findsOneWidget);
      expect(find.text('sudo systemctl start tap-prod.service'), findsOneWidget);

      // 4. 點「重新检查状态」讀回相同 bootedAt（2000），紀錄卡與側欄鎖定皆不可被誤清。
      await tester.ensureVisible(find.text('重新检查状态'));
      await tester.tap(find.text('重新检查状态'));
      await tester.pumpAndSettle();
      expect(find.text('已提交停止请求，请通过 SSH 确认结果'), findsOneWidget);
      expect(find.text('停止…'), findsNothing);
      expect(find.text('已提交停止或卸载，暂停更新'), findsOneWidget);

      // 5. 之後真正重開（bootedAt 變為 3000）重讀狀態，這才自動清除紀錄並解鎖。
      currentBootedAt = 1796700003000;
      await tester.ensureVisible(find.text('重新检查状态'));
      await tester.tap(find.text('重新检查状态'));
      await tester.pumpAndSettle();
      expect(find.text('已提交停止请求，请通过 SSH 确认结果'), findsNothing);
      expect(find.text('停止…'), findsOneWidget);
      expect(prefs.serviceLifecycleRecord('https://core.example/api/v1|b1'), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      workspace.dispose();
    }
  });
}
