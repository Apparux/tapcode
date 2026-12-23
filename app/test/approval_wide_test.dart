// 等你的卡片在寬的對話區的排法（approval.dart 的 _Actions、_FlexRows；網頁端 styles.css 的 `.approval-actions` 與
// `@container (max-width: 540px)`）：對話區寬於 540（電腦）時是照字寬的小按鈕一列（網頁端量的：允许 67×29.4、拒绝 48、
// 拒绝并说明… 100；提交回答 93、不回答 61），「在终端里选／答」在同一列靠右（81×32）；不到 540 照舊兩個一列撐滿。
// 「拒绝并说明…」展開時只換底色（字不變淡）；停在最新的地方時卡片貼著底部，說明欄與「取消」「拒绝并发送」看得到（網頁端
// followGrowth 行為：展開時卡片貼齊底部，避免說明欄被輸入卡蓋住）。
// 電腦上卡片裡的固定像素（標題圖示、間距、提問選項的內距與列距、圓點、命令框）照 CSS 像素換算。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/approval.dart';
import 'package:tap_code/pages/session/chat_pane.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'approval_test.dart' show Decided, ask;
import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed;
import 'golden_tones.dart';
import 'login_test.dart' show wrap;

const _card = ValueKey('card');

/// 網頁端量測的審批情境：安裝依賴，沒有「本会话都允许」。
final install = Approval.fromJson({'id': 'p1', 'tool': 'Bash', 'summary': 'npm ci', 'detail': '# 安装依赖'});

