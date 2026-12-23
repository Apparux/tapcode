// 待發送清單：⚡ 送進 CLI、還沒插入的（「待插入」，看終端時才列，排在最上面）；排隊的幾則、每一則的動作（插入当前回合、
// 编辑、删除、重新发送）、發送中與發送失敗的寫法、可能已經寫進一部分時重發先確認、失敗的多時摺起後面等著的；以及輸入卡的
// 編輯模式（送出鍵變成保存）。Tap-Code 自動送的團隊通知與派工不算進「排队」，同一塊最上面另一條「团队通知待送达 N 条」。電腦上（滑鼠操作）的內距、
// 列高、圓點、按鈕照網頁端 1280×860 量的（measure.mjs 的 patched 情境換上排隊的三則，ROOT=".session.is-visible .queue"）。
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/steer.dart';
import 'package:tap_code/pages/session/queue_panel.dart';
import 'package:tap_code/ui/markdown.dart' show MarkdownView;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/icon.dart' show TapIconView;
import 'package:tap_code/ui/ui_scale.dart';

import 'composer_test.dart' show Harness, phone;
import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'login_test.dart' show enabled, wrap;

QueuedMessage message(
  String id,
  String text, {
  String? state,
  String? error,
  bool partial = false,
  String? source,
  String? teamKind,
  bool teamNotice = false,
}) => QueuedMessage(
  id: id,
  text: text,
  at: 1,
  state: state,
  error: error,
  partial: partial,
  source: source,
  teamKind: teamKind,
  teamNotice: teamNotice,
);

/// Tap-Code 自動送的一則（新的後端）。
QueuedMessage auto(
  String id,
  String text, {
  String kind = 'notice',
  String? state,
  String? error,
  bool partial = false,
}) => message(id, text, state: state, error: error, partial: partial, source: 'team', teamKind: kind);

Widget panel(
  List<QueuedMessage> queue,
  List<String> calls, {
  bool working = true,
  bool waiting = false,
  String? editing,
  List<PendingSteer> steers = const [],
}) => Align(
  alignment: Alignment.bottomCenter,
  child: QueuePanel(
    queue: queue,
    steers: steers,
    working: working,
    waiting: waiting,
    editing: editing,
    busy: null,
    onSteer: (item) => calls.add('steer ${item.id}'),
    onEdit: (item) => calls.add('edit ${item.id}'),
    onRemove: (item) => calls.add('remove ${item.id}'),
    onRetry: (item) => calls.add('retry ${item.id}'),
  ),
);

