// Windows 用戶端在 App 內自己更新的原生實作。
// 與 macOS 用同一套狀態與畫面（SelfUpdateChannel 的介面），差別在分工：下載、sha256 與 SSHSIG 簽章核對在 Dart 端做，
// 原生端（app/windows/runner/self_update_channel.cpp，通道 tap-code/self-update-windows）只負責安裝位置預檢、
// 讀取安裝檔的建置號、重新核對後啟動更新助手（tap-code-updater.exe），以及以互動模式開啟安裝檔。
// 主程式退出後由更新助手以靜默模式執行安裝檔、確認新版能啟動，失敗時換回舊版。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../logic/client_update_pubkeys.dart';
import '../logic/proxy.dart';
import '../logic/sshsig.dart';
import 'self_update.dart';

SelfUpdateChannel createWindowsSelfUpdater() => WindowsSelfUpdater();

/// 原生端的安裝位置預檢結果（runner/self_update_channel.cpp 的 inspect）。
@immutable
class WindowsInspection {
  const WindowsInspection({
    required this.ownBuild,
    required this.exePath,
    required this.updatesRoot,
    required this.lastErrorFile,
    this.reason,
    this.requiredBytes,
  });

  final int ownBuild;
  final String exePath;

  /// %LOCALAPPDATA%\Tap-Code\updates：下載的安裝檔放在其中以建置號命名的資料夾。
  final String updatesRoot;
  final String lastErrorFile;

  /// 不能自動更新的原因；null 表示可以。
  final SelfUpdateErrorCode? reason;
  final int? requiredBytes;

  factory WindowsInspection.fromMap(Map<Object?, Object?> map) {
    final reason = SelfUpdateErrorCode.fromWire(map['reason']);
    int read(String key) => (map[key] as num?)?.toInt() ?? 0;
    int? required;
    if (reason == SelfUpdateErrorCode.insufficientSpace) {
      required = read('installFreeBytes') < read('requiredInstallBytes')
          ? read('requiredInstallBytes')
          : read('requiredCacheBytes');
    }
    return WindowsInspection(
      ownBuild: read('ownBuild'),
      exePath: map['exePath'] as String? ?? '',
      updatesRoot: map['updatesRoot'] as String? ?? '',
      lastErrorFile: map['lastErrorFile'] as String? ?? '',
      reason: reason,
      requiredBytes: required,
    );
  }
}

/// 原生端回覆 startUpdater／openInstaller 的結果。
@immutable
class WindowsHostResult {
  const WindowsHostResult({required this.ok, this.code, this.detail = ''});

  const WindowsHostResult.unavailable() : ok = false, code = SelfUpdateErrorCode.unsupported, detail = '';

  final bool ok;
  final SelfUpdateErrorCode? code;
  final String detail;

  factory WindowsHostResult.fromMap(Map<Object?, Object?>? map) {
    if (map == null) return const WindowsHostResult.unavailable();
    return WindowsHostResult(
      ok: map['ok'] == true,
      code: SelfUpdateErrorCode.fromWire(map['code']),
      detail: map['detail'] as String? ?? '',
    );
  }
}

/// 原生端的介面；測試換成假的。
abstract class WindowsUpdateHost {
  /// 原生通道不存在（例如舊版 runner、測試環境）時回 null。
  Future<WindowsInspection?> inspect({int setupSize = 0});

  /// 執行檔版本資源 FILEVERSION 第四段（內部建置號），讀不到時為 0。
  Future<int> fileBuild(String path);

  /// 重新核對安裝檔、複製並啟動更新助手；成功後原生端自己關閉視窗。
  Future<WindowsHostResult> startUpdater({
    required String setupPath,
    required String setupSha256,
    required int newBuild,
  });

  /// 重新核對後以互動模式執行安裝檔。
  Future<WindowsHostResult> openInstaller({
    required String setupPath,
    required String setupSha256,
    required int newBuild,
  });
}

class MethodChannelWindowsUpdateHost implements WindowsUpdateHost {
  const MethodChannelWindowsUpdateHost([this.channel = defaultChannel]);

  static const channelName = 'tap-code/self-update-windows';
  static const MethodChannel defaultChannel = MethodChannel(channelName);

  final MethodChannel channel;

