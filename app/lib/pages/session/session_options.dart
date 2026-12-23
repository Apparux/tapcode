// 輸入卡上的審批模式、模型與思考強度（含速度）的選單，以及 CLI 自己的選單。對應 web/src/SessionOptions.tsx 的
// `part: 'mode' | 'model'`、web/src/SessionView.tsx 的 cliMenu 與 web/src/MenuSheet.tsx 的 MenuPopover：
// - 列什麼、選了怎麼換照 CLI 的適配器（cli/<id>_session.dart：Claude Code 送 /model、/effort、/fast，按 Shift+Tab
//   換審批模式；Codex 在背景替你走一次 /model、/permissions），不改任何設定檔。
// - CLI 的選單（「其他模型…」、背景替你選走不下去時停在的那一層）從那顆膠囊彈出，一項一行，CLI 標了目前使用的
//   打勾；點外面就是收起（替你按 Esc 退出 CLI 的選單）。
// - CLI 自己開的選單（換模型時的確認）列在等你的卡片上（見 [waiting]）。
// - 剛改過、紀錄還沒寫到的設定先照改的顯示（[override]），紀錄更新後以紀錄為準。
// 還沒做的：CLI 選單裡推理強度那一層畫成滑桿（網頁端的 menuSlider）、「在终端里操作」（終端畫面還沒做）。
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../api/models.dart' show AgentModels, Session;
import '../../api/stream.dart';
import '../../cli/agy.dart' show agy;
import '../../cli/agy_auto_mode.dart';
import '../../cli/agy_screen.dart' show agyFamilyKey;
import '../../cli/agy_session.dart'
    show AgySession, agyEffortCase, agyEffortLabels, agyLabelEffort, agySlugEffort, isAgyAuthenticatingStatusLine;
import '../../cli/index.dart';
import '../../cli/session.dart';
import '../../logic/cli_menu.dart';
import '../../logic/transcript.dart' show CliStatus, effortLabels;
import '../../state/cli_menu_controller.dart';
import '../../state/prefs.dart';
import '../../state/session_terminal.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/icon.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/option_menu.dart';
import 'agy_auto_sheet.dart' show showAgyAutoSheet;
import 'composer.dart' show agentName;

/// 選項列這一刻的值（照 statusLine、紀錄與剛改的）。
typedef OptionValues = ({String? mode, String model, String? effort, bool fast});

/// 選單從哪一顆膠囊彈出。
enum OptionAnchor { mode, model, effort }

/// CLI 在等你、讀了這麼久還讀不到它的選單，等你卡片就從「正在读取选项…」改寫「未能识别选项」（網頁端 SessionView 的
/// MENU_WAIT）。對話頁不露出終端。
const menuWait = Duration(milliseconds: 1500);

class _CachedAgentModels {
  _CachedAgentModels(this.models, this.at);

  AgentModels models;
  DateTime at;
}

final _spaceModelsCache = Expando<Map<String, _CachedAgentModels>>('spaceAgentModels');

Map<String, _CachedAgentModels> _modelsCacheFor(Object space) =>
    _spaceModelsCache[space] ??= <String, _CachedAgentModels>{};

/// Antigravity 單會話重新連接換模型／強度時記下的目標，供接替新會話收到首次完成認證的 statusLine 後核對是否生效。
class AgyModelSwitchTarget {
  const AgyModelSwitchTarget({this.requestedModel, this.requestedEffort, required this.recordedAt});

  final String? requestedModel;
  final String? requestedEffort;
  final DateTime recordedAt;
}

class _AgyModelSwitchStore {
  final byOldSession = <String, AgyModelSwitchTarget>{};
  final byNewSession = <String, AgyModelSwitchTarget>{};
}

const _agySwitchHandoffTtl = Duration(minutes: 15);
final _agyModelSwitchStores = Expando<_AgyModelSwitchStore>('agyModelSwitchStore');

_AgyModelSwitchStore _switchStoreFor(Object space) => _agyModelSwitchStores[space] ??= _AgyModelSwitchStore();

void _pruneAgyModelSwitchStore(_AgyModelSwitchStore store, DateTime now) {
  store.byOldSession.removeWhere((_, entry) => now.difference(entry.recordedAt) > _agySwitchHandoffTtl);
  store.byNewSession.removeWhere((_, entry) => now.difference(entry.recordedAt) > _agySwitchHandoffTtl);
  while (store.byOldSession.length > 32) {
    store.byOldSession.remove(store.byOldSession.keys.first);
  }
  while (store.byNewSession.length > 32) {
    store.byNewSession.remove(store.byNewSession.keys.first);
  }
}

/// 記錄 Antigravity 重新連接請求的目標模型與強度。
void recordAgyModelSwitch(
  Object space, {
  required String oldSessionId,
  String? newSessionId,
  String? requestedModel,
  String? requestedEffort,
}) {
  final model = requestedModel?.trim();
  final effort = requestedEffort?.trim().toLowerCase();
  if ((model == null || model.isEmpty) && (effort == null || effort.isEmpty)) return;
  final now = clock.now();
  final store = _switchStoreFor(space);
  _pruneAgyModelSwitchStore(store, now);
  final target = AgyModelSwitchTarget(
    requestedModel: model != null && model.isNotEmpty ? model : null,
    requestedEffort: effort != null && effort.isNotEmpty ? effort : null,
    recordedAt: now,
  );
  if (oldSessionId.isNotEmpty) {
    store.byOldSession[oldSessionId] = target;
  }
  if (newSessionId != null && newSessionId.isNotEmpty) {
    store.byNewSession[newSessionId] = target;
  }
}

/// 讀取接替會話待核對的模型切換目標（尚未完成認證時保留，不提前移除）。
AgyModelSwitchTarget? peekAgyModelSwitch(Object space, {required String sessionId, String? replacesId}) {
  final store = _agyModelSwitchStores[space];
  if (store == null) return null;
  _pruneAgyModelSwitchStore(store, clock.now());
  if (sessionId.isNotEmpty) {
    final direct = store.byNewSession[sessionId];
    if (direct != null) return direct;
  }
  if (replacesId != null && replacesId.isNotEmpty) {
    return store.byOldSession[replacesId];
  }
  return null;
}

