import 'dart:convert';

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/context_menu.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'terminal_mobile_motion_test.dart' show MotionHarness, position;
import 'terminal_scroll_region_test.dart' show inlineScrollTerminal;
import 'terminal_view_test.dart' show stage;

void main() {
  for (final (agent, cols) in [
    for (final id in ['claude', 'codex', 'agy']) ...[(id, 40), (id, 120)],
  ]) {
    testWidgets('$agent $cols 欄：拖動右側捲軸只捲動畫面，不選字或寫入剪貼簿', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final terminal = inlineScrollTerminal(cols: cols);
      final focus = FocusNode();
      final stageKey = GlobalKey<TerminalStageState>();
      addTearDown(terminal.dispose);
      addTearDown(focus.dispose);
      final clipboard = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') clipboard.add((call.arguments as Map)['text'] as String);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => TapThemeScope(
            brightness: Brightness.light,
            child: UiScale(touch: false, child: child!),
          ),
          home: stage(key: stageKey, agent: agent, terminal: terminal, size: (cols: cols, rows: 6), focus: focus),
        ),
      );
      await tester.pumpAndSettle();
      final bar = find.byWidgetPredicate((widget) => widget is RawScrollbar);
      expect(bar, findsOneWidget);
      final rect = tester.getRect(bar);
      final scroll = position(tester);
      expect(scroll.pixels, closeTo(scroll.maxScrollExtent, 1));

      final mouse = await tester.startGesture(rect.bottomRight - const Offset(6, 12), kind: PointerDeviceKind.mouse);
      for (var step = 1; step <= 8; step++) {
        await mouse.moveTo(rect.bottomRight - const Offset(6, 12) + const Offset(0, -90) * (step / 8));
        await tester.pump(const Duration(milliseconds: 30));
      }
      await mouse.up();
      await mouse.removePointer();
      await tester.pumpAndSettle();

      expect(scroll.pixels, lessThan(scroll.maxScrollExtent - 90));
      expect(stageKey.currentState!.hasSelection, isFalse);
      expect(clipboard, isEmpty);
      expect(focus.hasPrimaryFocus, isFalse);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('Codex 實體滾輪在主畫面雙向翻閱歷史；全螢幕滑鼠模式只傳給 CLI', (tester) async {
    final terminal = inlineScrollTerminal();
    addTearDown(terminal.dispose);
    final sent = <String>[];
    Future<void> mount(bool mine) async {
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => TapThemeScope(
            brightness: Brightness.light,
            child: UiScale(touch: false, child: child!),
          ),
          home: MotionHarness(terminal: terminal, width: 750, mine: mine, onInput: sent.add),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> wheel(Offset delta) async {
      final grid = find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_TerminalGrid');
      await tester.sendEventToBinding(
        PointerScrollEvent(position: tester.getTopLeft(grid) + const Offset(1, 1), scrollDelta: delta),
      );
      await tester.pumpAndSettle();
    }

    await mount(true);
    final scroll = position(tester);
    final bottom = scroll.pixels;
    await wheel(const Offset(0, -120));
    final held = scroll.pixels;
    expect(held, lessThan(bottom));
    await wheel(const Offset(0, 60));
    expect(scroll.pixels, greaterThan(held));
    expect(sent, isEmpty);
    terminal.write(Uint8List.fromList(utf8.encode('\x1b[?1049h\x1b[?1000h\x1b[?1006h')));
    await tester.pumpAndSettle();
    await wheel(const Offset(0, -20));
    await wheel(const Offset(0, 20));
    await wheel(const Offset(20, 0));
    expect(sent, ['\x1b[<64;1;1M', '\x1b[<65;1;1M']);
    sent.clear();
    await mount(false);
    await wheel(const Offset(0, -20));
    expect(sent, isEmpty);
    terminal.write(Uint8List.fromList(utf8.encode('\x1b[?1049l')));
    await tester.pumpAndSettle();
    final restored = position(tester).pixels;
    await wheel(const Offset(0, -120));
    expect(position(tester).pixels, lessThan(restored));
    expect(sent, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('單擊非直接鍵入的網格後，文字輸入連線接收普通字元', (tester) async {
    tester.view.physicalSize = const Size(900, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final terminal = SessionTerminal(cols: 40, rows: 10);
    addTearDown(terminal.dispose);
    final focus = FocusNode();
    addTearDown(focus.dispose);
    final sent = <String>[];
    var direct = false;
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => TapThemeScope(
          brightness: Brightness.light,
          child: UiScale(touch: false, child: child!),
        ),
        home: StatefulBuilder(
          builder: (context, update) => stage(
            terminal: terminal,
            size: (cols: 40, rows: 10),
            focus: focus,
            direct: direct,
            onDirect: () => update(() => direct = true),
            onInput: (data, {typed = false}) => sent.add(data),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final grid = tester.getRect(find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_TerminalGrid'));
    await tester.tapAt(grid.center, kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(direct, isTrue);
    expect(focus.hasFocus, isTrue);
    expect(tester.testTextInput.hasAnyClients, isTrue);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: '​​printf test', selection: TextSelection.collapsed(offset: 13)),
    );
    await tester.pump();
    expect(sent, ['printf test']);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('電腦縮放與高 DPR 下：照字元格選取中文與短詞、放開後自動複製、橫拉不亂跨行、垂直拖曳才跨行、雙擊選詞與三擊選邏輯長行', (tester) async {
    tester.view.physicalSize = const Size(1280 * 2, 860 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final clipboard = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') clipboard.add((call.arguments as Map)['text'] as String);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final stageKey = GlobalKey<TerminalStageState>();
    // 30 欄，第 0..1 列為自動換行的長網址，第 2 列含中文，第 3 列獨立文字。
    const longUrl = 'https://accounts.google.com/o/oauth2/auth?code=demo123';
    final terminal = SessionTerminal(cols: 30, rows: 12)
      ..write(Uint8List.fromList(utf8.encode('授权链接 $longUrl\r\n目录 中文文件名.dart 完成\r\n下一行独立输出')));
    addTearDown(terminal.dispose);
    final focus = FocusNode();
    addTearDown(focus.dispose);

    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => TapThemeScope(
          brightness: Brightness.dark,
          child: UiScale(touch: false, child: child!),
        ),
        home: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 520,
            height: 360,
            child: TerminalStage(
              key: stageKey,
              terminal: terminal,
              size: (cols: 30, rows: 12),
              fontSize: 13,
              agent: 'agy',
              mine: true,
              direct: true,
              connecting: false,
              focusNode: focus,
              onFit: (_, _) {},
              onReader: (_) {},
              onInput: (_, {typed = false}) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final grid = tester.getRect(find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_TerminalGrid'));
    // 桌面 UiScale 14/13 放大後，fontSize 13 在畫面上每格 CSS 寬高為 6.5 × 14.0（此處測試視窗邏輯座標即乘 14/13 後的值）。
    const cellW = 6.5;
    const cellH = 14.0;
    // '授权链接 ' 佔 9 欄 + 55 欄 URL = 64 欄 -> 30 欄下折成第 0、1、2 三列，故 '目录 中文文件名.dart 完成' 在第 3 列！
    const zhRow = 3;

    // 1. 按在「中」（欄 5..7）的右半格，橫拉到「件」（欄 11..13）並微偏往下 1.5px：不跨行、完整選中「中文文件」，放開即自動複製。
    final startWide = grid.topLeft + const Offset(6.6 * cellW, zhRow * cellH + 12.5);
    final endWide = grid.topLeft + const Offset(12.3 * cellW, (zhRow + 1) * cellH + 1.5);
    final drag1 = await tester.startGesture(startWide, kind: PointerDeviceKind.mouse);
    await drag1.moveTo(endWide);
    await tester.pump();
    await drag1.up();
    await drag1.removePointer();
    await tester.pump();
    expect(stageKey.currentState!.selectedText, '中文文件');
    expect(clipboard.last, '中文文件');

    // 2. 真正往下越過行進入第 4 列（「下一行独立输出」的「下一行」，欄 0..6）：跨行選取且不滾動畫面，反白右緣貼合文字尾端不鋪滿整列空白。
    final scrollBefore = position(tester).pixels;
    final drag2 = await tester.startGesture(
      grid.topLeft + const Offset(5.2 * cellW, zhRow * cellH + 7.0),
      kind: PointerDeviceKind.mouse,
    );
    await drag2.moveTo(grid.topLeft + const Offset(5.2 * cellW, (zhRow + 1) * cellH + 7.0));
    await tester.pump();
    await drag2.up();
    await drag2.removePointer();
    await tester.pump();
    expect(position(tester).pixels, scrollBefore);
    expect(stageKey.currentState!.selectedText, '中文文件名.dart 完成\n下一行');
    expect(clipboard.last, '中文文件名.dart 完成\n下一行');
    final rects = stageKey.currentState!.debugSelectionRects();
    expect(rects, hasLength(2));
    // 第 3 列文字尾端在第 25 欄（小於 30 欄總寬），反白右緣貼合第 25 欄而非鋪滿 30 欄。
    expect(rects[0].width, closeTo((25 - 5) * cellW, 1.0));

    // 3. 在行尾空白處（欄 25 之後）拖曳：不產生幽靈選取。
    final dragBlank = await tester.startGesture(
      grid.topLeft + const Offset(26 * cellW, zhRow * cellH + 7.0),
      kind: PointerDeviceKind.mouse,
    );
    await dragBlank.moveTo(grid.topLeft + const Offset(29 * cellW, zhRow * cellH + 7.0));
    await tester.pump();
    await dragBlank.up();
    await dragBlank.removePointer();
    await tester.pump();
    expect(stageKey.currentState!.hasSelection, isFalse);

    // 4. 雙擊跨自動折行的長網址：完整選起整條 URL 並自動複製，不帶換行、不含前面的「授权链接 」。
    final urlPos = grid.topLeft + const Offset(12.5 * cellW, 0.5 * cellH);
    await tester.tapAt(urlPos, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 40));
    await tester.tapAt(urlPos, kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(stageKey.currentState!.selectedText, longUrl);
    expect(clipboard.last, longUrl);

    // 5. 換到第 1 列不同位置重設連擊後，三擊第 1 列（自動折行中間列）：選起整條邏輯行（第 0..2 列合併）並自動複製，不含第 3 列。
    final wrappedRowPos = grid.topLeft + const Offset(4.5 * cellW, 1.5 * cellH);
    for (var i = 0; i < 3; i++) {
      await tester.tapAt(wrappedRowPos, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 40));
    }
    expect(stageKey.currentState!.selectedText, '授权链接 $longUrl');
    expect(clipboard.last, '授权链接 $longUrl');

    // 6. 同一點兩次點擊的 timeStamp 相差超過 kDoubleTapTimeout 時重設為單擊，不誤判為雙擊選詞。
    final pointer = TestPointer(19, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.down(urlPos, timeStamp: const Duration(milliseconds: 1000)));
    await tester.sendEventToBinding(pointer.up(timeStamp: const Duration(milliseconds: 1020)));
    await tester.pump();
    expect(stageKey.currentState!.hasSelection, isFalse);
    await tester.sendEventToBinding(pointer.down(urlPos, timeStamp: const Duration(milliseconds: 1600)));
    await tester.sendEventToBinding(pointer.up(timeStamp: const Duration(milliseconds: 1620)));
    await tester.pump();
    expect(stageKey.currentState!.hasSelection, isFalse);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  for (final mine in [true, false]) {
    testWidgets('右鍵自訂選單（「复制」僅有選取時顯示、「粘贴」、「全选」）、複製與括號貼上、Ctrl/Cmd 快捷鍵遵守控制權：$mine', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(900, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
        if (call.method == 'Clipboard.getData') return {'text': 'paste\ntext'};
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      final stageKey = GlobalKey<TerminalStageState>();
      final terminal = SessionTerminal(cols: 40, rows: 10)
        ..write(Uint8List.fromList(utf8.encode('alpha 中文 beta\r\nsecond line')));
      addTearDown(terminal.dispose);
      final focus = FocusNode();
      addTearDown(focus.dispose);
      final sent = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => TapThemeScope(
            brightness: Brightness.light,
            child: UiScale(touch: false, child: child!),
          ),
          home: stage(
            key: stageKey,
            terminal: terminal,
            size: (cols: 40, rows: 10),
            focus: focus,
            direct: true,
            mine: mine,
            onInput: (data, {typed = false}) => sent.add(data),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final grid = tester.getRect(find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_TerminalGrid'));

      Future<void> rightClick(Offset at) async {
        final right = await tester.startGesture(at, kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
        await right.up();
        await right.removePointer();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
      }

      // 1. 無選取時按右鍵：只顯示「粘贴」與「全选」，不顯示「复制」。
      await rightClick(grid.center);
      expect(find.text('复制'), findsNothing);
      expect(find.text('粘贴'), findsOneWidget);
      expect(find.text('全选'), findsOneWidget);

      // 點擊「全选」：選中全部有效內容。
      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      expect(stageKey.currentState!.selectedText, 'alpha 中文 beta\nsecond line');

      // 2. 拖曳選取第一行：放開後自動寫入剪貼簿，再按右鍵顯示「复制」「粘贴」「全选」。
      copied = null;
      final mouse = await tester.startGesture(Offset(grid.left + 2, grid.top + 7), kind: PointerDeviceKind.mouse);
      await mouse.moveTo(Offset(grid.right - 8, grid.top + 7));
      await tester.pump();
      await mouse.up();
      await mouse.removePointer();
      await tester.pump();
      expect(stageKey.currentState!.selectedText, 'alpha 中文 beta');
      expect(copied, 'alpha 中文 beta');

      copied = null;
      await rightClick(grid.center);
      expect(find.text('复制'), findsOneWidget);
      expect(find.text('粘贴'), findsOneWidget);
      expect(find.text('全选'), findsOneWidget);

      await tester.tap(find.text('复制'));
      await tester.pumpAndSettle();
      expect(copied, 'alpha 中文 beta');
      expect(find.text('已复制'), findsOneWidget);

      // 3. Ctrl+C 在有選取時複製文字，Escape 清除選取後 Ctrl+C 送出 ^C；
      //    非 Apple 系統單按 Ctrl+V 送出 ^V（\x16），Ctrl+Shift+V 與 Cmd+V 貼上並遵守控制權。
      copied = null;
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(copied, 'alpha 中文 beta');
      expect(sent, isEmpty);

      if (mine) {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(sent, ['\x03']);
        sent.clear();

        terminal.write(Uint8List.fromList(utf8.encode('\x1b[?2004h')));
        // Linux 單按 Ctrl+V：向終端送出 ^V（\x16），不當作貼上。
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(sent, ['\x16']);
        sent.clear();

        // Ctrl+Shift+V：執行剪貼簿貼上，並啟用游標顯示。
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(sent, ['\x1b[200~paste\rtext\x1b[201~']);
        expect(terminal.cursorShown, isTrue);
        sent.clear();
      } else {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(sent, isEmpty);
      }

      // 4. 右鍵選單「粘贴」：開啟括號粘貼時送括號粘貼格式，非控制裝置禁用不送出。
      await rightClick(grid.center);
      if (mine) {
        await tester.tap(find.text('粘贴'));
        await tester.pumpAndSettle();
        expect(sent, ['\x1b[200~paste\rtext\x1b[201~']);
      } else {
        await tester.tap(find.text('粘贴'), warnIfMissed: false);
        await tester.pump();
        expect(sent, isEmpty);
      }

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
    });
  }

  testWidgets('兩個會話一個在 Offstage 時，在前景會話輸入框按右鍵不攔截，只在可見終端內與本終端開選單時攔截', (tester) async {
    tester.view.physicalSize = const Size(1280 * 2, 860 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);

    final offstageTerm = SessionTerminal(cols: 40, rows: 12)
      ..write(Uint8List.fromList(utf8.encode('offstage session')));
    final activeTerm = SessionTerminal(cols: 40, rows: 8)..write(Uint8List.fromList(utf8.encode('active terminal')));
    addTearDown(offstageTerm.dispose);
    addTearDown(activeTerm.dispose);
    final offstageFocus = FocusNode();
    final activeFocus = FocusNode();
    final composerFocus = FocusNode();
    addTearDown(offstageFocus.dispose);
    addTearDown(activeFocus.dispose);
    addTearDown(composerFocus.dispose);

    final offstageKey = GlobalKey<TerminalStageState>();
    final activeKey = GlobalKey<TerminalStageState>();
    final inputKey = UniqueKey();
    final otherBtnKey = UniqueKey();

    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => TapThemeScope(
          brightness: Brightness.dark,
          child: UiScale(touch: false, child: child!),
        ),
        home: Scaffold(
          body: Stack(
            children: [
              // 模擬 workspace.dart 對背景會話的保留方式：Offstage + ExcludeFocus + TickerMode(enabled: false)，鋪滿全畫面。
              Positioned.fill(
                child: Offstage(
                  offstage: true,
                  child: ExcludeFocus(
                    excluding: true,
                    child: TickerMode(
                      enabled: false,
                      child: stage(
                        key: offstageKey,
                        terminal: offstageTerm,
                        size: (cols: 40, rows: 12),
                        focus: offstageFocus,
                      ),
                    ),
                  ),
                ),
              ),
              // 前景會話：上半部是可見終端，下半部是對話輸入卡與側欄按鈕。
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    height: 300,
                    child: stage(key: activeKey, terminal: activeTerm, size: (cols: 40, rows: 8), focus: activeFocus),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: TextField(key: inputKey, focusNode: composerFocus),
                  ),
                  Builder(
                    builder: (buttonContext) => GestureDetector(
                      key: otherBtnKey,
                      onTap: () => showContextMenu(
                        buttonContext,
                        x: 40,
                        y: 420,
                        items: [MenuEntry(id: 'other', label: '其他操作', icon: TapIcon.copy, run: () {})],
                      ),
                      child: const SizedBox(height: 36, child: Text('打开其他菜单')),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final activeGridCenter = tester.getCenter(
      find.descendant(
        of: find.byKey(activeKey),
        matching: find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_TerminalGrid'),
      ),
    );
    final inputCenter = tester.getCenter(find.byKey(inputKey));

    // 1. 在前景會話的輸入框按右鍵：Offstage 終端（儘管先前排版蓋住該座標）與前景終端皆不攔截瀏覽器選單。
    expect(offstageKey.currentState!.debugShouldSuppressContextMenu(inputCenter), isFalse);
    expect(activeKey.currentState!.debugShouldSuppressContextMenu(inputCenter), isFalse);

    // 2. 在前景可見終端內按右鍵：只有前景可見終端攔截，Offstage 終端仍不攔截。
    expect(offstageKey.currentState!.debugShouldSuppressContextMenu(activeGridCenter), isFalse);
    expect(activeKey.currentState!.debugShouldSuppressContextMenu(activeGridCenter), isTrue);

    // 3. 畫面其他地方（如側欄）打開 Tap-Code 選單時，前景與背景終端不會因此攔截整頁的右鍵。
    await tester.tap(find.byKey(otherBtnKey));
    await tester.pumpAndSettle();
    expect(contextMenuOpen, isTrue);
    expect(offstageKey.currentState!.debugShouldSuppressContextMenu(inputCenter), isFalse);
    expect(activeKey.currentState!.debugShouldSuppressContextMenu(inputCenter), isFalse);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(contextMenuOpen, isFalse);

    // 4. 在前景終端按右鍵打開自己的選單時，選單遮罩期間本終端維持攔截；關閉後恢復不攔截外部區域。
    final right = await tester.startGesture(
      activeGridCenter,
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await right.up();
    await right.removePointer();
    await tester.pumpAndSettle();
    expect(activeKey.currentState!.debugShouldSuppressContextMenu(inputCenter), isTrue);
    expect(offstageKey.currentState!.debugShouldSuppressContextMenu(inputCenter), isFalse);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(activeKey.currentState!.debugShouldSuppressContextMenu(inputCenter), isFalse);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('全螢幕程式開啟滑鼠回報時，滑鼠縱向拖選只選字與複製、不把滾輪送給 CLI；觸控板雙指捲動照常送出滾輪序列', (tester) async {
    tester.view.physicalSize = const Size(900, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

    final stageKey = GlobalKey<TerminalStageState>();
    final terminal = SessionTerminal(cols: 40, rows: 10)
      ..write(
        Uint8List.fromList(
          utf8.encode('\x1b[?1049h\x1b[?1000h\x1b[?1006hrow zero text\r\nrow one text\r\nrow two text'),
        ),
      );
    addTearDown(terminal.dispose);
    final focus = FocusNode();
    addTearDown(focus.dispose);
    final sent = <String>[];

    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => TapThemeScope(
          brightness: Brightness.dark,
          child: UiScale(touch: false, child: child!),
        ),
        home: stage(
          key: stageKey,
          terminal: terminal,
          size: (cols: 40, rows: 10),
          focus: focus,
          mine: true,
          direct: true,
          onInput: (data, {typed = false}) => sent.add(data),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final grid = tester.getRect(find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_TerminalGrid'));
    const cellW = 6.5;
    const cellH = 14.0;

    // 滑鼠從第 0 列第 0 欄縱向往下拖選到第 2 列第 7 欄：外層 VerticalDragGestureRecognizer 不接手滑鼠。
    final drag = await tester.startGesture(
      grid.topLeft + const Offset(0.5 * cellW, 0.5 * cellH),
      kind: PointerDeviceKind.mouse,
    );
    for (var step = 1; step <= 6; step++) {
      await drag.moveTo(
        Offset.lerp(
          grid.topLeft + const Offset(0.5 * cellW, 0.5 * cellH),
          grid.topLeft + const Offset(6.5 * cellW, 2.5 * cellH),
          step / 6,
        )!,
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    await drag.up();
    await drag.removePointer();
    await tester.pump();

    expect(sent, isEmpty);
    expect(stageKey.currentState!.selectedText, 'row zero text\nrow one text\nrow two');
    expect(copied, 'row zero text\nrow one text\nrow two');

    // macOS 原生 App 與 iPad 觸控板雙指捲動送出連續 PointerPanZoom*（trackpad）：全螢幕滑鼠模式下轉換為滾輪序列送給 CLI。
    final trackpadAt = grid.topLeft + const Offset(8.5 * cellW, 4.5 * cellH);
    final trackpadDown = await tester.createGesture(pointer: 21, kind: PointerDeviceKind.trackpad);
    await trackpadDown.panZoomStart(trackpadAt);
    for (var step = 1; step <= 4; step++) {
      await trackpadDown.panZoomUpdate(trackpadAt, pan: Offset(0, -22.0 * step));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await trackpadDown.panZoomEnd();
    await tester.pump();
    expect(sent, isNotEmpty);
    expect(sent, everyElement(startsWith('\x1b[<65;')));
    sent.clear();

    final trackpadUp = await tester.createGesture(pointer: 22, kind: PointerDeviceKind.trackpad);
    await trackpadUp.panZoomStart(trackpadAt);
    for (var step = 1; step <= 4; step++) {
      await trackpadUp.panZoomUpdate(trackpadAt, pan: Offset(0, 22.0 * step));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await trackpadUp.panZoomEnd();
    await tester.pump();
    expect(sent, isNotEmpty);
    expect(sent, everyElement(startsWith('\x1b[<64;')));

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('瀏覽器拒絕剪貼簿權限或未使用 HTTPS 時，讀取與寫入皆顯示準確提示且不超出窄視窗邊界', (tester) async {
    tester.view.physicalSize = const Size(420, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var errorMessage = 'Clipboard.getData failed.';
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData' || call.method == 'Clipboard.setData') {
        throw PlatformException(code: 'clipboard_fail', message: errorMessage);
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

    final terminal = SessionTerminal(cols: 30, rows: 10)..write(Uint8List.fromList(utf8.encode('\$ echo hello')));
    addTearDown(terminal.dispose);
    final focus = FocusNode();
    addTearDown(focus.dispose);

    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => TapThemeScope(
          brightness: Brightness.dark,
          child: UiScale(touch: false, child: child!),
        ),
        home: stage(terminal: terminal, size: (cols: 30, rows: 10), focus: focus, direct: true, mine: true),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final grid = tester.getRect(find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_TerminalGrid'));

    // 1. 右鍵點「粘贴」被拒絕權限：選單留在眼前並顯示清楚提示（不指示改按快捷鍵或限定地址欄）。
    final right = await tester.startGesture(grid.center, kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    await right.up();
    await right.removePointer();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    await tester.tap(find.text('粘贴'));
    await tester.pump();
    expect(find.text('未获剪贴板读取权限，请在浏览器设置中允许访问剪贴板后重试'), findsOneWidget);

    // 點外層關閉選單，改測非 HTTPS 連線下的快捷鍵貼上與寫入提示，且提示框不超出窄視窗左緣。
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    errorMessage = 'Clipboard is not available in the context.';
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    const httpsReadMsg = '当前连接未使用 HTTPS，浏览器禁止读取剪贴板，请改用 HTTPS 或本机地址访问';
    expect(find.text(httpsReadMsg), findsOneWidget);
    expect(tester.getTopLeft(find.text(httpsReadMsg)).dx, greaterThanOrEqualTo(0));

    // 雙擊選詞觸發寫入剪貼簿失敗時，顯示非 HTTPS 寫入提示且同樣留在視窗內。
    final wordPos = grid.topLeft + const Offset(4 * 6.5, 7);
    await tester.tapAt(wordPos, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 40));
    await tester.tapAt(wordPos, kind: PointerDeviceKind.mouse);
    await tester.pump();
    const httpsWriteMsg = '当前连接未使用 HTTPS，浏览器禁止写入剪贴板，请改用 HTTPS 或本机地址访问';
    expect(find.text(httpsWriteMsg), findsOneWidget);
    expect(tester.getTopLeft(find.text(httpsWriteMsg)).dx, greaterThanOrEqualTo(0));

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });
}
