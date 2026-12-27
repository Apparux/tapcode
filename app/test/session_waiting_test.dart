// 會話畫面上等你的卡片（pages/session/session_screen.dart）：按「在终端里选」切到終端畫面，頂欄的「对话」切回來、
// 卡片照樣在；等 hook 回了才在終端問的 CLI（Codex）另外交回 terminal，讓 hook 放手。
// 對應 web/src/SessionView.tsx 的 approve 與 setViewOverride('terminal')。
// 對話頁不出現終端畫面：讀不到 CLI 的選單時卡片寫「未能识别选项」、給「在终端中处理」；提問卡讀不到提問前的說明時寫出原因，少了交出說明的 hook 時
// 可以重新連接（SessionView 的 lead、lacksDisplay、leadHook）。
// 會話串流連不上（測試裡沒有後端），畫面照會話清單給的狀態畫；請求照假的後端（reconnect_test.dart 的 FakeApi）收到的比。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';

import 'dart:convert';
import 'dart:typed_data';

import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/composer.dart';
import 'package:tap_code/pages/session/key_bar.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/terminal_view.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;

import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;
import 'reconnect_test.dart' show FakeApi;
import 'test_now.dart';

/// 一台伺服器，請求都送到假的後端。
class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final FakeApi fake;

  @override
  Api get api => fake;
}

/// 執行中、CLI 在等你批准的會話。
Session waiting(String agent) => Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '安装依赖',
  'agent': agent,
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'waiting', 'since': 5},
  'approval': {'id': 'p1', 'tool': 'Bash', 'summary': 'npm ci', 'at': 5},
});

/// 執行中、CLI 在等你、沒有經 hook 交來的請求（終端裡的選單）。
Session menuWaiting() => Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '选主题',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'waiting', 'since': 5},
});

/// CLI 在問你（AskUserQuestion）：沒有交來提問前的說明（`lead`），啟動時掛的 hook 照 [hooks]。
Session asking({
  List<String> hooks = const ['approvals', 'statusline'],
  String? lead,
  Map<String, Object?>? reconnect,
}) => Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '问我',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'waiting', 'since': 5},
  'hooks': hooks,
  'reconnect': ?reconnect,
  'approval': {
    'id': 'q1',
    'tool': 'AskUserQuestion',
    'summary': '',
    'at': 5,
    'lead': ?lead,
    'questions': [
      {
        'question': '用哪个数据库？',
        'header': '数据库',
        'multiSelect': false,
        'options': [
          {'label': 'SQLite'},
        ],
      },
    ],
  },
});

Widget screen(Session session, FakeApi fake, {List<String>? missing}) => wrap(
  SessionScreen(
    session: session,
    space: _Space(fake),
    now: 10,
    waiting: 1,
    visible: false,
    onMenu: () {},
    onMissing: (missing ?? <String>[]).add,
  ),
  Brightness.light,
);

