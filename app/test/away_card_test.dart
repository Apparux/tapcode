// 回到會話時對話上方的「离开 25 分钟：…」（pages/session/away_card.dart，接在 conversation.dart 的頂部橫幅槽位）：
// 字照網頁端 web/src/AwayCard.tsx；位於對話上方 8、置中、不遮擋正文；觸控端延長至 8 秒並可點關閉或開始捲動收起；
// 點了捲到離開的地方並收起；在等你確認時框帶一點黃。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/away.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/away_card.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show mix;
import 'package:tap_code/ui/ui_scale.dart';

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed;
import 'golden_tones.dart';
import 'login_test.dart' show wrap;
import 'test_now.dart';

final _events = <TranscriptEvent>[
  for (var i = 1; i <= 6; i++) ...[
    UserEvent(uuid: 'u$i', at: i * 1000, text: '第 $i 个问题'),
    AssistantEvent(uuid: 'a$i', at: i * 1000 + 500, text: List.filled(8, '第 $i 轮的回答很长很长。').join('\n\n')),
  ],
];

const _now = 1000 + 25 * 60000;

/// 25 分鐘前離開（卡片照現在的時刻寫離開多久，截圖才不會隔天就不一樣）。
int get _since => testNow - 25 * 60000;

AwaySummary _summary(String? first) => AwaySummary(
  since: _since,
  turns: 1,
  first: first,
  files: const ['src/a.ts', 'src/new.ts'],
  tests: (ok: null, command: 'cargo test', runs: 3),
  cost: 0.4,
);

Widget _view({
  AwayState state = AwayState.working,
  String? first,
  VoidCallback? onClose,
  AwaySummary? summary,
  Fixed? feed,
  bool showAway = true,
}) => Builder(
  builder: (context) => UiScale(
    touch: true,
    child: ColoredBox(
      color: TapTheme.colorsOf(context).bg,
      child: Conversation(
        feed: feed ?? Fixed(_events),
        agent: 'claude',
        live: false,
        onMissing: (_) {},
        away: showAway ? (summary: summary ?? _summary(first), state: state, onClose: onClose ?? () {}) : null,
      ),
    ),
  ),
);

Finder get _card => find.byType(AwayCard);

