// 「全部更新」頁首卡片、確認卡（電腦頁首內聯與手機右側推入頁）及側欄單槽提示的元件測試；
// 設定 EXPORT_UPDATE_ALL_SHOTS=1 時從真實 UpdatePage 整頁與真實 SidebarNoticeSlot 匯出 18 張截圖至 .tap-code/preview/update-all/。
import 'dart:async' show Completer;
import 'dart:io' show Directory, File, Platform;
import 'dart:ui' as ui;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart' show Link;
import 'package:tap_code/logic/backend_info.dart';
import 'package:tap_code/logic/settings_nav.dart' show SectionId;
import 'package:tap_code/logic/update.dart';
import 'package:tap_code/logic/update_all.dart';
import 'package:tap_code/pages/settings/settings.dart' show showSettings;
import 'package:tap_code/pages/settings/update_all_banner.dart';
import 'package:tap_code/pages/sidebar_notices.dart';
import 'package:tap_code/platform/self_update.dart';
import 'package:tap_code/state/client_update.dart';
import 'package:tap_code/state/direct_client_updater.dart';
import 'package:tap_code/state/notice_feeds.dart' show UpdateFeed, updateFeedOf;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/self_update.dart';
import 'package:tap_code/state/servers.dart' show MemoryStore, Server, Servers;
import 'package:tap_code/state/update_all_controller.dart' show updateAllControllerOf;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart' show UiScale;

import 'flutter_test_config.dart' show testSans;
import 'login_test.dart' show phone, wrap;
import 'settings_test.dart' show FakeWorkspace, fakeInfo, open, tapText;

const _now = 1800000000000;

const _planBoth = UpdateAllPlan(
  checkedAt: _now,
  core: UpdateAllPlanCore(from: '0.4.1', to: '0.4.2', size: 41234567),
  web: UpdateAllPlanWeb(from: '0.4.1', to: '0.4.3', size: 9345678),
  restart: true,
  unheldSessions: 2,
);

const _desktopRelease = ClientRelease(
  platform: 'macos',
  build: 450,
  version: '0.4.2',
  channel: 'stable',
  name: 'Tap-Code-0.4.2-macos-unsigned.dmg',
  size: 28311552,
  url: 'https://example.com/dmg',
  sha256Url: 'https://example.com/dmg.sha256',
  sigUrl: 'https://example.com/dmg.sig',
);

UpdateAllViewState _availableView({UpdateAllClientKind kind = UpdateAllClientKind.desktopSelfUpdate}) =>
    resolveUpdateAllView(
      capabilitySupported: true,
      serverAll: const UpdateAllSummary(supported: true, plan: _planBoth),
      clientKind: kind,
      ownClientVersion: '0.4.1',
      clientForPlan: kind == UpdateAllClientKind.web ? null : _desktopRelease,
      connected: true,
      nowMs: _now,
    );

UpdateAllViewState _runningReconnectView() => resolveUpdateAllView(
  capabilitySupported: true,
  serverAll: const UpdateAllSummary(
    supported: true,
    plan: _planBoth,
    run: UpdateAllRun(
      id: 'u-run',
      startedAt: _now - 75000,
      updatedAt: _now - 70000,
      state: UpdateAllRunState.running,
      step: UpdateAllStep.waitCore,
      cancellable: false,
      core: UpdateAllItem(state: UpdateAllItemState.applying, from: '0.4.1', to: '0.4.2'),
      web: UpdateAllItem(state: UpdateAllItemState.ready, from: '0.4.1', to: '0.4.3'),
    ),
  ),
  clientKind: UpdateAllClientKind.desktopSelfUpdate,
  ownClientVersion: '0.4.1',
  clientForPlan: _desktopRelease,
  connected: false,
  disconnectedSinceMs: _now - 72000,
  nowMs: _now,
  followUpPhase: UpdateAllFollowUpPhase.waitingForRun,
);

UpdateAllViewState _partialFailedView() => resolveUpdateAllView(
  capabilitySupported: true,
  serverAll: const UpdateAllSummary(
    supported: true,
    plan: UpdateAllPlan(
      checkedAt: _now,
      web: UpdateAllPlanWeb(from: '0.4.1', to: '0.4.3', size: 9345678),
    ),
    run: UpdateAllRun(
      id: 'u-partial',
      startedAt: _now - 40000,
      updatedAt: _now - 5000,
      state: UpdateAllRunState.partial,
      step: UpdateAllStep.done,
      cancellable: false,
      core: UpdateAllItem(state: UpdateAllItemState.succeeded, from: '0.4.1', to: '0.4.2'),
      web: UpdateAllItem(
        state: UpdateAllItemState.failed,
        from: '0.4.1',
        to: '0.4.3',
        code: 'verify_failed',
        error: '网页客户端安装包校验不通过，请重试。',
      ),
    ),
  ),
  clientKind: UpdateAllClientKind.web,
  ownClientVersion: '0.4.1',
  connected: true,
  nowMs: _now,
);

class _FakeSummaryApi extends Api {
  _FakeSummaryApi(this.summaryJson) : super('http://fake', 't');
  final Map<String, dynamic> summaryJson;

  @override
  Future<T> get<T>(String path, {Duration wait = const Duration(seconds: 20), Map<String, String>? headers}) async =>
      summaryJson as T;
}

