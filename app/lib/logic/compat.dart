// 執行內核與用戶端的雙向版本相容判定、三頻道識別、升級前多伺服器影響與防自鎖檢查。
//
// 判定一律以跨公開倉／私有倉統一的整數接口兼容等級為準，不跨倉直接比較 `pre-aa.bb.cc` 預覽序號；
// 對外文案使用平實的簡體中文書面語與版本號提示，不向使用者暴露內部 `apiLevel` 數值。
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'update.dart';

/// 公開發佈倉庫（正式版與預覽版預設來源）。
const String publicReleaseRepo = 'tapaixx/tapcode';

/// 公開發佈倉庫改名前的舊名稱（僅用於讀入本機偏好、快取快照或外部回報時正規化為 [publicReleaseRepo]）。
const String legacyPublicReleaseRepo = 'tapaixx/tap-code-releases';

/// 公開發佈倉庫的所有已知名稱（現行預設名稱、舊名稱與改名後的新名稱）；僅供不分大小寫且完整相符時正規化為 [publicReleaseRepo]。
const List<String> publicReleaseRepoAliases = [publicReleaseRepo, legacyPublicReleaseRepo, 'tapaixx/Tap-Code'];

/// 將公開發佈倉庫的已知名稱或不同大小寫正規化為 [publicReleaseRepo]；私有倉（如 `example/tap-code`）與其他倉庫原樣保留。
String canonicalPublicReleaseRepo(String raw) {
  final trimmed = raw.trim();
  final lower = trimmed.toLowerCase();
  if (publicReleaseRepoAliases.any((alias) => alias.toLowerCase() == lower)) {
    return publicReleaseRepo;
  }
  return trimmed;
}

/// 本用戶端自身的接口兼容等級（整數，僅於真實接口變更時遞增）。
const int ownClientApiLevel = 1;

/// 本用戶端正常操作核心業務所需的最低執行內核兼容等級（硬下限）。
const int ownMinCoreLevel = 1;

/// 本用戶端發揮全部功能所推薦的執行內核兼容等級（軟下限，低於此值仍可連接並走能力降級）。
const int ownRecommendedCoreLevel = 1;

/// 對應 [ownMinCoreLevel] 的可讀最低執行內核版本提示（供文案顯示，不參與大小比較）。
const String ownMinCoreVersion = '0.1';

/// 對應 [ownRecommendedCoreLevel] 的可讀推薦執行內核版本提示。
const String ownRecommendedCoreVersion = '0.1';

const _definedClientChannel = String.fromEnvironment('TAP_CODE_CLIENT_CHANNEL');
const _definedClientRepo = String.fromEnvironment('TAP_CODE_REPO');

/// 測試覆寫目前用戶端兼容參數；正式環境皆為 null。
@visibleForTesting
int? debugClientApiLevel;
@visibleForTesting
int? debugMinCoreLevel;
@visibleForTesting
int? debugRecommendedCoreLevel;
@visibleForTesting
String? debugMinCoreVersion;
@visibleForTesting
String? debugRecommendedCoreVersion;
@visibleForTesting
String? debugOwnClientChannel;

/// 測試覆寫建置時帶入的發版倉庫（`TAP_CODE_REPO`）；正式環境為 null。
@visibleForTesting
String? debugOwnClientRepo;

/// 本建置內建的開發版倉庫：建置時帶入的 `TAP_CODE_REPO` 不是公開倉時（開發版建置）就是它，否則是空字串。
/// 原生用戶端的開發版頻道沒有另外設定倉庫時預設查它。
String get ownClientDevRepo {
  final repo = canonicalPublicReleaseRepo(debugOwnClientRepo ?? _definedClientRepo);
  return repo == publicReleaseRepo ? '' : repo;
}

int get effectiveClientApiLevel => debugClientApiLevel ?? ownClientApiLevel;
int get effectiveMinCoreLevel => debugMinCoreLevel ?? ownMinCoreLevel;
int get effectiveRecommendedCoreLevel => debugRecommendedCoreLevel ?? ownRecommendedCoreLevel;
String get effectiveMinCoreVersion => debugMinCoreVersion ?? ownMinCoreVersion;
String get effectiveRecommendedCoreVersion => debugRecommendedCoreVersion ?? ownRecommendedCoreVersion;

