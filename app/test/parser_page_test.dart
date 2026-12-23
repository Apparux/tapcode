// 設定「对话解析」某個 CLI 那一頁的體檢（pages/settings/parser_page.dart，web/src/ParserPage.tsx）：未識別的種類點了展開已去除
// 內容的樣本，已讀取、已略過的收著；最後一列複製固定格式的「问题报告」（logic/parser_report.dart）。資料跟網頁端量的同一份
// （app/tool/spec/measure.mjs 的 parserFixture：settings 加 `PARSER=1 SECTION=对话解析 CLICK=Claude Code|fork-context-ref
// SCROLL=760`），時間固定在本機的 2026/11/10 03:05。網頁端量到：種類一列 26.8 高（上下 4、左右 14），樣本框離左緣 35、
// 332 寬、上 4 下 8，問題報告那一列 54.2 高。
import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/parser_report.dart' show parserReport;

import 'golden_tones.dart';
import 'settings_test.dart' show open, tapText;

final _at = DateTime(2026, 11, 10, 3, 5);

/// 跟 measure.mjs 的 parserFixture 同一份：parserReport.test.ts 的體檢結果，兩種未識別附樣本、已安裝的 2.1.321 比已核對的新。
Map<String, Object?> parserInfo() => {
  'version': 5,
  'checked': '2.1.310',
  'builtin': '2.1.310',
  'verified': null,
  'abilities': [
    for (final key in [
      'conversation',
      'thinking',
      'subagents',
      'state',
      'paused',
      'backgrounds',
      'usage',
      'limits',
      'images',
      'history',
      'titles',
      'rewinds',
    ])
      {'key': key, 'has': true},
  ],
  'changes': [
    {'version': 5, 'text': '工作中插入的消息附带的图片显示为缩略图，不再只显示文件路径'},
    {'version': 4, 'text': '消息里贴进「<system-reminder>」这样的字样时，后面的文字不再被截掉'},
  ],
  'records': {
    'roots': ['/root/.claude/projects'],
    'files': 38,
    'bytes': 106159461,
    'newest': DateTime(2026, 11, 10, 2, 50).millisecondsSinceEpoch,
  },
  'census': {
    'at': DateTime(2026, 11, 10, 3, 4).millisecondsSinceEpoch,
    'files': 38,
    'partial': 3,
    'bytes': 106159461,
    'lines': 22162,
    'broken': 0,
    'left': 0,
    'kinds': [
      {
        'name': 'fork-context-ref',
        'state': 'unknown',
        'lines': 1,
        'versions': <String>[],
        'sample': {'agentId': '…（17 字）', 'contextLength': 549, 'type': 'fork-context-ref'},
      },
      {
        'name': 'tools-used',
        'state': 'unknown',
        'lines': 1,
        'versions': ['2.1.310'],
        'sample': {
          'tools': ['…（5 字）', '… 共 13 项'],
          'type': 'tools-used',
        },
      },
      {
        'name': 'assistant',
        'state': 'read',
        'lines': 9000,
        'versions': ['2.1.308', '2.1.321'],
      },
      {
        'name': 'progress',
        'state': 'skipped',
        'lines': 40,
        'versions': ['2.1.310'],
      },
    ],
    'versions': [
      {'version': '2.1.321', 'files': 1, 'lines': 2113},
      {'version': '2.1.310', 'files': 20, 'lines': 14262},
      {'version': '2.1.308', 'files': 19, 'lines': 5736},
    ],
  },
  'source': 'server/src/harness/claude',
};

Object? _extra(String method, String path, Object? body) => switch ((method, path)) {
  ('GET', '/agents/claude/parser') => parserInfo(),
  ('GET', '/agents/claude/status') => {
    'available': true,
    'updatable': true,
    'version': '2.1.321',
    'parser': {'checked': '2.1.310', 'newer': true, 'version': 5},
  },
  _ => null,
};

/// 打開設定 →「对话解析」→ Claude Code 那一頁。
Future<void> _page(WidgetTester tester, {Brightness brightness = Brightness.light}) async {
  await open(tester, brightness: brightness, extra: _extra);
  await tapText(tester, '对话解析');
  await tester.tap(find.bySemanticsLabel(RegExp(r'^Claude Code')).last);
  await tester.pumpAndSettle();
}

/// 卡片裡那一列的範圍（照它的無障礙名稱找）。
Rect _rect(WidgetTester tester, Pattern label) => tester.getRect(find.bySemanticsLabel(label).last);

