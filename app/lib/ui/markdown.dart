// CLI 的回覆（Markdown）照網頁端手機版的樣子畫出來。對應網頁端：
// - web/src/markdown.ts：markdown-it 的設定。不收原始 HTML（照字顯示）、只把帶協定的網址變成連結（`README.md`、
//   `main.rs` 這類檔名不會）、file:// 連結照樣畫、markdown-it-cjk-friendly（「**原因：**接着」這種以全形標點結尾、
//   後面直接接字的粗體照樣算數）。這裡用 package:markdown 解析，它跟 markdown-it 不一樣的地方在「解析」那一段補齊。
// - web/src/Conversation.tsx 的 previewPath、markFiles、fileTarget、Markdown：整段是檔案路徑的行內程式碼畫成可以點的
//   檔案小膠囊（md-file），點了預覽那個檔；沒有協定、指向檔案的連結也一樣。
// - web/src/styles.css 的 `.chat-assistant`、`.md …` 與 web/src/preview.css 的 `.md code.md-file`。數字照手機版量的
//   （app/tool/spec/measure.mjs 的 markdown 情境）；CSS 的外距合併、行內元素的內距與底色、清單的標記、表格的欄寬
//   照瀏覽器（Chrome）的算法做，排出來才會跟網頁端一樣。
// 程式碼上色（網頁端的「代码高亮」插件）之後由插件的 Dart 版經 [MarkdownView.highlight] 傳進來；數學公式、mermaid
// 這類圍欄區塊（「图表与公式」插件）先照原文畫成程式碼區塊。回覆裡的圖片先畫成網頁端拿不到圖時的樣子
// （ImageOff 圖示加說明文字）：縮圖要經伺服器拿，接上對話視圖時再做。
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:material_ui/material_ui.dart' show SelectionArea;

import '../logic/chat_find.dart';
import '../logic/md_preview.dart'
    show
        HeadingSlugger,
        PreviewHtmlImageItem,
        matchHeadingAnchor,
        parsePreviewHtmlImageBlock,
        parsePreviewInlineHtmlImage;
import '../logic/paths.dart' show fileNameOf, hasPathSeparator, isWindowsPath;
import '../logic/chart_scale.dart' show niceCeiling;
import '../logic/table_data.dart';
import '../platform/open_url.dart';
import '../theme/theme.dart';
import '../theme/theme_css.dart';
import 'charts/bar_list.dart';
import 'charts/chart_legend.dart';
import 'charts/chart_palette.dart';
import 'charts/line_chart.dart';
import 'code_tones.dart';
import 'context_menu.dart';
import 'controls.dart' show TouchHitPad;
import 'find.dart';
import 'float_portal.dart';
import 'form.dart' show cssPx;
import 'hover_reveal.dart';
import 'key_focus.dart';
import 'markdown_plugins.dart';
import 'icon.dart';
import 'menu_focus.dart' show FocusRingPainter;
import 'no_select_tap.dart';
import 'outset.dart';
import 'page_sheet.dart';
import 'quote.dart';
import 'sheet.dart';
import 'theme_part.dart';
import 'title_tip.dart';
import 'ui_scale.dart';
import 'view_prefs.dart';

export 'markdown_plugins.dart' show CodeHighlighter, MathBuilder, BlockBuilder;

part 'markdown_table.dart';

/// 回覆裡的 Markdown 圖片（`![說明](路徑)`）畫成什麼：[src] 是寫的路徑或網址，[alt] 是說明文字，[missing] 是讀不到時
/// 的樣子（網頁端的 .md-image-missing），讀不到時改畫它。對應網頁端 Conversation.tsx 的 MarkdownImage。
/// 傳回 null 時那張圖整個拿掉、不留位置（「复制为图片」不畫的圖，網頁端 chatImage.ts 的 markdownHtml）。
typedef MarkdownImageBuilder = Widget? Function(String src, String alt, Widget missing);

/// 檔案預覽 Markdown 圖片建構參數：包含深淺色 `<picture>` 來源、HTML `width`、以及是否包在連結內（點擊照連結走）。
typedef MarkdownImageRequest = ({
  String src,
  String? darkSrc,
  String? lightSrc,
  String alt,
  double? widthPx,
  double? widthFraction,
  bool inLink,
  VoidCallback? onLinkTap,
  Widget missing,
});

typedef MarkdownRichImageBuilder = Widget? Function(MarkdownImageRequest request);

/// 檔案預覽 Markdown 的標題錨點控制柄：記錄 GitHub slug 對應的標題鍵，供 `#標題` 與跨檔 `#標題` 捲動定位。
class MarkdownAnchorController {
  final _keys = <String, GlobalKey>{};

  void _reset() => _keys.clear();

  /// 清空目前記錄的標題錨點（切換檔案或釋放時呼叫）。
  void clear() => _keys.clear();

  GlobalKey _register(String slug) => _keys.putIfAbsent(slug, () => GlobalKey(debugLabel: 'md-anchor-$slug'));

  /// 捲動到符合 [rawAnchor]（GitHub 規則）的標題；找到並觸發捲動時傳回 true。
  bool scrollTo(String rawAnchor, {bool animate = true}) {
    final matched = matchHeadingAnchor(rawAnchor, _keys.keys);
    if (matched == null) return false;
    final ctx = _keys[matched]?.currentContext;
    if (ctx == null) return false;
    Scrollable.ensureVisible(
      ctx,
      alignment: 0.06,
      duration: animate ? const Duration(milliseconds: 220) : Duration.zero,
      curve: tapEase,
    );
    return true;
  }

  /// 目前文件是否含有對應 [rawAnchor] 的標題。
  bool hasAnchor(String rawAnchor) => matchHeadingAnchor(rawAnchor, _keys.keys) != null;
}

/// 對話過程的預覽上限。展開狀態由時間軸保管，捲出畫面再回來不會重設。
/// [fade] 為收起狀態下末行右側漸層淡出並疊放「展开」按鈕的背景色；未指定時按鈕排在下方。
typedef MarkdownExcerpt = ({int characters, int lines, bool open, bool wrap, Widget toggle, Color? fade});

/// 標記目前圍欄／數學區塊是否位於尚未閉合的圍欄內、該則回覆是否仍在串流輸出（沿用 [MarkdownTableScope.streaming]）、
/// 是否啟用互動工具列（對話模式啟用，靜態分享圖關閉），以及在該段 Markdown 中的圍欄序號。
class BlockFenceScope extends InheritedWidget {
  const BlockFenceScope({
    super.key,
    this.unclosed = false,
    this.streaming = false,
    this.tools = false,
    this.index = 0,
    required super.child,
  });

  final bool unclosed;
  final bool streaming;
  final bool tools;
  final int index;

  static bool unclosedOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<BlockFenceScope>()?.unclosed ?? false;

  static bool streamingOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<BlockFenceScope>()?.streaming ?? false;

  static bool toolsOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<BlockFenceScope>()?.tools ?? false;

  static int indexOf(BuildContext context) => context.dependOnInheritedWidgetOfExactType<BlockFenceScope>()?.index ?? 0;

  @override
  bool updateShouldNotify(BlockFenceScope old) =>
      old.unclosed != unclosed || old.streaming != streaming || old.tools != tools || old.index != index;
}

/// 一則回覆的 Markdown（網頁端的 `.chat-assistant .md`）。外層包 SelectionArea 時可以長按選字、拷貝：段落與清單項
/// 之間接上換行、表格的格子之間接上 tab。
class MarkdownView extends StatefulWidget {
  const MarkdownView(
    this.text, {
    super.key,
    this.onFile,
    this.onFileAt,
    this.onLink,
    this.fontSize,
    this.face,
    this.lineHeight = 1.6,
    this.compact = false,
    this.compactHeadings = false,
    this.color,
    this.highlight,
    this.image,
    this.richImage,
    this.richPreview = false,
    this.blockImages,
    this.anchors,
    this.excerpt,
    this.live = true,
    this.codeBlockTools = false,
    this.horizontalScrollCodeBlocks = false,
    this.codeOutset = 0,
    this.shrinkWrap = false,
  });

  /// 回覆的原文。
  final String text;

  /// 點了檔案：整段是可預覽路徑的行內程式碼（檔案小膠囊），或沒有協定、指向檔案的連結（含 file://）。傳去掉行號的
  /// 路徑（網頁端的 previewPath）。與 [onFileAt] 皆為 null 時行內程式碼不畫成小膠囊（網頁端沒有 onPreview 時也不標）。
  final ValueChanged<String>? onFile;

  /// 點了檔案且保留路徑尾端行號（如 `foo.dart:65`、`foo.dart#L10-L20`）：優先於 [onFile] 呼叫。
  final void Function(String path, int? line, int? endLine)? onFileAt;

  /// 點了一般的連結（有協定的網址），傳 href。是 null 時交給系統打開（網頁端的 `target="_blank"`，見
  /// platform/open_url.dart）。
  final ValueChanged<String>? onLink;

  /// 正文的字級（網頁端的 `--chat-text`）。標題、行內程式碼、程式碼區塊、表格照它的比例。不給時照外層的 [ChatText]
  /// （對話視圖照設定的「对话字号」；外面沒有時是 14），字體也照它（選了等寬的字體時正文用等寬字）。
  final double? fontSize;
  final TapFace? face;

  /// 正文的行高倍數（`.chat-assistant` 是 1.6；「复制为图片」的過程與計畫不在 `.chat-assistant` 裡，是 1.5）。
  final double lineHeight;

  /// 思考等次要內容使用較緊湊的段落與清單間距，保留原有字級與 Markdown 結構。
  final bool compact;

  /// 在右側詳情欄等窄欄中使用較克制的標題字級比例，避免一、二級標題過大喧賓奪主。
  final bool compactHeadings;

  /// 正文的字色；不給是 fg（「复制为图片」的過程是 fg-2）。
  final Color? color;

  /// 程式碼上色；是 null 時照接上的插件（[markdownPlugins]），沒有插件時程式碼照 code-fg 畫（網頁端沒開「代码高亮」
  /// 插件時的樣子）。
  final CodeHighlighter? highlight;

  /// 圖片；是 null 時一律畫成讀不到的樣子。換了回呼不重畫（畫好的圖沿用）。
  final MarkdownImageBuilder? image;

  /// 檔案預覽使用的圖片建構器（帶 HTML 寬度、深淺色 `<picture>` 與外層連結回呼）。
  final MarkdownRichImageBuilder? richImage;

  /// 開啟檔案預覽增強：支援常見 HTML 圖片與置中區塊、圖片連結優先走連結、原始 href 交由 [onLink] 統一解析。
  /// 對話模式維持 false，不改既有畫法。
  final bool richPreview;

  /// 是否將段落與清單中的圖片與文字分行（同段相鄰圖片並排換行；預設在非檔案預覽模式啟用，檔案預覽維持行內以保留 README 徽章與文字並排）。
  final bool? blockImages;

  /// 標題錨點控制柄（供檔案預覽 `#標題` 跳轉）。
  final MarkdownAnchorController? anchors;
  final MarkdownExcerpt? excerpt;

  /// 照「图表与公式」插件畫公式與圖表（網頁端 renderMarkdown 的 `live`）。是 false 時公式照原文、圖表照程式碼區塊（審批卡片
  /// 的計畫與子代理的指示：網頁端直接放進畫好的 HTML，不再加強）；程式碼上色照舊。
  final bool live;

  /// 在圍欄程式碼區塊頂部顯示語言標籤與快捷複製按鈕，並在左側繪製精準對齊折行的行號（對話模式頁面啟用）。
  final bool codeBlockTools;

  /// 未啟用 [codeBlockTools] 時，讓圍欄程式碼區塊在自身框內左右捲動而不折行或撐寬外層欄位。
  final bool horizontalScrollCodeBlocks;

  /// 程式碼區塊往左右各多伸出多少，左右內距也換成它：裡面的字跟正文同一條左緣。只有對話正文給（電腦 16），氣泡、卡片與
  /// 清單裡的 Markdown 外面有框，伸出去會壓到框線。
  final double codeOutset;

  /// 頂層區塊改用靠左對齊而非撐滿寬度，讓短文字氣泡（例如團隊頁的你的訊息）自然貼合內容寬度。
  final bool shrinkWrap;

  @override
  State<MarkdownView> createState() => _MarkdownViewState();
}

/// 回傳目前 [MarkdownView] 已凍結快取的前綴頂層區塊數（僅供測試驗證串流增量快取與參考定義回退）。
@visibleForTesting
int debugMarkdownPrefixBlockCount(Element element) => element is StatefulElement && element.state is _MarkdownViewState
    ? (element.state as _MarkdownViewState)._prefixBlocks.length
    : 0;

class _MarkdownViewState extends State<MarkdownView> {
  String? _source;
  bool? _sourceMath;
  bool? _sourceHtmlImages;
  var _lastUnclosedFence = false;
  List<md.Node> _nodes = const [];
  List<md.Node>? _preview;
  (int, int, bool)? _previewLimits;
  Widget? _built;
  Object? _builtFor;
  var _recognizers = <GestureRecognizer>[];

  // 串流增量前綴快取：將已完成且與後文無語法耦合的前段頂層區塊凍結，僅解析與建置末尾至少最後兩個頂層區塊，
  // 使長篇串流回覆每幀更新維持 O(1)，並保留前段已掛載區塊的元件實例、選取節點與點擊手勢辨識器。
  var _prefixText = '';
  bool? _prefixMath;
  final _prefixNodes = <md.Node>[];
  Object? _prefixStyleKey;
  // tables 是畫完這一塊時總共數過幾張表格（後面的表格接著編號，見 [_Builder.tableIndex]）。
  final _prefixBlocks = <({md.Node node, _Block? block, List<GestureRecognizer> recognizers, int tables})>[];

  @override
  void initState() {
    super.initState();
    // 插件換了畫法（開關「代码高亮」「图表与公式」）：照新的畫法重畫（網頁端的 useMarkdownVersion）。
    markdownPlugins.addListener(_pluginsChanged);
  }

  void _pluginsChanged() {
    if (mounted) setState(() {});
  }

  void _disposeAfterFrame(List<GestureRecognizer> retired) {
    if (retired.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final recognizer in retired) {
        recognizer.dispose();
      }
    });
  }

  void _clearPrefixBlocks({required bool immediate}) {
    if (_prefixBlocks.isEmpty) {
      _prefixStyleKey = null;
      return;
    }
    if (immediate) {
      for (final entry in _prefixBlocks) {
        for (final recognizer in entry.recognizers) {
          recognizer.dispose();
        }
      }
      _prefixBlocks.clear();
      _prefixStyleKey = null;
      return;
    }
    final retired = <GestureRecognizer>[for (final entry in _prefixBlocks) ...entry.recognizers];
    _prefixBlocks.clear();
    _prefixStyleKey = null;
    _disposeAfterFrame(retired);
  }

  void _clearPrefixAst({required bool immediate}) {
    _prefixText = '';
    _prefixMath = null;
    _prefixNodes.clear();
    _clearPrefixBlocks(immediate: immediate);
  }

  @override
  void dispose() {
    markdownPlugins.removeListener(_pluginsChanged);
    _clearPrefixBlocks(immediate: true);
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    _recognizers = [];
    super.dispose();
  }

  bool get _hasFileHandler => widget.onFile != null || widget.onFileAt != null;

  // 點擊時才讀現在的回呼：換了回呼不必重畫整則回覆。
  void _openFile(String path, int? line, int? endLine) {
    final onFileAt = widget.onFileAt;
    if (onFileAt != null) {
      onFileAt(path, line, endLine);
      return;
    }
    widget.onFile?.call(path);
  }

  void _openLink(String href) {
    final onLink = widget.onLink;
    if (onLink != null) return onLink(href);
    openUrl(context, href);
  }

  Widget? _image(String src, String alt, Widget missing) {
    final image = widget.image;
    return image == null ? missing : image(src, alt, missing);
  }

  Widget? _richImage(MarkdownImageRequest request) {
    final builder = widget.richImage;
    return builder == null ? request.missing : builder(request);
  }

  // 主題的掛勾樣式（`[data-part="markdown"]` 與裡面的標籤，`[data-part="code-block"]`）：正文照它畫，裡面的標籤由 _Builder
  // 照 PartScope.resolve 算。
  @override
  Widget build(BuildContext context) => ThemePart(part: 'markdown', effects: false, builder: _build);

  Widget _build(BuildContext context, PartStyle part) {
    final colors = TapTheme.colorsOf(context);
    // 對話內搜尋：照關鍵字標示符合處；目前這一處在這一段裡時標成實心。
    final search = ChatFindScope.of(context);
    final block = FindBlockScope.of(context);
    final find = search == null || block == null || search.query.isEmpty
        ? null
        : (query: search.query, current: search.block == block ? search.nth : null, target: search.target);
    final size = widget.fontSize ?? ChatText.sizeOf(context);
    final face = widget.face ?? ChatText.faceOf(context);
    // 程式碼區塊的字級（`.md pre` 的 `calc(var(--chat-text, 14px) * 0.84)`）：對話裡（外層有 [ChatText]）照對話字號；其他
    // 地方（右側欄的 Markdown 預覽、派工的回覆…）是固定的 14 像素，跟正文的字級無關。固定的 CSS 像素在滑鼠操作時乘
    // desktopPx（程式碼區塊的內距、框線、圓角也是）。
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final code = (context.dependOnInheritedWidgetOfExactType<ChatText>()?.size ?? 14 * px) * 0.84;
    final plugins = markdownPlugins.value;
    final highlight = widget.highlight ?? plugins.highlight;
    final math = widget.live ? plugins.math : null;
    final useMath = math != null;
    final blocks = widget.live ? plugins.blocks : const <String, BlockBuilder>{};
    final blockSearchText = widget.live ? plugins.blockSearchText : const <String, String Function(String)>{};
    final theme = TapTheme.of(context);
    final dark = theme.dark;
    final excerpt = widget.excerpt;
    final useBlockImages = widget.blockImages ?? !widget.richPreview;
    // 表格的排序、圖表、複製與整頁：只有外面給了 [MarkdownTableScope] 的地方（對話的回覆、檔案預覽）才有。
    final tables = excerpt == null ? MarkdownTableScope.of(context) : null;
    final canIncremental =
        excerpt == null &&
        find == null &&
        widget.anchors == null &&
        !widget.richPreview &&
        !_hasReferenceDefinitions(widget.text);

    final prefixStyleKey = (
      colors,
      size,
      face,
      widget.lineHeight,
      widget.compact,
      widget.compactHeadings,
      widget.color,
      highlight,
      math,
      blocks,
      dark,
      _hasFileHandler,
      widget.image != null,
      widget.richImage != null,
      widget.richPreview,
      useBlockImages,
      widget.codeBlockTools,
      widget.horizontalScrollCodeBlocks,
      widget.codeOutset,
      widget.shrinkWrap,
      TapText.code,
      code,
      px,
      themePartsOf(theme.look),
      theme.look == null ? null : MediaQuery.sizeOf(context),
      Object.hashAll(PartScope.chainOf(context)),
      PartScope.protectedOf(context),
      part,
      (tables?.memory, tables?.block),
    );

    _Builder makeBuilder({
      required bool unclosedFence,
      required List<GestureRecognizer> recognizers,
      required ({String query, int? current, FindTarget? target})? activeFind,
      int tableIndex = 0,
      int fenceIndex = 0,
      bool tail = true,
    }) => _Builder(
      colors: colors,
      size: size,
      codeSize: code,
      px: px,
      face: face,
      height: widget.lineHeight,
      compact: widget.compact,
      compactHeadings: widget.compactHeadings,
      color: widget.color,
      highlight: highlight,
      formula: math,
      blocks: blocks,
      blockSearchText: blockSearchText,
      dark: dark,
      codeBlockTools: widget.codeBlockTools,
      horizontalScrollCodeBlocks: widget.horizontalScrollCodeBlocks,
      codeOutset: widget.codeOutset,
      shrinkWrap: widget.shrinkWrap,
      unclosedFence: unclosedFence,
      initialFenceIndex: fenceIndex,
      files: _hasFileHandler,
      onFile: _openFile,
      onLink: _openLink,
      image: widget.image == null ? null : _image,
      richImage: widget.richImage == null ? null : _richImage,
      richPreview: widget.richPreview,
      blockImages: useBlockImages,
      anchors: widget.anchors,
      recognizers: recognizers,
      find: activeFind,
      theme: (nodes) => PartScope.resolve(context, nodes),
      root: part,
      context: context,
      tables: tables,
      tableIndex: tableIndex,
      streaming: tail && (tables?.streaming ?? false),
    );

    if (canIncremental) {
      if (_source != widget.text || _sourceMath != useMath || _sourceHtmlImages != false) {
        if (_prefixMath != useMath || !widget.text.startsWith(_prefixText)) {
          _clearPrefixAst(immediate: false);
          _prefixMath = useMath;
        }
        final splits = _findSafeBlockSplits(widget.text, from: _prefixText.length, math: useMath);
        var fallbackFull = false;
        if (splits.length >= 2) {
          final newPrefixEnd = splits[splits.length - 2];
          final deltaText = widget.text.substring(_prefixText.length, newPrefixEnd);
          final deltaNodes = parseMarkdown(deltaText, math: useMath, htmlImages: false);
          if (deltaNodes.every((n) => n is md.Element && _Builder._blockTags.contains(n.tag))) {
            _prefixNodes.addAll(deltaNodes);
            _prefixText = widget.text.substring(0, newPrefixEnd);
          } else {
            fallbackFull = true;
          }
        }
        if (fallbackFull) {
          _clearPrefixAst(immediate: false);
          _nodes = parseMarkdown(widget.text, math: useMath, htmlImages: false);
          _lastUnclosedFence = _hasUnclosedFence(widget.text);
        } else {
          final tailText = widget.text.substring(_prefixText.length);
          final tailNodes = parseMarkdown(tailText, math: useMath, htmlImages: false);
          _lastUnclosedFence = _hasUnclosedFence(tailText);
          _nodes = _prefixNodes.isEmpty ? tailNodes : [..._prefixNodes, ...tailNodes];
        }
        _source = widget.text;
        _sourceMath = useMath;
        _sourceHtmlImages = false;
        _preview = null;
        _previewLimits = null;
      }
      final unclosedFence = _lastUnclosedFence;
      final key = (null, null, widget.text, null, unclosedFence, null, prefixStyleKey, tables?.streaming);
      if (_built == null || key != _builtFor) {
        if (_prefixStyleKey != prefixStyleKey ||
            _prefixBlocks.length > _prefixNodes.length ||
            (_prefixBlocks.isNotEmpty && !identical(_prefixBlocks.last.node, _prefixNodes[_prefixBlocks.length - 1]))) {
          _clearPrefixBlocks(immediate: false);
          _prefixStyleKey = prefixStyleKey;
        }
        for (var i = _prefixBlocks.length; i < _prefixNodes.length; i++) {
          final node = _prefixNodes[i];
          final blockRecognizers = <GestureRecognizer>[];
          final builder = makeBuilder(
            unclosedFence: false,
            recognizers: blockRecognizers,
            activeFind: null,
            tableIndex: _prefixBlocks.lastOrNull?.tables ?? 0,
            fenceIndex: _countPreElements(_prefixNodes.take(i)),
            tail: false,
          );
          final builtBlock = builder.buildTopNode(node, builder.rootStyle);
          _prefixBlocks.add((node: node, block: builtBlock, recognizers: blockRecognizers, tables: builder.tableIndex));
        }
        final oldTail = _recognizers;
        _recognizers = [];
        final tailSlice = _prefixNodes.isEmpty ? _nodes : _nodes.sublist(_prefixNodes.length);
        final tailBuilder = makeBuilder(
          unclosedFence: unclosedFence,
          recognizers: _recognizers,
          activeFind: null,
          tableIndex: _prefixBlocks.lastOrNull?.tables ?? 0,
          fenceIndex: _countPreElements(_prefixNodes),
        );
        final tailBlocks = tailBuilder.buildTopNodes(tailSlice);
        final allBlocks = <_Block>[for (final entry in _prefixBlocks) ?entry.block, ...tailBlocks];
        _built = _Builder.assembleTopBlocks(allBlocks, shrinkWrap: widget.shrinkWrap);
        _builtFor = key;
        _disposeAfterFrame(oldTail);
      }
      return _built!;
    }

    if (_prefixText.isNotEmpty || _prefixNodes.isNotEmpty || _prefixBlocks.isNotEmpty) {
      final hadFrozenText = _prefixText.isNotEmpty;
      _clearPrefixAst(immediate: false);
      if (hadFrozenText) _source = null;
    }
    if (_source != widget.text || _sourceMath != useMath || _sourceHtmlImages != widget.richPreview) {
      _source = widget.text;
      _sourceMath = useMath;
      _sourceHtmlImages = widget.richPreview;
      _nodes = parseMarkdown(widget.text, math: useMath, htmlImages: widget.richPreview);
      _lastUnclosedFence = _hasUnclosedFence(widget.text);
      _preview = null;
      _previewLimits = null;
    }
    if (excerpt == null) {
      _preview = null;
      _previewLimits = null;
    } else if (_previewLimits != (excerpt.characters, excerpt.lines, excerpt.wrap)) {
      _previewLimits = (excerpt.characters, excerpt.lines, excerpt.wrap);
      // 啟用畫面行數折疊（wrap）時，AST 截斷只作為超大文本的效能安全上限，避免把寬螢幕上只有兩三行的
      // 多段文字或短清單提前切斷；真正的折疊條件交由 _RenderExcerptBounds 依實際排版行數判斷。
      final maxBlocks = excerpt.wrap ? (excerpt.lines + 8 > 24 ? excerpt.lines + 8 : 24) : excerpt.lines;
      _preview = _MarkdownPreview(excerpt.characters, maxBlocks, codePoints: excerpt.wrap).cut(_nodes);
    }
    final hasMore = excerpt != null && _preview != null;
    final shortened = hasMore && !excerpt.open;
    final unclosedFence = !shortened && _lastUnclosedFence;
    // 回覆很長、對話又常常重畫：內容、配色、字級沒變時沿用畫好的元件樹，不重新解析、不重建。
    final key = (
      find?.query,
      find?.current,
      widget.text,
      shortened ? _preview : null,
      unclosedFence,
      widget.anchors,
      prefixStyleKey,
      tables?.streaming,
    );
    if (_built == null || key != _builtFor) {
      final old = _recognizers;
      _recognizers = [];
      // 預覽尾端的省略號不算搜尋結果。命中時由時間軸打開全文。
      _built = makeBuilder(
        unclosedFence: unclosedFence,
        recognizers: _recognizers,
        activeFind: shortened ? null : find,
      ).build(shortened ? _preview! : _nodes);
      _builtFor = key;
      // 舊的元件樹這一格還掛著它們：畫完這一格再收掉。
      _disposeAfterFrame(old);
    }
    if (excerpt != null && excerpt.wrap) {
      final lineExtent = MediaQuery.textScalerOf(context).scale(size) * widget.lineHeight;
      return _WrappedExcerpt(
        height: lineExtent * excerpt.lines,
        lineHeight: lineExtent,
        lines: excerpt.lines,
        truncated: hasMore,
        open: excerpt.open,
        fade: excerpt.fade,
        toggle: excerpt.toggle,
        child: _built!,
      );
    }
    if (!hasMore) return _built!;
    if (!excerpt.open && excerpt.fade != null) {
      return Stack(
        children: [
          _built!,
          Positioned(
            right: 0,
            bottom: 0,
            child: _InlineExpandOverlay(fade: excerpt.fade!, child: excerpt.toggle),
          ),
        ],
      );
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [_built!, excerpt.toggle]);
  }
}

class _WrappedExcerpt extends StatefulWidget {
  const _WrappedExcerpt({
    required this.height,
    required this.lineHeight,
    required this.lines,
    required this.truncated,
    required this.open,
    required this.fade,
    required this.toggle,
    required this.child,
  });

  final double height;
  final double lineHeight;
  final int lines;
  final bool truncated;
  final bool open;
  final Color? fade;
  final Widget toggle;
  final Widget child;

  @override
  State<_WrappedExcerpt> createState() => _WrappedExcerptState();
}

class _WrappedExcerptState extends State<_WrappedExcerpt> {
  var _overflow = false;

  late final _selection = _ExcerptSelection(() => _bounds.currentContext?.findRenderObject() as _RenderExcerptBounds?);
  final _bounds = GlobalKey();

  @override
  void didUpdateWidget(_WrappedExcerpt old) {
    super.didUpdateWidget(old);
    // 從展開切回收起時，若原本的選區落在即將被裁切的內容中，立即清除避免隱藏文字殘留於選取狀態。
    if (old.open && !widget.open && _selection.value.hasSelection) {
      _selection.dispatchSelectionEvent(const ClearSelectionEvent());
    }
  }

  @override
  void dispose() {
    _selection.dispose();
    super.dispose();
  }

  void _measured(bool overflow) {
    if (mounted && overflow != _overflow) setState(() => _overflow = overflow);
  }

