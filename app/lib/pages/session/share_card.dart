// 「复制为图片」畫的那張卡片，與把它畫成 PNG。對應 web/src/chatImage.ts 的 turnsImage、fillImages 與 styles.css 的
// `.share-card` 那一段（沿用對話的 `.chat-user`、`.bubble`、`.chat-assistant`、`.md`）。數字照網頁端量的
// （app/tool/spec/measure.mjs 的 share 情境加 CARD=1）：640 寬，字號固定、不跟介面縮放與對話字號走（圖片在哪裡看都一樣大），
// 顏色跟著現在的主題。要畫哪些部分、一輪畫成哪幾塊在 logic/chat_image.dart。
// 畫法：卡片在畫面外的一棵元件樹裡排版（ui/offscreen.dart），太高時從最早的一輪拿掉，再照倍數畫成圖、編成 PNG。
//
// 跟網頁端的差別：
// - 行高取整數（SkParagraph）：17px 的 22.95 畫成 23、13px 的 19.5 畫成 20，卡片會高一點點。
// - 很大的卡片：網頁端最少照 1 倍畫（超過 1600 萬像素時 iOS 的 Safari 畫不出來）；這裡讓整張不超過 1600 萬像素、每邊
//   不超過 16384（GPU 的上限），超過時照比例縮小（logic/chat_image.dart 的 shareScale）。
// - 回覆裡引用的圖：網頁端是段落裡的一塊（上下外距 8，跟前後的外距合併）；這裡是段落裡獨佔一行的圖，上面留 8。
// - 程式碼、公式與 Mermaid 圖表照對話裡接上的插件畫（MarkdownView 讀 markdownPlugins）：網頁端截圖前等插件畫好（最多
//   6 秒，過了時間的照原文），這裡排版時就畫好，不必等。圖的大小照 mermaid_flutter 排，跟網頁端的 mermaid.js 不同（流程圖、
//   時序圖都比較矮）。
// - 網頁端圖裡「附图 N 张」常常折成兩行（modern-screenshot 把元素的寬度照頁面量到的寫死，圖裡的字稍寬就折行），
//   這裡照頁面上的樣子排成一行。
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:markdown/markdown.dart' as md;

import '../../logic/chat_image.dart';
import '../../logic/chat_images.dart' show ChatImageRef;
import '../../logic/export_chat.dart';
import '../../logic/transcript.dart' show duration;
import '../../theme/theme.dart';
import '../../ui/image_size.dart' show imageSizeOf;
import '../../ui/markdown.dart' show FitMarkdownTables, MarkdownView, parseMarkdown;
import '../../ui/offscreen.dart';

/// 卡片的內距（`.share-card`：上 26、左右 28、下 28）。
const _pad = EdgeInsets.fromLTRB(28, 26, 28, 28);

/// 卡片裡內容的寬。
const _inner = shareCardWidth - 56;

/// 畫好的圖片（網頁端的 RenderedImage）：PNG、預覽直接畫的圖（不必再解碼）、畫進去幾輪（太長時只有最後幾輪）。
class RenderedImage {
  RenderedImage({required this.png, required this.image, required this.kept, required this.total});

  final Uint8List png;
  final ui.Image image;
  final int kept;
  final int total;

  void dispose() => image.dispose();
}

/// 拿一張圖（要登入）；拿不到就丟錯，那張不畫。
typedef ShareImageLoader = Future<Uint8List> Function(ChatImageRef ref);