  @override
  Future<WindowsInspection?> inspect({int setupSize = 0}) async {
    try {
      final map = await channel.invokeMapMethod<Object?, Object?>('inspect', <String, Object?>{'setupSize': setupSize});
      return map == null ? null : WindowsInspection.fromMap(map);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<int> fileBuild(String path) async {
    try {
      return await channel.invokeMethod<int>('fileBuild', <String, Object?>{'path': path}) ?? 0;
    } on MissingPluginException {
      return 0;
    } on PlatformException {
      return 0;
    }
  }

  Future<WindowsHostResult> _call(String method, Map<String, Object?> args) async {
    try {
      return WindowsHostResult.fromMap(await channel.invokeMapMethod<Object?, Object?>(method, args));
    } on MissingPluginException {
      return const WindowsHostResult.unavailable();
    } on PlatformException catch (e) {
      return WindowsHostResult(ok: false, code: SelfUpdateErrorCode.unknown, detail: e.message ?? e.code);
    }
  }

  @override
  Future<WindowsHostResult> startUpdater({
    required String setupPath,
    required String setupSha256,
    required int newBuild,
  }) => _call('startUpdater', <String, Object?>{
    'setupPath': setupPath,
    'setupSha256': setupSha256,
    'newBuild': newBuild,
  });

  @override
  Future<WindowsHostResult> openInstaller({
    required String setupPath,
    required String setupSha256,
    required int newBuild,
  }) => _call('openInstaller', <String, Object?>{
    'setupPath': setupPath,
    'setupSha256': setupSha256,
    'newBuild': newBuild,
  });
}

/// 下載中止的原因（轉成介面上的錯誤碼）。
class WindowsDownloadException implements Exception {
  const WindowsDownloadException(this.code, this.message);

  final SelfUpdateErrorCode code;
  final String message;

  @override
  String toString() => 'WindowsDownloadException(${code.name}: $message)';
}

/// 取消下載用的旗標；[abort] 由下載實作設定，用來立刻關閉連線。
class WindowsDownloadCancel {
  var _cancelled = false;
  void Function()? abort;

  bool get cancelled => _cancelled;

  void cancel() {
    _cancelled = true;
    abort?.call();
  }
}

/// 把 [url] 下載到 [target]：只接受 https（含轉址），超過 [maxBytes] 即中止；
/// [resume] 為 true 且檔案已有部分內容時以 Range 續傳。
typedef WindowsFetch = Future<void> Function(
  Uri url,
  File target, {
  required int maxBytes,
  required WindowsDownloadCancel cancel,
  bool resume,
  void Function(int received)? onProgress,
});

/// 以 dart:io 的 HttpClient 下載。[allowLoopbackHttp] 只給測試用（本機的假伺服器）。
WindowsFetch httpWindowsFetch({bool allowLoopbackHttp = false, Duration idleTimeout = const Duration(seconds: 60)}) {
  bool allowed(Uri url) =>
      url.scheme == 'https' ||
      (allowLoopbackHttp && url.scheme == 'http' && (url.host == '127.0.0.1' || url.host == 'localhost'));

  return (
    Uri url,
    File target, {
    required int maxBytes,
    required WindowsDownloadCancel cancel,
    bool resume = false,
    void Function(int received)? onProgress,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 30)
      ..autoUncompress = false
      ..userAgent = 'Tap-Code-Client'
      ..findProxy = (uri) => resolveProxyForUri(uri, Platform.environment);
    cancel.abort = () => client.close(force: true);
    try {
      var current = url;
      var offset = resume && target.existsSync() ? target.lengthSync() : 0;
      if (offset > maxBytes) {
        target.deleteSync();
        offset = 0;
      }
      for (var hop = 0; ; hop++) {
        if (!allowed(current)) {
          throw const WindowsDownloadException(SelfUpdateErrorCode.insecureUrl, 'insecure url');
        }
        if (cancel.cancelled) throw const WindowsDownloadException(SelfUpdateErrorCode.cancelled, 'cancelled');
        final request = await client.getUrl(current);
        request.followRedirects = false;
        if (offset > 0) request.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-');
        final response = await request.close();
        if (response.isRedirect) {
          final location = response.headers.value(HttpHeaders.locationHeader);
          await response.drain<void>();
          if (location == null || hop >= 5) {
            throw const WindowsDownloadException(SelfUpdateErrorCode.downloadFailed, '下载地址重定向次数过多');
          }
          current = current.resolve(location);
          continue;
        }
        if (response.statusCode == HttpStatus.requestedRangeNotSatisfiable && offset > 0 && offset == maxBytes) {
          await response.drain<void>();
          return;
        }
        var append = false;
        if (response.statusCode == HttpStatus.partialContent && offset > 0) {
          final range = response.headers.value(HttpHeaders.contentRangeHeader) ?? '';
          if (!range.startsWith('bytes $offset-')) {
            await response.drain<void>();
            throw const WindowsDownloadException(SelfUpdateErrorCode.downloadFailed, '服务器返回的续传位置有误');
          }
          append = true;
        } else if (response.statusCode != HttpStatus.ok) {
          await response.drain<void>();
          throw WindowsDownloadException(SelfUpdateErrorCode.downloadFailed, '服务器返回 HTTP ${response.statusCode}');
        }
        var received = append ? offset : 0;
        final sink = target.openWrite(mode: append ? FileMode.append : FileMode.write);
        try {
          await for (final chunk in response.timeout(idleTimeout)) {
            if (cancel.cancelled) throw const WindowsDownloadException(SelfUpdateErrorCode.cancelled, 'cancelled');
            received += chunk.length;
            if (received > maxBytes) {
              throw const WindowsDownloadException(SelfUpdateErrorCode.checksumMismatch, '文件大小与发布信息不符');
            }
            sink.add(chunk);
            onProgress?.call(received);
          }
        } finally {
          await sink.flush();
          await sink.close();
        }
        return;
      }
    } on WindowsDownloadException {
      rethrow;
    } on TimeoutException {
      throw const WindowsDownloadException(SelfUpdateErrorCode.downloadFailed, '连接超时');
    } on Object catch (_) {
      if (cancel.cancelled) throw const WindowsDownloadException(SelfUpdateErrorCode.cancelled, 'cancelled');
      throw const WindowsDownloadException(SelfUpdateErrorCode.downloadFailed, '网络连接中断');
    } finally {
      cancel.abort = null;
      client.close(force: true);
    }
  };
}

/// 一次讀完檔案、同時算 SHA-256（對 .sha256）與 SHA-512（對 SSHSIG）。在背景 isolate 執行。
Future<(String, List<int>)> _hashFile(String path) => Isolate.run(() {
  final sha256Sink = _DigestSink();
  final sha512Sink = _DigestSink();
  final sha256 = crypto.sha256.startChunkedConversion(sha256Sink);
  final sha512 = crypto.sha512.startChunkedConversion(sha512Sink);
  final file = File(path).openSync();
  try {
    final buffer = Uint8List(1 << 20);
    while (true) {
      final read = file.readIntoSync(buffer);
      if (read <= 0) break;
      final chunk = Uint8List.sublistView(buffer, 0, read);
      sha256.add(chunk);
      sha512.add(chunk);
    }
  } finally {
    file.closeSync();
  }
  sha256.close();
  sha512.close();
  return (sha256Sink.value.toString(), sha512Sink.value.bytes);
});

class _DigestSink implements Sink<crypto.Digest> {
  late crypto.Digest value;

  @override
  void add(crypto.Digest data) => value = data;

  @override
  void close() {}
}

/// 解析 `.sha256`：「<64 位十六進位>  <檔名>」，檔名可省略；有檔名時必須與附件名相同。
String? parseSha256File(String text, String expectedName) {
  final line = const LineSplitter().convert(text.trim()).firstOrNull?.trim() ?? '';
  final parts = line.split(RegExp(r'\s+'));
  if (parts.isEmpty) return null;
  final hex = parts.first.toLowerCase();
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(hex)) return null;
  if (parts.length >= 2) {
    final name = parts[1].startsWith('*') ? parts[1].substring(1) : parts[1];
    if (name != expectedName) return null;
  }
  return hex;
}

final _setupNamePattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*\.exe$');

/// 已下載並通過校驗的安裝檔。
@immutable
class _Prepared {
  const _Prepared({required this.path, required this.sha256, required this.build, required this.signature});

