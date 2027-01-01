// 一輪做完的那一行（pages/session/conversation.dart 的 _TurnFooter、turn_outcome.dart）：
// - CLI 停下了、紀錄還沒寫一輪結束時補上最後一輪的收尾（網頁端 Conversation.tsx 的 closeLastRound）；這一輪還在進行
//   （工作中、先停下來等子代理）時不補。
// - 左邊是改了幾個檔案、測試、花費與用時、完成的時刻、「查看改动」，右邊是複製、圖片、回到提问、交付與更多。電腦上右邊那
//   幾顆 26 見方，滑到這一輪、或以鍵盤聚焦時才顯示；手機一直顯示，點得到的高度 42。六種結論見 turn_outcome_test.dart。
import 'package:clock/clock.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/logic/view_prefs.dart' show chatColumn;
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/turn_outcome.dart';
import 'package:tap_code/pages/session/turn_trace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/hover_reveal.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart' show ChatColumn;

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed;
import 'golden_tones.dart';
import 'login_test.dart' show wrap;

/// 這一天的某個時刻（本地時間）：收尾列寫完成的時刻（今天只寫時:分）。
int at(int hour, int minute, [int second = 0]) => DateTime(2026, 11, 14, hour, minute, second).millisecondsSinceEpoch;

/// 截圖與時刻固定在這一刻。
final today = DateTime(2026, 11, 14, 12);

/// 一輪：跑測試（通過），回覆；[closed] 時紀錄寫了一輪結束（用時 2.4 秒、花費不到一分錢）。
List<TranscriptEvent> round(String id, {required int from, bool closed = true, String reply = '测试结果：12 项通过。'}) => [
  UserEvent(uuid: 'u$id', at: from, text: '跑一下测试，看看哪里有问题'),
  ToolEvent(uuid: 't$id', at: from + 200, id: 'test$id', name: 'Bash', summary: 'npm test', description: '运行测试'),
  ResultEvent(uuid: 'r$id', at: from + 2000, id: 'test$id', ok: true, text: 'ok'),
  AssistantEvent(uuid: 'a$id', at: from + 2500, text: reply, model: 'claude-opus-5-5'),
  if (closed) TurnEvent(at: from + 2600, ms: 2400, cost: 0.004),
];

/// 分叉、回到這一輪之前都做得到（Claude Code 的會話，對上了 CLI 的對話；跟網頁端量的那一個一樣）。
Future<void> _fork() async {}
void _rewind(String prompt, String turn) {}

/// 手機上的對話。
Widget phoneChat(List<TranscriptEvent> events, {bool live = false, ({int? agents, int? workflows})? waiting}) =>
    Builder(
      builder: (context) => ColoredBox(
        color: TapTheme.colorsOf(context).bg,
        child: Conversation(
          feed: Fixed(events),
          agent: 'claude',
          live: live,
          waiting: waiting,
          onMissing: (_) {},
          onResult: (_) {},
          onTurnChanges: (_) {},
          onFork: _fork,
          onRewind: _rewind,
        ),
      ),
    );