/// 把 [turns] 照 [parts] 畫成圖片（turnsImage）：顏色照 [theme]，開了「图片」時用 [load] 拿圖。
Future<RenderedImage> renderShareImage({
  required ExportMeta meta,
  required List<ExportTurn> turns,
  required ImageParts parts,
  required TapTheme theme,
  ShareImageLoader? load,
}) async {
  final cards = [for (final turn in turns) ?cardTurn(turn, parts)];
  final images = parts[SharePart.images] && load != null ? await _loadImages(cards, load) : <String, ui.Image>{};
  final screen = Offscreen(width: shareCardWidth);
  try {
    Widget card(int kept, String? note, double ratio) => _Scope(
      theme: theme,
      ratio: ratio,
      child: ShareCard(
        meta: parts[SharePart.title] ? meta : null,
        turns: cards.sublist(cards.length - kept),
        note: note,
        images: images,
      ),
    );
    // 太高時從最早的一輪拿掉，至少留一輪；拿掉之後在標題底下註明。
    var kept = cards.length;
    var size = screen.layout(card(kept, null, 2));
    while (size.height > shareMaxHeight && kept > 1) {
      kept -= 1;
      size = screen.layout(card(kept, null, 2));
    }
    final note = kept < cards.length ? '对话较长，图片只包含最后 $kept 轮' : null;
    final ratio = shareScale(size.width, size.height);
    // 行內程式碼的底色照像素對齊：倍數不是 2 時照實際的倍數重排一次。
    if (note != null || ratio != 2) size = screen.layout(card(kept, note, ratio));
    final image = await screen.toImage(shareScale(size.width, size.height));
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw StateError('没能生成图片');
      return RenderedImage(png: data.buffer.asUint8List(), image: image, kept: kept, total: cards.length);
    } catch (_) {
      image.dispose();
      rethrow;
    }
  } finally {
    screen.dispose();
    for (final image in images.values) {
      image.dispose();
    }
  }
}

/// 拿到並解碼要畫進去的圖（fillImages）：鍵是 [ChatImageRef.key]；拿不到、解不開的不在裡面（那張不畫）。
Future<Map<String, ui.Image>> _loadImages(List<CardTurn> cards, ShareImageLoader load) async {
  final refs = <String, ChatImageRef>{};
  void markdown(String text, String? uuid) {
    if (uuid == null) return;
    for (final src in _markdownImages(parseMarkdown(text))) {
      if (!shareMarkdownImage(src)) continue;
      final ref = ChatImageRef(uuid: uuid, src: src);
      refs[ref.key] = ref;
    }
  }

  for (final card in cards) {
    for (final block in card.blocks) {
      switch (block) {
        case CardPrompt(:final images):
          for (final ref in images) {
            refs[ref.key] = ref;
          }
        case CardReply(:final text, :final uuid):
          markdown(text, uuid);
        case CardProcess(:final lines):
          for (final line in lines) {
            if (line is ProcessStep) {
              for (final ref in line.images) {
                refs[ref.key] = ref;
              }
            } else if (line is ProcessSay) {
              markdown(line.text, line.uuid);
            }
          }
        case CardInsert() || CardPlan() || CardOutput():
          break;
      }
    }
  }
  final loaded = await Future.wait([
    for (final MapEntry(:key, :value) in refs.entries)
      () async {
        try {
          final bytes = await load(value);
          final size = await imageSizeOf(bytes);
          final int? targetWidth = size.width > 1200 || size.height > 1200
              ? (size.width >= size.height ? 1200 : (size.width * 1200 / size.height).round().clamp(1, 1200))
              : null;
          final codec = targetWidth == null
              ? await ui.instantiateImageCodec(bytes)
              : await ui.instantiateImageCodec(bytes, targetWidth: targetWidth);
          try {
            return (key, (await codec.getNextFrame()).image);
          } finally {
            codec.dispose();
          }
        } catch (_) {
          return (key, null);
        }
      }(),
  ]);
  return {for (final (key, image) in loaded) key: ?image};
}

/// Markdown 裡寫的圖（跟 MarkdownView 同一個解析，照出現的順序）。
Iterable<String> _markdownImages(List<md.Node> nodes) sync* {
  for (final node in nodes) {
    if (node is! md.Element) continue;
    if (node.tag == 'img') yield node.attributes['src'] ?? '';
    yield* _markdownImages(node.children ?? const []);
  }
}

/// 畫面外那棵樹的外層：不跟系統的字級縮放、照畫的倍數對齊像素，顏色照主題。
class _Scope extends StatelessWidget {
  const _Scope({required this.theme, required this.ratio, required this.child});

  final TapTheme theme;
  final double ratio;
  final Widget child;

