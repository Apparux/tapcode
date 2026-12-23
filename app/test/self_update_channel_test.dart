import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/platform/self_update.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = SelfUpdateChannel.defaultChannel;

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  group('非 macOS 平台一律回不支援且不呼叫通道', () {
    for (final platform in [TargetPlatform.iOS, TargetPlatform.android, TargetPlatform.linux, TargetPlatform.windows]) {
      test('${platform.name} 平台所有方法不觸發通道', () async {
        debugDefaultTargetPlatformOverride = platform;
        final calls = <String>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
          call,
        ) async {
          calls.add(call.method);
          return null;
        });

        final updater = SelfUpdateChannel();
        addTearDown(updater.dispose);

        expect(SelfUpdateChannel.supported, isFalse);
        expect(updater.isSupported, isFalse);
        expect(updater.currentState, SelfUpdateState.unsupported);

        final pre = await updater.preflight(build: 500, size: 40000000);
        expect(pre.supported, isFalse);
        expect(pre.canAutoUpdate, isFalse);
        expect(pre.reasonCode, SelfUpdateErrorCode.unsupported);

        expect(await updater.getState(), SelfUpdateState.unsupported);
        expect(
          await updater.startUpdate(
            const SelfUpdateRequest(
              build: 500,
              name: 'Tap-Code-pre-0.1.5-macos-unsigned.dmg',
              size: 40000000,
              url: 'https://example.com/a.dmg',
              sha256Url: 'https://example.com/a.dmg.sha256',
              sigUrl: 'https://example.com/a.dmg.sig',
            ),
          ),
          SelfUpdateState.unsupported,
        );
        expect(await updater.cancel(), SelfUpdateState.unsupported);
        expect(await updater.discardStaged(), SelfUpdateState.unsupported);
        expect(await updater.applyAndRestart(), isFalse);
        expect(await updater.openInstaller(), isFalse);
        expect(await updater.getLastError(), isNull);
        await updater.clearLastError();

        expect(calls, isEmpty);
      });
    }
  });

  group('macOS 平台透過通道正常互動與解析狀態', () {
    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    });

    test('preflight 傳遞參數並解析各類無法自動更新原因碼（含 App 管理 EPERM）', () async {
      final calls = <MethodCall>[];
      var nextReply = <String, Object?>{
        'supported': true,
        'canAutoUpdate': true,
        'ownBuild': 439,
        'appPath': '/Applications/Tap Code.app',
      };

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return nextReply;
      });

      final updater = SelfUpdateChannel();
      addTearDown(updater.dispose);

      expect(SelfUpdateChannel.supported, isTrue);
      final ok = await updater.preflight(build: 440, size: 39845888);
      expect(ok.supported, isTrue);
      expect(ok.canAutoUpdate, isTrue);
      expect(ok.ownBuild, 439);
      expect(ok.appPath, '/Applications/Tap Code.app');
      expect(ok.reasonCode, isNull);
      expect(calls.single.method, 'preflight');
      expect(calls.single.arguments, {'build': 440, 'size': 39845888});

      nextReply = {
        'supported': true,
        'canAutoUpdate': false,
        'ownBuild': 439,
        'appPath': '/Applications/Tap Code.app',
        'reasonCode': 'appManagementDenied',
        'message': '系统阻止了自动替换。请在「系统设置 → 隐私与安全性 → App 管理」中允许「Tap Code」后重试，或打开安装包手动替换。',
      };
      final denied = await updater.preflight(build: 440, size: 39845888);
      expect(denied.canAutoUpdate, isFalse);
      expect(denied.reasonCode, SelfUpdateErrorCode.appManagementDenied);
      expect(denied.message, contains('App 管理'));

      nextReply = {
        'supported': true,
        'canAutoUpdate': false,
        'ownBuild': 439,
        'appPath': '/Applications/Tap Code.app',
        'reasonCode': 'insufficientSpace',
        'message': '磁盘可用空间不足（需至少 450 MB），无法自动更新。请清理磁盘空间后重试，或打开安装包手动替换。',
        'requiredBytes': 471859200,
      };
      final lowSpace = await updater.preflight(build: 440, size: 39845888);
      expect(lowSpace.reasonCode, SelfUpdateErrorCode.insufficientSpace);
      expect(lowSpace.requiredBytes, 471859200);
    });

    test('startUpdate、原生 stateChanged 事件流、applyAndRestart、cancel 與 discardStaged', () async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return switch (call.method) {
          'startUpdate' => <String, Object?>{
            'phase': 'checking',
            'build': 440,
            'version': 'pre-0.1.4',
            'name': 'Tap-Code-pre-0.1.4-macos-unsigned.dmg',
            'receivedBytes': 0,
            'totalBytes': 1000,
            'canOpenInstaller': false,
            'canRetry': false,
          },
          'applyAndRestart' => true,
          'openInstaller' => true,
          'cancel' => <String, Object?>{
            'phase': 'idle',
            'build': 440,
            'receivedBytes': 0,
            'totalBytes': 1000,
            'canOpenInstaller': false,
            'canRetry': true,
            'errorCode': 'cancelled',
          },
          'discardStaged' => <String, Object?>{
            'phase': 'idle',
            'receivedBytes': 0,
            'totalBytes': 0,
            'canOpenInstaller': false,
            'canRetry': false,
          },
          'getState' => <String, Object?>{
            'phase': 'readyToRestart',
            'build': 440,
            'version': 'pre-0.1.4',
            'receivedBytes': 1000,
            'totalBytes': 1000,
            'canOpenInstaller': true,
            'canRetry': false,
          },
          _ => null,
        };
      });

      final updater = SelfUpdateChannel();
      addTearDown(updater.dispose);

      final received = <SelfUpdateState>[];
      final sub = updater.events.listen(received.add);
      addTearDown(sub.cancel);

      final initial = await updater.startUpdate(
        const SelfUpdateRequest(
          build: 440,
          version: 'pre-0.1.4',
          name: 'Tap-Code-pre-0.1.4-macos-unsigned.dmg',
          size: 1000,
          url: 'https://github.com/example/a.dmg',
          sha256Url: 'https://github.com/example/a.dmg.sha256',
          sigUrl: 'https://github.com/example/a.dmg.sig',
        ),
      );
      expect(initial.phase, SelfUpdatePhase.checking);
      expect(initial.phase.isActive, isTrue);
      expect(calls.first.arguments, {
        'build': 440,
        'name': 'Tap-Code-pre-0.1.4-macos-unsigned.dmg',
        'size': 1000,
        'url': 'https://github.com/example/a.dmg',
        'sha256Url': 'https://github.com/example/a.dmg.sha256',
        'sigUrl': 'https://github.com/example/a.dmg.sig',
        'version': 'pre-0.1.4',
        'downloadOnly': false,
      });

      // 模擬原生推送下載進度與就緒事件。
      Future<void> pushNativeState(Map<String, Object?> payload) async {
        final encoded = const StandardMethodCodec().encodeMethodCall(MethodCall('stateChanged', payload));
        await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
          SelfUpdateChannel.channelName,
          encoded,
          (_) {},
        );
      }

      await pushNativeState({
        'phase': 'downloading',
        'build': 440,
        'version': 'pre-0.1.4',
        'receivedBytes': 500,
        'totalBytes': 1000,
        'canOpenInstaller': false,
        'canRetry': false,
      });
      await pushNativeState({
        'phase': 'readyToRestart',
        'build': 440,
        'version': 'pre-0.1.4',
        'receivedBytes': 1000,
        'totalBytes': 1000,
        'canOpenInstaller': true,
        'canRetry': false,
      });
      await Future<void>.delayed(Duration.zero);

      expect(received, hasLength(2));
      expect(received[0].phase, SelfUpdatePhase.downloading);
      expect(received[0].progress, 0.5);
      expect(received[1].phase, SelfUpdatePhase.readyToRestart);
      expect(received[1].progress, 1.0);
      expect(received[1].canOpenInstaller, isTrue);
      expect(updater.currentState, received[1]);

      expect(
        await updater.getState(),
        SelfUpdateState.fromMap(const {
          'phase': 'readyToRestart',
          'build': 440,
          'version': 'pre-0.1.4',
          'receivedBytes': 1000,
          'totalBytes': 1000,
          'canOpenInstaller': true,
          'canRetry': false,
        }),
      );
      expect(await updater.applyAndRestart(), isTrue);
      expect(await updater.openInstaller(), isTrue);
      expect((await updater.cancel()).errorCode, SelfUpdateErrorCode.cancelled);
      expect((await updater.discardStaged()).phase, SelfUpdatePhase.idle);
    });

    test('安全失敗狀態在解析層強制禁止開啟安裝包，且 PlatformException 轉為結構化例外', () async {
      final tamperedState = SelfUpdateState.fromMap(const {
        'phase': 'failed',
        'build': 440,
        'receivedBytes': 1000,
        'totalBytes': 1000,
        'canOpenInstaller': true,
        'canRetry': true,
        'errorCode': 'signatureInvalid',
        'message': '安装包签名校验失败，已中止更新并删除文件。',
      });
      expect(tamperedState.errorCode, SelfUpdateErrorCode.signatureInvalid);
      expect(tamperedState.errorCode!.isSecurityFailure, isTrue);
      expect(tamperedState.canOpenInstaller, isFalse);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'openInstaller') {
          throw PlatformException(code: 'signatureInvalid', message: '安装包签名校验未通过，已拒绝打开并删除文件。');
        }
        if (call.method == 'applyAndRestart') {
          throw PlatformException(code: 'someFutureCode', message: '未知原生错误');
        }
        return null;
      });

      final updater = SelfUpdateChannel();
      addTearDown(updater.dispose);

      await expectLater(
        updater.openInstaller(),
        throwsA(
          isA<SelfUpdateException>()
              .having((e) => e.code, 'code', SelfUpdateErrorCode.signatureInvalid)
              .having((e) => e.message, 'message', contains('签名校验未通过')),
        ),
      );
      await expectLater(
        updater.applyAndRestart(),
        throwsA(isA<SelfUpdateException>().having((e) => e.code, 'code', SelfUpdateErrorCode.unknown)),
      );
    });

    test('getLastError 與 clearLastError 正確讀取與清除回滾記錄', () async {
      var stored = <String, Object?>{
        'code': 'replaceRolledBack',
        'message': '新版客户端未能正常启动，已自动恢复原版本。',
        'oldBuild': 439,
        'newBuild': 440,
        'timestamp': '2026-12-18T16:00:00Z',
        'canOpenInstaller': true,
      };
      var cleared = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getLastError') return cleared ? null : stored;
        if (call.method == 'clearLastError') {
          cleared = true;
          return null;
        }
        return null;
      });

      final updater = SelfUpdateChannel();
      addTearDown(updater.dispose);

      final err = await updater.getLastError();
      expect(err, isNotNull);
      expect(err!.code, SelfUpdateErrorCode.replaceRolledBack);
      expect(err.oldBuild, 439);
      expect(err.newBuild, 440);
      expect(err.canOpenInstaller, isTrue);

      await updater.clearLastError();
      expect(await updater.getLastError(), isNull);

      // 安全錯誤在解析層強制禁止開啟安裝包。
      final tampered = SelfUpdateLastError.fromMap({
        'code': 'signatureInvalid',
        'message': '签名校验失败',
        'oldBuild': 439,
        'newBuild': 440,
        'timestamp': '2026-12-18T16:00:00Z',
        'canOpenInstaller': true,
      });
      expect(tampered.canOpenInstaller, isFalse);
    });

    test('未註冊原生插件時（MissingPluginException）安全退回不支援', () async {
      final updater = SelfUpdateChannel();
      addTearDown(updater.dispose);

      expect((await updater.preflight()).supported, isFalse);
      expect(await updater.getState(), SelfUpdateState.unsupported);
      expect(await updater.applyAndRestart(), isFalse);
      expect(await updater.openInstaller(), isFalse);
      expect(await updater.getLastError(), isNull);
      await updater.clearLastError();
    });
  });
}
