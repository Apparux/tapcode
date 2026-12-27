// agy 的終端畫面審批：後端解析 agy 終端裡的確認面板與提問，交來帶畫面指紋的請求，頁面作答時後端核對
// 畫面後替你按鍵。這裡測會話頁的等你卡片（pages/session/approval.dart、session_screen.dart）：
// - 照畫面原文列出原生選項、寫入設定文件的那一項要再確認、能不能說明與跳過照畫面、終端只顯示部分內容時標出來；
// - 作答帶這一頁的輸入權（`page`）、選項序號與寫入設定的確認；「在终端里选」先交回；
// - 七種失敗照代碼處理（已處理、正在處理、提示已變化、要到終端、輸入權、終端忙、內容不對）；
// - 後端帶 `waitGraceSince` 時先不寫「终端里有选项在等你选择」，寬限過了才顯示；
// - 換了請求 ID 不重建整張卡片（同一個畫面的提問已選的照樣留著）；Write-in 直接是輸入框；多選的「其他」不跟勾選一起送。
// 會話串流連不上（測試裡沒有後端），畫面照會話清單給的狀態畫；請求照假的後端（reconnect_test.dart 的 FakeApi）收到的比。
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/approval.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart' show TapThemeScope;
import 'package:tap_code/ui/controls.dart' show TapButton;
import 'package:tap_code/ui/ui_scale.dart' show UiScale;

import 'composer_test.dart' show phone;
import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;

class _Space extends ServerSpace {
  _Space(this.fake, {bool screenApprovals = true})
    : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't')) {
    if (screenApprovals) capabilities = const {'screenApprovals': true};
  }

  final FakeApi fake;

  @override
  Api get api => fake;
}

/// agy 命令確認面板（照錄製的 1.5.26-confirm-command.bin 解析出的四個選項）。
Json commandApproval({String id = 'ap1', bool amend = true, bool truncated = false, String fp = 'fp-cmd'}) => {
  'id': id,
  'tool': 'Command',
  'summary': 'rm -f /tmp/demo-temp.txt && echo ok',
  'detail': 'rm -f /tmp/demo-temp.txt && echo ok',
  'detailKind': 'command',
  'sessionRule': 'Command(rm -f /tmp/demo-temp.txt*)',
  'options': [
    {'index': 0, 'label': 'Yes, run command', 'role': 'allow'},
    {'index': 1, 'label': 'Yes, and always allow in this conversation', 'role': 'allowSession'},
    {'index': 2, 'label': 'Yes, and always allow (Persist to settings.json)', 'role': 'persist', 'persist': true},
    {'index': 3, 'label': 'No, cancel', 'role': 'deny'},
  ],
  'screenFingerprint': fp,
  'supportsAmend': amend,
  'truncated': truncated,
  'at': 5,
};

/// agy 的提問（ask_question）：[options] 是空的時是 Write-in 畫面。
Json questionApproval({
  String id = 'q1',
  String fp = 'fp-q',
  bool multi = false,
  bool skippable = false,
  List<String> options = const ['SQLite', 'Postgres'],
}) => {
  'id': id,
  'tool': 'ask_question',
  'summary': '用哪个数据库？',
  'questions': [
    {
      'question': '用哪个数据库？',
      'multiSelect': multi,
      'options': [
        for (final label in options) {'label': label},
      ],
    },
  ],
  'screenFingerprint': fp,
  'skippable': skippable,
  'at': 5,
};

Session agy({String id = 's1', String title = '清理临时文件', Json? approval, Json? cli}) => Session.fromJson({
  'id': id,
  'projectId': 'p1',
  'title': title,
  'name': title,
  'agent': 'agy',
  'createdAt': 1,
  'status': 'running',
  'cli': cli ?? {'state': 'waiting', 'since': 5},
  'approval': ?approval,
});

/// 主題放在 MaterialApp 的 builder（Navigator 外面）：提示條（showToast）畫在根 Overlay 上，也要拿得到主題。
Widget wrap(Widget page, Brightness brightness) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => TapThemeScope(
    brightness: brightness,
    child: DefaultTextStyle.merge(
      style: const TextStyle(fontFamily: testSans),
      child: child!,
    ),
  ),
  home: page,
);

/// [screenApprovals]：那台 `/info` 的 `capabilities.screenApprovals`（為主）；[sessionFlag]：會話快照的
/// `cli.screenApprovals`（只在 CLI 狀態已知時才有，補充）。舊的執行內核兩個都沒有。
Widget screen(
  Session session,
  FakeApi fake, {
  bool screenApprovals = true,
  bool sessionFlag = false,
  Brightness brightness = Brightness.light,
}) => wrap(
  SessionScreen(
    session: switch (session.raw['cli']) {
      final Map<String, dynamic> cli when sessionFlag => Session.fromJson({
        ...session.raw,
        'cli': {...cli, 'screenApprovals': true},
      }),
      _ => session,
    },
    space: _Space(fake, screenApprovals: screenApprovals),
    now: 10,
    waiting: 1,
    visible: false,
    onMenu: () {},
    onMissing: (_) {},
  ),
  brightness,
);

