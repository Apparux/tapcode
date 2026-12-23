// 本機記憶體保護：設定模型、門檻驗證、實際生效狀態判讀、
// 會話系統卡片事件合併與文案格式化。後端由 `GET/PATCH /api/v1/system/memory-guard`、
// `GET /api/v1/sessions/{id}/memory-guard` 與 `/api/v1/events` 短橫線事件提供。
import 'dart:math' as math;

import '../api/api.dart' show ApiError;
import '../api/models.dart' show Json;
import 'machine.dart' show MachineSummary, memoryText;

const _mib = 1024 * 1024;

double? _asDouble(Object? value) => value is num ? value.toDouble() : null;
int? _asInt(Object? value) => value is num ? value.toInt() : null;
String? _asString(Object? value) => value is String && value.isNotEmpty ? value : null;
bool? _asBool(Object? value) => value is bool ? value : null;

/// 記憶體保護運作模式：預設關閉，由使用者於本機自行啟用。
enum MemoryGuardMode {
  off('off', '关闭'),
  notify('notify', '仅提醒'),
  auto('auto', '自动结束');

  const MemoryGuardMode(this.wire, this.label);

  /// 後端 API 使用的線協議值。
  final String wire;

  /// 使用者介面顯示的簡體中文名稱。
  final String label;

  static MemoryGuardMode parse(Object? value, {MemoryGuardMode fallback = MemoryGuardMode.off}) {
    if (value is String) {
      for (final mode in values) {
        if (mode.wire == value) return mode;
      }
    }
    return fallback;
  }
}

/// 記憶體保護門檻（結構化數值與明確單位，只使用契約主名稱）。
class MemoryGuardThresholds {
  const MemoryGuardThresholds({
    this.availablePercent = defaultAvailablePercent,
    this.capMib = defaultCapMib,
    this.psiSomePercent = defaultPsiSomePercent,
    this.psiFullPercent = defaultPsiFullPercent,
    this.durationSec = defaultDurationSec,
    this.pressureDurationSec = defaultPressureDurationSec,
  });

  static const defaultAvailablePercent = 8;
  static const defaultCapMib = 1024;
  static const defaultPsiSomePercent = 25;
  static const defaultPsiFullPercent = 10;
  static const defaultDurationSec = 15;
  static const defaultPressureDurationSec = 10;

  static const minAvailablePercent = 2;
  static const maxAvailablePercent = 20;
  static const minCapMib = 128;
  static const maxCapMib = 2048;
  static const minPsiPercent = 1;
  static const maxPsiPercent = 100;
  static const minDurationSec = 5;
  static const maxDurationSec = 60;

  factory MemoryGuardThresholds.fromJson(Json? json) {
    if (json == null) return const MemoryGuardThresholds();
    return MemoryGuardThresholds(
      availablePercent: _asInt(json['availablePercent']) ?? defaultAvailablePercent,
      capMib: _asInt(json['capMib']) ?? defaultCapMib,
      psiSomePercent: _asInt(json['psiSomePercent']) ?? defaultPsiSomePercent,
      psiFullPercent: _asInt(json['psiFullPercent']) ?? defaultPsiFullPercent,
      durationSec: _asInt(json['durationSec']) ?? defaultDurationSec,
      pressureDurationSec: _asInt(json['pressureDurationSec']) ?? defaultPressureDurationSec,
    );
  }

  /// 低可用記憶體門檻百分比（2–20%）。
  final int availablePercent;

  /// 可用記憶體門檻上限（128–2048 MiB）。
  final int capMib;

  /// PSI some.avg10 門檻百分比（1–100%）。
  final int psiSomePercent;

  /// PSI full.avg10 門檻百分比（1–100%，須小於等於 [psiSomePercent]）。
  final int psiFullPercent;

  /// 低可用記憶體路徑連續達標時間（5–60 秒）。
  final int durationSec;

  /// 持續壓力路徑連續達標時間（第一版固定預設 10 秒，保存時原樣帶回）。
  final int pressureDurationSec;

  MemoryGuardThresholds copyWith({
    int? availablePercent,
    int? capMib,
    int? psiSomePercent,
    int? psiFullPercent,
    int? durationSec,
    int? pressureDurationSec,
  }) => MemoryGuardThresholds(
    availablePercent: availablePercent ?? this.availablePercent,
    capMib: capMib ?? this.capMib,
    psiSomePercent: psiSomePercent ?? this.psiSomePercent,
    psiFullPercent: psiFullPercent ?? this.psiFullPercent,
    durationSec: durationSec ?? this.durationSec,
    pressureDurationSec: pressureDurationSec ?? this.pressureDurationSec,
  );

  Json toJson() => {
    'availablePercent': availablePercent,
    'capMib': capMib,
    'psiSomePercent': psiSomePercent,
    'psiFullPercent': psiFullPercent,
    'durationSec': durationSec,
    'pressureDurationSec': pressureDurationSec,
  };

