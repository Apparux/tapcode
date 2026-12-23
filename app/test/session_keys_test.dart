// 電腦上的快捷鍵（pages/workspace.dart 的 _keys，對應 web/src/useSessionKeys.ts 與 App.tsx 的 keydown）：Alt＋↑／↓ 照會話欄
// 由上而下看得到的會話換、Alt＋Shift＋↓ 換到下一個在等你的（繞一圈）、Ctrl＋數字是第幾個置頂的、⌘K 打開與收起搜尋面板、
// Ctrl＋Shift＋F 搜索所有对话；單行的輸入框有焦點時不攔。Mac 上是 ⌘（TargetPlatformVariant）。
import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryMouseButton;
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/palette.dart';
import 'package:tap_code/pages/search_sheet.dart';
import 'package:tap_code/pages/session_tabs.dart';
import 'package:tap_code/ui/context_menu.dart' show contextMenuOpen;
import 'package:tap_code/ui/menu_focus.dart' show MenuFocus;
import 'package:tap_code/pages/workspace.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart';

final _now = DateTime(2100).millisecondsSinceEpoch;

Session _session(String id, String name, {int age = 0, Map<String, Object?> extra = const {}}) => Session.fromJson({
  'id': id,
  'projectId': 'p1',
  'title': name,
  'topic': name,
  'agent': 'claude',
  'executable': 'claude',
  'args': <String>[],
  'createdAt': _now - age,
  'status': 'running',
  'exitCode': null,
  'cli': {'state': 'idle', 'since': 1},
  ...extra,
});

/// 會話欄由上而下：置頂的「置顶的会话」，web-app 資料夾裡按會話名排序（第一个、第三个、第二个；汉字码位 一 < 三 < 二）。第一個在等你。
final _sessions = [
  _session(
    'one',
    '第一个',
    age: 9,
    extra: {
      'cli': {'state': 'waiting', 'since': 1},
    },
  ),
  _session('two', '第二个', age: 8),
  _session('three', '第三个', age: 7),
  _session('pin', '置顶的会话', age: 20, extra: {'pinnedAt': 5}),
];

Future<(PagesWorkspace, Prefs)> _open(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final workspace = PagesWorkspace(PagesApi({}), sessions: _sessions);
  // 上次看的是第三個。
  final prefs = Prefs.memory({'lastSession': 'three'});
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans),
      builder: (context, child) => UiScale(
        touch: false,
        child: TapThemeScope(brightness: Brightness.light, child: child!),
      ),
      home: WorkspacePage(workspace: workspace, prefs: prefs),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  return (workspace, prefs);
}

Future<void> _finish(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  // 會話串流連線的逾時（10 秒）走完。
  await tester.pump(const Duration(seconds: 11));
}