/// 標準化更新頻道值（僅接受 `stable`、`preview`、`dev`）。
String? normalizeChannel(String? raw) {
  final value = raw?.trim().toLowerCase();
  return switch (value) {
    'stable' || 'preview' || 'dev' => value,
    _ => null,
  };
}

/// 頻道的中文名稱。
String channelLabel(String? channel) => switch (normalizeChannel(channel)) {
  'stable' => '正式版',
  'preview' => '预览版',
  'dev' => '开发版',
  _ => '',
};

/// 推算目前用戶端所屬的更新頻道（`stable`、`preview`、`dev`）；本機開發建置為 null。
/// 與後端 `installed_channel_and_repo` 對齊：私有倉建置視為 `dev`，公開倉依版本號種類推算。
String? ownClientChannel({required String version, String? channelOverride, String? repoOverride}) {
  if (debugOwnClientChannel != null) return normalizeChannel(debugOwnClientChannel);
  if (normalizeChannel(channelOverride) case final explicit?) return explicit;
  if (normalizeChannel(_definedClientChannel) case final envChannel?) return envChannel;
  final repo = canonicalPublicReleaseRepo(repoOverride ?? debugOwnClientRepo ?? _definedClientRepo);
  if (repo.isNotEmpty && repo != publicReleaseRepo) return 'dev';
  final kind = versionKindOf(version);
  return switch (kind) {
    '正式版' => 'stable',
    '预览版' => 'preview',
    '开发版' => 'dev',
    _ => null,
  };
}

/// 帶頻道前綴的用戶端顯示版本（例如 `开发版 dev-0.0.7`、`正式版 0.2`、`预览版 pre-0.1.3`、`开发构建`）。
String clientChannelVersion(String version, {String? channel}) {
  final trimmed = version.trim();
  if (trimmed.isEmpty) return '开发构建';
  final normalized = normalizeChannel(channel);
  return versionWithKind(trimmed, channel: normalized);
}

/// 帶頻道前綴的通用版本顯示（不把本機空字串轉成開發構建，適合顯示遠端執行內核或發佈版本）。
String versionWithChannel(String? version, {String? channel}) {
  final trimmed = version?.trim() ?? '';
  final ch = normalizeChannel(channel);
  if (trimmed.isEmpty) return channelLabel(ch);
  return versionWithKind(trimmed, channel: ch);
}

/// 執行內核在 `/api/v1/info` 或 `/system/update/summary` 宣告的相容資訊。
class CoreCompat {
  const CoreCompat({
    this.coreApiLevel = 1,
    this.minClientLevel = 1,
    this.minClientVersion,
    this.channel,
    this.known = false,
  });

  factory CoreCompat.fromJson(Object? raw) {
    if (raw is! Map) return const CoreCompat();
    int readLevel(Object? value) {
      if (value is num && value.toInt() > 0) return value.toInt();
      if (value is String) {
        final parsed = int.tryParse(value.trim());
        if (parsed != null && parsed > 0) return parsed;
      }
      return 1;
    }

    String? readText(Object? value) {
      if (value is! String) return null;
      final text = value.trim();
      return text.isEmpty ? null : text;
    }

    return CoreCompat(
      coreApiLevel: readLevel(raw['coreApiLevel']),
      minClientLevel: readLevel(raw['minClientLevel']),
      minClientVersion: readText(raw['minClientVersion']),
      channel: normalizeChannel(readText(raw['channel'])),
      known: true,
    );
  }

  final int coreApiLevel;
  final int minClientLevel;
  final String? minClientVersion;
  final String? channel;

  /// 後端是否明確回傳 `compat` 物件（舊後端沒有此欄時為 false，預設視為等級 1 向下相容）。
  final bool known;
}

/// 執行內核與目前用戶端的相容狀態。
enum CompatStatus {
  /// 完全相容。
  compatible,

  /// 部分相容（核心操作可用，但執行內核低於推薦等級，部分新功能受限）。
  partialCoreOutdated,

