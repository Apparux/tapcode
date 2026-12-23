// Windows 用戶端「设置 → 客户端」的 App 內自更新畫面：
// 以假的 `tap-code/self-update-windows` 原生通道涵蓋可更新、便攜版與其他不能自動更新的原因、上次失敗紀錄，
// 以及舊後端只給便攜版壓縮包時「下载」改開發布頁面；macOS 的 `tap-code/self-update` 通道一律不被呼叫。
import 'dart:io';

import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show SizedBox;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/settings_nav.dart' show SectionId;
import 'package:tap_code/logic/update.dart' show ClientRelease;
import 'package:tap_code/platform/open_url.dart' show urlLauncher;
import 'package:tap_code/platform/self_update.dart';
import 'package:tap_code/platform/self_update_windows_native.dart' show MethodChannelWindowsUpdateHost;
import 'package:tap_code/state/direct_client_updater.dart';
import 'package:tap_code/state/notice_feeds.dart' show debugClientBuild, debugClientVersion;
import 'package:tap_code/state/self_update.dart';

import 'settings_test.dart' show open, tapText;
import 'test_now.dart';

const _base = 'https://github.com/example/tap-code/releases/download/app-pre-0.1.4';
const _page = 'https://github.com/example/tap-code/releases/tag/app-pre-0.1.4';
const _setupName = 'Tap-Code-pre-0.1.4-windows-x64-setup.exe';
const _zipName = 'Tap-Code-pre-0.1.4-windows-x64-unsigned.zip';

Map<String, Object?> _summary({bool withSetup = true}) => {
  'available': true,
  'version': 'pre-0.0.40',
  'latest': {
    'version': 'pre-0.0.40',
    'newer': false,
    'clients': {
      if (withSetup)
        'windowsSetup': {
          'build': 440,
          'version': 'pre-0.1.4',
          'name': _setupName,
          'size': 31457280,
          'url': '$_base/$_setupName',
          'sha256Url': '$_base/$_setupName.sha256',
          'sigUrl': '$_base/$_setupName.sig',
          'page': _page,
        },
      'windows': {
        'build': 440,
        'version': 'pre-0.1.4',
        'name': _zipName,
        'size': 28311552,
        'url': '$_base/$_zipName',
        'sha256Url': '$_base/$_zipName.sha256',
        'page': _page,
      },
    },
  },
};

Object? Function(String, String, Object?) _handler(Map<String, Object?> summary) {
  final rawClients = (summary['latest']! as Map<String, Object?>)['clients']! as Map<String, Object?>;
  final clients = <String, ClientRelease>{
    for (final entry in rawClients.entries) entry.key: ?ClientRelease.fromJson(entry.value, platform: entry.key),
  };
  for (final ch in ['stable', 'preview', 'dev']) {
    DirectClientUpdater.debugSeedChannel(
      ch,
      DirectClientChannelSnapshot(channel: ch, checkedAt: testNow, clients: clients, pageUrl: _page),
    );
  }
  return (method, path, body) => method == 'GET' && path == '/system/update/summary' ? summary : null;
}

class _FakeWindowsHost {
  _FakeWindowsHost(this.root) {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(MethodChannelWindowsUpdateHost.defaultChannel, _handle);
    messenger.setMockMethodCallHandler(SelfUpdateChannel.defaultChannel, (call) async {
      macCalls.add(call);
      return null;
    });
  }

  final Directory root;
  String? reason;
  final calls = <MethodCall>[];
  final macCalls = <MethodCall>[];

  String get lastErrorFile => '${root.path}/last-update-error.json';

  Future<Object?> _handle(MethodCall call) async {
    calls.add(call);
    switch (call.method) {
      case 'inspect':
        return <String, Object?>{
          'ownBuild': 439,
          'exePath': r'C:\Users\a\AppData\Local\Programs\Tap-Code\tap_code.exe',
          'installDir': r'C:\Users\a\AppData\Local\Programs\Tap-Code',
          'installerManaged': reason != 'portableInstall',
          'updatesRoot': '${root.path}/updates',
          'lastErrorFile': lastErrorFile,
          'reason': reason,
          'installFreeBytes': 1 << 30,
          'cacheFreeBytes': 1 << 30,
          'requiredInstallBytes': 300 << 20,
          'requiredCacheBytes': 300 << 20,
        };
      default:
        return null;
    }
  }

  void dispose() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(MethodChannelWindowsUpdateHost.defaultChannel, null);
    messenger.setMockMethodCallHandler(SelfUpdateChannel.defaultChannel, null);
  }
}

