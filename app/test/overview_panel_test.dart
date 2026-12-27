// 狀態列「整体状况」小框的「i」與第二層「重置次数」：照網頁端量的數字比位置與大小（app/tool/spec/measure.mjs 的
// quota-* 情境，手機 402×874），點了發生什麼，與淺色、
// 深色的截圖（goldens/overview_tip_*：點了 Claude Code 额度旁的「i」，跟 quota-tip-phone-*.png 比；
// goldens/overview_resets_*：第二層展開第一列的確認、確認鍵已能按，跟 quota-armed-phone-*.png 比）。資料跟網頁端注入的
// 同一份：終端會話（小框列出每個 CLI 的額度）、Claude Code 與 Codex 各兩個時間窗、Claude Code 的 5 小時有花費、今天
// 花了 $1.24、Codex 可用 3 次重置（兩次有明細）。小框的位置照網頁端：右緣對齊 x=339 的按鈕、底邊在按鈕上方 6。
// 打包的 Inter 西文字寬較寬，橫的位置照字的右緣算。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/context_detail.dart' show ContextDetail;
import 'package:tap_code/logic/details.dart' show meterList, summarizeTurns;
import 'package:tap_code/logic/limits.dart';
import 'package:tap_code/pages/session/details_usage.dart' show UsageBlocks;
import 'package:tap_code/pages/session/limit_resets.dart';
import 'package:tap_code/pages/session/overview_panel.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/drop_menu.dart' show LevelHead;
import 'package:tap_code/ui/form.dart' show cssPx;
import 'package:tap_code/ui/icon.dart' show TapIconView;
import 'package:tap_code/ui/metric_cards.dart' show BentoCard;
import 'package:tap_code/ui/status_popover.dart';

import 'login_test.dart' show enabled, phone, wrap;

/// 量網頁端時的本機時刻（截圖裡「今天 03:50」這類照它算）。
final now = DateTime(2026, 11, 12, 1, 40);
final nowMs = now.millisecondsSinceEpoch;

/// 現在之後多久（Unix 秒）。
int later(Duration after) => now.add(after).millisecondsSinceEpoch ~/ 1000;

/// 往後第幾天的幾點（Unix 秒）。
int day(int days, int hour, [int minute = 0]) =>
    DateTime(now.year, now.month, now.day + days, hour, minute).millisecondsSinceEpoch ~/ 1000;

Map<String, dynamic> window(
  String agent,
  String kind,
  num used,
  int resetsAt, [
  Map<String, dynamic> extra = const {},
]) => {'agent': agent, 'kind': kind, 'usedPercent': used, 'resetsAt': resetsAt, 'lasts': true, 'at': nowMs, ...extra};

/// 事件連線送來的額度（網頁端 quota-* 情境注入的那一份）。
final windows = [
  window('claude', 'five_hour', 37, later(const Duration(hours: 2, minutes: 10))),
  window('claude', 'seven_day', 12, day(3, 9)),
  window('codex', 'primary', 23, later(const Duration(hours: 3)), {'windowMinutes': 300}),
  window('codex', 'secondary', 41, day(4, 18), {'windowMinutes': 10080}),
];

/// GET /quota 多了速度與花費：Claude Code 的 5 小時有花費。
final paces = [
  for (final item in windows)
    item['agent'] == 'claude' && item['kind'] == 'five_hour'
        ? {...item, 'spentUsd': 4.2, 'budgetUsd': 36, 'budgetPoints': 12}
        : item,
];

/// Codex 的用量重置：可用 3 次，前兩次有明細（一次會到期、一次不會）。
Map<String, dynamic> resets() => {
  'available': 3,
  'credits': [
    {'id': 'rc_1', 'title': 'Full reset', 'grantedAt': day(-6, 9), 'expiresAt': day(8, 18, 30)},
    {'id': 'rc_2', 'grantedAt': day(-2, 9)},
  ],
};

/// 不連後端的 API：/quota 與重置次數回上面的資料，記下每一次請求。
class FakeApi extends Api {
  FakeApi() : super('http://127.0.0.1:1', 't');

  final requests = <String>[];

  /// GET /quota 的回答。
  List<Map<String, dynamic>> quota = paces;