/// 讀取目前仍在執行的舊會話所排定的模型切換目標（供排定中提示條顯示目標名稱，不影響接替會話的核對）。
AgyModelSwitchTarget? peekPendingAgyModelSwitch(Object space, {required String sessionId}) {
  if (sessionId.isEmpty) return null;
  final store = _agyModelSwitchStores[space];
  if (store == null) return null;
  _pruneAgyModelSwitchStore(store, clock.now());
  return store.byOldSession[sessionId];
}

/// 組合給使用者看得到的切換目標名稱（例如 `Gemini Neon (High)` 或 `思考强度 高`）。
String? agyModelSwitchTargetLabel({String? model, String? effort}) {
  final reqModel = model?.trim();
  final reqEffort = effort?.trim().toLowerCase();
  if (reqModel != null && reqModel.isNotEmpty) {
    if (reqEffort != null &&
        reqEffort.isNotEmpty &&
        agyLabelEffort(reqModel) == null &&
        agySlugEffort(reqModel) == null) {
      return '$reqModel (${agyEffortCase(reqEffort)})';
    }
    return reqModel;
  }
  if (reqEffort != null && reqEffort.isNotEmpty) {
    final label = agyEffortLabels[reqEffort] ?? effortLabels[reqEffort] ?? reqEffort;
    return '思考强度 $label';
  }
  return null;
}

/// 清除已核對或已取消的模型切換目標。
void clearAgyModelSwitch(Object space, {String? oldSessionId, String? newSessionId}) {
  final store = _agyModelSwitchStores[space];
  if (store == null) return;
  if (oldSessionId != null && oldSessionId.isNotEmpty) {
    store.byOldSession.remove(oldSessionId);
  }
  if (newSessionId != null && newSessionId.isNotEmpty) {
    store.byNewSession.remove(newSessionId);
  }
}

/// 比對接替會話首次非 `authenticating` 的 statusLine 是否已切換至請求的模型家族與強度：
/// - `settled == false`：statusLine 尚未就緒或仍在 `authenticating`，呼叫端應等待後續更新；
/// - `settled == true`：已完成核對，`success` 非空表示切換生效，`notice` 非空代表 CLI 未切換至目標。
({bool settled, String? notice, String? success}) verifyAgyModelSwitch(
  AgyModelSwitchTarget target,
  Map<String, dynamic>? statusLine,
) {
  if (statusLine == null || statusLine['product'] != 'antigravity' || isAgyAuthenticatingStatusLine(statusLine)) {
    return (settled: false, notice: null, success: null);
  }
  String? nonEmpty(Object? value) => value is String && value.trim().isNotEmpty ? value.trim() : null;
  final modelMap = statusLine['model'] is Map ? statusLine['model'] as Map : null;
  final actualDisplay = nonEmpty(modelMap?['display_name']);
  final actualId = nonEmpty(modelMap?['id']);
  final actualLabel = actualDisplay ?? actualId;
  if (actualLabel == null) {
    return (settled: false, notice: null, success: null);
  }
  final topEffort = statusLine['effort'] is Map
      ? nonEmpty((statusLine['effort'] as Map)['level'])
      : nonEmpty(statusLine['effort']);
  final modelEffort = nonEmpty(modelMap?['effort']);
  final actualEffort =
      (topEffort ?? modelEffort)?.toLowerCase() ??
      agyLabelEffort(actualLabel) ??
      agySlugEffort(actualId) ??
      agySlugEffort(actualLabel);

  final reqModel = nonEmpty(target.requestedModel);
  final reqEffort =
      nonEmpty(target.requestedEffort)?.toLowerCase() ??
      (reqModel == null ? null : (agyLabelEffort(reqModel) ?? agySlugEffort(reqModel)));

  final reqKey = reqModel == null ? '' : agyFamilyKey(reqModel);
  final displayKey = actualDisplay == null ? '' : agyFamilyKey(actualDisplay);
  final idKey = actualId == null ? '' : agyFamilyKey(actualId);
  final familyMatched = reqKey.isEmpty || reqKey == displayKey || reqKey == idKey;
  final effortMatched = reqEffort == null || actualEffort == null || reqEffort == actualEffort;
  final shownActual = familyMatched && agyLabelEffort(actualLabel) == null && actualEffort != null
      ? '$actualLabel (${agyEffortCase(actualEffort)})'
      : actualLabel;
  if (familyMatched && effortMatched) {
    return (settled: true, notice: null, success: '已切换到 $shownActual');
  }

  final String targetLabel;
  if (reqModel != null) {
    targetLabel = target.requestedEffort != null && agyLabelEffort(reqModel) == null && agySlugEffort(reqModel) == null
        ? '$reqModel (${agyEffortCase(target.requestedEffort!)})'
        : reqModel;
  } else if (reqEffort != null) {
    targetLabel = agyEffortLabels[reqEffort] ?? effortLabels[reqEffort] ?? reqEffort;
  } else {
    targetLabel = '所选模型';
  }
  return (settled: true, notice: '未能切换到「$targetLabel」，当前使用「$shownActual」', success: null);
}

class SessionOptions extends ChangeNotifier implements SessionDriver {
  SessionOptions({
    required this.space,
    required this.agent,
    required this.stream,
    required this.terminal,
    required this.prefs,
    required this.onRun,
    required this.onNotice,
    required this.onFlash,
    required this.onSettle,
    this.onAnswered,
    this.onTerminal,
    this.onRewound,
    this.onReconnect,
    this.sessionId,
    this.onReplaced,
    this.inputOwner,
    this.agyPollInterval = const Duration(milliseconds: 800),
    this.agyPollAttempts = 15,
  }) : _sessionId = sessionId ?? stream.session {
    cliMenu = CliMenuController(_Io(this), onFallback: _fallback, onDone: _done, readMenu: _cli?.readMenu ?? parseMenu)
      ..addListener(_menuChanged);
    if (_cli?.monitorMenu ?? false) terminal.addListener(_watchNativeMenu);
    if (_modelsCacheFor(space)[agent] case final cached?) {
      models = cached.models;
      _modelsAt = cached.at;
    }
    final sid = _sessionId;
    if (agent == 'agy' && sid != null && sid.isNotEmpty) {
      // 僅消費重連交接給接替會話的一次性快取（讀到即刪），且只寫入 agyAutoStatus、不寫 overrides。
      if (takeAgyAutoHandoff(space, sid) case final handoff?) {
        agyAutoStatus = handoff;
      }
      _unsubAgyAuto = listenAgyAutoStatus(space, sid, _onPublishedAgyAutoStatus);
    }
  }

