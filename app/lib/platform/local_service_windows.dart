// Windows 用戶端管理本機執行內核：狀態直接讀檔與健康檢查判斷（不必每次開 PowerShell），安裝、啟停、更新、卸載交給
// 隨用戶端附上的 scripts/install.ps1 與已安裝版本的 tap-code.ps1，登入憑據直接呼叫 tap-code-server.exe。
// 只用 dart:io，不匯入 Flutter：驗收工具可以 `dart compile exe` 後在 Windows 上直接呼叫同一份程式。
// 規矩與 Mac（macos/Runner/LocalService.swift）相同：只從正式的 Release 下載並核對 .sha256（由 install.ps1 負責）、
// 以目前使用者執行、不把憑據放進命令列或日誌、失敗時只顯示已知的原因。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../logic/local_service.dart';
import '../logic/local_service_windows.dart';

/// 一次執行的結果。
class WindowsRunResult {
  const WindowsRunResult({required this.code, this.stdout = '', this.stderr = '', this.timedOut = false});
  final int code;
  final String stdout;
  final String stderr;
  final bool timedOut;

  String get output => stderr.isEmpty ? stdout : (stdout.isEmpty ? stderr : '$stdout\n$stderr');
}

typedef WindowsRunner = Future<WindowsRunResult> Function(
  String executable,
  List<String> arguments, {
  required Map<String, String> environment,
  String? workingDirectory,
  required Duration timeout,
});

/// 試綁 `host:port`：成功時 null，失敗時回傳錯誤碼（Windows 是 WSA 錯誤碼）。
typedef WindowsBindProbe = Future<int?> Function(String host, int port);

/// 讀 `http://host:port/healthz`：回應 2xx 時回傳內容，否則 null。
typedef WindowsHealthProbe = Future<String?> Function(String host, int port);

/// 列出本機網卡的 `(網卡名稱, IPv4 位址)`。
typedef WindowsLanLister = Future<List<(String, String)>> Function();

const _maxOutput = 65536;

/// 預設的執行方式。腳本啟動的執行內核會繼承管道的寫入端（.NET 的 Process.Start 一律繼承可繼承的控制代碼），
/// 管道因此等不到結尾：程序結束後最多再等 1.5 秒讀完輸出，之後不再等。執行內核自己的輸出在它自己的隱藏主控台，
/// 不會寫進這條管道。
Future<WindowsRunResult> runWindowsProcess(
  String executable,
  List<String> arguments, {
  required Map<String, String> environment,
  String? workingDirectory,
  required Duration timeout,
}) async {
  final process = await Process.start(
    executable,
    arguments,
    environment: environment,
    includeParentEnvironment: false,
    workingDirectory: workingDirectory,
  );
  unawaited(process.stdin.close().catchError((Object _) {}));
  final out = _Tail();
  final err = _Tail();
  final outDone = Completer<void>();
  final errDone = Completer<void>();
  final outSub = process.stdout.listen(out.add, onDone: outDone.complete, onError: (Object _) {});
  final errSub = process.stderr.listen(err.add, onDone: errDone.complete, onError: (Object _) {});
  var timedOut = false;
  int code;
  try {
    code = await process.exitCode.timeout(timeout);
  } on TimeoutException {
    // 只結束外層的 PowerShell：不能結束整個程序樹，它可能已啟動要一直跑下去的執行內核。
    timedOut = true;
    process.kill();
    code = -1;
  }
  await Future.wait([outDone.future, errDone.future])
      .timeout(const Duration(milliseconds: 1500), onTimeout: () => const []);
  await outSub.cancel();
  await errSub.cancel();
  return WindowsRunResult(code: code, stdout: out.text, stderr: err.text, timedOut: timedOut);
}

class _Tail {
  final _bytes = <int>[];
  void add(List<int> chunk) {
    _bytes.addAll(chunk);
    if (_bytes.length > _maxOutput) _bytes.removeRange(0, _bytes.length - _maxOutput);
  }

  String get text {
    var decoded = utf8.decode(_bytes, allowMalformed: true);
    if (decoded.startsWith('\uFEFF')) decoded = decoded.substring(1);
    return decoded.replaceAll('\r\n', '\n');
  }
}

