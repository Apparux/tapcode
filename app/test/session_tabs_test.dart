// 電腦版的標籤列（pages/session_tabs.dart，對應 web/src/TabBar.tsx、tabbar.css）與它在工作區裡怎麼用（pages/workspace.dart，
// 對應 App.tsx 的 tabs）：
// - 寬度、浮起的底色、方案組的「统」A、B、新会话標籤、會話頂欄的按鈕併在右邊；截圖跟網頁端在 1280×860 量的比（左邊 272
//   是會話欄的位置，這裡只畫底色）。
// - 點標籤換過去；X 與中鍵一律直接關標籤（會話繼續運行）；右鍵選單保留「结束会话…」（0.6 秒後才按得下）；拖動排序。
// - 工作區：換會話就開標籤（放在剛才看的右邊）、關掉正在看的換到右邊那個、全部關掉留在首頁並記在偏好裡。
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/events.dart' show Link;
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/tabs.dart';
import 'package:tap_code/pages/session/topbar.dart';
import 'package:tap_code/pages/session_tabs.dart';
import 'package:tap_code/pages/sidebar.dart' show Sidebar;
import 'package:tap_code/pages/workspace.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/glyph.dart' show GlyphState;
import 'package:tap_code/ui/notch_frame.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'pages_fakes.dart';

final _now = DateTime(2100).millisecondsSinceEpoch;

Session _session(
  String id,
  String title, {
  String agent = 'claude',
  String? name,
  Map<String, Object?>? compare,
  int age = 0,
  String status = 'running',
}) => Session.fromJson({
  'id': id,
  'projectId': 'p1',
  'title': title,
  // 對話主題（網頁端量的那幾個會話的標題都是假的 Claude Code 第一句話）；終端照開的時候的標題。
  'topic': agent == 'shell' ? null : title,
  'name': ?name,
  'agent': agent,
  'executable': agent,
  'args': <String>[],
  'createdAt': _now - age,
  'status': status,
  'exitCode': status == 'running' ? null : 0,
  'compare': ?compare,
  'cli': {'state': 'idle', 'since': 1},
});

final _first = _session('first', '跑一下测试，看看哪里有问题', age: 9);
final _shell = _session('shell', 'root@VM-08ad1a43-912f-465e-83c4-779fdf43a446: /p', agent: 'shell', age: 8);
final _style = _session('style', '跑一下测试，看看哪里有问题', name: '整理登录页的样式', age: 7);
final _planA = _session('planA', '跑一下测试，看看哪里有问题', compare: {'id': 'g1', 'plan': 'A', 'plans': 2}, age: 6);
final _planB = _session('planB', '跑一下测试，看看哪里有问题', compare: {'id': 'g1', 'plan': 'B', 'plans': 2}, age: 5);
final _lead = _session(
  'lead',
  '统筹：登录失败时自动重试',
  name: '统筹：登录失败时自动重试',
  compare: {'id': 'g1', 'plan': '', 'plans': 2, 'lead': true},
  age: 4,
);
final _sort = _session('sort', '跑一下测试，看看哪里有问题', name: '修复会话列表的排序', age: 3);
final _everyone = [_first, _shell, _style, _planA, _planB, _lead, _sort];

/// 標籤列做了什麼（給測試看）。
class _Calls {
  final selected = <String>[];
  final closed = <List<String>>[];
  final ended = <List<String>>[];
  final kept = <(List<String>, String)>[];
  final moved = <(List<String>, int)>[];
  var created = 0;
}