  final ServerSpace space;
  final String agent;
  final SessionStream stream;
  final SessionTerminal terminal;
  final Prefs? prefs;
  final String? sessionId;
  final String? _sessionId;
  VoidCallback? _unsubAgyAuto;

  /// Antigravity Auto 模式重新連接產生新會話時的切換回呼。
  final ValueChanged<Session>? onReplaced;

  /// 目前分頁與輸入權憑證（呼叫 POST /agents/agy/auto-mode 帶 sessionId 時核對）。
  final ({String page, String? ownerKey}) Function()? inputOwner;

  /// Auto 模式重連後輪詢驗證實際模式的間隔與次數（供元件測試覆寫以加速）。
  final Duration agyPollInterval;
  final int agyPollAttempts;

  /// 送出一個斜杠命令（跟從輸入卡送出一樣）。
  final Future<bool> Function(String command) onRun;
  final ValueChanged<String> onNotice;
  final ValueChanged<String> onFlash;
  final VoidCallback onSettle;

  /// 等你的卡片上列的 CLI 選單選好了（選單已從畫面上消失）：CLI 回報不再等你之前，不再露出等你的卡片。
  final VoidCallback? onAnswered;

  /// 切到終端畫面讓你在 CLI 自己的選單裡選（讀不到選單時）。
  final VoidCallback? onTerminal;

  /// 回到某一輪之前選好了動作（CLI 的動作選單已從畫面上消失；網頁端 SessionView 的 finishRewind）。
  final ValueChanged<List<MenuStep>>? onRewound;

  /// 換模型、強度並重新連接這個會話（見 [SessionDriver.reconnectWith]）。
  final Future<void> Function({String? model, String? effort})? onReconnect;

  late final CliMenuController cliMenu;

  /// 剛改過、紀錄還沒寫到的設定（網頁端的 override；Dart 裡這個名稱會蓋掉 `@override`）。
  OptionOverride overrides = const OptionOverride();

  /// CLI 的選單從哪一顆膠囊彈出（null：CLI 自己開的，列在等你的卡片上）。
  OptionAnchor? anchor;
  final _popovers = {for (final anchor in OptionAnchor.values) anchor: OptionMenuController()};

  /// CLI 自己的模型清單（後端問它，跟它的 /model 選單一樣）：讀過一次，一分鐘內不再讀。
  AgentModels? models;
  DateTime? _modelsAt;
  DateTime? _modelsTriedAt;
  Future<void>? _modelsRequest;

  /// 問過了、確定讀不到模型清單（讀回空的、出錯），而且之前也沒有讀到過。
  var _modelsFailed = false;
  var _disposed = false;

  /// 最近一次向後端查詢 Antigravity Auto 模式的可用性與實際模式。
  AgyAutoStatus? agyAutoStatus;
  Future<AgyAutoStatus?>? _agyAutoRequest;
  var _checkingAgyAuto = false;
  var _agyAutoFailures = 0;
  DateTime? _agyAutoRetryAfter;

  bool get _supportsAgyAutoMode => agent == 'agy' && space.capabilities['agentAutoMode'] == true;

  void _onPublishedAgyAutoStatus(AgyAutoStatus status) {
    if (_disposed) return;
    _agyAutoFailures = 0;
    _agyAutoRetryAfter = null;
    _adoptAgyAutoStatus(status, notify: true, updateOverride: true);
  }

  void _adoptAgyAutoStatus(AgyAutoStatus status, {bool notify = true, bool updateOverride = false}) {
    agyAutoStatus = status;
    if (!status.available && overrides.mode == 'auto') {
      overrides = OptionOverride(
        mode: status.mode != null && status.mode != 'auto' ? status.mode : null,
        modeText: overrides.modeText,
        model: overrides.model,
        effort: overrides.effort,
        fast: overrides.fast,
      );
    } else if (updateOverride && status.isAutoActive) {
      overrides = overrides.merge(const OptionOverride(mode: 'auto'), clearModeText: true);
    } else if (status.mode != null && status.mode != 'auto' && overrides.mode == 'auto') {
      overrides = overrides.merge(OptionOverride(mode: status.mode), clearModeText: true);
    }
    if (_sessionId != null && _sessionId.isNotEmpty) {
      updateAgyAutoMemberCheck(space, _sessionId, status);
    }
    if (notify) _notify();
  }

  /// 查詢 Antigravity Auto 模式可用性（啟動主動查、打開審批模式選單或點擊 Auto 前呼叫）。
  /// 非強制呼叫遇到查詢失敗時依 [agyAutoFailureBackoff] 退避，避免紀錄或伺服器變動頻繁重打接口。
  Future<AgyAutoStatus?> ensureAgyAutoMode({bool force = false}) {
    if (!_supportsAgyAutoMode) return Future.value(null);
    if (!force && agyAutoStatus != null) return Future.value(agyAutoStatus);
    if (!force && _agyAutoRequest != null) return _agyAutoRequest!;
    if (!force) {
      final retryAfter = _agyAutoRetryAfter;
      if (retryAfter != null && clock.now().isBefore(retryAfter)) return Future.value(null);
    }
    final sid = _sessionId;
    final req = fetchAgyAutoMode(space.api, sessionId: sid)
        .then<AgyAutoStatus?>((status) {
          if (_disposed) return null;
          _agyAutoFailures = 0;
          _agyAutoRetryAfter = null;
          _adoptAgyAutoStatus(status, notify: true, updateOverride: false);
          return status;
        })
        .catchError((Object _) {
          if (!_disposed) {
            final delay = agyAutoFailureBackoff[math.min(_agyAutoFailures, agyAutoFailureBackoff.length - 1)];
            _agyAutoFailures += 1;
            _agyAutoRetryAfter = clock.now().add(delay);
          }
          return null;
        })
        .whenComplete(() {
          if (!_disposed) _agyAutoRequest = null;
        });
    return _agyAutoRequest = req;
  }

