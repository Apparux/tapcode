// 執行內核層級的團隊成員記憶體上限狀態與讀寫控制器（`GET` / `PUT /api/v1/system/member-limits`）。
// 對應後端 `server/src/teams/member_limits.rs`：
// - 所有團隊共用同一份 `member_limits.v1` 設定；統籌與非團隊普通會話不受限制。
// - `"auto"` 依本機總記憶體即時換算實際生效值，`null` 為不限，數字為位元組。
// - 單飛序列保存：切換檔位立即保存、步進短暫防抖合併、文字輸入於失焦或按回車保存，離頁補送未送出的合法修改。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../api/api.dart' show Api, ApiError;
import '../api/models.dart' show Json;
import '../logic/machine.dart' show memoryText;
import '../ui/agent_pages.dart' show SaveState;

const int memberLimitMib = 1024 * 1024;
const int memberLimitGib = 1024 * memberLimitMib;
const int memberLimitMinBytes = 64 * memberLimitMib;
const int memberLimitMaxBytes = 1024 * memberLimitGib;
const int memberLimitMinMib = 64;
const int memberLimitMaxMib = 1024 * 1024;
const int memberLimitMaxAwake = 64;

int? _asInt(Object? value) => value is num ? value.toInt() : null;
bool? _asBool(Object? value) => value is bool ? value : null;
String? _asString(Object? value) => value is String ? value : null;

/// 判斷後端 `/info` 的 `capabilities` 是否宣告支援 `/system/member-limits` 接口。
/// 後端回傳字串 `'cgroup' | 'poll' | 'none'`（舊版執行內核無此欄位）。
bool supportsMemberLimits(Map<String, dynamic>? capabilities) {
  if (capabilities == null) return false;
  final raw = capabilities['memberLimits'];
  return raw is String || raw == true;
}

/// 單項記憶體上限模式：自動換算（`"auto"`）、指定位元組數、或不設上限（`null`）。
enum MemberLimitKind { auto, custom, unlimited }

@immutable
class MemberLimitValue {
  const MemberLimitValue._(this.kind, [this.bytes]);

  const MemberLimitValue.auto() : this._(MemberLimitKind.auto);
  const MemberLimitValue.bytes(int bytes) : this._(MemberLimitKind.custom, bytes);
  const MemberLimitValue.unlimited() : this._(MemberLimitKind.unlimited);

  factory MemberLimitValue.fromJson(Object? raw, {MemberLimitValue fallback = const MemberLimitValue.auto()}) {
    if (raw == null) return const MemberLimitValue.unlimited();
    if (raw == 'auto') return const MemberLimitValue.auto();
    if (raw is num) return MemberLimitValue.bytes(raw.toInt());
    return fallback;
  }

  final MemberLimitKind kind;
  final int? bytes;

  bool get isAuto => kind == MemberLimitKind.auto;
  bool get isCustom => kind == MemberLimitKind.custom;
  bool get isUnlimited => kind == MemberLimitKind.unlimited;

  int? resolve(int autoBytes) => switch (kind) {
    MemberLimitKind.auto => autoBytes,
    MemberLimitKind.custom => bytes,
    MemberLimitKind.unlimited => null,
  };

  Object? toJson() => switch (kind) {
    MemberLimitKind.auto => 'auto',
    MemberLimitKind.custom => bytes ?? memberLimitGib,
    MemberLimitKind.unlimited => null,
  };

  @override
  bool operator ==(Object other) => other is MemberLimitValue && other.kind == kind && other.bytes == bytes;

  @override
  int get hashCode => Object.hash(kind, bytes);
}

/// 成員置換空間（Swap）設定模式：禁用（`0`）、自訂上限（`> 0` 位元組）、不限（`null`）。
enum MemberSwapKind { disabled, custom, unlimited }

/// 後端算法：每人上限 `auto` = `clamp(total / 4, 1 GiB, 4 GiB)`。
int autoMemberMemoryBytes(int totalBytes) => (totalBytes ~/ 4).clamp(memberLimitGib, 4 * memberLimitGib);

/// 後端算法：成員合計上限 `auto` = `total / 100 * 45`。
int autoMembersMemoryBytes(int totalBytes) => (totalBytes ~/ 100) * 45;

/// 後端算法：喚醒門檻 `auto` = `max(1 GiB, memberBytes / 4 * 3)`。
int autoWakeAvailableBytes(int memberBytes) => math.max(memberLimitGib, (memberBytes ~/ 4) * 3);