  @override
  Widget build(BuildContext context) {
    final expandable = widget.truncated || _overflow;
    // 始終維持 Column -> Stack -> ClipRect 的固定樹結構，避免 _overflow 切換時卸載重掛 SelectionContainer。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Stack(
          children: [
            ClipRect(
              child: SelectionContainer(
                delegate: _selection,
                child: _ExcerptBounds(
                  key: _bounds,
                  height: widget.height,
                  lineHeight: widget.lineHeight,
                  lines: widget.lines,
                  open: widget.open,
                  truncated: widget.truncated,
                  measured: _measured,
                  child: widget.child,
                ),
              ),
            ),
            // 折疊時將「展开」疊在末行右下角並以背景漸層自然淡出，不額外佔用一整行高度。
            if (expandable && !widget.open && widget.fade != null)
              Positioned(
                right: 0,
                bottom: 0,
                child: _InlineExpandOverlay(fade: widget.fade!, child: widget.toggle),
              ),
          ],
        ),
        if (expandable && (widget.open || widget.fade == null)) widget.toggle,
      ],
    );
  }
}

/// 依實際排版行框高度自動收合的 Markdown 容器：
/// - 內容超過 [collapseThresholdLines] 行時預設收合至第 [visibleLines] 行底緣（不把文字切半），並透過 [onOverflowChanged]
///   通知外層顯示樸素的展開／收起操作列；未超過門檻時完整顯示且回報 `false`；
/// - 收合時以 [_ExcerptSelection] 將文字選取邊界限制在可見末行，展開後立即支援全文選取與複製。
class MarkdownCollapsibleRegion extends StatefulWidget {
  const MarkdownCollapsibleRegion({
    super.key,
    required this.open,
    required this.visibleLines,
    required this.collapseThresholdLines,
    required this.lineHeight,
    required this.onOverflowChanged,
    required this.child,
  });

  final bool open;
  final int visibleLines;
  final int collapseThresholdLines;
  final double lineHeight;
  final ValueChanged<bool> onOverflowChanged;
  final Widget child;

  @override
  State<MarkdownCollapsibleRegion> createState() => _MarkdownCollapsibleRegionState();
}

class _MarkdownCollapsibleRegionState extends State<MarkdownCollapsibleRegion> {
  final _bounds = GlobalKey();
  late final _selection = _ExcerptSelection(() => _bounds.currentContext?.findRenderObject() as _RenderExcerptBounds?);

  @override
  void didUpdateWidget(MarkdownCollapsibleRegion oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.open && !widget.open && _selection.value.hasSelection) {
      _selection.dispatchSelectionEvent(const ClearSelectionEvent());
    }
  }

  @override
  void dispose() {
    _selection.dispose();
    super.dispose();
  }

  void _measured(bool overflow) {
    if (mounted) widget.onOverflowChanged(overflow);
  }

  @override
  Widget build(BuildContext context) => ClipRect(
    child: SelectionContainer(
      delegate: _selection,
      child: _ExcerptBounds(
        key: _bounds,
        height: widget.lineHeight * widget.visibleLines,
        lineHeight: widget.lineHeight,
        lines: widget.visibleLines,
        maxLinesBeforeCollapse: widget.collapseThresholdLines,
        open: widget.open,
        truncated: false,
        measured: _measured,
        child: widget.child,
      ),
    ),
  );
}

/// 收起狀態下疊於末行尾端的「展开」按鈕外層：左側漸層淡出文字，右側以背景色承托按鈕，不另起一行。
class _InlineExpandOverlay extends StatelessWidget {
  const _InlineExpandOverlay({required this.fade, required this.child});

  final Color fade;
  final Widget child;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      gradient: LinearGradient(stops: const [0, 0.36, 1], colors: [fade.withValues(alpha: 0), fade, fade]),
    ),
    child: Padding(padding: const EdgeInsets.only(left: 26), child: child),
  );
}

// 折疊只改變外框高度，內部段落仍以完整高度排版。選取區依幾何傳遞事件，不走滑鼠命中樹；
// 因此必須在可見末行結束選取，並通知外層繼續尋找後面的文字。
class _ExcerptSelection extends StaticSelectionContainerDelegate {
  _ExcerptSelection(this.bounds);
  final _RenderExcerptBounds? Function() bounds;

  _RenderExcerptBounds? get clipped {
    final box = bounds();
    return box != null && box.hasSize && !box.open && box._overflow ? box : null;
  }

  @override
  SelectionResult handleSelectionEdgeUpdate(SelectionEdgeUpdateEvent event) {
    final box = clipped;
    if (box == null || box.globalToLocal(event.globalPosition).dy < box.size.height) {
      return super.handleSelectionEdgeUpdate(event);
    }
    final position = box.localToGlobal(box._visibleEnd!);
    super.handleSelectionEdgeUpdate(
      event.type == SelectionEventType.startEdgeUpdate
          ? SelectionEdgeUpdateEvent.forStart(globalPosition: position, granularity: event.granularity)
          : SelectionEdgeUpdateEvent.forEnd(globalPosition: position, granularity: event.granularity),
    );
    // 單詞可能跨過可見尾端；保留單詞手勢，但不能把下一行也選進來。
    if (event.granularity != TextGranularity.character) {
      super.handleSelectionEdgeUpdate(
        event.type == SelectionEventType.startEdgeUpdate
            ? SelectionEdgeUpdateEvent.forStart(globalPosition: position)
            : SelectionEdgeUpdateEvent.forEnd(globalPosition: position),
      );
    }
    return SelectionResult.next;
  }

  @override
  SelectionResult dispatchSelectionEvent(SelectionEvent event) {
    final result = super.dispatchSelectionEvent(event);
    if (event is ClearSelectionEvent) return result;
    final box = clipped;
    if (box == null) return result;
    final end = box.localToGlobal(box._visibleEnd!);
    final geometry = value;
    bool hidden(SelectionPoint? point) =>
        point != null && point.localPosition.dy - point.lineHeight / 2 >= box.size.height;
    final startHidden = hidden(geometry.startSelectionPoint);
    final endHidden = hidden(geometry.endSelectionPoint);
    if (startHidden) super.dispatchSelectionEvent(SelectionEdgeUpdateEvent.forStart(globalPosition: end));
    if (endHidden) super.dispatchSelectionEvent(SelectionEdgeUpdateEvent.forEnd(globalPosition: end));
    return startHidden || endHidden ? SelectionResult.next : result;
  }
}

class _ExcerptBounds extends SingleChildRenderObjectWidget {
  const _ExcerptBounds({
    super.key,
    required this.height,
    required this.lineHeight,
    required this.lines,
    this.maxLinesBeforeCollapse,
    required this.open,
    required this.truncated,
    required this.measured,
    required super.child,
  });

  final double height;
  final double lineHeight;
  final int lines;
  final int? maxLinesBeforeCollapse;
  final bool open;
  final bool truncated;
  final ValueChanged<bool> measured;

  @override
  _RenderExcerptBounds createRenderObject(BuildContext context) =>
      _RenderExcerptBounds(height, lineHeight, lines, maxLinesBeforeCollapse, open, truncated, measured);

  @override
  void updateRenderObject(BuildContext context, _RenderExcerptBounds renderObject) {
    renderObject.measured = measured;
    if (renderObject.height == height &&
        renderObject.lineHeight == lineHeight &&
        renderObject.open == open &&
        renderObject.lines == lines &&
        renderObject.maxLinesBeforeCollapse == maxLinesBeforeCollapse &&
        renderObject.truncated == truncated) {
      return;
    }
    renderObject.height = height;
    renderObject.lineHeight = lineHeight;
    renderObject.lines = lines;
    renderObject.maxLinesBeforeCollapse = maxLinesBeforeCollapse;
    renderObject.open = open;
    renderObject.truncated = truncated;
    renderObject.markNeedsLayout();
  }
}

class _RenderExcerptBounds extends RenderProxyBox {
  _RenderExcerptBounds(
    this.height,
    this.lineHeight,
    this.lines,
    this.maxLinesBeforeCollapse,
    this.open,
    this.truncated,
    this.measured,
  );

  double height;
  double lineHeight;
  int lines;
  int? maxLinesBeforeCollapse;
  bool open;
  bool truncated;
  ValueChanged<bool> measured;
  bool _overflow = false;

  Offset? _visibleEnd;

  static Offset _offsetToContent(RenderObject node, RenderBox content) {
    var dx = 0.0;
    var dy = 0.0;
    RenderObject? cur = node;
    while (cur != null && !identical(cur, content)) {
      final pd = cur.parentData;
      if (pd is BoxParentData) {
        dx += pd.offset.dx;
        dy += pd.offset.dy;
      }
      cur = cur.parent;
    }
    return Offset(dx, dy);
  }

  double _visibleHeight(RenderBox content) {
    _visibleEnd = null;
    if (content.size.height <= height + 1 || (open && truncated)) return content.size.height;
    final customThreshold = maxLinesBeforeCollapse;
    if (customThreshold == null) {
      // 既有對話頁 excerpt（工具結果與過程回顧）完全沿用原本的座標轉換、判斷條件與截斷位置。
      final rows = <({Rect rect, Offset end, int order})>[];
      void collectLegacy(RenderObject node) {
        if (node is! RenderParagraph) {
          node.visitChildren(collectLegacy);
          return;
        }
        final transform = node.getTransformTo(content);
        for (final box in node.getBoxesForSelection(
          TextSelection(baseOffset: 0, extentOffset: node.text.toPlainText(includeSemanticsLabels: false).length),
          boxHeightStyle: ui.BoxHeightStyle.max,
        )) {
          // 以文字邏輯結尾（RTL 在左）及行框中線定位；不使用外框右下角，避免命中下一行。
          rows.add((
            rect: MatrixUtils.transformRect(transform, box.toRect()),
            end: MatrixUtils.transformPoint(transform, Offset(box.end, (box.top + box.bottom) / 2)),
            order: rows.length,
          ));
        }
      }

      collectLegacy(content);
      rows.sort((a, b) => a.rect.top.compareTo(b.rect.top));
      var count = 0, order = -1;
      var bottom = double.negativeInfinity;
      double? clampBottom;
      Offset? clampEnd;
      for (final row in rows) {
        if (row.rect.height <= 0) continue;
        if (row.rect.center.dy >= bottom) {
          count++;
          if (count == lines + 1) {
            clampBottom = bottom.clamp(0.0, content.size.height);
            clampEnd = _visibleEnd;
          }
          // 僅超出 1 行時直接完整顯示，避免為了隱藏 1 行反而降低資訊密度；實際超出 2 行以上才折疊。
          if (count > lines + 1) {
            _visibleEnd = clampEnd;
            return clampBottom!;
          }
          order = -1;
        }
        if (count <= lines && row.order > order) {
          _visibleEnd = row.end;
          order = row.order;
        }
        bottom = math.max(bottom, row.rect.bottom);
      }
      // 若第 lines 行後接的是圖片或大型區塊（剩餘高度超過 1.5 行），仍應折疊。
      if (clampBottom != null && content.size.height - clampBottom > lineHeight * 1.5) {
        _visibleEnd = clampEnd;
        return clampBottom;
      }
      _visibleEnd = null;
      return content.size.height;
    }

    // 新規則僅在 MarkdownCollapsibleRegion（明確指定 maxLinesBeforeCollapse）時生效。
    final maxLines = customThreshold;
    final rows = <({Rect rect, Offset end, int order})>[];
    void collect(RenderObject node) {
      if (node is! RenderParagraph) {
        node.visitChildren(collect);
        return;
      }
      final off = _offsetToContent(node, content);
      for (final box in node.getBoxesForSelection(
        TextSelection(baseOffset: 0, extentOffset: node.text.toPlainText(includeSemanticsLabels: false).length),
        boxHeightStyle: ui.BoxHeightStyle.max,
      )) {
        rows.add((
          rect: box.toRect().shift(off),
          end: Offset(box.end + off.dx, (box.top + box.bottom) / 2 + off.dy),
          order: rows.length,
        ));
      }
    }

    collect(content);
    rows.sort((a, b) => a.rect.top.compareTo(b.rect.top));
    var count = 0, order = -1;
    var bottom = double.negativeInfinity;
    double? clampBottom;
    Offset? clampEnd;
    for (final row in rows) {
      if (row.rect.height <= 0) continue;
      if (row.rect.center.dy >= bottom) {
        count++;
        if (count == lines + 1) {
          final safeCut = row.rect.top >= bottom - 3.0 ? math.min(bottom, row.rect.top) : bottom;
          clampBottom = safeCut.clamp(0.0, content.size.height);
          clampEnd = _visibleEnd;
        }
        if (count > maxLines) {
          _visibleEnd = clampEnd;
          return clampBottom!;
        }
        order = -1;
      }
      if (count <= lines && row.order > order) {
        _visibleEnd = row.end;
        order = row.order;
      }
      bottom = math.max(bottom, row.rect.bottom);
    }
    if (clampBottom != null && bottom.isFinite && content.size.height - bottom > lineHeight * 1.5) {
      _visibleEnd = clampEnd;
      return clampBottom;
    }
    _visibleEnd = null;
    return content.size.height;
  }

  @override
  void performLayout() {
    final content = child!;
    content.layout(constraints.copyWith(minHeight: 0, maxHeight: double.infinity), parentUsesSize: true);
    final visible = _visibleHeight(content);
    final overflow = visible < content.size.height;
    size = constraints.constrain(Size(content.size.width, open ? content.size.height : visible));
    if (_overflow == overflow) return;
    _overflow = overflow;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (attached && _overflow == overflow) measured(overflow);
    });
  }
}

/// 在解析後截取，保留粗體、清單、行內程式碼等結構，不會把切半的 Markdown 標記當成正文。
class _MarkdownPreview {
  _MarkdownPreview(this.characters, this.lines, {required this.codePoints});

  int characters;
  int lines;
  final bool codePoints;
  int _length(String text) => codePoints ? text.runes.length : text.characters.length;
  bool omitted = false;
  static const _blockLines = {'p', 'li', 'pre', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'hr', 'mathblock'};

  List<md.Node>? cut(List<md.Node> nodes) {
    final head = _take(nodes);
    if (!omitted) return null;
    // 不額外插入獨立佔一行的「…」段落，由末行尾端漸層與「展开」承接。
    return head;
  }

  List<md.Node> _take(List<md.Node> nodes) {
    final head = <md.Node>[];
    for (final node in nodes) {
      final next = _node(node);
      if (next != null) head.add(next);
      if (omitted) break;
    }
    return head;
  }

  md.Node? _node(md.Node node) {
    if (node is md.Text) {
      if (node.text.length <= characters && !node.text.contains('\n')) {
        characters -= _length(node.text);
        return node;
      }
      var end = 0;
      for (final character in node.text.characters) {
        final newline = character == '\n' || character == '\r\n';
        final length = codePoints ? character.runes.length : 1;
        if (characters < length || (newline && lines <= 0)) {
          omitted = true;
          return end == 0 ? null : md.Text(node.text.substring(0, end));
        }
        characters -= length;
        if (newline) lines--;
        end += character.length;
      }
      return node;
    }
    if (node is! md.Element) return node;
    if (_blockLines.contains(node.tag) || node.tag == 'br') {
      if (lines <= 0) {
        omitted = true;
        return null;
      }
      lines--;
    }
    // 圖片、公式無法顯示半張；連同表格保留完整，超出預覽就留給展開後畫。
    if (const {'img', 'math', 'mathblock', 'table'}.contains(node.tag)) {
      final length = _length(node.attributes['alt'] ?? node.textContent);
      final rows = node.tag == 'table'
          ? (node.children ?? const <md.Node>[]).whereType<md.Element>().fold<int>(
              0,
              (sum, section) =>
                  sum +
                  (section.children ?? const <md.Node>[])
                      .whereType<md.Element>()
                      .where((row) => row.tag == 'tr')
                      .length,
            )
          : 0;
      if (length > characters || rows > lines) {
        omitted = true;
        return null;
      }
      characters -= length;
      lines -= rows;
      return node;
    }
    final children = node.children;
    if (children == null) return node;
    final head = _take(children);
    if (!omitted) return node;
    if (head.isEmpty) return null;
    return md.Element(node.tag, head)..attributes.addAll(node.attributes);
  }
}

// ── 檔案路徑（web/src/Conversation.tsx 的 previewPath、fileTarget）────────────────────────────────────────────

/// 伺服器能預覽的副檔名（跟網頁端的 PREVIEW_EXTENSIONS、伺服器的 preview.rs 一致）：圖片、網頁、PDF 與各種文字、程式檔。
final _previewExtensions =
    ('png jpg jpeg gif webp svg avif bmp ico html htm pdf txt text md markdown mdx rst adoc org tex '
            'log out csv tsv json jsonc json5 jsonl ndjson geojson ipynb yaml yml toml ini cfg conf config '
            'properties env xml plist css scss sass less styl js mjs cjs jsx ts mts cts tsx vue svelte astro '
            'rs go py pyi rb php java kt kts scala groovy gradle swift m mm c h cc cpp cxx hpp hh hxx cs fs '
            'fsx vb dart lua pl pm r jl ex exs erl hrl hs elm clj cljs edn ml mli nim zig sol sql graphql gql '
            'proto sh bash zsh fish ps1 psm1 bat cmd mk cmake dockerfile tf tfvars hcl nix diff patch srt vtt '
            'lock map webmanifest')
        .split(' ')
        .toSet();

/// 沒有目錄、只有檔名時也當成檔案的副檔名（網頁端的 BARE_EXTENSIONS）：`process.env`、`items.map` 這類是程式碼，
/// 不是檔案，所以只收不容易誤認的。
final _bareExtensions =
    ('png jpg jpeg gif webp svg avif bmp ico html htm pdf md mdx txt json jsonl csv log yaml yml toml '
            'xml css scss ts tsx mts cts js jsx mjs cjs rs go py rb java kt swift sh sql lock')
        .split(' ')
        .toSet();

/// 路徑結尾的行號：`:12`、`:12:3`、`:12-20`、`:L12`、`#L12`、`#L12-L20`。
final _lineSuffix = RegExp(r'(?:#L\d+(?:-L?\d+)?|:L?\d+(?:[-:]L?\d+)*)$', caseSensitive: false);
final _lineRangeDetail = RegExp(r'^(?:#L(\d+)(?:-L?(\d+))?|:L?(\d+)(?:-L?(\d+)|(?::\d+)*))$', caseSensitive: false);
final _fileScheme = RegExp(r'^file://', caseSensitive: false);
final _anyScheme = RegExp(r'^[a-z][a-z\d+.-]*:', caseSensitive: false);

/// 解析檔案路徑與尾端行號範圍（支援 `:65`、`:12:3`、`:12-20`、`:L12-L20`、`#L10`、`#L10-L20` 與 `file://` 前綴）。
({String path, int? line, int? endLine}) parsePreviewTarget(String raw) {
  final cleaned = raw
      .trim()
      .replaceFirst(RegExp(r'^file:///(?=[a-z]:[\\/])', caseSensitive: false), '')
      .replaceFirst(_fileScheme, '');
  final match = _lineSuffix.firstMatch(cleaned);
  if (match == null) return (path: cleaned, line: null, endLine: null);
  final path = cleaned.substring(0, match.start);
  final detail = _lineRangeDetail.firstMatch(match[0]!);
  if (detail == null) return (path: path, line: null, endLine: null);
  final start = int.tryParse(detail[1] ?? detail[3] ?? '');
  final end = int.tryParse(detail[2] ?? detail[4] ?? '');
  final line = start != null && start > 0 ? start : null;
  final endLine = line != null && end != null && end >= line ? end : null;
  return (path: path, line: line, endLine: endLine);
}