  @override
  bool operator ==(Object other) =>
      other is MemoryGuardThresholds &&
      other.availablePercent == availablePercent &&
      other.capMib == capMib &&
      other.psiSomePercent == psiSomePercent &&
      other.psiFullPercent == psiFullPercent &&
      other.durationSec == durationSec &&
      other.pressureDurationSec == pressureDurationSec;

  @override
  int get hashCode =>
      Object.hash(availablePercent, capMib, psiSomePercent, psiFullPercent, durationSec, pressureDurationSec);
}

/// 單一已驗證命令分類外掛與版本（對應契約 `commandClassification.plugins[]`）。
class MemoryGuardClassifiedPlugin {
  const MemoryGuardClassifiedPlugin({required this.plugin, this.version});

  static MemoryGuardClassifiedPlugin? tryFromJson(Object? raw) {
    if (raw is Map) {
      final plugin = _asString(raw['plugin']);
      if (plugin == null) return null;
      return MemoryGuardClassifiedPlugin(plugin: plugin, version: _asString(raw['version']));
    }
    return null;
  }

  final String plugin;
  final String? version;
}

/// 執行機回報的記憶體保護平台與核心能力。
/// 缺欄位時一律採取保守預設（不可自動結束、PSI 不可用）；[isolatedWorkloads] 為可選加強，不是自動結束開關。
class MemoryGuardCapabilities {
  const MemoryGuardCapabilities({
    this.supported = false,
    this.psi = false,
    this.pidfd = false,
    this.commandClassification = false,
    this.classifiedPlugins = const [],
    this.isolatedWorkloads = false,
    this.canAuto = false,
    this.partialNotifyOnly = false,
    this.guardReady = false,
    this.writable = true,
  });

  factory MemoryGuardCapabilities.fromJson(Json? json, {bool fallbackSupported = false}) {
    if (json == null) {
      return MemoryGuardCapabilities(supported: fallbackSupported);
    }
    final supported = _asBool(json['supported']) ?? fallbackSupported;
    final psi = _asBool(json['psi']) ?? false;
    final pidfd = _asBool(json['pidfd']) ?? false;
    final isolatedWorkloads = _asBool(json['isolatedWorkloads']) ?? false;

    final rawClassification = json['commandClassification'];
    var commandClassification = false;
    var classifiedPlugins = const <MemoryGuardClassifiedPlugin>[];
    if (rawClassification is Map) {
      final map = rawClassification.cast<String, dynamic>();
      if (map['plugins'] is List) {
        classifiedPlugins = [for (final item in map['plugins'] as List) ?MemoryGuardClassifiedPlugin.tryFromJson(item)];
      }
      commandClassification = _asBool(map['supported']) ?? classifiedPlugins.isNotEmpty;
    }

    final explicitAuto = _asBool(json['auto']);
    final canAuto = supported && (explicitAuto ?? (pidfd && commandClassification));
    final partialNotifyOnly = _asBool(json['partialNotifyOnly']) ?? false;
    final guardReady = _asBool(json['guardReady']) ?? false;
    final writable = _asBool(json['writable']) ?? true;

    return MemoryGuardCapabilities(
      supported: supported,
      psi: psi,
      pidfd: pidfd,
      commandClassification: commandClassification,
      classifiedPlugins: classifiedPlugins,
      isolatedWorkloads: isolatedWorkloads,
      canAuto: canAuto,
      partialNotifyOnly: partialNotifyOnly,
      guardReady: guardReady,
      writable: writable,
    );
  }

  final bool supported;
  final bool psi;
  final bool pidfd;
  final bool commandClassification;
  final List<MemoryGuardClassifiedPlugin> classifiedPlugins;
  final bool isolatedWorkloads;

  /// 是否具備「自动结束」所需的核心與命令分類能力（不要求 [isolatedWorkloads]；缺欄位時預設為 false）。
  final bool canAuto;

  /// 已有自動結束能力，但部分會話或外掛啟動形態僅支持提醒。
  final bool partialNotifyOnly;

  /// 守護程序是否已完成就緒握手。
  final bool guardReady;

  /// 目前連線是否允許修改（中轉／未授權連線為 false）。
  final bool writable;
}

/// 執行機目前的記憶體水位與 PSI 壓力樣本（只使用契約主名稱）。
class MemoryGuardSample {
  const MemoryGuardSample({this.totalBytes, this.availableBytes, this.psiSomeAvg10, this.psiFullAvg10, this.at});

  factory MemoryGuardSample.fromJson(Json? json) {
    if (json == null) return const MemoryGuardSample();
    return MemoryGuardSample(
      totalBytes: _asDouble(json['totalBytes']),
      availableBytes: _asDouble(json['availableBytes']),
      psiSomeAvg10: _asDouble(json['psiSomeAvg10']),
      psiFullAvg10: _asDouble(json['psiFullAvg10']),
      at: _asInt(json['at']),
    );
  }

  final double? totalBytes;
  final double? availableBytes;
  final double? psiSomeAvg10;
  final double? psiFullAvg10;
  final int? at;