void main() {
  testWidgets('排著的幾則：標題寫幾條、什麼時候發；每一則的動作都點得到', (tester) async {
    await phone(tester);
    final calls = <String>[];
    await tester.pumpWidget(wrap(panel([message('a', '好'), message('b', '再来')], calls), Brightness.light));
    expect(find.text('排队 2 条 · 这一轮结束后依次发送'), findsOneWidget);
    expect(find.bySemanticsLabel('插入当前回合'), findsNWidgets(2));
    await tester.tap(find.bySemanticsLabel('插入当前回合').first);
    await tester.tap(find.bySemanticsLabel('编辑').last);
    await tester.tap(find.bySemanticsLabel('删除').first);
    expect(calls, ['steer a', 'edit b', 'remove a']);
    // 不在工作時沒有「插入当前回合」；在等你回應時先停用。
    await tester.pumpWidget(wrap(panel([message('a', '好')], calls, working: false), Brightness.light));
    expect(find.text('排队 1 条 · 即将发送'), findsOneWidget);
    expect(find.bySemanticsLabel('插入当前回合'), findsNothing);
    await tester.pumpWidget(wrap(panel([message('a', '好')], calls, waiting: true), Brightness.light));
    expect(enabled(tester, '插入当前回合'), isFalse);
  });

  testWidgets('待插入的（看終端時）：排在最上面，⚡ 的圓點、「待插入」接訊息一行；只有待插入時沒有「排队 N 条」那一行', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final calls = <String>[];
    final steer = pendingSteer('also check the logs\n第二行', const []);
    // 放在直的一排裡（輸入卡裡也是）：高度照內容。
    await tester.pumpWidget(
      wrap(
        Column(
          children: [
            panel(const [], calls, steers: [steer]),
          ],
        ),
        Brightness.light,
      ),
    );
    // steer-term-phone-light（網頁端）：section.queue [7,728.9 388×41]，內距 6 8 4、下面一條線；p.queue-row.is-steer
    // [15,734.9 372×30]；圓點 [19,740.9 18×18]（品牌色薄染）、⚡ 13 見方 [21.5,743.4]（線寬 2）；字 [45,741.2]，「待插入」
    // 字較粗、品牌色，後面隔 6 接訊息（換行接成空白）。
    final box = tester.getRect(find.byType(QueuePanel));
    expect(box.height, moreOrLessEquals(41, epsilon: 0.01));
    expect(find.textContaining('排队'), findsNothing);
    final text = find.textContaining('待插入', findRichText: true);
    expect(text, findsOneWidget);
    expect(tester.widget<RichText>(text).text.toPlainText(includePlaceholders: false), '待插入also check the logs 第二行');
    expect(tester.getRect(text).left - box.left, moreOrLessEquals(45 - 7, epsilon: 0.01));
    expect(tester.getRect(text).top - box.top, moreOrLessEquals(741.2 - 728.9, epsilon: 0.5));
    final icon = tester.getRect(find.descendant(of: find.byType(QueuePanel), matching: find.byType(TapIconView)));
    expect(icon.size, const Size(13, 13));
    expect(icon.left - box.left, moreOrLessEquals(21.5 - 7, epsilon: 0.01));
    expect(icon.top - box.top, moreOrLessEquals(743.4 - 728.9, epsilon: 0.01));

    // 待插入與排隊的一起：待插入在最上面，接著「排队 1 条」與那一則。
    await tester.pumpWidget(
      wrap(
        Column(
          children: [
            panel([message('a', '好')], calls, steers: [steer]),
          ],
        ),
        Brightness.light,
      ),
    );
    expect(tester.getRect(text).top, lessThan(tester.getRect(find.text('排队 1 条 · 这一轮结束后依次发送')).top));
    expect(find.bySemanticsLabel('插入当前回合'), findsOneWidget);
  });

  for (final touch in [true, false]) {
    for (final brightness in lightOnly) {
      final name = '${touch ? 'phone' : 'desktop'}_${brightness.name}';
      testWidgets('截圖：待插入與排著的一則（$name）', (tester) async {
        tester.view.physicalSize = Size(touch ? 402 : 800, 160);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: ThemeData(fontFamily: testSans, brightness: brightness),
            builder: (context, child) => UiScale(
              touch: touch,
              child: TapThemeScope(brightness: brightness, child: child!),
            ),
            home: Builder(
              builder: (context) => ColoredBox(
                color: TapTheme.colorsOf(context).surface,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: (touch ? 388 : 784.2) * (touch ? 1 : desktopPx),
                      child: QueuePanel(
                        queue: [message('a', '再跑一遍测试')],
                        steers: [pendingSteer('also check the logs', const [])],
                        working: true,
                        waiting: false,
                        editing: null,
                        busy: null,
                        onSteer: (_) {},
                        onEdit: (_) {},
                        onRemove: (_) {},
                        onRetry: (_) {},
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await expectLater(find.byType(QueuePanel), matchesGoldenFile('goldens/queue_steer_$name.png'));
      });
    }
  }

  testWidgets('發送失敗：寫出原因；可能已經寫進一部分的，重發先確認（剛出現的 0.6 秒按不下）', (tester) async {
    await phone(tester);
    final calls = <String>[];
    final queue = [message('a', '好', state: 'failed', error: '无法输入', partial: true), message('b', '再来')];
    await tester.pumpWidget(wrap(panel(queue, calls), Brightness.light));
    expect(find.text('排队 2 条 · 第 1 条发送失败，后面的消息暂不发送'), findsOneWidget);
    expect(find.text('无法输入；可能已写入一部分，请先查看终端再重发'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('重新发送'));
    await tester.pump();
    expect(find.text('可能已写入一部分，重发可能使 CLI 重复执行同一操作。确定重发？'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('重发'));
    await tester.pump();
    expect(calls, isEmpty);
    await tester.pump(const Duration(milliseconds: 650));
    await tester.tap(find.bySemanticsLabel('重发'));
    expect(calls, ['retry a']);
  });

  testWidgets('失敗的多、排著的也多：後面等著的只露第一則，其餘摺起來', (tester) async {
    await phone(tester);
    final queue = [message('a', '一', state: 'failed'), message('b', '二'), message('c', '三'), message('d', '四')];
    await tester.pumpWidget(wrap(panel(queue, []), Brightness.light));
    expect(find.text('后面另有 2 条等待发送（展开）'), findsOneWidget);
    expect(find.textContaining('三'), findsNothing);
    await tester.tap(find.text('后面另有 2 条等待发送（展开）'));
    await tester.pump();
    expect(find.textContaining('三'), findsOneWidget);
  });

  testWidgets('輸入卡的編輯模式：寫出第幾條、送出鍵變成保存、可以取消', (tester) async {
    await phone(tester);
    final h = Harness();
    final saved = <String>[];
    var cancelled = 0;
    h.controller.text = '好的';
    await tester.pumpWidget(
      wrap(
        h.build(
          working: true,
          busy: true,
          editing: 1,
          onSaveEdit: (text) async {
            saved.add(text);
            return true;
          },
          onCancelEdit: () => cancelled++,
        ),
        Brightness.light,
      ),
    );
    expect(find.text('编辑排队的第 1 条'), findsOneWidget);
    // 編輯中不排隊、不中斷：送出鍵是保存。
    expect(find.bySemanticsLabel('加入队列'), findsNothing);
    await tester.tap(find.bySemanticsLabel('保存'));
    await tester.pumpAndSettle();
    expect(saved, ['好的']);
    await tester.tap(find.bySemanticsLabel('取消编辑'));
    expect(cancelled, 1);
  });

  testWidgets('電腦：內距 6 8 4、一則 30 高、圓點 18、按鈕 30 見方、「发送失败」後面隔 6（照 CSS 像素）', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final queue = [
      message('a', '好，接着把登录页的错误提示也改一下', state: 'failed', error: '无法输入', partial: true),
      message('b', '再跑一遍测试'),
      message('c', '顺便检查格式', state: 'sending'),
    ];
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        // 放在直的一排裡（輸入卡裡也是）：高度照內容。
        home: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(left: 383.9 * desktopPx, top: 560.5 * desktopPx),
              child: SizedBox(
                width: 784.2 * desktopPx,
                child: QueuePanel(
                  queue: queue,
                  working: true,
                  waiting: false,
                  editing: null,
                  busy: null,
                  onSteer: (_) {},
                  onEdit: (_) {},
                  onRemove: (_) {},
                  onRetry: (_) {},
                ),
              ),
            ),
          ],
        ),
      ),
    );
    // patched-queue2-desktop-light.txt：section.queue [383.9,560.5 784.2×137.7]（內距 6 8 4、下面一條線）；p.queue-head 字從
    // 395.9；發送失敗那一則 [391.9,587.8 768.2×45.4]（上下 4），圓點 [395.9,592.8 18×18]，字從 421.9、上緣 591.8，原因在
    // 612.5；按鈕 [1070.1,591.8 30×30] 一排三顆，貼著右邊 1160.1；下一則 [391.9,633.2 …×30]。
    final box = tester.getRect(find.byType(QueuePanel));
    expect(box.left, moreOrLessEquals(383.9, epsilon: 0.05));
    // 每一行字的高取整數（16.68 → 15 這類），一路往下差不到 1.5。
    expect(box.height, moreOrLessEquals(137.7, epsilon: 1.5));
    expect(tester.getRect(find.textContaining('排队 3 条')).left - box.left, moreOrLessEquals(12, epsilon: 0.05));
    final retry = tester.getRect(find.bySemanticsLabel('重新发送'));
    expect(retry.width, moreOrLessEquals(30, epsilon: 0.01));
    expect(retry.height, moreOrLessEquals(30, epsilon: 0.01));
    expect(retry.top - box.top, moreOrLessEquals(591.8 - 560.5, epsilon: 0.6));
    final delete = tester.getRect(find.bySemanticsLabel('删除').first);
    expect(delete.right, moreOrLessEquals(1160.1, epsilon: 0.05));
    expect(delete.left - retry.right, moreOrLessEquals(30, epsilon: 0.05));
    final mark = tester.getRect(find.bySemanticsLabel('发送失败'));
    expect(mark.width, moreOrLessEquals(14, epsilon: 0.01), reason: '圓點裡的警告圖示 14');
    final error = tester.getRect(find.text('无法输入；可能已写入一部分，请先查看终端再重发'));
    expect(error.left, moreOrLessEquals(421.9, epsilon: 0.05));
    expect(error.top - retry.top, moreOrLessEquals(612.5 - 591.8, epsilon: 0.6));
    final steer = tester.getRect(find.bySemanticsLabel('插入当前回合'));
    expect(steer.top - box.top, moreOrLessEquals(633.2 - 560.5, epsilon: 1.2));
    expect(tester.getRect(find.text('2')).center.dx, moreOrLessEquals(395.9 + 9, epsilon: 0.05));
    // 「发送失败」與訊息之間是 `.queue-text b` 的 margin-right 6（CSS 像素），不是跟著字級變寬的空白。
    final line = tester.widget<RichText>(
      find.byWidgetPredicate(
        (widget) => widget is RichText && widget.text.toPlainText(includePlaceholders: false).contains('发送失败好，接着'),
      ),
    );
    final spans = <InlineSpan>[];
    line.text.visitChildren((span) {
      spans.add(span);
      return true;
    });
    final gap = spans.whereType<WidgetSpan>().map((span) => span.child).whereType<SizedBox>().single;
    expect(gap.width! / desktopPx, moreOrLessEquals(6, epsilon: 0.001));
  });

  // `.queue-actions button:hover:not(:disabled)`：淡灰底（圓角 7）、圖示換成正文色；排第一的品牌色照舊。觸控不畫（點過之後
  // 不留著）。
  for (final touch in [false, true]) {
    testWidgets('按鈕：滑鼠移上去淡灰底、圖示變深，第一顆照舊是品牌色（${touch ? '觸控不變' : '電腦'}）', (tester) async {
      tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const c = TapColors.light;
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans),
          builder: (context, child) => UiScale(
            touch: touch,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: panel([message('b', '再跑一遍测试')], []),
        ),
      );
      Container box(String label) => tester.widget<Container>(
        find.descendant(of: find.bySemanticsLabel(label), matching: find.byType(Container)).first,
      );
      Color iconOf(String label) => tester
          .widget<TapIconView>(find.descendant(of: find.bySemanticsLabel(label), matching: find.byType(TapIconView)))
          .color;
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      expect((box('删除').decoration! as BoxDecoration).color, isNull);
      expect(iconOf('删除'), c.mutedFg);
      await mouse.moveTo(tester.getCenter(find.bySemanticsLabel('删除')));
      await tester.pump();
      expect((box('删除').decoration! as BoxDecoration).color, touch ? isNull : c.muted);
      expect(iconOf('删除'), touch ? c.mutedFg : c.fg);
      await mouse.moveTo(tester.getCenter(find.bySemanticsLabel('插入当前回合')));
      await tester.pump();
      expect((box('删除').decoration! as BoxDecoration).color, isNull);
      expect((box('插入当前回合').decoration! as BoxDecoration).color, touch ? isNull : c.muted);
      expect(iconOf('插入当前回合'), c.brand);
    });
  }

  group('Tap-Code 自动发送的', () {
    Finder strip(String text) => find.textContaining(text, findRichText: true);

    testWidgets('跟使用者的混在一起：「排队」只算、只列使用者的；自動的在最上面一條，點了展開看內容，沒有編輯與插入', (tester) async {
      await phone(tester);
      final calls = <String>[];
      final queue = [
        message('a', '好'),
        auto('n1', '【Tap-Code 团队通知】**小林** T01 完成'),
        message('b', '再来'),
        auto('n2', '【Tap-Code 团队通知】小王 T02 受阻'),
      ];
      await tester.pumpWidget(wrap(panel(queue, calls), Brightness.light));
      expect(find.text('排队 2 条 · 这一轮结束后依次发送'), findsOneWidget);
      expect(strip('团队通知待送达 2 条'), findsOneWidget);
      expect(strip('团队发送'), findsOneWidget);
      expect(strip('Tap-Code'), findsNothing);
      expect(find.bySemanticsLabel('编辑'), findsNWidgets(2));
      expect(find.bySemanticsLabel('插入当前回合'), findsNWidgets(2));
      expect(find.bySemanticsLabel('删除'), findsNWidgets(2));
      // 使用者的照自己的順序編號（1、2），自動的不佔號。
      expect(find.text('1'), findsOneWidget);
      expect(find.text('2'), findsOneWidget);
      // 收著時看不到自動訊息的內容；那一條在「排队」上面。
      expect(find.byType(MarkdownView), findsNothing);
      expect(tester.getRect(strip('团队通知待送达 2 条')).top, lessThan(tester.getRect(find.text('排队 2 条 · 这一轮结束后依次发送')).top));
      await tester.tap(strip('团队通知待送达 2 条'));
      await tester.pumpAndSettle();
      expect(find.byType(MarkdownView), findsNWidgets(2));
      expect(find.text('团队通知 · 待发送'), findsNWidgets(2));
      expect(strip('小王 T02 受阻'), findsOneWidget);
      // 展開了也只有使用者那兩則有編輯、插入、刪除；自動的沒有「重发」「移除」（沒有失敗）。
      expect(find.bySemanticsLabel('编辑'), findsNWidgets(2));
      expect(find.bySemanticsLabel('插入当前回合'), findsNWidgets(2));
      expect(find.bySemanticsLabel('移除'), findsNothing);
      await tester.tap(strip('团队通知待送达 2 条'));
      await tester.pumpAndSettle();
      expect(find.byType(MarkdownView), findsNothing);
      expect(calls, isEmpty);
    });

    testWidgets('內容很長時展開的那一塊有最大高度、可以捲', (tester) async {
      await phone(tester);
      final long = List.generate(60, (index) => '第 $index 行').join('\n\n');
      await tester.pumpWidget(wrap(panel([auto('n1', long)], []), Brightness.light));
      await tester.tap(strip('团队通知待送达 1 条'));
      await tester.pumpAndSettle();
      final scroll = find.descendant(of: find.byType(QueuePanel), matching: find.byType(SingleChildScrollView));
      expect(scroll, findsOneWidget);
      expect(tester.getSize(scroll).height, lessThanOrEqualTo(220));
      // 只有自動的時沒有「排队」那一行。
      expect(find.textContaining('排队'), findsNothing);
    });

    // 新的後端使用者的訊息先送；確定沒寫進 CLI 的失敗自動訊息只擋後面的自動訊息，可能已寫進一部分的擋住全部。
    testWidgets('發送失敗：收著也列出原因與「重发」「移除」，寫明擋住了哪些；可能已寫進一部分的，重發先確認', (tester) async {
      await phone(tester);
      final calls = <String>[];
      final queue = [
        message('b', '再来', source: 'user'),
        auto('n1', '【Tap-Code 团队通知】进展', state: 'failed', error: '终端没有响应'),
        auto('n2', '【Tap-Code 团队通知】验证结果'),
      ];
      await tester.pumpWidget(wrap(panel(queue, calls), Brightness.light));
      // 使用者的訊息不等它。
      expect(find.text('排队 1 条 · 这一轮结束后依次发送'), findsOneWidget);
      expect(strip('1 条发送失败'), findsOneWidget);
      expect(find.text('终端没有响应；处理之前，后面的团队通知 1 条暂不发送'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('重发'));
      await tester.tap(find.bySemanticsLabel('移除'));
      expect(calls, ['retry n1', 'remove n1']);
      // 展開後在那一則的內容上面：同樣的原因與兩個鍵，不重複列。
      await tester.tap(strip('团队通知待送达 2 条'));
      await tester.pumpAndSettle();
      expect(find.text('团队通知 · 发送失败'), findsOneWidget);
      expect(find.text('团队通知 · 待发送'), findsOneWidget);
      expect(find.text('终端没有响应；处理之前，后面的团队通知 1 条暂不发送'), findsOneWidget);
      expect(find.bySemanticsLabel('重发'), findsOneWidget);
      expect(find.bySemanticsLabel('编辑'), findsOneWidget);

      // 可能已寫進一部分：使用者的訊息也在等它。
      calls.clear();
      final partial = [
        message('b', '再来', source: 'user'),
        auto('n1', '进展', state: 'failed', error: '无法输入', partial: true),
      ];
      await tester.pumpWidget(wrap(panel(partial, calls), Brightness.light));
      expect(find.text('排队 1 条 · 团队通知发送失败，处理后再发'), findsOneWidget);
      expect(find.text('无法输入；可能已写入一部分，请先查看终端再重发；处理之前，排队的 1 条消息暂不发送'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('重发'));
      await tester.pump();
      expect(find.text('可能已写入一部分，重发可能使 CLI 重复执行同一操作。确定重发？'), findsOneWidget);
      // 確認的「重发」剛出現的 0.6 秒按不下：連點兩下不會重發。
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.bySemanticsLabel('重发'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.bySemanticsLabel('重发'));
      await tester.pump();
      expect(calls, isEmpty);
      await tester.pump(const Duration(milliseconds: 650));
      await tester.tap(find.bySemanticsLabel('重发'));
      expect(calls, ['retry n1']);
    });

    // 同一組已有一段寫進 CLI 的那一段失敗時，後端擋住全部，使用者的訊息也停著。
    testWidgets('同一組已開始的那一段失敗：使用者的訊息也停著，寫明原因', (tester) async {
      await phone(tester);
      final queue = [
        message('b', '再来', source: 'user'),
        QueuedMessage(
          id: 'n2',
          text: '【Tap-Code 附加内容（续）】',
          at: 1,
          state: 'failed',
          error: '终端没有响应',
          source: 'team',
          teamKind: 'notice',
          group: 'g1',
          groupStarted: true,
        ),
      ];
      await tester.pumpWidget(wrap(panel(queue, []), Brightness.light));
      expect(find.text('排队 1 条 · 团队通知发送失败，处理后再发'), findsOneWidget);
      expect(find.text('终端没有响应；同一条团队通知的前一段已发送；处理之前，排队的 1 条消息暂不发送'), findsOneWidget);
      expect(find.bySemanticsLabel('重发'), findsOneWidget);
    });

    // 後端對看守通知一律不重發（409），只留「移除」。
    testWidgets('看守通知發送失敗：沒有「重发」，只有「移除」，寫明要先處理原任務', (tester) async {
      await phone(tester);
      final calls = <String>[];
      final queue = [
        QueuedMessage(
          id: 'w1',
          text: '【Tap-Code 团队通知】T01 15 分钟无进展',
          at: 1,
          state: 'failed',
          error: '发送结果尚未确认，请检查终端',
          partial: true,
          source: 'team',
          teamKind: 'notice',
          watchdog: true,
        ),
      ];
      await tester.pumpWidget(wrap(panel(queue, calls), Brightness.light));
      expect(find.bySemanticsLabel('重发'), findsNothing);
      expect(find.text('发送结果尚未确认，请检查终端；团队看守通知不会重发，请先查看终端并处理原任务'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('移除'));
      expect(calls, ['remove w1']);
      await tester.tap(strip('团队通知待送达 1 条'));
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('重发'), findsNothing);
      expect(find.bySemanticsLabel('移除'), findsOneWidget);
    });

    testWidgets('舊的後端：排在最前面的通知發送失敗時，後面的全部停著', (tester) async {
      await phone(tester);
      final queue = [
        message('n1', '【Tap-Code 团队通知】进展', state: 'failed', error: '终端没有响应', teamNotice: true),
        message('b', '再来'),
      ];
      await tester.pumpWidget(wrap(panel(queue, []), Brightness.light));
      expect(find.text('排队 1 条 · 团队通知发送失败，处理后再发'), findsOneWidget);
      expect(find.text('终端没有响应；处理之前，排队的 1 条消息暂不发送'), findsOneWidget);
    });

    testWidgets('成員會話的派工寫「团队任务待送达」；通知與派工都有時合寫', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(panel([auto('t1', '任务 T01', kind: 'task')], []), Brightness.light));
      expect(strip('团队任务待送达 1 条'), findsOneWidget);
      await tester.pumpWidget(wrap(panel([auto('n1', '通知'), auto('t1', '任务', kind: 'task')], []), Brightness.light));
      expect(strip('团队通知 1 条、团队任务 1 条待送达'), findsOneWidget);
    });

    testWidgets('舊的後端：只有 teamNotice 的是團隊通知；分不出來的派工照舊列在「排队」', (tester) async {
      await phone(tester);
      final calls = <String>[];
      final queue = [
        message('n1', '【Tap-Code 团队通知】进展', teamNotice: true),
        message('t1', '【Tap-Code 团队任务】T01'),
        message('a', '好'),
      ];
      await tester.pumpWidget(wrap(panel(queue, calls), Brightness.light));
      expect(strip('团队通知待送达 1 条'), findsOneWidget);
      expect(find.text('排队 2 条 · 这一轮结束后依次发送'), findsOneWidget);
      expect(find.bySemanticsLabel('编辑'), findsNWidgets(2));
    });

    testWidgets('formatText 可整理單列顯示文字（如統籌會話剝除團隊前言）且不隱藏正常排隊項目', (tester) async {
      await phone(tester);
      await tester.pumpWidget(
        wrap(
          Align(
            alignment: Alignment.topCenter,
            child: QueuePanel(
              queue: [
                message('p1', '【Tap-Code 角色说明已更新】\n成员说明已更新。\n\n以下是用户的消息：\n只显示用户原文'),
                message('f1', '发送失败的那条', state: 'failed', error: '终端未响应'),
                auto('n1', '【Tap-Code 团队通知】进展'),
              ],
              formatText: stripLeaderPreface,
              working: true,
              waiting: false,
              editing: null,
              busy: null,
              onSteer: (_) {},
              onEdit: (_) {},
              onRemove: (_) {},
              onRetry: (_) {},
            ),
          ),
          Brightness.light,
        ),
      );
      expect(find.text('排队 2 条 · 1 条发送失败 · 这一轮结束后依次发送'), findsOneWidget);
      expect(find.textContaining('只显示用户原文', findRichText: true), findsOneWidget);
      expect(find.textContaining('角色说明已更新', findRichText: true), findsNothing);
      expect(find.textContaining('发送失败的那条', findRichText: true), findsOneWidget);
      expect(strip('团队通知待送达 1 条'), findsOneWidget);
    });
  });
}
