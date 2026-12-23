// 用戶端在 App 內自己更新的狀態控制器與文案映射。
// 跨頁面保存自更新進度、環境預檢結果與上次替換失敗回滾紀錄；macOS 與 Windows 以外的平台不呼叫原生通道。
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../logic/update.dart';
import '../platform/self_update.dart';
import 'notice_feeds.dart' show nativeClientPlatform;

/// 供測試覆寫是否為網頁版；正式環境預設為 null（依 `isWebApp` 判斷）。
bool? debugSelfUpdateIsWeb;

/// 下載前向執行內核解析實際下載網址的回呼（私有倉庫由後端以憑據換取免驗證預簽名網址）。
typedef ClientDownloadResolver = Future<ClientDownloadUrls?> Function(ClientRelease release);

/// 向執行內核解析該版本用戶端附件的實際下載網址。
/// 舊版後端尚未提供此接口（純 404／405 且無結構化錯誤碼）時回傳 null，改沿用原本摘要裡的網址。
Future<ClientDownloadUrls?> resolveClientDownload(Api api, ClientRelease release, {String? channel}) async {
  final platform =
      release.platform ?? (release.name.toLowerCase().endsWith('.exe') ? 'windowsSetup' : nativeClientPlatform());
  if (platform == null || platform.isEmpty) return null;
  final effectiveChannel = channel ?? release.channel;
  final channelParam = effectiveChannel != null && effectiveChannel.isNotEmpty
      ? '&channel=${Uri.encodeQueryComponent(effectiveChannel)}'
      : '';
  final path =
      '/system/update/client-download?platform=${Uri.encodeQueryComponent(platform)}&build=${release.build}$channelParam';
  try {
    final json = await api.get<Map<String, dynamic>>(path, wait: const Duration(seconds: 30));
    return ClientDownloadUrls.fromJson(json);
  } on ApiError catch (error) {
    if ((error.status == 404 || error.status == 405) && error.code == null) {
      return null;
    }
    rethrow;
  }
}

bool _isAndroidNativeClient() => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

/// 該版本摘要是否具備 App 內自更新所需的校驗與簽章資訊。
/// - macOS／Windows：需同時具備 `sha256Url` 與 `sigUrl`（Windows 僅限安裝檔，便攜版 zip 退回發佈頁面）；
/// - Android：APK 本體帶 v2/v3 發佈金鑰簽章，需具備 `sha256Url`、正整數檔案大小與 `.apk` 檔名。
bool canClientSelfUpdate(ClientRelease? release) {
  if (release == null || isWindowsPortableZip(release)) return false;
  final hasSha256 = release.sha256Url != null && release.sha256Url!.isNotEmpty;
  if (!hasSha256) return false;
  if (_isAndroidNativeClient()) {
    return release.size > 0 && release.name.toLowerCase().endsWith('.apk');
  }
  return release.sigUrl != null && release.sigUrl!.isNotEmpty;
}

/// 磁碟所需空間格式化（對齊原生 SelfUpdatePreflightChecker.formatBytes）。
String formatSelfUpdateSpace(int bytes) {
  if (bytes <= 0) return '0 MB';
  final mb = bytes / (1024 * 1024);
  if (mb >= 1024) {
    return '${(mb / 1024).toStringAsFixed(1)} GB';
  }
  final rounded = mb.ceil();
  return '${rounded < 1 ? 1 : rounded} MB';
}

final _urlQueryOrAuthPattern = RegExp(
  r'\bhttps?://(?:[^/\s:@]+(?::[^/\s@]*)?@)?([^/\s?#]+)(/[^\s?#]*)?(?:\?[^\s#]*)?(?:#[^\s]*)?',
  caseSensitive: false,
);
final _githubTokenPattern = RegExp(r'\b(?:gh[pousr]_[A-Za-z0-9_]{16,}|github_pat_[A-Za-z0-9_]{20,})\b');
final _bearerPattern = RegExp(r'\bBearer\s+[A-Za-z0-9._~+/=-]+', caseSensitive: false);
final _sensitiveKvPattern = RegExp(
  r'\b(token|access_token|authorization|sig|signature|x-amz-signature|x-amz-credential|x-amz-security-token)=([^&\s]+)',
  caseSensitive: false,
);

