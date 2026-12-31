// iOS 開發版在應用內直接連接自建簽名服務（HTTPS）完成檢查更新、請求簽名與開啟安裝連結的純邏輯與 HTTP 客戶端。
//
// 安全與相容約束：
// - 僅在 iOS 原生開發版（依 App 自身的發佈頻道 `ownClientChannel == 'dev'` 判斷，不依選中的頻道）啟用；
// - 服務位址僅接受 HTTPS（禁止 HTTP、userinfo、查詢參數與片段）；
// - 訪問權杖僅送往使用者填寫的同主機與同連接埠 HTTPS 位址，關閉自動重新導向，絕不跟隨跨主機或降級至 HTTP 的重新導向；
// - 所有錯誤訊息與傳回值皆不回顯、不夾帶訪問權杖；
// - `POST /v2/projects/{id}/install` 的目前版本固定帶完整標籤名稱 `app-<TAP_CODE_CLIENT_VERSION>`，
//   且不傳送識別碼或鑰匙圈群組，交由簽名服務維持固定群組以保留已登入伺服器資料；
// - 安裝連結僅接受 `itms-services://` 且其 `url` 參數必須指向同一個簽名服務的 HTTPS 主機與連接埠。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../platform/platform.dart' show clientUserAgent, createHttpClient;
import 'compat.dart' show normalizeChannel, ownClientChannel;

/// Tap-Code iOS 套件的原始識別碼：簽名服務中剛好只有一個專案符合此識別碼時自動選定。
const String tapCodeIosBundleId = 'com.tap-code.ios';

/// 簽名進行中且頁面開啟在前景時的輪詢間隔。
const Duration iosSignerPollInterval = Duration(seconds: 5);

/// 服務版本過舊（未宣告 `install` 能力）時的固定提示文字。
const String iosSignerOutdatedMessage = '签名服务版本过旧，请先更新';

/// 服務支援 `install` 但尚未支援檢查時立即同步（未宣告 `install-sync` 能力）時的提示文字。
const String iosSignerLegacySyncDelayMessage = '签名服务版本较旧，新版本可能延迟约 15 分钟显示';

/// 判斷目前執行環境是否應顯示 iOS 開發版應用內簽名更新：
/// 僅限非網頁版的 iOS 平台，且 App 自身編入的發佈頻道為 `dev`（不依使用者在選單切換的目標頻道）。
bool isIosDevInAppUpdateSupported({
  required bool isWeb,
  required TargetPlatform platform,
  required String ownVersion,
  String? ownChannelOverride,
}) {
  if (isWeb || platform != TargetPlatform.iOS) return false;
  final resolved = normalizeChannel(ownChannelOverride) ?? ownClientChannel(version: ownVersion);
  return resolved == 'dev';
}

/// 組出送給簽名服務的完整目前版本標籤（例如 `dev-0.0.31` → `app-dev-0.0.31`）。
String? formatIosSignerCurrentVersion(String ownVersion) {
  final trimmed = ownVersion.trim();
  if (trimmed.isEmpty) return null;
  return trimmed.startsWith('app-') ? trimmed : 'app-$trimmed';
}

/// 錯誤分類：供設定與檢查流程分別說明是位址、權杖、網路、服務過舊還是簽名失敗。
enum IosSignerErrorKind { address, token, network, outdatedService, project, signing }

class IosSignerException implements Exception {
  const IosSignerException(this.kind, this.message, {this.supportsInstallSync, this.sync});

  final IosSignerErrorKind kind;
  final String message;
  final bool? supportsInstallSync;
  final IosSignerSyncInfo? sync;

  @override
  String toString() => message;
}

