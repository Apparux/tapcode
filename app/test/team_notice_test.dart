// 團隊通知的卡片：標頭寫由 Tap-Code 自動發送，一條進展一列（兩行摘要保留粗體與行內程式碼、去掉其他 Markdown 符號）、
// 點了跳到成員卡片，展開「原文」以 MarkdownView 顯示標題、粗體、表格與清單；涵蓋成員結論、任務暫停、驗證結果、看守通知與評價請求。
import 'dart:typed_data';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/team_session.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/team/team_notice.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/ui/markdown.dart' show MarkdownView;
import 'package:tap_code/ui/ui_scale.dart' show UiScale;

import 'login_test.dart' show wrap;

class _NoticeFeed extends ChangeNotifier implements TranscriptSource {
  _NoticeFeed(List<TranscriptEvent> all) : events = EventLog.of(all), timeline = buildTimeline(all);

  @override
  bool get loaded => true;
  @override
  String? get reason => null;
  @override
  bool get more => false;
  @override
  bool get older => false;
  @override
  final EventLog events;
  @override
  final Timeline timeline;
  @override
  List<Subagent> get subagents => const [];
  @override
  Future<void> loadOlder() async {}
  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) => Future.error(StateError('無圖片'));
}

const _notice =
    '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n'
    '1. 「后端开发」完成了任务 T01「补全 teams 接口」的一轮工作。结论：单测全部通过\n'
    '2. [验证结果] 后端测试 · 失败 · 用时 4 分钟\n'
    '接下来：\n- 检查结果';

List<TeamNoticeEntry> _entries({String? key = 'card_t01'}) {
  final items = teamNoticeItems(
    _notice,
    entries: const [
      {'sessionId': 's_be', 'member': '后端开发', 'taskId': 'task_1', 'taskCode': 'T01', 'kind': 'turn'},
      {'sessionId': 's_qa', 'member': '审查验证', 'kind': 'verify'},
    ],
  );
  return [(item: items[0], title: '补全 teams 接口', key: key), (item: items[1], title: null, key: null)];
}

Widget _page(Widget child, {Brightness brightness = Brightness.light}) => wrap(
  Align(
    alignment: Alignment.topCenter,
    child: Padding(padding: const EdgeInsets.all(16), child: child),
  ),
  brightness,
);