/// 統一清理原生錯誤字串中的口語用詞、敏感權杖與多餘句尾標點，以符合介面書面語與安全規範。
String _sanitizeMessage(String? raw) {
  if (raw == null) return '';
  var text = raw.trim();
  if (text.isEmpty) return '';
  text = text.replaceAllMapped(_urlQueryOrAuthPattern, (m) {
    final full = m.group(0) ?? '';
    final scheme = full.toLowerCase().startsWith('https://') ? 'https://' : 'http://';
    return '$scheme${m.group(1) ?? ''}${m.group(2) ?? ''}';
  });
  text = text.replaceAll(_bearerPattern, 'Bearer [已隐藏]');
  text = text.replaceAll(_githubTokenPattern, '[已隐藏]');
  text = text.replaceAllMapped(_sensitiveKvPattern, (m) => '${m.group(1)}=[已隐藏]');
  // 原生 App 管理提示含「阻止了」，於介面層統一轉為書面語。
  text = text.replaceAll('系统阻止了自动替换', '系统阻止自动替换');
  return text;
}

String _stripTrailingPeriod(String text) {
  var result = text.trim();
  while (result.endsWith('。') || result.endsWith('.')) {
    result = result.substring(0, result.length - 1).trim();
  }
  return result;
}

/// Windows 版「无法自动更新」的原因句（第 9 節）：一律引導改用安裝檔。
String? _windowsManualReason(SelfUpdateErrorCode? code, int? requiredBytes) => switch (code) {
  SelfUpdateErrorCode.portableInstall => '当前客户端为便携版（由压缩包解压运行），无法自动更新。请下载安装包并运行，安装后即可在应用内自动更新。',
  SelfUpdateErrorCode.readOnlyLocation => '当前客户端正在从压缩包或临时文件夹运行，无法就地更新。请下载安装包并运行。',
  SelfUpdateErrorCode.unsupportedLocation => '客户端所在的文件夹不支持自动更新（位于磁盘根目录、系统文件夹或网络位置，或包含链接）。请下载安装包并运行，按默认位置安装。',
  SelfUpdateErrorCode.unexpectedFiles => '客户端所在的文件夹中有安装包以外的文件，自动更新会替换整个文件夹，因此未自动更新。请移出这些文件后重试，或下载安装包手动安装。',
  SelfUpdateErrorCode.notWritable => '客户端安装在需要管理员权限的位置，无法自动更新。请下载安装包，手动运行安装。',
  SelfUpdateErrorCode.helperMissing => '客户端缺少更新组件，无法自动更新。请下载安装包重新安装。',
  SelfUpdateErrorCode.otherInstanceSameUser => '检测到客户端还有其他运行中的实例，请关闭其他实例后重试，或下载安装包手动更新。',
  SelfUpdateErrorCode.otherInstanceOtherUser => '其他系统用户正在使用此客户端，无法自动替换。请待其他用户退出后重试，或下载安装包手动更新。',
  SelfUpdateErrorCode.insufficientSpace when requiredBytes != null && requiredBytes > 0 =>
    '磁盘可用空间不足（需至少 ${formatSelfUpdateSpace(requiredBytes)}），无法自动更新。请清理磁盘空间后重试，或下载安装包手动安装。',
  SelfUpdateErrorCode.insufficientSpace => '磁盘可用空间不足，无法自动更新。请清理磁盘空间后重试，或下载安装包手动安装。',
  _ => null,
};

