// 對話裡的一排縮圖（`.chat-images`、`.chat-image`，web/src/Conversation.tsx 的 ImageStrip、TranscriptImage、Thumb）：
// 你的訊息附的圖（靠右）、步驟底下工具讀到的圖、收起的過程裡的圖。一排放不下時左右滑；縮圖帶登入資訊向後端要
// （縮到 1280×480 以內），讀不到就不顯示；還在下載時先留一塊同樣排法的空格（知道大小後跟縮圖一樣大，畫面不跳）。
// 點了看原圖（[onOpen]）。大小照 web/src/styles.css 量到的寫，算法在 logic/chat_images.dart 的 thumbBox。
// 回覆裡的 Markdown 圖片（[MarkdownImage]）用同一種縮圖。
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:http/http.dart' as http;

import '../../logic/chat_images.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show Spinner;
import '../../ui/image_size.dart';
import '../../ui/image_viewer.dart' show Checkerboard;
import '../../ui/key_focus.dart';
import '../../ui/markdown.dart' show MarkdownStandaloneImage;
import '../../ui/ui_scale.dart';
import 'drop_hint.dart' show DraggedImage, dropDraggable;

/// 讀一張圖（縮圖或原圖）；對話資料來源給的（TranscriptSource.image）。
typedef ImageLoader = Future<Uint8List> Function(ChatImageRef ref, {bool thumb});

/// 讀好的一張圖片快取：內容與大小（大小只讀檔頭，不必整張解碼）；[vector] 是 SVG。
typedef CachedImageData = ({Uint8List bytes, double width, double height, bool vector});

/// 讀過的縮圖與預覽圖留在記憶體裡（捲出畫面再捲回來、換會話再回來都不必重新下載），同時限制張數與位元組總量，舊的先丟。
const _keep = 180;
const _maxThumbBytes = 16 * 1024 * 1024;
final _thumbs = <String, Future<CachedImageData>>{};
final _resolvedThumbs = <String, CachedImageData>{};
final _staleThumbs = <String>{};
final _refreshingThumbs = <String, Future<CachedImageData>>{};
final _thumbBytes = <String, int>{};
var _totalThumbBytes = 0;

void _removeThumb(String key) {
  _thumbs.remove(key);
  _resolvedThumbs.remove(key);
  _staleThumbs.remove(key);
  final removed = _thumbBytes.remove(key);
  if (removed != null) _totalThumbBytes -= removed;
}

void _evictThumbs() {
  while (_thumbs.length > _keep || (_thumbs.length > 1 && _totalThumbBytes > _maxThumbBytes)) {
    _removeThumb(_thumbs.keys.first);
  }
}

/// 目前縮圖快取的張數與已解析位元組總量。
({int count, int bytes}) chatThumbCacheStats() => (count: _thumbs.length, bytes: _totalThumbBytes);

/// 清空縮圖快取。
void clearChatThumbCache() {
  _thumbs.clear();
  _resolvedThumbs.clear();
  _staleThumbs.clear();
  _refreshingThumbs.clear();
  _thumbBytes.clear();
  _totalThumbBytes = 0;
}

/// 依鍵前綴清除快取。
void evictCachedImagesByPrefix(String prefix) {
  final keys = [
    for (final key in _thumbs.keys)
      if (key.startsWith(prefix)) key,
  ];
  for (final key in keys) {
    _removeThumb(key);
  }
}

/// 依鍵前綴標記快取待背景重讀（不先移除已解碼圖片，避免重開或更新時退回佔位閃動）。
void markCachedImagesStaleByPrefix(String prefix) {
  for (final key in _resolvedThumbs.keys) {
    if (key.startsWith(prefix)) _staleThumbs.add(key);
  }
}

/// 該快取鍵是否已被標記待背景重讀。
bool isCachedImageStale(String key) => _staleThumbs.contains(key);

/// 若快取中已有已解碼尺寸的圖片資料則同步傳回（捲回或重開時免佔位閃動）。
CachedImageData? peekCachedImage(String key) => _resolvedThumbs[key];

/// 共用記憶體快取載入圖片（與對話縮圖共用同張數／16 MB 上限）；失敗時不留快取。
Future<CachedImageData> loadCachedImage(String key, Future<Uint8List> Function() load) => _thumbOf(key, load);