/// 驗證並正規化使用者填寫的簽名服務 HTTPS 位址（去除結尾斜線，拒絕 HTTP、userinfo、query 與 fragment）。
Uri normalizeIosSignerBaseUrl(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    throw const IosSignerException(IosSignerErrorKind.address, '请输入签名服务地址');
  }
  if (RegExp(r'\s').hasMatch(trimmed)) {
    throw const IosSignerException(IosSignerErrorKind.address, '签名服务地址不能包含空格或换行');
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasScheme || uri.host.trim().isEmpty) {
    throw const IosSignerException(IosSignerErrorKind.address, '请填写有效的 HTTPS 签名服务地址');
  }
  if (uri.scheme.toLowerCase() != 'https') {
    throw const IosSignerException(IosSignerErrorKind.address, '签名服务地址必须使用 HTTPS');
  }
  if (uri.userInfo.isNotEmpty) {
    throw const IosSignerException(IosSignerErrorKind.address, '签名服务地址不能包含账号或密码');
  }
  if (uri.hasQuery || uri.hasFragment) {
    throw const IosSignerException(IosSignerErrorKind.address, '签名服务地址不能包含查询参数或锚点');
  }
  var cleanPath = uri.path;
  while (cleanPath.endsWith('/')) {
    cleanPath = cleanPath.substring(0, cleanPath.length - 1);
  }
  return Uri(scheme: 'https', host: uri.host.toLowerCase(), port: uri.hasPort ? uri.port : null, path: cleanPath);
}

/// 兩個位址是否指向同一台簽名服務（主機與連接埠相同）；[saved] 為空或無法解析時視為不同。
/// [typed] 格式有誤時擲出與 [normalizeIosSignerBaseUrl] 相同的錯誤。
bool isSameIosSignerHost(String typed, String saved) {
  final next = normalizeIosSignerBaseUrl(typed);
  final current = Uri.tryParse(saved.trim());
  return current != null &&
      current.host.isNotEmpty &&
      current.host.toLowerCase() == next.host &&
      current.port == next.port;
}

/// 驗證訪問權杖格式（禁止空值與換行／控制字元，錯誤訊息絕不夾帶權杖原文）。
String validateIosSignerToken(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    throw const IosSignerException(IosSignerErrorKind.token, '请输入访问令牌');
  }
  if (trimmed.contains('\n') || trimmed.contains('\r')) {
    throw const IosSignerException(IosSignerErrorKind.token, '访问令牌不能包含换行');
  }
  for (final unit in trimmed.codeUnits) {
    if (unit < 0x20 || unit == 0x7f) {
      throw const IosSignerException(IosSignerErrorKind.token, '访问令牌包含无效控制字符');
    }
  }
  return trimmed;
}

/// 驗證服務傳回的安裝連結：
/// 僅接受 `itms-services://`，且其中的 `url` 參數必須指向與 [serviceBaseUri] 完全相同的 HTTPS 主機與連接埠。
Uri validateIosInstallUrl(String raw, {required Uri serviceBaseUri}) {
  final trimmed = raw.trim();
  final uri = Uri.tryParse(trimmed);
  if (uri == null ||
      uri.scheme.toLowerCase() != 'itms-services' ||
      uri.host.isNotEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment) {
    throw const IosSignerException(IosSignerErrorKind.signing, '安装链接协议无效，仅支持 itms-services://');
  }
  final action = uri.queryParameters['action'];
  if (action != null && action != 'download-manifest') {
    throw const IosSignerException(IosSignerErrorKind.signing, '安装链接动作参数无效');
  }
  final urls = uri.queryParametersAll['url'];
  if (urls == null || urls.length != 1 || urls.first.trim().isEmpty) {
    throw const IosSignerException(IosSignerErrorKind.signing, '安装链接缺少有效的清单地址');
  }
  final manifest = Uri.tryParse(urls.first.trim());
  if (manifest == null ||
      manifest.scheme.toLowerCase() != 'https' ||
      manifest.userInfo.isNotEmpty ||
      manifest.host.isEmpty ||
      manifest.host.toLowerCase() != serviceBaseUri.host.toLowerCase() ||
      manifest.port != serviceBaseUri.port) {
    throw const IosSignerException(IosSignerErrorKind.signing, '安装链接中的主机与当前签名服务不一致，已拒绝打开');
  }
  return uri;
}

/// 簽名服務上的專案摘要。
@immutable
class IosSignerProject {
  const IosSignerProject({required this.id, required this.name, required this.bundleId});

  factory IosSignerProject.fromJson(Map<String, dynamic> json) => IosSignerProject(
    id: (json['id'] as String? ?? '').trim(),
    name: (json['name'] as String? ?? '').trim(),
    bundleId: (json['bundle_id'] as String? ?? '').trim(),
  );

  final String id;
  final String name;
  final String bundleId;

  String get displayName => name.isNotEmpty ? name : id;
}

