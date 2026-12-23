// 狀態列小框的細節（pages/session/context_panel.dart、machine_panel.dart、overview_panel.dart、
// ui/status_popover.dart，對應 web/src/ContextPanel.tsx、StatusOverview.tsx、statusPopover.css、statusOverview.css）：
// - 上下文：小框 238.2 高（圖例與說明之間不再多 8：網頁端 `p.mt-2` 的外距被 `.status-pop-body p` 蓋掉），「已用」與百分比
//   沒寫字色，照狀態列的淡灰；間距是 Tailwind 的 4 的倍數乘縮放（5.57、3.71）。
// - 本机：「CPU」「内存」與百分比照狀態列的淡灰，85% 以上的百分比是提醒色。
// - 整体状况：在等你的那一列左右各伸出 6、至少 32 高；電腦上小框的內距、框線是 CSS 像素，一列是網頁端的 282×32。
// 數字照網頁端量的（measure.mjs 的 session 情境加 `CLICK=上下文已用`、`CLICK=本机：`，ROOT=.status-pop；整体状况是
// quota-waiting）。小框的位置照網頁端：手機上下文的右緣 394、本机 337，底邊離按鈕 6；
// 電腦整体状况的右緣 1207。截圖：上下文、本机（手機）、整体状况（電腦），淺色、深色。
// 電腦版小框裡的內容：網頁端寫死的 CSS 像素（圖例的圓角、名稱與說明之間 6、「i」與它的說明、在等你那一列的
// 箭頭、重置次数那一層、设备那一層）在滑鼠操作時乘 desktopPx。數字是 1280×860 量的（session 情境 `CLICK=上下文已用`、
// `CLICK=本机：`，quota-tip、quota-confirm，devices 情境的 `TAG=two`、`OTHER=first STEP=switch`）。截圖：设备那一層（電腦），淺色、深色。
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/api/stream.dart' show SessionDevice;
import 'package:tap_code/logic/context_detail.dart';
import 'package:tap_code/logic/limits.dart';
import 'package:tap_code/logic/machine.dart';
import 'package:tap_code/logic/transcript.dart' show ContextParts;
import 'package:tap_code/pages/session/actions_menu.dart' show ActionsMenu;
import 'package:tap_code/pages/session/context_panel.dart';
import 'package:tap_code/pages/session/limit_resets.dart';
import 'package:tap_code/pages/session/machine_panel.dart';
import 'package:tap_code/pages/session/more_panel.dart' show DevicesPanel;
import 'package:tap_code/pages/session/overview_panel.dart';
import 'package:tap_code/platform/client_usage.dart';
import 'package:tap_code/theme/color_mix.dart' show MixSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show mix;
import 'package:tap_code/ui/drop_menu.dart' show LevelHead;
import 'package:tap_code/ui/form.dart' show cssPx;
import 'package:tap_code/ui/icon.dart' show TapIconView;
import 'package:tap_code/ui/metric_cards.dart' show BentoCard, SegmentedBar;
import 'package:tap_code/ui/status_popover.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'overview_panel_test.dart' show FakeApi, FakeSpace, claudeTip, now, windows;
import 'status_more_test.dart' as more show FakeApi, FakeSpace;

/// 小框畫在畫面自己的 Overlay 裡；截圖截整個畫面（1 倍：電腦上是放大 14/13 之後的 1280×860，跟網頁端的參考圖一樣大）。
const _shot = ValueKey('pop-shot');

