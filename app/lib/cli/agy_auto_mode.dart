// Antigravity Auto 模式可用性查詢、協助開啟與重連驗證（對應後端 docs/antigravity.md）。
// 後端在 GET /api/v1/info 的 capabilities 宣告 agentAutoMode=true 時可用；
// 僅當後端回報 available=true 且實際 mode=='auto' 時，介面才認定 Auto 已生效。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';

import '../api/api.dart';
import '../api/models.dart' show Session;
import '../pages/session/reconnect_note.dart' show reconnectWait;
import 'agy_options.dart' show agyModeNotes;

/// Auto 查詢失敗退避間隔（照記憶體保護退避原則，避免紀錄或伺服器變動頻繁重打接口）。
const agyAutoFailureBackoff = [
  Duration(seconds: 30),
  Duration(seconds: 60),
  Duration(seconds: 120),
  Duration(seconds: 300),
];

/// 團隊成員卡片只讀快取時效：超過此時間需重新向後端核對，避免長期沿用舊判定。
const agyAutoMemberCacheTtl = Duration(minutes: 5);

/// 同一空間下 Antigravity 成員卡片的只讀查詢狀態（附時效、模式核對、失敗退避與進行中去重）。
class _MemberAutoEntry {
  AgyAutoStatus? status;
  DateTime? checkedAt;
  Future<void>? inFlight;
  int failures = 0;
  DateTime? retryAfter;
}

bool _isFreshAutoMemberCheck(_MemberAutoEntry? entry) {
  if (entry == null) return false;
  final status = entry.status;
  final checkedAt = entry.checkedAt;
  if (status == null || checkedAt == null) return false;
  if (status.mode != 'auto') return false;
  return clock.now().difference(checkedAt) < agyAutoMemberCacheTtl;
}

/// 同一 [ServerSpace] 內的 Auto 狀態協調器：
/// - `handoffs` 僅用於把重連後接替新會話的驗證結果單次交接給新掛載的 `SessionOptions`（讀到即刪）；
/// - `listeners` 讓已掛載的新會話 `SessionOptions` 即時收到驗證結果；
/// - `memberChecks` 僅供團隊頁成員卡片在收到 `auto` 回報時查核後端判定並套用失敗退避；
/// 全部隨 `ServerSpace` 生命週期自動回收，不留全域狀態影響測試隔離。
class _AgyAutoStore {
  final handoffs = <String, AgyAutoStatus>{};
  final listeners = <String, Set<void Function(AgyAutoStatus)>>{};
  final memberChecks = <String, _MemberAutoEntry>{};
}

final _autoStores = Expando<_AgyAutoStore>('agyAutoStore');

_AgyAutoStore _storeFor(Object space) => _autoStores[space] ??= _AgyAutoStore();

/// 取出並刪除重連交接給新會話的一次性 Auto 狀態（同一會話日後重建不會誤沿用舊快取）。
AgyAutoStatus? takeAgyAutoHandoff(Object space, String sessionId) =>
    sessionId.isEmpty ? null : _autoStores[space]?.handoffs.remove(sessionId);

/// 發布重連後新會話的驗證結果：同時寫入一次性交接快取、更新成員卡片快取，並通知已掛載的新會話監聽者。
void publishAgyAutoHandoff(Object space, String sessionId, AgyAutoStatus status) {
  if (sessionId.isEmpty) return;
  final store = _storeFor(space);
  store.handoffs[sessionId] = status;
  updateAgyAutoMemberCheck(space, sessionId, status);
  final set = store.listeners[sessionId];
  if (set == null || set.isEmpty) return;
  // 已有新會話掛載接手時直接交出並刪除交接快取，避免殘留。
  store.handoffs.remove(sessionId);
  for (final listener in List<void Function(AgyAutoStatus)>.of(set)) {
    listener(status);
  }
}

/// 監聽此空間下指定會話來自重連面板的驗證結果，回傳取消監聽函式。
void Function() listenAgyAutoStatus(Object space, String sessionId, void Function(AgyAutoStatus) listener) {
  if (sessionId.isEmpty) return () {};
  final store = _storeFor(space);
  (store.listeners[sessionId] ??= <void Function(AgyAutoStatus)>{}).add(listener);
  return () {
    final set = store.listeners[sessionId];
    if (set == null) return;
    set.remove(listener);
    if (set.isEmpty) store.listeners.remove(sessionId);
  };
}

/// 切換模式後作廢該會話的交接快取與成員卡片快取。
void invalidateAgyAutoCache(Object space, String sessionId) {
  if (sessionId.isEmpty) return;
  final store = _autoStores[space];
  if (store == null) return;
  store.handoffs.remove(sessionId);
  store.memberChecks.remove(sessionId);
}

