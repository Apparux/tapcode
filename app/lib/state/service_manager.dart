// 服務管理的操作權限屬於一個目標。切換目標、撤銷直連或改成中轉時，不能沿用先前的確認。
import 'dart:math' as math;

import '../api/address.dart' show isDirectCoreApiBase, isSameWebOrigin, webCoreOriginApi;
import '../api/api.dart';
import '../logic/backend_info.dart';
import '../logic/update.dart';
import '../platform/local_service.dart';
import '../platform/platform.dart' show isWebApp, pageUri;

enum ServiceAction {
  status,
  install,
  update,
  start,
  restart,
  stop,
  uninstall,
  login,
  migrate,
  configureListen,
  channel,
  devEnv,
  check,
  download,
  apply,
  rollback,
}

enum ServicePhase { absent, stopped, running }

/// 服務管理結構化錯誤碼（對齊後端 `server/src/update/lifecycle.rs`）：用於分流處理，不依賴錯誤文字比對。
class ServiceErrorCode {
  static const backendMismatch = 'backend_mismatch';
  static const backendUnverified = 'backend_unverified';
  static const notSent = 'not_sent';
  static const invalidRequest = 'invalid_request';
  static const directConnectionRequired = 'direct_connection_required';
  static const serviceActionUnavailable = 'service_action_unavailable';
  static const serviceBusy = 'service_busy';
  static const confirmationChanged = 'confirmation_changed';
  static const confirmationLimit = 'confirmation_limit';
  static const serviceJobUnavailable = 'service_job_unavailable';
}

/// 判斷停止／卸載提交失敗是否屬於「確定未執行」：
/// - 送出 POST 前即失敗（`not_sent`）、Core 回傳的 4xx（排除 408 逾時）或帶結構化 code 的 503（如 `service_job_unavailable`）視為確定未執行；
/// - 網路斷線（0）、逾時（408）、反代錯誤（502／504）、無 code 的 5xx 與 2xx 本文損壞一律視為結果不明。
bool isLifecycleSubmitDefiniteFailure(Object failure) {
  if (failure is! ApiError) return false;
  if (failure.code == ServiceErrorCode.notSent) return true;
  if (failure.status >= 400 && failure.status < 500 && failure.status != 408) return true;
  if (failure.status == 503 && (failure.code?.isNotEmpty ?? false)) return true;
  return false;
}

/// 判斷錯誤是否屬於執行內核身分核對失敗。
bool isServiceIdentityMismatch(Object failure) =>
    failure is ApiError &&
    (failure.code == ServiceErrorCode.backendMismatch || failure.code == ServiceErrorCode.backendUnverified);

/// 計算停止／卸載提交紀錄與側欄鎖定共用的本機儲存鍵：
/// 網頁版對同源 Core 統一採用啟動頁面的同源 API base（含部署子路徑），確保設定頁與側欄讀寫同一個鍵。
String? serviceLifecycleStorageKeyForApi(
  Api api, {
  required String? backendId,
  bool? webAppOverride,
  Uri? pageUriOverride,
}) {
  if (backendId == null || backendId.isEmpty) return null;
  final web = webAppOverride ?? isWebApp;
  if (web) {
    final uri = pageUriOverride ?? pageUri;
    final resolved = uri == null ? null : webCoreOriginApi(uri);
    if (resolved != null && isSameWebOrigin(api.address, resolved.origin)) {
      return '${resolved.origin}${resolved.base}|$backendId';
    }
  }
  return '${api.address}${api.base}|$backendId';
}

/// 執行內核停止／卸載前的影響評估（`GET /api/v1/system/service/impact?action=stop|uninstall`）。
class ServiceImpact {
  const ServiceImpact({
    required this.backendId,
    required this.instance,
    required this.action,
    required this.runningSessions,
    required this.heldSessions,
    required this.unheldSessions,
    required this.retainData,
    required this.confirmationId,
    required this.expiresAt,
    this.startCommand = '',
  });

  factory ServiceImpact.fromJson(Map<String, dynamic> json) {
    int? readNonNegativeInt(String key) {
      final value = json[key];
      if (value is! num) return null;
      final n = value.toInt();
      return n < 0 ? null : n;
    }

    return ServiceImpact(
      backendId: json['backendId'] is String ? (json['backendId'] as String).trim() : '',
      instance: json['instance'] is String ? (json['instance'] as String).trim() : '',
      action: json['action'] is String ? (json['action'] as String).trim() : '',
      runningSessions: readNonNegativeInt('runningSessions'),
      heldSessions: readNonNegativeInt('heldSessions'),
      unheldSessions: readNonNegativeInt('unheldSessions'),
      retainData: json['retainData'] is bool ? json['retainData'] as bool : null,
      confirmationId: json['confirmationId'] is String ? (json['confirmationId'] as String).trim() : '',
      expiresAt: readNonNegativeInt('expiresAt') ?? 0,
      // 停止復原啟動命令照後端原樣保存（系統級時會帶 sudo）。
      startCommand: json['startCommand'] is String ? json['startCommand'] as String : '',
    );
  }

