// 目標：對話上方那一行與點開的內容（GoalBar）、設定與修改目標的面板（GoalSheet）。照網頁端量的數字比位置與大小
// （app/tool/spec/measure.mjs 的 status-goal* 情境，手機 402×874），點了發生
// 什麼，與淺色、深色的截圖（goldens/goal_open_*：點開的那一行，跟 status-goal-open-phone-*.png 比；goldens/goal_sheet_*：
// 修改目標的面板，跟 status-goal-edit-phone-*.png 比）。資料跟網頁端注入的同一份：目標「移动端登录体验可用」，三條完成
// 條件勾了第一條；工作區改了 2 個檔案，最近一輪測試通過。那一行在頂欄（44 高）下面 6。
// 電腦版：那一行跟對話欄同寬、置中（`.goal-bar` 的 `width: var(--column)`），對話右上角的搜尋圓鈕
// 照網頁端在整個對話區的右上角（`.chat-find-open` 照 `.chat` 定位，跟那一行同一高）；會話區窄、觸控時圓鈕放在那一行下面
// （網頁端這時被那一行蓋住）。數字照 status-goal-desktop-light.txt（ROOT=page；會話區從 x=272、y=46 起，1008×814）；
// 截圖 goldens/goal_desktop_*，跟 status-goal-desktop-*.png 裁掉會話欄與標籤列的那一塊比。
import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/review.dart';
import 'package:tap_code/logic/turn_result.dart';
import 'package:tap_code/logic/view_prefs.dart' show chatColumn;
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/goal.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'conversation_test.dart' show Fixed, conversation;
import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'login_test.dart' show enabled, phone, wrap;

const goal = Goal(
  text: '移动端登录体验可用',
  conditions: [
    GoalCondition(id: 'c1', text: 'iOS 与 Android 布局正常', done: true),
    GoalCondition(id: 'c2', text: '错误提示清楚'),
    GoalCondition(id: 'c3', text: '登录相关测试通过'),
  ],
);

const GoalEvidence evidence = (files: 2, tests: TestStatus.pass, counts: null, tasks: null);

/// 截圖的那一塊：整個畫面（402×874，1 倍）。點開的內容畫在這一塊自己的 Overlay 裡，才截得到。
const shot = ValueKey('goal-shot');

class Calls {
  final list = <String>[];
}

Widget barScene(Calls calls, {Goal shown = goal, bool auto = false, bool busy = false, GoalEvidence? proof}) =>
    RepaintBoundary(
      key: shot,
      child: Overlay(
        initialEntries: [
          OverlayEntry(
            builder: (context) => ColoredBox(
              color: TapTheme.colorsOf(context).bg,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // 頂欄的位置（44 高）。
                  const SizedBox(height: 44),
                  GoalBar(
                    goal: shown,
                    auto: auto,
                    busy: busy,
                    evidence: proof ?? evidence,
                    onCheck: (id, done) => calls.list.add('勾 $id $done'),
                    onEdit: () => calls.list.add('编辑'),
                    onSend: () => calls.list.add('放进输入框'),
                    onResult: () => calls.list.add('交付卡'),
                  ),
                  const Expanded(child: SizedBox()),
                ],
              ),
            ),
          ),
        ],
      ),
    );

Future<void> showBar(
  WidgetTester tester,
  Calls calls, {
  Brightness brightness = Brightness.light,
  Goal shown = goal,
  bool auto = false,
  bool busy = false,
  GoalEvidence? proof,
}) async {
  await phone(tester);
  // 先拿掉上一個情境（同一個測試裡換資料時，點開的狀態不沿用）。
  await tester.pumpWidget(const SizedBox());
  await tester.pumpWidget(wrap(barScene(calls, shown: shown, auto: auto, busy: busy, proof: proof), brightness));
  await tester.pumpAndSettle();
}

Future<void> open(WidgetTester tester) async {
  await tester.tap(find.bySemanticsLabel(RegExp(r'^(自动)?目标：')));
  await tester.pumpAndSettle();
}

/// 面板要的：打開它的那一處（測試從這裡打開），記下送出去的。
class Sheet {
  final saved = <GoalDraft>[];
  var cleared = 0;
  Object? failure;
  Completer<void>? pending;
}

const opener = ValueKey('opener');