  /// 若 API 尚未回傳即時總量／可用量，以 `GET /system/resources` 的 [MachineSummary] 補齊顯示。
  MemoryGuardSample mergeMachine(MachineSummary? summary) {
    final mem = summary?.memory;
    if (mem == null) return this;
    final availableFromMachine = math.max(0.0, mem.total - mem.used);
    return MemoryGuardSample(
      totalBytes: totalBytes ?? mem.total,
      availableBytes: availableBytes ?? availableFromMachine,
      psiSomeAvg10: psiSomeAvg10,
      psiFullAvg10: psiFullAvg10,
      at: at ?? (summary!.at > 0 ? summary.at : null),
    );
  }
}

/// 記憶體保護事故結果階段（嚴格對應契約列舉；無法辨認的值落入 [unknown]，絕不冒充 [noCandidate]）。
enum MemoryGuardIncidentOutcome {
  /// 已確認程序退出（終態）。
  killed('killed'),

  /// 已發送結束訊號，尚未確認退出（進行中）。
  signaled('signaled'),

  /// 未能結束程序，主機記憶體仍然不足（終態）。
  failed('failed'),

  /// 無可安全結束的合格會話程序（終態）。
  noCandidate('no_candidate'),

  /// 僅提醒模式下觸發，未自動結束任何程序（終態）。
  notifyOnly('notify_only'),

  /// 未知或較新後端擴充的階段（不誤判為未找到候選）。
  unknown('unknown');

  const MemoryGuardIncidentOutcome(this.wire);

  final String wire;

  /// 是否為終態（終態不可被較舊或重播的 [signaled] 倒退覆蓋）。
  bool get isTerminal => this == killed || this == failed || this == noCandidate || this == notifyOnly;

  /// 階段推進權重：未知 0、進行中 1、終態 2。
  int get rank => switch (this) {
    unknown => 0,
    signaled => 1,
    killed || failed || noCandidate || notifyOnly => 2,
  };

  static MemoryGuardIncidentOutcome parse(Object? value) {
    if (value is String) {
      return switch (value) {
        'killed' => killed,
        'signaled' => signaled,
        'failed' => failed,
        'no_candidate' => noCandidate,
        'notify_only' => notifyOnly,
        _ => unknown,
      };
    }
    return unknown;
  }
}

/// 單一記憶體保護事故紀錄（嚴格只用契約主名稱，不接受別名；同一 [incidentId] 合併且不倒退）。
class MemoryGuardIncident {
  const MemoryGuardIncident({
    required this.incidentId,
    this.actionId,
    this.sessionId,
    this.sessionTitle,
    required this.at,
    this.updatedAt,
    required this.outcome,
    this.processName,
    this.rssBytes,
    this.triggerReason,
    this.availableBytes,
    this.thresholdBytes,
    this.psiSomeAvg10,
    this.psiFullAvg10,
    this.action,
  });

  /// 嚴格解析事故物件；缺少非空 [incidentId] 時回傳 null，不捏造 ID。
  static MemoryGuardIncident? tryFromJson(Json json) {
    final id = _asString(json['incidentId']);
    if (id == null) return null;
    final at = _asInt(json['at']) ?? 0;
    return MemoryGuardIncident(
      incidentId: id,
      actionId: _asString(json['actionId']),
      sessionId: _asString(json['sessionId']),
      sessionTitle: _asString(json['sessionTitle']),
      at: at,
      updatedAt: _asInt(json['updatedAt']),
      outcome: MemoryGuardIncidentOutcome.parse(json['outcome']),
      processName: _sanitizeShortName(_asString(json['processName'])),
      rssBytes: _asDouble(json['rssBytes']),
      triggerReason: _asString(json['triggerReason']),
      availableBytes: _asDouble(json['availableBytes']),
      thresholdBytes: _asDouble(json['thresholdBytes']),
      psiSomeAvg10: _asDouble(json['psiSomeAvg10']),
      psiFullAvg10: _asDouble(json['psiFullAvg10']),
      action: _asString(json['action']),
    );
  }

  final String incidentId;
  final String? actionId;
  final String? sessionId;
  final String? sessionTitle;

  /// 首次觸發時間（毫秒），作為時間軸定位基準，後續合併保持穩定。
  final int at;

  /// 最近一次狀態更新時間（毫秒）。
  final int? updatedAt;
  final MemoryGuardIncidentOutcome outcome;

  /// 程序短名（去除控制字元、截短，不含參數與敏感內容）。
  final String? processName;

  /// 當時占用的記憶體位元組數（RSS）。
  final double? rssBytes;

  /// 觸發路徑：`low_available` | `pressure` | `critical_low`。
  final String? triggerReason;

  /// 觸發當時的主機可用記憶體（位元組）。
  final double? availableBytes;

  /// 當時算出的觸發門檻 L（位元組）。
  final double? thresholdBytes;

  /// 觸發當時的 PSI some.avg10（%）。
  final double? psiSomeAvg10;

  /// 觸發當時的 PSI full.avg10（%）。
  final double? psiFullAvg10;

  /// 守護程序採用的動作：`term_exited` | `kill_exited` | `term_sent` | `kill_sent` | `term_failed` | `kill_failed` | `notify_only` | `action_budget_exhausted`。
  final String? action;

  int get effectiveTimestamp => updatedAt ?? at;