/// 依總記憶體與當前每人／合計上限推算建議最多同時運行的成員數（至少 1 人）。
int recommendedAwakeMembers({required int totalBytes, int? membersMaxBytes, required int memberMaxBytes}) {
  if (memberMaxBytes <= 0) return 1;
  final budget = membersMaxBytes ?? autoMembersMemoryBytes(totalBytes);
  return math.max(1, budget ~/ memberMaxBytes);
}

/// 位元組換算為整數 MiB（四捨五入，至少為 0）。
int bytesToMib(int bytes) => ((bytes + (memberLimitMib ~/ 2)) ~/ memberLimitMib).clamp(0, memberLimitMaxMib);

/// 存於伺服器的成員記憶體上限設定（保留未知擴充欄位以相容未來新增項）。
@immutable
class MemberLimitsSettings {
  const MemberLimitsSettings({
    this.membersMemoryMax = const MemberLimitValue.auto(),
    this.memberMemoryMax = const MemberLimitValue.auto(),
    this.memberSwapMax = 0,
    this.wakeMinAvailable = const MemberLimitValue.auto(),
    this.maxAwakeMembers,
    this.extra = const {},
  });

  factory MemberLimitsSettings.fromJson(Json? json) {
    if (json == null) return const MemberLimitsSettings();
    const known = {'membersMemoryMax', 'memberMemoryMax', 'memberSwapMax', 'wakeMinAvailable', 'maxAwakeMembers'};
    final extra = <String, dynamic>{
      for (final entry in json.entries)
        if (!known.contains(entry.key)) entry.key: entry.value,
    };
    return MemberLimitsSettings(
      membersMemoryMax: json.containsKey('membersMemoryMax')
          ? MemberLimitValue.fromJson(json['membersMemoryMax'])
          : const MemberLimitValue.auto(),
      memberMemoryMax: json.containsKey('memberMemoryMax')
          ? MemberLimitValue.fromJson(json['memberMemoryMax'])
          : const MemberLimitValue.auto(),
      memberSwapMax: json.containsKey('memberSwapMax') ? _asInt(json['memberSwapMax']) : 0,
      wakeMinAvailable: json.containsKey('wakeMinAvailable')
          ? MemberLimitValue.fromJson(json['wakeMinAvailable'])
          : const MemberLimitValue.auto(),
      maxAwakeMembers: _asInt(json['maxAwakeMembers']),
      extra: extra,
    );
  }

  final MemberLimitValue membersMemoryMax;
  final MemberLimitValue memberMemoryMax;
  final int? memberSwapMax;
  final MemberLimitValue wakeMinAvailable;
  final int? maxAwakeMembers;
  final Map<String, dynamic> extra;

  MemberSwapKind get swapKind {
    final swap = memberSwapMax;
    if (swap == null) return MemberSwapKind.unlimited;
    if (swap == 0) return MemberSwapKind.disabled;
    return MemberSwapKind.custom;
  }

  MemberLimitsSettings copyWith({
    MemberLimitValue? membersMemoryMax,
    MemberLimitValue? memberMemoryMax,
    Object? memberSwapMax = _sentinel,
    MemberLimitValue? wakeMinAvailable,
    Object? maxAwakeMembers = _sentinel,
  }) => MemberLimitsSettings(
    membersMemoryMax: membersMemoryMax ?? this.membersMemoryMax,
    memberMemoryMax: memberMemoryMax ?? this.memberMemoryMax,
    memberSwapMax: identical(memberSwapMax, _sentinel) ? this.memberSwapMax : memberSwapMax as int?,
    wakeMinAvailable: wakeMinAvailable ?? this.wakeMinAvailable,
    maxAwakeMembers: identical(maxAwakeMembers, _sentinel) ? this.maxAwakeMembers : maxAwakeMembers as int?,
    extra: extra,
  );

  /// 依指定總記憶體計算實際生效的上限（與後端 `MemberLimits::effective` 一致）。
  MemberLimitsEffective effectiveFor(int? totalBytes) {
    if (totalBytes == null || totalBytes <= 0) {
      return MemberLimitsEffective(
        membersMemoryMax: membersMemoryMax.isCustom ? membersMemoryMax.bytes : null,
        memberMemoryMax: memberMemoryMax.isCustom ? memberMemoryMax.bytes : null,
        memberSwapMax: memberSwapMax,
        wakeMinAvailable: wakeMinAvailable.isCustom ? wakeMinAvailable.bytes : null,
        maxAwakeMembers: maxAwakeMembers,
      );
    }
    final member = memberMemoryMax.resolve(autoMemberMemoryBytes(totalBytes));
    final wakeBase = member ?? autoMemberMemoryBytes(totalBytes);
    return MemberLimitsEffective(
      membersMemoryMax: membersMemoryMax.resolve(autoMembersMemoryBytes(totalBytes)),
      memberMemoryMax: member,
      memberSwapMax: memberSwapMax,
      wakeMinAvailable: wakeMinAvailable.resolve(autoWakeAvailableBytes(wakeBase)),
      maxAwakeMembers: maxAwakeMembers,
    );
  }

