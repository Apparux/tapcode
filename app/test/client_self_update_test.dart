// macOS 應用內自更新「设置 → 客户端」介面與狀態機測試。
// 以假的 `tap-code/self-update` 通道涵蓋所有階段、不能自動更新的原因碼、安全失敗攔截、回滾提示與非 macOS 隔離。
// 設環境變數 TAP_SELF_UPDATE_SHOTS=<目錄> 並加 --update-goldens 時，另存 1280×860 淺／深色六種狀態截圖（不進 test/goldens/）。
import 'dart:convert' show utf8;
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:tap_code/api/models.dart' show Session;
import 'package:tap_code/logic/settings_nav.dart' show SectionId;
import 'package:tap_code/logic/update.dart' show ClientRelease;
import 'package:tap_code/pages/settings/update_page.dart' show debugClientAboutIsWeb;
import 'package:tap_code/platform/open_url.dart' show urlLauncher;
import 'package:tap_code/platform/self_update.dart';
import 'package:tap_code/state/direct_client_updater.dart';
import 'package:tap_code/state/notice_feeds.dart' show debugClientBuild, debugClientVersion;
import 'package:tap_code/state/self_update.dart';
import 'package:tap_code/state/servers.dart' show MemoryStore;

import 'settings_test.dart' show open, tapText;
import 'test_now.dart';
import 'text_cache_reset.dart' show clearTextCaches;

const _dmgUrl =
    'https://github.com/example/tap-code/releases/download/app-pre-0.1.4/Tap-Code-pre-0.1.4-macos-unsigned.dmg';
const _shaUrl = '$_dmgUrl.sha256';
const _sigUrl = '$_dmgUrl.sig';
const _releasePage = 'https://github.com/example/tap-code/releases/tag/app-pre-0.1.4';
const _dmgSize = 39845888; // 38.0 MB

Map<String, Object?> _signedSummary({bool withSig = true, bool withSha = true, int build = 440}) => {
  'available': true,
  'version': 'pre-0.0.40',
  'latest': {
    'version': 'pre-0.0.40',
    'newer': false,
    'clients': {
      'macos': {
        'build': build,
        'version': 'pre-0.1.4',
        'name': 'Tap-Code-pre-0.1.4-macos-unsigned.dmg',
        'size': _dmgSize,
        'url': _dmgUrl,
        if (withSha) 'sha256Url': _shaUrl,
        if (withSig) 'sigUrl': _sigUrl,
        'page': _releasePage,
      },
      'ios': {
        'build': build,
        'version': 'pre-0.1.4',
        'name': 'Tap-Code-pre-0.1.4-ios-unsigned.ipa',
        'size': 6291456,
        'url':
            'https://github.com/example/tap-code/releases/download/app-pre-0.1.4/Tap-Code-pre-0.1.4-ios-unsigned.ipa',
        'sha256Url': 'https://github.com/example/tap-code/releases/download/app-pre-0.1.4/Tap-Code-pre-0.1.4-ios-unsigned.ipa.sha256',
        'sigUrl': 'https://github.com/example/tap-code/releases/download/app-pre-0.1.4/Tap-Code-pre-0.1.4-ios-unsigned.ipa.sig',
      },
      'android': {
        'build': build,
        'version': 'pre-0.1.4',
        'name': 'Tap-Code-pre-0.1.4-android-arm64.apk',
        'size': 22000000,
        'url':
            'https://github.com/example/tap-code/releases/download/app-pre-0.1.4/Tap-Code-pre-0.1.4-android-arm64.apk',
        'sha256Url': 'https://github.com/example/tap-code/releases/download/app-pre-0.1.4/Tap-Code-pre-0.1.4-android-arm64.apk.sha256',
        'sigUrl': 'https://github.com/example/tap-code/releases/download/app-pre-0.1.4/Tap-Code-pre-0.1.4-android-arm64.apk.sig',
      },
      'windows': {
        'build': build,
        'version': 'pre-0.1.4',
        'name': 'Tap-Code-pre-0.1.4-windows-x64-unsigned.zip',
        'size': 28311552,
        'url': 'https://github.com/example/tap-code/releases/download/app-pre-0.1.4/Tap-Code-pre-0.1.4-windows-x64-unsigned.zip',
        'sha256Url': 'https://github.com/example/tap-code/releases/download/app-pre-0.1.4/Tap-Code-pre-0.1.4-windows-x64-unsigned.zip.sha256',
        'sigUrl': 'https://github.com/example/tap-code/releases/download/app-pre-0.1.4/Tap-Code-pre-0.1.4-windows-x64-unsigned.zip.sig',
      },
    },
  },
};