/// 可預覽的檔案路徑（網頁端的 previewPath）：絕對、`~/`、`file://` 或相對路徑，去掉結尾的行號。相對路徑由伺服器照
/// CLI 寫下它時的工作目錄解析。[strict]（行內程式碼）時不接受空白、只認得出副檔名的，免得把一般的程式碼當成路徑；
/// 連結本來就指向檔案，交給伺服器判斷。
String? previewPath(String text, {bool strict = true}) {
  final path = parsePreviewTarget(text).path;
  // 網址（有協定）不是本機檔案；Windows 磁碟路徑（`C:\…`、`C:/…`）不算協定。
  if (path.isEmpty ||
      path.length > 1024 ||
      path.contains('\n') ||
      path.contains('\x00') ||
      (!isWindowsPath(path) && _anyScheme.hasMatch(path))) {
    return null;
  }
  if (path.endsWith('/') || path.endsWith(r'\')) return null;
  if (!strict) return path;
  if (RegExp(r'''[\s<>"'`|*?]''').hasMatch(path)) return null;
  final name = fileNameOf(path);
  final dot = name.lastIndexOf('.');
  if (dot <= 0) return null;
  final extension = name.substring(dot + 1).toLowerCase();
  return (hasPathSeparator(path) ? _previewExtensions : _bareExtensions).contains(extension) ? path : null;
}

({String path, int? line, int? endLine})? _previewTarget(String text, {bool strict = true}) {
  final path = previewPath(text, strict: strict);
  if (path == null) return null;
  final target = parsePreviewTarget(text);
  return (path: path, line: target.line, endLine: target.endLine);
}

/// 連結指向的檔案（網頁端的 fileTarget）：file://，或沒有協定、不是 `//` 開頭也不是頁內錨點的路徑；其餘是一般網址。
({String path, int? line, int? endLine})? _linkFileTarget(String href) {
  final local = _fileScheme.hasMatch(href);
  final withoutLines = href.replaceFirst(_lineSuffix, '');
  // `README.md:12` 這種帶行號的，以及 Windows 磁碟路徑 `C:\…`／`C:/…` 不是網址協定。
  if (href.isEmpty ||
      (!local &&
          !isWindowsPath(withoutLines) &&
          RegExp(r'^(?:[a-z][a-z\d+.-]*:|//|#)', caseSensitive: false).hasMatch(withoutLines))) {
    return null;
  }
  try {
    // 查詢字串與一般的錨點去掉；`#L12` 這類行號留給 parsePreviewTarget。
    final path = href
        .replaceFirst(RegExp(r'\?[^#]*'), '')
        .replaceFirst(RegExp(r'#(?!L\d+(?:-L?\d+)?$).*$', caseSensitive: false), '');
    return _previewTarget(Uri.decodeComponent(path), strict: false);
  } on ArgumentError {
    return null;
  } on FormatException {
    return null;
  }
}

final _fenceOpenRe = RegExp(r'^[ ]{0,3}(`{3,}|~{3,})(.*)$');
final _listFenceOpenRe = RegExp(r'^[ \t]*(`{3,}|~{3,})(.*)$');
final _listMarkerAtCol0 = RegExp(r'^(?:[-*+][ \t]|[-*+]$|\d{1,9}[.)](?:[ \t]|$))');
final _listMarkerAnyIndent = RegExp(r'^[ ]{0,3}(?:[-*+][ \t]|[-*+]$|\d{1,9}[.)](?:[ \t]|$))');
final _listMarkerStripRe = RegExp(r'^[ ]{0,3}(?:[-*+]|\d{1,9}[.)])[ \t]+');
final _thematicBreakRe = RegExp(r'^[ ]{0,3}(?:(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,})$');
final _topMathOpenRe = RegExp(r'^ {0,3}(\$\$|\\\[)');
final _listMathOpenRe = RegExp(r'^[ \t]*(\$\$|\\\[)');

/// 快速偵測圍欄程式碼區塊以外是否含有 `[label]:` 參考連結定義（可能回溯改變前文 `[label]` 解析結果）。
bool _hasReferenceDefinitions(String text) {
  if (!text.contains(']:')) return false;
  String? fenceChar;
  var fenceLen = 0;
  var sawBracketInPara = false;
  var start = 0;
  while (start < text.length) {
    var end = text.indexOf('\n', start);
    if (end < 0) end = text.length;
    var lineEnd = end;
    if (lineEnd > start && text.codeUnitAt(lineEnd - 1) == 0x0D) lineEnd--;
    final line = text.substring(start, lineEnd);
    start = end + 1;

    if (fenceChar == null) {
      final match = _fenceOpenRe.firstMatch(line);
      if (match != null) {
        final marker = match[1]!;
        final info = match[2] ?? '';
        if (!(marker.startsWith('`') && info.contains('`'))) {
          fenceChar = marker[0];
          fenceLen = marker.length;
          sawBracketInPara = false;
          continue;
        }
      }
      if (line.trim().isEmpty) {
        sawBracketInPara = false;
      } else {
        if (line.contains('[')) sawBracketInPara = true;
        if (sawBracketInPara && line.contains(']:')) return true;
      }
    } else {
      final trimmed = line.replaceFirst(RegExp(r'^[ ]{0,3}'), '').trimRight();
      if (trimmed.length >= fenceLen && trimmed.codeUnits.every((c) => c == fenceChar!.codeUnitAt(0))) {
        fenceChar = null;
        fenceLen = 0;
      }
    }
  }
  return false;
}

/// 自 [from]（0 或上一次已驗證的安全切分偏移）掃描頂層區塊的安全切分位置：
/// 必須位於所有程式碼圍欄與獨立公式區塊之外，且在空行之後緊接第 0 欄非清單標記的頂層行。
List<int> _findSafeBlockSplits(String text, {required int from, required bool math}) {
  final splits = <int>[];
  var sawContent = false;
  var prevBlank = false;
  var inList = false;
  String? fenceChar;
  var fenceLen = 0;
  var fenceInList = false;
  String? mathClose;
  var mathInList = false;

  var start = from;
  while (start < text.length) {
    final lineStart = start;
    var end = text.indexOf('\n', start);
    if (end < 0) end = text.length;
    var lineEnd = end;
    if (lineEnd > start && text.codeUnitAt(lineEnd - 1) == 0x0D) lineEnd--;
    final line = text.substring(start, lineEnd);
    start = end + 1;

    if (line.trim().isEmpty) {
      prevBlank = true;
      continue;
    }

    final firstUnit = line.codeUnitAt(0);
    final atCol0 = firstUnit != 0x20 && firstUnit != 0x09;
    final col0NonList = atCol0 && !_listMarkerAtCol0.hasMatch(line);

    if (prevBlank && col0NonList) {
      if (inList) {
        inList = false;
        if (fenceInList) {
          fenceChar = null;
          fenceLen = 0;
          fenceInList = false;
        }
        if (mathInList) {
          mathClose = null;
          mathInList = false;
        }
      }
      if (sawContent && fenceChar == null && mathClose == null) {
        splits.add(lineStart);
      }
    }

    prevBlank = false;
    sawContent = true;

    if (fenceChar != null) {
      final afterIndent = fenceInList
          ? line.replaceFirst(RegExp(r'^[ \t]*'), '')
          : line.replaceFirst(RegExp(r'^[ ]{0,3}'), '');
      final trimmed = afterIndent.trimRight();
      if (trimmed.length >= fenceLen && trimmed.codeUnits.every((c) => c == fenceChar!.codeUnitAt(0))) {
        fenceChar = null;
        fenceLen = 0;
        fenceInList = false;
      }
      continue;
    }

    if (mathClose != null) {
      final stripped = line.replaceFirst(RegExp(r'^[ \t]+'), '').trimRight();
      if (stripped.endsWith(mathClose)) {
        mathClose = null;
        mathInList = false;
      }
      continue;
    }

    final isHr = _thematicBreakRe.hasMatch(line);
    var probeLine = line;
    var openedOnListMarker = false;
    if (!isHr && _listMarkerAnyIndent.hasMatch(line)) {
      inList = true;
      probeLine = line.replaceFirst(_listMarkerStripRe, '');
      openedOnListMarker = true;
    } else if (atCol0 && (isHr || line.startsWith('#'))) {
      inList = false;
    }

    final fenceMatch = (inList ? _listFenceOpenRe : _fenceOpenRe).firstMatch(probeLine);
    if (fenceMatch != null) {
      final marker = fenceMatch[1]!;
      final info = fenceMatch[2] ?? '';
      if (!(marker.startsWith('`') && info.contains('`'))) {
        if (atCol0 && !openedOnListMarker) inList = false;
        fenceChar = marker[0];
        fenceLen = marker.length;
        fenceInList = inList && (!atCol0 || openedOnListMarker);
        continue;
      }
    }

    if (math) {
      final mathMatch = (inList ? _listMathOpenRe : _topMathOpenRe).firstMatch(probeLine);
      if (mathMatch != null) {
        final stripped = probeLine.replaceFirst(RegExp(r'^[ \t]+'), '');
        final (open, close) = stripped.startsWith(r'$$') ? (r'$$', r'$$') : (r'\[', r'\]');
        final rest = stripped.substring(open.length);
        final closedSameLine = rest.trimRight().endsWith(close) && rest.trim().length > close.length;
        if (!closedSameLine) {
          if (atCol0 && !openedOnListMarker) inList = false;
          mathClose = close;
          mathInList = inList && (!atCol0 || openedOnListMarker);
          continue;
        }
      }
    }
  }
  return splits;
}

/// 判斷 Markdown 原文尾端是否仍有尚未閉合的圍欄程式碼區塊。
bool _hasUnclosedFence(String text) {
  String? fenceChar;
  var fenceLen = 0;
  for (final rawLine in text.split('\n')) {
    final line = rawLine.endsWith('\r') ? rawLine.substring(0, rawLine.length - 1) : rawLine;
    if (fenceChar == null) {
      final match = _fenceOpenRe.firstMatch(line);
      if (match == null) continue;
      final marker = match[1]!;
      final info = match[2] ?? '';
      if (marker.startsWith('`') && info.contains('`')) continue;
      fenceChar = marker[0];
      fenceLen = marker.length;
    } else {
      final trimmed = line.replaceFirst(RegExp(r'^[ ]{0,3}'), '').trimRight();
      if (trimmed.length >= fenceLen && trimmed.codeUnits.every((c) => c == fenceChar!.codeUnitAt(0))) {
        fenceChar = null;
        fenceLen = 0;
      }
    }
  }
  return fenceChar != null;
}

md.Element? _lastPreElement(List<md.Node> nodes) {
  for (var i = nodes.length - 1; i >= 0; i--) {
    final node = nodes[i];
    if (node is! md.Element) continue;
    if (node.tag == 'pre') return node;
    final nested = _lastPreElement(node.children ?? const []);
    if (nested != null) return nested;
  }
  return null;
}

/// 在最尾端、後面還沒有別的內容的那一張表格（在清單、引用裡的也算）；後面已經接著別的內容就是輸出完了。
md.Element? _tailTable(List<md.Node> nodes) {
  final last = nodes.lastOrNull;
  if (last is! md.Element) return null;
  return last.tag == 'table' ? last : _tailTable(last.children ?? const []);
}

// ── 解析：設定照 web/src/markdown.ts ─────────────────────────────────────────────────────────────────────────

/// 解析 Markdown，傳回 package:markdown 的節點樹（規則見 [_blockSyntaxes]、[_inlineSyntaxes]）。[math] 是「图表与公式」
/// 插件開著：認得 `$…$` 這類公式（[_MathBlock]、[_MathInline]），沒開時照字顯示。[htmlImages] 只在檔案預覽開啟，
/// 額外解析 `<img src alt width>`、`<picture>`、`<a href>` 與 `<p/div align>`，其餘 HTML 維持原文。
List<md.Node> parseMarkdown(String text, {bool math = false, bool htmlImages = false}) {
  final blocks = <md.BlockSyntax>[
    if (math) const _MathBlock(),
    if (htmlImages) const _HtmlImageBlockSyntax(),
    ..._blockSyntaxes,
  ];
  final inlines = <md.InlineSyntax>[
    if (math) _MathInline(),
    if (htmlImages) _HtmlImageInlineSyntax(),
    ..._inlineSyntaxes,
  ];
  return md.Document(
    blockSyntaxes: blocks,
    inlineSyntaxes: inlines,
    extensionSet: md.ExtensionSet.none,
    encodeHtml: false,
    withDefaultBlockSyntaxes: false,
  ).parse(text);
}

/// 行內的數學公式（web/src/markdown.ts 的 mathInline）：`$…$`（照 Pandoc 的規則：開頭的 $ 後面、結尾的 $ 前面不能是空白，
/// 結尾的 $ 後面不能緊接著數字，「$5 和 $10」這種金額不會被當成公式）、`$$…$$`、`\(…\)`、`\[…\]`。排在跳脫字元之前，
/// `\(` 的反斜線才不會先被吃掉。畫成 `math` 元素（`display` 是 `$$`、`\[` 那兩種）。
class _MathInline extends md.InlineSyntax {
  _MathInline() : super(r'(?!)');

  @override
  bool tryMatch(md.InlineParser parser, [int? startMatchPos]) {
    final src = parser.source;
    final pos = startMatchPos ?? parser.pos;
    String open;
    String close;
    var display = false;
    if (src.startsWith(r'\(', pos)) {
      (open, close) = (r'\(', r'\)');
    } else if (src.startsWith(r'\[', pos)) {
      (open, close, display) = (r'\[', r'\]', true);
    } else if (src.startsWith(r'$$', pos)) {
      (open, close, display) = (r'$$', r'$$', true);
    } else if (pos < src.length && src[pos] == r'$') {
      (open, close) = (r'$', r'$');
    } else {
      return false;
    }
    final from = pos + open.length;
    var end = src.indexOf(close, from);
    if (open == r'$') {
      if (from >= src.length || _space.hasMatch(src[from])) return false;
      while (end > 0 && src[end - 1] == r'\') {
        end = src.indexOf(close, end + 1);
      }
      if (end < 0 || _space.hasMatch(src[end - 1]) || (end + 1 < src.length && _digit.hasMatch(src[end + 1]))) {
        return false;
      }
    }
    if (end < 0) return false;
    final tex = src.substring(from, end);
    if (tex.trim().isEmpty || tex.length > 4000) return false;
    parser.writeText();
    parser.addNode(md.Element.text('math', tex)..attributes['display'] = display ? '1' : '');
    parser.consume(end + close.length - pos);
    return true;
  }

  static final _space = RegExp(r'\s');
  static final _digit = RegExp(r'\d');

  @override
  bool onMatch(md.InlineParser parser, Match match) => false;
}

/// 單獨成段的公式（web/src/markdown.ts 的 mathBlock）：`$$` 或 `\[` 開頭的一行，到 `$$`、`\]` 結尾的那一行（可以在同一行）；
/// 找不到結尾的照一般的段落。可以打斷段落。畫成 `mathblock` 元素。
class _MathBlock extends md.BlockSyntax {
  const _MathBlock();

  @override
  RegExp get pattern => _start;

  static final _start = RegExp(r'^ {0,3}(\$\$|\\\[)');

  /// 行的內容去掉開頭的空白（markdown-it 的 tShift）。
  static String _line(md.Line line) => line.content.replaceFirst(RegExp(r'^[ \t]+'), '');

  /// 從目前這一行起找完整的公式：內容與用掉幾行；不成立時是 null。
  static (String, int)? _scan(md.BlockParser parser) {
    final first = _line(parser.current);
    final (open, close) = first.startsWith(r'$$') ? (r'$$', r'$$') : (r'\[', r'\]');
    final rest = first.substring(open.length);
    String content;
    var used = 1;
    if (rest.trimRight().endsWith(close) && rest.trim().length > close.length) {
      final trimmed = rest.trimRight();
      content = trimmed.substring(0, trimmed.length - close.length);
    } else {
      final lines = [rest];
      var found = false;
      for (var ahead = 1; ; ahead++) {
        final line = parser.peek(ahead);
        if (line == null) break;
        final text = _line(line);
        used++;
        if (text.trimRight().endsWith(close)) {
          final trimmed = text.trimRight();
          lines.add(trimmed.substring(0, trimmed.length - close.length));
          found = true;
          break;
        }
        lines.add(text);
      }
      if (!found) return null;
      content = lines.join('\n');
    }
    if (content.trim().isEmpty) return null;
    return (content.trim(), used);
  }

  @override
  bool canParse(md.BlockParser parser) => pattern.hasMatch(parser.current.content) && _scan(parser) != null;

  @override
  md.Node? parse(md.BlockParser parser) {
    final (content, used) = _scan(parser)!;
    for (var i = 0; i < used; i++) {
      parser.advance();
    }
    return md.Element.text('mathblock', content);
  }
}

/// GFM 的表格，另外記下原文的每一行（`source`）：排序後複製 Markdown 時照抄原本的那幾行，不從排好的字拼回去。列數不到
/// [tableToolsMinRows] 的不提供複製，不記。
class _TableSyntax extends md.TableSyntax {
  const _TableSyntax();

  @override
  md.Node? parse(md.BlockParser parser) {
    final node = super.parse(parser);
    if (node is! md.Element) return node;
    final rows = (node.children ?? const []).length < 2 ? 0 : (node.children![1] as md.Element).children!.length;
    if (rows < tableToolsMinRows) return node;
    // 表頭、分隔列，加上每一筆資料各一行：退回去抄，再走回原來的位置。
    final count = rows + 2;
    parser.retreatBy(count);
    final source = [for (var i = 0; i < count; i++) parser.peek(i)!.content];
    for (var i = 0; i < count; i++) {
      parser.advance();
    }
    return node..attributes['source'] = source.join('\n');
  }
}

/// 區塊：markdown-it 預設的那幾種加 GFM 的表格；沒有原始 HTML 的區塊（html: false，照字顯示），也沒有 markdown-it
/// 不認得的待辦清單、註腳、提示框。
const _blockSyntaxes = <md.BlockSyntax>[
  md.FencedCodeBlockSyntax(),
  _TableSyntax(),
  md.EmptyBlockSyntax(),
  md.SetextHeaderSyntax(),
  md.HeaderSyntax(),
  md.CodeBlockSyntax(),
  md.BlockquoteSyntax(),
  md.HorizontalRuleSyntax(),
  md.UnorderedListSyntax(),
  md.OrderedListSyntax(),
  md.LinkReferenceDefinitionSyntax(),
  md.ParagraphSyntax(),
];

final _emphasisTags = [md.DelimiterTag('em', 1), md.DelimiterTag('strong', 2)];

/// 行內：排在 package:markdown 內建的前面，同一個位置先試這些。不收任意原始 HTML（照字顯示），僅額外識別
/// 安全的換行標籤 `<br>`／`<br/>`（常用於表格儲存格換行）；`<網址>` 的自動連結、跳脫、實體字元、行內程式碼、換行用內建的。
final _inlineSyntaxes = <md.InlineSyntax>[
  _Linkify(),
  _HtmlBreakSyntax(),
  _Delimiters(r'\*+', char: 0x2A, splitWord: true, tags: _emphasisTags),
  _Delimiters('_+', char: 0x5F, splitWord: false, tags: _emphasisTags),
  _Delimiters('~+', char: 0x7E, splitWord: true, tags: [md.DelimiterTag('del', 2)]),
  _Link(),
  _Image(),
];

/// 安全換行標籤：只匹配無屬性的 `<br>`、`<br/>`、`<br />`（不分大小寫），其餘 HTML 標籤仍維持純文字顯示。
/// 行內程式碼（`` `<br>` ``）與跳脫寫法（`\<br>`）在前端字元即由內建語法處理，不會誤判。
class _HtmlBreakSyntax extends md.InlineSyntax {
  _HtmlBreakSyntax() : super(r'<br\s*/?>', caseSensitive: false, startCharacter: 0x3C);

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    parser.addNode(md.Element.empty('br'));
    return true;
  }
}

md.Element _htmlImgElement(PreviewHtmlImageItem item) {
  final img = md.Element.empty('img')
    ..attributes['src'] = item.src
    ..attributes['alt'] = item.alt;
  if (item.darkSrc != null) img.attributes['data-dark-src'] = item.darkSrc!;
  if (item.lightSrc != null) img.attributes['data-light-src'] = item.lightSrc!;
  if (item.widthPx != null) img.attributes['data-width-px'] = '${item.widthPx}';
  if (item.widthFraction != null) img.attributes['data-width-frac'] = '${item.widthFraction}';
  if (item.href != null) {
    return md.Element('a', [img])..attributes['href'] = item.href!;
  }
  return img;
}

/// 檔案預覽專用的區塊 HTML 圖片語法：僅在整段為 `<p/div align>`、`<picture>`、`<a href>`、`<img>` 的安全圖片組合時匹配，
/// 其餘 HTML（含 `<script>`、`<details>`、純文字 `<p>`）退回原樣純文字。
class _HtmlImageBlockSyntax extends md.BlockSyntax {
  const _HtmlImageBlockSyntax();

  static final _startRe = RegExp(r'^\s*<(?:p|div|picture|a|img)\b', caseSensitive: false);

  @override
  RegExp get pattern => _startRe;

  ({int lines, bool centered, List<PreviewHtmlImageItem> items})? _scan(md.BlockParser parser) {
    final buf = StringBuffer();
    for (var ahead = 0; ahead <= 40; ahead++) {
      final lineObj = ahead == 0 ? parser.current : parser.peek(ahead);
      if (lineObj == null) break;
      final line = lineObj.content;
      if (ahead > 0 && line.trim().isEmpty) break;
      if (ahead > 0) buf.write('\n');
      buf.write(line);
      final parsed = parsePreviewHtmlImageBlock(buf.toString());
      if (parsed != null) {
        return (lines: ahead + 1, centered: parsed.centered, items: parsed.items);
      }
    }
    return null;
  }

  @override
  bool canParse(md.BlockParser parser) => _startRe.hasMatch(parser.current.content) && _scan(parser) != null;

  @override
  md.Node? parse(md.BlockParser parser) {
    final found = _scan(parser);
    if (found == null) return null;
    for (var i = 0; i < found.lines; i++) {
      parser.advance();
    }
    return md.Element('htmlimgblock', [for (final item in found.items) _htmlImgElement(item)])
      ..attributes['align'] = found.centered ? 'center' : 'left';
  }
}

/// 檔案預覽專用的行內 HTML 圖片語法：辨識段落內嵌的 `<img>`、`<picture>` 與 `<a href><img></a>`。
class _HtmlImageInlineSyntax extends md.InlineSyntax {
  _HtmlImageInlineSyntax() : super(r'(?!)');

  @override
  bool onMatch(md.InlineParser parser, Match match) => false;

  @override
  bool tryMatch(md.InlineParser parser, [int? startMatchPos]) {
    final pos = startMatchPos ?? parser.pos;
    final parsed = parsePreviewInlineHtmlImage(parser.source, pos);
    if (parsed == null) return false;
    parser.writeText();
    parser.addNode(_htmlImgElement(parsed.item));
    parser.consume(parsed.consumed);
    return true;
  }
}

/// 粗體、斜體（* 與 _）與刪除線（~~）的分隔符號。能不能開頭、結尾照 markdown-it-cjk-friendly 的 scanDelims 算
/// （[_flanking]）；刪除線照 markdown-it 只認兩個以上的 ~，單一個 ~ 照字顯示。
class _Delimiters extends md.DelimiterSyntax {
  _Delimiters(super.pattern, {required int char, required this.splitWord, required super.tags})
    : super(requiresDelimiterRun: true, startCharacter: char, allowIntraWord: splitWord);

  /// markdown-it 的 canSplitWord：* 與 ~ 可以在字中間，_ 不行。
  final bool splitWord;

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    final length = match[0]!.length;
    final start = parser.pos;
    final char = parser.charAt(start);
    if (char == 0x7E && length < 2) {
      // 跟 DelimiterSyntax 遇到不成立的分隔符號一樣：往前走、字留給一般文字。
      parser.advanceBy(length);
      return false;
    }
    final node = md.Text(parser.source.substring(start, start + length));
    final (open, close) = _flanking(parser.source, start, start + length, splitWord: splitWord);
    parser.pushDelimiter(
      _Run(node, char: char, syntax: this, tags: tags!, canOpen: open, canClose: close, allowIntraWord: allowIntraWord),
    );
    parser.addNode(node);
    return true;
  }
}

/// 自己算好能不能開頭、結尾的分隔符號。package:markdown 配對時只認 DelimiterRun（建構式是私有的），所以實作它的介面。
class _Run implements md.DelimiterRun {
  _Run(
    this.node, {
    required this.char,
    required this.syntax,
    required this.tags,
    required this.canOpen,
    required this.canClose,
    required this.allowIntraWord,
  });

  @override
  md.Text node;

  @override
  final int char;

  @override
  final md.DelimiterSyntax syntax;

  @override
  final List<md.DelimiterTag> tags;

  @override
  final bool canOpen;

  @override
  final bool canClose;

  @override
  final bool allowIntraWord;

  @override
  bool isActive = true;

  @override
  int get length => node.text.length;
}

/// markdown-it-cjk-friendly 3 的 scanDelims：分隔符號前後是空白時照 CommonMark；都不是空白時，能 split word 的
/// （* 與 ~）只要前後有一邊是中日韓的字就算能開頭也能結尾，所以「**原因：**接着」的第二個 ** 能結尾。
/// 標點照 markdown-it 14：Unicode 的標點（P）與符號（S）。傳回（能開頭、能結尾）。
(bool, bool) _flanking(String src, int start, int end, {required bool splitWord}) {
  final (last, lastAt) = _codePointBefore(src, start);
  var lastMain = last;
  int? twoBefore;
  // 前一個字是變體選擇符（U+FE00–FE0E）：再往前看一個字（不是空白時當成前一個字）。
  if (last >= 0xFE00 && last <= 0xFE0E) {
    twoBefore = _codePointBefore(src, lastAt).$1;
    if (!_zs.hasMatch(String.fromCharCode(twoBefore))) lastMain = twoBefore;
  }
  final next = end < src.length ? _codePointAt(src, end) : 0x20;
  final lastSpace = _isWhiteSpace(lastMain);
  final nextSpace = _isWhiteSpace(next);
  if (lastSpace || nextSpace) return (!nextSpace, !lastSpace);
  final lastPunct = _isPunct(lastMain);
  final nextPunct = _isPunct(next);
  var left = lastPunct;
  var right = nextPunct;
  if (splitWord) {
    final cjk = _nextCjk(next) || (twoBefore != null ? _twoBeforeCjk(twoBefore, last) : _beforeCjk(last));
    left = left || cjk || !nextPunct;
    right = right || cjk || !lastPunct;
  }
  return (left, right);
}

(int, int) _codePointBefore(String src, int at) {
  if (at <= 0) return (0x20, -1);
  final unit = src.codeUnitAt(at - 1);
  if (unit & 0xFC00 == 0xDC00 && at >= 2) {
    final high = src.codeUnitAt(at - 2);
    if (high & 0xFC00 == 0xD800) return (0x10000 + ((high - 0xD800) << 10) + (unit - 0xDC00), at - 2);
  }
  return (unit, at - 1);
}

int _codePointAt(String src, int at) {
  final unit = src.codeUnitAt(at);
  if (unit & 0xFC00 == 0xD800 && at + 1 < src.length) {
    final low = src.codeUnitAt(at + 1);
    if (low & 0xFC00 == 0xDC00) return 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00);
  }
  return unit;
}

/// markdown-it 的 isWhiteSpace。
bool _isWhiteSpace(int c) =>
    (c >= 0x2000 && c <= 0x200A) ||
    const {0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680, 0x202F, 0x205F, 0x3000}.contains(c);

final _punctOrSymbol = RegExp(r'^[\p{P}\p{S}]$', unicode: true);
final _zs = RegExp(r'^\p{Zs}', unicode: true);

/// markdown-it 的 isMdAsciiPunct 或 isPunctChar。ASCII 裡兩者是同一組字。
bool _isPunct(int c) {
  if (c < 0x80) {
    return (c >= 0x21 && c <= 0x2F) || (c >= 0x3A && c <= 0x40) || (c >= 0x5B && c <= 0x60) || (c >= 0x7B && c <= 0x7E);
  }
  return _punctOrSymbol.hasMatch(String.fromCharCode(c));
}

/// cjk-friendly 的 isCjkBase：東亞寬度是全形、半形的是；寬的除了繪文字都是；窄的不是；中性的只有諺文；曖昧的不確定
/// （null）。結果事先算好放在 [_cjkRanges]。
bool? _cjkBase(int c) {
  if (c < 0x1100) return false;
  return switch (_cjkLookup(c)) {
    1 => true,
    0 => null,
    _ => false,
  };
}

bool _nextCjk(int c) => _cjkBase(c) ?? false;

/// 前一個字是曖昧寬度時，表意文字變體選擇符（U+E0100–E01EF）算中日韓。
bool _beforeCjk(int c) => _cjkBase(c) ?? (c >= 0xE0100 && c <= 0xE01EF);

/// 前一個字是變體選擇符時看再前一個：加了 U+FE01 的彎引號是全形的。
bool _twoBeforeCjk(int c, int selector) =>
    _cjkBase(c) ?? (selector == 0xFE01 && const {0x2018, 0x2019, 0x201C, 0x201D}.contains(c));

List<int>? _cjkTable;

/// [_cjkRanges] 裡的類別：1 是、0 不確定；不在表裡的不是（-1）。
int _cjkLookup(int c) {
  final table = _cjkTable ??= [
    for (final item in _cjkRanges.split(','))
      ...() {
        final [range, type] = item.split(':');
        final [from, to] = range.contains('-') ? range.split('-') : [range, range];
        return [int.parse(from, radix: 16), int.parse(to, radix: 16), int.parse(type)];
      }(),
  ];
  var low = 0;
  var high = table.length ~/ 3 - 1;
  while (low <= high) {
    final middle = (low + high) >> 1;
    if (c < table[middle * 3]) {
      high = middle - 1;
    } else if (c > table[middle * 3 + 1]) {
      low = middle + 1;
    } else {
      return table[middle * 3 + 2];
    }
  }
  return -1;
}

/// markdown-it 的 validateLink：javascript:、vbscript:、file:、data:（圖片以外）的網址不畫成連結，照原文顯示；
/// 網頁端另外放行 file://（markdown.ts：點了在預覽裡開）。
bool _validLink(String url, {bool image = false}) {
  final value = url.trim().toLowerCase();
  if (value.startsWith('file://')) return true;
  if (RegExp(r'^(?:vbscript|javascript|file|data):').hasMatch(value)) {
    return image
        ? RegExp(r'^data:image/(?:gif|png|jpeg|webp|svg\+xml)[;,]').hasMatch(value)
        : RegExp(r'^data:image/(?:gif|png|jpeg|webp);').hasMatch(value);
  }
  return true;
}

/// `](` 後面的網址：`<…>` 包著的，或到空白、不成對的右括號為止（CommonMark 的 link destination）；不是 `(` 時傳回 null。
String? _destinationAt(String src, int at) {
  if (at >= src.length || src.codeUnitAt(at) != 0x28) return null;
  var i = at + 1;
  while (i < src.length && ' \t\n'.contains(src[i])) {
    i++;
  }
  if (i < src.length && src[i] == '<') {
    final end = src.indexOf('>', i + 1);
    return end < 0 ? null : src.substring(i + 1, end);
  }
  final start = i;
  var depth = 0;
  for (; i < src.length; i++) {
    final c = src[i];
    if (c == r'\' && i + 1 < src.length) {
      i++;
    } else if (c == ' ' || c == '\t' || c == '\n') {
      break;
    } else if (c == '(') {
      depth++;
    } else if (c == ')') {
      if (depth == 0) break;
      depth--;
    }
  }
  return src.substring(start, math.min(i, src.length));
}

/// 連結：網址不安全時（[_validLink]）不當成連結，`[` 照字顯示、後面接著解析（跟 markdown-it 一樣）。
class _Link extends md.LinkSyntax {
  @override
  Iterable<md.Node>? close(
    md.InlineParser parser,
    covariant md.SimpleDelimiter opener,
    md.Delimiter? closer, {
    String? tag,
    required List<md.Node> Function() getChildren,
  }) {
    final destination = _destinationAt(parser.source, parser.pos + 1);
    if (destination != null && !_validLink(destination)) return null;
    final nodes = super.close(parser, opener, closer, tag: tag, getChildren: getChildren);
    // 連結的字裡不再有連結（markdown-it 在連結裡不做 linkify）：先找到的自動連結攤回字。
    for (final node in nodes ?? const <md.Node>[]) {
      if (node is md.Element) _unwrapLinks(node.children);
    }
    return nodes;
  }
}

void _unwrapLinks(List<md.Node>? nodes) {
  if (nodes == null) return;
  for (var i = 0; i < nodes.length; i++) {
    final node = nodes[i];
    if (node is! md.Element) continue;
    if (node.tag == 'a') {
      nodes.replaceRange(i, i + 1, node.children ?? const []);
      i--;
    } else {
      _unwrapLinks(node.children);
    }
  }
}

/// 圖片：網址的規矩跟連結一樣。
class _Image extends md.ImageSyntax {
  @override
  Iterable<md.Node>? close(
    md.InlineParser parser,
    covariant md.SimpleDelimiter opener,
    md.Delimiter? closer, {
    String? tag,
    required List<md.Node> Function() getChildren,
  }) {
    final destination = _destinationAt(parser.source, parser.pos + 1);
    if (destination != null && !_validLink(destination, image: true)) return null;
    return super.close(parser, opener, closer, tag: tag, getChildren: getChildren);
  }
}

// ── 自動連結：markdown-it 的 linkify（fuzzyLink 關掉）。規則照 linkify-it 5（markdown-it 14 用的那一版）的 lib/re.mjs
//    搬過來；Dart 的 unicode 模式不接受 \" \' \! 這類多餘的跳脫，那幾處拿掉反斜線，其餘一字不差。

const _reZCc = r'\p{Z}|\p{Cc}';
const _reZPCc = r'\p{Z}|\p{P}|\p{Cc}';
const _reSeparators = r'[><\uff5c]';
const _rePseudoLetter = '(?:(?!$_reSeparators|$_reZPCc)[\\s\\S])';
const _reIp4 = r'(?:(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\.){3}(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)';
const _reAuth = '(?:(?:(?!$_reZCc|[@/\\[\\]()]).){1,50}@)?';
const _rePort = r'(?::(?:6(?:[0-4]\d{3}|5(?:[0-4]\d{2}|5(?:[0-2]\d|3[0-5])))|[1-5]?\d{1,4}))?';
const _reHostTerminator = '(?=\$|$_reSeparators|$_reZPCc)(?!-|_|:\\d|\\.-|\\.(?!\$|$_reZPCc))';
const _rePath =
    '(?:[/?#](?:'
    '(?!$_reZCc|$_reSeparators|[()\\[\\]{}.,"\'?!\\-;]).|'
    '\\[(?:(?!$_reZCc|\\]).)*\\]|'
    '\\((?:(?!$_reZCc|[)]).)*\\)|'
    '\\{(?:(?!$_reZCc|[}]).)*\\}|'
    '"(?:(?!$_reZCc|["]).)+"|'
    "'(?:(?!$_reZCc|[']).)+'|"
    "'(?=$_rePseudoLetter|[-])|"
    '\\.{2,}[a-zA-Z0-9%/&]|'
    '\\.(?!$_reZCc|[.]|\$)|'
    '-+|'
    ',(?!$_reZCc|\$)|'
    ';(?!$_reZCc|\$)|'
    '!+(?!$_reZCc|[!]|\$)|'
    '\\?(?!$_reZCc|[?]|\$)'
    ')+|\\/)?';
const _reEmailName = r'[\-;:&=\+\$,\.a-zA-Z0-9_][\-;:&=\+\$,"\.a-zA-Z0-9_]{0,63}';
const _reXn = r'xn--[a-z0-9\-]{1,59}';
const _reDomainRoot = '(?:$_reXn|$_rePseudoLetter{1,63})';
const _reDomain = '(?:$_reXn|(?:$_rePseudoLetter)|(?:$_rePseudoLetter(?:-|$_rePseudoLetter){0,61}$_rePseudoLetter))';
const _reHost = '(?:(?:(?:$_reDomain)\\.)*$_reDomain)';

/// linkify-it 認得的頂級網域：預設的幾個、兩個字母的國家網域（tlds_2ch_src_re）與 xn--。
const _reTlds =
    'biz|com|edu|gov|net|org|pro|web|xxx|aero|asia|coop|info|museum|name|shop|рф|'
    'a[cdefgilmnoqrstuwxz]|b[abdefghijmnorstvwyz]|c[acdfghiklmnoruvwxyz]|d[ejkmoz]|e[cegrstu]|f[ijkmor]|'
    'g[abdefghilmnpqrstuwy]|h[kmnrtu]|i[delmnoqrst]|j[emop]|k[eghimnprwyz]|l[abcikrstuvy]|'
    'm[acdeghklmnopqrstuvwxyz]|n[acefgilopruz]|om|p[aefghklmnrstwy]|qa|r[eosuw]|s[abcdeghijklmnortuvxyz]|'
    't[cdfghjklmnortvwz]|u[agksyz]|v[aceginu]|w[fs]|y[et]|z[amw]|$_reXn';
const _reHostFuzzy = '(?:$_reIp4|(?:(?:(?:$_reDomain)\\.)+(?:$_reTlds)))';

final _reHttp = RegExp('//$_reAuth$_reHost$_rePort$_reHostTerminator$_rePath', caseSensitive: false, unicode: true);
final _reNoHttp = RegExp(
  '$_reAuth(?:localhost|(?:(?:$_reDomain)\\.)+$_reDomainRoot)$_rePort$_reHostTerminator$_rePath',
  caseSensitive: false,
  unicode: true,
);
final _reMailto = RegExp('$_reEmailName@$_reHost$_reHostTerminator', caseSensitive: false, unicode: true);
final _reEmailFuzzy = RegExp(
  '(^|$_reSeparators|"|\\(|$_reZCc)($_reEmailName@$_reHostFuzzy$_reHostTerminator)',
  caseSensitive: false,
  unicode: true,
);
final _reSchemaSearch = RegExp(
  '(^|(?!_)(?:$_reSeparators|$_reZPCc))(https?:|ftp:|mailto:|//)',
  caseSensitive: false,
  unicode: true,
);

/// markdown-it 行內的 linkify：協定名稱前面不是英數字或 `.+-`（它的 SCHEME_RE），協定是 linkify-it 認得的 http、https、ftp。
final _reSchemeHttp = RegExp(r'(?<![a-z0-9.+\-])(?:https?|ftp):(?=//)', caseSensitive: false);

/// 找到的自動連結：原文的位置、href 用的網址、顯示的字。
typedef _AutoLink = ({int start, int end, String url, String text});

/// 自動連結：一段行內原文先整段找好連結的位置，解析到那個位置時接上連結（每個位置都會來問，查表就好）。
class _Linkify extends md.InlineSyntax {
  _Linkify() : super(r'(?!)');

  String? _source;
  Map<int, _AutoLink> _links = const {};