({_FakeWindowsHost host, List<Uri> urls}) _setup() {
  DirectClientUpdater.debugReset();
  debugDefaultTargetPlatformOverride = TargetPlatform.windows;
  debugClientBuild = '439';
  debugClientVersion = 'pre-0.1.3';
  SelfUpdateController.debugReset();
  final root = Directory.systemTemp.createTempSync('tap-windows-ui-');
  final host = _FakeWindowsHost(root);
  final previous = urlLauncher;
  final urls = <Uri>[];
  urlLauncher = (uri) async {
    urls.add(uri);
    return true;
  };
  addTearDown(() {
    DirectClientUpdater.debugReset();
    SelfUpdateController.debugReset();
    host.dispose();
    root.deleteSync(recursive: true);
    debugDefaultTargetPlatformOverride = null;
    debugClientBuild = null;
    debugClientVersion = null;
    urlLauncher = previous;
  });
  return (host: host, urls: urls);
}

void main() {
  testWidgets('安装版：有安装包时显示「更新」，使用 Windows 原生端，不调用 macOS 通道', (tester) async {
    final (:host, :urls) = _setup();
    await open(tester, desktop: true, section: SectionId.about, extra: _handler(_summary()));

    expect(find.text('更新'), findsOneWidget);
    expect(find.textContaining('客户端有新版本'), findsWidgets);
    expect(find.text('将在应用内下载并校验安装包，完成后退出并自动替换当前客户端。'), findsOneWidget);
    expect(host.calls.map((c) => c.method), contains('inspect'));
    expect(host.macCalls, isEmpty);
    // 預檢照安裝檔的大小估計空間。
    final inspect = host.calls.lastWhere((c) => c.method == 'inspect');
    expect((inspect.arguments as Map)['setupSize'], 31457280);
  });

  testWidgets('便携版：说明改用安装包，提供「下载安装包」', (tester) async {
    final (:host, :urls) = _setup();
    host.reason = 'portableInstall';
    await open(tester, desktop: true, section: SectionId.about, extra: _handler(_summary()));

    expect(find.text('更新'), findsNothing);
    expect(find.textContaining('当前客户端为便携版（由压缩包解压运行），无法自动更新'), findsOneWidget);
    expect(find.text('下载安装包'), findsOneWidget);
    expect(find.textContaining('拖入'), findsNothing);

    await tapText(tester, '前往发布页面');
    expect(urls.last.toString(), _page);
  });

  testWidgets('需要管理员权限、其他实例与空间不足时照实说明', (tester) async {
    for (final (reason, text) in [
      ('notWritable', '客户端安装在需要管理员权限的位置，无法自动更新'),
      ('otherInstanceSameUser', '检测到客户端还有其他运行中的实例'),
      ('insufficientSpace', '磁盘可用空间不足（需至少 300 MB）'),
      ('unexpectedFiles', '客户端所在的文件夹中有安装包以外的文件'),
      ('unsupportedLocation', '客户端所在的文件夹不支持自动更新'),
    ]) {
      final (:host, urls: _) = _setup();
      host.reason = reason;
      await open(tester, desktop: true, section: SectionId.about, extra: _handler(_summary()));
      expect(find.textContaining(text), findsOneWidget, reason: reason);
      expect(find.text('下载安装包'), findsOneWidget, reason: reason);
      await tester.pumpWidget(const SizedBox());
      SelfUpdateController.debugReset();
    }
  });

  testWidgets('上次自动更新失败并已恢复原版本时显示提示', (tester) async {
    final (:host, urls: _) = _setup();
    File(host.lastErrorFile).writeAsStringSync(
      '{"code":"replaceRolledBack","message":"新版客户端未能正常启动，已自动恢复原版本。",'
      '"oldBuild":439,"newBuild":440,"timestamp":"2026-12-19T08:00:00.000Z","canOpenInstaller":true,"installerPath":null}',
    );
    await open(tester, desktop: true, section: SectionId.about, extra: _handler(_summary()));
    expect(find.text('上次自动更新未能完成，已恢复原版本：新版客户端未能正常启动。可重试或前往发布页面手动替换。'), findsOneWidget);

    await tapText(tester, '关闭提示');
    expect(File(host.lastErrorFile).existsSync(), isFalse);
    expect(find.text('更新'), findsOneWidget);
  });

  testWidgets('旧后端只提供便携版压缩包时不自动更新，「下载」打开发布页面', (tester) async {
    final (:host, :urls) = _setup();
    await open(tester, desktop: true, section: SectionId.about, extra: _handler(_summary(withSetup: false)));

    expect(find.text('更新'), findsNothing);
    expect(find.textContaining('请在发布页面下载 Windows 安装包（setup.exe）并运行'), findsOneWidget);
    await tapText(tester, '下载');
    expect(urls.last.toString(), _page);
    expect(host.macCalls, isEmpty);
  });
}
