// 「全部更新」的協議模型與純函式狀態計算：
// 由 capabilities.updateAll、summary.all、用戶端自身版本與連線狀態推算頁首卡片、確認內容與側欄單槽提示。
import 'compat.dart';
import 'github_client_releases.dart' show NumberedClientVersion;
import 'update.dart';

T? _as<T>(Object? value) => value is T ? value : null;
int? _int(Object? value) => value is num ? value.toInt() : null;

/// 成功結果在沒有新版本時的保留時間（10 分鐘）；超過後自動隱藏，不再於頁首久駐。
const updateAllSucceededRetentionMs = 10 * 60 * 1000;

/// 計畫中的執行內核更新項目（`summary.all.plan.core`）。
class UpdateAllPlanCore {
  const UpdateAllPlanCore({
    required this.from,
    required this.to,
    this.size = 0,
    this.channelSwitch = false,
    this.coreApiLevel,
    this.minClientLevel,
  });

  static UpdateAllPlanCore? fromJson(Object? json) {
    if (json is! Map) return null;
    final to = _as<String>(json['to'])?.trim() ?? '';
    if (to.isEmpty) return null;
    return UpdateAllPlanCore(
      from: _as<String>(json['from'])?.trim() ?? '',
      to: to,
      size: _int(json['size']) ?? 0,
      channelSwitch: json['channelSwitch'] == true,
      coreApiLevel: _int(json['coreApiLevel']),
      minClientLevel: _int(json['minClientLevel']),
    );
  }

  final String from;
  final String to;
  final int size;
  final bool channelSwitch;
  final int? coreApiLevel;
  final int? minClientLevel;
}

/// 計畫中的網頁版更新項目（`summary.all.plan.web`）。
class UpdateAllPlanWeb {
  const UpdateAllPlanWeb({
    required this.from,
    required this.to,
    this.size = 0,
    this.channelSwitch = false,
    this.bundled = false,
  });

  static UpdateAllPlanWeb? fromJson(Object? json) {
    if (json is! Map) return null;
    final to = _as<String>(json['to'])?.trim() ?? '';
    if (to.isEmpty) return null;
    return UpdateAllPlanWeb(
      from: _as<String>(json['from'])?.trim() ?? '',
      to: to,
      size: _int(json['size']) ?? 0,
      channelSwitch: json['channelSwitch'] == true,
      bundled: json['bundled'] == true,
    );
  }

  final String from;
  final String to;
  final int size;
  final bool channelSwitch;
  final bool bundled;
}

/// 由後端推算的「全部更新」計畫（`summary.all.plan`）。
class UpdateAllPlan {
  const UpdateAllPlan({
    this.checkedAt,
    this.core,
    this.web,
    this.restart = false,
    this.unheldSessions = 0,
    this.migrate = false,
  });

  static UpdateAllPlan? fromJson(Object? json) {
    if (json is! Map) return null;
    final core = UpdateAllPlanCore.fromJson(json['core']);
    final web = UpdateAllPlanWeb.fromJson(json['web']);
    if (core == null && web == null) return null;
    return UpdateAllPlan(
      checkedAt: _int(json['checkedAt']),
      core: core,
      web: web,
      restart: json['restart'] == true,
      unheldSessions: _int(json['unheldSessions']) ?? 0,
      migrate: json['migrate'] == true,
    );
  }

  final int? checkedAt;
  final UpdateAllPlanCore? core;
  final UpdateAllPlanWeb? web;
  final bool restart;
  final int unheldSessions;
  final bool migrate;

  bool get hasAny => core != null || web != null;
  bool get channelSwitch => (core?.channelSwitch ?? false) || (web?.channelSwitch ?? false);

  /// 轉成送往 `POST /system/update/all` 的確認物件。
  UpdateAllConfirmed toConfirmed() => UpdateAllConfirmed(
    restart: restart,
    unheldSessions: unheldSessions,
    migrate: migrate,
    channelSwitch: channelSwitch,
  );
}

/// 送往 `POST /system/update/all` 的 `confirmed` 負載。
class UpdateAllConfirmed {
  const UpdateAllConfirmed({
    required this.restart,
    required this.unheldSessions,
    required this.migrate,
    required this.channelSwitch,
  });

  final bool restart;
  final int unheldSessions;
  final bool migrate;
  final bool channelSwitch;

  Map<String, Object?> toJson() => {
    'restart': restart,
    'unheldSessions': unheldSessions,
    'migrate': migrate,
    'channelSwitch': channelSwitch,
  };
}

/// 單一更新項目的執行狀態。
enum UpdateAllItemState {
  pending,
  downloading,
  ready,
  applying,
  succeeded,
  failed,
  skipped;

  static UpdateAllItemState parse(String? raw) => switch (raw) {
    'downloading' => downloading,
    'ready' => ready,
    'applying' => applying,
    'succeeded' => succeeded,
    'failed' => failed,
    'skipped' => skipped,
    _ => pending,
  };
}

/// 單一更新項目在 `run.items` 中的狀態（執行內核或網頁版）。
class UpdateAllItem {
  const UpdateAllItem({
    required this.state,
    this.from = '',
    this.to = '',
    this.received = 0,
    this.total = 0,
    this.code,
    this.error,
  });

  static UpdateAllItem? fromJson(Object? json) {
    if (json is! Map) return null;
    final stateRaw = _as<String>(json['state']);
    if (stateRaw == null || stateRaw.isEmpty) return null;
    return UpdateAllItem(
      state: UpdateAllItemState.parse(stateRaw),
      from: _as<String>(json['from'])?.trim() ?? '',
      to: _as<String>(json['to'])?.trim() ?? '',
      received: _int(json['received']) ?? 0,
      total: _int(json['total']) ?? 0,
      code: _as<String>(json['code']),
      error: _as<String>(json['error']),
    );
  }