  @override
  bool tryMatch(md.InlineParser parser, [int? startMatchPos]) {
    if (!identical(parser.source, _source)) {
      _source = parser.source;
      _links = _findLinks(parser.source);
    }
    final link = _links[startMatchPos ?? parser.pos];
    if (link == null) return false;
    parser.writeText();
    parser.addNode(md.Element('a', [md.Text(_linkText(link.text))])..attributes['href'] = _encodeUrl(link.url));
    parser.consume(link.end - link.start);
    return true;
  }

  @override
  bool onMatch(md.InlineParser parser, Match match) => false;
}

Map<int, _AutoLink> _findLinks(String src) {
  final links = <_AutoLink>[];
  // 1. markdown-it 行內的 linkify：「http://」「https://」「ftp://」開頭的網址，結尾的 * 不算（跟粗體衝突）。
  if (src.contains('://')) {
    for (final scheme in _reSchemeHttp.allMatches(src)) {
      if (links.isNotEmpty && scheme.start < links.last.end) continue;
      final tail = _reHttp.matchAsPrefix(src, scheme.end);
      if (tail == null) continue;
      final url = src.substring(scheme.start, tail.end).replaceFirst(RegExp(r'\*+$'), '');
      if (url.length <= scheme.end - scheme.start + 2) continue;
      links.add((start: scheme.start, end: scheme.start + url.length, url: url, text: url));
    }
  }
  // 2. markdown-it 的 core linkify：其餘的字裡找協定開頭的網址（http、https、ftp、mailto、//；前一個字是開頭、空白或
  //    標點，例如行內規則不收的「1.https://」）與電子郵件（fuzzyEmail 照預設開著）。照 linkify-it 的 match：挑最前面的，
  //    同一個位置挑最長的，跟前一個重疊的不要。
  final candidates = <_AutoLink>[];
  if (src.contains(':') || src.contains('//')) {
    for (final m in _reSchemaSearch.allMatches(src)) {
      final schema = m[2]!.toLowerCase();
      final at = m.start + m[1]!.length;
      final pos = m.end;
      final Match? tail;
      if (schema == '//') {
        // 不能是「://」「///」：協定名稱寫錯的那種。
        if (pos >= 3 && (src[pos - 3] == ':' || src[pos - 3] == '/')) continue;
        tail = _reNoHttp.matchAsPrefix(src, pos);
      } else if (schema == 'mailto:') {
        tail = _reMailto.matchAsPrefix(src, pos);
      } else {
        tail = _reHttp.matchAsPrefix(src, pos);
      }
      if (tail == null) continue;
      final url = src.substring(at, tail.end);
      candidates.add((start: at, end: tail.end, url: url, text: url));
    }
  }
  if (src.contains('@')) {
    for (final m in _reEmailFuzzy.allMatches(src)) {
      final at = m.start + m[1]!.length;
      candidates.add((start: at, end: m.end, url: 'mailto:${m[2]}', text: m[2]!));
    }
  }
  candidates.sort((a, b) => a.start != b.start ? a.start - b.start : b.end - a.end);
  var last = 0;
  for (final candidate in candidates) {
    if (candidate.start < last) continue;
    if (links.any((link) => candidate.start < link.end && link.start < candidate.end)) continue;
    links.add(candidate);
    last = candidate.end;
  }
  return {for (final link in links) link.start: link};
}

/// 連結上顯示的字（markdown-it 的 normalizeLinkText）：%XX 解回原來的字，保留的符號（;/?:@&=+$,#）照舊；
/// 自動找到的電子郵件不顯示 mailto:。
String _linkText(String url) {
  final text = url.replaceAllMapped(RegExp(r'(?:%[0-9a-fA-F]{2})+'), (match) {
    final run = match[0]!;
    try {
      final decoded = utf8.decode([
        for (var i = 0; i < run.length; i += 3) int.parse(run.substring(i + 1, i + 3), radix: 16),
      ]);
      return decoded.contains(RegExp(r'[;/?:@&=+$,#]')) ? run : decoded;
    } on FormatException {
      return run;
    }
  });
  return text;
}

/// 連結的 href（markdown-it 的 normalizeLink）：已經是 %XX 的照舊，其餘不能出現在網址裡的字編碼。
String _encodeUrl(String url) => url.splitMapJoin(
  RegExp('%[0-9A-Fa-f]{2}'),
  onMatch: (match) => match[0]!,
  onNonMatch: (part) => Uri.encodeFull(part),
);

// ── 畫：styles.css 的 .chat-assistant 與 .md ──────────────────────────────────────────────────────────────────

/// 讓行內程式碼的左右內距跟字黏在一起的 WORD JOINER：前後的佔位與字之間不換行（CSS 的內距跟著字走）；拷貝時拿掉。
const _glue = '\u2060';

/// 回覆的語言：網頁端的頁面是 `<html lang="zh-SG">`，中日韓共用的字（全形標點這類）照簡體中文的字形畫
/// （字型的 locl），iOS 上中文字的備用字型也照它挑。
const _locale = Locale('zh', 'SG');

/// 行高的分配照 CSS：多出來的行距上下平分（half-leading），不照字型的上下比例。段落另外設了同樣的
/// [_heightBehavior] 與 strut（[_Style.strut]）：每一行的基線由 strut 決定，跟網頁端一樣。
TextStyle _even(TextStyle style) => style.copyWith(leadingDistribution: TextLeadingDistribution.even);

const _heightBehavior = TextHeightBehavior(leadingDistribution: TextLeadingDistribution.even);

/// 一段文字繼承下來的樣式（CSS 會往下傳的那幾個：字級、行高、顏色、粗細、斜體、刪除線），加上點擊。
class _Style {
  const _Style({
    required this.size,
    required this.height,
    required this.color,
    required this.face,
    this.weight = FontWeight.w400,
    this.italic = false,
    this.strike = false,
    this.recognizer,
    this.inLink = false,
    this.linkTap,
  });

  final double size;

  /// 正文的字體（設定的對話字體，「跟随界面」是介面字體）。
  final TapFace face;

  /// 正文用等寬字（對話字體選了等寬的那幾種）。
  bool get mono => face.mono;

  /// 行高的倍數：CSS 的 line-height 是沒有單位的數字，子元素照自己的字級乘（標題 1.4，其餘 1.6）。
  final double height;
  final Color color;
  final FontWeight weight;
  final bool italic;
  final bool strike;
  final GestureRecognizer? recognizer;

  /// 在連結裡：裡面的自動連結不再巢狀（markdown-it 在連結裡不做 linkify）。
  final bool inLink;

  /// 外層連結的點擊動作（供連結內嵌圖片點擊時走連結而非開看圖）。
  final VoidCallback? linkTap;

  /// 這個字級的字型（量上伸、下伸用）。
  TextStyle get font => face.style(size, weight: weight);

  TextStyle get text => _even(face.style(size, height: size * height, weight: weight, color: color)).copyWith(
    fontStyle: italic ? FontStyle.italic : null,
    decoration: strike ? TextDecoration.lineThrough : null,
    decorationColor: strike ? color : null,
  );

  /// 每一行都固定是 strut 的高（[strut] 的 forceStrutHeight）：正文的字體是主題自帶的（[TapFace.fromTheme]）時照網頁端，
  /// 行框只照字體清單的第一個字型算。CSS 的行框照主要字型的上下高度加上下平分的行距，後備的中文字型不會把行撐高；Flutter
  /// 每一段字型各算各的、同一行取最高，構成的 Archivo（上下 0.878／0.210 em）配思源黑體（1.160／0.288）時，14px、行高 1.6
  /// 的一行是 23.82（取整 24），網頁端 22.4。官方的字型（Inter 建置時照思源黑體調過上下高度）、系統字照舊不固定。
  bool get fixedLines => face.fromTheme;

  /// 每一行至少有這一段字型的行高（CSS 每個行框都有的 strut），只有行內程式碼的行也一樣高；[fixedLines] 時每一行就是這個高。
  StrutStyle get strut => _strut(fixed: fixedLines);

  /// 不固定行高的 strut：有圖片、行內公式（佔位）的段落用（見 [_Line.strut]）。
  StrutStyle get looseStrut => _strut(fixed: false);

  StrutStyle _strut({required bool fixed}) => StrutStyle(
    fontFamily: face.family,
    fontFamilyFallback: mono ? face.fallback : null,
    fontSize: size,
    height: height,
    fontWeight: weight,
    leadingDistribution: TextLeadingDistribution.even,
    // 官方的字型不寫（null）：樣式跟以前一模一樣。
    forceStrutHeight: fixed ? true : null,
  );

  _Style copyWith({
    double? size,
    double? height,
    Color? color,
    FontWeight? weight,
    bool? italic,
    bool? strike,
    GestureRecognizer? recognizer,
    bool? inLink,
    VoidCallback? linkTap,
  }) => _Style(
    size: size ?? this.size,
    height: height ?? this.height,
    color: color ?? this.color,
    face: face,
    weight: weight ?? this.weight,
    italic: italic ?? this.italic,
    strike: strike ?? this.strike,
    recognizer: recognizer ?? this.recognizer,
    inLink: inLink ?? this.inLink,
    linkTap: linkTap ?? this.linkTap,
  );
}

/// CSS 的 font-weight: bolder（strong、b 的預設樣式）。
FontWeight _bolder(FontWeight weight) => weight.value < 350
    ? FontWeight.w400
    : weight.value < 550
    ? FontWeight.w700
    : FontWeight.w900;

/// 一個區塊與它的外距。CSS 相鄰的上下外距取大的（外距合併）；容器沒有上下內距與邊框時，第一個、最後一個子區塊的外距
/// 也穿過容器跟外面合併（inner）。
class _Block {
  const _Block(this.child, {this.ownTop = 0, this.ownBottom = 0, this.innerTop = 0, this.innerBottom = 0});

  final Widget child;
  final double ownTop;
  final double ownBottom;
  final double innerTop;
  final double innerBottom;

  double get top => math.max(ownTop, innerTop);
  double get bottom => math.max(ownBottom, innerBottom);

  _Block copy({double? ownTop, double? ownBottom}) => _Block(
    child,
    ownTop: ownTop ?? this.ownTop,
    ownBottom: ownBottom ?? this.ownBottom,
    innerTop: innerTop,
    innerBottom: innerBottom,
  );
}

/// 依序疊起區塊，兩塊之間是上一塊的下外距與下一塊的上外距取大的。傳回第一塊的上外距、最後一塊的下外距給外層合併。
({Widget child, double top, double bottom}) _stack(List<_Block> blocks, {bool stretch = true}) {
  if (blocks.isEmpty) return (child: const SizedBox.shrink(), top: 0, bottom: 0);
  if (blocks.length == 1) return (child: blocks.first.child, top: blocks.first.top, bottom: blocks.first.bottom);
  final children = <Widget>[];
  for (var i = 0; i < blocks.length; i++) {
    if (i > 0) {
      final gap = math.max(blocks[i - 1].bottom, blocks[i].top);
      if (gap > 0) children.add(SizedBox(height: gap));
    }
    children.add(blocks[i].child);
  }
  return (
    child: Column(
      crossAxisAlignment: stretch ? CrossAxisAlignment.stretch : CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: children,
    ),
    top: blocks.first.top,
    bottom: blocks.last.bottom,
  );
}

class _Builder {
  _Builder({
    required this.colors,
    required this.size,
    double? codeSize,
    this.px = 1,
    required this.face,
    this.height = 1.6,
    this.compact = false,
    this.compactHeadings = false,
    this.color,
    required this.highlight,
    this.formula,
    this.blocks = const {},
    this.blockSearchText = const {},
    this.dark = false,
    this.codeBlockTools = false,
    this.horizontalScrollCodeBlocks = false,
    this.codeOutset = 0,
    this.shrinkWrap = false,
    this.unclosedFence = false,
    int initialFenceIndex = 0,
    required this.files,
    required this.onFile,
    required this.onLink,
    this.image,
    this.richImage,
    this.richPreview = false,
    bool? blockImages,
    this.anchors,
    required this.recognizers,
    this.find,
    this.theme,
    this.root = PartStyle.none,
    this.context,
    this.tables,
    this.tableIndex = 0,
    this.streaming = false,
  }) : blockImages = blockImages ?? !richPreview,
       codeSize = codeSize ?? size * 0.84,
       _fenceIndex = initialFenceIndex;

  int _fenceIndex;

  /// 表格的操作（見 [_TableTools]）：沒有時表格照原樣畫，什麼都不加。
  final MarkdownTableScope? tables;

  /// 畫到第幾張表格：表格的狀態照（哪一段內容、第幾張）記著，回覆接著輸出時前面的編號不變。
  int tableIndex;

  /// 這一段還在輸出：最後那一張表格可能還會多幾列（[_openTable]），先不提供操作。
  final bool streaming;
  md.Element? _openTable;

  /// 畫主題的表面要用（漸層、inset 的畫法照這一頁的主題）；沒有時照 BoxDecoration 畫。
  final BuildContext? context;

  /// 主題寫到的表面畫成 Decoration。
  Decoration surface(PartSurface surface) {
    final context = this.context;
    if (context != null) return surface.decoration(context);
    return BoxDecoration(
      color: surface.color,
      border: surface.border,
      borderRadius: surface.radius,
      boxShadow: surface.shadows,
    );
  }

  /// 主題的掛勾樣式：Markdown 裡的一個標籤（外層的標籤照 [_path]）算出來的樣子；沒有主題時是 null。
  final PartStyle Function(List<PartNode> nodes)? theme;

  /// `[data-part="markdown"]` 本身的樣子（字色照它）。
  final PartStyle root;

  /// 現在畫到的標籤（由外往內：p、ul、li、blockquote、pre…），算裡面的標籤時接在前面。
  final _path = <PartNode>[];

  /// 主題對 [node]（接在 [_path] 後面）寫的樣子。
  PartStyle part(PartNode node) => theme?.call([..._path, node]) ?? PartStyle.none;

  /// 在 [node] 裡面畫（[run] 裡算的標籤都接在它後面）。
  T inside<T>(PartNode node, T Function() run) {
    _path.add(node);
    try {
      return run();
    } finally {
      _path.removeLast();
    }
  }

  /// 標籤的字套上主題（字色、字重、斜體）：inherit、currentcolor 照外層的字色。
  _Style themed(_Style style, PartStyle part) {
    if (part.isEmpty) return style;
    final italic = part.italic;
    return style.copyWith(
      color: part.textColor(inherited: style.color),
      weight: part.fontWeight,
      italic: italic,
    );
  }

  final TapColors colors;
  final double size;

  /// 程式碼區塊的字級（見 [_MarkdownViewState.build]；沒給時是正文的 0.84 倍）與一個 CSS 像素多長（滑鼠操作時是
  /// desktopPx：程式碼區塊的內距、框線、圓角照它）。
  final double codeSize;
  final double px;

  /// 正文的字體（見 [_Style.face]）。
  final TapFace face;

  /// 正文的行高倍數與字色（見 [MarkdownView.lineHeight]、[MarkdownView.color]）。
  final double height;
  final bool compact;
  final bool compactHeadings;
  final Color? color;
  final CodeHighlighter? highlight;

  /// 公式的畫法（「图表与公式」插件）；是 null 時解析時就不認公式。
  final MathBuilder? formula;

  /// 插件會畫的圍欄區塊（```mermaid、```openui），照語言找；深色時 [dark]。
  final Map<String, BlockBuilder> blocks;
  final Map<String, String Function(String source)> blockSearchText;
  final bool dark;
  final bool codeBlockTools;
  final bool horizontalScrollCodeBlocks;
  final double codeOutset;
  final bool shrinkWrap;
  final bool unclosedFence;
  md.Element? _unclosedPre;

  /// 標出檔案小膠囊（有 onFile / onFileAt 時；網頁端是有 onPreview 時才 markFiles）。
  final bool files;
  final void Function(String path, int? line, int? endLine) onFile;
  final ValueChanged<String> onLink;
  final MarkdownImageBuilder? image;
  final MarkdownRichImageBuilder? richImage;
  final bool richPreview;
  final bool blockImages;
  final MarkdownAnchorController? anchors;
  final HeadingSlugger _slugger = HeadingSlugger();
  final List<GestureRecognizer> recognizers;

  /// 對話內搜尋：關鍵字（已正規化）、目前這一處是這一段裡的第幾處（不在這一段時是 null）、記下目前這一處的地方。
  final ({String query, int? current, FindTarget? target})? find;

  /// 照畫的順序數到第幾處符合（段落、清單項、表格的格子、程式碼各自的符合處接著數）。
  var found = 0;

  /// 一處符合的底色：淡黃（warning 34%），目前這一處實心。
  _Decoration hitBox(int start, int end, {required bool current, required TextStyle font}) => _Decoration.box(
    start,
    end,
    color: current ? colors.warning : colors.warning.withValues(alpha: 0.34),
    radius: 0,
    font: font,
    pad: 0,
  );

  GestureRecognizer tap(VoidCallback onTap) {
    final recognizer = TapGestureRecognizer()..onTap = onTap;
    recognizers.add(recognizer);
    return recognizer;
  }

  _Style get rootStyle => themed(_Style(size: size, height: height, color: color ?? colors.fg, face: face), root);

  _Block? buildTopNode(md.Node node, _Style style) {
    if (node is md.Element && _blockTags.contains(node.tag)) {
      return _block(node, style);
    }
    final text = _paragraph([node], style);
    return text == null ? null : _Block(text);
  }

  List<_Block> buildTopNodes(List<md.Node> nodes) {
    _unclosedPre = unclosedFence ? _lastPreElement(nodes) : null;
    _openTable = streaming ? _tailTable(nodes) : null;
    return _blocks(nodes, rootStyle);
  }

  static Widget assembleTopBlocks(List<_Block> blocks, {required bool shrinkWrap}) {
    if (blocks.isEmpty) return const SizedBox.shrink();
    // `.md > :first-child` 沒有上外距、`:last-child` 沒有下外距。更裡面合併上來的外距留在回覆裡：回覆是 flex 項目，
    // 裡面的外距不會穿出去。
    blocks[0] = blocks.first.copy(ownTop: 0);
    blocks[blocks.length - 1] = blocks.last.copy(ownBottom: 0);
    final stack = _stack(blocks, stretch: !shrinkWrap);
    return _SelectionGroup(
      child: Padding(
        padding: EdgeInsets.only(top: stack.top, bottom: stack.bottom),
        child: stack.child,
      ),
    );
  }

  Widget build(List<md.Node> nodes) {
    anchors?._reset();
    return assembleTopBlocks(buildTopNodes(nodes), shrinkWrap: shrinkWrap);
  }

  static final _blockTags = 'p h1 h2 h3 h4 h5 h6 ul ol li blockquote pre table hr section div mathblock htmlimgblock'
      .split(' ')
      .toSet();

  /// 一串節點畫成區塊。緊湊的清單項裡沒有包段落的字（跟巢狀清單並排），畫成沒有外距的一段；對話模式下若夾雜圖片則與文字分行、相鄰圖片並排。
  List<_Block> _blocks(List<md.Node> nodes, _Style style) {
    final blocks = <_Block>[];
    final inline = <md.Node>[];
    void flush() {
      if (inline.isEmpty) return;
      final built = _inlineContentBlock(List.of(inline), style, ownBottom: 0);
      if (built != null) blocks.add(built);
      inline.clear();
    }

    for (final node in nodes) {
      if (node is md.Element && _blockTags.contains(node.tag)) {
        flush();
        final block = _block(node, style);
        if (block != null) blocks.add(block);
      } else {
        inline.add(node);
      }
    }
    flush();
    return blocks;
  }

  _Block? _block(md.Element node, _Style style) {
    // 主題的掛勾樣式：這個區塊的標籤（code-block 自己算，見 [_code]）。
    if (node.tag == 'pre' || theme == null || !markdownTags.contains(node.tag)) return _blockOf(node, style);
    final tag = PartNode.tag(node.tag);
    final own = part(tag);
    return inside(tag, () => _blockOf(node, themed(style, own), own));
  }

  _Block? _blockOf(md.Element node, _Style style, [PartStyle own = PartStyle.none]) {
    final children = node.children ?? const <md.Node>[];
    final s = style.size;
    switch (node.tag) {
      case 'p':
        final pBottom = (compact ? 0.25 : 0.7) * s;
        if (blockImages) {
          return _inlineContentBlock(children, style, ownBottom: pBottom);
        }
        if (richPreview && richImage != null) {
          final imgOnly = _imageOnlyParagraph(children);
          if (imgOnly != null) {
            return _Block(imgOnly, ownBottom: pBottom);
          }
        }
        final text = _paragraph(children, style);
        return text == null ? null : _Block(text, ownBottom: pBottom);
      case 'htmlimgblock':
        final centered = node.attributes['align'] == 'center';
        final built = _htmlImageBlock(children, centered: centered);
        return built == null ? null : _Block(built, ownBottom: (compact ? 0.25 : 0.7) * s);
      case 'h1' || 'h2' || 'h3' || 'h4' || 'h5':
        // 標題跟著對話字號：h1、h2 稍大，h3 以下與正文同大、靠粗細區分；窄欄（compactHeadings）收斂一、二級比例。
        final size =
            s *
            switch (node.tag) {
              'h1' => compactHeadings ? 1.12 : 1.25,
              'h2' => compactHeadings ? 1.06 : 1.125,
              _ => 1.0,
            };
        // 粗細照主題（`font-weight: var(--heading-weight)`，官方 600）。
        final heading = style.copyWith(size: size, height: 1.4, weight: TapType.heading);
        final headingChild = _wrapAnchor(node.textContent, _paragraph(children, heading) ?? const SizedBox.shrink());
        return _Block(headingChild, ownTop: (compact ? 0.5 : 1.1) * size, ownBottom: (compact ? 0.2 : 0.4) * size);
      case 'h6':
        // styles.css 沒有管 h6：照瀏覽器的預設（0.67em、粗體、上下 2.33em），窄欄模式收斂為緊湊小標題。
        final size = s * (compactHeadings ? 0.95 : 0.67);
        final heading = style.copyWith(size: size, weight: FontWeight.w700);
        final headingChild = _wrapAnchor(node.textContent, _paragraph(children, heading) ?? const SizedBox.shrink());
        return _Block(
          headingChild,
          ownTop: (compactHeadings ? 0.45 : 2.33) * size,
          ownBottom: (compactHeadings ? 0.2 : 2.33) * size,
        );
      case 'ul' || 'ol':
        return _list(node, style);
      case 'blockquote':
        return _quote(children, style, own);
      case 'pre':
        return _code(node);
      case 'mathblock':
        return _mathBlock(node.textContent, style);
      case 'table':
        return _table(node, style);
      case 'hr':
        return _Block(
          SizedBox(height: 1, child: ColoredBox(color: colors.border)),
          ownTop: s,
          ownBottom: s,
        );
      default:
        final stack = _stack(_blocks(children, style));
        return _Block(stack.child, innerTop: stack.top, innerBottom: stack.bottom);
    }
  }

  /// 一段行內的內容（段落、標題、緊湊的清單項）；沒有字時傳回 null。
  Widget? _paragraph(List<md.Node> nodes, _Style style) {
    final line = _Line(this, style)
      ..add(nodes, style)
      ..done();
    return line.widget();
  }

  /// 將段落或緊湊清單項的行內節點繪製為區塊：未啟用 [blockImages] 或不含圖片時直接走單段 [_paragraph]；
  /// 含圖片時將相鄰圖片（僅隔空白、換行或硬換行）併為同一排並排換行、上緣對齊且與文字分行，中間有文字時文字自成一段、前後圖片各自成排，
  /// 切分處清除相鄰空白與硬換行，不畫的圖不佔位亦不留多餘間距。
  _Block? _inlineContentBlock(List<md.Node> nodes, _Style style, {required double ownBottom}) {
    if (!blockImages || !_containsInlineImage(nodes)) {
      final text = _paragraph(nodes, style);
      return text == null ? null : _Block(text, ownBottom: ownBottom);
    }
    final pieces = _splitNodesAroundImages(nodes);
    final gap = (compact ? 0.25 : 0.7) * style.size;
    final subBlocks = <_Block>[];
    final pendingImages = <Widget>[];
    void flushImages() {
      if (pendingImages.isEmpty) return;
      final row = MarkdownStandaloneImage(
        child: Align(
          alignment: Alignment.centerLeft,
          widthFactor: 1.0,
          heightFactor: 1.0,
          child: Wrap(
            spacing: 6 * px,
            runSpacing: 6 * px,
            crossAxisAlignment: WrapCrossAlignment.start,
            children: List.of(pendingImages),
          ),
        ),
      );
      subBlocks.add(_Block(row, ownBottom: gap));
      pendingImages.clear();
    }

    for (var i = 0; i < pieces.length; i++) {
      switch (pieces[i]) {
        case _TextNodesPiece(nodes: final rawNodes):
          var trimmed = List<md.Node>.of(rawNodes);
          if (i > 0) trimmed = _trimInlineBoundary(trimmed, leading: true);
          if (i < pieces.length - 1) trimmed = _trimInlineBoundary(trimmed, leading: false);
          if (trimmed.isEmpty) continue;
          final text = _paragraph(trimmed, style);
          if (text == null) continue;
          flushImages();
          subBlocks.add(_Block(text, ownBottom: gap));
        case _ImageNodePiece(:final img, :final linkHref):
          final built = _buildStandaloneImage(img, linkHref: linkHref);
          if (built != null) pendingImages.add(built);
      }
    }
    flushImages();
    if (subBlocks.isEmpty) return null;
    subBlocks[subBlocks.length - 1] = subBlocks.last.copy(ownBottom: 0);
    final stacked = _stack(subBlocks, stretch: !shrinkWrap);
    return _Block(stacked.child, ownBottom: ownBottom);
  }

  String _imageLabel(md.Element node) {
    final src = node.attributes['src'] ?? '';
    final alt = node.attributes['alt'] ?? '';
    if (alt.isNotEmpty) return alt;
    var name = src;
    try {
      name = Uri.decodeFull(src).split(RegExp(r'[\\/]')).last;
    } on ArgumentError {
      name = src.split(RegExp(r'[\\/]')).last;
    }
    return name.isNotEmpty ? name : src;
  }

