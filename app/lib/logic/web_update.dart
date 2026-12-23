// Linux 獨立網頁用戶端更新狀態模型（`/api/v1/system/web-update`）：
// 與執行內核（Tap Code Core）的更新頻道、開發環境配置、檢查與下載完全解耦，套用後僅刷新瀏覽器頁面，不重啟執行內核。
import 'compat.dart' show normalizeChannel;
import 'update.dart';

T? _as<T>(Object? value) => value is T ? value : null;
int? _int(Object? value) => value is num ? value.toInt() : null;

String? _textOrInt(Object? value) {
  if (value is num) return value.toInt().toString();
  if (value is String) {
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
  return null;
}

/// 目前正在提供的網頁用戶端安裝資訊。
class WebUpdateInstalled {
  const WebUpdateInstalled({
    this.version,
    this.build,
    this.channel,
    this.commit,
    this.deployedAt,
    this.minCore,
    this.minCoreLevel,
  });

  factory WebUpdateInstalled.fromJson(Object? raw) {
    if (raw is! Map) return const WebUpdateInstalled();
    return WebUpdateInstalled(
      version: _as<String>(raw['version']) ?? _as<String>(raw['webVersion']),
      build: _textOrInt(raw['build']) ?? _textOrInt(raw['web']),
      channel: normalizeChannel(_as<String>(raw['channel'])),
      commit: _as<String>(raw['commit']),
      deployedAt: _int(raw['deployedAt']),
      minCore: _as<String>(raw['minCore']),
      minCoreLevel: _int(raw['minCoreLevel']),
    );
  }

  final String? version;
  final String? build;
  final String? channel;
  final String? commit;
  final int? deployedAt;
  final String? minCore;
  final int? minCoreLevel;
}

/// 頻道中最新的網頁用戶端發佈版本與雙語更新日誌。
class WebUpdateLatest {
  const WebUpdateLatest({
    required this.version,
    this.build,
    this.channel = 'stable',
    this.sourceChannel,
    this.size = 0,
    this.newer = false,
    this.channelSwitch = false,
    this.blocked = false,
    this.blockedReason,
    this.minCore,
    this.minCoreLevel,
    this.minCoreVersion,
    this.clientApiLevel,
    this.page,
    this.publishedAt,
    this.notes,
    this.notesZh,
    this.notesEn,
    this.releaseNotes,
    this.releaseNotesZh,
    this.releaseNotesEn,
  });

  static WebUpdateLatest? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final version = _as<String>(raw['version'])?.trim() ?? '';
    if (version.isEmpty && raw['notes'] == null && raw['releaseNotesZh'] == null) return null;
    return WebUpdateLatest(
      version: version,
      build: _textOrInt(raw['build']),
      channel: _as<String>(raw['channel']) ?? 'stable',
      sourceChannel: _as<String>(raw['sourceChannel']),
      size: _int(raw['size']) ?? 0,
      newer: raw['newer'] == true,
      channelSwitch: raw['channelSwitch'] == true,
      blocked: raw['blocked'] == true || raw['compatibleWithCurrentCore'] == false,
      blockedReason: _as<String>(raw['blockedReason']),
      minCore: _as<String>(raw['minCore']),
      minCoreLevel: _int(raw['minCoreLevel']),
      minCoreVersion: _as<String>(raw['minCoreVersion']),
      clientApiLevel: _int(raw['clientApiLevel']),
      page: _as<String>(raw['page']),
      publishedAt: _as<String>(raw['publishedAt']),
      notes: _as<String>(raw['notes']),
      notesZh: _as<String>(raw['notesZh']),
      notesEn: _as<String>(raw['notesEn']),
      releaseNotes: _as<String>(raw['releaseNotes']),
      releaseNotesZh: _as<String>(raw['releaseNotesZh']),
      releaseNotesEn: _as<String>(raw['releaseNotesEn']),
    );
  }

  final String version;
  final String? build;
  final String channel;
  final String? sourceChannel;
  final int size;
  final bool newer;
  final bool channelSwitch;
  final bool blocked;
  final String? blockedReason;
  final String? minCore;
  final int? minCoreLevel;
  final String? minCoreVersion;
  final int? clientApiLevel;
  final String? page;
  final String? publishedAt;
  final String? notes;
  final String? notesZh;
  final String? notesEn;
  final String? releaseNotes;
  final String? releaseNotesZh;
  final String? releaseNotesEn;

  /// 可以下載：後端只在 [newer] 為真時接受下載（換頻道而內容不同時後端也寫 newer），頁面照同一個判斷，
  /// 不會出現按了「下载并切换」卻被拒絕的情況。
  bool get canDownload => newer && !blocked && version.isNotEmpty;

  /// 換頻道後要切換過去的那一版（舊後端只寫 channelSwitch、不寫 newer 時不算，因為它不接受下載）。
  bool get isChannelSwitch => channelSwitch && newer;

  /// 依指定語言（`zh` 或 `en`）挑選完整更新日誌。
  String? releaseNotesForLang(String lang) {
    if (lang == 'en') {
      if (releaseNotesEn?.trim().isNotEmpty ?? false) return releaseNotesEn;
      if (notesEn?.trim().isNotEmpty ?? false) return notesEn;
    } else {
      if (releaseNotesZh?.trim().isNotEmpty ?? false) return releaseNotesZh;
      if (notesZh?.trim().isNotEmpty ?? false) return notesZh;
    }
    return (releaseNotes?.trim().isNotEmpty ?? false) ? releaseNotes : notes;
  }
}

