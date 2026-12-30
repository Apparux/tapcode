// 等你的卡片：權限請求（允许、拒绝、拒绝并说明、在终端里选、本会话都允许的說明）、提問（都答了才能提交、
// 單選與多選、「其他」自己寫）、信任資料夾與新的 hook、CLI 自己的選單、只有終端提醒時 CLI 正在做的那一步，命令照
// 語法上色（摘要用主題的顏色，命令區塊用終端那一組），以及淺色、深色的截圖（378 寬：402 寬的手機左右各留 12）。
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/approval_flow.dart' show summaryPreviewsDetail;
import 'package:tap_code/logic/tab_overview.dart'
    show TabCardCommandApproval, TabCardOpenToHandle, classifyTabCardApproval;
import 'package:tap_code/logic/team_pending.dart' show syntheticApprovalEvent;
import 'package:tap_code/logic/transcript.dart' show ToolStep;
import 'package:tap_code/pages/session/addon_field.dart' show FieldAddons;
import 'package:tap_code/pages/session/approval.dart';
import 'package:tap_code/pages/team/team_approval_card.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/code_tones.dart' show codeTones;
import 'package:tap_code/ui/controls.dart' show mix;
import 'package:tap_code/ui/shell_text.dart' show shellSpans;

import 'composer_test.dart' show phone;
import 'login_test.dart' show enabled, wrap;

final install = Approval.fromJson({
  'id': 'p1',
  'tool': 'Bash',
  'summary': 'npm ci',
  'detail': '# 安装依赖',
  'sessionRule': 'Bash(npm ci:*)',
});

final ask = Approval.fromJson({
  'id': 'p2',
  'tool': 'AskUserQuestion',
  'summary': '',
  'questions': [
    {
      'question': '用哪个数据库？',
      'header': '数据库',
      'multiSelect': false,
      'options': [
        {'label': 'SQLite', 'description': '单文件，部署简单'},
        {'label': 'Postgres', 'description': '功能完整，需要另外部署'},
      ],
    },
    {
      'question': '要哪些功能？',
      'header': '功能',
      'multiSelect': true,
      'options': [
        {'label': '登录', 'description': '账号与密码'},
        {'label': '导出'},
      ],
    },
  ],
});

/// 各種詞都有的命令：請求只畫整段命令的框，摘要那一行另外看（見 [coloredStep]）。
final colored = Approval.fromJson({
  'id': 'p3',
  'tool': 'Bash',
  'summary': r'FOO=1 npm ci --prefer-offline "$HOME/x"',
  'detail': 'FOO=1 npm ci --prefer-offline "\$HOME/x"\n# 安装依赖\ncargo build --release 2>&1 | tee "\$LOG"',
});

/// 同一條命令，只有終端提醒時（CLI 正在做的那一步）：工具與摘要寫成一行。
final coloredStep = ToolStep(key: 't8', id: 't8', name: 'Bash', summary: r'FOO=1 npm ci --prefer-offline "$HOME/x"');

/// 只有終端提醒時 CLI 正在做的那一步（紀錄裡還沒有結果的工具），命令有兩行。
final running = ToolStep(key: 't9', id: 't9', name: 'Bash', summary: 'npm ci', detail: 'npm ci \\\n  --prefer-offline');

/// CLI 自己開的選單（接手畫面上的，列成按鈕）。
const proceed = WaitingMenu(
  title: 'Do you want to proceed?',
  items: [
    (number: 1, label: 'Yes', selected: true, checked: null, writeIn: false),
    (
      number: 2,
      label: "Yes, and don't ask again for npm ci commands in /srv/web-app",
      selected: false,
      checked: null,
      writeIn: false,
    ),
    (
      number: 3,
      label: 'No, and tell Claude what to do differently (esc)',
      selected: false,
      checked: null,
      writeIn: false,
    ),
  ],
);

typedef Decided = ({Decision decision, String? message, Map<String, Object>? answers});

