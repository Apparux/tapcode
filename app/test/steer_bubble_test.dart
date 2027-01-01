// ⚡ 插入当前回合之後對話裡的樣子（對應網頁端 Conversation.tsx 的 pendingInserts、lateInserts 與 ChatItem）：
// - 送進 CLI、還沒出現在紀錄裡的：對話最後面（等你的卡片上面）一個淡的氣泡（0.6）、最多 6 行，底下寫它走到哪裡：這一步的
//   工具還在跑「插入当前回合 · 这一步做完就插入」，CLI 在寫回覆「… · 正在写回复，写完还没插入就作为新的一轮发送」，
//   不在工作「… · 正在送出」。
// - 插入前這一輪就結束了、改成新的一輪送出的那則：底下淡淡地註明「插入前这一轮已经结束，作为新的一轮发送」。
// - 中途插入的訊息（排隊插入的，或 SDK 在工具結果後面送進來的一般訊息）都標「插入当前回合」（網頁端 ChatItem 的 inserted；
//   以前 App 只看 queued）。
// 截圖：手機 402×874、電腦 1280×860（同 edit_step_test 的排法），1 倍；工作中的膠囊跟著真的時間，那一輪放到以後。
import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/steer.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/logic/view_prefs.dart' show chatColumn;
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/turn_trace.dart' show TracePanel;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart' show ChatColumn;

import 'conversation_test.dart' show Fixed, traceHead;
import 'golden_tones.dart';
import 'login_test.dart' show wrap;

/// 一輪慢的：你的訊息、一步（[open] 時還在跑，沒有結果）。時間放到以後，工作中的膠囊不寫用時。
List<TranscriptEvent> slowRound({bool open = false}) {
  final at = DateTime(2100).millisecondsSinceEpoch;
  return [
    UserEvent(uuid: 'u1', at: at, text: '慢慢整理一遍依赖'),
    ToolEvent(uuid: 't1', at: at + 500, id: 'ls', name: 'Bash', summary: 'npm ls', description: '列出依赖'),
    if (!open) ResultEvent(uuid: 'r1', at: at + 1500, id: 'ls', ok: true, text: 'web-app@0.1.0'),
  ];
}

Widget _chat(
  List<TranscriptEvent> events, {
  bool live = true,
  List<PendingSteer> pending = const [],
  Set<String> late = const {},
  bool desktop = false,
}) => Builder(
  builder: (context) {
    final conversation = Conversation(
      feed: Fixed(events),
      agent: 'claude',
      live: live,
      onMissing: (_) {},
      pendingInserts: pending,
      lateInserts: late,
    );
    if (!desktop) return ColoredBox(color: TapTheme.colorsOf(context).bg, child: conversation);
    return UiScale(
      touch: false,
      child: ColoredBox(
        color: TapTheme.colorsOf(context).bg,
        child: Padding(
          padding: EdgeInsets.fromLTRB(272 * desktopPx, 46 * desktopPx, 0, 172.8 * desktopPx),
          child: ChatColumn(
            width: chatColumn(1008 * desktopPx, 'full', px: desktopPx),
            child: conversation,
          ),
        ),
      ),
    );
  },
);