  /// 合併同一事故的更新：保留最早非零 [at]，依 [updatedAt] 與階段順序避免被較舊快照倒退覆蓋。
  MemoryGuardIncident mergeWith(MemoryGuardIncident next) {
    final earliestAt = at > 0 && next.at > 0 ? math.min(at, next.at) : (at > 0 ? at : next.at);
    final curTs = effectiveTimestamp;
    final nextTs = next.effectiveTimestamp;

    // 判斷 next 是否為較舊或不可倒退的更新：
    // 1. 終態絕不退回 signaled 或 unknown；
    // 2. 已知階段不退回 unknown；
    // 3. 若兩邊時間戳皆存在且 next 明顯較舊（且非從較低階段推進到更高階段），維持目前狀態。
    final downgradeTerminal = outcome.isTerminal && !next.outcome.isTerminal;
    final downgradeKnown =
        outcome != MemoryGuardIncidentOutcome.unknown && next.outcome == MemoryGuardIncidentOutcome.unknown;
    final staleTimestamp = curTs > 0 && nextTs > 0 && nextTs < curTs && next.outcome.rank <= outcome.rank;
    final keepCurrent = downgradeTerminal || downgradeKnown || staleTimestamp;

    if (keepCurrent) {
      return MemoryGuardIncident(
        incidentId: incidentId,
        actionId: actionId ?? next.actionId,
        sessionId: sessionId ?? next.sessionId,
        sessionTitle: sessionTitle ?? next.sessionTitle,
        at: earliestAt,
        updatedAt: updatedAt ?? next.updatedAt,
        outcome: outcome,
        processName: processName ?? next.processName,
        rssBytes: rssBytes ?? next.rssBytes,
        triggerReason: triggerReason ?? next.triggerReason,
        availableBytes: availableBytes ?? next.availableBytes,
        thresholdBytes: thresholdBytes ?? next.thresholdBytes,
        psiSomeAvg10: psiSomeAvg10 ?? next.psiSomeAvg10,
        psiFullAvg10: psiFullAvg10 ?? next.psiFullAvg10,
        action: action ?? next.action,
      );
    }

    final latestUpdated = curTs > 0 && nextTs > 0 ? math.max(curTs, nextTs) : (next.updatedAt ?? updatedAt);
    return MemoryGuardIncident(
      incidentId: incidentId,
      actionId: next.actionId ?? actionId,
      sessionId: next.sessionId ?? sessionId,
      sessionTitle: next.sessionTitle ?? sessionTitle,
      at: earliestAt,
      updatedAt: latestUpdated,
      outcome: next.outcome,
      processName: next.processName ?? processName,
      rssBytes: next.rssBytes ?? rssBytes,
      triggerReason: next.triggerReason ?? triggerReason,
      availableBytes: next.availableBytes ?? availableBytes,
      thresholdBytes: next.thresholdBytes ?? thresholdBytes,
      psiSomeAvg10: next.psiSomeAvg10 ?? psiSomeAvg10,
      psiFullAvg10: next.psiFullAvg10 ?? psiFullAvg10,
      action: next.action ?? action,
    );
  }

  MemoryGuardIncident withSession(String id) => MemoryGuardIncident(
    incidentId: incidentId,
    actionId: actionId,
    sessionId: sessionId ?? id,
    sessionTitle: sessionTitle,
    at: at,
    updatedAt: updatedAt,
    outcome: outcome,
    processName: processName,
    rssBytes: rssBytes,
    triggerReason: triggerReason,
    availableBytes: availableBytes,
    thresholdBytes: thresholdBytes,
    psiSomeAvg10: psiSomeAvg10,
    psiFullAvg10: psiFullAvg10,
    action: action,
  );

  Json toJson() => {
    'incidentId': incidentId,
    'actionId': ?actionId,
    'sessionId': ?sessionId,
    'sessionTitle': ?sessionTitle,
    'at': at,
    'updatedAt': ?updatedAt,
    'outcome': outcome.wire,
    'processName': ?processName,
    'rssBytes': ?rssBytes,
    'triggerReason': ?triggerReason,
    'availableBytes': ?availableBytes,
    'thresholdBytes': ?thresholdBytes,
    'psiSomeAvg10': ?psiSomeAvg10,
    'psiFullAvg10': ?psiFullAvg10,
    'action': ?action,
  };
}

/// 去除控制字元並限制長度，避免異常程序短名破壞排版。
String? _sanitizeShortName(String? raw) {
  if (raw == null) return null;
  final cleaned = raw.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '').trim();
  if (cleaned.isEmpty) return null;
  return cleaned.length > 48 ? '${cleaned.substring(0, 48)}…' : cleaned;
}

/// `GET/PATCH /api/v1/system/memory-guard` 的完整設定與狀態回應（只使用契約主名稱）。
class MemoryGuardState {
  const MemoryGuardState({
    required this.supported,
    this.reason,
    required this.requestedMode,
    required this.effectiveMode,
    required this.revision,
    this.effectiveRevision,
    required this.thresholds,
    required this.capabilities,
    this.sample,
    this.lastIncident,
  });