  @override
  Widget build(BuildContext context) => MediaQuery(
    data: MediaQueryData(size: const Size(shareCardWidth, shareMaxHeight), devicePixelRatio: ratio),
    child: Directionality(
      textDirection: TextDirection.ltr,
      child: TapTheme(
        colors: theme.colors,
        shadows: theme.shadows,
        dark: theme.dark,
        tones: theme.tones,
        look: theme.look,
        child: DefaultTextStyle(
          style: TextStyle(
            color: theme.colors.fg,
            fontSize: 14,
            fontFamily: TapText.sansFamily,
            fontFamilyFallback: TapText.sansFallback,
            decoration: TextDecoration.none,
          ),
          child: child,
        ),
      ),
    ),
  );
}

/// 內文字，字在行高裡上下置中（CSS 的半行距）。
TextStyle _sans(double size, double height, Color color, {FontWeight weight = FontWeight.w400}) => TapText.sans(
  size,
  height: height,
  weight: weight,
  color: color,
).copyWith(leadingDistribution: TextLeadingDistribution.even);

/// 一塊與它上下的外距（CSS 相鄰的上下外距取大的：外距合併）。
typedef _Piece = ({Widget child, double top, double bottom});

/// 依序疊起來，兩塊之間是上一塊的下外距與下一塊的上外距取大的。
List<Widget> _stack(List<_Piece> pieces) => [
  for (final (index, piece) in pieces.indexed) ...[
    if (index > 0) SizedBox(height: math.max(pieces[index - 1].bottom, piece.top)),
    piece.child,
  ],
];

/// 卡片（`.share-card`）：標題列（[meta] 是 null 時不畫）、一輪一輪，輪與輪之間一條線。[images] 是拿到的圖（鍵是
/// [ChatImageRef.key]），沒有的那張不畫。[note] 是太長、拿掉前面幾輪時的說明。
class ShareCard extends StatelessWidget {
  const ShareCard({super.key, this.meta, required this.turns, this.note, this.images = const {}});

