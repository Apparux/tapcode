// 電腦端滑鼠滾輪平滑曲線、觸控重取樣開關與捲動期間浮動按鈕模糊省略測試：
// - SmoothWheelScroll 在一般元件測試預設旁路（單格同步完成）；開啟 enableInTests 後，離散滑鼠滾輪事件於
//   CustomScrollView(reverse: true) 依正確方向跨多幀平滑推進並精準停靠與夾限。
// - PointerDeviceKind.trackpad 與減少動態效果維持原生直接傳遞；按下指標或捲動鍵立即中止平滑動畫；
//   捲動期間維持非 idle 的 userScrollDirection 以兼容 AnchorFollow 收起浮層。
// - configureInputResampling 僅於原生 Android／iOS 啟用重取樣。
// - ChatSearchButton 於非毛玻璃主題捲動期間略過 BackdropFilterLayer，靜止後恢復。
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show BackdropFilterLayer, ScrollDirection;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/logic/theme_check.dart' show ThemeBuild, ThemeVariantTokens;
import 'package:tap_code/logic/transcript.dart' show AssistantEvent, TurnEvent, UserEvent;
import 'package:tap_code/main.dart' show configureInputResampling;
import 'package:tap_code/pages/session/chat_search.dart' show ChatSearchButton;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/smooth_wheel.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'conversation_test.dart' show Fixed, view;
import 'login_test.dart' show wrap;

Widget _reverseScrollApp(ScrollController controller, {bool disableAnimations = false}) => MediaQuery(
  data: MediaQueryData(size: const Size(800, 600), disableAnimations: disableAnimations),
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: SmoothWheelScroll(
      controller: controller,
      child: CustomScrollView(
        controller: controller,
        reverse: true,
        slivers: [
          SliverList(
            delegate: SliverChildBuilderDelegate(
              (context, index) => SizedBox(height: 60, child: Text('項目 $index')),
              childCount: 60,
            ),
          ),
        ],
      ),
    ),
  ),
);

