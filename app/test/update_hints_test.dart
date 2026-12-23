// 會話欄的更新提示：電腦版收起的那一排上的更新鍵（pages/sidebar_rail.dart，web/src/SidebarRail.tsx 的 `is-update`）
// 與手機頂欄選單鈕上「可以更新」的小點（pages/session/topbar.dart 的 MenuButton，web/src/TopbarNav.tsx 的 WaitingBadge）。
// 數字照網頁端量的（app/tool/spec/measure.mjs 的 `desk` 加 `STEP=rail UPDATE=available`、`session` 加 `UPDATE=available`）：
// - 更新鍵在最下面那一組的最上面：x=8、y=696.5、32 見方（底部含设置、用量统计、本机、连线状态），淡品牌色底、品牌色的雲朵；滑過時照樣。
// - 選單鈕上的小點：8 見方、離按鈕的上、右各 6（畫面上 19.6, 11.7），外面一圈 2 的頁面底色；有在等你的會話時改畫數字。
// 首頁的選單鈕見 new_draft_test.dart。
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/update.dart' show ClientRelease;
import 'package:tap_code/pages/session/topbar.dart';
import 'package:tap_code/pages/sidebar.dart' show DeskIconButton;
import 'package:tap_code/pages/sidebar_rail.dart';
import 'package:tap_code/state/direct_client_updater.dart';
import 'package:tap_code/state/notice_feeds.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/glyph.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'login_test.dart' show phone;
import 'reconnect_test.dart' show FakeApi;
import 'sidebar_rest_test.dart' show clientSummaryOf, summaryOf;
import 'test_now.dart';

int get _now => testNow;

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: 'VM-08ad1a43', address: 'http://fake', token: 't'));

  final FakeApi fake;

  @override
  Api get api => fake;

  @override
  Future<void> refresh() async {}

  @override
  Future<void> reloadProjects() async {}
}

class _Workspace extends Workspace {
  _Workspace(this.local) : super(Servers(MemoryStore())) {
    local
      ..capabilities = {'history': true}
      ..loaded = true
      ..link = Link.online
      ..projects = [const Project(id: 'p1', name: 'web-app', path: '/srv/web-app')]
      ..sessions = [
        Session.fromJson({
          'id': 'cur',
          'projectId': 'p1',
          'title': 'claude',
          'topic': '跑一下测试，看看哪里有问题',
          'agent': 'claude',
          'createdAt': _now - 180000,
          'status': 'running',
          'cli': {'state': 'idle', 'since': _now - 180000},
          'activity': {'lastOutputAt': _now - 180000},
        }),
      ];
  }

  final _Space local;

  @override
  List<ServerSpace> get spaces => [local];

  @override
  List<ServerSpace> get relays => const [];

  @override
  List<ServerSpace> get directs => const [];
}

/// 假的後端：更新摘要照 [kind]（summaryOf 的那幾種，none 是沒有可以更新的；client 是只有原生客户端有新版本）。
FakeApi _api(String kind) =>
    FakeApi()
      ..answer = (method, path) =>
          path == '/system/update/summary' ? (kind == 'client' ? clientSummaryOf() : summaryOf(kind)) : null;

/// 電腦版（1280×860、滑鼠操作）的收起那一排，靠左撐滿高度。
Future<List<int>> _rail(WidgetTester tester, String kind, {Brightness brightness = Brightness.light}) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final opened = <int>[];
  final workspace = _Workspace(_Space(_api(kind)));
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: brightness),
      builder: (context, child) => UiScale(
        touch: false,
        child: TapThemeScope(brightness: brightness, child: child!),
      ),
      home: Builder(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).bg,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              RepaintBoundary(
                key: const ValueKey('rail'),
                child: SidebarRail(
                  workspace: workspace,
                  activeId: 'cur',
                  now: _now,
                  onSelect: (_) {},
                  onExpand: () {},
                  onNew: () {},
                  onMissing: (_) {},
                  onUpdates: () => opened.add(1),
                ),
              ),
              const Expanded(child: SizedBox()),
            ],
          ),
        ),
      ),
    ),
  );
  // 第一次聽時讀一次摘要，讀到了再畫。
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  return opened;
}