  Widget? _buildStandaloneImage(md.Element node, {required String? linkHref}) {
    VoidCallback? openLink;
    if (linkHref != null) {
      final file = richPreview ? null : _linkFileTarget(linkHref);
      openLink = () => file != null && files ? onFile(file.path, file.line, file.endLine) : onLink(linkHref);
    }
    final built = _buildRichImageElement(node, inLink: linkHref != null, onLinkTap: openLink);
    if (built == null) return null;
    if (openLink != null && richImage == null) {
      final label = _imageLabel(node);
      return FocusTap(
        onTap: openLink,
        space: false,
        radius: TapSizes.radiusMd * px,
        unit: px,
        child: Semantics(
          link: true,
          label: label.isEmpty ? '打开链接' : label,
          onTap: openLink,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: openLink,
              child: MarkdownStandaloneImage(inLink: true, child: built),
            ),
          ),
        ),
      );
    }
    return built;
  }

  Widget _wrapAnchor(String headingText, Widget child) {
    final controller = anchors;
    if (controller == null) return child;
    final slug = _slugger.next(headingText);
    if (slug.isEmpty) return child;
    return KeyedSubtree(key: controller._register(slug), child: child);
  }

  /// 若段落內只含圖片（或外包連結的圖片）與空白，直接以 Wrap 繪製，讓全寬文件圖片取得真實欄寬而不受行框基線限制。
  Widget? _imageOnlyParagraph(List<md.Node> nodes) {
    final widgets = <Widget>[];
    for (final node in nodes) {
      if (node is md.Text) {
        if (node.text.trim().isEmpty) continue;
        return null;
      }
      if (node is! md.Element) return null;
      if (node.tag == 'br') continue;
      if (node.tag == 'img') {
        final built = _buildRichImageElement(node, inLink: false, onLinkTap: null);
        if (built != null) widgets.add(built);
      } else if (node.tag == 'a') {
        final href = node.attributes['href'] ?? '';
        final kids = node.children ?? const <md.Node>[];
        if (kids.isEmpty) return null;
        for (final kid in kids) {
          if (kid is md.Text && kid.text.trim().isEmpty) continue;
          if (kid is md.Element && kid.tag == 'img') {
            final built = _buildRichImageElement(kid, inLink: true, onLinkTap: () => onLink(href));
            if (built != null) widgets.add(built);
          } else {
            return null;
          }
        }
      } else {
        return null;
      }
    }
    if (widgets.isEmpty) return null;
    return Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: widgets);
  }

  Widget? _htmlImageBlock(List<md.Node> nodes, {required bool centered}) {
    final widgets = <Widget>[];
    for (final node in nodes) {
      if (node is! md.Element) continue;
      if (node.tag == 'img') {
        final built = _buildRichImageElement(node, inLink: false, onLinkTap: null);
        if (built != null) widgets.add(built);
      } else if (node.tag == 'a') {
        final href = node.attributes['href'] ?? '';
        for (final kid in node.children ?? const <md.Node>[]) {
          if (kid is md.Element && kid.tag == 'img') {
            final built = _buildRichImageElement(kid, inLink: true, onLinkTap: () => onLink(href));
            if (built != null) widgets.add(built);
          }
        }
      }
    }
    if (widgets.isEmpty) return null;
    final wrap = Wrap(
      alignment: centered ? WrapAlignment.center : WrapAlignment.start,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: widgets,
    );
    return centered ? Align(alignment: Alignment.center, child: wrap) : wrap;
  }

  Widget? _buildRichImageElement(md.Element node, {required bool inLink, required VoidCallback? onLinkTap}) {
    final src = node.attributes['src'] ?? '';
    final alt = node.attributes['alt'] ?? '';
    var name = src;
    try {
      name = Uri.decodeFull(src).split(RegExp(r'[\\/]')).last;
    } on ArgumentError {
      name = src.split(RegExp(r'[\\/]')).last;
    }
    final label = alt.isNotEmpty ? alt : (name.isNotEmpty ? name : src);
    final missing = _ImageMissing(label: label, colors: colors, px: px);
    if (src.isEmpty) return missing;
    final rich = richImage;
    if (rich != null) {
      return rich((
        src: src,
        darkSrc: node.attributes['data-dark-src'],
        lightSrc: node.attributes['data-light-src'],
        alt: alt,
        widthPx: double.tryParse(node.attributes['data-width-px'] ?? ''),
        widthFraction: double.tryParse(node.attributes['data-width-frac'] ?? ''),
        inLink: inLink,
        onLinkTap: onLinkTap,
        missing: missing,
      ));
    }
    final fallback = image;
    return fallback == null ? missing : fallback(src, alt, missing);
  }

  /// 清單：圓點與編號畫在左邊的內距裡（list-style-position: outside），標記是 muted-fg。項目之間多 0.3em。
  _Block _list(md.Element node, _Style style) {
    final ordered = node.tag == 'ol';
    final items = [
      for (final child in node.children ?? const <md.Node>[])
        if (child is md.Element && child.tag == 'li') child,
    ];
    final start = ordered ? int.tryParse(node.attributes['start'] ?? '') ?? 1 : 1;
    final s = style.size;
    // 數字比圓點寬：照這份清單最大的編號有幾位數放寬左邊（markdown.ts 的 md-ol-2、md-ol-3）。巢狀的各算各的。
    final digits = '${math.max(start == 0 ? 1 : start, (start == 0 ? 1 : start) + items.length - 1)}'.length;
    final indent =
        s *
        (!ordered
            ? 1.4
            : digits > 2
            ? 3.3
            : digits > 1
            ? 2.6
            : 1.9);
    final marker = style.copyWith(color: colors.mutedFg, italic: false, strike: false);
    final blocks = <_Block>[];
    for (var i = 0; i < items.length; i++) {
      const li = PartNode.tag('li');
      final itemStyle = theme == null ? style : themed(style, part(li));
      final rawChildren = items[i].children ?? const <md.Node>[];
      final task = !ordered ? _extractTask(rawChildren) : null;
      final itemChildren = task == null ? rawChildren : task.children;
      final stack = inside(li, () => _stack(_blocks(itemChildren, itemStyle)));
      final row = Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          SizedBox(
            width: indent,
            child: ordered
                ? _Number('${start + i}.', marker)
                : task != null
                ? _TaskBox(checked: task.checked, style: marker, colors: colors)
                : _Bullet(marker),
          ),
          Expanded(child: stack.child),
        ],
      );
      blocks.add(
        _Block(row, ownTop: i > 0 ? (compact ? 0.1 : 0.3) * s : 0, innerTop: stack.top, innerBottom: stack.bottom),
      );
    }
    final stack = _stack(blocks);
    return _Block(stack.child, ownBottom: (compact ? 0.25 : 0.7) * s, innerTop: stack.top, innerBottom: stack.bottom);
  }

  /// 引用：左邊 3px 的 border-strong 線、內距 12，字是 fg-2；最後一塊沒有下外距。主題的 --quote-pad 是 0 時
  /// 上下沒有內距，外距照樣穿出去合併；有內距時（`calc(var(--quote-pad) * var(--scale))`，上、下、右；乘介面縮放，
  /// 照觸控的數是 13/14）裡面的外距留在框裡。
  _Block _quote(List<md.Node> children, _Style style, [PartStyle own = PartStyle.none]) {
    // 字色是 --fg-2；主題寫了 `[data-part="markdown"] blockquote` 的字色時照它（style 已經套過，見 [_block]）。
    final color = own.textColor(inherited: colors.fg2) ?? colors.fg2;
    final blocks = _blocks(children, style.copyWith(color: color));
    if (blocks.isNotEmpty) blocks[blocks.length - 1] = blocks.last.copy(ownBottom: 0);
    final stack = _stack(blocks);
    final pad = TapSizes.quotePad * 13 / 14;
    // 主題的掛勾樣式：框（currentcolor 是引用的字色）、圓角與底（畫成方塊的引用）；預設採暖品牌橘細豎條與極淺暖底。
    final core = Border(left: BorderSide(color: colors.brand, width: 3));
    final quote = Container(
      decoration: own.isEmpty
          ? BoxDecoration(
              color: colors.surface,
              border: core,
              borderRadius: BorderRadius.only(
                topRight: Radius.circular(TapSizes.radiusSm),
                bottomRight: Radius.circular(TapSizes.radiusSm),
              ),
            )
          : surface(PartSurface(own, color: colors.surface, border: core, current: color, scale: px)),
      padding: pad == 0
          ? EdgeInsets.fromLTRB(12, 6 + stack.top, 10, 6 + stack.bottom)
          : EdgeInsets.fromLTRB(12, pad + stack.top, pad, pad + stack.bottom),
      child: stack.child,
    );
    return _Block(quote, ownBottom: 0.7 * style.size, innerTop: 0, innerBottom: 0);
  }

  /// 單獨成段的公式（`.md-math.is-display`，「图表与公式」插件畫的）：橫向捲動、漸隱遮罩與「复制 TeX」由公式外掛處理；
  /// KaTeX 的 `.katex-display` 上下各留 1em，整塊下面 0.7em。
  _Block _mathBlock(String tex, _Style style) {
    final s = style.size;
    final drawn = BlockFenceScope(
      tools: codeBlockTools,
      child: formula!(tex, display: true, style: style.text),
    );
    return _Block(
      Padding(
        padding: EdgeInsets.symmetric(vertical: s),
        child: LayoutBuilder(
          builder: (context, constraints) =>
              constraints.hasBoundedWidth ? SizedBox(width: constraints.maxWidth, child: drawn) : drawn,
        ),
      ),
      ownBottom: 0.7 * s,
    );
  }

  /// 程式碼區塊：淡底、1px 細邊（顏色見 ui/code_tones.dart，主題寫了 code-bg 時照它的）、圓角 11、內距 10 12（對話正文是
  /// [codeOutset]，整塊往外伸同樣多，裡面的字對齊正文）；等寬字是 [codeSize]（對話字號或固定
  /// 14 的 0.84 倍）、行高 1.55，太長的行換行（pre-wrap）。每一行一樣高（瀏覽器的行高只照主要字型，中文字不會把行撐高）。
  _Block _code(md.Element pre) {
    final fenceIdx = _fenceIndex++;
    final code = pre.children?.whereType<md.Element>().where((e) => e.tag == 'code').firstOrNull ?? pre;
    var rawText = code.textContent;
    if (rawText.endsWith('\n')) rawText = rawText.substring(0, rawText.length - 1);
    final text = _expandTabs(rawText);
    final language = (code.attributes['class'] ?? '').replaceFirst(RegExp('^language-'), '');
    final lowerLang = language.toLowerCase();
    // 插件會畫的語言（「图表与公式」的 mermaid、「互动式卡片」的 openui）：交給插件畫（網頁端的 .md-block）。
    final block = blocks[lowerLang];
    if (block != null) {
      final rendered = block(text, dark: dark, size: this.size);
      final unclosed = identical(pre, _unclosedPre);
      Widget wrapped = BlockFenceScope(
        key: ValueKey('fence-$fenceIdx'),
        unclosed: unclosed,
        streaming: unclosed && streaming,
        tools: codeBlockTools,
        index: fenceIdx,
        child: rendered,
      );
      final find = this.find;
      final extractSearchText = blockSearchText[lowerLang];
      if (find != null && extractSearchText != null) {
        final searchable = extractSearchText(text);
        var hasCurrent = false;
        for (final _ in findMatches(searchable, find.query)) {
          if (found == find.current) hasCurrent = true;
          found++;
        }
        if (hasCurrent && find.target != null) {
          find.target!.range = null;
          wrapped = KeyedSubtree(key: find.target!.key, child: wrapped);
        }
      }
      return _Block(wrapped, ownBottom: 0.7 * this.size);
    }
    final size = codeSize;
    final colors = codeTones(this.colors, dark: dark);
    final pad = codeOutset > 0 ? codeOutset : 12 * px;
    // 主題的掛勾樣式：`.md pre` 既是掛勾 code-block 也是標籤 pre；裡面的 code 是標籤（`pre code` 的字色照外層，網頁端核心的
    // `.md pre code { color: inherit }`，主題的 `[data-part="markdown"] code` 權重比較大、會蓋過去）。
    const preNode = PartNode('code-block', tag: 'pre');
    final preStyle = part(preNode);
    final codePart = inside(preNode, () => part(const PartNode.tag('code')));
    final preColor = preStyle.textColor(inherited: colors.codeFg) ?? colors.codeFg;
    final codeColor = codePart.textColor(inherited: preColor) ?? preColor;
    final base = _even(
      PartText.style(
        codePart,
        PartText.style(preStyle, TapText.mono(size, height: size * 1.55, color: codeColor)),
        inherited: preColor,
      ),
    ).copyWith(fontFamilyFallback: _sansFallback);
    // 對話內搜尋：符合處畫底色；目前這一處的字換成深色（上了色的程式碼只畫底色）。
    final hits = <_Decoration>[];
    (int, int)? current;
    final find = this.find;
    if (find != null) {
      for (final (start, end) in findMatches(text, find.query)) {
        final isCurrent = found == find.current;
        found++;
        hits.add(hitBox(start, end, current: isCurrent, font: TapText.mono(size)));
        if (isCurrent) current = (start, end);
      }
      if (current != null) find.target?.range = current;
    }
    // 沒有標語言、整段是一個可預覽路徑的程式碼區塊：網頁端 markFiles 也會把它標成檔案小膠囊（點了預覽、點狀底線）。
    final target = files && language.isEmpty ? _previewTarget(text) : null;
    final strut = StrutStyle(
      fontFamily: monoFamily,
      fontSize: size,
      height: 1.55,
      leadingDistribution: TextLeadingDistribution.even,
      forceStrutHeight: true,
    );
    final radius = BorderRadius.circular(TapSizes.radiusMd * 1.1 * px);
    final core = BoxDecoration(
      color: colors.codeBg,
      border: Border.all(color: colors.codeBorder, width: px),
      borderRadius: radius,
    );
    final decoration = preStyle.isEmpty
        ? core
        : surface(
            PartSurface(
              preStyle,
              color: colors.codeBg,
              border: core.border as Border,
              radius: core.borderRadius as BorderRadius,
              current: preColor,
              scale: px,
            ),
          );

    final fullRecognizer = target == null ? null : tap(() => onFile(target.path, target.line, target.endLine));

    Widget buildCodeText(String body, {required bool full}) {
      if (body.isEmpty) return const SizedBox.shrink();
      final bodyColored = language.isEmpty ? null : highlight?.call(body, language, colors);
      final bodyCurrent = full ? current : null;
      final bodyHits = full ? hits : const <_Decoration>[];
      final bodyTarget = full ? target : null;
      final bodyRecognizer = bodyTarget == null ? null : fullRecognizer;
      return _Text(
        TextSpan(
          style: base,
          text: bodyColored == null && bodyCurrent == null ? body : null,
          children: bodyColored != null
              ? [bodyColored]
              : bodyCurrent == null
              ? null
              : [
                  TextSpan(text: body.substring(0, bodyCurrent.$1)),
                  TextSpan(
                    text: body.substring(bodyCurrent.$1, bodyCurrent.$2),
                    style: const TextStyle(color: findCurrentFg),
                  ),
                  TextSpan(text: body.substring(bodyCurrent.$2)),
                ],
          recognizer: bodyRecognizer,
          mouseCursor: bodyRecognizer == null ? null : SystemMouseCursors.click,
        ),
        strut: strut,
        decorations: [
          if (bodyTarget != null)
            _Decoration.line(
              [(0, body.trimRight().length)],
              color: colors.brand.withValues(alpha: 0.55),
              offset: 3,
              dotted: true,
            ),
          ...bodyHits,
        ],
        // 鍵盤：網頁端 markFiles 也把它標成 `code.md-file`（role="button"），外框照程式碼的字（`.md pre code` 沒有
        // 內距，圓角照 `.md code`）。
        targets: [
          if (bodyTarget != null)
            _Target(
              0,
              body.trimRight().length,
              onTap: () => onFile(bodyTarget.path, bodyTarget.line, bodyTarget.endLine),
              space: true,
              font: TapText.mono(size),
              radius: TapSizes.radiusXs,
              unit: px,
            ),
        ],
        selection: colors.selectionBg,
      );
    }

    // 對話模式啟用程式碼塊頂部工具列（語言、長區塊行數與橫滾/折行/收起展開、快捷複製按鈕）；長到要收合的另有左側精準折行對齊
    // 的行號槽，短的一眼數得完，不寫行號，字才跟正文對齊。收合中的長區塊延後至實際展開時才對全文做語法上色。
    final Widget box;
    if (codeBlockTools && text.isNotEmpty) {
      final lineStarts = codeBlockLineStarts(text);
      final isLong = lineStarts.length > _codeCollapseThreshold;
      final previewLineStarts = isLong ? lineStarts.sublist(0, _codePreviewLines) : null;
      final previewWidget = isLong
          ? buildCodeText(text.substring(0, lineStarts[_codePreviewLines] - 1), full: false)
          : null;
      final fullCode = isLong ? null : buildCodeText(text, full: true);
      final fullCodeCacheKey = (
        text,
        language,
        base,
        strut,
        colors.codeFg,
        colors.selectionBg,
        colors.brand,
        highlight,
        hits.length,
        current,
        find?.query,
      );
      final numberStyle = base.copyWith(
        color: codeColor.withValues(alpha: 0.42),
        fontFeatures: const [ui.FontFeature.tabularFigures()],
      );
      final clipRadius = decoration is BoxDecoration && decoration.borderRadius is BorderRadius
          ? decoration.borderRadius! as BorderRadius
          : radius;
      box = _CodeBlockCard(
        language: language,
        rawText: rawText,
        px: px,
        pad: pad,
        fg: codeColor,
        bg: colors.codeBg,
        border: colors.codeBorder,
        success: colors.success,
        decoration: decoration,
        clipRadius: clipRadius,
        lineStarts: lineStarts,
        previewLineStarts: previewLineStarts,
        numberStyle: numberStyle,
        strut: strut,
        fullCode: fullCode,
        fullCodeBuilder: isLong ? () => buildCodeText(text, full: true) : null,
        fullCodeCacheKey: fullCodeCacheKey,
        previewCode: previewWidget,
        forceExpand: hits.isNotEmpty,
      );
    } else if (horizontalScrollCodeBlocks && text.isNotEmpty) {
      final clipRadius = decoration is BoxDecoration && decoration.borderRadius is BorderRadius
          ? decoration.borderRadius! as BorderRadius
          : radius;
      box = DecoratedBox(
        decoration: decoration,
        child: ClipRRect(
          borderRadius: clipRadius,
          child: _HorizontalFadeScroll(
            fadeColor: colors.codeBg,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: pad, vertical: 10 * px),
              child: buildCodeText(text, full: true),
            ),
          ),
        ),
      );
    } else {
      box = Container(
        padding: EdgeInsets.symmetric(horizontal: pad, vertical: 10 * px),
        decoration: decoration,
        // 空的程式碼區塊沒有行框，只剩內距與框線。
        child: buildCodeText(text, full: true),
      );
    }
    // 選字整段在程式碼裡時，引用照原樣包在 ``` 裡（見 quote.dart）。
    final quoted = QuoteCode(
      text: text,
      child: codeOutset > 0 ? Outset.sides(codeOutset, child: box) : box,
    );
    return _Block(
      current == null ? quoted : KeyedSubtree(key: find!.target?.key, child: quoted),
      ownBottom: 0.7 * size,
    );
  }

  /// 表格：字是正文的 0.92 倍，格子內距 5 10、1px border 的框（相鄰的框合成一條），表頭 surface 底、600。
  _Block _table(md.Element table, _Style style) {
    final before = found;
    final rows = _tableRows(table, style);
    final index = tableIndex++;
    final scope = tables;
    final source = table.attributes['source'];
    // 沒有操作的表格（列數不夠、還在輸出、不在對話與檔案預覽裡）照原樣畫，不多包任何一層。
    final tools = scope != null && source != null && !identical(table, _openTable);
    return _Block(
      tools
          ? _TableTools(
              key: ValueKey(index),
              node: table,
              style: style,
              builder: this,
              rows: rows,
              source: source,
              state: scope.memory._of('${scope.block}#$index'),
              found: found > before,
            )
          : _TableView(rows: rows, colors: colors),
      ownBottom: 0.7 * style.size,
    );
  }

  List<List<_Cell>> _tableRows(md.Element table, _Style style) {
    final rows = <List<_Cell>>[];
    for (final section in table.children?.whereType<md.Element>() ?? const <md.Element>[]) {
      for (final row in section.children?.whereType<md.Element>() ?? const <md.Element>[]) {
        if (row.tag != 'tr') continue;
        rows.add([
          for (final cell in row.children?.whereType<md.Element>() ?? const <md.Element>[])
            () {
              final header = cell.tag == 'th';
              final cellStyle = style.copyWith(size: style.size * 0.92, weight: header ? FontWeight.w600 : null);
              return _Cell(
                _Line(this, cellStyle)
                  ..add(cell.children ?? const [], cellStyle)
                  ..done(),
                header: header,
                align: switch (cell.attributes['align']) {
                  'right' => TextAlign.right,
                  'center' => TextAlign.center,
                  _ => TextAlign.left,
                },
              );
            }(),
        ]);
      }
    }
    return rows;
  }
}

/// 等寬字裡 CJK 字的備用字型（設定的等寬字體的後備：打包的是思源黑體，系統等寬是蘋方）。
List<String> get _sansFallback => TapText.code.fallback;

/// tab 換成空格，對齊到 8 欄（CSS 的 tab-size 預設 8）。中日韓的字算兩欄。
String _expandTabs(String text) {
  if (!text.contains('\t')) return text;
  final out = StringBuffer();
  var column = 0;
  for (final rune in text.runes) {
    if (rune == 0x09) {
      final spaces = 8 - column % 8;
      out.write(' ' * spaces);
      column += spaces;
    } else if (rune == 0x0A) {
      out.writeCharCode(rune);
      column = 0;
    } else {
      out.writeCharCode(rune);
      column += (_cjkBase(rune) ?? false) ? 2 : 1;
    }
  }
  return out.toString();
}

/// 一段行內內容拆成的片段。
sealed class _InlinePiece {}

class _TextNodesPiece extends _InlinePiece {
  _TextNodesPiece(this.nodes);

  final List<md.Node> nodes;
}

class _ImageNodePiece extends _InlinePiece {
  _ImageNodePiece(this.img, {this.linkHref});

  final md.Element img;
  final String? linkHref;
}

const _inlineWrapperTags = {'strong', 'b', 'em', 'i', 'del', 's', 'a', 'span'};

bool _containsInlineImage(List<md.Node> nodes) {
  for (final node in nodes) {
    if (node is! md.Element) continue;
    if (node.tag == 'img') return true;
    final children = node.children;
    if (children != null && children.isNotEmpty && _containsInlineImage(children)) return true;
  }
  return false;
}

List<_InlinePiece> _splitNodesAroundImages(List<md.Node> nodes, {String? activeLinkHref}) {
  final pieces = <_InlinePiece>[];
  final current = <md.Node>[];
  void flush() {
    if (current.isEmpty) return;
    pieces.add(_TextNodesPiece(List.of(current)));
    current.clear();
  }

  for (final node in nodes) {
    if (node is md.Element && node.tag == 'img') {
      flush();
      pieces.add(_ImageNodePiece(node, linkHref: activeLinkHref));
      continue;
    }
    final children = node is md.Element ? node.children : null;
    if (node is md.Element && children != null && children.isNotEmpty && _containsInlineImage(children)) {
      final nextHref = node.tag == 'a' ? (activeLinkHref ?? (node.attributes['href'] ?? '')) : activeLinkHref;
      for (final sub in _splitNodesAroundImages(children, activeLinkHref: nextHref)) {
        switch (sub) {
          case _ImageNodePiece():
            flush();
            pieces.add(sub);
          case _TextNodesPiece(nodes: final innerNodes):
            if (innerNodes.isEmpty) continue;
            final cloned = md.Element(node.tag, innerNodes)..attributes.addAll(node.attributes);
            current.add(cloned);
        }
      }
      continue;
    }
    current.add(node);
  }
  flush();
  return pieces;
}

final _leadingSplitSpace = RegExp(r'^[ \t\n\r\f\u00A0]+');
final _trailingSplitSpace = RegExp(r'[ \t\n\r\f\u00A0]+$');

List<md.Node> _trimInlineBoundary(List<md.Node> input, {required bool leading}) {
  final out = List<md.Node>.of(input);
  while (out.isNotEmpty) {
    final idx = leading ? 0 : out.length - 1;
    final node = out[idx];
    if (node is md.Text) {
      final trimmed = leading
          ? node.text.replaceFirst(_leadingSplitSpace, '')
          : node.text.replaceFirst(_trailingSplitSpace, '');
      if (trimmed.isEmpty) {
        out.removeAt(idx);
        continue;
      }
      if (trimmed.length != node.text.length) {
        out[idx] = md.Text(trimmed);
      }
      break;
    }
    if (node is md.Element && node.tag == 'br') {
      out.removeAt(idx);
      continue;
    }
    if (node is md.Element && _inlineWrapperTags.contains(node.tag)) {
      final kids = node.children ?? const <md.Node>[];
      final trimmedKids = _trimInlineBoundary(kids, leading: leading);
      if (trimmedKids.isEmpty) {
        out.removeAt(idx);
        continue;
      }
      out[idx] = md.Element(node.tag, trimmedKids)..attributes.addAll(node.attributes);
      break;
    }
    break;
  }
  return out;
}

sealed class _Part {}

class _TextPart extends _Part {
  _TextPart(this.text, this.style, this.recognizer);

  String text;
  final TextStyle style;
  final GestureRecognizer? recognizer;
}

class _SpacePart extends _Part {
  _SpacePart(this.width);

  final double width;
}

class _WidgetPart extends _Part {
  _WidgetPart(this.child, this.size);

  final Widget child;
  final Size size;
}

/// 行內的公式：跟文字對齊基線。[size] 只在量表格的欄寬時用（照字數估的）。
class _MathPart extends _Part {
  _MathPart(this.child, this.size);

  final Widget child;
  final Size size;
}

/// 一段行內的內容（段落、標題、清單項的字、表格的一格）：拆成文字與佔位，記下行內程式碼的底色與連結的底線要畫在哪幾個字。
class _Line {
  _Line(this.builder, this.style);

  final _Builder builder;
  final _Style style;
  final _parts = <_Part>[];

  /// 行內程式碼在哪裡（起迄含左右的內距；量表格欄寬用）。
  final codes = <(int, int)>[];
  final decorations = <_Decoration>[];

  /// 能用鍵盤移到的檔案小膠囊與連結（[_Target]），照出現的順序。
  final targets = <_Target>[];
  var _length = 0;

  /// 上一個字是空白（或在開頭）：CSS 的空白合併，接下來的空白不畫。
  var _space = true;

  TapColors get _colors => builder.colors;

  /// 這一段的 strut（[_Style.strut]）。有圖片、行內公式（佔位）時不固定行高：SkParagraph 固定行高時佔位不會把那一行撐高，
  /// 比行高的圖、公式會蓋到上下行（網頁端那一行照它們長高）。
  StrutStyle get strut =>
      _parts.any((part) => part is _WidgetPart || part is _MathPart) ? style.looseStrut : style.strut;

  /// 主題的掛勾樣式：在行內的標籤 [tag] 裡畫（裡面的標籤接在它後面）。沒有主題時直接畫。
  void _tagged(String tag, void Function() run) {
    if (builder.theme == null) return run();
    builder.inside(PartNode.tag(tag), run);
  }

  /// 行內的標籤（strong、em）照主題換字色、字重、斜體（[_tagged] 裡面算：路徑的最後一個就是它）。
  _Style _themedTag(String tag, _Style style) {
    if (builder.theme == null) return style;
    final path = builder._path;
    final own = builder.theme!(List.of(path));
    return builder.themed(style, own);
  }

  /// 主題對現在這個行內標籤（[_tagged] 裡）寫的樣子。
  PartStyle get _own => builder.theme == null ? PartStyle.none : builder.theme!(List.of(builder._path));

  void add(List<md.Node> nodes, _Style style) {
    for (final node in nodes) {
      if (node is md.Text) {
        _text(node.text, style.text, style.recognizer);
        continue;
      }
      if (node is! md.Element) continue;
      final children = node.children ?? const <md.Node>[];
      switch (node.tag) {
        case 'strong' || 'b':
          final bold = style.copyWith(weight: _bolder(style.weight));
          _tagged('strong', () => add(children, _themedTag('strong', bold)));
        case 'em' || 'i':
          final italic = style.copyWith(italic: true);
          _tagged('em', () => add(children, _themedTag('em', italic)));
        case 'del' || 's':
          add(children, style.copyWith(strike: true));
        case 'code':
          _tagged('code', () => _code(node.textContent, style));
        case 'a':
          _tagged('a', () => _link(node, style));
        case 'img':
          _image(node, style);
        case 'math':
          _math(node.textContent, display: node.attributes['display'] == '1', style: style);
        case 'br':
          _trimTrailingSpaceBeforeBreak();
          _parts.add(_TextPart('\n', style.text, null));
          _length += 1;
          _space = true;
        default:
          add(children, style);
      }
    }
  }

  /// 換行（`<br>` 或硬換行）前若緊鄰普通文字的單一尾隨空格，先移除以免靠右／置中對齊時行尾歪一格。
  void _trimTrailingSpaceBeforeBreak() {
    if (_parts.isEmpty) return;
    final last = _parts.last;
    if (last is! _TextPart || last.recognizer != null || !last.text.endsWith(' ')) return;
    if (decorations.any((decoration) => decoration.ranges.any((range) => range.$2 >= _length))) return;
    if (targets.any((target) => target.end >= _length)) return;
    last.text = last.text.substring(0, last.text.length - 1);
    _length -= 1;
    if (last.text.isEmpty) _parts.removeLast();
  }

  /// 文字：空白、換行、tab 合併成一個空格（white-space: normal；段落裡的換行畫成空格）。
  void _text(String raw, TextStyle textStyle, GestureRecognizer? recognizer) {
    var text = raw.replaceAll(RegExp(r'[ \t\n\r\f]+'), ' ');
    if (_space && text.startsWith(' ')) text = text.substring(1);
    if (text.isEmpty) return;
    _length += text.length;
    _space = text.endsWith(' ');
    if (textStyle.fontStyle != FontStyle.italic) {
      _parts.add(_TextPart(text, textStyle, recognizer));
      return;
    }
    // 斜體只給有斜體字型的字：網頁端 font-synthesis: none，中日韓的字型沒有斜體，瀏覽器照正體畫；Flutter 會自己
    // 把字斜過去（合成），所以中日韓的字另外用正體。
    final upright = textStyle.copyWith(fontStyle: FontStyle.normal);
    final out = StringBuffer();
    bool? cjk;
    for (final rune in text.runes) {
      final isCjk = _cjkBase(rune) ?? false;
      if (cjk != null && isCjk != cjk) {
        _parts.add(_TextPart(out.toString(), cjk ? upright : textStyle, recognizer));
        out.clear();
      }
      cjk = isCjk;
      out.writeCharCode(rune);
    }
    if (out.isNotEmpty) _parts.add(_TextPart(out.toString(), cjk! ? upright : textStyle, recognizer));
  }

  void _glueText(TextStyle textStyle) {
    _parts.add(_TextPart(_glue, textStyle, null));
    _length += 1;
  }

