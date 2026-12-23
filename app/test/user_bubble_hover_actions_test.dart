// 使用者訊息氣泡操作列（复制、编辑重发）互動與防跳動測試：
// 1. 電腦模式下，滑鼠移入氣泡後沿直線或斜線移至「复制」「编辑重发」按鈕，全程不消失且真實座標點擊命中；
// 2. 點擊「复制」寫入剪貼簿並切為「已复制」，點擊「编辑重发」觸發 onEditPrompt；
// 3. 懸停出現與收起前後，氣泡下方下一則回覆的縱向位置完全不變（0px 位移）；
// 4. 短氣泡（寬度小於按鈕列）同樣可移至按鈕並點擊；
// 5. 手機／觸控模式維持點擊氣泡切換展開與收起。
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/logic/transcript.dart' show TranscriptEvent;
import 'package:tap_code/pages/session/conversation.dart' show Conversation;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/float_portal.dart' show FloatHost;
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart' show ChatColumn;

import 'conversation_test.dart' show Fixed;
import 'flutter_test_config.dart' show testSans;
import 'test_now.dart' show testNow;

Widget _host({required Widget child, required bool touch, Brightness brightness = Brightness.light}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, inner) => UiScale(
    touch: touch,
    child: TapThemeScope(
      brightness: brightness,
      child: FloatHost(child: inner!),
    ),
  ),
  home: Scaffold(body: ChatColumn(width: 760, child: child)),
);