/// 從專案清單自動選定唯一一個 `bundle_id == com.tap-code.ios` 的專案；
/// 若沒有或有多個符合，回傳 null，交由介面列出清單讓使用者手動選擇。
IosSignerProject? resolveAutoSelectedIosProject(
  List<IosSignerProject> projects, {
  String targetBundleId = tapCodeIosBundleId,
}) {
  final matched = [
    for (final p in projects)
      if (p.id.isNotEmpty && p.bundleId == targetBundleId) p,
  ];
  return matched.length == 1 ? matched.first : null;
}

/// `POST /v2/projects/{id}/install` 的五種狀態。
enum IosSignerInstallState { upToDate, available, preparing, ready, failed }

/// 主動要求同步時的執行狀態。
enum IosSignerSyncStatus { synced, recent, skipped, failed }

/// `POST /v2/projects/{id}/install` 帶 `sync: true` 時回傳的同步結果。
@immutable
class IosSignerSyncInfo {
  const IosSignerSyncInfo({required this.status, this.at, this.code});

  static IosSignerSyncInfo? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final status = switch ((raw['status'] as String? ?? '').trim()) {
      'synced' => IosSignerSyncStatus.synced,
      'recent' => IosSignerSyncStatus.recent,
      'skipped' => IosSignerSyncStatus.skipped,
      'failed' => IosSignerSyncStatus.failed,
      _ => null,
    };
    if (status == null) return null;
    final atRaw = (raw['at'] as String?)?.trim();
    final codeRaw = (raw['code'] as String?)?.trim();
    return IosSignerSyncInfo(
      status: status,
      at: (atRaw != null && atRaw.isNotEmpty) ? atRaw : null,
      code: (codeRaw != null && codeRaw.isNotEmpty) ? codeRaw : null,
    );
  }

  final IosSignerSyncStatus status;
  final String? at;
  final String? code;
}

/// 目標版本資訊。
@immutable
class IosSignerTarget {
  const IosSignerTarget({required this.versionId, required this.version, this.publishedAt, this.size = 0, this.notes});

  factory IosSignerTarget.fromJson(Map<String, dynamic> json) {
    final rawSize = json['size'];
    final size = rawSize is num ? rawSize.toInt() : 0;
    final rawNotes = (json['notes'] as String?)?.trim();
    final rawPub = (json['published_at'] as String?)?.trim();
    return IosSignerTarget(
      versionId: (json['version_id'] as String? ?? '').trim(),
      version: (json['version'] as String? ?? '').trim(),
      publishedAt: (rawPub != null && rawPub.isNotEmpty) ? rawPub : null,
      size: size > 0 ? size : 0,
      notes: (rawNotes != null && rawNotes.isNotEmpty) ? rawNotes : null,
    );
  }

  final String versionId;
  final String version;
  final String? publishedAt;
  final int size;
  final String? notes;
}

/// `POST /v2/projects/{id}/install` 的解析結果。
@immutable
class IosSignerInstallResult {
  const IosSignerInstallResult({
    required this.state,
    this.target,
    this.order = 'unknown',
    this.jobId,
    this.phase,
    this.estimatedSeconds,
    this.installUrl,
    this.expiresAt,
    this.code,
    this.message,
    this.sync,
    this.supportsInstallSync,
  });

  factory IosSignerInstallResult.fromJson(Map<String, dynamic> json, {bool? supportsInstallSync}) {
    final rawState = (json['state'] as String? ?? '').trim();
    final state = switch (rawState) {
      'up_to_date' => IosSignerInstallState.upToDate,
      'available' => IosSignerInstallState.available,
      'preparing' => IosSignerInstallState.preparing,
      'ready' => IosSignerInstallState.ready,
      'failed' => IosSignerInstallState.failed,
      _ => throw const IosSignerException(IosSignerErrorKind.address, '签名服务返回的状态无法识别'),
    };
    final rawTarget = json['target'];
    final rawEst = json['estimated_seconds'];
    return IosSignerInstallResult(
      state: state,
      target: rawTarget is Map ? IosSignerTarget.fromJson(rawTarget.cast<String, dynamic>()) : null,
      order: (json['order'] as String? ?? 'unknown').trim(),
      jobId: _nonEmpty(json['job_id']),
      phase: _nonEmpty(json['phase']),
      estimatedSeconds: rawEst is num && rawEst.toInt() > 0 ? rawEst.toInt() : null,
      installUrl: _nonEmpty(json['install_url']),
      expiresAt: _nonEmpty(json['expires_at']),
      code: _nonEmpty(json['code']),
      message: _nonEmpty(json['message']),
      sync: IosSignerSyncInfo.fromJson(json['sync']),
      supportsInstallSync: supportsInstallSync,
    );
  }