void main() {
  group('SmoothWheelScroll', () {
    tearDown(() {
      SmoothWheelScroll.enableInTests = false;
    });

    testWidgets('一般元件測試預設旁路（enableInTests 為 false）：單次 pump 即同步跳轉到位', (tester) async {
      expect(SmoothWheelScroll.enableInTests, isFalse);
      final controller = ScrollController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(_reverseScrollApp(controller));
      expect(controller.offset, 0);

      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(mouse.hover(const Offset(400, 300)));
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, -120)));
      await tester.pump();

      expect(controller.offset, closeTo(120, 0.01));
    });

    testWidgets('開啟 enableInTests：reverse 清單上下滾輪跨多幀指數平滑推進，並發出非 idle 的 userScrollDirection', (tester) async {
      SmoothWheelScroll.enableInTests = true;
      final controller = ScrollController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(_reverseScrollApp(controller));
      final sawUserDirections = <ScrollDirection>[];
      controller.position.addListener(() {
        final dir = controller.position.userScrollDirection;
        if (dir != ScrollDirection.idle) sawUserDirections.add(dir);
      });

      // 往上滾（scrollDelta.dy < 0）：reverse 清單往舊訊息移動，pixels 由 0 平滑遞增至 160。
      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(mouse.hover(const Offset(400, 300)));
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, -160)));

      await tester.pump();
      final p1 = controller.offset;
      expect(p1, greaterThan(0));
      expect(p1, lessThan(80));
      expect(sawUserDirections, isNotEmpty);

      await tester.pump(const Duration(milliseconds: 16));
      final p2 = controller.offset;
      expect(p2, greaterThan(p1));
      expect(p2, lessThan(160));

      await tester.pump(const Duration(milliseconds: 16));
      final p3 = controller.offset;
      expect(p3, greaterThan(p2));
      expect(p3, lessThan(160));

      await tester.pumpAndSettle();
      expect(controller.offset, closeTo(160, 0.05));

      // 往下滾（scrollDelta.dy > 0）：reverse 清單往新訊息移動，pixels 由 160 平滑遞減至 60。
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, 100)));
      await tester.pump();
      final q1 = controller.offset;
      expect(q1, lessThan(160));
      expect(q1, greaterThan(110));

      await tester.pump(const Duration(milliseconds: 16));
      final q2 = controller.offset;
      expect(q2, lessThan(q1));
      expect(q2, greaterThan(60));

      await tester.pumpAndSettle();
      expect(controller.offset, closeTo(60, 0.05));
    });

    testWidgets('邊界夾限、同向累加與反向立即折返', (tester) async {
      SmoothWheelScroll.enableInTests = true;
      final controller = ScrollController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(_reverseScrollApp(controller));
      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(mouse.hover(const Offset(400, 300)));

      // 已在底端（0）繼續往下滾：不超界、不殘留 Ticker。
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, 300)));
      await tester.pumpAndSettle();
      expect(controller.offset, 0);

      // 連續兩格同向滾輪累加至 200，中途反向滾 +50 立即往回折返，不繼續往上衝。
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, -100)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, -100)));
      await tester.pump(const Duration(milliseconds: 16));
      final midUp = controller.offset;
      expect(midUp, greaterThan(0));
      expect(midUp, lessThan(200));

      await tester.sendEventToBinding(mouse.scroll(const Offset(0, 50)));
      await tester.pump(const Duration(milliseconds: 16));
      final afterReverse = controller.offset;
      expect(afterReverse, lessThan(midUp));
      await tester.pumpAndSettle();
      expect(controller.offset, closeTo((midUp - 50).clamp(0, double.infinity), 0.05));

      // 超大滾動量精準夾限於 maxScrollExtent。
      final maxExtent = controller.position.maxScrollExtent;
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, -50000)));
      await tester.pumpAndSettle();
      expect(controller.offset, closeTo(maxExtent, 0.05));
    });

    testWidgets('觸控板訊號與減少動態效果走原生旁路；按下指標或方向鍵立即中止平滑慣性', (tester) async {
      SmoothWheelScroll.enableInTests = true;
      final controller = ScrollController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(_reverseScrollApp(controller));

      // 1. PointerDeviceKind.trackpad 不攔截，單次 pump 直接由原生 Scrollable 處理。
      await tester.sendEventToBinding(
        const PointerScrollEvent(
          device: 2,
          kind: PointerDeviceKind.trackpad,
          position: Offset(400, 300),
          scrollDelta: Offset(0, -90),
        ),
      );
      await tester.pump();
      expect(controller.offset, closeTo(90, 0.01));

      // 2. 滑鼠滾輪平滑途中按下指標（觸控或滑鼠點擊）立即煞停。
      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(mouse.hover(const Offset(400, 300)));
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, -200)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final stoppedAt = controller.offset;
      expect(stoppedAt, greaterThan(90));
      expect(stoppedAt, lessThan(290));

      final touch = await tester.startGesture(const Offset(400, 300));
      await tester.pump(const Duration(milliseconds: 80));
      expect(controller.offset, closeTo(stoppedAt, 0.01));
      await touch.up();
      await tester.pumpAndSettle();

      // 3. 平滑途中按下捲動鍵（PageUp）亦立即清除殘餘慣性。
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, -200)));
      await tester.pump();
      final beforeKey = controller.offset;
      expect(beforeKey, greaterThan(stoppedAt));
      await tester.sendKeyEvent(LogicalKeyboardKey.pageUp);
      await tester.pump(const Duration(milliseconds: 80));
      // 若平滑未被取消會繼續逼近 stoppedAt + 200；取消後停在按鍵當下位置。
      expect(controller.offset, closeTo(beforeKey, 0.01));

      // 4. disableAnimations: true 時直接旁路。
      await tester.pumpWidget(_reverseScrollApp(controller, disableAnimations: true));
      final start = controller.offset;
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, -60)));
      await tester.pump();
      expect(controller.offset, closeTo(start + 60, 0.01));
    });
  });

  group('觸控重取樣與捲動期間模糊省略', () {
    test('configureInputResampling 僅在原生 Android 與 iOS 開啟重取樣', () {
      final original = GestureBinding.instance.resamplingEnabled;
      addTearDown(() => GestureBinding.instance.resamplingEnabled = original);

      configureInputResampling(platform: TargetPlatform.android);
      expect(GestureBinding.instance.resamplingEnabled, isTrue);

      configureInputResampling(platform: TargetPlatform.iOS);
      expect(GestureBinding.instance.resamplingEnabled, isTrue);

      configureInputResampling(platform: TargetPlatform.macOS);
      expect(GestureBinding.instance.resamplingEnabled, isFalse);

      configureInputResampling(platform: TargetPlatform.windows);
      expect(GestureBinding.instance.resamplingEnabled, isFalse);

      configureInputResampling(platform: TargetPlatform.linux);
      expect(GestureBinding.instance.resamplingEnabled, isFalse);
    });

    testWidgets('ChatSearchButton 於預設非毛玻璃主題捲動中略過 BackdropFilterLayer，毛玻璃主題仍保留', (tester) async {
      final scrolling = ValueNotifier<bool>(false);
      addTearDown(scrolling.dispose);

      await tester.pumpWidget(
        wrap(
          Center(
            child: ChatSearchButton(hidden: false, scrolling: scrolling, onTap: () {}),
          ),
          Brightness.light,
        ),
      );
      await tester.pump();
      expect(tester.layers.whereType<BackdropFilterLayer>(), hasLength(1));

      scrolling.value = true;
      await tester.pump();
      expect(tester.layers.whereType<BackdropFilterLayer>(), isEmpty);

      scrolling.value = false;
      await tester.pump();
      expect(tester.layers.whereType<BackdropFilterLayer>(), hasLength(1));

      // 毛玻璃主題（--panel-backdrop 已設定）：捲動中仍維持 BackdropFilterLayer。
      final glassPack = ThemePack(
        id: 'glass-probe',
        hash: 'test',
        build: const ThemeBuild(
          usable: true,
          schemes: ['dark'],
          variants: {
            'dark': ThemeVariantTokens(general: {'--panel-backdrop': 'blur(16px)'}),
          },
        ),
      );
      scrolling.value = true;
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          home: TapThemeScope(
            brightness: Brightness.dark,
            pack: glassPack,
            child: Center(
              child: ChatSearchButton(hidden: false, scrolling: scrolling, onTap: () {}),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.layers.whereType<BackdropFilterLayer>(), hasLength(1));
    });

    testWidgets('真實 Conversation 開啟平滑滾輪：多種滾動距離與 4／8／16ms 格距停下後搜尋鈕皆恢復且捲動中不逐格交替', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      SmoothWheelScroll.enableInTests = true;
      addTearDown(() => SmoothWheelScroll.enableInTests = false);

      final feed = Fixed([
        for (var r = 0; r < 12; r++) ...[
          UserEvent(uuid: 'u$r', at: r * 10000 + 1000, text: '第 $r 個問題'),
          AssistantEvent(uuid: 'a$r', at: r * 10000 + 2000, text: List.filled(14, '回答 $r 的一段內容。').join('\n\n')),
          TurnEvent(at: r * 10000 + 3000, ms: 2000),
        ],
      ]);

      await tester.pumpWidget(wrap(UiScale(touch: false, child: view(feed)), Brightness.light));
      await tester.pump(const Duration(seconds: 1));
      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(mouse.hover(const Offset(600, 400)));

      final stuckHidden = <String>[];
      final stuckMotion = <String>[];
      final oscillating = <String>[];
      for (final step in [-40.0, -53.0, -100.0, -120.0, -133.0, -240.0, 60.0, 80.0, 100.0, 120.0]) {
        for (final frame in [4, 8, 16]) {
          ChatSearchButton currentButton() => tester.widget<ChatSearchButton>(find.byType(ChatSearchButton));
          var prevHidden = currentButton().hidden;
          var flips = 0;

          await tester.sendEventToBinding(mouse.scroll(Offset(0, step)));
          for (var i = 0; i < 600 ~/ frame; i++) {
            await tester.pump(Duration(milliseconds: frame));
            final nowHidden = currentButton().hidden;
            if (nowHidden != prevHidden) {
              flips++;
              prevHidden = nowHidden;
            }
          }
          // 90ms 靜止計時器到期後，_scrolling 與 _inMotion 都必須歸零（不靠延長數秒等待掩蓋問題）。
          await tester.pump(const Duration(milliseconds: 120));
          final btn = currentButton();
          if (btn.hidden) stuckHidden.add('$step/${frame}ms');
          if (btn.scrolling?.value == true) stuckMotion.add('$step/${frame}ms');
          // 一次滾動最多只有「開始時隱藏、停下時恢復」兩次狀態轉換，不可逐格來回切換。
          if (flips > 2) oscillating.add('$step/${frame}ms(flips=$flips)');
        }
      }

      expect(stuckHidden, isEmpty, reason: '滾輪停下後搜尋鈕仍卡在隱藏：$stuckHidden');
      expect(stuckMotion, isEmpty, reason: '滾輪停下後 _inMotion 未歸零：$stuckMotion');
      expect(oscillating, isEmpty, reason: '平滑捲動期間 _scrolling 逐格來回切換：$oscillating');
    });
  });
}