/// 捲到最下面：網頁端量的時候給了 SCROLL=760，那一頁只捲得到 601，就是捲到最下面（「体检」的小標題在 232.4）。
Future<void> _scrollToCensus(WidgetTester tester) async {
  final position = Scrollable.of(tester.element(find.text('体检').last)).position;
  position.jumpTo(position.maxScrollExtent);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('未識別的種類點了展開樣本（JSON 兩格縮排），再點收起；已讀取、已略過的收著，點了展開', (tester) async {
    await withClock(Clock.fixed(_at), () async {
      await _page(tester);
      // 有樣本的那一列前面有箭頭，名稱與行數寫在無障礙名稱裡；沒展開時看不到樣本。
      final sample = find.bySemanticsLabel('fork-context-ref，1 行');
      expect(sample, findsOneWidget);
      expect(find.textContaining('"contextLength": 549'), findsNothing);
      await tester.ensureVisible(sample);
      await tester.pumpAndSettle();
      await tester.tap(sample);
      await tester.pumpAndSettle();
      expect(
        find.text('{\n  "agentId": "…（17 字）",\n  "contextLength": 549,\n  "type": "fork-context-ref"\n}'),
        findsOneWidget,
      );
      // 樣本框：左右各留 14（離畫面左緣 35，332 寬），在那一列下面 4。
      final row = _rect(tester, 'fork-context-ref，1 行');
      final box = tester.getRect(
        find.ancestor(of: find.textContaining('"contextLength"'), matching: find.byType(DecoratedBox)).first,
      );
      expect(box.left, closeTo(35, 0.5));
      expect(box.width, closeTo(332, 0.5));
      expect(box.top - row.bottom, closeTo(4, 0.5));
      await tester.tap(sample);
      await tester.pumpAndSettle();
      expect(find.textContaining('"contextLength": 549'), findsNothing);
      // 已讀取的收著：點了才列出 assistant。
      expect(find.text('assistant'), findsNothing);
      await tester.ensureVisible(find.bySemanticsLabel('已读取 1'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('已读取 1'));
      await tester.pumpAndSettle();
      expect(find.text('assistant'), findsOneWidget);
      expect(find.text('9000 行 · 2.1.308–2.1.321'), findsOneWidget);
    });
  });

  testWidgets('问题报告：寫有幾個問題；按「复制」放進剪貼簿，按鈕寫 2 秒「已复制」', (tester) async {
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await withClock(Clock.fixed(_at), () async {
      await _page(tester);
      expect(find.text('问题报告'), findsOneWidget);
      expect(find.text('3 个问题，可提交给开发者'), findsOneWidget);
      final copy = find.bySemanticsLabel('复制');
      await tester.ensureVisible(copy);
      await tester.pumpAndSettle();
      await tester.tap(copy);
      await tester.pump();
      await tester.pump();
      expect(copied, hasLength(1));
      // 環境照那台的 /info（測試的假後端沒有版本號、Linux x86_64）與版本卡（已安裝 2.1.321，比已核對的新）。
      expect(
        copied.single,
        startsWith('# 对话解析问题报告：Claude Code\n\n- 格式：tap-code-parser-report/1\n- 生成时间：2026-11-10 03:05\n'),
      );
      expect(copied.single, contains('- CLI：Claude Code（claude），已安装 2.1.321\n'));
      expect(copied.single, contains('- Tap-Code：未标版本号\n- 执行机器：Linux · x86_64\n'));
      expect(copied.single, contains('## 问题（3）'));
      // 整份跟網頁端那一頁按「复制」放進剪貼簿的一樣（內容就是
      // parserReport.test.ts 的預期值）。
      expect(
        copied.single,
        parserReport(
          agent: 'claude',
          info: parserInfo().cast<String, dynamic>(),
          installed: '2.1.321',
          newer: true,
          server: (version: null, os: 'linux', arch: 'x86_64'),
          now: _at.millisecondsSinceEpoch,
        ),
      );
      expect(find.text('已复制'), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      expect(find.text('已复制'), findsNothing);
      expect(find.text('复制'), findsOneWidget);
    });
  });

  testWidgets('問題報告那一列在體檢的最後：沒有問題時寫「未发现问题」；尚未體檢時沒有這一列', (tester) async {
    Map<String, Object?> clean() {
      final info = parserInfo();
      final census = (info['census']! as Map).cast<String, Object?>();
      return {
        ...info,
        'census': {
          ...census,
          'kinds': [
            for (final kind in census['kinds']! as List)
              if ((kind as Map)['state'] != 'unknown') kind,
          ],
        },
      };
    }

    await withClock(Clock.fixed(_at), () async {
      await open(
        tester,
        extra: (method, path, body) => switch ((method, path)) {
          ('GET', '/agents/claude/parser') => clean(),
          ('GET', '/agents/claude/status') => {
            'available': true,
            'version': '2.1.310',
            'parser': {'checked': '2.1.310', 'newer': false, 'version': 5},
          },
          _ => null,
        },
      );
      await tapText(tester, '对话解析');
      await tester.tap(find.bySemanticsLabel(RegExp(r'^Claude Code')).last);
      await tester.pumpAndSettle();
      expect(find.text('全部可识别'), findsOneWidget);
      expect(find.text('未发现问题'), findsOneWidget);
    });
  });

  for (final brightness in lightOnly) {
    testWidgets('截圖：體檢展開第一個樣本（${brightness.name}）', (tester) async {
      await withClock(Clock.fixed(_at), () async {
        await _page(tester, brightness: brightness);
        // 那一列在畫面下面：先捲到看得見再點（不然點在畫面外、點不到）。
        final sample = find.bySemanticsLabel('fork-context-ref，1 行');
        await tester.ensureVisible(sample);
        await tester.pumpAndSettle();
        await tester.tap(sample);
        await tester.pumpAndSettle();
        expect(find.textContaining('"contextLength": 549'), findsOneWidget);
        await _scrollToCensus(tester);
        await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/parser_sample_${brightness.name}.png'));
      });
    });
  }
}