  final UpdateAllItemState state;
  final String from;
  final String to;
  final int received;
  final int total;
  final String? code;
  final String? error;

  int? get percent => state == UpdateAllItemState.downloading ? percentOf(received, total) : null;
}

/// `run.state` 的七種狀態。
enum UpdateAllRunState {
  running,
  succeeded,
  partial,
  failed,
  cancelled,
  expired,
  upToDate;

  static UpdateAllRunState parse(String? raw) => switch (raw) {
    'running' => running,
    'succeeded' => succeeded,
    'partial' => partial,
    'failed' => failed,
    'cancelled' => cancelled,
    'expired' => expired,
    'up_to_date' => upToDate,
    _ => failed,
  };

  bool get isRunning => this == running;
  bool get isTerminal => this != running;
}

/// `run.step` 的六個步驟。
enum UpdateAllStep {
  check,
  download,
  applyCore,
  waitCore,
  applyWeb,
  done;

  static UpdateAllStep parse(String? raw) => switch (raw) {
    'check' => check,
    'download' => download,
    'apply_core' => applyCore,
    'wait_core' => waitCore,
    'apply_web' => applyWeb,
    'done' => done,
    _ => check,
  };

  /// 目前步驟是否處於執行內核重啟、連線可能短暫中斷的視窗。
  bool get expectsRestart => this == applyCore || this == waitCore;
}

/// 正在執行或最近一次的「全部更新」紀錄（`summary.all.run`）。
class UpdateAllRun {
  const UpdateAllRun({
    required this.id,
    this.requestId,
    this.startedAt = 0,
    this.updatedAt = 0,
    required this.state,
    required this.step,
    this.cancellable = false,
    this.core,
    this.web,
    this.code,
    this.error,
  });

  static UpdateAllRun? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = _as<String>(json['id'])?.trim() ?? '';
    final stateRaw = _as<String>(json['state']);
    if (id.isEmpty || stateRaw == null || stateRaw.isEmpty) return null;
    final items = json['items'] is Map ? (json['items'] as Map) : const {};
    final reqId = _as<String>(json['requestId'])?.trim();
    return UpdateAllRun(
      id: id,
      requestId: reqId != null && reqId.isNotEmpty ? reqId : null,
      startedAt: _int(json['startedAt']) ?? 0,
      updatedAt: _int(json['updatedAt']) ?? 0,
      state: UpdateAllRunState.parse(stateRaw),
      step: UpdateAllStep.parse(_as<String>(json['step'])),
      cancellable: json['cancellable'] == true,
      core: UpdateAllItem.fromJson(items['core']),
      web: UpdateAllItem.fromJson(items['web']),
      code: _as<String>(json['code']),
      error: _as<String>(json['error']),
    );
  }

  final String id;
  final String? requestId;
  final int startedAt;
  final int updatedAt;
  final UpdateAllRunState state;
  final UpdateAllStep step;
  final bool cancellable;
  final UpdateAllItem? core;
  final UpdateAllItem? web;
  final String? code;
  final String? error;

  bool get isRunning => state.isRunning;
  bool get isTerminal => state.isTerminal;
  bool get isConfirmationChanged => code == 'confirmation_changed';
}

/// `GET /system/update/summary` 中的 `all` 欄位。
class UpdateAllSummary {
  const UpdateAllSummary({required this.supported, this.reason, this.plan, this.run});

  static UpdateAllSummary? fromJson(Object? json) {
    if (json is! Map) return null;
    return UpdateAllSummary(
      supported: json['supported'] == true,
      reason: _as<String>(json['reason']),
      plan: UpdateAllPlan.fromJson(json['plan']),
      run: UpdateAllRun.fromJson(json['run']),
    );
  }

  final bool supported;
  final String? reason;
  final UpdateAllPlan? plan;
  final UpdateAllRun? run;
}

/// 由本用戶端發起「全部更新」後寫入本機偏好的紀錄：
/// 頁面關閉後重開時比對 `requestId`／`runId`，若該筆已結束且尚未接續（`!handled`），補執行一次自身更新並立刻標記已處理。
class UpdateAllInitiatedRecord {
  const UpdateAllInitiatedRecord({
    required this.runId,
    required this.requestId,
    required this.startedAt,
    this.wantClientFollowUp = true,
    this.handled = false,
    this.targetClientBuild,
    this.targetClientVersion,
  });

  static UpdateAllInitiatedRecord? fromJson(Object? json) {
    if (json is! Map) return null;
    final runId = _as<String>(json['runId'])?.trim() ?? '';
    final requestId = _as<String>(json['requestId'])?.trim() ?? '';
    if (runId.isEmpty && requestId.isEmpty) return null;
    return UpdateAllInitiatedRecord(
      runId: runId,
      requestId: requestId,
      startedAt: _int(json['startedAt']) ?? 0,
      wantClientFollowUp: json['wantClientFollowUp'] != false,
      handled: json['handled'] == true,
      targetClientBuild: _int(json['targetClientBuild']),
      targetClientVersion: _as<String>(json['targetClientVersion']),
    );
  }

  final String runId;
  final String requestId;
  final int startedAt;
  final bool wantClientFollowUp;
  final bool handled;
  final int? targetClientBuild;
  final String? targetClientVersion;