  final String path;
  final String sha256;
  final int build;
  final String signature;
}

/// Windows 版的自更新實作，介面與 macOS 的 [SelfUpdateChannel] 相同，供 SelfUpdateController 使用。
class WindowsSelfUpdater implements SelfUpdateChannel {
  WindowsSelfUpdater({
    WindowsUpdateHost? host,
    WindowsFetch? fetch,
    bool Function()? isSupported,
    List<String>? trustedKeys,
    this._maxSetupBytes = 1024 * 1024 * 1024,
    @visibleForTesting bool allowLoopbackHttp = false,
  }) : _host = host ?? const MethodChannelWindowsUpdateHost(),
       _fetch = fetch ?? httpWindowsFetch(allowLoopbackHttp: allowLoopbackHttp),
       _isSupported = isSupported ?? _defaultSupported,
       _trustedKeys = trustedKeys ?? clientUpdatePublicKeys,
       _allowLoopbackHttp = allowLoopbackHttp;

  static bool _defaultSupported() => !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  final WindowsUpdateHost _host;
  final WindowsFetch _fetch;
  final bool Function() _isSupported;
  final List<String> _trustedKeys;
  final int _maxSetupBytes;
  final bool _allowLoopbackHttp;
  final StreamController<SelfUpdateState> _events = StreamController<SelfUpdateState>.broadcast();

