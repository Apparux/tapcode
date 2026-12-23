// 輸入卡：提示文字、送出與清空、中斷鍵剛出現的 0.6 秒按不下、工作中改成排隊、CLI 剛提醒過時先確認、鍵帽黏著的
// Ctrl／Alt 套到打的字、露出小終端時把按鍵轉給 CLI，以及截圖（淺色、深色，390 寬：402 寬的手機左右各留 6）。
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/composer.dart'
    show CommandSource, HistoryState, Pill, SlashCommand, emptyHistory, mergeCommands, remember;
import 'package:tap_code/logic/keys.dart';
import 'package:tap_code/pages/session/composer.dart';
import 'package:tap_code/platform/paste_files.dart' show PastedFile;
import 'package:tap_code/ui/option_menu.dart' show ChipLook, OptionChip;
import 'package:tap_code/theme/theme.dart';

import 'golden_tones.dart';
import 'login_test.dart' show enabled, wrap;

class Harness {
  final controller = TextEditingController();
  final focus = FocusNode();
  final sent = <(String, bool)>[];
  final queued = <String>[];
  final steered = <String>[];
  var interrupts = 0;

  /// 黏滯的 Ctrl、Alt 套上去直接送進終端的、放開黏著的鍵。
  final raw = <String>[];
  final released = <Modifiers>[];

  Widget build({
    bool canInput = true,
    String blocked = '',
    bool busy = false,
    bool working = false,
    bool pending = false,
    String agent = 'claude',
    Widget? lead,
    Widget? trail,
    int? editing,
    Future<bool> Function(String text)? onSaveEdit,
    VoidCallback? onCancelEdit,
    VoidCallback? onDispatch,
    Modifiers modifiers = noModifiers,
    ValueChanged<KeyId>? onPassKey,
    void Function(Pill pill, Rect anchor)? onPill,
    Future<Uint8List> Function(String path)? pillImage,
    List<SlashCommand> commands = const [],
    ValueNotifier<HistoryState>? history,
    ValueChanged<List<PastedFile>>? onPasteFiles,
  }) => Align(
    alignment: Alignment.bottomCenter,
    // 截圖只截輸入卡這一塊（連同四周 6 的留白與陰影），底色照主題。
    child: RepaintBoundary(
      key: shot,
      child: Builder(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).bg,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(6, 18, 6, 6),
            child: Composer(
              agent: agent,
              controller: controller,
              focusNode: focus,
              canInput: canInput,
              blocked: blocked,
              busy: busy,
              working: working,
              pending: pending,
              onSend: (text, enter) async {
                sent.add((text, enter));
                return true;
              },
              onInterrupt: () => interrupts++,
              onQueue: (text) async {
                queued.add(text);
                return true;
              },
              onSteer: (text) async {
                steered.add(text);
                return true;
              },
              lead: lead,
              trail: trail,
              editing: editing,
              onSaveEdit: onSaveEdit,
              onCancelEdit: onCancelEdit,
              onDispatch: onDispatch,
              modifiers: modifiers,
              onModifiers: released.add,
              onRaw: raw.add,
              onPassKey: onPassKey,
              onPill: onPill,
              pillImage: pillImage,
              commands: commands,
              history: history,
              onPasteFiles: onPasteFiles,
            ),
          ),
        ),
      ),
    ),
  );
}

/// 截圖的那一塊。
const shot = ValueKey('composer-shot');

Future<void> phone(WidgetTester tester) async {
  tester.view.physicalSize = const Size(402 * 3, 874 * 3);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
}