/// 電腦（滑鼠操作）上的卡片：寬 786.2（「跟随页面」的對話欄），對話區寬 [pane]。
Widget deskCard(Approval approval, List<Decided> decided, {double pane = 1008}) => Builder(
  builder: (context) => UiScale(
    touch: false,
    child: ColoredBox(
      color: TapTheme.colorsOf(context).bg,
      // 對話清單裡的卡片高度不受限（照內容）：外面一層捲動區，跟 approval_test.dart 的 card 一樣。
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.only(top: 20 * desktopPx),
          child: Center(
            child: SizedBox(
              width: 786.24 * desktopPx,
              child: ChatPane(
                width: pane,
                child: RepaintBoundary(
                  key: _card,
                  child: ColoredBox(
                    color: TapTheme.colorsOf(context).bg,
                    child: WaitingCard(
                      agent: 'claude',
                      approval: approval,
                      onDecide: (decision, {message, answers, option, persist = false}) =>
                          decided.add((decision: decision, message: message, answers: answers)),
                      onTerminal: () => decided.add((decision: Decision.terminal, message: null, answers: null)),
                    ),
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

Future<void> desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Rect rect(WidgetTester tester, String label) => tester.getRect(find.bySemanticsLabel(label));

/// [box] 是 [side] 見方（畫面上的大小，浮點數的尾數不算）。
void _square(Rect box, double side) {
  expect(box.width, closeTo(side, 0.01));
  expect(box.height, closeTo(side, 0.01));
}

void main() {
  testWidgets('寬的對話區：允许、拒绝、拒绝并说明… 照字寬排成一列，「在终端里选」同一列靠右', (tester) async {
    await desktop(tester);
    final decided = <Decided>[];
    await tester.pumpWidget(wrap(deskCard(install, decided), Brightness.light));
    await tester.pumpAndSettle();
    final allow = rect(tester, '允许');
    final deny = rect(tester, '拒绝');
    final explain = rect(tester, '拒绝并说明…');
    final terminal = rect(tester, '在终端里选');
    final card = tester.getRect(find.byType(WaitingCard));
    // 同一列（上下置中）；一顆隔 8，照字寬（網頁端 67、48、100，打包的字型與 App 的按鈕內距略寬一點）。
    for (final button in [deny, explain]) {
      expect(button.center.dy, closeTo(allow.center.dy, 0.01));
    }
    expect(terminal.center.dy, closeTo(allow.center.dy, 0.01));
    expect(deny.left - allow.right, closeTo(8, 0.01));
    expect(explain.left - deny.right, closeTo(8, 0.01));
    expect(allow.width, closeTo(67, 4));
    expect(deny.width, closeTo(48, 4));
    expect(explain.width, closeTo(100, 6));
    expect(allow.height, closeTo(29.4, 0.6));
    // 「在终端里选」：32 高，貼著卡片內容的右緣（卡片的框 1、內距 14）。
    expect(terminal.height, closeTo(32, 0.01));
    expect(card.right - terminal.right, closeTo(15, 0.01));
    expect(allow.left - card.left, closeTo(15, 0.01));
    await tester.tap(find.bySemanticsLabel('在终端里选'));
    expect(decided.single.decision, Decision.terminal);
  });

  testWidgets('寬的對話區的提問：提交回答、不回答照字寬，「在终端里答」同一列靠右', (tester) async {
    await desktop(tester);
    await tester.pumpWidget(wrap(deskCard(ask, []), Brightness.light));
    await tester.pumpAndSettle();
    final submit = rect(tester, '提交回答');
    final skip = rect(tester, '不回答');
    final terminal = rect(tester, '在终端里答');
    expect(skip.center.dy, closeTo(submit.center.dy, 0.01));
    expect(terminal.center.dy, closeTo(submit.center.dy, 0.01));
    expect(submit.width, closeTo(93, 5));
    expect(skip.width, closeTo(61, 4));
    expect(skip.left - submit.right, closeTo(8, 0.01));
    expect(tester.getRect(find.byType(WaitingCard)).right - terminal.right, closeTo(15, 0.01));
  });

  // 卡片裡的固定像素須照 CSS 像素換算（標題圖示 17.2、隔 8.6，提問選項一列 58.2、隔 6.46）。網頁端量的
  // （1280×860、滑鼠）：卡片左緣 377.9，圖示 392.9 起 16 見方，標題 416.9 起；命令框裡的字 403.9 起，框高 36.6，在「运行」
  // 那一行下面隔 6；允许的勾 14、與字隔 5。
  testWidgets('電腦的審批卡片：標題圖示盒 24×24、允许的勾 14、隔 5，命令框照 CSS 像素', (tester) async {
    await desktop(tester);
    await tester.pumpWidget(wrap(deskCard(install, []), Brightness.light));
    await tester.pumpAndSettle();
    final card = tester.getRect(find.byType(WaitingCard));
    Finder icon(TapIcon which, {Finder? within}) {
      final match = find.byWidgetPredicate((widget) => widget is TapIconView && widget.icon == which);
      return within == null ? match : find.descendant(of: within, matching: match);
    }

    final headIcon = tester.getRect(icon(TapIcon.shieldQuestion));
    final headBox = tester.getRect(
      find.ancestor(of: icon(TapIcon.shieldQuestion), matching: find.byType(Container)).first,
    );
    _square(headIcon, 14);
    _square(headBox, 24);
    expect(headBox.left - card.left, closeTo(15, 0.01));
    expect(tester.getRect(find.text('Claude Code 在等你批准')).left - headBox.right, closeTo(8, 0.01));
    final allow = find.ancestor(of: find.text('允许'), matching: find.byType(TapButton)).first;
    final check = tester.getRect(icon(TapIcon.check, within: allow));
    _square(check, 14);
    expect(tester.getRect(find.descendant(of: allow, matching: find.text('允许'))).left - check.right, closeTo(5, 0.01));
    // 命令框（`.code.is-command`）：框 1、內距 11 9；跟「运行 npm ci」那一行隔 6。
    final command = tester.getRect(find.textContaining('# 安装依赖'));
    final box = tester.getRect(
      find.ancestor(of: find.textContaining('# 安装依赖'), matching: find.byType(Container)).first,
    );
    expect(command.left - box.left, closeTo(12, 0.01));
    expect(command.top - box.top, closeTo(10, 0.01));
    expect(box.height - command.height, closeTo(20, 0.01));
    final tool = tester.getRect(
      find.byWidgetPredicate((widget) => widget is RichText && widget.text.toPlainText().endsWith('npm ci')).first,
    );
    expect(box.top - tool.bottom, closeTo(6, 0.5));
  });

  testWidgets('電腦的提問卡片：標題圖示盒 24×24，選項內距 8 12、一列 56.5 高、隔 6，圓點 16 見方在左上 13、11，題目下面 8、兩題隔 14', (tester) async {
    await desktop(tester);
    await tester.pumpWidget(wrap(deskCard(ask, []), Brightness.light));
    await tester.pumpAndSettle();
    final card = tester.getRect(find.byType(WaitingCard));
    final headIcon = tester.getRect(
      find.byWidgetPredicate((widget) => widget is TapIconView && widget.icon == TapIcon.messageCircleQuestion),
    );
    final headBox = tester.getRect(
      find
          .ancestor(
            of: find.byWidgetPredicate(
              (widget) => widget is TapIconView && widget.icon == TapIcon.messageCircleQuestion,
            ),
            matching: find.byType(Container),
          )
          .first,
    );
    _square(headIcon, 14);
    _square(headBox, 24);
    expect(headBox.left - card.left, closeTo(15, 0.01));
    expect(tester.getRect(find.text('Claude Code 在问你')).left - headBox.right, closeTo(8, 0.01));
    final sqlite = rect(tester, 'SQLite，单文件，部署简单');
    final postgres = rect(tester, 'Postgres，功能完整，需要另外部署');
    final other = find.bySemanticsLabel('其他，自己写回答');
    // 有說明的一列：框 1、內距 8、名稱一行（網頁端 20.15，App 的行高取整數 20.46）、隔 1、說明一行（17.4 對 17.23）。
    expect(sqlite.height, closeTo(56.5, 0.3));
    expect(sqlite.left - card.left, closeTo(15, 0.01));
    expect(postgres.top - sqlite.bottom, closeTo(6, 0.01));
    expect(tester.getRect(other.first).top - postgres.bottom, closeTo(6, 0.01));
    // 沒有說明的「导出」：框 1、內距 8 加一行（網頁端 38.1）。
    expect(rect(tester, '导出').height, closeTo(38.1, 0.4));
    // 圓點：16 見方，離那一列的左緣 13（框 1、內距 12）、上緣 11（框 1、內距 8、上面 2）。
    final mark = tester.getRect(
      find.descendant(of: find.bySemanticsLabel('SQLite，单文件，部署简单'), matching: find.byType(AnimatedContainer)).last,
    );
    _square(mark, 16);
    expect(mark.left - sqlite.left, closeTo(13, 0.01));
    expect(mark.top - sqlite.top, closeTo(11, 0.01));
    // 題目那一行下面隔 8；兩題之間隔 14（第一題的「其他」到第二題的題目）。
    expect(sqlite.top - tester.getRect(find.text('用哪个数据库？')).bottom, closeTo(8, 0.5));
    expect(tester.getRect(find.text('要哪些功能？')).top - tester.getRect(other.first).bottom, closeTo(14, 0.5));
  });

  // 參數表收納在圓角資訊區內：兩欄隔 12、列距 4，最後一列下面不留，下方由分隔線接操作按鈕列。
  testWidgets('電腦的審批卡片：參數表兩欄隔 12、列距 4，最後一列下面不留，下面以分隔線接按鈕列', (tester) async {
    await desktop(tester);
    final fetch = Approval.fromJson({
      'id': 'p9',
      'tool': 'WebFetch',
      'summary': 'example.com',
      'fields': [
        {'name': 'url', 'value': 'https://example.com'},
        {'name': 'prompt', 'value': '总结这个页面'},
      ],
    });
    await tester.pumpWidget(wrap(deskCard(fetch, []), Brightness.light));
    await tester.pumpAndSettle();
    final url = tester.getRect(find.text('url'));
    final prompt = tester.getRect(find.text('prompt'));
    final table = tester.getRect(find.byType(Table));
    expect(prompt.top - url.bottom, closeTo(4, 0.01));
    expect(table.bottom, closeTo(prompt.bottom, 0.01));
    expect(tester.getRect(find.text('https://example.com')).left - prompt.right, closeTo(12, 0.01));
    // 按鈕列上方有分隔線與內距，位於參數表容器下方。
    expect(rect(tester, '在终端里选').top, greaterThan(table.bottom + 14));
  });

  testWidgets('對話區不到 540：照舊兩個一列撐滿，「在终端里选」獨佔最後一列', (tester) async {
    await desktop(tester);
    await tester.pumpWidget(wrap(deskCard(install, [], pane: 520), Brightness.light));
    await tester.pumpAndSettle();
    final allow = rect(tester, '允许');
    final deny = rect(tester, '拒绝');
    final explain = rect(tester, '拒绝并说明…');
    final terminal = rect(tester, '在终端里选');
    expect(deny.center.dy, closeTo(allow.center.dy, 0.01));
    expect(allow.width, closeTo(deny.width, 0.01));
    expect(explain.top, greaterThan(allow.bottom));
    expect(terminal.top, greaterThan(explain.bottom));
  });

  testWidgets('「拒绝并说明…」展開：按下的樣子只換底色，字照常（不再蓋一層淡色）', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) => ColoredBox(
            color: TapTheme.colorsOf(context).bg,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: WaitingCard(
                agent: 'claude',
                approval: install,
                onDecide: (_, {message, answers, option, persist = false}) {},
                onTerminal: () {},
              ),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('拒绝并说明…'));
    await tester.pump(const Duration(milliseconds: 400));
    final button = find.ancestor(of: find.bySemanticsLabel('拒绝并说明…'), matching: find.byType(TapButton)).first;
    expect(tester.widget<TapButton>(button).pressed, isTrue);
    // 按鈕裡沒有蓋在字上面的那一層（以前是 foreground 的半透明底色）。
    expect(
      find.descendant(
        of: button,
        matching: find.byWidgetPredicate(
          (widget) => widget is DecoratedBox && widget.position == DecorationPosition.foreground,
        ),
      ),
      findsNothing,
    );
    final box = tester.widget<Container>(find.descendant(of: button, matching: find.byType(Container)).first);
    expect((box.decoration! as BoxDecoration).color, TapColors.light.buttonHoverBg);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('對話最後的卡片展開說明欄：停在最新的地方時貼著底部，說明欄與按鈕看得到', (tester) async {
    await phone(tester);
    final events = [
      for (var index = 0; index < 6; index++) ...[
        UserEvent(uuid: 'u$index', at: 1000 + index * 100, text: '第 $index 个问题'),
        AssistantEvent(uuid: 'a$index', at: 1050 + index * 100, text: List.filled(6, '一段比较长的回答').join('\n\n')),
        TurnEvent(at: 1060 + index * 100, ms: 10),
      ],
    ];
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) => ColoredBox(
            color: TapTheme.colorsOf(context).bg,
            child: Conversation(
              feed: Fixed(events),
              agent: 'claude',
              live: false,
              onMissing: (_) {},
              footer: WaitingCard(
                agent: 'claude',
                approval: install,
                onDecide: (_, {message, answers, option, persist = false}) {},
                onTerminal: () {},
              ),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    final before = tester.getRect(find.byType(WaitingCard));
    await tester.tap(find.bySemanticsLabel('拒绝并说明…'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    final after = tester.getRect(find.byType(WaitingCard));
    // 卡片往上長（下緣貼著底部），說明欄與「取消」都在畫面裡。
    expect(after.bottom, closeTo(before.bottom, 0.5));
    expect(after.height, greaterThan(before.height + 60));
    expect(find.bySemanticsLabel(RegExp('^拒绝并告诉 Claude Code 该怎么做')), findsOneWidget);
    // 收起：「取消」看得到，照座標點；收起後一樣貼著底部。
    final cancel = find.ancestor(of: find.bySemanticsLabel('取消'), matching: find.byType(TapButton)).first;
    expect(cancel.hitTestable(), findsOneWidget);
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(RegExp('^拒绝并告诉 Claude Code 该怎么做')), findsNothing, reason: '說明欄已收起');
    expect(tester.getRect(find.byType(WaitingCard)).bottom, closeTo(before.bottom, 0.5));
    await tester.pumpWidget(const SizedBox());
  });

  for (final brightness in lightOnly) {
    testWidgets('寬的對話區的等你卡片（${brightness.name}）', (tester) async {
      await desktop(tester);
      await tester.pumpWidget(wrap(deskCard(install, []), brightness));
      await tester.pumpAndSettle();
      await expectLater(find.byKey(_card), matchesGoldenFile('goldens/approval_wide_${brightness.name}.png'));
      await tester.pumpWidget(wrap(deskCard(ask, []), brightness));
      await tester.pumpAndSettle();
      await expectLater(find.byKey(_card), matchesGoldenFile('goldens/ask_wide_${brightness.name}.png'));
    });
  }
}
