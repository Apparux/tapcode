// 回覆裡表格的操作（ui/markdown_table.dart）：出現條件、電腦的工具列與表頭排序、原位置的圖表、複製，手機短按打開整頁且不
// 干擾連結、長按選字與左右捲動，輸出中與內容更新時的狀態。
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/charts/bar_list.dart';
import 'package:tap_code/ui/charts/line_chart.dart';
import 'package:tap_code/ui/find.dart';
import 'package:tap_code/ui/markdown.dart';
import 'package:tap_code/ui/ui_scale.dart';

const _latency = '''
| 接口 | 耗时 | 次数 |
|---|---:|---:|
| 登录 | 120 ms | 3,000 |
| 搜索 | 1.2 s | 800 |
| 导出 | 90 ms | 45 |
| 上传 | 430 ms | — |
| 同步 | 60 ms | 1,200 |''';

const _text = '''
| 文件 | 用途 |
|---|---|
| a.dart | 入口 |
| e.dart | 工具 |
| c.dart | 主题 |
| b.dart | 路由 |
| d.dart | 测试 |''';

String _rows(int count) => ['| 名称 | 数值 |', '|---|---:|', for (var i = 1; i <= count; i++) '| 第 $i 项 | $i |'].join('\n');

/// [touch] 是手機（390×844），不然是電腦（1280×860）。
Future<void> _pump(
  WidgetTester tester,
  String text, {
  bool touch = false,
  bool scope = true,
  bool streaming = false,
  MarkdownTableMemory? memory,
  String find = '',
  ValueChanged<String>? onFile,
}) async {
  tester.view.physicalSize = touch ? const Size(390, 844) : const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final view = MarkdownView(text, onFile: onFile ?? (_) {}, onLink: _links.add);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      builder: (context, child) => TapThemeScope(
        brightness: Brightness.light,
        child: UiScale(touch: touch, child: child!),
      ),
      home: ChatFindScope(
        find: find.isEmpty ? null : ChatFind(query: find, block: null, nth: 0, target: FindTarget()),
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: touch ? 358 : 700,
            child: SingleChildScrollView(
              padding: const EdgeInsets.only(top: 80, bottom: 600),
              child: SelectionArea(
                focusNode: _selection,
                child: FindBlockScope(
                  block: 'reply',
                  child: scope
                      ? MarkdownTableScope(
                          memory: memory ?? MarkdownTableMemory(),
                          block: 'reply',
                          streaming: streaming,
                          child: view,
                        )
                      : view,
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

final _links = <String>[];

/// 跟對話一樣，選字區不在 Tab 的順序裡。
final _selection = FocusNode(skipTraversal: true);

/// 表格第 [column] 欄由上到下的字（不含表頭）。
List<String> _column(WidgetTester tester, int column, {int columns = 3, int table = 0}) {
  final cells = tester
      .widgetList<RichText>(
        find.descendant(
          of: find.byType(Table).at(table),
          matching: find.byWidgetPredicate((widget) => widget is RichText && widget.selectionRegistrar != null),
        ),
      )
      .map((widget) => widget.text.toPlainText())
      .toList();
  return [for (var i = columns + column; i < cells.length; i += columns) cells[i]];
}

/// 寫著 [text] 的那一段字；[table] 是只在第幾張表格裡找。
Finder _cell(String text, {int? table}) {
  final cells = find.byWidgetPredicate((widget) => widget is RichText && widget.text.toPlainText() == text);
  return (table == null ? cells : find.descendant(of: find.byType(Table).at(table), matching: cells)).first;
}

/// 按在字上（格子比字寬，中間可能沒有字）。
Offset _on(WidgetTester tester, Finder cell) => tester.getTopLeft(cell) + const Offset(8, 9);

/// 滑鼠：一項測試只有一支，第一次用到時才接上。
TestGesture? _pointer;

Future<TestGesture> _mouse(WidgetTester tester, Offset at) async {
  var mouse = _pointer;
  if (mouse == null) {
    mouse = _pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: _away);
    addTearDown(() async {
      _pointer = null;
      await mouse!.removePointer();
    });
    await tester.pump();
  }
  await mouse.moveTo(at);
  await tester.pumpAndSettle();
  return mouse;
}

/// 滑鼠離開表格與工具列。
const _away = Offset(1200, 800);

Future<void> _click(WidgetTester tester, Finder at) async {
  final mouse = await _mouse(tester, tester.getCenter(at));
  await mouse.down(tester.getCenter(at));
  await mouse.up();
  // 超過雙擊的時間，下一次點擊重新算。
  await tester.pump(const Duration(milliseconds: 700));
  await tester.pumpAndSettle();
}

/// 假的剪貼簿：傳回最近一次複製的字。
String? Function() _clipboard(WidgetTester tester) {
  String? copied;
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String?;
    return null;
  });
  addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
  return () => copied;
}

/// 元件樹裡每一個元件的種類，由上到下。
List<Type> _tree(WidgetTester tester) => [
  for (final element in find.descendant(of: find.byType(MarkdownView), matching: find.byType(Widget)).evaluate())
    element.widget.runtimeType,
];

void main() {
  setUp(_links.clear);

  group('出现条件', () {
    testWidgets('不满 5 行的表格一层组件都不多，5 行起才有', (tester) async {
      await _pump(tester, _rows(4), scope: false);
      final plain = [for (final element in find.byType(Table).evaluate()) element.depth].single;
      await _pump(tester, _rows(4));
      final small = find.byType(Table).evaluate().single.depth;
      // 只多外面那一層 MarkdownTableScope。
      expect(small - plain, 1);
      final mouse = await _mouse(tester, tester.getCenter(find.byType(Table)));
      expect(find.text('整页'), findsNothing);
      await mouse.moveTo(_away);

      await _pump(tester, _rows(5));
      await mouse.moveTo(tester.getCenter(find.byType(Table)));
      await tester.pumpAndSettle();
      expect(find.text('整页'), findsOneWidget);
    });

    testWidgets('没有启用的地方（分享图片等）照旧，不管几行', (tester) async {
      await _pump(tester, _latency, scope: false);
      await _mouse(tester, tester.getCenter(find.byType(Table)));
      expect(find.text('整页'), findsNothing);
      await _click(tester, _cell('耗时'));
      expect(_column(tester, 0), ['登录', '搜索', '导出', '上传', '同步']);
    });

    testWidgets('没有数字列时没有图表，仍可复制与整页', (tester) async {
      await _pump(tester, _text);
      await _mouse(tester, tester.getCenter(find.byType(Table)));
      expect(find.text('图表'), findsNothing);
      expect(find.text('复制'), findsOneWidget);
      expect(find.text('整页'), findsOneWidget);
    });

    testWidgets('还在输出的最后一张表格没有操作，后面接着内容或输出完才有', (tester) async {
      final memory = MarkdownTableMemory();
      await _pump(tester, _latency, streaming: true, memory: memory);
      final mouse = await _mouse(tester, tester.getCenter(find.byType(Table)));
      expect(find.text('整页'), findsNothing);

      await _pump(tester, '$_latency\n\n后面接着一段。', streaming: true, memory: memory);
      await mouse.moveTo(tester.getCenter(_cell('导出')));
      await tester.pumpAndSettle();
      expect(find.text('整页'), findsOneWidget);
      await mouse.moveTo(_away);
      await tester.pumpAndSettle();

      await _pump(tester, _latency, memory: memory);
      await mouse.moveTo(tester.getCenter(_cell('搜索')));
      await tester.pumpAndSettle();
      expect(find.text('整页'), findsOneWidget);
    });
  });

  group('电脑', () {
    testWidgets('移入才出现工具栏，不改变表格的位置与大小；移开后收起', (tester) async {
      final latency = _latency.replaceFirst('登录', '用户登录（含短信验证码与设备校验）');
      await _pump(tester, '上一段。\n\n$latency\n\n下一段。', scope: false);
      final plain = tester.getRect(find.byType(Table));
      final after = tester.getRect(_cell('下一段。'));
      await _pump(tester, '上一段。\n\n$latency\n\n下一段。');
      expect(tester.getRect(find.byType(Table)), plain);
      expect(tester.getRect(_cell('下一段。')), after);
      expect(find.text('整页'), findsNothing);

      final mouse = await _mouse(tester, tester.getCenter(find.byType(Table)));
      expect(tester.getRect(find.byType(Table)), plain);
      for (final label in ['图表', '复制', '整页']) {
        // 在右上方外侧，不盖住表格。
        expect(tester.getRect(find.text(label)).bottom, lessThan(plain.top), reason: label);
        expect(tester.getRect(find.text(label)).right, lessThan(plain.right + 2), reason: label);
      }
      // 从表格移到工具列不会收起。
      await mouse.moveTo(tester.getCenter(find.text('整页')));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('整页'), findsOneWidget);
      await mouse.moveTo(_away);
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('整页'), findsNothing);
    });

    testWidgets('右上方有上一段的文字时改放右侧外面，不盖住文字', (tester) async {
      final long = '很长的一段说明文字' * 40;
      await _pump(tester, '$long\n\n$_latency');
      await _mouse(tester, tester.getCenter(find.byType(Table)));
      final table = tester.getRect(find.byType(Table));
      expect(find.text('整页'), findsNothing);
      final full = tester.getRect(find.bySemanticsLabel('整页查看表格'));
      expect(full.left, greaterThanOrEqualTo(table.right));
      expect(full.top, greaterThanOrEqualTo(table.top - 1));
    });

    testWidgets('点击表头依次是升序、降序、还原；快速点两下就是降序；高度与列宽不变', (tester) async {
      await _pump(tester, _latency);
      final before = tester.getRect(find.byType(Table));
      await _click(tester, _cell('耗时'));
      expect(_column(tester, 1), ['60 ms', '90 ms', '120 ms', '430 ms', '1.2 s']);
      expect(_column(tester, 0), ['同步', '导出', '登录', '上传', '搜索']);
      expect(tester.getRect(find.byType(Table)), before);
      await _click(tester, _cell('耗时'));
      expect(_column(tester, 1), ['1.2 s', '430 ms', '120 ms', '90 ms', '60 ms']);
      await _click(tester, _cell('耗时'));
      expect(_column(tester, 0), ['登录', '搜索', '导出', '上传', '同步']);

      final at = tester.getCenter(_cell('次数'));
      final mouse = await _mouse(tester, at);
      await mouse.down(at);
      await mouse.up();
      await tester.pump(const Duration(milliseconds: 80));
      await mouse.down(at);
      await mouse.up();
      await tester.pumpAndSettle();
      expect(_column(tester, 2), ['3,000', '1,200', '800', '45', '—']);
    });

    testWidgets('从表头按住拖动仍是选字，不排序', (tester) async {
      await _pump(tester, _latency);
      final from = tester.getTopLeft(_cell('接口'));
      final mouse = await _mouse(tester, from + const Offset(1, 6));
      await mouse.down(from + const Offset(1, 6));
      await tester.pump();
      await mouse.moveTo(tester.getBottomRight(_cell('120 ms')) + const Offset(-1, -4));
      await tester.pump();
      await mouse.up();
      await tester.pumpAndSettle();
      final copied = _clipboard(tester);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(copied(), '接口\t耗时\t次数\n登录\t120 ms');
      expect(_column(tester, 0), ['登录', '搜索', '导出', '上传', '同步']);
    });

    testWidgets('图表在原位置换掉表格，照原来的顺序；表格排序后跟着变', (tester) async {
      await _pump(tester, _latency);
      await _mouse(tester, tester.getCenter(find.byType(Table)));
      await _click(tester, find.text('图表'));
      expect(find.byType(Table), findsNothing);
      List<String> names() => [
        for (final item in tester.widget<RankedBarList>(find.byType(RankedBarList)).items) item.name,
      ];
      expect(names(), ['登录', '搜索', '导出', '上传', '同步']);
      expect(tester.widget<RankedBarList>(find.byType(RankedBarList)).sort, isFalse);

      // 再选一栏：单位不同，各画各的。
      await _click(tester, find.text('次数').last);
      expect(find.byType(RankedBarList), findsNWidgets(2));
      await _click(tester, find.text('折线图'));
      expect(find.byType(TrendLineChart), findsNWidgets(2));
      await _click(tester, find.bySemanticsLabel('数据列 次数'));
      expect(find.byType(TrendLineChart), findsOneWidget);
      await _click(tester, find.text('表格'));
      await _click(tester, _cell('耗时'));
      await _mouse(tester, tester.getCenter(find.byType(Table)));
      await _click(tester, find.text('图表'));
      expect(names(), ['同步', '导出', '登录', '上传', '搜索']);
    });

    testWidgets('两张图照表格里列的先后；刻度的文字不被截短', (tester) async {
      await _pump(tester, '''
| 月份 | 访问 | 下载 | 留存率 |
|---|---:|---:|---:|
| 一月 | 12,480 | 3,215 | 62.4% |
| 二月 | 15,902 | 4,108 | 64.1% |
| 三月 | 14,377 | 4,966 | 63.2% |
| 四月 | 18,945 | 5,730 | 66.8% |
| 五月 | 21,310 | 6,482 | 67.9% |''');
      await _mouse(tester, tester.getCenter(find.byType(Table)));
      await _click(tester, find.text('图表'));
      expect(find.byType(TrendLineChart), findsOneWidget, reason: '月份先画折线图');
      await _click(tester, find.bySemanticsLabel('数据列 下载'));
      await _click(tester, find.bySemanticsLabel('数据列 留存率'));
      final charts = tester.widgetList<TrendLineChart>(find.byType(TrendLineChart));
      expect([for (final chart in charts) chart.series.single.name], ['下载', '留存率']);
      expect(charts.first.axisWidth, charts.last.axisWidth, reason: '上下两张的左缘对齐');
      for (final text in ['100%', '50%', '10,000']) {
        final paragraph = tester.renderObject<RenderParagraph>(find.text(text));
        expect(
          paragraph.size.width,
          greaterThanOrEqualTo(paragraph.getMaxIntrinsicWidth(double.infinity)),
          reason: text,
        );
      }
    });

    testWidgets('复制 Markdown 是原文，排序后照现在的顺序；CSV 有跳脱', (tester) async {
      final copied = _clipboard(tester);
      await _pump(tester, _latency);
      final mouse = await _mouse(tester, tester.getCenter(find.byType(Table)));
      await _click(tester, find.text('复制'));
      await _click(tester, find.text('复制为 Markdown'));
      expect(copied(), _latency);
      expect(find.text('已复制'), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      await _click(tester, _cell('次数'));
      await mouse.moveTo(tester.getCenter(find.byType(Table)) + const Offset(0, 3));
      await tester.pumpAndSettle();
      await _click(tester, find.text('复制'));
      await _click(tester, find.text('复制为 CSV'));
      expect(copied(), '接口,耗时,次数\n导出,90 ms,45\n搜索,1.2 s,800\n同步,60 ms,"1,200"\n登录,120 ms,"3,000"\n上传,430 ms,—');
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('整页列出全部的列与行，在里面排序后原位置同步', (tester) async {
      await _pump(tester, _latency);
      await _mouse(tester, tester.getCenter(find.byType(Table)));
      await _click(tester, find.text('整页'));
      expect(find.text('表格（5 行）'), findsOneWidget);
      expect(find.byType(Table), findsNWidgets(2));
      expect(_column(tester, 0, table: 1), ['登录', '搜索', '导出', '上传', '同步']);
      await _click(tester, _cell('耗时', table: 1));
      expect(_column(tester, 0, table: 1), ['同步', '导出', '登录', '上传', '搜索']);
      expect(_column(tester, 0), ['同步', '导出', '登录', '上传', '搜索']);
    });

    testWidgets('键盘：Tab 停在表格时出现工具栏，接着是表头与工具栏；读屏念得出排序状态', (tester) async {
      final semantics = tester.ensureSemantics();
      await _pump(tester, _latency);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(find.text('整页'), findsOneWidget);
      expect(find.bySemanticsLabel('表格，5 行 3 列'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      final header = find.semantics.byLabel('耗时');
      expect(header, findsOne);
      expect(header.evaluate().single.getSemanticsData().value, '未排序');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(_column(tester, 1).first, '60 ms');
      expect(find.semantics.byLabel('耗时').evaluate().single.getSemanticsData().value, '升序');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.semantics.byLabel('耗时').evaluate().single.getSemanticsData().value, '降序');
      // 次数、图表：Enter 换成图表，焦点到分段选择。
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(RankedBarList), findsOneWidget);
      semantics.dispose();
    });
  });

  group('内容更新', () {
    testWidgets('后面接着输出时排序不变，前面的表格多了行也照新的内容排', (tester) async {
      final memory = MarkdownTableMemory();
      await _pump(tester, '$_latency\n\n一段。', memory: memory, streaming: true);
      await _click(tester, _cell('耗时'));
      await _pump(tester, '$_latency\n\n一段。\n\n又一段。\n\n第三段。', memory: memory, streaming: true);
      expect(_column(tester, 0), ['同步', '导出', '登录', '上传', '搜索']);
      await _pump(tester, '$_latency\n| 清理 | 10 ms | 2 |\n\n一段。', memory: memory);
      expect(_column(tester, 0), ['清理', '同步', '导出', '登录', '上传', '搜索']);
    });

    testWidgets('卸载后再挂上去还是同样的排序；两张表格各自记着', (tester) async {
      final memory = MarkdownTableMemory();
      const both = '$_latency\n\n中间。\n\n$_latency';
      await _pump(tester, both, memory: memory);
      await _click(tester, _cell('耗时'));
      await tester.pumpWidget(const SizedBox.shrink());
      await _pump(tester, both, memory: memory);
      expect(_column(tester, 0), ['同步', '导出', '登录', '上传', '搜索']);
      expect(_column(tester, 0, table: 1), ['登录', '搜索', '导出', '上传', '同步']);
    });

    testWidgets('表头换了就从原来的顺序开始', (tester) async {
      final memory = MarkdownTableMemory();
      await _pump(tester, _latency, memory: memory);
      await _click(tester, _cell('耗时'));
      await _pump(tester, _latency.replaceFirst('耗时', '占比'), memory: memory);
      expect(_column(tester, 0), ['登录', '搜索', '导出', '上传', '同步']);
    });

    testWidgets('搜索到表格里的字时一律显示表格', (tester) async {
      final memory = MarkdownTableMemory();
      await _pump(tester, _latency, memory: memory);
      await _mouse(tester, tester.getCenter(find.byType(Table)));
      await _click(tester, find.text('图表'));
      expect(find.byType(Table), findsNothing);
      await _pump(tester, _latency, memory: memory, find: '导出');
      expect(find.byType(Table), findsOneWidget);
      await _pump(tester, _latency, memory: memory);
      expect(find.byType(Table), findsNothing);
    });
  });

  group('手机', () {
    testWidgets('短按打开整页，没有浮动按钮；里面可以排序、看图表与复制，原位置照原来的顺序', (tester) async {
      final copied = _clipboard(tester);
      await _pump(tester, _latency, touch: true);
      expect(find.text('整页'), findsNothing);
      await tester.tap(_cell('导出'));
      await tester.pumpAndSettle();
      expect(find.text('表格（5 行）'), findsOneWidget);
      expect(_column(tester, 0, table: 1), ['登录', '搜索', '导出', '上传', '同步']);
      expect(_column(tester, 2, table: 1), ['3,000', '800', '45', '—', '1,200']);
      await tester.tap(_cell('耗时', table: 1));
      await tester.pumpAndSettle();
      expect(_column(tester, 0, table: 1), ['同步', '导出', '登录', '上传', '搜索']);
      await tester.tap(find.text('长条图'));
      await tester.pumpAndSettle();
      // 图表在上，完整的表格在下。
      expect(tester.getRect(find.byType(RankedBarList)).bottom, lessThan(tester.getRect(find.byType(Table).last).top));
      await tester.tap(find.text('复制'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('复制为 CSV'));
      await tester.pumpAndSettle();
      expect(copied(), startsWith('接口,耗时,次数\n同步,60 ms,"1,200"'));
      await tester.pump(const Duration(seconds: 2));
      await tester.tap(find.bySemanticsLabel('返回'));
      await tester.pumpAndSettle();
      expect(_column(tester, 0), ['登录', '搜索', '导出', '上传', '同步']);
    });

    testWidgets('点链接与文件胶囊照旧，不打开整页', (tester) async {
      final files = <String>[];
      const table =
          '| 名称 | 数值 |\n|---|---|\n| [说明](https://example.com/a) | 1 |\n| `lib/a.dart` | 2 |\n'
          '| 丙 | 3 |\n| 丁 | 4 |\n| 戊 | 5 |';
      await _pump(tester, table, touch: true, onFile: files.add);
      await tester.tapAt(_on(tester, _cell('说明')));
      await tester.pumpAndSettle();
      expect(_links, ['https://example.com/a']);
      final file = find.byWidgetPredicate((widget) => widget is RichText && widget.text.toPlainText().contains('lib/'));
      await tester.tapAt(_on(tester, file.first) + const Offset(4, 0));
      await tester.pumpAndSettle();
      expect(files, ['lib/a.dart']);
      expect(find.text('表格（5 行）'), findsNothing);
    });

    testWidgets('长按是选字；有选取时短按只取消选取', (tester) async {
      await _pump(tester, _latency, touch: true);
      await tester.longPressAt(_on(tester, _cell('导出')));
      await tester.pumpAndSettle();
      expect(find.text('表格（5 行）'), findsNothing);
      final region = tester.state<SelectableRegionState>(find.byType(SelectableRegion));
      bool selected() => region.contextMenuButtonItems.any((item) => item.type == ContextMenuButtonType.copy);
      expect(selected(), isTrue);
      await tester.tap(_cell('同步'));
      await tester.pumpAndSettle();
      expect(find.text('表格（5 行）'), findsNothing);
      expect(selected(), isFalse);
      await tester.tap(_cell('同步'));
      await tester.pumpAndSettle();
      expect(find.text('表格（5 行）'), findsOneWidget);
    });

    testWidgets('放不下的表格左右滑动是滚动，不打开整页', (tester) async {
      final wide = [
        '| 名称 | 第一项说明 | 第二项说明 | 第三项说明 | 第四项说明 |',
        '|---|---|---|---|---|',
        for (var i = 1; i <= 5; i++) '| 第 $i 项 | ${List.filled(4, '这是一段比较长的说明文字内容').join(' | ')} |',
      ].join('\n');
      await _pump(tester, wide, touch: true);
      final left = tester.getRect(_cell('第 2 项')).left;
      await tester.dragFrom(_on(tester, _cell('第 2 项')) + const Offset(200, 0), const Offset(-160, 0));
      await tester.pumpAndSettle();
      expect(tester.getRect(_cell('第 2 项')).left, lessThan(left - 100));
      expect(find.text('表格（5 行）'), findsNothing);
      await tester.dragFrom(const Offset(200, 180), const Offset(0, -60));
      await tester.pumpAndSettle();
      expect(find.text('表格（5 行）'), findsNothing);
    });

    testWidgets('不满 5 行的表格短按没有反应', (tester) async {
      await _pump(tester, _rows(4), touch: true);
      await tester.tap(_cell('第 2 项'));
      await tester.pumpAndSettle();
      expect(find.text('表格（4 行）'), findsNothing);
      expect(_tree(tester).contains(GestureDetector), isFalse);
    });
  });
}