/// 讀取此空間下團隊成員已查得的只讀 Auto 狀態：
/// 僅將「成員處於 auto 時查得（`mode == 'auto'`）且仍在 [agyAutoMemberCacheTtl] 時效內」的結果視為已確認；
/// 先前在 manual 等模式查得的快取不會誤當成 auto 可用的依據。
AgyAutoStatus? cachedAgyMemberAutoStatus(Object space, String sessionId) {
  if (sessionId.isEmpty) return null;
  final entry = _autoStores[space]?.memberChecks[sessionId];
  return _isFreshAutoMemberCheck(entry) ? entry!.status : null;
}

/// 將會話內剛查得的最新狀態同步到團隊成員只讀快取，並記錄查詢時間與重設退避。
void updateAgyAutoMemberCheck(Object space, String sessionId, AgyAutoStatus status) {
  if (sessionId.isEmpty) return;
  final store = _storeFor(space);
  final entry = store.memberChecks[sessionId] ??= _MemberAutoEntry();
  entry
    ..status = status
    ..checkedAt = clock.now()
    ..failures = 0
    ..retryAfter = null;
}

/// 團隊頁成員卡片在 Antigravity 回報 `auto` 且尚無有效 auto 快取（`mode == 'auto'` 且未過期）時查一次後端判定（附退避與去重）。
void ensureAgyMemberAutoStatus({
  required Object space,
  required Api api,
  required String sessionId,
  required void Function() onUpdated,
}) {
  if (sessionId.isEmpty) return;
  final store = _storeFor(space);
  final entry = store.memberChecks[sessionId] ??= _MemberAutoEntry();
  if (_isFreshAutoMemberCheck(entry) || entry.inFlight != null) return;
  final retryAfter = entry.retryAfter;
  if (retryAfter != null && clock.now().isBefore(retryAfter)) return;
  entry.inFlight = fetchAgyAutoMode(api, sessionId: sessionId)
      .then((status) {
        final now = clock.now();
        entry
          ..status = status
          ..checkedAt = now;
        if (status.mode == 'auto') {
          entry
            ..failures = 0
            ..retryAfter = null;
        } else {
          // 成員已回報 auto 但後端仍回傳其他模式（如狀態列延遲）：採退避避免連續重打，且不視為已確認 auto。
          final delay = agyAutoFailureBackoff[math.min(entry.failures, agyAutoFailureBackoff.length - 1)];
          entry
            ..failures += 1
            ..retryAfter = now.add(delay);
        }
        onUpdated();
      })
      .catchError((Object _) {
        final delay = agyAutoFailureBackoff[math.min(entry.failures, agyAutoFailureBackoff.length - 1)];
        entry
          ..failures += 1
          ..retryAfter = clock.now().add(delay);
      })
      .whenComplete(() {
        entry.inFlight = null;
      });
}

/// Auto 模式不可用原因（對應後端 `reason` 欄位）。
enum AgyAutoReason { none, system, account, unknown }

AgyAutoReason _parseReason(Object? raw) => switch (raw) {
  'none' => AgyAutoReason.none,
  'system' => AgyAutoReason.system,
  'account' => AgyAutoReason.account,
  _ => AgyAutoReason.unknown,
};

String? _nonEmpty(Object? raw) => raw is String && raw.trim().isNotEmpty ? raw.trim() : null;

/// 後端 `GET / POST /api/v1/agents/agy/auto-mode` 的狀態回應。
class AgyAutoStatus {
  const AgyAutoStatus({
    required this.available,
    required this.reason,
    required this.message,
    required this.canEnable,
    this.executable,
    this.mode,
    this.restartRequired = false,
    this.command,
    this.session,
    this.pendingReconnect = false,
  });

  factory AgyAutoStatus.fromJson(Map<String, dynamic> json) {
    final rawSession = json['session'];
    return AgyAutoStatus(
      available: json['available'] == true,
      reason: _parseReason(json['reason']),
      message: _nonEmpty(json['message']) ?? '',
      canEnable: json['canEnable'] == true,
      executable: _nonEmpty(json['executable']),
      mode: _nonEmpty(json['mode']),
      restartRequired: json['restartRequired'] == true,
      command: json['command'] is String && (json['command'] as String).isNotEmpty ? json['command'] as String : null,
      session: rawSession is Map ? Session.fromJson(rawSession.cast<String, dynamic>()) : null,
      pendingReconnect: json['pendingReconnect'] == true,
    );
  }

  final bool available;
  final AgyAutoReason reason;
  final String message;
  final bool canEnable;
  final String? executable;
  final String? mode;
  final bool restartRequired;
  final String? command;
  final Session? session;
  final bool pendingReconnect;

  /// 僅當 available 為 true 且實際模式為 auto 時才算已生效。
  bool get isAutoActive => available && mode == 'auto';
}