/// 按住幾個修飾鍵按一個鍵。
Future<void> _chord(WidgetTester tester, List<LogicalKeyboardKey> modifiers, LogicalKeyboardKey key) async {
  for (final modifier in modifiers) {
    await tester.sendKeyDownEvent(modifier);
  }
  await tester.sendKeyEvent(key);
  for (final modifier in modifiers.reversed) {
    await tester.sendKeyUpEvent(modifier);
  }
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  testWidgets('Alt＋↑／↓ 照會話欄由上而下換會話，到頭了不繞回；Alt＋Shift＋↓ 換到在等你的', (tester) async {
    final (_, prefs) = await _open(tester);
    expect(prefs.lastSession, 'three');
    await _chord(tester, [LogicalKeyboardKey.altLeft], LogicalKeyboardKey.arrowDown);
    expect(prefs.lastSession, 'two');
    await _chord(tester, [LogicalKeyboardKey.altLeft], LogicalKeyboardKey.arrowDown);
    expect(prefs.lastSession, 'two');
    await _chord(tester, [LogicalKeyboardKey.altLeft], LogicalKeyboardKey.arrowUp);
    expect(prefs.lastSession, 'three');
    await _chord(tester, [LogicalKeyboardKey.altLeft], LogicalKeyboardKey.arrowUp);
    expect(prefs.lastSession, 'one');
    await _chord(tester, [LogicalKeyboardKey.altLeft], LogicalKeyboardKey.arrowUp);
    // 置頂的在最上面，再往上按不繞回。
    expect(prefs.lastSession, 'pin');
    await _chord(tester, [LogicalKeyboardKey.altLeft], LogicalKeyboardKey.arrowUp);
    expect(prefs.lastSession, 'pin');
    await _chord(tester, [LogicalKeyboardKey.altLeft, LogicalKeyboardKey.shiftLeft], LogicalKeyboardKey.arrowDown);
    expect(prefs.lastSession, 'one');
    // 換過的都開了標籤（放在剛才看的右邊）。
    expect(prefs.tabs.ids, containsAll(['three', 'two', 'one', 'pin']));
    await _finish(tester);
  });

  testWidgets('Ctrl＋1 是第一個置頂的會話；沒有那一個時不攔', (tester) async {
    final (_, prefs) = await _open(tester);
    await _chord(tester, [LogicalKeyboardKey.controlLeft], LogicalKeyboardKey.digit1);
    expect(prefs.lastSession, 'pin');
    await _chord(tester, [LogicalKeyboardKey.controlLeft], LogicalKeyboardKey.digit2);
    expect(prefs.lastSession, 'pin');
    await _finish(tester);
  });

  testWidgets('Mac 上是 ⌘：⌘K 打開搜尋面板（右邊標快捷鍵、底部一行提示），再按一次收起；⌘⇧F 搜索所有对话', (tester) async {
    await _open(tester);
    await _chord(tester, [LogicalKeyboardKey.metaLeft], LogicalKeyboardKey.keyK);
    expect(find.byType(Palette), findsOneWidget);
    expect(find.text('⌥↑↓'), findsOneWidget);
    expect(find.text('切换会话'), findsOneWidget);
    expect(find.text('⌘1–9'), findsOneWidget);
    expect(find.text('⌘⇧F'), findsOneWidget);
    // 置頂的會話標 ⌘1。
    expect(find.text('⌘1'), findsOneWidget);
    await _chord(tester, [LogicalKeyboardKey.metaLeft], LogicalKeyboardKey.keyK);
    expect(find.byType(Palette), findsNothing);
    await _chord(tester, [LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.shiftLeft], LogicalKeyboardKey.keyF);
    expect(find.byType(SearchSheet), findsOneWidget);
    // 面板開著時再按 ⌘K：換成搜尋面板。
    await _chord(tester, [LogicalKeyboardKey.metaLeft], LogicalKeyboardKey.keyK);
    expect(find.byType(SearchSheet), findsNothing);
    expect(find.byType(Palette), findsOneWidget);
    await _finish(tester);
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  testWidgets('搜尋面板的搜尋框（單行）有焦點時 Alt＋↓ 不換會話', (tester) async {
    final (_, prefs) = await _open(tester);
    await _chord(tester, [LogicalKeyboardKey.controlLeft], LogicalKeyboardKey.keyK);
    expect(find.byType(Palette), findsOneWidget);
    await _chord(tester, [LogicalKeyboardKey.altLeft], LogicalKeyboardKey.arrowDown);
    expect(prefs.lastSession, 'three');
    await _finish(tester);
  });

  testWidgets('右鍵選單開著時 Alt＋↓ 不換會話（收起之後才換）', (tester) async {
    final (_, prefs) = await _open(tester);
    final tab = find.descendant(of: find.byType(SessionTabs), matching: find.bySemanticsLabel('第三个'));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    await mouse.addPointer(location: tester.getCenter(tab));
    await mouse.down(tester.getCenter(tab));
    await mouse.up();
    await mouse.removePointer();
    // 選單在這一格才畫出來，下一格起淡入（160ms）。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(contextMenuOpen, isTrue);
    expect(find.bySemanticsLabel('关闭标签（继续运行）'), findsOneWidget);
    await _chord(tester, [LogicalKeyboardKey.altLeft], LogicalKeyboardKey.arrowDown);
    expect(prefs.lastSession, 'three');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    // 收起時先淡出（menu-out，120ms），做完才從 Overlay 拿掉：動畫從下一格才開始算時間，先推一格再推 300ms。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.bySemanticsLabel('关闭标签（继续运行）'), findsNothing);
    expect(contextMenuOpen, isFalse);
    await _chord(tester, [LogicalKeyboardKey.altLeft], LogicalKeyboardKey.arrowDown);
    expect(prefs.lastSession, 'two');
    await _finish(tester);
  });

  testWidgets('從按鈕拉出的選單換到確認（焦點在選單裡）時 Alt＋↓ 不換會話，收起之後才換', (tester) async {
    final (_, prefs) = await _open(tester);
    await tester.tap(find.bySemanticsLabel('更多操作').hitTestable().first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // 最上層：焦點還在原處（網頁端打開時不搬焦點），快捷鍵照常（這裡不按，免得換走會話）。
    expect(MenuFocus.holds(FocusManager.instance.primaryFocus?.context), isFalse);
    await tester.tap(find.text('结束会话…'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(MenuFocus.holds(FocusManager.instance.primaryFocus?.context), isTrue);
    await _chord(tester, [LogicalKeyboardKey.altLeft], LogicalKeyboardKey.arrowDown);
    expect(prefs.lastSession, 'three');
    // Esc 回到清單（焦點放回第一項，還在選單裡），再按一次收起。
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(MenuFocus.holds(FocusManager.instance.primaryFocus?.context), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('结束会话…'), findsNothing);
    await _chord(tester, [LogicalKeyboardKey.altLeft], LogicalKeyboardKey.arrowDown);
    expect(prefs.lastSession, 'two');
    await _finish(tester);
  });
}