  Json toJson() => {
    ...extra,
    'membersMemoryMax': membersMemoryMax.toJson(),
    'memberMemoryMax': memberMemoryMax.toJson(),
    'memberSwapMax': memberSwapMax,
    'wakeMinAvailable': wakeMinAvailable.toJson(),
    'maxAwakeMembers': maxAwakeMembers,
  };

  @override
  bool operator ==(Object other) =>
      other is MemberLimitsSettings &&
      other.membersMemoryMax == membersMemoryMax &&
      other.memberMemoryMax == memberMemoryMax &&
      other.memberSwapMax == memberSwapMax &&
      other.wakeMinAvailable == wakeMinAvailable &&
      other.maxAwakeMembers == maxAwakeMembers;

  @override
  int get hashCode => Object.hash(membersMemoryMax, memberMemoryMax, memberSwapMax, wakeMinAvailable, maxAwakeMembers);
}

const Object _sentinel = Object();

/// 依本機總記憶體換算後的實際生效上限。
@immutable
class MemberLimitsEffective {
  const MemberLimitsEffective({
    this.membersMemoryMax,
    this.memberMemoryMax,
    this.memberSwapMax,
    this.wakeMinAvailable,
    this.maxAwakeMembers,
  });

  factory MemberLimitsEffective.fromJson(Json? json) {
    if (json == null) return const MemberLimitsEffective();
    return MemberLimitsEffective(
      membersMemoryMax: _asInt(json['membersMemoryMax']),
      memberMemoryMax: _asInt(json['memberMemoryMax']),
      memberSwapMax: _asInt(json['memberSwapMax']),
      wakeMinAvailable: _asInt(json['wakeMinAvailable']),
      maxAwakeMembers: _asInt(json['maxAwakeMembers']),
    );
  }

  final int? membersMemoryMax;
  final int? memberMemoryMax;
  final int? memberSwapMax;
  final int? wakeMinAvailable;
  final int? maxAwakeMembers;
}

/// `GET` / `PUT /api/v1/system/member-limits` 的完整檢視回應。
@immutable
class MemberLimitsView {
  const MemberLimitsView({
    required this.settings,
    this.effective,
    this.memTotal,
    this.capability = 'none',
    this.wakeCheck = false,
    this.reason,
    this.writable = true,
  });

  factory MemberLimitsView.fromJson(Json json) {
    final rawSettings = json['settings'];
    final rawEffective = json['effective'];
    final rawReason = _asString(json['reason'])?.trim();
    return MemberLimitsView(
      settings: MemberLimitsSettings.fromJson(rawSettings is Map ? rawSettings.cast<String, dynamic>() : null),
      effective: rawEffective is Map ? MemberLimitsEffective.fromJson(rawEffective.cast<String, dynamic>()) : null,
      memTotal: _asInt(json['memTotal']),
      capability: _asString(json['capability']) ?? 'none',
      // 舊版執行內核未提供 wakeCheck 欄位時照舊視為未啟用喚醒前檢查。
      wakeCheck: _asBool(json['wakeCheck']) ?? false,
      reason: rawReason != null && rawReason.isNotEmpty ? rawReason : null,
      writable: _asBool(json['writable']) ?? true,
    );
  }

  final MemberLimitsSettings settings;
  final MemberLimitsEffective? effective;
  final int? memTotal;
  final String capability;

  /// 執行內核是否在喚醒團隊成員前檢查可用記憶體與同時醒著的人數（與 [capability] 獨立；舊版缺省為 false）。
  final bool wakeCheck;

  /// [capability] 為 `none` 時的簡體中文原因（例如 `已由 TAP_CODE_MEMBER_LIMITS=off 关闭`）；其他情況為 null。
  final String? reason;
  final bool writable;
}