/// 第 5 節與第 12 節「无法自动更新」的原因句（簡體中文書面語）；Windows 用第 9 節的版本。
String selfUpdateManualReason(SelfUpdateErrorCode? code, {String? fallbackMessage, int? requiredBytes, bool? windows}) {
  if (windows ?? (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows)) {
    final text = _windowsManualReason(code, requiredBytes);
    if (text != null) return text;
    final fallback = _sanitizeMessage(fallbackMessage);
    return fallback.isNotEmpty ? fallback : '当前环境无法自动更新，请下载安装包手动安装。';
  }
  switch (code) {
    case SelfUpdateErrorCode.notWritable:
      return '当前账户对应用所在目录没有写入权限，无法自动更新。请打开安装包，手动将「Tap Code」拖入「应用程序」并按系统提示验证管理员密码。';
    case SelfUpdateErrorCode.appManagementDenied:
      return '系统阻止自动替换。请在「系统设置 → 隐私与安全性 → App 管理」中允许「Tap Code」后重试，或打开安装包手动替换。';
    case SelfUpdateErrorCode.readOnlyLocation:
      return '当前应用正在从安装包或只读位置运行，无法就地更新。请先将「Tap Code」拖入「应用程序」文件夹，再从「应用程序」打开后更新。';
    case SelfUpdateErrorCode.inDownloadsFolder:
      return '当前应用位于「下载」文件夹，无法自动更新。请将其移至「应用程序」后使用，或打开新版安装包手动替换。';
    case SelfUpdateErrorCode.otherInstanceSameUser:
      return '检测到此应用还有其他运行中的窗口实例，请关闭其他实例后重试，或打开安装包手动更新。';
    case SelfUpdateErrorCode.otherInstanceOtherUser:
      return '其他系统用户正在使用此应用，无法自动替换。请待其他用户退出后重试，或打开安装包手动更新。';
    case SelfUpdateErrorCode.insufficientSpace:
      if (requiredBytes != null && requiredBytes > 0) {
        return '磁盘可用空间不足（需至少 ${formatSelfUpdateSpace(requiredBytes)}），无法自动更新。请清理磁盘空间后重试，或打开安装包手动替换。';
      }
      final fallback = _sanitizeMessage(fallbackMessage);
      return fallback.isNotEmpty ? fallback : '磁盘可用空间不足，无法自动更新。请清理磁盘空间后重试，或打开安装包手动替换。';
    case SelfUpdateErrorCode.downgradeNotSupported:
      final fallback = _sanitizeMessage(fallbackMessage);
      return fallback.isNotEmpty
          ? fallback
          : 'Android 系统不支持直接覆盖安装构建号更低的版本。如需切换至该频道版本，请前往发布页面下载安装包，卸载当前应用后重新安装（卸载会清除本地保存的服务器与设置）。';
    default:
      final fallback = _sanitizeMessage(fallbackMessage);
      return fallback.isNotEmpty ? fallback : '当前环境无法自动更新，请打开安装包手动替换。';
  }
}

/// 第 6.2 節各失敗階段顯示文案（簡體中文書面語）。
String selfUpdateFailureText(SelfUpdateState state) {
  final androidDetail = _isAndroidNativeClient() ? _sanitizeMessage(state.message) : '';
  switch (state.errorCode) {
    case SelfUpdateErrorCode.checksumMismatch:
      if (androidDetail.isNotEmpty) return androidDetail;
      return '安装包校验失败，已删除损坏的文件。请重试，或前往发布页面手动下载。';
    case SelfUpdateErrorCode.signatureInvalid:
      if (androidDetail.isNotEmpty) return androidDetail;
      return '安装包签名校验失败，已中止更新并删除文件。请勿安装来源不明的文件，可稍后重试或前往发布页面核对。';
    case SelfUpdateErrorCode.mountFailed:
    case SelfUpdateErrorCode.bundleInvalid:
      if (androidDetail.isNotEmpty) return androidDetail;
      return '安装包内容校验未通过，已中止更新。请前往发布页面核对版本。';
    case SelfUpdateErrorCode.downgradeNotSupported:
      final raw = _sanitizeMessage(state.message);
      return raw.isNotEmpty
          ? raw
          : 'Android 系统不支持直接覆盖安装构建号更低的版本。如需切换至该频道版本，请前往发布页面下载安装包，卸载当前应用后重新安装（卸载会清除本地保存的服务器与设置）。';
    case SelfUpdateErrorCode.insecureUrl:
      if (androidDetail.isNotEmpty) return androidDetail;
      return '更新地址未使用受保护的 HTTPS 连接，已中止更新。请前往发布页面手动下载。';
    case SelfUpdateErrorCode.insufficientSpace:
      final raw = _sanitizeMessage(state.message);
      if (raw.isNotEmpty) return raw;
      final req = state.requiredBytes;
      if (req != null && req > 0) {
        return '设备可用存储空间不足（需至少 ${formatSelfUpdateSpace(req)}），请清理空间后点击「重试」。';
      }
      return '设备可用存储空间不足，请清理空间后点击「重试」。';
    case SelfUpdateErrorCode.downloadFailed:
      final raw = _sanitizeMessage(state.message);
      if (raw.isEmpty) {
        return '下载失败：网络连接中断。可点击「重试」继续下载。';
      }
      if (raw.startsWith('下载失败：') && raw.contains('重试')) {
        return raw;
      }
      final detail = _stripTrailingPeriod(raw.startsWith('下载失败：') ? raw.substring('下载失败：'.length) : raw);
      return '下载失败：${detail.isEmpty ? '网络连接中断' : detail}。可点击「重试」继续下载。';
    default:
      final raw = _sanitizeMessage(state.message);
      return raw.isNotEmpty ? raw : '更新未能完成，请重试或前往发布页面手动下载。';
  }
}