  SelfUpdateState _state = SelfUpdateState.idle;
  WindowsInspection? _inspection;
  WindowsDownloadCancel? _download;
  _Prepared? _prepared;
  var _hostUnavailable = false;
  var _purged = false;
  var _disposed = false;

  @override
  bool get isSupported => _isSupported() && !_hostUnavailable;

  @override
  SelfUpdateState get currentState => isSupported ? _state : SelfUpdateState.unsupported;

  @override
  Stream<SelfUpdateState> get events => _events.stream;

  @override
  void ensureListening() {}

  void _emit(SelfUpdateState next) {
    _state = next;
    if (!_disposed) _events.add(next);
  }

  SelfUpdateState _with(
    SelfUpdateRequest request,
    SelfUpdatePhase phase, {
    int received = 0,
    bool canOpenInstaller = false,
    bool canRetry = false,
    SelfUpdateErrorCode? errorCode,
    String? message,
    int? requiredBytes,
  }) => SelfUpdateState(
    phase: phase,
    build: request.build,
    version: request.version,
    name: request.name,
    receivedBytes: received,
    totalBytes: request.size,
    canOpenInstaller: canOpenInstaller,
    canRetry: canRetry,
    errorCode: errorCode,
    message: message,
    requiredBytes: requiredBytes,
  );

  Future<WindowsInspection?> _inspect({int size = 0}) async {
    final inspection = await _host.inspect(setupSize: size);
    if (inspection == null || inspection.updatesRoot.isEmpty) {
      _hostUnavailable = true;
      return null;
    }
    _inspection = inspection;
    return inspection;
  }

  /// 清掉已經用不到的舊快取：建置號不比目前版本新的資料夾（含上次更新留下的更新助手副本）。
  void _purgeStale(WindowsInspection inspection) {
    if (_purged) return;
    _purged = true;
    final root = Directory(inspection.updatesRoot);
    if (!root.existsSync()) return;
    try {
      for (final entry in root.listSync(followLinks: false)) {
        if (entry is! Directory) continue;
        final build = int.tryParse(entry.uri.pathSegments.where((s) => s.isNotEmpty).last);
        if (build != null && build <= inspection.ownBuild) {
          try {
            entry.deleteSync(recursive: true);
          } on FileSystemException {
            // 更新助手可能仍在結束中，下次啟動再清。
          }
        }
      }
    } on FileSystemException {
      return;
    }
  }

  @override
  Future<SelfUpdatePreflight> preflight({int? build, int? size, bool allowChannelSwitch = false}) async {
    if (!isSupported) return const SelfUpdatePreflight.unsupported();
    final inspection = await _inspect(size: size ?? 0);
    if (inspection == null) return const SelfUpdatePreflight.unsupported();
    final buildRejected =
        build != null &&
        (allowChannelSwitch ? (build <= 0 || build == inspection.ownBuild) : build <= inspection.ownBuild);
    if (buildRejected) {
      return SelfUpdatePreflight(
        supported: true,
        canAutoUpdate: false,
        ownBuild: inspection.ownBuild,
        appPath: inspection.exePath,
        reasonCode: SelfUpdateErrorCode.invalidRequest,
      );
    }
    return SelfUpdatePreflight(
      supported: true,
      canAutoUpdate: inspection.reason == null,
      ownBuild: inspection.ownBuild,
      appPath: inspection.exePath,
      reasonCode: inspection.reason,
      requiredBytes: inspection.requiredBytes,
    );
  }