void main() {
  for (final agent in ['claude', 'codex']) {
    for (final resolved in ['idle', 'busy', 'background']) {
      testWidgets('$agent 原始響鈴備援轉為 $resolved 後恢復完整對話，同一舊提醒不再復活', (tester) async {
        await phone(tester);
        final fake = FakeApi();
        Session snapshot({String? state, int? bell = 5}) => Session.fromJson({
          ...menuWaiting().raw,
          'agent': agent,
          'cli': state == null ? null : {'state': state, 'since': 10},
          'activity': {
            'attention': bell == null ? null : {'kind': 'bell', 'at': bell},
          },
        });
        try {
          await tester.pumpWidget(screen(snapshot(), fake));
          // 第一格輸入卡還沒畫出選項列，先推一格再量完整對話區，確保恢復比對不混入開頁位移。
          await tester.pump();
          final chat = tester.state(find.byType(Conversation));
          final full = tester.getRect(find.byType(Conversation));
          await tester.pump(const Duration(milliseconds: 2500));
          await tester.pump();
          // 讀不到選單：卡片寫「未能识别选项」，對話頁不露出終端。
          expect(find.byType(TerminalStage), findsNothing);
          expect(find.text('未能识别选项，请在终端中处理。'), findsOneWidget);
          // 看過提醒只清掉後端 attention；沒有使用者回應，備援仍在。
          await tester.pumpWidget(screen(snapshot(bell: null), fake));
          await tester.pump();
          expect(tester.widget<Composer>(find.byType(Composer)).pending, isTrue);
          await tester.pumpWidget(screen(snapshot(state: resolved, bell: null), fake));
          await tester.pump();
          expect(tester.widget<Composer>(find.byType(Composer)).pending, isFalse);
          expect(find.byType(TerminalStage), findsNothing);
          expect(tester.state(find.byType(Conversation)), same(chat));
          expect(tester.getRect(find.byType(Conversation)), rectMoreOrLessEquals(full));
          // 短暫讀不到 CLI 狀態或舊快照重新到達，不應再次採用已失效的響鈴。
          await tester.pumpWidget(screen(snapshot(), fake));
          await tester.pump(const Duration(milliseconds: 3000));
          await tester.pump();
          expect(tester.widget<Composer>(find.byType(Composer)).pending, isFalse);
          expect(find.byType(TerminalStage), findsNothing);
          await tester.pumpWidget(screen(snapshot(bell: 20), fake));
          await tester.pump();
          expect(tester.widget<Composer>(find.byType(Composer)).pending, isTrue);
        } finally {
          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(seconds: 11));
        }
      });
    }

    testWidgets('$agent 初次開啟已完成的會話，舊響鈴與完成通知都不露出終端', (tester) async {
      await phone(tester);
      final fake = FakeApi();
      try {
        for (final kind in ['bell', 'notify']) {
          await tester.pumpWidget(
            screen(
              Session.fromJson({
                ...menuWaiting().raw,
                'agent': agent,
                'cli': {'state': 'idle', 'since': 10},
                'activity': {
                  'attention': {'kind': kind, 'at': 5, 'message': 'Turn complete'},
                },
              }),
              fake,
            ),
          );
          await tester.pump(const Duration(milliseconds: 3000));
          await tester.pump();
          expect(tester.widget<Composer>(find.byType(Composer)).pending, isFalse);
          expect(find.byType(TerminalStage), findsNothing);
        }
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 11));
      }
    });

    testWidgets('$agent 工作中的具體通知看過後保留，完成後清除且不復活', (tester) async {
      await phone(tester);
      final fake = FakeApi();
      Session snapshot(String? state, bool attention) => Session.fromJson({
        ...menuWaiting().raw,
        'agent': agent,
        'cli': state == null ? null : {'state': state, 'since': 10},
        'activity': {
          'attention': attention ? {'kind': 'notify', 'at': 5, 'message': 'Permission required to run npm test'} : null,
        },
      });
      try {
        await tester.pumpWidget(screen(snapshot('busy', true), fake));
        await tester.pump();
        expect(tester.widget<Composer>(find.byType(Composer)).pending, isTrue);
        await tester.pumpWidget(screen(snapshot('busy', false), fake));
        await tester.pump();
        expect(tester.widget<Composer>(find.byType(Composer)).pending, isTrue);
        await tester.pumpWidget(screen(snapshot('idle', false), fake));
        await tester.pump();
        expect(tester.widget<Composer>(find.byType(Composer)).pending, isFalse);
        await tester.pumpWidget(screen(snapshot(null, true), fake));
        await tester.pump(const Duration(milliseconds: 3000));
        await tester.pump();
        expect(tester.widget<Composer>(find.byType(Composer)).pending, isFalse);
        expect(find.byType(TerminalStage), findsNothing);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 11));
      }
    });
  }

  testWidgets('讀不到 CLI 的選單：卡片寫「未能识别选项」，對話頁不露出終端，「在终端中处理」換成整個終端', (tester) async {
    await phone(tester);
    final fake = FakeApi();
    await tester.pumpWidget(screen(menuWaiting(), fake));
    await tester.pump(const Duration(milliseconds: 300));
    // 先寫「正在读取选项…」（從等你起 1.5 秒——前 900 毫秒先讓 hook 的卡片到——還讀不到才算讀不到）。
    // 不知道是哪一種請求：標題不說成「批准」，讀屏先聽到是誰在等。
    expect(find.text('等待处理'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^Claude Code 等待处理')), findsOneWidget);
    expect(find.text('正在读取选项…'), findsOneWidget);
    expect(find.bySemanticsLabel('在终端中处理'), findsNothing);
    expect(find.byType(TerminalStage), findsNothing);
    final chat = tester.state(find.byType(Conversation));
    final full = tester.getRect(find.byType(Conversation));
    await tester.pump(const Duration(milliseconds: 1100));
    await tester.pump();
    expect(find.text('正在读取选项…'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    // 讀不到了：卡片換成「未能识别选项」與「在终端中处理」；對話照樣撐滿，不露出終端。
    expect(find.text('未能识别选项，请在终端中处理。'), findsOneWidget);
    expect(find.byType(TerminalStage), findsNothing);
    expect(identical(tester.state(find.byType(Conversation)), chat), isTrue);
    expect(tester.getRect(find.byType(Conversation)), full);
    expect(find.byType(KeyBar), findsNothing);
    // 「在终端中处理」：換成整個終端畫面，對話不在了。
    await tester.tap(find.bySemanticsLabel('在终端中处理'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(Conversation), findsNothing);
    expect(find.byType(TerminalStage), findsOneWidget);
    expect(tester.getRect(find.byType(TerminalStage)), full);
    // 回到對話：照樣不露出終端。
    await tester.tap(find.bySemanticsLabel('对话'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1600));
    await tester.pump();
    expect(find.byType(TerminalStage), findsNothing);
    expect(find.text('未能识别选项，请在终端中处理。'), findsOneWidget);
    // CLI 不在等你了：卡片收起。
    await tester.pumpWidget(
      screen(
        Session.fromJson({
          ...menuWaiting().raw,
          'cli': {'state': 'busy', 'since': 9},
        }),
        fake,
      ),
    );
    await tester.pump();
    expect(find.byType(TerminalStage), findsNothing);
    expect(find.text('未能识别选项，请在终端中处理。'), findsNothing);
    expect(find.byType(Conversation), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 11));
  });

  testWidgets('讀得到 CLI 的選單：列在卡片上，不露出小終端', (tester) async {
    await phone(tester);
    final fake = FakeApi();
    await tester.pumpWidget(screen(menuWaiting(), fake));
    final terminal = (tester.state(find.byType(SessionScreen)) as dynamic).terminal;
    // 換模型時的確認（有編號的選單）。
    terminal.write(
      Uint8List.fromList(
        utf8.encode(
          '\x1b[H  Switch model?\r\n\r\n  ❯ 1. Yes, switch to Sonnet 5.5\r\n    2. No, go back\r\n\r\n  Enter to confirm · Esc to cancel',
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 2500));
    await tester.pump();
    expect(find.byType(TerminalStage), findsNothing);
    expect(find.bySemanticsLabel('切换到 Sonnet 5.5'), findsOneWidget);
    expect(find.text('未能识别选项，请在终端中处理。'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 11));
  });

  testWidgets('提問卡讀不到提問前的說明：少了交出說明的 hook 時可以重新連接，排定了按不下', (tester) async {
    await phone(tester);
    final fake = FakeApi()
      ..answer = (method, path) => path == '/agents/claude/hooks'
          ? {
              'hooks': [
                {'id': 'display', 'enabled': true, 'supported': true},
              ],
            }
          : null;
    await tester.pumpWidget(screen(asking(), fake));
    // 從終端讀：300 毫秒後讀第一次，讀不到每 700 毫秒再讀，四次都讀不到才算讀不到。
    await tester.pump(const Duration(milliseconds: 2000));
    expect(find.textContaining('提问前的说明在回答后'), findsNothing);
    expect(find.textContaining('此会话启动时尚未加上'), findsNothing);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('此会话启动时尚未加上提供「提问前的说明」的 hook'), findsOneWidget);
    expect(fake.requests, contains(('GET', '/agents/claude/hooks')));
    await tester.tap(find.bySemanticsLabel('重新连接'));
    await tester.pump();
    expect(fake.requests, contains(('POST', '/sessions/s1/reconnect')));
    // 還在等你，後端排定了：寫「已排定重新连接」，按不下。
    await tester.pumpWidget(screen(asking(reconnect: {'pending': true}), fake));
    await tester.pump();
    expect(find.bySemanticsLabel('已排定重新连接'), findsOneWidget);
    // 「到终端查看」：切到終端畫面。
    await tester.tap(find.bySemanticsLabel('到终端查看'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(TerminalStage), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 11));
  });

  testWidgets('提問前的說明：有交出說明的 hook 時只說回答後才會出現；從終端讀得到時照讀到的寫；CLI 交來的照原文', (tester) async {
    await phone(tester);
    final fake = FakeApi();
    await tester.pumpWidget(screen(asking(hooks: const ['approvals', 'display']), fake));
    await tester.pump(const Duration(milliseconds: 2500));
    await tester.pump();
    expect(find.text('提问前的说明在回答后才会出现在对话里。'), findsOneWidget);
    expect(find.bySemanticsLabel('重新连接'), findsNothing);
    expect(fake.requests, isNot(contains(('GET', '/agents/claude/hooks'))));
    await tester.pumpWidget(const SizedBox());
    // 終端上讀得到提問表單上面那一塊。
    await tester.pumpWidget(screen(asking(), fake));
    final terminal = (tester.state(find.byType(SessionScreen)) as dynamic).terminal;
    terminal.write(
      Uint8List.fromList(utf8.encode('\x1b[H● 先看两种做法：侧边栏或标签页。\r\n──────────────────────\r\n 用哪个数据库？\r\n')),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.text('读自终端，回答后会出现在对话里'), findsOneWidget);
    expect(find.text('先看两种做法：侧边栏或标签页。'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    // CLI 交來的原文（MessageDisplay hook）。
    await tester.pumpWidget(screen(asking(lead: '先比较两种做法。'), fake));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('回答后会出现在对话里'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 11));
  });

  testWidgets('處理完批准後接著寫「下一个待处理」：點了打開那一個；還沒處理、又離開再回來時不寫', (tester) async {
    await phone(tester);
    final fake = FakeApi()
      ..answer = (method, path) => path.startsWith('/sessions/s1/transcript')
          ? {
              'available': true,
              'agentSessionId': 'c1',
              'start': 0,
              'cursor': 2,
              'size': 2,
              'events': [
                {'kind': 'user', 'uuid': 'u1', 'at': testNow - 20000, 'text': '装好依赖'},
                {'kind': 'tool', 'uuid': 't1', 'at': testNow - 10000, 'id': 'b', 'name': 'Bash', 'summary': 'npm ci'},
              ],
            }
          : null;
    var opened = 0;
    Widget page(Session session, {bool visible = true}) => wrap(
      SessionScreen(
        session: session,
        space: _Space(fake),
        now: 10,
        waiting: 1,
        visible: visible,
        nextWaiting: () => (title: '整理发布说明', open: () => opened++),
        onMenu: () {},
        onMissing: (_) {},
      ),
      Brightness.light,
    );
    final line = find.text('下一个待处理：整理发布说明');
    await tester.pumpWidget(page(waiting('claude')));
    await tester.pump(const Duration(milliseconds: 300));
    // 還在等你處理這一個：不催下一個。
    expect(line, findsNothing);
    await tester.tap(find.bySemanticsLabel('允许'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(fake.requests, contains(('POST', '/sessions/s1/approvals/p1')));
    final working = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '安装依赖',
      'agent': 'claude',
      'createdAt': 1,
      'status': 'running',
      'cli': {'state': 'busy', 'since': 6},
    });
    await tester.pumpWidget(page(working));
    await tester.pump(const Duration(milliseconds: 300));
    expect(line, findsOneWidget);
    await tester.tap(line);
    expect(opened, 1);
    // 切到別的會話再回來：剛才處理過的那一次已經過去了。
    await tester.pumpWidget(page(working, visible: false));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpWidget(page(working));
    await tester.pump(const Duration(milliseconds: 300));
    expect(line, findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 11));
  });

  for (final agent in ['claude', 'codex']) {
    testWidgets('$agent：在终端里选切到終端畫面，「对话」切回來；${agent == 'codex' ? '先交回 terminal' : '不交回決定'}', (tester) async {
      await phone(tester);
      final fake = FakeApi();
      final missing = <String>[];
      await tester.pumpWidget(
        wrap(
          SessionScreen(
            session: waiting(agent),
            space: _Space(fake),
            now: 10,
            waiting: 1,
            visible: false,
            onMenu: () {},
            onMissing: missing.add,
          ),
          Brightness.light,
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      final name = agent == 'claude' ? 'Claude Code' : 'Codex';
      expect(find.bySemanticsLabel(RegExp('^$name 等待批准')), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('在终端里选'));
      await tester.pump(const Duration(milliseconds: 300));
      // 終端畫面，卡片不在了。（輸入卡上方的「… 在等你」要拿著輸入權才寫，測試裡沒有串流，看不到。）
      expect(find.byType(TerminalStage), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('^$name 等待批准')), findsNothing);
      expect(missing, isEmpty);
      final released = fake.requests.where((request) => request.$2.endsWith('/approvals/p1')).toList();
      expect(released, agent == 'codex' ? [('POST', '/sessions/s1/approvals/p1')] : isEmpty);
      // 已經在終端畫面：再點「终端」不提示；點「对话」切回來，卡片照樣在。
      await tester.tap(find.bySemanticsLabel('终端'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(missing, isEmpty);
      await tester.tap(find.bySemanticsLabel('对话'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(TerminalStage), findsNothing);
      expect(find.bySemanticsLabel(RegExp('^$name 等待批准')), findsOneWidget);
      // 從對話點「终端」：切到終端畫面，不提示。
      await tester.tap(find.bySemanticsLabel('终端'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(missing, isEmpty);
      expect(find.byType(TerminalStage), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      // 會話串流連線的逾時（10 秒）走完。
      await tester.pump(const Duration(seconds: 11));
    });
  }
}
