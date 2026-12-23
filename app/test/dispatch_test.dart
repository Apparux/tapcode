// 派工（lib/pages/dispatch_sheet.dart、lib/pages/session/dispatch_dock.dart）：「派给新会话」那一頁與輸入卡上方的「派出去的
// 任务」。截圖跟網頁端量的 dispatch、dock 情境比（app/tool/spec/pages.mjs，同一份資料；交叉審查的結論是 dock 情境加
// VERDICT=1），派出去、收起、交回去修照假的後端收到的請求比。
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' show Tristate;

import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/cli/session.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/dispatch_sheet.dart';
import 'package:tap_code/pages/session/dispatch_dock.dart';
import 'package:tap_code/state/diff_notes.dart';
import 'package:tap_code/state/review_outcomes.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/theme/theme.dart';

import 'golden_tones.dart';
import 'pages_fakes.dart';

PagesApi sheetApi({Object? bases, Object? created, Object? queued}) => PagesApi({
  'GET /projects/p1/worktree/bases': (uri, body) =>
      bases ??
      {
        'repo': true,
        'commits': true,
        'branch': 'main',
        'branches': ['main'],
      },
  'POST /sessions': (uri, body) =>
      created ??
      {
        'id': 'new1',
        'projectId': 'p1',
        'title': 'web-app · claude',
        'agent': (body! as Map)['agent'],
        'createdAt': pagesNow,
        'status': 'running',
        'origin': 's1',
      },
  'POST /sessions/new1/queue': (uri, body) => queued ?? {'id': 'q1', 'text': (body! as Map)['text'], 'state': 'queued'},
});

/// 打開「派给新会话」；傳回派出去的會話。
Future<List<Session>> openDispatch(
  WidgetTester tester,
  PagesApi api, {
  String draft = '把首页的闪烁修好，补上测试',
  Brightness brightness = Brightness.light,
  void Function(String session, String text)? onUnqueued,
}) async {
  final session = pagesSession('s1', {
    'args': ['--model', 'opus'],
  });
  final workspace = PagesWorkspace(api, sessions: [session]);
  final sent = <Session>[];
  await phone1x(tester);
  await tester.pumpWidget(
    pagesApp(
      Opener(
        open: (context) => showDispatchSheet(
          context,
          space: workspace.space,
          session: session,
          draft: draft,
          last: () => const LastSettings(effort: 'high'),
          onDispatched: sent.add,
          onUnqueued: onUnqueued,
        ),
      ),
      brightness,
    ),
  );
  await tester.pumpAndSettle();
  return sent;
}

int get _now => pagesNow;

Map<String, Object?> _tree(String name) => {
  'name': name,
  'path': '/var/tmp/tap-preview/flutter-pages/p/.tap-code/worktrees/$name',
  'branch': 'tap/$name',
  'base': 'main',
  'baseCommit': 'abc1234',
};

Session _child(String id, Map<String, Object?> fields) => pagesSession(id, {
  'origin': 's1',
  'topic': null,
  'createdAt': _now - 600000,
  'cli': {
    'state': 'idle',
    'since': _now - 60000,
    'workedMs': 185000,
    'step': {'text': '改好了，测试都通过'},
  },
  'activity': {'lastOutputAt': _now - 60000},
  ...fields,
});

List<Session> dockSessions() => [
  pagesSession('s1'),
  _child('task-busy', {
    'name': '修好首页闪烁',
    'worktree': _tree('task-1112-k3x9'),
    'cli': {'state': 'busy', 'since': _now - 125000, 'workingSince': _now - 125000},
    'createdAt': _now - 500000,
  }),
  _child('task-done', {'name': '补上登录页的测试', 'worktree': _tree('task-1112-p7q2'), 'createdAt': _now - 400000}),
  _child('aside-done', {'name': '顺便问：这个函数为什么要加锁', 'aside': true, 'createdAt': _now - 300000}),
  _child('aside-busy', {
    'name': '顺便问：有没有更简单的写法',
    'aside': true,
    'cli': {'state': 'busy', 'since': _now - 20000, 'workingSince': _now - 20000},
    'createdAt': _now - 200000,
  }),
];

Map<String, Object?> _file(String path, int added, int removed) => {
  'path': path,
  'status': 'modified',
  'added': added,
  'removed': removed,
};

PagesApi dockApi() => PagesApi({
  'GET /sessions/task-busy/worktree/changes': (uri, body) => {
    'base': 'main',
    'commits': 0,
    'truncated': false,
    'files': [_file('src/home.tsx', 12, 30)],
  },
  'GET /sessions/task-done/worktree/changes': (uri, body) => {
    'base': 'main',
    'commits': 2,
    'truncated': false,
    'files': [_file('src/login/form.tsx', 96, 8), _file('src/login/form.test.tsx', 24, 0), _file('package.json', 1, 1)],
  },
  'GET /sessions/aside-done/transcript': (uri, body) => {
    'events': [
      {'kind': 'user', 'id': 'u1', 'at': _now - 90000, 'text': '这个函数为什么要加锁'},
      {
        'kind': 'assistant',
        'id': 'a1',
        'at': _now - 60000,
        'text': '因为 `flush` 会被两个线程同时调用：\n\n- 定时器每 5 秒触发一次\n- 关闭时再调用一次\n\n不加锁的话缓冲区会被写两遍。',
      },
    ],
    'cursor': 2,
    'status': <String, Object?>{},
  },
  'POST /sessions/batch': (uri, body) => {'done': (body! as Map)['ids'], 'failed': <Object>[]},
});

/// 兩次做完的交叉審查（Codex）：一次審查做完的那個任務（寫在那一列的第三行），一次審查正在看的會話（列在小卡裡）。
List<Session> verdictSessions() => [
  ...dockSessions(),
  _child('review-task', {
    'name': null,
    'agent': 'codex',
    'reviewOf': 'task-done',
    'origin': 'task-done',
    'createdAt': _now - 350000,
  }),
  _child('review-here', {'name': null, 'agent': 'codex', 'reviewOf': 's1', 'createdAt': _now - 100000}),
];