/// 在背景重新讀取圖片並覆寫快取（不先清掉舊圖，讀取失敗時保留既有快取；同鍵併發重讀合併為一次）。
Future<CachedImageData> refreshCachedImage(String key, Future<Uint8List> Function() load) {
  final pending = _refreshingThumbs[key];
  if (pending != null) return pending;
  final future = () async {
    try {
      final bytes = await load();
      final vector = isSvg(bytes);
      final size = vector ? await svgSizeOf(bytes) : await imageSizeOf(bytes);
      final data = (bytes: bytes, width: size.width, height: size.height, vector: vector);
      _thumbs.remove(key);
      _thumbs[key] = Future<CachedImageData>.value(data);
      _resolvedThumbs[key] = data;
      _staleThumbs.remove(key);
      final prev = _thumbBytes[key] ?? 0;
      _thumbBytes[key] = bytes.length;
      _totalThumbBytes += bytes.length - prev;
      _evictThumbs();
      return data;
    } finally {
      _refreshingThumbs.remove(key);
    }
  }();
  _refreshingThumbs[key] = future;
  return future;
}

Future<CachedImageData> _thumbOf(String key, Future<Uint8List> Function() load) {
  final cached = _thumbs.remove(key);
  if (cached != null) return _thumbs[key] = cached;
  late final Future<CachedImageData> future;
  future = () async {
    final bytes = await load();
    final vector = isSvg(bytes);
    final size = vector ? await svgSizeOf(bytes) : await imageSizeOf(bytes);
    final data = (bytes: bytes, width: size.width, height: size.height, vector: vector);
    if (identical(_thumbs[key], future)) {
      _resolvedThumbs[key] = data;
      final prev = _thumbBytes[key] ?? 0;
      _thumbBytes[key] = bytes.length;
      _totalThumbBytes += bytes.length - prev;
      _evictThumbs();
    }
    return data;
  }();
  // 讀不到的不留著（下次再試）。
  future.catchError((Object _) {
    if (identical(_thumbs[key], future)) _removeThumb(key);
    return (bytes: Uint8List(0), width: 0.0, height: 0.0, vector: false);
  });
  _thumbs[key] = future;
  _evictThumbs();
  return future;
}

/// 一張縮圖的內容，跟對話裡的縮圖同一份快取（看過的不必再下載）：「复制为图片」畫進去的圖用（網頁端 Conversation.tsx 的
/// resolveImage）。[scope] 跟 [ChatImages.scope] 一樣。讀不到時丟錯。
Future<Uint8List> cachedThumb(Object scope, ChatImageRef ref, ImageLoader load) async =>
    (await _thumbOf('$scope|${ref.key}', () => load(ref, thumb: true))).bytes;

class ChatImages extends StatelessWidget {
  const ChatImages({
    super.key,
    required this.scope,
    required this.images,
    required this.load,
    required this.onOpen,
    this.end = false,
  });

  /// 快取分開用的範圍（同一張圖在不同會話的鍵一樣時不會混）。
  final Object scope;
  final List<ChatImageRef> images;
  final ImageLoader load;
  final ValueChanged<ChatImageRef> onOpen;

  /// 你的訊息附的圖：靠右（`.chat-images.is-end`）。
  final bool end;

  @override
  Widget build(BuildContext context) {
    if (images.isEmpty) return const SizedBox.shrink();
    // `.chat-images`：上下內距 2 4、一張一張隔 6（CSS 像素，滑鼠操作時乘 desktopPx）。
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final row = SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Padding(
        padding: EdgeInsets.only(top: 2 * px, bottom: 4 * px),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          spacing: 6 * px,
          children: [
            for (final ref in images)
              _ThumbView(
                key: ValueKey(ref.key),
                cache: '$scope|${ref.key}',
                load: () => load(ref, thumb: true),
                // 工具寫入的圖片檔寫上檔名（網頁端 WrittenImageThumb）。
                label: ref.file == null ? '查看图片' : '查看图片：${ref.file!.split('/').last}',
                onOpen: () => onOpen(ref),
                // 拖進會話時上傳原圖（工具寫入的圖片檔照它的檔名）。
                drag: DraggedImage(read: () => load(ref, thumb: false), path: ref.file),
              ),
          ],
        ),
      ),
    );
    return end ? Align(alignment: Alignment.centerRight, child: row) : row;
  }
}

/// 網址的圖直接下載（不帶登入資訊）；data: 的圖就在網址裡。
Future<Uint8List> _remote(String src) async {
  final data = Uri.parse(src).data;
  if (data != null) return data.contentAsBytes();
  final response = await http.get(Uri.parse(src));
  if (response.statusCode != 200) throw http.ClientException('HTTP ${response.statusCode}', Uri.parse(src));
  return response.bodyBytes;
}

/// 回覆裡的 Markdown 圖片（`.md .md-image`，網頁端 Conversation.tsx 的 MarkdownImage）：跟對話裡其他圖一樣大的
/// 縮圖，外距 4 6 4 0（同一段的幾張並排），點了看原圖。網址與 data: 的圖直接讀；本機路徑經這則回覆（[uuid]）向後端要
/// （只給回覆裡真的引用到的點陣圖）。讀不到時、或沒有 [uuid] 的本機路徑畫 [missing]（說明文字或檔名），不留空白。
class MarkdownImage extends StatelessWidget {
  const MarkdownImage({
    super.key,
    required this.scope,
    required this.uuid,
    required this.src,
    required this.alt,
    required this.missing,
    required this.load,
    required this.onOpen,
  });