  static String? _nonEmpty(Object? raw) {
    if (raw is! String) return null;
    final t = raw.trim();
    return t.isEmpty ? null : t;
  }

  final IosSignerInstallState state;
  final IosSignerTarget? target;
  final String order;
  final String? jobId;
  final String? phase;
  final int? estimatedSeconds;
  final String? installUrl;
  final String? expiresAt;
  final String? code;
  final String? message;
  final IosSignerSyncInfo? sync;
  final bool? supportsInstallSync;
}

/// 將服務端傳回的訊息去除可能意外出現的權杖與控制字元後再顯示。
String sanitizeIosSignerMessage(String? raw, {String? secret, required String fallback}) {
  if (raw == null) return fallback;
  var cleaned = raw.replaceAll(RegExp(r'[\x00-\x1F\x7F]+'), ' ').trim();
  if (secret != null && secret.isNotEmpty) {
    cleaned = cleaned.replaceAll(secret, '***');
  }
  if (cleaned.isEmpty) return fallback;
  return cleaned.length > 200 ? '${cleaned.substring(0, 200)}…' : cleaned;
}

/// 服務回報的失敗代碼對應的說明；未列出的代碼回傳 null，改顯示服務自己的訊息。
String? iosSignerFailureText(String? code) => switch (code?.trim()) {
  'no_published_version' => '签名服务中尚无可安装的版本，请确认项目的仓库设置并同步版本',
  'project_has_no_default_profile' => '签名服务的项目尚未指定默认签名配置，请先在服务端设置',
  'profile_unavailable' || 'profile_not_allowed_for_project' => '签名配置不可用或已过期，请在服务端检查证书与描述文件',
  'source_unavailable' => '签名服务无法读取未签名安装包，请在服务端检查 GitHub 访问令牌',
  'too_many_incomplete_jobs' || 'hourly_job_limit_reached' => '签名任务数量已达上限，请稍后重试',
  'link_signing_secret_not_configured' => '签名服务尚未配置安装链接密钥，请先在服务端设置',
  'dispatch_failed' => '签名任务未能启动，请稍后重试',
  _ => null,
};

/// 同步失敗時，將服務端回傳的固定錯誤碼對應為簡體中文書面說明（絕不直接顯示上游原始訊息）。
String iosSignerSyncFailureText(String? code) => switch (code?.trim()) {
  'token_missing' => '同步 GitHub 失败：服务端尚未配置 GitHub 访问令牌',
  'token_forbidden' => '同步 GitHub 失败：服务端 GitHub 访问令牌无效或权限不足',
  'repository_not_found' => '同步 GitHub 失败：未找到项目关联的 GitHub 仓库，或令牌无读取权限',
  'rate_limited' => '同步 GitHub 失败：GitHub 接口请求次数已达上限，请稍后重试',
  'timeout' => '同步 GitHub 失败：连接 GitHub 超时，已显示当前缓存版本',
  _ => '同步 GitHub 失败：暂时无法从 GitHub 获取最新发布，已显示当前缓存版本',
};

/// 將最近一次成功同步的 ISO 時間格式化為版本資訊行尾標記（不到 1 分鐘顯示「刚刚已同步」）。
String? formatIosSignerSyncTime(String? rawIso, {DateTime? now}) {
  if (rawIso == null || rawIso.trim().isEmpty) return null;
  final dt = DateTime.tryParse(rawIso.trim())?.toLocal();
  if (dt == null) return '刚刚已同步';
  final ref = (now ?? DateTime.now()).toLocal();
  final diff = ref.difference(dt);
  if (diff.inSeconds < 60 && diff.inSeconds >= -60) {
    return '刚刚已同步';
  }
  String two(int n) => n.toString().padLeft(2, '0');
  if (dt.year == ref.year && dt.month == ref.month && dt.day == ref.day) {
    return '${two(dt.hour)}:${two(dt.minute)} 已同步';
  }
  if (dt.year == ref.year) {
    return '${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)} 已同步';
  }
  return '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)} 已同步';
}

