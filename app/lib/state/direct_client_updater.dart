// 原生用戶端（Windows、macOS、Android、iOS）直連 GitHub Releases 獨立更新狀態管理：
// - 完全不依賴執行內核連線；未登入（LoginPage）、伺服器離線、經中轉查看或版本不相容時皆可檢查、切換頻道與更新。
// - `stable` 與 `preview` 固定匿名查詢公開倉 `tapaixx/Tap-Code`；
//   `dev` 使用本機 `Prefs` 的私有倉 `owner/repo`（沒有設定時用開發版建置內建的倉庫）與 `ServerStore` 中的 GitHub 訪問權杖；
//   缺倉庫或缺權杖時記成缺設定並提示，不靜默略過。
// - 背景自動檢查按頻道快取 30 分鐘（避免觸發 GitHub 匿名 60 次／小時限額），失敗後照限流標頭或固定時間退避；
//   手動點擊「检查客户端更新」或切換頻道立即查詢。
// - 私有倉下載前直接向 `https://api.github.com/repos/.../releases/assets/<id>` 發起 `followRedirects = false` 請求，
//   換取 302 短效免驗證 HTTPS 預簽名網址，絕不將 `Authorization` 轉發至儲存主機。
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../api/api.dart' show ApiError;
import '../logic/compat.dart';
import '../logic/github_client_releases.dart';
import '../logic/update.dart';
import '../platform/platform.dart' show clientUserAgent, createHttpClient, isWebApp;
import 'notice_feeds.dart' show nativeClientPlatform, ownClientBuild, ownClientVersion;
import 'prefs.dart';
import 'servers.dart';
import 'workspace.dart' show Workspace;

/// 測試替換用的頻道發佈資料擷取函式：回傳 GitHub `/releases` JSON 陣列與可選的 `Tap-Code-<ver>-release.json` 對照表。
typedef ClientReleasesFetcher =
    Future<({List<dynamic> releases, Map<String, Map<String, dynamic>> metaByVersion})> Function({
      required String channel,
      required String repo,
      String? token,
    });

/// 工作區裡讀到 /info 的各台（目前的根伺服器與它的中轉連線）的相容摘要：設定頁、側欄與頂欄判定用戶端新版本的相容性
/// 都用這一份。
List<ServerCompatSummary> knownCompatServersOf(Workspace workspace) {
  final spaces = workspace.spaces;
  if (spaces.isEmpty) return const [];
  final rootId = spaces.first.server.id;
  return [
    for (final space in spaces)
      if (space.info case final info?)
        ServerCompatSummary(
          id: space.server.id,
          name: space.server.name.isNotEmpty
              ? space.server.name
              : (info.name?.trim().isNotEmpty == true ? info.name!.trim() : (info.host ?? space.server.id)),
          compat: info.compat,
          version: info.version,
          isCurrent: space.server.id == rootId,
        ),
  ];
}

/// 開發版頻道還缺的設定：沒有倉庫，或倉庫要訪問權杖才讀得到。
enum DevSetupNeed { repo, token }

/// 單一頻道的本機直連檢查快照。
@immutable
class DirectClientChannelSnapshot {
  const DirectClientChannelSnapshot({
    required this.channel,
    String repo = publicReleaseRepo,
    this.checkedAt,
    this.checking = false,
    this.error,
    this.retryAt,
    this.devSetup,
    this.clients = const {},
    this.olderClients = const {},
    this.topVersion,
    this.publishedAt,
    this.pageUrl,
    this.notes = '',
    this.notesZh = '',
    this.notesEn = '',
    this.releaseNotes = '',
    this.releaseNotesZh = '',
    this.releaseNotesEn = '',
    // ignore: prefer_initializing_formals
  }) : _repo = repo;

  final String channel;
  final String _repo;

  /// 快照所屬倉庫（讀入時將舊公開倉名稱或不同大小寫正規化為 [publicReleaseRepo]，私有倉原樣保留）。
  String get repo => canonicalPublicReleaseRepo(_repo);
  final int? checkedAt;
  final bool checking;
  final String? error;

  /// 檢查失敗後，背景自動檢查最早何時再查（毫秒；照 GitHub 的限流標頭或固定的退避時間）；手動檢查不受限。
  final int? retryAt;

  /// 開發版頻道查不了的原因是缺設定（[DevSetupNeed]）：設定頁照它提示，不當成一般的錯誤。
  final DevSetupNeed? devSetup;
  final Map<String, ClientRelease> clients;
  final Map<String, List<ClientRelease>> olderClients;
  final String? topVersion;
  final String? publishedAt;
  final String? pageUrl;
  final String notes;
  final String notesZh;
  final String notesEn;
  final String releaseNotes;
  final String releaseNotesZh;
  final String releaseNotesEn;

  String? releaseNotesForLang(String lang) {
    if (lang == 'en') {
      if (releaseNotesEn.trim().isNotEmpty) return releaseNotesEn;
      if (notesEn.trim().isNotEmpty) return notesEn;
    } else {
      if (releaseNotesZh.trim().isNotEmpty) return releaseNotesZh;
      if (notesZh.trim().isNotEmpty) return notesZh;
    }
    return releaseNotes.trim().isNotEmpty ? releaseNotes : (notes.trim().isNotEmpty ? notes : null);
  }

  /// 轉為相容的 [UpdateLatest] 檢視物件，便於共用雙語更新日誌與版本比對輔助函式。
  UpdateLatest? toUpdateLatest() {
    final version = topVersion ?? clients.values.firstOrNull?.version ?? '';
    if (version.isEmpty && clients.isEmpty && releaseNotesZh.isEmpty && releaseNotesEn.isEmpty) {
      return null;
    }
    return UpdateLatest(
      version: version,
      channel: channel,
      sourceChannel: channel,
      publishedAt: publishedAt,
      notes: notes.isEmpty ? null : notes,
      notesZh: notesZh.isEmpty ? null : notesZh,
      notesEn: notesEn.isEmpty ? null : notesEn,
      releaseNotes: releaseNotes.isEmpty ? null : releaseNotes,
      releaseNotesZh: releaseNotesZh.isEmpty ? null : releaseNotesZh,
      releaseNotesEn: releaseNotesEn.isEmpty ? null : releaseNotesEn,
      clients: clients,
    );
  }