/// 驗證成員記憶體上限各欄位，回傳欄位鍵至簡體中文書面語錯誤訊息；全部合法時回傳空表。
Map<String, String> validateMemberLimitsFields(MemberLimitsSettings settings) {
  final errors = <String, String>{};
  void checkLimit(String key, MemberLimitValue limit, String label) {
    if (limit.isCustom) {
      final b = limit.bytes ?? -1;
      if (b < memberLimitMinBytes || b > memberLimitMaxBytes) {
        errors[key] = '$label应在 64 MB 至 1 TB 之间';
      }
    }
  }

  checkLimit('membersMemoryMax', settings.membersMemoryMax, '成员合计上限');
  checkLimit('memberMemoryMax', settings.memberMemoryMax, '每人上限');
  checkLimit('wakeMinAvailable', settings.wakeMinAvailable, '唤醒门槛');

  if (settings.memberMemoryMax.isCustom &&
      settings.membersMemoryMax.isCustom &&
      !errors.containsKey('memberMemoryMax') &&
      !errors.containsKey('membersMemoryMax')) {
    if (settings.memberMemoryMax.bytes! > settings.membersMemoryMax.bytes!) {
      errors['memberMemoryMax'] = '每人上限不能高于成员合计上限';
    }
  }

  if (settings.memberSwapMax case final swap?) {
    if (swap < 0 || swap > memberLimitMaxBytes) {
      errors['memberSwapMax'] = '成员置换上限应在 0 至 1 TB 之间';
    }
  }

  if (settings.maxAwakeMembers case final count?) {
    if (count < 1 || count > memberLimitMaxAwake) {
      errors['maxAwakeMembers'] = '最多同时醒着的成员数应为 1 至 64';
    }
  }

  return errors;
}

/// 將 `GET` / `PUT /system/member-limits` 的例外轉為面向使用者的簡體中文書面語。
String memberLimitsErrorMessage(Object error) {
  if (error is ApiError) {
    if (error.status == 403) return '仅直接连接本机并完成授权后可更改成员内存上限';
    if (error.message.isNotEmpty) return error.message;
    return '请求失败（${error.status}）';
  }
  return '$error';
}

/// 格式化選中「自动」時的標籤（例如 `自动（2.6 GB）`；尚無總記憶體時回傳 `自动`）。
String formatAutoLimitLabel(int? autoBytes) =>
    autoBytes != null && autoBytes > 0 ? '自动（${memoryText(autoBytes.toDouble())}）' : '自动';

/// 格式化目前生效的記憶體上限值（`null` 為 `不限`）。
String formatEffectiveLimitBytes(int? bytes) => bytes == null ? '不限' : memoryText(bytes.toDouble());

/// 格式化目前生效的置換上限值。
String formatEffectiveSwapBytes(int? bytes) {
  if (bytes == null) return '不限';
  if (bytes == 0) return '0 MB（禁用置换）';
  return memoryText(bytes.toDouble());
}

/// 成員記憶體上限讀寫與單飛自動保存控制器。
class MemberLimitsController extends ChangeNotifier {
  MemberLimitsController({
    required this.api,
    this.viewingRelay = false,
    this.supportedByInfo = true,
    this.stepDebounce = const Duration(milliseconds: 350),
  });

  Api api;
  bool viewingRelay;
  bool supportedByInfo;
  final Duration stepDebounce;

  MemberLimitsView? _view;
  MemberLimitsSettings _draft = const MemberLimitsSettings();
  Map<String, String> _fieldErrors = const {};

  bool _loading = true;
  bool _unsupported = false;
  String? _readError;
  SaveState _saveState = SaveState.idle;
  String _saveText = '更改自动保存至本机设置';
  bool _canRetry = false;

  int _epoch = 0;
  int _loadSeq = 0;
  bool _inFlight = false;
  bool _pendingSave = false;
  MemberLimitsSettings? _inFlightSettings;
  ({Api api, MemberLimitsSettings settings})? _disposeFollowUp;
  Timer? _stepTimer;
  bool _disposed = false;

  MemberLimitsView? get view => _view;
  MemberLimitsSettings get draft => _draft;
  Map<String, String> get fieldErrors => _fieldErrors;
  bool get loading => _loading;
  bool get unsupported => _unsupported || !supportedByInfo;
  String? get readError => _readError;
  SaveState get saveState => _saveState;
  String get saveText => _saveText;
  bool get canRetry => _canRetry;

  bool get editable {
    final current = _view;
    if (unsupported || current == null) return false;
    if (viewingRelay || !current.writable) return false;
    return true;
  }