  /// 不相容：執行內核版本過舊，低於目前用戶端硬下限。
  incompatibleCoreOutdated,

  /// 不相容：目前用戶端版本過舊，低於該執行內核硬下限。
  incompatibleClientOutdated,
}

/// 單台執行內核與目前用戶端的相容評估結果。
class CompatAssessment {
  const CompatAssessment({
    required this.status,
    required this.coreApiLevel,
    required this.minClientLevel,
    this.coreVersion,
    this.coreChannel,
    this.minClientVersion,
    this.requiredCoreVersion,
    this.protocolMismatch = false,
  });

  final CompatStatus status;
  final int coreApiLevel;
  final int minClientLevel;
  final String? coreVersion;
  final String? coreChannel;
  final String? minClientVersion;
  final String? requiredCoreVersion;
  final bool protocolMismatch;

  bool get isCompatible => status == CompatStatus.compatible;
  bool get isPartial => status == CompatStatus.partialCoreOutdated;
  bool get isBlocked =>
      status == CompatStatus.incompatibleCoreOutdated || status == CompatStatus.incompatibleClientOutdated;

  /// 供伺服器清單膠囊使用的精簡標籤（完全相容時為空）。
  String get pillLabel => switch (status) {
    CompatStatus.compatible => '',
    CompatStatus.partialCoreOutdated => '内核偏旧',
    CompatStatus.incompatibleCoreOutdated || CompatStatus.incompatibleClientOutdated => '版本不兼容',
  };

  /// 不相容或偏舊時的簡短標題。
  String get headline => switch (status) {
    CompatStatus.compatible => '与当前客户端兼容',
    CompatStatus.partialCoreOutdated => '执行内核版本偏旧',
    CompatStatus.incompatibleCoreOutdated => '需要更新此执行内核',
    CompatStatus.incompatibleClientOutdated => '需要更新或切换客户端',
  };

  /// 給使用者看的一段完整說明（不暴露內部 `apiLevel` 數值）。
  String describe({required String clientVersion, String? clientChannel}) {
    final clientText = clientChannelVersion(clientVersion, channel: clientChannel);
    final coreText = versionWithChannel(coreVersion, channel: coreChannel);
    final reqCore = requiredCoreVersion ?? effectiveMinCoreVersion;
    final reqClient = minClientVersion;
    final crossChannelDev = normalizeChannel(coreChannel) == 'dev' && normalizeChannel(clientChannel) != 'dev';

    return switch (status) {
      CompatStatus.compatible => reqClient != null && reqClient.isNotEmpty ? '与当前客户端兼容（要求 $reqClient 及以上）' : '与当前客户端兼容',
      CompatStatus.partialCoreOutdated =>
        '此执行内核${coreText.isNotEmpty ? '（$coreText）' : ''}版本偏旧，部分新功能不可用，建议更新至 $reqCore 或更新版本。',
      CompatStatus.incompatibleCoreOutdated =>
        protocolMismatch
            ? '此执行内核的协议版本与当前客户端不兼容，请更新执行内核后重试。'
            : '此执行内核${coreText.isNotEmpty ? '（$coreText）' : ''}版本过旧。当前客户端（$clientText）需要执行内核 $reqCore 或更新版本，请先更新该执行内核。',
      CompatStatus.incompatibleClientOutdated =>
        protocolMismatch
            ? '当前客户端的协议版本与该执行内核不兼容，请更新客户端后重试。'
            : crossChannelDev
            ? '此执行内核位于开发版${coreText.isNotEmpty ? '（$coreText）' : ''}，当前客户端（$clientText）版本过旧。请更新或切换至开发版客户端。'
            : '当前客户端（$clientText）版本过旧。此执行内核${coreText.isNotEmpty ? '（$coreText）' : ''}需要客户端 ${reqClient ?? '更新版本'} 或更新版本，请先更新客户端。',
    };
  }
}