  DirectClientChannelSnapshot copyWith({
    String? repo,
    int? checkedAt,
    bool? checking,
    String? error,
    bool clearError = false,
    int? retryAt,
    bool clearRetryAt = false,
    DevSetupNeed? devSetup,
    bool clearDevSetup = false,
    Map<String, ClientRelease>? clients,
    Map<String, List<ClientRelease>>? olderClients,
    String? topVersion,
    String? publishedAt,
    String? pageUrl,
    String? notes,
    String? notesZh,
    String? notesEn,
    String? releaseNotes,
    String? releaseNotesZh,
    String? releaseNotesEn,
  }) => DirectClientChannelSnapshot(
    channel: channel,
    repo: repo ?? this.repo,
    checkedAt: checkedAt ?? this.checkedAt,
    checking: checking ?? this.checking,
    error: clearError ? null : (error ?? this.error),
    retryAt: clearRetryAt ? null : (retryAt ?? this.retryAt),
    devSetup: clearDevSetup ? null : (devSetup ?? this.devSetup),
    clients: clients ?? this.clients,
    olderClients: olderClients ?? this.olderClients,
    topVersion: topVersion ?? this.topVersion,
    publishedAt: publishedAt ?? this.publishedAt,
    pageUrl: pageUrl ?? this.pageUrl,
    notes: notes ?? this.notes,
    notesZh: notesZh ?? this.notesZh,
    notesEn: notesEn ?? this.notesEn,
    releaseNotes: releaseNotes ?? this.releaseNotes,
    releaseNotesZh: releaseNotesZh ?? this.releaseNotesZh,
    releaseNotesEn: releaseNotesEn ?? this.releaseNotesEn,
  );
}

class DirectClientUpdater extends ChangeNotifier {
  DirectClientUpdater._();

  static final DirectClientUpdater instance = DirectClientUpdater._();

  /// 自動背景檢查的快取有效期（30 分鐘）。
  static const Duration autoCheckTtl = Duration(minutes: 30);

  /// 檢查失敗（連不上、逾時、GitHub 暫時出錯或次級限流）後，背景自動檢查至少等這麼久才再查；手動檢查不受限。
  /// 回到前景就會檢查一次，不等的話每次切回視窗都打一次 GitHub API。
  static const Duration failureBackoff = Duration(minutes: 5);

  /// GitHub 說請求次數已用完、卻沒給恢復時間時等多久。
  static const Duration rateLimitBackoff = Duration(minutes: 15);

  /// 限流標頭給的恢復時間最多採信多久：GitHub 的重置週期是一小時，超過多半是裝置時鐘不準。
  static const Duration maxBackoff = Duration(hours: 1);

  static const Duration _requestTimeout = Duration(seconds: 30);

  /// Release 清單一頁讀幾筆、最多讀幾頁（與後端 `server/src/update/releases.rs` 的 `PER_PAGE`、`MAX_PAGES` 一致）：
  /// GitHub 照建立時間由新到舊排，`core-*`、`app-*` 與各條線的預覽版混在一起，只讀一頁時正式版可能被擠到後面。
  static const int releasesPerPage = 100;
  static const int maxReleasePages = 3;

  static ClientReleasesFetcher? _debugFetcher;
  static http.Client Function()? _debugHttpClientFactory;
  static var _debugAllowLiveHttpInTests = false;

  /// 測試用：注入模擬的 GitHub Releases 擷取器（不會發起真實網路請求）。
  @visibleForTesting
  static void debugSetFetcher(ClientReleasesFetcher? fetcher) {
    _debugFetcher = fetcher;
  }

  /// 測試用：注入自訂 `http.Client` 工廠（測試真實 HTTP 解析與 302 預簽名換址）。
  @visibleForTesting
  static void debugSetHttpClientFactory(http.Client Function()? factory) {
    _debugHttpClientFactory = factory;
  }

  /// 測試用：灌入指定頻道的檢查快照，便於在 Widget 測試中驗證徽章與更新卡片。
  @visibleForTesting
  static void debugSeedChannel(String channel, DirectClientChannelSnapshot snapshot) {
    final ch = normalizeChannel(channel) ?? 'stable';
    instance._snapshots[ch] = snapshot;
    instance.notifyListeners();
  }

  /// 測試用：清空快取、解綁偏好與替身，確保測試之間零狀態殘留。
  @visibleForTesting
  static void debugReset() {
    _debugFetcher = null;
    _debugHttpClientFactory = null;
    _debugAllowLiveHttpInTests = false;
    instance._detachPrefs();
    instance._unwatchWorkspace();
    instance._store = null;
    instance._servers = null;
    instance._hasDevToken = false;
    instance._tokenLoaded = false;
    instance._snapshots.clear();
    instance._inFlight.clear();
    instance._metaCache.clear();
    instance.notifyListeners();
  }

  Prefs? _prefs;
  Servers? _servers;
  ServerStore? _store;
  var _hasDevToken = false;
  var _tokenLoaded = false;

  final Map<String, DirectClientChannelSnapshot> _snapshots = {};
  final Map<String, Future<DirectClientChannelSnapshot>> _inFlight = {};
  final Map<String, ClientReleaseMeta> _metaCache = {};

  Prefs? get prefs => _prefs;

  /// 本機鑰匙圈是否已保存用戶端開發環境的 GitHub 訪問權杖。
  bool get hasDevToken => _hasDevToken;

  /// 本機開發環境是否已啟用且填妥私有倉庫。
  bool get isDevConfigUnlocked => _prefs?.isClientDevUnlocked ?? false;

  /// 開發版頻道查詢的倉庫：已啟用開發環境並填了倉庫時用它；沒有時是本建置內建的開發版倉庫（開發版建置，見
  /// [ownClientDevRepo]），原本經執行內核收開發版更新的用戶端升級後不必重新設定。都沒有時是空字串。
  String get devRepo {
    final p = _prefs;
    final raw = p != null && p.isClientDevUnlocked ? p.clientDevRepo : ownClientDevRepo;
    if (raw.isEmpty) return '';
    try {
      return normalizeGitHubRepo(raw);
    } on FormatException {
      return raw;
    }
  }