/// 手機的會話頂欄（402 寬、44 高）。
Future<void> _topbar(
  WidgetTester tester, {
  required int waiting,
  String? kind,
  Brightness brightness = Brightness.light,
}) async {
  await phone(tester);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: brightness),
      builder: (context, child) => TapThemeScope(brightness: brightness, child: child!),
      home: Builder(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).bg,
          child: Align(
            alignment: Alignment.topLeft,
            child: RepaintBoundary(
              key: const ValueKey('topbar'),
              child: SizedBox(
                width: 402,
                child: ColoredBox(
                  color: TapTheme.colorsOf(context).bg,
                  child: DefaultTextStyle.merge(
                    style: const TextStyle(fontFamily: testSans, leadingDistribution: TextLeadingDistribution.even),
                    child: Topbar(
                      title: '跑一下测试，看看哪里有问题',
                      state: GlyphState.running,
                      link: Link.online,
                      subtitle: 'web-app · claude',
                      waiting: waiting,
                      onMenu: () {},
                      onInspector: () {},
                      onMore: () {},
                      updates: kind == null ? null : UpdateFeed(_api(kind)),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
}

void main() {
  group('電腦版收起的那一排', () {
    testWidgets('有新版本：最下面那一組的最上面多一顆更新鍵，點了打開「客户端」', (tester) async {
      final opened = await _rail(tester, 'available');
      final button = find.bySemanticsLabel('内核部署包有新版本 0.4.2');
      expect(button, findsOneWidget);
      // 底部由下而上依序为设置（820.5）、用量统计（787.5）、本机（754.5）、连线状态（729.5）、更新键（696.5）。
      final update = tester.getRect(button);
      expect(update.left, closeTo(8, 0.01));
      expect(update.top, closeTo(696.5, 0.01));
      expect(update.size, const Size(32, 32));
      final link = tester.getRect(find.bySemanticsLabel(RegExp(r'^执行机器')));
      expect(link.top, closeTo(729.5, 0.01));
      final machine = tester.getRect(find.bySemanticsLabel('本机'));
      expect(machine.top, closeTo(754.5, 0.01));
      expect(machine.size, const Size(32, 32));
      await tester.tap(button);
      expect(opened, [1]);
    });

    testWidgets('沒有可以更新的：沒有這一顆，連線狀態、本机、用量统计、设置照舊貼著底部', (tester) async {
      await _rail(tester, 'none');
      expect(find.bySemanticsLabel(RegExp('Tap-Code')), findsNothing);
      expect(tester.getRect(find.bySemanticsLabel(RegExp(r'^执行机器'))).top, closeTo(729.5, 0.01));
      expect(tester.getRect(find.bySemanticsLabel('本机')).top, closeTo(754.5, 0.01));
      expect(tester.getRect(find.bySemanticsLabel('设置')).top, closeTo(820.5, 0.01));
    });

    testWidgets('名稱照摘要寫：下載中、下載好了（重新啟動或只換网页客户端）、正在更新、沒成功', (tester) async {
      final names = {
        'downloading': '正在下载内核部署包 0.4.2 · 50%',
        'ready': '内核部署包 0.4.2 已下载，重新启动以应用',
        'refresh': '内核部署包 0.4.2 已下载，可以应用',
        'running': '正在更新内核部署包',
        'failed': '上一次更新没有成功',
      };
      for (final MapEntry(key: kind, value: name) in names.entries) {
        await _rail(tester, kind);
        expect(find.bySemanticsLabel(name), findsOneWidget, reason: kind);
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets('滑鼠移上去照樣是淡品牌色底、品牌色的圖示（`.is-update` 蓋過 :hover）', (tester) async {
      await _rail(tester, 'available');
      final button = find.bySemanticsLabel('内核部署包有新版本 0.4.2');
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(button));
      await tester.pump();
      final c = TapTheme.colorsOf(tester.element(button));
      final box = tester.widget<Container>(
        find
            .descendant(
              of: find.ancestor(of: button, matching: find.byType(DeskIconButton)),
              matching: find.byType(Container),
            )
            .first,
      );
      expect((box.decoration! as BoxDecoration).color, c.brandSoft);
      await mouse.removePointer();
    });

    for (final brightness in lightOnly) {
      testWidgets('截圖：有新版本（${brightness.name}）', (tester) async {
        await _rail(tester, 'available', brightness: brightness);
        await expectLater(
          find.byKey(const ValueKey('rail')),
          matchesGoldenFile('goldens/rail_update_${brightness.name}.png'),
        );
      });
    }
  });

  group('手機頂欄的選單鈕', () {
    testWidgets('沒有在等你、有新版可以更新：右上角一個品牌色的小點，名稱寫「可以更新执行内核」', (tester) async {
      await _topbar(tester, waiting: 0, kind: 'available');
      expect(find.bySemanticsLabel('查看会话（可以更新执行内核）'), findsOneWidget);
      expect(find.byType(UpdateDot), findsOneWidget);
      expect(find.byType(CountBadge), findsNothing);
      // 網頁端量的位置：按鈕 [2, 5.7] 31.6 見方，小點在 (19.6, 11.7)、8 見方。
      final dot = tester.getRect(find.byType(UpdateDot));
      expect(dot.left, closeTo(19.6, 0.01));
      expect(dot.top, closeTo(11.7, 0.01));
      expect(dot.size, const Size(8, 8));
    });

    testWidgets('有在等你的會話：畫數字、不畫小點；名稱寫在等你的數量', (tester) async {
      await _topbar(tester, waiting: 2, kind: 'available');
      expect(find.bySemanticsLabel('查看会话（2 个在等你）'), findsOneWidget);
      expect(find.byType(CountBadge), findsOneWidget);
      expect(find.byType(UpdateDot), findsNothing);
    });

    testWidgets('沒有可以更新的、電腦版不給摘要：都不畫', (tester) async {
      await _topbar(tester, waiting: 0, kind: 'none');
      expect(find.bySemanticsLabel('查看会话'), findsOneWidget);
      expect(find.byType(UpdateDot), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await _topbar(tester, waiting: 0);
      expect(find.bySemanticsLabel('查看会话'), findsOneWidget);
      expect(find.byType(UpdateDot), findsNothing);
    });

    testWidgets('點在角標上照樣打開會話欄', (tester) async {
      await phone(tester);
      var opened = 0;
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          builder: (context, child) => TapThemeScope(brightness: Brightness.light, child: child!),
          home: Align(
            alignment: Alignment.topLeft,
            child: MenuButton(icon: TapIcon.panelLeft, waiting: 3, onTap: () => opened++),
          ),
        ),
      );
      await tester.tapAt(tester.getCenter(find.byType(CountBadge)));
      expect(opened, 1);
    });

    for (final brightness in lightOnly) {
      testWidgets('截圖：有新版可以更新（${brightness.name}）', (tester) async {
        await _topbar(tester, waiting: 0, kind: 'available', brightness: brightness);
        await expectLater(
          find.byKey(const ValueKey('topbar')),
          matchesGoldenFile('goldens/topbar_update_${brightness.name}.png'),
        );
      });
    }
  });

  // 原生版（iOS、macOS）的客户端有新版本（直連 GitHub 檢查快取）：選單鈕與設定鍵畫同一種小點，不多一顆更新鍵。
  group('原生客户端的新版本', () {
    void seedDirectClients() {
      final raw = (clientSummaryOf()['latest']! as Map<String, Object?>)['clients']! as Map<String, Object?>;
      final clients = <String, ClientRelease>{
        for (final entry in raw.entries) entry.key: ?ClientRelease.fromJson(entry.value, platform: entry.key),
      };
      for (final ch in ['stable', 'preview']) {
        DirectClientUpdater.debugSeedChannel(
          ch,
          DirectClientChannelSnapshot(channel: ch, checkedAt: _now, clients: clients),
        );
      }
    }

    void native(TargetPlatform platform, String own) {
      DirectClientUpdater.debugReset();
      seedDirectClients();
      debugDefaultTargetPlatformOverride = platform;
      debugClientBuild = own;
      addTearDown(() {
        DirectClientUpdater.debugReset();
        debugDefaultTargetPlatformOverride = null;
        debugClientBuild = null;
      });
    }

    testWidgets('手機的選單鈕：一個小點，名稱寫「客户端有新版本」；Release 上的不比這個 App 新時不畫', (tester) async {
      native(TargetPlatform.iOS, '430');
      await _topbar(tester, waiting: 0, kind: 'client');
      expect(find.bySemanticsLabel('查看会话（客户端有新版本）'), findsOneWidget);
      expect(find.byType(UpdateDot), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      debugClientBuild = '431';
      await _topbar(tester, waiting: 0, kind: 'client');
      expect(find.bySemanticsLabel('查看会话'), findsOneWidget);
      expect(find.byType(UpdateDot), findsNothing);
    });

    testWidgets('電腦版收起的那一排：設定鍵右上角一個小點，沒有更新鍵', (tester) async {
      native(TargetPlatform.macOS, '430');
      await _rail(tester, 'client');
      final settings = find.bySemanticsLabel('设置（客户端有新版本 v431）');
      expect(settings, findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('内核部署包')), findsNothing);
      // 設定鍵照舊貼著底部；小點在它裡面、壓在齒輪的右上角。
      final button = tester.getRect(settings);
      expect(button.top, closeTo(820.5, 0.01));
      final dot = tester.getRect(find.byType(UpdateDot));
      expect(dot.width, closeTo(8, 0.01));
      expect(dot.height, closeTo(8, 0.01));
      expect(dot.left - button.left, closeTo(32 - 5 - 8, 0.01));
      expect(dot.top - button.top, closeTo(5, 0.01));
    });

    testWidgets('Windows 電腦版收起的那一排：較舊時畫小點，相同或較新不畫，Linux 不畫', (tester) async {
      native(TargetPlatform.windows, '430');
      await _rail(tester, 'client');
      expect(find.bySemanticsLabel('设置（客户端有新版本 v431）'), findsOneWidget);
      expect(find.byType(UpdateDot), findsOneWidget);

      for (final (platform, own) in [
        (TargetPlatform.windows, '431'),
        (TargetPlatform.windows, '500'),
        (TargetPlatform.linux, '430'),
      ]) {
        await tester.pumpWidget(const SizedBox());
        debugDefaultTargetPlatformOverride = platform;
        debugClientBuild = own;
        await _rail(tester, 'client');
        expect(find.bySemanticsLabel('设置'), findsOneWidget, reason: '$platform $own');
        expect(find.byType(UpdateDot), findsNothing, reason: '$platform $own');
      }
    });
  });
}
