// 「代码高亮」的配色：上色的分類換成主題的顏色（web/src/styles.css 的 --hl-*：程式碼區塊在各主題裡都是深色底，淺色、
// 深色同一組亮色）。註解斜體、`.hljs-strong` 600。只設顏色、粗細、斜體；字型、字級、行高由外面的程式碼區塊給。
import 'package:flutter/widgets.dart';

import '../../theme/theme.dart';
import 'highlight.dart';

/// 一個分類的顏色（`--hl-*`）。
Color hlColor(HlKind kind, TapColors c) => switch (kind) {
  HlKind.keyword => c.hlKeyword,
  HlKind.string => c.hlString,
  HlKind.number => c.hlNumber,
  HlKind.comment => c.hlComment,
  HlKind.function => c.hlFunction,
  HlKind.type => c.hlType,
  HlKind.attr => c.hlAttr,
  HlKind.meta => c.hlMeta,
  HlKind.addition => c.hlAdd,
  HlKind.deletion => c.hlDel,
};

/// 等寬字是可變字型：加粗要另外指定 wght（見 TapText.mono）。
const _bold = [FontVariation('wght', 600)];

/// 上好色的幾段字畫成 TextSpan（外層的字色是程式碼原本的 code-fg）。
TextSpan spansOf(List<HlRun> runs, TapColors c) => TextSpan(
  children: [
    for (final run in runs)
      TextSpan(
        text: run.text,
        style: run.kind == null && !run.italic && !run.bold
            ? null
            : TextStyle(
                color: run.kind == null ? null : hlColor(run.kind!, c),
                fontStyle: run.italic ? FontStyle.italic : null,
                fontWeight: run.bold ? FontWeight.w600 : null,
                fontVariations: run.bold ? _bold : null,
              ),
      ),
  ],
);

/// 「代码高亮」插件交給 Markdown 與檔案預覽的上色（網頁端插件的 highlight）：認不得的語言、太大時是 null。
TextSpan? highlightCode(String code, String language, TapColors colors, {int? limit}) {
  final runs = highlightRuns(code, language, limit ?? highlightLimit);
  return runs == null ? null : spansOf(runs, colors);
}

/// 跟 [highlightCode] 一樣，大的檔案在另一個 isolate 算（檔案預覽）。
Future<TextSpan?> highlightCodeLater(String code, String language, TapColors colors, {int? limit}) async {
  final runs = await highlightRunsLater(code, language, limit ?? previewHighlightLimit);
  return runs == null ? null : spansOf(runs, colors);
}
