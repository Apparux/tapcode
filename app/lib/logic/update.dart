// 更新（server/src/update.rs）的狀態給畫面用的部分：「关于与更新」的版本、大小、進度與更新說明怎麼寫，新版本跟
// 正在用的對照表（前端、後端、Mac 应用與各 CLI 的對話解析），與會話欄底部那一行寫什麼。對應 web/src/updateNotice.ts
// （逐行搬的），測試在 test/logic/update_test.dart（網頁端的案例一起搬過來）。原生用戶端（iOS、macOS、Android、Windows 版）有沒有新版本照
// 後端 latest.clients 判斷（newerClient，App 才有）。
import 'update_all.dart' show UpdateAllSummary;

T? _as<T>(Object? value) => value is T ? value : null;
int? _int(Object? value) => value is num ? value.toInt() : null;

/// 一個 CLI 的對話解析（後端裡它的外掛）的版本。
typedef ParserVersion = ({String id, int version});

List<ParserVersion>? _parsers(Object? value) => value is List
    ? [
        for (final item in value)
          if (item is Map && item['id'] is String) (id: item['id'] as String, version: _int(item['version']) ?? 0),
      ]
    : null;

final _newPreviewVersionRe = RegExp(r'^pre-\d+\.\d+\.\d+(?:-local\.\d+)?$');
final _newDevVersionRe = RegExp(r'^dev-\d+\.\d+\.\d+(?:-local\.\d+)?$');
final _newStableVersionRe = RegExp(r'^(\d+)\.(\d+)(?:-local\.\d+)?$');

/// 是否為新格式的對外版本號（`pre-aa.bb.cc`、`dev-aa.bb.cc` 或正式版 `aa.bb`，排除 `0.0`）。
bool isNewVersionFormat(String? version) {
  if (version == null) return false;
  final trimmed = version.trim();
  if (trimmed.isEmpty) return false;
  if (_newPreviewVersionRe.hasMatch(trimmed) || _newDevVersionRe.hasMatch(trimmed)) return true;
  final stable = _newStableVersionRe.firstMatch(trimmed);
  if (stable == null) return false;
  return !(int.parse(stable.group(1)!) == 0 && int.parse(stable.group(2)!) == 0);
}

/// 新格式版本號的種類名稱（`正式版`、`预览版` 或 `开发版`）；舊格式或空字串回傳 null。
String? versionKindOf(String? version) {
  if (version == null) return null;
  final trimmed = version.trim();
  if (_newDevVersionRe.hasMatch(trimmed)) return '开发版';
  if (_newPreviewVersionRe.hasMatch(trimmed)) return '预览版';
  final stable = _newStableVersionRe.firstMatch(trimmed);
  if (stable != null && !(int.parse(stable.group(1)!) == 0 && int.parse(stable.group(2)!) == 0)) {
    return '正式版';
  }
  return null;
}

/// 新格式版本號前面加種類（`正式版 0.1`、`预览版 pre-0.1.3`、`开发版 0.0.7`）；明確屬於 `dev` 頻道或 `dev-` 前綴時統一顯示為純淨的 `开发版 <版本號>`。
String versionWithKind(String version, {String? channel}) {
  final trimmed = version.trim();
  if (trimmed.isEmpty) return '';
  final isDev = channel?.trim().toLowerCase() == 'dev' || _newDevVersionRe.hasMatch(trimmed);
  if (isDev) {
    final bare = trimmed.replaceFirst(RegExp(r'^(?:pre|dev)-'), '');
    return '开发版 $bare';
  }
  final kind = versionKindOf(trimmed);
  return kind == null ? trimmed : '$kind $trimmed';
}

/// 去掉種類名稱、只留版本號（`开发版 0.0.15` → `0.0.15`），給標籤與會話欄這類窄的地方用；「开发构建」「暂未连接」這類
/// 沒有版本號的文字原樣傳回。
String bareVersion(String text) => text.replaceFirst(RegExp(r'^(?:正式版|预览版|开发版) (?=\S)'), '');

/// 用戶端「关于」顯示的版本字串：空值顯示 `开发构建`，新格式加種類，舊格式或本機 `0.1.0` 原樣顯示。
String clientDisplayVersion(String version) {
  final trimmed = version.trim();
  if (trimmed.isEmpty) return '开发构建';
  return versionWithKind(trimmed);
}

/// 用戶端這條線最新的網頁版（後端 `latest.webClient`）。
class WebClientRelease {
  const WebClientRelease({
    required this.version,
    this.minCore,
    this.minCoreLevel,
    this.page,
    this.newer = false,
    this.blocked = false,
  });

  static WebClientRelease? fromJson(Object? json) {
    if (json is! Map) return null;
    final version = _as<String>(json['version']);
    if (version == null || version.isEmpty) return null;
    return WebClientRelease(
      version: version,
      minCore: _as<String>(json['minCore']),
      minCoreLevel: _int(json['minCoreLevel']),
      page: _as<String>(json['page']),
      newer: json['newer'] == true,
      blocked: json['blocked'] == true,
    );
  }

  final String version;
  final String? minCore;
  final int? minCoreLevel;
  final String? page;
  final bool newer;
  final bool blocked;
}

/// 頻道的最新一版（後端跟正在用的比過）。
class UpdateLatest {
  const UpdateLatest({
    required this.version,
    this.channel = 'stable',
    this.sourceChannel,
    this.notes,
    this.notesZh,
    this.notesEn,
    this.releaseNotes,
    this.releaseNotesZh,
    this.releaseNotesEn,
    this.publishedAt,
    this.web,
    this.server,
    this.webChanged,
    this.serverChanged,
    this.parsers,
    this.app,
    this.appChanged,
    this.size = 0,
    this.newer = false,
    this.channelSwitch = false,
    this.restart = true,
    this.coreApiLevel,
    this.minClientLevel,
    this.minClientVersion,
    this.clients = const {},
    this.webClient,
  });