void main() {
  String? copiedText;

  setUp(() {
    copiedText = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copiedText = (call.arguments as Map?)?['text'] as String?;
        }
        return null;
      },
    );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );
  });

  testWidgets('电脑模式：滑鼠从气泡移到「复制」「编辑重发」全程不消失且可点击，下方回复位置不变', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    const promptText = '请检查登录页样式与键盘快捷键，确保长短文本都没有遮挡';
    const replyText = '好的，正在检查登录页样式与键盘快捷键。';
    final edited = <String>[];

    final feed = Fixed([
      TranscriptEvent.fromJson({'kind': 'user', 'uuid': 'u1', 'at': testNow - 20000, 'text': promptText})!,
      TranscriptEvent.fromJson({'kind': 'assistant', 'uuid': 'a1', 'at': testNow - 19000, 'text': replyText})!,
    ]);

    await tester.pumpWidget(
      _host(
        touch: false,
        child: Conversation(
          feed: feed,
          agent: 'claude',
          live: false,
          running: false,
          onMissing: (_) {},
          onEditPrompt: edited.add,
          reply: (text, _) => Text(text),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    final replyFinder = find.text(replyText);
    final bubbleFinder = find.text(promptText);
    expect(replyFinder, findsOneWidget);
    expect(bubbleFinder, findsOneWidget);
    expect(find.text('复制'), findsNothing);
    expect(find.text('编辑重发'), findsNothing);

    final replyTopBefore = tester.getTopLeft(replyFinder).dy;

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(10, 10));
    addTearDown(mouse.removePointer);

    // 1) 移入氣泡中偏左位置：操作列浮出，且下方回覆位置完全不變。
    final bubbleRect = tester.getRect(bubbleFinder);
    await mouse.moveTo(Offset(bubbleRect.left + 20, bubbleRect.center.dy));
    await tester.pump();

    expect(find.text('复制'), findsOneWidget);
    expect(find.text('编辑重发'), findsOneWidget);
    expect(tester.getTopLeft(replyFinder).dy, replyTopBefore);

    // 2) 從氣泡偏左下經縫隙一步一步移向「复制」按鈕：全程不中斷懸停。
    final copyCenter = tester.getCenter(find.text('复制'));
    final start = Offset(bubbleRect.left + 20, bubbleRect.bottom);
    for (var step = 1; step <= 8; step++) {
      final t = step / 8;
      await mouse.moveTo(Offset.lerp(start, copyCenter, t)!);
      await tester.pump();
      expect(find.text('复制'), findsOneWidget, reason: '第 $step 步滑鼠移動途中按鈕不應消失');
      expect(find.text('编辑重发'), findsOneWidget, reason: '第 $step 步滑鼠移動途中按鈕不應消失');
    }

    // 3) 以真實座標點擊「复制」：應命中並切換為「已复制」、寫入剪貼簿。
    await tester.tapAt(copyCenter);
    await tester.pump();
    expect(copiedText, promptText);
    expect(find.text('已复制'), findsOneWidget);
    expect(tester.getTopLeft(replyFinder).dy, replyTopBefore);

    // 4) 橫移至「编辑重发」並以真實座標點擊：應觸發 onEditPrompt。
    final editCenter = tester.getCenter(find.text('编辑重发'));
    await mouse.moveTo(editCenter);
    await tester.pump();
    expect(find.text('编辑重发'), findsOneWidget);
    await tester.tapAt(editCenter);
    await tester.pump();
    expect(edited, [promptText]);

    // 5) 移開滑鼠並等 1.5 秒「已复制」還原：操作列消失，下方回覆位置仍不變。
    await mouse.moveTo(const Offset(10, 10));
    await tester.pump(const Duration(milliseconds: 1600));
    expect(find.text('复制'), findsNothing);
    expect(find.text('已复制'), findsNothing);
    expect(find.text('编辑重发'), findsNothing);
    expect(tester.getTopLeft(replyFinder).dy, replyTopBefore);
  });

  testWidgets('电脑模式短气泡（气泡窄于按钮列）：移到左侧按钮仍不消失且可点击，下方回复不跳动', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    const shortPrompt = '嗨';
    const replyText = '你好，请问需要处理什么？';
    final edited = <String>[];

    final feed = Fixed([
      TranscriptEvent.fromJson({'kind': 'user', 'uuid': 'u1', 'at': testNow - 20000, 'text': shortPrompt})!,
      TranscriptEvent.fromJson({'kind': 'assistant', 'uuid': 'a1', 'at': testNow - 19000, 'text': replyText})!,
    ]);

    await tester.pumpWidget(
      _host(
        touch: false,
        brightness: Brightness.dark,
        child: Conversation(
          feed: feed,
          agent: 'claude',
          live: false,
          running: false,
          onMissing: (_) {},
          onEditPrompt: edited.add,
          reply: (text, _) => Text(text),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    final replyTopBefore = tester.getTopLeft(find.text(replyText)).dy;
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(10, 10));
    addTearDown(mouse.removePointer);

    await mouse.moveTo(tester.getCenter(find.text(shortPrompt)));
    await tester.pump();
    expect(find.text('复制'), findsOneWidget);
    expect(find.text('编辑重发'), findsOneWidget);
    expect(tester.getTopLeft(find.text(replyText)).dy, replyTopBefore);

    final copyCenter = tester.getCenter(find.text('复制'));
    await mouse.moveTo(copyCenter);
    await tester.pump();
    await tester.tapAt(copyCenter);
    await tester.pump();
    expect(copiedText, shortPrompt);
    expect(find.text('已复制'), findsOneWidget);

    final editCenter = tester.getCenter(find.text('编辑重发'));
    await mouse.moveTo(editCenter);
    await tester.pump();
    await tester.tapAt(editCenter);
    await tester.pump();
    expect(edited, [shortPrompt]);

    await mouse.moveTo(const Offset(10, 10));
    await tester.pump(const Duration(milliseconds: 1600));
    expect(find.text('编辑重发'), findsNothing);
    expect(tester.getTopLeft(find.text(replyText)).dy, replyTopBefore);
  });

  testWidgets('手机与触控模式：点击气泡切换「复制」「编辑重发」显示与收起，行为不变', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    const promptText = '手机端测试提问';
    const replyText = '手机端回复内容。';
    final edited = <String>[];

    final feed = Fixed([
      TranscriptEvent.fromJson({'kind': 'user', 'uuid': 'u1', 'at': testNow - 20000, 'text': promptText})!,
      TranscriptEvent.fromJson({'kind': 'assistant', 'uuid': 'a1', 'at': testNow - 19000, 'text': replyText})!,
    ]);

    await tester.pumpWidget(
      _host(
        touch: true,
        child: Conversation(
          feed: feed,
          agent: 'claude',
          live: false,
          running: false,
          onMissing: (_) {},
          onEditPrompt: edited.add,
          reply: (text, _) => Text(text),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('复制'), findsNothing);
    expect(find.text('编辑重发'), findsNothing);

    await tester.tap(find.text(promptText));
    await tester.pump();
    expect(find.text('复制'), findsOneWidget);
    expect(find.text('编辑重发'), findsOneWidget);

    await tester.tap(find.text('编辑重发'));
    await tester.pump();
    expect(edited, [promptText]);

    await tester.tap(find.text(promptText));
    await tester.pump();
    expect(find.text('复制'), findsNothing);
    expect(find.text('编辑重发'), findsNothing);
  });
}