  /// 開發版頻道用的是本建置內建的倉庫（尚未另外設定開發環境）。
  bool get usesBuiltInDevRepo => !isDevConfigUnlocked && ownClientDevRepo.isNotEmpty;

  /// 開發版頻道目前缺的設定：沒有倉庫可查，或上次查詢發現倉庫要訪問權杖；不缺時是 null。
  DevSetupNeed? get devSetupNeed {
    final repo = devRepo;
    if (repo.isEmpty) return DevSetupNeed.repo;
    final snap = _snapshots['dev'];
    if (snap != null && snap.repo == repo && snap.devSetup == DevSetupNeed.token) return DevSetupNeed.token;
    return null;
  }

  /// 目前頻道是開發版、卻因缺設定而查不了更新時的說明（設定「版本与更新」那一列的摘要）；不需要時是 null。
  /// 設定鍵的小點只表示有新版本，不照它點亮：已經是最新版時一直亮著，看起來像還有更新。
  String? get setupNotice {
    if (!isNativeSupported || effectiveChannel != 'dev') return null;
    return switch (devSetupNeed) {
      DevSetupNeed.repo => '开发版更新需要指定仓库',
      DevSetupNeed.token => '开发版更新需要访问令牌',
      null => null,
    };
  }

  /// 是否在頻道選擇器中顯示「开发版」選項。
  bool get showDevChannelOption =>
      isDevConfigUnlocked ||
      ownClientChannel(version: ownClientVersion) == 'dev' ||
      normalizeChannel(_prefs?.clientUpdateChannel) == 'dev';

  /// 目前作用中的原生用戶端更新頻道（`stable`、`preview` 或 `dev`）。
  String get effectiveChannel {
    final saved = normalizeChannel(_prefs?.clientUpdateChannel);
    final own = ownClientChannel(version: ownClientVersion);
    return saved ?? own ?? 'stable';
  }

  /// 目前執行環境是否為支援直連 GitHub 更新的四大原生用戶端平台（Windows、macOS、Android、iOS）。
  bool get isNativeSupported => !isWebApp && nativeClientPlatform() != null;