  final Object scope;
  final String? uuid;
  final String src;
  final String alt;
  final Widget missing;
  final ImageLoader load;

  /// 點了縮圖：[full] 讀原圖，[label] 是說明文字（沒有時是 null）。
  final void Function(Future<Uint8List> Function() full, String? label) onOpen;

  @override
  Widget build(BuildContext context) {
    final String cache;
    final Future<Uint8List> Function() thumb;
    final Future<Uint8List> Function() full;
    if (remoteImage.hasMatch(src)) {
      cache = 'remote|$src';
      thumb = full = () => _remote(src);
    } else if (uuid != null) {
      final ref = ChatImageRef(uuid: uuid!, src: src);
      cache = '$scope|${ref.key}';
      thumb = () => load(ref, thumb: true);
      full = () => load(ref, thumb: false);
    } else {
      return missing;
    }
    // 外距 4 6 4 0 由縮圖自己加（讀不到時的 [missing] 已經帶著）。
    return _ThumbView(
      key: ValueKey(cache),
      cache: cache,
      load: thumb,
      label: alt.isEmpty ? '查看图片' : '查看图片：$alt',
      failed: missing,
      strip: false,
      onOpen: () => onOpen(full, alt.isEmpty ? null : alt),
      drag: DraggedImage(read: full, path: src),
    );
  }
}

class _ThumbView extends StatefulWidget {
  const _ThumbView({
    super.key,
    required this.cache,
    required this.load,
    required this.onOpen,
    this.label = '查看图片',
    this.failed = const SizedBox.shrink(),
    this.strip = true,
    this.drag,
  });

  /// 快取的鍵；換了就重新讀。
  final String cache;
  final Future<Uint8List> Function() load;
  final VoidCallback onOpen;
  final String label;

  /// 讀不到時畫的（對話裡的縮圖不顯示，回覆裡的圖寫說明文字）。
  final Widget failed;

  /// 在一排縮圖裡（`.chat-images`）：視窗寬 900 以上高 180u。回覆裡的圖不在那一排裡，一律 150u。
  final bool strip;

  /// 拖進會話時交出去的圖（會話畫面收的時候才能拖，見 drop_hint.dart 的 dropDraggable）。
  final DraggedImage? drag;

  @override
  State<_ThumbView> createState() => _ThumbViewState();
}

class _ThumbViewState extends State<_ThumbView> {
  late Future<CachedImageData> _thumb = _thumbOf(widget.cache, widget.load);