  /// 行內程式碼：字是 0.88em 的等寬字，內距 0.1em 0.35em、圓角 radius-xs、inline-code-bg 的底。左右的內距是佔位，
  /// 用 WORD JOINER 跟字黏住（換行時內距跟著字走）。整段是可預覽的路徑時是檔案小膠囊：點了預覽、品牌色 55% 的點狀底線。
  void _code(String raw, _Style style) {
    final size = style.size * 0.88;
    final padX = size * 0.35;
    final padY = size * 0.1;
    final target = builder.files ? _previewTarget(raw) : null;
    final recognizer = target == null
        ? style.recognizer
        : builder.tap(() => builder.onFile(target.path, target.line, target.endLine));
    // 主題的掛勾樣式（`[data-part="markdown"] code`）：字、底色、圓角與框（em 照行內程式碼自己的字級）。
    // 檔案路徑晶片改用清爽細邊框與暖連結色，不再繪製雜亂點狀底線。
    final own = _own;
    final defaultColor = target != null ? _colors.link : style.color;
    final color = own.textColor(inherited: defaultColor) ?? defaultColor;
    final textStyle =
        _even(
          PartText.style(
            own,
            TapText.mono(size, height: size * style.height, weight: style.weight, color: color),
            inherited: defaultColor,
          ),
        ).copyWith(
          fontFamilyFallback: _sansFallback,
          fontStyle: style.italic ? FontStyle.italic : null,
          decoration: style.strike ? TextDecoration.lineThrough : null,
          decorationColor: style.strike ? color : null,
        );
    final boxColor =
        own.colorOf('background-color', current: color) ?? (target != null ? _colors.surface : _colors.inlineCodeBg);
    final corner = own.corner('top-left', em: size);
    final edge = own.side('top', current: color);
    final defaultEdge = target != null && own.isEmpty ? builder.px : 0.0;
    final edgeWidth = edge == null || edge.style == 'none' || edge.style == 'hidden'
        ? defaultEdge
        : (edge.width ?? 3) * builder.px;
    final space = _space;
    final start = _length;
    _parts.add(_SpacePart(padX + edgeWidth));
    _length += 1;
    _glueText(textStyle);
    final textStart = _length;
    _space = space;
    _text(raw, textStyle, recognizer);
    final textEnd = _length;
    _glueText(textStyle);
    _parts.add(_SpacePart(padX + edgeWidth));
    _length += 1;
    _space = false;
    codes.add((start, _length));
    decorations.add(
      _Decoration.box(
        start,
        _length,
        color: boxColor,
        radius: corner == null
            ? (target != null ? TapSizes.radiusSm * 0.65 : TapSizes.radiusXs)
            : corner.x * builder.px,
        font: TapText.mono(size, weight: style.weight),
        pad: padY + edgeWidth,
        borderColor: edgeWidth > 0 ? (edge?.color ?? (target != null ? _colors.border : color)) : null,
        borderWidth: edgeWidth,
      ),
    );
    if (target != null && textEnd > textStart) {
      // 鍵盤：`code.md-file` 是 role="button"、tabindex="0"，Enter、空白鍵都打開預覽；外框照底色那一塊（含內距）與它的圓角。
      targets.add(
        _Target(
          start,
          _length,
          onTap: () => builder.onFile(target.path, target.line, target.endLine),
          space: true,
          font: TapText.mono(size, weight: style.weight),
          pad: padY + edgeWidth,
          radius: corner == null ? TapSizes.radiusXs : corner.x * builder.px,
          unit: builder.px,
        ),
      );
    }
  }

  /// 連結：link 色、底線在基線下 2px（text-underline-offset: 2px）。檔案連結點了預覽，其餘交給 onLink。
  void _link(md.Element node, _Style style) {
    final children = node.children ?? const <md.Node>[];
    if (style.inLink) {
      add(children, style);
      return;
    }
    final href = node.attributes['href'] ?? '';
    final file = builder.richPreview ? null : _linkFileTarget(href);
    void open() =>
        file != null && builder.files ? builder.onFile(file.path, file.line, file.endLine) : builder.onLink(href);
    final recognizer = builder.tap(open);
    final start = _length;
    final first = _parts.length;
    // 主題的掛勾樣式（`[data-part="markdown"] a`）：字色與底線（線、顏色、粗細、跟字的距離；em 照正文的字級）。滑鼠滑過的
    // （`a:hover`）還沒接上。
    final own = _own;
    final color = own.textColor(inherited: _colors.link) ?? _colors.link;
    final line = own.decoration(fontSize: style.size, current: color);
    final linkStyle = builder.themed(style.copyWith(color: color), own);
    add(children, linkStyle.copyWith(recognizer: recognizer, inLink: true, linkTap: open));
    // 底線只畫在字下面（Chrome 照每一段字畫，不畫在行內程式碼的內距上）。
    final ranges = <(int, int)>[];
    var at = start;
    for (final part in _parts.skip(first)) {
      final length = part is _TextPart ? part.text.length : 1;
      if (part is _TextPart) ranges.add((at, at + length));
      at += length;
    }
    // 鍵盤：`a[href]` 用 Tab 移得到、只認 Enter（空白鍵在瀏覽器裡是捲動頁面）；外框照連結的字的內容區、方角。
    if (_length > start) {
      targets.add(_Target(start, _length, onTap: open, space: false, font: linkStyle.text, unit: builder.px));
    }
    final underline = line?.lines == null || line!.lines!.contains('underline');
    if (ranges.isNotEmpty && underline) {
      decorations.add(
        _Decoration.line(
          ranges,
          color: line?.hasColor == true ? line!.color ?? color : color,
          offset: line?.offset ?? 2,
          thickness: line?.thickness ?? 1,
          dotted: line?.style == 'dotted',
        ),
      );
    }
  }

  /// 圖片：有 [_Builder.image] 時交給它畫（縮圖，讀不到時改畫 missing），不然畫成網頁端拿不到圖時的樣子
  /// （.md-image-missing：ImageOff 圖示加說明文字，沒有說明時是檔名）。量表格欄寬時照 missing 的大小算。
  void _image(md.Element node, _Style style) {
    final src = node.attributes['src'] ?? '';
    final alt = node.attributes['alt'] ?? '';
    var name = src;
    try {
      name = Uri.decodeFull(src).split(RegExp(r'[\\/]')).last;
    } on ArgumentError {
      name = src.split(RegExp(r'[\\/]')).last;
    }
    final label = alt.isNotEmpty ? alt : (name.isNotEmpty ? name : src);
    final painter = TextPainter(
      text: TextSpan(
        text: label,
        style: _even(TapText.sans(_missingText, height: _missingLine)),
      ),
      textDirection: TextDirection.ltr,
      locale: _locale,
    )..layout();
    // 外框：內距 2 8、1px 虛線框；外面 .md-image 的外距 4 6 4 0（都是 CSS 像素）。
    final px = builder.px;
    final size = Size(painter.width + (14 + 4 + 18 + 6) * px, _missingLine + (6 + 8) * px);
    painter.dispose();
    final missing = _ImageMissing(label: label, colors: _colors, px: px);
    final rich = builder.richImage;
    final image = builder.image;
    final Widget? child;
    if (src.isEmpty) {
      child = missing;
    } else if (rich != null) {
      child = rich((
        src: src,
        darkSrc: node.attributes['data-dark-src'],
        lightSrc: node.attributes['data-light-src'],
        alt: alt,
        widthPx: double.tryParse(node.attributes['data-width-px'] ?? ''),
        widthFraction: double.tryParse(node.attributes['data-width-frac'] ?? ''),
        inLink: style.inLink,
        onLinkTap: style.linkTap,
        missing: missing,
      ));
    } else {
      child = image == null ? missing : image(src, alt, missing);
    }
    // 不畫的圖整個拿掉，不留位置（只有這張圖的段落也不留空行，跟網頁端空的段落一樣：外距跟前後的合併）。
    if (child == null) return;
    _parts.add(_WidgetPart(child, size));
    _length += 1;
    _space = false;
  }

  /// 行內的公式（`.md-math`，「图表与公式」插件畫的）：跟周圍的字對齊基線，佔一個字。
  void _math(String tex, {required bool display, required _Style style}) {
    final draw = builder.formula;
    if (draw == null) {
      _text(tex, style.text, style.recognizer);
      return;
    }
    final size = style.size;
    _parts.add(_MathPart(draw(tex, display: display, style: style.text), Size(tex.length * size * 0.55, size * 1.4)));
    _length += 1;
    _space = false;
  }

  /// 目前這一處在這一行（[done] 時找到）。
  var _current = false;

  /// 內容加完了：拿掉最後的空白，標出搜尋的符合處。建立的順序就是畫的順序（表格的格子要到排版時才畫，符合處
  /// 在這裡先數好，照順序對得上）。
  void done() {
    // 段落最後的空白不畫（CSS 行尾的空白不佔位置）。
    final last = _parts.lastOrNull;
    if (last is _TextPart && last.text.endsWith(' ') && last.text != _glue) {
      last.text = last.text.substring(0, last.text.length - 1);
      _length -= 1;
    }
    final find = builder.find;
    if (find == null) return;
    // 佔位（行內程式碼的內距、圖片）算一個字，跟裝飾的位置一致。
    final plain = StringBuffer();
    for (final part in _parts) {
      plain.write(part is _TextPart ? part.text : '\uFFFC');
    }
    for (final (start, end) in findMatches(plain.toString(), find.query)) {
      final current = builder.found == find.current;
      builder.found++;
      // 底色照那一處的字型量高（行內程式碼是小一號的等寬字，CSS 的標示也只蓋到它的字框）。
      decorations.add(builder.hitBox(start, end, current: current, font: _fontAt(start) ?? style.text));
      if (!current) continue;
      _current = true;
      find.target?.range = (start, end);
      _recolor(start, end);
    }
  }

  /// 第 [offset] 個字所在的文字片段的字型。
  TextStyle? _fontAt(int offset) {
    var at = 0;
    for (final part in _parts) {
      final length = part is _TextPart ? part.text.length : 1;
      if (part is _TextPart && offset >= at && offset < at + length) return part.style;
      at += length;
    }
    return null;
  }

  /// 目前這一處的字換成深色：跨到的文字片段拆成前、中、後。
  void _recolor(int start, int end) {
    final out = <_Part>[];
    var at = 0;
    for (final part in _parts) {
      final length = part is _TextPart ? part.text.length : 1;
      if (part is _TextPart && at < end && at + length > start) {
        final from = math.max(0, start - at);
        final to = math.min(length, end - at);
        if (from > 0) out.add(_TextPart(part.text.substring(0, from), part.style, part.recognizer));
        out.add(_TextPart(part.text.substring(from, to), part.style.copyWith(color: findCurrentFg), part.recognizer));
        if (to < length) out.add(_TextPart(part.text.substring(to), part.style, part.recognizer));
      } else {
        out.add(part);
      }
      at += length;
    }
    _parts
      ..clear()
      ..addAll(out);
  }

  /// 畫好的內容；沒有字時傳回 null。
  TextSpan? span() {
    final lift = _parts.any((part) => part is _WidgetPart) ? _lift : (shift: 0.0, shrink: 0.0);
    if (_parts.every((part) => part is _TextPart && part.text.replaceAll(_glue, '').isEmpty)) return null;
    return TextSpan(
      style: style.text,
      children: [
        for (final part in _parts)
          switch (part) {
            _TextPart(:final text, style: final textStyle, :final recognizer) => TextSpan(
              text: text,
              style: textStyle,
              recognizer: recognizer,
              mouseCursor: recognizer == null ? null : SystemMouseCursors.click,
            ),
            _SpacePart(:final width) => WidgetSpan(
              alignment: PlaceholderAlignment.baseline,
              baseline: TextBaseline.alphabetic,
              child: SizedBox(width: width),
            ),
            _WidgetPart(:final child) => WidgetSpan(
              alignment: PlaceholderAlignment.top,
              child: _Lift(shift: lift.shift, shrink: lift.shrink, child: child),
            ),
            _MathPart(:final child) => WidgetSpan(
              alignment: PlaceholderAlignment.baseline,
              baseline: TextBaseline.alphabetic,
              child: child,
            ),
          },
      ],
    );
  }

  /// PlaceholderAlignment.top 讓佔位的上緣比行框的上緣低一些（strut 的上半個行距），行框也比佔位高一些；CSS 的
  /// vertical-align: top 對齊行框的上緣，行框跟最高的 inline-block 一樣高。直接量：兩個 100 高、中間隔一個空白、
  /// 擠成兩行的佔位（跟真的段落同樣的字型、strut 與行高設定），量第一個的上緣與每一行多出來的高度，佔位照這個往上提、
  /// 少報這麼多高度（[_Lift]），圖片與讀不到的圖才跟網頁端一樣高。
  ({double shift, double shrink}) get _lift {
    const box = PlaceholderDimensions(size: Size(10, 100), alignment: PlaceholderAlignment.top);
    final painter = TextPainter(
      text: TextSpan(
        style: style.text,
        children: const [
          WidgetSpan(alignment: PlaceholderAlignment.top, child: SizedBox()),
          TextSpan(text: ' '),
          WidgetSpan(alignment: PlaceholderAlignment.top, child: SizedBox()),
        ],
      ),
      textDirection: TextDirection.ltr,
      textHeightBehavior: _heightBehavior,
      strutStyle: strut,
      locale: _locale,
    )..setPlaceholderDimensions(const [box, box]);
    painter.layout(maxWidth: 15);
    final boxes = painter.inlinePlaceholderBoxes ?? const [];
    final lines = boxes.length == 2 && boxes[1].top > boxes[0].top ? 2 : 1;
    final shift = math.max(0.0, boxes.firstOrNull?.top ?? 0);
    final shrink = math.max(0.0, (painter.height - 100 * lines) / lines);
    painter.dispose();
    return (shift: shift, shrink: shrink);
  }

  /// 量表格欄寬用：每個佔位的大小（跟 [span] 的 WidgetSpan 一個對一個）。
  List<PlaceholderDimensions> get placeholders => [
    for (final part in _parts)
      if (part is _SpacePart)
        PlaceholderDimensions(
          size: Size(part.width, 0),
          alignment: PlaceholderAlignment.baseline,
          baseline: TextBaseline.alphabetic,
          baselineOffset: 0,
        )
      else if (part is _WidgetPart)
        PlaceholderDimensions(size: part.size, alignment: PlaceholderAlignment.top)
      else if (part is _MathPart)
        PlaceholderDimensions(
          size: part.size,
          alignment: PlaceholderAlignment.baseline,
          baseline: TextBaseline.alphabetic,
          baselineOffset: part.size.height * 0.8,
        ),
  ];

  /// 量表格欄寬用：最寬的圖片或公式（沒有時是 0）。
  double get solidWidth => _parts.fold(
    0,
    (width, part) => switch (part) {
      _WidgetPart(:final size) || _MathPart(:final size) => math.max(width, size.width),
      _ => width,
    },
  );

  Widget? widget({TextAlign align = TextAlign.start}) {
    final text = span();
    if (text == null) return null;
    final line = _Text(
      text,
      strut: strut,
      decorations: [for (final decoration in decorations) decoration.clamp(_length)],
      targets: [for (final target in targets) target.clamp(_length)],
      align: align,
      selection: _colors.selectionBg,
    );
    return keyed(line);
  }

  /// 目前這一處在這一行時掛上 [FindTarget.key]（對話視圖照它捲過去）。
  Widget keyed(Widget child) {
    final target = builder.find?.target;
    return _current && target != null ? KeyedSubtree(key: target.key, child: child) : child;
  }
}

/// 段落裡能用鍵盤移到的一段（網頁端 `code.md-file` 是 role="button"、tabindex="0"，連結是 `a[href]`）。位置跟
/// [_Decoration] 一樣是段落文字裡的第幾個字；外框上下照 [font] 的上伸、下伸再加 [pad]（行內程式碼的內距），左右照那幾個
/// 字（行內程式碼含左右的內距），圓角 [radius]，[unit] 是一個 CSS 像素多長（外框的粗細、距離照它）。
class _Target {
  const _Target(
    this.start,
    this.end, {
    required this.onTap,
    required this.space,
    required this.font,
    this.pad = 0,
    this.radius = 0,
    this.unit = 1,
  });

  final int start;
  final int end;
  final VoidCallback onTap;

  /// 空白鍵也按：檔案小膠囊是（網頁端 onKeyDown 收 Enter 與空白鍵）；連結只認 Enter。
  final bool space;
  final TextStyle font;
  final double pad;
  final double radius;
  final double unit;

  _Target clamp(int length) => _Target(
    math.min(start, length),
    math.min(end, length),
    onTap: onTap,
    space: space,
    font: font,
    pad: pad,
    radius: radius,
    unit: unit,
  );
}

/// 一段字裡的檔案小膠囊與連結各一個焦點（網頁端每一個都是 Tab 的一站）：照出現的順序排（OrderedTraversalPolicy），整段
/// 一組，照段落的位置跟對話裡其他的按鈕排。Enter 按下就打開（按住重複，網頁端的 keydown），檔案小膠囊的空白鍵也是按下就
/// 打開；用鍵盤移到時由 [builder] 畫外框（[KeyModality]：滑鼠點了不畫）。滑鼠、手指點連結照舊由字上的點擊處理，不拿焦點。
class _Targets extends StatefulWidget {
  const _Targets({required this.targets, required this.builder});

  final List<_Target> targets;

  /// [focused] 是用鍵盤移到的那一段（第幾個；沒有時 null）。
  final Widget Function(int? focused) builder;

  @override
  State<_Targets> createState() => _TargetsState();
}

class _TargetsState extends State<_Targets> {
  final _nodes = <TapFocusNode>[];

  /// 有焦點的那一段（不管是不是鍵盤操作）。
  int? _focused;

  void _sync() {
    while (_nodes.length < widget.targets.length) {
      _nodes.add(TapFocusNode(debugLabel: 'markdown 第 ${_nodes.length + 1} 个链接'));
    }
    while (_nodes.length > widget.targets.length) {
      _nodes.removeLast().dispose();
    }
  }

  @override
  void initState() {
    super.initState();
    KeyModality.instance.ensure();
    _sync();
  }

  @override
  void didUpdateWidget(_Targets old) {
    super.didUpdateWidget(old);
    _sync();
  }

  @override
  void dispose() {
    KeyModality.instance.keyboard.removeListener(_changed);
    for (final node in _nodes) {
      node.dispose();
    }
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _focusChange(int index, bool focused) {
    if (focused) {
      if (_focused == null) KeyModality.instance.keyboard.addListener(_changed);
      _focused = index;
    } else if (_focused == index) {
      _focused = null;
      KeyModality.instance.keyboard.removeListener(_changed);
    }
    if (mounted) setState(() {});
  }

  KeyEventResult _key(int index, FocusNode node, KeyEvent event) {
    // 焦點在裡面那一段時，按鍵也會往外傳到這一段（一個套一個）：只處理自己拿著焦點的。
    if (!node.hasPrimaryFocus || index >= widget.targets.length) return KeyEventResult.ignored;
    final target = widget.targets[index];
    final key = event.logicalKey;
    final enter = key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter;
    final space = target.space && key == LogicalKeyboardKey.space;
    if (!enter && !space) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    if (keys.isMetaPressed || keys.isControlPressed || keys.isAltPressed) return KeyEventResult.ignored;
    if (event is! KeyUpEvent) target.onTap();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final focused = _focused;
    var child = widget.builder(focused != null && KeyModality.instance.keyboard.value ? focused : null);
    for (var index = widget.targets.length - 1; index >= 0; index--) {
      final at = index;
      child = FocusTraversalOrder(
        order: NumericFocusOrder(at.toDouble()),
        child: Focus(
          focusNode: _nodes[at],
          includeSemantics: false,
          onFocusChange: (focused) => _focusChange(at, focused),
          onKeyEvent: (node, event) => _key(at, node, event),
          child: child,
        ),
      );
    }
    return FocusTraversalGroup(policy: OrderedTraversalPolicy(), child: child);
  }
}

/// 字底下或周圍要另外畫的東西：行內程式碼的圓角底色，或連結、檔案小膠囊的底線。位置是段落文字裡的第幾個字
/// （UTF-16，佔位算一個字）。
class _Decoration {
  _Decoration.box(
    int start,
    int end, {
    required Color this.color,
    required this.radius,
    required this.font,
    required this.pad,
    this.borderColor,
    this.borderWidth = 0,
  }) : ranges = [(start, end)],
       offset = 0,
       thickness = 1,
       dotted = false,
       line = false;

  _Decoration.line(
    this.ranges, {
    required Color this.color,
    required this.offset,
    this.thickness = 1,
    this.dotted = false,
  }) : radius = 0,
       font = null,
       pad = 0,
       borderColor = null,
       borderWidth = 0,
       line = true;

  const _Decoration._(
    this.ranges,
    this.color,
    this.radius,
    this.font,
    this.pad,
    this.offset,
    this.thickness,
    this.dotted,
    this.line,
    this.borderColor,
    this.borderWidth,
  );

  final List<(int, int)> ranges;
  final Color? color;
  final bool line;

  /// 底色的圓角、字型（底色的上下緣是這個字型的上伸、下伸再加 [pad]，CSS 行內元素的內容區加內距）。
  final double radius;
  final TextStyle? font;
  final double pad;

  /// 底線的上緣在基線下多少（text-underline-offset），點狀（dotted）時一點一格。
  final double offset;

  /// 底線的粗細（官方 1；主題的 text-decoration-thickness）。
  final double thickness;
  final bool dotted;

  /// 底色那一塊的框（主題的掛勾樣式給行內程式碼加的框；官方沒有）。
  final Color? borderColor;
  final double borderWidth;

  _Decoration clamp(int length) => _Decoration._(
    [
      for (final (start, end) in ranges)
        if (start < length) (start, math.min(end, length)),
    ],
    color,
    radius,
    font,
    pad,
    offset,
    thickness,
    dotted,
    line,
    borderColor,
    borderWidth,
  );
}

/// 一段字：外層有 SelectionArea 時可以選取；底色與底線另外畫（[_Decorated]）；拷貝時拿掉 WORD JOINER。
class _Text extends StatelessWidget {
  const _Text(
    this.span, {
    required this.strut,
    required this.selection,
    this.decorations = const [],
    this.targets = const [],
    this.align = TextAlign.start,
  });

  final TextSpan span;
  final StrutStyle strut;
  final Color selection;
  final List<_Decoration> decorations;

  /// 能用鍵盤移到的檔案小膠囊與連結（見 [_Targets]）。
  final List<_Target> targets;
  final TextAlign align;

  @override
  Widget build(BuildContext context) {
    // 行內程式碼以沒有子內容的 SizedBox 補留白，每個可選片段都來自同一個 RenderParagraph。
    final children = span.children;
    final inTextOrder =
        children != null &&
        children.any((s) => s is WidgetSpan) &&
        children.every((s) => s is! WidgetSpan || s.child is SizedBox && (s.child as SizedBox).child == null);
    return _SelectionGroup(
      key: ValueKey(inTextOrder),
      separator: '',
      inlineOrder: inTextOrder,
      child: Builder(
        builder: (context) {
          final text = RichText(
            text: span,
            strutStyle: strut,
            textAlign: align,
            textHeightBehavior: _heightBehavior,
            locale: _locale,
            textScaler: MediaQuery.textScalerOf(context),
            selectionRegistrar: SelectionContainer.maybeOf(context),
            selectionColor: selection,
          );
          final pixelRatio = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1;
          if (targets.isEmpty) {
            return _Decorated(decorations: decorations, strut: strut, pixelRatio: pixelRatio, child: text);
          }
          final ring = TapTheme.colorsOf(context).focusRing;
          return _Targets(
            targets: targets,
            builder: (focused) => _Decorated(
              decorations: decorations,
              strut: strut,
              pixelRatio: pixelRatio,
              targets: targets,
              focused: focused,
              ringColor: ring,
              child: text,
            ),
          );
        },
      ),
    );
  }
}

class _Decorated extends SingleChildRenderObjectWidget {
  const _Decorated({
    required this.decorations,
    required this.strut,
    required this.pixelRatio,
    this.targets = const [],
    this.focused,
    this.ringColor = const Color(0x00000000),
    required super.child,
  });

  final List<_Decoration> decorations;
  final StrutStyle strut;
  final double pixelRatio;

  /// 能用鍵盤移到的那幾段，與用鍵盤移到的是第幾段（畫焦點外框；沒有時 null）。
  final List<_Target> targets;
  final int? focused;
  final Color ringColor;

  @override
  _RenderDecorated createRenderObject(BuildContext context) => _RenderDecorated(decorations, strut, pixelRatio)
    ..targets = targets
    ..focused = focused
    ..ringColor = ringColor;

  @override
  void updateRenderObject(BuildContext context, _RenderDecorated renderObject) {
    renderObject
      ..decorations = decorations
      ..strut = strut
      ..pixelRatio = pixelRatio
      ..targets = targets
      ..focused = focused
      ..ringColor = ringColor;
  }
}

/// 一段字（RenderParagraph）的外框：
/// - 補回行高被取整的差額。Flutter 的排字（SkParagraph）把每一行的高度取成整數（22.4 畫成 22、18.228 畫成 18），
///   一則長回覆會越排越往上；照行數補回（理想的行高 − 實際的行高），段落的框就跟網頁端一樣高，第一行的位置不變。
/// - 在字底下畫行內程式碼的底色、上面畫底線。每一行的基線從 strut 高度的字框算：那種字框的頂端固定在基線上方
///   strut 的上伸處，跟這一行用了哪些字型無關。
class _RenderDecorated extends RenderProxyBox {
  _RenderDecorated(this._decorations, this._strut, this._pixelRatio);

  StrutStyle _strut;
  set strut(StrutStyle value) {
    if (value == _strut) return;
    _strut = value;
    markNeedsLayout();
  }

  List<_Decoration> _decorations;
  set decorations(List<_Decoration> value) {
    if (identical(value, _decorations)) return;
    _decorations = value;
    markNeedsLayout();
  }

  double _pixelRatio;
  set pixelRatio(double value) {
    if (value == _pixelRatio) return;
    _pixelRatio = value;
    markNeedsPaint();
  }

  List<_Target> _targets = const [];
  set targets(List<_Target> value) {
    if (identical(value, _targets)) return;
    _targets = value;
    markNeedsPaint();
  }

  int? _focused;
  set focused(int? value) {
    if (value == _focused) return;
    _focused = value;
    markNeedsPaint();
  }

  Color _ringColor = const Color(0x00000000);
  set ringColor(Color value) {
    if (value == _ringColor) return;
    _ringColor = value;
    markNeedsPaint();
  }

  /// 基線到 strut 字框頂端的距離（第一行量的，每一行都一樣）。
  double _strutAscent = 0;

  @override
  void performLayout() {
    final paragraph = child;
    if (paragraph is! RenderParagraph) {
      super.performLayout();
      return;
    }
    paragraph.layout(constraints, parentUsesSize: true);
    var height = paragraph.size.height;
    final line = _lineHeights(_strut, paragraph.textScaler);
    if (line.actual > 0 && line.ideal != line.actual) {
      height += _plainLines(paragraph, height, line) * (line.ideal - line.actual);
    }
    size = constraints.constrain(Size(paragraph.size.width, height));
    if (_decorations.isEmpty) return;
    final baseline = paragraph.getDistanceToBaseline(TextBaseline.alphabetic, onlyReal: true);
    final boxes = paragraph.getBoxesForSelection(
      TextSelection(baseOffset: 0, extentOffset: paragraph.text.toPlainText().length),
      boxHeightStyle: ui.BoxHeightStyle.strut,
    );
    if (baseline != null && boxes.isNotEmpty) _strutAscent = baseline - boxes.first.top;
  }

  /// 行高被取整、要補差額的行數。被行內程式碼這類撐高一點的行取整後多 1（網頁端那一行也比較高，只是沒有取整），不補。
  /// 放了圖片、讀不到的圖（[_Lift]）的行照佔位的高（網頁端也是那麼高），也不補：有這種佔位的段落一行一行量（每一行的框照
  /// 那一行最高的字算，純文字的行是理想或取整後的行高），其餘的照總高估行數（以前一律照總高估：放了兩張圖的一段 238 高
  /// 被高估成多行而多補間距，造成下一段位置偏移）。
  static int _plainLines(RenderParagraph paragraph, double height, ({double ideal, double actual}) line) {
    var lifted = false;
    paragraph.visitChildren((child) => lifted = lifted || _lifts(child));
    if (!lifted) {
      final lines = math.max(1, (height / line.actual).round());
      final grown = (height - lines * line.actual).round().clamp(0, lines);
      return lines - grown;
    }
    final boxes = paragraph.getBoxesForSelection(
      TextSelection(baseOffset: 0, extentOffset: paragraph.text.toPlainText().length),
      boxHeightStyle: ui.BoxHeightStyle.max,
    );
    final tops = <double, double>{};
    for (final box in boxes) {
      tops[box.top] = math.max(tops[box.top] ?? box.bottom, box.bottom);
    }
    bool plain(double size) => (size - line.actual).abs() < 0.3 || (size - line.ideal).abs() < 0.3;
    return tops.entries.where((entry) => plain(entry.value - entry.key)).length;
  }

  /// 這個行內元件是圖片、讀不到的圖（[_RenderLift]；Flutter 在行內元件外面另包一層照字的縮放，往下找幾層）。
  static bool _lifts(RenderObject node, [int depth = 0]) {
    if (node is _RenderLift) return true;
    if (depth >= 3) return false;
    var found = false;
    node.visitChildren((child) => found = found || _lifts(child, depth + 1));
    return found;
  }

  /// 一段字在每一行的左右與基線。
  List<({double left, double right, double baseline})> _fragments(RenderParagraph paragraph, int start, int end) {
    final boxes = paragraph.getBoxesForSelection(
      TextSelection(baseOffset: start, extentOffset: end),
      boxHeightStyle: ui.BoxHeightStyle.strut,
    );
    final lines = <({double left, double right, double baseline})>[];
    for (final box in boxes) {
      final baseline = box.top + _strutAscent;
      final last = lines.lastOrNull;
      if (last != null && (last.baseline - baseline).abs() < 0.5) {
        lines[lines.length - 1] = (
          left: math.min(last.left, box.left),
          right: math.max(last.right, box.right),
          baseline: last.baseline,
        );
      } else {
        lines.add((left: box.left, right: box.right, baseline: baseline));
      }
    }
    return lines;
  }

  /// 對齊裝置像素（Chrome 把裝飾線畫在整像素上）。
  double _snap(double value) => (value * _pixelRatio).roundToDouble() / _pixelRatio;