  factory MemoryGuardState.fromJson(Json json) {
    final topSupported = _asBool(json['supported']);
    final capsJson = json['capabilities'] is Map ? (json['capabilities'] as Map).cast<String, dynamic>() : null;
    final capabilities = MemoryGuardCapabilities.fromJson(capsJson, fallbackSupported: topSupported ?? false);
    final supported = (topSupported ?? capabilities.supported) && capabilities.supported;
    final requestedMode = MemoryGuardMode.parse(json['requestedMode']);
    final effectiveMode = MemoryGuardMode.parse(json['effectiveMode']);
    final revision = _asInt(json['revision']) ?? 0;
    final effectiveRevision = _asInt(json['effectiveRevision']);
    final thresholdsJson = json['thresholds'] is Map ? (json['thresholds'] as Map).cast<String, dynamic>() : null;
    final sampleJson = json['sample'] is Map ? (json['sample'] as Map).cast<String, dynamic>() : null;
    final incidentJson = json['lastIncident'] is Map ? (json['lastIncident'] as Map).cast<String, dynamic>() : null;

    return MemoryGuardState(
      supported: supported,
      reason: _asString(json['reason']),
      requestedMode: requestedMode,
      effectiveMode: effectiveMode,
      revision: revision,
      effectiveRevision: effectiveRevision,
      thresholds: MemoryGuardThresholds.fromJson(thresholdsJson),
      capabilities: capabilities,
      sample: sampleJson == null ? null : MemoryGuardSample.fromJson(sampleJson),
      lastIncident: incidentJson == null ? null : MemoryGuardIncident.tryFromJson(incidentJson),
    );
  }

  final bool supported;
  final String? reason;
  final MemoryGuardMode requestedMode;
  final MemoryGuardMode effectiveMode;
  final int revision;
  final int? effectiveRevision;
  final MemoryGuardThresholds thresholds;
  final MemoryGuardCapabilities capabilities;
  final MemoryGuardSample? sample;
  final MemoryGuardIncident? lastIncident;

  /// 是否處於已確認關閉狀態（關閉時不啟動 guard，不判讀 guardReady 與 effectiveRevision）。
  bool get isConfirmedOff => requestedMode == MemoryGuardMode.off && effectiveMode == MemoryGuardMode.off;

  /// 設定已寫入伺服器，但守護程序尚未 ACK 套用（或請求模式與實際生效模式不同）。
  /// 關閉狀態（[isConfirmedOff]）一律視為已生效。
  bool get isPendingApply {
    if (!supported || isConfirmedOff) return false;
    return effectiveRevision == null || effectiveRevision != revision || requestedMode != effectiveMode;
  }

  /// 目前環境是否允許啟用「自动结束」。
  bool get canSelectAuto => supported && capabilities.canAuto;

  /// 部分會話或外掛啟動形態僅支持提醒。
  bool get partialNotifyOnly => capabilities.partialNotifyOnly;

  /// 守護程序是否就緒（依 `capabilities.guardReady`）。
  bool get guardReady => capabilities.guardReady;
}

/// 計算低可用記憶體門檻 `L = min(capMib * 1 MiB, availablePercent% * totalBytes)`。
double? memoryGuardEffectiveThresholdBytes(double? totalBytes, MemoryGuardThresholds thresholds) {
  if (totalBytes == null || !totalBytes.isFinite || totalBytes <= 0) return null;
  final capBytes = thresholds.capMib * _mib.toDouble();
  final percentBytes = totalBytes * (thresholds.availablePercent / 100.0);
  return math.min(capBytes, percentBytes);
}

/// 驗證各門檻欄位範圍與關係，回傳欄位 key 對應的錯誤說明；合法時回傳空表。
Map<String, String> validateMemoryGuardThresholdFields(MemoryGuardThresholds thresholds) {
  final errors = <String, String>{};
  if (thresholds.availablePercent < MemoryGuardThresholds.minAvailablePercent ||
      thresholds.availablePercent > MemoryGuardThresholds.maxAvailablePercent) {
    errors['availablePercent'] =
        '可用内存阈值需在 ${MemoryGuardThresholds.minAvailablePercent}–${MemoryGuardThresholds.maxAvailablePercent}% 之间';
  }
  if (thresholds.capMib < MemoryGuardThresholds.minCapMib || thresholds.capMib > MemoryGuardThresholds.maxCapMib) {
    errors['capMib'] = '阈值上限需在 ${MemoryGuardThresholds.minCapMib}–${MemoryGuardThresholds.maxCapMib} MiB 之间';
  }
  if (thresholds.psiSomePercent < MemoryGuardThresholds.minPsiPercent ||
      thresholds.psiSomePercent > MemoryGuardThresholds.maxPsiPercent) {
    errors['psiSomePercent'] =
        'PSI some 需在 ${MemoryGuardThresholds.minPsiPercent}–${MemoryGuardThresholds.maxPsiPercent}% 之间';
  }
  if (thresholds.psiFullPercent < MemoryGuardThresholds.minPsiPercent ||
      thresholds.psiFullPercent > MemoryGuardThresholds.maxPsiPercent) {
    errors['psiFullPercent'] =
        'PSI full 需在 ${MemoryGuardThresholds.minPsiPercent}–${MemoryGuardThresholds.maxPsiPercent}% 之间';
  } else if (thresholds.psiFullPercent > thresholds.psiSomePercent) {
    errors['psiFullPercent'] = 'PSI full 需小于或等于 PSI some';
  }
  if (thresholds.durationSec < MemoryGuardThresholds.minDurationSec ||
      thresholds.durationSec > MemoryGuardThresholds.maxDurationSec) {
    errors['durationSec'] =
        '持续时间需在 ${MemoryGuardThresholds.minDurationSec}–${MemoryGuardThresholds.maxDurationSec} 秒之间';
  }
  return errors;
}