/// 審查寫的意見（跟 pages.mjs 的 dock 情境 VERDICT=1 同一份）；交回去修的那句話排進被審查的會話。
PagesApi verdictApi() {
  final api = dockApi();
  Object? review(Uri uri, Object? body) => {
    'events': [
      {'kind': 'user', 'id': 'u1', 'at': _now - 90000, 'text': '请审查工作区里还没提交的改动。'},
      {'kind': 'assistant', 'id': 'a1', 'at': _now - 80000, 'text': '先看一下改动。'},
      {
        'kind': 'assistant',
        'id': 'a2',
        'at': _now - 60000,
        'text': '- [严重] src/login.ts:2 — 密码为空时直接抛错，调用方没有处理\n- [建议] src/token.ts — 补一个测试\n共 2 条意见',
      },
    ],
    'cursor': 3,
    'status': <String, Object?>{},
  };
  api.routes['GET /sessions/review-task/transcript'] = review;
  api.routes['GET /sessions/review-here/transcript'] = review;
  api.routes['POST /sessions/s1/queue'] = (uri, body) => {
    'id': 'q1',
    'text': (body! as Map)['text'],
    'state': 'queued',
  };
  return api;
}

/// 記下小卡上按了什麼。
class DockTaps {
  final opened = <String>[];
  final changes = <String>[];
  final reviews = <String>[];
  final merges = <String>[];
  final subagents = <Subagent>[];
}

class _FakeSubagentsFeed extends ChangeNotifier implements TranscriptSource {
  _FakeSubagentsFeed(this._subagents);

  List<Subagent> _subagents;

  @override
  bool get loaded => true;
  @override
  bool get more => false;
  @override
  bool get older => false;
  @override
  String? get reason => null;
  @override
  EventLog get events => emptyLog;
  @override
  Timeline get timeline => buildTimeline(const []);
  @override
  List<Subagent> get subagents => _subagents;

  set subagents(List<Subagent> next) {
    _subagents = next;
    notifyListeners();
  }

  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) async => Uint8List(0);
  @override
  Future<void> loadOlder() async {}
}

/// 把小卡放在手機畫面底下（左右各留 6，跟輸入區一樣）。
Future<(PagesWorkspace, DockTaps)> pumpDock(
  WidgetTester tester,
  PagesApi api, {
  List<Session>? sessions,
  TranscriptSource? feed,
  bool visible = true,
  Brightness brightness = Brightness.light,
}) async {
  final workspace = PagesWorkspace(api, sessions: sessions ?? dockSessions());
  final taps = DockTaps();
  await phone1x(tester);
  await tester.pumpWidget(
    pagesApp(
      Builder(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).sessionBg,
          child: Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: const EdgeInsets.all(6),
              child: DispatchDock(
                space: workspace.space,
                origin: 's1',
                feed: feed,
                visible: visible,
                onOpen: taps.opened.add,
                onChanges: taps.changes.add,
                onReview: taps.reviews.add,
                onMerge: taps.merges.add,
                onOpenSubagent: taps.subagents.add,
              ),
            ),
          ),
        ),
      ),
      brightness,
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  return (workspace, taps);
}

/// 手機版小卡預設收起，點擊標題列展開並等待非同步資料與箭頭動畫完成。
Future<void> expandDock(WidgetTester tester) async {
  await tester.tap(find.descendant(of: find.byType(DispatchDock), matching: find.byType(GestureDetector)).first);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump();
}