/// 評估一台執行內核與目前用戶端的相容關係。
/// 網頁版由該執行內核直接提供，不依 `apiLevel` 阻斷自己提供的頁面（過舊分頁已由 `ClientUpdate.ready` 處理）。
CompatAssessment assessServerCompat({
  CoreCompat? compat,
  int? protocolVersion,
  String? coreVersion,
  bool isWeb = false,
}) {
  final info = compat ?? const CoreCompat();
  if (protocolVersion != null && protocolVersion != 1) {
    return CompatAssessment(
      status: protocolVersion > 1 ? CompatStatus.incompatibleClientOutdated : CompatStatus.incompatibleCoreOutdated,
      coreApiLevel: info.coreApiLevel,
      minClientLevel: info.minClientLevel,
      coreVersion: coreVersion,
      coreChannel: info.channel,
      minClientVersion: info.minClientVersion,
      requiredCoreVersion: effectiveMinCoreVersion,
      protocolMismatch: true,
    );
  }
  if (isWeb) {
    return CompatAssessment(
      status: CompatStatus.compatible,
      coreApiLevel: info.coreApiLevel,
      minClientLevel: info.minClientLevel,
      coreVersion: coreVersion,
      coreChannel: info.channel,
      minClientVersion: info.minClientVersion,
    );
  }
  if (info.coreApiLevel < effectiveMinCoreLevel) {
    return CompatAssessment(
      status: CompatStatus.incompatibleCoreOutdated,
      coreApiLevel: info.coreApiLevel,
      minClientLevel: info.minClientLevel,
      coreVersion: coreVersion,
      coreChannel: info.channel,
      minClientVersion: info.minClientVersion,
      requiredCoreVersion: effectiveMinCoreVersion,
    );
  }
  if (effectiveClientApiLevel < info.minClientLevel) {
    return CompatAssessment(
      status: CompatStatus.incompatibleClientOutdated,
      coreApiLevel: info.coreApiLevel,
      minClientLevel: info.minClientLevel,
      coreVersion: coreVersion,
      coreChannel: info.channel,
      minClientVersion: info.minClientVersion,
    );
  }
  if (info.coreApiLevel < effectiveRecommendedCoreLevel) {
    return CompatAssessment(
      status: CompatStatus.partialCoreOutdated,
      coreApiLevel: info.coreApiLevel,
      minClientLevel: info.minClientLevel,
      coreVersion: coreVersion,
      coreChannel: info.channel,
      minClientVersion: info.minClientVersion,
      requiredCoreVersion: effectiveRecommendedCoreVersion,
    );
  }
  return CompatAssessment(
    status: CompatStatus.compatible,
    coreApiLevel: info.coreApiLevel,
    minClientLevel: info.minClientLevel,
    coreVersion: coreVersion,
    coreChannel: info.channel,
    minClientVersion: info.minClientVersion,
  );
}

/// 一台已連接伺服器的精簡相容摘要，供「设置 → 客户端」更新前評估多伺服器影響。
class ServerCompatSummary {
  const ServerCompatSummary({
    required this.id,
    required this.name,
    required this.compat,
    this.version,
    this.isCurrent = false,
  });

  final String id;
  final String name;
  final CoreCompat compat;
  final String? version;
  final bool isCurrent;
}

/// 用戶端安裝包與一台執行內核不相容的方向。
enum ClientBlockKind {
  /// 執行內核太舊：安裝包的 `minCoreLevel` 高於執行內核的 `coreApiLevel`，該更新執行內核或選較舊的相容版。
  coreTooOld,

  /// 用戶端太舊：安裝包的 `clientApiLevel` 低於執行內核要求的 `minClientLevel`，更舊的版本只會更不相容，
  /// 該換到有更新用戶端的頻道或等待發佈。
  clientTooOld,
}

/// [item] 與 [core] 不相容的方向；相容時是 null。等級未知（沒讀到 `-release.json`）時預設不擋；
/// [assumeBaseline] 時照等級 1 判定（找回退版用：沒有相容資訊的舊版只能當成最早的那一級）。
ClientBlockKind? clientBlockOf(ClientRelease item, CoreCompat core, {bool assumeBaseline = false}) {
  final clientLevel = item.clientApiLevel ?? (assumeBaseline ? 1 : null);
  if (clientLevel != null && clientLevel < core.minClientLevel) return ClientBlockKind.clientTooOld;
  final minCore = item.minCoreLevel ?? (assumeBaseline ? 1 : null);
  if (minCore != null && core.coreApiLevel < minCore) return ClientBlockKind.coreTooOld;
  return null;
}