  /// 以 `run.requestId` 比對是否為本用戶端發起的那一筆；若舊資料缺 `requestId` 則退回 `runId`。
  bool matchesRun(UpdateAllRun run) {
    final runReq = run.requestId;
    if (runReq != null && runReq.isNotEmpty && requestId.isNotEmpty) {
      return runReq == requestId;
    }
    return runId.isNotEmpty && runId == run.id;
  }

  UpdateAllInitiatedRecord markHandled() => UpdateAllInitiatedRecord(
    runId: runId,
    requestId: requestId,
    startedAt: startedAt,
    wantClientFollowUp: wantClientFollowUp,
    handled: true,
    targetClientBuild: targetClientBuild,
    targetClientVersion: targetClientVersion,
  );

  Map<String, Object?> toJson() => {
    'runId': runId,
    'requestId': requestId,
    'startedAt': startedAt,
    'wantClientFollowUp': wantClientFollowUp,
    'handled': handled,
    'targetClientBuild': ?targetClientBuild,
    'targetClientVersion': ?targetClientVersion,
  };
}

/// 用戶端自身更新的平台種類。
enum UpdateAllClientKind { web, desktopSelfUpdate, android, ios, other }

/// 用戶端接續自身更新的狀態。
enum UpdateAllFollowUpPhase {
  idle,
  preDownloading,
  waitingForRun,
  downloading,
  staging,
  restarting,
  reloading,
  promptReload,
  openIos,
  manualAndroid,
  androidPermissionRequired,
  done,
  failed,
  incompatibleSkipped,
}

/// 核對 `/info` 回報的執行內核版本是否已追上 `run.core.to`：
/// 先比對正規化後的字串，不同時改以 `NumberedClientVersion` 語意比對（保留前綴一致性）。
bool updateAllCoreVersionMatches(String? infoVersion, String targetVersion) {
  String normalize(String raw) {
    var s = raw.trim();
    if (s.startsWith('core-')) s = s.substring(5);
    if (s.startsWith('v') || s.startsWith('V')) s = s.substring(1);
    return s;
  }

  final a = normalize(infoVersion ?? '');
  final b = normalize(targetVersion);
  if (a.isEmpty || b.isEmpty) return false;
  if (a == b) return true;
  final pa = NumberedClientVersion.tryParse(a);
  final pb = NumberedClientVersion.tryParse(b);
  if (pa != null && pb != null) {
    return pa.compareTo(pb) == 0 && (pa.prefix ?? '') == (pb.prefix ?? '');
  }
  return false;
}

/// 判斷瀏覽器端在「全部更新」完成後是否應自動重新載入：
/// 只有由本頁啟動、尚未處理、且目前沒有未送出內容／上傳中檔案（`!busy`）時才自動刷新；否則改提示使用者點擊刷新。
bool shouldAutoReloadWebAfterUpdateAll({
  required bool initiatedByThisClient,
  required bool busy,
  required bool alreadyHandledForRun,
}) => initiatedByThisClient && !alreadyHandledForRun && !busy;

/// 比較兩個新格式版本號（`a >= b`）：無法解析時回傳 null。
bool? _versionAtLeast(String? actual, String? minimum) {
  if (actual == null || minimum == null) return null;
  final a = NumberedClientVersion.tryParse(actual);
  final b = NumberedClientVersion.tryParse(minimum);
  if (a == null || b == null) return null;
  return a.compareTo(b) >= 0;
}

/// 判斷某個原生用戶端候選版本是否相容於指定的執行內核（相容等級與 `minCoreVersion`）。
bool isClientCompatibleWithCore(
  ClientRelease release, {
  CoreCompat? coreCompat,
  String? coreVersion,
  bool assumeBaselineIfUnknown = false,
}) {
  if (coreCompat != null) {
    final block = clientBlockOf(release, coreCompat, assumeBaseline: assumeBaselineIfUnknown);
    if (block != null) return false;
  }
  final minVer = release.minCoreVersion?.trim();
  if (minVer != null && minVer.isNotEmpty) {
    final ok = _versionAtLeast(coreVersion, minVer);
    if (ok == false) return false;
  }
  return true;
}

/// 為「全部更新」挑選與指定執行內核相容的原生用戶端版本：
/// - 確認卡階段傳入「更新後的目標執行內核」（`plan.core` 存在時）；
/// - 實際動手前傳入「實際正在執行的內核」，內核更新失敗時絕不更新到不相容的用戶端。
ClientRelease? selectNativeClientForUpdateAll({
  required ClientRelease? candidate,
  List<ClientRelease> olderCandidates = const [],
  required String ownBuild,
  CoreCompat? coreCompat,
  String? coreVersion,
  bool forPlannedTargetCore = false,
}) {
  if (candidate == null) return null;
  final mine = int.tryParse(ownBuild) ?? 0;
  bool isNewer(ClientRelease item) => mine <= 0 ? false : item.build > mine;

  bool isCompat(ClientRelease item) {
    if (forPlannedTargetCore && !item.compatibleWithTargetCore) return false;
    if (!forPlannedTargetCore && !item.compatibleWithCurrentCore) return false;
    return isClientCompatibleWithCore(item, coreCompat: coreCompat, coreVersion: coreVersion);
  }

  if (isNewer(candidate) && isCompat(candidate)) return candidate;
  if (candidate.compatibleFallback case final fallback?) {
    if (isNewer(fallback) && isCompat(fallback)) return fallback;
  }
  for (final older in olderCandidates) {
    if (isNewer(older) && isCompat(older)) {
      if (isClientCompatibleWithCore(
        older,
        coreCompat: coreCompat,
        coreVersion: coreVersion,
        assumeBaselineIfUnknown: true,
      )) {
        return older;
      }
    }
  }
  return null;
}

