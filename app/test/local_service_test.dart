import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show EditableText, Navigator, SizedBox;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/local_service.dart';
import 'package:tap_code/pages/local_service.dart';
import 'package:tap_code/pages/settings/qr_code.dart';
import 'package:tap_code/platform/local_service.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/service_manager.dart';

import 'login_test.dart' show phone, wrap;
import 'settings_test.dart' show tapText;

void main() {
  for (final desktop in [true, false]) {
    for (final tone in Brightness.values) {
      testWidgets('旧版托管服务需明确确认迁移（${desktop ? '桌面' : '手机'}，${tone.name}）', (tester) async {
        const channel = MethodChannel('tap-code/local-service');
        var legacy = true;
        final calls = <String>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          if (call.method == 'migrate') legacy = false;
          return {
            'installed': true,
            'running': true,
            'serviceMode': legacy ? 'app' : 'launchAgent',
            'canMigrate': legacy,
            'version': '0.4.9',
            'address': '127.0.0.1:3001',
          };
        });
        addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(390, 844);
        addTearDown(tester.view.reset);
        await tester.pumpWidget(wrap(const LocalServicePanel(), tone));
        await tester.pumpAndSettle();
        await tapText(tester, '迁移至 LaunchAgent');
        expect(find.textContaining('设置、数据与受保管程序托管的会话会保留'), findsOneWidget);
        expect(calls, ['status']);
        if (Platform.environment['TAP_MANAGER_SHOTS'] case final directory?) {
          await expectLater(
            find.byType(Navigator),
            matchesGoldenFile('$directory/${desktop ? 'desktop' : 'phone'}-${tone.name}.png'),
          );
        }
        await tapText(tester, '取消');
        expect(calls, ['status']);
        await tapText(tester, '迁移至 LaunchAgent');
        await tapText(tester, '确认迁移');
        expect(calls, ['status', 'migrate']);
        expect(find.text('迁移至 LaunchAgent'), findsNothing);
        expect(find.text('已迁移至当前用户的 LaunchAgent'), findsOneWidget);
      });
    }
  }

  // 還由旧版托管应用代管時，「更新内核」的確認寫明有新版本時先遷移；做完照部署腳本寫的結果顯示「登录时打开」的提醒。
  // 截圖照 TAP_MANAGER_SHOTS 存到那個資料夾（不進倉庫）。
  for (final desktop in [true, false]) {
    for (final tone in Brightness.values) {
      testWidgets('旧版托管时更新内核写明先迁移，完成后显示登录项提醒（${desktop ? '桌面' : '手机'}，${tone.name}）', (tester) async {
        const channel = MethodChannel('tap-code/local-service');
        var legacy = true;
        final calls = <String>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          final update = call.method == 'update';
          if (update) legacy = false;
          return {
            'installed': true,
            'running': true,
            'serviceMode': legacy ? 'app' : 'launchAgent',
            'canMigrate': legacy,
            'version': update ? '201' : '200',
            'address': '127.0.0.1:3001',
            // 原生那邊只交部署腳本的結果那一行（與移除時的提醒）。
            if (update)
              'note':
                  '已迁移到系统服务，请使用「Tap-Code 客户端」维护。旧版托管应用已移至废纸篓，其访问凭据与应用数据已清除。'
                  '如曾开启旧版托管应用的「登录时打开」，请在「系统设置 → 通用 → 登录项与扩展」中移除 Tap-Code。',
          };
        });
        addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(390, 844);
        addTearDown(tester.view.reset);
        await tester.pumpWidget(wrap(const LocalServicePanel(), tone));
        await tester.pumpAndSettle();
        Future<void> capture(String name) async {
          if (Platform.environment['TAP_MANAGER_SHOTS'] case final directory?) {
            await expectLater(
              find.byType(Navigator),
              matchesGoldenFile('$directory/$name-${desktop ? 'desktop' : 'phone'}-${tone.name}.png'),
            );
          }
        }

        await tapText(tester, '更新内核');
        expect(find.text(localUpdateMigrateText), findsOneWidget);
        await capture('update-migrate');
        await tapText(tester, '确认更新');
        expect(calls, ['status', 'update']);
        expect(find.text(localUpdateMigratedText), findsOneWidget);
        expect(
          find.text('旧版托管应用已移至废纸篓，其访问凭据与应用数据已清除。如曾开启旧版托管应用的「登录时打开」，请在「系统设置 → 通用 → 登录项与扩展」中移除 Tap-Code。'),
          findsOneWidget,
        );
        expect(find.text('迁移至 LaunchAgent'), findsNothing);
        await capture('update-migrated');
        // 已遷移的部署：確認照舊，不寫遷移。
        await tapText(tester, '更新内核');
        expect(find.text(localUpdateMigrateText), findsNothing);
        expect(find.textContaining('执行内核可能重启'), findsOneWidget);
      });
    }
  }

  testWidgets('不需伺服器連線即可安裝、停止、更新、啟動、重啟與保留資料卸載', (tester) async {
    const channel = MethodChannel('tap-code/local-service');
    final calls = <MethodCall>[];
    var installed = false;
    var running = false;
    var version = '1';
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'install':
          installed = running = true;
        case 'stop':
          running = false;
        case 'update':
          version = '2';
        case 'start' || 'restart':
          running = true;
        case 'uninstall':
          installed = running = false;
      }
      return {
        'installed': installed,
        'running': running,
        'version': version,
        'address': '127.0.0.1:3001',
        'canInstall': true,
        if (installed || call.method == 'uninstall') 'managedUninstall': true,
      };
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    await phone(tester);
    await tester.pumpWidget(wrap(const LocalServicePanel(), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.text('未安装'), findsOneWidget);
    await tapText(tester, '预览版');
    await tapText(tester, '安装内核');
    expect(calls.last.arguments, {'preview': true});
    expect(find.text('运行中'), findsOneWidget);

    await tapText(tester, '停止内核');
    expect(calls.last.method, 'install');
    expect(find.text('更新内核'), findsNothing);
    // 點擊確認鍵還在防連點期間，不得直接停止。
    await tester.tap(find.text('确认停止'));
    await tester.pump();
    expect(calls.last.method, 'install');
    await tapText(tester, '取消');
    await tapText(tester, '停止内核');
    await tester.pump(const Duration(milliseconds: 650));
    await tapText(tester, '确认停止');
    expect(find.text('已停止'), findsOneWidget);
    await tapText(tester, '更新内核');
    expect(calls.last.method, 'stop');
    await tapText(tester, '确认更新');
    expect(find.text('2'), findsOneWidget);
    await tapText(tester, '启动内核');
    await tapText(tester, '重启内核');
    await tapText(tester, '确认重启');
    expect(calls.last.method, 'restart');

    expect(find.text('移除执行内核与部署设置，保留会话记录与数据'), findsOneWidget);
    await tapText(tester, '卸载内核');
    expect(find.textContaining('会话记录、访问凭据与自定义插件、主题将保留；部署设置将移除，重新安装时需重新指定。'), findsOneWidget);
    expect(calls.last.method, 'restart');
    await tester.pump(const Duration(milliseconds: 650));
    await tapText(tester, '确认卸载');
    expect(calls.last.method, LocalServiceAction.uninstall.name);
    expect(calls.last.arguments, isNull);
    expect(find.text('未安装'), findsOneWidget);
    expect(find.text('已卸载本机执行内核；会话记录、访问凭据与自定义插件、主题已保留，部署设置已移除'), findsOneWidget);
  });

  testWidgets('本机卸载失败时显示引擎返回的错误原因（如缺少 python3）', (tester) async {
    const channel = MethodChannel('tap-code/local-service');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'uninstall') {
        throw PlatformException(code: 'local-service', message: '卸载失败（退出码 1）：请先安装 python3（Xcode Command Line Tools）。');
      }
      return {'installed': true, 'running': true, 'version': '0.9.5', 'address': '127.0.0.1:3001', 'canInstall': true};
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    await phone(tester);
    await tester.pumpWidget(wrap(const LocalServicePanel(), Brightness.light));
    await tester.pumpAndSettle();

    await tapText(tester, '卸载内核');
    await tester.pump(const Duration(milliseconds: 650));
    await tapText(tester, '确认卸载');
    expect(find.text('卸载失败（退出码 1）：请先安装 python3（Xcode Command Line Tools）。'), findsOneWidget);
    expect(find.text('运行中'), findsOneWidget);
  });

  testWidgets('本机卸载文案依新旧引擎写实，未知时用中性说法', (tester) async {
    const channel = MethodChannel('tap-code/local-service');
    Future<void> runCase({
      required bool? statusManaged,
      required bool? uninstallManaged,
      required String expectedEntry,
      required String expectedConfirm,
      required String expectedCompleted,
      required bool forbidDeployConfigMention,
    }) async {
      var installed = true;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'uninstall') {
          installed = false;
          return {
            'installed': false,
            'running': false,
            'version': '',
            'address': '127.0.0.1:3001',
            'canInstall': true,
            'managedUninstall': ?uninstallManaged,
          };
        }
        return {
          'installed': installed,
          'running': installed,
          'version': '0.9.5',
          'address': '127.0.0.1:3001',
          'canInstall': true,
          if (installed && statusManaged != null) 'managedUninstall': statusManaged,
        };
      });
      await phone(tester);
      await tester.pumpWidget(wrap(const LocalServicePanel(), Brightness.light));
      await tester.pumpAndSettle();

      expect(find.text(expectedEntry), findsOneWidget);
      if (forbidDeployConfigMention) {
        expect(find.textContaining('部署设置'), findsNothing);
      }

      await tapText(tester, '卸载内核');
      expect(find.text(expectedConfirm), findsOneWidget);
      if (forbidDeployConfigMention) {
        expect(find.textContaining('部署设置'), findsNothing);
      }
      if (statusManaged == false) {
        expect(find.textContaining('部署设置将移除'), findsNothing);
      }

      await tester.pump(const Duration(milliseconds: 650));
      await tapText(tester, '确认卸载');
      expect(find.text('未安装'), findsOneWidget);
      expect(find.text(expectedCompleted), findsOneWidget);
      if (forbidDeployConfigMention) {
        expect(find.textContaining('部署设置'), findsNothing);
      }
      if ((uninstallManaged ?? statusManaged) == false) {
        expect(find.textContaining('部署设置已移除'), findsNothing);
      }

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }

    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    // 新引擎（managedUninstall: true）：部署設定會移除。
    await runCase(
      statusManaged: true,
      uninstallManaged: true,
      expectedEntry: '移除执行内核与部署设置，保留会话记录与数据',
      expectedConfirm: '卸载将停止本机执行内核并结束该内核的所有运行中会话。会话记录、访问凭据与自定义插件、主题将保留；部署设置将移除，重新安装时需重新指定。',
      expectedCompleted: '已卸载本机执行内核；会话记录、访问凭据与自定义插件、主题已保留，部署设置已移除',
      forbidDeployConfigMention: false,
    );

    // 舊引擎（managedUninstall: false）：部署設定（server.env）會保留。
    await runCase(
      statusManaged: false,
      uninstallManaged: false,
      expectedEntry: '移除执行内核，保留会话记录、部署设置与数据',
      expectedConfirm: '卸载将停止本机执行内核并结束该内核的所有运行中会话。会话记录、访问凭据、部署设置与自定义插件、主题将保留。',
      expectedCompleted: '已卸载本机执行内核；会话记录、访问凭据、部署设置与自定义插件、主题已保留',
      forbidDeployConfigMention: false,
    );

    // 未知（欄位缺省）：不提部署設定的中性說法。
    await runCase(
      statusManaged: null,
      uninstallManaged: null,
      expectedEntry: '移除执行内核，保留会话记录与数据',
      expectedConfirm: '卸载将停止本机执行内核并结束该内核的所有运行中会话。会话记录、访问凭据与自定义插件、主题将保留。',
      expectedCompleted: '已卸载本机执行内核；会话记录、访问凭据与自定义插件、主题已保留',
      forbidDeployConfigMention: true,
    );

    // 卸載回傳的實際引擎優先於卸載前快照（例如面板開啟期間外部已更新工具）。
    await runCase(
      statusManaged: false,
      uninstallManaged: true,
      expectedEntry: '移除执行内核，保留会话记录、部署设置与数据',
      expectedConfirm: '卸载将停止本机执行内核并结束该内核的所有运行中会话。会话记录、访问凭据、部署设置与自定义插件、主题将保留。',
      expectedCompleted: '已卸载本机执行内核；会话记录、访问凭据与自定义插件、主题已保留，部署设置已移除',
      forbidDeployConfigMention: false,
    );
  });

  for (final tone in Brightness.values) {
    testWidgets('允许局域网浏览器访问：地址选择、格式校验、明文风险确认、二维码与关闭恢复（桌面，${tone.name}）', (tester) async {
      const channel = MethodChannel('tap-code/local-service');
      var currentAddress = '127.0.0.1:3001';
      final calls = <(String, Object?)>[];
      String? copiedText;

      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        calls.add((call.method, call.arguments));
        if (call.method == 'configureListen') {
          final args = call.arguments as Map<Object?, Object?>;
          currentAddress = args['address']! as String;
        }
        return {
          'installed': true,
          'running': true,
          'serviceMode': 'launchAgent',
          'version': '493',
          'address': currentAddress,
          'lanAddresses': ['192.168.1.20', '10.0.0.8'],
          'canInstall': true,
          'managedUninstall': true,
        };
      });
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copiedText = (call.arguments as Map<Object?, Object?>)['text'] as String?;
        }
        return null;
      });
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null);
      });

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 960);
      addTearDown(tester.view.reset);

      Future<void> capture(String name) async {
        if (Platform.environment['TAP_MANAGER_SHOTS'] case final directory?) {
          await expectLater(find.byType(Navigator), matchesGoldenFile('$directory/$name-desktop-${tone.name}.png'));
        }
      }

      await tester.pumpWidget(wrap(const LocalServicePanel(), tone));
      await tester.pumpAndSettle();

      // 預設關閉：無常駐琥珀提醒、無二維碼，防火牆說明不含「首次」。
      expect(find.text('允许局域网浏览器访问'), findsOneWidget);
      expect(find.text('默认关闭，仅本机可访问（127.0.0.1:3001）'), findsOneWidget);
      expect(find.textContaining('对外监听或更新执行内核后，macOS 防火墙可能询问'), findsOneWidget);
      expect(find.textContaining('首次对外监听'), findsNothing);
      expect(find.text(localLanActiveBannerText), findsNothing);
      expect(find.byType(QrCodeView), findsNothing);

      // 打開開關尚未套用時，副標寫明尚未開啟；先驗證自訂輸入格式錯誤不會彈出確認框。
      await tapText(tester, '允许局域网浏览器访问');
      expect(find.text('尚未开启，选择监听地址并确认后生效（当前仍为 127.0.0.1:3001）'), findsOneWidget);
      expect(find.text('默认关闭，仅本机可访问（127.0.0.1:3001）'), findsNothing);
      expect(find.text('所有网卡'), findsOneWidget);
      expect(find.text('本机局域网网卡 1'), findsOneWidget);
      expect(find.text('本机局域网网卡 2'), findsOneWidget);
      expect(find.text('192.168.1.20:3001'), findsOneWidget);
      expect(find.text('10.0.0.8:3001'), findsOneWidget);
      await tapText(tester, '自定义');
      await tester.ensureVisible(find.byType(EditableText));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), 'localhost:3001');
      await tester.pumpAndSettle();
      await tapText(tester, '开启局域网访问');
      expect(find.textContaining('格式有误'), findsOneWidget);
      expect(find.text('确认开启局域网浏览器访问'), findsNothing);
      await tester.enterText(find.byType(EditableText), '[fd00::1]:3001');
      await tester.pumpAndSettle();
      await tapText(tester, '开启局域网访问');
      expect(find.textContaining('仅支持 IPv4'), findsOneWidget);
      expect(find.text('确认开启局域网浏览器访问'), findsNothing);
      expect(calls.map((c) => c.$1), ['status']);

      // 切回所有網卡並將埠號改為 3080，拍攝設定表單截圖。
      await tapText(tester, '所有网卡');
      await tester.ensureVisible(find.byType(EditableText));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), '3080');
      await tester.pumpAndSettle();
      await capture('lan-options');

      // 點擊開啟 -> 進入明文風險確認框，拍攝確認框截圖。
      await tapText(tester, '开启局域网访问');
      expect(find.text('确认开启局域网浏览器访问'), findsOneWidget);
      expect(find.text('0.0.0.0:3080'), findsOneWidget);
      expect(find.textContaining('HTTP 明文传输'), findsOneWidget);
      expect(find.textContaining('不安全来源'), findsOneWidget);
      expect(find.textContaining('更换网络后仍然有效'), findsOneWidget);
      expect(find.textContaining('公共 Wi-Fi 与 VPN'), findsOneWidget);
      expect(find.textContaining('指定具体网卡地址'), findsOneWidget);
      expect(find.textContaining('tailscale serve --bg http://127.0.0.1:3080'), findsOneWidget);
      expect(find.textContaining('附近连接'), findsOneWidget);
      await capture('lan-confirm');

      // 先取消：確認尚未送出原生呼叫，草稿保留。
      await tapText(tester, '取消');
      expect(calls.map((c) => c.$1), ['status']);
      expect(find.text('开启局域网访问'), findsOneWidget);

      // 再次點擊開啟並確認套用。
      await tapText(tester, '开启局域网访问');
      await tapText(tester, '确认开启');
      expect(calls.last.$1, 'configureListen');
      expect(calls.last.$2, {'address': '0.0.0.0:3080'});

      // 開啟完成：常駐琥珀提醒、兩個手機瀏覽器網址、可複製與二維碼。
      expect(find.text(localLanActiveBannerText), findsOneWidget);
      expect(find.text('已更新监听地址并重启本机执行内核'), findsOneWidget);
      expect(find.text('http://192.168.1.20:3080'), findsOneWidget);
      expect(find.text('http://10.0.0.8:3080'), findsOneWidget);
      expect(find.text('手机与本机连接同一局域网后，可扫码或复制地址在浏览器打开。'), findsOneWidget);
      expect(find.byType(QrCodeView), findsOneWidget);
      await capture('lan-enabled');

      await tester.ensureVisible(find.text('复制').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('复制').first);
      await tester.pump();
      expect(copiedText, 'http://192.168.1.20:3080');
      expect(find.text('已复制'), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));

      // 關閉開關：恢復為 127.0.0.1:3080，常駐提醒與二維碼消失。
      await tapText(tester, '允许局域网浏览器访问');
      expect(calls.last.$1, 'configureListen');
      expect(calls.last.$2, {'address': '127.0.0.1:3080'});
      expect(find.text(localLanActiveBannerText), findsNothing);
      expect(find.byType(QrCodeView), findsNothing);
      expect(find.text('已关闭局域网浏览器访问并重启本机执行内核'), findsOneWidget);
    });
  }

  for (final desktop in [true, false]) {
    for (final tone in Brightness.values) {
      testWidgets('监听端口（含本机回环配对端口）被占用时显示原生错误原因并保留草稿（${desktop ? '桌面' : '手机'}，${tone.name}）', (tester) async {
        const channel = MethodChannel('tap-code/local-service');
        final calls = <(String, Object?)>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
          calls.add((call.method, call.arguments));
          if (call.method == 'configureListen') {
            throw PlatformException(
              code: 'local-service',
              message: '本机回环地址 127.0.0.1:3080 已被其他程序占用，无法应用 192.168.1.20:3080（本机客户端需通过 127.0.0.1:3080 连接执行内核）。请改用其他端口，或停止占用该端口的程序。',
            );
          }
          return {
            'installed': true,
            'running': true,
            'serviceMode': 'launchAgent',
            'version': '584',
            'address': '127.0.0.1:3001',
            'lanAddresses': ['192.168.1.20'],
            'lanInterfaces': {'192.168.1.20': 'en0'},
            'addressAvailable': true,
            'canInstall': true,
            'managedUninstall': true,
          };
        });
        addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(390, 844);
        addTearDown(tester.view.reset);

        await tester.pumpWidget(wrap(const LocalServicePanel(), tone));
        await tester.pumpAndSettle();

        await tapText(tester, '允许局域网浏览器访问');
        expect(find.text('本机局域网网卡（en0）'), findsOneWidget);
        await tapText(tester, '192.168.1.20:3001');
        await tester.ensureVisible(find.byType(EditableText));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(EditableText), '3080');
        await tester.pumpAndSettle();
        await tapText(tester, '开启局域网访问');
        await tapText(tester, '确认开启');
        expect(calls.map((c) => c.$1), ['status', 'configureListen', 'status']);
        expect(calls[1].$2, {'address': '192.168.1.20:3080'});
        expect(find.textContaining('本机回环地址 127.0.0.1:3080 已被其他程序占用'), findsOneWidget);
        expect(find.text(localLanActiveBannerText), findsNothing);
        expect(find.text('开启局域网访问'), findsOneWidget);

        if (Platform.environment['TAP_MANAGER_SHOTS'] case final directory?) {
          await expectLater(
            find.byType(Navigator),
            matchesGoldenFile('$directory/lan-port-taken-${desktop ? 'desktop' : 'phone'}-${tone.name}.png'),
          );
        }
      });
    }
  }

  for (final desktop in [true, false]) {
    for (final tone in Brightness.values) {
      testWidgets('指定网卡地址在网络变动后失效时隐藏启动内核并显示「改为仅本机」恢复启动（${desktop ? '桌面' : '手机'}，${tone.name}）', (tester) async {
        const channel = MethodChannel('tap-code/local-service');
        var currentAddress = '192.168.1.20:3005';
        var running = false;
        var available = false;
        final calls = <(String, Object?)>[];

        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
          calls.add((call.method, call.arguments));
          if (call.method == 'configureListen') {
            final args = call.arguments as Map<Object?, Object?>;
            currentAddress = args['address']! as String;
            running = true;
            available = true;
          }
          return {
            'installed': true,
            'running': running,
            'serviceMode': 'launchAgent',
            'version': '584',
            'address': currentAddress,
            'lanAddresses': ['10.0.0.8'],
            'lanInterfaces': {'10.0.0.8': 'en0'},
            'addressAvailable': available,
            'canInstall': true,
            'managedUninstall': true,
          };
        });
        addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(390, 844);
        addTearDown(tester.view.reset);

        await tester.pumpWidget(wrap(const LocalServicePanel(), tone));
        await tester.pumpAndSettle();

        expect(find.text('已停止'), findsOneWidget);
        // 原生實測 addressAvailable 為 false（EADDRNOTAVAIL 網卡失效）時，隱藏「启动内核」並顯示確定橫幅。
        expect(find.text('启动内核'), findsNothing);
        expect(find.text(localLanActiveBannerText), findsNothing);
        expect(find.text('当前监听的网卡地址（192.168.1.20）已不在本机可用网络中，执行内核无法启动。'), findsOneWidget);
        expect(find.text('改为仅本机'), findsOneWidget);
        expect(find.byType(QrCodeView), findsNothing);

        if (Platform.environment['TAP_MANAGER_SHOTS'] case final directory?) {
          await expectLater(
            find.byType(Navigator),
            matchesGoldenFile('$directory/lan-unavailable-${desktop ? 'desktop' : 'phone'}-${tone.name}.png'),
          );
        }

        await tapText(tester, '改为仅本机');
        expect(calls.last.$1, 'configureListen');
        expect(calls.last.$2, {'address': '127.0.0.1:3005'});
        expect(find.text('运行中'), findsOneWidget);
        expect(find.text('已关闭局域网浏览器访问并重启本机执行内核'), findsOneWidget);
        expect(find.textContaining('已不在本机可用网络中'), findsNothing);
      });
    }
  }

  testWidgets('更改监听端口且内核运行中时，核对 backendId 一致的已保存本机连接同步新端口，不误改 SSH 隧道服务器', (tester) async {
    const channel = MethodChannel('tap-code/local-service');
    var currentAddress = '127.0.0.1:3001';
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'configureListen') {
        final args = call.arguments as Map<Object?, Object?>;
        currentAddress = args['address']! as String;
      }
      return {
        'installed': true,
        'running': true,
        'serviceMode': 'launchAgent',
        'version': '493',
        'address': currentAddress,
        'lanAddresses': ['192.168.1.20'],
        'canInstall': true,
      };
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    const localServer = Server(
      id: 'local-b1',
      name: '本机',
      address: 'http://127.0.0.1:3001',
      token: 'local-tok',
      selected: true,
      routes: [ManualServerRoute(address: 'http://127.0.0.1:3001')],
    );
    const sshTunnelServer = Server(
      id: 'remote-ssh-b2',
      name: 'SSH 隧道远端',
      address: 'http://127.0.0.1:3001',
      token: 'ssh-tok',
      routes: [ManualServerRoute(address: 'http://127.0.0.1:3001')],
    );
    const otherLanServer = Server(id: 'other-lan-b3', name: '另一台', address: 'http://10.0.0.9:3001', token: 'lan-tok');
    final servers = Servers(MemoryStore([localServer, sshTunnelServer, otherLanServer]));
    await servers.load();
    addTearDown(servers.dispose);

    final probed = <(String, String)>[];
    await phone(tester);
    await tester.pumpWidget(
      wrap(
        LocalServicePanel(
          servers: servers,
          probeBackendId: (address, token) async {
            probed.add((address, token));
            if (address == 'http://127.0.0.1:3080' && token == 'local-tok') return 'local-b1';
            // 模擬本機 3080 埠對 SSH 隧道憑據回傳的仍是本機 backendId（或認證失敗），與 remote-ssh-b2 不符。
            return 'local-b1';
          },
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    await tapText(tester, '允许局域网浏览器访问');
    await tester.ensureVisible(find.byType(EditableText));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), '3080');
    await tester.pumpAndSettle();
    await tapText(tester, '开启局域网访问');
    await tapText(tester, '确认开启');

    expect(probed, [('http://127.0.0.1:3080', 'local-tok'), ('http://127.0.0.1:3080', 'ssh-tok')]);
    final updatedLocal = servers.list.firstWhere((s) => s.id == 'local-b1');
    expect(updatedLocal.address, 'http://127.0.0.1:3080');
    expect(updatedLocal.manualRoute?.address, 'http://127.0.0.1:3080');

    final untouchedSsh = servers.list.firstWhere((s) => s.id == 'remote-ssh-b2');
    expect(untouchedSsh.address, 'http://127.0.0.1:3001');
    expect(untouchedSsh.manualRoute?.address, 'http://127.0.0.1:3001');

    final untouchedLan = servers.list.firstWhere((s) => s.id == 'other-lan-b3');
    expect(untouchedLan.address, 'http://10.0.0.9:3001');
  });

  for (final desktop in [true, false]) {
    for (final tone in Brightness.values) {
      testWidgets('内核已停止时开启局域网配置不显示常驻明文横幅与二维码，启动后恢复显示（${desktop ? '桌面' : '手机'}，${tone.name}）', (tester) async {
        const channel = MethodChannel('tap-code/local-service');
        var running = false;
        var currentAddress = '0.0.0.0:3001';

        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'start') running = true;
          if (call.method == 'configureListen') {
            final args = call.arguments as Map<Object?, Object?>;
            currentAddress = args['address']! as String;
          }
          return {
            'installed': true,
            'running': running,
            'serviceMode': 'launchAgent',
            'version': '539',
            'address': currentAddress,
            'lanAddresses': ['192.168.1.20'],
            'canInstall': true,
            'managedUninstall': true,
          };
        });
        addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(390, 844);
        addTearDown(tester.view.reset);

        await tester.pumpWidget(wrap(const LocalServicePanel(), tone));
        await tester.pumpAndSettle();

        expect(find.text('已停止'), findsOneWidget);
        expect(find.text('启动内核'), findsOneWidget);
        expect(find.text(localLanActiveBannerText), findsNothing);
        expect(find.byType(QrCodeView), findsNothing);
        expect(find.text('http://192.168.1.20:3001'), findsNothing);
        expect(find.text('已配置监听 0.0.0.0:3001（内核已停止）'), findsOneWidget);
        expect(find.text('执行内核已停止，启动内核后方可通过局域网访问。'), findsOneWidget);

        if (Platform.environment['TAP_MANAGER_SHOTS'] case final directory?) {
          await expectLater(
            find.byType(Navigator),
            matchesGoldenFile('$directory/lan-stopped-${desktop ? 'desktop' : 'phone'}-${tone.name}.png'),
          );
        }

        await tapText(tester, '启动内核');
        expect(find.text('运行中'), findsOneWidget);
        expect(find.text(localLanActiveBannerText), findsOneWidget);
        expect(find.byType(QrCodeView), findsOneWidget);
        expect(find.text('http://192.168.1.20:3001'), findsOneWidget);
      });
    }
  }

  testWidgets('手改 [::]:3001 停止时不误判网卡不可用，手改无效地址停止时隐藏启动内核并可改为仅本机', (tester) async {
    const channel = MethodChannel('tap-code/local-service');
    var running = false;
    var currentAddress = '[::]:3001';

    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'start') running = true;
      if (call.method == 'configureListen') {
        final args = call.arguments as Map<Object?, Object?>;
        currentAddress = args['address']! as String;
        running = true;
      }
      return {
        'installed': true,
        'running': running,
        'serviceMode': 'launchAgent',
        'version': '539',
        'address': currentAddress,
        'lanAddresses': ['192.168.1.20'],
        'canInstall': true,
      };
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    await phone(tester);
    await tester.pumpWidget(wrap(const LocalServicePanel(), Brightness.light));
    await tester.pumpAndSettle();

    // [::]:3001 停止時：屬於萬用位址，不顯示網卡不可用提醒，顯示「启动内核」，且未編輯時不亮「应用监听地址」。
    expect(find.text('启动内核'), findsOneWidget);
    expect(find.textContaining('在当前网络不可用'), findsNothing);
    expect(find.text(localLanActiveBannerText), findsNothing);
    expect(find.text('应用监听地址'), findsNothing);

    // 啟動後：顯示常駐明文提醒與手動配置 IPv6 提示，不誤報「未检测到局域网 IPv4 地址」。
    await tapText(tester, '启动内核');
    expect(find.text(localLanActiveBannerText), findsOneWidget);
    expect(find.textContaining('配置文件中的监听地址为 IPv6（[::]:3001）'), findsOneWidget);
    expect(find.textContaining('当前未检测到局域网 IPv4 地址'), findsNothing);

    // 模擬外部將 server.env 手改為無效主機名 localhost:3001 並停止。
    running = false;
    currentAddress = 'localhost:3001';
    await tapText(tester, '刷新状态');
    expect(find.text('启动内核'), findsNothing);
    expect(find.text(localLanActiveBannerText), findsNothing);
    expect(find.text('当前配置的监听地址（localhost:3001）格式无效或不受支持，执行内核无法启动。'), findsOneWidget);

    await tapText(tester, '改为仅本机');
    expect(currentAddress, '127.0.0.1:3001');
    expect(find.text('运行中'), findsOneWidget);
  });

  testWidgets('Tailscale 100.x 与 IPv6 单播在线停止后保留启动内核；手写 0.0.0.0:0 一律算已开启，未知格式运行中防呆提醒', (tester) async {
    const channel = MethodChannel('tap-code/local-service');
    var running = false;
    var currentAddress = '100.101.102.103:3001';
    bool? available = true;

    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'start') running = true;
      if (call.method == 'stop') running = false;
      if (call.method == 'configureListen') {
        final args = call.arguments as Map<Object?, Object?>;
        currentAddress = args['address']! as String;
        running = true;
        available = true;
      }
      return {
        'installed': true,
        'running': running,
        'serviceMode': 'launchAgent',
        'version': '584',
        'address': currentAddress,
        'lanAddresses': ['192.168.1.20'],
        'addressAvailable': ?available,
        'canInstall': true,
      };
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    await phone(tester);
    await tester.pumpWidget(wrap(const LocalServicePanel(), Brightness.light));
    await tester.pumpAndSettle();

    // Tailscale 位址（原生實測 addressAvailable 為 true）停止後：不誤彈不可用橫幅，保留「启动内核」按鈕。
    expect(find.text('已停止'), findsOneWidget);
    expect(find.text('启动内核'), findsOneWidget);
    expect(find.textContaining('不在本机可用网络中'), findsNothing);
    await tapText(tester, '启动内核');
    expect(find.text('运行中'), findsOneWidget);
    expect(find.text(localLanActiveBannerText), findsOneWidget);

    // 手寫 IPv6 單播位址（addressAvailable 為 true）停止後：同樣保留「启动内核」且不誤彈假橫幅。
    running = false;
    currentAddress = '[fd00::1]:3001';
    available = true;
    await tapText(tester, '刷新状态');
    expect(find.text('已停止'), findsOneWidget);
    expect(find.text('启动内核'), findsOneWidget);
    expect(find.textContaining('不在本机可用网络中'), findsNothing);

    // 手寫 TAP_CODE_LISTEN=0.0.0.0:0 在停止與運行中一律算已開啟。
    running = false;
    currentAddress = '0.0.0.0:0';
    available = true;
    await tapText(tester, '刷新状态');
    expect(find.text('已配置监听 0.0.0.0:0（内核已停止）'), findsOneWidget);
    expect(find.textContaining('默认关闭，仅本机可访问'), findsNothing);
    expect(find.text('启动内核'), findsOneWidget);

    running = true;
    await tapText(tester, '刷新状态');
    expect(find.text(localLanActiveBannerText), findsOneWidget);
    expect(find.text('当前监听 0.0.0.0:0'), findsOneWidget);
    expect(find.textContaining('配置文件中的监听端口为 0（由系统随机分配端口）'), findsOneWidget);

    // 客戶端無法識別的格式（如 [::%1]:3001）在運行中依防呆原則照已開啟顯示明文與無法識別提醒，並可改回僅本機。
    running = true;
    currentAddress = '[::%1]:3001';
    available = null;
    await tapText(tester, '刷新状态');
    expect(find.text('运行中'), findsOneWidget);
    expect(find.text(localLanActiveBannerText), findsOneWidget);
    expect(find.text('无法识别当前监听地址（[::%1]:3001），执行内核可能正在对外监听。'), findsOneWidget);
    expect(find.text('当前监听 [::%1]:3001'), findsOneWidget);
    expect(find.textContaining('默认关闭，仅本机可访问'), findsNothing);
    expect(find.text('改为仅本机'), findsOneWidget);

    await tapText(tester, '改为仅本机');
    expect(currentAddress, '127.0.0.1:3001');
    expect(find.text(localLanActiveBannerText), findsNothing);
    expect(find.text('默认关闭，仅本机可访问（127.0.0.1:3001）'), findsOneWidget);
  });

  test('远程执行内核管理器不开放修改本机监听地址操作', () async {
    final api = Api('http://127.0.0.1:3001', 'tok');
    final remote = RemoteServiceManager(api, direct: true, backendId: 'b1');
    expect(() => remote.perform(ServiceAction.configureListen, address: '0.0.0.0:3001'), throwsA(isA<ApiError>()));
  });
}