  @override
  void didUpdateWidget(_ThumbView old) {
    super.didUpdateWidget(old);
    if (old.cache != widget.cache) _thumb = _thumbOf(widget.cache, widget.load);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    // 網頁端的 CSS 像素：觸控照寫；電腦上整個畫面放大 14/13，固定像素的照 desktopPx 寫（見 ui_scale.dart）。
    final px = touch ? 1.0 : desktopPx;
    const u = 13 / 14;
    final width = MediaQuery.sizeOf(context).width;
    final standalone = MarkdownStandaloneImage.standaloneOf(context);
    final inLink = MarkdownStandaloneImage.inLinkOf(context);
    // 視窗寬 900 以上縮圖列高 180u，不然 150u（照放大前的寬度比）；回覆裡的圖一律 150u。
    final wide = widget.strip && width * (touch ? 1 : 14 / 13) >= 900;
    return LayoutBuilder(
      builder: (context, constraints) {
        final baseMax = math.min(width * 0.78, 420 * px);
        final maxThumbWidth = !widget.strip && constraints.maxWidth.isFinite
            ? math.min(baseMax, constraints.maxWidth)
            : baseMax;
        return FutureBuilder<CachedImageData>(
          future: _thumb,
          builder: (context, snapshot) {
            if (snapshot.hasError) return widget.failed;
            final thumb = snapshot.data;
            final box = thumbBox(
              thumb == null ? null : (width: thumb.width, height: thumb.height),
              base: (wide ? 180 : 150) * u,
              maxWidth: maxThumbWidth,
              minWidth: math.min(56 * px, maxThumbWidth),
              flatMinHeight: 32 * px,
              emptyWidth: math.min(110 * u, maxThumbWidth),
              vector: thumb?.vector ?? false,
            );
            final dpr = MediaQuery.devicePixelRatioOf(context);
            final still = MediaQuery.disableAnimationsOf(context);
            final flat = box.shape == ThumbShape.flat;
            final capWidth = flat || box.shape == ThumbShape.tall;
            int? decodeWidth;
            int? decodeHeight;
            if (thumb != null && !thumb.vector) {
              if (capWidth) {
                var targetW = math.max(1, (box.width * dpr).round());
                if (thumb.width > 0 && thumb.height > 0) {
                  final estimatedPixels = targetW * (thumb.height * targetW / thumb.width);
                  if (estimatedPixels > 2400000) {
                    final scaled = (targetW * math.sqrt(2400000 / estimatedPixels)).round();
                    targetW = scaled.clamp(math.min(targetW, 120), targetW);
                  }
                }
                decodeWidth = targetW;
              } else {
                decodeHeight = math.max(1, (box.height * dpr).round());
              }
            }
            final image = thumb == null
                ? null
                : thumb.vector
                // 向量圖（`.chat-image.is-vector`）：整張照比例放進去，透明的地方襯格子底（深淺色的線都看得到）。
                ? CustomPaint(
                    painter: const Checkerboard(cell: 12),
                    child: SvgPicture.memory(
                      thumb.bytes,
                      width: box.width,
                      height: box.height,
                      fit: BoxFit.contain,
                      errorBuilder: (_, _, _) => const SizedBox.shrink(),
                    ),
                  )
                : Image.memory(
                    thumb.bytes,
                    width: box.width,
                    height: box.height,
                    // 很扁的整張照比例縮進去（上下留白），其他的裁成縮圖的大小；很長的從頂端開始裁。
                    fit: flat ? BoxFit.contain : BoxFit.cover,
                    alignment: box.shape == ThumbShape.tall ? Alignment.topCenter : Alignment.center,
                    // 照畫出來的像素解碼（比整張解碼再縮小清楚，也省記憶體）；超長截圖另限制解碼總像素不超過 2.4 MP。
                    cacheWidth: decodeWidth,
                    cacheHeight: decodeHeight,
                    filterQuality: FilterQuality.medium,
                    gaplessPlayback: true,
                    frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
                      if (wasSynchronouslyLoaded || still) return child;
                      return AnimatedOpacity(
                        opacity: frame == null ? 0 : 1,
                        duration: TapMotion.fast,
                        curve: tapEase,
                        child: child,
                      );
                    },
                  );
            final placeholder = Center(
              key: const ValueKey('thumb-loading'),
              child: Spinner(size: 16 * px, color: c.mutedFg.withValues(alpha: 0.7)),
            );
            // `.chat-image`：1 的框、--radius-md 的圓角（CSS 像素，滑鼠操作時乘 desktopPx）；載入前顯示輕量占位指示，
            // 取得尺寸後立即照比例排版（不對寬高補間，避免行內圖片與清單反覆重排）。
            final frame = Container(
              decoration: BoxDecoration(
                color: c.muted,
                border: Border.all(color: c.border, width: px),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
              ),
              clipBehavior: Clip.antiAlias,
              child: SizedBox(
                width: box.width,
                height: box.height,
                child: AnimatedSwitcher(
                  duration: still ? Duration.zero : TapMotion.normal,
                  switchInCurve: tapEase,
                  child: image == null ? placeholder : KeyedSubtree(key: const ValueKey('thumb-image'), child: image),
                ),
              ),
            );
            if (inLink) {
              return (widget.strip || standalone)
                  ? frame
                  : Padding(padding: EdgeInsets.fromLTRB(0, 4 * px, 6 * px, 4 * px), child: frame);
            }
            final open = thumb == null ? null : widget.onOpen;
            // 鍵盤：`button.chat-image` 用 Tab 移得到、Enter／空白鍵打開看圖，外框跟著 --radius-md 的圓角、離 2。點擊的動作也
            // 放在語意上：excludeSemantics 會一併拿掉 GestureDetector 的點擊，導致 VoiceOver 與網頁版語意層無法觸發點擊。
            final view = FocusTap(
              onTap: open,
              radius: TapSizes.radiusMd * px,
              unit: px,
              child: Semantics(
                button: true,
                enabled: thumb != null,
                label: widget.label,
                onTap: open,
                excludeSemantics: true,
                child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: open, child: frame),
              ),
            );
            // 拖進會話（網頁端的 `<img>` 可以拖，iPhone 上長按拖起來）：拖著時手指下浮著同一張縮圖。
            final drag = widget.drag;
            final movable = drag == null || thumb == null || image == null
                ? view
                : dropDraggable(
                    context,
                    image: drag,
                    preview: ClipRRect(
                      borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
                      child: SizedBox(width: box.width, height: box.height, child: image),
                    ),
                    child: view,
                  );
            // 獨立圖片列由外層 Wrap 統一提供 6*px 行列間距；僅行內排法（如表格單元格）保留 `.md-image` 的外距 4 6 4 0。
            return (widget.strip || standalone)
                ? movable
                : Padding(padding: EdgeInsets.fromLTRB(0, 4 * px, 6 * px, 4 * px), child: movable);
          },
        );
      },
    );
  }
}