void main() {
  Future<void> fixed(Future<void> Function() body) =>
      withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(_now)), body);

  group('派给新会话', () {
    for (final brightness in lightOnly) {
      testWidgets('帶著草稿打開（${brightness.name}）', (tester) async {
        await openDispatch(tester, sheetApi(), brightness: brightness);
        expect(find.text('把首页的闪烁修好，补上测试'), findsOneWidget);
        expect(find.text('不碰你现在的工作区，做完了可以合并回 main'), findsOneWidget);
        expect(find.text('模型、审批模式与思考强度照这个会话最后用的'), findsOneWidget);
        // 游標會閃：截圖前先讓輸入框失焦。
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/dispatch_${brightness.name}.png'));
      });
    }

    testWidgets('派出去：在自己的 worktree 裡開新會話、記著是誰派的，那句話排進它的佇列', (tester) async {
      final api = sheetApi();
      final sent = await openDispatch(tester, api);
      await tester.tap(named('派出去'));
      await tester.pumpAndSettle();
      final body = api.sent('POST', '/sessions').single.$3! as Map;
      expect(body['projectId'], 'p1');
      expect(body['agent'], 'claude');
      expect(body['origin'], 's1');
      // 照這個會話的設定，但開一段新的對話。
      expect(body['args'], ['--model', 'opus', '--effort', 'high']);
      expect((body['worktree'] as Map)['name'], matches(RegExp(r'^task-\d{4}-[0-9a-z]{4}$')));
      expect(api.sent('POST', '/sessions/new1/queue').single.$3, {'text': '把首页的闪烁修好，补上测试'});
      expect(sent.single.id, 'new1');
      expect(find.byType(DispatchSheet), findsNothing);
    });

    testWidgets('那句話排不進新會話的佇列：交出去存成它的草稿，照樣派出去', (tester) async {
      final api = sheetApi();
      api.routes['POST /sessions/new1/queue'] = (uri, body) => const ApiError('会话还没准备好', 409);
      final kept = <(String, String)>[];
      final sent = await openDispatch(tester, api, onUnqueued: (session, text) => kept.add((session, text)));
      await tester.tap(named('派出去'));
      await tester.pumpAndSettle();
      expect(kept, [('new1', '把首页的闪烁修好，补上测试')]);
      expect(sent.single.id, 'new1');
    });

    testWidgets('換 CLI 用它自己的預設；關掉 worktree 就在項目目錄裡做', (tester) async {
      final api = sheetApi();
      await openDispatch(tester, api);
      await tester.tap(named('Codex'));
      await tester.pumpAndSettle();
      expect(find.text('Codex 用它自己的默认设置'), findsOneWidget);
      await tester.tap(named('在自己的 worktree 里做'));
      await tester.pumpAndSettle();
      expect(find.text('跟这个会话改同一个目录，两边可能改到同一个文件'), findsOneWidget);
      await tester.tap(named('派出去'));
      await tester.pumpAndSettle();
      final body = api.sent('POST', '/sessions').single.$3! as Map;
      expect(body['agent'], 'codex');
      expect(body['args'], isEmpty);
      expect(body.containsKey('worktree'), isFalse);
    });

    testWidgets('不是 git 倉庫時寫明；沒寫要做什麼按不下；開不成寫原因', (tester) async {
      final api = sheetApi(
        bases: {'repo': false, 'commits': false, 'branches': <String>[]},
        created: const ApiError('会话已达上限', 400),
      );
      await openDispatch(tester, api, draft: '');
      expect(find.text('这个项目不是有提交的 git 仓库，会在项目目录里做（跟这个会话改同一个目录）'), findsOneWidget);
      expect(named('在自己的 worktree 里做'), findsNothing);
      await tester.tap(named('派出去'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(api.sent('POST', '/sessions'), isEmpty);
      await tester.enterText(find.byType(EditableText), '修一下');
      await tester.pump();
      await tester.tap(named('派出去'));
      await tester.pumpAndSettle();
      expect(find.text('会话已达上限'), findsOneWidget);
      expect(find.byType(DispatchSheet), findsOneWidget);
    });
  });

  group('派出去的任务', () {
    setUp(() {
      ReviewOutcomes.instance.clear();
      ReviewMarks.reset();
      DiffNotes.of(null, 's1').clear();
    });

    for (final brightness in Brightness.values) {
      testWidgets('任務與順便問各兩個（${brightness.name}）', (tester) async {
        await fixed(() async {
          await pumpDock(tester, dockApi(), brightness: brightness);
          // 手機寬度預設收起，僅顯示精簡標題列。
          expect(find.text('派出去的任务 2 个 · 顺便问 2 个'), findsOneWidget);
          expect(find.text('2 个在做'), findsOneWidget);
          expect(find.text('修好首页闪烁'), findsNothing);
          await expandDock(tester);
          expect(find.textContaining('工作中 · 2 分钟 · 1 个文件 +12 −30', findRichText: true), findsOneWidget);
          expect(find.textContaining('完成了 · 改好了，测试都通过 · 3 个文件 +121 −9', findRichText: true), findsOneWidget);
          expect(find.text('回答了'), findsOneWidget);
          expect(find.textContaining('不加锁的话缓冲区会被写两遍。', findRichText: true), findsOneWidget);
          await expectLater(
            find.byType(DispatchDock),
            matchesGoldenFile('goldens/dispatch_dock_${brightness.name}.png'),
          );
        });
      });
    }

    for (final brightness in lightOnly) {
      testWidgets('交叉審查的結論（${brightness.name}）', (tester) async {
        await fixed(() async {
          await pumpDock(tester, verdictApi(), sessions: verdictSessions(), brightness: brightness);
          await expandDock(tester);
          // 任務那一列的第三行；審查那一列寫幾條意見。
          expect(find.text('Codex 审查：2 条意见（严重 1）'), findsOneWidget);
          expect(find.text('2 条意见（严重 1）'), findsOneWidget);
          expect(named('看意见'), findsOneWidget);
          expect(named('交给它修'), findsNWidgets(2));
          // 有意見時「交给它修」取代「审查」。
          expect(named('审查'), findsNothing);
          await expectLater(
            find.byType(DispatchDock),
            matchesGoldenFile('goldens/dispatch_dock_verdict_${brightness.name}.png'),
          );
        });
      });
    }

    testWidgets('審查做完了：意見放進被審查的會話的評論；看意见、交给它修', (tester) async {
      await fixed(() async {
        final api = verdictApi();
        final (_, taps) = await pumpDock(tester, api, sessions: verdictSessions());
        await expandDock(tester);
        // 有行號的那一條變成「改动」裡的行內評論，寫是誰審查的；每次審查只放一次。
        final notes = DiffNotes.of(null, 's1');
        expect(
          [for (final note in notes.list) (note.path, note.line, note.note, note.by)],
          [('src/login.ts', 2, '【严重】密码为空时直接抛错，调用方没有处理', 'Codex 审查')],
        );
        expect(ReviewMarks.of(null).markOf('review-here'), isNotNull);
        await tester.tap(named('看意见'));
        expect(taps.changes, ['s1']);
        // 審查那一列（最後一列）的「交给它修」：意見排進被審查的會話，評論裡這次的意見拿掉。
        await tester.tap(named('交给它修').last);
        await tester.pump();
        await tester.pump();
        final text = (api.sent('POST', '/sessions/s1/queue').single.$3! as Map)['text'] as String;
        expect(text.split('\n'), [
          '请按下面的审查意见修改（Codex 审查了工作区里还没提交的改动）：',
          '1. [严重] src/login.ts:2 — 密码为空时直接抛错，调用方没有处理',
          '2. [建议] src/token.ts — 补一个测试',
          '不认同的意见说明理由；改完跑一下相关的测试。',
        ]);
        expect(notes.list, isEmpty);
        expect(find.text('2 条意见（严重 1） · 已交回去修'), findsOneWidget);
        expect(named('交给它修'), findsOneWidget);
      });
    });

    testWidgets('交回去修送不出去：寫原因，按鈕換成「再交一次」', (tester) async {
      await fixed(() async {
        final api = verdictApi();
        api.routes['POST /sessions/s1/queue'] = (uri, body) => const ApiError('会话已结束', 409);
        await pumpDock(tester, api, sessions: verdictSessions());
        await expandDock(tester);
        await tester.tap(named('交给它修').last);
        await tester.pump();
        await tester.pump();
        expect(named('再交一次'), findsOneWidget);
        final node = tester.getSemantics(named('再交一次'));
        expect(node.hint, '发送失败：会话已结束');
        expect(find.text('发送失败：会话已结束'), findsOneWidget);
        expect(find.text('2 条意见（严重 1）'), findsOneWidget);
      });
    });

    testWidgets('交给它修遇输入权被占用：当前会话与跨会话分别给出明确下一步提示', (tester) async {
      await fixed(() async {
        // 1. 当前会话被审查且由其他设备控制。
        final api = verdictApi();
        api.routes['POST /sessions/s1/queue'] = (uri, body) =>
            const ApiError('另一台设备正在输入，请先切换到这台', 409, {'code': 'input_control_required', 'error': '另一台设备正在输入，请先切换到这台'});
        await pumpDock(tester, api, sessions: verdictSessions());
        await expandDock(tester);
        await tester.tap(named('交给它修').last);
        await tester.pump();
        await tester.pump();
        expect(tester.getSemantics(named('再交一次')).hint, '发送失败：该会话当前由其他设备控制，请先点击「切换到这台」后再试');
        expect(find.text('发送失败：该会话当前由其他设备控制，请先点击「切换到这台」后再试'), findsOneWidget);

        // 2. 跨会话（派出去的任务）由其他设备控制：提示具体会话名称与打开该会话切换输入权。
        await tester.pumpWidget(const SizedBox());
        ReviewOutcomes.instance.clear();
        final crossApi = verdictApi();
        crossApi.routes['POST /sessions/task-done/queue'] = (uri, body) => const ApiError('控制权保留在另一台设备，请先切换到这台', 409, {
          'code': 'input_control_required',
          'error': '控制权保留在另一台设备，请先切换到这台',
        });
        await pumpDock(tester, crossApi, sessions: verdictSessions());
        await expandDock(tester);
        await tester.tap(named('交给它修').first);
        await tester.pump();
        await tester.pump();
        expect(tester.getSemantics(named('再交一次')).hint, '发送失败：「补上登录页的测试」当前由其他设备控制，请先打开该会话并切换输入权后再试');
        expect(find.text('发送失败：「补上登录页的测试」当前由其他设备控制，请先打开该会话并切换输入权后再试'), findsOneWidget);
      });
    });

    testWidgets('點一列切過去；看改动、审查、合并…、接着问各自回報', (tester) async {
      await fixed(() async {
        final (_, taps) = await pumpDock(tester, dockApi());
        await expandDock(tester);
        await tester.tap(named('修好首页闪烁'));
        await tester.tap(named('看改动').first);
        await tester.tap(named('审查'));
        await tester.tap(named('合并…'));
        await tester.tap(named('接着问'));
        expect(taps.opened, ['task-busy', 'aside-done']);
        expect(taps.changes, ['task-busy']);
        expect(taps.reviews, ['task-done']);
        expect(taps.merges, ['task-done']);
        // 還在做的沒有「审查」「合并…」「收起」。
        expect(named('审查'), findsOneWidget);
        expect(named('收起「修好首页闪烁」'), findsNothing);
      });
    });

    testWidgets('收起：CLI 還開著的先確認，再隱藏那個會話', (tester) async {
      await fixed(() async {
        final api = dockApi();
        final (workspace, _) = await pumpDock(tester, api);
        await expandDock(tester);
        await tester.tap(named('收起「补上登录页的测试」'));
        await tester.pump();
        // 確認鍵出現後 0.6 秒內按不下。
        await tester.tap(named('结束并收起'), warnIfMissed: false);
        await tester.pump();
        expect(api.sent('POST', '/sessions/batch'), isEmpty);
        await tester.pump(const Duration(milliseconds: 700));
        await tester.tap(named('结束并收起'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(api.sent('POST', '/sessions/batch').single.$3, {
          'action': 'hide',
          'ids': ['task-done'],
        });
        expect(workspace.session('task-done')?.hiddenAt, isNotNull);
        expect(find.text('补上登录页的测试'), findsNothing);
        expect(find.text('派出去的任务 1 个 · 顺便问 2 个'), findsOneWidget);
      });
    });

    testWidgets('標題列預設收起並可展開／收起；沒有派出去的不畫；已結束的直接收起', (tester) async {
      await fixed(() async {
        final api = dockApi();
        await pumpDock(tester, api);
        // 手機版預設收起，僅顯示精簡標題列。
        expect(find.text('派出去的任务 2 个 · 顺便问 2 个'), findsOneWidget);
        expect(find.text('修好首页闪烁'), findsNothing);
        // 點擊標題列展開。
        await tester.tap(named('派出去的任务 2 个 · 顺便问 2 个'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('修好首页闪烁'), findsOneWidget);
        // 再點標題列收起。
        await tester.tap(named('派出去的任务 2 个 · 顺便问 2 个'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('修好首页闪烁'), findsNothing);
        expect(find.text('派出去的任务 2 个 · 顺便问 2 个'), findsOneWidget);

        await tester.pumpWidget(const SizedBox());
        await pumpDock(tester, dockApi(), sessions: [pagesSession('s1')]);
        expect(tester.getSize(find.byType(DispatchDock)), Size.zero);

        await tester.pumpWidget(const SizedBox());
        final ended = dockApi();
        await pumpDock(
          tester,
          ended,
          sessions: [
            pagesSession('s1'),
            _child('aside-done', {'name': '顺便问：这个函数为什么要加锁', 'aside': true, 'status': 'exited'}),
          ],
        );
        expect(find.text('顺便问 1 个'), findsOneWidget);
        expect(find.text('回答了'), findsNothing);
        await expandDock(tester);
        // 已結束、讀到了回答：照網頁端寫「回答了」；CLI 已經不在，收起不必先確認。
        expect(find.text('回答了'), findsOneWidget);
        await tester.tap(named('收起「顺便问：这个函数为什么要加锁」'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(ended.sent('POST', '/sessions/batch'), hasLength(1));
      });
    });

    testWidgets('電腦寬度預設展開，點擊標題列可收起', (tester) async {
      await fixed(() async {
        final workspace = PagesWorkspace(dockApi(), sessions: dockSessions());
        tester.view.physicalSize = const Size(1280, 860);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          pagesApp(
            Align(
              alignment: Alignment.bottomCenter,
              child: DispatchDock(
                space: workspace.space,
                origin: 's1',
                onOpen: (_) {},
                onChanges: (_) {},
                onReview: (_) {},
                onMerge: (_) {},
              ),
            ),
            Brightness.light,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('派出去的任务 2 个 · 顺便问 2 个'), findsOneWidget);
        expect(find.text('修好首页闪烁'), findsOneWidget);
        await tester.tap(named('派出去的任务 2 个 · 顺便问 2 个'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('修好首页闪烁'), findsNothing);
      });
    });

    testWidgets('子代理：預設折疊不發請求，點擊展開後讀取正在做的事、點擊打開查看过程、跑完留一段時間寫已完成再自動移除', (tester) async {
      final base = DateTime.fromMillisecondsSinceEpoch(_now);
      var offset = Duration.zero;
      await withClock(Clock(() => base.add(offset)), () async {
        final api = PagesApi({
          'GET /sessions/s1/subagents/a1/transcript': (uri, body) => {
            'events': [
              {'kind': 'user', 'id': 'u1', 'at': _now - 10_000, 'text': '搜尋設定檔'},
              {'kind': 'tool', 'id': 't1', 'at': _now - 4_000, 'name': 'Grep', 'summary': 'subagents'},
            ],
            'cursor': 2,
          },
        });
        final feed = _FakeSubagentsFeed([
          Subagent.fromJson({
            'id': 'hist',
            'agentType': 'Explore',
            'description': '歷史已完成不顯示',
            'startedAt': _now - 90_000,
            'updatedAt': _now - 60_000,
            'tools': 1,
            'state': 'done',
          }),
          Subagent.fromJson({
            'id': 'a1',
            'agentType': 'Explore',
            'description': '排查子代理清單',
            'background': true,
            'startedAt': _now - 12_000,
            'updatedAt': _now - 2_000,
            'tools': 2,
            'state': 'running',
            'cli': 'claude',
          }),
          Subagent.fromJson({
            'id': 'a2',
            'agentType': 'general-purpose',
            'description': '核對 Codex 紀錄',
            'startedAt': _now - 8_000,
            'updatedAt': _now - 1_000,
            'tools': 3,
            'state': 'running',
            'cli': 'codex',
          }),
        ]);
        addTearDown(feed.dispose);

        final (_, taps) = await pumpDock(tester, api, sessions: [pagesSession('s1')], feed: feed);
        expect(find.text('历史已完成不显示'), findsNothing);
        expect(find.text('歷史已完成不顯示'), findsNothing);
        // 僅有子代理時單一標題列預設折疊：不出現雙重標頭、不掛載子代理列、不發子代理紀錄 GET。
        expect(find.text('子代理 2 个'), findsOneWidget);
        expect(find.text('· 2 个在运行'), findsOneWidget);
        expect(find.byKey(const ValueKey('dock-subagents-group')), findsNothing);
        expect(find.text('排查子代理清單'), findsNothing);
        expect(find.text('核對 Codex 紀錄'), findsNothing);
        expect(api.sent('GET', '/sessions/s1/subagents/a1/transcript'), isEmpty);
        final headerRotation = tester.widget<AnimatedRotation>(find.byType(AnimatedRotation).first);
        expect(headerRotation.turns, -0.25);
        final headerSem = tester.getSemantics(named('子代理 2 个 · 2 个在运行'));
        expect(headerSem.flagsCollection.isExpanded, Tristate.isFalse);

        // 點擊標題列展開：開始載入子代理紀錄並顯示各列。
        await tester.tap(find.text('子代理 2 个'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(api.sent('GET', '/sessions/s1/subagents/a1/transcript'), hasLength(1));
        expect(find.text('排查子代理清单'), findsNothing);
        expect(find.text('排查子代理清單'), findsOneWidget);
        expect(find.textContaining('搜索 subagents'), findsOneWidget);
        expect(find.text('核對 Codex 紀錄'), findsOneWidget);
        expect(find.textContaining('运行中 · 3 次工具'), findsOneWidget);

        // 點擊整列打開「查看过程」。
        await tester.tap(find.text('排查子代理清單'));
        await tester.pump();
        expect(taps.subagents.map((a) => a.id), ['a1']);

        // a1 跑完、a2 仍在運行：a1 保留寫「已完成」，標題列剩 1 个在运行。
        offset = const Duration(seconds: 3);
        feed.subagents = [
          Subagent.fromJson({
            'id': 'a1',
            'agentType': 'Explore',
            'description': '排查子代理清單',
            'background': true,
            'startedAt': _now - 12_000,
            'updatedAt': _now + 3_000,
            'tools': 2,
            'state': 'done',
            'cli': 'claude',
          }),
          Subagent.fromJson({
            'id': 'a2',
            'agentType': 'general-purpose',
            'description': '核對 Codex 紀錄',
            'startedAt': _now - 8_000,
            'updatedAt': _now + 2_000,
            'tools': 4,
            'state': 'running',
            'cli': 'codex',
          }),
        ];
        await tester.pump();
        expect(find.text('子代理 2 个'), findsOneWidget);
        expect(find.text('· 1 个在运行'), findsOneWidget);
        expect(find.textContaining('已完成'), findsOneWidget);

        // 15 秒後 a1 自動移除，僅剩 a2。
        offset = const Duration(seconds: 19);
        await tester.pump(const Duration(seconds: 16));
        expect(find.text('排查子代理清單'), findsNothing);
        expect(find.text('子代理 1 个'), findsOneWidget);
        expect(find.text('· 1 个在运行'), findsOneWidget);

        // 經 SendMessage 接續後 a1 再次變回 running：重新出現。
        feed.subagents = [
          Subagent.fromJson({
            'id': 'a1',
            'agentType': 'Explore',
            'description': '排查子代理清單',
            'background': true,
            'startedAt': _now - 12_000,
            'updatedAt': _now + 19_000,
            'tools': 3,
            'state': 'running',
            'cli': 'claude',
          }),
          Subagent.fromJson({
            'id': 'a2',
            'agentType': 'general-purpose',
            'description': '核對 Codex 紀錄',
            'startedAt': _now - 8_000,
            'updatedAt': _now + 19_000,
            'tools': 4,
            'state': 'running',
            'cli': 'codex',
          }),
        ];
        await tester.pump();
        expect(find.text('排查子代理清單'), findsOneWidget);
        expect(find.text('子代理 2 个'), findsOneWidget);

        // 點擊標題列可收起。
        await tester.tap(find.text('子代理 2 个'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('排查子代理清單'), findsNothing);
        await tester.pumpWidget(const SizedBox());
      });
    });

    testWidgets('子代理折疊時 15 秒到期仍正常移除，且全部清空或切換會話後重置回預設折疊', (tester) async {
      final base = DateTime.fromMillisecondsSinceEpoch(_now);
      var offset = Duration.zero;
      await withClock(Clock(() => base.add(offset)), () async {
        final feed = _FakeSubagentsFeed([
          Subagent.fromJson({
            'id': 'a1',
            'agentType': 'Explore',
            'description': '背景分析',
            'startedAt': _now - 5_000,
            'updatedAt': _now - 1_000,
            'tools': 1,
            'state': 'running',
          }),
        ]);
        addTearDown(feed.dispose);
        final api = PagesApi({});
        await pumpDock(tester, api, sessions: [pagesSession('s1')], feed: feed);

        // 保持折疊狀態讓 a1 完成：15 秒後到期應自動消失、整張卡片收起為空。
        expect(find.text('子代理 1 个'), findsOneWidget);
        expect(find.text('背景分析'), findsNothing);
        offset = const Duration(seconds: 2);
        feed.subagents = [
          Subagent.fromJson({
            'id': 'a1',
            'agentType': 'Explore',
            'description': '背景分析',
            'startedAt': _now - 5_000,
            'updatedAt': _now + 2_000,
            'tools': 1,
            'state': 'done',
          }),
        ];
        await tester.pump();
        expect(find.text('子代理 1 个'), findsOneWidget);
        expect(find.text('· 1 个在运行'), findsNothing);

        offset = const Duration(seconds: 18);
        await tester.pump(const Duration(seconds: 16));
        expect(find.text('子代理 1 个'), findsNothing);
        expect(tester.getSize(find.byType(DispatchDock)), Size.zero);

        // 新一批子代理出現並手動展開，待其全部清空後下一批出現仍須預設折疊。
        feed.subagents = [
          Subagent.fromJson({
            'id': 'a2',
            'agentType': 'Plan',
            'description': '第二批任務',
            'startedAt': _now + 18_000,
            'updatedAt': _now + 18_000,
            'tools': 1,
            'state': 'running',
          }),
        ];
        await tester.pump();
        expect(find.text('第二批任務'), findsNothing);
        await tester.tap(find.text('子代理 1 个'));
        await tester.pump();
        expect(find.text('第二批任務'), findsOneWidget);

        // 清空後再次出現新子代理：應重置回預設折疊。
        offset = const Duration(seconds: 19);
        feed.subagents = [
          Subagent.fromJson({
            'id': 'a2',
            'agentType': 'Plan',
            'description': '第二批任務',
            'startedAt': _now + 18_000,
            'updatedAt': _now + 19_000,
            'tools': 1,
            'state': 'done',
          }),
        ];
        await tester.pump();
        offset = const Duration(seconds: 35);
        await tester.pump(const Duration(seconds: 16));
        expect(tester.getSize(find.byType(DispatchDock)), Size.zero);

        feed.subagents = [
          Subagent.fromJson({
            'id': 'a3',
            'agentType': 'Explore',
            'description': '第三批任務',
            'startedAt': _now + 35_000,
            'updatedAt': _now + 35_000,
            'tools': 1,
            'state': 'running',
          }),
        ];
        await tester.pump();
        expect(find.text('子代理 1 个'), findsOneWidget);
        expect(find.text('第三批任務'), findsNothing);

        // 展開後切換會話（origin 變更）：應重置回預設折疊。
        final ws = PagesWorkspace(api, sessions: [pagesSession('s1'), pagesSession('s2')]);
        Widget buildOrigin(String origin) => pagesApp(
          Align(
            alignment: Alignment.bottomCenter,
            child: DispatchDock(
              space: ws.space,
              origin: origin,
              feed: feed,
              onOpen: (_) {},
              onChanges: (_) {},
              onReview: (_) {},
              onMerge: (_) {},
            ),
          ),
          Brightness.light,
        );
        await tester.pumpWidget(buildOrigin('s1'));
        await tester.pump();
        await tester.tap(find.text('子代理 1 个'));
        await tester.pump();
        expect(find.text('第三批任務'), findsOneWidget);

        await tester.pumpWidget(buildOrigin('s2'));
        await tester.pump();
        expect(find.text('子代理 1 个'), findsOneWidget);
        expect(find.text('第三批任務'), findsNothing);
        await tester.pumpWidget(const SizedBox());
      });
    });

    testWidgets('子代理與派出去的任务並存時任務預設展開、子代理分組預設折疊且可獨立展開收起', (tester) async {
      await fixed(() async {
        final feed = _FakeSubagentsFeed([
          Subagent.fromJson({
            'id': 'a1',
            'agentType': 'Plan',
            'description': '設計遷移步驟',
            'startedAt': _now - 5_000,
            'updatedAt': _now - 1_000,
            'tools': 1,
            'state': 'running',
          }),
        ]);
        addTearDown(feed.dispose);
        await pumpDock(tester, dockApi(), feed: feed);
        // 頂部標題列照舊寫明各段在跑數；任務與順便問預設展開，子代理分組預設折疊。
        expect(find.text('派出去的任务 2 个（1 个在做） · 顺便问 2 个（1 个在做） · 子代理 1 个（1 个在运行）'), findsOneWidget);
        // 手機寬度整張卡預設收合；展開頂部卡片後，任務與順便問露出，但子代理子分組仍獨立預設折疊。
        expect(find.text('修好首页闪烁'), findsNothing);
        expect(find.text('設計遷移步驟'), findsNothing);
        await expandDock(tester);
        expect(find.text('修好首页闪烁'), findsOneWidget);
        expect(find.textContaining('不加锁的话缓冲区会被写两遍。', findRichText: true), findsOneWidget);
        expect(find.byKey(const ValueKey('dock-subagents-group')), findsOneWidget);
        expect(find.text('子代理 1 个'), findsOneWidget);
        expect(find.text('· 1 个在运行'), findsOneWidget);
        expect(find.text('設計遷移步驟'), findsNothing);
        expect(tester.getSemantics(named('子代理 1 个 · 1 个在运行')).flagsCollection.isExpanded, Tristate.isFalse);

        // 點擊子代理分組列獨立展開子代理清單。
        await tester.tap(find.byKey(const ValueKey('dock-subagents-group')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('設計遷移步驟'), findsOneWidget);
        expect(tester.getSemantics(named('子代理 1 个 · 1 个在运行')).flagsCollection.isExpanded, Tristate.isTrue);

        // 再點分組列僅收起子代理，任務仍維持展開。
        await tester.tap(find.byKey(const ValueKey('dock-subagents-group')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('設計遷移步驟'), findsNothing);
        expect(find.text('修好首页闪烁'), findsOneWidget);

        // 點擊頂部標題列可收起整張卡片（任務與子代理分組皆隱藏）。
        await tester.tap(find.text('派出去的任务 2 个（1 个在做） · 顺便问 2 个（1 个在做） · 子代理 1 个（1 个在运行）'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('修好首页闪烁'), findsNothing);
        expect(find.byKey(const ValueKey('dock-subagents-group')), findsNothing);
        await tester.pumpWidget(const SizedBox());
      });
    });

    testWidgets('子代理折疊時不發請求，展開後僅 updatedAt 頻繁更新不重讀紀錄，工具數密集變化受 5 秒節流，不可見時不發請求', (tester) async {
      final base = DateTime.fromMillisecondsSinceEpoch(_now);
      var offset = Duration.zero;
      await withClock(Clock(() => base.add(offset)), () async {
        var gets = 0;
        final api = PagesApi({
          for (final id in ['a1', 'a2', 'a3'])
            'GET /sessions/s1/subagents/$id/transcript': (uri, body) {
              gets += 1;
              return {
                'events': [
                  {'kind': 'user', 'id': 'u1', 'at': _now - 10_000, 'text': '分析'},
                  {'kind': 'tool', 'id': 't1', 'at': _now - 1_000, 'name': 'Grep', 'summary': id},
                ],
                'cursor': 2,
              };
            },
        });
        List<Subagent> makeList(int tick, {int tools = 1}) => [
          for (final id in ['a1', 'a2', 'a3'])
            Subagent.fromJson({
              'id': id,
              'agentType': 'Explore',
              'description': '子代理 $id',
              'startedAt': _now - 10_000,
              'updatedAt': _now - 5_000 + tick * 200,
              'tools': tools,
              'state': 'running',
            }),
        ];

        // 不可見時不發出任何子代理紀錄 GET。
        final hiddenFeed = _FakeSubagentsFeed(makeList(0));
        addTearDown(hiddenFeed.dispose);
        await pumpDock(tester, api, sessions: [pagesSession('s1')], feed: hiddenFeed, visible: false);
        await tester.tap(find.text('子代理 3 个'));
        await tester.pump();
        expect(gets, 0);
        await tester.pumpWidget(const SizedBox());

        // 可見但預設折疊時不發請求；點擊展開後 3 列初始各讀 1 次；連續 20 次只更新 updatedAt 不發額外請求。
        final feed = _FakeSubagentsFeed(makeList(0));
        addTearDown(feed.dispose);
        await pumpDock(tester, api, sessions: [pagesSession('s1')], feed: feed, visible: true);
        expect(gets, 0);
        await tester.tap(find.text('子代理 3 个'));
        await tester.pump();
        expect(gets, 3);

        for (var i = 1; i <= 20; i++) {
          offset = Duration(milliseconds: i * 200);
          feed.subagents = makeList(i);
          await tester.pump();
        }
        expect(gets, 3);

        // 工具數在 5 秒內連續遞增多次，應合併節流至滿 5 秒後每列再讀 1 次。
        offset = const Duration(seconds: 2);
        feed.subagents = makeList(21, tools: 2);
        await tester.pump();
        offset = const Duration(seconds: 3);
        feed.subagents = makeList(22, tools: 3);
        await tester.pump();
        expect(gets, 3);

        offset = const Duration(seconds: 6);
        await tester.pump(const Duration(seconds: 4));
        expect(gets, 6);

        // 節流等待期間切換為不可見再切回可見，切回後應補讀一次最新活動。
        offset = const Duration(seconds: 7);
        feed.subagents = makeList(23, tools: 4);
        await tester.pump();
        expect(gets, 6);
        final ws = PagesWorkspace(api, sessions: [pagesSession('s1')]);
        Widget buildVisible(bool vis) => pagesApp(
          Align(
            alignment: Alignment.bottomCenter,
            child: DispatchDock(
              space: ws.space,
              origin: 's1',
              feed: feed,
              visible: vis,
              onOpen: (_) {},
              onChanges: (_) {},
              onReview: (_) {},
              onMerge: (_) {},
            ),
          ),
          Brightness.light,
        );
        final getsBeforeToggle = gets;
        await tester.pumpWidget(buildVisible(true));
        await tester.pump();
        await tester.tap(find.text('子代理 3 个'));
        await tester.pump();
        expect(gets, getsBeforeToggle + 3);
        offset = const Duration(seconds: 8);
        feed.subagents = makeList(24, tools: 5);
        await tester.pump();
        // 剛觸發節流計時器，立刻轉不可見並經過 6 秒，再轉回可見應補讀 3 次。
        await tester.pumpWidget(buildVisible(false));
        offset = const Duration(seconds: 15);
        await tester.pump(const Duration(seconds: 7));
        expect(gets, getsBeforeToggle + 3);
        await tester.pumpWidget(buildVisible(true));
        await tester.pump();
        expect(gets, getsBeforeToggle + 6);
        await tester.pumpWidget(const SizedBox());
      });
    });

    testWidgets('子代理讀取進行中工具數更新且切換為不可見，切回可見時應補讀最新活動', (tester) async {
      final base = DateTime.fromMillisecondsSinceEpoch(_now);
      var offset = Duration.zero;
      await withClock(Clock(() => base.add(offset)), () async {
        var gets = 0;
        final firstGet = Completer<Map<String, dynamic>>();
        final api = PagesApi({
          'GET /sessions/s1/subagents/a1/transcript': (uri, body) {
            gets += 1;
            if (gets == 1) return firstGet.future;
            return {
              'events': [
                {'kind': 'user', 'id': 'u1', 'at': _now - 10_000, 'text': '分析'},
                {'kind': 'tool', 'id': 't2', 'at': _now - 500, 'name': 'Bash', 'summary': 'cargo test'},
              ],
              'cursor': 2,
            };
          },
        });
        List<Subagent> makeOne(int tools) => [
          Subagent.fromJson({
            'id': 'a1',
            'agentType': 'Explore',
            'description': '讀取中切頁測試',
            'startedAt': _now - 10_000,
            'updatedAt': _now - 1_000,
            'tools': tools,
            'state': 'running',
          }),
        ];
        final feed = _FakeSubagentsFeed(makeOne(1));
        addTearDown(feed.dispose);
        final ws = PagesWorkspace(api, sessions: [pagesSession('s1')]);
        Widget build(bool visible) => pagesApp(
          Align(
            alignment: Alignment.bottomCenter,
            child: DispatchDock(
              space: ws.space,
              origin: 's1',
              feed: feed,
              visible: visible,
              onOpen: (_) {},
              onChanges: (_) {},
              onReview: (_) {},
              onMerge: (_) {},
            ),
          ),
          Brightness.light,
        );

        await tester.pumpWidget(build(true));
        await tester.pump();
        expect(gets, 0);
        await tester.tap(find.text('子代理 1 个'));
        await tester.pump();
        expect(gets, 1);

        // 第一次讀取尚未回來時，工具數變化（標記 _stale），隨後會話切為不可見。
        offset = const Duration(seconds: 1);
        feed.subagents = makeOne(2);
        await tester.pump();
        await tester.pumpWidget(build(false));
        await tester.pump();

        // 不可見期間第一次讀取完成，不得立即補讀，但需記下待切回可見時補讀。
        firstGet.complete({
          'events': [
            {'kind': 'user', 'id': 'u1', 'at': _now - 10_000, 'text': '分析'},
            {'kind': 'tool', 'id': 't1', 'at': _now - 2_000, 'name': 'Read', 'summary': 'a.dart'},
          ],
          'cursor': 2,
        });
        await tester.pump();
        expect(gets, 1);

        // 經過最短節流間隔後切回可見，即使工具數維持 2 亦須立即補讀最新活動。
        offset = const Duration(seconds: 7);
        await tester.pumpWidget(build(true));
        await tester.pump();
        expect(gets, 2);
        await tester.pumpWidget(const SizedBox());
      });
    });

    testWidgets('子代理數量較多時展開區有高度上限並在卡內捲動，不佔滿手機畫面', (tester) async {
      await fixed(() async {
        final feed = _FakeSubagentsFeed([
          for (var i = 1; i <= 8; i++)
            Subagent.fromJson({
              'id': 'a$i',
              'agentType': 'Explore',
              'description': '並行排查任務 $i',
              'startedAt': _now - i * 1_000,
              'updatedAt': _now - 500,
              'tools': i,
              'state': 'running',
            }),
        ]);
        addTearDown(feed.dispose);
        await pumpDock(tester, PagesApi({}), sessions: [pagesSession('s1')], feed: feed);
        // 預設折疊時僅標題列高度且無捲動區；點擊展開後 8 列不應超過視口的一半（手機 874px，清單上限 300px 加標題列約 340px）。
        expect(
          find.descendant(of: find.byType(DispatchDock), matching: find.byType(SingleChildScrollView)),
          findsNothing,
        );
        expect(tester.getSize(find.byType(DispatchDock)).height, lessThanOrEqualTo(60));
        await tester.tap(find.text('子代理 8 个'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(tester.getSize(find.byType(DispatchDock)).height, lessThanOrEqualTo(360));
        expect(
          find.descendant(of: find.byType(DispatchDock), matching: find.byType(SingleChildScrollView)),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox());
      });
    });
  });
}
