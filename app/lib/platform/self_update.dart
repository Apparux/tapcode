// 用戶端在 App 內自己更新的平台封裝。macOS 與 Android 走原生通道 `tap-code/self-update`；
// Windows 以同一個介面由 self_update_windows_native.dart 實作，經 [SelfUpdateChannel.forPlatform] 依平台選擇。
// 其他平台一律回傳不支援，不呼叫原生通道。
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'self_update_windows_native.dart' if (dart.library.js_interop) 'self_update_windows_web.dart' as windows;

/// 自更新流程階段（與原生 SelfUpdatePhase rawValue 一致）。
enum SelfUpdatePhase {
  /// 目前平台不支援應用內自更新（網頁版、iOS、Linux）。
  unsupported,

  /// 閒置，尚未開始下載或已取消／清除。
  idle,

  /// 正在執行下載前環境預檢。
  checking,

  /// 正在下載校驗檔或 DMG 安裝包。
  downloading,

  /// 正在核對大小、SHA-256、Ed25519 簽章與掛載核對 DMG 內新 App。
  verifying,

  /// 正在同磁碟區複製並複驗新 App（階段 A）。
  staging,

  /// 新 App 已於同磁碟區準備就緒，等候使用者點擊「重新启动以完成更新」。
  readyToRestart,

  /// 已啟動獨立小程序 tap-code-updater，主程式正在優雅退出。
  restarting,

  /// Android：安裝包已下載並核對通過，等候使用者前往系統設定允許「安装未知应用」後返回繼續安裝。
  permissionRequired,

  /// 命中無法自動更新之環境條件（第 5 節或第 12 節 App 管理拒絕），改走手動安裝。
  manualRequired,

  /// 下載、校驗、驗簽或替換失敗。
  failed;

  static SelfUpdatePhase fromWire(Object? raw) {
    if (raw is String) {
      for (final value in values) {
        if (value.name == raw) return value;
      }
    }
    return SelfUpdatePhase.failed;
  }

  /// 是否處於不可重入的執行中階段。
  bool get isActive => switch (this) {
    SelfUpdatePhase.checking ||
    SelfUpdatePhase.downloading ||
    SelfUpdatePhase.verifying ||
    SelfUpdatePhase.staging ||
    SelfUpdatePhase.restarting => true,
    _ => false,
  };
}

/// 自更新原因碼與錯誤碼（與原生 SelfUpdateErrorCode rawValue 一致）。
enum SelfUpdateErrorCode {
  notWritable,
  appManagementDenied,
  readOnlyLocation,
  inDownloadsFolder,
  otherInstanceSameUser,
  otherInstanceOtherUser,
  insufficientSpace,
  invalidRequest,
  insecureUrl,
  missingSignature,
  downloadFailed,
  cancelled,
  checksumMismatch,
  signatureInvalid,
  mountFailed,
  bundleInvalid,
  stageFailed,
  helperMissing,
  restartFailed,
  replaceRolledBack,
  busy,
  unsupported,

  /// Android：跨頻道切換至建置號較低的版本，系統不允許直接降版覆蓋安裝，須先卸載再安裝。
  downgradeNotSupported,

  /// Windows：從壓縮包解壓執行的便攜版，不是安裝檔裝的，改用安裝檔。
  portableInstall,

  /// Windows：位於磁碟根目錄、系統或個人資料夾本身、網路位置，或目錄中有連結。
  unsupportedLocation,

  /// Windows：安裝目錄第一層有發佈包以外的檔案（自動更新會整個替換該目錄）。
  unexpectedFiles,
  unknown;

  static SelfUpdateErrorCode? fromWire(Object? raw) {
    if (raw == null) return null;
    if (raw is String) {
      if (raw.isEmpty) return null;
      for (final value in values) {
        if (value.name == raw) return value;
      }
    }
    return SelfUpdateErrorCode.unknown;
  }

  /// 是否屬於校驗／驗簽／內容核對類安全失敗（此類失敗一律刪檔且絕不可提供「打开安装包」）。
  bool get isSecurityFailure => switch (this) {
    SelfUpdateErrorCode.checksumMismatch ||
    SelfUpdateErrorCode.signatureInvalid ||
    SelfUpdateErrorCode.mountFailed ||
    SelfUpdateErrorCode.bundleInvalid ||
    SelfUpdateErrorCode.downgradeNotSupported ||
    SelfUpdateErrorCode.insecureUrl => true,
    _ => false,
  };
}