  final ExportMeta? meta;
  final List<CardTurn> turns;
  final String? note;
  final Map<String, ui.Image> images;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final meta = this.meta;
    final note = this.note;
    final pieces = <_Piece>[];
    if (meta != null) {
      // 標題列（`.share-card-head`）：標題 17、600、行高 1.35；底下一行 12 的淡字；下面一條線，跟第一輪隔 20。
      pieces.add((
        child: Container(
          padding: const EdgeInsets.only(bottom: 14),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: c.border)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(meta.title, style: _sans(17, 22.95, c.fg, weight: FontWeight.w600)),
              const SizedBox(height: 4),
              Text(metaLine(meta), style: _sans(12, 18, c.mutedFg)),
              if (note != null) ...[const SizedBox(height: 4), Text(note, style: _sans(12, 18, c.mutedFg))],
            ],
          ),
        ),
        top: 0,
        bottom: 20,
      ));
    } else if (note != null) {
      pieces.add((child: Text(note, style: _sans(12, 18, c.mutedFg)), top: 4, bottom: 0));
    }
    for (final (index, turn) in turns.indexed) {
      final section = _section(context, turn);
      if (index == 0) {
        // 第一輪：裡面第一塊的上外距穿出來，跟標題列的下外距合併。
        pieces.add(section);
      } else {
        // 之後每一輪（`.export-turn + .export-turn`）：上外距 22、一條線、上內距 22（裡面第一塊的上外距不再穿出來）。
        pieces.add((
          child: Container(
            padding: EdgeInsets.only(top: 22 + section.top),
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: c.border)),
            ),
            child: section.child,
          ),
          top: 22,
          bottom: section.bottom,
        ));
      }
    }
    // 第一塊的上外距、最後一塊的下外距碰到卡片的內距，不再合併，留在裡面。高度照內容。
    return Container(
      width: shareCardWidth,
      color: c.bg,
      padding: _pad,
      child: FitMarkdownTables(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (pieces.isNotEmpty) SizedBox(height: pieces.first.top),
            ..._stack(pieces),
            if (pieces.isNotEmpty) SizedBox(height: pieces.last.bottom),
          ],
        ),
      ),
    );
  }

  /// 一輪（`.export-turn`）：裡面的塊照順序疊起來，第一塊的上外距與最後一塊的下外距交給外層合併。
  _Piece _section(BuildContext context, CardTurn turn) {
    final c = TapTheme.colorsOf(context);
    final pieces = <_Piece>[];
    CardBlock? previous;
    for (final block in turn.blocks) {
      pieces.add(switch (block) {
        CardPrompt() => (child: _prompt(context, block), top: 0, bottom: 14),
        // 插入當前回合的話：跟上一塊多隔一點（`.share-card .chat-user.is-queued` 的上外距 12）。
        CardInsert(:final text) => (
          child: _UserBlock(text: text, meta: '插入当前回合', metaColor: c.brand),
          top: 12,
          bottom: 14,
        ),
        // 接連兩則回答之間隔 12（`.chat-assistant + .chat-assistant`）。
        CardReply(:final text, :final uuid) => (
          child: MarkdownView(text, fontSize: 14, image: _markdownImage(uuid, _inner)),
          top: previous is CardReply ? 12 : 0,
          bottom: 0,
        ),
        CardPlan() => (child: _Plan(block, image: _markdownImage(null, _inner)), top: 10, bottom: 10),
        CardOutput(:final text) => (child: _Output(text), top: 10, bottom: 10),
        CardProcess(:final lines) => (child: _process(context, lines), top: 2, bottom: 14),
      });
      previous = block;
    }
    if (turn.end.isNotEmpty) {
      pieces.add((child: Text(turn.end, style: _sans(12, 18, c.mutedFg)), top: 12, bottom: 0));
    }
    if (pieces.isEmpty) return (child: const SizedBox.shrink(), top: 0, bottom: 0);
    return (
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: _stack(pieces)),
      top: pieces.first.top,
      bottom: pieces.last.bottom,
    );
  }

  /// 你的提問：氣泡靠右；開了「图片」時附圖靠右排在下面（拿不到的不畫，一張都沒有時整排拿掉），不然寫「附图 N 张」。
  Widget _prompt(BuildContext context, CardPrompt block) {
    final shown = [for (final ref in block.images) ?images[ref.key]];
    if (shown.isNotEmpty) {
      return _UserBlock(
        text: block.text,
        below: Padding(
          padding: const EdgeInsets.only(top: 6),
          child: _Pictures(shown, maxWidth: _inner, end: true),
        ),
      );
    }
    return _UserBlock(text: block.text, meta: block.count > 0 ? '附图 ${block.count} 张' : null);
  }

  /// 工作過程（`.share-process`）：左邊 2 寬的線、左內距 12，一行一行隔 7，字 13、fg-2。
  Widget _process(BuildContext context, List<ProcessLine> lines) {
    final c = TapTheme.colorsOf(context);
    const width = _inner - 14;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 2, 0, 2),
      decoration: BoxDecoration(
        border: Border(left: BorderSide(color: c.border, width: 2)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (index, line) in lines.indexed) ...[
            if (index > 0) const SizedBox(height: 7),
            switch (line) {
              ProcessThought() => _Thought(line),
              ProcessStep() => _StepRow(
                line,
                images: [for (final ref in line.images) ?images[ref.key]],
                maxWidth: width,
              ),
              ProcessMore(:final count) => Text('还有 $count 步', style: _sans(12, 18, c.mutedFg)),
              // 中途說的話：字 13、行高 1.5、fg-2（`.share-say.md`）。
              ProcessSay(:final text, :final uuid) => MarkdownView(
                text,
                fontSize: 13,
                lineHeight: 1.5,
                color: c.fg2,
                image: _markdownImage(uuid, width),
              ),
              // 通知（`.export-notice`）：上下外距 10（在 flex 裡，不跟間隔合併）、12.5 的淡字。
              ProcessNotice(:final text) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Text(text, style: _sans(12.5, 18.75, c.mutedFg)),
              ),
            },
          ],
        ],
      ),
    );
  }

  /// 回覆引用的圖（markdownHtml、`.md .share-image`）：開了「图片」、讀得到紀錄那一行（[uuid]）的本機路徑，拿到了就交由
  /// [MarkdownView] 與文字分行繪製（同段相鄰圖片並排換行）；其餘的整個拿掉且不佔位、不留空行。
  Widget? Function(String src, String alt, Widget missing) _markdownImage(String? uuid, double maxWidth) =>
      (src, alt, missing) {
        if (uuid == null || !shareMarkdownImage(src)) return null;
        final image = images[ChatImageRef(uuid: uuid, src: src).key];
        if (image == null) return null;
        return _Picture(image, maxWidth: maxWidth);
      };
}