  factory UpdateLatest.fromJson(Map<String, dynamic> json) => UpdateLatest(
    version: _as<String>(json['version']) ?? '',
    channel: _as<String>(json['channel']) ?? 'stable',
    sourceChannel: _as<String>(json['sourceChannel']),
    notes: _as<String>(json['notes']),
    notesZh: _as<String>(json['notesZh']),
    notesEn: _as<String>(json['notesEn']),
    releaseNotes: _as<String>(json['releaseNotes']),
    releaseNotesZh: _as<String>(json['releaseNotesZh']),
    releaseNotesEn: _as<String>(json['releaseNotesEn']),
    publishedAt: _as<String>(json['publishedAt']),
    web: _as<String>(json['web']),
    server: _as<String>(json['server']),
    webChanged: _as<bool>(json['webChanged']),
    serverChanged: _as<bool>(json['serverChanged']),
    parsers: _parsers(json['parsers']),
    app: _as<String>(json['app']),
    appChanged: _as<bool>(json['appChanged']),
    size: _int(json['size']) ?? 0,
    newer: json['newer'] == true,
    channelSwitch: json['channelSwitch'] == true,
    restart: json['restart'] != false,
    coreApiLevel: _int(json['coreApiLevel']),
    minClientLevel: _int(json['minClientLevel']),
    minClientVersion: _as<String>(json['minClientVersion']),
    clients: _clients(json['clients']),
    webClient: WebClientRelease.fromJson(json['webClient']),
  );

  final String version;

  /// 在哪個 Release：stable（aa.bb）、preview 或 dev。
  final String channel;

  /// 查詢這份摘要時執行內核所選的更新頻道（`stable`、`preview` 或 `dev`）。
  final String? sourceChannel;

  /// 較目前版本更新的說明（後端 newer_notes，向下相容）。
  final String? notes;
  final String? notesZh;
  final String? notesEn;

  /// 最近若干個版本的完整更新說明（含目前已安裝版本與歷史版本，供更新日誌隨時查閱）。
  final String? releaseNotes;
  final String? releaseNotesZh;
  final String? releaseNotesEn;
  final String? publishedAt;

  /// 依指定語言（`zh` 或 `en`）挑選完整更新日誌，舊後端退回 `releaseNotes`／`notes`。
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

  /// 這一版的前端、後端版本；內容跟正在用的比有沒有改（更早的後端沒有這兩項）。
  final String? web;
  final String? server;
  final bool? webChanged;
  final bool? serverChanged;

  /// 這一版各 CLI 的對話解析版本（編譯在後端裡；更早的發佈沒記時沒有）。
  final List<ParserVersion>? parsers;

  /// 這一版 Mac 应用的版本；appChanged：服務由 App 代管、換過去會換掉 App。
  final String? app;
  final bool? appChanged;

  /// 發佈包的大小（位元組）。
  final int size;

  /// 比正在用的新，或跨频道切换目标可用。
  final bool newer;

  /// 是否为跨频道（或开发版更换私有仓库）切换。
  final bool channelSwitch;

  /// 換過去要重啟服務（後端有改）；不必時只換前端。
  final bool restart;

  /// 目標執行內核的接口兼容等級與要求的最低用戶端兼容等級／可讀版本（舊發佈資訊無此欄時為 null）。
  final int? coreApiLevel;
  final int? minClientLevel;
  final String? minClientVersion;

  /// 原生用戶端（ios、macos、android、windows）在 Release 上可以下載的最新一份；更早的後端、附件還沒到、認不出建置號時沒有那一項。
  final Map<String, ClientRelease> clients;

  /// 用戶端這條線最新的網頁版（可單獨更新，不重啟執行內核）；更早的後端沒有這一項。
  final WebClientRelease? webClient;

  /// 執行內核是否有可下載的新版本。
  bool get coreNewer => newer;

  /// 網頁用戶端是否有可單獨下載的新版本（未被 `minCore` 擋住）。
  bool get webNewer => webClient != null && webClient!.newer && !webClient!.blocked;

  /// 網頁用戶端有新版但因執行內核未達 `minCore` 而被擋住。
  bool get webBlocked => webClient != null && webClient!.newer && webClient!.blocked;

  /// 按「下载更新」是否有可下載的內容（執行內核或網頁用戶端任一項可更新）。
  bool get hasDownloadableUpdate => coreNewer || webNewer;

  /// 在「设置 → 执行内核」是否要顯示新版本或被擋住的提醒卡片。
  bool get hasAnyUpdateNotice => coreNewer || webNewer || webBlocked;

  /// 下載結果 [download] 是否對應到目前最新可下載的目標（執行內核新版，或僅網頁版新版）。
  bool matchesDownloadVersion(UpdateDownload download) {
    if (coreNewer && download.version == version) return true;
    if (!coreNewer && webNewer) {
      final webVer = webClient!.version;
      return download.version == webVer || download.web == webVer;
    }
    return false;
  }
}

/// 原生用戶端在 Release 上可以下載的一份（後端 latest.clients 的一項，server/src/update.rs 的 ClientBuild）：建置號照
/// runner 上傳時寫在附件標籤上的（release-ios.yml、release-app-macos.yml、release-android.yml），跟 App 編進去的
/// TAP_CODE_CLIENT_BUILD 同一套。
class ClientRelease {
  const ClientRelease({
    required this.build,
    required this.url,
    this.platform,
    this.name = '',
    this.size = 0,
    this.page,
    this.version,
    this.channel,
    this.clientApiLevel,
    this.minCoreLevel,
    this.minCoreVersion,
    this.compatibleWithCurrentCore = true,
    this.compatibleWithTargetCore = true,
    this.compatibleFallback,
    this.sha256Url,
    this.sigUrl,
    this.apiUrl,
    this.sha256ApiUrl,
    this.sigApiUrl,
  });

  /// 讀不懂（沒有建置號、沒有下載網址）時是 null。
  static ClientRelease? fromJson(Object? json, {String? platform}) {
    if (json is! Map) return null;
    final build = _int(json['build']);
    final url = _as<String>(json['url']);
    if (build == null || build <= 0 || url == null || url.isEmpty) return null;
    String? nonEmpty(Object? raw) {
      final value = _as<String>(raw)?.trim();
      return value != null && value.isNotEmpty ? value : null;
    }

    final resolvedPlatform = platform ?? nonEmpty(json['platform']);
    return ClientRelease(
      build: build,
      url: url,
      platform: resolvedPlatform,
      name: _as<String>(json['name']) ?? '',
      size: _int(json['size']) ?? 0,
      page: _as<String>(json['page']),
      version: nonEmpty(json['version']),
      channel: nonEmpty(json['channel']),
      clientApiLevel: _int(json['clientApiLevel']),
      minCoreLevel: _int(json['minCoreLevel']),
      minCoreVersion: nonEmpty(json['minCoreVersion']),
      compatibleWithCurrentCore: json['compatibleWithCurrentCore'] != false,
      compatibleWithTargetCore: json['compatibleWithTargetCore'] != false,
      compatibleFallback: ClientRelease.fromJson(json['compatibleFallback'], platform: resolvedPlatform),
      sha256Url: nonEmpty(json['sha256Url']),
      sigUrl: nonEmpty(json['sigUrl']),
      apiUrl: nonEmpty(json['apiUrl']),
      sha256ApiUrl: nonEmpty(json['sha256ApiUrl']),
      sigApiUrl: nonEmpty(json['sigApiUrl']),
    );
  }