/// 通道呼叫失敗時由封裝層轉換的結構化例外。
class SelfUpdateException implements Exception {
  const SelfUpdateException({required this.code, required this.message});

  final SelfUpdateErrorCode code;
  final String message;

  @override
  String toString() => 'SelfUpdateException(${code.name}: $message)';
}

/// 啟動自更新所需的版本與附件參數（由執行內核 `/system/update/summary` 的 `latest.clients.macos` 提供）。
@immutable
class SelfUpdateRequest {
  const SelfUpdateRequest({
    required this.build,
    required this.name,
    required this.size,
    required this.url,
    required this.sha256Url,
    required this.sigUrl,
    this.version,
    this.downloadOnly = false,
    this.allowChannelSwitch = false,
  });

  final int build;
  final String name;
  final int size;
  final String url;
  final String sha256Url;
  final String sigUrl;
  final String? version;

  /// 為 true 時僅執行下載、驗簽與 DMG 內容核對，通過後停在 [SelfUpdatePhase.manualRequired] 並開放開啟安裝包。
  final bool downloadOnly;

  /// 跨頻道切換（使用者已明確確認切換頻道）時為 true，允許在完整驗簽後以目標頻道版本替換較高建置號的原版本。
  final bool allowChannelSwitch;

  Map<String, Object?> toMap() => <String, Object?>{
    'build': build,
    'name': name,
    'size': size,
    'url': url,
    'sha256Url': sha256Url,
    'sigUrl': sigUrl,
    if (version != null && version!.isNotEmpty) 'version': version,
    'downloadOnly': downloadOnly,
    if (allowChannelSwitch) 'allowChannelSwitch': true,
  };
}

/// 下載前環境預檢結果（對應第 5 節與第 12 節）。
@immutable
class SelfUpdatePreflight {
  const SelfUpdatePreflight({
    required this.supported,
    required this.canAutoUpdate,
    this.ownBuild = 0,
    this.appPath = '',
    this.reasonCode,
    this.message,
    this.requiredBytes,
  });

  const SelfUpdatePreflight.unsupported()
    : supported = false,
      canAutoUpdate = false,
      ownBuild = 0,
      appPath = '',
      reasonCode = SelfUpdateErrorCode.unsupported,
      message = null,
      requiredBytes = null;

  final bool supported;
  final bool canAutoUpdate;
  final int ownBuild;
  final String appPath;
  final SelfUpdateErrorCode? reasonCode;
  final String? message;
  final int? requiredBytes;

  factory SelfUpdatePreflight.fromMap(Map<Object?, Object?> map) => SelfUpdatePreflight(
    supported: map['supported'] == true,
    canAutoUpdate: map['canAutoUpdate'] == true,
    ownBuild: (map['ownBuild'] as num?)?.toInt() ?? 0,
    appPath: map['appPath'] as String? ?? '',
    reasonCode: SelfUpdateErrorCode.fromWire(map['reasonCode']),
    message: map['message'] as String?,
    requiredBytes: (map['requiredBytes'] as num?)?.toInt(),
  );

  @override
  bool operator ==(Object other) =>
      other is SelfUpdatePreflight &&
      other.supported == supported &&
      other.canAutoUpdate == canAutoUpdate &&
      other.ownBuild == ownBuild &&
      other.appPath == appPath &&
      other.reasonCode == reasonCode &&
      other.message == message &&
      other.requiredBytes == requiredBytes;

  @override
  int get hashCode => Object.hash(supported, canAutoUpdate, ownBuild, appPath, reasonCode, message, requiredBytes);
}

/// 退出後替換失敗並回滾至舊版時，由獨立小程序寫入 `last-update-error.json` 的錯誤資訊。
@immutable
class SelfUpdateLastError {
  const SelfUpdateLastError({
    required this.code,
    required this.message,
    required this.oldBuild,
    required this.newBuild,
    required this.timestamp,
    this.canOpenInstaller = false,
  });