/// 簽名階段的可讀中文說明。
String formatIosSignerPhase(String? phase, {int? estimatedSeconds}) {
  final step = switch (phase?.trim()) {
    'queue' || 'queued' || 'pending' || 'dispatching' => '正在排队等待签名…',
    'preparing' => '正在准备签名环境…',
    'downloading' || 'fetching' => '正在拉取未签名安装包…',
    'signing' => '正在签名安装包…',
    'packaging' => '正在重新打包…',
    'uploading' || 'publishing' => '正在上传已签名的安装包…',
    final other? when other.isNotEmpty && !RegExp(r'^[a-z0-9_-]+$').hasMatch(other) => other,
    _ => '正在签名安装包…',
  };
  if (estimatedSeconds != null && estimatedSeconds > 0) {
    return '$step（预计约 $estimatedSeconds 秒）';
  }
  return step;
}

/// 簽名服務 HTTP 客戶端（支援測試替換，強制同主機 HTTPS 請求）。
class IosSignerClient {
  const IosSignerClient._();

  static const Duration _timeout = Duration(seconds: 20);
  static const int _maxSameHostRedirects = 3;

  @visibleForTesting
  static http.Client Function()? debugHttpClientFactory;

  static http.Client _createClient() => (debugHttpClientFactory ?? createHttpClient)();

  static Uri _endpoint(Uri base, String subPath) {
    final prefix = base.path;
    final joined = subPath.startsWith('/') ? '$prefix$subPath' : '$prefix/$subPath';
    return Uri(scheme: 'https', host: base.host, port: base.hasPort ? base.port : null, path: joined);
  }

  static Future<http.Response> _sendSameHost(
    http.Client client, {
    required Uri baseUri,
    required String method,
    required String subPath,
    String? token,
    Map<String, Object?>? jsonBody,
  }) async {
    var currentUri = _endpoint(baseUri, subPath);
    var currentMethod = method;
    var bodyBytes = jsonBody == null ? null : utf8.encode(jsonEncode(jsonBody));

    for (var hop = 0; hop <= _maxSameHostRedirects; hop++) {
      final req = http.Request(currentMethod, currentUri)
        ..followRedirects = false
        ..headers['Accept'] = 'application/json';
      if (clientUserAgent != null) {
        req.headers['User-Agent'] = clientUserAgent!;
      }
      if (token != null && token.isNotEmpty) {
        // 雙重確認只對使用者設定的同一台 HTTPS 主機與連接埠附帶權杖。
        if (currentUri.scheme != 'https' ||
            currentUri.host.toLowerCase() != baseUri.host.toLowerCase() ||
            currentUri.port != baseUri.port) {
          throw const IosSignerException(IosSignerErrorKind.address, '签名服务地址与目标主机不一致，已拒绝发送访问令牌');
        }
        req.headers['Authorization'] = 'Bearer $token';
      }
      if (bodyBytes != null) {
        req.headers['Content-Type'] = 'application/json; charset=utf-8';
        req.bodyBytes = bodyBytes;
      }

      final http.StreamedResponse streamed;
      try {
        streamed = await client.send(req).timeout(_timeout);
      } on TimeoutException {
        throw const IosSignerException(IosSignerErrorKind.network, '连接签名服务超时，请检查网络连接后重试');
      } catch (_) {
        throw const IosSignerException(IosSignerErrorKind.network, '无法连接签名服务，请检查网络或服务地址');
      }

      final status = streamed.statusCode;
      if (status == 301 || status == 302 || status == 303 || status == 307 || status == 308) {
        await streamed.stream.drain<void>();
        final location = streamed.headers['location']?.trim();
        if (location == null || location.isEmpty) {
          throw const IosSignerException(IosSignerErrorKind.address, '签名服务返回了空的重定向地址');
        }
        final next = currentUri.resolve(location);
        if (next.scheme.toLowerCase() != 'https' ||
            next.userInfo.isNotEmpty ||
            next.host.toLowerCase() != baseUri.host.toLowerCase() ||
            next.port != baseUri.port) {
          throw const IosSignerException(IosSignerErrorKind.address, '签名服务重定向至其他主机，已拒绝跟随并保护访问令牌');
        }
        currentUri = next;
        if (status == 303 || ((status == 301 || status == 302) && currentMethod == 'POST')) {
          currentMethod = 'GET';
          bodyBytes = null;
        }
        continue;
      }

      try {
        return await http.Response.fromStream(streamed).timeout(_timeout);
      } on TimeoutException {
        throw const IosSignerException(IosSignerErrorKind.network, '读取签名服务响应超时，请检查网络后重试');
      } catch (_) {
        throw const IosSignerException(IosSignerErrorKind.network, '读取签名服务响应失败，请检查网络连接');
      }
    }
    throw const IosSignerException(IosSignerErrorKind.address, '签名服务重定向次数过多，请检查服务地址');
  }

