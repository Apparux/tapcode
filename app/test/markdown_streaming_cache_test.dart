// 串流回覆的區塊前綴增量快取測試（app/lib/ui/markdown.dart）：
// - 250+ 行複雜 Markdown（各級標題、全形標點粗體、行內檔案膠囊與連結、GFM 表格、超過 30 行的圍欄程式碼區塊、
//   引用、有序與無序清單、鬆散清單）逐塊串流追加時，產出的元件樹文字、排版尺寸與 SelectionArea 全選文字須與
//   一次性完整渲染的 MarkdownView 完全一致。
// - 前段區塊凍結後，後續 20+ 次尾端串流追加不重建前段 RichText、不重複執行前段程式碼語法上色，且前段連結與
//   檔案小膠囊的 TapGestureRecognizer 保持有效、不被提前釋放。
// - 尾端出現 `[ref]: https://...` 參考連結定義時自動退回全量解析，正確回溯解析首段參考連結。
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show SelectedContent;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart';

import 'login_test.dart' show phone, wrap;

/// 產生超過 260 行的複雜 Markdown 串流測試文本。
String _buildComplexDocument() {
  final out = StringBuffer()
    ..writeln('# 串流效能架构总览')
    ..writeln()
    ..writeln(
      '第一段说明：**原因：**高刷新率串流期间若每次都从头解析全文会造成卡顿。'
      '核心实现位于 `app/lib/ui/markdown.dart:280` 与 `server/src/main.rs#L12-L24`，'
      '设计计划见 [plan.md](file:///tmp/plan.md)，仓库见 [Tap-Code](https://github.com/tapaixx/tapcode) '
      '以及自动链接 https://example.com/perf。',
    )
    ..writeln()
    ..writeln('```ts')
    ..writeln('// 前段早期代码块：冻结后不应在后续串流中重复上色')
    ..writeln('export interface StreamMetrics {')
    ..writeln('  readonly frameBudgetMs: number;')
    ..writeln('  readonly cachedBlocks: number;')
    ..writeln('  readonly [tag: string]: number;')
    ..writeln('}')
    ..writeln('export function withinBudget(ms: number): boolean {')
    ..writeln('  return ms <= 4.16;')
    ..writeln('}')
    ..writeln('```')
    ..writeln()
    ..writeln('## 跨模块改动对照表')
    ..writeln()
    ..writeln('| 模块 | 对齐数字 | 详情说明 |')
    ..writeln('| :--- | :---: | ---: |')
    ..writeln('| `app/lib/ui/markdown.dart` | 120Hz | 前缀冻结<br>增量尾段解析 |')
    ..writeln('| `app/lib/ui/smooth_wheel.dart` | 240Hz | 桌面滚轮指数衰减平滑曲线 |')
    ..writeln('| `app/lib/pages/session/conversation.dart` | 0 copies | 滚动期间跳过离屏模糊拷贝 |')
    ..writeln('| `app/lib/main.dart` | VSync | 原生触控采样相位对齐 |')
    ..writeln()
    ..writeln('> 引用说明：前段区块的 **CSS 外距合并** 与选字顺序必须跟一次性全量渲染完全一致，')
    ..writeln('> 第二行延续同一段引用。')
    ..writeln('>')
    ..writeln('> 引用中的第二段：包含行内代码 `npm test` 与 ~~旧逻辑~~。')
    ..writeln()
    ..writeln('### 十二步验证清单')
    ..writeln();

  for (var i = 1; i <= 12; i++) {
    out.writeln('$i. 第 $i 步检查项：确认段落间距与序号缩进稳定');
    if (i == 2) {
      out
        ..writeln('   - [x] 子项已完成 `lib/main.dart`')
        ..writeln('   - [ ] 子项待核对 `lib/ui/theme_surface.dart`');
    }
  }

  out
    ..writeln()
    ..writeln('- 松散清单第一项：测试跨空行的同列表合并')
    ..writeln()
    ..writeln('- 松散清单第二项：紧接在空行之后')
    ..writeln()
    ..writeln('  松散清单第二项内部的缩进延续段落。')
    ..writeln()
    ..writeln('### 超长折叠代码块（36 行）')
    ..writeln()
    ..writeln('```dart');
  for (var line = 1; line <= 36; line++) {
    out.writeln('int computeLine$line(int input) => input + $line; // 第 $line 行验证');
  }
  out
    ..writeln('```')
    ..writeln()
    ..writeln('---')
    ..writeln();

  // 繼續追加多節內容，使總行數超過 260 行並產生超過 20 次區塊凍結推進。
  for (var sec = 1; sec <= 12; sec++) {
    out
      ..writeln('## 阶段 $sec：吞吐与延迟记录')
      ..writeln()
      ..writeln(
        '阶段 $sec 正文：**指标 $sec：**在 240Hz 显示器上第 $sec 轮测试耗时稳定，'
        '详见 `docs/bench_$sec.md:$sec` 与 [报告 $sec](https://example.com/report/$sec)。',
      )
      ..writeln()
      ..writeln('| 批次 | P95 | 状态 |')
      ..writeln('| --- | ---: | --- |')
      ..writeln('| #$sec-A | 1.${sec}ms | 通过 |')
      ..writeln('| #$sec-B | 2.${sec}ms | 稳定 |')
      ..writeln()
      ..writeln('```rust')
      ..writeln('pub fn stage_$sec(v: usize) -> usize {')
      ..writeln('    v.saturating_add($sec)')
      ..writeln('}')
      ..writeln('```')
      ..writeln();
  }

  out.write('最后总结：**全部检查通过**，详见 [发布说明](https://example.com/final)。');
  return out.toString();
}