/// 判斷目前 `plan` 是否已指向與先前失敗 `run` 不同的更新版本（例如發佈了更新的版本）。
/// 僅在 `run` 含有項目版本時比對；`confirmation_changed` 等未寫入項目的 run 不視為目標改變。
bool updateAllPlanDiffersFromRun(UpdateAllPlan? plan, UpdateAllRun run) {
  if (plan == null || !plan.hasAny) return false;
  if (run.core == null && run.web == null) return false;
  if (plan.core != null && plan.core!.to != (run.core?.to ?? '')) return true;
  if (plan.web != null && plan.web!.to != (run.web?.to ?? '')) return true;
  return false;
}

/// 依目前計畫（`reconfirmPlan ?? plan`）與本機可更新的原生用戶端產生確認卡清單：
/// 絕不沿用上次 `run` 裡已完成的舊項目。
List<UpdateAllDisplayItem> buildUpdateAllConfirmItems({
  required UpdateAllPlan? plan,
  required UpdateAllClientKind clientKind,
  required String ownClientVersion,
  ClientRelease? clientForPlan,
}) {
  final items = <UpdateAllDisplayItem>[];
  if (plan?.core case final core?) {
    items.add(
      UpdateAllDisplayItem(
        kind: 'core',
        title: '执行内核',
        fromVersion: core.from,
        toVersion: core.to,
        size: core.size,
        channelSwitch: core.channelSwitch,
      ),
    );
  }
  if (plan?.web case final web?) {
    items.add(
      UpdateAllDisplayItem(
        kind: 'web',
        title: '网页客户端',
        fromVersion: web.from,
        toVersion: web.to,
        size: web.size,
        channelSwitch: web.channelSwitch,
        bundled: web.bundled,
        detail: web.bundled ? '随执行内核同步更新' : null,
      ),
    );
  }
  if (clientForPlan != null && clientKind != UpdateAllClientKind.web) {
    items.add(
      UpdateAllDisplayItem(
        kind: 'client',
        title: _nativeClientTitle(clientKind),
        fromVersion: ownClientVersion,
        toVersion: clientReleaseLabel(clientForPlan),
        size: clientForPlan.size,
        detail: _nativeClientFollowUpNote(clientKind),
      ),
    );
  }
  return items;
}

/// 頁首「全部更新」卡片的呈現階段。
enum UpdateAllDisplayPhase {
  hidden,
  available,
  running,
  actionRequired,
  succeeded,
  partial,
  confirmationChanged,
  failed,
  cancelled,
  expired,
  upToDate,
}

/// 頁首卡片與確認卡中的單一更新項目檢視。
class UpdateAllDisplayItem {
  const UpdateAllDisplayItem({
    required this.kind,
    required this.title,
    required this.fromVersion,
    required this.toVersion,
    this.size = 0,
    this.state = UpdateAllItemState.pending,
    this.percent,
    this.detail,
    this.error,
    this.code,
    this.channelSwitch = false,
    this.bundled = false,
  });

  /// `'core'`、`'web'` 或 `'client'`。
  final String kind;
  final String title;
  final String fromVersion;
  final String toVersion;
  final int size;
  final UpdateAllItemState state;
  final int? percent;
  final String? detail;
  final String? error;
  final String? code;
  final bool channelSwitch;
  final bool bundled;
}

/// 側欄單槽提示的種類。
enum UpdateAllSidebarKind { none, running, reconnecting, failed, confirmationChanged, available, promptReload }

/// 由純函式算出、供「版本与更新」頁首卡片與側欄共用的完整畫面狀態。
class UpdateAllViewState {
  const UpdateAllViewState({
    required this.supported,
    required this.readOnly,
    required this.phase,
    required this.items,
    this.plan,
    this.run,
    this.clientForPlan,
    this.headline = '',
    this.detail,
    this.reconnecting = false,
    this.reconnectingSeconds = 0,
    this.showSlowReconnectHint = false,
    this.canCancel = false,
    this.canRetry = false,
    this.followUpPhase = UpdateAllFollowUpPhase.idle,
    this.followUpError,
    this.sidebarKind = UpdateAllSidebarKind.none,
    this.sidebarText,
    this.sidebarActionLabel,
  });

  static const hidden = UpdateAllViewState(
    supported: false,
    readOnly: false,
    phase: UpdateAllDisplayPhase.hidden,
    items: [],
  );

  /// 目前後端與連線是否支援「全部更新」；為 false 時介面應完全退回原本的分步更新。
  final bool supported;

  /// 經中轉查看正在進行中的 `run`：僅展示進度，不提供操作按鈕。
  final bool readOnly;
  final UpdateAllDisplayPhase phase;
  final List<UpdateAllDisplayItem> items;
  final UpdateAllPlan? plan;
  final UpdateAllRun? run;
  final ClientRelease? clientForPlan;
  final String headline;
  final String? detail;
  final bool reconnecting;
  final int reconnectingSeconds;

  /// 重連等待超過 60 秒時顯示補充說明與「重新检查连接」按鈕，不改成失敗。
  final bool showSlowReconnectHint;
  final bool canCancel;
  final bool canRetry;
  final UpdateAllFollowUpPhase followUpPhase;
  final String? followUpError;
  final UpdateAllSidebarKind sidebarKind;
  final String? sidebarText;
  final String? sidebarActionLabel;

  bool get visible => phase != UpdateAllDisplayPhase.hidden;
  bool get hasServerPlan => plan != null && plan!.hasAny;
  bool get isClientOnlyPlan => !hasServerPlan && clientForPlan != null;
  bool get locksManualActions => phase == UpdateAllDisplayPhase.running;
}