Future<void> showForm(
  WidgetTester tester,
  Sheet sheet, {
  Brightness brightness = Brightness.light,
  Goal? current,
  Goal? draft,
}) async {
  // 截圖是 1 倍（402×874），跟網頁端用縮放 1 量的參考圖比（整個畫面截 MaterialApp）。
  tester.view.physicalSize = const Size(402, 874);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(wrap(const SizedBox.expand(key: opener), brightness));
  showGoalSheet(
    tester.element(find.byKey(opener)),
    goal: current,
    draft: draft,
    onSave: (value) async {
      sheet.saved.add(value);
      if (sheet.pending case final pending?) await pending.future;
      if (sheet.failure case final failure?) throw failure;
    },
    onClear: () async {
      sheet.cleared++;
      if (sheet.failure case final failure?) throw failure;
    },
  );
  await tester.pumpAndSettle();
}

/// 終端畫面右上角的「目标 1/3」：在 `.stage` 裡離上 20、離右 26（stage 從頂欄 44 下面開始），底下是終端的底色。
Widget chipScene(Calls calls, {Goal shown = goal}) => RepaintBoundary(
  key: shot,
  child: Overlay(
    initialEntries: [
      OverlayEntry(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).bg,
          child: Padding(
            padding: const EdgeInsets.only(top: 44),
            child: Stack(
              children: [
                Positioned.fill(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
                    child: ColoredBox(color: TapTheme.colorsOf(context).termBg),
                  ),
                ),
                Positioned(
                  top: 20,
                  right: 26,
                  child: GoalChip(
                    goal: shown,
                    evidence: evidence,
                    onCheck: (id, done) => calls.list.add('勾 $id $done'),
                    onEdit: () => calls.list.add('编辑'),
                    onSend: () => calls.list.add('放进输入框'),
                    onResult: () => calls.list.add('交付卡'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ],
  ),
);

void main() {
  for (final brightness in lightOnly) {
    testWidgets('終端畫面的「目标 1/3」點開（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(chipScene(Calls()), brightness));
      await tester.pumpAndSettle();
      await open(tester);
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/goal_chip_open_${brightness.name}.png'));
    });
  }

  testWidgets('終端畫面的「目标 1/3」照網頁端：右上角 30 高、手機不寫「目标」；點開靠右往下冒，點外面收起', (tester) async {
    await phone(tester);
    final calls = Calls();
    await tester.pumpWidget(wrap(chipScene(calls), Brightness.light));
    await tester.pumpAndSettle();
    final chip = tester.getRect(find.bySemanticsLabel(RegExp(r'^目标：')));
    // 網頁端量的：[318,64 58×30]（Inter 的數字比網頁端的系統字窄，寬放寬 4）。
    expect(chip.top, 64);
    expect(chip.right, 376);
    expect(chip.height, 30);
    expect(chip.width, closeTo(58, 4));
    expect(find.text('1/3'), findsOneWidget);
    expect(find.text('目标'), findsNothing);
    await open(tester);
    final panel = tester.getRect(find.bySemanticsLabel('目标与完成条件'));
    // 寬 min(420, 402 − 24)；靠著膠囊的右緣會超出畫面左邊，這裡左邊留 12。
    expect(panel.width, 378);
    expect(panel.left, 12);
    expect(panel.top, 98);
    await tester.tap(find.bySemanticsLabel('编辑'));
    await tester.pumpAndSettle();
    expect(calls.list, ['编辑']);
    expect(find.bySemanticsLabel('目标与完成条件'), findsNothing);
    await open(tester);
    await tester.tapAt(const Offset(200, 700));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('目标与完成条件'), findsNothing);
  });

  for (final brightness in lightOnly) {
    testWidgets('點開的目標（${brightness.name}）', (tester) async {
      await showBar(tester, Calls(), brightness: brightness);
      await open(tester);
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/goal_open_${brightness.name}.png'));
    });

    testWidgets('修改目標的面板（${brightness.name}）', (tester) async {
      await showForm(tester, Sheet(), brightness: brightness, current: goal);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/goal_sheet_${brightness.name}.png'));
    });
  }

  testWidgets('那一行照網頁端：頂欄下面 6、左右 16、34 高；目標、1/3、往下的箭頭', (tester) async {
    await showBar(tester, Calls());
    // status-goal-phone-light.txt：`.goal-line` [16,50 370×34]，靶心在 29，「目标」在 51，目標在 81，1/3 [323,58 30×18]。
    final line = tester.getRect(find.bySemanticsLabel('目标：移动端登录体验可用。完成条件已确认 1/3'));
    expect(line.left, moreOrLessEquals(16, epsilon: 0.1));
    expect(line.top, moreOrLessEquals(50, epsilon: 0.1));
    expect(line.width, moreOrLessEquals(370, epsilon: 0.1));
    expect(line.height, moreOrLessEquals(34, epsilon: 0.1));
    expect(tester.getRect(find.text('目标')).left, moreOrLessEquals(51, epsilon: 0.1));
    expect(tester.getRect(find.text('移动端登录体验可用')).left, moreOrLessEquals(81, epsilon: 0.5));
    final count = tester.getRect(find.ancestor(of: find.text('1/3'), matching: find.byType(Container)).first);
    expect(count.right, moreOrLessEquals(353, epsilon: 0.5));
    expect(count.height, moreOrLessEquals(18, epsilon: 0.5));
  });

  testWidgets('點開的內容照網頁端：在那一行下面 6、一樣寬；條件一列 29、隔 2；輔助證據；三個按鈕', (tester) async {
    await showBar(tester, Calls());
    await open(tester);
    final panel = tester.getRect(find.bySemanticsLabel('目标与完成条件'));
    // status-goal-open-phone-light.txt：`.goal-panel` [16,90 370×286.3]；目標全文在 105、條件在 136.5（一列 29、隔 2），
    // 輔助證據在 239.5，按鈕在 327.3。Flutter 每一行字的高取整數，越往下差越多，最多差 2。
    expect(panel.left, moreOrLessEquals(16, epsilon: 0.1));
    expect(panel.top, moreOrLessEquals(90, epsilon: 0.1));
    expect(panel.width, moreOrLessEquals(370, epsilon: 0.1));
    expect(panel.height, moreOrLessEquals(286.3, epsilon: 2.5));
    expect(tester.getRect(find.text('移动端登录体验可用').last).top, moreOrLessEquals(105, epsilon: 0.5));
    final first = tester.getRect(find.bySemanticsLabel('iOS 与 Android 布局正常'));
    expect(first.top, moreOrLessEquals(136.5, epsilon: 1));
    expect(first.height, moreOrLessEquals(29, epsilon: 0.5));
    expect(first.left, moreOrLessEquals(33, epsilon: 0.1));
    expect(first.width, moreOrLessEquals(336, epsilon: 0.1));
    expect(tester.getRect(find.bySemanticsLabel('错误提示清楚')).top - first.top, moreOrLessEquals(31, epsilon: 0.5));
    expect(find.text('辅助证据（仅供参考，是否完成由你勾选）'), findsOneWidget);
    expect(find.text('工作区改动 2 个文件'), findsOneWidget);
    expect(find.bySemanticsLabel('最近一轮：测试通过'), findsOneWidget);
    final edit = tester.getRect(find.bySemanticsLabel('编辑'));
    expect(edit.top, moreOrLessEquals(327.3, epsilon: 2));
    expect(edit.height, moreOrLessEquals(34, epsilon: 0.1));
    expect(find.bySemanticsLabel('放进输入框'), findsOneWidget);
    expect(find.bySemanticsLabel('交付卡'), findsOneWidget);
  });

  testWidgets('勾條件送出；送出中按不下；編輯、放进输入框、交付卡、最近一輪的測試先收起再做', (tester) async {
    final calls = Calls();
    await showBar(tester, calls);
    await open(tester);
    await tester.tap(find.bySemanticsLabel('错误提示清楚'));
    await tester.tap(find.bySemanticsLabel('iOS 与 Android 布局正常'));
    expect(calls.list, ['勾 c2 true', '勾 c1 false']);
    for (final (label, call) in [('编辑', '编辑'), ('放进输入框', '放进输入框'), ('交付卡', '交付卡'), ('最近一轮：测试通过', '交付卡')]) {
      calls.list.clear();
      if (find.bySemanticsLabel('目标与完成条件').evaluate().isEmpty) await open(tester);
      await tester.tap(find.bySemanticsLabel(label));
      await tester.pumpAndSettle();
      expect(calls.list, [call], reason: label);
      expect(find.bySemanticsLabel('目标与完成条件'), findsNothing, reason: label);
    }

    final busy = Calls();
    await showBar(tester, busy, busy: true);
    await open(tester);
    expect(enabled(tester, '错误提示清楚'), isFalse);
    await tester.tap(find.bySemanticsLabel('错误提示清楚'));
    expect(busy.list, isEmpty);
  });

  testWidgets('點外面、按 Esc、再點那一行收起', (tester) async {
    await showBar(tester, Calls());
    await open(tester);
    await tester.tapAt(const Offset(200, 700));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('目标与完成条件'), findsNothing);
    await open(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('目标与完成条件'), findsNothing);
    await open(tester);
    await open(tester);
    expect(find.bySemanticsLabel('目标与完成条件'), findsNothing);
  });

  testWidgets('都確認了：1/3 換成 3/3、綠色；沒有條件時不寫數字，點開說還沒設定；CLI 任務、測試的統計', (tester) async {
    const done = Goal(
      text: '全部完成',
      conditions: [
        GoalCondition(id: 'a', text: '一', done: true),
        GoalCondition(id: 'b', text: '二', done: true),
      ],
    );
    await showBar(tester, Calls(), shown: done);
    final count = tester.widget<Text>(find.text('2/2'));
    expect(count.style!.color, TapTheme.colorsOf(tester.element(find.text('2/2'))).success);

    await showBar(
      tester,
      Calls(),
      shown: const Goal(text: '只有一句'),
      proof: (
        files: null,
        tests: TestStatus.fail,
        counts: (passed: 3, failed: 1, total: 4),
        tasks: (done: 1, total: 3),
      ),
    );
    expect(find.textContaining('/'), findsNothing);
    await open(tester);
    expect(find.text('尚未设定完成条件。编辑目标并写下完成条件。'), findsOneWidget);
    expect(find.textContaining('工作区改动'), findsNothing);
    expect(find.bySemanticsLabel('最近一轮：测试未通过 3/4'), findsOneWidget);
    expect(find.text('CLI 任务 1/3 已完成'), findsOneWidget);
  });

  testWidgets('自動目標：寫「自动目标」，照 CLI 任務打勾（不能點），進行中的圈裡一個點，按鈕是「设为我的目标」', (tester) async {
    const auto = Goal(
      text: '修复登录页键盘遮挡',
      conditions: [
        GoalCondition(id: '1', text: '定位遮挡原因', done: true, state: 'completed'),
        GoalCondition(id: '2', text: '改成按可视视口定位', state: 'in_progress'),
        GoalCondition(id: '3', text: '跑测试', state: 'pending'),
      ],
    );
    final calls = Calls();
    await showBar(tester, calls, shown: auto, auto: true);
    expect(find.bySemanticsLabel('自动目标：修复登录页键盘遮挡。CLI 任务已完成 1/3'), findsOneWidget);
    await open(tester);
    expect(find.text('辅助证据'), findsOneWidget);
    expect(find.textContaining('自动生成：目标为这份计划开始时的提问'), findsOneWidget);
    expect(find.bySemanticsLabel('进行中：改成按可视视口定位'), findsOneWidget);
    expect(find.bySemanticsLabel('未开始：跑测试'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('进行中：改成按可视视口定位'));
    expect(calls.list, isEmpty);
    expect(find.bySemanticsLabel('编辑'), findsNothing);
    expect(find.bySemanticsLabel('放进输入框'), findsNothing);
    await tester.tap(find.bySemanticsLabel('设为我的目标'));
    await tester.pumpAndSettle();
    expect(calls.list, ['编辑']);
  });

  testWidgets('設定目標：沒寫目標時「保存」按不下；兩條空的條件，只送有字的；保存後收起', (tester) async {
    final sheet = Sheet();
    await showForm(tester, sheet);
    expect(find.text('设定目标'), findsOneWidget);
    expect(find.bySemanticsLabel('清除目标'), findsNothing);
    expect(enabled(tester, '保存'), isFalse);
    expect(find.bySemanticsLabel('完成条件 1'), findsOneWidget);
    expect(find.bySemanticsLabel('完成条件 2'), findsOneWidget);
    await tester.enterText(find.byType(EditableText).at(0), '  移动端登录体验可用  ');
    await tester.enterText(find.byType(EditableText).at(2), '错误提示清楚');
    await tester.pump();
    expect(enabled(tester, '保存'), isTrue);
    await tester.tap(find.bySemanticsLabel('保存'));
    await tester.pumpAndSettle();
    expect(sheet.saved, hasLength(1));
    expect(sheet.saved.single.text, '移动端登录体验可用');
    expect([for (final item in sheet.saved.single.conditions) (item.id, item.text)], [(null, '错误提示清楚')]);
    expect(find.text('设定目标'), findsNothing);
  });

  testWidgets('加條件到 12 條就沒有「添加条件」；刪掉一條；改目標時帶著原本的 id', (tester) async {
    final sheet = Sheet();
    await showForm(tester, sheet, current: goal);
    expect(find.text('修改目标'), findsOneWidget);
    for (var count = 3; count < conditionLimit; count++) {
      await tester.tap(find.bySemanticsLabel('添加条件'));
      await tester.pump();
    }
    expect(find.bySemanticsLabel('完成条件 12'), findsOneWidget);
    expect(find.bySemanticsLabel('添加条件'), findsNothing);
    await tester.tap(find.bySemanticsLabel('删除完成条件 2'));
    await tester.pump();
    expect(find.bySemanticsLabel('完成条件 12'), findsNothing);
    expect(find.bySemanticsLabel('添加条件'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('保存'));
    await tester.pumpAndSettle();
    expect(
      [for (final item in sheet.saved.single.conditions) (item.id, item.text)],
      [('c1', 'iOS 与 Android 布局正常'), ('c3', '登录相关测试通过')],
    );
  });

  testWidgets('清除目標要再按一次「确认清除目标」（0.6 秒後才按得下）；失敗時原因寫在面板裡、不收起', (tester) async {
    final sheet = Sheet()..failure = Exception('找不到这条完成条件（可能已在别的设备上改过）');
    await showForm(tester, sheet, current: goal);
    await tester.tap(find.bySemanticsLabel('清除目标'));
    await tester.pump();
    expect(enabled(tester, '确认清除目标'), isFalse);
    await tester.tap(find.bySemanticsLabel('确认清除目标'));
    await tester.pump();
    expect(sheet.cleared, 0);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.tap(find.bySemanticsLabel('确认清除目标'));
    await tester.pumpAndSettle();
    expect(sheet.cleared, 1);
    expect(find.text('Exception: 找不到这条完成条件（可能已在别的设备上改过）'), findsOneWidget);
    expect(find.text('修改目标'), findsOneWidget);
    sheet.failure = null;
    await tester.tap(find.bySemanticsLabel('确认清除目标'));
    await tester.pumpAndSettle();
    expect(sheet.cleared, 2);
    expect(find.text('修改目标'), findsNothing);
  });

  testWidgets('自動目標的「设为我的目标」：照它先填好（截到上限）；「取消」收起不送', (tester) async {
    final sheet = Sheet();
    await showForm(
      tester,
      sheet,
      draft: const Goal(
        text: '修复登录页键盘遮挡',
        conditions: [GoalCondition(id: '1', text: '定位遮挡原因', done: true)],
      ),
    );
    expect(find.text('设定目标'), findsOneWidget);
    expect(find.text('修复登录页键盘遮挡'), findsOneWidget);
    expect(find.text('定位遮挡原因'), findsOneWidget);
    expect(find.bySemanticsLabel('完成条件 2'), findsNothing);
    await tester.tap(find.bySemanticsLabel('取消'));
    await tester.pumpAndSettle();
    expect(sheet.saved, isEmpty);
    expect(find.text('设定目标'), findsNothing);
  });

  testWidgets('面板的排法照網頁端：目標的框、條件的編號與輸入框、刪除鍵、按鈕列', (tester) async {
    await showForm(tester, Sheet(), current: goal);
    // status-goal-edit-phone-light.txt：條件 1 的輸入框 [46,187.8 296.4×38]，編號 [20,198.5 18×16.7]，刪除鍵
    // [350.4,191 31.6×31.6]；「清除目标」[20,373.4 82×42]，「保存」右緣 382。Flutter 的多行框照整數行高高 1。
    final input = tester.getRect(find.bySemanticsLabel('完成条件 1'));
    expect(input.left, moreOrLessEquals(46, epsilon: 0.1));
    expect(input.width, moreOrLessEquals(296.4, epsilon: 0.2));
    expect(input.height, moreOrLessEquals(38, epsilon: 0.1));
    expect(input.top, moreOrLessEquals(187.8, epsilon: 1.5));
    final delete = tester.getRect(find.bySemanticsLabel('删除完成条件 1'));
    expect(delete.left, moreOrLessEquals(350.4, epsilon: 0.2));
    expect(delete.width, moreOrLessEquals(31.6, epsilon: 0.1));
    expect(tester.getRect(find.bySemanticsLabel('完成条件 2')).top - input.top, moreOrLessEquals(44, epsilon: 0.1));
    final clear = tester.getRect(find.bySemanticsLabel('清除目标'));
    expect(clear.left, moreOrLessEquals(20, epsilon: 0.1));
    expect(clear.height, moreOrLessEquals(42, epsilon: 0.1));
    expect(clear.top, moreOrLessEquals(373.4, epsilon: 2));
    expect(tester.getRect(find.bySemanticsLabel('保存')).right, moreOrLessEquals(382, epsilon: 0.1));
  });

  group('A11 電腦版', () {
    /// 會話區（網頁端從 x=272、y=46 起的那一塊）：對話上方是目標那一行，對話欄寬照「跟随页面」算。[width] 是會話區在畫面上
    /// 的寬（CSS 像素）。
    Future<void> showDesk(
      WidgetTester tester, {
      double width = 1008,
      bool touch = false,
      Brightness brightness = Brightness.light,
    }) async {
      tester.view.physicalSize = Size(width, touch ? 874 : 814);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans, brightness: brightness),
          builder: (context, child) => UiScale(
            touch: touch,
            child: ViewPrefs(
              data: ViewPrefsData.defaults(touch: touch),
              child: TapThemeScope(brightness: brightness, child: child!),
            ),
          ),
          home: Builder(
            builder: (context) => ColoredBox(
              color: TapTheme.colorsOf(context).bg,
              child: LayoutBuilder(
                builder: (context, box) => ChatColumn(
                  width: chatColumn(box.maxWidth, 'full', px: touch ? 1 : desktopPx),
                  child: Conversation(
                    feed: Fixed(conversation),
                    agent: 'claude',
                    live: false,
                    onMissing: (_) {},
                    // Claude Code 的會話（對上了 CLI 的對話）：收尾列的「更多」有分叉與回到这一轮之前，跟網頁端量的一樣。
                    onFork: () async {},
                    onRewind: (_, _) {},
                    reply: (text, image) => MarkdownView(text, image: image),
                    header: GoalBar(
                      goal: goal,
                      evidence: evidence,
                      onCheck: (_, _) {},
                      onEdit: () {},
                      onSend: () {},
                      onResult: () {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    Finder line() => find.bySemanticsLabel('目标：移动端登录体验可用。完成条件已确认 1/3');
    Finder search() => find.bySemanticsLabel('搜索对话');

    testWidgets('那一行跟對話欄同寬、置中；搜尋圓鈕照舊在整個對話區的右上角，跟那一行同一高', (tester) async {
      await showDesk(tester);
      // 網頁端：button.goal-line [398.9,52 754.2×34]（減掉會話區的 272、46），button.chat-find-open [1234,56 32×32]。
      expect(tester.getRect(line()), rectMoreOrLessEquals(const Rect.fromLTWH(126.9, 6, 754.2, 34), epsilon: 0.3));
      expect(tester.getRect(search()), rectMoreOrLessEquals(const Rect.fromLTWH(962, 10, 32, 32), epsilon: 0.3));
      // 點開的內容照那一行的寬（左右各縮 16）。
      await tester.tap(line());
      await tester.pumpAndSettle();
      expect(tester.getRect(find.text('iOS 与 Android 布局正常')).left, greaterThan(126.9));
    });

    testWidgets('會話區窄（不到 880）：對話欄碰到圓鈕，圓鈕放在那一行下面', (tester) async {
      await showDesk(tester, width: 860);
      // 對話欄是 min(100%, 760)：那一行 760 寬、置中；圓鈕在那一行（6 + 34）下面 10。
      expect(tester.getRect(line()).width, closeTo(760 - 32, 0.3));
      expect(
        tester.getRect(search()),
        rectMoreOrLessEquals(const Rect.fromLTWH(860 - 14 - 32, 40 + 10, 32, 32), epsilon: 0.3),
      );
    });

    testWidgets('觸控（手機）：那一行撐滿，圓鈕在那一行下面（網頁端被那一行蓋住）', (tester) async {
      await showDesk(tester, width: 402, touch: true);
      expect(tester.getRect(line()), rectMoreOrLessEquals(const Rect.fromLTWH(16, 6, 370, 34), epsilon: 0.3));
      expect(
        tester.getRect(search()),
        rectMoreOrLessEquals(const Rect.fromLTWH(402 - 10 - 32, 40 + 8, 32, 32), epsilon: 0.3),
      );
    });

    for (final brightness in lightOnly) {
      testWidgets('截圖：電腦版的目標那一行與搜尋圓鈕（${brightness.name}）', (tester) async {
        await showDesk(tester, brightness: brightness);
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/goal_desktop_${brightness.name}.png'));
      });
    }
  });
}