  final SelfUpdateErrorCode code;
  final String message;
  final int oldBuild;
  final int newBuild;
  final String timestamp;
  final bool canOpenInstaller;

  factory SelfUpdateLastError.fromMap(Map<Object?, Object?> map) {
    final code = SelfUpdateErrorCode.fromWire(map['code']) ?? SelfUpdateErrorCode.unknown;
    return SelfUpdateLastError(
      code: code,
      message: map['message'] as String? ?? '',
      oldBuild: (map['oldBuild'] as num?)?.toInt() ?? 0,
      newBuild: (map['newBuild'] as num?)?.toInt() ?? 0,
      timestamp: map['timestamp'] as String? ?? '',
      // 雙重保護：安全類錯誤絕不開放開啟安裝包。
      canOpenInstaller: map['canOpenInstaller'] == true && !code.isSecurityFailure,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SelfUpdateLastError &&
      other.code == code &&
      other.message == message &&
      other.oldBuild == oldBuild &&
      other.newBuild == newBuild &&
      other.timestamp == timestamp &&
      other.canOpenInstaller == canOpenInstaller;

  @override
  int get hashCode => Object.hash(code, message, oldBuild, newBuild, timestamp, canOpenInstaller);
}

/// 自更新當前狀態快照（同時作為查詢回傳值與 `stateChanged` 事件載荷）。
@immutable
class SelfUpdateState {
  const SelfUpdateState({
    required this.phase,
    this.build,
    this.version,
    this.name,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.canOpenInstaller = false,
    this.canRetry = false,
    this.errorCode,
    this.message,
    this.requiredBytes,
  });

  static const unsupported = SelfUpdateState(
    phase: SelfUpdatePhase.unsupported,
    errorCode: SelfUpdateErrorCode.unsupported,
  );

  static const idle = SelfUpdateState(phase: SelfUpdatePhase.idle);

  final SelfUpdatePhase phase;
  final int? build;
  final String? version;
  final String? name;
  final int receivedBytes;
  final int totalBytes;

  /// 是否已通過大小、SHA-256、Ed25519 簽章與 DMG 內容核對且檔案仍存在，允許提供「打开安装包」。
  final bool canOpenInstaller;
  final bool canRetry;
  final SelfUpdateErrorCode? errorCode;
  final String? message;
  final int? requiredBytes;

  /// 下載進度比例（0.0–1.0）；未知總大小時為 null。
  double? get progress {
    if (totalBytes <= 0) return null;
    final ratio = receivedBytes / totalBytes;
    if (ratio <= 0) return 0;
    if (ratio >= 1) return 1;
    return ratio;
  }

  factory SelfUpdateState.fromMap(Map<Object?, Object?> map) {
    final code = SelfUpdateErrorCode.fromWire(map['errorCode']);
    // 雙重保護：安全類錯誤在解析層也強制禁止開放開啟安裝包。
    final openAllowed = map['canOpenInstaller'] == true && !(code?.isSecurityFailure ?? false);
    return SelfUpdateState(
      phase: SelfUpdatePhase.fromWire(map['phase']),
      build: (map['build'] as num?)?.toInt(),
      version: map['version'] as String?,
      name: map['name'] as String?,
      receivedBytes: (map['receivedBytes'] as num?)?.toInt() ?? 0,
      totalBytes: (map['totalBytes'] as num?)?.toInt() ?? 0,
      canOpenInstaller: openAllowed,
      canRetry: map['canRetry'] == true,
      errorCode: code,
      message: map['message'] as String?,
      requiredBytes: (map['requiredBytes'] as num?)?.toInt(),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SelfUpdateState &&
      other.phase == phase &&
      other.build == build &&
      other.version == version &&
      other.name == name &&
      other.receivedBytes == receivedBytes &&
      other.totalBytes == totalBytes &&
      other.canOpenInstaller == canOpenInstaller &&
      other.canRetry == canRetry &&
      other.errorCode == errorCode &&
      other.message == message &&
      other.requiredBytes == requiredBytes;

  @override
  int get hashCode => Object.hash(
    phase,
    build,
    version,
    name,
    receivedBytes,
    totalBytes,
    canOpenInstaller,
    canRetry,
    errorCode,
    message,
    requiredBytes,
  );
}

/// macOS 應用內自更新通道封裝。
class SelfUpdateChannel {
  SelfUpdateChannel({MethodChannel? channel, bool Function()? isSupported})
    : _channel = channel ?? defaultChannel,
      _isSupported = isSupported ?? _defaultSupported;

  SelfUpdateChannel.android({MethodChannel? channel, bool Function()? isSupported})
    : _channel = channel ?? androidChannel,
      _isSupported = isSupported ?? _androidSupported;

  static const channelName = 'tap-code/self-update';
  static const androidChannelName = 'tap-code/self-update-android';
  static const MethodChannel defaultChannel = MethodChannel(channelName);
  static const MethodChannel androidChannel = MethodChannel(androidChannelName);

  static bool _defaultSupported() => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  static bool _androidSupported() => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// 依目前平台選擇實作：Windows 為 Dart 端下載驗簽加原生更新助手，Android 走原生下載核對與系統 PackageInstaller，
  /// 其餘為 macOS 原生通道（非支援平台回不支援）。
  static SelfUpdateChannel forPlatform() {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
      return windows.createWindowsSelfUpdater();
    }
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      return SelfUpdateChannel.android();
    }
    return SelfUpdateChannel();
  }

  /// 目前執行平台是否支援 macOS 原生自更新。
  static bool get supported => _defaultSupported();

  final MethodChannel _channel;
  final bool Function() _isSupported;
  final StreamController<SelfUpdateState> _events = StreamController<SelfUpdateState>.broadcast();
  SelfUpdateState _currentState = SelfUpdateState.idle;
  bool _listening = false;
  bool _disposed = false;

  bool get isSupported => _isSupported();

  /// 最近一次同步或推送收到的自更新狀態；非 macOS 平台恆為 [SelfUpdateState.unsupported]。
  SelfUpdateState get currentState => isSupported ? _currentState : SelfUpdateState.unsupported;

  /// 原生推送的進度與狀態變更事件流（監聽時自動綁定通道回調）。
  Stream<SelfUpdateState> get events {
    ensureListening();
    return _events.stream;
  }

  /// 開始接收來自原生端的 `stateChanged` 推送；非 macOS 平台為空操作。
  void ensureListening() {
    if (_disposed || !isSupported || _listening) return;
    _listening = true;
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  Future<Object?> _handleNativeCall(MethodCall call) async {
    if (call.method == 'stateChanged') {
      final raw = call.arguments;
      if (raw is Map<Object?, Object?>) {
        final next = SelfUpdateState.fromMap(raw);
        _currentState = next;
        if (!_disposed) {
          _events.add(next);
        }
      }
    }
    return null;
  }

  /// 執行下載前環境預檢（第 5 節與第 12 節）。
  Future<SelfUpdatePreflight> preflight({int? build, int? size, bool allowChannelSwitch = false}) async {
    if (!isSupported) return const SelfUpdatePreflight.unsupported();
    ensureListening();
    try {
      final map = await _channel.invokeMapMethod<Object?, Object?>('preflight', <String, Object?>{
        'build': ?build,
        'size': ?size,
        if (allowChannelSwitch) 'allowChannelSwitch': true,
      });
      if (map == null) return const SelfUpdatePreflight.unsupported();
      return SelfUpdatePreflight.fromMap(map);
    } on MissingPluginException {
      return const SelfUpdatePreflight.unsupported();
    } on PlatformException catch (e) {
      throw _translatePlatformException(e);
    }
  }

  /// 查詢原生端目前狀態快照。
  Future<SelfUpdateState> getState() async {
    if (!isSupported) return SelfUpdateState.unsupported;
    ensureListening();
    try {
      final map = await _channel.invokeMapMethod<Object?, Object?>('getState');
      if (map == null) return SelfUpdateState.idle;
      final next = SelfUpdateState.fromMap(map);
      _currentState = next;
      return next;
    } on MissingPluginException {
      return SelfUpdateState.unsupported;
    } on PlatformException catch (e) {
      throw _translatePlatformException(e);
    }
  }

  /// 開始下載、校驗、驗簽與同磁碟區預備流程。
  Future<SelfUpdateState> startUpdate(SelfUpdateRequest request) async {
    if (!isSupported) return SelfUpdateState.unsupported;
    ensureListening();
    try {
      final map = await _channel.invokeMapMethod<Object?, Object?>('startUpdate', request.toMap());
      if (map == null) return SelfUpdateState.idle;
      final next = SelfUpdateState.fromMap(map);
      _currentState = next;
      return next;
    } on MissingPluginException {
      return SelfUpdateState.unsupported;
    } on PlatformException catch (e) {
      throw _translatePlatformException(e);
    }
  }

  /// 取消進行中的下載或預備流程（下載中取消時原生保留續傳資料）。
  Future<SelfUpdateState> cancel() async {
    if (!isSupported) return SelfUpdateState.unsupported;
    ensureListening();
    try {
      final map = await _channel.invokeMapMethod<Object?, Object?>('cancel');
      if (map == null) return SelfUpdateState.idle;
      final next = SelfUpdateState.fromMap(map);
      _currentState = next;
      return next;
    } on MissingPluginException {
      return SelfUpdateState.unsupported;
    } on PlatformException catch (e) {
      throw _translatePlatformException(e);
    }
  }

  /// 狀態為 [SelfUpdatePhase.readyToRestart] 時呼叫：啟動獨立小程序並優雅退出主程式完成替換。
  Future<bool> applyAndRestart() async {
    if (!isSupported) return false;
    ensureListening();
    try {
      return await _channel.invokeMethod<bool>('applyAndRestart') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (e) {
      throw _translatePlatformException(e);
    }
  }

  /// 以 Finder 打開已通過完整簽章核對的 DMG 安裝包（原生端開啟前會重驗 Ed25519 簽章）。
  Future<bool> openInstaller() async {
    if (!isSupported) return false;
    ensureListening();
    try {
      return await _channel.invokeMethod<bool>('openInstaller') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (e) {
      throw _translatePlatformException(e);
    }
  }

  /// Android：尚未允許「安装未知应用」時開啟系統設定頁（若已允許則直接繼續安裝）。
  Future<bool> openInstallSettings() async {
    if (!isSupported) return false;
    ensureListening();
    try {
      return await _channel.invokeMethod<bool>('openInstallSettings') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (e) {
      throw _translatePlatformException(e);
    }
  }

  /// 讀取上次重啟替換失敗回滾後寫入的錯誤資訊；無紀錄或非 macOS 回傳 null。
  Future<SelfUpdateLastError?> getLastError() async {
    if (!isSupported) return null;
    ensureListening();
    try {
      final map = await _channel.invokeMapMethod<Object?, Object?>('getLastError');
      if (map == null) return null;
      return SelfUpdateLastError.fromMap(map);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      throw _translatePlatformException(e);
    }
  }

  /// 清除已讀取的 `last-update-error.json`（於使用者關閉提示或重新開始更新時呼叫）。
  Future<void> clearLastError() async {
    if (!isSupported) return;
    ensureListening();
    try {
      await _channel.invokeMethod<void>('clearLastError');
    } on MissingPluginException {
      return;
    } on PlatformException catch (e) {
      throw _translatePlatformException(e);
    }
  }

  /// 放棄目前尚未重啟套用的同卷預備目錄並重置為閒置。
  Future<SelfUpdateState> discardStaged() async {
    if (!isSupported) return SelfUpdateState.unsupported;
    ensureListening();
    try {
      final map = await _channel.invokeMapMethod<Object?, Object?>('discardStaged');
      if (map == null) return SelfUpdateState.idle;
      final next = SelfUpdateState.fromMap(map);
      _currentState = next;
      return next;
    } on MissingPluginException {
      return SelfUpdateState.unsupported;
    } on PlatformException catch (e) {
      throw _translatePlatformException(e);
    }
  }

  SelfUpdateException _translatePlatformException(PlatformException error) => SelfUpdateException(
    code: SelfUpdateErrorCode.fromWire(error.code) ?? SelfUpdateErrorCode.unknown,
    message: error.message ?? error.code,
  );

  /// 解除通道監聽並關閉事件串流。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (_listening) {
      _channel.setMethodCallHandler(null);
      _listening = false;
    }
    unawaited(_events.close());
  }
}