  final String backendId;
  final String instance;
  final String action;

  /// 會話數缺少時為 null（設計契約：無法取得時顯示「无法确认会话数量」，不可當成 0）。
  final int? runningSessions;
  final int? heldSessions;
  final int? unheldSessions;
  final bool? retainData;
  final String confirmationId;

  /// 短效確認碼的過期時刻（Unix 毫秒，由後端設定為 90 秒後）。
  final int expiresAt;

  /// 後端提供的停止後啟動命令（原樣，系統級時含 `sudo `）；舊後端未提供時為空字串。
  final String startCommand;

  /// 本次操作將會直接結束的執行中會話數量；會話數未知時為 null。
  int? get endingSessions => action == 'uninstall' ? runningSessions : unheldSessions;

  /// 是否具備完整會話數量資訊。
  bool get hasSessionCounts => action == 'uninstall'
      ? runningSessions != null
      : (runningSessions != null && heldSessions != null && unheldSessions != null);
}

/// 停止／卸載非同步交付收據（HTTP 202：`{operationId, state, action, recovery, unit, startCommand, statusCommand, journalCommand, receiptCommand}`）。
/// 202 的 `state` 可能為 `accepted`（首次受理或重送遇到 ready）、`running` 或 `completed`（同 `requestId` 重送回報實況）；
/// 三者皆只表示已受理，不表示可免去 SSH 確認。
class ServiceOperationReceipt {
  const ServiceOperationReceipt({
    required this.operationId,
    required this.state,
    required this.action,
    required this.recovery,
    this.unit = '',
    this.startCommand = '',
    this.statusCommand = '',
    this.journalCommand = '',
    this.receiptCommand = '',
  });

  static const acceptedStates = {'accepted', 'running', 'completed'};

  factory ServiceOperationReceipt.fromJson(Map<String, dynamic> json) => ServiceOperationReceipt(
    operationId: json['operationId'] is String ? (json['operationId'] as String).trim() : '',
    state: json['state'] is String ? (json['state'] as String).trim() : '',
    action: json['action'] is String ? (json['action'] as String).trim() : '',
    recovery: json['recovery'] is String ? (json['recovery'] as String).trim() : 'ssh',
    unit: json['unit'] is String ? (json['unit'] as String).trim() : '',
    // 命令照後端回傳原樣保存，不自行拼裝或改寫。
    startCommand: json['startCommand'] is String ? json['startCommand'] as String : '',
    statusCommand: json['statusCommand'] is String ? json['statusCommand'] as String : '',
    journalCommand: json['journalCommand'] is String ? json['journalCommand'] as String : '',
    receiptCommand: json['receiptCommand'] is String ? json['receiptCommand'] as String : '',
  );

  final String operationId;
  final String state;
  final String action;
  final String recovery;
  final String unit;
  final String startCommand;
  final String statusCommand;
  final String journalCommand;
  final String receiptCommand;

  /// 是否為後端定義的 202 已受理狀態（`accepted`、`running`、`completed`）。
  bool get isAcceptedState => acceptedStates.contains(state);
}

enum LifecycleSubmitOutcome { submitting, accepted, responseLost }

/// 頁面在送出停止／卸載前記下的目標與復原指示，避免送出後斷線或切換頁面失去操作依據。
class ServiceLifecycleRecord {
  const ServiceLifecycleRecord({
    required this.action,
    required this.targetLabel,
    required this.backendId,
    required this.instance,
    required this.requestId,
    required this.outcome,
    this.operationId,
    this.receiptState,
    this.unit,
    this.startCommand,
    this.statusCommand,
    this.journalCommand,
    this.receiptCommand,
    this.systemScope = false,
    this.bootedAtBefore,
    this.confirmationId,
    this.restoredUnknown = false,
  });

  static String? _nonEmptyString(Object? value) => value is String && value.isNotEmpty ? value : null;