/// 驗證整體門檻，合法回傳 null，否則回傳標準錯誤訊息。
String? validateMemoryGuardThresholds(MemoryGuardThresholds thresholds) {
  final fields = validateMemoryGuardThresholdFields(thresholds);
  if (fields.isEmpty) return null;
  return '内存保护阈值有误：${fields.values.first}';
}

/// 介面呈現的記憶體保護實際狀態分類。
enum MemoryGuardStatusKind { unsupported, guardNotReady, activeAuto, partialNotifyOnly, activeNotify, off }

/// 介面顯示用的狀態檢視：嚴格區分「設定已保存」與「實際已生效」。
class MemoryGuardStatusView {
  const MemoryGuardStatusView({
    required this.kind,
    required this.label,
    required this.pendingApply,
    this.pendingNote,
    this.detail,
  });

  final MemoryGuardStatusKind kind;

  /// 目前實際生效狀態的主標籤（絕不把尚未確認的設定冒稱為已生效）。
  final String label;

  /// 設定已寫入伺服器，但守護程序尚未 ACK。
  final bool pendingApply;

  /// 未生效時的專屬提示（固定「设置已保存，保护尚未生效」）。
  final String? pendingNote;

  /// 補充說明（例如等待守護程序確認關閉、或系統不支援原因）。
  final String? detail;
}

/// 依後端回傳的 [MemoryGuardState] 計算實際有效狀態與未生效提示。
MemoryGuardStatusView memoryGuardStatusView(MemoryGuardState state) {
  if (!state.supported) {
    const label = '此系统暂不支持内存保护';
    final detail = state.reason != null && state.reason != label ? state.reason : null;
    return MemoryGuardStatusView(
      kind: MemoryGuardStatusKind.unsupported,
      label: label,
      pendingApply: false,
      detail: detail,
    );
  }

  // 關閉狀態下不啟動守護程序，直接顯示「已关闭」，不判讀 guardReady 與 effectiveRevision。
  if (state.isConfirmedOff) {
    return MemoryGuardStatusView(
      kind: MemoryGuardStatusKind.off,
      label: '已关闭',
      pendingApply: false,
      detail: state.reason,
    );
  }

  final pending = state.isPendingApply;
  final pendingNote = pending ? '设置已保存，保护尚未生效' : null;

  String? pendingDetail() {
    if (!pending) return state.reason;
    if (state.requestedMode == MemoryGuardMode.off && state.effectiveMode != MemoryGuardMode.off) {
      return '已请求关闭，等待守护程序确认。当前仍维持实际生效状态。';
    }
    if (state.requestedMode != state.effectiveMode) {
      return '已请求切换为「${state.requestedMode.label}」，等待守护程序确认。';
    }
    return '新阈值尚未由守护程序确认，当前仍沿用上一版生效配置。';
  }

  if (!state.guardReady) {
    const label = '守护程序未就绪';
    final customReason = state.reason != null && state.reason != label ? state.reason : null;
    return MemoryGuardStatusView(
      kind: MemoryGuardStatusKind.guardNotReady,
      label: label,
      pendingApply: pending,
      pendingNote: pendingNote,
      detail: customReason ?? pendingDetail(),
    );
  }

  switch (state.effectiveMode) {
    case MemoryGuardMode.auto:
      if (state.partialNotifyOnly) {
        return MemoryGuardStatusView(
          kind: MemoryGuardStatusKind.partialNotifyOnly,
          label: '部分会话仅提醒',
          pendingApply: pending,
          pendingNote: pendingNote,
          detail: pendingDetail() ?? '部分会话或 CLI 启动形态仅支持提醒，其余会话工作程序可自动结束。',
        );
      }
      return MemoryGuardStatusView(
        kind: MemoryGuardStatusKind.activeAuto,
        label: '已开启，可结束会话程序',
        pendingApply: pending,
        pendingNote: pendingNote,
        detail: pendingDetail(),
      );
    case MemoryGuardMode.notify:
      return MemoryGuardStatusView(
        kind: MemoryGuardStatusKind.activeNotify,
        label: '已开启，仅提醒',
        pendingApply: pending,
        pendingNote: pendingNote,
        detail: pendingDetail(),
      );
    case MemoryGuardMode.off:
      return MemoryGuardStatusView(
        kind: MemoryGuardStatusKind.off,
        label: '已关闭',
        pendingApply: pending,
        pendingNote: pendingNote,
        detail: pendingDetail(),
      );
  }
}