  /// 查詢重置次數：給了就等它（查詢中），`failure` 給了就失敗。
  Completer<Map<String, dynamic>>? pending;
  Object? failure;

  /// 用掉一次的回答；`useFailure` 給了就失敗。
  Map<String, dynamic> used = {
    'outcome': 'reset',
    'resets': {
      'available': 2,
      'credits': [
        {'id': 'rc_2', 'grantedAt': day(-2, 9)},
      ],
    },
  };
  Object? useFailure;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    requests.add('GET $path');
    if (path == '/quota') return <String, dynamic>{'windows': quota} as T;
    if (path == '/agents/codex/resets') {
      if (failure case final failure?) throw failure;
      if (pending case final pending?) return await pending.future as T;
      return resets() as T;
    }
    throw ApiError('后端请求失败（404）', 404);
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    requests.add('POST $path ${jsonEncode(body)}');
    if (useFailure case final failure?) throw failure;
    return used as T;
  }
}

class FakeSpace extends ServerSpace {
  FakeSpace(this.fake) : super(const Server(id: 's1', name: '本机', address: 'http://127.0.0.1:1', token: 't'));

  final FakeApi fake;

  @override
  Api get api => fake;
}

/// 截圖的那一塊：整個畫面（402×874，1 倍）。小框畫在這一塊自己的 Overlay 裡，才截得到（App 裡是最上層的 Overlay）。
const shot = ValueKey('overview-shot');