/// 狀態列上那一顆按鈕的位置（[anchor]：右緣與上緣），小框從它上方冒出來。
Future<void> _show(
  WidgetTester tester, {
  required String name,
  required Widget Function(BuildContext context) panel,
  required Offset anchor,
  double width = 272,
  bool desktop = false,
  bool flush = false,
  Brightness brightness = Brightness.light,
}) async {
  tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(402, 874);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  // 位置是畫面上的（CSS 像素）；電腦上整個畫面放大了 14/13，換回這裡的單位。
  final k = desktop ? desktopPx : 1.0;
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: brightness),
      builder: (context, child) => UiScale(
        touch: !desktop,
        child: TapThemeScope(
          brightness: brightness,
          child: DefaultTextStyle.merge(
            style: const TextStyle(fontFamily: testSans),
            child: child!,
          ),
        ),
      ),
      home: RepaintBoundary(
        key: _shot,
        child: Overlay(
          initialEntries: [
            OverlayEntry(
              builder: (context) => ColoredBox(
                color: TapTheme.colorsOf(context).bg,
                child: Stack(
                  children: [
                    Positioned(
                      left: anchor.dx * k - 30,
                      top: anchor.dy * k,
                      width: 30,
                      height: 24,
                      child: StatusPopover(
                        name: name,
                        width: width,
                        flush: flush,
                        open: true,
                        onClose: () {},
                        builder: (context, close) => panel(context),
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
  // 小框在下一格才打開（StatusPopover 的 _sync），再等冒出來的過場。
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// 網頁端量的上下文：0%、900 / 200k tokens，最近一次請求只有新輸入 900，來自對話紀錄。
final _context = ContextDetail(
  percent: 0,
  tokens: 900,
  window: 200000,
  parts: ContextParts(input: 900, cacheRead: 0, cacheWrite: 0, output: 0),
);

Widget _contextPanel(BuildContext context) =>
    ContextPanel(detail: _context, agent: 'claude', canAct: true, onCompact: () {}, onDetails: () {});

/// 網頁端量的本机：4 核、CPU 72%，記憶體 4 GB / 5.8 GB（70%）。
MachineSummary _machine({double cpu = 72, ({double cpu, double memory})? tapCode}) => MachineSummary.fromJson({
  'at': 1,
  'cores': 4,
  'cpu': cpu,
  'memory': {'total': 5.8 * 1073741824, 'used': 4.04 * 1073741824},
  if (tapCode != null) 'tapCode': {'cpu': tapCode.cpu, 'memory': tapCode.memory},
});

class _FixedClientSampler implements ClientUsageSampler {
  const _FixedClientSampler(this.usage);

  final ClientUsage usage;

  @override
  ClientUsage sample() => usage;
}

/// 在等你的會話（quota-waiting 情境：最早開的 Claude Code 在等你批准）。
final _waiting = Session.fromJson({
  'id': 'w1',
  'projectId': 'p1',
  'title': 'claude',
  'topic': '跑一下测试，看看哪里有问题',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'waiting', 'since': 5},
  'approval': {'id': 'a1', 'tool': 'Bash', 'summary': 'npm ci', 'at': 5},
});

Widget _overview(BuildContext context) => OverviewPanel(
  space: FakeSpace(FakeApi()),
  agent: null,
  limits: const [],
  windows: pacesOf(windows),
  sessions: [_waiting],
  costUsd: 1.24,
  onSelect: (_) {},
  onUsage: () {},
  now: () => now,
);

Color? _color(WidgetTester tester, String text) => tester.widget<Text>(find.text(text)).style?.color;

/// 網頁端量的兩個頁面（devices 情境）：Linux 上的 Chrome，一個是這個頁面。
const _chrome = 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36';

SessionDevice _device(String id, {required bool controlling}) => SessionDevice({
  'id': id,
  'device': id,
  'name': 'Linux · Chrome',
  'controlling': controlling,
  'active': true,
  'agent': _chrome,
  'since': id == 'me' ? 1 : 2,
});

/// 设备那一層：[mine] 是這個頁面拿著輸入權（另一台那一列有「断开」）；不然另一台在輸入，底下「切换到这台输入」。
Widget Function(BuildContext) _devices({bool mine = true}) =>
    (context) => DevicesPanel(
      devices: [
        _device('me', controlling: mine),
        _device('other', controlling: !mine),
      ],
      self: 'me',
      mine: mine,
      onSwitch: () {},
      onKick: (_) {},
    );

/// 一列裝置（`.session-devices-list li`）：那一列裡某段字最近的 Container。
Rect _deviceRow(WidgetTester tester, Finder text) =>
    tester.getRect(find.ancestor(of: text, matching: find.byType(Container)).first);

void main() {
  // 本机卡片的 Sparkline 在記憶體裡記取樣歷史：每個測試從空的開始，截圖才會一樣。
  setUp(clearMachineHistory);

  testWidgets('上下文（手機）：一體式浮層——頂欄總量、大號百分比與分段條同一列、2×2 圓點圖例', (tester) async {
    await _show(tester, name: '上下文', panel: _contextPanel, anchor: const Offset(394, 843.9), flush: true);
    final panel = tester.getRect(find.byType(ContextPanel));
    expect(panel.right + 1, closeTo(394, 0.3));
    expect(panel.bottom + 1, closeTo(837.9, 0.3));
    expect(find.byType(BentoCard), findsNothing);
    expect(find.text('会话上下文'), findsOneWidget);
    expect(find.text('900 / 200k'), findsOneWidget);
    // 百分比與分段條在同一列（條的垂直中心落在百分比的高度裡）。
    final percent = tester.getRect(find.text('0%'));
    final bar = tester.getRect(find.bySemanticsLabel('上下文已用 0%'));
    expect(bar.center.dy, inInclusiveRange(percent.top, percent.bottom));
    expect(bar.left, greaterThan(percent.right));
    // 2×2 圖例：缓存读取與缓存写入同一列，新输入與剩余可用在下一列。
    final read = tester.getRect(find.text('缓存读取'));
    final write = tester.getRect(find.text('缓存写入'));
    final input = tester.getRect(find.text('新输入'));
    final free = tester.getRect(find.text('剩余可用'));
    expect(write.top, closeTo(read.top, 0.5));
    expect(free.top, closeTo(input.top, 0.5));
    expect(input.top, greaterThan(read.bottom));
    expect(find.text('900'), findsOneWidget);
    expect(find.text('/compact'), findsOneWidget);
  });

  testWidgets('本机：一體式無框中框佈局；85% 以上的數字換成提醒色', (tester) async {
    await _show(
      tester,
      name: '本机',
      panel: (context) => MachinePanel(label: '本机', machine: _machine(), onDetail: () {}),
      anchor: const Offset(337, 843.9),
      flush: true,
    );
    final c = TapTheme.colorsOf(tester.element(find.byType(MachinePanel)));
    expect(find.byType(BentoCard), findsNothing);
    expect(_color(tester, 'CPU'), c.fg);
    expect(_color(tester, '内存'), c.fg);
    expect(find.bySemanticsLabel('CPU 72%'), findsOneWidget);
    expect(find.bySemanticsLabel('内存 70%'), findsOneWidget);
    expect(find.byType(SegmentedBar), findsNWidgets(2));
    // 垂直串聯：CPU 在上方，内存在下方。
    final cpu = tester.getRect(find.bySemanticsLabel('CPU 72%'));
    final memory = tester.getRect(find.bySemanticsLabel('内存 70%'));
    expect(memory.top, greaterThan(cpu.bottom));
    await tester.pumpWidget(const SizedBox());
    await _show(
      tester,
      name: '本机',
      panel: (context) => MachinePanel(label: '本机', machine: _machine(cpu: 91), onDetail: () {}),
      anchor: const Offset(337, 843.9),
      flush: true,
    );
    final value = tester.widget<Text>(find.text('91%'));
    final span = (value.textSpan! as TextSpan).children!.first as TextSpan;
    expect(span.text, '91%');
    expect(span.style?.color, mix(c.warning, 0.75, c.fg, space: MixSpace.oklab));
  });

  testWidgets('整体状况（電腦）：標題列下方列在等你的會話，32 高；小框 300 寬', (tester) async {
    await _show(
      tester,
      name: '整体状况',
      panel: _overview,
      anchor: const Offset(1207, 824),
      width: 300,
      desktop: true,
      flush: true,
    );
    final pop = tester.getRect(find.bySemanticsLabel('整体状况').first);
    expect(pop.width, closeTo(300, 0.2));
    final row = tester.getRect(find.bySemanticsLabel('等你 跑一下测试，看看哪里有问题'));
    expect(row.height, closeTo(32, 0.3));
    expect(row.left, greaterThan(pop.left));
    expect(row.right, lessThan(pop.right));
    final head = tester.getRect(find.byType(PopUnifiedHeader).first);
    expect(row.top, greaterThan(head.bottom));
    expect(find.bySemanticsLabel('查询重置次数'), findsNothing);
  });

  testWidgets('整体状况（手機）：在等你的那一列 32 高，位於標題列下方', (tester) async {
    await _show(tester, name: '整体状况', panel: _overview, anchor: const Offset(339, 843.9), width: 300, flush: true);
    final panel = tester.getRect(find.byType(OverviewPanel));
    final row = tester.getRect(find.bySemanticsLabel('等你 跑一下测试，看看哪里有问题'));
    expect(row.height, closeTo(32, 0.3));
    expect(row.left, greaterThan(panel.left));
    expect(row.right, lessThan(panel.right));
  });

  for (final brightness in Brightness.values) {
    testWidgets('截圖：上下文（手機，${brightness.name}）', (tester) async {
      await _show(
        tester,
        name: '上下文',
        panel: _contextPanel,
        anchor: const Offset(394, 843.9),
        flush: true,
        brightness: brightness,
      );
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/status_context_${brightness.name}.png'));
    });

    // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
    if (brightness == Brightness.light) {
      testWidgets('截圖：本机（手機，${brightness.name}）', (tester) async {
        debugClientUsageSamplerFactory = () =>
            const _FixedClientSampler(ClientUsage(cpu: 1.4, memory: 128 * 1024 * 1024));
        addTearDown(() => debugClientUsageSamplerFactory = null);
        await _show(
          tester,
          name: '本机',
          panel: (context) => MachinePanel(
            label: '本机',
            machine: _machine(tapCode: (cpu: 1.2, memory: 88 * 1024 * 1024)),
            onDetail: () {},
          ),
          anchor: const Offset(337, 843.9),
          flush: true,
          brightness: brightness,
        );
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/status_machine_${brightness.name}.png'));
      });
    }

    // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
    if (brightness == Brightness.light) {
      testWidgets('截圖：整体状况有在等你的會話（電腦，${brightness.name}）', (tester) async {
        await _show(
          tester,
          name: '整体状况',
          panel: _overview,
          anchor: const Offset(1207, 824),
          width: 300,
          desktop: true,
          flush: true,
          brightness: brightness,
        );
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/status_overview_desktop_${brightness.name}.png'),
        );
      });
    }

    // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
    if (brightness == Brightness.light) {
      testWidgets('截圖：设备那一層，兩個頁面（電腦，${brightness.name}）', (tester) async {
        await _show(
          tester,
          name: '设备',
          panel: _devices(),
          anchor: const Offset(988.1, 824.1),
          width: 340,
          desktop: true,
          brightness: brightness,
        );
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/status_devices_desktop_${brightness.name}.png'),
        );
      });
    }
  }

  group('電腦版小框裡的內容', () {
    testWidgets('上下文：圓點圖例 6.5 見方；小框 272 寬、貼邊動作列 34 高', (tester) async {
      await _show(
        tester,
        name: '上下文',
        panel: _contextPanel,
        anchor: const Offset(1167.1, 824),
        desktop: true,
        flush: true,
      );
      final pop = tester.getRect(find.bySemanticsLabel('上下文').first);
      expect(pop.width, moreOrLessEquals(272, epsilon: 0.1));
      expect(pop.right, moreOrLessEquals(1167.1, epsilon: 0.1));
      expect(pop.bottom, moreOrLessEquals(818, epsilon: 0.1));
      final dots = find.byWidgetPredicate(
        (widget) =>
            widget is Container &&
            widget.decoration is BoxDecoration &&
            (widget.decoration! as BoxDecoration).shape == BoxShape.circle,
      );
      expect(dots, findsNWidgets(4));
      final dot = tester.getRect(dots.first);
      expect(dot.width, moreOrLessEquals(6.5, epsilon: 0.1));
      expect(dot.height, moreOrLessEquals(6.5, epsilon: 0.1));
      // 電腦版貼邊動作列 34 高。
      expect(tester.getRect(find.bySemanticsLabel('压缩上下文…')).height, moreOrLessEquals(34, epsilon: 0.2));
    });

    testWidgets('本机：CPU 與内存上下呈現，各帶進度條與核數', (tester) async {
      await _show(
        tester,
        name: '本机',
        panel: (context) => MachinePanel(label: '本机', machine: _machine(), onDetail: () {}),
        anchor: const Offset(1108.1, 824),
        desktop: true,
        flush: true,
      );
      final cpu = tester.getRect(find.bySemanticsLabel('CPU 72%'));
      final memory = tester.getRect(find.bySemanticsLabel('内存 70%'));
      expect(memory.top, greaterThan(cpu.bottom));
      expect(memory.width, moreOrLessEquals(cpu.width, epsilon: 0.2));
      expect(find.text('4 核'), findsOneWidget);
      expect(find.byType(SegmentedBar), findsNWidgets(2));
    });

    testWidgets('整体状况：在等你那一列的箭頭 14 見方、離右邊 6；「i」18 見方在統一標題列內', (tester) async {
      await _show(
        tester,
        name: '整体状况',
        panel: _overview,
        anchor: const Offset(1207, 824),
        width: 300,
        desktop: true,
        flush: true,
      );
      final row = tester.getRect(find.bySemanticsLabel('等你 跑一下测试，看看哪里有问题'));
      final chevron = tester.getRect(
        find.descendant(of: find.bySemanticsLabel('等你 跑一下测试，看看哪里有问题'), matching: find.byType(TapIconView)),
      );
      expect(chevron.width, moreOrLessEquals(14, epsilon: 0.01));
      expect(chevron.height, moreOrLessEquals(14, epsilon: 0.01));
      expect(row.right - chevron.right, moreOrLessEquals(6, epsilon: 0.05));
      final head = tester.getRect(find.byType(PopUnifiedHeader).first);
      final tip = tester.getRect(find.bySemanticsLabel('额度的数据从哪来').first);
      expect(tip.width, moreOrLessEquals(18, epsilon: 0.01));
      expect(tip.height, moreOrLessEquals(18, epsilon: 0.01));
      expect(tip.left, greaterThan(tester.getRect(find.text('Claude Code 额度')).right));
      expect(tip.center.dy, inInclusiveRange(head.top, head.bottom));
    });

    testWidgets('整体状况：滑鼠移到「i」上，說明在標題列下面 2、內距 8／10、框 1（quota-tip）', (tester) async {
      await _show(
        tester,
        name: '整体状况',
        panel: _overview,
        anchor: const Offset(1207, 824),
        width: 300,
        desktop: true,
        flush: true,
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getRect(find.bySemanticsLabel('额度的数据从哪来').first).center);
      await tester.pumpAndSettle();
      const text = claudeTip;
      expect(find.text(text), findsOneWidget);
      final head = tester.getRect(find.byType(PopUnifiedHeader).first);
      final box = tester.getRect(find.ancestor(of: find.text(text), matching: find.byType(Container)).first);
      expect(box.left, moreOrLessEquals(head.left, epsilon: 0.2));
      expect(box.width, moreOrLessEquals(head.width, epsilon: 0.2));
      expect(box.top - head.bottom, moreOrLessEquals(2, epsilon: 0.2));
      final words = tester.getRect(find.text(text));
      expect(words.left - box.left, moreOrLessEquals(11, epsilon: 0.2));
      expect(words.top - box.top, moreOrLessEquals(9, epsilon: 0.2));
    });

    testWidgets('重置次数那一層：按鈕 28 高；確認那一塊內距 7 9、兩顆按鈕隔 6（quota-confirm）', (tester) async {
      await _show(
        tester,
        name: '整体状况',
        panel: (context) {
          final k = cssPx(context);
          return Padding(
            padding: EdgeInsets.all(6 * k),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                LevelHead(back: '整体状况', title: 'Codex 重置次数', onBack: () {}),
                ResetsPanel(agent: 'codex', api: FakeApi(), now: () => now),
              ],
            ),
          );
        },
        anchor: const Offset(1207, 824),
        width: 300,
        desktop: true,
        flush: true,
      );
      await tester.tap(find.bySemanticsLabel('使用').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pumpAndSettle();
      final pop = tester.getRect(find.bySemanticsLabel('整体状况').first);
      final use = tester.getRect(find.bySemanticsLabel('使用').first);
      expect(use.height, moreOrLessEquals(28, epsilon: 0.01));
      expect(pop.right - use.right, moreOrLessEquals(24, epsilon: 0.2));
      final confirm = tester.getRect(find.bySemanticsLabel('使用Full reset'));
      expect(confirm.left - pop.left, moreOrLessEquals(24, epsilon: 0.2));
      expect(confirm.width, moreOrLessEquals(252, epsilon: 0.2));
      expect(confirm.height, moreOrLessEquals(82.5, epsilon: 0.8));
      expect(confirm.top - use.bottom, moreOrLessEquals(574.5 - 564.3, epsilon: 0.8));
      final go = tester.getRect(find.bySemanticsLabel('使用这次'));
      final cancel = tester.getRect(
        find.descendant(of: find.bySemanticsLabel('使用Full reset'), matching: find.bySemanticsLabel('取消')),
      );
      expect(go.height, moreOrLessEquals(28, epsilon: 0.01));
      expect(cancel.height, moreOrLessEquals(28, epsilon: 0.01));
      expect(confirm.right - go.right, moreOrLessEquals(9, epsilon: 0.2));
      expect(go.left - cancel.right, moreOrLessEquals(6, epsilon: 0.2));
      expect(confirm.bottom - go.bottom, moreOrLessEquals(7, epsilon: 0.2));
      expect(tester.getRect(find.bySemanticsLabel('重新查询')).height, moreOrLessEquals(32, epsilon: 0.01));
    });

    testWidgets('设备那一層：一列 51.8 高、隔 2，「断开」28 見方伸進右邊的留白，說明的內距 2 8 8；名稱是說明灰', (tester) async {
      await _show(tester, name: '设备', panel: _devices(), anchor: const Offset(988.1, 824.1), width: 340, desktop: true);
      // devices-two-desktop-light.txt：div.status-pop.is-devices [648.1,601.3 340×216.8]，li [657.1,637.5 322×51.8]、
      // [657.1,691.3]，svg 16×16 在 [663.1]，名稱從 689.1，button.session-device-kick [949.1,703.1 28×28]，
      // span.session-device-role [… 81×21.3]，p.session-devices-note 從 655.1 起、字從 663.1。
      final pop = tester.getRect(find.bySemanticsLabel('设备').first);
      expect(pop.width, moreOrLessEquals(340, epsilon: 0.1));
      final mine = _deviceRow(tester, find.text('这个页面'));
      final pill = _deviceRow(tester, find.text('仅可查看'));
      expect(mine.left - pop.left, moreOrLessEquals(9, epsilon: 0.05));
      expect(mine.width, moreOrLessEquals(322, epsilon: 0.1));
      expect(mine.top - pop.top, moreOrLessEquals(35.23, epsilon: 0.6));
      expect(mine.height, moreOrLessEquals(47.3, epsilon: 1.5));
      final otherRow = tester.getRect(
        find.ancestor(of: find.bySemanticsLabel('断开 Linux · Chrome 的这个页面'), matching: find.byType(Container)).first,
      );
      expect(otherRow.top - mine.bottom, moreOrLessEquals(2, epsilon: 0.05));
      expect(pill.height, moreOrLessEquals(21.3, epsilon: 0.3), reason: '「仅可查看」的小膠囊：內距 2 8');
      final kick = tester.getRect(find.bySemanticsLabel('断开 Linux · Chrome 的这个页面'));
      expect(kick.width, moreOrLessEquals(28, epsilon: 0.01));
      expect(kick.height, moreOrLessEquals(28, epsilon: 0.01));
      expect(pop.right - kick.right, moreOrLessEquals(988.1 - 977.1, epsilon: 0.05));
      expect(pill.right, moreOrLessEquals(kick.left - 8, epsilon: 0.05));
      final icon = tester.getRect(
        find
            .descendant(
              of: find.ancestor(of: find.text('这个页面'), matching: find.byType(Container)).first,
              matching: find.byType(TapIconView),
            )
            .first,
      );
      expect(icon.width, moreOrLessEquals(14.5, epsilon: 0.01));
      expect(icon.left - mine.left, moreOrLessEquals(6, epsilon: 0.05));
      final names = find.text('Linux · Chrome');
      expect(tester.getRect(names.first).left - mine.left, moreOrLessEquals(28.5, epsilon: 0.05));
      final c = TapTheme.colorsOf(tester.element(find.byType(DevicesPanel)));
      for (final name in tester.widgetList<Text>(names)) {
        expect(name.style?.color, c.fg, reason: '裝置名稱使用主前景色以拉開文字層次');
      }
      final note = tester.getRect(find.textContaining('此页面正在输入'));
      expect(note.left - pop.left, moreOrLessEquals(15, epsilon: 0.05));
      expect(pop.bottom - note.bottom, moreOrLessEquals(15, epsilon: 0.6), reason: '說明下面 8、小框的內距 6、框 1');
    });

    testWidgets('设备那一層：經另一台執行內核中轉的頁面寫原裝置的名稱與「经…中转」，直連的不寫', (tester) async {
      const iphone =
          'Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148';
      await _show(
        tester,
        name: '设备',
        panel: (context) => DevicesPanel(
          devices: [
            _device('me', controlling: false),
            SessionDevice({
              'id': 'phone',
              'device': 'relay-cred:phone',
              'name': 'iPhone',
              'controlling': true,
              'active': true,
              'agent': iphone,
              'client': 'Tap-Code 应用',
              'via': '构建机上的 Tap-Code',
              'since': 3,
            }),
          ],
          self: 'me',
          mine: false,
          onSwitch: () {},
          onKick: (_) {},
        ),
        anchor: const Offset(988.1, 824.1),
        width: 340,
        desktop: true,
      );
      expect(find.text('iPhone'), findsOneWidget);
      expect(find.text('正在看 · 经 构建机上的 Tap-Code 中转 · iPhone · Tap-Code 应用'), findsOneWidget);
      expect(find.text('正在看 · Linux · Chrome'), findsOneWidget, reason: '直連的頁面不寫中轉');
    });

    testWidgets('设备那一層：切換到這台的確認，兩句隔 2、按鈕在下面 8，標題是 700 的說明灰（devices switch）', (tester) async {
      await _show(
        tester,
        name: '设备',
        panel: _devices(mine: false),
        anchor: const Offset(988.1, 824),
        width: 340,
        desktop: true,
      );
      await tester.tap(find.bySemanticsLabel('切换到这台输入'));
      await tester.pumpAndSettle();
      // devices-switch-desktop-light.txt：strong [663.1,712.8 …×18.8]（700、#686871）、span [663.1,733.5 …×37.5]、按鈕那一列
      // [663.1,779 310×28]：「确认切换」[899.1 74×28]（右緣 973.1，離小框右緣 15）。
      final pop = tester.getRect(find.bySemanticsLabel('设备').first);
      final title = tester.widget<Text>(find.text('切换到这台设备输入？'));
      final c = TapTheme.colorsOf(tester.element(find.byType(DevicesPanel)));
      expect(title.style?.color, c.mutedFg);
      expect(title.style?.fontWeight, FontWeight.w700);
      final titleRect = tester.getRect(find.text('切换到这台设备输入？'));
      final body = tester.getRect(find.textContaining('的输入卡会变灰'));
      final go = tester.getRect(find.bySemanticsLabel('确认切换'));
      expect(titleRect.left - pop.left, moreOrLessEquals(15, epsilon: 0.05));
      expect(body.top - titleRect.bottom, moreOrLessEquals(2, epsilon: 0.05));
      expect(go.top - body.bottom, moreOrLessEquals(8, epsilon: 0.05));
      expect(go.height, moreOrLessEquals(28, epsilon: 0.01));
      expect(pop.right - go.right, moreOrLessEquals(15, epsilon: 0.05));
      expect(pop.bottom - go.bottom, moreOrLessEquals(11, epsilon: 0.05), reason: '下面 4、小框的內距 6、框 1');
    });

    testWidgets('项目动作：還沒有動作時的說明內距 6 10，「添加动作…」32 高、圖示 15 與字隔 10（desk 的 CLICK=项目动作）', (tester) async {
      final api = more.FakeApi()..content = '';
      await _show(
        tester,
        name: '项目动作',
        panel: (context) => ActionsMenu(
          space: more.FakeSpace(api),
          session: 's1',
          file: (loading: false, content: ''),
          onTerminal: () {},
          onEdit: () {},
          onClose: () {},
        ),
        anchor: const Offset(806.5, 824),
        width: 308,
        desktop: true,
      );
      // desk-actions-desktop-light.txt：div.git-menu-list [503.5,713 298×100.3]，p.git-menu-empty（內距 6 10，字從 513.5），
      // button.git-menu-item [503.5,781.3 298×32]，svg [513.5,789.8 15×15]，字從 538.5。
      final list = tester.getRect(find.byType(ActionsMenu));
      final note = tester.getRect(find.textContaining('尚未添加动作'));
      expect(note.left - list.left, moreOrLessEquals(10, epsilon: 0.05));
      expect(note.top - list.top, moreOrLessEquals(6, epsilon: 0.05));
      final add = tester.getRect(find.bySemanticsLabel('添加动作…'));
      expect(add.height, moreOrLessEquals(30, epsilon: 0.01));
      expect(add.top - note.bottom, moreOrLessEquals(6, epsilon: 0.05));
      final icon = tester.getRect(
        find.descendant(of: find.bySemanticsLabel('添加动作…'), matching: find.byType(TapIconView)),
      );
      expect(icon.width, moreOrLessEquals(14, epsilon: 0.01));
      expect(icon.left - add.left, moreOrLessEquals(9, epsilon: 0.05));
      expect(
        tester.getRect(find.descendant(of: find.bySemanticsLabel('添加动作…'), matching: find.text('添加动作…'))).left -
            icon.right,
        moreOrLessEquals(8, epsilon: 0.05),
      );
    });
  });
}
