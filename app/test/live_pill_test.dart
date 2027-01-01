// 工作膠囊固定內容與用時顯示測試：
// - 捲到最下面與往上翻閱時膠囊文字與寬度完全相同，不寫「工作中」與目前動作（目前動作只在對話最後一行）；
// - 覆蓋一般工作、等待子代理（「等待中」）、壓縮上下文（「压缩中」）三種狀態與跨分頁標示（「对话」「团队动态」）；
// - 第 0 秒即顯示 `0s`，取不到開始時間（since == null）時不顯示用時亦不留空位；
// - 等寬數字使秒數跳動時寬度不抖動，僅在位數增加（9s → 10s、59s → 1m 0s）時變寬；
// - 與對話最後一行的 TraceElapsed 在同一毫秒同步跳秒、數字完全一致；
// - 窄寬度放不下時用時與分頁標示完整顯示，模型名稱以省略號截斷而不被移除；
// - 讀屏標籤保留「工作中」（或「等待中」「压缩中」），不包含每秒變動的用時。
import 'package:clock/clock.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart' show Conversation, LivePill;
import 'package:tap_code/pages/session/turn_trace.dart' show TraceElapsed, TraceHead, TracePanel;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/jump_button.dart' show JumpButton;

import 'conversation_test.dart' show Fixed;
import 'flutter_test_config.dart' show testSans;
import 'login_test.dart' show phone, wrap;

List<TranscriptEvent> _workingConversationEvents(int nowMs) {
  final list = <TranscriptEvent>[];
  for (var i = 1; i <= 12; i++) {
    final t = nowMs - (14 - i) * 60000;
    list.add(UserEvent(uuid: 'u$i', at: t, text: '第 $i 轮提问'));
    list.add(
      AssistantEvent(
        uuid: 'a$i',
        at: t + 1000,
        text: List.filled(4, '第 $i 轮较长的说明正文，确保对话可以向上滚动并出现回到最新按钮。').join('\n'),
        model: 'claude-opus-5-6',
      ),
    );
    list.add(TurnEvent(at: t + 2000, ms: 1500));
  }
  list.add(StatusEvent(CliStatus(model: 'claude-opus-5-6', effort: 'high', speed: 'fast')));
  list.add(UserEvent(uuid: 'u-live', at: nowMs - 12000, text: '执行本轮检查'));
  list.add(
    ToolEvent(
      uuid: 'tool-live',
      at: nowMs - 11000,
      id: 'call-1',
      name: 'Bash',
      summary: 'cargo test --workspace',
      description: '运行工作区测试',
    ),
  );
  return list;
}