void main() {
  test('摘要的字：離開多久、做了什麼、現在的狀態', () {
    final summary = AwaySummary(
      since: 1000,
      turns: 1,
      files: const ['src/a.ts', 'src/new.ts'],
      tests: (ok: null, command: 'cargo test', runs: 3),
      cost: 0.4,
    );
    expect(awayText(summary, AwayState.working, _now), '离开 25 分钟：完成 1 轮 · 改了 2 个文件 · 测试还在跑 · \$0.40 · 还在工作');
    expect(
      awayText(
        const AwaySummary(since: 0, turns: 0, files: [], tests: (ok: true, command: 'npm test', runs: 1), cost: 0),
        AwayState.ended,
        3 * 86400000,
      ),
      '离开 3 天：测试通过 · 会话已结束',
    );
    expect(
      awayText(
        const AwaySummary(since: 0, turns: 2, files: [], tests: (ok: false, command: 'npm test', runs: 1), cost: 0),
        AwayState.asking,
        60000,
      ),
      '离开 1 分钟：完成 2 轮 · 测试没通过 · 在等你确认',
    );
  });

  for (final brightness in lightOnly) {
    testWidgets('離開期間的摘要（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(_view(), brightness));
      await tester.pump(const Duration(milliseconds: 600));
      // 停在頁頂的那一句定位後，角落的按鈕才讓到它下面。
      await tester.pump(const Duration(milliseconds: 300));
      await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/away_card_${brightness.name}.png'));
    });
  }

  testWidgets('頂部橫幅上方 8、置中、不遮擋第一條訊息；放不下時折行；常駐直至點關閉（不自動倒數或捲動誤關）', (tester) async {
    await phone(tester);
    var closed = 0;
    final shortFeed = Fixed([UserEvent(uuid: 'u1', at: 1000, text: '第 1 个问题')]);
    addTearDown(shortFeed.dispose);
    // 單行摘要：「离开 … ：测试通过 · 等你下一步」。
    final short = AwaySummary(
      since: _since,
      turns: 0,
      files: const [],
      tests: (ok: true, command: 'npm test', runs: 1),
      cost: 0,
    );
    await tester.pumpWidget(
      wrap(_view(summary: short, state: AwayState.idle, feed: shortFeed, onClose: () => closed++), Brightness.light),
    );
    await tester.pump(const Duration(milliseconds: 600));
    final card = tester.getRect(_card);
    expect(card.top, closeTo(8, 0.01));
    expect(card.center.dx, closeTo(402 / 2, 0.5));
    // 單行高由關閉鈕決定：框 2 + 上下內距 12 + 關閉鈕 22 = 36。
    expect(card.height, closeTo(36, 0.5));
    // 圖示在框裡往內 12（加上框 1），字接在圖示後面 7。
    final icon = tester.getRect(find.descendant(of: _card, matching: find.byType(Row)).first);
    expect(icon.left - card.left, closeTo(13, 0.01));
    // 位於獨立的頂部橫幅槽位（下方留 4），不遮擋第一條訊息。
    expect(tester.getRect(find.text('第 1 个问题')).top, greaterThanOrEqualTo(card.bottom + 4));
    expect(closed, 0);
    // 卡片不再自動倒數消失，等待 8 秒後仍常駐直至使用者顯式點按或關閉。
    await tester.pump(const Duration(milliseconds: 2500));
    expect(closed, 0);
    await tester.pump(const Duration(seconds: 6));
    expect(closed, 0);
    // 點擊關閉鈕立即收起。
    await tester.tap(find.bySemanticsLabel('关闭离开摘要'));
    await tester.pump();
    expect(closed, 1);
    // 長的摘要在手機上折成兩行（最後的狀態不會被截掉），最寬是畫面寬減 24；捲動不誤關。
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(wrap(_view(onClose: () => closed++), Brightness.light));
    await tester.pump(const Duration(milliseconds: 600));
    final long = tester.getRect(_card);
    expect(long.width, lessThanOrEqualTo(402 - 24));
    expect(long.height, closeTo(2 + 12 + 2 * 16.25, 1));
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 120));
    await tester.pump();
    expect(closed, 1);
  });

  testWidgets('點了捲到離開的地方，收起', (tester) async {
    await phone(tester);
    var closed = 0;
    var shown = true;
    final feed = Fixed(_events);
    addTearDown(feed.dispose);
    final first = buildTimeline(_events).items.whereType<UserItem>().elementAt(1).key;
    await tester.pumpWidget(
      wrap(
        StatefulBuilder(
          builder: (context, setState) => _view(
            first: first,
            feed: feed,
            showAway: shown,
            onClose: () {
              closed++;
              setState(() => shown = false);
            },
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pump(const Duration(milliseconds: 600));
    final card = tester.getRect(_card);
    // 橫幅槽位位於對話清單上方（下方留 4），不遮擋正文。
    expect(tester.getRect(find.byType(Scrollable)).top, closeTo(card.bottom + 4, 0.5));
    await tester.tap(find.descendant(of: _card, matching: find.textContaining('离开 25 分钟')));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(closed, 1);
    expect(_card, findsNothing);
    // 收起橫幅後，泡泡的頂端避讓手機頂部膠囊／搜尋鈕（46 附近，字在泡泡裡往下 10）。
    expect(tester.getRect(find.text('第 2 个问题')).top, closeTo(46 + 10, 3));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('在等你確認時框帶一點黃', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(_view(state: AwayState.asking), Brightness.light));
    await tester.pump(const Duration(milliseconds: 600));
    final box = tester.widget<Container>(find.descendant(of: _card, matching: find.byType(Container)).first);
    final border = (box.decoration! as BoxDecoration).border! as Border;
    final colors = TapColors.light;
    expect(border.top.color, mix(colors.warning, 0.4, colors.border));
  });
}