/// 將長文本切成模擬真實 LLM 串流的不規則片段（橫跨行中、粗體標記中間、空行與程式碼圍欄邊界）。
List<String> _streamChunks(String fullText) {
  final chunks = <String>[];
  const stepSizes = [17, 29, 43, 11, 61, 37, 83, 19, 53, 71, 97, 31];
  var offset = 0;
  var stepIndex = 0;
  while (offset < fullText.length) {
    final step = stepSizes[stepIndex % stepSizes.length];
    stepIndex++;
    var next = offset + step;
    if (next > fullText.length) next = fullText.length;
    // 確保不會把 UTF-16 代理對切開。
    if (next < fullText.length) {
      final cu = fullText.codeUnitAt(next - 1);
      if (cu >= 0xD800 && cu <= 0xDBFF) next++;
    }
    chunks.add(fullText.substring(0, next));
    offset = next;
  }
  return chunks;
}

List<String> _collectRichTexts(WidgetTester tester) => [
  for (final rich in tester.widgetList<RichText>(find.byType(RichText))) rich.text.toPlainText(),
];

TapGestureRecognizer? _recognizerContaining(WidgetTester tester, String needle) {
  for (final rich in tester.widgetList<RichText>(find.byType(RichText))) {
    TapGestureRecognizer? found;
    rich.text.visitChildren((span) {
      if (span is TextSpan && (span.text?.contains(needle) ?? false) && span.recognizer is TapGestureRecognizer) {
        found = span.recognizer! as TapGestureRecognizer;
        return false;
      }
      return true;
    });
    if (found != null) return found;
  }
  return null;
}