  static ServiceLifecycleRecord? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final actionName = raw['action'];
    final action = switch (actionName) {
      'stop' => ServiceAction.stop,
      'uninstall' => ServiceAction.uninstall,
      _ => null,
    };
    final instance = raw['instance'];
    final requestId = raw['requestId'];
    final outcomeName = raw['outcome'];
    if (action == null || instance is! String || instance.isEmpty || requestId is! String || requestId.isEmpty) {
      return null;
    }
    // 只有已收到 202（accepted）的紀錄保留為已提交並鎖定維護；其餘未收到 202 的本機殘留紀錄還原為「結果未知」且不長期上鎖。
    final accepted = outcomeName == 'accepted';
    return ServiceLifecycleRecord(
      action: action,
      targetLabel: _nonEmptyString(raw['targetLabel']) ?? '当前执行内核',
      backendId: raw['backendId'] is String ? raw['backendId'] as String : '',
      instance: instance,
      requestId: requestId,
      outcome: accepted ? LifecycleSubmitOutcome.accepted : LifecycleSubmitOutcome.responseLost,
      operationId: _nonEmptyString(raw['operationId']),
      receiptState: _nonEmptyString(raw['receiptState']),
      unit: _nonEmptyString(raw['unit']),
      startCommand: _nonEmptyString(raw['startCommand']),
      statusCommand: _nonEmptyString(raw['statusCommand']),
      journalCommand: _nonEmptyString(raw['journalCommand']),
      receiptCommand: _nonEmptyString(raw['receiptCommand']),
      systemScope: raw['systemScope'] == true,
      bootedAtBefore: raw['bootedAtBefore'] is num ? (raw['bootedAtBefore'] as num).toInt() : null,
      restoredUnknown: !accepted,
    );
  }

  final ServiceAction action;
  final String targetLabel;
  final String backendId;
  final String instance;
  final String requestId;
  final LifecycleSubmitOutcome outcome;
  final String? operationId;

  /// 後端 202 收據回報的實際狀態：`accepted`、`running` 或 `completed`；僅用於區分提示文案，絕不宣稱已完成。
  final String? receiptState;

  /// 後端 202 回傳的後台任務名稱與原樣 SSH 命令（啟動命令與三條查詢命令）。
  final String? unit;
  final String? startCommand;
  final String? statusCommand;
  final String? journalCommand;
  final String? receiptCommand;

  /// 是否屬於系統級部署（`/info.user.root == true` 或後端回傳命令帶 `sudo `）；用於舊後端缺 `startCommand` 時決定備用 systemd 命令是否帶 `sudo `。
  final bool systemScope;

  final int? bootedAtBefore;

  /// 僅保存於當次頁面記憶體，用於結果不明時沿用同一 requestId 重試去重；不寫入本機儲存。
  final String? confirmationId;

  /// 從本機讀回且先前未收到 202 的紀錄：顯示「结果未知」並提供關閉，不鎖住其他維護操作超過必要範圍。
  final bool restoredUnknown;

  String get instanceName => instance;

  /// 是否為系統級部署（從 `/info` 或後端回傳命令的 `sudo ` 前綴推斷）。
  bool get isSystemScope =>
      systemScope ||
      (startCommand?.startsWith('sudo ') ?? false) ||
      (receiptCommand?.startsWith('sudo ') ?? false) ||
      (journalCommand?.startsWith('sudo ') ?? false) ||
      (statusCommand?.startsWith('sudo ') ?? false);

  /// 停止後恢復啟動的命令；後端提供 `startCommand` 時原樣顯示，否則退回對應作用域的 systemd 啟動命令。
  String get effectiveStartCommand => startCommand != null && startCommand!.isNotEmpty
      ? startCommand!
      : (isSystemScope ? 'sudo systemctl start $instance.service' : 'systemctl --user start $instance.service');

  bool get hasQueryCommands =>
      (statusCommand?.isNotEmpty ?? false) ||
      (journalCommand?.isNotEmpty ?? false) ||
      (receiptCommand?.isNotEmpty ?? false);

  /// 未收到 202 回應的停止紀錄卡提供對應作用域的 systemd 查看狀態命令（卸載不顯示）。
  String? get fallbackStopStatusCommand {
    if (action != ServiceAction.stop || hasQueryCommands) return null;
    return isSystemScope ? 'sudo systemctl status $instance.service' : 'systemctl --user status $instance.service';
  }

  /// 執行內核重新啟動或同 backendId 重裝（`bootedAt` 改變）後即視為已恢復，可清除舊提交紀錄。
  bool recoveredAt(int? currentBootedAt) =>
      outcome != LifecycleSubmitOutcome.submitting &&
      bootedAtBefore != null &&
      currentBootedAt != null &&
      currentBootedAt != bootedAtBefore;

  /// 停止或卸載後的復原說明（簡體中文書面語，不含字面反引號；命令由 UI 獨立等寬元件呈現）。
  String get recoveryInstruction => action == ServiceAction.stop ? '停止后请在服务器上执行以下命令重新启动：' : '卸载后请通过 SSH 重新运行安装脚本。';

  /// 依目前交付結果顯示的主要狀態說明（簡體中文書面語，不含字面反引號；202 絕不宣稱已停止或已卸載）。
  String get statusTitle {
    if (restoredUnknown) {
      return action == ServiceAction.stop ? '停止结果未知，请通过 SSH 确认结果' : '卸载结果未知，请通过 SSH 确认结果';
    }
    if (outcome == LifecycleSubmitOutcome.accepted && (receiptState == 'running' || receiptState == 'completed')) {
      return action == ServiceAction.stop ? '执行内核已开始处理停止请求，请通过 SSH 确认结果' : '执行内核已开始处理卸载请求，请通过 SSH 确认结果';
    }
    return switch ((action, outcome)) {
      (ServiceAction.stop, LifecycleSubmitOutcome.submitting) => '正在提交停止请求…',
      (ServiceAction.uninstall, LifecycleSubmitOutcome.submitting) => '正在提交卸载请求…',
      (ServiceAction.stop, LifecycleSubmitOutcome.accepted) => '已提交停止请求，请通过 SSH 确认结果',
      (ServiceAction.uninstall, LifecycleSubmitOutcome.accepted) => '已提交卸载请求，请通过 SSH 确认结果',
      (ServiceAction.stop, LifecycleSubmitOutcome.responseLost) => '停止请求已发送，但未收到响应，请通过 SSH 确认结果',
      (ServiceAction.uninstall, LifecycleSubmitOutcome.responseLost) => '卸载请求已发送，但未收到响应，请通过 SSH 确认结果',
      _ => '',
    };
  }

  Map<String, Object?> toJson() => {
    'action': action.name,
    'targetLabel': targetLabel,
    'backendId': backendId,
    'instance': instance,
    'requestId': requestId,
    'outcome': outcome.name,
    if (operationId != null && operationId!.isNotEmpty) 'operationId': operationId,
    if (receiptState != null && receiptState!.isNotEmpty) 'receiptState': receiptState,
    if (unit != null && unit!.isNotEmpty) 'unit': unit,
    if (startCommand != null && startCommand!.isNotEmpty) 'startCommand': startCommand,
    if (statusCommand != null && statusCommand!.isNotEmpty) 'statusCommand': statusCommand,
    if (journalCommand != null && journalCommand!.isNotEmpty) 'journalCommand': journalCommand,
    if (receiptCommand != null && receiptCommand!.isNotEmpty) 'receiptCommand': receiptCommand,
    if (isSystemScope) 'systemScope': true,
    if (bootedAtBefore != null) 'bootedAtBefore': bootedAtBefore,
  };

  ServiceLifecycleRecord withOutcome(
    LifecycleSubmitOutcome next, {
    ServiceOperationReceipt? receipt,
    String? operationId,
    int? bootedAtBefore,
    bool clearConfirmation = false,
  }) => ServiceLifecycleRecord(
    action: action,
    targetLabel: targetLabel,
    backendId: backendId,
    instance: instance,
    requestId: requestId,
    outcome: next,
    operationId: _nonEmptyString(receipt?.operationId) ?? operationId ?? this.operationId,
    receiptState: _nonEmptyString(receipt?.state) ?? receiptState,
    unit: _nonEmptyString(receipt?.unit) ?? unit,
    startCommand: _nonEmptyString(receipt?.startCommand) ?? startCommand,
    statusCommand: _nonEmptyString(receipt?.statusCommand) ?? statusCommand,
    journalCommand: _nonEmptyString(receipt?.journalCommand) ?? journalCommand,
    receiptCommand: _nonEmptyString(receipt?.receiptCommand) ?? receiptCommand,
    systemScope: isSystemScope,
    bootedAtBefore: bootedAtBefore ?? this.bootedAtBefore,
    confirmationId: clearConfirmation ? null : confirmationId,
    restoredUnknown: false,
  );
}