/// 準備將用戶端升級或切換到 [target] 時，對多台已連接伺服器的影響。
class ClientUpdateImpact {
  const ClientUpdateImpact({this.incompatibleServers = const []});

  final List<ServerCompatSummary> incompatibleServers;

  bool get hasWarning => incompatibleServers.isNotEmpty;
}

/// 檢查若更新／切換至目標用戶端 [target]，哪些已知伺服器會因執行內核過舊或要求更高用戶端而不相容。
ClientUpdateImpact assessClientUpdateImpact({
  required ClientRelease target,
  required List<ServerCompatSummary> servers,
}) {
  final affected = <ServerCompatSummary>[];
  for (final server in servers) {
    if (clientBlockOf(target, server.compat) != null) affected.add(server);
  }
  return ClientUpdateImpact(incompatibleServers: affected);
}

/// 更新或切換執行內核後可能導致目前原生用戶端自鎖的方向。
enum CoreUpdateLockoutKind {
  /// 目標執行內核抬高了 `minClientLevel`，重啟後目前用戶端版本過舊將無法連接。
  clientTooOld,

  /// 切回較舊頻道（如開發版切回正式版）使目標執行內核低於目前用戶端 `minCoreLevel`，重啟後用戶端過高將無法相容。
  clientTooNew,
}

/// 更新／切換執行內核前的防自鎖警告。
class CoreUpdateLockout {
  const CoreUpdateLockout({
    required this.kind,
    required this.targetVersion,
    this.targetChannel,
    this.requiredClientVersion,
  });

  final CoreUpdateLockoutKind kind;
  final String targetVersion;
  final String? targetChannel;
  final String? requiredClientVersion;

  String describe({required String clientVersion, String? clientChannel}) {
    final targetLabel = versionWithChannel(targetVersion, channel: targetChannel);
    final clientLabel = clientChannelVersion(clientVersion, channel: clientChannel);
    return switch (kind) {
      CoreUpdateLockoutKind.clientTooOld =>
        '更新或切换至执行内核 $targetLabel 后，需要客户端 ${requiredClientVersion ?? '更新版本'} 或更新版本。当前客户端（$clientLabel）在重启后将无法连接此服务器，请同步更新客户端。',
      CoreUpdateLockoutKind.clientTooNew =>
        '切换至执行内核 $targetLabel 后，当前客户端（$clientLabel）版本过高将无法兼容此服务器，重启后需将客户端切换至匹配频道的版本。',
    };
  }
}

/// 在「设置 → 执行内核」應用更新或切換頻道前，檢查重啟後是否會鎖住目前原生用戶端。
/// 網頁版隨執行內核一同替換，不會自鎖，回傳 null。
CoreUpdateLockout? assessCoreUpdateLockout({required UpdateLatest target, required bool isWeb}) {
  if (isWeb) return null;
  final targetChannel = normalizeChannel(target.sourceChannel) ?? normalizeChannel(target.channel);
  if (target.minClientLevel != null && effectiveClientApiLevel < target.minClientLevel!) {
    return CoreUpdateLockout(
      kind: CoreUpdateLockoutKind.clientTooOld,
      targetVersion: target.version,
      targetChannel: targetChannel,
      requiredClientVersion: target.minClientVersion,
    );
  }
  if (target.coreApiLevel != null && target.coreApiLevel! < effectiveMinCoreLevel) {
    return CoreUpdateLockout(
      kind: CoreUpdateLockoutKind.clientTooNew,
      targetVersion: target.version,
      targetChannel: targetChannel,
    );
  }
  return null;
}

/// 用戶端更新／跨頻道切換提案類型。
enum ClientOfferKind {
  /// 同頻道（或無頻道差異）的新版本升級，嚴格要求 `build > ownBuild`。
  upgrade,