/// 一則你的話（`.chat-user`）：氣泡靠右（最寬 86%），底下一行小字（[meta]）或一排圖（[below]），隔 4。
class _UserBlock extends StatelessWidget {
  const _UserBlock({required this.text, this.meta, this.metaColor, this.below});

  final String text;
  final String? meta;
  final Color? metaColor;
  final Widget? below;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final meta = this.meta;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        // 氣泡（`.bubble`）：內距 9 14、圓角與對話氣泡一致（含右下 4px 尾角）；陰影照主題。
        Container(
          constraints: const BoxConstraints(maxWidth: _inner * 0.86),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          decoration: insetBox(
            BoxDecoration(
              color: c.bubble,
              borderRadius: () {
                final lg = TapSizes.radiusLg;
                final bubbleRadius = lg == TapLengths.official.radiusLg ? 14.0 : math.max(0.0, lg);
                return BorderRadius.only(
                  topLeft: Radius.circular(bubbleRadius),
                  topRight: Radius.circular(bubbleRadius),
                  bottomLeft: Radius.circular(bubbleRadius),
                  bottomRight: Radius.circular(math.min(4.0, bubbleRadius)),
                );
              }(),
              boxShadow: theme.shadows.bubbleShadow.orNull,
            ),
            theme.shadows.bubbleInset,
          ),
          child: Text(text, style: _sans(14, 21, c.bubbleFg)),
        ),
        if (meta != null) ...[
          const SizedBox(height: 4),
          // `.bubble-meta`：11.5 的淡字（插入當前回合是品牌色）。
          Text(meta, style: _sans(11.5, 17.25, metaColor ?? c.mutedFg)),
        ],
        if (below case final below?) ...[const SizedBox(height: 4), below],
      ],
    );
  }
}

/// 一排圖（`.share-images`）：隔 6、放不下換行；你的附圖靠右（`.is-end`）。
class _Pictures extends StatelessWidget {
  const _Pictures(this.images, {required this.maxWidth, this.end = false});

  final List<ui.Image> images;
  final double maxWidth;
  final bool end;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: maxWidth,
    child: Wrap(
      alignment: end ? WrapAlignment.end : WrapAlignment.start,
      spacing: 6,
      runSpacing: 6,
      children: [for (final image in images) _Picture(image, maxWidth: maxWidth)],
    ),
  );
}

/// 一張圖（`.share-image img`）：不放大，最寬 [maxWidth]、最高 280（含 1 的框），照比例縮小；1 的框、圓角 8。
class _Picture extends StatelessWidget {
  const _Picture(this.image, {required this.maxWidth});

  final ui.Image image;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final width = image.width.toDouble();
    final height = image.height.toDouble();
    return LayoutBuilder(
      builder: (context, constraints) {
        final limit = constraints.maxWidth.isFinite ? math.min(maxWidth, constraints.maxWidth) : maxWidth;
        final safeMax = math.max(2.0, limit);
        final scale = [1.0, (safeMax - 2) / width, 278 / height].reduce(math.min);
        return Container(
          width: width * scale + 2,
          height: height * scale + 2,
          decoration: BoxDecoration(
            border: Border.all(color: c.border),
            borderRadius: BorderRadius.circular(TapSizes.radiusSm),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusSm, 1)),
            child: RawImage(image: image, fit: BoxFit.fill, filterQuality: FilterQuality.medium),
          ),
        );
      },
    );
  }
}

/// 思考（`.share-step` 裡的「思考」）：有字時字接在下一行（淡字，最多六行）；沒有字時寫想了多久。
class _Thought extends StatelessWidget {
  const _Thought(this.line);

