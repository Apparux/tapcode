// Windows 用戶端的「本机执行内核」入口：只在 Mac 與 Windows 桌面版出現（網頁、iPhone、Android 沒有），Windows 的說法寫
// 「此电脑」、防火牆寫 Windows 防火墙，從登錄頁安裝完成後直接連線。截圖照 TAP_WINDOWS_LOCAL_SHOTS 存到那個資料夾（不進倉庫，
// 要加 --update-goldens 才寫檔）。
import 'dart:io';

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:tap_code/logic/local_service_windows.dart';
import 'package:tap_code/pages/local_service.dart';
import 'package:tap_code/pages/login.dart';
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/pages/settings/update_page.dart';
import 'package:tap_code/platform/local_service.dart';
import 'package:tap_code/state/hosted_web_lease.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/theme/theme.dart';

import 'login_test.dart' show wrap;
import 'settings_test.dart' show FakeWorkspace, tapText;

/// 假的 Windows 後端：記下動作並照動作改狀態（同 lib/platform/local_service_windows.dart 回傳的欄位）。
class _FakeWindows implements WindowsLocalBackend {
  _FakeWindows({this.installed = false, this.running = false, this.address = '127.0.0.1:3001'});
  bool installed;
  bool running;
  String address;
  final calls = <String>[];

  @override
  Future<Map<String, Object?>> run(
    String action, {
    bool preview = false,
    String? channel,
    String? address,
    String? devRepo,
    String? devToken,
  }) async {
    calls.add(action);
    switch (action) {
      case 'install':
        installed = running = true;
      case 'stop':
        running = false;
      case 'start' || 'restart':
        running = true;
      case 'uninstall':
        installed = running = false;
      case 'configureListen':
        this.address = address ?? this.address;
      case 'fail':
        throw const WindowsLocalServiceFailure('监听地址 127.0.0.1:3001 已被其他程序占用，tap-code 未能启动。');
    }
    return {
      'installed': installed,
      'running': running,
      'version': installed ? '573' : '',
      'address': this.address,
      'canInstall': true,
      'lanAddresses': const ['192.168.1.20'],
      'lanInterfaces': const {'192.168.1.20': '以太网'},
      'serviceMode': installed ? 'logonTask' : 'none',
      if (installed) 'managedUninstall': true,
      if (action == 'login') ...{'address': 'http://127.0.0.1:3001', 'credential': 'secret'},
    };
  }
}

Future<void> _desktop(WidgetTester tester) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 860);
  addTearDown(tester.view.reset);
}

void _windows(_FakeWindows backend) {
  debugDefaultTargetPlatformOverride = TargetPlatform.windows;
  debugWindowsLocalBackend = backend;
  addTearDown(() {
    debugDefaultTargetPlatformOverride = null;
    debugWindowsLocalBackend = null;
  });
}

String? get _shots => Platform.environment['TAP_WINDOWS_LOCAL_SHOTS'];

/// 「版本与更新」切到「执行内核」標籤頁。
Future<void> openCoreTab(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('update-tab:core')));
  await tester.pumpAndSettle();
}