  /// 在 `flutter test` 環境中，若未明確注入測試替身，自動略過真實外網請求，避免污染其他元件測試。
  bool get _isUnmockedTestZone =>
      Zone.current[#test.invoker] != null &&
      _debugFetcher == null &&
      _debugHttpClientFactory == null &&
      !_debugAllowLiveHttpInTests;

  /// 綁定本機 `Prefs` 與 `Servers`（或 `ServerStore`）；當測試換上新的 `Prefs` 實例時自動重置過期頻道狀態。
  void attach({Prefs? prefs, Servers? servers, ServerStore? store, bool autoCheck = false}) {
    final prefsChanged = prefs != null && !identical(_prefs, prefs);
    if (prefsChanged) {
      _detachPrefs();
      _prefs = prefs;
      _prefs!.addListener(_onPrefsChanged);
      _prefs!.addDisposeCallback(_detachPrefs);
    }
    final nextStore = store;
    final storeChanged =
        (servers != null && !identical(_servers, servers)) || (nextStore != null && !identical(_store, nextStore));
    if (servers != null) _servers = servers;
    if (nextStore != null) _store = nextStore;
    if (prefsChanged || storeChanged) {
      _tokenLoaded = false;
      unawaited(reloadDevTokenState());
    }
    if (autoCheck) {
      unawaited(checkIfStale());
    }
  }

  Workspace? _workspace;
  String _compatKey = '';

  /// 綁定工作區：側欄與頂欄不帶伺服器清單呼叫 [noticeRelease] 時照它判定相容（與設定頁同一套）；各台的相容等級變了
  /// 才通知重畫，工作區其他的變動不吵。
  void watchWorkspace(Workspace workspace) {
    if (identical(_workspace, workspace)) return;
    _unwatchWorkspace();
    _workspace = workspace;
    _compatKey = _compatKeyOf(workspace);
    workspace.addListener(_onWorkspaceChanged);
    notifyListeners();
  }

  void _unwatchWorkspace() {
    _workspace?.removeListener(_onWorkspaceChanged);
    _workspace = null;
    _compatKey = '';
  }

  void _onWorkspaceChanged() {
    final workspace = _workspace;
    if (workspace == null) return;
    final key = _compatKeyOf(workspace);
    if (key == _compatKey) return;
    _compatKey = key;
    notifyListeners();
  }

  static String _compatKeyOf(Workspace workspace) => [
    for (final server in knownCompatServersOf(workspace))
      '${server.id}:${server.compat.coreApiLevel}:${server.compat.minClientLevel}:${server.isCurrent}',
    '${_rootBlocked(workspace)}',
  ].join('|');

  /// 根伺服器與本用戶端互不相容（被擋在版本不相容頁）。
  static bool _rootBlocked(Workspace workspace) {
    final info = workspace.spaces.firstOrNull?.info;
    return info != null &&
        assessServerCompat(
          compat: info.compat,
          protocolVersion: info.protocolVersion,
          coreVersion: info.version,
          isWeb: false,
        ).isBlocked;
  }

  void _detachPrefs() {
    final old = _prefs;
    _prefs = null;
    if (old != null) {
      old.removeDisposeCallback(_detachPrefs);
      old.removeListener(_onPrefsChanged);
    }
  }

  void _onPrefsChanged() {
    notifyListeners();
  }

  /// 訪問權杖存在 App 資料夾裡的檔案（鑰匙圈用不了），不是系統鑰匙圈或系統的安全存儲：設定頁照它說明存在哪裡。
  bool get devTokenInFile => _store?.inFile ?? _servers?.storedInFile ?? false;

  Future<String?> _loadDevToken() async {
    if (_store != null) return _store!.loadClientDevToken();
    if (_servers != null) return _servers!.loadClientDevToken();
    return null;
  }

  Future<void> _saveDevToken(String? token) async {
    if (_store != null) {
      await _store!.saveClientDevToken(token);
    } else if (_servers != null) {
      await _servers!.saveClientDevToken(token);
    }
    _hasDevToken = token != null && token.trim().isNotEmpty;
    _tokenLoaded = true;
  }

  /// 從系統鑰匙圈重新同步「是否已保存訪問權杖」狀態（不暴露明文）。
  Future<bool> reloadDevTokenState() async {
    try {
      final token = await _loadDevToken();
      final next = token != null && token.trim().isNotEmpty;
      if (_hasDevToken != next || !_tokenLoaded) {
        _hasDevToken = next;
        _tokenLoaded = true;
        notifyListeners();
      }
      return _hasDevToken;
    } catch (_) {
      _hasDevToken = false;
      _tokenLoaded = true;
      notifyListeners();
      return false;
    }
  }

  /// 儲存本機用戶端「開發環境」設定（倉庫寫入 `Prefs`，權杖加密寫入 `ServerStore` 鑰匙圈，绝不寫入 `Prefs`）。
  Future<void> saveDevConfig({
    required bool enabled,
    required String repo,
    String? newToken,
    bool clearToken = false,
    bool switchToDevOnSave = true,
  }) async {
    final p = _prefs;
    if (p == null) return;
    final trimmedRepo = repo.trim();
    final normalizedRepo = trimmedRepo.isNotEmpty ? normalizeGitHubRepo(trimmedRepo) : '';
    if (enabled && normalizedRepo.isEmpty) {
      throw const FormatException('请填写开发版私有仓库（格式：owner/repo）');
    }
    String? validatedToken;
    if (newToken != null && newToken.trim().isNotEmpty) {
      validatedToken = validateGitHubToken(newToken);
    }

    final prevRepo = p.clientDevRepo;
    if (clearToken) {
      await _saveDevToken(null);
    } else if (validatedToken != null) {
      await _saveDevToken(validatedToken);
    } else if (!_tokenLoaded) {
      await reloadDevTokenState();
    }

    p.clientDevRepo = normalizedRepo;
    p.clientDevEnabled = enabled;

    if (prevRepo != normalizedRepo || clearToken || validatedToken != null) {
      _snapshots.remove('dev');
    }

    if (enabled && normalizedRepo.isNotEmpty && switchToDevOnSave) {
      p.clientUpdateChannel = 'dev';
      notifyListeners();
      await checkChannel('dev', force: true);
      return;
    }
    if (!enabled && normalizeChannel(p.clientUpdateChannel) == 'dev') {
      final own = ownClientChannel(version: ownClientVersion);
      final next = own == 'stable' ? 'stable' : 'preview';
      p.clientUpdateChannel = next;
      notifyListeners();
      // 換了頻道就立刻查新頻道，跟手動切換頻道一樣；不然畫面停在舊的結果或「尚未检查」。
      await checkChannel(next, force: true);
      return;
    }
    notifyListeners();
  }

  /// 切換本機用戶端更新頻道並立即查詢該頻道最新發佈。
  Future<DirectClientChannelSnapshot?> selectChannel(String channel) async {
    final normalized = normalizeChannel(channel);
    if (normalized == null) return null;
    _prefs?.clientUpdateChannel = normalized;
    notifyListeners();
    return checkChannel(normalized, force: true);
  }

  /// 取得指定頻道目前的快取快照。
  DirectClientChannelSnapshot? snapshotFor(String? channel) {
    final ch = normalizeChannel(channel) ?? effectiveChannel;
    return _snapshots[ch];
  }

  /// 背景檢查可以沿用 [existing]、不打 GitHub：成功的在 30 分鐘內沿用，失敗的在退避時間（[DirectClientChannelSnapshot.retryAt]）
  /// 內沿用。
  bool _isUsable(DirectClientChannelSnapshot? existing, {required String expectedRepo, required int now}) {
    if (existing == null || existing.checkedAt == null || existing.repo != expectedRepo) return false;
    if (existing.error == null) return now - existing.checkedAt! < autoCheckTtl.inMilliseconds;
    return now < (existing.retryAt ?? existing.checkedAt! + failureBackoff.inMilliseconds);
  }

  /// 背景自動檢查：僅在支援的原生平台、距上次成功檢查超過 30 分鐘且不在失敗後的退避時間內時查詢 GitHub。
  Future<DirectClientChannelSnapshot?> checkIfStale({String? channel}) async {
    if (!isNativeSupported || _isUnmockedTestZone) return null;
    final ch = normalizeChannel(channel) ?? effectiveChannel;
    if (ch == 'dev' && devRepo.isEmpty) return _devRepoMissing();
    final expectedRepo = ch == 'dev' ? devRepo : publicReleaseRepo;
    final existing = _snapshots[ch];
    if (_isUsable(existing, expectedRepo: expectedRepo, now: clock.now().millisecondsSinceEpoch)) return existing;
    return checkChannel(ch, force: false);
  }

  /// 查詢指定頻道的 GitHub Releases（`force: true` 時略過 30 分鐘快取與失敗後的退避立即查詢）。
  Future<DirectClientChannelSnapshot> checkChannel(String channel, {bool force = true}) {
    final ch = normalizeChannel(channel) ?? 'stable';
    if (!force) {
      final expectedRepo = ch == 'dev' ? devRepo : publicReleaseRepo;
      final existing = _snapshots[ch];
      if (_isUsable(existing, expectedRepo: expectedRepo, now: clock.now().millisecondsSinceEpoch)) {
        return Future.value(existing);
      }
    }
    if (_inFlight[ch] case final running?) return running;
    final future = _performCheck(ch).whenComplete(() {
      _inFlight.remove(ch);
    });
    _inFlight[ch] = future;
    return future;
  }

  http.Client _newHttpClient() => (_debugHttpClientFactory ?? createHttpClient)();

  /// 開發版頻道沒有倉庫可查：不打 GitHub，記成缺設定（設定頁照它提示），不再靜默略過。
  DirectClientChannelSnapshot _devRepoMissing() {
    final existing = _snapshots['dev'];
    if (existing != null && existing.devSetup == DevSetupNeed.repo && existing.repo.isEmpty) return existing;
    final missing = DirectClientChannelSnapshot(
      channel: 'dev',
      repo: '',
      checkedAt: clock.now().millisecondsSinceEpoch,
      error: '尚未配置客户端开发版的私有仓库，请启用开发环境并填写仓库地址，或切换至正式版、预览版',
      devSetup: DevSetupNeed.repo,
    );
    _snapshots['dev'] = missing;
    notifyListeners();
    return missing;
  }

  Future<DirectClientChannelSnapshot> _performCheck(String channel) async {
    String repo = publicReleaseRepo;
    String? token;

    if (channel == 'dev') {
      final rawRepo = devRepo;
      if (rawRepo.isEmpty) return _devRepoMissing();
      try {
        repo = normalizeGitHubRepo(rawRepo);
      } on FormatException catch (e) {
        final failed = DirectClientChannelSnapshot(
          channel: channel,
          repo: rawRepo,
          checkedAt: clock.now().millisecondsSinceEpoch,
          checking: false,
          error: e.message,
        );
        _snapshots[channel] = failed;
        notifyListeners();
        return failed;
      }
      token = await _loadDevToken();
      _hasDevToken = token != null && token.trim().isNotEmpty;
      _tokenLoaded = true;
    }

    if (!isNativeSupported || _isUnmockedTestZone) {
      return _snapshots[channel] ?? DirectClientChannelSnapshot(channel: channel, repo: repo);
    }

    final previous = _snapshots[channel];
    _snapshots[channel] = (previous ?? DirectClientChannelSnapshot(channel: channel, repo: repo)).copyWith(
      repo: repo,
      checking: true,
      clearError: true,
      clearRetryAt: true,
    );
    notifyListeners();

    try {
      List<dynamic> rawReleases;
      Map<String, Map<String, dynamic>> injectedMeta = const {};

      if (_debugFetcher != null) {
        final fetched = await _debugFetcher!(channel: channel, repo: repo, token: channel == 'dev' ? token : null);
        rawReleases = fetched.releases;
        injectedMeta = fetched.metaByVersion;
      } else {
        rawReleases = await _fetchGitHubReleases(channel: channel, repo: repo, token: channel == 'dev' ? token : null);
      }

      final parsed = parseGitHubClientReleases(
        rawReleases,
        channel: channel,
        repo: repo,
        installedVersion: ownClientVersion,
      );

      for (final MapEntry(:key, :value) in injectedMeta.entries) {
        if (ClientReleaseMeta.fromJson(value) case final meta?) {
          _metaCache['$repo|$key'] = meta;
        }
      }

      final hydratedClients = <String, ClientRelease>{};
      final hydratedOlder = <String, List<ClientRelease>>{};
      final myPlatform = nativeClientPlatform();

      for (final MapEntry(key: platform, value: candidate) in parsed.latestByPlatform.entries) {
        final isMyPlatform =
            myPlatform != null &&
            (platform == myPlatform ||
                (myPlatform == 'windows' && (platform == 'windowsSetup' || platform == 'windows')));
        final hydrated = isMyPlatform
            ? await _hydrateCandidate(candidate, repo: repo, token: channel == 'dev' ? token : null)
            : _applyCachedMeta(candidate, repo: repo);
        hydratedClients[platform] = hydrated;
      }

      for (final MapEntry(key: platform, value: olderList) in parsed.olderByPlatform.entries) {
        final isMyPlatform =
            myPlatform != null &&
            (platform == myPlatform ||
                (myPlatform == 'windows' && (platform == 'windowsSetup' || platform == 'windows')));
        final topForPlatform = hydratedClients[platform];
        // 當最新候選要求較高執行內核等級（`minCoreLevel > 1`）時，一併補齊較舊候選的相容等級供回退評估；
        // 用戶端太舊的方向不找回退版（見 [candidateFor]），不必補齊。
        final shouldHydrateOlder = isMyPlatform && (topForPlatform?.minCoreLevel ?? 1) > 1;
        final list = <ClientRelease>[];
        for (final older in olderList) {
          list.add(
            shouldHydrateOlder
                ? await _hydrateCandidate(older, repo: repo, token: channel == 'dev' ? token : null)
                : _applyCachedMeta(older, repo: repo),
          );
        }
        hydratedOlder[platform] = List.unmodifiable(list);
      }

      final next = DirectClientChannelSnapshot(
        channel: channel,
        repo: repo,
        checkedAt: clock.now().millisecondsSinceEpoch,
        checking: false,
        clients: Map.unmodifiable(hydratedClients),
        olderClients: Map.unmodifiable(hydratedOlder),
        topVersion: parsed.topVersion,
        publishedAt: parsed.topPublishedAt,
        pageUrl: parsed.topPageUrl,
        notes: parsed.notes,
        notesZh: parsed.notesZh,
        notesEn: parsed.notesEn,
        releaseNotes: parsed.releaseNotes,
        releaseNotesZh: parsed.releaseNotesZh,
        releaseNotesEn: parsed.releaseNotesEn,
      );
      _snapshots[channel] = next;
      notifyListeners();
      return next;
    } catch (error) {
      final now = clock.now().millisecondsSinceEpoch;
      final message = switch (error) {
        ApiError(:final message) => message,
        FormatException(:final message) => message,
        _ => '检查客户端更新失败：无法连接 GitHub，请检查网络连接后重试',
      };
      final failed = (_snapshots[channel] ?? DirectClientChannelSnapshot(channel: channel, repo: repo)).copyWith(
        repo: repo,
        checkedAt: now,
        checking: false,
        error: message,
        retryAt: error is _GitHubError && error.retryAt != null ? error.retryAt : now + failureBackoff.inMilliseconds,
        devSetup: error is _GitHubError && error.needsToken ? DevSetupNeed.token : null,
        clearDevSetup: !(error is _GitHubError && error.needsToken),
      );
      _snapshots[channel] = failed;
      notifyListeners();
      return failed;
    }
  }

  /// 限流時下次可以再查的時間：不早於現在之後的 [failureBackoff]（恢復時間已過、多半是時鐘偏差），不晚於 [maxBackoff]。
  static int _clampRetryAt(int at, int now) {
    if (at <= now) return now + failureBackoff.inMilliseconds;
    return math.min(at, now + maxBackoff.inMilliseconds);
  }

  static String _clockText(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }

  /// GitHub 的限流回應（主要限流：剩餘次數為 0；次級限流：帶 `retry-after` 或回 429）：給使用者看的說明與下次可查的時間。
  /// 不是限流時是 null。
  static _GitHubError? _rateLimitError(Map<String, String> headers, int status, int now) {
    final retryAfter = int.tryParse(headers['retry-after']?.trim() ?? '');
    if (headers['x-ratelimit-remaining']?.trim() == '0') {
      final reset = int.tryParse(headers['x-ratelimit-reset']?.trim() ?? '');
      final at = _clampRetryAt(reset != null ? reset * 1000 : now + rateLimitBackoff.inMilliseconds, now);
      return _GitHubError('GitHub 接口请求次数已达上限，请在 ${_clockText(at)} 后重新检查', 429, retryAt: at);
    }
    if (retryAfter != null || status == 429) {
      final at = _clampRetryAt(retryAfter != null ? now + retryAfter * 1000 : now + failureBackoff.inMilliseconds, now);
      return _GitHubError('GitHub 暂时限制了访问频率，请在 ${_clockText(at)} 后重新检查', 429, retryAt: at);
    }
    return null;
  }

  /// 一頁一頁讀 Release 清單，最多 [maxReleasePages] 頁：上一頁沒滿（後面沒有了）或本平台要找的都找到了就不再讀，
  /// 未登入時每小時只有 60 次，通常一頁就夠。
  Future<List<dynamic>> _fetchGitHubReleases({required String channel, required String repo, String? token}) async {
    final all = <dynamic>[];
    final seen = <Object>{};
    for (var page = 1; page <= maxReleasePages; page++) {
      final batch = await _fetchGitHubReleasesPage(repo: repo, token: token, page: page);
      for (final item in batch) {
        // 讀到一半有新的 Release 建立時，後一頁會重複上一頁最後幾筆。
        final key = item is Map ? (item['id'] ?? item['tag_name']) : null;
        if (key != null && !seen.add(key)) continue;
        all.add(item);
      }
      if (batch.length < releasesPerPage || _releasesComplete(all, channel: channel, repo: repo)) break;
    }
    return all;
  }

  /// 本平台在這個頻道的最新安裝包與較舊的回退候選都已找齊（後面的頁只會更舊）。
  bool _releasesComplete(List<dynamic> releases, {required String channel, required String repo}) {
    final platform = nativeClientPlatform();
    if (platform == null) return true;
    final parsed = parseGitHubClientReleases(releases, channel: channel, repo: repo);
    final key = platform == 'windows'
        ? (parsed.latestByPlatform.containsKey('windowsSetup') ? 'windowsSetup' : 'windows')
        : platform;
    if (!parsed.latestByPlatform.containsKey(key)) return false;
    return (parsed.olderByPlatform[key]?.length ?? 0) >= maxOlderClientCandidates;
  }

  Future<List<dynamic>> _fetchGitHubReleasesPage({required String repo, String? token, required int page}) async {
    final uri = Uri.parse('https://api.github.com/repos/$repo/releases?per_page=$releasesPerPage&page=$page');
    final client = _newHttpClient();
    try {
      final req = http.Request('GET', uri)
        ..headers['Accept'] = 'application/vnd.github+json'
        ..headers['X-GitHub-Api-Version'] = '2022-11-28';
      if (clientUserAgent != null) {
        req.headers['User-Agent'] = clientUserAgent!;
      }
      if (token != null && token.isNotEmpty && uri.scheme == 'https' && uri.host == 'api.github.com') {
        req.headers['Authorization'] = 'Bearer $token';
      }
      final response = await http.Response.fromStream(await client.send(req).timeout(_requestTimeout))
          .timeout(_requestTimeout);

      final status = response.statusCode;
      final now = clock.now().millisecondsSinceEpoch;
      final hasToken = token != null && token.isNotEmpty;
      // 設定有誤（倉庫不對、權杖無效）時再查也一樣：照一般的檢查間隔再試，不每次回到前景都查。
      final configRetryAt = now + autoCheckTtl.inMilliseconds;
      // 私有倉沒帶權杖時 GitHub 回 404（不透露倉庫是否存在）或拒絕：記成缺權杖，提示使用者設定。
      _GitHubError missingToken() =>
          _GitHubError('读取开发版仓库 $repo 需要 GitHub 访问令牌，请填写访问令牌后重新检查', status, retryAt: configRetryAt, needsToken: true);
      if (status == 404) {
        if (!hasToken && repo != publicReleaseRepo) throw missingToken();
        throw _GitHubError(
          hasToken ? '未找到仓库 $repo，请检查私有仓库地址与 GitHub 访问令牌权限' : '未找到客户端发布仓库 $repo',
          404,
          retryAt: configRetryAt,
        );
      }
      if (status == 401 || status == 403 || status == 429) {
        if (_rateLimitError(response.headers, status, now) case final limited?) throw limited;
        if (hasToken) {
          throw _GitHubError(
            status == 401 ? 'GitHub 访问令牌无效或已过期，请在客户端开发环境中重新填写' : 'GitHub 拒绝访问仓库 $repo，请检查客户端开发环境的访问令牌权限',
            status,
            retryAt: configRetryAt,
          );
        }
        if (repo != publicReleaseRepo) throw missingToken();
        // 正式版、預覽版查公開倉，不用權杖：被拒多半是 GitHub 的次級限流（沒帶 retry-after），稍後再查即可。
        final at = now + failureBackoff.inMilliseconds;
        throw _GitHubError('GitHub 暂时限制了访问频率，请在 ${_clockText(at)} 后重新检查', status, retryAt: at);
      }
      if (status >= 500) {
        throw _GitHubError('GitHub 服务暂时不可用（HTTP $status），请稍后重新检查', status);
      }
      if (status < 200 || status >= 300) {
        throw ApiError('查询 GitHub 发布列表失败（HTTP $status）', status);
      }
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! List) {
        throw const FormatException('GitHub 返回的发布列表格式有误');
      }
      return decoded;
    } on TimeoutException {
      throw const ApiError('连接 GitHub 超时，请稍后重试', 408);
    } finally {
      client.close();
    }
  }