  /// 檢查 `GET /health`：確認此位址是 `v2` 簽名服務且具備 `install` 能力，並回報是否支援 `install-sync`。
  static Future<({bool supportsInstallSync})> _verifyHealth(http.Client client, Uri baseUri) async {
    final resp = await _sendSameHost(client, baseUri: baseUri, method: 'GET', subPath: '/health');
    if (resp.statusCode != 200) {
      throw const IosSignerException(IosSignerErrorKind.address, '该地址不是受支持的签名服务，请核对服务地址');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    } catch (_) {
      throw const IosSignerException(IosSignerErrorKind.address, '该地址返回的响应不是签名服务格式，请核对服务地址');
    }
    if (decoded is! Map || decoded['ok'] != true || decoded['contract'] != 'v2') {
      throw const IosSignerException(IosSignerErrorKind.address, '该地址不是受支持的签名服务，请核对服务地址');
    }
    final caps = decoded['capabilities'];
    final hasInstall = caps is List && caps.any((item) => item == 'install');
    if (!hasInstall) {
      throw const IosSignerException(IosSignerErrorKind.outdatedService, iosSignerOutdatedMessage);
    }
    final hasInstallSync = caps.any((item) => item == 'install-sync');
    return (supportsInstallSync: hasInstallSync);
  }

  /// 儲存設定前的兩步驗證：
  /// 1. `GET /health`（不帶權杖）確認位址是簽名服務且支援 `install`；
  /// 2. `GET /v2/projects`（帶權杖）確認訪問權杖有效並取回可選專案清單。
  static Future<({String normalizedUrl, List<IosSignerProject> projects, IosSignerProject? autoSelected})> verifySetup({
    required String rawUrl,
    required String rawToken,
  }) async {
    final baseUri = normalizeIosSignerBaseUrl(rawUrl);
    final token = validateIosSignerToken(rawToken);
    final client = _createClient();
    try {
      await _verifyHealth(client, baseUri);
      final resp = await _sendSameHost(client, baseUri: baseUri, method: 'GET', subPath: '/v2/projects', token: token);
      if (resp.statusCode == 401 || resp.statusCode == 403) {
        throw const IosSignerException(IosSignerErrorKind.token, '访问令牌无效或已失效，请核对访问令牌');
      }
      if (resp.statusCode != 200) {
        throw IosSignerException(IosSignerErrorKind.address, '签名服务获取项目列表失败（HTTP ${resp.statusCode}）');
      }
      final Object? decoded;
      try {
        decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      } catch (_) {
        throw const IosSignerException(IosSignerErrorKind.address, '签名服务返回的项目列表格式有误');
      }
      final rawList = decoded is Map ? decoded['projects'] : null;
      if (rawList is! List) {
        throw const IosSignerException(IosSignerErrorKind.address, '签名服务返回的项目列表格式有误');
      }
      final projects = [
        for (final item in rawList)
          if (item is Map) IosSignerProject.fromJson(item.cast<String, dynamic>()),
      ].where((p) => p.id.isNotEmpty).toList();
      if (projects.isEmpty) {
        throw const IosSignerException(IosSignerErrorKind.project, '签名服务中尚无可用项目，请先在服务端创建项目');
      }
      return (
        normalizedUrl: baseUri.toString(),
        projects: projects,
        autoSelected: resolveAutoSelectedIosProject(projects),
      );
    } finally {
      client.close();
    }
  }