  /// 跨頻道切換（例如開發版切回正式版，或正式版切往開發版），允許 `build != ownBuild`（需二次確認防誤降級）。
  channelSwitch,
}

/// 給「设置 → 客户端」與側欄紅點使用的用戶端更新／切換提案。
class ClientOffer {
  const ClientOffer({
    required this.kind,
    required this.release,
    this.fallback,
    this.blockedByCurrentCore = false,
    this.highlightAsNotice = true,
    this.blockKind,
    this.blockingServer,
  });

  final ClientOfferKind kind;
  final ClientRelease release;

  /// 當 [release] 不相容目前執行內核時，同頻道中與目前執行內核相容的較舊回退版（若存在且比目前已裝新）。
  final ClientRelease? fallback;

  /// [release] 是否與目前的執行內核不相容（方向見 [blockKind]）。
  final bool blockedByCurrentCore;

  /// [release] 與目前執行內核不相容的方向；相容或無從判定時是 null。
  final ClientBlockKind? blockKind;

  /// 判定不相容的那一台（目前的根伺服器）；提示照它寫名稱，「前往更新执行内核」照它切換管理目標。
  final ServerCompatSummary? blockingServer;

  /// 是否應在側欄設定圖示點亮新版本提示紅點（相容的跨頻道切換預設不打擾，不點亮紅點）。
  final bool highlightAsNotice;

  bool get isChannelSwitch => kind == ClientOfferKind.channelSwitch;
}

/// 依所連伺服器的更新摘要與目前原生用戶端版本／頻道，決定是否提供升級或跨頻道切換提案。
ClientOffer? offerClientRelease({
  required UpdateLatest? latest,
  required String? platform,
  required String ownBuild,
  String? ownChannel,
  String? ownVersion,
  String? serverChannel,
  bool isServerIncompatible = false,
}) {
  if (platform == null || latest == null) return null;
  final mine = int.tryParse(ownBuild);
  if (mine == null || mine <= 0) return null;
  final clients = latest.clients;
  final offered = platform == 'windows' ? (clients['windowsSetup'] ?? clients['windows']) : clients[platform];
  if (offered == null) return null;

  final myCh = normalizeChannel(ownChannel);
  final targetCh =
      normalizeChannel(offered.channel) ?? normalizeChannel(serverChannel) ?? normalizeChannel(latest.sourceChannel);
  final crossChannel = myCh != null && targetCh != null && myCh != targetCh;
  final blockedByCurrent = !offered.compatibleWithCurrentCore;

  // 若最新候選與目前核心不相容，檢查是否有同頻道且比目前安裝更新的相容回退版。
  final usableFallback =
      blockedByCurrent &&
          offered.compatibleFallback != null &&
          (offered.compatibleFallback!.build > mine || (crossChannel && offered.compatibleFallback!.build != mine))
      ? offered.compatibleFallback
      : null;

  if (!crossChannel) {
    if (offered.build <= mine) return null;
    return ClientOffer(
      kind: ClientOfferKind.upgrade,
      release: offered,
      fallback: usableFallback,
      blockedByCurrentCore: blockedByCurrent,
      highlightAsNotice: !blockedByCurrent || usableFallback != null,
    );
  }

  // 跨頻道：建置號不同，或對外版本號不同即提供切換（避免同一個提交的正式版與預覽版重複提示）。
  final sameBuild = offered.build == mine;
  final sameVersion =
      ownVersion != null &&
      ownVersion.trim().isNotEmpty &&
      offered.version != null &&
      offered.version!.trim() == ownVersion.trim() &&
      targetCh == myCh;
  if (sameBuild || sameVersion) return null;

  // 若目標建置號嚴格大於目前且頻道切換是升往更新頻道／同向切換，仍視為 channelSwitch 以標明頻道差異與確認文案。
  return ClientOffer(
    kind: ClientOfferKind.channelSwitch,
    release: offered,
    fallback: usableFallback,
    blockedByCurrentCore: blockedByCurrent,
    // 相容的跨頻道差異不彈紅點打擾；只有在伺服器已不相容（需要切頻道自救）時才點亮提示。
    highlightAsNotice: isServerIncompatible,
  );
}