/// 抽取後端錯誤回應裡的結構化錯誤代碼（`body['code']`）。
String? _errorCode(ApiError error) => switch (error.body) {
  final Map body => _asString(body['code']),
  _ => null,
};

/// 將 `PATCH /system/memory-guard` 的錯誤轉為介面顯示文案（對應方案第 5 節固定錯誤代碼）。
String memoryGuardErrorMessage(Object error) {
  if (error is ApiError) {
    final code = _errorCode(error);
    if (error.status == 400 && code == 'auto_unsupported') {
      return '本机暂不支持自动结束，可选择仅提醒';
    }
    if (error.status == 400 && code == 'unsupported') {
      return '此系统暂不支持内存保护';
    }
    if (error.status == 400) return '内存保护阈值有误';
    if (error.status == 409) return '设置已变化，请刷新后重试';
    if (error.status == 403) return '仅直接连接本机并完成授权后可更改内存保护设置';
    if (error.message.isNotEmpty) return error.message;
    return '请求失败（${error.status}）';
  }
  return '$error';
}

/// 是否為 409 版本衝突錯誤（介面需提供刷新動作）。
bool isMemoryGuardConflict(Object error) => error is ApiError && error.status == 409;

/// 會話系統卡片主文案（對應第 4 節文案；`notify_only` 與未知階段各有正確中性文案，絕不冒稱未找到）。
String memoryGuardIncidentHeadline(MemoryGuardIncident incident) {
  final name = incident.processName ?? '会话程序';
  switch (incident.outcome) {
    case MemoryGuardIncidentOutcome.killed:
      final rss = incident.rssBytes;
      if (rss != null && rss > 0) {
        return '内存不足，已结束 $name（当时占用 ${memoryText(rss)}）。会话仍在运行。';
      }
      return '内存不足，已结束 $name。会话仍在运行。';
    case MemoryGuardIncidentOutcome.signaled:
      return '已请求结束 $name，尚未确认退出。';
    case MemoryGuardIncidentOutcome.failed:
      return '未能结束程序，本机内存仍然不足。';
    case MemoryGuardIncidentOutcome.noCandidate:
      return '本机内存不足，未找到可安全结束的会话程序。';
    case MemoryGuardIncidentOutcome.notifyOnly:
      if (incident.action == 'action_budget_exhausted') return '本机内存不足，十分钟内已达到自动结束上限，本次仅提醒。';
      final rawName = incident.processName;
      final rss = incident.rssBytes;
      if (rawName != null && rss != null && rss > 0) {
        return '本机内存不足，检测到 $rawName（占用 ${memoryText(rss)}），当前为仅提醒模式，未自动结束。';
      }
      if (rawName != null) {
        return '本机内存不足，检测到 $rawName，当前为仅提醒模式，未自动结束。';
      }
      return '本机内存不足，当前为仅提醒模式，未自动结束任何程序。';
    case MemoryGuardIncidentOutcome.unknown:
      return '收到内存保护系统通知，请展开查看详情或查阅系统日志。';
  }
}

/// 將觸發路徑代碼轉為書面語中文（未知代碼顯示中性說明，不暴露英文代碼）。
String memoryGuardTriggerReasonLabel(String? reason) => switch (reason) {
  'low_available' => '可用内存低于阈值',
  'pressure' => '内存持续压力',
  'critical_low' => '危急低水位',
  _ => '内存压力持续偏高',
};

/// 格式化觸發水位摘要（含可用記憶體、門檻 L 與 PSI 壓力）。
String memoryGuardIncidentTriggerText(MemoryGuardIncident incident) {
  final parts = <String>[];
  if (incident.triggerReason != null) {
    parts.add(memoryGuardTriggerReasonLabel(incident.triggerReason));
  }
  if (incident.availableBytes != null) {
    final avail = memoryText(incident.availableBytes!);
    final threshold = incident.thresholdBytes != null ? '（阈值 ${memoryText(incident.thresholdBytes!)}）' : '';
    parts.add('可用内存 $avail$threshold');
  } else if (incident.thresholdBytes != null) {
    parts.add('阈值 ${memoryText(incident.thresholdBytes!)}');
  }
  if (incident.psiSomeAvg10 != null || incident.psiFullAvg10 != null) {
    final some = incident.psiSomeAvg10 != null ? '${_formatPercent(incident.psiSomeAvg10!)}%' : '—';
    final full = incident.psiFullAvg10 != null ? '${_formatPercent(incident.psiFullAvg10!)}%' : '—';
    parts.add('PSI some $some / full $full');
  }
  return parts.isEmpty ? '内存压力持续偏高' : parts.join(' · ');
}