/// 等待重新連線超過 60 秒才顯示補充說明與檢查連線按鈕（不判失敗）。
const updateAllSlowReconnectThresholdSeconds = 60;

/// 依 `run.step` 產生步驟說明文字（簡體中文書面語）。
String updateAllStepText(UpdateAllStep step) => switch (step) {
  UpdateAllStep.check => '正在检查更新版本…',
  UpdateAllStep.download => '正在下载并校验更新包…',
  UpdateAllStep.applyCore => '正在应用执行内核…',
  UpdateAllStep.waitCore => '正在等待执行内核重启并确认版本…',
  UpdateAllStep.applyWeb => '正在应用网页客户端…',
  UpdateAllStep.done => '更新步骤已结束',
};

/// 依協議第 4 節產生結束狀態的標題文字。
String updateAllResultHeadline(UpdateAllRun run) {
  if (run.isConfirmationChanged) return '更新条件已变化，请重新确认';
  if (run.core?.code == 'core_rolled_back' || run.code == 'core_rolled_back') {
    final from = run.core?.from ?? '';
    return from.isNotEmpty ? '新版本未能启动，已恢复到 $from' : '新版本未能启动，已恢复到上一版本';
  }
  return switch (run.state) {
    UpdateAllRunState.succeeded => '更新完成',
    UpdateAllRunState.upToDate => '当前已是最新版本',
    UpdateAllRunState.cancelled => '已取消本次更新',
    UpdateAllRunState.expired => '更新已超时取消',
    UpdateAllRunState.partial =>
      run.core?.state == UpdateAllItemState.succeeded && run.web?.state == UpdateAllItemState.failed
          ? '执行内核已更新，网页客户端更新失败'
          : run.web?.state == UpdateAllItemState.succeeded && run.core?.state == UpdateAllItemState.failed
          ? '网页客户端已更新，执行内核更新失败'
          : '部分项目更新失败',
    UpdateAllRunState.failed => '更新失败',
    UpdateAllRunState.running => updateAllStepText(run.step),
  };
}

String? _firstErrorOf(UpdateAllRun run) {
  if (run.error != null && run.error!.trim().isNotEmpty) return run.error!.trim();
  if (run.core?.error != null && run.core!.error!.trim().isNotEmpty) return run.core!.error!.trim();
  if (run.web?.error != null && run.web!.error!.trim().isNotEmpty) return run.web!.error!.trim();
  return null;
}

String _nativeClientTitle(UpdateAllClientKind kind) => switch (kind) {
  UpdateAllClientKind.desktopSelfUpdate => '桌面客户端',
  UpdateAllClientKind.android => 'Android 客户端',
  UpdateAllClientKind.ios => 'iOS 客户端',
  UpdateAllClientKind.web => '网页客户端',
  UpdateAllClientKind.other => '客户端',
};

String _nativeClientFollowUpNote(UpdateAllClientKind kind) => switch (kind) {
  UpdateAllClientKind.desktopSelfUpdate => '客户端将自动重新启动',
  UpdateAllClientKind.android => '下载后由系统确认安装',
  UpdateAllClientKind.ios => '完成后前往签名工具或安装包更新',
  _ => '',
};

bool _hasActiveFollowUp(UpdateAllFollowUpPhase phase) =>
    phase == UpdateAllFollowUpPhase.downloading ||
    phase == UpdateAllFollowUpPhase.staging ||
    phase == UpdateAllFollowUpPhase.restarting ||
    phase == UpdateAllFollowUpPhase.promptReload ||
    phase == UpdateAllFollowUpPhase.openIos ||
    phase == UpdateAllFollowUpPhase.manualAndroid ||
    phase == UpdateAllFollowUpPhase.androidPermissionRequired ||
    phase == UpdateAllFollowUpPhase.failed ||
    phase == UpdateAllFollowUpPhase.incompatibleSkipped;