void _size(WidgetTester tester, {required bool desktop}) {
  tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(402, 874);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// 淡入（200ms）走完，工作中的膠囊照樣在轉（不能等到靜止）。
Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  final steer = pendingSteer('also check the logs', const []);

  testWidgets('待插入的氣泡畫在對話最後面，底下照 CLI 現在在做什麼寫它走到哪裡；出現時淡入', (tester) async {
    _size(tester, desktop: false);
    await tester.pumpWidget(wrap(_chat(slowRound(open: true), pending: [steer]), Brightness.light));
    await tester.pump();
    // 剛畫上：淡入的開頭。
    final fade = find.ancestor(of: find.text('also check the logs'), matching: find.byType(FadeTransition)).first;
    expect(tester.widget<FadeTransition>(fade).opacity.value, lessThan(0.5));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.widget<FadeTransition>(fade).opacity.value, 1);
    expect(find.text('插入当前回合 · 这一步做完就插入'), findsOneWidget);
    // 氣泡淡一點（0.6），在最後一項（那一步）下面。
    final bubble = find.ancestor(of: find.text('also check the logs'), matching: find.byType(Opacity)).first;
    expect(tester.widget<Opacity>(bubble).opacity, 0.6);
    expect(tester.getRect(find.text('also check the logs')).top, greaterThan(tester.getRect(traceHead('运行 1')).bottom));
    expect(
      tester.getRect(find.text('also check the logs')).top,
      greaterThan(tester.getRect(find.byType(TracePanel)).bottom),
    );

    await tester.pumpWidget(wrap(_chat(slowRound(), pending: [steer]), Brightness.light));
    await _settle(tester);
    expect(find.text('插入当前回合 · 正在写回复，写完还没插入就作为新的一轮发送'), findsOneWidget);
    await tester.pumpWidget(wrap(_chat(slowRound(), live: false, pending: [steer]), Brightness.light));
    await _settle(tester);
    expect(find.text('插入当前回合 · 正在送出'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('好幾則照送出的順序排，長的收成 6 行、可以展開；不算進對話內搜尋的那一則氣泡', (tester) async {
    _size(tester, desktop: false);
    final long = pendingSteer(List.generate(8, (index) => '第 ${index + 1} 行').join('\n'), const []);
    await tester.pumpWidget(wrap(_chat(slowRound(open: true), pending: [steer, long]), Brightness.light));
    await _settle(tester);
    expect(find.text('插入当前回合 · 这一步做完就插入'), findsNWidgets(2));
    final first = tester.getRect(find.text('also check the logs'));
    final second = tester.getRect(find.textContaining('第 1 行'));
    expect(second.top, greaterThan(first.bottom));
    expect(find.text('展开'), findsOneWidget);
    final text = tester.widget<Text>(find.textContaining('第 1 行'));
    expect(text.maxLines, 6);
    await tester.tap(find.text('展开'));
    await _settle(tester);
    expect(tester.widget<Text>(find.textContaining('第 1 行')).maxLines, isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('插入前這一輪就結束了、改成新的一輪送出的：底下淡淡地註明；中途插入的（SDK 送進來的也算）標「插入当前回合」', (tester) async {
    _size(tester, desktop: false);
    final events = [
      UserEvent(uuid: 'u1', at: 1000, text: '慢慢整理一遍依赖'),
      ToolEvent(uuid: 't1', at: 1500, id: 'ls', name: 'Bash', summary: 'npm ls'),
      ResultEvent(uuid: 'r1', at: 2000, id: 'ls', ok: true, text: 'ok'),
      // SDK 在工具結果後面直接送進來的一般訊息（沒有 queued）：照樣是中途插入的。
      UserEvent(uuid: 'u2', at: 2100, text: '顺便看一下 README'),
      AssistantEvent(uuid: 'a1', at: 3000, text: '做完了'),
      TurnEvent(at: 3100, ms: 2100),
      UserEvent(uuid: 'u3', at: 3200, text: 'also check the logs'),
      AssistantEvent(uuid: 'a2', at: 3800, text: '收到：also check the logs'),
      TurnEvent(at: 3900, ms: 700),
    ];
    final timeline = buildTimeline(events);
    final late = timeline.items.whereType<UserItem>().firstWhere((item) => item.text == 'also check the logs').key;
    await tester.pumpWidget(wrap(_chat(events, live: false, late: {late}), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.text('插入前这一轮已经结束，作为新的一轮发送'), findsOneWidget);
    expect(find.text('插入当前回合'), findsOneWidget);
    expect(
      tester.getRect(find.text('插入前这一轮已经结束，作为新的一轮发送')).top,
      greaterThan(tester.getRect(find.text('also check the logs')).bottom),
    );
  });

  testWidgets('CLI 空閒直接送出立即顯示「已发送」淡化氣泡，紀錄出現後換成正式一則且不標遲到', (tester) async {
    _size(tester, desktop: false);
    final sent = pendingSteer('马上帮我看一下日志', const [], kind: PendingSendKind.sent);
    await tester.pumpWidget(wrap(_chat(slowRound(open: false), live: false, pending: [sent]), Brightness.light));
    await _settle(tester);

    expect(find.text('马上帮我看一下日志'), findsOneWidget);
    expect(find.text('已发送'), findsOneWidget);
    expect(find.textContaining('排队中'), findsNothing);

    // 氣泡為淡化狀態（0.6 透明度）。
    final sentOpacity = tester.widget<Opacity>(
      find.ancestor(of: find.text('马上帮我看一下日志'), matching: find.byType(Opacity)).first,
    );
    expect(sentOpacity.opacity, 0.6);

    // 紀錄出現後待落地清單清空，換成正式氣泡（不再顯示「已发送」與淡化）。
    final landedEvents = [
      ...slowRound(open: false),
      UserEvent(uuid: 'u-landed', at: DateTime(2100).millisecondsSinceEpoch + 3000, text: '马上帮我看一下日志'),
    ];
    await tester.pumpWidget(wrap(_chat(landedEvents, live: false, pending: const []), Brightness.light));
    await _settle(tester);
    expect(find.text('马上帮我看一下日志'), findsOneWidget);
    expect(find.text('已发送'), findsNothing);
    expect(find.text('插入前这一轮已经结束，作为新的一轮发送'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  for (final desktop in [false, true]) {
    for (final brightness in lightOnly) {
      final name = '${desktop ? 'desktop' : 'phone'}_${brightness.name}';
      testWidgets('截圖：待插入的氣泡（$name）', (tester) async {
        _size(tester, desktop: desktop);
        await tester.pumpWidget(wrap(_chat(slowRound(), pending: [steer], desktop: desktop), brightness));
        await _settle(tester);
        await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/steer_pending_$name.png'));
        await tester.pumpWidget(const SizedBox());
      });
      testWidgets('截圖：改成新的一輪送出的那則（$name）', (tester) async {
        _size(tester, desktop: desktop);
        // 收尾列今天只寫時:分：時刻固定在這一天中午，那一輪 11:20 開始（本地時間，跟時區無關）。
        final start = DateTime(2026, 11, 14, 11, 20).millisecondsSinceEpoch;
        final events = [
          UserEvent(uuid: 'u1', at: start, text: '慢慢整理一遍依赖'),
          AssistantEvent(uuid: 'a1', at: start + 15000, text: '做完了：慢慢整理一遍依赖'),
          TurnEvent(at: start + 15100, ms: 15100),
          UserEvent(uuid: 'u2', at: start + 15200, text: 'also check the logs'),
          AssistantEvent(uuid: 'a2', at: start + 15800, text: '收到：also check the logs'),
          TurnEvent(at: start + 15900, ms: 700),
        ];
        final late = buildTimeline(events).items.whereType<UserItem>().last.key;
        await withClock(Clock.fixed(DateTime(2026, 11, 14, 12)), () async {
          await tester.pumpWidget(wrap(_chat(events, live: false, late: {late}, desktop: desktop), brightness));
          await tester.pumpAndSettle();
        });
        await expectLater(find.byType(Conversation), matchesGoldenFile('goldens/steer_late_$name.png'));
      });
    }
  }
}
