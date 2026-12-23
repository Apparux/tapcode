// 「全部更新」純函式狀態計算與控制器測試：
// 涵蓋不支援時維持原狀、單項與組合更新、目標內核與實際內核相容判定、重啟斷線逾 60 秒不判失敗、
// 部分失敗重試、confirmation_changed、取消、瀏覽器自動刷新與防遺失、桌面提前下載與自動重啟、
// Android 自動下載、iPhone 導向，以及頁面關閉重開後補做一次且絕不重複。
import 'dart:async';

import 'package:flutter/foundation.dart' show ChangeNotifier, TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/backend_info.dart';
import 'package:tap_code/logic/client_update.dart' show updatedText;
import 'package:tap_code/logic/compat.dart';
import 'package:tap_code/logic/update.dart';
import 'package:tap_code/logic/update_all.dart';
import 'package:tap_code/platform/self_update.dart';
import 'package:tap_code/state/client_update.dart';
import 'package:tap_code/state/direct_client_updater.dart';
import 'package:tap_code/state/notice_feeds.dart' show UpdateFeed;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/self_update.dart';
import 'package:tap_code/state/update_all_controller.dart';
import 'package:tap_code/state/web_update_feed.dart';

class _FakeApi extends Api {
  _FakeApi(this._handler) : super('http://fake', 'token');

  final Future<Object?> Function(String method, String path, Object? body) _handler;
  final calls = <(String method, String path, Object? body)>[];

  @override
  Future<T> get<T>(String path, {Duration wait = const Duration(seconds: 20), Map<String, String>? headers}) async {
    calls.add(('GET', path, null));
    return (await _handler('GET', path, null)) as T;
  }

  @override
  Future<T> post<T>(
    String path, [
    Object? body,
    Duration wait = const Duration(seconds: 20),
    Map<String, String>? headers,
  ]) async {
    calls.add(('POST', path, body));
    return (await _handler('POST', path, body)) as T;
  }

  @override
  Future<T> put<T>(
    String path, [
    Object? body,
    Duration wait = const Duration(seconds: 20),
    Map<String, String>? headers,
  ]) async {
    calls.add(('PUT', path, body));
    return (await _handler('PUT', path, body)) as T;
  }
}

class _FakeSelfUpdateChannel extends SelfUpdateChannel {
  _FakeSelfUpdateChannel() : super(isSupported: () => true);

  final _stream = StreamController<SelfUpdateState>.broadcast();
  SelfUpdateState _state = SelfUpdateState.idle;
  final startedBuilds = <int>[];
  var discardCount = 0;
  var cancelCount = 0;
  var applyCount = 0;
  bool applyResult = true;

  @override
  bool get isSupported => true;

  @override
  SelfUpdateState get currentState => _state;

  @override
  Stream<SelfUpdateState> get events => _stream.stream;

  @override
  void ensureListening() {}

  void emitState(SelfUpdateState next) {
    _state = next;
    _stream.add(next);
  }

  @override
  Future<SelfUpdateState> getState() async => _state;

  @override
  Future<SelfUpdateState> startUpdate(SelfUpdateRequest request) async {
    startedBuilds.add(request.build);
    _state = SelfUpdateState(
      phase: SelfUpdatePhase.downloading,
      build: request.build,
      version: request.version,
      name: request.name,
      totalBytes: request.size,
    );
    return _state;
  }

  @override
  Future<SelfUpdateState> cancel() async {
    cancelCount++;
    _state = SelfUpdateState.idle;
    return _state;
  }

  @override
  Future<SelfUpdateState> discardStaged() async {
    discardCount++;
    _state = SelfUpdateState.idle;
    return _state;
  }

  @override
  Future<bool> applyAndRestart() async {
    applyCount++;
    if (applyResult) {
      _state = SelfUpdateState(
        phase: SelfUpdatePhase.restarting,
        build: _state.build,
        version: _state.version,
        name: _state.name,
      );
    }
    return applyResult;
  }

  @override
  void dispose() {
    unawaited(_stream.close());
  }
}

class _Signal extends ChangeNotifier {
  void fire() => notifyListeners();
}

BackendInfo _info({bool updateAll = true, String version = '0.4.1', CoreCompat? compat}) => BackendInfo(
  backendId: 'b1',
  host: '本机',
  version: version,
  capabilities: {if (updateAll) 'updateAll': true},
  compat: compat ?? const CoreCompat(coreApiLevel: 2, minClientLevel: 1, channel: 'stable'),
);

ClientRelease _clientRelease(
  String version,
  int build, {
  String platform = 'macos',
  int? minCoreLevel,
  String? minCoreVersion,
  bool compatibleWithCurrentCore = true,
  bool compatibleWithTargetCore = true,
  ClientRelease? compatibleFallback,
}) => ClientRelease(
  platform: platform,
  build: build,
  version: version,
  channel: 'stable',
  name: platform == 'android' ? 'Tap-Code-$version-android-arm64.apk' : 'Tap-Code-$version-$platform-unsigned.dmg',
  size: 12582912,
  url: 'https://example.com/app-$version',
  sha256Url: 'https://example.com/app-$version.sha256',
  sigUrl: 'https://example.com/app-$version.sig',
  minCoreLevel: minCoreLevel,
  minCoreVersion: minCoreVersion,
  compatibleWithCurrentCore: compatibleWithCurrentCore,
  compatibleWithTargetCore: compatibleWithTargetCore,
  compatibleFallback: compatibleFallback,
);

UpdateAllSummary _allSummary({bool supported = true, String? reason, UpdateAllPlan? plan, UpdateAllRun? run}) =>
    UpdateAllSummary(supported: supported, reason: reason, plan: plan, run: run);

const _planCoreOnly = UpdateAllPlan(
  checkedAt: 1800000000000,
  core: UpdateAllPlanCore(from: '0.4.1', to: '0.4.2', size: 41234567),
  restart: true,
  unheldSessions: 2,
);

const _planWebOnly = UpdateAllPlan(
  checkedAt: 1800000000000,
  web: UpdateAllPlanWeb(from: '0.4.1', to: '0.4.3', size: 9345678),
  restart: false,
  unheldSessions: 0,
);

const _planBoth = UpdateAllPlan(
  checkedAt: 1800000000000,
  core: UpdateAllPlanCore(from: '0.4.1', to: '0.4.2', size: 41234567),
  web: UpdateAllPlanWeb(from: '0.4.1', to: '0.4.3', size: 9345678),
  restart: true,
  unheldSessions: 1,
);