  final ProcessThought line;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final label = _sans(13, 19.5, c.fg, weight: FontWeight.w600);
    if (line.text.isNotEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('思考', style: label),
          Text(line.text, maxLines: 6, overflow: TextOverflow.ellipsis, style: _sans(13, 19.5, c.mutedFg)),
        ],
      );
    }
    final ms = line.ms;
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(text: '思考', style: label),
          if (ms != null && ms != 0) ...[
            _gap,
            TextSpan(text: ' '),
            TextSpan(text: duration(ms), style: _sans(12, 18, c.mutedFg)),
          ],
        ],
      ),
      style: _sans(13, 19.5, c.fg2),
    );
  }
}

/// 粗體動詞後面的外距 6（`.share-step strong` 的 margin-right）。
const _gap = WidgetSpan(
  alignment: PlaceholderAlignment.baseline,
  baseline: TextBaseline.alphabetic,
  child: SizedBox(width: 6),
);

/// 行內程式碼左右的內距 4（`.share-step code` 的 padding）。
const _codePad = WidgetSpan(
  alignment: PlaceholderAlignment.baseline,
  baseline: TextBaseline.alphabetic,
  child: SizedBox(width: 4),
);

/// 一步工具（`.share-step`）：粗體的動詞，空一格接摘要（命令畫成行內程式碼）、增刪行數或失敗（12 的淡字）；開了
/// 「图片」時工具讀到或產生的圖排在下面（隔 6）。
class _StepRow extends StatelessWidget {
  const _StepRow(this.line, {required this.images, required this.maxWidth});

  final ProcessStep line;
  final List<ui.Image> images;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final spans = <InlineSpan>[
      TextSpan(
        text: line.label,
        style: _sans(13, 19.5, c.fg, weight: FontWeight.w600),
      ),
      _gap,
    ];
    TextRange? code;
    if (line.text.isNotEmpty) {
      spans.add(const TextSpan(text: ' '));
      if (line.code) {
        // 命令：等寬 12、muted 底、圓角 5、左右內距 4。字照樣折行，底色照每一行畫（[_CodeBacked]）。
        final start = spans.fold<int>(0, (at, span) => at + _length(span));
        spans.addAll([
          _codePad,
          TextSpan(
            text: line.text,
            style: TapText.mono(
              12,
              height: 18,
              color: c.fg2,
            ).copyWith(leadingDistribution: TextLeadingDistribution.even),
          ),
          _codePad,
        ]);
        code = TextRange(start: start, end: start + line.text.length + 2);
      } else {
        spans.add(TextSpan(text: line.text));
      }
    }
    if (line.note.isNotEmpty) {
      spans.addAll([const TextSpan(text: ' '), TextSpan(text: line.note, style: _sans(12, 18, c.mutedFg))]);
    }
    final text = Text.rich(TextSpan(children: spans), style: _sans(13, 19.5, c.fg2));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (code == null) text else _CodeBacked(range: code, color: c.muted, child: text),
        if (images.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: _Pictures(images, maxWidth: maxWidth),
          ),
      ],
    );
  }
}

/// 一段在段落文字裡佔幾個字（佔位算一個字）。
int _length(InlineSpan span) => switch (span) {
  TextSpan(:final text, :final children) =>
    (text?.length ?? 0) + (children ?? const <InlineSpan>[]).fold(0, (sum, child) => sum + _length(child)),
  _ => 1,
};

/// 在一段字底下畫行內程式碼的底色（CSS 的行內元素：圓角 5，上下是等寬字的上伸與下伸，左右含內距的佔位；折行時每一行
/// 各畫一塊，只有頭尾有內距）。[range] 是程式碼（含前後的佔位）在段落文字裡的位置。
class _CodeBacked extends SingleChildRenderObjectWidget {
  const _CodeBacked({required this.range, required this.color, required super.child});

  final TextRange range;
  final Color color;

  @override
  _RenderCodeBacked createRenderObject(BuildContext context) => _RenderCodeBacked(range, color);