  Future<void> _selectAgyAuto(BuildContext context, AgySession cli) async {
    if (_checkingAgyAuto || _disposed) return;
    _checkingAgyAuto = true;
    final sid = _sessionId;
    try {
      final fresh = await fetchAgyAutoMode(space.api, sessionId: sid);
      if (_disposed) return;
      _agyAutoFailures = 0;
      _agyAutoRetryAfter = null;
      _adoptAgyAutoStatus(fresh, notify: true, updateOverride: false);
      if (fresh.available && !fresh.restartRequired) {
        if (fresh.isAutoActive) {
          onFlash('当前已是 Auto 模式');
          return;
        }
        final cycled = await cli.cycleMode(this, 'auto', quiet: true);
        if (_disposed) return;
        if (cycled == null) {
          onNotice('未能读取 Antigravity 的提示列，请先完成当前操作或到终端中按 Shift+Tab 切换');
          return;
        }
        // Shift+Tab 後狀態列更新有延遲：輪詢複查直到狀態列更新或逾時，避免誤報「未能切换」。
        AgyAutoStatus? recheck;
        for (var attempt = 0; attempt < agyPollAttempts; attempt++) {
          if (_disposed) return;
          try {
            final next = await fetchAgyAutoMode(space.api, sessionId: sid);
            recheck = next;
            if (_disposed) return;
            if (next.isAutoActive || !next.available || (cycled != 'auto' && next.mode == cycled)) {
              break;
            }
          } catch (_) {}
          if (attempt + 1 < agyPollAttempts) {
            await Future<void>.delayed(agyPollInterval);
          }
        }
        if (_disposed) return;
        if (recheck != null) {
          _adoptAgyAutoStatus(recheck, notify: true, updateOverride: recheck.isAutoActive);
          if (recheck.isAutoActive) {
            onFlash('已切换：${agy.modeLabel('auto')}');
            return;
          }
          if (!recheck.available) {
            if (recheck.mode != null && recheck.mode != 'auto') {
              remember(OptionOverride(mode: recheck.mode), clearModeText: true);
            }
            if (context.mounted && sid != null && sid.isNotEmpty) {
              final owner = inputOwner?.call() ?? (page: stream.page, ownerKey: stream.ownerKey);
              await showAgyAutoSheet(
                context,
                space: space,
                sessionId: sid,
                initial: recheck,
                page: owner.page,
                ownerKey: owner.ownerKey,
                onReplaced: (next) => onReplaced?.call(next),
                onStatus: (s) => _adoptAgyAutoStatus(s, notify: true, updateOverride: false),
                pollInterval: agyPollInterval,
                pollAttempts: agyPollAttempts,
              );
            }
            return;
          }
          if (cycled != 'auto' && recheck.mode != null && recheck.mode != 'auto') {
            remember(OptionOverride(mode: recheck.mode), clearModeText: true);
            onNotice('当前会话无法切换为「${agy.modeLabel('auto')}」，仍为「${agy.modeLabel(recheck.mode!)}」');
            return;
          }
        }
        if (cycled == 'auto') {
          onFlash('已发送切换请求，正在等待程序回报实际审批模式');
        } else {
          remember(OptionOverride(mode: cycled), clearModeText: true);
          onNotice('当前会话无法切换为「${agy.modeLabel('auto')}」，仍为「${agy.modeLabel(cycled)}」');
        }
        return;
      }
      // 系統限制、規則待重連、帳號不支援或原因不明：一律不直接切 auto，打開說明／協助開啟面板。
      if (fresh.mode != null && fresh.mode != 'auto') {
        remember(OptionOverride(mode: fresh.mode), clearModeText: true);
      }
      if (!context.mounted) return;
      if (sid == null || sid.isEmpty) {
        onNotice(fresh.message.isNotEmpty ? fresh.message : '当前会话暂无法切换为 Auto 模式');
        return;
      }
      final owner = inputOwner?.call() ?? (page: stream.page, ownerKey: stream.ownerKey);
      await showAgyAutoSheet(
        context,
        space: space,
        sessionId: sid,
        initial: fresh,
        page: owner.page,
        ownerKey: owner.ownerKey,
        onReplaced: (next) => onReplaced?.call(next),
        onStatus: (s) => _adoptAgyAutoStatus(s, notify: true, updateOverride: false),
        pollInterval: agyPollInterval,
        pollAttempts: agyPollAttempts,
      );
    } catch (error) {
      if (!_disposed) {
        onNotice(error is ApiError ? error.message : '未能检查 Auto 模式可用性，请稍后重试');
      }
    } finally {
      _checkingAgyAuto = false;
    }
  }

  CliSession? get _cli => cliOf(agent)?.session;
  MenuText? get _menuText => _cli?.menuText;

  Timer? _nativeMenuTimer;
  String? _lastNativeNotice;

