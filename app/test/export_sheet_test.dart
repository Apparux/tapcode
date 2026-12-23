// 「导出对话」（lib/pages/export_sheet.dart）：淺色、深色的截圖跟網頁端量的 export 情境比（app/tool/spec/pages.mjs：一輪對話，
// Markdown），整份紀錄一段一段往前讀、換格式與「包含工作过程」、複製照剪貼簿收到的字比。
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/export_chat.dart';
import 'package:tap_code/pages/export_sheet.dart';

import 'golden_tones.dart';
import 'pages_fakes.dart';

final _at = DateTime(2026, 11, 12, 10, 20).millisecondsSinceEpoch;

/// 兩頁紀錄：最新的一段（回覆與收尾）與更早的一段（提問）。
PagesApi exportApi() => PagesApi({
  'GET /sessions/s1/transcript': (uri, body) => uri.queryParameters['before'] == null
      ? {
          'available': true,
          'agentSessionId': 'c1',
          'start': 2,
          'cursor': 5,
          'size': 5,
          'more': true,
          'events': [
            {'kind': 'tool', 'uuid': 'x1', 'at': _at + 1000, 'id': 't1', 'name': 'Bash', 'summary': 'npm test'},
            {'kind': 'result', 'uuid': 'r1', 'at': _at + 2000, 'id': 't1', 'ok': true},
            {
              'kind': 'assistant',
              'uuid': 'a1',
              'at': _at + 3000,
              'text': '测试结果：\n\n- **12 项通过**\n- 1 项失败：`login.test.ts`',
              'model': 'claude-opus-5-5',
            },
            {'kind': 'turn', 'at': _at + 4000, 'ms': 4000, 'cost': 0.0088},
          ],
        }
      : {
          'available': true,
          'agentSessionId': 'c1',
          'start': 0,
          'cursor': 2,
          'size': 5,
          'more': false,
          'events': [
            {'kind': 'user', 'uuid': 'u1', 'at': _at, 'text': '跑一下测试，看看哪里有问题'},
          ],
        },
});

Future<PagesApi> openExport(WidgetTester tester, {Brightness brightness = Brightness.light}) async {
  final api = exportApi();
  await phone1x(tester);
  await tester.pumpWidget(
    pagesApp(
      Opener(
        open: (context) => showExportSheet(
          context,
          space: PagesSpace(api),
          sessionId: 's1',
          meta: () => ExportMeta(
            title: '跑一下测试，看看哪里有问题',
            agent: 'Claude Code',
            project: 'web-app',
            exportedAt: DateTime(2026, 11, 12, 10, 30).millisecondsSinceEpoch,
          ),
        ),
      ),
      brightness,
    ),
  );
  await tester.pumpAndSettle();
  return api;
}

void main() {
  for (final brightness in lightOnly) {
    testWidgets('Markdown（${brightness.name}）', (tester) async {
      final api = await openExport(tester, brightness: brightness);
      // 先讀最新的一段，再往前讀到開頭。
      expect(
        [for (final request in api.requests) request.$2],
        ['/sessions/s1/transcript', '/sessions/s1/transcript?before=2&prompts=100'],
      );
      expect(find.textContaining('共 1 轮 · '), findsOneWidget);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/export_${brightness.name}.png'));
    });
  }

  testWidgets('複製：照選的格式寫', (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    await openExport(tester);
    await tester.tap(named('复制'));
    await tester.pumpAndSettle();
    // 紀錄裡沒有 CLI 回報的狀態（模型），標題底下那一行不寫模型。
    expect(copied, startsWith('# 跑一下测试，看看哪里有问题\n\n> Claude Code · 项目 web-app · 导出于 2026-11-12 10:30'));
    expect(copied, contains('> 跑一下测试，看看哪里有问题'));
    expect(copied, isNot(contains('<details>')));
    await tester.tap(named('包含工作过程'));
    await tester.pump();
    await tester.tap(named('复制'));
    await tester.pumpAndSettle();
    expect(copied, contains('<summary>运行 1 条命令</summary>'));
    await tester.tap(named('HTML'));
    await tester.pumpAndSettle();
    await tester.tap(named('复制'));
    await tester.pumpAndSettle();
    expect(copied, startsWith('<!doctype html>'));
    expect(copied, contains('<strong>12 项通过</strong>'));
  });
}
