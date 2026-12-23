// 設定 → Agent → 某個 CLI 那一疊頁面（總覽與它推進去的小頁）共用的東西：那台的請求、CLI 清單裡的這一個、狀態、設定檔
// 清單、CLI 自己的設定整理成的幾項、Tap-Code 的 hook、對話解析，與它自己的設定檔（每一頁、總覽共用同一份）。對應
// web/src/AgentDetail.tsx 的 useAgentStatus、web/src/AgentNative.tsx 的 useAgentCurrent、useAgentFiles、useRefresh 與
// web/src/AgentPages.tsx 的 useAgentDoc（網頁端靠 TanStack Query 的快取鍵共用，這裡由打開總覽的那一頁持有、傳下去）。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../api/models.dart' show Json, Session;
import '../../cli/index.dart';
import '../../logic/agent_accounts.dart';
import '../../logic/agent_files.dart';
import '../../logic/agent_kinds.dart' show hasTranscript;
import '../../logic/agent_profiles.dart' show accountSwitchSupported;
import '../../logic/backend_info.dart';
import '../../logic/cpa_quota.dart';
import '../../logic/settings_nav.dart' show agentLabel;
import '../../logic/team.dart' show TeamSummary;
import '../../plugins/host.dart' show cpaQuotaPlugin;
import '../../state/config_doc.dart';
import '../../state/workspace.dart' show ServerSpace;
import '../config_editor.dart';
import 'settings.dart';

/// `/agents/{id}`。
String agentPath(String agent) => '/agents/${Uri.encodeComponent(agent)}';

class AgentScope extends ChangeNotifier {
  AgentScope({required this.controller, required this.id}) : server = controller.viewed {
    _last = _find();
    controller.addListener(_changed);
    unawaited(loadStatus());
    unawaited(_loadRest());
  }

  final SettingsController controller;

  /// CLI 的 ID。
  final String id;

  /// 打開時最上面選的伺服器（本機是 null）：這一疊頁面的請求都送到那台。
  final String? server;

  Api get api => controller.apiFor(server);
  BackendInfo get info => controller.infoFor(server) ?? const BackendInfo();

  AgentInfo? _find() => controller.infoFor(server)?.agents.where((item) => item.id == id).firstOrNull;
  late AgentInfo? _last;

  /// CLI 清單裡的這一個（移除之後留著最後看到的，頁面收起之前照樣畫得出來）。
  AgentInfo get agent => _find() ?? _last ?? AgentInfo(id: id, available: false);

  /// 給人看的名稱。
  String get name => agentLabel(id, agent.name);

  /// 接好的 CLI 的適配器；加進來的 CLI 沒有。
  CliAdapter? get cli => cliOf(id);

  String get path => agentPath(id);

  /// 那台的會話（改了設定要重新連接的就地提示、hook 還沒套用的會話）。
  List<Session> get sessions => controller.sessionsFor(server);

  /// 那台的工作區（會話清單變了會通知：一鍵切換的結果照它即時更新）。
  ServerSpace? get space => controller.spaceFor(server);

  /// 那台的團隊（切換正在運行的會話時分開算團隊成員）。
  List<TeamSummary> get teams => controller.teamsFor(server);

  bool can(String capability) => info.can(capability);

  /// 此 CLI 是否支援官方登入帳號管理（`/api/v1/info` 的 `capabilities.agentAccountProfiles` 或舊版 `agentAccounts`）。
  bool get supportsAccounts => info.supportsAgentAccounts(id);

  /// 此 CLI 是否採用每帳號獨立設定檔目錄模式（`capabilities.agentAccountProfiles`）。
  bool get supportsAccountProfiles => info.supportsAgentAccountProfiles(id);

  /// 此 CLI 是否需要顯示帳號風險提示並於首次收錄或切換前確認（僅 Antigravity）。
  bool get requiresAccountRiskAck => requiresAccountRiskNotice(id);

  /// 此 CLI 的帳號風險提示是否已確認：新後端以伺服器設定 `riskAcknowledged` 為準；
  /// 僅在舊後端回應缺少該欄位時，讀取本機降級紀錄。
  bool get isAccountRiskAcknowledged {
    if (!requiresAccountRiskAck) return true;
    final state = accounts;
    if (state != null) {
      if (state.riskAcknowledged) return true;
      if (state.hasServerRiskAck) return false;
      return controller.prefs.accountRiskAcked[_switchKey] == true;
    }
    return false;
  }

