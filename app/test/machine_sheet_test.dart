// 「本机」（lib/pages/machine_sheet.dart）：淺色、深色的截圖跟網頁端量的 machine 情境比（app/tool/spec/pages.mjs 的
// machineDetail，同一份資料：`OPEN=1 ASK=1` 展開第一個會話、點第一個「结束…」），結束程式照假的後端收到的請求比。
import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/pages/machine_sheet.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'pages_fakes.dart';
import 'press_test.dart' show fillOf, pressOn, textOf;

const _mb = 1024 * 1024;
final _now = DateTime(2026, 11, 12, 10, 30);
final _at = _now.millisecondsSinceEpoch;

Map<String, Object?> machineDetail() => {
  'at': _at,
  'cores': 4,
  'cpu': 37.2,
  'load': [0.52, 0.61, 0.7],
  'memory': {'total': 16 * 1024 * _mb, 'used': 9.76 * 1024 * _mb},
  'sessions': [
    {
      'id': 's1',
      'cpu': 12.4,
      'memory': 820 * _mb,
      'count': 5,
      'processes': [
        {
          'pid': 101,
          'start': 1,
          'command': 'claude --model opus',
          'cpu': 3.1,
          'memory': 400 * _mb,
          'since': _at - 3725000,
          'root': 'cli',
        },
        {
          'pid': 102,
          'start': 2,
          'command': 'node /x/node_modules/vite/bin/vite.js --port 5173',
          'cpu': 9.3,
          'memory': 420 * _mb,
          'since': _at - 754000,
          'ports': [5173],
        },
        {
          'pid': 103,
          'start': 3,
          'command': '/bin/bash',
          'cpu': 0,
          'memory': 300 * 1024,
          'since': _at - 61000,
          'root': 'terminal',
        },
      ],
    },
    {
      'id': 'gone-running',
      'cpu': 91.5,
      'memory': 1.25 * 1024 * _mb,
      'count': 1,
      'processes': [
        {
          'pid': 111,
          'start': 4,
          'command': 'codex',
          'cpu': 91.5,
          'memory': 1.25 * 1024 * _mb,
          'since': _at - 30000,
          'root': 'cli',
        },
      ],
    },
  ],
  'leftovers': [
    {
      'pid': 201,
      'start': 5,
      'command': '/usr/bin/python3 manage.py runserver 0.0.0.0:8000',
      'cpu': 0.4,
      'memory': 96 * _mb,
      'since': _at - 7300000,
      'ports': [8000, 8001],
      'session': 'gone',
    },
  ],
  'reaped': [
    {'at': _at - 600000, 'session': 'gone', 'command': 'npm run dev', 'count': 3, 'memory': 210 * _mb},
    {
      'at': _at - 7200000,
      'session': 's1',
      'command': 'cargo test --lib resources',
      'count': 1,
      'memory': 1.5 * 1024 * _mb,
    },
  ],
  'tapCode': {'cpu': 1.2, 'memory': 88 * _mb},
};

PagesApi machineApi({Object? detail}) => PagesApi({
  'GET /system/resources': (uri, body) => detail ?? machineDetail(),
  'GET /info': (uri, body) => {'host': 'VM-08ad1a43-912f-465e-83c4-779fdf43a446'},
  'POST /system/processes/102/terminate': (uri, body) => {'count': 3},
  'POST /system/processes/201/terminate': (uri, body) => const ApiError('进程已经换了', 409),
});

/// 打開「本机」；時刻固定在量網頁端的那一刻。傳回被打開的會話（「打开这个会话」）。
Future<List<String>> openMachine(
  WidgetTester tester,
  PagesApi api, {
  Brightness brightness = Brightness.light,
  bool settle = true,
}) async {
  final workspace = PagesWorkspace(api, sessions: [pagesSession('s1')]);
  final opened = <String>[];
  await phone1x(tester);
  await tester.pumpWidget(
    pagesApp(
      Opener(
        open: (context) =>
            showMachineSheet(context, space: workspace.space, sessions: () => workspace.sessions, onOpen: opened.add),
      ),
      brightness,
    ),
  );
  // 讀取中的轉圈一直在轉，等不到停。
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }
  return opened;
}