  @override
  void paint(PaintingContext context, Offset offset) {
    final paragraph = child;
    if (paragraph is! RenderParagraph) {
      super.paint(context, offset);
      return;
    }
    final scale = paragraph.textScaler.scale(100) / 100;
    for (final decoration in _decorations) {
      final font = decoration.font;
      if (decoration.line || font == null) continue;
      final metrics = _fontMetrics(font);
      final paint = Paint()..color = decoration.color!;
      for (final (start, end) in decoration.ranges) {
        for (final line in _fragments(paragraph, start, end)) {
          final rect = Rect.fromLTRB(
            line.left,
            line.baseline - (metrics.ascent + decoration.pad) * scale,
            line.right,
            line.baseline + (metrics.descent + decoration.pad) * scale,
          ).shift(offset);
          final rrect = RRect.fromRectAndRadius(rect, Radius.circular(decoration.radius));
          context.canvas.drawRRect(rrect, paint);
          final border = decoration.borderColor;
          if (border != null && decoration.borderWidth > 0) {
            // 框畫在那一塊裡面（border-box）。
            final half = decoration.borderWidth / 2;
            context.canvas.drawRRect(
              rrect.deflate(half),
              Paint()
                ..color = border
                ..style = PaintingStyle.stroke
                ..strokeWidth = decoration.borderWidth,
            );
          }
        }
      }
    }
    context.paintChild(paragraph, offset);
    for (final decoration in _decorations) {
      if (!decoration.line) continue;
      // 不做反鋸齒：底線與一點一點的點線落在整像素上（Chrome 也這樣畫）。以前點的位置不在整像素上，1 倍的畫面上每個點
      // 糊成兩格，檔案小膠囊的點線會看起來像一條淡實線。
      final paint = Paint()
        ..color = decoration.color!
        ..isAntiAlias = false;
      for (final (start, end) in decoration.ranges) {
        for (final line in _fragments(paragraph, start, end)) {
          final top = _snap(line.baseline + decoration.offset) + offset.dy;
          if (!decoration.dotted) {
            final thick = decoration.thickness == 1 ? 1.0 : math.max(1.0, _snap(decoration.thickness));
            context.canvas.drawRect(
              Rect.fromLTRB(line.left + offset.dx, top, line.right + offset.dx, top + thick),
              paint,
            );
            continue;
          }
          for (var x = line.left; x < line.right; x += 2) {
            context.canvas.drawRect(Rect.fromLTWH(x + offset.dx, top, 1, 1), paint);
          }
        }
      }
    }
    // 用鍵盤移到的那一段：外框（`:focus-visible` 的 outline）照它在每一行的框畫，行內元素跨行時每一行各一個框。
    final focused = _focused;
    if (focused != null && focused < _targets.length) {
      final target = _targets[focused];
      final metrics = _fontMetrics(target.font);
      final ring = FocusRingPainter(_ringColor, radius: target.radius, unit: target.unit);
      for (final line in _fragments(paragraph, target.start, target.end)) {
        final rect = Rect.fromLTRB(
          line.left,
          line.baseline - (metrics.ascent + target.pad) * scale,
          line.right,
          line.baseline + (metrics.descent + target.pad) * scale,
        ).shift(offset);
        context.canvas
          ..save()
          ..translate(rect.left, rect.top);
        ring.paint(context.canvas, rect.size);
        context.canvas.restore();
      }
    }
  }
}

final _lineCache = <(String?, double?, double?, bool?, double), ({double ideal, double actual})>{};

/// 測試用：清掉量字的快取（行高、上下伸與清單圓點的）。量的結果來自引擎排好的字，合併跑的測試（tool/test_all_group.dart）
/// 每個檔開始前清掉引擎的段落快取時一起清，不帶著前一個檔量的值。
@visibleForTesting
void clearMarkdownMetrics() {
  _lineCache.clear();
  _metricsCache.clear();
  _Bullet._cache.clear();
}

/// 一行字理想的高度（字級 × 行高）與 Flutter 實際排出來的高度（取過整數的）。
({double ideal, double actual}) _lineHeights(StrutStyle strut, TextScaler scaler) {
  final key = (strut.fontFamily, strut.fontSize, strut.height, strut.forceStrutHeight, scaler.scale(100));
  return _lineCache[key] ??= () {
    final size = strut.fontSize ?? 14;
    final painter = TextPainter(
      text: TextSpan(
        text: ' ',
        style: TextStyle(
          fontFamily: strut.fontFamily,
          fontSize: size,
          height: strut.height,
          leadingDistribution: TextLeadingDistribution.even,
        ),
      ),
      strutStyle: strut,
      textDirection: TextDirection.ltr,
      textHeightBehavior: _heightBehavior,
      locale: _locale,
      textScaler: scaler,
    )..layout();
    final actual = painter.height;
    painter.dispose();
    return (ideal: scaler.scale(size) * (strut.height ?? 1), actual: actual);
  }();
}

final _metricsCache = <(String?, double, FontWeight?), ({double ascent, double descent})>{};

/// 一種字型在一個字級的上伸與下伸（CSS 行內元素的內容區）。
({double ascent, double descent}) _fontMetrics(TextStyle style) {
  final key = (style.fontFamily, style.fontSize ?? 14, style.fontWeight);
  return _metricsCache[key] ??= () {
    final painter = TextPainter(
      text: TextSpan(
        text: 'x',
        style: TextStyle(
          fontFamily: style.fontFamily,
          fontSize: style.fontSize,
          fontWeight: style.fontWeight,
          fontVariations: style.fontVariations,
        ),
      ),
      textDirection: TextDirection.ltr,
      locale: _locale,
    )..layout();
    final line = painter.computeLineMetrics().first;
    painter.dispose();
    return (ascent: line.ascent, descent: line.descent);
  }();
}

/// 清單標記用的一行字：跟瀏覽器的 ::marker 一樣選不到、不會拷貝進去（不登記到選字）。
Widget _markerText(BuildContext context, String text, _Style style) => RichText(
  text: TextSpan(text: text, style: style.text),
  strutStyle: style.strut,
  textHeightBehavior: _heightBehavior,
  locale: _locale,
  textScaler: MediaQuery.textScalerOf(context),
  softWrap: false,
);

/// 有序清單的編號：「1. 」靠右，結尾的空格（不斷行的空格才不會被行尾吃掉）貼著內容；編號比左邊寬時往左超出。
class _Number extends StatelessWidget {
  const _Number(this.text, this.style);

  final String text;
  final _Style style;

  @override
  Widget build(BuildContext context) => OverflowBox(
    alignment: Alignment.topRight,
    minWidth: 0,
    maxWidth: double.infinity,
    fit: OverflowBoxFit.deferToChild,
    child: _markerText(context, '$text\u00A0', style),
  );
}

final _taskMarker = RegExp(r'^\[([ xX])\](?:[ \t]+|$)');

/// 解析 GFM 任務清單（`- [x] ` / `- [ ] `），回傳勾選狀態與移除前綴後的子節點列表（不修改既有 AST）。
({bool checked, List<md.Node> children})? _extractTask(List<md.Node> children) {
  if (children.isEmpty) return null;
  final first = children.first;
  if (first is md.Text) {
    final match = _taskMarker.firstMatch(first.text);
    if (match == null) return null;
    final rest = first.text.substring(match.end);
    return (
      checked: match[1]!.toLowerCase() == 'x',
      children: [if (rest.isNotEmpty) md.Text(rest), ...children.skip(1)],
    );
  }
  if (first is md.Element && first.tag == 'p') {
    final inner = first.children ?? const <md.Node>[];
    if (inner.isEmpty || inner.first is! md.Text) return null;
    final lead = inner.first as md.Text;
    final match = _taskMarker.firstMatch(lead.text);
    if (match == null) return null;
    final rest = lead.text.substring(match.end);
    final nextP = md.Element('p', [if (rest.isNotEmpty) md.Text(rest), ...inner.skip(1)])
      ..attributes.addAll(first.attributes);
    return (checked: match[1]!.toLowerCase() == 'x', children: [nextP, ...children.skip(1)]);
  }
  return null;
}

/// 無序清單的實心圓點。Chrome 不是畫字，是照字型的上伸算一個圓（Blink 的 ListMarker：直徑 (上伸×2/3+1)/2，
/// 右邊離內容 上伸×2/3+7，上緣在基線上方 上伸−3×(上伸−上伸×2/3)/2），這裡照同一個算法。
class _Bullet extends StatelessWidget {
  const _Bullet(this.style);

  final _Style style;

  static final _cache = <(String?, double, double, double), (double, int)>{};

  static (double, int) _measure(BuildContext context, _Style style) {
    final scaler = MediaQuery.textScalerOf(context);
    return _cache[(style.face.family, style.size, style.height, scaler.scale(100))] ??= () {
      final painter = TextPainter(
        text: TextSpan(text: ' ', style: style.text),
        strutStyle: style.strut,
        textDirection: TextDirection.ltr,
        textHeightBehavior: _heightBehavior,
        locale: _locale,
        textScaler: scaler,
      )..layout();
      final baseline = painter.computeDistanceToActualBaseline(TextBaseline.alphabetic);
      painter.dispose();
      // Blink 用取整過的字型上伸。
      return (
        baseline,
        (_fontMetrics(style.font.copyWith(fontWeight: FontWeight.w400)).ascent * scaler.scale(100) / 100).round(),
      );
    }();
  }

  @override
  Widget build(BuildContext context) {
    final (baseline, ascent) = _measure(context, style);
    return CustomPaint(
      painter: _BulletPainter(color: style.color, ascent: ascent, baseline: baseline),
      // 一個看不到的字：給這一列對齊用的基線（空字串的段落行高、基線跟有字的不一樣，會把整列撐高）。
      child: _markerText(context, '\u00A0', style),
    );
  }
}

/// GFM 任務清單（`- [x] ` / `- [ ] `）的複選框標記：與文字基線對齊且不參與選字。
class _TaskBox extends StatelessWidget {
  const _TaskBox({required this.checked, required this.style, required this.colors});

  final bool checked;
  final _Style style;
  final TapColors colors;

  @override
  Widget build(BuildContext context) {
    final (baseline, ascent) = _Bullet._measure(context, style);
    return Semantics(
      label: checked ? '已完成' : '未完成',
      excludeSemantics: true,
      child: CustomPaint(
        painter: _TaskBoxPainter(
          checked: checked,
          ascent: ascent,
          baseline: baseline,
          fontSize: style.size,
          borderColor: colors.mutedFg,
          fillColor: colors.brand,
          checkColor: colors.brandFg,
        ),
        child: _markerText(context, '\u00A0', style),
      ),
    );
  }
}

class _TaskBoxPainter extends CustomPainter {
  _TaskBoxPainter({
    required this.checked,
    required this.ascent,
    required this.baseline,
    required this.fontSize,
    required this.borderColor,
    required this.fillColor,
    required this.checkColor,
  });

  final bool checked;
  final int ascent;
  final double baseline;
  final double fontSize;
  final Color borderColor;
  final Color fillColor;
  final Color checkColor;

  @override
  void paint(Canvas canvas, Size size) {
    final side = (fontSize * 0.92).clamp(11.5, 15.5);
    final left = math.max(0.0, size.width - side - 5.5);
    final top = baseline - (ascent + side) / 2 + 1;
    final rect = Rect.fromLTWH(left, top, side, side);
    final rrect = RRect.fromRectAndRadius(rect, Radius.circular(math.max(2.5, side * 0.24)));
    if (checked) {
      canvas.drawRRect(rrect, Paint()..color = fillColor);
      final path = Path()
        ..moveTo(rect.left + side * 0.23, rect.top + side * 0.53)
        ..lineTo(rect.left + side * 0.43, rect.top + side * 0.72)
        ..lineTo(rect.left + side * 0.78, rect.top + side * 0.31);
      canvas.drawPath(
        path,
        Paint()
          ..color = checkColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(1.5, side * 0.13)
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );
    } else {
      canvas.drawRRect(
        rrect.deflate(0.65),
        Paint()
          ..color = borderColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.3,
      );
    }
  }

  @override
  bool shouldRepaint(_TaskBoxPainter old) =>
      old.checked != checked ||
      old.ascent != ascent ||
      old.baseline != baseline ||
      old.fontSize != fontSize ||
      old.borderColor != borderColor ||
      old.fillColor != fillColor ||
      old.checkColor != checkColor;
}

class _BulletPainter extends CustomPainter {
  _BulletPainter({required this.color, required this.ascent, required this.baseline});

  final Color color;
  final int ascent;
  final double baseline;

  @override
  void paint(Canvas canvas, Size size) {
    final offset = ascent * 2 ~/ 3;
    final width = (offset + 1) ~/ 2;
    final left = size.width - offset - 7;
    final top = baseline - ascent + 3 * (ascent - offset) ~/ 2;
    canvas.drawOval(Rect.fromLTWH(left, top, width.toDouble(), width.toDouble()), Paint()..color = color);
  }

  @override
  bool shouldRepaint(_BulletPainter old) => old.color != color || old.ascent != ascent || old.baseline != baseline;
}

/// 表格的一格。
class _Cell {
  _Cell(this.line, {required this.header, required this.align});

  final _Line line;
  final bool header;
  final TextAlign align;
}

/// 裡面的表格一律縮到放得下，不左右捲動：畫成圖片時（「复制为图片」）捲不動，超出的欄會被截掉。
class FitMarkdownTables extends InheritedWidget {
  const FitMarkdownTables({super.key, required super.child});

  static bool _of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<FitMarkdownTables>() != null;

  @override
  bool updateShouldNotify(FitMarkdownTables old) => false;
}

/// 一格表頭：格子多寬（含內距）、不換行的字多寬、一行多高。
typedef _HeaderBox = ({double width, double text, double line});

/// 表格的欄寬，依序看放不放得下：
/// 1. 每一欄都不換行：照內容的寬度。
/// 2. 每一欄都有可讀的寬度：剛好排滿，多出來的照（不換行的寬度−可讀的寬度）的比例分，內容長的欄分得多。
/// 3. 都不行：每一欄放寬到舒適的寬度，表格自己左右捲動。照原本的寬度擠進畫面，每一行只剩兩三個字，比捲動更難讀。
/// 兩種寬度都不超過那一欄不換行的寬度，只有短內容的欄（標籤、數字、表頭）因此不會折行。內容變長時三種寬度都不會變小，
/// 回覆輸出途中排法只會往後換，不會來回跳。框線 1px、相鄰的合成一條（border-collapse），外框一半在格子外。
class _TableView extends StatelessWidget {
  const _TableView({required this.rows, required this.colors, this.header, this.frame, this.content});

  final List<List<_Cell>> rows;
  final TapColors colors;

  /// 包住每一格表頭（連同內距）：點擊排序與箭頭。[_HeaderBox] 說那一格多寬、字排到哪裡。
  final Widget Function(int column, _HeaderBox box, Widget cell)? header;

  /// 包住整張表看得到的那一塊（放不下時是捲動區）；[content] 包在捲動區裡面，跟著內容走。
  final Widget Function(Widget table)? frame;
  final Widget Function(Widget table)? content;

  /// 格子的左右內距 11×2。
  static const _horizontal = 22.0;

  /// 可讀與舒適的寬度各是幾個中文字（隨字級改變）。英文單字、行內程式碼比可讀的寬度長時，那一欄跟著加寬到放得下整段，
  /// 最多到舒適的寬度；更長的才從中間斷開。
  static const _readable = 8;
  static const _comfortable = 14;

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final columns = rows.fold(0, (count, row) => math.max(count, row.length));
    if (columns == 0) return const SizedBox.shrink();
    final readable = List.filled(columns, _horizontal);
    final comfortable = List.filled(columns, _horizontal);
    final widest = List.filled(columns, _horizontal);
    final titles = List.filled(columns, 0.0);
    final spans = [
      for (final row in rows) [for (final cell in row) cell.line.span()],
    ];
    for (var r = 0; r < rows.length; r++) {
      for (var c = 0; c < rows[r].length; c++) {
        final span = spans[r][c];
        if (span == null) continue;
        final line = rows[r][c].line;
        final em = scaler.scale(line.style.size);
        final (:word, :solid, :full) = _measure(span, line, scaler, longest: _comfortable * em);
        // 圖片與公式斷不開，一定要放得下。
        final low = math.max(solid, word.clamp(_readable * em, _comfortable * em));
        final wide = math.max(solid, _comfortable * em);
        readable[c] = math.max(readable[c], math.min(full, low) + _horizontal);
        comfortable[c] = math.max(comfortable[c], math.min(full, wide) + _horizontal);
        widest[c] = math.max(widest[c], full + _horizontal);
        if (r == 0) titles[c] = full;
      }
    }
    final fit = FitMarkdownTables._of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        // 外框左右各 1px 邊框，欄寬加起來留出外框 2px。
        final available = constraints.maxWidth - 2;
        final widths = _widths(available, readable, comfortable, widest, fit: fit);
        final total = widths.fold(0.0, (sum, width) => sum + width) + 2;
        final table = Container(
          decoration: BoxDecoration(
            color: colors.panelBg,
            border: Border.all(color: colors.border),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusMd, 1)),
            child: Table(
              columnWidths: {for (var c = 0; c < columns; c++) c: FixedColumnWidth(widths[c])},
              border: TableBorder(horizontalInside: BorderSide(color: colors.border)),
              children: [
                for (var r = 0; r < rows.length; r++)
                  TableRow(
                    decoration: rows[r].any((cell) => cell.header) ? BoxDecoration(color: colors.surface) : null,
                    children: [
                      for (var c = 0; c < columns; c++)
                        _titled(
                          r,
                          c,
                          widths[c],
                          titles[c],
                          scaler,
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
                            child: c < rows[r].length && spans[r][c] != null
                                ? rows[r][c].line.keyed(
                                    _Text(
                                      spans[r][c]!,
                                      strut: rows[r][c].line.strut,
                                      decorations: [
                                        for (final decoration in rows[r][c].line.decorations)
                                          decoration.clamp(rows[r][c].line._length),
                                      ],
                                      targets: [
                                        for (final target in rows[r][c].line.targets)
                                          target.clamp(rows[r][c].line._length),
                                      ],
                                      align: rows[r][c].align,
                                      selection: colors.selectionBg,
                                    ),
                                  )
                                : const SizedBox.shrink(),
                          ),
                        ),
                    ],
                  ),
              ],
            ),
          ),
        );
        final group = _SelectionGroup(columns: columns, child: table);
        final grouped = content?.call(group) ?? group;
        // 太寬時只讓表格自己左右捲，頁面不會被撐寬，右側以漸隱遮罩提示可橫滑。
        if (total > constraints.maxWidth + 0.01) {
          final scroll = _HorizontalFadeScroll(fadeColor: colors.bg, child: grouped);
          return frame?.call(scroll) ?? scroll;
        }
        return Align(alignment: AlignmentDirectional.centerStart, child: frame?.call(grouped) ?? grouped);
      },
    );
  }

  Widget _titled(int row, int column, double width, double text, TextScaler scaler, Widget cell) {
    final header = this.header;
    if (header == null || row > 0 || column >= rows.first.length) return cell;
    final style = rows.first[column].line.style;
    return header(column, (width: width, text: text, line: scaler.scale(style.size) * style.height), cell);
  }

  static List<double> _widths(
    double available,
    List<double> readable,
    List<double> comfortable,
    List<double> widest, {
    required bool fit,
  }) {
    double sum(List<double> widths) => widths.fold(0, (sum, width) => sum + width);
    final low = sum(readable);
    final high = sum(widest);
    if (high <= available) return widest;
    if (low <= available) {
      final share = (available - low) / (high - low);
      return [for (final (c, width) in readable.indexed) width + (widest[c] - width) * share];
    }
    // 內距不縮，只縮內容。
    final padding = _horizontal * readable.length;
    if (fit && available > padding) {
      final share = (available - padding) / (low - padding);
      return [for (final width in readable) _horizontal + (width - _horizontal) * share];
    }
    // 一欄不比畫面寬：不然讀一格就要來回捲。
    return [for (final (c, width) in readable.indexed) math.max(width, math.min(comfortable[c], available))];
  }

  /// 一格內容的寬度，一次排版量完：[full] 是不換行的寬度；[word] 是最長的一段不該斷開的字（英文單字、不超過 [longest]
  /// 的行內程式碼、更長的路徑裡的一節；中文是一個字加上不能分開的標點）；[solid] 是最寬的圖片或公式。
  static ({double word, double solid, double full}) _measure(
    TextSpan span,
    _Line line,
    TextScaler scaler, {
    required double longest,
  }) {
    final painter = TextPainter(
      // 尾端接一個極小的空白：整格是同一種字型又沒有空白時（純中文大多是），引擎走捷徑，把整段的寬度當成 word。
      text: TextSpan(
        children: [
          span,
          const TextSpan(text: ' ', style: TextStyle(fontSize: 0.0001)),
        ],
      ),
      textDirection: TextDirection.ltr,
      textHeightBehavior: _heightBehavior,
      locale: _locale,
      textScaler: scaler,
      strutStyle: line.strut,
    )..setPlaceholderDimensions(line.placeholders);
    painter.layout();
    final solid = line.solidWidth;
    final full = painter.maxIntrinsicWidth;
    var word = painter.minIntrinsicWidth;
    // 引擎會在行內程式碼的空白與斜線處斷開，整段的寬度另外從排好的位置讀。
    for (final (start, end) in line.codes) {
      final boxes = painter.getBoxesForSelection(TextSelection(baseOffset: start, extentOffset: end));
      if (boxes.isEmpty) continue;
      final width = boxes.last.right - boxes.first.left;
      if (width <= longest) word = math.max(word, width);
    }
    painter.dispose();
    return (word: word.ceilToDouble(), solid: solid, full: full);
  }
}

/// 行內的佔位往上提 [shift]、少報 [shrink] 的高度（見 [_Line._lift]）：內容從上面 [shift] 的地方開始畫。
class _Lift extends SingleChildRenderObjectWidget {
  const _Lift({required this.shift, required this.shrink, required super.child});

  final double shift;
  final double shrink;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderLift(shift, shrink);

  @override
  void updateRenderObject(BuildContext context, _RenderLift renderObject) => renderObject
    ..shift = shift
    ..shrink = shrink;
}

class _RenderLift extends RenderShiftedBox {
  _RenderLift(this._shift, this._shrink) : super(null);

  double _shift;
  set shift(double value) {
    if (value == _shift) return;
    _shift = value;
    markNeedsLayout();
  }

  double _shrink;
  set shrink(double value) {
    if (value == _shrink) return;
    _shrink = value;
    markNeedsLayout();
  }

  Size _sized(Size child) => Size(child.width, math.max(0, child.height - _shrink));

  @override
  Size computeDryLayout(BoxConstraints constraints) =>
      child == null ? constraints.smallest : constraints.constrain(_sized(child!.getDryLayout(constraints.loosen())));

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    child.layout(constraints.loosen(), parentUsesSize: true);
    (child.parentData! as BoxParentData).offset = Offset(0, -_shift);
    size = constraints.constrain(_sized(child.size));
  }

  // 提上去的那一段也點得到。
  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    final top = -_shift;
    final bottom = (child?.size.height ?? size.height) - _shift;
    if (position.dx < 0 || position.dx >= size.width || position.dy < top || position.dy >= bottom) {
      return false;
    }
    if (hitTestChildren(result, position: position)) {
      result.add(BoxHitTestEntry(this, position));
      return true;
    }
    return false;
  }
}

/// 標記目前子樹位於與文字分行的獨立圖片列（由外層 [Wrap] 統一控制 `6 * px` 的行列間距與上緣對齊）；
/// [inLink] 為真時，外層已包好連結的焦點、語意與點擊，內層縮圖只繪製畫面、不重複掛點擊與焦點。
class MarkdownStandaloneImage extends InheritedWidget {
  const MarkdownStandaloneImage({super.key, this.inLink = false, required super.child});

  final bool inLink;

  static bool standaloneOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MarkdownStandaloneImage>() != null;

  static bool inLinkOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MarkdownStandaloneImage>()?.inLink ?? false;

  @override
  bool updateShouldNotify(MarkdownStandaloneImage old) => inLink != old.inLink;
}

/// 回覆裡拿不到的圖（網頁端的 .md-image-missing）：ImageOff 圖示加說明文字，1px 虛線框、圓角 6、muted-fg、12.5×縮放。
class _ImageMissing extends StatelessWidget {
  const _ImageMissing({required this.label, required this.colors, this.px = 1});

  final String label;
  final TapColors colors;

  /// 一個 CSS 像素多長（滑鼠操作時 desktopPx）。
  final double px;

  @override
  Widget build(BuildContext context) {
    final standalone = MarkdownStandaloneImage.standaloneOf(context);
    final box = CustomPaint(
      painter: _DashedBorder(color: colors.border, radius: TapSizes.radiusXs * 6 / 5 * px),
      child: Padding(
        // 1 的虛線框加上內距 2 8。
        padding: EdgeInsets.symmetric(horizontal: 9 * px, vertical: 3 * px),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            TapIconView(TapIcon.imageOff, size: 14 * px, color: colors.mutedFg),
            SizedBox(width: 4 * px),
            Flexible(
              child: Text(
                label,
                style: _even(TapText.sans(_missingText, height: _missingLine, color: colors.mutedFg)),
              ),
            ),
          ],
        ),
      ),
    );
    if (standalone) return box;
    return Padding(
      // 行內排法（表格單元格或檔案預覽）保留 `.md-image` 的外距 4 6 4 0。
      padding: EdgeInsets.fromLTRB(0, 4 * px, 6 * px, 4 * px),
      child: box,
    );
  }
}

/// 讀不到的圖的說明字（`.md-image-missing`）：`calc(12.5 * var(--u))`、行高跟回覆一樣是 1.6。以前寫成 12.5、行高 20
/// （沒乘 --u），手機上那個小框高 1.4（網頁端 24.6）。
const _missingText = 12.5 * 13 / 14;
const _missingLine = _missingText * 1.6;

