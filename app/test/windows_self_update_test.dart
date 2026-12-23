// Windows 用戶端 App 內自更新的 Dart 端（lib/platform/self_update_windows_native.dart）：
// 以本機的假 HTTP 伺服器提供安裝檔、.sha256 與 .sig（臨時測試金鑰簽的，見 test/logic/sshsig_test.dart），
// 假的原生端記下呼叫，涵蓋下載、續傳、校驗、驗簽、建置號核對、便攜版只下載、開啟安裝檔前重驗、快取清理與上次失敗紀錄。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/platform/self_update.dart';
import 'package:tap_code/platform/self_update_windows_native.dart';

import 'logic/sshsig_test.dart' show fixturePayload, fixtureSha256, sigMacosA, sigWindowsA, sigWindowsB, testKeyA;

const _name = 'Tap-Code-pre-0.1.4-windows-x64-setup.exe';

class _FakeHost implements WindowsUpdateHost {
  _FakeHost(this.root);

  final Directory root;
  SelfUpdateErrorCode? reason;
  int build = 440;
  WindowsHostResult startReply = const WindowsHostResult(ok: true);
  final calls = <String>[];
  final startArgs = <(String, String, int)>[];

  String get updatesRoot => '${root.path}/updates';
  String get lastErrorFile => '${root.path}/last-update-error.json';

  @override
  Future<WindowsInspection?> inspect({int setupSize = 0}) async {
    calls.add('inspect');
    return WindowsInspection(
      ownBuild: 439,
      exePath: '${root.path}/Programs/Tap-Code/tap_code.exe',
      updatesRoot: updatesRoot,
      lastErrorFile: lastErrorFile,
      reason: reason,
    );
  }

  @override
  Future<int> fileBuild(String path) async {
    calls.add('fileBuild');
    return File(path).existsSync() ? build : 0;
  }

  @override
  Future<WindowsHostResult> startUpdater({
    required String setupPath,
    required String setupSha256,
    required int newBuild,
  }) async {
    calls.add('startUpdater');
    startArgs.add((setupPath, setupSha256, newBuild));
    return startReply;
  }

  @override
  Future<WindowsHostResult> openInstaller({
    required String setupPath,
    required String setupSha256,
    required int newBuild,
  }) async {
    calls.add('openInstaller');
    return const WindowsHostResult(ok: true);
  }
}

/// 本機的假發佈伺服器：/setup.exe 支援 Range；[slow] 時每 50 毫秒送 4 KiB。
class _Server {
  late HttpServer server;
  final payload = fixturePayload();
  String sig = sigWindowsA;
  String sha = '$fixtureSha256  $_name\n';
  bool slow = false;
  final requests = <String>[];
  final ranges = <String>[];

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requests.add(request.uri.path);
      final response = request.response;
      switch (request.uri.path) {
        case '/setup.exe':
          final range = request.headers.value(HttpHeaders.rangeHeader);
          var start = 0;
          if (range != null) {
            ranges.add(range);
            start = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!);
            response.statusCode = HttpStatus.partialContent;
            response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-${payload.length - 1}/${payload.length}',
            );
          }
          if (slow) {
            for (var i = start; i < payload.length; i += 4096) {
              response.add(payload.sublist(i, (i + 4096).clamp(0, payload.length)));
              await response.flush();
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
          } else {
            response.add(payload.sublist(start));
          }
        case '/setup.exe.sha256':
          response.write(sha);
        case '/setup.exe.sig':
          response.write(sig);
        case '/redirect':
          response.statusCode = HttpStatus.found;
          response.headers.set(HttpHeaders.locationHeader, 'http://insecure.example/setup.exe');
        default:
          response.statusCode = HttpStatus.notFound;
      }
      try {
        await response.close();
      } on Object {
        // 客户端取消下載時連線已關閉。
      }
    });
  }

  String url(String path) => 'http://127.0.0.1:${server.port}$path';

  SelfUpdateRequest request({bool downloadOnly = false, String setupPath = '/setup.exe', int? size}) =>
      SelfUpdateRequest(
        build: 440,
        version: 'pre-0.1.4',
        name: _name,
        size: size ?? payload.length,
        url: url(setupPath),
        sha256Url: url('/setup.exe.sha256'),
        sigUrl: url('/setup.exe.sig'),
        downloadOnly: downloadOnly,
      );
}

/// flutter_test 的 binding 會把 HttpClient 換成一律回 400 的替身；這裡要連本機的假伺服器，改回真的。
class _RealHttp extends HttpOverrides {}

Future<SelfUpdateState> _until(WindowsSelfUpdater updater, bool Function(SelfUpdateState) done) {
  if (done(updater.currentState)) return Future.value(updater.currentState);
  return updater.events.firstWhere(done).timeout(const Duration(seconds: 20));
}