  @override
  Future<SelfUpdateState> getState() async {
    if (!isSupported) return SelfUpdateState.unsupported;
    final inspection = _inspection ?? await _inspect();
    if (inspection == null) return SelfUpdateState.unsupported;
    _purgeStale(inspection);
    return _state;
  }

  @override
  Future<SelfUpdateState> startUpdate(SelfUpdateRequest request) async {
    if (!isSupported) return SelfUpdateState.unsupported;
    if (_state.phase.isActive) {
      throw const SelfUpdateException(code: SelfUpdateErrorCode.busy, message: '更新正在进行中');
    }
    bool secure(Uri? url) =>
        url != null &&
        url.host.isNotEmpty &&
        (url.scheme == 'https' || (_allowLoopbackHttp && url.scheme == 'http' && url.host == '127.0.0.1'));
    final urls = [request.url, request.sha256Url, request.sigUrl].map(Uri.tryParse).toList();
    if (!urls.every(secure)) {
      final failed = _with(request, SelfUpdatePhase.failed, errorCode: SelfUpdateErrorCode.insecureUrl);
      _emit(failed);
      return failed;
    }
    if (!_setupNamePattern.hasMatch(request.name) ||
        request.build <= 0 ||
        request.size <= 0 ||
        request.size > _maxSetupBytes) {
      final failed = _with(
        request,
        SelfUpdatePhase.failed,
        errorCode: SelfUpdateErrorCode.invalidRequest,
        message: '发布信息有误，无法自动更新。',
      );
      _emit(failed);
      return failed;
    }

    _emit(_with(request, SelfUpdatePhase.checking));
    final inspection = await _inspect(size: request.size);
    if (inspection == null) {
      _emit(SelfUpdateState.unsupported);
      return SelfUpdateState.unsupported;
    }
    final buildRejected = request.allowChannelSwitch
        ? request.build == inspection.ownBuild
        : request.build <= inspection.ownBuild;
    if (buildRejected) {
      final failed = _with(
        request,
        SelfUpdatePhase.failed,
        errorCode: SelfUpdateErrorCode.invalidRequest,
        message: '当前客户端已是该版本或更新的版本。',
      );
      _emit(failed);
      return failed;
    }
    final reason = inspection.reason;
    if (reason != null && !request.downloadOnly) {
      final manual = _with(
        request,
        SelfUpdatePhase.manualRequired,
        errorCode: reason,
        requiredBytes: inspection.requiredBytes,
      );
      _emit(manual);
      return manual;
    }

    final cacheDir = Directory('${inspection.updatesRoot}${Platform.pathSeparator}${request.build}');
    final setup = File('${cacheDir.path}${Platform.pathSeparator}${request.name}');
    final part = File('${setup.path}.part');
    final cancel = WindowsDownloadCancel();
    _download = cancel;
    _prepared = null;
    _emit(_with(request, SelfUpdatePhase.downloading));
    unawaited(_run(request, inspection, cacheDir, setup, part, cancel));
    return _state;
  }