void main() {
  group('UpdateAllHeaderCard 與確認流程', () {
    testWidgets('不支援時（UpdateAllViewState.hidden）完全不顯示頁首卡片，原設定頁不變', (tester) async {
      await open(
        tester,
        desktop: true,
        section: SectionId.update,
        extra: (method, path, _) => switch ((method, path)) {
          ('GET', '/system/update/summary') => {
            'available': true,
            'version': '0.4.1',
            'latest': {'version': '0.4.2', 'channel': 'stable', 'size': 9437184, 'newer': true, 'restart': true},
            'download': {'state': 'idle'},
          },
          _ => null,
        },
        prepare: (workspace) async {
          await updateFeedOf(workspace.space.api, backendId: workspace.space.server.id).refresh();
        },
      );
      expect(find.byKey(const ValueKey('update-all-header-card')), findsNothing);
      expect(find.text('全部更新'), findsNothing);
    });

    testWidgets('電腦版點擊「全部更新」在頁首原地展開確認卡，顯示桌面自動重啟說明與 0.6s 防誤觸延遲', (tester) async {
      UpdateAllConfirmed? sent;
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 860);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        wrap(
          UiScale(
            touch: false,
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: UpdateAllHeaderCard(
                view: _availableView(),
                serverName: '本机',
                clientKind: UpdateAllClientKind.desktopSelfUpdate,
                onStart: (confirmed) async {
                  sent = confirmed;
                  return true;
                },
              ),
            ),
          ),
          Brightness.light,
        ),
      );

      expect(find.text('当前服务器有 3 项可更新'), findsOneWidget);
      await tapText(tester, '全部更新');
      expect(find.byKey(const ValueKey('update-all-confirm-card')), findsOneWidget);
      expect(find.text('确认更新当前服务器'), findsOneWidget);
      expect(find.text('执行内核将重启，页面连接会中断几秒；2 个会话将结束。'), findsOneWidget);
      expect(find.textContaining('客户端将自动重新启动'), findsAtLeastNWidgets(1));

      // unheldSessions > 0 時前 0.6 秒不允許誤觸送出。
      await tester.tap(find.byKey(const ValueKey('update-all-confirm-start-btn')));
      await tester.pump();
      expect(sent, isNull);

      await tester.pump(const Duration(milliseconds: 650));
      await tester.tap(find.byKey(const ValueKey('update-all-confirm-start-btn')));
      await tester.pumpAndSettle();
      expect(sent?.restart, isTrue);
      expect(sent?.unheldSessions, 2);
    });

    testWidgets('手機版點擊「全部更新」自右側推入獨立確認頁，點擊取消返回', (tester) async {
      await phone(tester);
      await tester.pumpWidget(
        wrap(
          UiScale(
            touch: true,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: UpdateAllHeaderCard(
                view: _availableView(kind: UpdateAllClientKind.web),
                serverName: '本机',
                clientKind: UpdateAllClientKind.web,
                onStart: (_) async => true,
              ),
            ),
          ),
          Brightness.light,
        ),
      );

      await tapText(tester, '全部更新');
      expect(find.byType(UpdateAllConfirmPage), findsOneWidget);
      expect(find.text('确认更新当前服务器'), findsOneWidget);
      expect(find.textContaining('更新完成后当前页面将自动刷新'), findsOneWidget);

      // 清理 0.6s 延遲計時器並取消返回。
      await tester.pump(const Duration(milliseconds: 650));
      await tapText(tester, '取消');
      expect(find.byType(UpdateAllConfirmPage), findsNothing);
    });

    testWidgets('進行中重連逾 60 秒顯示補充說明與「重新检查连接」，不判失敗；部分失敗顯示協議文案與「重试」', (tester) async {
      var rechecked = 0;
      await phone(tester);
      await tester.pumpWidget(
        wrap(
          UiScale(
            touch: true,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: UpdateAllHeaderCard(
                view: _runningReconnectView(),
                serverName: '本机',
                clientKind: UpdateAllClientKind.desktopSelfUpdate,
                onRetryConnection: () => rechecked++,
              ),
            ),
          ),
          Brightness.light,
        ),
      );
      expect(find.text('执行内核正在重启，正在等待重新连接…'), findsOneWidget);
      expect(find.byKey(const ValueKey('update-all-reconnect-banner')), findsOneWidget);
      expect(find.textContaining('20 分钟'), findsOneWidget);
      await tester.tap(find.text('重新检查连接'));
      await tester.pump();
      expect(rechecked, 1);

      await tester.pumpWidget(
        wrap(
          UiScale(
            touch: true,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: UpdateAllHeaderCard(
                view: _partialFailedView(),
                serverName: '本机',
                clientKind: UpdateAllClientKind.web,
              ),
            ),
          ),
          Brightness.light,
        ),
      );
      expect(find.text('执行内核已更新，网页客户端更新失败'), findsOneWidget);
      expect(find.text('网页客户端安装包校验不通过，请重试。'), findsOneWidget);
      expect(find.byKey(const ValueKey('update-all-retry-btn')), findsOneWidget);
    });

    testWidgets('plan.web.bundled 為 true 且 size 為 0 時不顯示 0 MB／0 B，改顯示隨執行內核同步更新', (tester) async {
      final bundledView = resolveUpdateAllView(
        capabilitySupported: true,
        serverAll: const UpdateAllSummary(
          supported: true,
          plan: UpdateAllPlan(
            checkedAt: _now,
            core: UpdateAllPlanCore(from: '0.4.1', to: '0.4.2', size: 41234567),
            web: UpdateAllPlanWeb(from: '0.4.1', to: '0.4.2', size: 0, bundled: true),
            restart: true,
            unheldSessions: 0,
          ),
        ),
        clientKind: UpdateAllClientKind.web,
        ownClientVersion: '0.4.1',
        connected: true,
        nowMs: _now,
      );
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 860);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        wrap(
          UiScale(
            touch: false,
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: UpdateAllHeaderCard(
                view: bundledView,
                serverName: '本机',
                clientKind: UpdateAllClientKind.web,
                initialConfirming: true,
              ),
            ),
          ),
          Brightness.light,
        ),
      );
      expect(find.textContaining('随执行内核同步更新'), findsOneWidget);
      expect(find.textContaining('0 MB'), findsNothing);
      expect(find.textContaining('0 B'), findsNothing);
    });

    testWidgets('手機推入確認頁即時監聽狀態，提交中按鈕停用，收到 409 confirmation_required 立即更新計畫與錯誤訊息', (tester) async {
      await phone(tester);
      final notifier = ValueNotifier<UpdateAllConfirmSnapshot>(const UpdateAllConfirmSnapshot(plan: _planBoth));
      addTearDown(notifier.dispose);
      final pending = Completer<bool>();

      await tester.pumpWidget(
        wrap(
          UiScale(
            touch: true,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: UpdateAllHeaderCard(
                view: _availableView(kind: UpdateAllClientKind.web),
                serverName: '本机',
                clientKind: UpdateAllClientKind.web,
                confirmListenable: notifier,
                readConfirmSnapshot: () => notifier.value,
                onStart: (_) {
                  notifier.value = const UpdateAllConfirmSnapshot(plan: _planBoth, submitting: true);
                  return pending.future;
                },
              ),
            ),
          ),
          Brightness.light,
        ),
      );

      await tapText(tester, '全部更新');
      expect(find.byType(UpdateAllConfirmPage), findsOneWidget);
      expect(find.text('执行内核将重启，页面连接会中断几秒；2 个会话将结束。'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 650));
      await tester.tap(find.byKey(const ValueKey('update-all-confirm-start-btn')));
      await tester.pump();
      expect(find.text('正在启动…'), findsOneWidget);

      // 模擬後端回 409 confirmation_required，計畫新增未托管會話並帶回錯誤訊息。
      const updatedPlan = UpdateAllPlan(
        checkedAt: _now + 1000,
        core: UpdateAllPlanCore(from: '0.4.1', to: '0.4.2', size: 41234567),
        web: UpdateAllPlanWeb(from: '0.4.1', to: '0.4.3', size: 9345678),
        restart: true,
        unheldSessions: 4,
      );
      notifier.value = const UpdateAllConfirmSnapshot(
        plan: updatedPlan,
        submitting: false,
        actionError: '有新的未托管会话，请重新确认。',
      );
      pending.complete(false);
      await tester.pump();

      expect(find.text('有新的未托管会话，请重新确认。'), findsOneWidget);
      expect(find.text('执行内核将重启，页面连接会中断几秒；4 个会话将结束。'), findsOneWidget);
      expect(find.text('开始更新'), findsOneWidget);
    });

    testWidgets('部分失敗點擊重试時確認卡只列剩餘的網頁計畫、不列已成功的核心；計畫為空時顯示当前已是最新版本', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 860);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        wrap(
          UiScale(
            touch: false,
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: UpdateAllHeaderCard(
                view: _partialFailedView(),
                serverName: '本机',
                clientKind: UpdateAllClientKind.web,
                onStart: (_) async => true,
              ),
            ),
          ),
          Brightness.light,
        ),
      );

      await tapText(tester, '重试');
      expect(find.byKey(const ValueKey('update-all-confirm-card')), findsOneWidget);
      expect(find.textContaining('网页客户端 0.4.1 → 0.4.3'), findsOneWidget);
      // 執行內核在前一輪已成功、剩餘 plan 裡沒有 core，確認清單不得再列出執行內核！
      expect(find.textContaining('执行内核 0.4.1'), findsNothing);

      // 計畫與用戶端皆為空時，確認卡不顯示「开始更新」，改顯示「当前已是最新版本」。
      await tester.pumpWidget(
        wrap(
          UiScale(
            touch: false,
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: UpdateAllConfirmBody(
                serverName: '本机',
                clientKind: UpdateAllClientKind.web,
                ownClientVersion: '0.4.2',
                snapshot: const UpdateAllConfirmSnapshot(plan: null),
                onCancel: () {},
                onConfirm: (_) async => false,
              ),
            ),
          ),
          Brightness.light,
        ),
      );
      expect(find.text('当前已是最新版本'), findsOneWidget);
      expect(find.byKey(const ValueKey('update-all-confirm-start-btn')), findsNothing);
    });

    testWidgets('Android 進入 manualAndroid 狀態時顯示「请在客户端分页下载安装包」與跳轉按鈕', (tester) async {
      var openedClient = 0;
      await phone(tester);
      final manualView = resolveUpdateAllView(
        capabilitySupported: true,
        serverAll: const UpdateAllSummary(
          supported: true,
          run: UpdateAllRun(id: 'u-and', updatedAt: _now, state: UpdateAllRunState.succeeded, step: UpdateAllStep.done),
        ),
        clientKind: UpdateAllClientKind.android,
        ownClientVersion: '0.4.1',
        connected: true,
        nowMs: _now + 1000,
        followUpPhase: UpdateAllFollowUpPhase.manualAndroid,
      );
      await tester.pumpWidget(
        wrap(
          UiScale(
            touch: true,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: UpdateAllHeaderCard(
                view: manualView,
                serverName: '本机',
                clientKind: UpdateAllClientKind.android,
                onOpenClientTab: () => openedClient++,
              ),
            ),
          ),
          Brightness.light,
        ),
      );
      expect(find.text('请在客户端分页下载安装包'), findsOneWidget);
      await tapText(tester, '前往客户端分页');
      expect(openedClient, 1);
    });

    testWidgets('S9：側欄點擊「全部更新」按鈕觸發直達確認，點擊左側文字只打開頁面；真實 UpdatePage 帶 update-all-confirm 自動展開確認', (tester) async {
      final prefs = Prefs.memory();
      final clientUpdate = ClientUpdate(build: '400');
      var opened = 0;
      var confirmed = 0;
      addTearDown(prefs.dispose);

      await phone(tester);
      await tester.pumpWidget(
        wrap(
          SidebarNoticeSlot(
            clientUpdate: clientUpdate,
            sessions: const [],
            now: _now,
            prefs: prefs,
            updateAllView: _availableView(kind: UpdateAllClientKind.web),
            onOpenUpdate: () => opened++,
            onConfirmUpdateAll: () => confirmed++,
            onOpenParser: (_) {},
          ),
          Brightness.light,
        ),
      );

      await tester.tap(find.text('全部更新'));
      await tester.pump();
      expect(confirmed, 1);
      expect(opened, 0);

      await tester.tap(find.text('有 2 项可更新'));
      await tester.pump();
      expect(opened, 1);
      expect(confirmed, 1);

      // 真實 UpdatePage 收到 highlightId == 'update-all-confirm' 時自動在頁首展開確認卡。
      final servers = Servers(
        MemoryStore([const Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1')]),
      );
      await servers.load();
      final ws = FakeWorkspace(Servers(MemoryStore()));
      ws.api.extra = (method, path, _) => switch ((method, path)) {
        ('GET', '/info') => fakeInfo(capabilities: const {'updateAll': true}),
        // 真實後端：GET /system/update 不含 all，只有 GET /system/update/summary 含 all。
        ('GET', '/system/update') => {
          'available': true,
          'channel': 'stable',
          'installed': {'version': '0.4.1'},
          'latest': {'version': '0.4.2', 'channel': 'stable', 'size': 41234567, 'newer': true, 'restart': true},
          'download': {'state': 'idle'},
        },
        ('GET', '/system/update/summary') => {
          'available': true,
          'version': '0.4.1',
          'channel': 'stable',
          'latest': {'version': '0.4.2', 'channel': 'stable', 'size': 41234567, 'newer': true, 'restart': true},
          'download': {'state': 'idle'},
          'all': {
            'supported': true,
            'plan': {
              'checkedAt': _now,
              'core': {'from': '0.4.1', 'to': '0.4.2', 'size': 41234567},
              'web': {'from': '0.4.1', 'to': '0.4.3', 'size': 9345678},
              'restart': true,
              'unheldSessions': 0,
            },
          },
        },
        _ => null,
      };
      ws.space.info = BackendInfo.fromJson(fakeInfo(capabilities: const {'updateAll': true}));
      await updateFeedOf(ws.space.api, backendId: ws.space.server.id).refresh();

      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
          builder: (context, child) => UiScale(
            touch: false,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: Builder(
            builder: (context) => _AutoOpenSettings(
              open: () => showSettings(
                context,
                workspace: ws,
                prefs: prefs,
                servers: servers,
                section: SectionId.update,
                targetId: 'update-all-confirm',
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byKey(const ValueKey('update-all-confirm-card')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('M10：真實回應形狀（/system/update 不含 all、/summary 含 all）打開更新頁後頁首與側欄皆不消失', (tester) async {
      final prefs = Prefs.memory();
      final clientUpdate = ClientUpdate(build: '400');
      addTearDown(prefs.dispose);
      final servers = Servers(
        MemoryStore([const Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1')]),
      );
      await servers.load();
      final ws = FakeWorkspace(Servers(MemoryStore()));
      final infoMap = fakeInfo(capabilities: const {'updateAll': true});
      var getUpdateCount = 0;
      ws.api.extra = (method, path, _) => switch ((method, path)) {
        ('GET', '/info') => infoMap,
        ('GET', '/system/update') => () {
          getUpdateCount++;
          return {
            'available': true,
            'channel': 'stable',
            'installed': {'version': '0.4.1'},
            'latest': {'version': '0.4.2', 'channel': 'stable', 'size': 41234567, 'newer': true, 'restart': true},
            'download': {'state': 'idle'},
          };
        }(),
        ('GET', '/system/update/summary') => {
          'available': true,
          'version': '0.4.1',
          'channel': 'stable',
          'latest': {'version': '0.4.2', 'channel': 'stable', 'size': 41234567, 'newer': true, 'restart': true},
          'download': {'state': 'idle'},
          'all': {
            'supported': true,
            'plan': {
              'checkedAt': _now,
              'core': {'from': '0.4.1', 'to': '0.4.2', 'size': 41234567},
              'web': {'from': '0.4.1', 'to': '0.4.3', 'size': 9345678},
              'restart': true,
              'unheldSessions': 0,
            },
          },
        },
        _ => null,
      };
      ws.space.info = BackendInfo.fromJson(infoMap);
      final feed = updateFeedOf(ws.space.api, backendId: ws.space.server.id);
      await feed.refresh();

      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
          builder: (context, child) => UiScale(
            touch: false,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: Builder(
            builder: (context) => _AutoOpenSettings(
              open: () =>
                  showSettings(context, workspace: ws, prefs: prefs, servers: servers, section: SectionId.update),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      // 確認真的打了 GET /system/update（不含 all），且頁首卡片仍在。
      expect(getUpdateCount, greaterThanOrEqualTo(1));
      expect(feed.summary?.all?.supported, isTrue);
      expect(find.byKey(const ValueKey('update-all-header-card')), findsOneWidget);

      // 同時側欄 SidebarNoticeSlot 也仍顯示「全部更新」，未退回舊「下载」。
      await tester.pumpWidget(
        wrap(
          SidebarNoticeSlot(
            clientUpdate: clientUpdate,
            updateFeed: feed,
            sessions: const [],
            now: _now,
            prefs: prefs,
            serverInfo: ws.space.info,
            onOpenUpdate: () {},
            onOpenParser: (_) {},
          ),
          Brightness.light,
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('sidebar-update-all-available')), findsOneWidget);
      expect(find.text('下载'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('Android 自更新：permissionRequired → staging → failed(cancelled) 卡片依序變化並顯示對應文案與引導按鈕', (tester) async {
      const apk = ClientRelease(
        platform: 'android',
        build: 450,
        version: '0.4.2',
        channel: 'stable',
        name: 'Tap-Code-0.4.2-android-arm64.apk',
        size: 22000000,
        url: 'https://example.com/app.apk',
        sha256Url: 'https://example.com/app.apk.sha256',
        sigUrl: 'https://example.com/app.apk.sig',
      );
      const okRun = UpdateAllRun(
        id: 'u-and-ui',
        updatedAt: _now,
        state: UpdateAllRunState.succeeded,
        step: UpdateAllStep.done,
        core: UpdateAllItem(state: UpdateAllItemState.succeeded, from: '0.4.1', to: '0.4.2'),
      );

      var openedClient = 0;
      await phone(tester);

      // 1. permissionRequired
      final permView = resolveUpdateAllView(
        capabilitySupported: true,
        serverAll: const UpdateAllSummary(supported: true, run: okRun),
        clientKind: UpdateAllClientKind.android,
        ownClientVersion: '0.4.1',
        clientForPlan: apk,
        connected: true,
        nowMs: _now + 1000,
        followUpPhase: UpdateAllFollowUpPhase.androidPermissionRequired,
      );
      await tester.pumpWidget(
        wrap(
          UiScale(
            touch: true,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: UpdateAllHeaderCard(
                view: permView,
                serverName: '本机',
                clientKind: UpdateAllClientKind.android,
                onOpenClientTab: () => openedClient++,
              ),
            ),
          ),
          Brightness.light,
        ),
      );
      expect(find.text('更新完成'), findsNothing);
      expect(find.text('请在系统设置中允许安装未知应用，然后返回继续安装'), findsOneWidget);
      await tapText(tester, '前往客户端分页');
      expect(openedClient, 1);

      // 2. staging（授權返回後原生接著準備安裝）
      final stagingView = resolveUpdateAllView(
        capabilitySupported: true,
        serverAll: const UpdateAllSummary(supported: true, run: okRun),
        clientKind: UpdateAllClientKind.android,
        ownClientVersion: '0.4.1',
        clientForPlan: apk,
        connected: true,
        nowMs: _now + 2000,
        followUpPhase: UpdateAllFollowUpPhase.staging,
      );
      await tester.pumpWidget(
        wrap(
          UiScale(
            touch: true,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: UpdateAllHeaderCard(
                view: stagingView,
                serverName: '本机',
                clientKind: UpdateAllClientKind.android,
                onOpenClientTab: () => openedClient++,
              ),
            ),
          ),
          Brightness.light,
        ),
      );
      expect(find.text('更新完成'), findsNothing);
      expect(find.text('正在准备安装客户端…'), findsAtLeastNWidgets(1));

      // 3. failed(cancelled)（使用者在系統確認視窗按取消）
      final cancelMsg = selfUpdateFailureText(
        const SelfUpdateState(
          phase: SelfUpdatePhase.failed,
          build: 450,
          version: '0.4.2',
          errorCode: SelfUpdateErrorCode.cancelled,
          message: '已取消安装。可点击「重试」重新下载并安装。',
        ),
      );
      final cancelView = resolveUpdateAllView(
        capabilitySupported: true,
        serverAll: const UpdateAllSummary(supported: true, run: okRun),
        clientKind: UpdateAllClientKind.android,
        ownClientVersion: '0.4.1',
        clientForPlan: apk,
        connected: true,
        nowMs: _now + 3000,
        followUpPhase: UpdateAllFollowUpPhase.failed,
        followUpError: cancelMsg,
      );
      await tester.pumpWidget(
        wrap(
          UiScale(
            touch: true,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: UpdateAllHeaderCard(
                view: cancelView,
                serverName: '本机',
                clientKind: UpdateAllClientKind.android,
                onOpenClientTab: () => openedClient++,
              ),
            ),
          ),
          Brightness.light,
        ),
      );
      expect(find.text('更新完成'), findsNothing);
      expect(find.text('已取消安装。可点击「重试」重新下载并安装。'), findsOneWidget);
      await tapText(tester, '前往客户端分页');
      expect(openedClient, 2);
    });
  });

  group('SidebarNoticeSlot 單槽優先順序', () {
    testWidgets('支援 updateAll 時顯示單條「全部更新」取代原下載提示；執行中抑制網頁重載提示；不支援時退回原 UpdateNotice', (tester) async {
      final prefs = Prefs.memory();
      final clientUpdate = ClientUpdate(build: '400');
      final feed = UpdateFeed(
        _FakeSummaryApi({
          'available': true,
          'channel': 'stable',
          'latest': {'version': '0.4.2', 'channel': 'stable', 'size': 9437184, 'newer': true, 'restart': true},
          'download': {'state': 'idle'},
          'all': {
            'supported': true,
            'plan': {
              'checkedAt': _now,
              'core': {'from': '0.4.1', 'to': '0.4.2', 'size': 41234567},
              'web': {'from': '0.4.1', 'to': '0.4.3', 'size': 9345678},
              'restart': true,
              'unheldSessions': 0,
            },
          },
        }),
      );
      await feed.refresh();
      addTearDown(() {
        feed.dispose();
        prefs.dispose();
      });

      await phone(tester);
      // 1. 支援 updateAll → 顯示「有 2 项可更新」＋「全部更新」，不重複顯示舊「下载」。
      await tester.pumpWidget(
        wrap(
          SidebarNoticeSlot(
            clientUpdate: clientUpdate,
            updateFeed: feed,
            sessions: const [],
            now: _now,
            prefs: prefs,
            serverInfo: const BackendInfo(backendId: 'b1', capabilities: {'updateAll': true}),
            onOpenUpdate: () {},
            onOpenParser: (_) {},
          ),
          Brightness.light,
        ),
      );
      expect(find.byKey(const ValueKey('sidebar-update-all-available')), findsOneWidget);
      expect(find.text('全部更新'), findsOneWidget);
      expect(find.text('下载'), findsNothing);

      // 2. 不支援（無 capabilities.updateAll）→ 退回原本 UpdateNotice（「下载」）。
      await tester.pumpWidget(
        wrap(
          SidebarNoticeSlot(
            clientUpdate: clientUpdate,
            updateFeed: feed,
            sessions: const [],
            now: _now,
            prefs: prefs,
            serverInfo: const BackendInfo(backendId: 'b1', capabilities: {}),
            onOpenUpdate: () {},
            onOpenParser: (_) {},
          ),
          Brightness.light,
        ),
      );
      expect(find.byKey(const ValueKey('sidebar-update-all-available')), findsNothing);
      expect(find.text('下载'), findsOneWidget);

      // 3. 執行中時即使 clientUpdate.ready 為真也抑制舊「重新载入」，只展示重連／進度列。
      clientUpdate.note('401');
      await tester.pumpWidget(
        wrap(
          SidebarNoticeSlot(
            clientUpdate: clientUpdate,
            updateFeed: feed,
            sessions: const [],
            now: _now,
            prefs: prefs,
            updateAllView: _runningReconnectView(),
            onOpenUpdate: () {},
            onOpenParser: (_) {},
          ),
          Brightness.light,
        ),
      );
      expect(find.byKey(const ValueKey('sidebar-update-all-running')), findsOneWidget);
      expect(find.text('重新载入'), findsNothing);
    });
  });

  if (Platform.environment['EXPORT_UPDATE_ALL_SHOTS'] == '1') {
    group('從真實 UpdatePage 與 SidebarNoticeSlot 匯出截圖（共 18 張）', () {
      const outDir = '../.tap-code/preview/update-all';

      Future<void> savePng(WidgetTester tester, GlobalKey key, String filename, double ratio) async {
        final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await tester.runAsync(() => boundary.toImage(pixelRatio: ratio));
        final data = await tester.runAsync(() => image!.toByteData(format: ui.ImageByteFormat.png));
        image!.dispose();
        final dir = Directory(outDir);
        if (!dir.existsSync()) dir.createSync(recursive: true);
        File('$outDir/$filename').writeAsBytesSync(data!.buffer.asUint8List());
      }

      Future<void> captureRealUpdatePage(
        WidgetTester tester, {
        required String filename,
        required bool desktop,
        required Brightness brightness,
        required Map<String, Object?> allJson,
        bool connected = true,
        bool openConfirm = false,
        int? preDisconnectAgoMs,
      }) async {
        const ratio = 2.0;
        final width = desktop ? 1280.0 : 390.0;
        final height = desktop ? 860.0 : 844.0;
        tester.view.devicePixelRatio = ratio;
        tester.view.physicalSize = Size(width * ratio, height * ratio);
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final nowMs = clock.now().millisecondsSinceEpoch;
        final servers = Servers(
          MemoryStore([const Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1')]),
        );
        await servers.load();
        final ws = FakeWorkspace(Servers(MemoryStore()));
        final infoMap = fakeInfo(capabilities: const {'updateAll': true});
        ws.space.info = BackendInfo.fromJson(infoMap);
        ws.space.link = connected ? Link.online : Link.connecting;
        ws.api.extra = (method, path, _) => switch ((method, path)) {
          ('GET', '/info') => infoMap,
          // 真實回應形狀：GET /system/update 不含 all，只有 /summary 含 all。
          ('GET', '/system/update') => {
            'available': true,
            'channel': 'stable',
            'installed': {'version': '0.4.1'},
            'latest': {'version': '0.4.2', 'channel': 'stable', 'size': 41234567, 'newer': true, 'restart': true},
            'download': {'state': 'idle'},
          },
          ('GET', '/system/update/summary') => {
            'available': true,
            'version': '0.4.1',
            'channel': 'stable',
            'latest': {'version': '0.4.2', 'channel': 'stable', 'size': 41234567, 'newer': true, 'restart': true},
            'download': {'state': 'idle'},
            'all': allJson,
          },
          _ => null,
        };
        final feed = updateFeedOf(ws.space.api, backendId: ws.space.server.id);
        await feed.refresh();

        final prefs = Prefs.memory();
        addTearDown(prefs.dispose);
        if (preDisconnectAgoMs != null) {
          final ctrl = updateAllControllerOf(
            ws.space.api,
            backendKey: '${ws.space.server.connectAddress}|${ws.space.server.id}',
            prefs: prefs,
            clientKind: UpdateAllClientKind.web,
            ownClientVersion: '0.4.1',
            ownClientBuild: '400',
          );
          await ctrl.sync(summary: feed.summary?.all, connected: false, nowMs: nowMs - preDisconnectAgoMs);
        }

        final key = GlobalKey();
        await tester.pumpWidget(
          RepaintBoundary(
            key: key,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: ThemeData(fontFamily: testSans, brightness: brightness),
              builder: (context, child) => UiScale(
                touch: !desktop,
                child: TapThemeScope(brightness: brightness, child: child!),
              ),
              home: Builder(
                builder: (context) => _AutoOpenSettings(
                  open: () => showSettings(
                    context,
                    workspace: ws,
                    prefs: prefs,
                    servers: servers,
                    section: SectionId.update,
                    targetId: openConfirm ? 'update-all-confirm' : null,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 700));
        if (openConfirm) {
          if (desktop) {
            expect(find.byKey(const ValueKey('update-all-confirm-card')), findsOneWidget);
          } else {
            expect(find.byType(UpdateAllConfirmPage), findsOneWidget);
          }
        }
        await savePng(tester, key, filename, ratio);
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 2));
      }

      for (final desktop in [true, false]) {
        final form = desktop ? 'desktop' : 'phone';
        for (final brightness in Brightness.values) {
          final tone = brightness == Brightness.light ? 'light' : 'dark';

          testWidgets('截圖：UpdatePage 可更新（$form-$tone）', (tester) async {
            final nowMs = clock.now().millisecondsSinceEpoch;
            await captureRealUpdatePage(
              tester,
              filename: '01-available-$form-$tone.png',
              desktop: desktop,
              brightness: brightness,
              allJson: {
                'supported': true,
                'plan': {
                  'checkedAt': nowMs,
                  'core': {'from': '0.4.1', 'to': '0.4.2', 'size': 41234567},
                  'web': {'from': '0.4.1', 'to': '0.4.3', 'size': 9345678},
                  'restart': true,
                  'unheldSessions': 2,
                },
              },
            );
          });

          testWidgets('截圖：UpdatePage 確認（$form-$tone）', (tester) async {
            final nowMs = clock.now().millisecondsSinceEpoch;
            await captureRealUpdatePage(
              tester,
              filename: '02-confirm-$form-$tone.png',
              desktop: desktop,
              brightness: brightness,
              openConfirm: true,
              allJson: {
                'supported': true,
                'plan': {
                  'checkedAt': nowMs,
                  'core': {'from': '0.4.1', 'to': '0.4.2', 'size': 41234567},
                  'web': {'from': '0.4.1', 'to': '0.4.3', 'size': 9345678},
                  'restart': true,
                  'unheldSessions': 2,
                },
              },
            );
          });

          testWidgets('截圖：UpdatePage 重新連線（$form-$tone）', (tester) async {
            final nowMs = clock.now().millisecondsSinceEpoch;
            await captureRealUpdatePage(
              tester,
              filename: '03-running-reconnect-$form-$tone.png',
              desktop: desktop,
              brightness: brightness,
              connected: false,
              preDisconnectAgoMs: 72000,
              allJson: {
                'supported': true,
                'plan': {
                  'checkedAt': nowMs,
                  'core': {'from': '0.4.1', 'to': '0.4.2', 'size': 41234567},
                  'web': {'from': '0.4.1', 'to': '0.4.3', 'size': 9345678},
                  'restart': true,
                  'unheldSessions': 0,
                },
                'run': {
                  'id': 'u-run',
                  'startedAt': nowMs - 75000,
                  'updatedAt': nowMs - 70000,
                  'state': 'running',
                  'step': 'wait_core',
                  'cancellable': false,
                  'items': {
                    'core': {'state': 'applying', 'from': '0.4.1', 'to': '0.4.2'},
                    'web': {'state': 'ready', 'from': '0.4.1', 'to': '0.4.3'},
                  },
                },
              },
            );
          });

          testWidgets('截圖：UpdatePage 部分失敗（$form-$tone）', (tester) async {
            final nowMs = clock.now().millisecondsSinceEpoch;
            await captureRealUpdatePage(
              tester,
              filename: '04-partial-failed-$form-$tone.png',
              desktop: desktop,
              brightness: brightness,
              allJson: {
                'supported': true,
                'plan': {
                  'checkedAt': nowMs,
                  'web': {'from': '0.4.1', 'to': '0.4.3', 'size': 9345678},
                  'restart': false,
                },
                'run': {
                  'id': 'u-partial',
                  'startedAt': nowMs - 40000,
                  'updatedAt': nowMs - 5000,
                  'state': 'partial',
                  'step': 'done',
                  'cancellable': false,
                  'items': {
                    'core': {'state': 'succeeded', 'from': '0.4.1', 'to': '0.4.2'},
                    'web': {
                      'state': 'failed',
                      'from': '0.4.1',
                      'to': '0.4.3',
                      'code': 'verify_failed',
                      'error': '网页客户端安装包校验不通过，请重试。',
                    },
                  },
                },
              },
            );
          });
        }
      }

      Future<void> captureSidebarSlot(
        WidgetTester tester, {
        required String filename,
        required UpdateAllViewState view,
      }) async {
        const ratio = 2.0;
        tester.view.devicePixelRatio = ratio;
        tester.view.physicalSize = const Size(320 * ratio, 120 * ratio);
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        final prefs = Prefs.memory();
        final clientUpdate = ClientUpdate(build: '400');
        addTearDown(prefs.dispose);
        final key = GlobalKey();
        await tester.pumpWidget(
          RepaintBoundary(
            key: key,
            child: wrap(
              UiScale(
                touch: false,
                child: Builder(
                  builder: (context) {
                    final c = TapTheme.colorsOf(context);
                    return ColoredBox(
                      color: c.panelBg,
                      child: Align(
                        alignment: Alignment.bottomCenter,
                        child: SidebarNoticeSlot(
                          clientUpdate: clientUpdate,
                          sessions: const [],
                          now: _now,
                          prefs: prefs,
                          updateAllView: view,
                          onOpenUpdate: () {},
                          onConfirmUpdateAll: () {},
                          onOpenParser: (_) {},
                        ),
                      ),
                    );
                  },
                ),
              ),
              Brightness.light,
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        await savePng(tester, key, filename, ratio);
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 2));
      }

      testWidgets('截圖：側欄 SidebarNoticeSlot 可更新', (tester) async {
        await captureSidebarSlot(
          tester,
          filename: '05-sidebar-available.png',
          view: _availableView(kind: UpdateAllClientKind.web),
        );
      });

      testWidgets('截圖：側欄 SidebarNoticeSlot 失敗', (tester) async {
        await captureSidebarSlot(tester, filename: '06-sidebar-failed.png', view: _partialFailedView());
      });
    });
  }

  if (Platform.environment['EXPORT_UPDATE_ALL_ANDROID_SHOTS'] == '1') {
    group('Android 截圖（手機淺色 1 張）', () {
      const outDir = '../.tap-code/preview/update-all-android';

      testWidgets('截圖：Android permissionRequired（phone-light）', (tester) async {
        const ratio = 2.0;
        tester.view.devicePixelRatio = ratio;
        tester.view.physicalSize = const Size(390 * ratio, 844 * ratio);
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final prefs = Prefs.memory();
        final fakeSelfChannel = _StaticSelfUpdateChannel(
          const SelfUpdateState(
            phase: SelfUpdatePhase.permissionRequired,
            build: 450,
            version: '0.4.2',
            name: 'Tap-Code-0.4.2-android-arm64.apk',
          ),
        );
        final selfCtrl = SelfUpdateController(channel: fakeSelfChannel);
        await selfCtrl.sync(null);
        SelfUpdateController.debugSetInstance(selfCtrl);
        const apk = ClientRelease(
          platform: 'android',
          build: 450,
          version: '0.4.2',
          channel: 'stable',
          name: 'Tap-Code-0.4.2-android-arm64.apk',
          size: 22000000,
          url: 'https://example.com/app.apk',
          sha256Url: 'https://example.com/app.apk.sha256',
          sigUrl: 'https://example.com/app.apk.sig',
        );
        DirectClientUpdater.debugSeedChannel(
          'stable',
          const DirectClientChannelSnapshot(channel: 'stable', checkedAt: _now, clients: {'android': apk}),
        );
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          DirectClientUpdater.debugReset();
          SelfUpdateController.debugReset();
          prefs.dispose();
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final nowMs = clock.now().millisecondsSinceEpoch;
        final servers = Servers(
          MemoryStore([const Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1')]),
        );
        await servers.load();
        final ws = FakeWorkspace(Servers(MemoryStore()));
        final infoMap = {
          ...fakeInfo(capabilities: const {'updateAll': true}),
          'version': '0.4.2',
        };
        ws.space.info = BackendInfo.fromJson(infoMap);
        ws.space.link = Link.online;
        ws.api.extra = (method, path, _) => switch ((method, path)) {
          ('GET', '/info') => infoMap,
          ('GET', '/system/update') => {
            'available': true,
            'channel': 'stable',
            'installed': {'version': '0.4.2'},
            'latest': {'version': '0.4.2', 'channel': 'stable', 'newer': false},
            'download': {'state': 'idle'},
          },
          ('GET', '/system/update/summary') => {
            'available': true,
            'version': '0.4.2',
            'channel': 'stable',
            'latest': {'version': '0.4.2', 'channel': 'stable', 'newer': false},
            'download': {'state': 'idle'},
            'all': {
              'supported': true,
              'run': {
                'id': 'u-and-shot',
                'requestId': 'req-and-shot',
                'startedAt': nowMs - 30000,
                'updatedAt': nowMs - 2000,
                'state': 'succeeded',
                'step': 'done',
                'cancellable': false,
                'items': {
                  'core': {'state': 'succeeded', 'from': '0.4.1', 'to': '0.4.2'},
                },
              },
            },
          },
          _ => null,
        };
        final feed = updateFeedOf(ws.space.api, backendId: ws.space.server.id);
        await feed.refresh();

        final backendKey = '${ws.space.server.connectAddress}|${ws.space.server.id}';
        prefs.setUpdateAllRecord(
          backendKey,
          UpdateAllInitiatedRecord(
            runId: 'u-and-shot',
            requestId: 'req-and-shot',
            startedAt: nowMs - 30000,
            wantClientFollowUp: true,
            handled: false,
            targetClientBuild: 450,
            targetClientVersion: '0.4.2',
          ).toJson(),
        );
        final ctrl = updateAllControllerOf(
          ws.space.api,
          backendKey: backendKey,
          prefs: prefs,
          clientKind: UpdateAllClientKind.android,
          ownClientVersion: '0.4.1',
          ownClientBuild: '430',
          selfUpdate: selfCtrl,
        );
        await ctrl.sync(
          summary: feed.summary?.all,
          connected: true,
          nowMs: nowMs,
          actualCompatClient: apk,
          hadPlannedNativeClient: true,
          currentCoreVersion: '0.4.2',
        );

        final key = GlobalKey();
        await tester.pumpWidget(
          RepaintBoundary(
            key: key,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
              builder: (context, child) => UiScale(
                touch: true,
                child: TapThemeScope(brightness: Brightness.light, child: child!),
              ),
              home: Builder(
                builder: (context) => _AutoOpenSettings(
                  open: () =>
                      showSettings(context, workspace: ws, prefs: prefs, servers: servers, section: SectionId.update),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('请在系统设置中允许安装未知应用，然后返回继续安装'), findsOneWidget);
        expect(find.text('更新完成'), findsNothing);

        final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await tester.runAsync(() => boundary.toImage(pixelRatio: ratio));
        final data = await tester.runAsync(() => image!.toByteData(format: ui.ImageByteFormat.png));
        image!.dispose();
        final dir = Directory(outDir);
        if (!dir.existsSync()) dir.createSync(recursive: true);
        File('$outDir/01-android-permission-required-phone-light.png').writeAsBytesSync(data!.buffer.asUint8List());
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 2));
      });
    });
  }
}

class _StaticSelfUpdateChannel extends SelfUpdateChannel {
  _StaticSelfUpdateChannel(this._state) : super(isSupported: () => true);

  final SelfUpdateState _state;

  @override
  bool get isSupported => true;

  @override
  SelfUpdateState get currentState => _state;

  @override
  Stream<SelfUpdateState> get events => const Stream<SelfUpdateState>.empty();

  @override
  void ensureListening() {}

  @override
  Future<SelfUpdateState> getState() async => _state;

  @override
  Future<SelfUpdateLastError?> getLastError() async => null;

  @override
  Future<void> clearLastError() async {}

  @override
  Future<SelfUpdatePreflight> preflight({int? build, int? size, bool allowChannelSwitch = false}) async =>
      const SelfUpdatePreflight(supported: true, canAutoUpdate: true);

  @override
  Future<SelfUpdateState> cancel() async => SelfUpdateState.idle;

  @override
  Future<SelfUpdateState> discardStaged() async => SelfUpdateState.idle;

  @override
  void dispose() {}
}

class _AutoOpenSettings extends StatefulWidget {
  const _AutoOpenSettings({required this.open});

  final Future<void> Function() open;

  @override
  State<_AutoOpenSettings> createState() => _AutoOpenSettingsState();
}

class _AutoOpenSettingsState extends State<_AutoOpenSettings> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => widget.open());
  }

  @override
  Widget build(BuildContext context) => ColoredBox(color: TapTheme.colorsOf(context).sessionBg);
}