void main() {
  group('update_all 純函式解析與狀態計算', () {
    test('不支援（缺少 capabilities.updateAll 或 supported=false 且無執行中 run）一律隱藏，維持原分步更新', () {
      expect(
        resolveUpdateAllView(
          capabilitySupported: false,
          serverAll: _allSummary(supported: true, plan: _planBoth),
          clientKind: UpdateAllClientKind.web,
          ownClientVersion: '0.4.1',
          connected: true,
          nowMs: 1800000000000,
        ).visible,
        isFalse,
      );

      expect(
        resolveUpdateAllView(
          capabilitySupported: true,
          serverAll: _allSummary(supported: false, reason: 'update_unsupported', plan: _planBoth),
          clientKind: UpdateAllClientKind.web,
          ownClientVersion: '0.4.1',
          connected: true,
          nowMs: 1800000000000,
        ).visible,
        isFalse,
      );

      expect(
        resolveUpdateAllView(
          capabilitySupported: true,
          serverAll: null,
          clientKind: UpdateAllClientKind.web,
          ownClientVersion: '0.4.1',
          connected: true,
          nowMs: 1800000000000,
        ).visible,
        isFalse,
      );

      // 經中轉查看正在執行的 run：只讀顯示進度，不給取消或重試按鈕。
      final relayRunning = resolveUpdateAllView(
        capabilitySupported: true,
        serverAll: _allSummary(
          supported: false,
          reason: 'direct_connection_required',
          run: const UpdateAllRun(
            id: 'u-1',
            state: UpdateAllRunState.running,
            step: UpdateAllStep.download,
            cancellable: true,
            core: UpdateAllItem(
              state: UpdateAllItemState.downloading,
              from: '0.4.1',
              to: '0.4.2',
              received: 50,
              total: 100,
            ),
          ),
        ),
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        connected: true,
        nowMs: 1800000000000,
      );
      expect(relayRunning.visible, isTrue);
      expect(relayRunning.readOnly, isTrue);
      expect(relayRunning.canCancel, isFalse);
    });

    test('只有執行內核、只有網頁版、兩者都有、只有用戶端自身四種可更新組合皆正確列出', () {
      final coreOnly = resolveUpdateAllView(
        capabilitySupported: true,
        serverAll: _allSummary(plan: _planCoreOnly),
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        connected: true,
        nowMs: 1800000000000,
      );
      expect(coreOnly.phase, UpdateAllDisplayPhase.available);
      expect(coreOnly.items.map((e) => e.kind), ['core']);
      expect(coreOnly.sidebarActionLabel, '全部更新');

      final webOnly = resolveUpdateAllView(
        capabilitySupported: true,
        serverAll: _allSummary(plan: _planWebOnly),
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        connected: true,
        nowMs: 1800000000000,
      );
      expect(webOnly.items.map((e) => e.kind), ['web']);

      final both = resolveUpdateAllView(
        capabilitySupported: true,
        serverAll: _allSummary(plan: _planBoth),
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        connected: true,
        nowMs: 1800000000000,
      );
      expect(both.items.map((e) => e.kind), ['core', 'web']);
      expect(both.sidebarText, '有 2 项可更新');

      final clientOnly = resolveUpdateAllView(
        capabilitySupported: true,
        serverAll: _allSummary(plan: null),
        clientKind: UpdateAllClientKind.desktopSelfUpdate,
        ownClientVersion: '0.4.1',
        clientForPlan: _clientRelease('0.4.2', 450),
        connected: true,
        nowMs: 1800000000000,
      );
      expect(clientOnly.phase, UpdateAllDisplayPhase.available);
      expect(clientOnly.isClientOnlyPlan, isTrue);
      expect(clientOnly.items.map((e) => e.kind), ['client']);
      expect(clientOnly.items.first.detail, '客户端将自动重新启动');
    });

    test('目標內核與實際內核相容判定：確認卡照更新後內核列入，內核更新失敗後照實際內核排除不相容用戶端', () {
      final newerClient = _clientRelease(
        '0.5',
        500,
        minCoreLevel: 4,
        minCoreVersion: '0.5',
        compatibleWithCurrentCore: false,
        compatibleWithTargetCore: true,
      );
      // 確認卡照目標內核（coreApiLevel 4、版本 0.5）判定 → 列入。
      final forConfirm = selectNativeClientForUpdateAll(
        candidate: newerClient,
        ownBuild: '430',
        coreCompat: const CoreCompat(coreApiLevel: 4, minClientLevel: 1),
        coreVersion: '0.5',
        forPlannedTargetCore: true,
      );
      expect(forConfirm?.build, 500);

      // 內核更新失敗（實際內核仍是 coreApiLevel 2、版本 0.4.1）→ 絕不選不相容的新版。
      final forActual = selectNativeClientForUpdateAll(
        candidate: newerClient,
        ownBuild: '430',
        coreCompat: const CoreCompat(coreApiLevel: 2, minClientLevel: 1),
        coreVersion: '0.4.1',
        forPlannedTargetCore: false,
      );
      expect(forActual, isNull);
    });

    test('重啟斷線等待超過 60 秒只補說明與檢查連線提示，絕不改成失敗', () {
      const run = UpdateAllRun(
        id: 'u-wait',
        state: UpdateAllRunState.running,
        step: UpdateAllStep.waitCore,
        cancellable: false,
        core: UpdateAllItem(state: UpdateAllItemState.applying, from: '0.4.1', to: '0.4.2'),
      );
      final at30s = resolveUpdateAllView(
        capabilitySupported: true,
        serverAll: _allSummary(run: run),
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        connected: false,
        disconnectedSinceMs: 1000,
        nowMs: 31000,
      );
      expect(at30s.phase, UpdateAllDisplayPhase.running);
      expect(at30s.reconnecting, isTrue);
      expect(at30s.showSlowReconnectHint, isFalse);

      final at90s = resolveUpdateAllView(
        capabilitySupported: true,
        serverAll: _allSummary(run: run),
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        connected: false,
        disconnectedSinceMs: 1000,
        nowMs: 91000,
      );
      expect(at90s.phase, UpdateAllDisplayPhase.running);
      expect(at90s.reconnecting, isTrue);
      expect(at90s.showSlowReconnectHint, isTrue);
      expect(at90s.detail, contains('20 分钟'));
      expect(at90s.canRetry, isFalse);
    });

    test('協議第 4 節的結束文案：partial（內核成功網頁失敗、網頁成功內核失敗）與 core_rolled_back', () {
      const partialWebFailed = UpdateAllRun(
        id: 'u-p1',
        state: UpdateAllRunState.partial,
        step: UpdateAllStep.done,
        core: UpdateAllItem(state: UpdateAllItemState.succeeded, from: '0.4.1', to: '0.4.2'),
        web: UpdateAllItem(state: UpdateAllItemState.failed, from: '0.4.1', to: '0.4.3', error: '校验失败'),
      );
      expect(updateAllResultHeadline(partialWebFailed), '执行内核已更新，网页客户端更新失败');

      const partialCoreFailed = UpdateAllRun(
        id: 'u-p2',
        state: UpdateAllRunState.partial,
        step: UpdateAllStep.done,
        core: UpdateAllItem(state: UpdateAllItemState.failed, from: '0.4.1', to: '0.4.2', error: '启动失败'),
        web: UpdateAllItem(state: UpdateAllItemState.succeeded, from: '0.4.1', to: '0.4.3'),
      );
      expect(updateAllResultHeadline(partialCoreFailed), '网页客户端已更新，执行内核更新失败');

      const rolledBack = UpdateAllRun(
        id: 'u-rb',
        state: UpdateAllRunState.failed,
        step: UpdateAllStep.done,
        core: UpdateAllItem(state: UpdateAllItemState.failed, from: '0.4.1', to: '0.4.2', code: 'core_rolled_back'),
      );
      expect(updateAllResultHeadline(rolledBack), '新版本未能启动，已恢复到 0.4.1');
    });

    test('UpdateSummary.fromJson 正確解析 all 欄位，舊後端缺此欄時為 null', () {
      final parsed = updateSummaryOf({
        'available': true,
        'channel': 'stable',
        'all': {
          'supported': true,
          'plan': {
            'checkedAt': 1800000000000,
            'core': {'from': '0.4.1', 'to': '0.4.2', 'size': 1024, 'channelSwitch': false},
            'web': {'from': '0.4.1', 'to': '0.4.3', 'size': 512, 'channelSwitch': false, 'bundled': false},
            'restart': true,
            'unheldSessions': 2,
            'migrate': false,
          },
          'run': {
            'id': 'u-abc',
            'requestId': 'req-abc',
            'startedAt': 1800000001000,
            'updatedAt': 1800000005000,
            'state': 'running',
            'step': 'download',
            'cancellable': true,
            'items': {
              'core': {'state': 'ready', 'from': '0.4.1', 'to': '0.4.2'},
              'web': {'state': 'downloading', 'from': '0.4.1', 'to': '0.4.3', 'received': 256, 'total': 512},
            },
          },
        },
      });
      expect(parsed.all?.supported, isTrue);
      expect(parsed.all?.plan?.unheldSessions, 2);
      expect(parsed.all?.run?.id, 'u-abc');
      expect(parsed.all?.run?.requestId, 'req-abc');
      expect(parsed.all?.run?.web?.percent, 50);
      expect(parsed.all?.run?.core?.percent, isNull);

      final legacy = updateSummaryOf({'available': true, 'channel': 'stable'});
      expect(legacy.all, isNull);
    });
  });

  group('UpdateAllController 流程與接續', () {
    test('瀏覽器啟動更新：重啟斷線再重連、結束後自動重新載入；有未送出輸入或上傳中時改提示手動刷新；非發起端不自動刷新', () async {
      final prefs = Prefs.memory();
      var reloads = 0;
      var hasUnsent = false;
      var hasUpload = false;
      final api = _FakeApi((method, path, body) async {
        expect(path, '/system/update/all');
        return {
          'run': {'id': 'u-web-1', 'state': 'running', 'step': 'download', 'cancellable': true},
        };
      });
      final ctrl = UpdateAllController(
        api: api,
        backendKey: 'http://fake|b1',
        prefs: prefs,
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        ownClientBuild: '400',
        reloadPage: () => reloads++,
        isBusy: () => hasUnsent || hasUpload,
        requestIdGenerator: () => 'req-1',
      );
      addTearDown(() {
        ctrl.dispose();
        prefs.dispose();
      });

      final outcome = await ctrl.start(confirmed: _planBoth.toConfirmed());
      expect(outcome, isA<UpdateAllStarted>());

      // 重啟期間斷線 → 開始計時；重連後歸零。
      const waitingRun = UpdateAllRun(id: 'u-web-1', state: UpdateAllRunState.running, step: UpdateAllStep.waitCore);
      await ctrl.sync(summary: _allSummary(run: waitingRun), connected: false, nowMs: 10000);
      expect(ctrl.disconnectedSinceMs, 10000);
      final reconnectView = ctrl.buildView(
        info: _info(),
        summary: _allSummary(run: waitingRun),
        connected: false,
        nowMs: 75000,
      );
      expect(reconnectView.phase, UpdateAllDisplayPhase.running);
      expect(reconnectView.showSlowReconnectHint, isTrue);

      await ctrl.sync(summary: _allSummary(run: waitingRun), connected: true, nowMs: 76000);
      expect(ctrl.disconnectedSinceMs, isNull);

      // 完成且無未送出輸入 → 自動刷新一次，再 sync 不重複刷新。
      const doneRun = UpdateAllRun(
        id: 'u-web-1',
        state: UpdateAllRunState.succeeded,
        step: UpdateAllStep.done,
        core: UpdateAllItem(state: UpdateAllItemState.succeeded, from: '0.4.1', to: '0.4.2'),
        web: UpdateAllItem(state: UpdateAllItemState.succeeded, from: '0.4.1', to: '0.4.3'),
      );
      await ctrl.sync(summary: _allSummary(run: doneRun), connected: true, nowMs: 80000);
      expect(reloads, 1);
      await ctrl.sync(summary: _allSummary(run: doneRun), connected: true, nowMs: 81000);
      expect(reloads, 1);

      // 有未送出內容時不自動刷新，改為 promptReload。
      hasUnsent = true;
      final api2 = _FakeApi(
        (_, _, _) async => {
          'run': {'id': 'u-web-2', 'state': 'running', 'step': 'download', 'cancellable': true},
        },
      );
      final ctrl2 = UpdateAllController(
        api: api2,
        backendKey: 'http://fake|b2',
        prefs: prefs,
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        ownClientBuild: '400',
        reloadPage: () => reloads++,
        isBusy: () => hasUnsent || hasUpload,
      );
      addTearDown(ctrl2.dispose);
      await ctrl2.start(confirmed: _planWebOnly.toConfirmed());
      const doneRun2 = UpdateAllRun(
        id: 'u-web-2',
        state: UpdateAllRunState.succeeded,
        step: UpdateAllStep.done,
        web: UpdateAllItem(state: UpdateAllItemState.succeeded, from: '0.4.1', to: '0.4.3'),
      );
      await ctrl2.sync(summary: _allSummary(run: doneRun2), connected: true, nowMs: 90000);
      expect(reloads, 1);
      expect(ctrl2.followUpPhase, UpdateAllFollowUpPhase.promptReload);

      // 另一個分頁（非發起端，Prefs 無此 runId）不自動刷新。
      final otherPrefs = Prefs.memory();
      final otherTab = UpdateAllController(
        api: api2,
        backendKey: 'http://fake|b2',
        prefs: otherPrefs,
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        ownClientBuild: '400',
        reloadPage: () => reloads++,
      );
      addTearDown(() {
        otherTab.dispose();
        otherPrefs.dispose();
      });
      await otherTab.sync(summary: _allSummary(run: doneRun2), connected: true, nowMs: 90000);
      expect(reloads, 1);
    });

    test('頁面關閉後重開：若 run 是自己啟動、已結束且尚未接續，補執行一次且絕不重複', () async {
      final prefs = Prefs.memory();
      final api = _FakeApi(
        (_, _, _) async => {
          'run': {'id': 'u-reopen', 'state': 'running', 'step': 'apply_core', 'cancellable': false},
        },
      );

      // 第一個實例發起更新後關閉（dispose）。
      final first = UpdateAllController(
        api: api,
        backendKey: 'http://fake|b1',
        prefs: prefs,
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        ownClientBuild: '400',
      );
      await first.start(confirmed: _planBoth.toConfirmed());
      first.dispose();

      // 重開後的第二個實例讀到同一筆已完成的 run：應補刷新一次。
      var reloads = 0;
      final reopened = UpdateAllController(
        api: api,
        backendKey: 'http://fake|b1',
        prefs: prefs,
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        ownClientBuild: '400',
        reloadPage: () => reloads++,
      );
      const finished = UpdateAllRun(
        id: 'u-reopen',
        state: UpdateAllRunState.succeeded,
        step: UpdateAllStep.done,
        core: UpdateAllItem(state: UpdateAllItemState.succeeded, from: '0.4.1', to: '0.4.2'),
        web: UpdateAllItem(state: UpdateAllItemState.succeeded, from: '0.4.1', to: '0.4.3'),
      );
      await reopened.sync(summary: _allSummary(run: finished), connected: true, nowMs: 100000);
      expect(reloads, 1);
      reopened.dispose();

      // 再次重開（第三個實例）：已標記 handled，絕不重複執行。
      final third = UpdateAllController(
        api: api,
        backendKey: 'http://fake|b1',
        prefs: prefs,
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        ownClientBuild: '400',
        reloadPage: () => reloads++,
      );
      await third.sync(summary: _allSummary(run: finished), connected: true, nowMs: 110000);
      expect(reloads, 1);
      third.dispose();
      prefs.dispose();
    });

    test('桌面端提前下載並在 run 完成且實際內核相容時自動重啟；若內核失敗且新版不相容則跳過不安裝', () async {
      final prefs = Prefs.memory();
      final preDownloaded = <int>[];
      final restarted = <int>[];
      final release = _clientRelease('0.5', 500, minCoreLevel: 4, minCoreVersion: '0.5');
      final api = _FakeApi(
        (_, _, _) async => {
          'run': {'id': 'u-desk-1', 'state': 'running', 'step': 'download', 'cancellable': true},
        },
      );
      final ctrl = UpdateAllController(
        api: api,
        backendKey: 'http://fake|b1',
        prefs: prefs,
        clientKind: UpdateAllClientKind.desktopSelfUpdate,
        ownClientVersion: '0.4.1',
        ownClientBuild: '430',
        preDownloadDesktop: (r) async => preDownloaded.add(r.build),
        applyDesktopRestart: (r) async => restarted.add(r.build),
      );
      addTearDown(() {
        ctrl.dispose();
        prefs.dispose();
      });

      await ctrl.start(confirmed: _planCoreOnly.toConfirmed(), plannedNativeClient: release);
      expect(preDownloaded, [500]);
      expect(restarted, isEmpty);

      // 成功完成且實際內核相容 → 自動替換並重啟。
      const okRun = UpdateAllRun(
        id: 'u-desk-1',
        state: UpdateAllRunState.succeeded,
        step: UpdateAllStep.done,
        core: UpdateAllItem(state: UpdateAllItemState.succeeded, from: '0.4.1', to: '0.5'),
      );
      await ctrl.sync(
        summary: _allSummary(run: okRun),
        connected: true,
        nowMs: 50000,
        actualCompatClient: release,
        hadPlannedNativeClient: true,
      );
      expect(restarted, [500]);

      // 內核失敗情境：actualCompatClient 為 null → 絕不呼叫替換重啟，標記 incompatibleSkipped。
      final apiFail = _FakeApi(
        (_, _, _) async => {
          'run': {'id': 'u-desk-2', 'state': 'running', 'step': 'apply_core', 'cancellable': false},
        },
      );
      final ctrl2 = UpdateAllController(
        api: apiFail,
        backendKey: 'http://fake|b2',
        prefs: prefs,
        clientKind: UpdateAllClientKind.desktopSelfUpdate,
        ownClientVersion: '0.4.1',
        ownClientBuild: '430',
        applyDesktopRestart: (r) async => restarted.add(r.build),
      );
      addTearDown(ctrl2.dispose);
      await ctrl2.start(confirmed: _planCoreOnly.toConfirmed(), plannedNativeClient: release);
      const failedRun = UpdateAllRun(
        id: 'u-desk-2',
        state: UpdateAllRunState.failed,
        step: UpdateAllStep.done,
        core: UpdateAllItem(state: UpdateAllItemState.failed, from: '0.4.1', to: '0.5', code: 'core_rolled_back'),
      );
      await ctrl2.sync(
        summary: _allSummary(run: failedRun),
        connected: true,
        nowMs: 60000,
        actualCompatClient: null,
        hadPlannedNativeClient: true,
      );
      expect(restarted, [500]);
      expect(ctrl2.followUpPhase, UpdateAllFollowUpPhase.incompatibleSkipped);
    });

    test('Android 結束後自動開始 App 內下載；iPhone 結束後打開 iOS 更新方式區段', () async {
      final prefs = Prefs.memory();
      final androidStarted = <int>[];
      var iosOpened = 0;
      final api = _FakeApi(
        (_, _, _) async => {
          'run': {'id': 'u-mob', 'state': 'running', 'step': 'download', 'cancellable': true},
        },
      );

      final androidCtrl = UpdateAllController(
        api: api,
        backendKey: 'http://fake|a1',
        prefs: prefs,
        clientKind: UpdateAllClientKind.android,
        ownClientVersion: '0.4.1',
        ownClientBuild: '430',
        startAndroidDownload: (r) async => androidStarted.add(r.build),
      );
      final apk = _clientRelease('0.4.2', 440, platform: 'android');
      await androidCtrl.start(confirmed: _planCoreOnly.toConfirmed(), plannedNativeClient: apk);
      await androidCtrl.sync(
        summary: _allSummary(
          run: const UpdateAllRun(id: 'u-mob', state: UpdateAllRunState.succeeded, step: UpdateAllStep.done),
        ),
        connected: true,
        nowMs: 1000,
        actualCompatClient: apk,
        hadPlannedNativeClient: true,
      );
      expect(androidStarted, [440]);
      androidCtrl.dispose();

      final iosCtrl = UpdateAllController(
        api: api,
        backendKey: 'http://fake|i1',
        prefs: prefs,
        clientKind: UpdateAllClientKind.ios,
        ownClientVersion: '0.4.1',
        ownClientBuild: '430',
        openIosUpdateSection: () => iosOpened++,
      );
      final ipa = _clientRelease('0.4.2', 440, platform: 'ios');
      await iosCtrl.start(confirmed: _planCoreOnly.toConfirmed(), plannedNativeClient: ipa);
      await iosCtrl.sync(
        summary: _allSummary(
          run: const UpdateAllRun(id: 'u-mob', state: UpdateAllRunState.succeeded, step: UpdateAllStep.done),
        ),
        connected: true,
        nowMs: 2000,
        actualCompatClient: ipa,
        hadPlannedNativeClient: true,
      );
      expect(iosOpened, 1);
      expect(iosCtrl.followUpPhase, UpdateAllFollowUpPhase.openIos);
      iosCtrl.dispose();
      prefs.dispose();
    });

    test('409 confirmation_required 帶回最新 plan 供重確認；confirmation_changed 與部分失敗可重試；取消呼叫 /cancel', () async {
      final prefs = Prefs.memory();
      var attempt = 0;
      final api = _FakeApi((method, path, body) async {
        if (path == '/system/update/all/cancel') {
          return {
            'run': {'id': 'u-ok', 'state': 'cancelled', 'step': 'done', 'cancellable': false},
          };
        }
        attempt++;
        if (attempt == 1) {
          throw const ApiError('有新的未托管会话，请重新确认。', 409, {
            'code': 'confirmation_required',
            'error': '有新的未托管会话，请重新确认。',
            'plan': {
              'checkedAt': 1800000000000,
              'core': {'from': '0.4.1', 'to': '0.4.2', 'size': 41234567},
              'restart': true,
              'unheldSessions': 3,
              'migrate': false,
            },
          });
        }
        return {
          'run': {'id': 'u-ok', 'state': 'running', 'step': 'download', 'cancellable': true},
        };
      });
      final ctrl = UpdateAllController(
        api: api,
        backendKey: 'http://fake|b1',
        prefs: prefs,
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        ownClientBuild: '400',
      );
      addTearDown(() {
        ctrl.dispose();
        prefs.dispose();
      });

      final first = await ctrl.start(confirmed: _planCoreOnly.toConfirmed());
      expect(first, isA<UpdateAllNeedsReconfirm>());
      expect((first as UpdateAllNeedsReconfirm).plan?.unheldSessions, 3);
      expect(ctrl.reconfirmPlan?.unheldSessions, 3);

      // 重確認後重送成功。
      final second = await ctrl.start(confirmed: ctrl.reconfirmPlan!.toConfirmed());
      expect(second, isA<UpdateAllStarted>());

      // 取消更新。
      final cancelled = await ctrl.cancel('u-ok');
      expect(cancelled, isTrue);
      expect(api.calls.last.$2, '/system/update/all/cancel');

      // confirmation_changed 狀態呈現與重試可用。
      const changedRun = UpdateAllRun(
        id: 'u-chg',
        state: UpdateAllRunState.failed,
        step: UpdateAllStep.done,
        code: 'confirmation_changed',
        error: '重启前新增了 1 个未托管会话，已保留下载包，请重新确认。',
      );
      final changedView = ctrl.buildView(
        info: _info(),
        summary: _allSummary(plan: _planCoreOnly, run: changedRun),
        connected: true,
        nowMs: 10000,
      );
      expect(changedView.phase, UpdateAllDisplayPhase.confirmationChanged);
      expect(changedView.canRetry, isTrue);
    });

    test('以 run.requestId 辨識啟動方、cancel 仍回 running 時以後續 summary 為準、400/500 直接顯示錯誤', () async {
      final prefs = Prefs.memory();
      var reloads = 0;
      final api = _FakeApi((method, path, body) async {
        if (path == '/system/update/all/cancel') {
          // cancel 等待最多 5 秒後仍可能回傳 running，後續由 summary 決定。
          return {
            'run': {
              'id': 'u-r1',
              'requestId': 'req-match',
              'state': 'running',
              'step': 'download',
              'cancellable': true,
            },
          };
        }
        if ((body as Map)['requestId'] == 'req-400') {
          throw const ApiError('请求参数无效。', 400, {'code': 'invalid_request', 'error': '请求参数无效。'});
        }
        if (body['requestId'] == 'req-500') {
          throw const ApiError('无法保存更新状态。', 500, {'code': 'save_failed', 'error': '无法保存更新状态。'});
        }
        return {
          'run': {'id': 'u-r1', 'requestId': 'req-match', 'state': 'running', 'step': 'download', 'cancellable': true},
        };
      });
      var nextReq = 'req-400';
      final ctrl = UpdateAllController(
        api: api,
        backendKey: 'http://fake|b1',
        prefs: prefs,
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        ownClientBuild: '400',
        reloadPage: () => reloads++,
        requestIdGenerator: () => nextReq,
      );
      addTearDown(() {
        ctrl.dispose();
        prefs.dispose();
      });

      final bad400 = await ctrl.start(confirmed: _planCoreOnly.toConfirmed());
      expect(bad400, isA<UpdateAllStartFailed>());
      expect((bad400 as UpdateAllStartFailed).code, 'invalid_request');
      expect(ctrl.actionError, '请求参数无效。');

      nextReq = 'req-500';
      final bad500 = await ctrl.start(confirmed: _planCoreOnly.toConfirmed());
      expect(bad500, isA<UpdateAllStartFailed>());
      expect((bad500 as UpdateAllStartFailed).code, 'save_failed');
      expect(ctrl.actionError, '无法保存更新状态。');

      // 換另一個控制器發起成功並以 requestId 比對。
      nextReq = 'req-match';
      final ctrl2 = UpdateAllController(
        api: api,
        backendKey: 'http://fake|b2',
        prefs: prefs,
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        ownClientBuild: '400',
        reloadPage: () => reloads++,
        requestIdGenerator: () => nextReq,
      );
      addTearDown(ctrl2.dispose);
      await ctrl2.start(confirmed: _planBoth.toConfirmed());

      // cancel 回傳仍為 running：不得提前標記 handled，若後續成功仍會依 requestId 接續刷新。
      await ctrl2.cancel('u-r1');
      const otherClientRun = UpdateAllRun(
        id: 'u-r1',
        requestId: 'req-other-device',
        state: UpdateAllRunState.succeeded,
        step: UpdateAllStep.done,
      );
      expect(ctrl2.isInitiatedByThisClient(otherClientRun), isFalse);
      await ctrl2.sync(summary: _allSummary(run: otherClientRun), connected: true, nowMs: 10000);
      expect(reloads, 0);

      const matchedRun = UpdateAllRun(
        id: 'u-r1',
        requestId: 'req-match',
        state: UpdateAllRunState.succeeded,
        step: UpdateAllStep.done,
        web: UpdateAllItem(state: UpdateAllItemState.succeeded, from: '0.4.1', to: '0.4.3'),
      );
      expect(ctrl2.isInitiatedByThisClient(matchedRun), isTrue);
      await ctrl2.sync(summary: _allSummary(run: matchedRun), connected: true, nowMs: 11000);
      expect(reloads, 1);
    });

    test('更新成功後出現新版本時頁首與側欄恢復提示；無新版本時超過 10 分鐘自動收起', () {
      const baseMs = 1800000000000;
      const doneRun = UpdateAllRun(
        id: 'u-done-1',
        startedAt: baseMs - 60000,
        updatedAt: baseMs,
        state: UpdateAllRunState.succeeded,
        step: UpdateAllStep.done,
        core: UpdateAllItem(state: UpdateAllItemState.succeeded, from: '0.4.1', to: '0.4.2'),
      );

      // 1. 成功後剛結束（1 分鐘內）、無新 plan → 顯示「更新完成」。
      final recentDone = resolveUpdateAllView(
        capabilitySupported: true,
        serverAll: _allSummary(plan: null, run: doneRun),
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.2',
        connected: true,
        nowMs: baseMs + 60 * 1000,
      );
      expect(recentDone.phase, UpdateAllDisplayPhase.succeeded);
      expect(recentDone.sidebarKind, UpdateAllSidebarKind.none);

      // 2. 成功後超過 10 分鐘、仍無新 plan → 隱藏結果卡，不再卡住 7 天。
      final expiredDone = resolveUpdateAllView(
        capabilitySupported: true,
        serverAll: _allSummary(plan: null, run: doneRun),
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.2',
        connected: true,
        nowMs: baseMs + updateAllSucceededRetentionMs + 1000,
      );
      expect(expiredDone.visible, isFalse);

      // 3. 成功後雖然後端還留著 7 天內的 run，但又有新版 plan（0.4.3）→ 頁首與側欄皆恢復為可更新！
      const newerPlan = UpdateAllPlan(
        checkedAt: baseMs + 3600000,
        core: UpdateAllPlanCore(from: '0.4.2', to: '0.4.3', size: 42000000),
        restart: true,
      );
      final newerAvailable = resolveUpdateAllView(
        capabilitySupported: true,
        serverAll: _allSummary(plan: newerPlan, run: doneRun),
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.2',
        connected: true,
        nowMs: baseMs + 3600000,
      );
      expect(newerAvailable.phase, UpdateAllDisplayPhase.available);
      expect(newerAvailable.sidebarKind, UpdateAllSidebarKind.available);
      expect(newerAvailable.sidebarActionLabel, '全部更新');

      // 4. 成功後無伺服器 plan，但有更新的相容原生用戶端 → 同樣恢復為可更新。
      final newerNative = resolveUpdateAllView(
        capabilitySupported: true,
        serverAll: _allSummary(plan: null, run: doneRun),
        clientKind: UpdateAllClientKind.desktopSelfUpdate,
        ownClientVersion: '0.4.2',
        clientForPlan: _clientRelease('0.4.3', 460),
        connected: true,
        nowMs: baseMs + 120000,
      );
      expect(newerNative.phase, UpdateAllDisplayPhase.available);
      expect(newerNative.sidebarKind, UpdateAllSidebarKind.available);
    });

    test('失敗收起持久化至 Prefs（重開與側欄同步收起）；出現更高版本 plan 時恢復顯示可更新', () {
      final prefs = Prefs.memory();
      addTearDown(prefs.dispose);
      const baseMs = 1800000000000;
      const failedRun = UpdateAllRun(
        id: 'u-fail-1',
        startedAt: baseMs - 30000,
        updatedAt: baseMs,
        state: UpdateAllRunState.failed,
        step: UpdateAllStep.done,
        core: UpdateAllItem(state: UpdateAllItemState.failed, from: '0.4.1', to: '0.4.2', error: '校验失败'),
      );
      const sameTargetPlan = UpdateAllPlan(
        checkedAt: baseMs,
        core: UpdateAllPlanCore(from: '0.4.1', to: '0.4.2', size: 41234567),
        restart: true,
      );
      const newerTargetPlan = UpdateAllPlan(
        checkedAt: baseMs + 600000,
        core: UpdateAllPlanCore(from: '0.4.1', to: '0.4.3', size: 42000000),
        restart: true,
      );

      final api = _FakeApi((_, _, _) async => <String, dynamic>{});
      final ctrl = UpdateAllController(
        api: api,
        backendKey: 'http://fake|b1',
        prefs: prefs,
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        ownClientBuild: '400',
      );
      addTearDown(ctrl.dispose);

      // 收起前顯示失敗，側欄也是失敗。
      final before = ctrl.buildView(
        info: _info(),
        summary: _allSummary(plan: sameTargetPlan, run: failedRun),
        connected: true,
        nowMs: baseMs + 1000,
      );
      expect(before.phase, UpdateAllDisplayPhase.failed);
      expect(before.sidebarKind, UpdateAllSidebarKind.failed);

      // 收起後寫入 Prefs；新建第二個控制器（模擬重開 App／側欄）讀取同份 Prefs 仍為收起。
      ctrl.dismissResult(failedRun.id);
      expect(prefs.updateAllDismissedRun('http://fake|b1'), 'u-fail-1');

      final reopened = UpdateAllController(
        api: api,
        backendKey: 'http://fake|b1',
        prefs: prefs,
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        ownClientBuild: '400',
      );
      addTearDown(reopened.dispose);
      final afterReopen = reopened.buildView(
        info: _info(),
        summary: _allSummary(plan: sameTargetPlan, run: failedRun),
        connected: true,
        nowMs: baseMs + 5000,
      );
      expect(afterReopen.visible, isFalse);
      expect(afterReopen.sidebarKind, UpdateAllSidebarKind.none);

      // 若之後發佈了更新的版本（0.4.3 ≠ 0.4.2），即使之前收起過 u-fail-1 也立刻重新顯示可更新！
      final newer = reopened.buildView(
        info: _info(),
        summary: _allSummary(plan: newerTargetPlan, run: failedRun),
        connected: true,
        nowMs: baseMs + 600000,
      );
      expect(newer.phase, UpdateAllDisplayPhase.available);
      expect(newer.sidebarKind, UpdateAllSidebarKind.available);
    });

    test('應用級控制器綁定 UpdateFeed 與連線來源，離開設定頁期間 run 結束仍自動刷新一次', () async {
      final prefs = Prefs.memory();
      final conn = _Signal();
      var connected = true;
      var reloads = 0;
      Map<String, dynamic> summaryPayload = {
        'available': true,
        'channel': 'stable',
        'all': {
          'supported': true,
          'plan': {
            'checkedAt': 1800000000000,
            'web': {'from': '0.4.1', 'to': '0.4.2', 'size': 9000000},
            'restart': false,
          },
        },
      };
      final api = _FakeApi((method, path, body) async {
        if (method == 'GET' && path == '/system/update/summary') return summaryPayload;
        if (method == 'POST' && path == '/system/update/all') {
          return {
            'run': {
              'id': 'u-bg-1',
              'requestId': 'req-bg-1',
              'state': 'running',
              'step': 'download',
              'cancellable': true,
            },
          };
        }
        return <String, dynamic>{};
      });
      final feed = UpdateFeed(api);
      final ctrl = updateAllControllerOf(
        api,
        backendKey: 'http://fake|bg',
        prefs: prefs,
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        ownClientBuild: '400',
        reloadPage: () => reloads++,
      );
      ctrl.bindSources(
        feed: feed,
        connection: conn,
        isConnected: () => connected,
        readInfo: () => _info(),
        updater: DirectClientUpdater.instance,
        web: true,
      );
      addTearDown(() {
        feed.dispose();
        conn.dispose();
        prefs.dispose();
      });

      // 啟動更新後，沒有任何頁面呼叫 ctrl.sync（模擬使用者已關閉設定頁）。
      await Future<void>.delayed(Duration.zero);
      final outcome = await ctrl.start(confirmed: _planWebOnly.toConfirmed());
      expect(outcome, isA<UpdateAllStarted>());
      await Future<void>.delayed(Duration.zero);

      // 期間斷線再收到結束摘要（尚在斷線狀態，不先刷新），重連後由連線監聽器自動觸發一次刷新。
      connected = false;
      conn.fire();
      summaryPayload = {
        'available': true,
        'channel': 'stable',
        'all': {
          'supported': true,
          'run': {
            'id': 'u-bg-1',
            'requestId': 'req-bg-1',
            'state': 'succeeded',
            'step': 'done',
            'items': {
              'web': {'state': 'succeeded', 'from': '0.4.1', 'to': '0.4.2'},
            },
          },
        },
      };
      await feed.refresh();
      await Future<void>.delayed(Duration.zero);
      expect(reloads, 0);

      connected = true;
      conn.fire();
      await Future<void>.delayed(Duration.zero);
      expect(reloads, 1);

      // 再次觸發推送不重複刷新。
      await feed.refresh();
      await Future<void>.delayed(Duration.zero);
      expect(reloads, 1);
      ctrl.dispose();
    });

    test('桌面自更新經假 SelfUpdateChannel 等待 downloading → readyToRestart 後自動呼叫 applyAndRestart，失敗回報實際原因', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final prefs = Prefs.memory();
      final channel = _FakeSelfUpdateChannel();
      final selfUpdate = SelfUpdateController(channel: channel);
      final release = _clientRelease('0.5', 500);
      final api = _FakeApi(
        (_, _, _) async => {
          'run': {'id': 'u-m3', 'state': 'running', 'step': 'download', 'cancellable': true},
        },
      );
      final ctrl = UpdateAllController(
        api: api,
        backendKey: 'http://fake|m3',
        prefs: prefs,
        clientKind: UpdateAllClientKind.desktopSelfUpdate,
        ownClientVersion: '0.4.1',
        ownClientBuild: '430',
        selfUpdate: selfUpdate,
      );
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        ctrl.dispose();
        selfUpdate.dispose();
        prefs.dispose();
      });

      // start() 提前開始下載 build 500（仍停在 downloading，未就緒）。
      await ctrl.start(confirmed: _planCoreOnly.toConfirmed(), plannedNativeClient: release);
      await Future<void>.delayed(Duration.zero);
      expect(channel.startedBuilds, [500]);
      expect(channel.applyCount, 0);

      // run 結束時 build 500 仍在 downloading：繼續等待，不重複呼叫 startUpdate、也不提前標 done！
      const okRun = UpdateAllRun(
        id: 'u-m3',
        state: UpdateAllRunState.succeeded,
        step: UpdateAllStep.done,
        core: UpdateAllItem(state: UpdateAllItemState.succeeded, from: '0.4.1', to: '0.5'),
      );
      await ctrl.sync(
        summary: _allSummary(run: okRun),
        connected: true,
        nowMs: 10000,
        actualCompatClient: release,
        hadPlannedNativeClient: true,
      );
      expect(channel.startedBuilds, [500]);
      expect(channel.applyCount, 0);
      expect(ctrl.followUpPhase, UpdateAllFollowUpPhase.downloading);

      // 原生通道推進到 readyToRestart(build: 500) → 控制器立刻自動呼叫 applyAndRestart！
      channel.emitState(
        const SelfUpdateState(
          phase: SelfUpdatePhase.readyToRestart,
          build: 500,
          version: '0.5',
          name: 'Tap-Code-0.5-macos',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(channel.applyCount, 1);
      expect(ctrl.followUpPhase, UpdateAllFollowUpPhase.restarting);

      // 另一個實例測 manualRequired → 呈現實際原因而不標 done。
      final ch2 = _FakeSelfUpdateChannel();
      final su2 = SelfUpdateController(channel: ch2);
      final ctrlFail = UpdateAllController(
        api: api,
        backendKey: 'http://fake|m3-fail',
        prefs: prefs,
        clientKind: UpdateAllClientKind.desktopSelfUpdate,
        ownClientVersion: '0.4.1',
        ownClientBuild: '430',
        selfUpdate: su2,
      );
      addTearDown(() {
        ctrlFail.dispose();
        su2.dispose();
      });
      await ctrlFail.startClientOnly(release);
      ch2.emitState(
        const SelfUpdateState(
          phase: SelfUpdatePhase.manualRequired,
          build: 500,
          version: '0.5',
          errorCode: SelfUpdateErrorCode.readOnlyLocation,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(ctrlFail.followUpPhase, UpdateAllFollowUpPhase.failed);
      expect(ctrlFail.followUpError, contains('只读'));
    });

    test('桌面已就緒建置號與實際相容版本不符時，先 deferRestart 放棄錯誤預備檔再下載正確建置號並自動重啟', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final prefs = Prefs.memory();
      final channel = _FakeSelfUpdateChannel();
      final selfUpdate = SelfUpdateController(channel: channel);
      final planned500 = _clientRelease('0.5', 500);
      final fallback440 = _clientRelease('0.4.4', 440);
      final api = _FakeApi(
        (_, _, _) async => {
          'run': {'id': 'u-m4', 'state': 'running', 'step': 'download', 'cancellable': true},
        },
      );
      final ctrl = UpdateAllController(
        api: api,
        backendKey: 'http://fake|m4',
        prefs: prefs,
        clientKind: UpdateAllClientKind.desktopSelfUpdate,
        ownClientVersion: '0.4.1',
        ownClientBuild: '430',
        selfUpdate: selfUpdate,
      );
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        ctrl.dispose();
        selfUpdate.dispose();
        prefs.dispose();
      });

      // 提前下載 build 500 並已進入 readyToRestart(build: 500)。
      await ctrl.start(confirmed: _planCoreOnly.toConfirmed(), plannedNativeClient: planned500);
      await Future<void>.delayed(Duration.zero);
      channel.emitState(
        const SelfUpdateState(
          phase: SelfUpdatePhase.readyToRestart,
          build: 500,
          version: '0.5',
          name: 'Tap-Code-0.5-macos',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(selfUpdate.state.phase, SelfUpdatePhase.readyToRestart);
      expect(selfUpdate.state.build, 500);

      // 核心回退，實際相容的用戶端退回 build 440：不得拿 build 500 直接 applyAndRestart！
      const rolledBackRun = UpdateAllRun(
        id: 'u-m4',
        state: UpdateAllRunState.partial,
        step: UpdateAllStep.done,
        core: UpdateAllItem(state: UpdateAllItemState.failed, from: '0.4.1', to: '0.5', code: 'core_rolled_back'),
      );
      await ctrl.sync(
        summary: _allSummary(run: rolledBackRun),
        connected: true,
        nowMs: 20000,
        actualCompatClient: fallback440,
        hadPlannedNativeClient: true,
      );
      expect(channel.discardCount, 1);
      expect(channel.applyCount, 0);
      expect(channel.startedBuilds, [500, 440]);
      expect(ctrl.followUpPhase, UpdateAllFollowUpPhase.downloading);

      // 440 就緒後才自動呼叫 applyAndRestart。
      channel.emitState(
        const SelfUpdateState(
          phase: SelfUpdatePhase.readyToRestart,
          build: 440,
          version: '0.4.4',
          name: 'Tap-Code-0.4.4-macos',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(channel.applyCount, 1);
      expect(ctrl.followUpPhase, UpdateAllFollowUpPhase.restarting);
    });

    test('Android 未接入 App 內下載回呼時不標完成，進入 manualAndroid 提示前往客户端分頁手動下載', () async {
      final prefs = Prefs.memory();
      final api = _FakeApi(
        (_, _, _) async => {
          'run': {'id': 'u-m7', 'state': 'running', 'step': 'download', 'cancellable': true},
        },
      );
      final ctrl = UpdateAllController(
        api: api,
        backendKey: 'http://fake|m7',
        prefs: prefs,
        clientKind: UpdateAllClientKind.android,
        ownClientVersion: '0.4.1',
        ownClientBuild: '430',
        startAndroidDownload: null,
      );
      addTearDown(() {
        ctrl.dispose();
        prefs.dispose();
      });

      final apk = _clientRelease('0.4.2', 440, platform: 'android');
      await ctrl.start(confirmed: _planCoreOnly.toConfirmed(), plannedNativeClient: apk);
      await ctrl.sync(
        summary: _allSummary(
          run: const UpdateAllRun(id: 'u-m7', state: UpdateAllRunState.succeeded, step: UpdateAllStep.done),
        ),
        connected: true,
        nowMs: 1000,
        actualCompatClient: apk,
        hadPlannedNativeClient: true,
      );
      expect(ctrl.followUpPhase, UpdateAllFollowUpPhase.manualAndroid);
      final view = ctrl.buildView(
        info: _info(),
        summary: _allSummary(
          run: const UpdateAllRun(
            id: 'u-m7',
            updatedAt: 1000,
            state: UpdateAllRunState.succeeded,
            step: UpdateAllStep.done,
          ),
        ),
        connected: true,
        nowMs: 2000,
      );
      expect(view.detail, '请在客户端分页下载安装包');
    });

    test('S8：上傳中透過 ClientUpdate.holdWhile 標記 busy，阻止瀏覽器自動刷新並改為 promptReload', () async {
      final prefs = Prefs.memory();
      final uploadToken = Object();
      var uploading = true;
      ClientUpdate.instance.holdWhile(uploadToken, () => uploading);
      addTearDown(() {
        ClientUpdate.instance.release(uploadToken);
        prefs.dispose();
      });
      expect(ClientUpdate.instance.busy, isTrue);

      var reloads = 0;
      final api = _FakeApi(
        (_, _, _) async => {
          'run': {'id': 'u-s8', 'state': 'running', 'step': 'download', 'cancellable': true},
        },
      );
      final ctrl = UpdateAllController(
        api: api,
        backendKey: 'http://fake|s8',
        prefs: prefs,
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        ownClientBuild: '400',
        reloadPage: () => reloads++,
        isBusy: () => ClientUpdate.instance.busy,
      );
      addTearDown(ctrl.dispose);

      await ctrl.start(confirmed: _planWebOnly.toConfirmed());
      await ctrl.sync(
        summary: _allSummary(
          run: const UpdateAllRun(
            id: 'u-s8',
            state: UpdateAllRunState.succeeded,
            step: UpdateAllStep.done,
            web: UpdateAllItem(state: UpdateAllItemState.succeeded, from: '0.4.1', to: '0.4.3'),
          ),
        ),
        connected: true,
        nowMs: 10000,
      );
      expect(reloads, 0);
      expect(ctrl.followUpPhase, UpdateAllFollowUpPhase.promptReload);

      uploading = false;
      expect(ClientUpdate.instance.busy, isFalse);
    });

    test('M10：syncFromStatus 與 checkChannel 保留既有 summary.all；WebUpdateFeed 變更操作通知重讀 summary', () async {
      var summaryCalls = 0;
      final api = _FakeApi((method, path, body) async {
        if (method == 'GET' && path == '/system/update/summary') {
          summaryCalls++;
          return {
            'available': true,
            'channel': 'stable',
            'all': {
              'supported': true,
              'plan': {
                'checkedAt': 1800000000000,
                'core': {'from': '0.4.1', 'to': '0.4.2', 'size': 41234567},
                'restart': true,
              },
            },
          };
        }
        if (method == 'POST' && path.startsWith('/system/update/check')) {
          // 真實後端 /system/update/check 回應不含 all。
          return {
            'available': true,
            'channel': 'preview',
            'installed': {'version': '0.4.1'},
            'latest': {'version': '0.4.2', 'channel': 'preview', 'newer': true},
            'download': {'state': 'idle'},
          };
        }
        if (path.startsWith('/system/web-update')) {
          return {
            'available': true,
            'channel': 'stable',
            'download': {'state': 'idle'},
          };
        }
        return <String, dynamic>{};
      });

      final feed = UpdateFeed(api);
      addTearDown(feed.dispose);
      await feed.refresh();
      expect(summaryCalls, 1);
      expect(feed.summary?.all?.plan?.core?.to, '0.4.2');

      // 模擬打開更新頁讀 GET /system/update（回應不含 all）後呼叫 syncFromStatus：必須保留 all！
      final statusWithoutAll = UpdateStatus.fromJson({
        'available': true,
        'channel': 'stable',
        'installed': {'version': '0.4.1'},
        'latest': {'version': '0.4.2', 'channel': 'stable', 'newer': true},
        'download': {'state': 'idle'},
      });
      feed.syncFromStatus(statusWithoutAll);
      expect(feed.summary?.all?.supported, isTrue);
      expect(feed.summary?.all?.plan?.core?.to, '0.4.2');

      // checkChannel 回應同樣不含 all：保留 all 並背景重讀一次 summary。
      await feed.checkChannel('preview');
      await Future<void>.delayed(Duration.zero);
      expect(feed.summary?.all?.supported, isTrue);
      expect(summaryCalls, 2);

      // WebUpdateFeed 檢查、切換頻道後觸發 onSummaryStale 通知重讀 summary。
      var staleCalls = 0;
      final webFeed = WebUpdateFeed(api, onSummaryStale: () => staleCalls++);
      addTearDown(webFeed.dispose);
      await webFeed.check();
      await webFeed.setChannel('preview');
      expect(staleCalls, 2);
    });

    test(
      'Android 透過 SelfUpdateController 驅動：run 期間不提前下載；permissionRequired → staging → failed(cancelled) 持續監聽並依序更新，重開不重下',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final prefs = Prefs.memory();
        final apk = _clientRelease('0.4.2', 440, platform: 'android');
        final api = _FakeApi(
          (_, _, _) async => {
            'run': {'id': 'u-and-1', 'state': 'running', 'step': 'download', 'cancellable': true},
          },
        );

        // 1. run 期間絕不提前下載；結束重連後開始下載，進入 permissionRequired 後繼續監聽 staging 與 failed(cancelled)。
        final ch1 = _FakeSelfUpdateChannel();
        final su1 = SelfUpdateController(channel: ch1);
        final ctrl1 = UpdateAllController(
          api: api,
          backendKey: 'http://fake|and1',
          prefs: prefs,
          clientKind: UpdateAllClientKind.android,
          ownClientVersion: '0.4.1',
          ownClientBuild: '430',
          selfUpdate: su1,
        );
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          ctrl1.dispose();
          su1.dispose();
          prefs.dispose();
        });

        await ctrl1.start(confirmed: _planCoreOnly.toConfirmed(), plannedNativeClient: apk);
        await Future<void>.delayed(Duration.zero);
        expect(ch1.startedBuilds, isEmpty);
        expect(ctrl1.followUpPhase, UpdateAllFollowUpPhase.waitingForRun);

        const okRun1 = UpdateAllRun(
          id: 'u-and-1',
          updatedAt: 1000,
          state: UpdateAllRunState.succeeded,
          step: UpdateAllStep.done,
          core: UpdateAllItem(state: UpdateAllItemState.succeeded, from: '0.4.1', to: '0.4.2'),
        );
        await ctrl1.sync(
          summary: _allSummary(run: okRun1),
          connected: true,
          nowMs: 2000,
          actualCompatClient: apk,
          hadPlannedNativeClient: true,
        );
        expect(ch1.startedBuilds, [440]);
        expect(ctrl1.followUpPhase, UpdateAllFollowUpPhase.downloading);

        // 階段 A：permissionRequired（不標完成，繼續監聽不停止）。
        ch1.emitState(
          const SelfUpdateState(
            phase: SelfUpdatePhase.permissionRequired,
            build: 440,
            version: '0.4.2',
            name: 'Tap-Code-0.4.2-android-arm64.apk',
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(ctrl1.followUpPhase, UpdateAllFollowUpPhase.androidPermissionRequired);
        expect(ch1.applyCount, 0);
        final permView = ctrl1.buildView(
          info: _info(version: '0.4.2'),
          summary: _allSummary(run: okRun1),
          connected: true,
          nowMs: 3000,
          clientForPlan: apk,
        );
        expect(permView.phase, UpdateAllDisplayPhase.actionRequired);
        expect(permView.detail, '请在系统设置中允许安装未知应用，然后返回继续安装');

        // 階段 B：使用者允許後返回，原生端推進至 staging → 卡片立即切到準備安裝。
        ch1.emitState(
          const SelfUpdateState(
            phase: SelfUpdatePhase.staging,
            build: 440,
            version: '0.4.2',
            name: 'Tap-Code-0.4.2-android-arm64.apk',
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(ctrl1.followUpPhase, UpdateAllFollowUpPhase.staging);
        final stagingView = ctrl1.buildView(
          info: _info(version: '0.4.2'),
          summary: _allSummary(run: okRun1),
          connected: true,
          nowMs: 3500,
          clientForPlan: apk,
        );
        expect(stagingView.phase, UpdateAllDisplayPhase.running);
        expect(stagingView.headline, '正在准备安装客户端…');

        // 階段 C：使用者於系統確認視窗按取消 → 原生送 failed(cancelled)，停止監聽並呈現已取消說明。
        const cancelState = SelfUpdateState(
          phase: SelfUpdatePhase.failed,
          build: 440,
          version: '0.4.2',
          errorCode: SelfUpdateErrorCode.cancelled,
          message: '已取消安装。可点击「重试」重新下载并安装。',
        );
        ch1.emitState(cancelState);
        await Future<void>.delayed(Duration.zero);
        expect(ctrl1.followUpPhase, UpdateAllFollowUpPhase.failed);
        expect(ctrl1.followUpError, '已取消安装。可点击「重试」重新下载并安装。');
        expect(ch1.applyCount, 0);
        final cancelView = ctrl1.buildView(
          info: _info(version: '0.4.2'),
          summary: _allSummary(run: okRun1),
          connected: true,
          nowMs: 4000,
          clientForPlan: apk,
        );
        expect(cancelView.phase, UpdateAllDisplayPhase.partial);
        expect(cancelView.detail, '已取消安装。可点击「重试」重新下载并安装。');

        // 到 failed 已停止監聽：後續再推 staging 不再變動。
        ch1.emitState(
          const SelfUpdateState(
            phase: SelfUpdatePhase.staging,
            build: 440,
            version: '0.4.2',
            name: 'Tap-Code-0.4.2-android-arm64.apk',
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(ctrl1.followUpPhase, UpdateAllFollowUpPhase.failed);

        // 模擬授權期間系統殺掉 App 後重開：Prefs 已記 handled=true，新建控制器同步同一 run 絕不重新啟動下載。
        final chReopen = _FakeSelfUpdateChannel();
        final suReopen = SelfUpdateController(channel: chReopen);
        final reopened = UpdateAllController(
          api: api,
          backendKey: 'http://fake|and1',
          prefs: prefs,
          clientKind: UpdateAllClientKind.android,
          ownClientVersion: '0.4.1',
          ownClientBuild: '430',
          selfUpdate: suReopen,
        );
        addTearDown(() {
          reopened.dispose();
          suReopen.dispose();
        });
        await reopened.sync(
          summary: _allSummary(run: okRun1),
          connected: true,
          nowMs: 4500,
          actualCompatClient: apk,
          hadPlannedNativeClient: true,
        );
        expect(chReopen.startedBuilds, isEmpty);

        // 2. permissionRequired → idle 時同樣停止監聽並歸位。
        final ch2 = _FakeSelfUpdateChannel();
        final su2 = SelfUpdateController(channel: ch2);
        final ctrl2 = UpdateAllController(
          api: api,
          backendKey: 'http://fake|and2',
          prefs: prefs,
          clientKind: UpdateAllClientKind.android,
          ownClientVersion: '0.4.1',
          ownClientBuild: '430',
          selfUpdate: su2,
        );
        addTearDown(() {
          ctrl2.dispose();
          su2.dispose();
        });
        await ctrl2.start(confirmed: _planCoreOnly.toConfirmed(), plannedNativeClient: apk);
        await ctrl2.sync(
          summary: _allSummary(run: okRun1),
          connected: true,
          nowMs: 5000,
          actualCompatClient: apk,
          hadPlannedNativeClient: true,
        );
        ch2.emitState(
          const SelfUpdateState(
            phase: SelfUpdatePhase.permissionRequired,
            build: 440,
            version: '0.4.2',
            name: 'Tap-Code-0.4.2-android-arm64.apk',
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(ctrl2.followUpPhase, UpdateAllFollowUpPhase.androidPermissionRequired);
        ch2.emitState(SelfUpdateState.idle);
        await Future<void>.delayed(Duration.zero);
        expect(ctrl2.followUpPhase, UpdateAllFollowUpPhase.idle);
      },
    );

    test('重連時 /info 尚未追上 run.core.to 不先判斷相容也不寫入 handled，待新版本 /info 通知後恰好啟動一次', () async {
      expect(updateAllCoreVersionMatches('0.5', '0.5'), isTrue);
      expect(updateAllCoreVersionMatches('v0.5', '0.5'), isTrue);
      expect(updateAllCoreVersionMatches('pre-0.1.4', 'pre-0.1.4'), isTrue);
      expect(updateAllCoreVersionMatches('pre-0.1.4', 'dev-0.1.4'), isFalse);
      expect(updateAllCoreVersionMatches('0.4.1', '0.5'), isFalse);

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final prefs = Prefs.memory();
      final conn = _Signal();
      final channel = _FakeSelfUpdateChannel();
      final selfUpdate = SelfUpdateController(channel: channel);
      final apk = _clientRelease(
        '0.5',
        500,
        platform: 'android',
        minCoreLevel: 4,
        minCoreVersion: '0.5',
        compatibleWithCurrentCore: true,
        compatibleWithTargetCore: true,
      );
      DirectClientUpdater.debugSeedChannel(
        'stable',
        DirectClientChannelSnapshot(channel: 'stable', checkedAt: 1800000000000, clients: {'android': apk}),
      );

      var currentInfo = _info(
        version: '0.4.1',
        compat: const CoreCompat(coreApiLevel: 2, minClientLevel: 1, channel: 'stable'),
      );
      var connected = true;
      Map<String, dynamic> summaryPayload = {
        'available': true,
        'channel': 'stable',
        'all': {
          'supported': true,
          'plan': {
            'checkedAt': 1800000000000,
            'core': {'from': '0.4.1', 'to': '0.5', 'size': 41234567, 'coreApiLevel': 4, 'minClientLevel': 1},
            'restart': true,
          },
        },
      };
      final api = _FakeApi((method, path, body) async {
        if (method == 'GET' && path == '/system/update/summary') return summaryPayload;
        if (method == 'POST' && path == '/system/update/all') {
          return {
            'run': {
              'id': 'u-stale-info',
              'requestId': 'req-stale-info',
              'state': 'running',
              'step': 'download',
              'cancellable': true,
            },
          };
        }
        return <String, dynamic>{};
      });
      final feed = UpdateFeed(api);
      final ctrl = UpdateAllController(
        api: api,
        backendKey: 'http://fake|stale-info',
        prefs: prefs,
        clientKind: UpdateAllClientKind.android,
        ownClientVersion: '0.4.1',
        ownClientBuild: '430',
        selfUpdate: selfUpdate,
      );
      ctrl.bindSources(
        feed: feed,
        connection: conn,
        isConnected: () => connected,
        readInfo: () => currentInfo,
        updater: DirectClientUpdater.instance,
        web: false,
      );
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        DirectClientUpdater.debugReset();
        ctrl.dispose();
        selfUpdate.dispose();
        feed.dispose();
        conn.dispose();
        prefs.dispose();
      });

      await Future<void>.delayed(Duration.zero);
      await ctrl.start(confirmed: _planCoreOnly.toConfirmed(), plannedNativeClient: apk);
      await Future<void>.delayed(Duration.zero);

      // 內核已重啟完成並推回 run succeeded（core.to = 0.5），但 /info 還沒讀完仍是舊版 0.4.1（coreApiLevel 2）。
      summaryPayload = {
        'available': true,
        'channel': 'stable',
        'all': {
          'supported': true,
          'run': {
            'id': 'u-stale-info',
            'requestId': 'req-stale-info',
            'state': 'succeeded',
            'step': 'done',
            'items': {
              'core': {'state': 'succeeded', 'from': '0.4.1', 'to': '0.5'},
            },
          },
        },
      };
      await feed.refresh();
      await Future<void>.delayed(Duration.zero);

      final beforeRecord = UpdateAllInitiatedRecord.fromJson(prefs.updateAllRecord('http://fake|stale-info'));
      expect(beforeRecord?.handled, isFalse);
      expect(ctrl.followUpPhase, isNot(UpdateAllFollowUpPhase.incompatibleSkipped));
      expect(channel.startedBuilds, isEmpty);

      // /info 讀完回報新版 0.5（coreApiLevel 4）並通知連線來源 → 恰好啟動一次下載並標記 handled！
      currentInfo = _info(
        version: '0.5',
        compat: const CoreCompat(coreApiLevel: 4, minClientLevel: 1, channel: 'stable'),
      );
      conn.fire();
      await Future<void>.delayed(Duration.zero);

      final afterRecord = UpdateAllInitiatedRecord.fromJson(prefs.updateAllRecord('http://fake|stale-info'));
      expect(afterRecord?.handled, isTrue);
      expect(channel.startedBuilds, [500]);

      // 再次通知不重複啟動。
      conn.fire();
      await Future<void>.delayed(Duration.zero);
      expect(channel.startedBuilds, [500]);
    });

    test('網頁端自動刷新與手動刷新皆寫入 ClientUpdate 已更新標記並帶入此次更新版本，不影響 reloadPage 覆寫', () async {
      final prefs = Prefs.memory();
      final storage = <String, String>{};
      var defaultReloads = 0;
      var overrideReloads = 0;
      final clientUpdate = ClientUpdate(
        build: '400',
        read: (key) => storage[key],
        write: (key, value) {
          if (value == null) {
            storage.remove(key);
          } else {
            storage[key] = value;
          }
        },
        reloadPage: () => defaultReloads++,
      );
      final api = _FakeApi(
        (_, _, _) async => {
          'run': {'id': 'u-web-mark', 'state': 'running', 'step': 'download', 'cancellable': true},
        },
      );

      // 1. 自動刷新（僅更新網頁版 0.4.1 → 0.4.3）：寫入 _updatedKey 且版本為 0.4.3，而非舊內核 0.4.1。
      final ctrl = UpdateAllController(
        api: api,
        backendKey: 'http://fake|mark1',
        prefs: prefs,
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        ownClientBuild: '400',
        clientUpdate: clientUpdate,
      );
      addTearDown(() {
        ctrl.dispose();
        prefs.dispose();
      });

      await ctrl.start(confirmed: _planWebOnly.toConfirmed());
      const webDone = UpdateAllRun(
        id: 'u-web-mark',
        state: UpdateAllRunState.succeeded,
        step: UpdateAllStep.done,
        web: UpdateAllItem(state: UpdateAllItemState.succeeded, from: '0.4.1', to: '0.4.3'),
      );
      await ctrl.sync(summary: _allSummary(run: webDone), connected: true, nowMs: 10000);
      expect(defaultReloads, 1);
      expect(storage['tap-code.app.updated'], isNotNull);
      expect(clientUpdate.takeUpdated(), isTrue);
      expect(clientUpdate.updatedVersion, '0.4.3');
      expect(updatedText(clientUpdate.updatedVersion ?? '0.4.1'), '已更新到 0.4.3');

      // 2. 手動點擊「刷新页面」＋ 自訂 reloadPage 覆寫：仍寫入標記並走覆寫的 reloadPage。
      final ctrlManual = UpdateAllController(
        api: api,
        backendKey: 'http://fake|mark2',
        prefs: prefs,
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        ownClientBuild: '400',
        clientUpdate: clientUpdate,
        reloadPage: () => overrideReloads++,
        isBusy: () => true,
      );
      addTearDown(ctrlManual.dispose);
      await ctrlManual.start(confirmed: _planCoreOnly.toConfirmed());
      const coreDone = UpdateAllRun(
        id: 'u-web-mark',
        state: UpdateAllRunState.succeeded,
        step: UpdateAllStep.done,
        core: UpdateAllItem(state: UpdateAllItemState.succeeded, from: '0.4.1', to: '0.4.2'),
      );
      await ctrlManual.sync(summary: _allSummary(run: coreDone), connected: true, nowMs: 20000);
      expect(ctrlManual.followUpPhase, UpdateAllFollowUpPhase.promptReload);
      expect(storage['tap-code.app.updated'], isNull);

      ctrlManual.confirmManualReload();
      expect(overrideReloads, 1);
      expect(defaultReloads, 1);
      expect(clientUpdate.takeUpdated(), isTrue);
      expect(clientUpdate.updatedVersion, '0.4.2');
      expect(updatedText(clientUpdate.updatedVersion ?? '0.4.1'), '已更新到 0.4.2');
    });
  });
}