  /// 更新連線來源（切換伺服器時重置舊狀態並重新載入）。
  void updateSource({required Api api, required bool viewingRelay, required bool supportedByInfo}) {
    final changed = this.api != api || this.supportedByInfo != supportedByInfo;
    this.api = api;
    this.viewingRelay = viewingRelay;
    this.supportedByInfo = supportedByInfo;
    if (changed) {
      _epoch++;
      _stepTimer?.cancel();
      _stepTimer = null;
      _inFlight = false;
      _pendingSave = false;
      _inFlightSettings = null;
      _disposeFollowUp = null;
      _view = null;
      _draft = const MemberLimitsSettings();
      _fieldErrors = const {};
      _unsupported = !supportedByInfo;
      _readError = null;
      _canRetry = false;
      _saveState = SaveState.idle;
      _saveText = '更改自动保存至本机设置';
      if (supportedByInfo) {
        unawaited(load());
      } else {
        _loading = false;
        _notify();
      }
    } else {
      _notify();
    }
  }

  Future<void> load({bool userTriggered = false}) async {
    if (!supportedByInfo) {
      _unsupported = true;
      _loading = false;
      _notify();
      return;
    }
    final epoch = _epoch;
    final seq = ++_loadSeq;
    _stepTimer?.cancel();
    _stepTimer = null;
    _pendingSave = false;
    _loading = true;
    _readError = null;
    _canRetry = false;
    _notify();

    try {
      final json = await api.get<Map<String, dynamic>>('/system/member-limits');
      if (_disposed || epoch != _epoch || seq != _loadSeq) return;
      final loaded = MemberLimitsView.fromJson(json);
      _view = loaded;
      _draft = loaded.settings;
      _fieldErrors = const {};
      _unsupported = false;
      _loading = false;
      _readError = null;
      _canRetry = false;
      _saveState = SaveState.idle;
      _saveText = '更改自动保存至本机设置';
      _notify();
    } on ApiError catch (error) {
      if (_disposed || epoch != _epoch || seq != _loadSeq) return;
      _loading = false;
      if (error.status == 404) {
        // 舊版執行內核沒有此接口時優雅降級，不報錯。
        _unsupported = true;
        _readError = null;
      } else if (_view == null || userTriggered) {
        _readError = memberLimitsErrorMessage(error);
      }
      _notify();
    } catch (error) {
      if (_disposed || epoch != _epoch || seq != _loadSeq) return;
      _loading = false;
      if (_view == null || userTriggered) {
        _readError = memberLimitsErrorMessage(error);
      }
      _notify();
    }
  }

  /// 切換分段選項（如 `自动` / `自定义` / `不限`）：立即驗證並排入單飛保存。
  void selectImmediate(MemberLimitsSettings next) {
    if (!editable) return;
    _stepTimer?.cancel();
    _stepTimer = null;
    final errors = validateMemberLimitsFields(next);
    _draft = next;
    _fieldErrors = errors;
    _canRetry = false;
    if (errors.isNotEmpty) {
      _saveState = SaveState.error;
      _saveText = '保存失败：${errors.values.first}';
      _notify();
      return;
    }
    _notify();
    enqueueSave();
  }

  /// 步進器（`-/+`）調整數值：先更新畫面，短暫防抖合併後送出保存。
  void stepTo(MemberLimitsSettings next) {
    if (!editable) return;
    final errors = validateMemberLimitsFields(next);
    _draft = next;
    _fieldErrors = errors;
    _canRetry = false;
    if (errors.isNotEmpty) {
      _saveState = SaveState.error;
      _saveText = '保存失败：${errors.values.first}';
    }
    _notify();
    _stepTimer?.cancel();
    if (errors.isNotEmpty) return;
    _stepTimer = Timer(stepDebounce, () {
      _stepTimer = null;
      if (!_disposed) enqueueSave();
    });
  }

  /// 文字框輸入中：只更新草稿與本地欄位錯誤，不在打字中途送出請求。
  void editFieldText(String fieldKey, String raw, MemberLimitsSettings Function(int parsedValue) apply) {
    if (!editable) return;
    final parsed = int.tryParse(raw.trim());
    if (parsed == null) {
      _fieldErrors = {..._fieldErrors, fieldKey: '请输入整数'};
      _saveState = SaveState.error;
      _saveText = '保存失败：请输入整数';
      _canRetry = false;
      _notify();
      return;
    }
    final next = apply(parsed);
    final errors = validateMemberLimitsFields(next);
    _draft = next;
    _fieldErrors = errors;
    _canRetry = false;
    if (errors.isNotEmpty) {
      _saveState = SaveState.error;
      _saveText = '保存失败：${errors.values.first}';
    } else if (_saveState == SaveState.error) {
      _saveState = SaveState.idle;
      _saveText = '更改自动保存至本机设置';
    }
    _notify();
  }