  /// 更新已確認狀態：正常模式寫回目前伺服器回應快取；舊後端降級時另寫入本機 prefs。
  void markAccountRiskAcknowledged({bool localFallback = false}) {
    if (accounts case final state?) {
      accounts = state.copyWith(riskAcknowledged: true, hasServerRiskAck: !localFallback || state.hasServerRiskAck);
    }
    if (localFallback) {
      controller.prefs.accountRiskAcked = {...controller.prefs.accountRiskAcked, _switchKey: true};
    }
    _notify();
  }

  /// 那台後端能替這個 CLI 立即換帳號；舊後端是 false，綁定帳號、立即換帳號的介面全部不顯示。
  bool get switchesAccounts => accountSwitchSupported(info.capabilities, id);

  String get _switchKey => '${server ?? ''}|$id';

  /// 還在看進度的那一次換帳號（記在這台裝置，重新打開多組配置頁時查回）。
  String? get accountSwitch => controller.prefs.accountSwitches[_switchKey];
  set accountSwitch(String? operation) {
    final all = {...controller.prefs.accountSwitches};
    if (operation == null) {
      all.remove(_switchKey);
    } else {
      all[_switchKey] = operation;
    }
    controller.prefs.accountSwitches = all;
  }

  /// 重讀那台的 /info（換帳號時後端改了新會話預設的那一組）。
  Future<void> reloadInfo() => controller.loadInfo(server);

  /// 編輯一組配置的那一頁按了「使用此配置」：回到多組配置頁後由那一頁照卡片上的同一條路切換，拿走即清掉。
  String? _pendingUse;
  void requestUse(String profile) {
    _pendingUse = profile;
    _notify();
  }

  String? takePendingUse() {
    final profile = _pendingUse;
    _pendingUse = null;
    return profile;
  }

  var _disposed = false;