  final int build;

  /// 下載的網址（GitHub 的附件）。
  final String url;

  /// 後端 `latest.clients` 裡的平台鍵（如 `macos`、`windowsSetup`、`windows`、`ios`、`android`）。
  final String? platform;

  /// 附件的檔名（新格式帶版本號，如 `Tap-Code-<ver>-ios-unsigned.ipa`、`Tap-Code-<ver>-macos-unsigned.dmg`、`Tap-Code-<ver>-android-arm64.apk`、`Tap-Code-<ver>-windows-x64-setup.exe`（另有便攜版 `Tap-Code-<ver>-windows-x64-unsigned.zip`）；舊預覽版為固定名稱）。
  final String name;
  final int size;

  /// 那一份所在的 Release 頁面。
  final String? page;

  /// 對外版本號（如 `pre-0.1.3`、`0.1`）；舊後端沒有這一項時為 null。
  final String? version;

  /// 所屬更新頻道（`stable`、`preview` 或 `dev`）。
  final String? channel;

  /// 該用戶端版本的接口兼容等級與最低執行內核要求。
  final int? clientApiLevel;
  final int? minCoreLevel;
  final String? minCoreVersion;

  /// 與目前執行內核（以及同時更新後的目標執行內核）是否相容；舊後端未帶此欄時預設為 true。
  final bool compatibleWithCurrentCore;
  final bool compatibleWithTargetCore;

  /// 當最新用戶端不相容目前執行內核時，同頻道中與目前執行內核相容的最新回退版。
  final ClientRelease? compatibleFallback;

  /// 對應 `.sha256` 校驗檔的下載網址；舊後端或無校驗檔時為 null。
  final String? sha256Url;

  /// 對應 `.sig` Ed25519 簽章檔的下載網址；舊後端或未簽章平台（如 iOS、Android）為 null。
  final String? sigUrl;

  /// GitHub API 附件端點（`https://api.github.com/repos/.../releases/assets/<id>`），供私有倉庫換取短效預簽名下載網址。
  final String? apiUrl;
  final String? sha256ApiUrl;
  final String? sigApiUrl;

  ClientRelease copyWith({
    int? clientApiLevel,
    int? minCoreLevel,
    String? minCoreVersion,
    bool? compatibleWithCurrentCore,
    bool? compatibleWithTargetCore,
    ClientRelease? compatibleFallback,
    bool clearCompatibleFallback = false,
  }) => ClientRelease(
    build: build,
    url: url,
    platform: platform,
    name: name,
    size: size,
    page: page,
    version: version,
    channel: channel,
    clientApiLevel: clientApiLevel ?? this.clientApiLevel,
    minCoreLevel: minCoreLevel ?? this.minCoreLevel,
    minCoreVersion: minCoreVersion ?? this.minCoreVersion,
    compatibleWithCurrentCore: compatibleWithCurrentCore ?? this.compatibleWithCurrentCore,
    compatibleWithTargetCore: compatibleWithTargetCore ?? this.compatibleWithTargetCore,
    compatibleFallback: clearCompatibleFallback ? null : (compatibleFallback ?? this.compatibleFallback),
    sha256Url: sha256Url,
    sigUrl: sigUrl,
    apiUrl: apiUrl,
    sha256ApiUrl: sha256ApiUrl,
    sigApiUrl: sigApiUrl,
  );
}

/// 後端 `/system/update/client-download` 解析後的實際下載網址（私有倉庫為短效免驗證預簽名網址）。
class ClientDownloadUrls {
  const ClientDownloadUrls({required this.url, this.sha256Url, this.sigUrl});

  static ClientDownloadUrls? fromJson(Object? json) {
    if (json is! Map) return null;
    String? nonEmpty(Object? raw) {
      final value = _as<String>(raw)?.trim();
      return value != null && value.isNotEmpty ? value : null;
    }

    final url = nonEmpty(json['url']);
    if (url == null) return null;
    return ClientDownloadUrls(url: url, sha256Url: nonEmpty(json['sha256Url']), sigUrl: nonEmpty(json['sigUrl']));
  }

  final String url;
  final String? sha256Url;
  final String? sigUrl;
}

Map<String, ClientRelease> _clients(Object? value) => value is Map
    ? {
        for (final entry in value.entries)
          if (entry.key is String)
            if (ClientRelease.fromJson(entry.value, platform: entry.key as String) case final ClientRelease release)
              entry.key as String: release,
      }
    : const {};

/// [platform]（ios、macos、android、windows）有比這個 App 新的一份可以下載時是它。網頁版（[platform] 是 null，部署後自己換新版）、自己建的
/// 看不出建置號（[own] 是空的或 0）、後端沒有這一項（更早的後端、附件還沒到、認不出建置號）、Release 上的一份不比這個 App
/// 新（Mac 睡著時仍是上一次建的）都是 null，不提示。
///
/// Windows 優先取安裝檔（後端的 `windowsSetup`，`Tap-Code-<ver>-windows-x64-setup.exe`）：App 內自更新與下載都用它；
/// 舊後端只認得 `windows`（便攜版壓縮包）時退回那一項，畫面上的「下载」改開發布頁面（[isWindowsPortableZip]）。
ClientRelease? newerClient(UpdateLatest? latest, {required String? platform, required String own}) {
  if (platform == null) return null;
  final mine = int.tryParse(own);
  if (mine == null || mine <= 0) return null;
  final clients = latest?.clients ?? const <String, ClientRelease>{};
  final offered = platform == 'windows' ? (clients['windowsSetup'] ?? clients['windows']) : clients[platform];
  return offered != null && offered.build > mine ? offered : null;
}

/// 舊後端給的 Windows 新版是便攜版壓縮包（不是安裝檔）。
bool isWindowsPortableZip(ClientRelease release) => release.name.toLowerCase().endsWith('.zip');

/// 原生用戶端新版本提示的版本標示：優先顯示對外版本（含種類）；舊後端沒有 `version` 時退回 `vN`。
String clientReleaseLabel(ClientRelease release) => release.version != null && release.version!.isNotEmpty
    ? versionWithKind(release.version!, channel: release.channel)
    : 'v${release.build}';

/// 「客户端有新版本 预览版 pre-0.1.3」（舊後端退回「客户端有新版本 v431」）：設定「客户端」那一頁的那一列與設定鍵的名稱。
String clientNewerText(ClientRelease release) => '客户端有新版本 ${clientReleaseLabel(release)}';