  /// 呼叫 `POST /v2/projects/{id}/install` 檢查更新、啟動簽名或重新換取最新安裝連結。
  /// [verifyCapabilities] 為 true 時先核對 `/health` 的 `install` 與 `install-sync` 能力；
  /// [sync] 為 true 時（僅手動點擊檢查），先確認 `/health` 宣告 `install-sync` 才送出 `sync: true`，舊服務不送此欄以避免 400。
  static Future<IosSignerInstallResult> checkOrInstall({
    required String baseUrl,
    required String token,
    required String projectId,
    required String ownVersion,
    required bool start,
    bool sync = false,
    bool verifyCapabilities = false,
  }) async {
    final baseUri = normalizeIosSignerBaseUrl(baseUrl);
    final cleanToken = validateIosSignerToken(token);
    final cleanProject = projectId.trim();
    if (cleanProject.isEmpty) {
      throw const IosSignerException(IosSignerErrorKind.project, '尚未选择签名项目，请重新设置签名服务');
    }
    final currentTag = formatIosSignerCurrentVersion(ownVersion);

    final client = _createClient();
    try {
      bool? supportsInstallSync;
      if (verifyCapabilities || sync) {
        final health = await _verifyHealth(client, baseUri);
        supportsInstallSync = health.supportsInstallSync;
      }
      // 嚴格只送受允許的欄位，不指定識別碼與鑰匙圈群組；僅在服務明確宣告 install-sync 時才送 sync: true。
      final body = <String, Object?>{
        'current_version': ?currentTag,
        'start': start,
        if (sync && supportsInstallSync == true) 'sync': true,
      };
      final resp = await _sendSameHost(
        client,
        baseUri: baseUri,
        method: 'POST',
        subPath: '/v2/projects/${Uri.encodeComponent(cleanProject)}/install',
        token: cleanToken,
        jsonBody: body,
      );
      if (resp.statusCode == 401 || resp.statusCode == 403) {
        throw const IosSignerException(IosSignerErrorKind.token, '访问令牌无效或已失效，请在设置中更新令牌');
      }
      if (resp.statusCode == 404 || resp.statusCode == 405 || resp.statusCode == 501) {
        if (supportsInstallSync == null) {
          await _verifyHealth(client, baseUri);
        }
        if (resp.statusCode == 404) {
          throw const IosSignerException(IosSignerErrorKind.project, '签名服务中未找到所选项目，请重新设置签名服务');
        }
        throw const IosSignerException(IosSignerErrorKind.outdatedService, iosSignerOutdatedMessage);
      }
      final Object? decoded;
      try {
        decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      } catch (_) {
        throw IosSignerException(IosSignerErrorKind.signing, '签名服务响应格式有误（HTTP ${resp.statusCode}）');
      }
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        final (serverCode, serverMsg, rawSync) = switch (decoded) {
          final Map body => (body['error'], body['message'], body['sync']),
          _ => (null, null, null),
        };
        throw IosSignerException(
          IosSignerErrorKind.signing,
          iosSignerFailureText(serverCode is String ? serverCode : null) ??
              sanitizeIosSignerMessage(
                serverMsg is String ? serverMsg : null,
                secret: cleanToken,
                fallback: '请求签名服务失败（HTTP ${resp.statusCode}）',
              ),
          supportsInstallSync: supportsInstallSync,
          sync: IosSignerSyncInfo.fromJson(rawSync),
        );
      }
      if (decoded is! Map) {
        throw const IosSignerException(IosSignerErrorKind.signing, '签名服务响应格式有误');
      }
      final parsed = IosSignerInstallResult.fromJson(
        decoded.cast<String, dynamic>(),
        supportsInstallSync: supportsInstallSync,
      );
      final known = parsed.state == IosSignerInstallState.failed ? iosSignerFailureText(parsed.code) : null;
      if (known != null || parsed.message != null) {
        return IosSignerInstallResult(
          state: parsed.state,
          target: parsed.target,
          order: parsed.order,
          jobId: parsed.jobId,
          phase: parsed.phase,
          estimatedSeconds: parsed.estimatedSeconds,
          installUrl: parsed.installUrl,
          expiresAt: parsed.expiresAt,
          code: parsed.code,
          message: known ?? sanitizeIosSignerMessage(parsed.message, secret: cleanToken, fallback: '签名失败，请稍后重试'),
          sync: parsed.sync,
          supportsInstallSync: parsed.supportsInstallSync,
        );
      }
      return parsed;
    } finally {
      client.close();
    }
  }
}