  void _watchNativeMenu() {
    if (_nativeMenuTimer != null) return;
    _nativeMenuTimer = Timer(const Duration(milliseconds: 120), () {
      _nativeMenuTimer = null;
      if (!_disposed) {
        final notice = _cli?.terminalNotice(terminal.lines());
        if (notice != null && notice != _lastNativeNotice) {
          _lastNativeNotice = notice;
          onNotice(notice);
        }
      }
      if (!_disposed && cliMenu.state == null) _adoptFresh();
    });
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// 因為過期放掉的面板（[releaseStale]）：它還留在畫面上時不再接手，畫面上讀不到它或換成別的面板後才照常接手。
  String? _staleKey;

  /// 接手畫面上現成的選單；剛因為過期放掉的同一個面板不接手（免得終端一直輸出時接手、放掉來回）。
  bool _adoptFresh() {
    final menu = cliMenu.readMenu(terminal.lines());
    if (menu == null) {
      _staleKey = null;
      return false;
    }
    if (_staleKey != null && menuKey(menu) == _staleKey) return false;
    _staleKey = null;
    return cliMenu.adopt();
  }

  /// 放掉已經過期的接手面板（後端不再等你），並記下它：同一個面板還在畫面上時不再接手。
  void releaseStale() {
    final state = cliMenu.state;
    if (state is MenuOpen) _staleKey = menuKey(state.menu);
    cliMenu.release();
  }

  // ---- 紀錄改了：剛改過的設定以紀錄為準 ----

  String? _statusKey;
  CliStatus? _status;

  /// 紀錄的審批模式、模型、強度、速度換了：拿掉剛改過的（網頁端 SessionView 的 useEffect）。
  void observe(CliStatus? status) {
    _status = status;
    final key = '${status?.permissionMode}|${status?.model}|${status?.effort}|${status?.speed}';
    if (key == _statusKey) return;
    final first = _statusKey == null;
    _statusKey = key;
    if (!first && !overrides.isEmpty) {
      overrides = const OptionOverride();
    }
    _notify();
  }

  /// 照剛改過的蓋上去。
  OptionValues apply(OptionValues values) => (
    mode: overrides.mode ?? values.mode,
    model: overrides.model ?? values.model,
    effort: overrides.effort ?? values.effort,
    fast: overrides.fast ?? values.fast,
  );

  /// 選模型那一塊才讀模型清單；一分鐘內不再讀（網頁端 staleTime 60 秒）。
  Future<void> ensureModels() {
    final now = clock.now();
    if (_modelsRequest case final pending?) return pending;
    if (_modelsAt != null && now.difference(_modelsAt!) < const Duration(minutes: 1)) return Future.value();
    if (_modelsTriedAt != null && now.difference(_modelsTriedAt!) < const Duration(seconds: 5)) return Future.value();
    _modelsTriedAt = now;
    return _modelsRequest = space.api
        .get<Map<String, dynamic>>('/agents/${Uri.encodeComponent(agent)}/models')
        .then((json) {
          if (_disposed) return;
          final list = AgentModels.fromJson(json);
          // CLI 暫時問不到時沿用最後成功的清單，不把短暫故障當成模型能力縮減。
          if (list.models.isEmpty) {
            _failModels();
            return;
          }
          final loadedAt = clock.now();
          models = list;
          _modelsFailed = false;
          _modelsAt = loadedAt;
          _modelsCacheFor(space)[agent] = _CachedAgentModels(list, loadedAt);
          _notify();
        })
        .catchError((Object _) => _failModels())
        .whenComplete(() => _modelsRequest = null);
  }

  void _failModels() {
    if (_disposed || models != null || _modelsFailed) return;
    _modelsFailed = true;
    _notify();
  }

  // ---- SessionDriver ----

  @override
  void run(String command) => unawaited(onRun(command));

  @override
  Future<bool> send(String command) async {
    try {
      await stream.submit(command);
      return true;
    } on InputError catch (error) {
      onNotice(error.message);
      return false;
    }
  }

  @override
  void drive(String command, MenuItem? Function(CliMenu menu) pick, bool sessionOnly) =>
      unawaited(cliMenu.auto(command, pick, sessionOnly));

  @override
  void filterMenu(String command, String query, MenuItem? Function(CliMenu menu) pick) =>
      unawaited(cliMenu.auto(command, pick, false, filter: query));

  @override
  void menu(String command) => unawaited(cliMenu.start(command));

  @override
  Future<void> keys(String data) => stream.send(utf8.encode(data)).catchError((Object error) => onNotice('$error'));

  @override
  List<String> screen() => terminal.screen();

  @override
  bool get sessionOnly => prefs?.menuSessionOnly ?? true;

  set sessionOnly(bool on) {
    prefs?.menuSessionOnly = on;
    _notify();
  }

  @override
  void remember(OptionOverride patch, {bool clearModeText = false}) {
    overrides = overrides.merge(patch, clearModeText: clearModeText);
    _notify();
  }

  @override
  void notice(String text) => onNotice(text);

  @override
  void flash(String text) => onFlash(text);

  @override
  Future<void> reconnectWith({String? model, String? effort}) async {
    final reconnect = onReconnect;
    if (reconnect == null) {
      onNotice('当前无法重新连接，请稍后重试');
      return;
    }
    await reconnect(model: model, effort: effort);
  }

  @override
  void settle() => onSettle();

  // ---- CLI 的選單 ----

  /// 從某一顆膠囊打開（或在背景走）CLI 的選單：走不下去時從那顆膠囊彈出。
  void _from(OptionAnchor at) => anchor = at;

  /// 打開 CLI 的選單（「+」或輸入框選的 /model、/permissions…）：從這個命令對應的膠囊彈出（模型、審批模式；
  /// 沒寫的從模型那一顆）。
  void openMenu(String command) {
    final chip = (cliOf(agent)?.menus ?? const <CliMenuCommand>[])
        .where((item) => command == item.command || command.startsWith('${item.command} '))
        .firstOrNull
        ?.chip;
    _from(chip == MenuChip.mode ? OptionAnchor.mode : OptionAnchor.model);
    menu(command);
  }

  void _menuChanged() {
    final state = cliMenu.state;
    // CLI 的選單從那顆膠囊彈出：送出命令、等選單出現時就打開（寫「等待…」）；背景替你走時不打開，走不下去才打開。
    final shown =
        anchor != null && (state is MenuOpen && state.command != adoptedCommand || state is MenuOpening && !state.auto);
    for (final MapEntry(key: at, value: popover) in _popovers.entries) {
      shown && at == anchor ? popover.open() : popover.close();
    }
    if (state == null) anchor = null;
    _syncReading();
    _notify();
  }

  /// 讀不到 CLI 的選單：切到終端，在 CLI 自己的選單裡選（網頁端 SessionView 的 onFallback）。
  void _fallback(String command, String? reason) {
    onTerminal?.call();
    onNotice(reason ?? '没读到 ${agentName(agent)} 的菜单，已切到终端，请在终端里选择');
  }

  void _done(List<MenuStep> path, String command) {
    onSettle();
    if (command == adoptedCommand) {
      onAnswered?.call();
      if (path.isNotEmpty) onFlash('已选择：${menuLabel(path.last.label, _menuText)}');
      return;
    }
    if (command == rewindCommand) {
      onRewound?.call(path);
      return;
    }
    if (path.isEmpty || RegExp(r'^cancel$', caseSensitive: false).hasMatch(path.last.label)) return;
    // 在選單裡走完 CLI 的選單：照適配器記下新的設定（Codex 的 /model、/permissions 要到下一輪才寫紀錄）。
    final done = _cli?.menuDone(command, path);
    if (done?.override case final patch?) remember(patch, clearModeText: done!.clearModeText);
    final picked = done?.picked ?? [for (final step in path) menuLabel(step.label, _menuText)];
    onFlash('已切换：${picked.join(' · ')}');
  }

  // ---- CLI 自己開的選單（換模型時的確認…）：列在等你的卡片上 ----

  Timer? _adoptDelay;
  Timer? _adoptWait;
  Timer? _adoptStop;
  var _watchingAdopt = false;
  var _adoptArmed = false;
  var _waiting = false;

  /// 正在讀畫面上的選單（在等你、還沒接手任何選單）。
  var _reading = false;

  /// 讀了 [menuWait] 還讀不到選單（網頁端 SessionView 的 unreadable）：等你卡片寫「未能识别选项」、給「在终端中处理」；
  /// 之後讀到了照樣換成卡片上的選項。不再等你時放回 false。
  bool get unreadable => _unreadable;

  /// 正在讀畫面上的選單、還沒讀滿 [menuWait]：卡片先寫「正在读取选项…」。沒有在讀（例如輸入卡的選單開著、讀到一半
  /// 停下）時是 false，卡片直接給「未能识别选项」與「在终端中处理」，不會一直停在讀取中。
  bool get reading => _reading && !_unreadable;
  var _unreadable = false;

  /// 對話視圖裡 CLI 在等你（沒有經 hook 交來的卡片）：等一下再接手畫面上的選單（權限詢問經 hook 交來時，CLI
  /// 先開出選單、卡片稍後才到，那時交給卡片處理）；讀了 [menuWait] 還讀不到就算讀不到，一直讀到 20 秒。
  /// 會話畫面在 build 裡呼叫：這裡只改值、不通知（呼叫的那一次 build 接著讀 [unreadable]）。
  void waiting(bool on) {
    if (on == _waiting) return;
    _waiting = on;
    if (!on) _unreadable = false;
    _syncReading();
  }

  void _stopReading() {
    _adoptDelay?.cancel();
    _adoptDelay = null;
    _adoptWait?.cancel();
    _adoptWait = null;
    _adoptStop?.cancel();
    _adoptStop = null;
    _adoptArmed = false;
    if (_watchingAdopt) {
      terminal.removeListener(_onAdoptTerminal);
      _watchingAdopt = false;
    }
  }

  void _onAdoptTerminal() {
    if (_disposed || !_reading || !_adoptArmed) return;
    if (!_waiting || cliMenu.state != null) {
      _stopReading();
      return;
    }
    if (_adoptFresh()) {
      _stopReading();
    }
  }

  /// 在等你、沒有接手的選單時讀（網頁端那段 effect 照 `waitingInChat` 與 `!!cliMenu.state` 重來）：
  /// 改由終端畫面變更事件即時觸發探測，搭配一次性等待與逾時計時器，無需 200ms/250ms 輪詢。
  void _syncReading() {
    final want = _waiting && cliMenu.state == null;
    if (want == _reading) return;
    _reading = want;
    _stopReading();
    if (!want) return;
    final started = clock.now();
    bool probe() {
      if (_disposed || !_waiting || cliMenu.state != null) return true;
      if (_adoptFresh()) return true;
      if (!_unreadable && clock.now().difference(started) >= menuWait) {
        _unreadable = true;
        _notify();
      }
      return clock.now().difference(started) >= const Duration(milliseconds: 900) + const Duration(seconds: 20);
    }

    void beginEventWatch() {
      if (_disposed || !_reading) return;
      _adoptArmed = true;
      if (probe()) {
        _stopReading();
        return;
      }
      if (!_watchingAdopt) {
        terminal.addListener(_onAdoptTerminal);
        _watchingAdopt = true;
      }
      final sinceStart = clock.now().difference(started);
      final waitLeft = menuWait - sinceStart;
      if (!_unreadable) {
        _adoptWait = Timer(waitLeft.isNegative ? Duration.zero : waitLeft, () {
          if (_disposed || !_reading) return;
          if (probe()) {
            _stopReading();
          } else if (!_unreadable) {
            _unreadable = true;
            _notify();
          }
        });
      }
      final maxSpan = const Duration(milliseconds: 900) + const Duration(seconds: 20);
      final stopLeft = maxSpan - sinceStart;
      _adoptStop = Timer(stopLeft.isNegative ? Duration.zero : stopLeft, () {
        if (_disposed || !_reading) return;
        probe();
        _stopReading();
      });
    }

    // 沒有 hook 審批卡、直接由終端接手的 CLI（Antigravity）進入等待時立即讀取，避免白等 900ms 才開始讀而誤寫「未能识别选项」。
    if (_cli?.monitorMenu ?? false) {
      beginEventWatch();
      return;
    }

    _adoptDelay = Timer(const Duration(milliseconds: 900), beginEventWatch);
  }

  /// 卡片上列的選單（接手的那一個）。
  ({
    String title,
    String? subtitle,
    String? detail,
    String? detailKind,
    MenuKind kind,
    bool multiSelect,
    bool skippable,
    bool textInput,
    List<({int number, String label, bool selected, bool? checked, bool writeIn})> items,
    int? busy,
    String? error,
  })?
  get adopted {
    final state = cliMenu.state;
    if (state is! MenuOpen || state.command != adoptedCommand) return null;
    return (
      title: menuTitle(state.menu.title, _menuText),
      subtitle: state.menu.subtitle.isEmpty ? null : menuSubtitle(state.menu.subtitle, _menuText),
      detail: state.menu.detail,
      detailKind: state.menu.detailKind,
      kind: state.menu.kind,
      multiSelect: state.menu.multiSelect,
      skippable: state.menu.skippable,
      textInput: state.menu.textInput,
      items: [
        for (final item in state.menu.items)
          (
            number: item.number,
            label: menuLabel(item.label, _menuText),
            selected: item.selected,
            checked: item.checked,
            writeIn: item.writeIn,
          ),
      ],
      busy: state.busy,
      error: state.error,
    );
  }

  /// 在卡片上選了一項。
  void pickAdopted(int number) {
    final state = cliMenu.state;
    if (state is! MenuOpen) return;
    final item = state.menu.items.where((entry) => entry.number == number).firstOrNull;
    if (item != null) unawaited(cliMenu.choose(item, false));
  }

  /// 多選提問切換某一項的勾選狀態。
  void toggleAdopted(int number) {
    final state = cliMenu.state;
    if (state is! MenuOpen) return;
    final item = state.menu.items.where((entry) => entry.number == number).firstOrNull;
    if (item != null) unawaited(cliMenu.toggle(item));
  }

  /// 多選提問提交全部已勾選項目。
  void submitAdopted() => unawaited(cliMenu.submit());

  /// 提問卡片送出自定义文字回答。
  void writeInAdopted(String text, {int? trigger}) {
    final state = cliMenu.state;
    if (state is! MenuOpen) return;
    final item = trigger == null ? null : state.menu.items.where((entry) => entry.number == trigger).firstOrNull;
    unawaited(cliMenu.writeIn(text, trigger: item));
  }

  /// 跳過提問或退出自定义输入返回列表。
  void skipAdopted() => unawaited(cliMenu.skip());

  // ---- 輸入卡上的選單 ----

  /// 審批模式：輸入卡左下、加號旁邊。能切哪些、選單精不精簡照 CLI 的適配器。
  Widget? modeChip(BuildContext context, OptionValues values, {required List<String> args, required bool disabled}) {
    final cli = _cli;
    if (cli == null) return null;
    final adapter = cliOf(agent)!;
    final mode = values.mode;
    final full = overrides.modeText ?? (mode == null ? '审批模式' : adapter.modeLabel(mode));
    final short = overrides.modeText ?? (mode == null ? '审批' : adapter.modeLabel(mode, short: true));
    final agyCli = cli is AgySession && _supportsAgyAutoMode ? cli : null;
    final list = agyCli != null ? agyCli.modesWithAuto(args, mode, agyAutoStatus) : cli.modes(args, mode);
    return _withCliMenu(
      OptionAnchor.mode,
      OptionMenu(
        label: '审批模式',
        icon: TapIcon.shieldCheck,
        text: short,
        look: ChipLook.mode,
        compact: list.compact,
        value: mode,
        options: list.options,
        onOpen: agyCli == null ? null : () => unawaited(ensureAgyAutoMode(force: true)),
        disabled: disabled || (list.options.isEmpty && cli.modeCommand == null),
        onSelect: (value) {
          if (value == mode) return;
          _from(OptionAnchor.mode);
          if (agyCli != null && value == 'auto') {
            unawaited(_selectAgyAuto(context, agyCli));
            return;
          }
          if (agyCli != null && _sessionId != null && _sessionId.isNotEmpty) {
            invalidateAgyAutoCache(space, _sessionId);
          }
          unawaited(
            cli.setMode(this, value).whenComplete(() {
              if (agyCli != null && !_disposed) unawaited(ensureAgyAutoMode(force: true));
            }),
          );
        },
      ),
      title: '审批模式：$full',
      tap: cli.modeCommand == null ? null : () => run(cli.modeCommand!),
    );
  }

  /// 模型與思考強度：輸入卡右下、送出鍵左邊，排在一起像一個，但各自是一個選單。快速模式開著時模型後面一個閃電。
  Widget? modelPair(BuildContext context, OptionValues values, {required bool disabled}) {
    final cli = _cli;
    if (cli == null) return null;
    unawaited(ensureModels());
    final c = TapTheme.colorsOf(context);
    final name = values.model.split(' · ').first;
    final now = SessionNow(
      list: models,
      status: _status,
      model: values.model,
      name: name,
      override: overrides,
      effort: values.effort,
      fast: values.fast,
      listFailed: _modelsFailed,
      reconnectModel: space.capabilities['reconnectModel'] == true,
      // 還沒讀到 /info、讀取失敗時功能未知：不當成舊的後端。
      serverLoading: space.info == null && space.infoError == null,
      serverError: space.info == null ? space.infoError : null,
      retryServer: () => unawaited(space.rereadInfo()),
    );
    final menuOf = cli.models(this, now);
    final fast = values.fast ? const FastModeIndicator() : null;
    final sessionToggle = OptionToggle(
      label: '只用于这个会话',
      checked: sessionOnly,
      stay: true,
      title: '关闭后同时设为以后新会话的默认值',
      onChange: (on) => sessionOnly = on,
    );
    final Widget model;
    if (menuOf.fallback case final fallback?) {
      // 讀不到模型清單（舊版、還在問）：點了打開 CLI 自己的模型選單。
      model = _withCliMenu(
        OptionAnchor.model,
        OptionMenu(label: '模型', text: name, after: fast, look: ChipLook.model, disabled: disabled, onSelect: (_) {}),
        title: menuOf.title,
        tap: () {
          _from(OptionAnchor.model);
          menuOf.terminal ? run(fallback) : menu(fallback);
        },
      );
    } else {
      model = _withCliMenu(
        OptionAnchor.model,
        OptionMenu(
          label: '模型',
          text: name,
          after: fast,
          look: ChipLook.model,
          compact: true,
          value: menuOf.value,
          options: menuOf.options,
          onOpen: () => unawaited(ensureModels()),
          disabled: disabled,
          note: menuOf.note,
          toggles: [
            if (menuOf.fast case final toggle?)
              OptionToggle(
                label: '快速模式',
                checked: toggle.checked,
                title: toggle.title,
                onChange: (on) {
                  _from(OptionAnchor.model);
                  toggle.change(on);
                },
              ),
            if (menuOf.sessionOnly) sessionToggle,
          ],
          actions: [
            if (menuOf.retry case final retry?) OptionAction(label: '重试', icon: TapIcon.rotateCw, run: retry),
            if (menuOf.other case final other?)
              OptionAction(
                label: menuOf.otherLabel,
                icon: TapIcon.squareTerminal,
                run: () {
                  _from(OptionAnchor.model);
                  menu(other);
                },
              ),
          ],
          onSelect: (value) {
            _from(OptionAnchor.model);
            menuOf.select(value);
          },
        ),
        title: menuOf.title,
      );
    }
    final effort = values.effort;
    Widget? effortChip;
    if (effort != null || cli.effortWhenUnknown) {
      final efforts = cli.efforts(this, now);
      final text = effort == null ? '默认' : effortLabels[effort] ?? effort;
      final accent = cliOf(agent)?.pixelAccent;
      effortChip = _withCliMenu(
        OptionAnchor.effort,
        OptionMenu(
          label: '思考强度',
          text: text,
          look: ChipLook.effort,
          value: effort,
          options: efforts.options,
          onOpen: () => unawaited(ensureModels()),
          slider: cli.effortCommand != null
              ? null
              : OptionSlider(
                  low: '更快',
                  high: '更强',
                  reset: efforts.reset,
                  confirm: true,
                  accent: SliderAccent(color: accent?.$1 ?? c.brand, strong: accent?.$2 ?? c.brand),
                ),
          toggles: efforts.sessionOnly ? [sessionToggle] : const [],
          disabled: disabled,
          onSelect: (value) {
            if (value == effort) return;
            _from(OptionAnchor.effort);
            efforts.select(value);
          },
        ),
        title: '思考强度：$text',
        tap: cli.effortCommand == null ? null : () => run(cli.effortCommand!),
      );
    }
    return OptionPair(model: model, effort: effortChip);
  }

  /// CLI 的選單從這顆膠囊彈出時，換上 CLI 選單的內容（標題、選項、正在選、錯誤、只用于这个会话）。
  Widget _withCliMenu(OptionAnchor at, OptionMenu normal, {required String title, VoidCallback? tap}) {
    final state = cliMenu.state;
    final mine = anchor == at && state != null && state.command != adoptedCommand;
    if (!mine) {
      if (tap == null) return normal;
      // 讀不到清單的模型膠囊：不開自己的選單，點了直接打開 CLI 的。
      return OptionChip(
        text: normal.text,
        label: title,
        look: normal.look,
        leading:
            normal.glyph ??
            (normal.icon == null
                ? null
                : Builder(
                    builder: (context) =>
                        TapIconView(normal.icon!, size: 14 * cssPx(context), color: TapTheme.colorsOf(context).mutedFg),
                  )),
        after: normal.after,
        onTap: normal.disabled ? null : tap,
      );
    }
    final open = state is MenuOpen ? state : null;
    final shown = open?.menu;
    final name = agentName(agent);
    return OptionMenu(
      label: normal.label,
      icon: normal.icon,
      text: normal.text,
      after: normal.after,
      look: normal.look,
      compact: true,
      controller: _popovers[at],
      holdOpen: true,
      // CLI 選單卡片是受保護的畫面（網頁端 MenuPopover 的 data-protected，S-09）：主題的 theme.css 碰不到。
      protect: true,
      heading: shown == null ? '$name 的菜单' : _orName(menuTitle(shown.title, _menuText), name),
      waiting: shown == null ? '等待 $name 显示菜单…' : null,
      value: shown?.items.where((item) => item.current).firstOrNull?.number.toString(),
      options: [
        for (final item in shown?.items ?? const <MenuItem>[])
          OptionItem(
            value: '${item.number}',
            label: menuLabel(item.label, _menuText),
            description: item.description.isEmpty ? null : item.description,
            tag: item.isDefault ? '默认' : null,
          ),
      ],
      busy: open?.busy?.toString(),
      error: open?.error,
      toggles: [
        if (open?.session ?? false)
          OptionToggle(
            label: '只用于这个会话',
            checked: sessionOnly,
            stay: true,
            title: '关闭后同时设为以后新会话的默认值',
            onChange: (on) => sessionOnly = on,
          ),
      ],
      onSelect: (value) {
        final item = shown?.items.where((entry) => '${entry.number}' == value).firstOrNull;
        if (item != null) unawaited(cliMenu.choose(item, sessionOnly));
      },
      onDismiss: () => unawaited(cliMenu.cancel()),
    );
  }

  static String _orName(String title, String name) => title.isEmpty ? '$name 的菜单' : title;

  @override
  void dispose() {
    _disposed = true;
    _unsubAgyAuto?.call();
    _unsubAgyAuto = null;
    terminal.removeListener(_watchNativeMenu);
    _nativeMenuTimer?.cancel();
    _stopReading();
    cliMenu
      ..removeListener(_menuChanged)
      ..dispose();
    for (final popover in _popovers.values) {
      popover.dispose();
    }
    super.dispose();
  }
}

/// CLI 選單的控制器用的終端介面：讀畫面、送按鍵、送斜杠命令。
class _Io extends MenuIO {
  _Io(this.owner);

  final SessionOptions owner;

  @override
  List<String> screen() => owner.terminal.screen();

  @override
  List<String> lines() => owner.terminal.lines();

  @override
  Listenable? get changes => owner.terminal;

  @override
  Future<void> send(String data) => owner.keys(data);

  @override
  Future<bool> command(String text) => owner.send(text);

  @override
  bool applicationCursor() => owner.terminal.terminal.cursorKeysMode;
}