void main() {
  test('只有 Mac 與 Windows 桌面版能管理本機執行內核', () {
    for (final platform in TargetPlatform.values) {
      expect(
        localServiceSupported(web: false, platform: platform),
        platform == TargetPlatform.macOS || platform == TargetPlatform.windows,
        reason: platform.name,
      );
      expect(localServiceSupported(web: true, platform: platform), isFalse, reason: 'web ${platform.name}');
    }
    expect(localServiceHostLabel(TargetPlatform.windows), '此电脑');
    expect(localServiceHostLabel(TargetPlatform.macOS), '此 Mac');
    expect(localServiceConnectsAfterInstall(TargetPlatform.windows), isTrue);
    expect(localServiceConnectsAfterInstall(TargetPlatform.macOS), isFalse);
  });

  for (final tone in Brightness.values) {
    testWidgets('Windows 登录页显示本机执行内核入口（电脑，${tone.name}）', (tester) async {
      final backend = _FakeWindows();
      _windows(backend);
      await _desktop(tester);
      await tester.pumpWidget(wrap(LoginPage(onConnect: (_, _) {}), tone));
      await tester.pumpAndSettle();
      expect(find.text('本机执行内核'), findsOneWidget);
      expect(find.text('在本机安装或管理执行内核'), findsOneWidget);
      expect(find.textContaining('在此 Mac'), findsNothing);
      if (_shots case final directory?) {
        await expectLater(find.byType(LoginPage), matchesGoldenFile('$directory/login-desktop-${tone.name}.png'));
      }
      await tapText(tester, '本机执行内核');
      expect(backend.calls, ['status']);
      expect(find.text('未安装'), findsOneWidget);
      expect(find.text('安装内核'), findsOneWidget);
      expect(find.text('安装至当前用户，无需管理员权限。'), findsOneWidget);
      if (_shots case final directory?) {
        await expectLater(
          find.byType(Navigator).first,
          matchesGoldenFile('$directory/install-desktop-${tone.name}.png'),
        );
      }
    });
  }

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android, TargetPlatform.linux]) {
    testWidgets('${platform.name} 登录页不显示本机执行内核入口', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await _desktop(tester);
      await tester.pumpWidget(wrap(LoginPage(onConnect: (_, _) {}), Brightness.light));
      await tester.pumpAndSettle();
      expect(find.text('本机执行内核'), findsNothing);
    });
  }

  testWidgets('Windows 从登录页安装完成后直接连接本机执行内核', (tester) async {
    final backend = _FakeWindows();
    _windows(backend);
    await _desktop(tester);
    await tester.pumpWidget(wrap(LocalServicePanel(onConnect: (_) {}), Brightness.light));
    await tester.pumpAndSettle();
    await tapText(tester, '安装内核');
    // 安裝完成就接著建登入憑據並連線（測試環境沒有真的執行內核，連線那一步失敗並重讀狀態顯示原因）。
    expect(backend.calls.take(3).toList(), ['status', 'install', 'login']);
  });

  testWidgets('Mac 安装完成后仍由用户点击连接；设置页内嵌的面板不自动连接', (tester) async {
    final backend = _FakeWindows();
    _windows(backend);
    await _desktop(tester);
    await tester.pumpWidget(wrap(LocalServicePanel(onConnect: (_) {}, connectAfterInstall: false), Brightness.light));
    await tester.pumpAndSettle();
    await tapText(tester, '安装内核');
    expect(backend.calls, ['status', 'install']);
    expect(find.text('连接本机执行内核'), findsOneWidget);

    final embedded = _FakeWindows();
    debugWindowsLocalBackend = embedded;
    await tester.pumpWidget(wrap(const LocalServicePanel(key: ValueKey('embedded'), embedded: true), Brightness.light));
    await tester.pumpAndSettle();
    await tapText(tester, '安装内核');
    expect(embedded.calls, ['status', 'install']);
  });

  testWidgets('Windows 本机操作失败时显示原因', (tester) async {
    final backend = _FakeWindows(installed: true);
    _windows(backend);
    debugWindowsLocalBackend = _FailingStart(backend);
    await _desktop(tester);
    await tester.pumpWidget(wrap(const LocalServicePanel(), Brightness.light));
    await tester.pumpAndSettle();
    await tapText(tester, '启动内核');
    expect(find.text('监听地址 127.0.0.1:3001 已被其他程序占用，tap-code 未能启动。'), findsOneWidget);
  });

  for (final tone in Brightness.values) {
    testWidgets('本机执行内核运行中时显示客户端提供网页端的状态，状态改变即时更新（电脑，${tone.name}）', (tester) async {
      final lease = _CountingLease();
      await HostedWebLeaseManager.debugReset(lease);
      addTearDown(HostedWebLeaseManager.debugReset);
      lease.debugStatus = const HostedWebLeaseStatus(HostedWebLeasePhase.serving);
      final backend = _FakeWindows(installed: true);
      _windows(backend);
      await _desktop(tester);
      await tester.pumpWidget(wrap(const LocalServicePanel(), tone));
      await tester.pumpAndSettle();
      // 內核未運行時沒有網頁端這一行；啟動之後出現，且操作完立即重試租約，不必等下一次排定的重試。
      expect(find.text('网页端'), findsNothing);
      await tapText(tester, '启动内核');
      expect(lease.retries, 1);
      expect(find.text('网页端'), findsOneWidget);
      expect(find.text('已提供，关闭客户端后停止'), findsOneWidget);

      lease.debugStatus = const HostedWebLeaseStatus(
        HostedWebLeasePhase.stopped,
        code: 'bundle_incompatible',
        message: '客户端附带的网页端需要更新版本的执行内核，请更新执行内核',
      );
      await tester.pump();
      expect(find.text('未提供：客户端附带的网页端需要更新版本的执行内核，请更新执行内核'), findsOneWidget);
      if (_shots case final directory?) {
        await expectLater(
          find.byType(LocalServicePanel),
          matchesGoldenFile('$directory/lease-status-${tone.name}.png'),
        );
      }

      // 沒有隨附網頁端時（狀態為空）不顯示這一行。
      lease.debugStatus = null;
      await tester.pump();
      expect(find.text('网页端'), findsNothing);
    });
  }

  for (final tone in Brightness.values) {
    testWidgets('Windows 设置的执行内核页管理此电脑（电脑，${tone.name}）', (tester) async {
      const root = Server(id: 'b1', name: '服务器 A', address: 'http://fake', token: 'fixture');
      final servers = Servers(MemoryStore([root]));
      await servers.load();
      final space = FakeWorkspace(servers);
      final controller = SettingsController(workspace: space, prefs: Prefs.memory(), servers: servers, touch: false);
      final backend = _FakeWindows(installed: true, running: true, address: '0.0.0.0:3001');
      _windows(backend);
      await _desktop(tester);
      try {
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            builder: (_, child) => TapThemeScope(brightness: tone, child: child!),
            home: SettingsScope(
              controller: controller,
              child: const SingleChildScrollView(child: UpdatePage()),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await openCoreTab(tester);
        await tester.tap(find.bySemanticsLabel(RegExp('选择管理目标：')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('本机执行内核').last);
        await tester.pumpAndSettle();
        expect(backend.calls, ['status']);
        expect(find.textContaining('此电脑'), findsOneWidget);
        expect(find.textContaining('离线可用'), findsOneWidget);
        expect(find.text('停止内核'), findsOneWidget);
        expect(find.text('更新内核'), findsOneWidget);
        expect(find.text('卸载内核'), findsOneWidget);
        expect(find.textContaining('Windows 防火墙'), findsOneWidget);
        expect(
          find.descendant(of: find.byType(LocalServicePanel), matching: find.textContaining('macOS')),
          findsNothing,
        );
        if (_shots case final directory?) {
          await expectLater(find.byType(UpdatePage), matchesGoldenFile('$directory/settings-desktop-${tone.name}.png'));
        }
      } finally {
        await tester.pumpWidget(const SizedBox());
        controller.dispose();
        space.dispose();
      }
    });
  }
}

/// 記下 retryNow 次數的租約管理（不開真的連線）。
class _CountingLease extends HostedWebLeaseManager {
  var retries = 0;

  @override
  void retryNow() => retries++;
}

/// 啟動時回傳失敗的後端。
class _FailingStart implements WindowsLocalBackend {
  _FailingStart(this.inner);
  final _FakeWindows inner;

  @override
  Future<Map<String, Object?>> run(
    String action, {
    bool preview = false,
    String? channel,
    String? address,
    String? devRepo,
    String? devToken,
  }) => inner.run(
    action == 'start' ? 'fail' : action,
    preview: preview,
    channel: channel,
    address: address,
    devRepo: devRepo,
    devToken: devToken,
  );
}