/// 第 6.2 節「退出后替换失败并已回退旧版」的提示文案（簡體中文書面語）。
String selfUpdateLastErrorText(SelfUpdateLastError error) {
  if (error.code == SelfUpdateErrorCode.appManagementDenied) {
    return '上次自动更新未能完成，已恢复原版本：系统阻止自动替换。请在「系统设置 → 隐私与安全性 → App 管理」中允许「Tap Code」后重试，或前往发布页面手动替换。';
  }
  var reason = _stripTrailingPeriod(_sanitizeMessage(error.message));
  for (final suffix in const ['，已自动恢复原版本', '，已恢复原版本', '，已保留原版本']) {
    if (reason.endsWith(suffix)) {
      reason = reason.substring(0, reason.length - suffix.length).trim();
      break;
    }
  }
  return '上次自动更新未能完成，已恢复原版本：${reason.isNotEmpty ? reason : '新版本未能正常启动'}。可重试或前往发布页面手动替换。';
}

/// 是否允許顯示「打开安装包」按鈕：僅於非安全失敗且原生已通過完整驗簽與內容核對時為真。
bool selfUpdateCanOpenInstaller(SelfUpdateState state) {
  if (!state.canOpenInstaller) return false;
  if (state.errorCode?.isSecurityFailure ?? false) return false;
  return state.phase == SelfUpdatePhase.manualRequired || state.phase == SelfUpdatePhase.failed;
}

/// 失敗狀態下是否提供「重试」按鈕（掛載／新 App 內容核對／不安全網址失敗僅引導至發佈頁面）。
bool selfUpdateCanRetry(SelfUpdateState state) => switch (state.errorCode) {
  SelfUpdateErrorCode.mountFailed ||
  SelfUpdateErrorCode.bundleInvalid ||
  SelfUpdateErrorCode.downgradeNotSupported ||
  SelfUpdateErrorCode.insecureUrl => false,
  SelfUpdateErrorCode.downloadFailed ||
  SelfUpdateErrorCode.checksumMismatch ||
  SelfUpdateErrorCode.signatureInvalid => true,
  _ => state.canRetry,
};

/// 應用內自更新狀態控制器（macOS 原生通道或 Windows 實作，見 [SelfUpdateChannel.forPlatform]）。
class SelfUpdateController extends ChangeNotifier {
  SelfUpdateController({SelfUpdateChannel? channel, this.ownsChannel = true})
    : _channel = channel ?? SelfUpdateChannel.forPlatform() {
    _state = _channel.isSupported ? SelfUpdateState.idle : SelfUpdateState.unsupported;
  }

  static SelfUpdateController? _instance;
  static TargetPlatform? _instancePlatform;
  static var _debugPinned = false;

  /// 全域共用實例（跨設定頁開關保留下載進度、就緒狀態與錯誤提示；測試切換目標平台時自動換用對應平台實例）。
  static SelfUpdateController get instance {
    final current = defaultTargetPlatform;
    if (_instance == null || (!_debugPinned && _instancePlatform != current)) {
      _instance?.dispose();
      _instancePlatform = current;
      _instance = SelfUpdateController();
    }
    return _instance!;
  }