void main() {
  testWidgets('输入 / 显示技能与插件；选择插件只填入草稿，随后照普通消息排队', (tester) async {
    await phone(tester);
    final h = Harness();
    final commands = mergeCommands('codex', const [
      SlashCommand(command: r'$build', hint: '项目技能', source: CommandSource.skill),
      SlashCommand(
        command: r'$tools@store',
        hint: '已启用插件',
        source: CommandSource.plugin,
        insertText: '[@tools](plugin://tools@store)',
      ),
    ]);
    await tester.pumpWidget(wrap(h.build(agent: 'codex', working: true, commands: commands), Brightness.light));
    final field = find.byType(CupertinoTextField);
    await tester.enterText(field, '/');
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(r'$build 项目技能'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel(r'$tools@store 已启用插件'));
    await tester.pumpAndSettle();
    expect(h.controller.text, '[@tools](plugin://tools@store) ');
    expect(h.sent, isEmpty);
    await tester.tap(find.bySemanticsLabel('加入队列'));
    await tester.pumpAndSettle();
    expect(h.queued, ['[@tools](plugin://tools@store) ']);
    expect(h.sent, isEmpty);
  });

  testWidgets('鍵帽黏著的 Ctrl、Alt：打的下一個字套上修飾鍵送進終端，不寫進草稿，黏著的鍵放開', (tester) async {
    await phone(tester);
    final h = Harness();
    await tester.pumpWidget(wrap(h.build(modifiers: (ctrl: true, alt: false)), Brightness.light));
    final field = find.byType(CupertinoTextField);
    await tester.tap(field);
    await tester.enterText(field, 'c');
    await tester.pump();
    expect(h.raw, ['\x03']);
    expect(h.released, [noModifiers]);
    expect(h.controller.text, '');
    // Alt：前面加 ESC；有字時打在後面的那一個字。
    h.controller.text = 'ls';
    await tester.pumpWidget(wrap(h.build(modifiers: (ctrl: false, alt: true)), Brightness.light));
    await tester.enterText(field, 'lsb');
    await tester.pump();
    expect(h.raw, ['\x03', '\x1bb']);
    expect(h.controller.text, 'ls');
    // 不能輸入（別台拿著輸入權、還沒連上）：不送，黏著的鍵照樣放開。
    await tester.pumpWidget(wrap(h.build(modifiers: (ctrl: true, alt: false), canInput: false), Brightness.light));
    await tester.enterText(field, 'lsd');
    await tester.pump();
    expect(h.raw, hasLength(2));
    expect(h.released, hasLength(3));
    // 沒有黏著：照常寫進草稿。
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.enterText(field, 'lsx');
    await tester.pump();
    expect(h.controller.text, 'lsx');
    expect(h.raw, hasLength(2));
  });

  // 網頁端 Composer.tsx 的 keyDown：⌘／Ctrl＋Shift＋回車把草稿派給新的會話（最先看這一個，不送出）；在改排隊的訊息時 Esc 取消修改。
  testWidgets('實體鍵盤：⌘／Ctrl＋Shift＋回車派給新會話，改排隊的訊息時 Esc 取消', (tester) async {
    await phone(tester);
    final h = Harness();
    var dispatched = 0;
    var cancelled = 0;
    await tester.pumpWidget(wrap(h.build(onDispatch: () => dispatched++), Brightness.light));
    final field = find.byType(CupertinoTextField);
    await tester.tap(field);
    await tester.enterText(field, '把登录页的报错修好');
    await tester.pump();
    for (final modifier in [LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.controlLeft]) {
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(modifier);
    }
    expect(dispatched, 2);
    expect(h.sent, isEmpty, reason: '派給新會話，不送出');
    expect(h.controller.text, '把登录页的报错修好');
    // 改排隊的第 1 則：Esc 取消修改；沒在改時 Esc 照常交給輸入框。
    await tester.pumpWidget(
      wrap(h.build(editing: 1, onSaveEdit: (_) async => true, onCancelEdit: () => cancelled++), Brightness.light),
    );
    await tester.tap(field);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(cancelled, 1);
    await tester.pumpWidget(wrap(h.build(onCancelEdit: () => cancelled++), Brightness.light));
    await tester.tap(field);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(cancelled, 1);
  });

  // 網頁端 Composer.tsx 的 keyDown（composer.ts 的 step）：游標在最前面按 ↑ 換成上一則（先記下草稿），正在看送過的訊息、游標在
  // 最後面時按 ↓ 換成下一則，過了最新的一則還原草稿；換上的字游標在最後；按著 Alt、⌘、Ctrl 的不算。
  testWidgets('實體鍵盤：游標在最前面按 ↑ 取回送過的訊息，↓ 回到原本的草稿', (tester) async {
    await phone(tester);
    final h = Harness();
    final history = ValueNotifier(remember(remember(emptyHistory(), '第一条'), '第二条'));
    await tester.pumpWidget(wrap(h.build(history: history), Brightness.light));
    final field = find.byType(CupertinoTextField);
    await tester.tap(field);
    await tester.enterText(field, '正在写');
    await tester.pump();
    Future<void> press(LogicalKeyboardKey key, {LogicalKeyboardKey? modifier}) async {
      if (modifier != null) await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(key);
      if (modifier != null) await tester.sendKeyUpEvent(modifier);
      await tester.pump();
    }

    int caret() => h.controller.selection.baseOffset;
    // 游標在字的後面：↑ 照常移到最前面，不換。
    await press(LogicalKeyboardKey.arrowUp);
    expect(h.controller.text, '正在写');
    expect(caret(), 0);
    await press(LogicalKeyboardKey.arrowUp);
    expect(h.controller.text, '第二条');
    expect(caret(), 3, reason: '換上的字游標在最後');
    expect(history.value.index, 1);
    expect(history.value.stash, '正在写');
    // 再往前：先移到最前面，再換成更早的一則；最早的一則之後不再換。
    await press(LogicalKeyboardKey.arrowUp);
    expect(h.controller.text, '第二条');
    await press(LogicalKeyboardKey.arrowUp);
    expect(h.controller.text, '第一条');
    await press(LogicalKeyboardKey.arrowUp);
    expect(h.controller.text, '第一条');
    expect(caret(), 0);
    // ↓：游標不在最後面時照常移到最後；在最後面才換成下一則，過了最新的一則還原草稿。
    await press(LogicalKeyboardKey.arrowDown);
    expect(h.controller.text, '第一条');
    expect(caret(), 3);
    await press(LogicalKeyboardKey.arrowDown);
    expect(h.controller.text, '第二条');
    await press(LogicalKeyboardKey.arrowDown);
    expect(h.controller.text, '正在写');
    expect(history.value.index, isNull);
    await press(LogicalKeyboardKey.arrowDown);
    expect(h.controller.text, '正在写');
    // 按著 Alt、⌘、Ctrl 的不換。
    for (final modifier in [LogicalKeyboardKey.altLeft, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.controlLeft]) {
      h.controller.selection = const TextSelection.collapsed(offset: 0);
      await tester.pump();
      await press(LogicalKeyboardKey.arrowUp, modifier: modifier);
      expect(h.controller.text, '正在写', reason: '$modifier');
    }
    expect(h.sent, isEmpty);
    // 沒有送過的訊息、沒給歷史：↑ 不換。
    await tester.pumpWidget(wrap(h.build(history: ValueNotifier(emptyHistory())), Brightness.light));
    h.controller.selection = const TextSelection.collapsed(offset: 0);
    await tester.pump();
    await press(LogicalKeyboardKey.arrowUp);
    expect(h.controller.text, '正在写');
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    h.controller.selection = const TextSelection.collapsed(offset: 0);
    await tester.pump();
    await press(LogicalKeyboardKey.arrowUp);
    expect(h.controller.text, '正在写');
  });

  testWidgets('斜杠建議、@ 引用的清單開著時上下鍵選清單，不取回送過的訊息', (tester) async {
    await phone(tester);
    final h = Harness();
    final history = ValueNotifier(remember(emptyHistory(), '第一条'));
    final commands = mergeCommands('claude', const []);
    await tester.pumpWidget(wrap(h.build(history: history, commands: commands), Brightness.light));
    final field = find.byType(CupertinoTextField);
    await tester.tap(field);
    await tester.enterText(field, '/');
    await tester.pump();
    h.controller.selection = const TextSelection.collapsed(offset: 0);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(h.controller.text, '/');
    expect(history.value.index, isNull);
  });

  testWidgets('露出小終端、輸入框是空的：方向鍵、回車、Esc、Tab 轉給 CLI，螢幕鍵盤的換行鍵當成回車', (tester) async {
    await phone(tester);
    final h = Harness();
    final passed = <KeyId>[];
    await tester.pumpWidget(wrap(h.build(onPassKey: passed.add), Brightness.light));
    final field = find.byType(CupertinoTextField);
    await tester.tap(field);
    await tester.pump();
    for (final key in [
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.enter,
      LogicalKeyboardKey.escape,
      LogicalKeyboardKey.tab,
    ]) {
      await tester.sendKeyEvent(key);
    }
    expect(passed, [KeyId.down, KeyId.up, KeyId.enter, KeyId.esc, KeyId.tab]);
    await tester.enterText(field, '\n');
    await tester.pump();
    expect(passed.last, KeyId.enter);
    expect(h.controller.text, '');
    // 有字時照常是輸入框自己的按鍵。
    await tester.enterText(field, '好');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    expect(passed, hasLength(6));
    // 沒有露出小終端：不轉。
    h.controller.clear();
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    expect(passed, hasLength(6));
  });

  for (final brightness in lightOnly) {
    testWidgets('輸入卡（${brightness.name}）：空著、有字、工作中', (tester) async {
      await phone(tester);
      final h = Harness();
      const lead = OptionChip(text: 'Manual', label: '审批模式：Manual', look: ChipLook.mode, onTap: _noop);
      const trail = OptionChip(text: 'Opus 5.5', label: '模型：Opus 5.5', look: ChipLook.model, onTap: _noop);
      await tester.pumpWidget(wrap(h.build(lead: lead, trail: trail), brightness));
      await tester.pumpAndSettle();
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/composer_${brightness.name}.png'));
      h.controller.text = '跑一下测试，看看哪里有问题';
      await tester.pumpWidget(wrap(h.build(lead: lead, trail: trail, busy: true, working: true), brightness));
      await tester.pumpAndSettle();
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/composer_queue_${brightness.name}.png'));
      h.controller.clear();
      // 中斷鍵剛出現的 0.6 秒是淡的，之後 150ms 淡入（先畫出中斷鍵，計時從那時開始）。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pumpAndSettle();
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/composer_busy_${brightness.name}.png'));
    });
  }

  testWidgets('提示文字照狀態寫', (tester) async {
    await phone(tester);
    final h = Harness();
    await tester.pumpWidget(wrap(h.build(canInput: false, blocked: '正在连接…'), Brightness.light));
    expect(find.text('正在连接…'), findsOneWidget);
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    expect(find.text('下一步要做什么…'), findsOneWidget);
    await tester.pumpWidget(wrap(h.build(working: true, busy: true), Brightness.light));
    expect(find.text('工作中，发送会排队…'), findsOneWidget);
    await tester.pumpWidget(wrap(h.build(working: true, pending: true), Brightness.light));
    expect(find.text('在等你选择，发送会排队…'), findsOneWidget);
    await tester.pumpWidget(wrap(h.build(agent: 'shell'), Brightness.light));
    expect(find.text('输入命令…'), findsOneWidget);
    await tester.pumpWidget(wrap(h.build(agent: 'gemini'), Brightness.light));
    expect(find.text('输入要发送的内容…'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('空著時按不下發送；打了字送出、送成了清空', (tester) async {
    await phone(tester);
    final h = Harness();
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    expect(enabled(tester, '发送'), isFalse);
    await tester.enterText(find.byType(EditableText), '修好登录页');
    await tester.pump();
    expect(enabled(tester, '发送'), isTrue);
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pumpAndSettle();
    expect(h.sent, [('修好登录页', true)]);
    expect(h.controller.text, '');
    // 不能輸入時（連線中、輸入權在另一台）有字也按不下。
    h.controller.text = '再来一次';
    await tester.pumpWidget(wrap(h.build(canInput: false, blocked: '正在连接…'), Brightness.light));
    expect(enabled(tester, '发送'), isFalse);
  });

  testWidgets('CLI 在工作、輸入框空著：送出鍵變成中斷，剛出現的 0.6 秒按不下', (tester) async {
    await phone(tester);
    final h = Harness();
    await tester.pumpWidget(wrap(h.build(busy: true, working: true), Brightness.light));
    expect(find.bySemanticsLabel('中断（发送 Esc）'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('中断（发送 Esc）'));
    await tester.pump();
    expect(h.interrupts, 0);
    await tester.pump(const Duration(milliseconds: 650));
    await tester.tap(find.bySemanticsLabel('中断（发送 Esc）'));
    await tester.pump();
    expect(h.interrupts, 1);
    // 終端送 Ctrl+C。
    await tester.pumpWidget(wrap(h.build(busy: true, agent: 'shell'), Brightness.light));
    expect(find.bySemanticsLabel('中断（发送 Ctrl+C）'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('工作中：送出改成排隊，⚡ 現在就送進 CLI；斜杠命令照常直接送出', (tester) async {
    await phone(tester);
    final h = Harness();
    await tester.pumpWidget(
      wrap(h.build(busy: true, working: true, commands: mergeCommands('claude', const [])), Brightness.light),
    );
    await tester.enterText(find.byType(EditableText), '接着改样式');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('加入队列'));
    await tester.pumpAndSettle();
    expect(h.queued, ['接着改样式']);
    expect(h.controller.text, '');
    await tester.enterText(find.byType(EditableText), '先停一下');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('插入当前回合'));
    await tester.pumpAndSettle();
    expect(h.steered, ['先停一下']);
    await tester.enterText(find.byType(EditableText), '/compact');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('加入队列'));
    await tester.pumpAndSettle();
    expect(h.sent, [('/compact', true)]);
    expect(h.queued, ['接着改样式']);
  });

  testWidgets('CLI 剛提醒過：插入當前回合前先確認，可以取消、只粘貼或仍然送出', (tester) async {
    await phone(tester);
    final h = Harness();
    await tester.pumpWidget(wrap(h.build(working: true, pending: true), Brightness.light));
    await tester.enterText(find.byType(EditableText), '用 SQLite');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('插入当前回合'));
    await tester.pumpAndSettle();
    expect(find.textContaining('刚发出提醒'), findsOneWidget);
    expect(find.text('只粘贴'), findsNothing);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.textContaining('刚发出提醒'), findsNothing);
    expect(h.steered, isEmpty);
    await tester.tap(find.bySemanticsLabel('插入当前回合'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('仍然插入'));
    await tester.pumpAndSettle();
    expect(h.steered, ['用 SQLite']);

    // 不在工作（不排隊）時直接送出也要確認；「只粘贴」不按回車。
    await tester.pumpWidget(wrap(h.build(pending: true), Brightness.light));
    await tester.enterText(find.byType(EditableText), '1');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('只粘贴'));
    await tester.pumpAndSettle();
    expect(h.sent, [('1', false)]);
    // 提醒處理過了（pending 變回 false）：確認框收起。
    h.controller.text = '2';
    await tester.pumpWidget(wrap(h.build(pending: true), Brightness.light));
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pumpAndSettle();
    expect(find.textContaining('刚发出提醒'), findsOneWidget);
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.textContaining('刚发出提醒'), findsNothing);
  });
}

void _noop() {}
