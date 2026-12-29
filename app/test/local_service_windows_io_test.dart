// Windows 本機執行內核的讀檔與執行（lib/platform/local_service_windows.dart）：在暫存目錄裡模擬 %LOCALAPPDATA% 與
// %APPDATA%，以假的執行方式記下每一條命令並照命令改動檔案，確認狀態判斷、命令順序、錯誤說明與監聽位址的還原。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/local_service_windows.dart';
import 'package:tap_code/platform/local_service_windows.dart';

import 'logic/local_service_windows_test.dart' show decodeCommand;

const _ps = r'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe';

class _Call {
  _Call(this.executable, this.arguments, this.environment, this.workingDirectory);
  final String executable;
  final List<String> arguments;
  final Map<String, String> environment;
  final String? workingDirectory;

  /// 經外層 PowerShell 時，內層實際跑的腳本與參數（解回 -EncodedCommand）。
  String get inner {
    if (executable != _ps) return '${executable.split('/').last} ${arguments.join(' ')}';
    final script = decodeCommand(arguments.last);
    final match = RegExp(r"\$psi\.Arguments = '(.*)'").firstMatch(script)!;
    final text = match.group(1)!.replaceAll("''", "'");
    return text.replaceFirst('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File ', '');
  }
}

class _Machine {
  _Machine(this.root) {
    paths = WindowsLocalPaths(localAppData: '${root.path}/Local', appData: '${root.path}/Roaming', separator: '/');
    installer = File('${root.path}/client/data/local-service/install.ps1')..createSync(recursive: true);
    Directory(paths.localAppData).createSync(recursive: true);
    Directory(paths.appData).createSync(recursive: true);
  }

  final Directory root;
  late final WindowsLocalPaths paths;
  late final File installer;
  final calls = <_Call>[];
  bool running = false;
  int servedPid = 4242;
  final tokens = <String>[];

  /// 依命令回傳的結果；沒有設定時照預設的行為改動檔案並回傳成功。
  WindowsRunResult? Function(_Call call)? override;

  void writeInstalled({String listen = '127.0.0.1:3001'}) {
    final release = Directory(paths.releaseDir('pre-0.0.4'))..createSync(recursive: true);
    File('${release.path}/tap-code-server.exe').writeAsStringSync('exe');
    File('${release.path}/tap-code.ps1').writeAsStringSync('# ps1');
    File('${release.path}/release.json').writeAsStringSync('{"version":"pre-0.0.4","serverVersion":"573"}');
    File(paths.currentFile).writeAsStringSync('pre-0.0.4\n');
    Directory(paths.configDir).createSync(recursive: true);
    File(paths.envFile).writeAsStringSync('TAP_CODE_LISTEN=$listen\n');
    Directory(paths.dataDir).createSync(recursive: true);
  }

  Future<WindowsRunResult> run(
    String executable,
    List<String> arguments, {
    required Map<String, String> environment,
    String? workingDirectory,
    required Duration timeout,
  }) async {
    final call = _Call(executable, arguments, environment, workingDirectory);
    calls.add(call);
    final custom = override?.call(call);
    if (custom != null) return custom;
    final inner = call.inner;
    if (inner.contains('install.ps1')) {
      writeInstalled();
      return const WindowsRunResult(code: 0, stdout: '状态：已安装，未启动');
    }
    if (inner.endsWith('tap-code.ps1 --name tap-code start') || inner.endsWith('--name tap-code restart')) {
      File(paths.pidFile).writeAsStringSync('{"pid":4242,"exe":"x","startedAt":"t"}\n');
      running = true;
      return const WindowsRunResult(code: 0, stdout: '执行内核已启动（PID 4242，监听 127.0.0.1:3001）。');
    }
    if (inner.endsWith('--name tap-code stop')) {
      running = false;
      return const WindowsRunResult(code: 0);
    }
    if (inner.endsWith('--name tap-code update')) return const WindowsRunResult(code: 0);
    if (inner.contains('--name tap-code uninstall')) {
      running = false;
      Directory(paths.releasesDir).deleteSync(recursive: true);
      File(paths.currentFile).deleteSync();
      File(paths.envFile).deleteSync();
      return const WindowsRunResult(code: 0);
    }
    if (inner.contains('token create')) {
      final id = 't${tokens.length + 1}';
      tokens.add(id);
      return WindowsRunResult(code: 0, stdout: '{"id":"$id","token":"secret-$id","label":"x"}\n');
    }
    if (inner.contains('token revoke')) return const WindowsRunResult(code: 0);
    return const WindowsRunResult(code: 99, stderr: 'unexpected');
  }