/// 將動作代碼轉為書面語中文（不暴露系統訊號術語或英文代碼）。
String memoryGuardIncidentActionLabel(MemoryGuardIncident incident) => switch (incident.action) {
  'term_exited' => '已发送终止请求并确认退出',
  'kill_exited' => '已强制结束并确认退出',
  'term_sent' => '已发送终止请求，等待退出确认',
  'kill_sent' => '已发送强制结束请求，等待退出确认',
  'term_failed' || 'kill_failed' => '发送结束请求失败',
  'action_budget_exhausted' => '已达到自动结束上限，本次仅提醒',
  'notify_only' => '仅提醒，未结束程序',
  null => switch (incident.outcome) {
    MemoryGuardIncidentOutcome.killed => '结束会话工作程序并确认退出',
    MemoryGuardIncidentOutcome.signaled => '已发送终止请求，等待退出确认',
    MemoryGuardIncidentOutcome.failed => '尝试结束程序失败',
    MemoryGuardIncidentOutcome.noCandidate || MemoryGuardIncidentOutcome.notifyOnly => '仅提醒，未结束程序',
    MemoryGuardIncidentOutcome.unknown => '已记录系统处理',
  },
  _ => '已记录系统处理',
};

/// 供「将说明加入草稿」使用的純文字說明，只加入輸入框、不自動送出。
String memoryGuardIncidentDraftText(MemoryGuardIncident incident) {
  final headline = memoryGuardIncidentHeadline(incident);
  final trigger = memoryGuardIncidentTriggerText(incident);
  final action = memoryGuardIncidentActionLabel(incident);
  return '[内存保护说明] $headline 触发条件：$trigger；采用动作：$action。';
}

/// 格式化時間戳為精簡可讀時間（同一天顯示 `HH:mm:ss`，跨日顯示 `MM-DD HH:mm:ss`）。
String formatMemoryGuardTime(int atMs, {required DateTime now}) {
  if (atMs <= 0) return '—';
  final dt = DateTime.fromMillisecondsSinceEpoch(atMs);
  String two(int n) => n < 10 ? '0$n' : '$n';
  final hms = '${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)}';
  if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
    return hms;
  }
  return '${two(dt.month)}-${two(dt.day)} $hms';
}

/// 依 `incidentId` 合併或新增事故，保證同事故只留一張卡片且不倒退，依首次時間由舊到新排序。
List<MemoryGuardIncident> upsertMemoryGuardIncident(List<MemoryGuardIncident> current, MemoryGuardIncident next) {
  final index = current.indexWhere((item) => item.incidentId == next.incidentId);
  final updated = index < 0
      ? [...current, next]
      : [for (var i = 0; i < current.length; i++) i == index ? current[i].mergeWith(next) : current[i]];
  updated.sort((a, b) => a.at.compareTo(b.at));
  return updated;
}

/// 格式化壓力百分比（最多 1 位小數，整數去掉 `.0`）。
String _formatPercent(double value) {
  final fixed = value.toStringAsFixed(1);
  return fixed.endsWith('.0') ? fixed.substring(0, fixed.length - 2) : fixed;
}

/// 格式化 PSI 百分比（供設定頁顯示目前壓力值）。
String formatPsiPercent(double? value) => value == null ? '—' : '${_formatPercent(value)}%';

/// 組裝其他會話收到記憶體保護事故時的頁內提示文案（標題標明所屬會話，內文沿用第 4 節卡片文案）。
({String title, String note}) memoryGuardInAppNotice(MemoryGuardIncident incident, {String? sessionName}) {
  final name = (sessionName?.trim().isNotEmpty ?? false)
      ? sessionName!.trim()
      : (incident.sessionTitle?.trim().isNotEmpty ?? false)
      ? incident.sessionTitle!.trim()
      : null;
  final title = name != null
      ? '内存保护 · $name'
      : incident.sessionId != null
      ? '内存保护 · 会话'
      : '本机内存保护';
  return (title: title, note: memoryGuardIncidentHeadline(incident));
}

enum _MemoryGuardNotifiedPhase { initial, terminal }

/// 記憶體保護事故頁內提示去重器：
/// - 使用者正在看同一會話時不彈提示（卡片已在對話內）；
/// - 同一事故只提示一次；後續階段更新時，只有到達終態（已結束、失敗、無候選、僅提醒）才再提示一次；
/// - 到達終態後不再重複提示。
class MemoryGuardInAppNotifier {
  static const _maxEntries = 200;

  final _seen = <String, _MemoryGuardNotifiedPhase>{};

  bool shouldNotify(MemoryGuardIncident incident, {required bool viewingSameSession}) {
    final id = incident.incidentId;
    final terminal = incident.outcome.isTerminal;
    final previous = _seen[id];

    if (previous == _MemoryGuardNotifiedPhase.terminal) {
      return false;
    }

    if (previous == null) {
      _record(id, terminal ? _MemoryGuardNotifiedPhase.terminal : _MemoryGuardNotifiedPhase.initial);
      return !viewingSameSession;
    }

    // previous == initial（非終態）：僅於首次推進至終態時再次提示。
    if (!terminal) return false;
    _record(id, _MemoryGuardNotifiedPhase.terminal);
    return !viewingSameSession;
  }

  void _record(String id, _MemoryGuardNotifiedPhase phase) {
    _seen.remove(id);
    _seen[id] = phase;
    while (_seen.length > _maxEntries) {
      _seen.remove(_seen.keys.first);
    }
  }
}