/// 「有新版本 预览版 pre-0.1.3」（舊後端退回「有新版本 v431」）：設定分類「客户端」底下的摘要。
String clientNewerBrief(ClientRelease release) => '有新版本 ${clientReleaseLabel(release)}';

/// 下載：沒在下載（idle）、下載中（running：位元組）、下載好了還沒換過去（ready）、沒成功（failed）。
class UpdateDownload {
  const UpdateDownload({
    this.state = 'idle',
    this.version = '',
    this.received = 0,
    this.total = 0,
    this.restart = true,
    this.error = '',
    this.at,
    this.web,
  });

  factory UpdateDownload.fromJson(Object? json) {
    if (json is! Map) return const UpdateDownload();
    return UpdateDownload(
      state: _as<String>(json['state']) ?? 'idle',
      version: _as<String>(json['version']) ?? '',
      received: _int(json['received']) ?? 0,
      total: _int(json['total']) ?? 0,
      restart: json['restart'] != false,
      error: _as<String>(json['error']) ?? '',
      at: _int(json['at']),
      web: _as<String>(json['web']),
    );
  }

  final String state;
  final String version;
  final int received;
  final int total;
  final bool restart;
  final String error;
  final int? at;

  /// 已下載的網頁用戶端版本（單獨換網頁版或兩項一起下載時由後端提供）。
  final String? web;
}

/// 換到下載好的那一版（apply）、回到上一版（rollback）。
class UpdateJob {
  const UpdateJob({
    required this.kind,
    this.target,
    this.running = false,
    this.exit,
    required this.startedAt,
    this.finishedAt,
    this.log = '',
  });

  static UpdateJob? fromJson(Object? json) {
    if (json is! Map) return null;
    return UpdateJob(
      kind: _as<String>(json['kind']) ?? 'apply',
      target: _as<String>(json['target']),
      running: json['running'] == true,
      exit: _int(json['exit']),
      startedAt: _int(json['startedAt']) ?? 0,
      finishedAt: _int(json['finishedAt']),
      log: _as<String>(json['log']) ?? '',
    );
  }

  final String kind;
  final String? target;
  final bool running;
  final int? exit;
  final int startedAt;
  final int? finishedAt;

  /// 換版本的紀錄（英文的命令輸出）。
  final String log;
}

/// 正在用的各部分（`/system/update` 的 installed）。
class InstalledParts {
  const InstalledParts({
    this.web,
    this.webVersion,
    this.hasWebVersionField = false,
    this.server,
    this.parsers,
    this.app,
    this.version,
    this.channel,
    this.commit,
    this.deployedAt,
  });

  factory InstalledParts.fromJson(Object? json) {
    if (json is! Map) return const InstalledParts();
    final app = json['app'];
    return InstalledParts(
      web: _as<String>(json['web']),
      webVersion: _as<String>(json['webVersion']),
      hasWebVersionField: json.containsKey('webVersion'),
      server: _as<String>(json['server']),
      parsers: _parsers(json['parsers']),
      app: app is Map ? (version: _as<String>(app['version'])) : null,
      version: _as<String>(json['version']),
      channel: _as<String>(json['channel']),
      commit: _as<String>(json['commit']),
      deployedAt: _int(json['deployedAt']),
    );
  }

  final String? web;

  /// 正在提供的網頁版對外版本（新後端 `installed.webVersion`）；舊後端沒有此欄位。
  final String? webVersion;

  /// JSON 的 `installed` 是否包含 `webVersion` 欄位（用來區分新舊後端）。
  final bool hasWebVersionField;
  final String? server;

  /// 正在執行的後端帶的對話解析（更早的後端沒有）。
  final List<ParserVersion>? parsers;

  /// 代管服務的 Mac 应用；服務不是 App 代管的（Linux、部署腳本自己的 LaunchAgent）沒有。
  final ({String? version})? app;

  /// 整份的版本（更早的部署方式沒有版本號，只記得提交）。
  final String? version;
  final String? channel;
  final String? commit;
  final int? deployedAt;
}

/// 上一次部署的版本（「回到上一版」）。
class UpdatePrevious {
  const UpdatePrevious({
    required this.release,
    this.deployedAt,
    this.version,
    this.restart,
    this.serverChanged,
    this.appChanged,
  });

  static UpdatePrevious? fromJson(Object? json) {
    if (json is! Map) return null;
    return UpdatePrevious(
      release: _as<String>(json['release']) ?? '',
      deployedAt: _int(json['deployedAt']),
      version: _as<String>(json['version']),
      restart: _as<bool>(json['restart']),
      serverChanged: _as<bool>(json['serverChanged']),
      appChanged: _as<bool>(json['appChanged']),
    );
  }

  final String release;
  final int? deployedAt;
  final String? version;
  final bool? restart;
  final bool? serverChanged;
  final bool? appChanged;
}

/// 執行內核維護的「開發環境」設定（後端僅回報開關、倉庫地址與是否已存權杖，不回傳權杖明文）。
class UpdateDevConfig {
  const UpdateDevConfig({this.enabled = false, this.repo = '', this.hasToken = false});

  static UpdateDevConfig? fromJson(Object? json) {
    if (json is! Map) return null;
    final repo = _as<String>(json['repo']) ?? '';
    final enabled = json['enabled'] is bool ? json['enabled'] as bool : repo.trim().isNotEmpty;
    return UpdateDevConfig(enabled: enabled, repo: repo, hasToken: json['hasToken'] == true);
  }

  final bool enabled;
  final String repo;
  final bool hasToken;

  /// 開發環境已開啟且已填寫私有倉庫時，執行內核與用戶端皆可切換至「开发版」頻道。
  bool get isUnlocked => enabled && repo.trim().isNotEmpty;
}

/// 單一頻道的快取檢查結果（供用戶端獨立選擇頻道查詢與下載，不改動執行內核自身的更新頻道）。
class ChannelSnapshot {
  const ChannelSnapshot({required this.channel, this.checkedAt, this.checkError, this.checking = false, this.latest});

  static ChannelSnapshot? fromJson(String channel, Object? json) {
    if (json is! Map) return null;
    return ChannelSnapshot(
      channel: channel,
      checkedAt: _int(json['checkedAt']),
      checkError: _as<String>(json['error']),
      checking: json['checking'] == true,
      latest: json['latest'] is Map ? UpdateLatest.fromJson((json['latest'] as Map).cast<String, dynamic>()) : null,
    );
  }

  final String channel;
  final int? checkedAt;
  final String? checkError;
  final bool checking;
  final UpdateLatest? latest;
}