Widget card(
  Approval? approval,
  List<Decided> decided, {
  String? startup,
  VoidCallback? onTrust,
  String agent = 'claude',
  ToolStep? open,
  WaitingMenu? menu,
  ValueChanged<int>? onMenuPick,
  AskLeadCard? askLead,
  FieldAddons? fieldAddons,
  bool menuReading = false,
}) => Align(
  alignment: Alignment.topCenter,
  child: SingleChildScrollView(
    child: RepaintBoundary(
      key: const ValueKey('card'),
      // 底色照主題（對話視圖的底），卡片半透明的底色才跟網頁端一樣。
      child: Builder(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).bg,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: WaitingCard(
              agent: agent,
              approval: approval,
              message: approval == null ? '终端里有选项在等你选择' : null,
              startup: startup,
              startupPath: '/srv/web-app',
              onDecide: (decision, {message, answers, option, persist = false}) =>
                  decided.add((decision: decision, message: message, answers: answers)),
              onTrust: onTrust,
              onTerminal: () => decided.add((decision: Decision.terminal, message: null, answers: null)),
              open: open,
              menu: menu,
              onMenuPick: onMenuPick,
              askLead: askLead,
              fieldAddons: fieldAddons,
              menuReading: menuReading,
            ),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  test('命令的註解：等寬字型有斜體時才斜（系統的 SF Mono、Menlo），打包的 Inconsolata 照直的畫（不合成斜的）', () {
    final before = TapText.code;
    final ui = TapText.ui;
    addTearDown(() => TapText.use(ui: ui, mono: before));
    const c = TapColors.light;
    TextStyle? comment() => (shellSpans('# 安装依赖', c, term: true).first as TextSpan).style;
    TapText.use(ui: ui, mono: TapFaces.inconsolata);
    expect(comment()?.fontStyle, isNull);
    TapText.use(ui: ui, mono: TapFaces.appleMono);
    expect(comment()?.fontStyle, FontStyle.italic);
  });

  for (final brightness in Brightness.values) {
    testWidgets('權限請求與提問（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(card(install, []), brightness));
      await tester.pumpAndSettle();
      await expectLater(
        find.byKey(const ValueKey('card')),
        matchesGoldenFile('goldens/approval_${brightness.name}.png'),
      );
      await tester.pumpWidget(wrap(card(ask, []), brightness));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('SQLite，单文件，部署简单'));
      // 手機多題單選於 220ms 後自動切換至第 2 題（C5 分步精靈）。
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('登录，账号与密码'));
      await tester.pumpAndSettle();
      if (brightness == Brightness.light) {
        await expectLater(find.byKey(const ValueKey('card')), matchesGoldenFile('goldens/ask_${brightness.name}.png'));
      }
    });

    // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
    if (brightness == Brightness.light) {
      testWidgets('只有終端提醒：CLI 正在做的那一步與它的選單（${brightness.name}）', (tester) async {
        await phone(tester);
        await tester.pumpWidget(wrap(card(null, [], open: running, menu: proceed), brightness));
        await tester.pumpAndSettle();
        await expectLater(
          find.byKey(const ValueKey('card')),
          matchesGoldenFile('goldens/waiting_open_${brightness.name}.png'),
        );
      });
    }

    // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
    if (brightness == Brightness.light) {
      testWidgets('讀不到 CLI 的選單：寫「未能识别选项」，給「在终端中处理」（${brightness.name}）', (tester) async {
        await phone(tester);
        final decided = <Decided>[];
        await tester.pumpWidget(wrap(card(null, decided), brightness));
        await tester.pumpAndSettle();
        expect(find.text('未能识别选项，请在终端中处理。'), findsOneWidget);
        await expectLater(
          find.byKey(const ValueKey('card')),
          matchesGoldenFile('goldens/waiting_hint_${brightness.name}.png'),
        );
        await tester.tap(find.bySemanticsLabel('在终端中处理'));
        expect(decided.map((item) => item.decision), [Decision.terminal]);
      });
    }

    // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
    if (brightness == Brightness.light) {
      testWidgets('提問卡讀不到提問前的說明：少了 hook 時寫原因、可以重新連接（${brightness.name}）', (tester) async {
        await phone(tester);
        final decided = <Decided>[];
        var reconnects = 0;
        AskLeadCard missing({bool scheduled = false}) =>
            (text: null, markdown: false, hook: (scheduled: scheduled, onReconnect: () => reconnects++));
        await tester.pumpWidget(wrap(card(ask, decided, askLead: missing()), brightness));
        await tester.pumpAndSettle();
        expect(find.textContaining('此会话启动时尚未加上提供「提问前的说明」的 hook'), findsOneWidget);
        // 讀不到選單的說明只在沒有請求時寫。
        expect(find.text('未能识别选项，请在终端中处理。'), findsNothing);
        await expectLater(
          find.byKey(const ValueKey('card')),
          matchesGoldenFile('goldens/ask_missing_${brightness.name}.png'),
        );
        await tester.tap(find.bySemanticsLabel('重新连接'));
        await tester.tap(find.bySemanticsLabel('到终端查看'));
        expect(reconnects, 1);
        expect(decided.map((item) => item.decision), [Decision.terminal]);
        // 排定了：寫「已排定重新连接」，按不下。
        await tester.pumpWidget(wrap(card(ask, decided, askLead: missing(scheduled: true)), brightness));
        await tester.pumpAndSettle();
        expect(find.text('重新连接'), findsNothing);
        await tester.tap(find.bySemanticsLabel('已排定重新连接'));
        expect(reconnects, 1);
      });
    }

    // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
    if (brightness == Brightness.light) {
      testWidgets('Codex 啟動時問要不要信任新的 hook（${brightness.name}）', (tester) async {
        await phone(tester);
        await tester.pumpWidget(wrap(card(null, [], agent: 'codex', startup: 'hooks', onTrust: () {}), brightness));
        await tester.pumpAndSettle();
        await expectLater(
          find.byKey(const ValueKey('card')),
          matchesGoldenFile('goldens/trust_hooks_${brightness.name}.png'),
        );
      });
    }

    testWidgets('命令照語法上色：摘要與命令區塊統一用主題語法色（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(card(null, [], open: coloredStep, menu: proceed), brightness));
      await tester.pumpAndSettle();
      final c = brightness == Brightness.light ? TapColors.light : TapColors.dark;
      // 摘要（`.approval-tool code`）：命令名是正文色加粗，旗標是強調色，字串是成功色，變數與前置的環境變數偏紅。
      final line = lineOf(tester, r'FOO=1 npm ci --prefer-offline "$HOME/x"');
      expect(styleIn(line, 'npm')?.color, c.fg);
      expect(styleIn(line, 'npm')?.fontWeight, FontWeight.w600);
      expect(styleIn(line, '--prefer-offline')?.color, c.brand);
      expect(styleIn(line, '"')?.color, c.success);
      expect(styleIn(line, r'$HOME')?.color, mix(c.destructive, 0.75, c.fg));
      expect(styleIn(line, 'FOO=')?.color, mix(c.destructive, 0.75, c.fg));
      // 一般的字（`ci`）照摘要的正文色，不另外上色。
      expect(styleIn(line, ' ci '), isNull);
      // 命令區塊用代碼的語法色：官方配色是淡底的一組，主題自己寫了 --code-bg 的照主題（ui/code_tones.dart）。
      final code = codeTones(c, dark: brightness == Brightness.dark);
      await tester.pumpWidget(wrap(card(colored, []), brightness));
      await tester.pumpAndSettle();
      final block = lineOf(
        tester,
        'FOO=1 npm ci --prefer-offline "\$HOME/x"\n# 安装依赖\ncargo build --release 2>&1 | tee "\$LOG"',
      );
      expect(styleIn(block, '# 安装依赖')?.color, code.hlComment);
      expect(styleIn(block, '# 安装依赖')?.fontStyle, isNull);
      expect(styleIn(block, 'cargo')?.color, code.codeFg);
      expect(styleIn(block, 'cargo')?.fontWeight, FontWeight.w600);
      expect(styleIn(block, '--release')?.color, code.hlFunction);
      expect(styleIn(block, '2>&1')?.color, code.hlMeta);
      expect(styleIn(block, '|')?.color, code.hlMeta);
      expect(styleIn(block, '"')?.color, code.hlString);
      expect(styleIn(block, r'$LOG')?.color, code.hlAttr);
    });
  }

  testWidgets('命令那一行：動詞膠囊與等寬命令保持明確間距', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(card(null, [], open: running, menu: proceed), Brightness.light));
    await tester.pumpAndSettle();
    final line = find.byWidgetPredicate((widget) => widget is RichText && widget.text.toPlainText().endsWith('npm ci'));
    final paragraph = tester.renderObject<RenderParagraph>(line.first);
    // 前方為動詞微膠囊與間距兩個 WidgetSpan（佔偏移 0、1），命令從膠囊右側留白後開始。
    final boxes = paragraph.getBoxesForSelection(const TextSelection(baseOffset: 2, extentOffset: 3));
    expect(boxes.first.left, greaterThan(34));
  });

  group('命令與 CLI 寫的說明分開寫：說明在標題右邊，框裡只有命令', () {
    Future<(String command, String? reason)> shown(WidgetTester tester, String summary, String? detail) async {
      await phone(tester);
      final approval = Approval.fromJson({'id': 'p7', 'tool': 'Bash', 'summary': summary, 'detail': ?detail});
      await tester.pumpWidget(wrap(card(approval, []), Brightness.light));
      await tester.pumpAndSettle();
      // `$` 自成一個 Text（選字、複製時不帶它），後面才是命令。
      final command = [
        for (final text in tester.widgetList<Text>(
          find.descendant(of: find.byType(ApprovalDetail), matching: find.byType(Text)),
        ))
          text.data ?? text.textSpan!.toPlainText(),
      ].join(' ');
      final reasons = [
        for (final text in tester.widgetList<Text>(find.byType(Text)))
          if (text.textAlign == TextAlign.right) text.data!,
      ];
      return (command, reasons.singleOrNull);
    }

    for (final (name, summary, detail, command, reason) in [
      ('一行的命令，後面接說明', 'npm ci', '# 安装依赖', r'$ npm ci', '安装依赖'),
      ('好幾行的命令，後面接說明', 'cd app && …', 'cd app &&\n  npm ci\n\n# 安装依赖', '\$ cd app &&\n  npm ci', '安装依赖'),
      ('說明有兩行', 'npm ci', '# 安装依赖\n用离线缓存', r'$ npm ci', '安装依赖\n用离线缓存'),
      ('沒有說明', 'npm ci', null, r'$ npm ci', null),
      ('命令自己以註解開頭：不當成說明', '# 安装依赖', '# 安装依赖\nnpm ci', '# 安装依赖\nnpm ci', null),
    ]) {
      testWidgets(name, (tester) async {
        expect(await shown(tester, summary, detail), (command, reason));
      });
    }
  });

  // 邊框是冷灰的主題照色相混色會繞經粉紅，看起來像出錯。
  testWidgets('等你處理的卡片細邊是琥珀色，不偏粉紅', (tester) async {
    await phone(tester);
    for (final brightness in Brightness.values) {
      await tester.pumpWidget(wrap(card(install, []), brightness));
      await tester.pumpAndSettle();
      final frame = tester.widget<Container>(
        find.descendant(of: find.byType(WaitingFrame), matching: find.byType(Container)).first,
      );
      final edge = ((frame.decoration! as BoxDecoration).border! as Border).top.color;
      expect(HSLColor.fromColor(edge).hue, inInclusiveRange(20, 60), reason: '${brightness.name} $edge');
    }
  });

  testWidgets('權限請求：允许、拒绝、在终端里选；「本会话都允许」寫出加上的規則', (tester) async {
    await phone(tester);
    final decided = <Decided>[];
    await tester.pumpWidget(wrap(card(install, decided), Brightness.light));
    expect(find.text('等待批准'), findsOneWidget);
    // 讀屏先聽到是誰在等。
    expect(find.bySemanticsLabel(RegExp('^Claude Code 等待批准')), findsOneWidget);
    expect(find.textContaining('Bash(npm ci:*)'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('允许'));
    await tester.tap(find.bySemanticsLabel('本会话都允许'));
    await tester.tap(find.bySemanticsLabel('拒绝'));
    await tester.tap(find.bySemanticsLabel('在终端里选'));
    expect(
      [for (final item in decided) item.decision],
      [Decision.allow, Decision.allowSession, Decision.deny, Decision.terminal],
    );
  });

  testWidgets('拒绝并说明：寫了才能送，送出的是寫的話', (tester) async {
    await phone(tester);
    final decided = <Decided>[];
    await tester.pumpWidget(wrap(card(install, decided), Brightness.light));
    await tester.tap(find.bySemanticsLabel('拒绝并说明…'));
    await tester.pumpAndSettle();
    expect(enabled(tester, '拒绝并发送'), isFalse);
    await tester.enterText(find.byType(EditableText), '改用 pnpm install');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('拒绝并发送'));
    expect(decided.single.decision, Decision.deny);
    expect(decided.single.message, '改用 pnpm install');
    // 取消：說明欄收起。
    await tester.tap(find.bySemanticsLabel('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(EditableText), findsNothing);
  });

  testWidgets('提問：每一題都答了才能提交；單選、多選與「其他」', (tester) async {
    await phone(tester);
    final decided = <Decided>[];
    await tester.pumpWidget(wrap(card(ask, decided), Brightness.light));
    expect(find.text('等待回答'), findsOneWidget);
    // 手機多題採分步精靈：第 1 題尚未全部答完時顯示「下一题」，不顯示「提交回答」。
    expect(find.bySemanticsLabel('提交回答'), findsNothing);
    expect(find.bySemanticsLabel('下一题'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Postgres，功能完整，需要另外部署'));
    await tester.tap(find.bySemanticsLabel('SQLite，单文件，部署简单'));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    // 自動切換至第 2 題（多選）。
    expect(find.text('可多选'), findsOneWidget);
    expect(find.bySemanticsLabel('提交回答'), findsNothing);
    await tester.tap(find.bySemanticsLabel('登录，账号与密码'));
    await tester.tap(find.bySemanticsLabel('导出'));
    // 多選的「其他」：寫的字接在選的後面。
    await tester.tap(find.bySemanticsLabel('其他，自己写回答'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), '搜索');
    await tester.pump();
    expect(enabled(tester, '提交回答'), isTrue);
    await tester.tap(find.bySemanticsLabel('提交回答'));
    expect(decided.single.decision, Decision.answer);
    expect(decided.single.answers, {
      '用哪个数据库？': 'SQLite',
      '要哪些功能？': ['登录', '导出', '搜索'],
    });
  });

  testWidgets('提問的單選選「其他」：回答是寫的字；不回答是拒絕', (tester) async {
    await phone(tester);
    final decided = <Decided>[];
    await tester.pumpWidget(wrap(card(ask, decided), Brightness.light));
    await tester.tap(find.bySemanticsLabel('其他，自己写回答'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), 'MySQL');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('下一题'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('登录，账号与密码'));
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('提交回答'));
    expect(decided.single.answers, {
      '用哪个数据库？': 'MySQL',
      '要哪些功能？': ['登录'],
    });
    // 「不回答」需滿 600ms 防誤觸保護後方可觸發。
    await tester.pump(const Duration(milliseconds: 650));
    await tester.tap(find.bySemanticsLabel('不回答'));
    expect(decided.last.decision, Decision.deny);
  });

  testWidgets('只有終端提醒：寫出 CLI 正在做的那一步，多行的命令另外一塊；選單列成按鈕，點了交回編號', (tester) async {
    await phone(tester);
    final decided = <Decided>[];
    final picked = <int>[];
    await tester.pumpWidget(
      wrap(card(null, decided, open: running, menu: proceed, onMenuPick: picked.add), Brightness.light),
    );
    // 只有終端的選單、不知道是哪一種請求時，標題不說成「批准」。
    expect(find.text('等待处理'), findsOneWidget);
    expect(find.text('Do you want to proceed?'), findsOneWidget);
    expect(styleIn(lineOf(tester, 'npm ci'), 'npm')?.fontWeight, FontWeight.w600);
    expect(
      styleIn(lineOf(tester, 'npm ci \\\n  --prefer-offline'), '--prefer-offline')?.color,
      codeTones(TapColors.light, dark: false).hlFunction,
    );
    await tester.tap(find.bySemanticsLabel("Yes, and don't ask again for npm ci commands in /srv/web-app"));
    expect(picked, [2]);
    await tester.tap(find.bySemanticsLabel('在终端里选'));
    expect([for (final item in decided) item.decision], [Decision.terminal]);
    // 命令只有一行（跟摘要一樣）時不另外畫一塊。
    final single = ToolStep(key: 't8', id: 't8', name: 'Bash', summary: 'npm ci', detail: 'npm ci');
    await tester.pumpWidget(wrap(card(null, [], open: single), Brightness.light));
    expect(
      find.byWidgetPredicate((widget) => widget is RichText && widget.text.toPlainText() == 'npm ci'),
      findsNothing,
    );
    expect(find.text('终端里有选项在等你选择'), findsOneWidget);
  });

  testWidgets('Codex 啟動時問要不要信任新的 hook：照適配器寫說明，按了信任；在终端里选、底下的小字', (tester) async {
    await phone(tester);
    var trusted = 0;
    final decided = <Decided>[];
    await tester.pumpWidget(
      wrap(card(null, decided, agent: 'codex', startup: 'hooks', onTrust: () => trusted++), Brightness.light),
    );
    expect(find.text('等待确认：是否信任新的 hook'), findsOneWidget);
    expect(find.textContaining('Tap-Code 通过两个 hook 把 Codex 的审批与提问显示为对话页上的卡片'), findsOneWidget);
    expect(
      find.text(
        '「信任并继续」会信任此次列出的全部 hook；如需逐项查看，请在终端里选择「Review hooks」。不信任时，Codex 的审批与提问仍在终端里进行。'
        '在此期间发送的消息将加入队列，完成选择后发出。',
      ),
      findsOneWidget,
    );
    await tester.tap(find.bySemanticsLabel('信任并继续'));
    expect(trusted, 1);
    await tester.tap(find.bySemanticsLabel('在终端里选'));
    expect([for (final item in decided) item.decision], [Decision.terminal]);
  });

  testWidgets('在终端里选：權限請求、信任資料夾、CLI 的選單都交出去，提問的是「在终端里答」', (tester) async {
    await phone(tester);
    final decided = <Decided>[];
    for (final shown in [
      card(install, decided),
      card(null, decided, startup: 'trust', onTrust: () {}),
      card(null, decided, menu: proceed),
    ]) {
      await tester.pumpWidget(wrap(shown, Brightness.light));
      await tester.tap(find.bySemanticsLabel('在终端里选'));
    }
    await tester.pumpWidget(wrap(card(ask, decided), Brightness.light));
    await tester.tap(find.bySemanticsLabel('在终端里答'));
    expect([for (final item in decided) item.decision], List.filled(4, Decision.terminal));
  });

  testWidgets('啟動時問要不要信任資料夾：寫出路徑，按了信任', (tester) async {
    await phone(tester);
    var trusted = 0;
    await tester.pumpWidget(wrap(card(null, [], startup: 'trust', onTrust: () => trusted++), Brightness.light));
    expect(find.text('等待确认：是否信任此文件夹'), findsOneWidget);
    expect(find.text('/srv/web-app'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('信任这个文件夹'));
    expect(trusted, 1);
  });

  testWidgets('只有終端提醒：寫出提醒的內容，沒有允許的按鈕，讀不到選單時接「在终端中处理」', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(card(null, []), Brightness.light));
    expect(find.text('等待处理'), findsOneWidget);
    expect(find.text('终端里有选项在等你选择'), findsOneWidget);
    expect(find.bySemanticsLabel('允许'), findsNothing);
    expect(find.bySemanticsLabel('在终端中处理'), findsOneWidget);
    // 還在讀選單：先寫「正在读取选项…」，不給「在终端中处理」，也不顯示終端畫面。
    await tester.pumpWidget(wrap(card(null, [], menuReading: true), Brightness.light));
    expect(find.text('正在读取选项…'), findsOneWidget);
    expect(find.bySemanticsLabel('在终端中处理'), findsNothing);
    // 卡片上列了選單、信任的選擇時不寫（在卡片上直接選）。
    await tester.pumpWidget(wrap(card(null, [], menu: proceed), Brightness.light));
    expect(find.bySemanticsLabel('在终端中处理'), findsNothing);
    await tester.pumpWidget(wrap(card(null, [], startup: 'trust', onTrust: () {}), Brightness.light));
    expect(find.bySemanticsLabel('在终端中处理'), findsNothing);
  });

  testWidgets('提問前的說明：讀不到（一般的說法）、從終端讀到的、CLI 交來的', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(card(ask, [], askLead: (text: null, markdown: false, hook: null)), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.text('提问前的说明在回答后才会出现在对话里。'), findsOneWidget);
    expect(find.bySemanticsLabel('到终端查看'), findsOneWidget);
    expect(find.bySemanticsLabel('重新连接'), findsNothing);
    // 一般的說法跟「到终端查看」同一行（網頁端 flex-wrap 放得下就不換行）。
    expect(
      tester.getCenter(find.text('提问前的说明在回答后才会出现在对话里。')).dy,
      closeTo(tester.getCenter(find.bySemanticsLabel('到终端查看')).dy, 1),
    );
    await tester.pumpWidget(
      wrap(card(ask, [], askLead: (text: '先看两种做法：侧边栏或标签页。', markdown: false, hook: null)), Brightness.light),
    );
    await tester.pumpAndSettle();
    expect(find.text('提问前的说明'), findsOneWidget);
    expect(find.text('读自终端，回答后会出现在对话里'), findsOneWidget);
    // 多題時預設收起，點擊標題列展開後再顯示內文。
    expect(find.text('先看两种做法：侧边栏或标签页。'), findsNothing);
    await tester.tap(find.text('提问前的说明'));
    await tester.pumpAndSettle();
    expect(find.text('先看两种做法：侧边栏或标签页。'), findsOneWidget);
    await tester.pumpWidget(
      wrap(card(ask, [], askLead: (text: '先看两种做法。', markdown: true, hook: null)), Brightness.light),
    );
    await tester.pumpAndSettle();
    expect(find.text('回答后会出现在对话里'), findsOneWidget);
    expect(find.text('先看两种做法。'), findsOneWidget);
    // 單題且說明不超過 200 字時預設展開。
    final singleAsk = Approval.fromJson({
      'id': 'p2-single',
      'tool': 'AskUserQuestion',
      'summary': '',
      'questions': [
        {
          'question': '用哪个数据库？',
          'header': '数据库',
          'multiSelect': false,
          'options': [
            {'label': 'SQLite', 'description': '单文件，部署简单'},
          ],
        },
      ],
    });
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      wrap(card(singleAsk, [], askLead: (text: '先看两种做法。', markdown: true, hook: null)), Brightness.light),
    );
    await tester.pumpAndSettle();
    expect(find.text('提问前的说明'), findsOneWidget);
    expect(find.text('先看两种做法。'), findsOneWidget);
  });

  testWidgets('301 字長單行命令與超限截斷命令／差異／MCP：顯示結尾、不重複標題原因，超限標示仅显示部分内容（會話卡與團隊卡一致）', (tester) async {
    await phone(tester);
    const tail = ' && rm -rf ./build-cache';
    final cmd301 = 'echo ${'a' * (301 - 5 - tail.length)}$tail';
    expect(cmd301.length, 301);
    final shortenedSummary = '${cmd301.substring(0, 142)} …（已省略 16 字）… ${cmd301.substring(301 - 143)}';
    expect(summaryPreviewsDetail(shortenedSummary, cmd301), isTrue);

    // 1. Claude Code／Codex 301 字單行命令（無說明與帶說明）：detail 完整顯示結尾，標題右側不誤把截短命令當說明，且無截斷警告。
    final claude301 = Approval.fromJson({
      'id': 'c-301',
      'tool': 'Bash',
      'summary': shortenedSummary,
      'detail': cmd301,
      'detailKind': 'command',
    });
    await tester.pumpWidget(wrap(card(claude301, []), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.textContaining('rm -rf ./build-cache', findRichText: true), findsOneWidget);
    expect(find.textContaining('仅显示部分内容'), findsNothing);
    final rightReasons = [
      for (final text in tester.widgetList<Text>(find.byType(Text)))
        if (text.textAlign == TextAlign.right) text.data!,
    ];
    expect(rightReasons, isEmpty);

    final codex301 = Approval.fromJson({
      'id': 'cx-301',
      'tool': 'Bash',
      'summary': shortenedSummary,
      'detail': '$cmd301\n\n# May I clean build-cache?',
      'detailKind': 'command',
    });
    await tester.pumpWidget(wrap(card(codex301, [], agent: 'codex'), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.textContaining('rm -rf ./build-cache', findRichText: true), findsOneWidget);
    expect(find.text('May I clean build-cache?'), findsOneWidget);
    expect(find.textContaining('仅显示部分内容'), findsNothing);

    // 標籤總覽抽取也不會把中間省略的 summary 當成 reason。
    final tab301 = classifyTabCardApproval(
      Session.fromJson({
        'id': 's-301',
        'title': 't',
        'agent': 'claude',
        'status': 'running',
        'createdAt': 1,
        'updatedAt': 1,
        'approval': claude301.toJson(),
      }),
      streamMounted: true,
      mobile: false,
    );
    expect(tab301, isA<TabCardCommandApproval>());
    final cmdTab301 = tab301! as TabCardCommandApproval;
    expect(cmdTab301.command, cmd301);
    expect(cmdTab301.reason, '运行');

    // 2. 超過 detail 上限的命令（truncated: true）：保留頭尾與省略字數，顯示琥珀色「仅显示部分内容」警示，標籤總覽改為「打开处理」。
    final overLimitCmd = 'echo ${'b' * 120} …（已省略 1200 字）… && rm -rf /srv/danger';
    final truncatedBash = Approval.fromJson({
      'id': 'c-over',
      'tool': 'Bash',
      'summary': 'echo bbb …（已省略 4920 字）… && rm -rf /srv/danger',
      'detail': overLimitCmd,
      'detailKind': 'command',
      'truncated': true,
    });
    await tester.pumpWidget(wrap(card(truncatedBash, []), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.textContaining('…（已省略 1200 字）…', findRichText: true), findsOneWidget);
    expect(find.textContaining('rm -rf /srv/danger', findRichText: true), findsOneWidget);
    expect(find.text('仅显示部分内容，允许前请在终端中核对完整内容。'), findsOneWidget);
    expect(tester.widget<ApprovalRule>(find.widgetWithText(ApprovalRule, '仅显示部分内容，允许前请在终端中核对完整内容。')).warning, isTrue);
    expect(
      classifyTabCardApproval(
        Session.fromJson({
          'id': 's-over',
          'title': 't',
          'agent': 'claude',
          'status': 'running',
          'createdAt': 1,
          'updatedAt': 1,
          'approval': truncatedBash.toJson(),
        }),
        streamMounted: true,
        mobile: false,
      ),
      isA<TabCardOpenToHandle>(),
    );

    // 3. 團隊審批卡（TeamApprovalCard）使用同一份事件內容：301 字完整顯示結尾，超限命令與 MCP 截斷皆顯示「仅显示部分内容」。
    final teamEvent301 = syntheticApprovalEvent(teamId: 't1', sessionId: 's1', approval: claude301);
    await tester.pumpWidget(
      wrap(
        SingleChildScrollView(
          child: TeamApprovalCard(
            event: teamEvent301,
            agent: 'claude',
            approving: null,
            onDecide: (_, {message, answers, option, persist = false}) {},
            onOpenSession: () {},
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('rm -rf ./build-cache', findRichText: true), findsOneWidget);
    expect(find.textContaining('仅显示部分内容'), findsNothing);

    final teamEventOver = syntheticApprovalEvent(teamId: 't1', sessionId: 's1', approval: truncatedBash);
    await tester.pumpWidget(
      wrap(
        SingleChildScrollView(
          child: TeamApprovalCard(
            event: teamEventOver,
            agent: 'codex',
            approving: null,
            onDecide: (_, {message, answers, option, persist = false}) {},
            onOpenSession: () {},
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('rm -rf /srv/danger', findRichText: true), findsOneWidget);
    expect(find.text('仅显示部分内容，允许前请在终端中核对完整内容。'), findsOneWidget);

    // 4. 檔案差異與 MCP 參數截斷：顯示說明灰「仅显示部分内容，完整内容请在终端中查看。」且結尾可見。
    final truncatedMcp = Approval.fromJson({
      'id': 'mcp-over',
      'tool': 'mcp__db__query',
      'summary': 'db · query',
      'fields': [
        {'name': 'sql', 'value': 'SELECT a, b …（已省略 850 字）… DROP TABLE secrets;'},
      ],
      'truncated': true,
    });
    await tester.pumpWidget(wrap(card(truncatedMcp, []), Brightness.light));
    await tester.pumpAndSettle();
    expect(find.textContaining('DROP TABLE secrets;'), findsOneWidget);
    expect(find.text('仅显示部分内容，完整内容请在终端中查看。'), findsOneWidget);
    expect(tester.widget<ApprovalRule>(find.widgetWithText(ApprovalRule, '仅显示部分内容，完整内容请在终端中查看。')).warning, isFalse);
  });
}

/// 畫出來的一段命令：整段的字是 [text] 的那一段（摘要那一行裡的命令是它的一個子段）。
InlineSpan lineOf(WidgetTester tester, String text) {
  for (final widget in tester.widgetList<RichText>(find.byType(RichText))) {
    final found = _spanOf(widget.text, text);
    if (found != null) return found;
  }
  fail('找不到「$text」這一段');
}

/// 字一樣的最裡面那一段（外層常只包著一段，字也一樣）。
InlineSpan? _spanOf(InlineSpan span, String text) {
  if (span is! TextSpan) return null;
  for (final child in span.children ?? const <InlineSpan>[]) {
    final found = _spanOf(child, text);
    if (found != null) return found;
  }
  return span.toPlainText() == text ? span : null;
}

/// 那一段裡某一個片段（照語法切出來的）自己的樣式；一般的字沒有樣式（null）。
TextStyle? styleIn(InlineSpan root, String text) {
  for (final span in (root as TextSpan).children ?? const <InlineSpan>[]) {
    if (span is TextSpan && span.text == text) return span.style;
  }
  fail('找不到「$text」這一個片段');
}