  /// 測試用替換共用實例（設為 null 還原）。
  @visibleForTesting
  static void debugSetInstance(SelfUpdateController? controller) {
    if (!identical(_instance, controller)) {
      _instance?.dispose();
      _instance = controller;
      _debugPinned = controller != null;
      _instancePlatform = controller == null ? null : defaultTargetPlatform;
    }
  }

  /// 測試用重設全域實例（於 `tool/test_all_group.dart` 與各測試 tearDown 呼叫）。
  @visibleForTesting
  static void debugReset() {
    _instance?.dispose();
    _instance = null;
    _instancePlatform = null;
    _debugPinned = false;
  }

  final SelfUpdateChannel _channel;
  final bool ownsChannel;

  StreamSubscription<SelfUpdateState>? _sub;
  SelfUpdateState _state = SelfUpdateState.idle;
  SelfUpdatePreflight? _preflight;
  int? _preflightBuild;
  int? _preflightSize;
  var _preflightAllowSwitch = false;
  var _preflightLoading = false;
  SelfUpdateLastError? _lastError;
  String? _actionError;
  var _downloadOnly = false;
  var _resolving = false;
  Future<void>? _initialSync;
  var _synced = false;
  var _nativeUnavailable = false;
  var _disposed = false;

  /// 平台與原生通道是否支援應用內自更新。
  bool get isSupported => !_disposed && !_nativeUnavailable && debugSelfUpdateIsWeb != true && _channel.isSupported;

  /// 原生通道是否已完成首次握手確認可用（未註冊原生端或舊版宿主未回應前維持傳統瀏覽器下載退路）。
  bool get isReady => isSupported && _synced;

  /// 目前自更新狀態快照。
  SelfUpdateState get state => isSupported ? _state : SelfUpdateState.unsupported;

  /// 最近一次環境預檢結果。
  SelfUpdatePreflight? get preflight => _preflight;

  /// 是否正在執行環境預檢。
  bool get preflightLoading => _preflightLoading;

  /// 上次退出替換失敗並已換回舊版時留下的錯誤紀錄。
  SelfUpdateLastError? get lastError => _lastError;

  /// 一次性操作（如開啟安裝包或啟動重啟）失敗時的即時提示。
  String? get actionError => _actionError;

  /// 最近一次發起更新是否為「僅下載驗簽後手動開啟安裝包」模式。
  bool get downloadOnlyMode => _downloadOnly;

  /// 冷啟動或等待授權後是否已有下載核對完成的安裝包待繼續安裝（供側欄、設定清單、登入頁與更新頁提示）。
  bool get hasPendingInstall =>
      isSupported &&
      (_state.phase == SelfUpdatePhase.permissionRequired || _state.phase == SelfUpdatePhase.readyToRestart);

  /// 冷啟動時主動向原生讀取一次恢復的狀態（例如 Android 11+ 開啟「安装未知应用」後程序重啟的待繼續安裝紀錄）。
  Future<void> warmUp() => sync(null);

  /// 若尚未與原生同步過狀態，於微任務背景觸發一次 [warmUp]，避免在元件 build 期間同步通知監聽者，
  /// 並讓側欄與設定入口在開啟更新頁前即可顯示「继续安装」。
  void ensureSynced() {
    if (!isSupported || _synced || _initialSync != null) return;
    scheduleMicrotask(() {
      if (!isSupported || _synced || _initialSync != null) return;
      unawaited(warmUp());
    });
  }

  /// 目前是否處於「不能自動更新，需改走手動安裝」狀態（原生已進入 manualRequired 或預檢不通過）。
  bool get isManualRequired {
    if (!isSupported) return false;
    if (_state.phase == SelfUpdatePhase.manualRequired) return true;
    if (_state.phase == SelfUpdatePhase.idle && _preflight != null && _preflight!.supported) {
      return !_preflight!.canAutoUpdate && _preflight!.reasonCode != SelfUpdateErrorCode.invalidRequest;
    }
    return false;
  }