  Future<void> _run(
    SelfUpdateRequest request,
    WindowsInspection inspection,
    Directory cacheDir,
    File setup,
    File part,
    WindowsDownloadCancel cancel,
  ) async {
    try {
      cacheDir.createSync(recursive: true);
      // 校驗檔與簽章檔很小，每次重新下載；安裝檔保留 .part 供續傳。
      final shaFile = File('${setup.path}.sha256.download');
      final sigFile = File('${setup.path}.sig.download');
      await _fetch(Uri.parse(request.sha256Url), shaFile, maxBytes: 4096, cancel: cancel);
      await _fetch(Uri.parse(request.sigUrl), sigFile, maxBytes: sshSigMaxBytes, cancel: cancel);
      final expectedSha = parseSha256File(shaFile.readAsStringSync(), request.name);
      final signature = sigFile.readAsStringSync();
      if (expectedSha == null) {
        throw const WindowsDownloadException(SelfUpdateErrorCode.checksumMismatch, '校验文件格式有误');
      }
      var lastEmitted = 0;
      final step = (request.size ~/ 200).clamp(256 * 1024, 4 * 1024 * 1024);
      await _fetch(
        Uri.parse(request.url),
        part,
        maxBytes: request.size,
        cancel: cancel,
        resume: true,
        onProgress: (received) {
          if (received - lastEmitted >= step || received == request.size) {
            lastEmitted = received;
            _emit(_with(request, SelfUpdatePhase.downloading, received: received));
          }
        },
      );
      if (cancel.cancelled) throw const WindowsDownloadException(SelfUpdateErrorCode.cancelled, 'cancelled');

      _emit(_with(request, SelfUpdatePhase.verifying, received: request.size));
      if (part.lengthSync() != request.size) {
        throw const WindowsDownloadException(SelfUpdateErrorCode.checksumMismatch, '文件大小与发布信息不符');
      }
      final (sha256, sha512) = await _hashFile(part.path);
      if (sha256 != expectedSha) {
        throw const WindowsDownloadException(SelfUpdateErrorCode.checksumMismatch, 'sha256 mismatch');
      }
      final verdict = verifySshSig(
        armored: signature,
        sha512Digest: sha512,
        namespace: windowsUpdateNamespace,
        trustedKeyLines: _trustedKeys,
      );
      if (!verdict.ok) {
        throw WindowsDownloadException(SelfUpdateErrorCode.signatureInvalid, verdict.reason);
      }
      if (setup.existsSync()) setup.deleteSync();
      part.renameSync(setup.path);
      shaFile.renameSync('${setup.path}.sha256');
      sigFile.renameSync('${setup.path}.sig');
      final build = await _host.fileBuild(setup.path);
      if (build != request.build) {
        throw WindowsDownloadException(SelfUpdateErrorCode.bundleInvalid, 'installer build $build');
      }
      if (_disposed || cancel.cancelled) return;
      _prepared = _Prepared(path: setup.path, sha256: sha256, build: build, signature: signature);
      _download = null;
      final reason = inspection.reason;
      if (request.downloadOnly || reason != null) {
        _emit(
          _with(
            request,
            SelfUpdatePhase.manualRequired,
            received: request.size,
            canOpenInstaller: true,
            errorCode: reason,
            requiredBytes: inspection.requiredBytes,
          ),
        );
      } else {
        _emit(_with(request, SelfUpdatePhase.readyToRestart, received: request.size));
      }
    } on WindowsDownloadException catch (error) {
      _download = null;
      if (error.code == SelfUpdateErrorCode.cancelled || cancel.cancelled) {
        if (!_disposed) _emit(SelfUpdateState.idle);
        return;
      }
      if (error.code.isSecurityFailure || error.code == SelfUpdateErrorCode.signatureInvalid) {
        // 校驗、驗簽或內容核對未通過：刪除下載的檔案，絕不提供「打开安装包」。
        _deleteQuietly([part, setup, File('${setup.path}.sha256'), File('${setup.path}.sig')]);
      }
      if (_disposed) return;
      _emit(
        _with(
          request,
          SelfUpdatePhase.failed,
          errorCode: error.code,
          message: error.code == SelfUpdateErrorCode.downloadFailed ? '下载失败：${error.message}' : error.message,
          canRetry: error.code != SelfUpdateErrorCode.insecureUrl && error.code != SelfUpdateErrorCode.bundleInvalid,
        ),
      );
    } on FileSystemException catch (error) {
      _download = null;
      if (_disposed) return;
      _emit(
        _with(
          request,
          SelfUpdatePhase.failed,
          errorCode: SelfUpdateErrorCode.downloadFailed,
          message: '下载失败：无法写入更新缓存（${error.osError?.message ?? error.message}）',
          canRetry: true,
        ),
      );
    } on Object catch (error) {
      _download = null;
      if (_disposed) return;
      _emit(
        _with(
          request,
          SelfUpdatePhase.failed,
          errorCode: SelfUpdateErrorCode.unknown,
          message: '更新失败：$error',
          canRetry: true,
        ),
      );
    }
  }

  void _deleteQuietly(List<File> files) {
    for (final file in files) {
      try {
        if (file.existsSync()) file.deleteSync();
      } on FileSystemException {
        // 刪不掉時下次啟動清理快取時再刪。
      }
    }
  }

  @override
  Future<SelfUpdateState> cancel() async {
    if (!isSupported) return SelfUpdateState.unsupported;
    final download = _download;
    if (download != null) {
      download.cancel();
      _download = null;
      _emit(SelfUpdateState.idle);
    }
    return _state;
  }