/// 產生冪等請求識別碼（供 POST `/system/service/stop|uninstall` 的 `requestId` 使用）。
String newLifecycleRequestId() {
  final random = _secureRandom();
  final buffer = StringBuffer('req-');
  for (var i = 0; i < 16; i++) {
    buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

math.Random _secureRandom() {
  try {
    return math.Random.secure();
  } catch (_) {
    return math.Random();
  }
}

class ServiceSnapshot {
  ServiceSnapshot({
    required this.phase,
    required Set<ServiceAction> actions,
    this.version = '',
    this.address = '',
    List<String> lanAddresses = const [],
    Map<String, String> lanInterfaces = const {},
    this.addressAvailable,
    this.credential,
    this.info,
    this.update,
    this.serviceMode,
    this.managedUninstall,
    this.note,
  }) : actions = Set.unmodifiable(actions),
       lanAddresses = List.unmodifiable(lanAddresses),
       lanInterfaces = Map.unmodifiable(lanInterfaces);

  final ServicePhase phase;
  final Set<ServiceAction> actions;
  final String version;
  final String address;

  /// Mac 本機原生助手列舉的私有 IPv4 清單；遠端目標固定為空。
  final List<String> lanAddresses;

  /// Mac 本機私有 IPv4 對應的網卡介面名稱（如 `en0`）；未提供或遠端目標為空。
  final Map<String, String> lanInterfaces;

  /// Mac 本機原生助手實測設定的監聽位址目前能否在本機綁定；未提供或遠端目標為 null。
  final bool? addressAvailable;
  final BackendInfo? info;
  final UpdateStatus? update;
  final String? serviceMode;

  /// 本機部署工具是否具備新卸載引擎（會移除部署設定）；未知或遠端目標為 null。
  final bool? managedUninstall;

  /// 本機的更新、遷移做完時部署腳本寫的遷移結果（[LocalServiceStatus.note]）；只在那一次操作的回應裡。
  final String? note;
  // 只有使用者明確選擇「连接本机服务」才會取得，不保存在管理狀態。
  final String? credential;

  bool allows(ServiceAction action) => actions.contains(action);
}

abstract class ServiceManager {
  ServiceManager({this.isCurrent});
  final bool Function()? isCurrent;
  ServiceSnapshot? _status;
  bool _busy = false;

  void _requireTarget() {
    if (isCurrent?.call() == false) throw const ApiError('管理目标已更改，请重新选择。', 409);
  }

  Future<ServiceSnapshot> read() async {
    _requireTarget();
    final status = await _read();
    _requireTarget();
    return _status = status;
  }

  Future<ServiceSnapshot> perform(
    ServiceAction action, {
    String? channel,
    String? address,
    bool? devEnabled,
    String? devRepo,
    String? devToken,
    bool clearDevToken = false,
  }) async {
    _requireTarget();
    if (action == ServiceAction.status) return read();
    if (_busy || _status?.allows(action) != true) throw const ApiError('当前目标不允许此操作。', 409);
    if (channel != null && !const {'preview', 'stable', 'dev'}.contains(channel)) {
      throw const ApiError('更新频道有误。', 400);
    }
    _busy = true;
    try {
      final status = await _perform(
        action,
        channel,
        address: address,
        devEnabled: devEnabled,
        devRepo: devRepo,
        devToken: devToken,
        clearDevToken: clearDevToken,
      );
      _requireTarget();
      if (action != ServiceAction.login) _status = status;
      return status;
    } finally {
      _busy = false;
    }
  }

  Future<ServiceSnapshot> _read();
  Future<ServiceSnapshot> _perform(
    ServiceAction action,
    String? channel, {
    String? address,
    bool? devEnabled,
    String? devRepo,
    String? devToken,
    bool clearDevToken = false,
  });
}

/// 本機執行內核（Mac 經平台通道、Windows 經部署腳本，見 lib/platform/local_service.dart）。
class LocalServiceManager extends ServiceManager {
  LocalServiceManager({this.service = const LocalService()});
  final LocalService service;

  ServiceSnapshot _snapshot(LocalServiceStatus s) => ServiceSnapshot(
    phase: !s.installed
        ? ServicePhase.absent
        : s.running
        ? ServicePhase.running
        : ServicePhase.stopped,
    version: s.version,
    address: s.address,
    lanAddresses: s.lanAddresses,
    lanInterfaces: s.lanInterfaces,
    addressAvailable: s.addressAvailable,
    credential: s.credential,
    serviceMode: s.serviceMode,
    managedUninstall: s.managedUninstall,
    note: s.note,
    actions: {
      if (!s.installed && s.canInstall) ServiceAction.install,
      if (s.installed) ...{
        ServiceAction.update,
        ServiceAction.uninstall,
        ServiceAction.configureListen,
        if (s.running) ...{ServiceAction.stop, ServiceAction.restart, ServiceAction.login} else ServiceAction.start,
        if (s.serviceMode == 'app' && s.canMigrate) ServiceAction.migrate,
      },
    },
  );

  @override
  Future<ServiceSnapshot> _read() async => _snapshot(await service.run(LocalServiceAction.status));

  @override
  Future<ServiceSnapshot> _perform(
    ServiceAction action,
    String? channel, {
    String? address,
    bool? devEnabled,
    String? devRepo,
    String? devToken,
    bool clearDevToken = false,
  }) async => _snapshot(
    await service.run(
      LocalServiceAction.values.byName(action.name),
      preview: channel == 'preview',
      channel: channel,
      address: address,
      devRepo: devRepo,
      devToken: devToken,
    ),
  );
}

class RemoteServiceManager extends ServiceManager {
  RemoteServiceManager(
    this.api, {
    required this.direct,
    this.allowRelayAdmin = false,
    this.backendId,
    this.allowLifecycle = false,
    this.restrictedLan = false,
    this.requireVerifiedBackendId = false,
    super.isCurrent,
  });

  final Api api;
  final bool direct;

  /// 當目標內核顯式開啟 `allow_relay_admin` 時，允許經單跳中轉執行版本更新與重啟（停止與卸載仍固定關閉）。
  final bool allowRelayAdmin;
  final String? backendId;

  /// 是否允許在後端宣告對應能力旗標時開放停止／卸載（僅網頁同源 Linux Core 啟用；iPhone 與遠端 Mac 固定為 false）。
  final bool allowLifecycle;

  /// 是否經由附近 LAN 限制入口連線（設計契約：LAN 一律不提供維運寫入）。
  final bool restrictedLan;

  /// 是否強制要求存在已驗證的 [backendId]（網頁同源管理若無法確認 backendId，不顯示管理選項）。
  final bool requireVerifiedBackendId;

  bool get _writable =>
      !restrictedLan &&
      ((direct && isDirectCoreApiBase(api.base)) || (!direct && allowRelayAdmin)) &&
      (!requireVerifiedBackendId || (backendId != null && backendId!.isNotEmpty));

  /// 最近一次經 `/info` 核對成功的執行內核資訊（供停止／卸載紀錄採用最新 `bootedAt`，避免頁面快照過期誤判已重開）。
  BackendInfo? _lastVerifiedInfo;
  BackendInfo? get lastVerifiedInfo => _lastVerifiedInfo;

  /// 外部可判斷此管理器是否允許任何維運寫入。
  bool get writable => _writable;

  Future<BackendInfo?> _verify() async {
    if (requireVerifiedBackendId && (backendId == null || backendId!.isEmpty)) {
      throw const ApiError('无法确认执行内核标识，已禁用管理操作。', 409, {'code': ServiceErrorCode.backendUnverified});
    }
    if (backendId == null && !(direct && allowLifecycle)) return null;
    final info = BackendInfo.fromJson(await api.get<Map<String, dynamic>>('/info'));
    if (requireVerifiedBackendId && info.backendId.isEmpty) {
      throw const ApiError('无法确认执行内核标识，已禁用管理操作。', 409, {'code': ServiceErrorCode.backendUnverified});
    }
    if (backendId != null && info.backendId != backendId) {
      throw const ApiError('服务器标识与已保存的直连配置不一致。', 409, {'code': ServiceErrorCode.backendMismatch});
    }
    _requireTarget();
    _lastVerifiedInfo = info;
    return info;
  }

  ServiceSnapshot _snapshot(UpdateStatus s, BackendInfo? info) {
    final idle = !(s.job?.running ?? false) && s.download.state != 'running';
    final latest = s.latest;
    final ready =
        s.download.state == 'ready' &&
        (latest == null || s.download.version == latest.version || latest.matchesDownloadVersion(s.download));
    final canStop = direct && allowLifecycle && (info?.canCoreServiceStop ?? false);
    final canUninstall = direct && allowLifecycle && (info?.canCoreServiceUninstall ?? false);
    return ServiceSnapshot(
      phase: ServicePhase.running,
      version: s.installed.version ?? info?.version ?? '',
      address: api.address,
      update: s,
      info: info,
      actions: {
        if (_writable && idle) ...{
          if (s.canRestart) ServiceAction.restart,
          if (s.available) ...{
            if (!s.checking) ...{ServiceAction.channel, ServiceAction.devEnv, ServiceAction.check},
            if ((latest?.hasDownloadableUpdate ?? false) && !ready) ServiceAction.download,
            if (ready) ServiceAction.apply,
            if (s.previous != null) ServiceAction.rollback,
          },
          if (canStop) ServiceAction.stop,
          if (canUninstall) ServiceAction.uninstall,
        },
      },
    );
  }

  @override
  Future<ServiceSnapshot> _read() async {
    final info = await _verify();
    return _snapshot(UpdateStatus.fromJson(await api.get<Map<String, dynamic>>('/system/update')), info);
  }

  // 側欄只需摘要；使用同一套授權判斷及寫入路徑，不輪詢完整版本與發佈說明。
  Future<UpdateSummary> readSummary() async {
    final json = await api.get<Map<String, dynamic>>('/system/update/summary');
    return syncSummary(json);
  }

  /// 套用事件連線推送的更新摘要，同步內部操作權限快照（保留已讀取的 /info 能力旗標）。
  UpdateSummary syncSummary(Map<String, dynamic> json) {
    _status = _snapshot(UpdateStatus.fromJson(json), _status?.info);
    return updateSummaryOf(json);
  }

  /// 將事件連線推送的摘要進度合併至現有完整快照，保留已載入的更新說明、日誌與上版資訊。
  ServiceSnapshot mergeSummary(ServiceSnapshot current, UpdateSummary summary) {
    final existing = current.update;
    if (existing == null) return current;
    final incomingJob = summary.job;
    final mergedJob = incomingJob == null
        ? null
        : UpdateJob(
            kind: incomingJob.kind,
            target: incomingJob.target,
            running: incomingJob.running,
            exit: incomingJob.exit,
            startedAt: incomingJob.startedAt,
            finishedAt: incomingJob.finishedAt,
            log: incomingJob.log.isNotEmpty
                ? incomingJob.log
                : (existing.job?.startedAt == incomingJob.startedAt ? existing.job!.log : ''),
          );
    final existingLatest = existing.latest;
    final incomingLatest = summary.latest;
    final sameLatest =
        existingLatest != null &&
        incomingLatest != null &&
        existingLatest.version == incomingLatest.version &&
        existingLatest.newer == incomingLatest.newer &&
        existingLatest.webClient?.version == incomingLatest.webClient?.version &&
        existingLatest.webClient?.newer == incomingLatest.webClient?.newer &&
        existingLatest.webClient?.blocked == incomingLatest.webClient?.blocked &&
        existingLatest.webClient?.minCore == incomingLatest.webClient?.minCore;
    final mergedLatest = incomingLatest == null ? existingLatest : (sameLatest ? existingLatest : incomingLatest);
    final merged = UpdateStatus(
      available: summary.available,
      canRestart: existing.canRestart,
      reason: existing.reason,
      migrate: summary.migrate,
      channel: summary.channel.isNotEmpty ? summary.channel : existing.channel,
      dev: summary.dev ?? existing.dev,
      channels: summary.channels.isNotEmpty ? summary.channels : existing.channels,
      installed: existing.installed,
      runningServer: existing.runningServer,
      checkedAt: existing.checkedAt,
      checkError: existing.checkError,
      checking: existing.checking,
      latest: mergedLatest,
      download: summary.download,
      job: mergedJob,
      previous: existing.previous,
    );
    return _status = _snapshot(merged, current.info);
  }

  /// 查詢停止／卸載前的影響與短效確認碼（舊後端未宣告能力時直接拒絕，不試探接口）。
  Future<ServiceImpact> fetchImpact(ServiceAction action) async {
    if (action != ServiceAction.stop && action != ServiceAction.uninstall) {
      throw const ApiError('当前目标不允许此操作。', 409);
    }
    _requireTarget();
    if (!_writable || _status?.allows(action) != true) {
      throw const ApiError('当前目标不允许此操作。', 409);
    }
    final info = await _verify();
    final stillAllowed = action == ServiceAction.stop
        ? (info?.canCoreServiceStop ?? false)
        : (info?.canCoreServiceUninstall ?? false);
    if (!stillAllowed) {
      throw const ApiError('当前执行内核不支持此操作。', 409, {'code': ServiceErrorCode.serviceActionUnavailable});
    }
    final raw = await api.get<Object?>('/system/service/impact?action=${action.name}');
    _requireTarget();
    if (raw is! Map) {
      throw const ApiError('未收到有效的操作影响信息，请重试。', 500);
    }
    final impact = ServiceImpact.fromJson(raw.cast<String, dynamic>());
    if (impact.confirmationId.isEmpty) {
      throw const ApiError('未收到有效的操作确认信息，请重试。', 500);
    }
    if (impact.instance.isEmpty) {
      throw const ApiError('未收到有效的实例名称，无法继续操作。', 500);
    }
    if (impact.action != action.name) {
      throw const ApiError('确认信息与当前操作不匹配，请重试。', 409);
    }
    if (requireVerifiedBackendId && impact.backendId.isEmpty) {
      throw const ApiError('无法确认执行内核标识，已禁用管理操作。', 409, {'code': ServiceErrorCode.backendUnverified});
    }
    if (backendId != null && (impact.backendId.isEmpty || impact.backendId != backendId)) {
      throw const ApiError('服务器标识与当前管理目标不一致，请重新检查。', 409, {'code': ServiceErrorCode.backendMismatch});
    }
    if (action == ServiceAction.uninstall && impact.retainData != true) {
      throw const ApiError('当前卸载确认未声明保留数据，已拒绝操作。', 409);
    }
    return impact;
  }

  /// 提交停止或卸載請求（HTTP 202 非同步交付；送出前再次驗證目標與 backendId，不自動重試）。
  Future<ServiceOperationReceipt> submitLifecycle(
    ServiceAction action, {
    required String confirmationId,
    required String requestId,
  }) async {
    if (action != ServiceAction.stop && action != ServiceAction.uninstall) {
      throw const ApiError('当前目标不允许此操作。', 409);
    }
    if (confirmationId.isEmpty || requestId.isEmpty) {
      throw const ApiError('缺少操作确认参数，请重新确认。', 400);
    }
    _requireTarget();
    if (_busy || !_writable || _status?.allows(action) != true) {
      throw const ApiError('当前目标不允许此操作。', 409);
    }
    _busy = true;
    try {
      // 發出 POST 之前的 /info 預檢若因斷線、超時或伺服器錯誤失敗，確定尚未送出 POST；
      // 除身分不符外統一標記為 not_sent，不寫入提交紀錄也不鎖住其他維運操作。
      final BackendInfo? info;
      try {
        info = await _verify();
      } catch (error) {
        if (isServiceIdentityMismatch(error)) rethrow;
        if (error is ApiError && error.status == 409) rethrow;
        final message = error is ApiError && error.message.isNotEmpty ? '${error.message}，请求未发送。' : '无法验证执行内核状态，请求未发送。';
        final status = error is ApiError && error.status > 0 ? error.status : 503;
        throw ApiError(message, status, {'code': ServiceErrorCode.notSent});
      }
      final stillAllowed = action == ServiceAction.stop
          ? (info?.canCoreServiceStop ?? false)
          : (info?.canCoreServiceUninstall ?? false);
      if (!stillAllowed) {
        throw const ApiError('此部署不支持从客户端停止或卸载。', 409, {'code': ServiceErrorCode.serviceActionUnavailable});
      }
      final raw = await api.post<Object?>('/system/service/${action.name}', {
        'confirmationId': confirmationId,
        'requestId': requestId,
      });
      // O-1：POST 已送出並收到 2xx 回應，不再因目標切換覆寫已受理收據；
      // 後端成功收據的 state 為 accepted（首次或 ready 重送）、running 或 completed（重送實況），其餘內容損壞則拋 FormatException 判為結果不明。
      if (raw is! Map) {
        throw const FormatException('服务响应格式有误');
      }
      final receipt = ServiceOperationReceipt.fromJson(raw.cast<String, dynamic>());
      if (!receipt.isAcceptedState || (receipt.action.isNotEmpty && receipt.action != action.name)) {
        throw const FormatException('服务响应内容不完整');
      }
      return receipt;
    } finally {
      _busy = false;
    }
  }

  @override
  Future<ServiceSnapshot> _perform(
    ServiceAction action,
    String? channel, {
    String? address,
    bool? devEnabled,
    String? devRepo,
    String? devToken,
    bool clearDevToken = false,
  }) async {
    final info = await _verify();
    _requireTarget();
    final Map<String, dynamic> json;
    switch (action) {
      case ServiceAction.channel:
        if (channel == null) throw const ApiError('请选择更新频道。', 400);
        json = await api.put('/system/update/channel', {
          'channel': channel,
          'repo': ?devRepo,
          'token': ?devToken,
          if (clearDevToken) 'clearToken': true,
        });
      case ServiceAction.devEnv:
        json = await api.put('/system/update/dev', {
          'enabled': devEnabled ?? true,
          'repo': ?devRepo,
          'token': ?devToken,
          if (clearDevToken) 'clearToken': true,
        });
      case ServiceAction.restart:
        json = await api.post('/system/service/restart');
      case ServiceAction.check:
        final path = channel != null && channel.isNotEmpty
            ? '/system/update/check?channel=${Uri.encodeQueryComponent(channel)}'
            : '/system/update/check';
        json = await api.post(path);
      case ServiceAction.download || ServiceAction.apply || ServiceAction.rollback:
        json = await api.post('/system/update/${action.name}');
      default:
        throw const ApiError('直连服务不提供此操作。', 403);
    }
    return _snapshot(UpdateStatus.fromJson(json), info);
  }
}