  ClientRelease _applyCachedMeta(ParsedClientCandidate candidate, {required String repo}) {
    final version = candidate.release.version;
    if (version == null || version.isEmpty) return candidate.release;
    final cached = _metaCache['$repo|$version'];
    if (cached == null) return candidate.release;
    return candidate.release.copyWith(
      clientApiLevel: cached.clientApiLevel,
      minCoreLevel: cached.minCoreLevel,
      minCoreVersion: cached.minCoreVersion,
    );
  }

  Future<ClientRelease> _hydrateCandidate(
    ParsedClientCandidate candidate, {
    required String repo,
    String? token,
  }) async {
    final version = candidate.release.version;
    if (version == null || version.isEmpty) return candidate.release;
    final cacheKey = '$repo|$version';
    if (_metaCache[cacheKey] case final cached?) {
      return candidate.release.copyWith(
        clientApiLevel: cached.clientApiLevel,
        minCoreLevel: cached.minCoreLevel,
        minCoreVersion: cached.minCoreVersion,
      );
    }
    final metaAsset = candidate.metaAsset;
    if (metaAsset == null || _debugFetcher != null) {
      return candidate.release;
    }
    final meta = await _fetchMetaAsset(metaAsset, token: token);
    if (meta == null) return candidate.release;
    _metaCache[cacheKey] = meta;
    return candidate.release.copyWith(
      clientApiLevel: meta.clientApiLevel,
      minCoreLevel: meta.minCoreLevel,
      minCoreVersion: meta.minCoreVersion,
    );
  }