/// 純函式：由 `capabilities.updateAll`、`summary.all`、本機客戶端更新提案、收起紀錄與連線狀態算出頁首卡片與側欄提示狀態。
UpdateAllViewState resolveUpdateAllView({
  required bool capabilitySupported,
  required UpdateAllSummary? serverAll,
  required UpdateAllClientKind clientKind,
  required String ownClientVersion,
  ClientRelease? clientForPlan,
  required bool connected,
  int? disconnectedSinceMs,
  required int nowMs,
  UpdateAllFollowUpPhase followUpPhase = UpdateAllFollowUpPhase.idle,
  String? followUpError,
  bool isViewingOtherTarget = false,
  String? dismissedRunId,
}) {
  if (!capabilitySupported || serverAll == null || isViewingOtherTarget) {
    return UpdateAllViewState.hidden;
  }

  final run = serverAll.run;
  final readOnly = !serverAll.supported;
  // 不支援且沒有正在進行中的 run：介面與現在完全相同。
  if (readOnly && (run == null || !run.isRunning)) {
    return UpdateAllViewState.hidden;
  }

  final hasNewAvailable = (serverAll.plan?.hasAny ?? false) || clientForPlan != null;

  // 1. 進行中（含重啟斷線重連中，超過 60 秒僅補說明，絕不改成失敗）。
  if (run != null && run.isRunning) {
    final reconnecting = !connected || (disconnectedSinceMs != null && run.step.expectsRestart);
    final reconnectingSeconds = reconnecting && disconnectedSinceMs != null
        ? ((nowMs - disconnectedSinceMs) ~/ 1000).clamp(0, 86400)
        : 0;
    final showSlowHint = reconnecting && reconnectingSeconds >= updateAllSlowReconnectThresholdSeconds;
    final items = _buildRunItems(
      run: run,
      clientKind: clientKind,
      ownClientVersion: ownClientVersion,
      clientForPlan: clientForPlan,
      followUpPhase: followUpPhase,
      followUpError: followUpError,
    );
    final headline = reconnecting ? '执行内核正在重启，正在等待重新连接…' : updateAllStepText(run.step);
    final detail = showSlowHint
        ? '已等待 $reconnectingSeconds 秒。更新最长可能需要 20 分钟，请继续等待；重新连接后将显示实际结果。'
        : reconnecting && reconnectingSeconds > 0
        ? '已等待 $reconnectingSeconds 秒，重连后将自动继续。'
        : null;
    final sidebarText = reconnecting
        ? (reconnectingSeconds > 0 ? '正在等待重新连接（${reconnectingSeconds}s）' : '执行内核正在重启…')
        : updateAllStepText(run.step);
    return UpdateAllViewState(
      supported: serverAll.supported,
      readOnly: readOnly,
      phase: UpdateAllDisplayPhase.running,
      items: items,
      plan: serverAll.plan,
      run: run,
      clientForPlan: clientForPlan,
      headline: headline,
      detail: detail,
      reconnecting: reconnecting,
      reconnectingSeconds: reconnectingSeconds,
      showSlowReconnectHint: showSlowHint,
      canCancel: !readOnly && run.cancellable && !reconnecting,
      followUpPhase: followUpPhase,
      followUpError: followUpError,
      sidebarKind: reconnecting ? UpdateAllSidebarKind.reconnecting : UpdateAllSidebarKind.running,
      sidebarText: sidebarText,
      sidebarActionLabel: '查看',
    );
  }

  // 2. 用戶端正在等待手動刷新（網頁端有未送出輸入或上傳中）。
  if (followUpPhase == UpdateAllFollowUpPhase.promptReload) {
    return UpdateAllViewState(
      supported: serverAll.supported,
      readOnly: false,
      phase: UpdateAllDisplayPhase.succeeded,
      items: run == null
          ? const []
          : _buildRunItems(
              run: run,
              clientKind: clientKind,
              ownClientVersion: ownClientVersion,
              clientForPlan: clientForPlan,
              followUpPhase: followUpPhase,
              followUpError: followUpError,
            ),
      plan: serverAll.plan,
      run: run,
      headline: '更新完成，请刷新页面以应用新版本',
      detail: '检测到输入框中有尚未发送的内容或正在上传文件，已暂停自动刷新。',
      followUpPhase: followUpPhase,
      sidebarKind: UpdateAllSidebarKind.promptReload,
      sidebarText: '更新完成，点击刷新页面',
      sidebarActionLabel: '刷新页面',
    );
  }

  // 3. 已結束的 run（後端保留 7 天）：須優先讓位給更新的版本與收起紀錄，避免 7 天內遮蔽新版本或收不掉。
  if (run != null && run.isTerminal) {
    final isDismissed = dismissedRunId != null && dismissedRunId == run.id;

    // 3a. succeeded / cancelled / upToDate：
    // 只要目前 plan 有項目或有可更新的用戶端（且非正在接續客戶端更新），一律優先顯示可更新。
    if (run.state == UpdateAllRunState.succeeded ||
        run.state == UpdateAllRunState.cancelled ||
        run.state == UpdateAllRunState.upToDate) {
      if (hasNewAvailable && !_hasActiveFollowUp(followUpPhase)) {
        return _buildAvailableState(
          serverAll: serverAll,
          clientKind: clientKind,
          ownClientVersion: ownClientVersion,
          clientForPlan: clientForPlan,
          followUpPhase: followUpPhase,
          followUpError: followUpError,
        );
      }
      if (isDismissed && !_hasActiveFollowUp(followUpPhase)) {
        return UpdateAllViewState.hidden;
      }
      if (run.state == UpdateAllRunState.succeeded) {
        final withinRetention = run.updatedAt == 0 || (nowMs - run.updatedAt) <= updateAllSucceededRetentionMs;
        if (!withinRetention && !_hasActiveFollowUp(followUpPhase)) {
          return UpdateAllViewState.hidden;
        }
        final runItems = _buildRunItems(
          run: run,
          clientKind: clientKind,
          ownClientVersion: ownClientVersion,
          clientForPlan: clientForPlan,
          followUpPhase: followUpPhase,
          followUpError: followUpError,
        );
        if (followUpPhase == UpdateAllFollowUpPhase.downloading ||
            followUpPhase == UpdateAllFollowUpPhase.staging ||
            followUpPhase == UpdateAllFollowUpPhase.restarting) {
          final headline = switch (followUpPhase) {
            UpdateAllFollowUpPhase.restarting => '正在重启以完成客户端更新…',
            UpdateAllFollowUpPhase.staging => '正在准备安装客户端…',
            _ => '正在下载客户端更新…',
          };
          return UpdateAllViewState(
            supported: serverAll.supported,
            readOnly: readOnly,
            phase: UpdateAllDisplayPhase.running,
            items: runItems,
            plan: serverAll.plan,
            run: run,
            clientForPlan: clientForPlan,
            headline: headline,
            followUpPhase: followUpPhase,
            followUpError: followUpError,
          );
        }
        if (followUpPhase == UpdateAllFollowUpPhase.androidPermissionRequired) {
          return UpdateAllViewState(
            supported: serverAll.supported,
            readOnly: readOnly,
            phase: UpdateAllDisplayPhase.actionRequired,
            items: runItems,
            plan: serverAll.plan,
            run: run,
            clientForPlan: clientForPlan,
            headline: '等待允许安装客户端',
            detail: '请在系统设置中允许安装未知应用，然后返回继续安装',
            followUpPhase: followUpPhase,
            followUpError: followUpError,
          );
        }
        if (followUpPhase == UpdateAllFollowUpPhase.failed) {
          return UpdateAllViewState(
            supported: serverAll.supported,
            readOnly: readOnly,
            phase: UpdateAllDisplayPhase.partial,
            items: runItems,
            plan: serverAll.plan,
            run: run,
            clientForPlan: clientForPlan,
            headline: run.core?.state == UpdateAllItemState.succeeded ? '执行内核已更新，客户端更新失败' : '客户端更新失败',
            detail: followUpError,
            followUpPhase: followUpPhase,
            followUpError: followUpError,
          );
        }
        return UpdateAllViewState(
          supported: serverAll.supported,
          readOnly: readOnly,
          phase: UpdateAllDisplayPhase.succeeded,
          items: runItems,
          plan: serverAll.plan,
          run: run,
          clientForPlan: clientForPlan,
          headline: updateAllResultHeadline(run),
          detail: followUpPhase == UpdateAllFollowUpPhase.manualAndroid ? '请在客户端分页下载安装包' : null,
          followUpPhase: followUpPhase,
          followUpError: followUpError,
        );
      }
      // cancelled / upToDate 且沒有可更新項目時不佔版面。
      return UpdateAllViewState.hidden;
    }

    // 3b. partial / failed / expired / confirmation_changed：
    // 若目前 plan 已有與該次 run 不同的更新目標版本，改顯示可更新；相同版本時照收起紀錄決定是否呈現。
    if (updateAllPlanDiffersFromRun(serverAll.plan, run)) {
      return _buildAvailableState(
        serverAll: serverAll,
        clientKind: clientKind,
        ownClientVersion: ownClientVersion,
        clientForPlan: clientForPlan,
        followUpPhase: followUpPhase,
        followUpError: followUpError,
      );
    }
    if (isDismissed) {
      return UpdateAllViewState.hidden;
    }

    final items = _buildRunItems(
      run: run,
      clientKind: clientKind,
      ownClientVersion: ownClientVersion,
      clientForPlan: clientForPlan,
      followUpPhase: followUpPhase,
      followUpError: followUpError,
    );
    final headline = updateAllResultHeadline(run);
    final err = _firstErrorOf(run);
    if (run.isConfirmationChanged) {
      return UpdateAllViewState(
        supported: serverAll.supported,
        readOnly: readOnly,
        phase: UpdateAllDisplayPhase.confirmationChanged,
        items: items,
        plan: serverAll.plan,
        run: run,
        clientForPlan: clientForPlan,
        headline: headline,
        detail: err ?? '执行条件发生变化，已下载的更新包已保留，请重新确认后继续。',
        canRetry: !readOnly && hasNewAvailable,
        followUpPhase: followUpPhase,
        followUpError: followUpError,
        sidebarKind: UpdateAllSidebarKind.confirmationChanged,
        sidebarText: '更新条件已变化，需重新确认',
        sidebarActionLabel: '查看',
      );
    }

    final phase = switch (run.state) {
      UpdateAllRunState.partial => UpdateAllDisplayPhase.partial,
      UpdateAllRunState.expired => UpdateAllDisplayPhase.expired,
      _ => UpdateAllDisplayPhase.failed,
    };
    return UpdateAllViewState(
      supported: serverAll.supported,
      readOnly: readOnly,
      phase: phase,
      items: items,
      plan: serverAll.plan,
      run: run,
      clientForPlan: clientForPlan,
      headline: headline,
      detail: err,
      canRetry: !readOnly && hasNewAvailable,
      followUpPhase: followUpPhase,
      followUpError: followUpError,
      sidebarKind: UpdateAllSidebarKind.failed,
      sidebarText: headline,
      sidebarActionLabel: '查看',
    );
  }

  // 4. 沒有後端 run，但客戶端自身正在接續（例如僅更新原生客戶端）。
  if (_hasActiveFollowUp(followUpPhase)) {
    final isPermission = followUpPhase == UpdateAllFollowUpPhase.androidPermissionRequired;
    final phase = switch (followUpPhase) {
      UpdateAllFollowUpPhase.failed => UpdateAllDisplayPhase.failed,
      UpdateAllFollowUpPhase.androidPermissionRequired => UpdateAllDisplayPhase.actionRequired,
      _ => UpdateAllDisplayPhase.running,
    };
    final headline = switch (followUpPhase) {
      UpdateAllFollowUpPhase.failed => '客户端更新失败',
      UpdateAllFollowUpPhase.androidPermissionRequired => '等待允许安装客户端',
      UpdateAllFollowUpPhase.staging => '正在准备安装客户端…',
      _ => '正在更新客户端…',
    };
    return UpdateAllViewState(
      supported: serverAll.supported,
      readOnly: false,
      phase: phase,
      items: [
        UpdateAllDisplayItem(
          kind: 'client',
          title: _nativeClientTitle(clientKind),
          fromVersion: ownClientVersion,
          toVersion: clientForPlan == null ? '' : clientReleaseLabel(clientForPlan),
          state: _followUpItemState(followUpPhase),
          detail: _followUpItemDetail(followUpPhase, clientKind),
          error: followUpError,
        ),
      ],
      plan: serverAll.plan,
      clientForPlan: clientForPlan,
      headline: headline,
      detail: isPermission ? '请在系统设置中允许安装未知应用，然后返回继续安装' : followUpError,
      followUpPhase: followUpPhase,
      followUpError: followUpError,
    );
  }

  // 5. 可更新狀態（核心、網頁版、本端原生用戶端任一項或多項可更新）。
  if (hasNewAvailable) {
    return _buildAvailableState(
      serverAll: serverAll,
      clientKind: clientKind,
      ownClientVersion: ownClientVersion,
      clientForPlan: clientForPlan,
      followUpPhase: followUpPhase,
      followUpError: followUpError,
    );
  }

  return UpdateAllViewState.hidden;
}