Map<String, ChannelSnapshot> _channels(Object? value) => value is Map
    ? {
        for (final entry in value.entries)
          if (entry.key is String)
            if (ChannelSnapshot.fromJson(entry.key as String, entry.value) case final ChannelSnapshot snap)
              entry.key as String: snap,
      }
    : const {};

/// `/system/update` 的整份狀態。
class UpdateStatus {
  const UpdateStatus({
    required this.available,
    this.canRestart = false,
    this.reason,
    this.migrate = false,
    this.channel = 'stable',
    this.dev,
    this.channels = const {},
    this.installed = const InstalledParts(),
    this.runningServer,
    this.checkedAt,
    this.checkError,
    this.checking = false,
    this.latest,
    this.download = const UpdateDownload(),
    this.job,
    this.previous,
    this.all,
  });

  factory UpdateStatus.fromJson(Map<String, dynamic> json) {
    final check = json['check'];
    final running = json['running'];
    final installed = InstalledParts.fromJson(json['installed']);
    return UpdateStatus(
      available: json['available'] == true,
      canRestart: json['canRestart'] == true,
      reason: _as<String>(json['reason']),
      // 較早版本的後端沒有這一項：改照 installed.app 判斷（服務由舊版托管 App 代管時才有），
      // 確保連到尚未更新的舊代管部署時仍會先觸發遷移。網頁端跟著後端一起換，不必這樣補。
      migrate: _as<bool>(json['migrate']) ?? installed.app != null,
      channel: _as<String>(json['channel']) ?? 'stable',
      dev: UpdateDevConfig.fromJson(json['dev']),
      channels: _channels(json['channels']),
      installed: installed,
      runningServer: running is Map ? _as<String>(running['server']) : null,
      checkedAt: check is Map ? _int(check['checkedAt']) : null,
      checkError: check is Map ? _as<String>(check['error']) : null,
      checking: check is Map && check['checking'] == true,
      latest: json['latest'] is Map ? UpdateLatest.fromJson((json['latest'] as Map).cast<String, dynamic>()) : null,
      download: UpdateDownload.fromJson(json['download']),
      job: UpdateJob.fromJson(json['job']),
      previous: UpdatePrevious.fromJson(json['previous']),
      all: UpdateAllSummary.fromJson(json['all']),
    );
  }

  /// 是部署腳本裝的（開發模式不能從這裡更新；不能時 [reason] 寫原因）。
  final bool available;
  final bool canRestart;
  final String? reason;

  /// 還由旧版托管应用代管：更新前部署腳本先遷移到系統服務、移除舊 App，執行內核重啟一次（這時 latest、download 的
  /// restart 一律是 true，appChanged 是 false；更早的後端沒有這一項，照 installed.app 判斷，restart、appChanged 照它補）。
  final bool migrate;

  /// 更新從哪個頻道來：stable、preview、dev。
  final String channel;

  /// 開發環境的開關與私有倉庫設定；舊後端不支援開發環境時為 null。
  final UpdateDevConfig? dev;

  /// 各頻道最近一次檢查快取（`stable`、`preview`、`dev`）。
  final Map<String, ChannelSnapshot> channels;
  final InstalledParts installed;

  /// 正在執行的後端的版本。
  final String? runningServer;
  final int? checkedAt;
  final String? checkError;
  final bool checking;
  final UpdateLatest? latest;
  final UpdateDownload download;
  final UpdateJob? job;
  final UpdatePrevious? previous;
  final UpdateAllSummary? all;

  /// 取得指定頻道的最新發佈摘要（若該頻道即目前核心頻道，退回 `latest`）。
  UpdateLatest? latestForChannel(String targetChannel) =>
      channels[targetChannel]?.latest ?? (channel == targetChannel ? latest : null);
}

/// 會話欄底部那一行寫什麼（noticeOf）。
sealed class NoticeState {
  const NoticeState();
}

class NoticeNone extends NoticeState {
  const NoticeNone();
}

class NoticeAvailable extends NoticeState {
  const NoticeAvailable(this.version, this.size, {this.webOnly = false});
  final String version;
  final int size;
  final bool webOnly;
}

class NoticeDownloading extends NoticeState {
  const NoticeDownloading(this.version, this.percent);
  final String version;
  final int? percent;
}

class NoticeReady extends NoticeState {
  const NoticeReady(this.version, this.restart);
  final String version;
  final bool restart;
}

class NoticeRunning extends NoticeState {
  const NoticeRunning(this.startedAt, this.rollback);
  final int startedAt;
  final bool rollback;
}

class NoticeFailed extends NoticeState {
  const NoticeFailed(this.download);
  final bool download;
}

/// 上一次沒成功的提示留多久（之後就照常寫可以更新）。
const _failedFor = 24 * 60 * 60 * 1000;

bool _recent(int? at, int now) => at == null || at == 0 || now - at < _failedFor;

/// 後端的更新摘要（`/system/update/summary`，只讀本機的檔案）：會話欄底部那一行照它寫。[migrate]：還由旧版托管应用代管，
/// 更新前先遷移（問的那一句寫遷移，見 [confirmText]）。
typedef UpdateSummary = ({
  bool available,
  String channel,
  UpdateDevConfig? dev,
  bool hasDevField,
  Map<String, ChannelSnapshot> channels,
  UpdateLatest? latest,
  UpdateDownload download,
  UpdateJob? job,
  bool migrate,
  UpdateAllSummary? all,
});

/// 讀摘要；讀不懂的欄位當成沒有。
UpdateSummary updateSummaryOf(Map<String, dynamic> json) => (
  available: json['available'] == true,
  channel: _as<String>(json['channel']) ?? 'stable',
  dev: UpdateDevConfig.fromJson(json['dev']),
  hasDevField: json.containsKey('dev'),
  channels: _channels(json['channels']),
  latest: json['latest'] is Map ? UpdateLatest.fromJson((json['latest'] as Map).cast<String, dynamic>()) : null,
  download: UpdateDownload.fromJson(json['download']),
  job: UpdateJob.fromJson(json['job']),
  migrate: json['migrate'] == true,
  all: UpdateAllSummary.fromJson(json['all']),
);

/// 從完整 [UpdateStatus] 同步推導摘要（供「设置 → 执行内核」與「设置 → 客户端」共用記憶體狀態，不另發 HTTP 請求）。
/// `/system/update` 不含 `all` 欄位，需透過 [existingAll] 保留先前自 `/system/update/summary` 讀到的「全部更新」狀態。
UpdateSummary updateSummaryFromStatus(UpdateStatus status, {bool? hasDevField, UpdateAllSummary? existingAll}) => (
  available: status.available,
  channel: status.channel,
  dev: status.dev,
  hasDevField: hasDevField ?? (status.dev != null),
  channels: status.channels,
  latest: status.latest,
  download: status.download,
  job: status.job,
  migrate: status.migrate,
  all: status.all ?? existingAll,
);