Future<int?> _defaultBindProbe(String host, int port) async {
  try {
    final socket = await ServerSocket.bind(host, port);
    await socket.close();
    return null;
  } on SocketException catch (error) {
    return error.osError?.errorCode ?? -1;
  }
}

Future<String?> _defaultHealthProbe(String host, int port) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 2)
    ..findProxy = null;
  try {
    final request = await client
        .getUrl(Uri(scheme: 'http', host: host, port: port, path: '/healthz'))
        .timeout(const Duration(seconds: 2));
    final response = await request.close().timeout(const Duration(seconds: 2));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      await response.drain<void>();
      return null;
    }
    return await response.transform(utf8.decoder).join().timeout(const Duration(seconds: 2));
  } on Object {
    return null;
  } finally {
    client.close(force: true);
  }
}

Future<List<(String, String)>> _defaultLanLister() async {
  try {
    final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
    return [
      for (final item in interfaces)
        for (final address in item.addresses) (item.name, address.address),
    ];
  } on Object {
    return const [];
  }
}

class WindowsLocalService implements WindowsLocalBackend {
  WindowsLocalService({
    required this.paths,
    required this.environment,
    required this.powershell,
    this.installer,
    this.releaseRepo = '',
    this.testListen,
    this.loginRecord,
    this.workingDirectory,
    WindowsRunner? runner,
    WindowsBindProbe? bindProbe,
    WindowsHealthProbe? healthProbe,
    WindowsLanLister? lanLister,
    this.stopWait = const Duration(seconds: 10),
    this.pollInterval = const Duration(milliseconds: 250),
  }) : runner = runner ?? runWindowsProcess,
       bindProbe = bindProbe ?? _defaultBindProbe,
       healthProbe = healthProbe ?? _defaultHealthProbe,
       lanLister = lanLister ?? _defaultLanLister;

  /// 目前的 Windows 使用者：%LOCALAPPDATA%、%APPDATA% 底下的實例；安裝程式是用戶端附上的
  /// `data\local-service\install.ps1`（app/windows/CMakeLists.txt 的安裝規則）。
  factory WindowsLocalService.system({
    String releaseRepo = '',
    Future<String?> Function()? loginRecord,
    String name = windowsLocalInstance,
    String? testListen,
  }) {
    final env = Platform.environment;
    final systemRoot = env['SystemRoot'] ?? r'C:\Windows';
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final localAppData = env['LOCALAPPDATA'] ?? '';
    return WindowsLocalService(
      paths: WindowsLocalPaths(localAppData: localAppData, appData: env['APPDATA'] ?? '', name: name),
      environment: Map.of(env),
      powershell: '$systemRoot\\System32\\WindowsPowerShell\\v1.0\\powershell.exe',
      installer: '$exeDir\\data\\local-service\\install.ps1',
      releaseRepo: releaseRepo,
      testListen: testListen,
      loginRecord: loginRecord,
      // 不在安裝目錄裡執行：卸載會刪掉版本資料夾。
      workingDirectory: localAppData.isEmpty ? null : localAppData,
    );
  }

  final WindowsLocalPaths paths;
  final Map<String, String> environment;
  final String powershell;
  final String? installer;
  final String releaseRepo;

  /// debug 建置的測試實例改用的監聽位址（見 lib/platform/local_service.dart）。
  final String? testListen;

  /// 用戶端記住自己建的登入憑據 id 的檔案（下次登入時撤銷舊的）。
  final Future<String?> Function()? loginRecord;
  final String? workingDirectory;
  final WindowsRunner runner;
  final WindowsBindProbe bindProbe;
  final WindowsHealthProbe healthProbe;
  final WindowsLanLister lanLister;
  final Duration stopWait;
  final Duration pollInterval;

  bool _working = false;

  static const _shortTimeout = Duration(minutes: 3);
  static const _longTimeout = Duration(minutes: 30);

  @override
  Future<Map<String, Object?>> run(
    String action, {
    bool preview = false,
    String? channel,
    String? address,
    String? devRepo,
    String? devToken,
  }) async {
    if (_working) throw const WindowsLocalServiceFailure('请等待当前操作完成', code: 'busy');
    _working = true;
    try {
      return await _perform(
        action,
        preview: preview,
        channel: channel,
        address: address,
        devRepo: devRepo,
        devToken: devToken,
      );
    } finally {
      _working = false;
    }
  }