  void _changed() {
    _last = _find() ?? _last;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  // ---------------------------------------------------------------------------------------------------------------
  // 狀態（`GET /agents/{id}/status`：available、updatable、version、auth{ok,text}、parser、update{running,…}）。

  Json? status;
  var statusLoading = false;
  String? statusError;

  Future<void> loadStatus() async {
    if (!can('agentChecks')) return;
    statusLoading = status == null;
    _notify();
    try {
      status = await api.get<Json>('$path/status');
      statusError = null;
    } on Object catch (error) {
      statusError = '$error';
    }
    statusLoading = false;
    _notify();
  }

  /// 換上剛讀到的狀態（按了更新之後後端回的）。
  void setStatus(Json next) {
    status = next;
    statusError = null;
    _notify();
  }

  // ---------------------------------------------------------------------------------------------------------------
  // 設定檔清單、CLI 自己的設定整理成的幾項、hook、對話解析、新版本。

  /// CLI 的設定檔清單（在不在、什麼時候改的）。
  List<AgentFile> files = const [];

  /// CLI 自己的設定檔現在寫了什麼（`GET /agents/{id}/current`，agentLaunch.ts 的 CurrentConfig）；還沒讀到是 null。
  Json? current;

  /// Tap-Code 的 hook（`GET /agents/{id}/hooks`，agentHooks.ts 的 AgentHooks）。
  Json? hooks;

  /// 對話解析（`GET /agents/{id}/parser`）。
  Json? parser;

  /// CPA 帳號池設定（`GET /agents/{id}/cpa`，僅在 cpa-quota 插件啟用時載入）。
  CpaConfig? cpa;

  /// 官方登入帳號與原生登入槽狀態（`GET /agents/{id}/accounts`，僅在 `capabilities.agentAccounts` 包含此 CLI 時載入）。
  AgentAccountsState? accounts;
  var accountsLoading = false;
  String? accountsError;

  /// 有沒有新版本（`GET /agents/{id}/release`，agentLaunch.ts 的 AgentRelease）。
  Json? release;
  String? releaseError;
  var releaseLoading = false;

  AgentFile? file(String id) => files.where((item) => item.id == id).firstOrNull;

  Future<void> _loadRest() async {
    unawaited(loadFiles());
    unawaited(loadCurrent());
    unawaited(loadHooks());
    unawaited(loadRelease());
    if (supportsAccounts) unawaited(loadAccounts());
    if (cpaQuotaPlugin.value) unawaited(loadCpa());
    unawaited(loadParser());
  }

  Future<void> loadParser() async {
    if (!can('agentChecks') || !hasTranscript(id)) return;
    try {
      parser = await api.get<Json>('$path/parser');
      _notify();
    } on Object catch (_) {}
  }

  Future<void> loadAccounts() async {
    if (!supportsAccounts) return;
    accountsLoading = true;
    _notify();
    try {
      accounts = await AgentAccountsApi(api, id).list();
      accountsError = null;
    } on Object catch (error) {
      accountsError = error is ApiError ? error.message : '$error';
    }
    accountsLoading = false;
    _notify();
  }

  void setAccounts(AgentAccountsState next) {
    accounts = next;
    accountsError = null;
    _notify();
  }

  Future<void> loadCpa() async {
    try {
      final json = await api.get<Json>('$path/cpa');
      cpa = CpaConfig.fromJson(json);
      _notify();
    } on Object catch (_) {}
  }

  void setCpa(CpaConfig? next) {
    cpa = next;
    _notify();
  }

  Future<void> loadFiles() async {
    if (!can('agentFiles')) return;
    try {
      final list = await api.get<List<dynamic>>('$path/files');
      files = [
        for (final item in list)
          if (item is Map) AgentFile.fromJson(item.cast<String, dynamic>()),
      ];
      _notify();
    } on Object catch (_) {}
  }

  Future<void> loadCurrent() async {
    if (!can('agentCurrent') || !hasTranscript(id)) return;
    try {
      current = await api.get<Json>('$path/current');
      _notify();
    } on Object catch (_) {}
  }

  Future<void> loadHooks() async {
    if (cli == null || !agent.available) return;
    try {
      hooks = await api.get<Json>('$path/hooks');
      _notify();
    } on Object catch (_) {}
  }

  /// 換上剛存好的 hook 設定。
  void setHooks(Json next) {
    hooks = next;
    _notify();
  }

  /// 查新版本；[refresh] 是不管後端記著的結果，重新上網查。
  Future<void> loadRelease({bool refresh = false}) async {
    if (!can('agentRelease') || !can('agentChecks') || !agent.available) return;
    releaseLoading = true;
    _notify();
    try {
      release = await api.get<Json>('$path/release${refresh ? '?refresh=true' : ''}');
      releaseError = null;
    } on Object catch (error) {
      releaseError = '$error';
    }
    releaseLoading = false;
    _notify();
  }

  // ---------------------------------------------------------------------------------------------------------------
  // CLI 自己的設定檔（Claude Code 的 settings.json、Codex 的 config.toml，見適配器的 settingsDoc）。

  final docs = DocCache();

  /// 適配器寫的那個設定檔的 ID；沒有適配器時是 `settings`。
  String get docId => cli?.settingsDoc ?? 'settings';

  /// 這個 CLI 的一個設定檔（同一個 ID 一份）；存好之後清單、整理過的幾項、更新頻道跟著重讀。
  ConfigDoc docOf(String file) => docs.get(file, () => agentDoc(api, id, file), onSaved: refresh);

  /// 它自己的設定檔；舊的後端、沒有適配器的 CLI 是 null。
  ConfigDoc? get doc => can('agentFiles') && cli != null ? docOf(docId) : null;

  /// 設定檔改了：清單、整理過的幾項、更新頻道都重讀；[files] 為真時連每一頁讀的內容也重讀（在原文編輯器裡改的）。
  /// 每一頁自己存的不必重讀內容（存好就換上了，重讀反而可能蓋掉下一項剛存的）。
  void refresh({bool files = false}) {
    unawaited(loadFiles());
    unawaited(loadCurrent());
    unawaited(loadRelease());
    if (files) docs.reloadAll();
  }

  /// 打開一個設定檔的原文（跟「管理会话」同一個編輯器）；收起之後每一頁讀的都重讀。
  Future<void> editFile(BuildContext context, AgentFile file) async {
    await showConfigEditor(
      context,
      file: file,
      load: () async => AgentFileOpened.fromJson(await api.get<Json>(agentFilePath(id, file.id))),
      save: (content, etag, force) async {
        final result = await api.put<Json>(agentFilePath(id, file.id), {
          'content': content,
          'etag': etag,
          'force': force,
        });
        return result['etag'] is String ? result['etag'] as String : '';
      },
    );
    refresh(files: true);
  }

  // ---------------------------------------------------------------------------------------------------------------
  // 改了 CLI 清單裡的這一個（存了配置、路徑、名稱與命令）。

  /// 後端回的新的 CLI 換進清單（沒給的欄位照舊）。
  void putAgent(Json next) => controller.putAgent(server, next);

  /// 從清單拿掉（移除加進來的 CLI）。
  void removeAgent() => controller.removeAgent(server, id);

  @override
  void dispose() {
    _disposed = true;
    controller.removeListener(_changed);
    docs.dispose();
    super.dispose();
  }
}