/// 這台按了換版本（套用、回到上一版；網頁端 updateNotice.ts 的 Applying）：按的時間（這台的時鐘）、哪一種、按之前那一次
/// 工作的開始時間（後端的時鐘，用來認出之後那一次才是這裡按的）。做完之前一直寫「正在更新」。
typedef Applying = ({int at, String kind, int? before});

/// 這一次工作是不是這台按的那一次：按了之後才開始的（開始時間跟按之前那一次不同）。
bool ownJob(Applying? applying, UpdateJob? job) => applying != null && job != null && job.startedAt != applying.before;

/// 這一行寫什麼：這台按了換版本（[applying]）就一直寫「正在更新」，做完為止（後端重啟、讀不到、工作已經做完都一樣）；
/// 正在換版本（或回到上一版）時寫進度；上一次換版本沒成功時寫沒成功（一天內）；下載中寫百分比；下載好了寫可以重新啟動
/// （或只換前端）；這一版下載沒成功寫沒成功；頻道有比較新的版本時寫版本號與「下载」。不是部署腳本裝的、已經是最新時不寫。
NoticeState noticeOf(UpdateSummary? summary, int now, [Applying? applying]) {
  if (applying != null) return NoticeRunning(applying.at, applying.kind == 'rollback');
  if (summary == null || !summary.available) return const NoticeNone();
  final job = summary.job;
  if (job != null && job.running && job.kind != 'restart') return NoticeRunning(job.startedAt, job.kind == 'rollback');
  final download = summary.download;
  final exit = job?.exit;
  if (job?.kind == 'apply' &&
      exit != null &&
      exit != 0 &&
      _recent(job?.finishedAt, now) &&
      (download.state == 'ready' || (summary.latest?.hasDownloadableUpdate ?? false))) {
    return const NoticeFailed(false);
  }
  if (download.state == 'running') {
    return NoticeDownloading(download.version, percentOf(download.received, download.total));
  }
  if (download.state == 'ready') return NoticeReady(download.version, download.restart);
  final latest = summary.latest;
  if (latest == null) return const NoticeNone();
  if (latest.coreNewer) {
    if (download.state == 'failed' && download.version == latest.version && _recent(download.at, now)) {
      return const NoticeFailed(true);
    }
    return NoticeAvailable(latest.version, latest.size);
  }
  if (latest.webNewer) {
    final webVer = latest.webClient!.version;
    if (download.state == 'failed' && download.version == webVer && _recent(download.at, now)) {
      return const NoticeFailed(true);
    }
    return NoticeAvailable(webVer, 0, webOnly: true);
  }
  return const NoticeNone();
}

/// 下載了幾成（0–100）；不知道總共多大時是 null。
int? percentOf(int received, int total) {
  if (total <= 0) return null;
  return ((received / total) * 100).floor().clamp(0, 100);
}

/// 位元組寫成「9.0 MB」「820 KB」。
String formatSize(int bytes) {
  if (bytes >= 1024 * 1024) return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  if (bytes >= 1024) return '${(bytes / 1024).round()} KB';
  return '$bytes B';
}

/// 清單項目的縮排續行（scripts/release-notes.sh 把英文寫在中文下一行、縮排兩格）：原始行以空白開頭，
/// 去掉空白後既不是清單符號也不是標題。
bool _continuation(String raw, String line) =>
    RegExp(r'^[ \t]').hasMatch(raw) && !RegExp(r'^[-*+]\s+').hasMatch(line) && !line.startsWith('#');

/// 若說明前方帶有 GitHub Release 的「### 下载哪个」對照表，擷取對應語言的更新日誌段落：
/// - 新格式獨立包含 `### Changelog`（英文）與 `### 更新日志`（簡體中文）；
/// - 舊格式包含 `### 更新记录`（或 `### 更新记录 / Changelog`）。
String _changelogBody(String raw, {String? lang}) {
  final lines = raw.split(RegExp(r'\r?\n'));
  int? enIdx;
  int? zhIdx;
  int? legacyIdx;
  for (var i = 0; i < lines.length; i++) {
    final trimmed = lines[i].trim();
    if (enIdx == null && RegExp(r'^###\s+Changelog\s*$', caseSensitive: false).hasMatch(trimmed)) {
      enIdx = i;
    } else if (zhIdx == null && RegExp(r'^###\s+更新日志\s*$').hasMatch(trimmed)) {
      zhIdx = i;
    } else if (legacyIdx == null && RegExp(r'^###\s+更新记录(?:\s*/.*)?$').hasMatch(trimmed)) {
      legacyIdx = i;
    }
  }
  String sliceSection(int start) {
    final buf = <String>[];
    for (var j = start + 1; j < lines.length; j++) {
      if (lines[j].trim().startsWith('### ')) break;
      buf.add(lines[j]);
    }
    return buf.join('\n').trim();
  }

  if (enIdx != null || zhIdx != null) {
    final enPart = enIdx != null ? sliceSection(enIdx) : '';
    final zhPart = zhIdx != null ? sliceSection(zhIdx) : '';
    if (lang == 'en') return enPart.isNotEmpty ? enPart : zhPart;
    return zhPart.isNotEmpty ? zhPart : enPart;
  }
  if (legacyIdx != null) {
    return lines.sublist(legacyIdx + 1).join('\n').trim();
  }
  return raw;
}

/// 更新說明一行一項：清單的「- 」與標題的「#」去掉，空行不要；清單項目的縮排續行（英文）以換行接進前一項。
List<({bool item, String text})> noteLines(String? notes) {
  final list = <({bool item, String text})>[];
  for (final raw in _changelogBody(notes ?? '').split(RegExp(r'\r?\n'))) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    if (_continuation(raw, line) && list.isNotEmpty && list.last.item) {
      list.last = (item: true, text: '${list.last.text}\n$line');
      continue;
    }
    final item = RegExp(r'^[-*+]\s+').hasMatch(line);
    list.add((
      item: item,
      text: item ? line.replaceFirst(RegExp(r'^[-*+]\s+'), '') : line.replaceFirst(RegExp(r'^#+\s*'), ''),
    ));
  }
  return list;
}

/// 按版本分段後的更新日誌：[version] 為版本號（例如 `0.1.0-preview.467`），[date] 為發布日期（若有），[items] 為變更條目。
typedef ReleaseNoteSection = ({String version, String? date, String heading, List<String> items});