  SelfUpdateErrorCode? get manualReasonCode => _state.phase == SelfUpdatePhase.manualRequired
      ? (_state.errorCode ?? _preflight?.reasonCode)
      : _preflight?.reasonCode;

  String? get manualMessage =>
      _state.phase == SelfUpdatePhase.manualRequired ? (_state.message ?? _preflight?.message) : _preflight?.message;

  int? get manualRequiredBytes => _state.phase == SelfUpdatePhase.manualRequired
      ? (_state.requiredBytes ?? _preflight?.requiredBytes)
      : _preflight?.requiredBytes;

  void _ensureSubscribed() {
    if (_disposed || !isSupported || _sub != null) return;
    _sub = _channel.events.listen(_onStateEvent);
  }

  void _onStateEvent(SelfUpdateState next) {
    if (_disposed) return;
    if (next.phase == SelfUpdatePhase.unsupported) {
      _nativeUnavailable = true;
      _synced = true;
      _state = SelfUpdateState.unsupported;
      notifyListeners();
      return;
    }
    _synced = true;
    _state = next;
    if (next.phase.isActive ||
        next.phase == SelfUpdatePhase.readyToRestart ||
        next.phase == SelfUpdatePhase.permissionRequired) {
      _actionError = null;
    }
    if (next.phase == SelfUpdatePhase.downloading || next.phase == SelfUpdatePhase.verifying) {
      _lastError = null;
    }
    notifyListeners();
  }

  /// 進入「设置 → 客户端」或摘要更新時同步原生狀態、讀取上次失敗紀錄並視需要執行預檢。
  /// 不支援自更新的平台直接返回，不呼叫任何通道方法。
  Future<void> sync(ClientRelease? release, {bool allowChannelSwitch = false}) async {
    if (!isSupported) return;
    _ensureSubscribed();

    if (!_synced) {
      await (_initialSync ??= _runInitialSync());
      if (!isSupported) return;
    }

    if (canClientSelfUpdate(release)) {
      await _maybePreflight(release!, allowChannelSwitch: allowChannelSwitch);
    }
  }

  Future<void> _runInitialSync() async {
    try {
      final results = await Future.wait<Object?>([_channel.getState(), _channel.getLastError()]);
      if (_disposed) return;
      final fetchedState = results[0] as SelfUpdateState;
      final fetchedError = results[1] as SelfUpdateLastError?;
      if (fetchedState.phase == SelfUpdatePhase.unsupported) {
        _nativeUnavailable = true;
        _synced = true;
        _state = SelfUpdateState.unsupported;
        _lastError = null;
        notifyListeners();
        return;
      }
      _synced = true;
      _state = fetchedState;
      _lastError = fetchedError;
      notifyListeners();
    } on SelfUpdateException {
      if (_disposed) return;
      _synced = true;
      notifyListeners();
    }
  }