bool _settled(SelfUpdateState s) => switch (s.phase) {
  SelfUpdatePhase.readyToRestart || SelfUpdatePhase.failed || SelfUpdatePhase.manualRequired => true,
  _ => false,
};

void main() {
  late Directory root;
  late _FakeHost host;
  late _Server server;
  late WindowsSelfUpdater updater;

  setUp(() async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = _RealHttp();
    addTearDown(() => HttpOverrides.global = previous);
    root = Directory.systemTemp.createTempSync('tap-windows-update-');
    host = _FakeHost(root);
    server = _Server();
    await server.start();
    updater = WindowsSelfUpdater(
      host: host,
      isSupported: () => true,
      trustedKeys: const [testKeyA],
      allowLoopbackHttp: true,
    );
  });

  tearDown(() async {
    updater.dispose();
    await server.server.close(force: true);
    root.deleteSync(recursive: true);
  });

  String setupPath() => '${host.updatesRoot}/440/$_name';

  test('下载、校验 sha256 与签章、核对建置号后就绪，重新启动时交给更新助手', () async {
    final first = await updater.startUpdate(server.request());
    expect(first.phase, SelfUpdatePhase.downloading);
    final state = await _until(updater, _settled);
    expect(state.phase, SelfUpdatePhase.readyToRestart, reason: '${state.errorCode} ${state.message}');
    expect(File(setupPath()).readAsBytesSync(), server.payload);
    expect(File('${setupPath()}.sig').existsSync(), isTrue);
    expect(File('${setupPath()}.part').existsSync(), isFalse);
    expect(host.calls, contains('fileBuild'));

    expect(await updater.applyAndRestart(), isTrue);
    expect(host.startArgs.single, (setupPath(), fixtureSha256, 440));
  });

  test('断点续传：已有的部分以 Range 继续下载', () async {
    Directory('${host.updatesRoot}/440').createSync(recursive: true);
    File('${setupPath()}.part').writeAsBytesSync(server.payload.sublist(0, 30000));
    await updater.startUpdate(server.request());
    final state = await _until(updater, _settled);
    expect(state.phase, SelfUpdatePhase.readyToRestart);
    expect(server.ranges, ['bytes=30000-']);
    expect(File(setupPath()).readAsBytesSync(), server.payload);
  });

  test('签章由不受信任的公钥签署时中止并删除文件', () async {
    server.sig = sigWindowsB;
    await updater.startUpdate(server.request());
    final state = await _until(updater, _settled);
    expect(state.phase, SelfUpdatePhase.failed);
    expect(state.errorCode, SelfUpdateErrorCode.signatureInvalid);
    expect(state.canOpenInstaller, isFalse);
    expect(File(setupPath()).existsSync() || File('${setupPath()}.part').existsSync(), isFalse);
    expect(await updater.applyAndRestart(), isFalse);
    expect(host.calls, isNot(contains('startUpdater')));
  });

  test('macOS 命名空间的签章不能用于 Windows', () async {
    server.sig = sigMacosA;
    await updater.startUpdate(server.request());
    expect((await _until(updater, _settled)).errorCode, SelfUpdateErrorCode.signatureInvalid);
  });

  test('sha256 不符或校验文件的文件名不符时中止并删除文件', () async {
    server.sha = '${'0' * 64}  $_name\n';
    await updater.startUpdate(server.request());
    expect((await _until(updater, _settled)).errorCode, SelfUpdateErrorCode.checksumMismatch);
    expect(File('${setupPath()}.part').existsSync(), isFalse);

    server.sha = '$fixtureSha256  other.exe\n';
    await updater.startUpdate(server.request());
    expect((await _until(updater, _settled)).errorCode, SelfUpdateErrorCode.checksumMismatch);
  });

  test('文件比发布信息大时中止', () async {
    await updater.startUpdate(server.request(size: 1000));
    expect((await _until(updater, _settled)).errorCode, SelfUpdateErrorCode.checksumMismatch);
  });

  test('安装包的建置号与发布信息不符时中止', () async {
    host.build = 441;
    await updater.startUpdate(server.request());
    final state = await _until(updater, _settled);
    expect(state.errorCode, SelfUpdateErrorCode.bundleInvalid);
    expect(File(setupPath()).existsSync(), isFalse);
  });

  test('只接受 HTTPS；重定向到 HTTP 时中止', () async {
    final insecure = WindowsSelfUpdater(host: host, isSupported: () => true, trustedKeys: const [testKeyA]);
    addTearDown(insecure.dispose);
    final state = await insecure.startUpdate(server.request());
    expect(state.errorCode, SelfUpdateErrorCode.insecureUrl);
    expect(server.requests, isEmpty);

    await updater.startUpdate(server.request(setupPath: '/redirect'));
    expect((await _until(updater, _settled)).errorCode, SelfUpdateErrorCode.insecureUrl);
  });

  test('便携版：不自动更新；「下载安装包」校验后可打开安装包，打开前重新校验', () async {
    host.reason = SelfUpdateErrorCode.portableInstall;
    final manual = await updater.startUpdate(server.request());
    expect(manual.phase, SelfUpdatePhase.manualRequired);
    expect(manual.errorCode, SelfUpdateErrorCode.portableInstall);
    expect(server.requests, isEmpty);

    await updater.startUpdate(server.request(downloadOnly: true));
    final ready = await _until(updater, _settled);
    expect(ready.phase, SelfUpdatePhase.manualRequired);
    expect(ready.canOpenInstaller, isTrue);
    expect(ready.errorCode, SelfUpdateErrorCode.portableInstall);
    expect(await updater.applyAndRestart(), isFalse);

    expect(await updater.openInstaller(), isTrue);
    expect(host.calls, contains('openInstaller'));

    // 下載後檔案被改動：打開前的重驗不通過，刪除檔案。
    final file = File(setupPath());
    final bytes = file.readAsBytesSync()..[10] ^= 1;
    file.writeAsBytesSync(bytes);
    await expectLater(
      updater.openInstaller(),
      throwsA(isA<SelfUpdateException>().having((e) => e.code, 'code', SelfUpdateErrorCode.checksumMismatch)),
    );
    expect(file.existsSync(), isFalse);
  });

  test('重新启动前的再次预检未通过时改为手动安装', () async {
    await updater.startUpdate(server.request());
    await _until(updater, _settled);
    host.startReply = const WindowsHostResult(ok: false, code: SelfUpdateErrorCode.otherInstanceSameUser);
    expect(await updater.applyAndRestart(), isFalse);
    expect(updater.currentState.phase, SelfUpdatePhase.manualRequired);
    expect(updater.currentState.errorCode, SelfUpdateErrorCode.otherInstanceSameUser);
    expect(updater.currentState.canOpenInstaller, isTrue);
  });

  test('取消下载后回到闲置并保留已下载的部分', () async {
    server.slow = true;
    await updater.startUpdate(server.request());
    await _until(updater, (s) => s.phase == SelfUpdatePhase.downloading && s.receivedBytes > 0);
    final state = await updater.cancel();
    expect(state.phase, SelfUpdatePhase.idle);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(updater.currentState.phase, SelfUpdatePhase.idle);
    expect(File('${setupPath()}.part').existsSync(), isTrue);
  });

  test('启动时清除不比当前版本新的旧缓存', () async {
    Directory('${host.updatesRoot}/430').createSync(recursive: true);
    File('${host.updatesRoot}/430/tap-code-updater.exe').writeAsStringSync('old');
    Directory('${host.updatesRoot}/439').createSync(recursive: true);
    Directory('${host.updatesRoot}/450').createSync(recursive: true);
    File('${host.updatesRoot}/launched-build').writeAsStringSync('439\n');
    expect((await updater.getState()).phase, SelfUpdatePhase.idle);
    expect(Directory('${host.updatesRoot}/430').existsSync(), isFalse);
    expect(Directory('${host.updatesRoot}/439').existsSync(), isFalse);
    expect(Directory('${host.updatesRoot}/450').existsSync(), isTrue);
    expect(File('${host.updatesRoot}/launched-build').existsSync(), isTrue);
  });

  test('读取并清除更新助手写下的上次失败纪录', () async {
    File(host.lastErrorFile).writeAsStringSync('''{
  "code": "replaceRolledBack",
  "message": "新版客户端未能正常启动，已自动恢复原版本。",
  "oldBuild": 439,
  "newBuild": 440,
  "timestamp": "2026-12-19T08:00:00.000Z",
  "canOpenInstaller": true,
  "installerPath": null
}
''');
    final error = await updater.getLastError();
    expect(error, isNotNull);
    expect(error!.code, SelfUpdateErrorCode.replaceRolledBack);
    expect(error.oldBuild, 439);
    expect(error.newBuild, 440);
    await updater.clearLastError();
    expect(File(host.lastErrorFile).existsSync(), isFalse);
    expect(await updater.getLastError(), isNull);
  });

  test('原生端不存在时视为不支持，不下载', () async {
    final missing = WindowsSelfUpdater(isSupported: () => true);
    addTearDown(missing.dispose);
    TestWidgetsFlutterBinding.ensureInitialized();
    expect((await missing.getState()).phase, SelfUpdatePhase.unsupported);
    expect(missing.isSupported, isFalse);
    expect((await missing.preflight(build: 440, size: 10)).supported, isFalse);
  });
}