/// 判斷更新說明原文是否同時包含中英文內容（獨立的 `### Changelog` 與 `### 更新日志` 段落，或舊版中英縮排雙行格式），
/// 供介面決定是否顯示「中文／English」切換控制項；僅單一語言或空白時回傳 false。
bool hasBilingualReleaseNotes(String? raw) {
  final trimmed = (raw ?? '').trim();
  if (trimmed.isEmpty) return false;
  final lines = trimmed.split(RegExp(r'\r?\n'));
  int? enIdx;
  int? zhIdx;
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i].trim();
    if (enIdx == null && RegExp(r'^###\s+Changelog\s*$', caseSensitive: false).hasMatch(line)) {
      enIdx = i;
    } else if (zhIdx == null && RegExp(r'^###\s+更新日志\s*$').hasMatch(line)) {
      zhIdx = i;
    }
  }
  String sliceSection(int start) {
    final buf = <String>[];
    for (var j = start + 1; j < lines.length; j++) {
      if (lines[j].trim().startsWith('### ')) break;
      buf.add(lines[j]);
    }
    return buf.join('\n').trim();
  }

  if (enIdx != null && zhIdx != null) {
    return sliceSection(enIdx).isNotEmpty && sliceSection(zhIdx).isNotEmpty;
  }
  if (enIdx != null || zhIdx != null) {
    return false;
  }
  final zh = parseReleaseSections(trimmed, fallbackVersion: '_', lang: 'zh');
  final en = parseReleaseSections(trimmed, fallbackVersion: '_', lang: 'en');
  if (zh.isEmpty || en.isEmpty || zh.length != en.length) return false;
  for (var i = 0; i < zh.length; i++) {
    final a = zh[i].items;
    final b = en[i].items;
    if (a.length != b.length) return true;
    for (var j = 0; j < a.length; j++) {
      if (a[j] != b[j]) return true;
    }
  }
  return false;
}

/// 將後端回傳的 Markdown 更新說明解析成按版本分段的結構化清單。
/// 若沒有 `## ` 標頭（例如單版平鋪說明），以 [fallbackVersion] 歸納成單一段落。
/// 指定 [lang]（`'zh'` 或 `'en'`）時，自獨立段落或舊版中英雙行格式擷取純單語條目；未指定時保留雙行相容格式。
List<ReleaseNoteSection> parseReleaseSections(String? raw, {String? fallbackVersion, String? lang}) {
  final source = _changelogBody((raw ?? '').trim(), lang: lang);
  if (source.isEmpty) return const [];
  final result = <({String version, String? date, String heading, List<String> items})>[];
  String? currentVersion;
  String? currentDate;
  String? currentHeading;
  var currentItems = <String>[];

  void flush() {
    if (currentItems.isEmpty && currentHeading == null) return;
    result.add((
      version: currentVersion ?? fallbackVersion ?? '',
      date: currentDate,
      heading: currentHeading ?? fallbackVersion ?? '版本说明',
      items: List<String>.unmodifiable(currentItems),
    ));
    currentItems = <String>[];
  }

  for (final rawLine in source.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    if (_continuation(rawLine, line) && currentItems.isNotEmpty) {
      if (lang == 'zh') {
        continue;
      } else if (lang == 'en') {
        currentItems.last = line;
        continue;
      }
      currentItems.last = '${currentItems.last}\n$line';
      continue;
    }
    if (line.startsWith('#')) {
      flush();
      final heading = line.replaceFirst(RegExp(r'^#+\s*'), '').trim();
      final parts = heading.split('·').map((part) => part.trim()).where((part) => part.isNotEmpty).toList();
      currentHeading = heading;
      currentVersion = parts.isNotEmpty ? parts.first : heading;
      currentDate = parts.length > 1 ? parts.sublist(1).join(' · ') : null;
    } else if (RegExp(r'^[-*+]\s+').hasMatch(line)) {
      currentItems.add(line.replaceFirst(RegExp(r'^[-*+]\s+'), '').trim());
    } else {
      currentItems.add(line);
    }
  }
  flush();
  return [
    for (final section in result)
      if (section.items.isNotEmpty) section,
  ];
}

/// 版本的時間（發布、部署）：「11月7日 19:39」，不是今年的前面加年份；照這台裝置的時區。毫秒或 ISO 字串。
String versionTime(Object? at, int now) {
  DateTime? date;
  if (at is num) {
    date = DateTime.fromMillisecondsSinceEpoch(at.toInt());
  } else if (at is String && at.isNotEmpty) {
    date = DateTime.tryParse(at)?.toLocal();
  }
  if (date == null) return '';
  String pad(int value) => value.toString().padLeft(2, '0');
  final year = date.year == DateTime.fromMillisecondsSinceEpoch(now).year ? '' : '${date.year}年';
  return '$year${date.month}月${date.day}日 ${pad(date.hour)}:${pad(date.minute)}';
}

/// 頻道的名稱。
String channelName(String? channel) => switch (channel) {
  'preview' => '预览版',
  'dev' => '开发版',
  'local' => '本机构建',
  _ => '正式版',
};

/// 新版本卡片的對照表的一組與一列：當前版本與最新版本；內容跟正在用的一樣時最新版本是 null（寫「-」）。
typedef CompareRow = ({String key, String name, String current, String? latest});
typedef CompareGroup = ({String name, List<CompareRow> rows});

/// 前端、後端、Mac 应用自己的版本號寫成「v421」（改過那一部分的提交數）。更早的版本借用整份的版本號
/// （「0.1.0-preview.486」），看起來像整份的版本、會讓人誤會，不寫。
String? partVersion(String? value) => value != null && RegExp(r'^\d+$').hasMatch(value) ? 'v$value' : null;