  Future<Map<String, Object?>> _perform(
    String action, {
    required bool preview,
    String? channel,
    String? address,
    String? devRepo,
    String? devToken,
  }) async {
    if (action == 'status') return status();
    if (paths.localAppData.isEmpty || paths.appData.isEmpty) {
      throw const WindowsLocalServiceFailure('无法确定当前用户的安装目录（未设置 LOCALAPPDATA 或 APPDATA）。');
    }
    switch (action) {
      case 'install':
        final targetChannel = channel ?? (preview ? 'preview' : 'stable');
        return _install(channel: targetChannel, devRepo: devRepo, devToken: devToken);
      case 'login':
        return _login();
      case 'configureListen':
        return _configureListen(address ?? '');
      case 'start' || 'restart' || 'stop' || 'update' || 'uninstall':
        return _manage(action);
      default:
        throw const WindowsLocalServiceFailure('不支持的本机操作');
    }
  }

  // ---- 狀態 ----

  Future<String?> _readText(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return null;
      return await file.readAsString();
    } on Object {
      return null;
    }
  }

  /// 正在用的版本資料夾（同 Get-TapActiveReleaseDir）：先看 current.txt，再看 current 目錄聯結。
  Future<String?> activeRelease() async {
    final name = parseWindowsCurrentRelease(await _readText(paths.currentFile) ?? '');
    if (name != null && await Directory(paths.releaseDir(name)).exists()) return paths.releaseDir(name);
    if (await Directory(paths.currentLink).exists()) return paths.currentLink;
    return null;
  }

  Future<Map<String, String>> _serverEnv() async => parseWindowsServerEnv(await _readText(paths.envFile) ?? '');

  String _listen(Map<String, String> env) {
    final value = env['TAP_CODE_LISTEN']?.trim() ?? '';
    return value.isEmpty ? windowsDefaultListen : value;
  }

  /// 執行內核是否在跑：PID 紀錄裡的程序回應了健康檢查（回應裡的 pid 與紀錄相同；舊版沒有 pid 時只看有回應）。
  Future<bool> _running(String listen) async {
    final pid = parseWindowsPidRecord(await _readText(paths.pidFile) ?? '');
    if (pid == null) return false;
    final target = windowsHealthTarget(listen);
    final body = await healthProbe(target.host, target.port);
    final served = body == null ? null : parseWindowsHealthz(body);
    return served != null && (served == 0 || served == pid);
  }

  /// 設定的網卡位址目前是否存在（試綁埠 0）；只有「位址不存在」算 false，判斷不了時 null。
  Future<bool?> _addressAvailable(String listen, {required bool running}) async {
    if (running) return true;
    final parsed = tryParseLocalListen(listen);
    if (parsed == null) return null;
    if (parsed.isWildcard || parsed.isLoopback) return true;
    final code = await bindProbe(parsed.host, 0);
    if (code == null) return true;
    return classifyWindowsBindError(code) == WindowsBindProblem.unavailable ? false : null;
  }

  Future<Map<String, Object?>> status() async {
    final release = await activeRelease();
    final installed = release != null && await File(paths.join(release, 'tap-code-server.exe')).exists();
    final env = await _serverEnv();
    final listen = _listen(env);
    final running = installed && await _running(listen);
    final version = installed
        ? parseWindowsReleaseVersion(await _readText(paths.join(release, 'release.json')) ?? '')
        : '';
    final lan = windowsLanInterfaces(await lanLister());
    final canInstall = installer != null && await File(installer!).exists();
    final info = <String, Object?>{
      'installed': installed,
      'running': running,
      'version': version,
      'address': listen,
      'canInstall': canInstall,
      'lanAddresses': lan.addresses,
      'lanInterfaces': lan.interfaces,
      'serviceMode': installed ? 'logonTask' : 'none',
      'canMigrate': false,
    };
    final available = await _addressAvailable(listen, running: running);
    if (available != null) info['addressAvailable'] = available;
    // Windows 的卸載腳本一律移除部署設定（server.env、登入啟動工作），保留資料目錄。
    if (installed) info['managedUninstall'] = true;
    return info;
  }

  // ---- 執行腳本 ----

  Future<WindowsRunResult> _script(
    String script,
    List<String> arguments, {
    required Duration timeout,
    String? installChannel,
    String? devRepo,
    String? devToken,
  }) async {
    final env = windowsScriptEnvironment(
      environment,
      releaseRepo: releaseRepo,
      serverEnv: await _serverEnv(),
      installChannel: installChannel,
      devRepo: devRepo,
      devToken: devToken,
    );
    try {
      return await runner(
        powershell,
        windowsWrapperArguments(powershell: powershell, script: script, arguments: arguments),
        environment: env,
        workingDirectory: workingDirectory,
        timeout: timeout,
      );
    } on ProcessException {
      throw const WindowsLocalServiceFailure('无法启动 Windows PowerShell。请确认系统组件完整后重试。');
    }
  }

  Future<WindowsRunResult> _checked(
    String script,
    List<String> arguments, {
    Duration timeout = _shortTimeout,
    String? installChannel,
    String? devRepo,
    String? devToken,
  }) async {
    final result = await _script(
      script,
      arguments,
      timeout: timeout,
      installChannel: installChannel,
      devRepo: devRepo,
      devToken: devToken,
    );
    if (result.timedOut) throw const WindowsLocalServiceFailure('操作超时。请查看执行内核日志后重试。');
    if (result.code != 0) throw WindowsLocalServiceFailure(classifyWindowsScriptFailure(result.output, result.code));
    return result;
  }

  Future<String> _manageScript() async {
    final release = await activeRelease();
    final script = release == null ? null : paths.join(release, 'tap-code.ps1');
    if (script == null || !await File(script).exists()) {
      throw const WindowsLocalServiceFailure('未找到本机执行内核的部署工具');
    }
    return script;
  }

  /// 啟動前試綁設定的位址：被占用時直接說明，不必等 25 秒的健康檢查逾時。
  Future<void> _precheckStart(String listen, {required bool installed}) async {
    final parsed = tryParseLocalListen(listen);
    if (parsed == null) return;
    final code = await bindProbe(parsed.host, parsed.port);
    if (code == null) return;
    final problem = classifyWindowsBindError(code);
    throw WindowsLocalServiceFailure(
      windowsBindProblemMessage(
        problem,
        formatted: parsed.formatted,
        host: parsed.host,
        name: paths.name,
        installed: installed,
        code: code,
      ),
    );
  }

  Future<Map<String, Object?>> _install({required String channel, String? devRepo, String? devToken}) async {
    final current = await status();
    if (current['installed'] == true) throw const WindowsLocalServiceFailure('本机执行内核已安装，请选择更新或启动');
    if (current['canInstall'] != true) throw const WindowsLocalServiceFailure('此构建未包含安装程序，请使用发布版客户端');
    String? normalizedRepo;
    if (channel == 'dev') {
      final checkedRepo = normalizeDevRepoSlug(devRepo ?? '');
      if (checkedRepo.error != null) throw WindowsLocalServiceFailure(checkedRepo.error!);
      normalizedRepo = checkedRepo.slug;
    }
    await _precheckStart(testListen ?? current['address']! as String, installed: false);
    await _checked(
      installer!,
      windowsInstallArguments(
        name: paths.name,
        preview: channel == 'preview',
        dev: channel == 'dev',
        listen: testListen,
      ),
      timeout: _longTimeout,
      installChannel: channel,
      devRepo: normalizedRepo,
      devToken: devToken,
    );
    await _checked(await _manageScript(), windowsManageArguments('start', name: paths.name));
    return status();
  }

  Future<Map<String, Object?>> _manage(String command) async {
    final current = await status();
    if (current['installed'] != true) throw const WindowsLocalServiceFailure('未找到本机执行内核的部署工具');
    final script = await _manageScript();
    if (command == 'start' && current['running'] != true) {
      await _precheckStart(current['address']! as String, installed: true);
    }
    if (command == 'uninstall') {
      final result = await _script(
        script,
        windowsManageArguments('uninstall', name: paths.name),
        timeout: _shortTimeout,
      );
      if (result.timedOut || result.code != 0) {
        throw WindowsLocalServiceFailure(windowsUninstallFailure(result.stderr, result.stdout, result.code));
      }
      await _forgetLogin();
      return {...await status(), 'managedUninstall': true};
    }
    await _checked(
      script,
      windowsManageArguments(command, name: paths.name),
      timeout: command == 'update' ? _longTimeout : _shortTimeout,
    );
    if (command == 'stop') {
      final deadline = DateTime.now().add(stopWait);
      while (true) {
        final after = await status();
        if (after['running'] != true) return after;
        if (DateTime.now().isAfter(deadline)) throw const WindowsLocalServiceFailure('本机执行内核尚未停止，请稍后重试');
        await Future<void>.delayed(pollInterval);
      }
    }
    return status();
  }

  // ---- 登入 ----

  Future<File?> _loginFile() async {
    final path = await loginRecord?.call();
    return path == null || path.isEmpty ? null : File(path);
  }

  Future<Map<String, String>> _loginIds(File file) async {
    try {
      final data = jsonDecode(await file.readAsString());
      if (data is Map) {
        return {
          for (final entry in data.entries)
            if (entry.key is String && entry.value is String) entry.key as String: entry.value as String,
        };
      }
    } on Object {
      // 沒有紀錄或格式不對：當成沒有記住任何憑據。
    }
    return {};
  }

  Future<void> _saveLoginIds(File file, Map<String, String> ids) async {
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(jsonEncode(ids), flush: true);
    await temp.rename(file.path);
  }

  Future<void> _forgetLogin() async {
    final file = await _loginFile();
    if (file == null || !await file.exists()) return;
    final ids = await _loginIds(file);
    if (ids.remove(paths.name) != null) await _saveLoginIds(file, ids);
  }

  Future<WindowsRunResult> _server(String release, List<String> arguments) async {
    final exe = paths.join(release, 'tap-code-server.exe');
    try {
      return await runner(
        exe,
        ['--data-dir', paths.dataDir, ...arguments],
        environment: windowsScriptEnvironment(environment),
        workingDirectory: workingDirectory,
        timeout: const Duration(seconds: 30),
      );
    } on ProcessException {
      throw const WindowsLocalServiceFailure('无法创建本机登录凭据');
    }
  }

  Future<Map<String, Object?>> _login() async {
    final info = await status();
    final port = windowsListenPort(info['address'] as String? ?? '');
    final release = await activeRelease();
    if (info['installed'] != true || info['running'] != true || port == null || release == null) {
      throw const WindowsLocalServiceFailure('请先启动本机执行内核');
    }
    final created = await _server(release, ['token', 'create', '--label', windowsLoginLabel]);
    final token = created.code == 0 ? parseWindowsTokenCreate(created.stdout) : null;
    if (token == null) throw const WindowsLocalServiceFailure('无法创建本机登录凭据');
    final file = await _loginFile();
    if (file != null) {
      final ids = await _loginIds(file);
      final old = ids[paths.name];
      if (old != null && old != token.id) {
        try {
          await _server(release, ['token', 'revoke', old]);
        } on WindowsLocalServiceFailure {
          // 撤銷舊的失敗不影響這次登入。
        }
      }
      ids[paths.name] = token.id;
      try {
        await _saveLoginIds(file, ids);
      } on FileSystemException {
        // 記不住時下次不撤銷舊的；不影響這次登入。
      }
    }
    return {...info, 'address': 'http://127.0.0.1:$port', 'credential': token.token};
  }

  // ---- 監聽位址 ----

  /// 與 tap-code.ps1 的 Enter-TapDeployLock 互斥：它以 FileShare.None 開同一個檔，這邊開著時它開不了，反之亦然。
  /// 只在讀寫 server.env 時持有；呼叫 restart 前要放開，不然 restart 會等這把鎖。
  Future<T> _withDeployLock<T>(Future<T> Function() body) async {
    await Directory(paths.installDir).create(recursive: true);
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    RandomAccessFile handle;
    while (true) {
      try {
        handle = await File(paths.deployLock).open(mode: FileMode.append);
        break;
      } on FileSystemException {
        if (DateTime.now().isAfter(deadline)) {
          throw const WindowsLocalServiceFailure('本机执行内核的另一项更新或维护操作正在进行，请稍后重试。');
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
    }
    try {
      return await body();
    } finally {
      await handle.close();
    }
  }

  Future<void> _writeEnv(String? text) async {
    final file = File(paths.envFile);
    if (text == null) {
      if (await file.exists()) await file.delete();
      return;
    }
    await Directory(paths.configDir).create(recursive: true);
    final temp = File(paths.join(paths.configDir, '.server.env.${DateTime.now().microsecondsSinceEpoch}'));
    try {
      await temp.writeAsString(text, flush: true);
      await temp.rename(file.path);
    } on FileSystemException {
      if (await temp.exists()) await temp.delete();
      throw const WindowsLocalServiceFailure('无法保存本机执行内核配置文件');
    }
  }

  Future<Map<String, Object?>> _configureListen(String raw) async {
    final current = await status();
    if (current['installed'] != true) throw const WindowsLocalServiceFailure('未找到本机执行内核的部署工具');
    final script = await _manageScript();
    final checked = validateLocalListenAddress(raw);
    final parsed = checked.parsed;
    if (parsed == null) throw WindowsLocalServiceFailure(checked.error ?? '格式有误');
    final wasRunning = current['running'] == true;
    final currentAddress = current['address'] as String? ?? windowsDefaultListen;
    final env = await _serverEnv();
    if (env['TAP_CODE_LISTEN'] == parsed.formatted && currentAddress == parsed.formatted) return current;

    for (final probe in windowsListenProbes(target: parsed, currentAddress: currentAddress, running: wasRunning)) {
      final code = await bindProbe(probe.host, probe.port);
      if (code == null) continue;
      final problem = classifyWindowsBindError(code);
      if (problem == WindowsBindProblem.inUse && probe.ignoreInUse) continue;
      throw WindowsLocalServiceFailure(
        windowsBindProblemMessage(
          problem,
          formatted: probe.formatted,
          host: probe.host,
          name: paths.name,
          pairedFor: probe.pairedFor,
          code: code,
        ),
      );
    }

    final previous = await _withDeployLock(() async {
      final text = await _readText(paths.envFile);
      await _writeEnv(updateWindowsServerEnv(text, 'TAP_CODE_LISTEN', parsed.formatted));
      return (text: text, listen: parseWindowsServerEnv(text ?? '')['TAP_CODE_LISTEN']);
    });

    if (wasRunning) {
      final result = await _script(script, windowsManageArguments('restart', name: paths.name), timeout: _shortTimeout);
      if (result.timedOut || result.code != 0) {
        var envRestored = false;
        try {
          envRestored = await _withDeployLock(() async {
            if (!await Directory(paths.configDir).exists()) return false;
            final now = await _readText(paths.envFile);
            final restored = previous.listen != null
                ? updateWindowsServerEnv(now, 'TAP_CODE_LISTEN', previous.listen!)
                : previous.text == null
                ? removeWindowsServerEnvKey(now, 'TAP_CODE_LISTEN')
                : removeWindowsServerEnvKey(now, 'TAP_CODE_LISTEN') ?? '';
            await _writeEnv(restored);
            return true;
          });
        } on WindowsLocalServiceFailure {
          envRestored = false;
        }
        var serviceRestored = false;
        if (envRestored) {
          final again = await _script(
            script,
            windowsManageArguments('restart', name: paths.name),
            timeout: _shortTimeout,
          );
          serviceRestored = again.code == 0 && (await status())['running'] == true;
        }
        throw WindowsLocalServiceFailure(
          windowsListenFailureMessage(
            formatted: parsed.formatted,
            envRestored: envRestored,
            serviceRestored: serviceRestored,
          ),
        );
      }
    }
    return status();
  }
}

/// lib/platform/local_service.dart 經條件匯入取得的建構方式（網頁版的替身見 local_service_windows_none.dart）。
WindowsLocalBackend createWindowsLocalBackend({
  required String releaseRepo,
  required Future<String?> Function() loginRecord,
  String name = windowsLocalInstance,
  String? testListen,
}) =>
    WindowsLocalService.system(releaseRepo: releaseRepo, loginRecord: loginRecord, name: name, testListen: testListen);

/// 讀用戶端程序的環境變數（debug 建置選測試實例用）。
String? windowsTestEnvironment(String key) => Platform.environment[key];