Object? Function(String, String, Object?) _summaryHandler(Map<String, Object?> summary) {
  final rawClients = (summary['latest']! as Map<String, Object?>)['clients']! as Map<String, Object?>;
  final clients = <String, ClientRelease>{
    for (final entry in rawClients.entries) entry.key: ?ClientRelease.fromJson(entry.value, platform: entry.key),
  };
  for (final ch in ['stable', 'preview', 'dev']) {
    DirectClientUpdater.debugSeedChannel(
      ch,
      DirectClientChannelSnapshot(channel: ch, checkedAt: testNow, clients: clients, pageUrl: _releasePage),
    );
  }
  return (method, path, body) => method == 'GET' && path == '/system/update/summary' ? summary : null;
}

/// 假的 `tap-code/self-update` 原生通道，供元件測試精確控制每個階段與事件推送。
class _FakeNativeSelfUpdate {
  _FakeNativeSelfUpdate() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      SelfUpdateChannel.defaultChannel,
      _handle,
    );
  }

  final calls = <MethodCall>[];
  Map<String, Object?> preflightReply = {
    'supported': true,
    'canAutoUpdate': true,
    'ownBuild': 439,
    'appPath': '/Applications/Tap Code.app',
  };
  Map<String, Object?> stateReply = {'phase': 'idle'};
  Map<String, Object?>? lastErrorReply;
  Object? Function(MethodCall call)? onCall;

  Future<Object?> _handle(MethodCall call) async {
    calls.add(call);
    if (onCall != null) {
      final custom = onCall!(call);
      if (custom != _useDefault) return custom;
    }
    switch (call.method) {
      case 'preflight':
        return preflightReply;
      case 'getState':
        return stateReply;
      case 'getLastError':
        return lastErrorReply;
      case 'clearLastError':
        lastErrorReply = null;
        return null;
      case 'startUpdate':
        stateReply = {
          'phase': 'downloading',
          'build': 440,
          'version': 'pre-0.1.4',
          'name': 'Tap-Code-pre-0.1.4-macos-unsigned.dmg',
          'receivedBytes': 0,
          'totalBytes': _dmgSize,
          'canOpenInstaller': false,
          'canRetry': false,
        };
        return stateReply;
      case 'cancel':
        stateReply = {
          'phase': 'idle',
          'build': 440,
          'version': 'pre-0.1.4',
          'name': 'Tap-Code-pre-0.1.4-macos-unsigned.dmg',
          'receivedBytes': 0,
          'totalBytes': _dmgSize,
          'canOpenInstaller': false,
          'canRetry': true,
          'errorCode': 'cancelled',
        };
        return stateReply;
      case 'discardStaged':
        stateReply = {'phase': 'idle'};
        return stateReply;
      case 'applyAndRestart':
        stateReply = {
          'phase': 'restarting',
          'build': 440,
          'version': 'pre-0.1.4',
          'name': 'Tap-Code-pre-0.1.4-macos-unsigned.dmg',
          'receivedBytes': _dmgSize,
          'totalBytes': _dmgSize,
        };
        return true;
      case 'openInstaller':
        return true;
      default:
        return null;
    }
  }

  static const _useDefault = Object();

  /// 模擬原生端透過 `stateChanged` 推送最新狀態。
  Future<void> emitState(WidgetTester tester, Map<String, Object?> payload) async {
    stateReply = payload;
    final codec = const StandardMethodCodec();
    final encoded = codec.encodeMethodCall(MethodCall('stateChanged', payload));
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
      SelfUpdateChannel.channelName,
      encoded,
      (_) {},
    );
    await tester.pump();
  }

  void dispose() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      SelfUpdateChannel.defaultChannel,
      null,
    );
  }
}