/// 1280 寬、滑鼠操作：左邊 272 是會話欄的位置（只畫底色），右邊是會話頂欄那一行（標籤在左、按鈕在右）。
Future<_Calls> _show(
  WidgetTester tester, {
  List<Session>? open,
  String? active = 'style',
  bool draft = false,
  Brightness brightness = Brightness.light,
  double height = 120,
  ValueNotifier<String?>? browse,
}) async {
  tester.view.physicalSize = Size(1280, height);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final calls = _Calls();
  final sessions = open ?? [_first, _shell, _style, _planA, _planB, _sort];
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: brightness),
      builder: (context, child) => UiScale(
        touch: false,
        child: TapThemeScope(brightness: brightness, child: child!),
      ),
      home: Builder(
        builder: (context) {
          final c = TapTheme.colorsOf(context);
          final tabs = SessionTabs(
            sessions: sessions,
            everyone: _everyone,
            placeOf: (_) => 'web-app',
            activeId: active,
            onSelect: calls.selected.add,
            onClose: calls.closed.add,
            onEnd: (ids) async => calls.ended.add(ids),
            onKeepOnly: (ids, focus) => calls.kept.add((ids, focus)),
            onMove: (ids, index) => calls.moved.add((ids, index)),
            onNew: () => calls.created++,
            draft: draft ? (active: active == null, onClose: () {}) : null,
            browse: browse,
          );
          return ColoredBox(
            color: c.bg,
            child: NotchFrame(
              // 有 [browse] 時照正式的電腦版用外框（標籤的突出由它畫），其他照主題自己畫標籤列時的樣子。
              tone: browse == null ? null : (chrome: c.sidebarBg, page: c.bg, line: c.border),
              side: 272 * desktopPx,
              active: active,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    width: 272 * desktopPx,
                    decoration: BoxDecoration(
                      color: c.sidebarBg,
                      border: Border(right: BorderSide(color: c.sidebarBorder)),
                    ),
                  ),
                  Expanded(
                    child: NotchPage(
                      bar: 46 * desktopPx,
                      color: c.bg,
                      child: Align(
                        alignment: Alignment.topCenter,
                        // 看著會話時頂欄併在標籤右邊；新会话頁（沒有會話）只有標籤列。
                        child: active == null
                            ? TabRow(tabs: tabs)
                            : Topbar(
                                title: '',
                                state: GlyphState.running,
                                link: Link.online,
                                subtitle: '',
                                waiting: 0,
                                onMenu: null,
                                onInspector: () {},
                                onMore: () {},
                                inspectorOpen: false,
                                view: active == 'shell' ? null : StageView.chat,
                                onView: (_) {},
                                tabs: tabs,
                              ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  return calls;
}

/// 標籤（照它的名稱找，限定在標籤列裡）。
Finder _tab(String label) => find.descendant(of: find.byType(SessionTabs), matching: find.bySemanticsLabel(label));

Future<void> _click(WidgetTester tester, Offset at, {int buttons = kPrimaryButton}) async {
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse, buttons: buttons);
  await mouse.addPointer(location: at);
  await mouse.down(at);
  await tester.pump();
  await mouse.up();
  await tester.pump();
  await mouse.removePointer();
}

void main() {
  testWidgets('在會話欄翻看時，標籤的突出移到那個會話的標籤，沒開著標籤的沒有突出；標籤都不移動', (tester) async {
    final browse = ValueNotifier<String?>(null);
    addTearDown(browse.dispose);
    final calls = await _show(tester, open: [_first, _style, _sort], browse: browse);
    NotchLip? lip() => tester.allRenderObjects.whereType<RenderNotchFrame>().first.debugShape.tab;
    double left(String label) => tester.getRect(_tab(label)).left;
    // 突出的範圍從那個標籤的文字左邊開始，而且只有它（放不下的文字在右側淡出，量到的右緣會超過標籤）。
    void on(String label) {
      final range = inInclusiveRange(lip()!.start, lip()!.end);
      for (final name in ['跑一下测试，看看哪里有问题', '整理登录页的样式', '修复会话列表的排序']) {
        expect(left(name), name == label ? range : isNot(range), reason: name);
      }
    }

    final before = left('修复会话列表的排序');
    on('整理登录页的样式');

    browse.value = 'sort';
    await tester.pump();
    on('修复会话列表的排序');
    expect(left('修复会话列表的排序'), before);

    browse.value = 'lead';
    await tester.pump();
    expect(lip(), isNull);

    browse.value = null;
    await tester.pump();
    on('整理登录页的样式');
    expect(calls.selected, isEmpty);
  });

  testWidgets('標籤列與頂欄按鈕相對排版：一般標籤等寬壓縮、方案組帶統籌與方案子鈕、「+」緊接其後且不與右側按鈕重疊', (tester) async {
    await _show(tester);
    // 舊預期寫死退役 React 網頁無邊框時的絕對座標（如最後一格 914、「+」1072、显示方式 1120 寬 78）；
    // dd2994b5 為 _ViewToggle 加上 1px 邊框後，右側按鈕組寬度增加 2px，左側彈性標籤列可用寬度相應減少 2px。
    // 改為檢查相對排版：標籤由左至右依序排列不重疊、一般標籤壓縮寬度一致、方案組結構完整、「+」與右側頂欄控制項不重疊且垂直對齊。
    Rect rect(String label) => tester.getRect(_tab(label).first);
    final first = rect('跑一下测试，看看哪里有问题');
    final shell = rect('root@VM-08ad1a43-912f-465e-83c4-779fdf43a446: /p');
    final style = rect('整理登录页的样式');
    final sort = rect('修复会话列表的排序');
    expect(first.left, moreOrLessEquals(280, epsilon: 0.5));
    expect(shell.left, greaterThan(first.right));
    expect(style.left, greaterThan(shell.right));
    // 三個一般標籤被等比例壓縮，左緣間距一致。
    expect(style.left - shell.left, closeTo(shell.left - first.left, 0.5));

    // 方案組的 tab-main 後面緊接著「统」與方案 B（不重疊），之後才是最後一個一般標籤與「新建会话」按鈕。
    final plans = tester.getRect(
      find.descendant(of: find.byType(SessionTabs), matching: find.bySemanticsLabel('跑一下测试，看看哪里有问题')).at(1),
    );
    final lead = tester.getRect(_tab('统筹'));
    final planB = tester.getRect(_tab('方案 B'));
    final plus = tester.getRect(_tab('新建会话'));
    expect(plans.left, greaterThan(style.right));
    expect(plans.width, greaterThan(80));
    expect(lead.left, closeTo(plans.right, 1.0));
    expect(planB.left, greaterThanOrEqualTo(lead.right));
    expect(sort.left, greaterThan(planB.right));
    expect(plus.left, greaterThan(sort.right));
    expect(plus.width, moreOrLessEquals(30, epsilon: 0.5));
    expect(plus.height, moreOrLessEquals(30, epsilon: 0.5));

    // 會話頂欄右側三顆控制項：依序排列不重疊、垂直置中對齊，最右側按鈕距離 1280 視窗右緣 8px。
    final toggle = tester.getRect(find.bySemanticsLabel('显示方式'));
    final more = tester.getRect(find.bySemanticsLabel('更多操作'));
    final inspector = tester.getRect(find.bySemanticsLabel('展开右侧栏（详情、改动、文件、Git、终端）'));
    expect(toggle.left, greaterThanOrEqualTo(plus.right));
    expect(more.left - toggle.right, closeTo(2, 0.6));
    expect(inspector.left - more.right, closeTo(8, 0.6));
    expect(1280 - inspector.right, closeTo(8, 0.6));
    expect(more.center.dy, closeTo(toggle.center.dy, 0.5));
    expect(inspector.center.dy, closeTo(toggle.center.dy, 0.5));
  });

  testWidgets('標籤放得下時「+」緊接在最後一個標籤後面（`.tabbar-list` 只有標籤那麼寬），不在最右', (tester) async {
    final calls = await _show(tester, open: [_first, _shell], active: 'first');
    // desk-tabs2-desktop-light.txt：div.tabbar-list [272,0 418×46]（左右 8、兩個 200、隔 2），button.tabbar-new [692,8 30×30]。
    expect(tester.getRect(_tab('跑一下测试，看看哪里有问题').first).left, moreOrLessEquals(280, epsilon: 0.5));
    expect(tester.getRect(_tab('新建会话')), rectMoreOrLessEquals(const Rect.fromLTWH(692, 8, 30, 30), epsilon: 0.5));
    await tester.tap(_tab('新建会话'));
    await tester.pump();
    expect(calls.created, 1);
  });

  testWidgets('新会话頁只有一個「新会话」標籤時「+」也接在它後面', (tester) async {
    await _show(tester, open: const [], active: null, draft: true);
    expect(tester.getRect(_tab('新建会话')).left, moreOrLessEquals(272 + 8 + 200 + 8 + 2, epsilon: 0.5));
  });

  for (final brightness in Brightness.values) {
    // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
    if (brightness == Brightness.light) {
      testWidgets('截圖：兩個標籤，「+」接在後面（${brightness.name}）', (tester) async {
        await _show(tester, open: [_first, _shell], active: 'first', brightness: brightness);
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/tabs_two_desktop_${brightness.name}.png'),
        );
      });
    }

    testWidgets('截圖：一般的標籤、方案組、作用中的那一個（${brightness.name}）', (tester) async {
      await _show(tester, brightness: brightness);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/tabs_desktop_${brightness.name}.png'));
    });
  }

  testWidgets('截圖：新会话頁開著時最後一個是「新会话」標籤，沒有會話的按鈕', (tester) async {
    await _show(tester, active: null, draft: true);
    expect(_tab('新会话'), findsOneWidget);
    expect(find.bySemanticsLabel('更多操作'), findsNothing);
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/tabs_draft_desktop_light.png'));
  });

  // 網頁端標籤列的 title（tab-titles.mjs 量的）：瀏覽器在游標停住時於游標下面浮出；App 照同樣的時機與位置自己畫（ui/title_tip.dart）。
  testWidgets('滑鼠停在標籤上 1.5 秒，游標下面浮出說明（網頁端的 title）；在同一個標籤裡移動不跟著移；按下、移開收起', (tester) async {
    await _show(tester);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(1000, 100));
    addTearDown(mouse.removePointer);
    final tab = tester.getRect(_tab('整理登录页的样式'));
    final at = tab.center;
    await mouse.moveTo(at);
    await tester.pump(const Duration(milliseconds: 1400));
    // 停住不到 1.5 秒還沒有（macOS 的系統提示的延遲）。
    expect(find.text('整理登录页的样式 · web-app · 运行中'), findsNothing);
    await tester.pump(const Duration(milliseconds: 150));
    final tip = find.text('整理登录页的样式 · web-app · 运行中');
    expect(tip, findsOneWidget);
    // 框的左緣對著游標，上緣在游標下面 20（字在框裡左 7、上 3，框線 1）。
    final text = tester.getRect(tip);
    expect(text.left - at.dx, moreOrLessEquals(7 + 1, epsilon: 0.5));
    expect(text.top - at.dy, moreOrLessEquals(20 + 3 + 1, epsilon: 1));
    // 浮出之後在同一個標籤裡移動：照樣留著、不跟著移。
    await mouse.moveTo(at + const Offset(12, 2));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.getRect(tip), text);
    // 按下收起；按過之後停多久都不再浮出，移出再移進才會。
    await mouse.down(at + const Offset(12, 2));
    await tester.pump();
    expect(tip, findsNothing);
    await mouse.up();
    await tester.pump(const Duration(milliseconds: 1500));
    expect(tip, findsNothing);
    await mouse.moveTo(const Offset(1000, 100));
    await tester.pump();
    await mouse.moveTo(at);
    await tester.pump(const Duration(milliseconds: 1600));
    expect(tip, findsOneWidget);
    // 按鍵盤收起（不攔下那個鍵）。
    await tester.sendKeyEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(tip, findsNothing);
    // 移開再移進：又浮出；移開收起。
    await mouse.moveTo(const Offset(1000, 100));
    await tester.pump();
    await mouse.moveTo(at);
    await tester.pump(const Duration(milliseconds: 1600));
    expect(tip, findsOneWidget);
    await mouse.moveTo(const Offset(1000, 100));
    await tester.pump();
    expect(tip, findsNothing);
    // 關閉鈕、方案的字母、「+」各有自己的說明（照網頁端的 title）。
    Future<void> hover(Finder target, String message) async {
      await mouse.moveTo(tester.getCenter(target));
      await tester.pump(const Duration(milliseconds: 1600));
      expect(find.text(message), findsOneWidget, reason: message);
      await mouse.moveTo(const Offset(1000, 100));
      await tester.pump();
    }

    await hover(_tab('关闭「整理登录页的样式」的标签'), '关闭标签（继续运行）');
    await hover(_tab('方案 B'), '方案 B · Claude Code · 运行中');
    await hover(_tab('新建会话'), '新建会话');
  });

  testWidgets('觸控不浮出說明；說明也在無障礙說明裡（關閉鈕的 hint 是網頁端的 title）', (tester) async {
    await _show(tester);
    final finger = await tester.startGesture(tester.getCenter(_tab('整理登录页的样式')));
    await tester.pump(const Duration(milliseconds: 1500));
    expect(find.text('整理登录页的样式 · web-app · 运行中'), findsNothing);
    await finger.cancel();
    final close = tester.getSemantics(_tab('关闭「整理登录页的样式」的标签'));
    expect(close.hint, '关闭标签（继续运行）');
  });

  for (final brightness in lightOnly) {
    testWidgets('截圖：滑鼠停在標籤上浮出的說明（${brightness.name}）', (tester) async {
      await _show(tester, brightness: brightness);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(1000, 100));
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(_tab('整理登录页的样式')));
      await tester.pump(const Duration(milliseconds: 1600));
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('goldens/tabs_title_desktop_${brightness.name}.png'),
      );
    });
  }

  testWidgets('點標籤換過去；點方案的字母看那個方案（還沒打開的也行）', (tester) async {
    final calls = await _show(tester);
    await _click(tester, tester.getCenter(_tab('修复会话列表的排序')));
    expect(calls.selected, ['sort']);
    await _click(tester, tester.getCenter(_tab('统筹')));
    expect(calls.selected.last, 'lead');
    await _click(tester, tester.getCenter(_tab('方案 B')));
    expect(calls.selected.last, 'planB');
  });

  testWidgets('X：無論已結束或運行中一律直接關閉標籤（繼續運行）；結束會話保留在右鍵選單並先確認', (tester) async {
    final ended = _session('first', '跑一下测试，看看哪里有问题', age: 9, status: 'exited');
    final calls = await _show(tester, open: [ended, _style], active: 'style', height: 300);
    // 滑過才看得到 X，看不到時照樣按得到。
    await tester.tap(find.bySemanticsLabel('关闭「跑一下测试，看看哪里有问题」的标签'));
    await tester.pump();
    expect(calls.closed, [
      ['first'],
    ]);
    // 運行中的會話點 X 直接關閉標籤，不彈「结束会话」確認、不結束進程。
    await tester.tap(find.bySemanticsLabel('关闭「整理登录页的样式」的标签'));
    await tester.pump();
    expect(calls.closed, [
      ['first'],
      ['style'],
    ]);
    expect(calls.ended, isEmpty);
    expect(find.text('结束会话？CLI 进程会立即终止，保留的输出仍可查看。'), findsNothing);

    // 右鍵選單仍保留「结束会话…」，0.6 秒後確認才結束進程。
    await _click(tester, tester.getCenter(_tab('整理登录页的样式')), buttons: kSecondaryMouseButton);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.bySemanticsLabel('结束会话…'));
    // LevelMotion 換層淡入（240ms）：先走一格啟動過場，再走 300ms 完成淡入（此時未滿 600ms，確認鍵仍停用）。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('结束会话？CLI 进程会立即终止，保留的输出仍可查看。'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('结束会话').last);
    await tester.pump();
    expect(calls.ended, isEmpty);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.tap(find.bySemanticsLabel('结束会话').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    expect(calls.ended, [
      ['style'],
    ]);
    expect(find.text('结束会话？CLI 进程会立即终止，保留的输出仍可查看。'), findsNothing);
  });

  testWidgets('右鍵選單：关闭标签（继续运行）、关闭其他标签、关闭右侧标签，結束會話排最後', (tester) async {
    final calls = await _show(tester, height: 300);
    await _click(tester, tester.getCenter(_tab('整理登录页的样式')), buttons: kSecondaryMouseButton);
    await tester.pump(const Duration(milliseconds: 200));
    final labels = [
      for (final label in ['关闭标签（继续运行）', '关闭其他标签', '关闭右侧标签', '结束会话…']) tester.getRect(find.bySemanticsLabel(label)).top,
    ];
    expect(labels, orderedEquals([...labels]..sort()));
    await tester.tap(find.bySemanticsLabel('关闭右侧标签'));
    await tester.pump();
    expect(calls.kept.single.$1, ['first', 'shell', 'style']);
    expect(calls.kept.single.$2, 'style');
    // 方案組的選單：整組一起關。
    await _click(tester, tester.getCenter(_tab('方案 B')) - const Offset(80, 0), buttons: kSecondaryMouseButton);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.bySemanticsLabel('关闭这组方案的标签（继续运行）'));
    await tester.pump();
    expect(calls.closed.single, ['planA', 'planB']);
  });

  testWidgets('中鍵只關標籤（會話繼續運行）', (tester) async {
    final calls = await _show(tester);
    await _click(tester, tester.getCenter(_tab('修复会话列表的排序')), buttons: kMiddleMouseButton);
    expect(calls.closed, [
      ['sort'],
    ]);
    expect(calls.selected, isEmpty);
  });

  testWidgets('拖動排序：移出 5 才算拖，被越過的讓位，放開時才換位置（不算點選）', (tester) async {
    final calls = await _show(tester);
    final start = tester.getCenter(_tab('跑一下测试，看看哪里有问题').first);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: start);
    await mouse.down(start);
    await tester.pump();
    await mouse.moveBy(const Offset(3, 0));
    await tester.pump();
    // 還沒移出 5：標籤不動。
    expect(
      tester.getRect(_tab('root@VM-08ad1a43-912f-465e-83c4-779fdf43a446: /p')).left,
      moreOrLessEquals(430, epsilon: 0.5),
    );
    await mouse.moveBy(const Offset(327, 0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    // 第一個拖到第二、第三個後面（中心越過它們的中線）：被越過的往左讓一個標籤寬（148 加上空隙 2），拖的跟著指標。
    expect(
      tester.getRect(_tab('root@VM-08ad1a43-912f-465e-83c4-779fdf43a446: /p')).left,
      moreOrLessEquals(280, epsilon: 0.5),
    );
    expect(tester.getRect(_tab('整理登录页的样式')).left, moreOrLessEquals(430, epsilon: 0.5));
    // 拖著的那一個畫在最上面（排在最後）。
    expect(tester.getRect(_tab('跑一下测试，看看哪里有问题').last).left, moreOrLessEquals(610, epsilon: 0.5));
    await mouse.up();
    await tester.pump();
    expect(calls.moved.single.$1, ['first']);
    expect(calls.moved.single.$2, 2);
    expect(calls.selected, isEmpty);
    await mouse.removePointer();
  });

  group('工作區', () {
    Future<(PagesWorkspace, Prefs)> open(WidgetTester tester, {Prefs? prefs}) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final workspace = PagesWorkspace(PagesApi({}), sessions: [_first, _style, _sort]);
      final saved = prefs ?? Prefs.memory();
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans),
          builder: (context, child) => UiScale(
            touch: false,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: WorkspacePage(workspace: workspace, prefs: saved),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      return (workspace, saved);
    }

    Future<void> finish(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      // 會話串流連線的逾時（10 秒）走完。
      await tester.pump(const Duration(seconds: 11));
    }

    testWidgets('換會話就開標籤（放在剛才看的右邊），記在偏好裡；關掉正在看的換到右邊那個', (tester) async {
      final (_, prefs) = await open(tester);
      // 打開時是最近有動靜、還在跑的那一個（修复会话列表的排序）。
      expect(prefs.tabs.ids, ['sort']);
      await tester.tap(find.descendant(of: find.byType(Sidebar), matching: find.bySemanticsLabel('跑一下测试，看看哪里有问题')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(prefs.tabs.ids, ['sort', 'first']);
      await tester.tap(find.descendant(of: find.byType(Sidebar), matching: find.bySemanticsLabel('整理登录页的样式')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(prefs.tabs.ids, ['sort', 'first', 'style']);
      expect(_tab('整理登录页的样式'), findsOneWidget);
      // 中鍵關掉別的標籤：正在看的不變。
      await _click(tester, tester.getCenter(_tab('修复会话列表的排序')), buttons: kMiddleMouseButton);
      await tester.pump(const Duration(milliseconds: 300));
      expect(prefs.tabs.ids, ['first', 'style']);
      // 關掉正在看的（最右邊那個）：換到左邊那個。
      await _click(tester, tester.getCenter(_tab('整理登录页的样式')), buttons: kMiddleMouseButton);
      await tester.pump(const Duration(milliseconds: 300));
      expect(prefs.tabs.ids, ['first']);
      expect(prefs.lastSession, 'first');
      // 全部關掉：留在首頁，只剩「新会话」標籤；記成空的清單（下次打開留在首頁）。
      await _click(tester, tester.getCenter(_tab('跑一下测试，看看哪里有问题')), buttons: kMiddleMouseButton);
      await tester.pump(const Duration(milliseconds: 300));
      expect(prefs.tabs.ids, isEmpty);
      expect(prefs.tabsParked, isTrue);
      expect(_tab('新会话'), findsOneWidget);
      await finish(tester);
    });

    testWidgets('上次把標籤全部關掉了：打開時留在新會話的首頁', (tester) async {
      final prefs = Prefs.memory({'lastSession': 'style'})..tabs = TabState.empty;
      await open(tester, prefs: prefs);
      expect(_tab('新会话'), findsOneWidget);
      expect(prefs.tabs.ids, isEmpty);
      await finish(tester);
    });
  });
}