List<Map<String, Object?>> sent(FakeApi fake, String id) => [
  for (final (path, body) in fake.postBodies)
    if (path == '/sessions/s1/approvals/$id') (body! as Map).cast<String, Object?>(),
];

ApiError coded(int status, String code, String message) => ApiError(message, status, {'code': code, 'error': message});

TapButton button(WidgetTester tester, String label) => tester.widget<TapButton>(find.widgetWithText(TapButton, label));

void main() {
  testWidgets('长命令在审批框内滚动，仍可查看末行', (tester) async {
    await phone(tester);
    final command = List.generate(200, (i) => 'echo step-$i').join('\n');
    await tester.pumpWidget(screen(agy(approval: {...commandApproval(truncated: true), 'detail': command}), FakeApi()));
    await tester.pump(const Duration(milliseconds: 300));
    final box = find.byKey(const ValueKey('agy-command-scroll'));
    expect(tester.getSize(box).height, lessThanOrEqualTo(320));
    final scroll = tester.state<ScrollableState>(find.descendant(of: box, matching: find.byType(Scrollable)).first);
    expect(scroll.position.maxScrollExtent, greaterThan(1000));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/agy_command_scroll.png'));
    scroll.position.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump();
    expect(scroll.position.extentAfter, 0);
  });
  testWidgets('命令框到达底部后，拖动和滚轮均继续滚动外层', (tester) async {
    final outer = ScrollController();
    addTearDown(outer.dispose);
    final approval = Approval.fromJson({...commandApproval(), 'detail': List.filled(100, 'echo sample').join('\n')});
    await tester.pumpWidget(
      wrap(
        Scaffold(
          body: SingleChildScrollView(
            controller: outer,
            child: Column(
              children: [
                WaitingCard(agent: 'agy', approval: approval, onTerminal: () {}),
                const SizedBox(height: 2000),
              ],
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    final box = find.byKey(const ValueKey('agy-command-scroll'));
    final inner = tester.state<ScrollableState>(find.descendant(of: box, matching: find.byType(Scrollable))).position;
    inner.jumpTo(inner.maxScrollExtent);
    await tester.pump();
    await tester.drag(box, const Offset(0, -60));
    await tester.pump();
    expect(outer.offset, greaterThan(0));
    outer.jumpTo(0);
    await tester.pump();
    await tester.sendEventToBinding(
      PointerScrollEvent(position: tester.getCenter(box), scrollDelta: const Offset(0, 40)),
    );
    await tester.pump();
    expect(outer.offset, greaterThan(0));
  });
  for (final desktop in [false, true]) {
    for (final theme in Brightness.values) {
      if (!desktop && theme == Brightness.light) continue;
      testWidgets('长命令预览 ${desktop ? "桌面" : "手机"} ${theme.name}', (tester) async {
        tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final approval = {
          ...commandApproval(truncated: true),
          'commandWarning': 'whitespace',
          'detail': List.generate(80, (n) => 'echo step-$n').join('\n'),
        };
        await tester.pumpWidget(screen(agy(approval: approval), FakeApi(), brightness: theme));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('无法确认命令中的空白或换行。请在允许前核对。'), findsOneWidget);
        expect(find.textContaining('终端仅显示部分内容'), findsNothing);
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/agy_command_${desktop ? "desktop" : "phone"}_${theme.name}.png'),
        );
      });
    }
  }
  testWidgets('照画面原文列出选项：按了带选项序号与这一页的输入权；能不能说明照画面；只显示部分内容时标出来', (tester) async {
    await phone(tester);
    final fake = FakeApi();
    await tester.pumpWidget(screen(agy(approval: commandApproval(truncated: true)), fake));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('等待批准'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^Antigravity 等待批准')), findsOneWidget);
    expect(find.text('Yes, run command'), findsOneWidget);
    expect(find.text('Yes, and always allow in this conversation'), findsOneWidget);
    expect(find.text('Yes, and always allow (Persist to settings.json)（写入设置文件）'), findsOneWidget);
    expect(find.text('No, cancel'), findsOneWidget);
    // 不再是通用的「允许」「拒绝」。
    expect(find.widgetWithText(TapButton, '允许'), findsNothing);
    expect(find.text('拒绝并说明…'), findsOneWidget);
    // 截斷的命令：琥珀色的警示，按鈕照常能按；不另寫一般的 Ctrl+G 提示。
    expect(find.text('终端仅显示部分内容，允许前请在终端按 Ctrl+G 展开命令预览'), findsOneWidget);
    expect(find.text('可在终端按 Ctrl+G 展开命令预览'), findsNothing);
    expect(
      tester.widget<ApprovalRule>(find.widgetWithText(ApprovalRule, '终端仅显示部分内容，允许前请在终端按 Ctrl+G 展开命令预览')).warning,
      isTrue,
    );
    expect(button(tester, 'Yes, run command').onPressed, isNotNull);

    await tester.tap(find.text('Yes, run command'));
    await tester.pump();
    final body = sent(fake, 'ap1').single;
    expect(body['decision'], 'allow');
    expect(body['optionIndex'], 0);
    expect(body['page'], isA<String>());
    expect((body['page']! as String).length, greaterThan(8));
    expect(body.containsKey('allowPersist'), isFalse);
    await tester.pump(const Duration(seconds: 6));

    // 面板不支援附上說明：沒有「拒绝并说明…」。
    await tester.pumpWidget(
      screen(
        agy(
          approval: commandApproval(id: 'ap2', amend: false, fp: 'fp-2'),
        ),
        fake,
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('拒绝并说明…'), findsNothing);
    // 沒有截斷的命令卡也一律提示可在終端按 Ctrl+G 查看完整命令（說明灰）。
    expect(find.text('终端仅显示部分内容，允许前请在终端按 Ctrl+G 展开命令预览'), findsNothing);
    expect(find.text('可在终端按 Ctrl+G 展开命令预览'), findsOneWidget);
    expect(tester.widget<ApprovalRule>(find.widgetWithText(ApprovalRule, '可在终端按 Ctrl+G 展开命令预览')).warning, isFalse);
    await tester.tap(find.text('No, cancel'));
    await tester.pump();
    expect(sent(fake, 'ap2').single, containsPair('optionIndex', 3));
    expect(sent(fake, 'ap2').single, containsPair('decision', 'deny'));
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('档案差异的终端画面审批：没有 Ctrl+G 的提示，截断时照旧写只显示部分内容', (tester) async {
    await phone(tester);
    final fake = FakeApi();
    Json edit({required bool truncated}) => {
      ...commandApproval(truncated: truncated, fp: 'fp-edit-$truncated'),
      'tool': 'Edit',
      'detailKind': 'diff',
      'detail': '- A=1\n+ A=2',
    };
    await tester.pumpWidget(screen(agy(approval: edit(truncated: false)), fake));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('Ctrl+G'), findsNothing);
    expect(find.text('终端仅显示部分内容，完整内容请在终端中查看。'), findsNothing);
    await tester.pumpWidget(screen(agy(approval: {...edit(truncated: true), 'id': 'ap5'}), fake));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('Ctrl+G'), findsNothing);
    expect(find.text('终端仅显示部分内容，完整内容请在终端中查看。'), findsOneWidget);
  });

  testWidgets('写入设置文件的选项要再确认一次：先不送，确认之后带 allowPersist', (tester) async {
    await phone(tester);
    final fake = FakeApi();
    await tester.pumpWidget(screen(agy(approval: commandApproval()), fake));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Yes, and always allow (Persist to settings.json)（写入设置文件）'));
    await tester.pump();
    expect(fake.postBodies, isEmpty);
    expect(find.textContaining('会把这条规则写入 Antigravity 的设置文件'), findsOneWidget);
    // 取消：收起，不送。
    await tester.tap(find.text('取消'));
    await tester.pump();
    expect(find.text('确认写入设置文件'), findsNothing);
    expect(fake.postBodies, isEmpty);
    await tester.tap(find.text('Yes, and always allow (Persist to settings.json)（写入设置文件）'));
    await tester.pump();
    await tester.tap(find.text('确认写入设置文件'));
    await tester.pump();
    final body = sent(fake, 'ap1').single;
    expect(body['decision'], 'allow');
    expect(body['optionIndex'], 2);
    expect(body['allowPersist'], isTrue);
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('拒绝并说明：照拒绝交回说明，不带选项序号（后端找拒绝那一项）', (tester) async {
    await phone(tester);
    final fake = FakeApi();
    await tester.pumpWidget(screen(agy(approval: commandApproval()), fake));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('拒绝并说明…'));
    await tester.pump();
    await tester.enterText(find.descendant(of: find.byType(DenyNote), matching: find.byType(EditableText)), '先备份再删除');
    await tester.pump();
    await tester.tap(find.text('拒绝并发送'));
    await tester.pump();
    final body = sent(fake, 'ap1').single;
    expect(body['decision'], 'deny');
    expect(body['message'], '先备份再删除');
    expect(body.containsKey('optionIndex'), isFalse);
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('在终端里选：先交回 terminal 收起卡片，再切到终端画面', (tester) async {
    await phone(tester);
    final fake = FakeApi();
    await tester.pumpWidget(screen(agy(approval: commandApproval()), fake));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.bySemanticsLabel('在终端里选'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(sent(fake, 'ap1').single['decision'], 'terminal');
    expect(find.byType(TerminalStage), findsOneWidget);
  });

  group('作答失败照代码处理', () {
    Future<FakeApi> failWith(WidgetTester tester, ApiError error) async {
      await phone(tester);
      final fake = FakeApi()..answer = (method, path) => path.endsWith('/approvals/ap1') ? error : null;
      await tester.pumpWidget(screen(agy(approval: commandApproval()), fake));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Yes, run command'));
      await tester.pump();
      await tester.pump();
      return fake;
    }

    testWidgets('已处理：写出原因，按钮先按不下', (tester) async {
      final fake = await failWith(tester, coded(409, 'approval_already_handled', '这个请求已经处理过了（可能已在终端里选择）'));
      expect(find.text('这个请求已经处理过了（可能已在终端里选择）'), findsOneWidget);
      expect(button(tester, 'Yes, run command').onPressed, isNull);
      await tester.tap(find.text('Yes, run command'), warnIfMissed: false);
      await tester.pump();
      expect(sent(fake, 'ap1'), hasLength(1));
      await tester.pump(const Duration(seconds: 6));
    });

    testWidgets('正在处理：按的那一颗保持转圈，不再送，也不写成失败', (tester) async {
      final fake = await failWith(tester, coded(409, 'approval_in_progress', '这个请求正在处理中，请勿重复操作'));
      expect(button(tester, 'Yes, run command').busy, isTrue);
      expect(button(tester, 'No, cancel').onPressed, isNull);
      expect(find.text('这个请求正在处理中，请勿重复操作'), findsNothing);
      await tester.tap(find.text('No, cancel'), warnIfMissed: false);
      await tester.pump();
      expect(sent(fake, 'ap1'), hasLength(1));
      // 一直沒有收場：最多等 15 秒，之後照舊能按。
      await tester.pump(const Duration(seconds: 16));
      expect(button(tester, 'Yes, run command').busy, isFalse);
      expect(button(tester, 'Yes, run command').onPressed, isNotNull);
    });

    testWidgets('提示已变化：没按任何键，写出原因、先按不下，等新的卡片；新卡片来了原因收起', (tester) async {
      final fake = await failWith(tester, coded(409, 'approval_prompt_changed', '终端提示已变化，未发送任何按键'));
      expect(find.text('终端提示已变化，未发送任何按键'), findsOneWidget);
      expect(button(tester, 'Yes, run command').onPressed, isNull);
      // 後端換成新的卡片（新的 ID 與畫面）。
      await tester.pumpWidget(
        screen(
          agy(
            approval: commandApproval(id: 'ap9', fp: 'fp-9'),
          ),
          fake,
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('终端提示已变化，未发送任何按键'), findsNothing);
      expect(button(tester, 'Yes, run command').onPressed, isNotNull);
      await tester.tap(find.text('Yes, run command'));
      await tester.pump();
      expect(sent(fake, 'ap9'), hasLength(1));
      await tester.pump(const Duration(seconds: 6));
    });

    testWidgets('要到终端处理：写出停在哪里并给「进入终端」；卡片收起后原因改写在输入卡上方', (tester) async {
      final fake = await failWith(tester, coded(409, 'approval_terminal_required', '已发送部分按键，终端停在说明输入状态，请在终端中处理'));
      expect(find.text('已发送部分按键，终端停在说明输入状态，请在终端中处理'), findsOneWidget);
      expect(find.text('进入终端'), findsOneWidget);
      // 卡片收起（後端以「结果未确认」收場）：原因改寫在本會話輸入卡上方的 DockNote，不跟著不見。
      await tester.pumpWidget(screen(agy(cli: {'state': 'busy', 'since': 9}), fake));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(DockNote), findsOneWidget);
      expect(find.text('已发送部分按键，终端停在说明输入状态，请在终端中处理'), findsOneWidget);
      await tester.tap(find.text('进入终端'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(TerminalStage), findsOneWidget);
      expect(find.byType(DockNote), findsNothing);
      await tester.pump(const Duration(seconds: 13));
    });

    testWidgets('多会话切换时，「进入终端」提示条只在所属会话显示，切到其他会话不出现、切回后按了切到所属会话的终端', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final fake = FakeApi()
        ..hold = Completer<void>()
        ..answer = (method, path) =>
            path.endsWith('/approvals/ap1') ? coded(409, 'approval_terminal_required', '无法确认操作结果，请在终端中处理') : null;
      final space = _Space(fake);

      Widget multiSessions({required String active, required Session s1, required Session s2}) => MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(
            brightness: Brightness.light,
            child: DefaultTextStyle.merge(
              style: const TextStyle(fontFamily: testSans),
              child: child!,
            ),
          ),
        ),
        home: Stack(
          children: [
            for (final item in [s1, s2])
              Offstage(
                key: ValueKey(item.id),
                offstage: active != item.id,
                child: ExcludeFocus(
                  excluding: active != item.id,
                  child: SessionScreen(
                    session: item,
                    space: space,
                    now: 10,
                    waiting: 1,
                    visible: active == item.id,
                    onMenu: null,
                    onMissing: (_) {},
                  ),
                ),
              ),
          ],
        ),
      );

      final s1Waiting = agy(id: 's1', title: '清理临时文件', approval: commandApproval());
      final s1Settled = agy(id: 's1', title: '清理临时文件', cli: {'state': 'busy', 'since': 9});
      final s2Idle = agy(id: 's2', title: '修复首页样式', cli: {'state': 'idle', 'since': 5});

      // 1) 在 s1 點擊「Yes, run command」（請求卡住），立即切到 s2。
      await tester.pumpWidget(multiSessions(active: 's1', s1: s1Waiting, s2: s2Idle));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Yes, run command'));
      await tester.pump();

      await tester.pumpWidget(multiSessions(active: 's2', s1: s1Settled, s2: s2Idle));
      await tester.pump();

      // 2) s1 在背景收到 409 approval_terminal_required：目前看著的 s2 頁面上不得出現提示條與「进入终端」。
      fake.hold!.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('修复首页样式'), findsOneWidget);
      expect(find.text('无法确认操作结果，请在终端中处理'), findsNothing);
      expect(find.text('进入终端'), findsNothing);
      expect(find.byType(DockNote), findsNothing);

      // 3) 切回 s1：提示條與「进入终端」清楚顯示在 s1 自己的輸入卡上方。
      await tester.pumpWidget(multiSessions(active: 's1', s1: s1Settled, s2: s2Idle));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('清理临时文件'), findsOneWidget);
      expect(find.byType(DockNote), findsOneWidget);
      expect(find.text('无法确认操作结果，请在终端中处理'), findsOneWidget);
      expect(find.text('进入终端'), findsOneWidget);

      if (Platform.environment['TAP_BANNER_SHOTS'] case final dir?) {
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/desktop-light-approval-banner.png'));
      }

      // 4) 按下「进入终端」：切到 s1 自己的終端並收起提示條；再切回 s2 確認 s2 未被切進終端。
      await tester.tap(find.text('进入终端'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(TerminalStage), findsOneWidget);
      expect(find.byType(DockNote), findsNothing);

      await tester.pumpWidget(multiSessions(active: 's2', s1: s1Settled, s2: s2Idle));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(TerminalStage), findsNothing);
      expect(find.text('修复首页样式'), findsOneWidget);
    });

    testWidgets('「进入终端」提示条可手动关闭，且收到新审批请求时自动收起', (tester) async {
      final fake = await failWith(tester, coded(409, 'approval_terminal_required', '无法确认操作结果，请在终端中处理'));
      await tester.pumpWidget(screen(agy(cli: {'state': 'busy', 'since': 9}), fake));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(DockNote), findsOneWidget);
      expect(find.text('进入终端'), findsOneWidget);

      // 手動點擊關閉鈕收起。
      await tester.tap(find.bySemanticsLabel('关闭提示'));
      await tester.pump();
      expect(find.byType(DockNote), findsNothing);

      // 再次觸發後收到新的審批請求 ap2：舊提示條自動收起，不與新卡片並存。
      await tester.pumpWidget(screen(agy(approval: commandApproval(id: 'ap2')), fake));
      await tester.pump(const Duration(milliseconds: 300));
      fake.answer = (method, path) =>
          path.endsWith('/approvals/ap2') ? coded(409, 'approval_terminal_required', '无法确认操作结果，请在终端中处理') : null;
      await tester.tap(find.text('Yes, run command'));
      await tester.pump();
      await tester.pumpWidget(screen(agy(cli: {'state': 'busy', 'since': 12}), fake));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(DockNote), findsOneWidget);

      await tester.pumpWidget(screen(agy(approval: commandApproval(id: 'ap3')), fake));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(DockNote), findsNothing);
      expect(find.text('等待批准'), findsOneWidget);
    });

    testWidgets('要到终端处理：回应到之前卡片已收起（后端先以「结果未确认」收场），原因写在输入卡上方', (tester) async {
      await phone(tester);
      final fake = FakeApi()
        ..hold = Completer<void>()
        ..answer = (method, path) =>
            path.endsWith('/approvals/ap1') ? coded(409, 'approval_terminal_required', '无法确认操作结果，请在终端中处理') : null;
      await tester.pumpWidget(screen(agy(approval: commandApproval()), fake));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Yes, run command'));
      await tester.pump();
      // 推送先到：卡片收起，CLI 還停在終端的面板上。
      await tester.pumpWidget(screen(agy(cli: {'state': 'busy', 'since': 9}), fake));
      await tester.pump();
      fake.hold!.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('无法确认操作结果，请在终端中处理'), findsOneWidget);
      expect(find.text('进入终端'), findsOneWidget);
      await tester.pump(const Duration(seconds: 13));
    });

    testWidgets('要到终端处理：按「进入终端」切到终端画面', (tester) async {
      await failWith(tester, coded(409, 'approval_terminal_required', '无法确认操作结果，请在终端中处理'));
      await tester.tap(find.text('进入终端'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(TerminalStage), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
    });

    for (final (code, message) in [
      ('input_control_required', '当前设备尚未取得输入权，请先切换到这台'),
      ('terminal_input_busy', '终端正在操作，请稍后重试'),
    ]) {
      testWidgets('$code：写出原因，按钮照旧能按（可以重试）', (tester) async {
        final fake = await failWith(tester, coded(409, code, message));
        expect(find.text(message), findsOneWidget);
        expect(button(tester, 'Yes, run command').onPressed, isNotNull);
        fake.answer = null;
        await tester.tap(find.text('Yes, run command'));
        await tester.pump();
        expect(sent(fake, 'ap1'), hasLength(2));
        // 重試成功：原因收起。
        expect(find.text(message), findsNothing);
        await tester.pump(const Duration(seconds: 6));
      });
    }

    testWidgets('内容不对（400）：写出原因', (tester) async {
      await failWith(tester, coded(400, 'invalid_request', '所选选项与当前决定不一致，请刷新后重试'));
      expect(find.text('所选选项与当前决定不一致，请刷新后重试'), findsOneWidget);
      expect(button(tester, 'Yes, run command').onPressed, isNotNull);
      await tester.pump(const Duration(seconds: 6));
    });
  });

  testWidgets('等你的宽限：后端带 waitGraceSince 时先不写「终端里有选项在等你选择」，宽限过了才显示', (tester) async {
    await phone(tester);
    final fake = FakeApi();
    await tester.pumpWidget(screen(agy(cli: {'state': 'waiting', 'since': 5, 'waitGraceSince': 5}), fake));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(WaitingCard), findsNothing);
    expect(find.text('终端里有选项在等你选择'), findsNothing);
    // 卡片在寬限內到了：直接是卡片，沒有先閃一下提醒。
    await tester.pumpWidget(screen(agy(approval: commandApproval(), cli: {'state': 'waiting', 'since': 5}), fake));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Yes, run command'), findsOneWidget);

    // 另一次：一直沒有卡片，後端還帶著寬限，本機最多擋 3 秒。
    await tester.pumpWidget(screen(agy(cli: {'state': 'waiting', 'since': 20, 'waitGraceSince': 20}), fake));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(WaitingCard), findsNothing);
    await tester.pump(const Duration(seconds: 3));
    expect(find.byType(WaitingCard), findsOneWidget);

    // 後端不帶寬限（寬限過了）：照舊馬上顯示。
    await tester.pumpWidget(screen(agy(cli: {'state': 'waiting', 'since': 30}), fake));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(WaitingCard), findsOneWidget);
  });

  testWidgets('换了请求 ID 不重建整张卡片：同一个画面的提问已经选的照样留着', (tester) async {
    await phone(tester);
    final fake = FakeApi();
    await tester.pumpWidget(screen(agy(approval: questionApproval()), fake));
    await tester.pump(const Duration(milliseconds: 300));
    final card = tester.state(find.byType(WaitingCard));
    await tester.tap(find.text('Postgres'));
    await tester.pump();
    // 後端重新登記同一個畫面（新的 ID、同一個指紋）。
    await tester.pumpWidget(screen(agy(approval: questionApproval(id: 'q2')), fake));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.state(find.byType(WaitingCard)), same(card));
    await tester.tap(find.text('提交回答'));
    await tester.pump();
    expect(sent(fake, 'q2').single['answers'], {'用哪个数据库？': 'Postgres'});
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('终端画面的提问：不能跳过时没有「不回答」，能跳过时有', (tester) async {
    await phone(tester);
    final fake = FakeApi();
    await tester.pumpWidget(screen(agy(approval: questionApproval()), fake));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('不回答'), findsNothing);
    await tester.pumpWidget(
      screen(
        agy(
          approval: questionApproval(id: 'q3', fp: 'fp-3', skippable: true),
        ),
        fake,
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    // 「不回答」有 600ms 防誤觸保護：300ms 內點擊不送出，滿 600ms 後才觸發。
    await tester.tap(find.text('不回答'));
    await tester.pump();
    expect(sent(fake, 'q3'), isEmpty);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('不回答'));
    await tester.pump();
    expect(sent(fake, 'q3').single['decision'], 'deny');
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('Write-in：没有选项的题目直接是输入框，写了就能提交', (tester) async {
    await phone(tester);
    final fake = FakeApi();
    await tester.pumpWidget(screen(agy(approval: questionApproval(options: const [])), fake));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('其他'), findsNothing);
    expect(button(tester, '提交回答').onPressed, isNull);
    await tester.enterText(
      find.descendant(of: find.byType(QuestionForm), matching: find.byType(EditableText)),
      '用 DuckDB',
    );
    await tester.pump();
    await tester.tap(find.text('提交回答'));
    await tester.pump();
    expect(sent(fake, 'q1').single['answers'], {'用哪个数据库？': '用 DuckDB'});
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('多选的「其他」不跟勾选的一起送：选了「其他」清掉勾选，再勾选项收起「其他」', (tester) async {
    await phone(tester);
    final fake = FakeApi();
    await tester.pumpWidget(screen(agy(approval: questionApproval(multi: true)), fake));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('自己写回答（不能与勾选的选项同时提交）'), findsOneWidget);
    await tester.tap(find.text('SQLite'));
    await tester.tap(find.text('Postgres'));
    await tester.pump();
    await tester.tap(find.text('其他'));
    await tester.pump();
    await tester.enterText(
      find.descendant(of: find.byType(QuestionForm), matching: find.byType(EditableText)),
      'DuckDB',
    );
    await tester.pump();
    await tester.tap(find.text('提交回答'));
    await tester.pump();
    expect(sent(fake, 'q1').single['answers'], {
      '用哪个数据库？': ['DuckDB'],
    });
    await tester.pump(const Duration(seconds: 6));

    // 再勾選項：「其他」收起，只送勾的。
    await tester.pumpWidget(
      screen(
        agy(
          approval: questionApproval(id: 'q4', fp: 'fp-4', multi: true),
        ),
        fake,
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('其他'));
    await tester.pump();
    await tester.tap(find.text('SQLite'));
    await tester.pump();
    expect(find.bySemanticsLabel('「用哪个数据库？」的其他回答'), findsNothing);
    await tester.tap(find.text('提交回答'));
    await tester.pump();
    expect(sent(fake, 'q4').single['answers'], {
      '用哪个数据库？': ['SQLite'],
    });
    await tester.pump(const Duration(seconds: 6));
  });

  // ---- 執行內核負責時，頁面不再把 agy 的權限面板接手成可以按的卡片 ----
  /// 終端停在 agy 的命令確認面板上（照 agy_screen_test.dart 的版面）。
  void showPanel(WidgetTester tester) {
    final state = tester.state(find.byType(SessionScreen)) as dynamic;
    state.terminal.write(
      Uint8List.fromList(
        utf8.encode(
          [
            'Command',
            '────────────────────────────────────────────────────────────',
            'Requesting permission for:',
            '   git status',
            'Run this command?',
            '> 1. Yes, run command',
            '  2. No, cancel',
            '  ↑/↓ Navigate · tab Amend',
            'esc to cancel                                     Gemini 4 Neon · high',
          ].join('\r\n'),
        ),
      ),
    );
  }

  /// 頁面讀到面板之後：沒有可以按的通用卡（允许运行、授权范围），只有在等你、「未能识别选项」與「在终端中处理」，不露出終端。
  Future<void> expectTerminalOnly(WidgetTester tester) async {
    showPanel(tester);
    // 等頁面讀終端、寬限與答過之後的那幾秒都過去。
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(find.text('允许运行'), findsNothing);
    expect(find.text('授权范围'), findsNothing);
    expect(find.text('Yes, run command'), findsNothing);
    expect(find.text('未能识别选项，请在终端中处理。'), findsOneWidget);
    expect(find.bySemanticsLabel('在终端中处理'), findsOneWidget);
    expect(find.byType(TerminalStage), findsNothing);
  }

  group('执行内核负责终端画面审批时不接手 agy 菜单', () {
    testWidgets('后端从头到尾没说在等你的面板（后端读不出的提问）：照旧算在等你，留着「在终端中处理」', (tester) async {
      await phone(tester);
      await tester.pumpWidget(screen(agy(cli: {'state': 'busy', 'since': 5}), FakeApi()));
      await tester.pump(const Duration(milliseconds: 300));
      await expectTerminalOnly(tester);
      await tester.pump(const Duration(seconds: 6));
    });

    testWidgets('页面接手的面板：后端转为工作中就收起，终端一直输出也不再写在等你选择', (tester) async {
      await phone(tester);
      final fake = FakeApi();
      await tester.pumpWidget(screen(agy(), fake));
      await tester.pump(const Duration(milliseconds: 300));
      await expectTerminalOnly(tester);
      // 在終端裡選了之後：後端的 CLI 狀態轉為工作中，終端照 agy 的速度一直輸出（約 96 ms 一框），面板還殘留在畫面上。
      await tester.pumpWidget(screen(agy(cli: {'state': 'busy', 'since': 20}), fake));
      final state = tester.state(find.byType(SessionScreen)) as dynamic;
      for (var i = 0; i < 16; i++) {
        state.terminal.write(Uint8List.fromList(utf8.encode('\r\nworking $i')));
        await tester.pump(const Duration(milliseconds: 96));
      }
      expect(find.text('未能识别选项，请在终端中处理。'), findsNothing);
      expect(find.bySemanticsLabel('在终端中处理'), findsNothing);
      expect(find.textContaining('在等你选择'), findsNothing);
      // 面板仍留在終端畫面上（頁面可能再讀到它）：照後端的狀態，仍不算在等你。
      showPanel(tester);
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 400));
      }
      expect(find.text('未能识别选项，请在终端中处理。'), findsNothing);
      expect(find.textContaining('在等你选择'), findsNothing);
      await tester.pump(const Duration(seconds: 6));
    });

    testWidgets('旧的执行内核（没有 screenApprovals）：照旧由页面接手成可以按的卡片', (tester) async {
      await phone(tester);
      final fake = FakeApi();
      await tester.pumpWidget(screen(agy(), fake, screenApprovals: false));
      await tester.pump(const Duration(milliseconds: 300));
      showPanel(tester);
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(find.text('允许运行'), findsOneWidget);
    });

    testWidgets('服务器有旗标、会话的 CLI 状态尚未知（快照不带 cli.screenApprovals）：也不接手', (tester) async {
      await phone(tester);
      // 沒有 CLI 狀態，只有終端響鈴（頁面照提醒當成在等你、會去讀終端的選單）。
      final session = Session.fromJson({
        ...agy().raw,
        'cli': null,
        'activity': {
          'attention': {'kind': 'bell', 'at': 5},
        },
      });
      await tester.pumpWidget(screen(session, FakeApi()));
      await tester.pump(const Duration(milliseconds: 300));
      showPanel(tester);
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(find.text('允许运行'), findsNothing);
      expect(find.text('授权范围'), findsNothing);
      expect(find.text('未能识别选项，请在终端中处理。'), findsOneWidget);
    });

    testWidgets('只有会话快照带 cli.screenApprovals（补充）：也不接手', (tester) async {
      await phone(tester);
      await tester.pumpWidget(screen(agy(), FakeApi(), screenApprovals: false, sessionFlag: true));
      await tester.pump(const Duration(milliseconds: 300));
      await expectTerminalOnly(tester);
    });

    testWidgets('执行内核不建卡（疑似伪造、认不出）：只有在等你与「在终端中处理」', (tester) async {
      await phone(tester);
      await tester.pumpWidget(screen(agy(), FakeApi()));
      await tester.pump(const Duration(milliseconds: 300));
      await expectTerminalOnly(tester);
    });

    testWidgets('409 要到终端处理、卡片收起之后：不接手', (tester) async {
      await phone(tester);
      final fake = FakeApi()
        ..answer = (method, path) =>
            path.endsWith('/approvals/ap1') ? coded(409, 'approval_terminal_required', '无法确认操作结果，请在终端中处理') : null;
      await tester.pumpWidget(screen(agy(approval: commandApproval()), fake));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Yes, run command'));
      await tester.pump();
      await tester.pumpWidget(screen(agy(), fake));
      await expectTerminalOnly(tester);
      await tester.pump(const Duration(seconds: 13));
    });

    testWidgets('提示已变化（409）之后执行内核没再建卡：不接手', (tester) async {
      await phone(tester);
      final fake = FakeApi()
        ..answer = (method, path) =>
            path.endsWith('/approvals/ap1') ? coded(409, 'approval_prompt_changed', '终端提示已变化，未发送任何按键') : null;
      await tester.pumpWidget(screen(agy(approval: commandApproval()), fake));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Yes, run command'));
      await tester.pump();
      await tester.pumpWidget(screen(agy(), fake));
      await expectTerminalOnly(tester);
    });

    testWidgets('「在终端里选」之后回到对话：不接手', (tester) async {
      await phone(tester);
      final fake = FakeApi();
      await tester.pumpWidget(screen(agy(approval: commandApproval()), fake));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.bySemanticsLabel('在终端里选'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(sent(fake, 'ap1').single['decision'], 'terminal');
      await tester.pumpWidget(screen(agy(), fake));
      await tester.tap(find.bySemanticsLabel('对话'));
      await tester.pump(const Duration(milliseconds: 300));
      await expectTerminalOnly(tester);
    });
  });

  testWidgets('写入设置文件的「拒绝」选项：确认后照拒绝交回（带 allowPersist），说明写「直接拒绝」', (tester) async {
    await phone(tester);
    final fake = FakeApi();
    final approval = {
      ...commandApproval(),
      'options': [
        {'index': 0, 'label': 'Yes, run command', 'role': 'allow'},
        {'index': 1, 'label': 'No, cancel', 'role': 'deny'},
        {'index': 2, 'label': 'No, and always deny (Persist to settings.json)', 'role': 'deny', 'persist': true},
      ],
    };
    await tester.pumpWidget(screen(agy(approval: approval), fake));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('No, and always deny (Persist to settings.json)（写入设置文件）'));
    await tester.pump();
    expect(find.textContaining('之后的会话遇到同类操作将直接拒绝'), findsOneWidget);
    await tester.tap(find.text('确认写入设置文件'));
    await tester.pump();
    final body = sent(fake, 'ap1').single;
    expect(body['decision'], 'deny');
    expect(body['optionIndex'], 2);
    expect(body['allowPersist'], isTrue);
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('等你卡片的 key：Claude Code 每个请求一张新卡，agy 的终端画面审批沿用同一张', (tester) async {
    await phone(tester);
    final fake = FakeApi();
    Session claude(String id) => Session.fromJson({
      ...agy().raw,
      'agent': 'claude',
      'approval': {'id': id, 'tool': 'Bash', 'summary': 'npm ci', 'at': 5},
    });
    await tester.pumpWidget(screen(claude('c1'), fake, screenApprovals: false));
    await tester.pump(const Duration(milliseconds: 300));
    final first = tester.state(find.byType(WaitingCard));
    await tester.pumpWidget(screen(claude('c2'), fake, screenApprovals: false));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.state(find.byType(WaitingCard)), isNot(same(first)));

    await tester.pumpWidget(screen(agy(approval: commandApproval(id: 'a1')), fake));
    await tester.pump(const Duration(milliseconds: 300));
    final screenCard = tester.state(find.byType(WaitingCard));
    await tester.pumpWidget(screen(agy(approval: commandApproval(id: 'a2')), fake));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.state(find.byType(WaitingCard)), same(screenCard));
  });

  testWidgets('Write-in 卡片：触控的装置不自动聚焦（不弹出键盘）', (tester) async {
    await phone(tester);
    final fake = FakeApi();
    await tester.pumpWidget(screen(agy(approval: questionApproval(options: const [])), fake));
    await tester.pump(const Duration(milliseconds: 300));
    final field = find.descendant(of: find.byType(QuestionForm), matching: find.byType(EditableText));
    expect(tester.widget<EditableText>(field).focusNode.hasFocus, isFalse);
  });
}