  /// 文字框失焦或按回車：若合法且與已存值不同，立即排入保存。
  void commitField() {
    if (!editable || _fieldErrors.isNotEmpty) return;
    final current = _view;
    if (current == null) return;
    if (_inFlight) {
      if (_draft != _inFlightSettings) {
        _pendingSave = true;
      }
      return;
    }
    if (_draft == current.settings && _saveState != SaveState.error) return;
    enqueueSave();
  }

  void enqueueSave() {
    if (!editable || _view == null) return;
    if (_fieldErrors.isNotEmpty) return;
    final errors = validateMemberLimitsFields(_draft);
    if (errors.isNotEmpty) {
      _fieldErrors = errors;
      _saveState = SaveState.error;
      _saveText = '保存失败：${errors.values.first}';
      _canRetry = false;
      _notify();
      return;
    }
    if (_inFlight) {
      _pendingSave = true;
      return;
    }
    unawaited(_runSingleFlightSave());
  }

  Future<void> _runSingleFlightSave() async {
    final current = _view;
    if (current == null || !editable) return;
    final epoch = _epoch;
    final sent = _draft;
    _inFlight = true;
    _pendingSave = false;
    _inFlightSettings = sent;
    _saveState = SaveState.saving;
    _saveText = '正在保存…';
    _canRetry = false;
    _notify();

    try {
      final json = await api.put<Map<String, dynamic>>('/system/member-limits', sent.toJson());
      final updated = MemberLimitsView.fromJson(json);
      if (_disposed || epoch != _epoch) {
        final tail = _disposeFollowUp;
        _disposeFollowUp = null;
        if (tail != null && tail.settings != updated.settings) {
          unawaited(
            tail.api
                .put<Map<String, dynamic>>('/system/member-limits', tail.settings.toJson())
                .catchError((Object _) => const <String, dynamic>{}),
          );
        }
        return;
      }

      final hasNewerEdit = _pendingSave || (_stepTimer?.isActive ?? false) || _fieldErrors.isNotEmpty || _draft != sent;
      _inFlight = false;
      _inFlightSettings = null;

      if (hasNewerEdit) {
        final shouldFollowUp = _pendingSave && !(_stepTimer?.isActive ?? false) && _fieldErrors.isEmpty;
        _pendingSave = false;
        _view = updated;
        _canRetry = false;
        if (!shouldFollowUp && _fieldErrors.isEmpty) {
          _saveState = SaveState.ok;
          _saveText = '已保存';
        }
        _notify();
        if (shouldFollowUp) {
          unawaited(_runSingleFlightSave());
        }
        return;
      }

      _view = updated;
      _draft = updated.settings;
      _fieldErrors = const {};
      _canRetry = false;
      _saveState = SaveState.ok;
      _saveText = '已保存';
      _notify();
    } catch (error) {
      _disposeFollowUp = null;
      if (_disposed || epoch != _epoch) return;
      _inFlight = false;
      _inFlightSettings = null;
      _pendingSave = false;
      _canRetry = true;
      _saveState = SaveState.error;
      _saveText = '保存失败：${memberLimitsErrorMessage(error)}';
      _notify();
    }
  }

  /// 離開頁面時若有已通過驗證但尚未保存的更改，立即送出 PUT；若目前已有 PUT 在途，記下最新草稿待在途請求返回後補送。
  void _flushOnDispose() {
    final current = _view;
    final hadPendingStep = _stepTimer?.isActive ?? false;
    _stepTimer?.cancel();
    _stepTimer = null;
    if (!editable || current == null || _fieldErrors.isNotEmpty) return;
    if (validateMemberLimitsFields(_draft).isNotEmpty) return;
    if (_inFlight) {
      if (hadPendingStep || _pendingSave || _draft != _inFlightSettings) {
        _disposeFollowUp = (api: api, settings: _draft);
      }
      return;
    }
    final dirty = hadPendingStep || _pendingSave || _draft != current.settings;
    if (!dirty) return;
    unawaited(
      api
          .put<Map<String, dynamic>>('/system/member-limits', _draft.toJson())
          .catchError((Object _) => const <String, dynamic>{}),
    );
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _flushOnDispose();
    _disposed = true;
    _stepTimer?.cancel();
    super.dispose();
  }
}