class _DashedBorder extends CustomPainter {
  _DashedBorder({required this.color, required this.radius});

  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final outline = Path()
      ..addRRect(RRect.fromRectAndRadius((Offset.zero & size).deflate(0.5), Radius.circular(innerRadius(radius, 0.5))));
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    for (final metric in outline.computeMetrics()) {
      for (var at = 0.0; at < metric.length; at += 6) {
        canvas.drawPath(metric.extractPath(at, math.min(at + 3, metric.length)), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DashedBorder old) => old.color != color || old.radius != radius;
}

/// 選字時把一組可選的內容接起來：整則回覆的各段字之間接換行（段落、標題、清單項、引用都是），一段字裡的幾截（被行內
/// 程式碼的佔位切開的）直接接上，表格同一列的格子之間接 tab、列之間接換行；拿掉 WORD JOINER。只在這三層分組：
/// 巢狀的選字容器每畫完一格才往上登記一層，層數少，回覆一出現就選得到。
class _SelectionGroup extends StatefulWidget {
  const _SelectionGroup({
    super.key,
    required this.child,
    this.separator = '\n',
    this.columns = 0,
    this.inlineOrder = false,
  });

  final Widget child;
  final String separator;

  /// 表格的欄數（0 不是表格）。
  final int columns;
  final bool inlineOrder;

  @override
  State<_SelectionGroup> createState() => _SelectionGroupState();
}

class _SelectionGroupState extends State<_SelectionGroup> {
  late final _delegate = _JoinDelegate(widget.separator, widget.columns, widget.inlineOrder);

  @override
  void didUpdateWidget(_SelectionGroup oldWidget) {
    super.didUpdateWidget(oldWidget);
    _delegate
      ..separator = widget.separator
      ..columns = widget.columns;
  }

  @override
  void dispose() {
    _delegate.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SelectionContainer(delegate: _delegate, child: widget.child);
}

class _JoinDelegate extends StaticSelectionContainerDelegate {
  _JoinDelegate(this.separator, this.columns, bool inlineOrder) : _indices = inlineOrder ? {} : null;

  // RenderParagraph 在原文改變時移除舊片段，再依新原文順序一併登記。只在同段有佔位時保留次序；
  // 若按多行片段的外框排序，它會包住前一段文字並先收到拖選事件。表格、圖片等仍照畫面上的次序。
  final Map<Selectable, int>? _indices;
  int _next = 0;
  @override
  Comparator<Selectable> get compareOrder {
    final indices = _indices;
    return indices == null ? super.compareOrder : (a, b) => indices[a]!.compareTo(indices[b]!);
  }

  @override
  void remove(Selectable selectable) {
    super.remove(selectable);
    _indices?.remove(selectable);
  }

  String separator;
  int columns;

  // 子項目在畫完一格之後才併進來、再往上登記；閒著（沒有要畫的格）時排一格，不然要等到下一次重畫才登記完，
  // 那之前長按選不到字。
  @override
  void add(Selectable selectable) {
    _indices?[selectable] = _next++;
    super.add(selectable);
    _ensureFrame();
  }

  @override
  void didChangeSelectables() {
    super.didChangeSelectables();
    _ensureFrame();
  }

  void _ensureFrame() {
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.idle) SchedulerBinding.instance.scheduleFrame();
  }

  @override
  SelectedContent? getSelectedContent() {
    final out = StringBuffer();
    int? last;
    for (var i = 0; i < selectables.length; i++) {
      final content = selectables[i].getSelectedContent();
      if (content == null) continue;
      if (last != null) {
        out.write(columns > 0 ? (i ~/ columns == last ~/ columns ? '\t' : '\n') : separator);
      }
      out.write(content.plainText);
      last = i;
    }
    if (last == null) return null;
    return SelectedContent(plainText: out.toString().replaceAll(_glue, ''));
  }
}

/// cjk-friendly 的 isCjkBase 在 U+1100 以上的結果：「起-迄:類別」（十六進位），1 是中日韓的字、0 不確定（東亞寬度是
/// 曖昧的）；不在表裡的不是。用 markdown-it-cjk-friendly 3 的判斷（get-east-asian-width 1.7 的寬度、Unicode 的
/// Emoji_Presentation 與諺文）在 node 裡逐字算出來的，執行時不必再查 Unicode 屬性。
const _cjkRanges =
    '1100-11ff:1,2010:0,2013-2016:0,2018-2019:0,201c-201d:0,2020-2022:0,2024-2027:0,2030:0,2032-2033:0,'
    '2035:0,203b:0,203e:0,2074:0,207f:0,2081-2084:0,20a9:1,20ac:0,2103:0,2105:0,2109:0,2113:0,2116:0,'
    '2121-2122:0,2126:0,212b:0,2153-2154:0,215b-215e:0,2160-216b:0,2170-2179:0,2189:0,2190-2199:0,'
    '21b8-21b9:0,21d2:0,21d4:0,21e7:0,2200:0,2202-2203:0,2207-2208:0,220b:0,220f:0,2211:0,2215:0,221a:0,'
    '221d-2220:0,2223:0,2225:0,2227-222c:0,222e:0,2234-2237:0,223c-223d:0,2248:0,224c:0,2252:0,'
    '2260-2261:0,2264-2267:0,226a-226b:0,226e-226f:0,2282-2283:0,2286-2287:0,2295:0,2299:0,22a5:0,22bf:0,'
    '2312:0,2329-232a:1,2460-24e9:0,24eb-254b:0,2550-2573:0,2580-258f:0,2592-2595:0,25a0-25a1:0,'
    '25a3-25a9:0,25b2-25b3:0,25b6-25b7:0,25bc-25bd:0,25c0-25c1:0,25c6-25c8:0,25cb:0,25ce-25d1:0,'
    '25e2-25e5:0,25ef:0,2605-2606:0,2609:0,260e-260f:0,261c:0,261e:0,2630-2637:1,2640:0,2642:0,'
    '2660-2661:0,2663-2665:0,2667-266a:0,266c-266d:0,266f:0,268a-268f:1,269e-269f:0,26bf:0,26c6-26cd:0,'
    '26cf-26d3:0,26d5-26e1:0,26e3:0,26e8-26e9:0,26eb-26f1:0,26f4:0,26f6-26f9:0,26fb-26fc:0,26fe-26ff:0,'
    '273d:0,2776-277f:0,2b56-2b59:0,2e80-2e99:1,2e9b-2ef3:1,2f00-2fd5:1,2ff0-303e:1,3041-3096:1,'
    '3099-30ff:1,3105-312f:1,3131-318e:1,3190-31e5:1,31ef-321e:1,3220-3247:1,3248-324f:0,3250-a48c:1,'
    'a490-a4c6:1,a960-a97c:1,ac00-d7a3:1,d7b0-d7c6:1,d7cb-d7fb:1,e000-f8ff:0,f900-faff:1,fe00-fe0f:0,'
    'fe10-fe19:1,fe30-fe52:1,fe54-fe66:1,fe68-fe6b:1,ff01-ffbe:1,ffc2-ffc7:1,ffca-ffcf:1,ffd2-ffd7:1,'
    'ffda-ffdc:1,ffe0-ffe6:1,ffe8-ffee:1,fffd:0,16fe0-16fe4:1,16ff0-16ff6:1,17000-18cda:1,18cff-18d20:1,'
    '18d80-18df2:1,18e00-19191:1,191a0-191d2:1,1aff0-1aff3:1,1aff5-1affb:1,1affd-1affe:1,1b000-1b128:1,'
    '1b132:1,1b150-1b152:1,1b155:1,1b164-1b168:1,1b170-1b2fb:1,1d300-1d356:1,1d360-1d376:1,1f100-1f10a:0,'
    '1f110-1f12d:0,1f130-1f169:0,1f170-1f18d:0,1f18f-1f190:0,1f19b-1f1ac:0,1f1ae:1,1f200:1,1f202:1,'
    '1f210-1f219:1,1f21b-1f22e:1,1f230-1f231:1,1f237:1,1f23b:1,1f240-1f248:1,1f260-1f265:1,1f6d9:1,'
    '1f7da:1,1fa8b-1fa8d:1,1facc:1,1fadd:1,1faeb:1,1faf9-1fafa:1,20000-2fffd:1,30000-3fffd:1,'
    'e0100-e01ef:0,f0000-ffffd:0,100000-10fffd:0';

int _countPreElements(Iterable<md.Node> nodes) {
  var total = 0;
  for (final node in nodes) {
    if (node is md.Element) {
      if (node.tag == 'pre') total++;
      final kids = node.children;
      if (kids != null && kids.isNotEmpty) total += _countPreElements(kids);
    }
  }
  return total;
}

/// 純文字結構化表格（供互動式卡片 `Table` 元件直接復用 Markdown 表格的欄寬、橫向捲動、分享縮窄與選字規則；文字只當純文字，不解析連結與 HTML）。
class MarkdownPlainTable extends StatelessWidget {
  const MarkdownPlainTable({
    super.key,
    required this.headers,
    required this.rows,
    this.alignments = const [],
    this.fontSize,
    this.highlightQuery = '',
  });

  final List<String> headers;
  final List<List<String>> rows;
  final List<TextAlign> alignments;
  final double? fontSize;
  final String highlightQuery;

  @override
  Widget build(BuildContext context) {
    final colors = TapTheme.colorsOf(context);
    final size = fontSize ?? ChatText.sizeOf(context);
    final face = ChatText.faceOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final recognizers = <GestureRecognizer>[];
    final builder = _Builder(
      colors: colors,
      size: size,
      px: px,
      face: face,
      highlight: null,
      formula: null,
      files: false,
      onFile: (_, _, _) {},
      onLink: (_) {},
      recognizers: recognizers,
    );
    final baseStyle = _Style(face: face, size: size * 0.92, height: 1.6, color: colors.fg);
    final headStyle = baseStyle.copyWith(weight: FontWeight.w600);
    TextAlign alignAt(int c) => c < alignments.length ? alignments[c] : TextAlign.left;

    _Cell buildCell(String rawText, {required bool header, required TextAlign align}) {
      final cellStyle = header ? headStyle : baseStyle;
      final line = _Line(builder, cellStyle)..add([md.Text(rawText)], cellStyle);
      if (highlightQuery.isNotEmpty) {
        final spanText = line.span()?.toPlainText() ?? '';
        if (spanText.isNotEmpty) {
          for (final (start, end) in findMatches(spanText, highlightQuery)) {
            line.decorations.add(builder.hitBox(start, end, current: false, font: cellStyle.text));
          }
        }
      }
      return _Cell(line, header: header, align: align);
    }

    final builtRows = <List<_Cell>>[
      if (headers.isNotEmpty)
        [for (final (c, text) in headers.indexed) buildCell(text, header: true, align: alignAt(c))],
      for (final row in rows) [for (final (c, text) in row.indexed) buildCell(text, header: false, align: alignAt(c))],
    ];
    return _TableView(rows: builtRows, colors: colors);
  }
}

/// 一段 Markdown 畫出來有幾處符合搜尋（對話視圖從資料數，跟畫出來時標示的一致）：照畫的方式走一遍（不畫）。
/// [math] 未指定時自動跟隨 [markdownPlugins] 是否啟用公式外掛，避免搜尋計數與公式渲染脫節。
int markdownFindCount(String text, String query, {bool? math}) {
  if (query.isEmpty) return 0;
  final plugins = markdownPlugins.value;
  final useMath = math ?? (plugins.math != null);
  final recognizers = <GestureRecognizer>[];
  final builder = _Builder(
    colors: TapColors.light,
    size: 14,
    face: TapText.ui,
    highlight: null,
    formula: useMath ? (_, {required display, required style}) => const SizedBox.shrink() : null,
    blocks: plugins.blocks,
    blockSearchText: plugins.blockSearchText,
    unclosedFence: _hasUnclosedFence(text),
    files: false,
    onFile: (_, _, _) {},
    onLink: (_) {},
    recognizers: recognizers,
    find: (query: query, current: null, target: null),
  )..build(parseMarkdown(text, math: useMath));
  for (final recognizer in recognizers) {
    recognizer.dispose();
  }
  return builder.found;
}

/// 有搜尋符合處的一段字（對話裡你的訊息、步驟的摘要與輸出、提醒…；網頁端 [data-find] 的內容）：符合處畫底色，
/// 目前這一處實心、字換成深色並掛上 [FindTarget.key]。[spans] 是原本的上色（例如命令的語法色），沒有時照 [style]。
/// [lead] 是畫在前面、不算進搜尋的字（命令區塊的 `$ `）：符合處的位置照它的長度往後挪。
/// 沒有搜尋或沒有符合處時照原本的元件畫（見對話視圖），這裡只畫有符合處的。
class FindText extends StatelessWidget {
  const FindText(this.text, {super.key, required this.block, required this.style, this.spans, this.lead});

  final String text;
  final String block;
  final TextStyle style;
  final List<InlineSpan>? spans;
  final TextSpan? lead;

  @override
  Widget build(BuildContext context) {
    final colors = TapTheme.colorsOf(context);
    final find = ChatFindScope.of(context);
    final decorations = <_Decoration>[];
    (int, int)? current;
    final font = style.copyWith(height: 1, leadingDistribution: TextLeadingDistribution.even);
    final shift = lead?.text?.length ?? 0;
    if (find != null) {
      for (final (index, (start, end)) in findMatches(text, find.query).indexed) {
        final isCurrent = find.isCurrent(block, index);
        decorations.add(
          _Decoration.box(
            start + shift,
            end + shift,
            color: isCurrent ? colors.warning : colors.warning.withValues(alpha: 0.34),
            radius: 0,
            font: font,
            pad: 0,
          ),
        );
        if (isCurrent) current = (start, end);
      }
    }
    final children = <InlineSpan>[?lead];
    var at = 0;
    for (final span in spans ?? [TextSpan(text: text)]) {
      if (span is! TextSpan) {
        children.add(span);
        at += 1;
        continue;
      }
      final value = span.text ?? '';
      final length = value.length;
      final range = current;
      if (range != null && at < range.$2 && at + length > range.$1) {
        final from = math.max(0, range.$1 - at);
        final to = math.min(length, range.$2 - at);
        if (from > 0) children.add(TextSpan(text: value.substring(0, from), style: span.style));
        children.add(
          TextSpan(
            text: value.substring(from, to),
            style: (span.style ?? const TextStyle()).copyWith(color: findCurrentFg),
          ),
        );
        if (to < length) children.add(TextSpan(text: value.substring(to), style: span.style));
      } else {
        children.add(span);
      }
      at += length;
    }
    final line = _Text(
      TextSpan(style: _even(style), children: children),
      strut: StrutStyle(
        fontFamily: style.fontFamily,
        fontFamilyFallback: style.fontFamilyFallback,
        fontSize: style.fontSize,
        height: style.height,
        leadingDistribution: TextLeadingDistribution.even,
      ),
      decorations: decorations,
      selection: colors.selectionBg,
    );
    if (current == null || find == null) return line;
    // 對話視圖照這個範圍在段落裡找位置：段落的開頭多了 [lead]。
    find.target.range = (current.$1 + shift, current.$2 + shift);
    return KeyedSubtree(key: find.target.key, child: line);
  }
}

/// 計算程式碼區塊每個邏輯行在 [text] 中的起始字元偏移量，供左側行號槽對齊自動折行後的真實視覺位置。
List<int> codeBlockLineStarts(String text) {
  if (text.isEmpty) return const [];
  final starts = <int>[0];
  for (var i = 0; i < text.length; i++) {
    if (text.codeUnitAt(i) == 0x0A) {
      starts.add(i + 1);
    }
  }
  return starts;
}

/// 程式碼區塊預設收起門檻與收起時保留的行數。
const _codeCollapseThreshold = 28;
const _codePreviewLines = 18;

/// 橫向可捲動容器：內容超出可視寬度且尚未捲到底時，在右側繪製漸隱遮罩提示可橫滑。
class _HorizontalFadeScroll extends StatefulWidget {
  const _HorizontalFadeScroll({required this.fadeColor, required this.child});

  final Color fadeColor;
  final Widget child;

  @override
  State<_HorizontalFadeScroll> createState() => _HorizontalFadeScrollState();
}

class _HorizontalFadeScrollState extends State<_HorizontalFadeScroll> {
  final _controller = ScrollController();
  var _showRightFade = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_sync);
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void didUpdateWidget(_HorizontalFadeScroll old) {
    super.didUpdateWidget(old);
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void dispose() {
    _controller
      ..removeListener(_sync)
      ..dispose();
    super.dispose();
  }

  void _sync() {
    if (!mounted || !_controller.hasClients) return;
    final position = _controller.position;
    final show = position.maxScrollExtent > 1 && position.pixels < position.maxScrollExtent - 1;
    if (show != _showRightFade) setState(() => _showRightFade = show);
  }

  void _scheduleSync() {
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
    } else {
      _sync();
    }
  }

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      NotificationListener<ScrollMetricsNotification>(
        onNotification: (_) {
          _scheduleSync();
          return false;
        },
        child: SingleChildScrollView(controller: _controller, scrollDirection: Axis.horizontal, child: widget.child),
      ),
      if (_showRightFade)
        Positioned(
          top: 0,
          right: 0,
          bottom: 0,
          width: 24,
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [widget.fadeColor.withValues(alpha: 0), widget.fadeColor.withValues(alpha: 0.92)],
                ),
              ),
            ),
          ),
        ),
    ],
  );
}

/// 對話模式程式碼區塊卡片：頂部工具列顯示語言、長區塊行數與「横滚 / 折行」「收起 / 展开」「复制」按鈕，
/// 超過 28 行預設僅展示前 18 行並附底部展開／快捷複製列。工具列外層以 [SelectionContainer.disabled] 隔離，
/// 確保跨段落拖選文字時不會誤將語言名稱或按鈕文字選進剪貼簿。
class _CodeBlockCard extends StatefulWidget {
  const _CodeBlockCard({
    required this.language,
    required this.rawText,
    required this.px,
    required this.pad,
    required this.fg,
    required this.bg,
    required this.border,
    required this.success,
    required this.decoration,
    required this.clipRadius,
    required this.lineStarts,
    required this.previewLineStarts,
    required this.numberStyle,
    required this.strut,
    this.fullCode,
    this.fullCodeBuilder,
    this.fullCodeCacheKey,
    required this.previewCode,
    required this.forceExpand,
  });

  final String language;
  final String rawText;
  final double px;

  /// 左右內距。
  final double pad;
  final Color fg;
  final Color bg;
  final Color border;
  final Color success;
  final Decoration decoration;
  final BorderRadius clipRadius;
  final List<int> lineStarts;
  final List<int>? previewLineStarts;
  final TextStyle numberStyle;
  final StrutStyle strut;
  final Widget? fullCode;
  final Widget Function()? fullCodeBuilder;
  final Object? fullCodeCacheKey;
  final Widget? previewCode;
  final bool forceExpand;

  @override
  State<_CodeBlockCard> createState() => _CodeBlockCardState();
}

class _CodeBlockCardState extends State<_CodeBlockCard> {
  var _copied = false;
  late var _expanded = widget.forceExpand;
  var _horizontal = false;
  var _hover = false;
  Timer? _reset;
  Widget? _fullCodeCache;

  bool get _isLong => widget.previewCode != null && widget.previewLineStarts != null;

  Widget _resolveFullCode() => widget.fullCode ?? (_fullCodeCache ??= widget.fullCodeBuilder!());

  @override
  void didUpdateWidget(_CodeBlockCard old) {
    super.didUpdateWidget(old);
    if (widget.forceExpand && !old.forceExpand) _expanded = true;
    if (widget.fullCode != null ||
        widget.fullCodeCacheKey != old.fullCodeCacheKey ||
        widget.rawText != old.rawText ||
        widget.language != old.language) {
      _fullCodeCache = null;
    }
  }

  @override
  void dispose() {
    _reset?.cancel();
    super.dispose();
  }

  void _copy() {
    unawaited(Clipboard.setData(ClipboardData(text: widget.rawText)));
    _reset?.cancel();
    setState(() => _copied = true);
    _reset = Timer(const Duration(milliseconds: 1800), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final k = widget.px;
    final touch = UiScale.touchOf(context);
    final label = widget.language.trim().isEmpty ? '代码' : widget.language.trim();
    final muted = widget.fg.withValues(alpha: 0.62);
    final isLong = _isLong;
    final collapsed = isLong && !_expanded;
    final remaining = widget.lineStarts.length - _codePreviewLines;
    final activeCode = collapsed ? widget.previewCode! : _resolveFullCode();
    final activeLineStarts = collapsed ? widget.previewLineStarts! : widget.lineStarts;

    final gutterChild = _horizontal
        ? _HorizontalFadeScroll(
            fadeColor: widget.bg,
            child: Padding(
              padding: EdgeInsets.only(right: widget.pad),
              child: activeCode,
            ),
          )
        : activeCode;

    return MouseRegion(
      opaque: false,
      onEnter: touch ? null : (_) => setState(() => _hover = true),
      onExit: touch ? null : (_) => setState(() => _hover = false),
      child: DecoratedBox(
        decoration: widget.decoration,
        child: ClipRRect(
          borderRadius: widget.clipRadius,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              SelectionContainer.disabled(
                child: Container(
                  padding: EdgeInsets.fromLTRB(widget.pad, touch ? 3 : 7 * k, 7 * k, 0),
                  child: Row(
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            Flexible(
                              child: Text(
                                label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TapText.mono(11.0 * k, height: 15.5 * k, weight: FontWeight.w500, color: muted),
                              ),
                            ),
                            if (isLong) ...[
                              SizedBox(width: 6 * k),
                              Text(
                                '${widget.lineStarts.length} 行',
                                style: TapText.sans(
                                  10.5 * k,
                                  height: 15.0 * k,
                                  color: widget.fg.withValues(alpha: 0.48),
                                  letterSpacing: noSpacing,
                                ).copyWith(fontFeatures: const [ui.FontFeature.tabularFigures()]),
                              ),
                            ],
                          ],
                        ),
                      ),
                      HoverReveal(
                        shown: touch || _hover || _copied,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 2 * k,
                          children: [
                            if (isLong)
                              _CodeHeaderButton(
                                px: k,
                                touch: touch,
                                fg: widget.fg,
                                icon: TapIcon.arrowLeftRight,
                                label: _horizontal ? '折行' : '横滚',
                                semantics: _horizontal ? '切换为自动折行' : '切换为横向滚动',
                                onTap: () => setState(() => _horizontal = !_horizontal),
                              ),
                            if (isLong)
                              _CodeHeaderButton(
                                px: k,
                                touch: touch,
                                fg: widget.fg,
                                icon: _expanded ? TapIcon.chevronUp : TapIcon.chevronDown,
                                label: _expanded ? '收起' : '展开',
                                semantics: _expanded ? '收起代码' : '展开全部代码',
                                onTap: () => setState(() => _expanded = !_expanded),
                              ),
                            _CodeHeaderButton(
                              px: k,
                              touch: touch,
                              fg: widget.fg,
                              activeColor: _copied ? widget.success : null,
                              icon: _copied ? TapIcon.check : TapIcon.copy,
                              stroke: _copied ? 2.1 : 1.75,
                              label: _copied ? '已复制' : '复制',
                              semantics: _copied ? '已复制代码' : '复制代码',
                              onTap: _copy,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(isLong ? 0 : widget.pad, 5 * k, _horizontal ? 0 : widget.pad, 13 * k),
                child: isLong
                    ? _CodeBlockGutter(
                        lineStarts: activeLineStarts,
                        numberStyle: widget.numberStyle,
                        strut: widget.strut,
                        dividerColor: widget.border.withValues(alpha: 0.65),
                        px: k,
                        padLeft: widget.pad,
                        child: gutterChild,
                      )
                    : gutterChild,
              ),
              if (collapsed)
                SelectionContainer.disabled(
                  child: Container(
                    padding: EdgeInsets.fromLTRB(widget.pad - 7 * k, touch ? 3 : 4 * k, 7 * k, touch ? 3 : 4 * k),
                    decoration: BoxDecoration(
                      border: Border(
                        top: BorderSide(color: widget.border.withValues(alpha: 0.75), width: k),
                      ),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: _CodeHeaderButton(
                              px: k,
                              touch: touch,
                              fg: widget.fg,
                              icon: TapIcon.chevronDown,
                              label: '展开剩余 $remaining 行',
                              semantics: '展开剩余 $remaining 行代码',
                              onTap: () => setState(() => _expanded = true),
                            ),
                          ),
                        ),
                        _CodeHeaderButton(
                          px: k,
                          touch: touch,
                          fg: widget.fg,
                          activeColor: _copied ? widget.success : null,
                          icon: _copied ? TapIcon.check : TapIcon.copy,
                          stroke: _copied ? 2.1 : 1.75,
                          label: _copied ? '已复制' : '复制',
                          semantics: _copied ? '已复制代码' : '复制代码',
                          onTap: _copy,
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CodeHeaderButton extends StatefulWidget {
  const _CodeHeaderButton({
    required this.px,
    required this.touch,
    required this.fg,
    required this.icon,
    required this.label,
    required this.semantics,
    required this.onTap,
    this.activeColor,
    this.stroke,
    this.menu = false,
  });

  final double px;
  final bool touch;
  final Color fg;
  final Color? activeColor;
  final TapIcon icon;
  final double? stroke;

  /// 空的時候只有圖示。
  final String label;
  final String semantics;
  final VoidCallback onTap;

  /// 點擊會打開選單：字後面一個小箭頭。
  final bool menu;

  @override
  State<_CodeHeaderButton> createState() => _CodeHeaderButtonState();
}

class _CodeHeaderButtonState extends State<_CodeHeaderButton> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final k = widget.px;
    final active = widget.activeColor;
    final actionColor = active ?? (_hover ? widget.fg : widget.fg.withValues(alpha: 0.72));
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusXs * k,
      unit: k,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: Semantics(
          container: true,
          button: true,
          label: widget.semantics,
          onTap: widget.onTap,
          excludeSemantics: true,
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: widget.touch ? 34 : 0),
              child: Center(
                widthFactor: 1,
                child: AnimatedContainer(
                  duration: TapMotion.fast,
                  padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: widget.touch ? 5 : 3 * k),
                  decoration: BoxDecoration(
                    color: active != null
                        ? active.withValues(alpha: 0.14)
                        : _hover
                        ? widget.fg.withValues(alpha: 0.09)
                        : const Color(0x00000000),
                    borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 4 * k,
                    children: [
                      TapIconView(widget.icon, size: 12.5 * k, stroke: widget.stroke, color: actionColor),
                      if (widget.label.isNotEmpty)
                        Text(
                          widget.label,
                          style: TapText.sans(
                            11.0 * k,
                            height: 15.0 * k,
                            weight: FontWeight.w500,
                            color: actionColor,
                            letterSpacing: noSpacing,
                          ),
                        ),
                      if (widget.menu) TapIconView(TapIcon.chevronDown, size: 10 * k, color: actionColor),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 程式碼區塊左側行號槽：把程式碼子元件往右推移，並在繪製層依子樹 [RenderParagraph] 的實際排版行高畫出右對齊行號。
/// 如此長行在窄螢幕自動折行時行號依然精準對齊每一邏輯行首行，且使用者拖選程式碼時絕不會選到行號。
class _CodeBlockGutter extends SingleChildRenderObjectWidget {
  const _CodeBlockGutter({
    required this.lineStarts,
    required this.numberStyle,
    required this.strut,
    required this.dividerColor,
    required this.px,
    required this.padLeft,
    required super.child,
  });

  final List<int> lineStarts;
  final TextStyle numberStyle;
  final StrutStyle strut;
  final Color dividerColor;
  final double px;

  /// 行號左邊留多少（跟標題列的字對齊）。
  final double padLeft;

  @override
  _RenderCodeBlockGutter createRenderObject(BuildContext context) => _RenderCodeBlockGutter(
    lineStarts,
    numberStyle,
    strut,
    dividerColor,
    px,
    padLeft,
    MediaQuery.textScalerOf(context),
  );

  @override
  void updateRenderObject(BuildContext context, _RenderCodeBlockGutter renderObject) {
    renderObject
      ..lineStarts = lineStarts
      ..numberStyle = numberStyle
      ..strut = strut
      ..dividerColor = dividerColor
      ..px = px
      ..padLeft = padLeft
      ..textScaler = MediaQuery.textScalerOf(context);
  }
}

class _RenderCodeBlockGutter extends RenderShiftedBox {
  _RenderCodeBlockGutter(
    this._lineStarts,
    this._numberStyle,
    this._strut,
    this._dividerColor,
    this._px,
    this._padLeft,
    this._textScaler,
  ) : super(null);

  List<int> _lineStarts;
  set lineStarts(List<int> value) {
    if (identical(value, _lineStarts)) return;
    _lineStarts = value;
    markNeedsLayout();
  }

  TextStyle _numberStyle;
  set numberStyle(TextStyle value) {
    if (value == _numberStyle) return;
    _numberStyle = value;
    markNeedsLayout();
  }

  StrutStyle _strut;
  set strut(StrutStyle value) {
    if (value == _strut) return;
    _strut = value;
    markNeedsLayout();
  }

  Color _dividerColor;
  set dividerColor(Color value) {
    if (value == _dividerColor) return;
    _dividerColor = value;
    markNeedsPaint();
  }

  double _px;
  set px(double value) {
    if (value == _px) return;
    _px = value;
    markNeedsLayout();
  }

  double _padLeft;
  set padLeft(double value) {
    if (value == _padLeft) return;
    _padLeft = value;
    markNeedsLayout();
  }

  TextScaler _textScaler;
  set textScaler(TextScaler value) {
    if (value == _textScaler) return;
    _textScaler = value;
    markNeedsLayout();
  }

  double _gutterWidth = 0;
  double _numberRight = 0;
  double _dividerX = 0;

  double _measureGutter() {
    final digits = math.max(2, '${_lineStarts.length}'.length);
    final probe = TextPainter(
      text: TextSpan(text: '8' * digits, style: _numberStyle),
      strutStyle: _strut,
      textDirection: TextDirection.ltr,
      textScaler: _textScaler,
      textHeightBehavior: _heightBehavior,
    );
    try {
      probe.layout();
      final padRight = 9 * _px;
      final codeGap = 10 * _px;
      _numberRight = _padLeft + probe.width;
      _dividerX = _numberRight + padRight;
      return (_dividerX + _px + codeGap).ceilToDouble();
    } finally {
      probe.dispose();
    }
  }

  static RenderParagraph? _findParagraph(RenderObject? root) {
    if (root == null) return null;
    if (root is RenderParagraph) return root;
    RenderParagraph? found;
    root.visitChildren((child) {
      found ??= _findParagraph(child);
    });
    return found;
  }

  @override
  void performLayout() {
    _gutterWidth = _measureGutter();
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    final maxW = constraints.maxWidth.isFinite ? math.max(0.0, constraints.maxWidth - _gutterWidth) : double.infinity;
    final minW = math.max(0.0, constraints.minWidth - _gutterWidth);
    child.layout(
      BoxConstraints(
        minWidth: math.min(minW, maxW),
        maxWidth: maxW,
        minHeight: constraints.minHeight,
        maxHeight: constraints.maxHeight,
      ),
      parentUsesSize: true,
    );
    (child.parentData! as BoxParentData).offset = Offset(_gutterWidth, 0);
    size = constraints.constrain(Size(_gutterWidth + child.size.width, child.size.height));
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    final canvas = context.canvas;
    // 繪製行號槽右側細分隔線
    final linePaint = Paint()
      ..color = _dividerColor
      ..strokeWidth = _px;
    final dx = offset.dx + _dividerX + _px * 0.5;
    canvas.drawLine(Offset(dx, offset.dy), Offset(dx, offset.dy + size.height), linePaint);

    final paragraph = _findParagraph(child);
    if (paragraph == null || _lineStarts.isEmpty) return;

    final transform = paragraph.getTransformTo(this);
    final painter = TextPainter(
      strutStyle: _strut,
      textDirection: TextDirection.ltr,
      textScaler: _textScaler,
      textHeightBehavior: _heightBehavior,
    );
    try {
      for (var i = 0; i < _lineStarts.length; i++) {
        final caret = paragraph.getOffsetForCaret(TextPosition(offset: _lineStarts[i]), Rect.zero);
        final local = MatrixUtils.transformPoint(transform, Offset(0, caret.dy));
        painter
          ..text = TextSpan(text: '${i + 1}', style: _numberStyle)
          ..layout();
        painter.paint(canvas, Offset(offset.dx + _numberRight - painter.width, offset.dy + local.dy));
      }
    } finally {
      painter.dispose();
    }
  }
}