/// 單一頻道的網頁用戶端檢查快取。
class WebChannelSnapshot {
  const WebChannelSnapshot({
    required this.channel,
    this.checkedAt,
    this.checkError,
    this.checking = false,
    this.latest,
  });

  static WebChannelSnapshot? fromJson(String channel, Object? raw) {
    if (raw is! Map) return null;
    return WebChannelSnapshot(
      channel: channel,
      checkedAt: _int(raw['checkedAt']),
      checkError: _as<String>(raw['error']),
      checking: raw['checking'] == true,
      latest: WebUpdateLatest.fromJson(raw['latest']),
    );
  }

  final String channel;
  final int? checkedAt;
  final String? checkError;
  final bool checking;
  final WebUpdateLatest? latest;
}

/// 可以回到的上一版網頁用戶端（`rollback`，`POST /system/web-update/rollback` 換回這一版）。
class WebUpdateRollback {
  const WebUpdateRollback({
    required this.version,
    this.build,
    this.channel,
    this.compatible = true,
    this.blockedReason,
  });

  static WebUpdateRollback? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final version = _as<String>(raw['version'])?.trim() ?? '';
    if (version.isEmpty) return null;
    return WebUpdateRollback(
      version: version,
      build: _textOrInt(raw['build']),
      channel: normalizeChannel(_as<String>(raw['channel'])),
      compatible: raw['compatible'] != false,
      blockedReason: _as<String>(raw['blockedReason']),
    );
  }

  final String version;
  final String? build;
  final String? channel;

  /// 與目前執行內核相容才可以換回（不相容時 [blockedReason] 寫原因）。
  final bool compatible;
  final String? blockedReason;
}

/// `/api/v1/system/web-update` 完整狀態。
class WebUpdateStatus {
  const WebUpdateStatus({
    required this.available,
    this.mode,
    this.reason,
    this.channel = 'stable',
    this.dev,
    this.channels = const {},
    this.installed = const WebUpdateInstalled(),
    this.checkedAt,
    this.checkError,
    this.checking = false,
    this.latest,
    this.download = const UpdateDownload(),
    this.rollback,
  });

  factory WebUpdateStatus.fromJson(Map<String, dynamic> json) {
    final check = json['check'];
    final mode = _as<String>(json['mode']) ?? _as<String>(json['webMode']);
    final available = json['available'] is bool ? json['available'] as bool : mode == 'standalone';
    final rawChannels = json['channels'];
    return WebUpdateStatus(
      available: available,
      mode: mode,
      reason: _as<String>(json['reason']),
      channel: normalizeChannel(_as<String>(json['channel'])) ?? 'stable',
      dev: UpdateDevConfig.fromJson(json['dev']),
      channels: rawChannels is Map
          ? {
              for (final entry in rawChannels.entries)
                if (entry.key is String)
                  entry.key as String: ?WebChannelSnapshot.fromJson(entry.key as String, entry.value),
            }
          : const {},
      installed: WebUpdateInstalled.fromJson(json['installed']),
      checkedAt: check is Map ? _int(check['checkedAt']) : _int(json['checkedAt']),
      checkError: check is Map
          ? _as<String>(check['error'])
          : (_as<String>(json['checkError']) ?? _as<String>(json['error'])),
      checking: (check is Map && check['checking'] == true) || json['checking'] == true,
      latest: WebUpdateLatest.fromJson(json['latest']),
      download: UpdateDownload.fromJson(json['download']),
      rollback: WebUpdateRollback.fromJson(json['rollback']),
    );
  }

  final bool available;
  final String? mode;
  final String? reason;
  final String channel;
  final UpdateDevConfig? dev;
  final Map<String, WebChannelSnapshot> channels;
  final WebUpdateInstalled installed;
  final int? checkedAt;
  final String? checkError;
  final bool checking;
  final WebUpdateLatest? latest;
  final UpdateDownload download;

  /// 可以回到的上一版；沒有時是 null（舊後端也沒有這一欄）。
  final WebUpdateRollback? rollback;

  WebUpdateLatest? latestForChannel(String targetChannel) =>
      channels[targetChannel]?.latest ?? (channel == targetChannel ? latest : null);

  /// 目前下載就緒的更新包是否對應最新目標版本。
  bool get isDownloadReadyForLatest {
    final target = latest;
    if (download.state != 'ready') return false;
    if (target == null || target.version.isEmpty) return download.version.isNotEmpty;
    return download.version == target.version || download.web == target.version;
  }
}