void main() {
  testWidgets('捲到最下面與往上翻內容相同：不寫「工作中」與目前動作，工作／等待／壓縮三種狀態與跨分頁一致', (tester) async {
    await phone(tester);
    // 注意：因為 test_all 會偵測 DateTime.now，這裡固定使用常數基準時間並搭配 tester 的虛擬時鐘。
    const baseNow = 1_760_000_000_000;
    await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(baseNow)), () async {
      Widget buildChat({(int agents, int? workflows)? waiting, bool compacting = false, String? elsewhere}) => wrap(
        Conversation(
          agent: 'claude',
          feed: Fixed(_workingConversationEvents(baseNow)),
          running: true,
          live: true,
          pending: false,
          waiting: waiting == null ? null : (agents: waiting.$1, workflows: waiting.$2),
          compacting: compacting,
          liveElsewhereLabel: elsewhere,
          onMissing: (_) {},
        ),
        Brightness.light,
      );

      // 1) 一般工作態：底部與往上翻閱時膠囊內容與寬度完全一致
      await tester.pumpWidget(buildChat());
      await tester.pump(const Duration(milliseconds: 200));

      final pill = find.byType(LivePill);
      expect(pill, findsOneWidget);
      // 目前動作只在對話步驟區（展開的 TracePanel 與頂部 TraceHead 摘要），不在膠囊裡；膠囊也不寫「工作中」。
      expect(
        find.descendant(of: find.byType(TraceHead).first, matching: find.textContaining('运行 1', findRichText: true)),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(TracePanel).first,
          matching: find.textContaining('运行工作区测试', findRichText: true),
        ),
        findsOneWidget,
      );
      expect(find.descendant(of: pill, matching: find.textContaining('运行工作区测试', findRichText: true)), findsNothing);
      expect(find.descendant(of: pill, matching: find.text('工作中')), findsNothing);
      expect(find.descendant(of: pill, matching: find.textContaining('Opus 5.6', findRichText: true)), findsWidgets);
      expect(find.descendant(of: pill, matching: find.text('12s')), findsWidgets);

      final bottomSize = tester.getSize(pill);

      // 向上翻閱讓「回到最新」出現
      await tester.drag(find.byType(CustomScrollView).first, const Offset(0, 600));
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.widget<JumpButton>(find.byType(JumpButton)).shown, isTrue);

      expect(find.descendant(of: pill, matching: find.textContaining('运行工作区测试', findRichText: true)), findsNothing);
      expect(find.descendant(of: pill, matching: find.text('工作中')), findsNothing);
      expect(find.descendant(of: pill, matching: find.text('12s')), findsWidgets);
      expect(tester.getSize(pill), bottomSize);

      // 2) 停下來等待子代理：多寫「等待中」，用時照寫，不隨捲動改變
      await tester.pumpWidget(buildChat(waiting: (2, null)));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.descendant(of: pill, matching: find.text('等待中')), findsWidgets);
      expect(find.descendant(of: pill, matching: find.text('12s')), findsWidgets);

      // 3) 壓縮上下文：多寫「压缩中」，用時照寫；跨分頁標示「团队动态」保留且前方內容相同
      await tester.pumpWidget(buildChat(compacting: true, elsewhere: '团队动态'));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.descendant(of: pill, matching: find.text('压缩中')), findsWidgets);
      expect(find.descendant(of: pill, matching: find.text('12s')), findsWidgets);
      expect(find.descendant(of: pill, matching: find.text('团队动态')), findsWidgets);

      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('第 0 秒就有用時、沒有開始時間時不寫也不留空位；秒數跳動不抖動、位數增加才變寬', (tester) async {
    const startMs = 1_760_000_100_000;
    Widget pillBox({int? since}) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans),
      home: TapThemeScope(
        brightness: Brightness.light,
        child: Center(
          child: LivePill(agent: 'claude', model: 'Opus 5.6', effort: '高', since: since, onTap: () {}),
        ),
      ),
    );

    // 1) 沒有開始時間（since: null）：不寫用時，且寬度嚴格小於帶 `0s` 的膠囊（不留空位）
    await tester.pumpWidget(pillBox());
    expect(find.text('0s'), findsNothing);
    final noTimeWidth = tester.getSize(find.byType(LivePill)).width;

    // 2) 第 0 秒（剛開始 0ms 與 300ms）即顯示 `0s`，且從 0s 到 9s 寬度一像素不抖動
    var currentMs = startMs;
    await withClock(Clock(() => DateTime.fromMillisecondsSinceEpoch(currentMs)), () async {
      await tester.pumpWidget(pillBox(since: startMs));
      expect(find.text('0s'), findsWidgets);
      final w0 = tester.getSize(find.byType(LivePill)).width;
      expect(w0, greaterThan(noTimeWidth + 16), reason: '無開始時間時不可預留用時空位');

      // 300ms 仍顯示整秒 0s，不出現小數秒 0.3s
      currentMs = startMs + 300;
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('0s'), findsWidgets);
      expect(tester.getSize(find.byType(LivePill)).width, closeTo(w0, 0.01));

      // 1s..9s 等寬數字：每一秒寬度完全不抖動
      for (var sec = 1; sec <= 9; sec++) {
        final step = (startMs + sec * 1000) - currentMs;
        currentMs += step;
        await tester.pump(Duration(milliseconds: step));
        expect(find.text('${sec}s'), findsWidgets);
        expect(tester.getSize(find.byType(LivePill)).width, closeTo(w0, 0.01), reason: '${sec}s 寬度應與 0s 完全相同');
      }

      // 9s -> 10s 位數增加才變寬；10s..59s 維持同寬
      currentMs = startMs + 10000;
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('10s'), findsWidgets);
      final w10 = tester.getSize(find.byType(LivePill)).width;
      expect(w10, greaterThan(w0 + 3));

      for (final sec in [11, 28, 47, 59]) {
        final step = (startMs + sec * 1000) - currentMs;
        currentMs += step;
        await tester.pump(Duration(milliseconds: step));
        expect(find.text('${sec}s'), findsWidgets);
        expect(tester.getSize(find.byType(LivePill)).width, closeTo(w10, 0.01), reason: '${sec}s 寬度應與 10s 相同');
      }

      // 59s -> 1m 0s 位數增加再變寬
      currentMs = startMs + 60000;
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('1m 0s'), findsWidgets);
      final w60 = tester.getSize(find.byType(LivePill)).width;
      expect(w60, greaterThan(w10 + 8));

      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('膠囊與對話最後一行的用時在同一毫秒同步跳秒且數字完全相同', (tester) async {
    const sinceMs = 1_760_000_200_000;
    var currentMs = sinceMs + 150;
    var showTrace = false;

    await withClock(Clock(() => DateTime.fromMillisecondsSinceEpoch(currentMs)), () async {
      Widget stage() => MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        home: TapThemeScope(
          brightness: Brightness.light,
          child: Column(
            children: [
              LivePill(agent: 'claude', model: 'Opus 5.6', since: sinceMs, onTap: () {}),
              if (showTrace)
                TraceElapsed(
                  since: sinceMs,
                  builder: (context, text) => Text(text, key: const ValueKey('last-line-time')),
                ),
            ],
          ),
        ),
      );

      // 膠囊在 +150ms 先掛載，對話最後一行在 +680ms 才掛載（兩者掛載相位相差 530ms）。
      await tester.pumpWidget(stage());
      expect(find.descendant(of: find.byType(LivePill), matching: find.text('0s')), findsWidgets);

      currentMs = sinceMs + 680;
      showTrace = true;
      await tester.pumpWidget(stage());
      await tester.pump(const Duration(milliseconds: 530));
      expect(find.byKey(const ValueKey('last-line-time')), findsNothing);

      // 推進到 +999ms（還沒滿 1 秒）：膠囊仍是 0s。
      currentMs = sinceMs + 999;
      await tester.pump(const Duration(milliseconds: 319));
      expect(find.descendant(of: find.byType(LivePill), matching: find.text('0s')), findsWidgets);
      expect(find.byKey(const ValueKey('last-line-time')), findsNothing);

      // 推進 1ms 到達 +1000ms 整秒邊界：兩者在同一毫秒一起變成 1s！
      currentMs = sinceMs + 1000;
      await tester.pump(const Duration(milliseconds: 1));
      expect(find.descendant(of: find.byType(LivePill), matching: find.text('1s')), findsWidgets);
      expect(tester.widget<Text>(find.byKey(const ValueKey('last-line-time'))).data, '1s');

      // 半秒後（+1600ms）即使畫面因流式輸出重建，兩者仍保持 1s，不提前四捨五入跳成 2s。
      currentMs = sinceMs + 1600;
      await tester.pumpWidget(stage());
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.descendant(of: find.byType(LivePill), matching: find.text('1s')), findsWidgets);
      expect(tester.widget<Text>(find.byKey(const ValueKey('last-line-time'))).data, '1s');

      // 到達 +2000ms 整秒邊界：兩者再次在同一毫秒一起跳成 2s！
      currentMs = sinceMs + 2000;
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.descendant(of: find.byType(LivePill), matching: find.text('2s')), findsWidgets);
      expect(tester.widget<Text>(find.byKey(const ValueKey('last-line-time'))).data, '2s');

      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('窄寬度截斷與讀屏標籤：放不下時模型省略號截斷、用時與分頁標示完整；讀屏保留「工作中」且不含用時', (tester) async {
    const sinceMs = 1_760_000_300_000;
    var currentMs = sinceMs + 12000;

    await withClock(Clock(() => DateTime.fromMillisecondsSinceEpoch(currentMs)), () async {
      final semHandle = tester.ensureSemantics();
      try {
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: ThemeData(fontFamily: testSans),
            home: TapThemeScope(
              brightness: Brightness.light,
              child: Center(
                child: LivePill(
                  agent: 'claude',
                  model: 'Claude Opus 5.6 Extended',
                  effort: '超高',
                  fast: true,
                  since: sinceMs,
                  elsewhereLabel: '团队动态',
                  maxWidth: 220,
                  onTap: () {},
                ),
              ),
            ),
          ),
        );

        final pill = find.byType(LivePill);
        expect(tester.takeException(), isNull);
        final pillRect = tester.getRect(pill);

        // 用時與分頁標示完整顯示且不超出膠囊右緣
        final timeFinder = find.descendant(of: pill, matching: find.text('12s'));
        final tabFinder = find.descendant(of: pill, matching: find.text('团队动态'));
        expect(timeFinder, findsAtLeastNWidgets(1));
        expect(tabFinder, findsAtLeastNWidgets(1));
        expect(tester.getRect(tabFinder.first).right, lessThanOrEqualTo(pillRect.right));

        // 模型名稱仍在膠囊裡（不整個拿掉），並由 RenderParagraph 以省略號截斷
        final modelRich = find.descendant(
          of: pill,
          matching: find.byWidgetPredicate(
            (w) => w is RichText && w.text.toPlainText().contains('Claude Opus 5.6 Extended'),
          ),
        );
        expect(modelRich, findsAtLeastNWidgets(1));
        final modelPara = tester.renderObject<RenderParagraph>(modelRich.first);
        expect(modelPara.didExceedMaxLines, isTrue, reason: '窄寬度下模型名稱應以省略號截斷而非整段移除');

        // 讀屏標籤：保留「工作中」、完整模型名與分頁標示，不含 `12s`，且跳到 `13s` 後讀屏標籤一字不變
        final semFinder = find.descendant(
          of: pill,
          matching: find.byWidgetPredicate((w) => w is Semantics && w.properties.liveRegion == true),
        );
        final labelAt12s = tester.getSemantics(semFinder).label;
        expect(labelAt12s, contains('查看团队动态中的当前进展'));
        expect(labelAt12s, contains('Claude Opus 5.6 Extended 超高 Fast'));
        expect(labelAt12s, contains('工作中'));
        expect(labelAt12s, isNot(contains('12s')));

        currentMs = sinceMs + 13000;
        await tester.pump(const Duration(seconds: 1));
        expect(find.descendant(of: pill, matching: find.text('13s')), findsAtLeastNWidgets(1));
        expect(tester.getSemantics(semFinder).label, labelAt12s);
      } finally {
        semHandle.dispose();
      }
      await tester.pumpWidget(const SizedBox());
    });
  });
}
