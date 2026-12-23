// 原生客户端（iOS、macOS、Android、Windows 版）直连 GitHub Releases 的新版本提示与统一「版本与更新」页面测试：
// `DirectClientUpdater` 检出比当前 App 更新的构建时，设置「版本与更新」分类写出新版本，页面顶部「客户端更新」区展示
// 「客户端有新版本 …」与安装／下载说明；设置键上的小点见 sidebar_rest_test.dart、update_hints_test.dart。
// 设 TAP_CLIENT_SHOTS 时另存 Windows 电脑版截图，不进 test/goldens/。
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/ios_update_source.dart' show IosSigningSourceProbeResult, debugIosSigningSourceProber;
import 'package:tap_code/logic/update.dart' show ClientRelease;
import 'package:tap_code/pages/settings/parts.dart' show FactRow;
import 'package:tap_code/pages/settings/update_page.dart' show debugClientAboutIsWeb;
import 'package:tap_code/platform/open_url.dart' show urlLauncher;
import 'package:tap_code/state/direct_client_updater.dart';
import 'package:tap_code/state/notice_feeds.dart' show debugClientBuild, debugClientVersion, nativeClientPlatform;

import 'golden_tones.dart';
import 'settings_test.dart' show open, tapText;
import 'sidebar_rest_test.dart' show clientSummaryOf;
import 'test_now.dart';
import 'text_cache_reset.dart' show clearTextCaches;

const _ipa = 'https://github.com/example/tap-code/releases/download/preview/Tap-Code-ios-unsigned.ipa';
const _dmg =
    'https://github.com/example/tap-code/releases/download/app-pre-0.1.1/Tap-Code-pre-0.1.1-macos-unsigned.dmg';
const _apk = 'https://github.com/example/tap-code/releases/download/preview/Tap-Code-android-arm64.apk';
const _winPreviewPage = 'https://github.com/example/tap-code/releases/tag/preview';

/// 换成 iOS（手机）或 macOS（电脑）、当前 App 的构建号为 [own]；记录打开网址的动作。
List<Uri> _native(bool desktop, String own) => _platform(desktop ? TargetPlatform.macOS : TargetPlatform.iOS, own);

/// 换成 [platform]、当前 App 的构建号为 [own]；记录打开网址的动作。
List<Uri> _platform(TargetPlatform platform, String own, {String? version}) {
  DirectClientUpdater.debugReset();
  debugDefaultTargetPlatformOverride = platform;
  debugClientBuild = own;
  debugClientVersion = version;
  final previous = urlLauncher;
  final prevIosProber = debugIosSigningSourceProber;
  final urls = <Uri>[];
  urlLauncher = (uri) async {
    urls.add(uri);
    return true;
  };
  debugIosSigningSourceProber = (_) async => IosSigningSourceProbeResult.available;
  addTearDown(() {
    DirectClientUpdater.debugReset();
    debugDefaultTargetPlatformOverride = null;
    debugClientBuild = null;
    debugClientVersion = null;
    urlLauncher = previous;
    debugIosSigningSourceProber = prevIosProber;
  });
  return urls;
}

/// 将旧测试摘要格式中的 `latest.clients` 灌入 `DirectClientUpdater`（无需依赖执行内核接口）。
void _seedDirectSummary(Map<String, Object?>? summary) {
  DirectClientUpdater.debugReset();
  if (summary == null) return;
  final latest = summary['latest'];
  if (latest is! Map) return;
  final rawClients = latest['clients'];
  final clients = <String, ClientRelease>{
    if (rawClients is Map)
      for (final entry in rawClients.entries)
        '${entry.key}': ?ClientRelease.fromJson(entry.value, platform: '${entry.key}'),
  };
  final page = clients.values.map((c) => c.page).whereType<String>().firstOrNull;
  for (final ch in ['stable', 'preview']) {
    DirectClientUpdater.debugSeedChannel(
      ch,
      DirectClientChannelSnapshot(channel: ch, checkedAt: testNow, clients: clients, pageUrl: page),
    );
  }
}

/// Release 上没有 [platform] 附件的快照。
Map<String, Object?> _withoutPlatform(String platform) {
  final summary = clientSummaryOf();
  final latest = {...summary['latest']! as Map<String, Object?>};
  latest['clients'] = {...latest['clients']! as Map<String, Object?>}..remove(platform);
  return {...summary, 'latest': latest};
}