  WindowsLocalService service({
    WindowsBindProbe? bindProbe,
    String? testListen,
    Duration stopWait = const Duration(milliseconds: 200),
  }) => WindowsLocalService(
    paths: paths,
    environment: const {
      'Path': r'C:\Windows',
      'TAP_CODE_SESSION': 's1',
      'TAP_CODE_LISTEN': '0.0.0.0:9',
      'PSModulePath': r'C:\pwsh7',
    },
    powershell: _ps,
    installer: installer.path,
    releaseRepo: 'tapaixx/Tap-Code',
    testListen: testListen,
    loginRecord: () async => '${root.path}/support/local-service-login.json',
    workingDirectory: paths.localAppData,
    runner: run,
    bindProbe: bindProbe ?? (host, port) async => null,
    healthProbe: (host, port) async => running ? '{"ok":true,"pid":$servedPid}' : null,
    lanLister: () async => const [('以太网', '192.168.1.20'), ('vEthernet (WSL)', '172.20.0.1')],
    stopWait: stopWait,
    pollInterval: const Duration(milliseconds: 20),
  );

  Map<String, Object?> loginIds() =>
      jsonDecode(File('${root.path}/support/local-service-login.json').readAsStringSync()) as Map<String, Object?>;
}

void main() {
  late Directory root;
  late _Machine machine;

  setUp(() {
    root = Directory.systemTemp.createTempSync('tap-win-local-');
    machine = _Machine(root);
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('未安裝時的狀態：可以安裝、預設監聽位址與區域網位址', () async {
    final status = await machine.service().run('status');
    expect(status['installed'], isFalse);
    expect(status['running'], isFalse);
    expect(status['canInstall'], isTrue);
    expect(status['address'], '127.0.0.1:3001');
    expect(status['lanAddresses'], ['192.168.1.20', '172.20.0.1']);
    expect(status['lanInterfaces'], {'192.168.1.20': '以太网', '172.20.0.1': 'vEthernet (WSL)'});
    expect(status['serviceMode'], 'none');
    expect(status.containsKey('managedUninstall'), isFalse);
    expect(machine.calls, isEmpty);

    machine.installer.deleteSync();
    expect((await machine.service().run('status'))['canInstall'], isFalse);
  });

  test('安裝：先跑 install.ps1（不啟動、不建首次憑據），再以 tap-code.ps1 啟動；環境不帶會話的變數', () async {
    final status = await machine.service().run('install', preview: true);
    expect(machine.calls.map((call) => call.inner), [
      '${machine.installer.path} -Name tap-code -NoStart -NoCredential -Preview',
      '${machine.paths.releaseDir('pre-0.0.4')}/tap-code.ps1 --name tap-code start',
    ]);
    for (final call in machine.calls) {
      expect(call.executable, _ps);
      expect(call.workingDirectory, machine.paths.localAppData);
      expect(call.environment.keys, isNot(contains('TAP_CODE_SESSION')));
      expect(call.environment.keys, isNot(contains('TAP_CODE_LISTEN')));
      expect(call.environment.keys, isNot(contains('PSModulePath')));
      expect(call.environment['TAP_CODE_REPO'], 'tapaixx/Tap-Code');
      expect(call.environment['GH_PROMPT_DISABLED'], '1');
    }
    expect(status['installed'], isTrue);
    expect(status['running'], isTrue);
    expect(status['version'], '573');
    expect(status['serviceMode'], 'logonTask');
    expect(status['managedUninstall'], isTrue);
  });

  test('安裝前試綁監聽位址：被占用時直接說明，不執行腳本', () async {
    final service = machine.service(bindProbe: (host, port) async => port == 3001 ? 10048 : null);
    await expectLater(
      service.run('install'),
      throwsA(
        isA<WindowsLocalServiceFailure>().having(
          (e) => e.message,
          'message',
          '监听地址 127.0.0.1:3001 已被其他程序占用，tap-code 未能启动。请停止占用该端口的程序后重试。',
        ),
      ),
    );
    expect(machine.calls, isEmpty);
  });

  test('測試實例改用指定的監聽位址', () async {
    await machine.service(testListen: '127.0.0.1:3191').run('install');
    expect(machine.calls.first.inner, endsWith('-Name tap-code -NoStart -NoCredential -Listen 127.0.0.1:3191'));
  });

  test('安裝失敗只顯示認得的原因', () async {
    machine.override = (call) => const WindowsRunResult(
      code: 1,
      stdout: r'==> 正在下载 C:\Users\amy',
      stderr: 'tap-code: 无法访问 example/tap-code：私有仓库需要登录。请在终端执行 gh auth login 后重试。',
    );
    await expectLater(
      machine.service().run('install'),
      throwsA(
        isA<WindowsLocalServiceFailure>().having((e) => e.message, 'message', startsWith('无法访问 example/tap-code：')),
      ),
    );
    machine.override = (call) => const WindowsRunResult(code: -1, timedOut: true);
    await expectLater(
      machine.service().run('install'),
      throwsA(isA<WindowsLocalServiceFailure>().having((e) => e.message, 'message', '操作超时。请查看执行内核日志后重试。')),
    );
    machine.override = (call) => throw const ProcessException('powershell.exe', []);
    await expectLater(
      machine.service().run('install'),
      throwsA(
        isA<WindowsLocalServiceFailure>().having((e) => e.message, 'message', contains('无法启动 Windows PowerShell')),
      ),
    );
  });

  test('是否在跑以健康檢查回應的 PID 核對 PID 紀錄', () async {
    machine.writeInstalled();
    File(machine.paths.pidFile).writeAsStringSync('{"pid":4242}');
    machine.running = true;
    expect((await machine.service().run('status'))['running'], isTrue);
    machine.servedPid = 777; // 同一個埠上是別的程式
    expect((await machine.service().run('status'))['running'], isFalse);
    File(machine.paths.pidFile).deleteSync();
    machine.servedPid = 4242;
    expect((await machine.service().run('status'))['running'], isFalse);
  });

  test('停止後等到健康檢查不再回應；一直在跑時說明尚未停止', () async {
    machine.writeInstalled();
    File(machine.paths.pidFile).writeAsStringSync('{"pid":4242}');
    machine.running = true;
    final stopped = await machine.service().run('stop');
    expect(stopped['running'], isFalse);
    expect(machine.calls.single.inner, endsWith('tap-code.ps1 --name tap-code stop'));

    machine.running = true;
    machine.override = (call) => const WindowsRunResult(code: 0);
    await expectLater(
      machine.service().run('stop'),
      throwsA(isA<WindowsLocalServiceFailure>().having((e) => e.message, 'message', '本机执行内核尚未停止，请稍后重试')),
    );
  });

  test('啟動前試綁：網卡位址不存在時直接說明', () async {
    machine.writeInstalled(listen: '192.168.9.9:3001');
    final service = machine.service(bindProbe: (host, port) async => host == '192.168.9.9' ? 10049 : null);
    final status = await service.run('status');
    expect(status['addressAvailable'], isFalse);
    await expectLater(
      service.run('start'),
      throwsA(
        isA<WindowsLocalServiceFailure>().having(
          (e) => e.message,
          'message',
          '本机没有网络地址 192.168.9.9，无法监听 192.168.9.9:3001。请选择当前可用的局域网地址。',
        ),
      ),
    );
    expect(machine.calls, isEmpty);
  });

  test('登入：建立自己的憑據（不進命令列以外的地方），撤銷上一次的，回傳回環位址', () async {
    machine.writeInstalled(listen: '0.0.0.0:3105');
    await expectLater(
      machine.service().run('login'),
      throwsA(isA<WindowsLocalServiceFailure>().having((e) => e.message, 'message', '请先启动本机执行内核')),
    );
    File(machine.paths.pidFile).writeAsStringSync('{"pid":4242}');
    machine.running = true;
    final first = await machine.service().run('login');
    expect(first['address'], 'http://127.0.0.1:3105');
    expect(first['credential'], 'secret-t1');
    final exe = '${machine.paths.releaseDir('pre-0.0.4')}/tap-code-server.exe';
    expect(machine.calls.single.executable, exe);
    expect(machine.calls.single.arguments, [
      '--data-dir',
      machine.paths.dataDir,
      'token',
      'create',
      '--label',
      'Windows · Tap Code',
    ]);
    expect(machine.loginIds(), {'tap-code': 't1'});

    machine.calls.clear();
    final second = await machine.service().run('login');
    expect(second['credential'], 'secret-t2');
    expect(machine.calls.map((call) => call.arguments.sublist(2)), [
      ['token', 'create', '--label', 'Windows · Tap Code'],
      ['token', 'revoke', 't1'],
    ]);
    expect(machine.loginIds(), {'tap-code': 't2'});
  });

  test('卸載：非互動確認，保留資料目錄並忘記登入憑據的紀錄', () async {
    machine.writeInstalled();
    File(machine.paths.pidFile).writeAsStringSync('{"pid":4242}');
    machine.running = true;
    await machine.service().run('login');
    machine.calls.clear();
    final status = await machine.service().run('uninstall');
    expect(
      machine.calls.single.inner,
      endsWith('tap-code.ps1 --name tap-code uninstall --yes --confirm-name tap-code'),
    );
    expect(status['installed'], isFalse);
    expect(status['managedUninstall'], isTrue);
    expect(Directory(machine.paths.dataDir).existsSync(), isTrue);
    expect(machine.loginIds(), isEmpty);

    machine.writeInstalled();
    machine.override = (call) => const WindowsRunResult(code: 1, stderr: '雜訊\ntap-code: 路径不是目录联结，拒绝删除：x');
    await expectLater(
      machine.service().run('uninstall'),
      throwsA(
        isA<WindowsLocalServiceFailure>().having((e) => e.message, 'message', '卸载失败（退出码 1）：tap-code: 路径不是目录联结，拒绝删除：x'),
      ),
    );
  });

  test('更新與重啟照 tap-code.ps1 的命令執行', () async {
    machine.writeInstalled();
    File(machine.paths.pidFile).writeAsStringSync('{"pid":4242}');
    machine.running = true;
    await machine.service().run('update');
    await machine.service().run('restart');
    expect(machine.calls.map((call) => call.inner.split(' ').skip(1).join(' ')), [
      '--name tap-code update',
      '--name tap-code restart',
    ]);
  });

  test('設定監聽位址：停止時只改 server.env（保留其他設定），運行中時重啟', () async {
    machine.writeInstalled();
    File(machine.paths.envFile)
        .writeAsStringSync('# 註解\nTAP_CODE_LISTEN=127.0.0.1:3001\nTAP_CODE_ORIGIN=https://a.example\n');
    final stopped = await machine.service().run('configureListen', address: '0.0.0.0:3105');
    expect(stopped['address'], '0.0.0.0:3105');
    expect(
      File(machine.paths.envFile).readAsStringSync(),
      '# 註解\nTAP_CODE_LISTEN=0.0.0.0:3105\nTAP_CODE_ORIGIN=https://a.example\n',
    );
    expect(machine.calls, isEmpty);

    File(machine.paths.pidFile).writeAsStringSync('{"pid":4242}');
    machine.running = true;
    await machine.service().run('configureListen', address: '192.168.1.20:3105');
    expect(machine.calls.single.inner, endsWith('--name tap-code restart'));
    expect(File(machine.paths.envFile).readAsStringSync(), contains('TAP_CODE_LISTEN=192.168.1.20:3105\n'));

    await expectLater(
      machine.service().run('configureListen', address: 'localhost:3001'),
      throwsA(isA<WindowsLocalServiceFailure>().having((e) => e.message, 'message', '格式有误，请输入明确的 IPv4:端口，不支持主机名')),
    );
  });

  test('設定監聽位址：埠被占用時不改設定；重啟失敗時還原並再重啟一次', () async {
    machine.writeInstalled();
    File(machine.paths.pidFile).writeAsStringSync('{"pid":4242}');
    machine.running = true;
    final busy = machine.service(bindProbe: (host, port) async => port == 3200 ? 10048 : null);
    await expectLater(
      busy.run('configureListen', address: '127.0.0.1:3200'),
      throwsA(
        isA<WindowsLocalServiceFailure>().having(
          (e) => e.message,
          'message',
          '监听地址 127.0.0.1:3200 已被其他程序占用，tap-code 未能启动。请改用其他端口，或停止占用该端口的程序。',
        ),
      ),
    );
    expect(File(machine.paths.envFile).readAsStringSync(), 'TAP_CODE_LISTEN=127.0.0.1:3001\n');

    var restarts = 0;
    machine.override = (call) {
      if (!call.inner.endsWith('restart')) return null;
      restarts++;
      if (restarts == 1) {
        machine.running = false;
        return const WindowsRunResult(code: 1, stderr: 'tap-code: 执行内核重启后未通过健康检查');
      }
      machine.running = true;
      return const WindowsRunResult(code: 0);
    };
    await expectLater(
      machine.service().run('configureListen', address: '127.0.0.1:3300'),
      throwsA(
        isA<WindowsLocalServiceFailure>().having(
          (e) => e.message,
          'message',
          '应用监听地址 127.0.0.1:3300 失败，已恢复原监听设置。请查看内核日志，确认端口未被占用。',
        ),
      ),
    );
    expect(restarts, 2);
    expect(File(machine.paths.envFile).readAsStringSync(), 'TAP_CODE_LISTEN=127.0.0.1:3001\n');
  });

  test('另一項操作進行中時不同時執行', () async {
    machine.writeInstalled();
    final gate = Completer<void>();
    final service = machine.service();
    machine.override = (call) => null;
    final slow = WindowsLocalService(
      paths: machine.paths,
      environment: const {},
      powershell: _ps,
      installer: machine.installer.path,
      runner: (executable, arguments, {required environment, workingDirectory, required timeout}) async {
        await gate.future;
        return const WindowsRunResult(code: 0);
      },
      bindProbe: (host, port) async => null,
      healthProbe: (host, port) async => null,
      lanLister: () async => const [],
    );
    final first = slow.run('update');
    await expectLater(
      slow.run('status'),
      throwsA(isA<WindowsLocalServiceFailure>().having((e) => e.code, 'code', 'busy')),
    );
    gate.complete();
    await first;
    expect((await service.run('status'))['installed'], isTrue);
  });

  test('執行方式：程序結束後不等仍被子程序拿著的管道，輸出照 UTF-8 解讀', () async {
    final watch = Stopwatch()..start();
    final result = await runWindowsProcess(
      '/bin/sh',
      ['-c', r'printf "\357\273\277中文\r\n"; printf "tap-code: 错\n" >&2; sleep 4 & exit 3'],
      environment: Platform.environment,
      timeout: const Duration(seconds: 20),
    );
    watch.stop();
    expect(result.code, 3);
    expect(result.stdout, '中文\n');
    expect(result.stderr, 'tap-code: 错\n');
    expect(result.timedOut, isFalse);
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 3500)));

    final slow = await runWindowsProcess(
      '/bin/sh',
      ['-c', 'sleep 5'],
      environment: Platform.environment,
      timeout: const Duration(milliseconds: 300),
    );
    expect(slow.timedOut, isTrue);
  }, testOn: 'linux || mac-os');
}
