// 小頁面的自動保存狀態（ui/agent_pages.dart 的 SaveStatus）：120ms 內存好的不閃「正在保存」，原來那一行照舊；存得久才換成
// 「正在保存」。寫入失敗時右邊「重试」，點了照剛才那一項再存一次；設定檔格式有误這類修改本身的錯不給重試。
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/agent_files.dart';
import 'package:tap_code/state/config_doc.dart';
import 'package:tap_code/ui/agent_pages.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'pages_fakes.dart' show pagesApp;

/// 一份 settings.json：[gate] 有值時寫入要等它，[fail] 為真時寫入失敗。
class _File {
  var text = '{}\n';
  var version = 1;
  var fail = false;
  Completer<void>? gate;

  ConfigDoc doc() => ConfigDoc(
    DocSource(
      load: () async => AgentFileOpened(path: 'settings.json', content: text, etag: '$version'),
      save: (next, etag) async {
        await gate?.future;
        if (fail) throw const ApiError('网络中断', 502);
        text = next;
        return '${++version}';
      },
    ),
  );
}

Future<ConfigDoc> _pump(WidgetTester tester, _File file) async {
  final doc = file.doc();
  addTearDown(doc.dispose);
  await doc.reload();
  await tester.pumpWidget(
    pagesApp(
      UiScale(
        touch: true,
        child: Align(
          alignment: Alignment.topLeft,
          child: SaveStatus(doc: doc, file: 'settings.json'),
        ),
      ),
      Brightness.light,
    ),
  );
  await tester.pump();
  return doc;
}

void main() {
  testWidgets('存得快（120ms 內）不閃「正在保存」；存得久才換成「正在保存」', (tester) async {
    final file = _File()..gate = Completer<void>();
    final doc = await _pump(tester, file);
    unawaited(doc.writeJson((settings) => {...settings, 'model': 'opus'}));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.text('正在保存至 settings.json…'), findsNothing);
    expect(find.text('更改自动保存至 settings.json'), findsOneWidget);
    // 從第一個畫出「正在保存中」的畫格起算 120ms。
    await tester.pump(const Duration(milliseconds: 130));
    expect(find.text('正在保存至 settings.json…'), findsOneWidget);
    file.gate!.complete();
    await tester.pump();
    await tester.pump();
    expect(find.text('已保存至 settings.json'), findsOneWidget);

    // 下一次 120ms 內就存好：一直是「已保存」，中間不換回平常那一行或「正在保存」。
    file.gate = Completer<void>();
    unawaited(doc.writeJson((settings) => {...settings, 'model': 'sonnet'}));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.text('已保存至 settings.json'), findsOneWidget);
    expect(find.text('正在保存至 settings.json…'), findsNothing);
    file.gate!.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('已保存至 settings.json'), findsOneWidget);
    expect(find.text('正在保存至 settings.json…'), findsNothing);
    expect(file.text, contains('sonnet'));
    await tester.pump(const Duration(seconds: 7));
  });

  testWidgets('寫入失敗時「重试」：點了照剛才那一項再存一次，存好換成「已保存」', (tester) async {
    final file = _File()..fail = true;
    final doc = await _pump(tester, file);
    await doc.writeJson((settings) => {...settings, 'model': 'opus'});
    await tester.pump();
    expect(find.text('网络中断'), findsOneWidget);
    expect(find.bySemanticsLabel('重试'), findsOneWidget);
    file.fail = false;
    await tester.tap(find.bySemanticsLabel('重试'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(file.text, contains('opus'));
    expect(find.text('已保存至 settings.json'), findsOneWidget);
    expect(find.bySemanticsLabel('重试'), findsNothing);
    await tester.pump(const Duration(seconds: 7));
  });

  testWidgets('設定檔格式有误：照實寫出原因，不給重試', (tester) async {
    final file = _File()..text = '{ broken';
    final doc = await _pump(tester, file);
    await doc.writeJson((settings) => {...settings, 'model': 'opus'});
    await tester.pump();
    expect(find.textContaining('格式有误'), findsOneWidget);
    expect(find.bySemanticsLabel('重试'), findsNothing);
  });

  testWidgets('照內容寬擺放（電腦設定頁頭靠右）時「已保存」與「撤销」在同一行', (tester) async {
    await tester.pumpWidget(
      pagesApp(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 600,
            child: Row(
              children: [
                const Expanded(child: SizedBox(height: 20)),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 300),
                  child: IntrinsicWidth(
                    child: StatusLine(state: SaveState.ok, text: '已保存', onUndo: () {}, inset: false),
                  ),
                ),
              ],
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    final saved = tester.getRect(find.text('已保存'));
    final undo = tester.getRect(find.text('撤销'));
    expect(undo.center.dy, moreOrLessEquals(saved.center.dy, epsilon: 1));
    expect(undo.left, greaterThan(saved.right));
    // 靠右：右緣貼著那一列的右邊。
    expect(tester.getRect(find.byType(StatusLine)).right, moreOrLessEquals(600, epsilon: 1));
  });
}