UpdateAllViewState _buildAvailableState({
  required UpdateAllSummary serverAll,
  required UpdateAllClientKind clientKind,
  required String ownClientVersion,
  required ClientRelease? clientForPlan,
  required UpdateAllFollowUpPhase followUpPhase,
  required String? followUpError,
}) {
  final items = buildUpdateAllConfirmItems(
    plan: serverAll.plan,
    clientKind: clientKind,
    ownClientVersion: ownClientVersion,
    clientForPlan: clientForPlan,
  );
  final count = items.length;
  final headline = count == 1 ? '${items.first.title}有新版本 ${items.first.toVersion}' : '当前服务器有 $count 项可更新';
  final sidebarText = count == 1 ? '${items.first.title} ${items.first.toVersion} 可更新' : '有 $count 项可更新';

  return UpdateAllViewState(
    supported: true,
    readOnly: false,
    phase: UpdateAllDisplayPhase.available,
    items: items,
    plan: serverAll.plan,
    run: serverAll.run,
    clientForPlan: clientForPlan,
    headline: headline,
    followUpPhase: followUpPhase,
    followUpError: followUpError,
    sidebarKind: UpdateAllSidebarKind.available,
    sidebarText: sidebarText,
    sidebarActionLabel: '全部更新',
  );
}