void main() {
  Future<void> fixed(Future<void> Function() body) => withClock(Clock.fixed(_now), body);

  for (final brightness in lightOnly) {
    testWidgets('展開一個會話、問要不要結束（${brightness.name}）', (tester) async {
      await fixed(() async {
        await openMachine(tester, machineApi(), brightness: brightness);
        expect(find.text('VM-08ad1a43-912f-465e-83c4-779fdf43a446'), findsOneWidget);
        expect(find.text('4 核 · 负载 0.52 0.61 0.70'), findsOneWidget);
        expect(find.text('9.8 GB / 16 GB'), findsOneWidget);
        // 清單裡找不到的會話寫「会话」。
        expect(named('会话 92% · 1.3 GB'), findsOneWidget);
        await tester.tap(named('跑一下测试，看看哪里有问题 12% · 820 MB'));
        await tester.pumpAndSettle();
        expect(find.text('Claude Code（会话本身）'), findsOneWidget);
        expect(find.text('终端（会话里开的）'), findsOneWidget);
        expect(find.text('已运行 1h 2m'), findsOneWidget);
        expect(find.text('已运行 12m 34s'), findsOneWidget);
        expect(find.text('另有 2 个未列出'), findsOneWidget);
        // CLI 本身與會話的終端不能從這裡結束：展開後只有 vite 與留下的程式各一顆。
        expect(named('结束…'), findsNWidgets(2));
        await tester.tap(named('结束…').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 700));
        // 確認鍵可以按之後淡入 180 毫秒。
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('结束「node vite.js」和它开的程序？'), findsOneWidget);
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/machine_${brightness.name}.png'));
      });
    });
  }

  testWidgets('結束程式：帶著啟動時間送出，寫結束了幾個、重新量', (tester) async {
    await fixed(() async {
      final api = machineApi();
      await openMachine(tester, api);
      await tester.tap(named('跑一下测试'));
      await tester.pumpAndSettle();
      await tester.tap(named('结束…').first);
      await tester.pump();
      // 確認鍵出現後 0.6 秒內按不下。
      await tester.tap(find.bySemanticsLabel('结束'), warnIfMissed: false);
      await tester.pump();
      expect(api.sent('POST', '/system/processes/102/terminate'), isEmpty);
      await tester.pump(const Duration(milliseconds: 700));
      final before = api.sent('GET', '/system/resources').length;
      await tester.tap(find.bySemanticsLabel('结束'));
      await tester.pumpAndSettle();
      expect(api.sent('POST', '/system/processes/102/terminate').single.$3, {'start': 2});
      expect(find.text('已结束「node vite.js」和它开的 2 个程序'), findsOneWidget);
      expect(find.text('结束「node vite.js」和它开的程序？'), findsNothing);
      expect(api.sent('GET', '/system/resources').length, before + 1);
    });
  });

  testWidgets('取消不送；結束失敗時寫後端的說明，確認留著', (tester) async {
    await fixed(() async {
      final api = machineApi();
      await openMachine(tester, api);
      // 留下的程式：寫是哪個會話開的。
      expect(find.textContaining('来自「已删除的会话」 · /usr/bin/python3'), findsOneWidget);
      await tester.tap(named('结束…'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      expect(find.text('结束「python3 manage.py」和它开的程序？'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('取消'));
      await tester.pumpAndSettle();
      expect(find.text('结束「python3 manage.py」和它开的程序？'), findsNothing);
      await tester.tap(named('结束…'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      await tester.tap(find.bySemanticsLabel('结束'));
      await tester.pumpAndSettle();
      expect(find.text('进程已经换了'), findsOneWidget);
      expect(find.text('结束「python3 manage.py」和它开的程序？'), findsOneWidget);
    });
  });

  testWidgets('「打开这个会话」：收起這一頁、打開那個會話', (tester) async {
    await fixed(() async {
      final opened = await openMachine(tester, machineApi());
      await tester.tap(named('跑一下测试'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('打开这个会话'));
      await tester.pumpAndSettle();
      expect(opened, ['s1']);
      expect(find.byType(MachineSheet), findsNothing);
    });
  });

  testWidgets('每 3 秒量一次；讀取中、讀不到、沒有會話', (tester) async {
    await fixed(() async {
      final api = machineApi()..hold.add('GET /system/resources');
      await openMachine(tester, api, settle: false);
      expect(find.text('正在测量…'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());

      final broken = machineApi(detail: const ApiError('读取 /proc 失败', 500));
      await openMachine(tester, broken);
      expect(find.text('读取 /proc 失败'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());

      final empty = machineApi(
        detail: {...machineDetail(), 'sessions': <Object>[], 'leftovers': <Object>[], 'reaped': <Object>[]},
      );
      await openMachine(tester, empty);
      expect(find.text('没有正在运行的会话'), findsOneWidget);
      expect(find.text('已结束的会话留下的程序'), findsNothing);
      expect(find.text('已自动结束的程序'), findsNothing);
      expect(find.text('Tap-Code 执行内核：CPU 1.2% · 88 MB'), findsOneWidget);
      final before = empty.sent('GET', '/system/resources').length;
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      expect(empty.sent('GET', '/system/resources').length, before + 1);
    });
  });

  // 網頁端 `.machine-process-sub .text-button:active`：每一列的「结束…」按住時是滑過的灰底、--fg-2 的字，觸控也有
  // （淺色底 oklch(0.965 0.003 285.82)、字 oklch(0.38 0.014 285.82)，深色 oklch(0.24 …)、oklch(0.82 0.008 285.82)）；不是共用
  // 文字按鈕的品牌色薄染。以前觸控按著完全沒有回饋。
  for (final touch in [true, false]) {
    for (final brightness in Brightness.values) {
      testWidgets('「结束…」按著時灰底、--fg-2 的字，放開就退（${touch ? '手機' : '電腦'}，${brightness.name}）', (tester) async {
        await fixed(() async {
          final c = brightness == Brightness.light ? TapColors.light : TapColors.dark;
          final workspace = PagesWorkspace(machineApi(), sessions: [pagesSession('s1')]);
          tester.view.physicalSize = touch ? const Size(402, 874) : const Size(1280, 860);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          await tester.pumpWidget(
            MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: ThemeData(fontFamily: testSans, brightness: brightness),
              builder: (context, child) => UiScale(
                touch: touch,
                child: TapThemeScope(brightness: brightness, child: child!),
              ),
              home: Opener(
                open: (context) => showMachineSheet(
                  context,
                  space: workspace.space,
                  sessions: () => workspace.sessions,
                  onOpen: (_) {},
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          // 留下的程式那一列（不用展開）。
          final end = find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.label == '结束…').first;
          expect(fillOf(tester, end), isNull);
          expect(textOf(tester, end, '结束…'), c.mutedFg);
          final gesture = await pressOn(tester, end, touch: touch);
          expect(fillOf(tester, end), c.muted);
          expect(textOf(tester, end, '结束…'), c.fg2);
          // 手指滑走（取消）：不問要不要結束，底色退回。
          await gesture.cancel();
          if (!touch) await gesture.removePointer();
          await tester.pump();
          expect(fillOf(tester, end), isNull);
          expect(textOf(tester, end, '结束…'), c.mutedFg);
          expect(find.textContaining('和它开的程序？'), findsNothing);
          await tester.pumpWidget(const SizedBox());
        });
      });
    }
  }

  testWidgets('已结束的会话留下的程序超过 1 条时显示「全部结束…」，确认后依次终止全部残留程序', (tester) async {
    await fixed(() async {
      final detail = {
        ...machineDetail(),
        'leftovers': [
          {
            'pid': 201,
            'start': 5,
            'command': '/usr/bin/python3 a.py',
            'cpu': 0.4,
            'memory': 96 * _mb,
            'since': _at - 10000,
            'session': 'gone',
          },
          {
            'pid': 202,
            'start': 6,
            'command': '/usr/bin/node b.js',
            'cpu': 0.2,
            'memory': 48 * _mb,
            'since': _at - 20000,
            'session': 'gone',
          },
        ],
      };
      final api = PagesApi({
        'GET /system/resources': (uri, body) => detail,
        'GET /info': (uri, body) => {'host': 'VM-test'},
        'POST /system/processes/201/terminate': (uri, body) => {'count': 1},
        'POST /system/processes/202/terminate': (uri, body) => {'count': 1},
      });
      await openMachine(tester, api);
      expect(find.bySemanticsLabel('全部结束…'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('全部结束…'));
      await tester.pump();
      expect(find.text('结束全部 2 个残留程序及其启动的子程序？'), findsOneWidget);
      // 確認鍵出現後 0.6 秒內按不下（防誤觸）。
      await tester.tap(find.bySemanticsLabel('全部结束'), warnIfMissed: false);
      await tester.pump();
      expect(api.sent('POST', '/system/processes/201/terminate'), isEmpty);
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('全部结束'));
      await tester.pumpAndSettle();
      expect(api.sent('POST', '/system/processes/201/terminate').single.$3, {'start': 5});
      expect(api.sent('POST', '/system/processes/202/terminate').single.$3, {'start': 6});
      expect(find.text('已结束全部 2 个残留程序'), findsOneWidget);
    });
  });
}