  Future<ClientReleaseMeta?> _fetchMetaAsset(GitHubReleaseAsset asset, {String? token}) async {
    final client = _newHttpClient();
    try {
      String? targetUrl;
      final headers = <String, String>{};
      if (clientUserAgent != null) headers['User-Agent'] = clientUserAgent!;

      if (token != null && token.isNotEmpty && asset.apiUrl != null && asset.apiUrl!.isNotEmpty) {
        targetUrl = await _resolvePrivateAssetRedirect(client, asset.apiUrl!, token);
      } else {
        targetUrl = asset.browserDownloadUrl;
      }
      if (targetUrl == null || targetUrl.isEmpty) return null;
      final uri = Uri.tryParse(targetUrl);
      if (uri == null || uri.scheme != 'https') return null;

      final req = http.Request('GET', uri)..headers.addAll(headers);
      final response = await http.Response.fromStream(await client.send(req).timeout(_requestTimeout))
          .timeout(_requestTimeout);
      if (response.statusCode < 200 || response.statusCode >= 300) return null;
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      return ClientReleaseMeta.fromJson(decoded);
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }

  Future<String> _resolvePrivateAssetRedirect(http.Client client, String apiUrl, String token) async {
    final uri = Uri.tryParse(apiUrl);
    if (uri == null || uri.scheme != 'https' || uri.host.toLowerCase() != 'api.github.com') {
      throw const ApiError('客户端安装包附件地址无效', 400);
    }
    final req = http.Request('GET', uri)
      ..followRedirects = false
      ..headers['Accept'] = 'application/octet-stream'
      ..headers['X-GitHub-Api-Version'] = '2022-11-28'
      ..headers['Authorization'] = 'Bearer $token';
    if (clientUserAgent != null) {
      req.headers['User-Agent'] = clientUserAgent!;
    }

    final streamed = await client.send(req).timeout(_requestTimeout);
    await streamed.stream.drain<void>();
    final status = streamed.statusCode;

    if (status == 404) {
      throw const ApiError('GitHub 上未找到对应版本的客户端安装包，请重新检查更新', 404);
    }
    if (status == 401 || status == 403 || status == 429) {
      if (status == 429 || streamed.headers['x-ratelimit-remaining'] == '0') {
        throw const ApiError('GitHub API 请求次数已达上限，请稍后再试', 429);
      }
      throw ApiError('GitHub 拒绝访问安装包，请检查客户端开发环境的私有仓库与访问令牌', status);
    }
    if (status == 301 || status == 302 || status == 303 || status == 307 || status == 308) {
      final location = streamed.headers['location']?.trim();
      if (location == null || location.isEmpty) {
        throw const ApiError('GitHub 未返回安装包下载地址', 502);
      }
      final locUri = Uri.tryParse(location);
      if (locUri == null || locUri.scheme != 'https' || locUri.host.isEmpty) {
        throw const ApiError('GitHub 返回的安装包下载地址未使用受保护的 HTTPS 连接', 502);
      }
      return location;
    }
    throw ApiError('获取客户端安装包下载地址失败（HTTP $status）', status);
  }

  /// 解析用戶端安裝包（以及 `.sha256`、`.sig`）的實際下載網址：
  /// - `stable`／`preview`（公開倉無權杖）：直接回傳 `release.url`；
  /// - `dev`（私有倉帶權杖與 `apiUrl`）：向 `api.github.com` 換取短效 HTTPS 302 預簽名網址，權杖絕不轉發至儲存主機。
  Future<ClientDownloadUrls> resolveDownload(ClientRelease release, {String? channel}) async {
    final ch = normalizeChannel(channel) ?? normalizeChannel(release.channel) ?? effectiveChannel;
    if (ch != 'dev') {
      return ClientDownloadUrls(url: release.url, sha256Url: release.sha256Url, sigUrl: release.sigUrl);
    }
    final token = await _loadDevToken();
    if (token == null || token.isEmpty || release.apiUrl == null || release.apiUrl!.isEmpty) {
      return ClientDownloadUrls(url: release.url, sha256Url: release.sha256Url, sigUrl: release.sigUrl);
    }

    final client = _newHttpClient();
    try {
      final mainFuture = _resolvePrivateAssetRedirect(client, release.apiUrl!, token);
      final shaFuture = release.sha256ApiUrl != null && release.sha256ApiUrl!.isNotEmpty
          ? _resolvePrivateAssetRedirect(client, release.sha256ApiUrl!, token)
          : Future<String?>.value(release.sha256Url);
      final sigFuture = release.sigApiUrl != null && release.sigApiUrl!.isNotEmpty
          ? _resolvePrivateAssetRedirect(client, release.sigApiUrl!, token)
          : Future<String?>.value(release.sigUrl);

      final results = await Future.wait<String?>([mainFuture, shaFuture, sigFuture]);
      return ClientDownloadUrls(url: results[0]!, sha256Url: results[1], sigUrl: results[2]);
    } on TimeoutException {
      throw const ApiError('获取客户端安装包下载地址超时，请稍后重试', 408);
    } finally {
      client.close();
    }
  }

  /// 取得指定頻道在本平台的最新候選安裝包（附加與已知執行內核的相容資訊與相容回退版）。
  ClientRelease? candidateFor({String? targetChannel, List<ServerCompatSummary> knownServers = const []}) {
    final platform = nativeClientPlatform();
    if (platform == null) return null;
    final ch = normalizeChannel(targetChannel) ?? effectiveChannel;
    final snap = _snapshots[ch];
    if (snap == null) return null;
    final key = platform == 'windows'
        ? (snap.clients.containsKey('windowsSetup') ? 'windowsSetup' : 'windows')
        : platform;
    final top = snap.clients[key];
    if (top == null) return null;

    final currentServer = knownServers.where((s) => s.isCurrent).firstOrNull;
    if (currentServer == null) {
      return top.copyWith(compatibleWithCurrentCore: true, clearCompatibleFallback: true);
    }

    final block = clientBlockOf(top, currentServer.compat);
    final compatCurrent = block == null;
    ClientRelease? fallback;
    // 只有執行內核太舊時，較舊的用戶端才可能相容；用戶端太舊時更舊的版本只會更不相容，不推薦回退版。
    // 回退版沒讀到相容資訊（沒有 `-release.json` 或沒補齊）時照等級 1 判定，不把未知當成相容。
    if (block == ClientBlockKind.coreTooOld) {
      for (final older in snap.olderClients[key] ?? const <ClientRelease>[]) {
        if (clientBlockOf(older, currentServer.compat, assumeBaseline: true) == null) {
          fallback = older.copyWith(compatibleWithCurrentCore: true);
          break;
        }
      }
    }
    return top.copyWith(
      compatibleWithCurrentCore: compatCurrent,
      compatibleFallback: fallback,
      clearCompatibleFallback: fallback == null,
    );
  }

  /// 計算指定頻道的用戶端升級或跨頻道切換提案（支援 `dev -> stable` 等跨頻道降版切換，不鎖死頻道）。
  ClientOffer? offerFor({
    String? targetChannel,
    List<ServerCompatSummary> knownServers = const [],
    bool isServerIncompatible = false,
  }) {
    final platform = nativeClientPlatform();
    if (platform == null) return null;
    final mine = int.tryParse(ownClientBuild);
    if (mine == null || mine <= 0) return null;

    final ch = normalizeChannel(targetChannel) ?? effectiveChannel;
    final candidate = candidateFor(targetChannel: ch, knownServers: knownServers);
    if (candidate == null) return null;

    final ownCh = ownClientChannel(version: ownClientVersion);
    final explicitSaved = normalizeChannel(_prefs?.clientUpdateChannel);
    final targetCh = normalizeChannel(candidate.channel) ?? ch;
    final crossChannel =
        (ownCh != null && ownCh != targetCh) || (ownCh == null && explicitSaved != null && candidate.build < mine);

    final blockedByCurrent = !candidate.compatibleWithCurrentCore;
    final currentServer = knownServers.where((s) => s.isCurrent).firstOrNull;
    final blockKind = blockedByCurrent && currentServer != null ? clientBlockOf(candidate, currentServer.compat) : null;
    final usableFallback =
        blockedByCurrent &&
            candidate.compatibleFallback != null &&
            (candidate.compatibleFallback!.build > mine ||
                (crossChannel && candidate.compatibleFallback!.build != mine))
        ? candidate.compatibleFallback
        : null;

    if (!crossChannel) {
      if (candidate.build <= mine) return null;
      return ClientOffer(
        kind: ClientOfferKind.upgrade,
        release: candidate,
        fallback: usableFallback,
        blockedByCurrentCore: blockedByCurrent,
        highlightAsNotice: !blockedByCurrent || usableFallback != null,
        blockKind: blockKind,
        blockingServer: blockKind == null ? null : currentServer,
      );
    }

    if (candidate.build == mine) return null;
    if (ownClientVersion.trim().isNotEmpty &&
        candidate.version != null &&
        candidate.version!.trim() == ownClientVersion.trim() &&
        ownCh == targetCh) {
      return null;
    }

    return ClientOffer(
      kind: ClientOfferKind.channelSwitch,
      release: candidate,
      fallback: usableFallback,
      blockedByCurrentCore: blockedByCurrent,
      highlightAsNotice: isServerIncompatible,
      blockKind: blockKind,
      blockingServer: blockKind == null ? null : currentServer,
    );
  }

  /// 供側欄齒輪徽章、頂欄選單點、設定頁與登入頁使用的「有新版本」提示（跨頻道切換僅於不相容自救時點亮）。
  /// 不帶 [knownServers]、[isServerIncompatible] 時照 [watchWorkspace] 綁定的工作區判定，與設定頁同一套。
  ClientRelease? noticeRelease({List<ServerCompatSummary>? knownServers, bool? isServerIncompatible}) {
    final workspace = _workspace;
    final offer = offerFor(
      targetChannel: effectiveChannel,
      knownServers: knownServers ?? (workspace == null ? const [] : knownCompatServersOf(workspace)),
      isServerIncompatible: isServerIncompatible ?? (workspace != null && _rootBlocked(workspace)),
    );
    if (offer == null || !offer.highlightAsNotice) return null;
    if (offer.blockedByCurrentCore && offer.fallback != null) return offer.fallback;
    return offer.release;
  }
}

/// 查詢 GitHub 失敗：除了給使用者看的說明，另記背景檢查最早何時再查（毫秒，null 時照 [DirectClientUpdater.failureBackoff]）
/// 與是否缺訪問權杖。
class _GitHubError extends ApiError {
  const _GitHubError(super.message, super.status, {this.retryAt, this.needsToken = false});

  final int? retryAt;

  /// 私有倉沒帶訪問權杖而讀不到（[DevSetupNeed.token]）。
  final bool needsToken;
}