/// 整個畫面：狀態列上「整体状况」那顆按鈕的位置（右緣 339、上緣 843.9），小框從它上方冒出來。`agent` 是會話的
/// CLI（終端是 null：列出每個 CLI 的額度）；`open` 換成 false 再換回 true 是收起再打開。
Widget scene(FakeApi api, {String? agent, ValueListenable<bool>? open, bool still = false}) => RepaintBoundary(
  key: shot,
  child: Overlay(
    initialEntries: [
      OverlayEntry(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: still),
          child: ValueListenableBuilder(
            valueListenable: open ?? ValueNotifier(true),
            builder: (context, open, _) => Stack(
              children: [
                Positioned(
                  left: 309,
                  top: 843.9,
                  width: 30,
                  height: 26,
                  child: StatusPopover(
                    name: '整体状况',
                    width: 300,
                    flush: true,
                    open: open,
                    onClose: () {},
                    builder: (context, close) => OverviewPanel(
                      space: FakeSpace(api),
                      agent: agent,
                      limits: const [],
                      windows: pacesOf(windows),
                      sessions: const [],
                      costUsd: 1.24,
                      onSelect: (_) {},
                      onUsage: () {},
                      now: () => now,
                    ),
                    child: const SizedBox.expand(),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ],
  ),
);

Future<void> show(WidgetTester tester, FakeApi api, {Brightness brightness = Brightness.light, String? agent}) async {
  await phone(tester);
  await tester.pumpWidget(wrap(scene(api, agent: agent), brightness));
  // 小框在下一格才打開（StatusPopover 的 _sync），再等冒出來的過場。
  await tester.pump();
  await tester.pumpAndSettle();
}

Widget resetsScene(FakeApi api, {VoidCallback? onBack}) => RepaintBoundary(
  key: shot,
  child: Overlay(
    initialEntries: [
      OverlayEntry(
        builder: (context) => Stack(
          children: [
            Positioned(
              left: 309,
              top: 843.9,
              width: 30,
              height: 26,
              child: StatusPopover(
                name: '整体状况',
                width: 300,
                flush: true,
                open: true,
                onClose: () {},
                builder: (context, close) {
                  final k = cssPx(context);
                  return Padding(
                    padding: EdgeInsets.all(6 * k),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        LevelHead(back: '整体状况', title: 'Codex 重置次数', onBack: onBack ?? () {}),
                        ResetsPanel(agent: 'codex', api: api, now: () => now),
                      ],
                    ),
                  );
                },
                child: const SizedBox.expand(),
              ),
            ),
          ],
        ),
      ),
    ],
  ),
);

Future<void> showResets(
  WidgetTester tester,
  FakeApi api, {
  Brightness brightness = Brightness.light,
  VoidCallback? onBack,
}) async {
  await phone(tester);
  await tester.pumpWidget(wrap(resetsScene(api, onBack: onBack), brightness));
  await tester.pump();
  await tester.pumpAndSettle();
}

/// 點了 Claude Code 额度旁的「i」：說明的全文。
const claudeTip = '数字来自 Claude Code 最新的回报。花费按本机记录与 API 标价估算。Opus、Fable 的单独额度用完时才显示。';

Rect box(WidgetTester tester, Finder finder) => tester.getRect(finder);

void main() {
  for (final brightness in Brightness.values) {
    // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
    if (brightness == Brightness.light) {
      testWidgets('點了「i」的整体状况（${brightness.name}）', (tester) async {
        final api = FakeApi();
        await show(tester, api, brightness: brightness);
        await tester.tap(find.bySemanticsLabel('额度的数据从哪来').first);
        await tester.pumpAndSettle();
        expect(find.text(claudeTip), findsOneWidget);
        await expectLater(find.byKey(shot), matchesGoldenFile('goldens/overview_tip_${brightness.name}.png'));
      });
    }

    testWidgets('第二層「重置次数」展開確認（${brightness.name}）', (tester) async {
      final api = FakeApi();
      await showResets(tester, api, brightness: brightness);
      await tester.tap(find.bySemanticsLabel('使用').first);
      // 確認鍵出現 0.6 秒後才按得下（淡入 180ms）。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pumpAndSettle();
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/overview_resets_${brightness.name}.png'));
    });
  }

  testWidgets('額度標題旁的「i」：統一標題列含「i」18×18，Codex 不再提供直連官方的查询重置次数', (tester) async {
    await show(tester, FakeApi());
    final pop = box(tester, find.bySemanticsLabel('整体状况'));
    // 手機寬度收斂為 245.14，右緣對齊按鈕 339。
    expect(pop.left, moreOrLessEquals(93.86, epsilon: 0.1));
    expect(pop.right, moreOrLessEquals(339, epsilon: 0.1));
    expect(pop.bottom, moreOrLessEquals(837.9, epsilon: 0.1));
    final title = box(tester, find.text('Claude Code 额度'));
    final head = box(tester, find.byType(PopUnifiedHeader).first);
    // 一體式標題列貼齊外框內側（1px 邊框，無額外外層內距）。
    expect(head.left - pop.left, moreOrLessEquals(1, epsilon: 0.2));
    expect(head.top - pop.top, moreOrLessEquals(1, epsilon: 0.2));
    expect(head.width, moreOrLessEquals(pop.width - 2, epsilon: 0.2));
    // 「i」18×18：緊跟在標題字後面。
    final tip = box(tester, find.bySemanticsLabel('额度的数据从哪来').first);
    expect(tip.size, const Size(18, 18));
    expect(tip.left, greaterThan(title.right));
    expect(tip.center.dy, moreOrLessEquals(title.center.dy, epsilon: 1.5));
    // 兩個 CLI 各一個「i」；為降低風控，Codex 已停用直連官方的「查询重置次数」入口。
    expect(find.bySemanticsLabel('额度的数据从哪来'), findsNWidgets(2));
    expect(find.bySemanticsLabel('查询重置次数'), findsNothing);
    expect(find.text('Codex 额度'), findsOneWidget);
  });

  testWidgets('一體式雙刻度：無框中框 BentoCard，雙刻度游標與單行進度狀態依序往下', (tester) async {
    await show(tester, FakeApi());
    // 去掉內層 BentoCard 框中框。
    expect(find.byType(BentoCard), findsNothing);
    final first = box(tester, find.bySemanticsLabel('5 小时窗口 已用 37%'));
    final second = box(tester, find.bySemanticsLabel('本周窗口 已用 12%'));
    // 同組兩條雙刻度進度條左緣與寬度完全對齊，並包含時間游標。
    expect(second.left, moreOrLessEquals(first.left, epsilon: 0.1));
    expect(second.width, moreOrLessEquals(first.width, epsilon: 0.1));
    expect(find.byKey(const ValueKey('bar-time-marker')), findsNWidgets(4));
    // 速度那一行小字在進度條下面；第二個時間窗往下、「Codex 额度」再往下。
    final pace = box(tester, find.text('低于时间进度（重置前用不完）').first);
    expect(pace.top, greaterThan(first.bottom));
    expect(second.top, greaterThan(pace.bottom));
    expect(box(tester, find.text('Codex 额度')).top, greaterThan(second.bottom));
  });

  testWidgets('開著時收到新的推送：百分比、速度與花費一起更新，高度不變', (tester) async {
    await phone(tester);
    final api = FakeApi();
    final space = FakeSpace(api);
    final resets = later(const Duration(hours: 2, minutes: 10));
    List<Pace> push(num used, {Map<String, dynamic> extra = const {}}) =>
        pacesOf([window('claude', 'five_hour', used, resets, extra)]);
    final live = ValueNotifier(push(100));
    api.quota = [
      window('claude', 'five_hour', 100, resets, {'spentUsd': 4.2}),
    ];
    await tester.pumpWidget(
      wrap(
        Align(
          child: SizedBox(
            width: 300,
            child: ValueListenableBuilder(
              valueListenable: live,
              builder: (context, windows, _) => OverviewPanel(
                space: space,
                agent: 'claude',
                limits: agentLimits(windows, 'claude'),
                windows: windows,
                sessions: const [],
                costUsd: 1.24,
                onSelect: (_) {},
                onUsage: () {},
                now: () => now,
              ),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('已用完'), findsOneWidget);
    expect(find.text('已花费 \$4.20'), findsOneWidget);
    final height = tester.getSize(find.byType(OverviewPanel)).height;
    int reads() => api.requests.where((request) => request == 'GET /quota').length;
    expect(reads(), 1);

    // 手動重置之後的推送：百分比與速度同一格就換，花費沿用，並再讀一次。
    api.quota = [
      window('claude', 'five_hour', 3, resets, {'spentUsd': 4.5}),
    ];
    final soon = later(const Duration(hours: 1));
    live.value = push(3, extra: {'lasts': false, 'runsOutAt': soon});
    await tester.pump();
    expect(find.bySemanticsLabel('5 小时窗口 已用 3%'), findsOneWidget);
    expect(find.text('按目前速度约 1 小时后用完'), findsOneWidget);
    expect(tester.getSize(find.byType(OverviewPanel)).height, height);
    await tester.pumpAndSettle();
    expect(find.text('已花费 \$4.50'), findsOneWidget);
    expect(find.text('按目前速度约 1 小时后用完'), findsOneWidget);
    expect(tester.getSize(find.byType(OverviewPanel)).height, height);
    expect(reads(), 2);

    // 只有時間往前：不再讀。
    live.value = push(3, extra: {'at': nowMs + 1000});
    await tester.pumpAndSettle();
    expect(reads(), 2);
  });

  testWidgets('Antigravity 的 Gemini 與 Claude and GPT 按群組呈現且 5h 排在 weekly 上方', (tester) async {
    // 速度還算不出來（lasts 是 false、沒有用完的時間）：底部那一行照時間進度寫。
    final agyWindows = pacesOf([
      window('agy', 'gemini-weekly', 40, day(3, 9), {'windowMinutes': 10080, 'lasts': false}),
      window('agy', '3p-5h', 15, later(const Duration(hours: 2)), {'windowMinutes': 300, 'lasts': false}),
      window('agy', 'gemini-5h', 25, later(const Duration(hours: 4)), {'windowMinutes': 300, 'lasts': false}),
      window('agy', '3p-weekly', 62, day(5, 18), {'windowMinutes': 10080, 'lasts': false}),
    ]);
    await phone(tester);
    await tester.pumpWidget(
      wrap(
        RepaintBoundary(
          key: shot,
          child: Overlay(
            initialEntries: [
              OverlayEntry(
                builder: (context) => Stack(
                  children: [
                    Positioned(
                      left: 309,
                      top: 843.9,
                      width: 30,
                      height: 26,
                      child: StatusPopover(
                        name: '整体状况',
                        width: 300,
                        flush: true,
                        open: true,
                        onClose: () {},
                        builder: (context, close) => OverviewPanel(
                          space: FakeSpace(FakeApi()),
                          agent: 'agy',
                          limits: agyWindows,
                          windows: agyWindows,
                          sessions: const [],
                          costUsd: null,
                          onSelect: (_) {},
                          onUsage: () {},
                          now: () => now,
                        ),
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();
    // 無內層 BentoCard，群組標題與 5 小時／本週窗口依序排列。
    expect(find.byType(BentoCard), findsNothing);
    expect(find.text('Gemini'), findsOneWidget);
    expect(find.text('Claude and GPT'), findsOneWidget);
    expect(find.text('5 小时窗口'), findsNWidgets(2));
    expect(find.text('本周窗口'), findsNWidgets(2));
    // 不再重複顯示前綴。
    expect(find.text('Gemini · 5 小时'), findsNothing);
    expect(find.text('Claude and GPT · 本周'), findsNothing);
    // 同組內 5h 永遠排在 weekly 上方，且兩條進度條左緣對齊。
    final gem5h = box(tester, find.bySemanticsLabel('5 小时窗口 已用 25%'));
    final gemWk = box(tester, find.bySemanticsLabel('本周窗口 已用 40%'));
    expect(gemWk.top, greaterThan(gem5h.bottom));
    expect(gemWk.left, moreOrLessEquals(gem5h.left, epsilon: 0.1));
    await expectLater(find.byKey(shot), matchesGoldenFile('goldens/overview_agy_light.png'));
  });

  testWidgets('「i」的說明：在標題列正下方 2、跟它一樣寬；Codex 沒有花費與補充的那兩句', (tester) async {
    await show(tester, FakeApi());
    await tester.tap(find.bySemanticsLabel('额度的数据从哪来').first);
    await tester.pumpAndSettle();
    final head = box(tester, find.byType(PopUnifiedHeader).first);
    final tip = box(tester, find.ancestor(of: find.text(claudeTip), matching: find.byType(Container)).first);
    expect(tip.left, moreOrLessEquals(head.left, epsilon: 0.2));
    expect(tip.top - head.bottom, moreOrLessEquals(2, epsilon: 0.2));
    expect(tip.width, moreOrLessEquals(head.width, epsilon: 0.2));
    final text = box(tester, find.text(claudeTip));
    expect(text.left - tip.left, moreOrLessEquals(11, epsilon: 0.2));
    expect(text.top - tip.top, moreOrLessEquals(9, epsilon: 0.2));

    // Codex：只有第一句（沒有花費、適配器沒有補充）。
    await tester.tap(find.bySemanticsLabel('额度的数据从哪来').last);
    await tester.pumpAndSettle();
    expect(find.text(claudeTip), findsNothing);
    expect(find.text('数字来自 Codex 最新的回报。'), findsOneWidget);
    final codex = box(
      tester,
      find.ancestor(of: find.text('数字来自 Codex 最新的回报。'), matching: find.byType(Container)).first,
    );
    expect(codex.height, moreOrLessEquals(35.3, epsilon: 1.0));
    expect(codex.top - box(tester, find.byType(PopUnifiedHeader).at(1)).bottom, moreOrLessEquals(2, epsilon: 0.2));
  });

  testWidgets('手指點「i」：說明停著，再點一次照樣開著；點別的地方收起，小框不收', (tester) async {
    await show(tester, FakeApi());
    final i = find.bySemanticsLabel('额度的数据从哪来').first;
    Color color() => tester.widget<TapIconView>(find.descendant(of: i, matching: find.byType(TapIconView))).color;
    // quota-plain／quota-tip：平常是說明灰（#686871），說明打開時是前景色（#090910）。
    final c = TapTheme.colorsOf(tester.element(i));
    expect(color(), c.mutedFg);
    await tester.tap(i);
    await tester.pumpAndSettle();
    expect(find.text(claudeTip), findsOneWidget);
    expect(color(), c.fg);
    await tester.tap(i);
    await tester.pumpAndSettle();
    expect(find.text(claudeTip), findsOneWidget);
    // 點在說明蓋住的額度上（說明點不到，等於點在底下）：收起，小框還在。
    await tester.tapAt(box(tester, find.text('5 小时窗口').first).center);
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.text(claudeTip), findsOneWidget, reason: '淡出 120ms 做完才拿掉');
    await tester.pumpAndSettle();
    expect(find.text(claudeTip), findsNothing);
    expect(find.text('Claude Code 额度'), findsOneWidget);
    expect(color(), c.mutedFg);
  });

  testWidgets('滑鼠移上去才顯示、移開就收；點擊不會停住', (tester) async {
    await show(tester, FakeApi());
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(box(tester, find.bySemanticsLabel('额度的数据从哪来').first).center);
    await tester.pumpAndSettle();
    expect(find.text(claudeTip), findsOneWidget);
    await mouse.down(box(tester, find.bySemanticsLabel('额度的数据从哪来').first).center);
    await mouse.up();
    await tester.pumpAndSettle();
    await mouse.moveTo(box(tester, find.text('5 小时窗口').first).center);
    await tester.pumpAndSettle();
    expect(find.text(claudeTip), findsNothing);
  });

  testWidgets('「用量统计」：貼邊整寬動作列、右邊箭頭，不顯示「查询重置次数」', (tester) async {
    await show(tester, FakeApi());
    expect(find.bySemanticsLabel('查询重置次数'), findsNothing);
    final row = box(tester, find.bySemanticsLabel('用量统计'));
    final pop = box(tester, find.bySemanticsLabel('整体状况'));
    // 貼邊動作列寬度直達浮層內緣（扣除左右 1px 邊框）、觸控高度 36。
    expect(row.width, moreOrLessEquals(pop.width - 2, epsilon: 0.2));
    expect(row.height, moreOrLessEquals(36, epsilon: 0.2));
    expect(row.left - pop.left, moreOrLessEquals(1, epsilon: 0.2));
    final chevron = tester.getRect(
      find.descendant(of: find.bySemanticsLabel('用量统计'), matching: find.byType(TapIconView)).last,
    );
    expect(chevron.size, const Size(13.5, 13.5));
    expect(row.right - chevron.right, moreOrLessEquals(12, epsilon: 0.2));
    expect(chevron.center.dy, moreOrLessEquals(row.center.dy, epsilon: 0.2));
    expect(tester.widget<Text>(find.text('用量统计')).style?.fontWeight, FontWeight.w500);
  });

  testWidgets('重置次数面板：標題「Codex 重置次数」、問一次後端，列出每一次與其余的', (tester) async {
    final api = FakeApi();
    await showResets(tester, api);
    final title = find.text('Codex 重置次数');
    expect(api.requests, ['GET /agents/codex/resets']);
    expect(find.text('可用 3 次'), findsOneWidget);
    expect(find.text('Full reset'), findsOneWidget);
    expect(find.text('11/6 获得 · 11/20 18:30 到期'), findsOneWidget);
    expect(find.text('第 2 次'), findsOneWidget);
    expect(find.text('11/10 获得 · 不会过期'), findsOneWidget);
    expect(find.text('其余 1 次'), findsOneWidget);
    expect(find.text('未提供明细，由 Codex 选择'), findsOneWidget);
    expect(find.bySemanticsLabel('使用'), findsNWidgets(3));

    final head = box(tester, find.ancestor(of: title, matching: find.byType(Container)).first);
    final summary = box(tester, find.text('可用 3 次'));
    final first = box(tester, find.text('Full reset'));
    final use = box(tester, find.bySemanticsLabel('使用').first);
    final again = box(tester, find.bySemanticsLabel('重新查询'));
    expect(head.height, moreOrLessEquals(34 + 3, epsilon: 0.2));
    expect(summary.top - head.bottom, moreOrLessEquals(2, epsilon: 0.2));
    expect(summary.height, moreOrLessEquals(16.7, epsilon: 0.5));
    final list = summary.bottom + 6;
    expect(use.height, 36);
    expect(use.top - list, moreOrLessEquals(1 + 7, epsilon: 0.2));
    expect(first.left - summary.left, moreOrLessEquals(11, epsilon: 0.2));
    expect(first.top - list, moreOrLessEquals(1 + 9, epsilon: 0.3));
    expect(summary.right - use.right, moreOrLessEquals(9, epsilon: 0.2));
    expect(again.left, moreOrLessEquals(summary.left, epsilon: 0.2));
    expect(again.height, 36);
    expect(again.top, greaterThan(use.bottom));
  });

  testWidgets('使用一次：先在那一列下面確認（0.6 秒後才按得下），送出那一次的 ID，寫結果與剩下的', (tester) async {
    final api = FakeApi();
    await showResets(tester, api);
    await tester.tap(find.bySemanticsLabel('使用').first);
    await tester.pump();
    expect(find.text('Codex 的额度将重新计算，用掉的次数无法恢复。'), findsOneWidget);
    expect(find.bySemanticsLabel('使用Full reset'), findsOneWidget);
    // 剛出現：按了不算。
    expect(enabled(tester, '使用这次'), isFalse);
    await tester.tap(find.bySemanticsLabel('使用这次'));
    await tester.pump();
    expect(api.requests.where((request) => request.startsWith('POST')), isEmpty);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(enabled(tester, '使用这次'), isTrue);

    final row = box(tester, find.bySemanticsLabel('使用').first);
    final confirm = box(tester, find.bySemanticsLabel('使用Full reset'));
    final cancel = box(tester, find.bySemanticsLabel('取消'));
    final go = box(tester, find.bySemanticsLabel('使用这次'));
    expect(confirm.top - row.bottom, moreOrLessEquals(7, epsilon: 0.2));
    expect(cancel.height, 36);
    expect(go.height, 36);
    expect(go.left - cancel.right, moreOrLessEquals(6, epsilon: 0.2));
    expect(confirm.right - go.right, moreOrLessEquals(9, epsilon: 0.2));
    expect(go.bottom, moreOrLessEquals(confirm.bottom - 7, epsilon: 0.2));

    await tester.tap(find.bySemanticsLabel('使用这次'));
    await tester.pumpAndSettle();
    expect(api.requests.last, 'POST /agents/codex/resets/use {"creditId":"rc_1"}');
    expect(find.text('已重置额度，剩余 2 次。额度数字将在 Codex 下次回报后更新。'), findsOneWidget);
    expect(find.text('可用 2 次'), findsOneWidget);
    expect(find.text('第 1 次'), findsOneWidget);
    expect(find.text('其余 1 次'), findsOneWidget);
    expect(find.text('Codex 的额度将重新计算，用掉的次数无法恢复。'), findsNothing);
  });

  testWidgets('沒有明細的那幾次由 CLI 挑；取消、再點一次「使用」收起確認', (tester) async {
    final api = FakeApi();
    await showResets(tester, api);
    await tester.tap(find.bySemanticsLabel('使用').first);
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('取消'));
    await tester.pump();
    expect(find.bySemanticsLabel('使用Full reset'), findsNothing);
    await tester.tap(find.bySemanticsLabel('使用').at(1));
    await tester.pump();
    expect(find.bySemanticsLabel('使用第 2 次'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('使用').at(1));
    await tester.pump();
    expect(find.bySemanticsLabel('使用第 2 次'), findsNothing);
    await tester.tap(find.bySemanticsLabel('使用').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    await tester.tap(find.bySemanticsLabel('使用这次'));
    await tester.pumpAndSettle();
    expect(api.requests.last, 'POST /agents/codex/resets/use {}');
  });

  testWidgets('查詢中轉圈、「重新查询」按不下；失敗寫原因，「重新查询」再問一次', (tester) async {
    final api = FakeApi()..pending = Completer();
    await phone(tester);
    await tester.pumpWidget(wrap(resetsScene(api), Brightness.light));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('正在查询…'), findsOneWidget);
    expect(enabled(tester, '重新查询'), isFalse);
    api.pending!.complete(resets());
    await tester.pumpAndSettle();
    expect(find.text('正在查询…'), findsNothing);
    expect(find.text('可用 3 次'), findsOneWidget);

    // 再查一次失敗：清單留著，上面寫原因（紅字）。
    api
      ..pending = null
      ..failure = const ApiError('用量重置需要以 ChatGPT 账号登录 Codex', 400);
    await tester.tap(find.bySemanticsLabel('重新查询'));
    await tester.pumpAndSettle();
    expect(find.text('用量重置需要以 ChatGPT 账号登录 Codex'), findsOneWidget);
    expect(find.text('可用 3 次'), findsOneWidget);
    expect(api.requests.where((request) => request == 'GET /agents/codex/resets'), hasLength(2));

    // 用掉時失敗：「使用失败：」加原因。
    api
      ..failure = null
      ..useFailure = const ApiError('Codex 在 20 秒内未回答', 400);
    await tester.tap(find.bySemanticsLabel('使用').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    await tester.tap(find.bySemanticsLabel('使用这次'));
    await tester.pumpAndSettle();
    expect(find.text('使用失败：Codex 在 20 秒内未回答'), findsOneWidget);
  });

  testWidgets('第一次就查詢失敗：只有原因與「重新查询」', (tester) async {
    final api = FakeApi()..failure = const ApiError('用量重置需要以 ChatGPT 账号登录 Codex', 400);
    await showResets(tester, api);
    expect(find.text('用量重置需要以 ChatGPT 账号登录 Codex'), findsOneWidget);
    expect(find.bySemanticsLabel('使用'), findsNothing);
    expect(enabled(tester, '重新查询'), isTrue);
    // quota-failed-phone-light.txt：原因一行 16.7 高，「重新查询」在它下面 6。
    final line = box(tester, find.text('用量重置需要以 ChatGPT 账号登录 Codex'));
    expect(box(tester, find.bySemanticsLabel('重新查询')).top - line.bottom, moreOrLessEquals(6, epsilon: 0.1));
  });

  testWidgets('Codex 會話只列它自己的額度：有「i」與「用量统计」，不顯示「查询重置次数」也不請求 resets', (tester) async {
    final api = FakeApi();
    await show(tester, api, agent: 'codex');
    expect(find.text('Codex 额度'), findsOneWidget);
    expect(find.text('Claude Code 额度'), findsNothing);
    expect(find.bySemanticsLabel('额度的数据从哪来'), findsOneWidget);
    expect(find.bySemanticsLabel('查询重置次数'), findsNothing);
    expect(find.text('用量统计'), findsOneWidget);
    expect(api.requests, ['GET /quota']);
  });

  testWidgets('Claude Code 的會話只列它自己的額度：有「i」，沒有「查询重置次数」', (tester) async {
    await show(tester, FakeApi(), agent: 'claude');
    expect(find.text('Claude Code 额度'), findsOneWidget);
    expect(find.text('Codex 额度'), findsNothing);
    expect(find.bySemanticsLabel('额度的数据从哪来'), findsOneWidget);
    expect(find.bySemanticsLabel('查询重置次数'), findsNothing);
  });

  testWidgets('詳情頁用量與上下文：同類型 5h 與 weekly 合併為同一張卡片，上下文維持獨立卡片', (tester) async {
    await phone(tester);
    final meters = meterList(const ContextDetail(percent: 32, tokens: 64000, window: 200000), [
      Limit(kind: 'gemini-weekly', usedPercent: 45, windowMinutes: 10080, resetsAt: day(3, 9)),
      Limit(kind: 'gemini-5h', usedPercent: 18, windowMinutes: 300, resetsAt: later(const Duration(hours: 2))),
      Limit(kind: '3p-5h', usedPercent: 10, windowMinutes: 300, resetsAt: later(const Duration(hours: 3))),
      Limit(kind: '3p-weekly', usedPercent: 55, windowMinutes: 10080, resetsAt: day(4, 18)),
    ], nowMs);
    await tester.pumpWidget(
      wrap(
        SingleChildScrollView(
          padding: const EdgeInsets.all(12),
          child: UsageBlocks(
            usage: null,
            turns: const [],
            summary: summarizeTurns(const []),
            more: false,
            meters: meters,
            contextDetail: const ContextDetail(percent: 32, tokens: 64000, window: 200000),
            models: const [],
            tools: const [],
            edits: (files: 0, added: 0, removed: 0),
            onJump: (_) {},
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    // 上下文 1 張 + Gemini 1 張 + Claude and GPT 1 張，共 3 張 BentoCard（原本是 5 張）。
    expect(find.byType(BentoCard), findsNWidgets(3));
    expect(find.text('上下文'), findsOneWidget);
    expect(find.text('Gemini'), findsOneWidget);
    expect(find.text('Claude and GPT'), findsOneWidget);
    expect(find.text('5 小时'), findsNWidgets(2));
    expect(find.text('本周'), findsNWidgets(2));
    expect(find.text('Gemini · 5 小时'), findsNothing);
    expect(find.bySemanticsLabel(RegExp(r'^Gemini · 5 小时额度已用 18%')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp(r'^Gemini · 本周额度已用 45%')), findsOneWidget);
  });
}