  @override
  void updateRenderObject(BuildContext context, _RenderCodeBacked renderObject) {
    renderObject
      ..range = range
      ..color = color;
  }
}

class _RenderCodeBacked extends RenderProxyBox {
  _RenderCodeBacked(this._range, this._color);

  TextRange _range;
  set range(TextRange value) {
    if (value == _range) return;
    _range = value;
    markNeedsPaint();
  }

  Color _color;
  set color(Color value) {
    if (value == _color) return;
    _color = value;
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final paragraph = _paragraphOf(child);
    if (paragraph != null && _range.end - _range.start > 2) {
      final transform = paragraph.getTransformTo(this);
      Rect place(TextBox box) => MatrixUtils.transformRect(transform, box.toRect());
      List<Rect> boxes(int start, int end) => [
        for (final box in paragraph.getBoxesForSelection(TextSelection(baseOffset: start, extentOffset: end)))
          place(box),
      ];
      // 每一行一塊：上下是程式碼那段字的上伸、下伸，同一行的併起來。
      final rows = <Rect>[];
      for (final rect in boxes(_range.start + 1, _range.end - 1)) {
        final at = rows.indexWhere((row) => (row.center.dy - rect.center.dy).abs() < 1);
        if (at < 0) {
          rows.add(rect);
        } else {
          rows[at] = rows[at].expandToInclude(rect);
        }
      }
      if (rows.isNotEmpty) {
        // 頭尾的內距（佔位只有寬度，在基線上）：同一行時把那一塊往左、往右延伸。
        bool sameRow(Rect pad, Rect row) => pad.center.dy >= row.top - 1 && pad.center.dy <= row.bottom + 1;
        final lead = boxes(_range.start, _range.start + 1).firstOrNull;
        if (lead != null && sameRow(lead, rows.first)) {
          rows.first = Rect.fromLTRB(
            math.min(lead.left, rows.first.left),
            rows.first.top,
            rows.first.right,
            rows.first.bottom,
          );
        }
        final tail = boxes(_range.end - 1, _range.end).firstOrNull;
        if (tail != null && sameRow(tail, rows.last)) {
          rows.last = Rect.fromLTRB(
            rows.last.left,
            rows.last.top,
            math.max(tail.right, rows.last.right),
            rows.last.bottom,
          );
        }
        final paint = Paint()..color = _color;
        for (final rect in rows) {
          context.canvas.drawRRect(
            RRect.fromRectAndRadius(rect.shift(offset), Radius.circular(TapSizes.radiusXs)),
            paint,
          );
        }
      }
    }
    super.paint(context, offset);
  }

  RenderParagraph? _paragraphOf(RenderObject? node) {
    if (node == null || node is RenderParagraph) return node as RenderParagraph?;
    RenderParagraph? found;
    node.visitChildren((child) => found ??= _paragraphOf(child));
    return found;
  }
}

/// 計畫（`.export-plan`）：「计划」（粗體）空一格接狀態（小一號），下面是計畫的內容（字 14、行高 1.5）。
class _Plan extends StatelessWidget {
  const _Plan(this.block, {required this.image});

  final CardPlan block;
  final Widget? Function(String src, String alt, Widget missing) image;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: '计划',
                style: _sans(14, 21, c.fg, weight: FontWeight.w700),
              ),
              const TextSpan(text: ' '),
              // `small` 是 smaller：14 ÷ 1.2。
              TextSpan(text: block.state, style: _sans(14 / 1.2, 21, c.fg)),
            ],
          ),
          style: _sans(14, 21, c.fg),
        ),
        MarkdownView(block.text, fontSize: 14, lineHeight: 1.5, image: image),
      ],
    );
  }
}

/// 命令的輸出（`.export-output`）：等寬 12.5、行高 1.5，muted 底、圓角 10、內距 10 12，照原樣換行。
class _Output extends StatelessWidget {
  const _Output(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: c.muted,
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd),
      ),
      child: Text(
        text,
        style: TapText.mono(
          12.5,
          height: 18.75,
          color: c.fg,
        ).copyWith(leadingDistribution: TextLeadingDistribution.even),
      ),
    );
  }
}