Map<String, Object?> _withoutAndroid() => _withoutPlatform('android');
Map<String, Object?> _withoutWindows() => _withoutPlatform('windows');

/// 「客户端更新」区的「类型」那一列（手机第一层留在下层页面，摘要也含客户端类型，因此限定在 FactRow 内查找）。
Finder _kind(String kind) => find.descendant(of: find.widgetWithText(FactRow, '类型'), matching: find.text(kind));

void main() {
  for (final desktop in [false, true]) {
    for (final brightness in lightOnly) {
      final name = '${desktop ? 'desktop' : 'phone'}_${brightness.name}';
      testWidgets('客户端有新版本：分类写着，那一页多一列与「下载」（$name）', (tester) async {
        await clearTextCaches();
        final urls = _native(desktop, '430');
        _seedDirectSummary(clientSummaryOf());
        await open(tester, desktop: desktop, brightness: brightness);
        if (desktop) {
          // 电脑：分类栏「版本与更新」底下一行小字。
          expect(find.text('有新版本 v431'), findsOneWidget);
        } else {
          // 手机：第一层「版本与更新」那一列的摘要接着写。
          expect(find.bySemanticsLabel('版本与更新，iOS 客户端，开发模式，有新版本 v431'), findsOneWidget);
        }
        await tapText(tester, '版本与更新');
        expect(find.text('客户端有新版本 v431'), findsOneWidget);
        // 内部构建号不在一般画面显示，收在「客户端诊断信息」里。
        expect(find.text('430'), findsNothing);
        expect(find.text('客户端诊断信息'), findsOneWidget);
        expect(
          find.textContaining(
            desktop
                ? '新版本为 Tap-Code-pre-0.1.1-macos-unsigned.dmg。下载并打开 DMG 后，将 Tap Code 拖入「应用程序」替换旧版'
                : '新版本为未签名的安装包 Tap-Code-ios-unsigned.ipa。下载后自行签名安装',
          ),
          findsOneWidget,
        );
        await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/client_release_$name.png'));
        // 展开「客户端诊断信息」才看得到内部构建号。
        await tapText(tester, '客户端诊断信息');
        expect(find.text('内部构建号'), findsOneWidget);
        expect(find.text('430'), findsOneWidget);
        await tapText(tester, desktop ? '下载' : '下载安装包');
        expect(urls.map((uri) => '$uri'), [desktop ? _dmg : _ipa]);
      });
    }
  }

  testWidgets('不提示：Release 上的不比这个 App 新、自己构建的、尚未检查或无对应平台附件', (tester) async {
    for (final (own, summary) in [
      ('431', clientSummaryOf()),
      ('', clientSummaryOf()),
      (
        '430',
        {
          ...clientSummaryOf(),
          'latest': {'version': '0.4.2', 'newer': false},
        },
      ),
      ('430', null),
    ]) {
      _native(false, own);
      _seedDirectSummary(summary);
      await open(tester);
      expect(find.bySemanticsLabel('版本与更新，iOS 客户端，开发模式'), findsOneWidget, reason: '$own $summary');
      await tapText(tester, '版本与更新');
      expect(find.textContaining('客户端有新版本'), findsNothing);
      expect(find.text('下载'), findsNothing);
      expect(find.text('下载安装包'), findsNothing);
      expect(find.textContaining('.ipa'), findsOneWidget, reason: '$own $summary');
      await tester.pumpWidget(const SizedBox());
    }
  });

  group('Android', () {
    for (final brightness in Brightness.values) {
      testWidgets('客户端有新版本：类型写 Android 客户端，说明写怎么覆盖安装，「下载」交给浏览器（${brightness.name}）', (tester) async {
        final urls = _platform(TargetPlatform.android, '430');
        _seedDirectSummary(clientSummaryOf());
        await open(tester, brightness: brightness);
        expect(find.bySemanticsLabel('版本与更新，Android 客户端，开发模式，有新版本 v431'), findsOneWidget);
        await tapText(tester, '版本与更新');
        expect(_kind('Android 客户端'), findsOneWidget);
        expect(find.text('客户端有新版本 v431'), findsOneWidget);
        expect(
          find.text('新版本为 Tap-Code-android-arm64.apk。下载后打开安装包覆盖安装，已添加的服务器与设置将保留；首次安装时，需按系统提示允许浏览器安装未知应用。'),
          findsOneWidget,
        );
        await tapText(tester, '下载');
        expect(urls.map((uri) => '$uri'), [_apk]);
      });
    }

    testWidgets('尚未取得新版本：说明写发布在哪里、怎么安装，没有「下载」', (tester) async {
      for (final (own, summary) in [
        ('431', clientSummaryOf()),
        ('', clientSummaryOf()),
        ('430', _withoutAndroid()),
        ('430', null),
      ]) {
        _platform(TargetPlatform.android, own);
        _seedDirectSummary(summary);
        await open(tester);
        expect(find.bySemanticsLabel('版本与更新，Android 客户端，开发模式'), findsOneWidget, reason: '$own $summary');
        await tapText(tester, '版本与更新');
        expect(find.textContaining('客户端有新版本'), findsNothing);
        expect(find.text('下载'), findsNothing);
        expect(
          find.text('新版本发布在 GitHub Releases（.apk 安装包），支持在应用内直接检查、下载校验并调起系统安装更新。'),
          findsOneWidget,
          reason: '$own $summary',
        );
        await tester.pumpWidget(const SizedBox());
      }
    });
  });

  group('Windows', () {
    for (final brightness in Brightness.values) {
      testWidgets('客户端有新版本：分类写着，只有便携压缩包时「下载」打开发布页面（${brightness.name}）', (tester) async {
        final shotsDir = Platform.environment['TAP_CLIENT_SHOTS'];
        if (shotsDir != null) await clearTextCaches();
        final urls = _platform(TargetPlatform.windows, '430');
        _seedDirectSummary(clientSummaryOf());
        expect(nativeClientPlatform(), 'windows');
        await open(tester, desktop: true, brightness: brightness);
        expect(find.text('有新版本 v431'), findsOneWidget);
        await tapText(tester, '版本与更新');
        expect(_kind('Windows 客户端'), findsOneWidget);
        expect(find.text('客户端有新版本 v431'), findsOneWidget);
        expect(find.text('430'), findsNothing);
        expect(
          find.text('新版本已发布。请在发布页面下载 Windows 安装包（setup.exe）并运行，覆盖安装后已添加的服务器与设置将保留；首次运行时若系统提示未知发布者，请确认后继续运行。'),
          findsOneWidget,
        );
        if (shotsDir != null) {
          await expectLater(
            find.byType(Navigator),
            matchesGoldenFile('$shotsDir/client_release_windows_desktop_${brightness.name}.png'),
          );
        }
        await tapText(tester, '下载');
        expect(urls.map((uri) => '$uri'), [_winPreviewPage]);
      });
    }

    testWidgets('不提示：构建号相同或更新、自己构建的、附件未到或尚未检查', (tester) async {
      for (final (own, summary) in [
        ('431', clientSummaryOf()),
        ('500', clientSummaryOf()),
        ('', clientSummaryOf()),
        ('430', _withoutWindows()),
        ('430', null),
      ]) {
        _platform(TargetPlatform.windows, own);
        _seedDirectSummary(summary);
        await open(tester, desktop: true);
        expect(find.textContaining('有新版本'), findsNothing, reason: '$own $summary');
        await tapText(tester, '版本与更新');
        expect(_kind('Windows 客户端'), findsOneWidget, reason: '$own $summary');
        expect(find.textContaining('客户端有新版本'), findsNothing, reason: '$own $summary');
        expect(find.text('下载'), findsNothing, reason: '$own $summary');
        expect(
          find.text('新版本发布在 GitHub Releases（Windows 安装包），支持在应用内直接检查并自动替换更新，无需连接执行内核。'),
          findsOneWidget,
          reason: '$own $summary',
        );
        await tester.pumpWidget(const SizedBox());
      }
    });
  });

  testWidgets('客户端更新区显示对外版本（含种类），本机 0.1.0 照旧；带 version 与动态文件名时按新格式提示', (tester) async {
    final newSummary = {
      'available': true,
      'version': 'pre-0.0.37',
      'latest': {
        'version': 'pre-0.0.37',
        'newer': false,
        'clients': {
          'ios': {
            'build': 440,
            'version': 'pre-0.1.4',
            'name': 'Tap-Code-pre-0.1.4-ios-unsigned.ipa',
            'size': 6291456,
            'url': 'https://github.com/example/tap-code/releases/download/app-pre-0.1.4/Tap-Code-pre-0.1.4-ios-unsigned.ipa',
          },
          'windowsSetup': {
            'build': 440,
            'version': '0.1',
            'name': 'Tap-Code-0.1-windows-x64-setup.exe',
            'size': 31457280,
            'url': 'https://github.com/example/tap-code/releases/download/app-0.1/Tap-Code-0.1-windows-x64-setup.exe',
          },
          'windows': {
            'build': 440,
            'version': '0.1',
            'name': 'Tap-Code-0.1-windows-x64-unsigned.zip',
            'size': 28311552,
            'url':
                'https://github.com/example/tap-code/releases/download/app-0.1/Tap-Code-0.1-windows-x64-unsigned.zip',
          },
        },
      },
    };
    _platform(TargetPlatform.iOS, '430', version: 'pre-0.1.3');
    _seedDirectSummary(newSummary);
    await open(tester);
    expect(find.bySemanticsLabel('版本与更新，iOS 客户端，开发模式，有新版本 预览版 pre-0.1.4'), findsOneWidget);
    await tapText(tester, '版本与更新');
    expect(find.text('预览版 pre-0.1.3'), findsOneWidget);
    expect(find.text('客户端有新版本 预览版 pre-0.1.4'), findsOneWidget);
    expect(find.text('新版本为未签名的安装包 Tap-Code-pre-0.1.4-ios-unsigned.ipa。下载后自行签名安装，安装后替换当前客户端。'), findsOneWidget);
    expect(find.text('430'), findsNothing);
    await tapText(tester, '客户端诊断信息');
    expect(find.text('430'), findsOneWidget);
    // 標籤旁與診斷資訊各寫一次。
    expect(find.text('pre-0.1.3'), findsNWidgets(2));

    await tester.pumpWidget(const SizedBox());
    _platform(TargetPlatform.windows, '430', version: '0.1.0');
    _seedDirectSummary(newSummary);
    await open(tester, desktop: true);
    expect(find.text('有新版本 正式版 0.1'), findsOneWidget);
    await tapText(tester, '版本与更新');
    // 本机开发版本 0.1.0 照旧显示：標籤旁與版本那一列各一次。
    expect(find.text('0.1.0'), findsNWidgets(2));
    expect(find.text('客户端有新版本 正式版 0.1'), findsOneWidget);
    expect(find.textContaining('Tap-Code-0.1-windows-x64-setup.exe'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    _platform(TargetPlatform.macOS, '430', version: '0.1');
    await open(tester, desktop: true);
    await tapText(tester, '版本与更新');
    expect(find.text('正式版 0.1'), findsOneWidget);
  });

  testWidgets('网页版静态模式显示网页客户端说明与诊断信息', (tester) async {
    debugClientAboutIsWeb = true;
    addTearDown(() => debugClientAboutIsWeb = null);
    _platform(TargetPlatform.linux, '430', version: 'pre-0.1.3');
    await open(tester, desktop: true);
    await tapText(tester, '版本与更新');
    expect(_kind('网页客户端'), findsOneWidget);
    expect(find.text('预览版 pre-0.1.3'), findsOneWidget);
    expect(find.text('当前网页客户端由所连接的执行内核提供静态资源；部署新版后重新加载页面即可生效。'), findsOneWidget);
    expect(find.text('430'), findsNothing);
    await tapText(tester, '客户端诊断信息');
    expect(find.text('430'), findsOneWidget);
  });

  testWidgets('Linux 桌面宿主：不请求后端更新摘要，也不提示原生客户端新版本', (tester) async {
    _platform(TargetPlatform.linux, '1');
    _seedDirectSummary(clientSummaryOf());
    expect(nativeClientPlatform(), isNull);
    final opened = await open(tester, desktop: true);
    expect(find.textContaining('有新版本'), findsNothing);
    // 打開設定首頁（外觀）時，Linux 宿主不因客戶端更新去輪詢後端更新摘要。
    expect(opened.workspace.api.requests.where((request) => request.$2 == '/system/update/summary'), isEmpty);
    await tapText(tester, '版本与更新');
    expect(_kind('Tap Code'), findsOneWidget);
    expect(find.textContaining('客户端有新版本'), findsNothing);
    expect(find.text('下载'), findsNothing);
    expect(find.text('请从发布页面获取适用于此设备的客户端。'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