  @override
  Future<bool> applyAndRestart() async {
    final prepared = _prepared;
    if (!isSupported || prepared == null || _state.phase != SelfUpdatePhase.readyToRestart) return false;
    final result = await _host.startUpdater(
      setupPath: prepared.path,
      setupSha256: prepared.sha256,
      newBuild: prepared.build,
    );
    if (result.ok) return true;
    final code = result.code ?? SelfUpdateErrorCode.unknown;
    final base = _state;
    if (code.isSecurityFailure) {
      _prepared = null;
      _deleteQuietly([File(prepared.path)]);
      _emit(
        SelfUpdateState(
          phase: SelfUpdatePhase.failed,
          build: base.build,
          version: base.version,
          name: base.name,
          totalBytes: base.totalBytes,
          errorCode: code,
          canRetry: true,
        ),
      );
      return false;
    }
    if (code == SelfUpdateErrorCode.unsupported) {
      throw const SelfUpdateException(code: SelfUpdateErrorCode.restartFailed, message: '无法启动更新程序，请重新打开客户端后重试。');
    }
    if (code == SelfUpdateErrorCode.replaceRolledBack || code == SelfUpdateErrorCode.unknown) {
      throw const SelfUpdateException(code: SelfUpdateErrorCode.restartFailed, message: '无法启动更新程序，请稍后重试或打开安装包手动安装。');
    }
    // 重新啟動前的再次預檢未通過（例如另開了一個客户端）：改走手動安裝，安裝檔仍可打開。
    _emit(
      SelfUpdateState(
        phase: SelfUpdatePhase.manualRequired,
        build: base.build,
        version: base.version,
        name: base.name,
        receivedBytes: base.receivedBytes,
        totalBytes: base.totalBytes,
        canOpenInstaller: true,
        errorCode: code,
      ),
    );
    return false;
  }

  @override
  Future<bool> openInstaller() async {
    final prepared = _prepared;
    if (!isSupported || prepared == null) return false;
    // 開啟前重新核對檔案與簽章：下載後檔案若被改動，刪除並改為安全失敗。
    final file = File(prepared.path);
    SelfUpdateErrorCode? failure;
    if (!file.existsSync()) {
      failure = SelfUpdateErrorCode.checksumMismatch;
    } else {
      final (sha256, sha512) = await _hashFile(prepared.path);
      if (sha256 != prepared.sha256) {
        failure = SelfUpdateErrorCode.checksumMismatch;
      } else if (!verifySshSig(
        armored: prepared.signature,
        sha512Digest: sha512,
        namespace: windowsUpdateNamespace,
        trustedKeyLines: _trustedKeys,
      ).ok) {
        failure = SelfUpdateErrorCode.signatureInvalid;
      }
    }
    if (failure == null) {
      final result = await _host.openInstaller(
        setupPath: prepared.path,
        setupSha256: prepared.sha256,
        newBuild: prepared.build,
      );
      if (result.ok) return true;
      failure = result.code ?? SelfUpdateErrorCode.unknown;
      if (!failure.isSecurityFailure) {
        throw SelfUpdateException(code: failure, message: '无法打开安装包，请前往发布页面手动下载。');
      }
    }
    _prepared = null;
    _deleteQuietly([file]);
    throw SelfUpdateException(code: failure, message: '安装包校验未通过，已删除该文件。');
  }

  @override
  Future<bool> openInstallSettings() async => false;

  @override
  Future<SelfUpdateLastError?> getLastError() async {
    if (!isSupported) return null;
    final inspection = _inspection ?? await _inspect();
    if (inspection == null || inspection.lastErrorFile.isEmpty) return null;
    final file = File(inspection.lastErrorFile);
    try {
      if (!file.existsSync() || file.lengthSync() > 64 * 1024) return null;
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map<String, Object?>) return null;
      return SelfUpdateLastError.fromMap(decoded);
    } on FormatException {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  @override
  Future<void> clearLastError() async {
    final path = _inspection?.lastErrorFile;
    if (!isSupported || path == null || path.isEmpty) return;
    _deleteQuietly([File(path)]);
  }

  @override
  Future<SelfUpdateState> discardStaged() async {
    if (!isSupported) return SelfUpdateState.unsupported;
    final prepared = _prepared;
    _prepared = null;
    if (prepared != null) {
      _deleteQuietly([File(prepared.path), File('${prepared.path}.sha256'), File('${prepared.path}.sig')]);
    }
    _emit(SelfUpdateState.idle);
    return _state;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _download?.cancel();
    unawaited(_events.close());
  }
}