/// 查詢 Antigravity Auto 模式可用性與目前會話的實際模式。
Future<AgyAutoStatus> fetchAgyAutoMode(Api api, {String? sessionId}) async {
  final path = sessionId != null && sessionId.isNotEmpty
      ? '/agents/agy/auto-mode?sessionId=${Uri.encodeQueryComponent(sessionId)}'
      : '/agents/agy/auto-mode';
  final json = await api.get<Map<String, dynamic>>(path);
  return AgyAutoStatus.fromJson(json);
}

/// 在使用者明確同意後請求協助開啟 Auto 模式（root 寫入規則並載入，非 root 回傳可複製命令）。
Future<AgyAutoStatus> enableAgyAutoMode(
  Api api, {
  required String executable,
  String? sessionId,
  String? page,
  String? ownerKey,
}) async {
  final json = await api.post<Map<String, dynamic>>('/agents/agy/auto-mode', {
    'confirmed': true,
    'action': 'enable',
    'executable': executable,
    'sessionId': ?sessionId,
    'page': ?page,
    'ownerKey': ?ownerKey,
  }, reconnectWait);
  return AgyAutoStatus.fromJson(json);
}

/// 以 Auto 模式重新連接指定會話（立即重連回傳新 session，工作中回傳 pendingReconnect）。
Future<AgyAutoStatus> restartAgyAutoMode(
  Api api, {
  required String sessionId,
  required String executable,
  String? page,
  String? ownerKey,
}) async {
  final json = await api.post<Map<String, dynamic>>('/agents/agy/auto-mode', {
    'confirmed': true,
    'action': 'restart',
    'sessionId': sessionId,
    'executable': executable,
    'page': ?page,
    'ownerKey': ?ownerKey,
  }, reconnectWait);
  return AgyAutoStatus.fromJson(json);
}

/// 取消已排定的重新連接。
Future<void> cancelAgyAutoReconnect(Api api, String sessionId) =>
    api.delete<Object?>('/sessions/${Uri.encodeComponent(sessionId)}/reconnect');

/// 計算 Antigravity 會話對外顯示的實際審批模式：
/// - 優先採用 statusLine 回報的 `cycle_mode`（再回退 `permission_mode` 與紀錄狀態）；
/// - 當 `auto_mode_available` 為 false 或後端查詢 `available` 為 false 時，絕不顯示 `auto`；
/// - 當 [awaitBackendCheck] 為真且尚未收到第一次後端查詢結果（`autoStatus == null`）時，收到 `auto` 亦先不顯示，待查詢結果回來再決定。
String? agyDisplayMode({
  required String? reportedMode,
  AgyAutoStatus? autoStatus,
  Map<String, dynamic>? statusLine,
  bool awaitBackendCheck = false,
}) {
  String? mode = reportedMode;
  if (statusLine?['product'] == 'antigravity') {
    final cycle = _nonEmpty(statusLine?['cycle_mode']);
    final perm = _nonEmpty(statusLine?['permission_mode']);
    mode = cycle ?? perm ?? reportedMode;
  }
  if ((mode == null || mode.isEmpty) && autoStatus?.mode != null) {
    mode = autoStatus!.mode;
  }
  final blocked = statusLine?['auto_mode_available'] == false || (autoStatus != null && !autoStatus.available);
  if (blocked && mode == 'auto') {
    final fallback = autoStatus?.mode;
    return fallback != null && fallback != 'auto' ? fallback : null;
  }
  if (awaitBackendCheck && autoStatus == null && mode == 'auto') {
    return null;
  }
  return mode;
}

/// 審批模式選單裡 `Auto mode` 一項的顯示狀態（不可用標記、說明與是否停用）。
({bool disabled, String? tag, String? description}) agyAutoModeOptionState(AgyAutoStatus? status) {
  if (status == null) {
    return (disabled: false, tag: null, description: agyModeNotes['auto']);
  }
  if (status.reason == AgyAutoReason.account) {
    return (disabled: true, tag: '暂不支持', description: '当前账号尚不支持 Auto 模式');
  }
  if (status.reason == AgyAutoReason.system && status.canEnable) {
    return (disabled: false, tag: '需开启', description: '需为执行机器添加系统安全规则并重新连接会话后使用');
  }
  if (status.restartRequired) {
    return (disabled: false, tag: '需重连', description: '系统安全规则已就绪，重新连接会话后生效');
  }
  if (!status.available) {
    return (disabled: false, tag: '暂不可用', description: '当前未能确认是否支持 Auto 模式');
  }
  return (disabled: false, tag: null, description: agyModeNotes['auto']);
}

final _jargonPattern = RegExp(r'apparmor|userns|securityfs|unprivileged|heredoc|用户命名空间', caseSensitive: false);

/// 判斷後端訊息是否含技術術語：面向使用者的主說明不出現術語，必要細節放入可展開的技術說明。
bool containsAgyTechnicalJargon(String text) => _jargonPattern.hasMatch(text);