UpdateAllItemState _followUpItemState(UpdateAllFollowUpPhase phase) => switch (phase) {
  UpdateAllFollowUpPhase.preDownloading || UpdateAllFollowUpPhase.downloading => UpdateAllItemState.downloading,
  UpdateAllFollowUpPhase.waitingForRun => UpdateAllItemState.pending,
  UpdateAllFollowUpPhase.staging || UpdateAllFollowUpPhase.restarting => UpdateAllItemState.applying,
  UpdateAllFollowUpPhase.openIos ||
  UpdateAllFollowUpPhase.manualAndroid ||
  UpdateAllFollowUpPhase.androidPermissionRequired => UpdateAllItemState.ready,
  UpdateAllFollowUpPhase.done => UpdateAllItemState.succeeded,
  UpdateAllFollowUpPhase.failed => UpdateAllItemState.failed,
  UpdateAllFollowUpPhase.incompatibleSkipped => UpdateAllItemState.skipped,
  _ => UpdateAllItemState.pending,
};

String? _followUpItemDetail(UpdateAllFollowUpPhase phase, UpdateAllClientKind clientKind) => switch (phase) {
  UpdateAllFollowUpPhase.preDownloading => '正在提前下载客户端更新包…',
  UpdateAllFollowUpPhase.waitingForRun => '等待执行内核更新完成后继续',
  UpdateAllFollowUpPhase.downloading => '正在下载客户端更新包…',
  UpdateAllFollowUpPhase.staging => '正在准备安装客户端…',
  UpdateAllFollowUpPhase.restarting => '正在替换并重启客户端…',
  UpdateAllFollowUpPhase.openIos => '请在下方 iOS 更新方式完成更新',
  UpdateAllFollowUpPhase.manualAndroid => '请在客户端分页下载安装包',
  UpdateAllFollowUpPhase.androidPermissionRequired => '请在系统设置中允许安装未知应用，然后返回继续安装',
  UpdateAllFollowUpPhase.done => '客户端更新已完成',
  UpdateAllFollowUpPhase.failed => null,
  UpdateAllFollowUpPhase.incompatibleSkipped => '当前执行内核版本暂不兼容新版客户端，已跳过客户端更新',
  _ => _nativeClientFollowUpNote(clientKind),
};

List<UpdateAllDisplayItem> _buildRunItems({
  required UpdateAllRun run,
  required UpdateAllClientKind clientKind,
  required String ownClientVersion,
  required ClientRelease? clientForPlan,
  required UpdateAllFollowUpPhase followUpPhase,
  required String? followUpError,
}) {
  final items = <UpdateAllDisplayItem>[];
  if (run.core case final core?) {
    items.add(
      UpdateAllDisplayItem(
        kind: 'core',
        title: '执行内核',
        fromVersion: core.from,
        toVersion: core.to,
        state: core.state,
        percent: core.percent,
        code: core.code,
        error: core.error,
      ),
    );
  }
  if (run.web case final web?) {
    items.add(
      UpdateAllDisplayItem(
        kind: 'web',
        title: '网页客户端',
        fromVersion: web.from,
        toVersion: web.to,
        state: web.state,
        percent: web.percent,
        code: web.code,
        error: web.error,
      ),
    );
  }
  if (clientKind != UpdateAllClientKind.web &&
      (clientForPlan != null || followUpPhase != UpdateAllFollowUpPhase.idle)) {
    items.add(
      UpdateAllDisplayItem(
        kind: 'client',
        title: _nativeClientTitle(clientKind),
        fromVersion: ownClientVersion,
        toVersion: clientForPlan == null ? '' : clientReleaseLabel(clientForPlan),
        state: _followUpItemState(followUpPhase),
        detail: _followUpItemDetail(followUpPhase, clientKind),
        error: followUpError,
      ),
    );
  }
  return items;
}