/// 電腦（1280×860、滑鼠操作）：對話區在會話欄（272）右邊、頂欄（46）下面、輸入區（172.8）上面，跟網頁端量的同一個位置，
/// 對話欄的寬照「跟随页面」；[width] 是對話區的寬（CSS 像素）。
Widget deskChat(List<TranscriptEvent> events, {ValueChanged<String>? onMissing, double width = 1008}) => Builder(
  builder: (context) => UiScale(
    touch: false,
    child: ColoredBox(
      color: TapTheme.colorsOf(context).bg,
      child: Padding(
        padding: EdgeInsets.fromLTRB((1280 - width) * desktopPx, 46 * desktopPx, 0, 172.8 * desktopPx),
        child: ChatColumn(
          width: chatColumn(width * desktopPx, 'full', px: desktopPx),
          child: Conversation(
            feed: Fixed(events),
            agent: 'claude',
            live: false,
            onMissing: onMissing ?? (_) {},
            onResult: (_) {},
            onTurnChanges: (_) {},
            onFork: _fork,
            onRewind: _rewind,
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

Finder label(String text) => find.bySemanticsLabel(text);

void main() {
  group('補上最後一輪的收尾列（closeLastRound）', () {
    testWidgets('CLI 停下了、紀錄還沒寫一輪結束：最後一輪照樣有收尾（測試的結論、用量、複製）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(phoneChat(round('1', from: at(3, 20), closed: false)), Brightness.light));
      await tester.pumpAndSettle();
      expect(label('复制这一轮的回复'), findsOneWidget);
      expect(label('测试通过，查看结果'), findsOneWidget);
      // 做完的過程照樣收成一行。
      expect(find.byType(TraceHead), findsOneWidget);
      expect(tester.widget<TraceHead>(find.byType(TraceHead)).open, isFalse);
      // 用時算從提問到最後一則回答（2.5 秒，跟網頁端一樣四捨五入成 3s）。
      expect(label('这一轮的用量：用时 3s，查看 token 与缓存'), findsOneWidget);
    });

    testWidgets('這一輪還在進行（CLI 在工作）：不補', (tester) async {
      await phone(tester);
      final semHandle = tester.ensureSemantics();
      try {
        await tester.pumpWidget(
          wrap(phoneChat(round('1', from: at(3, 20), closed: false), live: true), Brightness.light),
        );
        await tester.pump(const Duration(milliseconds: 500));
        expect(label('复制这一轮的回复'), findsNothing);
        expect(find.byType(LivePill), findsOneWidget);
        expect(
          find.descendant(of: find.byType(LivePill), matching: find.bySemanticsLabel(RegExp('工作中'))),
          findsOneWidget,
        );
      } finally {
        semHandle.dispose();
      }
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('先停下來等子代理（CLI 的狀態是 background）：照樣算在進行，不補；最後一行寫等誰回來，膠囊寫「等待中」', (tester) async {
      await phone(tester);
      await tester.pumpWidget(
        wrap(
          phoneChat(round('1', from: at(3, 20), closed: false), waiting: (agents: 2, workflows: null)),
          Brightness.light,
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(label('复制这一轮的回复'), findsNothing);
      expect(find.descendant(of: find.byType(DoingLine), matching: find.text('等 2 个子代理回来')), findsOneWidget);
      expect(find.descendant(of: find.byType(LivePill), matching: find.text('等待中')), findsWidgets);
      expect(find.text('工作中'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('「复制为图片」照補上的那一輪畫（找得到那一輪，不寫「找不到这一轮的内容」）', (tester) async {
      await phone(tester);
      final missing = <String>[];
      await tester.pumpWidget(
        wrap(
          Builder(
            builder: (context) => Conversation(
              feed: Fixed(round('1', from: at(3, 20), closed: false)),
              agent: 'claude',
              live: false,
              onMissing: missing.add,
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      // 沒給 share 時照舊提示（會話畫面才給）；補上的收尾列跟一般的一樣有這顆按鈕。
      await tester.tap(label('把这一轮复制为图片…'));
      expect(missing, ['复制为图片']);
    });
  });

  group('電腦的排法', () {
    testWidgets('26 見方的小按鈕靠右：複製、复制为图片、回到这一轮的提问、交付、更多；左邊的字貼齊回覆的左緣', (tester) async {
      await desktop(tester);
      await withClock(Clock.fixed(today), () async {
        await tester.pumpWidget(
          wrap(deskChat([...round('1', from: at(3, 20)), ...round('2', from: at(3, 25))]), Brightness.light),
        );
        await tester.pumpAndSettle();
      });
      final copy = tester.getRect(label('复制这一轮的回复').first);
      final image = tester.getRect(label('把这一轮复制为图片…').first);
      final prompt = tester.getRect(label('回到这一轮的提问').first);
      // 清單從底部排起：`.first` 是最後一輪（最新一則回覆，「更多」裡才有分叉）。
      final more = tester.getRect(label('更多操作：从这里分叉、回到这一轮之前'));
      for (final rect in [copy, image, prompt, more]) {
        expect(rect.width, closeTo(26, 0.01));
        expect(rect.height, closeTo(26, 0.01));
      }
      expect(image.left, greaterThan(copy.right - 0.01));
      expect(prompt.left, greaterThan(image.right - 0.01));
      expect(more.left, greaterThan(prompt.right - 0.01));
      // 有測試結論的一輪也有「交付」，在「更多」前面。
      expect(label('这一轮的交付卡：测试通过'), findsNWidgets(2));
      final reply = tester.getRect(
        find.descendant(of: find.byType(CustomScrollView), matching: find.text('测试结果：12 项通过。')).first,
      );
      // 按鈕那一格往外 6，圖示貼齊正文的右緣（回覆的字框就是正文的寬）。
      expect(more.right, closeTo(reply.right + 6, 1));
      // 左邊第一段的字貼齊回覆的左緣，跟按鈕同一行。
      final tests = tester.getRect(find.text('测试通过').first);
      expect(tests.left, closeTo(reply.left, 0.5));
      expect(tests.center.dy, closeTo(copy.center.dy, 1));
      // 用量在同一行：花費、用時、完成的時刻（今天只寫時:分）。
      final stats = tester.getRect(find.bySemanticsLabel(RegExp(r'^这一轮的用量：用时 2s，花费 <\$0\.01')).first);
      expect(stats.height, closeTo(24, 0.01));
      expect(stats.center.dy, closeTo(copy.center.dy, 0.5));
      expect(find.descendant(of: find.byType(CodaLink), matching: find.text('03:20')), findsOneWidget);
      expect(find.descendant(of: find.byType(CodaLink), matching: find.text('03:25')), findsOneWidget);
      // 最新一則回覆的「更多」才有分叉；前面那一輪只有回到這一輪之前。
      expect(label('更多操作：回到这一轮之前'), findsOneWidget);
    });

    testWidgets('按鈕滑到這一輪才顯示，移開就收起；以鍵盤聚焦時也顯示；文字那一段一直都在', (tester) async {
      await desktop(tester);
      await withClock(Clock.fixed(today), () async {
        await tester.pumpWidget(
          wrap(deskChat([...round('1', from: at(3, 20)), ...round('2', from: at(3, 25))]), Brightness.light),
        );
        await tester.pumpAndSettle();
      });
      // 清單從底部排起：0 是最後一輪，1 是上一輪。
      double shown(int index) => tester
          .widget<AnimatedOpacity>(
            find.descendant(
              of: find.ancestor(of: label('复制这一轮的回复').at(index), matching: find.byType(HoverReveal)).first,
              matching: find.byType(AnimatedOpacity),
            ),
          )
          .opacity;
      expect((shown(0), shown(1)), (0, 0));
      expect(find.text('测试通过').hitTestable(), findsNWidgets(2));

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      // 停在上一輪的回覆上，不必移到那一行。
      await mouse.moveTo(tester.getCenter(find.text('测试结果：12 项通过。').last));
      await tester.pumpAndSettle();
      expect((shown(0), shown(1)), (0, 1));
      await mouse.moveTo(Offset.zero);
      await tester.pumpAndSettle();
      expect((shown(0), shown(1)), (0, 0));
      await mouse.removePointer();

      Focus.of(tester.element(find.descendant(of: label('复制这一轮的回复').at(0), matching: find.byType(TapIconView))))
          .requestFocus();
      await tester.pumpAndSettle();
      expect(shown(0), 1);
    });

    testWidgets('「回到这一轮的提问」：捲到這一輪的提問（在畫面上方往下 12）', (tester) async {
      await desktop(tester);
      final long = List.generate(60, (index) => '第 ${index + 1} 行的说明').join('\n\n');
      await withClock(Clock.fixed(today), () async {
        await tester.pumpWidget(
          wrap(
            deskChat([...round('1', from: at(3, 20)), ...round('2', from: at(3, 25), reply: long)]),
            Brightness.light,
          ),
        );
        await tester.pumpAndSettle();
      });
      // 第二輪的提問捲出了畫面上方（停在頁頂的那一份不算）。
      final asked = find.descendant(of: find.byType(CustomScrollView), matching: find.text('跑一下测试，看看哪里有问题'));
      expect(asked.hitTestable(), findsNothing);
      await tester.tap(label('回到这一轮的提问').last);
      await tester.pumpAndSettle();
      expect(asked.hitTestable(), findsOneWidget);
    });

    testWidgets('輸出速度只寫在用量小框裡；沒有改檔案、沒跑測試的一輪仍有「交付」，窄的時候折行、按鈕留在右邊', (tester) async {
      await desktop(tester);
      final events = [
        UserEvent(uuid: 'u1', at: at(3, 20), text: '看一下'),
        AssistantEvent(uuid: 'a1', at: at(3, 21), text: '好的。'),
        TurnEvent(at: at(3, 21, 5), ms: 4000, cost: 0.02, tps: 42.4),
      ];
      for (final width in [1008.0, 470.0]) {
        await withClock(Clock.fixed(today), () async {
          await tester.pumpWidget(wrap(deskChat(events, width: width), Brightness.light));
          await tester.pumpAndSettle();
        });
        expect(find.text('42 tok/s'), findsNothing);
        expect(label('这一轮的交付卡：测试未验证'), findsOneWidget);
        // 問答的一輪不寫「未运行测试」。
        expect(find.text('未运行测试'), findsNothing);
        expect(tester.takeException(), isNull);
      }
      await withClock(Clock.fixed(today), () async {
        await tester.tap(find.bySemanticsLabel(RegExp('^这一轮的用量')));
        await tester.pumpAndSettle();
      });
      expect(find.textContaining('42 tok/s'), findsOneWidget);
    });
  });

  for (final brightness in lightOnly) {
    testWidgets('電腦的收尾列（${brightness.name}）', (tester) async {
      await desktop(tester);
      await withClock(Clock.fixed(today), () async {
        await tester.pumpWidget(
          wrap(deskChat([...round('1', from: at(3, 20)), ...round('2', from: at(3, 25), closed: false)]), brightness),
        );
        await tester.pumpAndSettle();
      });
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/turn_footer_desk_${brightness.name}.png'));
    });
  }

  testWidgets('電腦上滑過按鈕：淡灰底、圖示變深', (tester) async {
    await desktop(tester);
    await withClock(Clock.fixed(today), () async {
      await tester.pumpWidget(wrap(deskChat(round('1', from: at(3, 20))), Brightness.light));
      await tester.pumpAndSettle();
    });
    const c = TapColors.light;
    Color? icon() =>
        tester.widget<TapIconView>(find.descendant(of: label('回到这一轮的提问'), matching: find.byType(TapIconView))).color;
    expect(icon(), c.mutedFg);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(label('回到这一轮的提问')));
    await tester.pump();
    expect(icon(), c.fg);
    await mouse.removePointer();
  });

  testWidgets('手機端跨日時間戳、高額花費、長耗時與「查看改动」並存時，與右側四顆操作按鈕保持同一行', (tester) async {
    final prevDay = DateTime(2026, 11, 13, 23, 35).millisecondsSinceEpoch;
    const suites = ['npm test', 'cargo test', 'flutter test', 'pytest'];
    final events = <TranscriptEvent>[
      UserEvent(uuid: 'u1', at: prevDay - 6720000, text: '完成三批性能优化并跑全量验证'),
      for (var i = 0; i < 15; i++) ...[
        ToolEvent(uuid: 'e$i', at: prevDay - 6000000 + i * 100, id: 'edit$i', name: 'Edit', summary: 'lib/f$i.dart'),
        ResultEvent(
          uuid: 'er$i',
          at: prevDay - 6000000 + i * 100 + 50,
          id: 'edit$i',
          ok: true,
          text: 'ok',
          added: i == 0 ? 376 : 0,
          removed: i == 0 ? 198 : 0,
        ),
      ],
      for (var s = 0; s < suites.length; s++) ...[
        ToolEvent(uuid: 'b$s', at: prevDay - 300000 + s * 1000, id: 'run$s', name: 'Bash', summary: suites[s]),
        ResultEvent(
          uuid: 'br$s',
          at: prevDay - 300000 + s * 1000 + 500,
          id: 'run$s',
          ok: s >= 2,
          text: s >= 2 ? 'ok' : 'error',
        ),
      ],
      AssistantEvent(uuid: 'a1', at: prevDay - 1000, text: '公开源码审计与回归验证已完成，原有未暂存文件保持原状。', model: 'claude-opus-5-5'),
      TurnEvent(at: prevDay, ms: 6720000, cost: 17.08),
    ];

    for (final width in [390.0, 402.0]) {
      tester.view.physicalSize = Size(width * 3, 874 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);

      await withClock(Clock.fixed(today), () async {
        await tester.pumpWidget(wrap(phoneChat(events), Brightness.light));
        await tester.pumpAndSettle();
      });

      final footer = find.byType(TrailingWrap);
      final costRect = tester.getRect(find.descendant(of: footer, matching: find.text(r'$17.08')));
      final durRect = tester.getRect(find.descendant(of: footer, matching: find.text('1h 52m')));
      final timeRect = tester.getRect(find.descendant(of: footer, matching: find.text('11/13 23:35')));
      final changesRect = tester.getRect(label('这一轮新增 376 行、删除 198 行，查看改动'));
      final copyRect = tester.getRect(label('复制这一轮的回复'));
      final imageRect = tester.getRect(label('把这一轮复制为图片…'));
      final resultRect = tester.getRect(label('这一轮的交付卡：测试未通过'));
      final moreRect = tester.getRect(label('更多操作：回到提问、从这里分叉、回到这一轮之前'));

      // 花費、耗時、跨日完成時刻、「查看改动」與右側四顆按鈕均在同一水平行，且互不重疊、保持 42px 觸控高度。
      for (final rect in [durRect, timeRect, changesRect, copyRect, imageRect, resultRect, moreRect]) {
        expect(rect.center.dy, closeTo(costRect.center.dy, 2), reason: 'width=$width rect=$rect');
      }
      expect(changesRect.right, lessThanOrEqualTo(copyRect.left + 0.5), reason: 'width=$width');
      for (final rect in [changesRect, copyRect, imageRect, resultRect, moreRect]) {
        expect(rect.height, greaterThanOrEqualTo(42), reason: 'width=$width');
      }
      final replyLeft = tester.getRect(find.textContaining('公开源码审计与回归验证已完成', findRichText: true).first).left;
      expect(costRect.left, closeTo(replyLeft, 0.5), reason: 'width=$width');
    }
  });
}