  Future<void> _maybePreflight(ClientRelease release, {bool allowChannelSwitch = false}) async {
    if (_disposed || !isSupported) return;
    if (_state.phase.isActive ||
        _state.phase == SelfUpdatePhase.readyToRestart ||
        _state.phase == SelfUpdatePhase.permissionRequired) {
      return;
    }
    if (_preflightLoading) return;
    if (_preflight != null &&
        _preflightBuild == release.build &&
        _preflightSize == release.size &&
        _preflightAllowSwitch == allowChannelSwitch) {
      return;
    }

    _preflightLoading = true;
    _preflightBuild = release.build;
    _preflightSize = release.size;
    _preflightAllowSwitch = allowChannelSwitch;
    notifyListeners();

    try {
      final result = await _channel.preflight(
        build: release.build,
        size: release.size,
        allowChannelSwitch: allowChannelSwitch,
      );
      if (_disposed) return;
      if (!result.supported) {
        _nativeUnavailable = true;
        _preflight = null;
        _state = SelfUpdateState.unsupported;
      } else {
        _preflight = result;
      }
    } on SelfUpdateException {
      if (_disposed) return;
      // 預檢呼叫本身失敗時不阻擋使用者手動點按鈕觸發原生流程再檢。
    } finally {
      _preflightLoading = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// 開始下載、校驗、驗簽與預備（[downloadOnly] 為 true 時僅下載驗簽供手動開啟安裝包）。
  /// 若提供 [resolveDownload]，先向執行內核換取免驗證預簽名下載網址（私有倉庫），舊後端不支援時沿用摘要網址。
  Future<void> startUpdate(
    ClientRelease release, {
    bool downloadOnly = false,
    bool allowChannelSwitch = false,
    ClientDownloadResolver? resolveDownload,
  }) async {
    if (_disposed || !isSupported || !canClientSelfUpdate(release) || _resolving) return;
    _ensureSubscribed();
    _downloadOnly = downloadOnly;
    _actionError = null;
    if (_lastError != null) {
      _lastError = null;
      unawaited(_safeClearLastError());
    }

    var url = release.url;
    var sha256Url = release.sha256Url!;
    var sigUrl = release.sigUrl ?? '';

    if (resolveDownload != null) {
      _resolving = true;
      _state = SelfUpdateState(
        phase: SelfUpdatePhase.checking,
        build: release.build,
        version: release.version,
        name: release.name,
        totalBytes: release.size,
      );
      notifyListeners();
      try {
        final resolved = await resolveDownload(release);
        if (_disposed) return;
        if (resolved != null) {
          url = resolved.url;
          if (resolved.sha256Url != null && resolved.sha256Url!.isNotEmpty) {
            sha256Url = resolved.sha256Url!;
          }
          if (resolved.sigUrl != null && resolved.sigUrl!.isNotEmpty) {
            sigUrl = resolved.sigUrl!;
          }
        }
      } on ApiError catch (error) {
        if (_disposed) return;
        _state = SelfUpdateState(
          phase: SelfUpdatePhase.failed,
          build: release.build,
          version: release.version,
          name: release.name,
          totalBytes: release.size,
          canOpenInstaller: false,
          canRetry: true,
          errorCode: SelfUpdateErrorCode.downloadFailed,
          message: error.message,
        );
        notifyListeners();
        return;
      } catch (_) {
        if (_disposed) return;
        _state = SelfUpdateState(
          phase: SelfUpdatePhase.failed,
          build: release.build,
          version: release.version,
          name: release.name,
          totalBytes: release.size,
          canOpenInstaller: false,
          canRetry: true,
          errorCode: SelfUpdateErrorCode.downloadFailed,
          message: '无法获取安装包下载地址',
        );
        notifyListeners();
        return;
      } finally {
        _resolving = false;
      }
    } else {
      notifyListeners();
    }

    final request = SelfUpdateRequest(
      build: release.build,
      version: release.version,
      name: release.name,
      size: release.size,
      url: url,
      sha256Url: sha256Url,
      sigUrl: sigUrl,
      downloadOnly: downloadOnly,
      allowChannelSwitch: allowChannelSwitch,
    );
    try {
      final next = await _channel.startUpdate(request);
      if (_disposed) return;
      if (next.phase == SelfUpdatePhase.unsupported) {
        _nativeUnavailable = true;
        _state = SelfUpdateState.unsupported;
      } else {
        _state = next;
      }
      notifyListeners();
    } on SelfUpdateException catch (error) {
      if (_disposed) return;
      _state = SelfUpdateState(
        phase: SelfUpdatePhase.failed,
        build: release.build,
        version: release.version,
        name: release.name,
        totalBytes: release.size,
        canOpenInstaller: false,
        canRetry:
            error.code != SelfUpdateErrorCode.insecureUrl &&
            error.code != SelfUpdateErrorCode.mountFailed &&
            error.code != SelfUpdateErrorCode.bundleInvalid,
        errorCode: error.code,
        message: error.message,
      );
      notifyListeners();
    }
  }

  /// 取消進行中的下載或預備流程。
  Future<void> cancel() async {
    if (_disposed || !isSupported) return;
    _actionError = null;
    try {
      final next = await _channel.cancel();
      if (_disposed) return;
      _state = next;
      notifyListeners();
    } on SelfUpdateException catch (error) {
      if (_disposed) return;
      _actionError = _sanitizeMessage(error.message);
      notifyListeners();
    }
  }

  /// 就緒狀態點擊「重新启动以完成更新」：啟動獨立小程序並優雅退出。
  Future<void> applyAndRestart() async {
    if (_disposed || !isSupported || _state.phase != SelfUpdatePhase.readyToRestart) return;
    _actionError = null;
    notifyListeners();
    try {
      final ok = await _channel.applyAndRestart();
      if (_disposed) return;
      if (ok && _state.phase == SelfUpdatePhase.readyToRestart) {
        _state = SelfUpdateState(
          phase: SelfUpdatePhase.restarting,
          build: _state.build,
          version: _state.version,
          name: _state.name,
          receivedBytes: _state.receivedBytes,
          totalBytes: _state.totalBytes,
        );
        notifyListeners();
      }
    } on SelfUpdateException catch (error) {
      if (_disposed) return;
      // 若原生端在回傳錯誤前已透過 stateChanged 切為 manualRequired（例如複查發現多實例），保留該狀態。
      if (_state.phase == SelfUpdatePhase.readyToRestart) {
        _actionError = _sanitizeMessage(error.message);
        notifyListeners();
      }
    }
  }

  /// 就緒狀態點擊「稍后」：放棄同卷預備目錄並重置回可更新狀態。
  Future<void> deferRestart() async {
    if (_disposed || !isSupported) return;
    _actionError = null;
    try {
      final next = await _channel.discardStaged();
      if (_disposed) return;
      _state = next;
      notifyListeners();
    } on SelfUpdateException catch (error) {
      if (_disposed) return;
      _actionError = _sanitizeMessage(error.message);
      notifyListeners();
    }
  }

  /// 打開已通過完整簽章核對的 DMG 安裝包（原生端開啟前會重驗簽章）。
  Future<void> openInstaller() async {
    if (_disposed || !isSupported || !selfUpdateCanOpenInstaller(_state)) return;
    _actionError = null;
    try {
      await _channel.openInstaller();
    } on SelfUpdateException catch (error) {
      if (_disposed) return;
      if (error.code.isSecurityFailure) {
        // 開啟前重驗簽章失敗：立刻切入安全失敗並移除開啟入口。
        _state = SelfUpdateState(
          phase: SelfUpdatePhase.failed,
          build: _state.build,
          version: _state.version,
          name: _state.name,
          totalBytes: _state.totalBytes,
          canOpenInstaller: false,
          canRetry:
              error.code == SelfUpdateErrorCode.signatureInvalid || error.code == SelfUpdateErrorCode.checksumMismatch,
          errorCode: error.code,
          message: error.message,
        );
      } else {
        _actionError = _sanitizeMessage(error.message);
      }
      notifyListeners();
    }
  }

  /// Android：尚未允許「安装未知应用」時開啟系統設定頁；返回後自動繼續安裝，無需重新下載。
  Future<void> openInstallSettings() async {
    if (_disposed || !isSupported || _state.phase != SelfUpdatePhase.permissionRequired) return;
    _actionError = null;
    notifyListeners();
    try {
      final ok = await _channel.openInstallSettings();
      if (_disposed) return;
      if (!ok && _state.phase == SelfUpdatePhase.permissionRequired) {
        _actionError = '无法直接打开系统设置，请在系统「设置 → 应用 → 特殊应用权限 → 安装未知应用」中允许「Tap Code」。';
        notifyListeners();
      }
    } on SelfUpdateException catch (error) {
      if (_disposed) return;
      _actionError = _sanitizeMessage(error.message);
      notifyListeners();
    }
  }

  /// 關閉「上次自动更新未能完成，已恢复原版本」提示並清除原生紀錄檔。
  Future<void> dismissLastError() async {
    if (_disposed || !isSupported) return;
    _lastError = null;
    _actionError = null;
    notifyListeners();
    await _safeClearLastError();
  }

  Future<void> _safeClearLastError() async {
    try {
      await _channel.clearLastError();
    } on SelfUpdateException {
      // 清除本機紀錄檔失敗不阻擋使用者操作。
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(_sub?.cancel());
    _sub = null;
    if (ownsChannel) {
      _channel.dispose();
    }
    super.dispose();
  }
}