void main() {
  testWidgets('团队通知：标头写团队发送，一条进展一列，点击跳到成员卡片，原文可以展开', (tester) async {
    final revealed = <String>[];
    await tester.pumpWidget(
      _page(
        TeamNoticeCard(
          label: '团队通知 · 2 条成员进展',
          source: '团队发送',
          entries: _entries(),
          text: _notice,
          onReveal: revealed.add,
        ),
      ),
    );
    expect(find.textContaining('团队通知', findRichText: true), findsWidgets);
    expect(find.textContaining('团队发送', findRichText: true), findsOneWidget);
    expect(find.textContaining('Tap-Code', findRichText: true), findsNothing);
    expect(find.bySemanticsLabel('后端开发 T01 补全 teams 接口，完成一轮工作 · 单测全部通过'), findsOneWidget);
    expect(find.bySemanticsLabel('审查验证，验证失败 · 后端测试 · 用时 4 分钟'), findsOneWidget);
    // 原文先收起。
    expect(find.textContaining('接下来', findRichText: true), findsNothing);

    await tester.tap(find.bySemanticsLabel('后端开发 T01 补全 teams 接口，完成一轮工作 · 单测全部通过'));
    expect(revealed, ['insert:card_t01']);
    // 對不到卡片的那一列不能點。
    await tester.tap(find.bySemanticsLabel('审查验证，验证失败 · 后端测试 · 用时 4 分钟'));
    expect(revealed, ['insert:card_t01']);

    await tester.tap(find.bySemanticsLabel('展开原文'));
    await tester.pump();
    expect(find.textContaining('接下来', findRichText: true), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('收起原文'));
    await tester.pump();
    expect(find.textContaining('接下来', findRichText: true), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('泡泡下面的附加内容：一行「团队附带：…」，不含 Tap-Code，点击展开同一种卡片；带段落内容时默认收起可展开', (tester) async {
    await tester.pumpWidget(
      _page(
        Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            TeamPrefaceNote(
              label: '附带角色说明更新与 2 条成员进展',
              text: '$teamRoleUpdatedHead\n新的角色\n\n$_notice\n\n$teamUserLine',
              entries: [
                (
                  item: const TeamNoticeItem(
                    kind: 'role_updated',
                    result: '角色说明已更新',
                    tone: TeamNoticeTone.info,
                    content: '新的角色',
                  ),
                  title: null,
                  key: null,
                ),
                ..._entries(),
              ],
              onReveal: (_) {},
            ),
            TeamPrefaceNote(
              label: '附带团队说明',
              text: '$teamBriefingHead你是团队的统筹。\n\n$teamUserLine',
              entries: [
                (
                  item: const TeamNoticeItem(
                    kind: 'briefing',
                    result: '团队说明',
                    tone: TeamNoticeTone.info,
                    content: '你是团队的统筹。',
                  ),
                  title: null,
                  key: null,
                ),
              ],
              onReveal: (_) {},
            ),
          ],
        ),
      ),
    );
    expect(find.textContaining('Tap-Code', findRichText: true), findsNothing);
    expect(find.text('团队附带：角色说明更新与 2 条成员进展'), findsOneWidget);
    expect(find.text('团队附带：团队说明'), findsOneWidget);
    expect(find.byType(TeamNoticeCard), findsNothing);

    Finder toggleRow(String label) =>
        find.byWidgetPredicate((w) => w is Semantics && w.properties.button == true && w.properties.label == label);

    await tester.tap(find.bySemanticsLabel('展开团队附带：角色说明更新与 2 条成员进展'));
    await tester.pump();
    expect(find.textContaining('团队随你的消息发送', findRichText: true), findsOneWidget);
    final roleToggle = toggleRow('角色说明已更新');
    expect(roleToggle, findsOneWidget);
    expect(tester.widget<Semantics>(roleToggle).properties.expanded, isFalse);
    expect(tester.widget<Semantics>(roleToggle).properties.hint, '展开内容');
    expect(find.bySemanticsLabel('后端开发 T01 补全 teams 接口，完成一轮工作 · 单测全部通过'), findsOneWidget);
    // 附帶段落與原文預設皆收起。
    expect(find.textContaining('新的角色', findRichText: true), findsNothing);

    await tester.tap(roleToggle);
    await tester.pump();
    expect(tester.widget<Semantics>(roleToggle).properties.expanded, isTrue);
    expect(tester.widget<Semantics>(roleToggle).properties.hint, '收起内容');
    expect(find.textContaining('新的角色', findRichText: true), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('展开团队附带：团队说明'));
    await tester.pump();
    expect(find.textContaining('附带说明', findRichText: true), findsOneWidget);
    // 「团队说明」段落預設收起，點擊該列展開後才顯示內容。
    expect(find.textContaining('你是团队的统筹', findRichText: true), findsNothing);
    final briefToggle = toggleRow('团队说明');
    expect(tester.widget<Semantics>(briefToggle).properties.expanded, isFalse);
    await tester.tap(briefToggle);
    await tester.pump();
    expect(tester.widget<Semantics>(briefToggle).properties.expanded, isTrue);
    expect(find.textContaining('你是团队的统筹', findRichText: true), findsOneWidget);
    await tester.tap(briefToggle);
    await tester.pump();
    expect(tester.widget<Semantics>(briefToggle).properties.expanded, isFalse);
    expect(find.textContaining('你是团队的统筹', findRichText: true), findsNothing);
    expect(find.textContaining('Tap-Code', findRichText: true), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('展开原文按 MarkdownView 渲染标题、粗体、表格、清单与链接，不露出原始符号，宽表格横向滚动且可选取复制', (tester) async {
    const richNotice =
        '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n'
        '1. 「前端主力」完成了任务 T186「通知 Markdown」的一轮工作。结论：\n'
        '### 修改摘要\n\n'
        '已完成 **原文渲染** 与 `summarizeNoticeDetail`，详见 [team_notice.dart](file:///app/lib/pages/team/team_notice.dart)。\n\n'
        '| 模块 | 状态 | 平台 | 桌面 | 手机 | 浅色 | 深色 | 选取 | 复制 | 滚动 | 边框 | 对齐 |\n'
        '| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |\n'
        '| 通知卡片 | 已通过 | Web | 正常 | 正常 | 正常 | 正常 | 正常 | 正常 | 正常 | 正常 | 正常 |\n\n'
        '- 支持成员结论与任务暂停\n'
        '- 支持验证结果、团队看守与评价请求\n'
        '   验收通过：tap-code-server team report --task T186 --status done\n'
        '接下来：\n- 检查结果';

    final items = teamNoticeItems(
      richNotice,
      entries: const [
        {'sessionId': 's_fe', 'member': '前端主力', 'taskId': 'task_186', 'taskCode': 'T186', 'kind': 'turn'},
      ],
    );
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      _page(
        SizedBox(
          width: 358,
          child: TeamNoticeCard(
            label: '团队通知 · 1 条成员进展',
            source: '团队发送',
            entries: [(item: items.single, title: '通知 Markdown', key: 'task:task_186')],
            text: richNotice,
            onReveal: (_) {},
          ),
        ),
      ),
    );

    // 兩行摘要不露出 ###、**、|---|、[...](file://...) 符號，且保留粗體與行內程式碼樣式。
    expect(find.textContaining('###', findRichText: true), findsNothing);
    expect(find.textContaining('**原文渲染**', findRichText: true), findsNothing);
    expect(find.textContaining('file:///', findRichText: true), findsNothing);
    expect(find.textContaining('| --- |', findRichText: true), findsNothing);

    // 展開原文：使用 MarkdownView 渲染標題、表格、清單與連結，不露出原始 Markdown 標記。
    await tester.tap(find.bySemanticsLabel('展开原文'));
    await tester.pumpAndSettle();

    expect(find.byType(MarkdownView), findsOneWidget);
    expect(find.byType(Table), findsOneWidget);
    expect(find.textContaining('修改摘要', findRichText: true), findsWidgets);
    expect(find.textContaining('### 修改摘要', findRichText: true), findsNothing);
    expect(find.textContaining('**原文渲染**', findRichText: true), findsNothing);
    expect(find.textContaining('| --- |', findRichText: true), findsNothing);
    expect(find.textContaining('支持成员结论与任务暂停', findRichText: true), findsWidgets);

    // 窄螢幕下超寬表格自身橫向捲動，卡片寬度不被撐破。
    expect(tester.getSize(find.byType(TeamNoticeCard)).width, lessThanOrEqualTo(358.1));
    final horizontalScrolls = tester
        .widgetList<SingleChildScrollView>(
          find.descendant(of: find.byType(MarkdownView), matching: find.byType(SingleChildScrollView)),
        )
        .where((s) => s.scrollDirection == Axis.horizontal);
    expect(horizontalScrolls, isNotEmpty);

    // 原文區支援文字選取與複製（存在 SelectionArea 且可透過 SelectAllSelectionEvent 取得文字）。
    expect(find.descendant(of: find.byType(TeamNoticeCard), matching: find.byType(SelectionArea)), findsOneWidget);
    final region = tester.state<SelectableRegionState>(
      find.descendant(of: find.byType(TeamNoticeCard), matching: find.byType(SelectableRegion)),
    );
    region.selectAll(SelectionChangedCause.keyboard);
    await tester.pump();
    final delegate = tester
        .widgetList<SelectionContainer>(
          find.descendant(of: find.byType(MarkdownView), matching: find.byType(SelectionContainer)),
        )
        .map((c) => c.delegate)
        .whereType<StaticSelectionContainerDelegate>()
        .first;
    final selected = delegate.getSelectedContent()?.plainText ?? '';
    expect(selected, contains('修改摘要'));
    expect(selected, contains('支持成员结论与任务暂停'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('两行摘要画出粗体与行内代码样式，超出两行时自动省略；评价请求与看守通知画成卡片', (tester) async {
    const summaryRaw =
        '### 结论标题\n'
        '已完成 **核心修复** 并运行 `flutter analyze` 通过，详见 [说明](https://example.com) '
        '补充一段较长的描述文字以验证两行摘要在窄宽度下保持最多两行并以省略号收尾不撑高卡片条目。';
    await tester.pumpWidget(
      _page(
        SizedBox(
          width: 340,
          child: Column(
            children: [
              TeamNoticeCard(
                label: '团队通知 · 1 条成员进展',
                source: '团队发送',
                entries: [
                  (
                    item: const TeamNoticeItem(
                      kind: 'turn',
                      member: '前端主力',
                      taskCode: 'T186',
                      result: '完成一轮工作',
                      detail: summaryRaw,
                      tone: TeamNoticeTone.done,
                    ),
                    title: '通知渲染',
                    key: 'task:t186',
                  ),
                ],
                text: '$teamNoticeHead成员有新的进展',
                onReveal: (_) {},
              ),
              TeamNoticeCard(
                label: '评价请求 · 1 位成员（续）',
                title: '评价请求（续）',
                source: '团队发送',
                entries: [
                  for (final item in teamNoticeItems(
                    '$teamNoticeHead用户请求评价成员（请求 ID：r1）。\n（续）\n成员「全栈牛马」（会话 ID：s_fs）：\n- T158 修复等待评价：已完成；最新结论：完成 **T158**',
                  ))
                    (item: item, title: null, key: 'work:1'),
                ],
                text:
                    '$teamNoticeHead用户请求评价成员（请求 ID：r1）。\n（续）\n成员「全栈牛马」（会话 ID：s_fs）：\n- T158 修复等待评价：已完成；最新结论：完成 **T158**',
                onReveal: (_) {},
              ),
            ],
          ),
        ),
      ),
    );

    // 檢查第一張卡片進展摘要的 RichText：最多 2 行、省略號，且含粗體與底色等寬程式碼 TextSpan。
    final richTexts = tester
        .widgetList<Text>(find.descendant(of: find.byType(TeamNoticeCard).first, matching: find.byType(Text)))
        .toList();
    final summaryText = richTexts.firstWhere((w) => (w.textSpan?.toPlainText() ?? '').startsWith('完成一轮工作 · '));
    expect(summaryText.maxLines, 2);
    expect(summaryText.overflow, TextOverflow.ellipsis);
    final children = (summaryText.textSpan! as TextSpan).children!.whereType<TextSpan>().toList();
    expect(children.any((s) => s.text == '核心修复' && s.style?.fontWeight == FontWeight.w500), isTrue);
    expect(children.any((s) => s.text == 'flutter analyze' && s.style?.backgroundColor != null), isTrue);
    expect(summaryText.textSpan!.toPlainText(), contains('结论标题：已完成 核心修复'));
    expect(summaryText.textSpan!.toPlainText(), isNot(contains('###')));
    expect(summaryText.textSpan!.toPlainText(), isNot(contains('https://example.com')));

    // 檢查評價請求（續）卡片。
    expect(find.textContaining('评价请求（续）', findRichText: true), findsOneWidget);
    expect(find.bySemanticsLabel('全栈牛马，请统筹评价 · 1 项任务'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('在对话 Conversation 内电脑版 UiScale 缩放下卷动原文后，滑鼠拖曳选取精准命中该行不往下偏移', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final longLines = [
      '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：',
      for (var i = 1; i <= 26; i++) '- 第${i.toString().padLeft(2, '0')}行输出记录内容用于测试原文卷动选取精准度_$i',
      '接下来：\n- "\$TAP_CODE_SERVER" --data-dir "\$TAP_CODE_DATA_DIR" team status',
    ].join('\n');

    final feed = _NoticeFeed([
      UserEvent(uuid: 'u_notice', at: 1000, text: longLines),
      AssistantEvent(uuid: 'a_reply', at: 2000, text: '已审阅进度。'),
    ]);

    await tester.pumpWidget(
      wrap(
        UiScale(
          touch: false,
          child: Conversation(
            feed: feed,
            agent: 'claude',
            live: false,
            running: false,
            onMissing: (_) {},
            userItem: (item) => (
              text: null,
              above: null,
              below: null,
              replace: TeamNoticeCard(
                key: ValueKey('notice:${item.key}'),
                label: '团队通知 · 1 条成员进展',
                source: '团队发送',
                entries: [
                  (
                    item: const TeamNoticeItem(
                      kind: 'turn',
                      member: '后端开发',
                      taskCode: 'T193',
                      result: '完成一轮工作',
                      detail: '长日志输出测试',
                      tone: TeamNoticeTone.done,
                    ),
                    title: '选取偏移修复',
                    key: 'task:t193',
                  ),
                ],
                text: item.text,
                markdown: true,
                openText: true,
                onReveal: (_) {},
              ),
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    // 確認真的處於電腦版 14/13 UiScale 縮放之下（比例為 1 時舊版不會發生座標偏移，會導致回歸測試失效）。
    expect(UiScale.scaleOf(tester.element(find.byType(Conversation))), closeTo(14 / 13, 1e-6));

    // 確認兩個 $ 環境變數在 live: false 下原樣保留，不被當成數學公式吃掉。
    final innerScrollFinder = find
        .descendant(of: find.byType(TeamNoticeCard), matching: find.byType(SingleChildScrollView))
        .first;
    final scrollableFinder = find
        .descendant(
          of: innerScrollFinder,
          matching: find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.down),
        )
        .first;
    final scrollableState = tester.state<ScrollableState>(scrollableFinder);

    // 將內層原文大幅往下捲動 260 邏輯像素（舊版在電腦版 14/13 縮放下會往下偏移約 20px 即整整一行）。
    scrollableState.position.jumpTo(260);
    await tester.pumpAndSettle();

    const targetToken = '第18行输出记录内容用于测试原文卷动选取精准度_18';
    final targetFinder = find.descendant(
      of: find.byType(TeamNoticeCard),
      matching: find.textContaining(targetToken, findRichText: true),
    );
    expect(targetFinder, findsOneWidget);

    final rect = tester.getRect(targetFinder);
    final gesture = await tester.startGesture(Offset(rect.left + 4, rect.center.dy), kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 50));
    await gesture.moveTo(Offset(rect.right - 4, rect.center.dy));
    await tester.pump(const Duration(milliseconds: 50));
    await gesture.up();
    await tester.pumpAndSettle();

    final delegate = tester
        .widgetList<SelectionContainer>(
          find.descendant(of: find.byType(MarkdownView), matching: find.byType(SelectionContainer)),
        )
        .map((c) => c.delegate)
        .whereType<StaticSelectionContainerDelegate>()
        .first;
    final selectedText = delegate.getSelectedContent()?.plainText ?? '';
    expect(selectedText, contains('第18行'));
    expect(selectedText, isNot(contains('第19行')));
    expect(selectedText, isNot(contains('第20行')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('通知卡片成员完成回报有结构化内容时显示第一行内容，真的为空时不写冒号与「回报」', (tester) async {
    const raw =
        '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n'
        '1. 「前端主力」完成了任务 T01「按钮修复」的一轮工作（已回报完成，待验收）。\n'
        '2. 「后端开发」完成了任务 T02「空回报检查」的一轮工作（已回报完成，待验收）。';
    final items = teamNoticeItems(
      raw,
      entries: const [
        {
          'sessionId': 's_fe',
          'member': '前端主力',
          'taskId': 't1',
          'taskCode': 'T01',
          'kind': 'turn',
          'detail': '回报：\n### 提交\nabc1234\n\n### 改动\n修好按钮\n\n本轮最后回复：\n已完成。',
        },
        {'sessionId': 's_be', 'member': '后端开发', 'taskId': 't2', 'taskCode': 'T02', 'kind': 'turn', 'detail': '回报：\n'},
      ],
    );
    await tester.pumpWidget(
      _page(
        TeamNoticeCard(
          label: '团队通知 · 2 条成员进展',
          source: '团队发送',
          entries: [(item: items[0], title: '按钮修复', key: 'task:t1'), (item: items[1], title: '空回报检查', key: 'task:t2')],
          text: raw,
          onReveal: (_) {},
        ),
      ),
    );
    expect(find.bySemanticsLabel('前端主力 T01 按钮修复，完成一轮工作 · 回报：提交：abc1234'), findsOneWidget);
    expect(find.bySemanticsLabel('后端开发 T02 空回报检查，完成一轮工作'), findsOneWidget);
    expect(find.textContaining('完成一轮工作 · 回报：', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('通知卡片附带团队规则默认收起，点击展开逐条查看规则、再点收起，原文按钮照常工作', (tester) async {
    const raw =
        '【团队规则已更新】\n'
        '- 不得直接推送到远程仓库\n'
        '- 修改界面后必须截四组视口\n\n'
        '【团队通知】成员有新的进展（自动发送，不是用户的消息）：\n'
        '1. 「后端开发」完成了任务 T01「补全接口」的一轮工作。结论：单测已通过';
    final sections = [
      const TeamPromptSection(kind: 'rules_update', text: '【团队规则已更新】\n- 不得直接推送到远程仓库\n- 修改界面后必须截四组视口'),
      const TeamPromptSection(
        kind: 'notice',
        text: '【团队通知】成员有新的进展（自动发送，不是用户的消息）：\n1. 「后端开发」完成了任务 T01「补全接口」的一轮工作。结论：单测已通过',
      ),
    ];
    final items = teamNoticeItems(raw, sections: sections);
    await tester.pumpWidget(
      _page(
        SizedBox(
          width: 420,
          child: TeamNoticeCard(
            label: '团队通知 · 1 条成员进展 · 附带团队规则更新',
            source: '团队发送',
            entries: [for (final it in items) (item: it, title: null, key: null)],
            text: raw,
            onReveal: (_) {},
          ),
        ),
      ),
    );

    // 預設收起，不顯示規則條目，且整個畫面沒有產品名；讀屏狀態由 expanded 與 hint 表達，label 不重複寫狀態。
    final rulesToggle = find.byWidgetPredicate(
      (w) => w is Semantics && w.properties.button == true && w.properties.label == '团队规则已更新',
    );
    expect(find.textContaining('团队发送', findRichText: true), findsOneWidget);
    expect(find.textContaining('Tap-Code', findRichText: true), findsNothing);
    expect(rulesToggle, findsOneWidget);
    expect(tester.widget<Semantics>(rulesToggle).properties.expanded, isFalse);
    expect(tester.widget<Semantics>(rulesToggle).properties.hint, '展开内容');
    expect(find.textContaining('不得直接推送到远程仓库', findRichText: true), findsNothing);
    expect(find.textContaining('修改界面后必须截四组视口', findRichText: true), findsNothing);

    // 點擊該列展開逐條規則。
    await tester.tap(rulesToggle);
    await tester.pump();
    expect(tester.widget<Semantics>(rulesToggle).properties.expanded, isTrue);
    expect(tester.widget<Semantics>(rulesToggle).properties.hint, '收起内容');
    expect(find.textContaining('不得直接推送到远程仓库', findRichText: true), findsOneWidget);
    expect(find.textContaining('修改界面后必须截四组视口', findRichText: true), findsOneWidget);

    // 再點收起。
    await tester.tap(rulesToggle);
    await tester.pump();
    expect(tester.widget<Semantics>(rulesToggle).properties.expanded, isFalse);
    expect(tester.widget<Semantics>(rulesToggle).properties.hint, '展开内容');
    expect(find.textContaining('不得直接推送到远程仓库', findRichText: true), findsNothing);

    // 鍵盤聚焦後按 Enter 與空白鍵也能展開與收起。
    final focusNode = tester
        .widget<Focus>(
          find
              .descendant(of: find.byKey(const ValueKey('notice-line:0:rules_updated')), matching: find.byType(Focus))
              .first,
        )
        .focusNode!;
    focusNode.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(tester.widget<Semantics>(rulesToggle).properties.expanded, isTrue);
    expect(find.textContaining('不得直接推送到远程仓库', findRichText: true), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(tester.widget<Semantics>(rulesToggle).properties.expanded, isFalse);
    expect(find.textContaining('不得直接推送到远程仓库', findRichText: true), findsNothing);

    // 原文按鈕照常展開與收起整段原文。
    await tester.tap(find.bySemanticsLabel('展开原文'));
    await tester.pump();
    expect(find.textContaining('不得直接推送到远程仓库', findRichText: true), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('收起原文'));
    await tester.pump();
    expect(find.textContaining('不得直接推送到远程仓库', findRichText: true), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('formatTeamSectionMarkdown 只还原被压扁成单行的条列，不转换标题、分隔线或一般含破折号的句子', () {
    const collapsed = '以下规则已写入成员的角色说明。 - 不要发起验证（team verify）：由统筹统一验证。 - 不要推送到远程仓库：由统筹或用户推送。 - 团队守则已附在成员的角色说明中。';
    expect(
      formatTeamSectionMarkdown(collapsed),
      contains('\n\n- 不要发起验证（team verify）：由统筹统一验证。\n- 不要推送到远程仓库：由统筹或用户推送。\n- 团队守则已附在成员的角色说明中。'),
    );

    const collapsedWithInnerDash = '以下规则： - 保持 A - B 两端一致。 - 不要推送到远程仓库。';
    expect(formatTeamSectionMarkdown(collapsedWithInnerDash), '以下规则：\n\n- 保持 A - B 两端一致。\n- 不要推送到远程仓库。');

    const ordered = '规则：1. 先测试 2. 再提交';
    expect(formatTeamSectionMarkdown(ordered), '规则：\n\n1. 先测试\n2. 再提交');

    const multiline = '- 保留原本换行\n- 不重复改动';
    expect(formatTeamSectionMarkdown(multiline), multiline);

    // 一般單行句子含「# 」「---」「 - 」「1. 」皆不被誤轉為標題、分隔線或條列。
    for (final plain in const [
      '参见 issue # 12 的讨论后再改',
      '用 --- 作为分隔符',
      '前端 - 后端 - 数据库三端已同步',
      '版本 1. 2 已发布',
      'A - B 两端同步完成',
      '共 1 - 2 天完成',
    ]) {
      expect(formatTeamSectionMarkdown(plain), plain, reason: plain);
    }
  });
}