List<Uri> _setupPlatform(TargetPlatform platform, {String build = '439', String version = 'pre-0.1.3'}) {
  DirectClientUpdater.debugReset();
  debugDefaultTargetPlatformOverride = platform;
  debugClientBuild = build;
  debugClientVersion = version;
  SelfUpdateController.debugReset();
  final previous = urlLauncher;
  final urls = <Uri>[];
  urlLauncher = (uri) async {
    urls.add(uri);
    return true;
  };
  addTearDown(() {
    DirectClientUpdater.debugReset();
    SelfUpdateController.debugReset();
    debugDefaultTargetPlatformOverride = null;
    debugClientBuild = null;
    debugClientVersion = null;
    debugClientAboutIsWeb = null;
    urlLauncher = previous;
  });
  return urls;
}

Session _runningSession() => Session.fromJson({
  'id': 's-run-1',
  'projectId': 'p1',
  'agent': 'claude',
  'status': 'running',
  'createdAt': 1700000000000,
});

void main() {
  testWidgets('macOS 自更新完整流程：可更新 → 下载中／取消 → 校验 → 准备 → 就绪（会话提示）／稍后 → 正在重启停用按钮', (tester) async {
    final urls = _setupPlatform(TargetPlatform.macOS);
    final native = _FakeNativeSelfUpdate();
    addTearDown(native.dispose);

    final opened = await open(
      tester,
      desktop: true,
      section: SectionId.about,
      extra: _summaryHandler(_signedSummary()),
    );

    // 可更新狀態：主按鈕「更新」與旁邊「前往发布页面」。
    expect(find.text('客户端有新版本 预览版 pre-0.1.4'), findsOneWidget);
    expect(find.text('更新'), findsOneWidget);
    expect(find.text('前往发布页面'), findsOneWidget);
    expect(find.text('将在应用内下载并校验安装包，完成后退出并自动替换当前客户端。'), findsOneWidget);
    expect(find.text('下载'), findsNothing);

    // 點「前往发布页面」開啟該版 Release 頁面。
    await tapText(tester, '前往发布页面');
    expect(urls.map((u) => '$u'), [_releasePage]);

    // 點「更新」→ 下載中與進度條。
    await tapText(tester, '更新');
    final startCall = native.calls.where((c) => c.method == 'startUpdate').single;
    expect((startCall.arguments as Map)['downloadOnly'], isFalse);
    expect((startCall.arguments as Map)['sigUrl'], _sigUrl);
    expect((startCall.arguments as Map)['sha256Url'], _shaUrl);

    await native.emitState(tester, {
      'phase': 'downloading',
      'build': 440,
      'version': 'pre-0.1.4',
      'name': 'Tap-Code-pre-0.1.4-macos-unsigned.dmg',
      'receivedBytes': 19293798, // 18.4 MB
      'totalBytes': _dmgSize, // 38.0 MB
    });
    await tester.pump(const Duration(milliseconds: 450));
    expect(find.text('正在下载 18.4 MB / 38.0 MB'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);

    // 點「取消」回到可更新狀態，不報紅字錯誤。
    await tapText(tester, '取消');
    expect(native.calls.where((c) => c.method == 'cancel'), hasLength(1));
    expect(find.text('更新'), findsOneWidget);
    expect(find.textContaining('失败'), findsNothing);

    // 重新點「更新」並依序推進至 checking → verifying → staging → readyToRestart。
    await tapText(tester, '更新');
    await native.emitState(tester, {'phase': 'verifying', 'build': 440, 'version': 'pre-0.1.4'});
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('正在校验安装包…'), findsOneWidget);
    expect(find.text('正在核对文件校验码与数字签名。'), findsOneWidget);

    await native.emitState(tester, {'phase': 'staging', 'build': 440, 'version': 'pre-0.1.4'});
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('正在准备更新…'), findsOneWidget);

    await native.emitState(tester, {
      'phase': 'readyToRestart',
      'build': 440,
      'version': 'pre-0.1.4',
      'receivedBytes': _dmgSize,
      'totalBytes': _dmgSize,
      'canOpenInstaller': true,
    });
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('预览版 pre-0.1.4 已就绪'), findsOneWidget);
    expect(find.text('重新启动以完成更新'), findsOneWidget);
    expect(find.text('稍后'), findsOneWidget);
    // 無進行中會話時的說明文字。
    expect(find.text('客户端将退出并重新打开，已保存的服务器与设置将保留。'), findsOneWidget);

    // 出現進行中的 CLI 會話時，說明文字即時切換為不斷線提示。
    opened.workspace.space.sessions = [_runningSession()];
    opened.workspace.notifyListeners();
    await tester.pump();
    expect(find.text('重启客户端不会中断正在运行的 CLI 会话，会话由后台保管程序托管，重新打开后自动恢复显示。'), findsOneWidget);

    // 點「稍后」放棄暫存並回到可更新狀態。
    await tapText(tester, '稍后');
    expect(native.calls.where((c) => c.method == 'discardStaged'), hasLength(1));
    expect(find.text('更新'), findsOneWidget);

    // 再次進入就緒並點「重新启动以完成更新」→ 進入 restarting 且按鈕停用。
    await native.emitState(tester, {'phase': 'readyToRestart', 'build': 440, 'version': 'pre-0.1.4'});
    await tester.pump();
    await tester.tap(find.text('重新启动以完成更新'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(native.calls.where((c) => c.method == 'applyAndRestart'), hasLength(1));
    expect(find.text('正在重启以完成更新…'), findsOneWidget);

    // 正在重啟時再次點擊按鈕不應重複觸發 applyAndRestart。
    await tester.tap(find.text('重新启动以完成更新'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(native.calls.where((c) => c.method == 'applyAndRestart'), hasLength(1));
  });

  testWidgets('不能自动更新（第 5 节四类与 App 管理 EPERM）：先显示「下载安装包」，验签通过后改为「打开安装包」', (tester) async {
    final cases = <(SelfUpdateErrorCode, int?, String)>[
      (SelfUpdateErrorCode.notWritable, null, '当前账户对应用所在目录没有写入权限，无法自动更新。'),
      (SelfUpdateErrorCode.readOnlyLocation, null, '当前应用正在从安装包或只读位置运行，无法就地更新。'),
      (SelfUpdateErrorCode.inDownloadsFolder, null, '当前应用位于「下载」文件夹，无法自动更新。'),
      (SelfUpdateErrorCode.otherInstanceSameUser, null, '检测到此应用还有其他运行中的窗口实例'),
      (SelfUpdateErrorCode.otherInstanceOtherUser, null, '其他系统用户正在使用此应用，无法自动替换。'),
      (SelfUpdateErrorCode.insufficientSpace, 524288000, '磁盘可用空间不足（需至少 500 MB），无法自动更新。'),
      (SelfUpdateErrorCode.appManagementDenied, null, '系统阻止自动替换。请在「系统设置 → 隐私与安全性 → App 管理」中允许「Tap Code」后重试'),
    ];

    for (final (code, reqBytes, expectedText) in cases) {
      _setupPlatform(TargetPlatform.macOS);
      final native = _FakeNativeSelfUpdate()
        ..preflightReply = {
          'supported': true,
          'canAutoUpdate': false,
          'ownBuild': 439,
          'appPath': '/Applications/Tap Code.app',
          'reasonCode': code.name,
          'requiredBytes': ?reqBytes,
        };
      await open(tester, desktop: true, section: SectionId.about, extra: _summaryHandler(_signedSummary()));

      expect(find.textContaining(expectedText), findsOneWidget, reason: code.name);
      // 所有原因句皆不得出現口語「阻止了」。
      expect(find.textContaining('阻止了'), findsNothing, reason: code.name);
      expect(find.text('下载安装包'), findsOneWidget, reason: code.name);
      expect(find.text('打开安装包'), findsNothing, reason: code.name);
      expect(find.text('前往发布页面'), findsOneWidget, reason: code.name);

      if (code == SelfUpdateErrorCode.appManagementDenied) {
        // 點「下载安装包」走 downloadOnly: true，驗簽通過後才出現「打开安装包」。
        await tapText(tester, '下载安装包');
        final startCall = native.calls.where((c) => c.method == 'startUpdate').single;
        expect((startCall.arguments as Map)['downloadOnly'], isTrue);

        await native.emitState(tester, {
          'phase': 'manualRequired',
          'build': 440,
          'version': 'pre-0.1.4',
          'errorCode': 'appManagementDenied',
          'canOpenInstaller': true,
          'canRetry': true,
        });
        expect(find.text('打开安装包'), findsOneWidget);
        expect(find.text('下载安装包'), findsNothing);

        await tapText(tester, '打开安装包');
        expect(native.calls.where((c) => c.method == 'openInstaller'), hasLength(1));

        // 若開啟前原生重驗簽章失敗，立刻切入安全失敗並移除「打开安装包」。
        native.onCall = (call) {
          if (call.method == 'openInstaller') {
            throw PlatformException(code: 'signatureInvalid', message: '安装包签名校验未通过，已拒绝打开并删除文件。');
          }
          return _FakeNativeSelfUpdate._useDefault;
        };
        await tapText(tester, '打开安装包');
        expect(find.text('打开安装包'), findsNothing);
        expect(find.textContaining('安装包签名校验失败'), findsOneWidget);
      }

      native.dispose();
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('旧后端或该版无签名档（sigUrl 为空）：退回「下载」交给浏览器，不调用 preflight 或 startUpdate', (tester) async {
    final urls = _setupPlatform(TargetPlatform.macOS);
    final native = _FakeNativeSelfUpdate();
    addTearDown(native.dispose);

    await open(tester, desktop: true, section: SectionId.about, extra: _summaryHandler(_signedSummary(withSig: false)));

    expect(find.text('客户端有新版本 预览版 pre-0.1.4'), findsOneWidget);
    expect(find.text('下载'), findsOneWidget);
    expect(find.text('更新'), findsNothing);
    expect(native.calls.where((c) => c.method == 'preflight' || c.method == 'startUpdate'), isEmpty);

    await tapText(tester, '下载');
    expect(urls.map((u) => '$u'), [_dmgUrl]);
  });

  testWidgets('各失败阶段提示（第 6.2 节）：验签与内容校验失败绝不显示「打开安装包」', (tester) async {
    _setupPlatform(TargetPlatform.macOS);
    final native = _FakeNativeSelfUpdate();
    addTearDown(native.dispose);

    await open(tester, desktop: true, section: SectionId.about, extra: _summaryHandler(_signedSummary()));

    // 1. 網路下載失敗：顯示原因、「重试」「前往发布页面」，無「打开安装包」。
    await native.emitState(tester, {
      'phase': 'failed',
      'build': 440,
      'version': 'pre-0.1.4',
      'errorCode': 'downloadFailed',
      'message': '下载失败：网络连接中断。可点击「重试」继续下载。',
      'canRetry': true,
      'canOpenInstaller': false,
    });
    expect(find.text('下载失败：网络连接中断。可点击「重试」继续下载。'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('前往发布页面'), findsOneWidget);
    expect(find.text('打开安装包'), findsNothing);

    // 2. 大小或 SHA-256 不符：即使假資料錯誤回傳 canOpenInstaller=true 亦絕不顯示「打开安装包」。
    await native.emitState(tester, {
      'phase': 'failed',
      'build': 440,
      'version': 'pre-0.1.4',
      'errorCode': 'checksumMismatch',
      'canRetry': true,
      'canOpenInstaller': true,
    });
    expect(find.text('安装包校验失败，已删除损坏的文件。请重试，或前往发布页面手动下载。'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('打开安装包'), findsNothing);

    // 3. Ed25519 簽章驗證失敗：絕不顯示「打开安装包」。
    await native.emitState(tester, {
      'phase': 'failed',
      'build': 440,
      'version': 'pre-0.1.4',
      'errorCode': 'signatureInvalid',
      'canRetry': true,
      'canOpenInstaller': true,
    });
    expect(find.text('安装包签名校验失败，已中止更新并删除文件。请勿安装来源不明的文件，可稍后重试或前往发布页面核对。'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('前往发布页面'), findsOneWidget);
    expect(find.text('打开安装包'), findsNothing);

    // 4. 掛載 DMG 失敗／新 App 驗證未過：無「重试」、絕不顯示「打开安装包」，僅「前往发布页面」。
    for (final code in ['mountFailed', 'bundleInvalid']) {
      await native.emitState(tester, {
        'phase': 'failed',
        'build': 440,
        'version': 'pre-0.1.4',
        'errorCode': code,
        'canRetry': true,
        'canOpenInstaller': true,
      });
      expect(find.text('安装包内容校验未通过，已中止更新。请前往发布页面核对版本。'), findsOneWidget, reason: code);
      expect(find.text('重试'), findsNothing, reason: code);
      expect(find.text('打开安装包'), findsNothing, reason: code);
      expect(find.text('前往发布页面'), findsOneWidget, reason: code);
    }
  });

  testWidgets('上次替换失败已换回旧版：显示原因并提供「重试」「关闭提示」「前往发布页面」', (tester) async {
    final urls = _setupPlatform(TargetPlatform.macOS);
    final native = _FakeNativeSelfUpdate()
      ..lastErrorReply = {
        'code': 'replaceRolledBack',
        'message': '新版客户端未能正常启动，已自动恢复原版本。',
        'oldBuild': 439,
        'newBuild': 440,
        'timestamp': '2026-12-18T12:00:00Z',
        'canOpenInstaller': false,
      };
    addTearDown(native.dispose);

    await open(tester, desktop: true, section: SectionId.about, extra: _summaryHandler(_signedSummary()));

    expect(find.text('上次自动更新未能完成，已恢复原版本：新版客户端未能正常启动。可重试或前往发布页面手动替换。'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('关闭提示'), findsOneWidget);
    expect(find.text('前往发布页面'), findsOneWidget);

    await tapText(tester, '前往发布页面');
    expect(urls.map((u) => '$u'), [_releasePage]);

    // 點「关闭提示」清除紀錄並回到可更新狀態。
    await tapText(tester, '关闭提示');
    expect(native.calls.where((c) => c.method == 'clearLastError'), hasLength(1));
    expect(find.text('关闭提示'), findsNothing);
    expect(find.text('更新'), findsOneWidget);

    // 重開後測「重试」按鈕：清除上次錯誤並開始下載。
    await tester.pumpWidget(const SizedBox());
    SelfUpdateController.debugReset();
    native.calls.clear();
    native.lastErrorReply = {
      'code': 'appManagementDenied',
      'message': '系统阻止了自动替换。',
      'oldBuild': 439,
      'newBuild': 440,
      'timestamp': '2026-12-18T12:05:00Z',
      'canOpenInstaller': false,
    };
    await open(tester, desktop: true, section: SectionId.about, extra: _summaryHandler(_signedSummary()));
    expect(find.textContaining('系统阻止自动替换'), findsOneWidget);
    expect(find.textContaining('阻止了'), findsNothing);

    await tapText(tester, '重试');
    expect(native.calls.where((c) => c.method == 'clearLastError'), hasLength(1));
    expect(native.calls.where((c) => c.method == 'startUpdate'), hasLength(1));
  });

  testWidgets('非 macOS 平台（iOS、Android、Windows、Linux、网页版）绝不调用 macOS 自更新通道', (tester) async {
    for (final (platform, web, desktop) in [
      (TargetPlatform.iOS, false, false),
      (TargetPlatform.android, false, false),
      (TargetPlatform.windows, false, true),
      (TargetPlatform.linux, false, true),
      // 模擬在 macOS 宿主執行網頁版：即使 defaultTargetPlatform 為 macOS，也不得呼叫原生通道。
      (TargetPlatform.macOS, true, true),
    ]) {
      _setupPlatform(platform);
      if (web) debugClientAboutIsWeb = true;
      final native = _FakeNativeSelfUpdate();

      await open(tester, desktop: desktop, section: SectionId.about, extra: _summaryHandler(_signedSummary()));

      expect(native.calls, isEmpty, reason: '${platform.name} web=$web');
      expect(find.text('更新'), findsNothing, reason: '${platform.name} web=$web');
      if (!web && platform != TargetPlatform.linux) {
        expect(
          find.text(platform == TargetPlatform.iOS ? '下载安装包' : '下载'),
          findsOneWidget,
          reason: '${platform.name} web=$web',
        );
      }

      native.dispose();
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('私有仓库：点击更新前直连 GitHub API 解析 302 免验证预签名地址，重试重新解析，解析失败时展示原因，全程不依赖执行内核', (tester) async {
    _setupPlatform(TargetPlatform.macOS, build: '439', version: 'dev-0.1.3');
    final native = _FakeNativeSelfUpdate();
    addTearDown(native.dispose);

    final store = MemoryStore();
    await store.saveClientDevToken('ghp_private_client_token');

    var batch = 0;
    var assetRequests = 0;
    var failResolve = false;
    final seenAuthHeaders = <String, String?>{};
    DirectClientUpdater.debugSetHttpClientFactory(
      () => _FakeRedirectHttpClient((request) async {
        expect(request.followRedirects, isFalse);
        seenAuthHeaders[request.url.toString()] = request.headers['Authorization'];
        assetRequests++;
        if ((assetRequests - 1) % 3 == 0) batch++;
        if (failResolve) {
          return http.StreamedResponse(
            Stream.value(utf8.encode('{"message":"Bad credentials"}')),
            403,
            request: request,
          );
        }
        final suffix = switch (request.url.pathSegments.last) {
          '101' => 'pkg.dmg',
          '102' => 'pkg.dmg.sha256',
          '103' => 'pkg.dmg.sig',
          _ => 'unknown',
        };
        return http.StreamedResponse(
          const Stream.empty(),
          302,
          request: request,
          headers: {'location': 'https://release-assets.githubusercontent.com/signed/$batch/$suffix?se=999'},
        );
      }),
    );

    final devMacRelease = ClientRelease(
      platform: 'macos',
      build: 440,
      version: 'dev-0.1.4',
      channel: 'dev',
      name: 'Tap-Code-dev-0.1.4-macos-unsigned.dmg',
      size: _dmgSize,
      url: _dmgUrl,
      apiUrl: 'https://api.github.com/repos/example/tap-code/releases/assets/101',
      sha256Url: _shaUrl,
      sha256ApiUrl: 'https://api.github.com/repos/example/tap-code/releases/assets/102',
      sigUrl: _sigUrl,
      sigApiUrl: 'https://api.github.com/repos/example/tap-code/releases/assets/103',
      page: _releasePage,
    );

    final opened = await open(tester, desktop: true, section: SectionId.about);
    opened.prefs
      ..clientDevEnabled = true
      ..clientDevRepo = 'example/tap-code'
      ..clientUpdateChannel = 'dev';
    DirectClientUpdater.instance.attach(prefs: opened.prefs, store: store);
    await DirectClientUpdater.instance.reloadDevTokenState();
    DirectClientUpdater.debugSeedChannel(
      'dev',
      DirectClientChannelSnapshot(
        channel: 'dev',
        repo: 'example/tap-code',
        checkedAt: testNow,
        clients: {'macos': devMacRelease},
        pageUrl: _releasePage,
      ),
    );
    await tester.pumpAndSettle();

    // 1. 首次點擊「更新」：直接向 GitHub API 換取 302 預簽名網址後再交給原生通道，完全不呼叫執行內核的 client-download。
    await tapText(tester, '更新');
    expect(batch, 1);
    expect(opened.workspace.api.requests.where((r) => r.$2.startsWith('/system/update/client-download')), isEmpty);
    expect(seenAuthHeaders.values, everyElement('Bearer ghp_private_client_token'));
    expect(seenAuthHeaders.keys, everyElement(startsWith('https://api.github.com/')));
    final first = native.calls.where((c) => c.method == 'startUpdate').single;
    expect((first.arguments as Map)['url'], 'https://release-assets.githubusercontent.com/signed/1/pkg.dmg?se=999');
    expect(
      (first.arguments as Map)['sha256Url'],
      'https://release-assets.githubusercontent.com/signed/1/pkg.dmg.sha256?se=999',
    );
    expect(
      (first.arguments as Map)['sigUrl'],
      'https://release-assets.githubusercontent.com/signed/1/pkg.dmg.sig?se=999',
    );

    // 2. 下載中斷後點擊「重试」：重新向 GitHub API 請求以取得未過期的預簽名網址。
    await native.emitState(tester, {
      'phase': 'failed',
      'build': 440,
      'version': 'dev-0.1.4',
      'errorCode': 'downloadFailed',
      'message': '下载失败：网络连接中断。可点击「重试」继续下载。',
      'canRetry': true,
      'canOpenInstaller': false,
    });
    await tapText(tester, '重试');
    expect(batch, 2);
    final second = native.calls.where((c) => c.method == 'startUpdate').last;
    expect((second.arguments as Map)['url'], 'https://release-assets.githubusercontent.com/signed/2/pkg.dmg?se=999');

    // 3. GitHub API 回 403 時直接顯示拒絕訪問原因，且不以私有原網址啟動原生下載。
    await native.emitState(tester, {
      'phase': 'failed',
      'build': 440,
      'version': 'dev-0.1.4',
      'errorCode': 'downloadFailed',
      'message': '下载失败：网络连接中断。可点击「重试」继续下载。',
      'canRetry': true,
      'canOpenInstaller': false,
    });
    failResolve = true;
    await tapText(tester, '重试');
    expect(batch, 3);
    expect(native.calls.where((c) => c.method == 'startUpdate'), hasLength(2));
    expect(find.textContaining('GitHub 拒绝访问'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
  });

  // 截圖產生：設 TAP_SELF_UPDATE_SHOTS=<目錄> 並加 --update-goldens 產生 1280×860 淺／深色六種狀態截圖。
  final shotsDir = Platform.environment['TAP_SELF_UPDATE_SHOTS'];
  if (shotsDir != null && shotsDir.isNotEmpty) {
    for (final brightness in Brightness.values) {
      final themeName = brightness.name;
      testWidgets('截图产出（$themeName）', (tester) async {
        Future<void> capture(String fileName) async {
          await expectLater(find.byType(Navigator), matchesGoldenFile('$shotsDir/${fileName}_$themeName.png'));
        }

        // 1. 可更新
        await clearTextCaches();
        _setupPlatform(TargetPlatform.macOS);
        var native = _FakeNativeSelfUpdate();
        final opened = await open(
          tester,
          desktop: true,
          brightness: brightness,
          section: SectionId.about,
          extra: _summaryHandler(_signedSummary()),
        );
        await capture('01_available');

        // 2. 下載中
        await native.emitState(tester, {
          'phase': 'downloading',
          'build': 440,
          'version': 'pre-0.1.4',
          'name': 'Tap-Code-pre-0.1.4-macos-unsigned.dmg',
          'receivedBytes': 19293798,
          'totalBytes': _dmgSize,
        });
        await tester.pump(const Duration(milliseconds: 500));
        await capture('02_downloading');

        // 3. 就緒（含進行中會話不斷線提示）
        opened.workspace.space.sessions = [_runningSession()];
        opened.workspace.notifyListeners();
        await native.emitState(tester, {
          'phase': 'readyToRestart',
          'build': 440,
          'version': 'pre-0.1.4',
          'receivedBytes': _dmgSize,
          'totalBytes': _dmgSize,
          'canOpenInstaller': true,
        });
        await tester.pump(const Duration(milliseconds: 100));
        await capture('03_ready');

        // 4. 不能自動更新（App 管理受限）
        await native.emitState(tester, {
          'phase': 'manualRequired',
          'build': 440,
          'version': 'pre-0.1.4',
          'errorCode': 'appManagementDenied',
          'canOpenInstaller': false,
          'canRetry': true,
        });
        await tester.pump(const Duration(milliseconds: 100));
        await capture('04_manual_required');

        // 5. 驗簽失敗
        await native.emitState(tester, {
          'phase': 'failed',
          'build': 440,
          'version': 'pre-0.1.4',
          'errorCode': 'signatureInvalid',
          'canOpenInstaller': false,
          'canRetry': true,
        });
        await tester.pump(const Duration(milliseconds: 100));
        await capture('05_signature_invalid');

        native.dispose();
        await tester.pumpWidget(const SizedBox());

        // 6. 上次替換失敗已換回舊版
        await clearTextCaches();
        _setupPlatform(TargetPlatform.macOS);
        native = _FakeNativeSelfUpdate()
          ..lastErrorReply = {
            'code': 'replaceRolledBack',
            'message': '新版客户端未能正常启动，已自动恢复原版本。',
            'oldBuild': 439,
            'newBuild': 440,
            'timestamp': '2026-12-18T12:00:00Z',
            'canOpenInstaller': false,
          };
        await open(
          tester,
          desktop: true,
          brightness: brightness,
          section: SectionId.about,
          extra: _summaryHandler(_signedSummary()),
        );
        await capture('06_rolled_back');

        await tapText(tester, '关闭提示');
        native.dispose();
        await tester.pumpWidget(const SizedBox());
      });
    }
  }
}

class _FakeRedirectHttpClient extends http.BaseClient {
  _FakeRedirectHttpClient(this._send);

  final Future<http.StreamedResponse> Function(http.BaseRequest request) _send;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => _send(request);
}