/// 有新版本時的對照表：依執行核心、網頁客戶端與舊版託管程式分組；「Agent 对话解析」每個 CLI 一列，
/// 照正在用的順序，新版本新加的接在後面（規則見 web/src/updateNotice.ts 的 compareTable）。
/// [migrate]：更新前先遷移（後端的 migrate），旧版托管应用移至废纸篓，最新版本那一格寫「已移除」。
List<CompareGroup> compareTable(
  InstalledParts installed,
  UpdateLatest latest, [
  String Function(String)? nameOf,
  bool migrate = false,
]) {
  final name = nameOf ?? (String cli) => cli;
  String own(String? value) => partVersion(value) ?? '未标版本号';
  String? next(bool changed, String? value) => changed ? (partVersion(value) ?? '有改动') : null;
  final serverChanged = latest.serverChanged ?? latest.restart;
  final groups = <CompareGroup>[
    (
      name: '执行内核',
      rows: [(key: 'server', name: '', current: own(installed.server), latest: next(serverChanged, latest.server))],
    ),
    (
      name: '网页客户端',
      rows: [
        (
          key: 'web',
          name: '',
          current: own(installed.web),
          latest: next(latest.webChanged ?? installed.web != latest.web, latest.web),
        ),
      ],
    ),
    if (installed.app case final app?)
      (
        name: '旧版托管应用',
        rows: [
          (
            key: 'app',
            name: '',
            current: own(app.version),
            latest: migrate ? '已移除' : next(latest.appChanged ?? false, latest.app),
          ),
        ],
      ),
  ];
  final known = installed.parsers != null && installed.parsers!.isNotEmpty ? installed.parsers : null;
  final now = {for (final item in known ?? const <ParserVersion>[]) item.id: item.version};
  final offered = latest.parsers == null ? null : {for (final item in latest.parsers!) item.id: item.version};
  final ids = [
    ...now.keys,
    for (final id in offered?.keys ?? const <String>[])
      if (!now.containsKey(id)) id,
  ];
  final parsers = [
    for (final id in ids)
      (
        key: 'parser:$id',
        name: name(id),
        current: now[id] != null
            ? 'v${now[id]}'
            : known != null
            ? '无'
            : '未标版本号',
        latest: offered == null
            ? (serverChanged ? '未记录' : null)
            : offered[id] == null
            ? '已移除'
            : offered[id] == now[id]
            ? null
            : 'v${offered[id]}',
      ),
  ];
  if (parsers.isNotEmpty) groups.add((name: 'Agent 对话解析', rows: parsers));
  return groups;
}

/// 更新報告可能缺少變更明細，無法辨認時只寫執行核心。
String _restartParts(bool? server, bool? app) {
  if (app != true) return '执行内核';
  return server == false ? '旧版托管应用' : '执行内核与旧版托管应用';
}

/// 還由旧版托管应用代管的部署（後端的 migrate）：更新前部署腳本先遷移到系統服務，移除舊 App（結束它、移至废纸篓、撤銷它的
/// 訪問凭据、刪偏好設定與頁面資料），執行內核重啟一次（scripts/tap-code.sh 的 migrate_before_apply）。「关于与更新」的新版本
/// 卡片一直寫著這一段；「登录时打开」只有舊 App 自己能取消，請使用者到系統設定移除。跟網頁端 updateNotice.ts 的 MIGRATE_NOTE 一字不差。
const migrateNote =
    '此部署仍由旧版托管应用管理执行内核。更新前将先迁移到系统服务，旧版托管应用移至废纸篓，其访问凭据与应用数据一并清除；执行内核会重启一次，受保管程序托管的会话不会中断。如曾开启旧版托管应用的「登录时打开」，完成后请在「系统设置 → 通用 → 登录项与扩展」中移除 Tap-Code。';

/// 按「重新启动以应用」之後的確認（Impact）在重啟那一句前面加的：要先遷移時（網頁端的 MIGRATE_IMPACT）。
const migrateImpact = '将先迁移到系统服务，旧版托管应用移至废纸篓，其访问凭据与应用数据一并清除。';

/// 「下载更新」旁邊那一句：只換前端不重啟；後端或 Mac 应用有改要重啟；要先遷移時寫遷移（一定重啟）。
String applyText({required bool restart, bool? serverChanged, bool? appChanged, bool migrate = false}) => migrate
    ? '需先迁移到系统服务，应用时将重启内核'
    : restart
    ? '${_restartParts(serverChanged, appChanged)}有改动，应用时将重启内核'
    : '仅更新网页客户端，不重启执行内核';

/// 「回到上一版」的說明裡，換回去會怎樣。
String rollbackText({bool? restart, bool? serverChanged, bool? appChanged}) =>
    (restart ?? true) ? '${_restartParts(serverChanged, appChanged)}不同，执行内核将重启，正在执行的 CLI 照常运行' : '仅切换网页客户端版本，不重启执行内核';

/// 按「重新启动」前問的那一句（會話欄那麼窄，句子要短）：沒有保管程序拿著的會話會結束。要先遷移時寫遷移（遷移也重啟執行
/// 內核），細節在「关于与更新」（[migrateNote]）。
String confirmText(int ending, {bool migrate = false}) => migrate
    ? (ending > 0 ? '将先迁移到系统服务，$ending 个会话会结束' : '将先迁移到系统服务并移除旧版托管应用')
    : ending > 0
    ? '执行内核将重启，$ending 个会话会结束'
    : '执行内核将重启，CLI 照常运行';

/// 電腦上收起那一排的更新鍵叫什麼（網頁端 UpdateNotice.tsx 的 noticeLabel）。下載好了只換前端時，網頁端寫「刷新页面以应用」；
/// App 不是那台給的頁面，沒有頁面可以刷新，按的是「应用」（跟會話欄底部那一行、設定的「关于与更新」一樣），寫「可以应用」。
String noticeLabel(NoticeState state, {String? channel}) => switch (state) {
  NoticeAvailable(:final version, :final webOnly) =>
    webOnly
        ? '网页客户端有新版本 ${versionWithKind(version, channel: channel)}'
        : '内核部署包有新版本 ${versionWithKind(version, channel: channel)}',
  NoticeDownloading(:final version, :final percent) =>
    '正在下载内核部署包 ${versionWithKind(version, channel: channel)}${percent == null ? '' : ' · $percent%'}',
  NoticeReady(:final version, :final restart) =>
    '内核部署包 ${versionWithKind(version, channel: channel)} 已下载，${restart ? '重新启动以应用' : '可以应用'}',
  NoticeRunning(:final rollback) => rollback ? '正在回到上一版' : '正在更新内核部署包',
  NoticeFailed(:final download) => download ? '新版本没有下载完成' : '上一次更新没有成功',
  NoticeNone() => '',
};

/// 上次檢查更新是什麼時候：「刚刚检查」「5分钟前检查」「3小时前检查」，一週以上寫日期（「11月2日检查」）。
String checkedText(int at, int now) {
  final seconds = ((now - at) / 1000).round();
  if (seconds < 60) return '刚刚检查';
  final minutes = seconds ~/ 60;
  if (minutes < 60) return '$minutes分钟前检查';
  final hours = minutes ~/ 60;
  if (hours < 24) return '$hours小时前检查';
  final days = hours ~/ 24;
  if (days < 7) return '$days天前检查';
  return '${versionTime(at, now).split(' ').first}检查';
}