Widget _host(
  ValueNotifier<String> stream, {
  required bool codeBlockTools,
  void Function(String path, int? line, int? endLine)? onFileAt,
  ValueChanged<String>? onLink,
  CodeHighlighter? highlight,
  ValueChanged<SelectedContent?>? onSelectionChanged,
}) => SelectionArea(
  onSelectionChanged: onSelectionChanged,
  child: Align(
    alignment: Alignment.topLeft,
    child: OverflowBox(
      alignment: Alignment.topLeft,
      minHeight: 0,
      maxHeight: double.infinity,
      child: SizedBox(
        width: 378,
        child: ValueListenableBuilder<String>(
          valueListenable: stream,
          builder: (context, text, _) => MarkdownView(
            text,
            codeBlockTools: codeBlockTools,
            onFileAt: onFileAt,
            onLink: onLink,
            highlight: highlight,
          ),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets('260+ 行複雜 Markdown 逐塊串流：前段區塊與手勢存活復用，最終結構、尺寸與全選文字跟一次性渲染完全一致', (tester) async {
    await phone(tester);
    final fullText = _buildComplexDocument();
    expect('\n'.allMatches(fullText).length + 1, greaterThan(250));

    final chunks = _streamChunks(fullText);
    expect(chunks.length, greaterThan(40));

    final openedFiles = <(String, int?, int?)>[];
    final openedLinks = <String>[];
    var earlyTsHighlights = 0;
    TextSpan? highlight(String code, String language, TapColors colors, {int? limit}) {
      if (language == 'ts' && code.contains('StreamMetrics')) {
        earlyTsHighlights++;
      }
      return TextSpan(text: code);
    }

    SelectedContent? streamedSelected;
    final stream = ValueNotifier<String>('');
    addTearDown(stream.dispose);

    await tester.pumpWidget(
      wrap(
        _host(
          stream,
          codeBlockTools: true,
          onFileAt: (path, line, endLine) => openedFiles.add((path, line, endLine)),
          onLink: openedLinks.add,
          highlight: highlight,
          onSelectionChanged: (content) => streamedSelected = content,
        ),
        Brightness.light,
      ),
    );

    RichText? frozenEarlyParagraph;
    TapGestureRecognizer? frozenFileChipRec;
    TapGestureRecognizer? frozenFileLinkRec;
    TapGestureRecognizer? frozenWebLinkRec;
    var appendsAfterFreeze = 0;
    var earlyTsHighlightsAtFreeze = 0;

    for (var i = 0; i < chunks.length; i++) {
      stream.value = chunks[i];
      await tester.pump();

      final mdElement = tester.element(find.byType(MarkdownView));
      final prefixCount = debugMarkdownPrefixBlockCount(mdElement);

      if (frozenEarlyParagraph == null && prefixCount >= 4) {
        frozenEarlyParagraph = tester
            .widgetList<RichText>(find.byType(RichText))
            .firstWhere((w) => w.text.toPlainText().contains('高刷新率串流期间'));
        frozenFileChipRec = _recognizerContaining(tester, 'app/lib/ui/markdown.dart:280');
        frozenFileLinkRec = _recognizerContaining(tester, 'plan.md');
        frozenWebLinkRec = _recognizerContaining(tester, 'Tap-Code');
        expect(frozenFileChipRec, isNotNull);
        expect(frozenFileLinkRec, isNotNull);
        expect(frozenWebLinkRec, isNotNull);
        earlyTsHighlightsAtFreeze = earlyTsHighlights;
        expect(earlyTsHighlightsAtFreeze, greaterThanOrEqualTo(1));
      } else if (frozenEarlyParagraph != null) {
        appendsAfterFreeze++;
      }
    }

    // 確認前段凍結後至少又經歷了 20 次以上的串流追加。
    expect(frozenEarlyParagraph, isNotNull);
    expect(appendsAfterFreeze, greaterThanOrEqualTo(25));
    expect(debugMarkdownPrefixBlockCount(tester.element(find.byType(MarkdownView))), greaterThan(15));

    // 1. 驗證前段已凍結段落的 RichText 元件實例與語法上色完全復用（O(1)，零重複建置）。
    final currentEarlyParagraph = tester
        .widgetList<RichText>(find.byType(RichText))
        .firstWhere((w) => w.text.toPlainText().contains('高刷新率串流期间'));
    expect(identical(currentEarlyParagraph, frozenEarlyParagraph), isTrue);
    expect(earlyTsHighlights, earlyTsHighlightsAtFreeze);

    // 2. 驗證經過 25+ 次串流追加後，前段區塊的 TapGestureRecognizer 未被提前 dispose，點擊依然正常觸發！
    expect(identical(_recognizerContaining(tester, 'app/lib/ui/markdown.dart:280'), frozenFileChipRec), isTrue);
    expect(identical(_recognizerContaining(tester, 'plan.md'), frozenFileLinkRec), isTrue);
    expect(identical(_recognizerContaining(tester, 'Tap-Code'), frozenWebLinkRec), isTrue);

    frozenFileChipRec!.onTap!();
    _recognizerContaining(tester, 'server/src/main.rs#L12-L24')!.onTap!();
    frozenFileLinkRec!.onTap!();
    frozenWebLinkRec!.onTap!();
    expect(openedFiles, [
      ('app/lib/ui/markdown.dart', 280, null),
      ('server/src/main.rs', 12, 24),
      ('/tmp/plan.md', null, null),
    ]);
    expect(openedLinks, ['https://github.com/tapaixx/tapcode']);

    // 3. 紀錄串流完成後的文字片段、排版尺寸、表格數量與 SelectionArea 全選結果。
    await tester.pumpAndSettle();
    tester.state<SelectableRegionState>(find.byType(SelectableRegion)).selectAll(SelectionChangedCause.keyboard);
    await tester.pump();
    final streamedPlainSelection = streamedSelected?.plainText;
    expect(streamedPlainSelection, isNotNull);
    expect(streamedPlainSelection, contains('串流效能架构总览'));
    expect(streamedPlainSelection, contains('全部检查通过'));

    final streamedTexts = _collectRichTexts(tester);
    final streamedSize = tester.getSize(find.byType(MarkdownView));
    final streamedTableWidths = [
      for (final table in tester.findWidgetsOfType<Table>()) tester.getSize(find.byWidget(table)).width,
    ];

    // 4. 卸載並以全新一次性 MarkdownView(fullText) 對照：結構、尺寸、表格寬度與全選文字須 100% 一致。
    await tester.pumpWidget(const SizedBox());
    await tester.pump();

    SelectedContent? freshSelected;
    final freshNotice = ValueNotifier<String>(fullText);
    addTearDown(freshNotice.dispose);
    await tester.pumpWidget(
      wrap(
        _host(
          freshNotice,
          codeBlockTools: true,
          onFileAt: (_, _, _) {},
          onLink: (_) {},
          highlight: highlight,
          onSelectionChanged: (content) => freshSelected = content,
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    tester.state<SelectableRegionState>(find.byType(SelectableRegion)).selectAll(SelectionChangedCause.keyboard);
    await tester.pump();

    expect(streamedTexts, _collectRichTexts(tester));
    expect(streamedSize.width, moreOrLessEquals(tester.getSize(find.byType(MarkdownView)).width, epsilon: 0.001));
    expect(streamedSize.height, moreOrLessEquals(tester.getSize(find.byType(MarkdownView)).height, epsilon: 0.001));
    expect(streamedTableWidths, [
      for (final table in tester.findWidgetsOfType<Table>()) tester.getSize(find.byWidget(table)).width,
    ]);
    expect(streamedPlainSelection, freshSelected?.plainText);
  });

  testWidgets('尾端串流出現 [ref]: https://... 參考連結定義時自動退回全量解析並回溯生效首段連結', (tester) async {
    await phone(tester);
    final links = <String>[];
    final stream = ValueNotifier<String>('');
    addTearDown(stream.dispose);

    await tester.pumpWidget(wrap(_host(stream, codeBlockTools: false, onLink: links.add), Brightness.light));

    final body = StringBuffer()
      ..writeln('首段引用尚未抵达的参考链接：请参阅 [核心协议][proto] 与 [部署手册]。')
      ..writeln();
    for (var i = 1; i <= 8; i++) {
      body
        ..writeln('## 中间章节 $i')
        ..writeln()
        ..writeln('这是第 $i 节的常规说明文字，用于推进前缀块快取冻结。')
        ..writeln();
    }

    // 定義尚未抵達前：前綴快取正常啟用，首段的 `[核心协议][proto]` 仍為純文字。
    stream.value = body.toString();
    await tester.pump();
    expect(debugMarkdownPrefixBlockCount(tester.element(find.byType(MarkdownView))), greaterThanOrEqualTo(10));
    expect(_recognizerContaining(tester, '核心协议'), isNull);
    expect(_recognizerContaining(tester, '部署手册'), isNull);

    // 尾端串流補上參考連結定義：應自動清除前綴快取、回溯把首段轉為可點擊連結，並與全量解析一致。
    final withRefs = '$body\n[proto]: https://example.com/protocol\n[部署手册]: https://example.com/deploy\n';
    stream.value = withRefs;
    await tester.pump();

    expect(debugMarkdownPrefixBlockCount(tester.element(find.byType(MarkdownView))), 0);
    final protoRec = _recognizerContaining(tester, '核心协议');
    final deployRec = _recognizerContaining(tester, '部署手册');
    expect(protoRec, isNotNull);
    expect(deployRec, isNotNull);
    protoRec!.onTap!();
    deployRec!.onTap!();
    expect(links, ['https://example.com/protocol', 'https://example.com/deploy']);

    final streamedTexts = _collectRichTexts(tester);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();

    final fresh = ValueNotifier<String>(withRefs);
    addTearDown(fresh.dispose);
    await tester.pumpWidget(wrap(_host(fresh, codeBlockTools: false, onLink: (_) {}), Brightness.light));
    await tester.pump();
    expect(streamedTexts, _collectRichTexts(tester));
  });
}

extension on WidgetTester {
  Iterable<T> findWidgetsOfType<T extends Widget>() => widgetList<T>(find.byType(T));
}
