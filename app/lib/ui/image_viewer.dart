// 看圖（web/src/ImageViewer.tsx 與 styles.css 的「看圖」）：全螢幕深色底（不分淺色、深色主題，圖在深色底上最好看），
// 整張放得下為 1 倍、最多 8 倍；雙指縮放、拖動平移、雙擊放大兩倍（以點的位置為中心）、放大時再雙擊回到整張；沒放大
// 時上下滑關閉（圖跟著手指走、背景漸淡，滑過 110 或甩得夠快就關，不然彈回）。右上角關閉鍵，底部放大時寫倍數（點了
// 回到整張），剛打開時提示怎麼縮放（2.6 秒後收起）。電腦上滾輪縮放，圖上的游標照網頁端（整張時是放大鏡，放大後是張開的
// 手，拖動時是抓著的手）；鍵盤照網頁端的 onKeyDown：+（=）放大、- 縮小、0 回到整張、放大時方向鍵平移，Esc 關閉。
// 縮放與平移用 Flutter 的 InteractiveViewer：跟著手指、放開有慣性（網頁端是自己算的，放開就停；動態可以超越）。放大後拖動
// 照網頁端停在圖的邊上（[clampView]），不會拖到旁邊的黑底。
// 點擊照網頁端的 pointerdown、pointerup 自己判斷（不用 Flutter 的雙擊手勢：它要等 300ms 才知道是不是單擊）：沒放大時點圖片
// 以外的黑底立刻關閉（還在載入、讀不到時點哪裡都關）；點到圖本身、放大時、拖動或雙指縮放之後放開都不關。300ms 內、30 以內
// 再點一次是雙擊。電腦上滑鼠拖動不算上下滑（網頁端只給手指）。
// 關閉鍵與底部的提示是網頁端寫死的 CSS 像素（不跟介面縮放走）：電腦上乘 [desktopPx]，放大 14/13 之後跟網頁端一樣大。
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show GestureDisposition, PointerDeviceKind, ScaleGestureRecognizer, kPrimaryMouseButton;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../theme/theme.dart';
import 'controls.dart' show Spinner;
import 'image_size.dart';
import 'icon.dart';
import 'key_focus.dart' show FocusTap;
import 'ui_scale.dart';

/// 網頁端寫死的顏色（不是主題的變數，tokens.mjs 不產生）：底是 oklch(0.12 0.008 285)，按鈕底是
/// oklch(0.2 0.01 285 / 0.62)，量到的 sRGB 照抄。
const _backdrop = Color(0xff050508);
const _button = Color(0x9e15151a);
const _ink = Color(0xfffafafa);

/// 滑過關閉鍵、倍數時的底（網頁端 `.viewer-close:hover`：oklch(0.2 0.01 285 / 0.8)），150ms 換過去。
const _buttonHover = Color(0xcc15151a);

/// 倍數以「整張放得下」為 1，最多 8 倍；雙擊放大到 2 倍。
const _maxScale = 8.0;
const _doubleScale = 2.0;

/// 鍵盤（網頁端 onKeyDown）：+、- 一次乘、除 1.5 倍（以畫面中央為中心），方向鍵一次移 80（CSS 像素）。
const _keyScale = 1.5;
const _keyStep = 80.0;

/// 滑鼠滾輪：每捲 1 像素倍數乘 e^0.0022（網頁端 ImageViewer.tsx 的 wheel；捲 400 約放大到 241%）。InteractiveViewer 的
/// scaleFactor 是倍數變成 e 倍要捲多少，預設 200（捲 400 放大到 739%）。
const _wheelScale = 1 / 0.0022;

/// 上下滑關閉：滑過這麼遠（像素）或甩得比這快（px/s，網頁端 0.6 px/ms）就關。
const _swipeClose = 110.0;
const _swipeSpeed = 600.0;

/// 點擊（網頁端 TAP_PX、DOUBLE_MS、DOUBLE_PX，CSS 像素）：手指移動 8 以上不算點擊；兩次點擊在 300ms 內、相距 30 以內是雙擊。
const _tapSlop = 8.0;
const _doubleTime = Duration(milliseconds: 300);
const _doubleSlop = 30.0;

/// 多圖畫廊未放大時僅接受雙指縮放的辨識器：單指滑動立即讓出競技場，避免 InteractiveViewer 搶走 PageView 橫向切頁與上下滑關閉。
class _PinchOnlyScaleRecognizer extends ScaleGestureRecognizer {
  @override
  void resolve(GestureDisposition disposition) {
    if (disposition == GestureDisposition.accepted && pointerCount < 2) {
      super.resolve(GestureDisposition.rejected);
      return;
    }
    super.resolve(disposition);
  }
}

/// 看圖畫廊裡的單張圖片項目。
@immutable
class ImageViewerEntry {
  const ImageViewerEntry({
    required this.load,
    this.label = '图片',
    this.fileName,
    this.vector = true,
  });

  final Future<Uint8List> Function() load;
  final String label;

  /// 保存、複製或分享時的建議檔名；未提供時退回 [label]。
  final String? fileName;
  final bool vector;

  String get suggestedFileName {
    final raw = fileName?.trim() ?? '';
    return raw.isNotEmpty ? raw : label;
  }
}

/// 打開看圖：[load] 讀原圖（點了縮圖才下載）；[label] 是對話框的名稱（例如檔名）。[vector]：SVG 當向量圖看，放大到整張
/// 放得下、透明的地方襯格子底（對話裡的圖，網頁端 Conversation.tsx 給 vector、backdrop）；false 時跟一般的圖一樣照原本的
/// 大小、襯深色底（右側欄「文件」的圖，網頁端 Preview.tsx 的 ImageView 不給）。
/// 傳入多張 [gallery] 時支援左右滑動切換與頂欄頁碼，並可依回呼在底部顯示「复制」「保存」「标注」「分享」操作膠囊。
Future<void> showImageViewer(
  BuildContext context, {
  Future<Uint8List> Function()? load,
  String label = '图片',
  String? fileName,
  bool vector = true,
  List<ImageViewerEntry>? gallery,
  int initialIndex = 0,
  String saveLabel = '保存',
  String savedLabel = '已保存',
  VoidCallback? onAnnotate,
  Future<void> Function(Uint8List bytes)? onSave,
  Future<void> Function(Uint8List bytes, ImageViewerEntry entry)? onSaveEntry,
  Future<void> Function(Uint8List bytes)? onCopy,
  Future<void> Function(Uint8List bytes, ImageViewerEntry entry)? onCopyEntry,
  Future<void> Function(Uint8List bytes)? onShare,
  Future<void> Function(Uint8List bytes, ImageViewerEntry entry)? onShareEntry,
}) {
  assert(load != null || (gallery != null && gallery.isNotEmpty), 'load 或 gallery 至少需提供一项');
  final entries = gallery != null && gallery.isNotEmpty
      ? List<ImageViewerEntry>.unmodifiable(gallery)
      : <ImageViewerEntry>[ImageViewerEntry(load: load!, label: label, fileName: fileName, vector: vector)];
  final clampedIndex = initialIndex.clamp(0, entries.length - 1);
  return Navigator.of(context).push(
    PageRouteBuilder<void>(
      opaque: false,
      transitionDuration: TapMotion.normal,
      reverseTransitionDuration: TapMotion.fast,
      pageBuilder: (context, animation, _) => _ImageViewer(
        entries: entries,
        initialIndex: clampedIndex,
        saveLabel: saveLabel,
        savedLabel: savedLabel,
        onAnnotate: onAnnotate,
        onSave: onSave,
        onSaveEntry: onSaveEntry,
        onCopy: onCopy,
        onCopyEntry: onCopyEntry,
        onShare: onShare,
        onShareEntry: onShareEntry,
      ),
      transitionsBuilder: (context, animation, _, child) => FadeTransition(
        opacity: CurvedAnimation(parent: animation, curve: tapEase, reverseCurve: Curves.easeIn),
        child: child,
      ),
    ),
  );
}

/// 讀好的原圖：內容、大小，[vector] 是 SVG。
typedef _Picture = ({Uint8List bytes, double width, double height, bool vector});

/// 放大後能移到哪裡（網頁端 ImageViewer.tsx 的 clamp）：[stage] 是看圖的畫面，[image] 是整張放得下時圖的大小（在畫面
/// 中央）。每一軸：放大後的圖比畫面小就置中，比畫面大就停在圖的邊上，不露出圖外的黑底。[view] 只有縮放與平移。
Matrix4 clampView(Matrix4 view, Size stage, Size image) {
  if (stage.isEmpty || image.isEmpty) return view;
  final scale = view.getMaxScaleOnAxis();
  final at = view.getTranslation();
  double axis(double position, double size, double room) {
    // 整張時圖的左上角在 (room - size) / 2，放大 scale 倍之後離畫面的原點 origin 遠（還沒平移）。
    final origin = (room - size) / 2 * scale;
    final shown = size * scale;
    if (shown <= room) return (room - shown) / 2 - origin;
    return position.clamp(room - shown - origin, -origin);
  }

  final x = axis(at.x, image.width, stage.width);
  final y = axis(at.y, image.height, stage.height);
  if (x == at.x && y == at.y) return view;
  return view.clone()..setTranslationRaw(x, y, at.z);
}

/// 看圖的鍵盤操作（[viewerKey]）。
enum ViewerKey { zoomIn, zoomOut, fit, left, right, up, down }

/// 網頁端的 onKeyDown 照 event.key 判斷、不管修飾鍵（⌘、Ctrl 加 + 也是放大，頁面不跟著縮放）：+ 或 = 放大、- 縮小、0 回到
/// 整張、方向鍵平移。照按出來的字判斷（Shift+= 是 +，Shift+0 是右括號、不算）；帶 ⌘、Ctrl 時有的平台不給字，照鍵位。
ViewerKey? viewerKey(KeyEvent event) {
  final key = event.logicalKey;
  switch (key) {
    case LogicalKeyboardKey.arrowLeft:
      return ViewerKey.left;
    case LogicalKeyboardKey.arrowRight:
      return ViewerKey.right;
    case LogicalKeyboardKey.arrowUp:
      return ViewerKey.up;
    case LogicalKeyboardKey.arrowDown:
      return ViewerKey.down;
  }
  final character = event.character;
  if (character != null && character.isNotEmpty && character.codeUnitAt(0) >= 0x20) {
    return switch (character) {
      '+' || '=' => ViewerKey.zoomIn,
      '-' => ViewerKey.zoomOut,
      '0' => ViewerKey.fit,
      _ => null,
    };
  }
  final shift = HardwareKeyboard.instance.isShiftPressed;
  if (key == LogicalKeyboardKey.equal || key == LogicalKeyboardKey.add || key == LogicalKeyboardKey.numpadAdd) {
    return ViewerKey.zoomIn;
  }
  if ((key == LogicalKeyboardKey.minus && !shift) || key == LogicalKeyboardKey.numpadSubtract) return ViewerKey.zoomOut;
  if ((key == LogicalKeyboardKey.digit0 && !shift) || key == LogicalKeyboardKey.numpad0) return ViewerKey.fit;
  return null;
}

/// 看圖的縮放與平移：每次換都照 [clampView] 限制在圖的範圍裡（手指、滾輪、慣性、雙擊與鍵盤的動畫都經過這裡）。
class _Bounded extends TransformationController {
  /// 看圖的畫面、整張放得下時圖的大小（排版時寫入）。
  var stage = Size.zero;
  var image = Size.zero;

  @override
  set value(Matrix4 next) => super.value = clampView(next, stage, image);
}

enum _ActionState { idle, busy, done, failed }

class _ImageViewer extends StatefulWidget {
  const _ImageViewer({
    required this.entries,
    required this.initialIndex,
    this.saveLabel = '保存',
    this.savedLabel = '已保存',
    this.onAnnotate,
    this.onSave,
    this.onSaveEntry,
    this.onCopy,
    this.onCopyEntry,
    this.onShare,
    this.onShareEntry,
  });

  final List<ImageViewerEntry> entries;
  final int initialIndex;
  final String saveLabel;
  final String savedLabel;
  final VoidCallback? onAnnotate;
  final Future<void> Function(Uint8List bytes)? onSave;
  final Future<void> Function(Uint8List bytes, ImageViewerEntry entry)? onSaveEntry;
  final Future<void> Function(Uint8List bytes)? onCopy;
  final Future<void> Function(Uint8List bytes, ImageViewerEntry entry)? onCopyEntry;
  final Future<void> Function(Uint8List bytes)? onShare;
  final Future<void> Function(Uint8List bytes, ImageViewerEntry entry)? onShareEntry;

  @override
  State<_ImageViewer> createState() => _ImageViewerState();
}

class _ImageViewerState extends State<_ImageViewer> with TickerProviderStateMixin {
  /// 依頁碼快取原圖載入 Future，切頁滑動時不重複下載；關閉檢視器時釋放已載入點陣圖的全尺寸快取。
  final _futures = <int, Future<_Picture>>{};
  final _loadedBytes = <Uint8List>{};
  late var _index = widget.initialIndex;
  late final PageController? _pages = widget.entries.length > 1
      ? PageController(initialPage: widget.initialIndex)
      : null;
  final _view = _Bounded();

  /// 雙擊、鍵盤縮放與平移、回到整張的動畫；[_goal] 是它要到的地方（動畫中再按一次鍵時接著它算，網頁端照目標算）。
  late final _zoom = AnimationController(vsync: this, duration: TapMotion.normal);
  Animation<Matrix4>? _zoomTo;
  Matrix4? _goal;

  /// 上下滑：圖跟著手指往上或往下移多少；放開沒關時彈回。
  var _dy = 0.0;
  late final _back = AnimationController(vsync: this, duration: TapMotion.normal);
  var _backFrom = 0.0;

  /// 這一次觸碰：還沒判斷方向、上下滑中、其他（縮放、平移）。
  var _swiping = false;
  var _decided = false;
  var _moved = Offset.zero;

  /// 放大時按著拖動：游標換成抓著的手（網頁端 `.viewer-stage.is-dragging`）。
  var _dragging = false;

  /// 點擊（網頁端 onPointerDown、onPointerUp 的 pan、pinch）：按著的手指（滑鼠只算左鍵）；[_press] 是一指按著時從哪裡起算、
  /// 動過了沒（null：兩指以上，或剛放開一指的縮放，放開都不算點擊）；[_mouse] 是這一次用滑鼠（拖動不算上下滑）。
  final _pointers = <int, Offset>{};
  ({Offset start, bool moved})? _press;
  var _mouse = false;

  /// 上一次點擊的位置（[_doubleTime] 之後清掉）：下一次點在它附近就是雙擊。
  Offset? _lastTap;
  Timer? _lastTapTimer;

  /// 已經在關（關閉的過場裡再點黑底不再退一頁）。
  var _closing = false;

  var _hint = true;
  Timer? _hintTimer;
  final _focus = FocusNode(debugLabel: 'image-viewer');

  var _copyState = _ActionState.idle;
  var _saveState = _ActionState.idle;
  var _shareState = _ActionState.idle;
  Timer? _copyReset;
  Timer? _saveReset;
  Timer? _shareReset;

  var _pinching = false;
  var _pinchBaseScale = 1.0;
  Offset _pinchLastFocal = Offset.zero;

  bool get _hasGallery => widget.entries.length > 1;
  bool get _hasCopy => widget.onCopy != null || widget.onCopyEntry != null;
  bool get _hasSave => widget.onSave != null || widget.onSaveEntry != null;
  bool get _hasShare => widget.onShare != null || widget.onShareEntry != null;
  bool get _hasActions => _hasCopy || _hasSave || widget.onAnnotate != null || _hasShare;
  ImageViewerEntry get _current => widget.entries[_index];
  double get _scale => _view.value.getMaxScaleOnAxis();
  bool get _zoomed => _scale > 1.001;

  Future<_Picture> _futureFor(int index) => _futures.putIfAbsent(index, () async {
    final bytes = await widget.entries[index].load();
    // SVG（例如工具寫入的 .svg 檔）用 flutter_svg 畫；先解析一次，壞掉的照讀不到處理。大小照瀏覽器的 naturalWidth（網頁端
    // 照它算整張放得下）。
    final vector = isSvg(bytes);
    if (vector) await svgSizeOf(bytes);
    final size = vector ? svgNaturalSize(bytes) : await imageSizeOf(bytes);
    if (!vector && mounted) _loadedBytes.add(bytes);
    return (bytes: bytes, width: size.width, height: size.height, vector: vector);
  });

  @override
  void initState() {
    super.initState();
    // 立即開始載入當前圖片，與原本 late final Future 行為一致。
    unawaited(_futureFor(_index).then<void>((_) {}, onError: (_) {}));
    _hintTimer = Timer(const Duration(milliseconds: 2600), () {
      if (mounted) setState(() => _hint = false);
    });
    _view.addListener(() {
      if (_zoomed && _hint) _hint = false;
      if (mounted) setState(() {});
    });
    _zoom.addListener(() {
      final to = _zoomTo;
      if (to != null) _view.value = to.value;
    });
    _zoom.addStatusListener((status) {
      if (status == AnimationStatus.completed) _goal = null;
    });
    _back.addListener(() => setState(() => _dy = _backFrom * (1 - Curves.easeOut.transform(_back.value))));
  }

  @override
  void dispose() {
    _hintTimer?.cancel();
    _lastTapTimer?.cancel();
    _copyReset?.cancel();
    _saveReset?.cancel();
    _shareReset?.cancel();
    _pages?.dispose();
    _view.dispose();
    _zoom.dispose();
    _back.dispose();
    _focus.dispose();
    for (final bytes in _loadedBytes) {
      MemoryImage(bytes).evict();
    }
    _loadedBytes.clear();
    _futures.clear();
    super.dispose();
  }

  void _close() {
    if (_closing) return;
    _closing = true;
    Navigator.of(context).maybePop();
  }

  void _pageChanged(int next) {
    if (next == _index) return;
    _zoom.stop();
    _goal = null;
    _back.stop();
    _view.image = Size.zero;
    _view.value = Matrix4.identity();
    _copyReset?.cancel();
    _saveReset?.cancel();
    _shareReset?.cancel();
    setState(() {
      _index = next;
      _dy = 0;
      _copyState = _ActionState.idle;
      _saveState = _ActionState.idle;
      _shareState = _ActionState.idle;
    });
  }

  void _goTo(int next) {
    final pages = _pages;
    if (pages == null) return;
    final target = next.clamp(0, widget.entries.length - 1);
    if (target == _index) return;
    unawaited(pages.animateToPage(target, duration: const Duration(milliseconds: 220), curve: tapEase));
  }

  Future<void> _runCopy(Uint8List bytes) async {
    final onCopyEntry = widget.onCopyEntry;
    final onCopy = widget.onCopy;
    if ((onCopyEntry == null && onCopy == null) || _copyState == _ActionState.busy) return;
    final entry = _current;
    _copyReset?.cancel();
    setState(() => _copyState = _ActionState.busy);
    try {
      if (onCopyEntry != null) {
        await onCopyEntry(bytes, entry);
      } else {
        await onCopy!(bytes);
      }
      if (!mounted) return;
      setState(() => _copyState = _ActionState.done);
    } on Object {
      if (!mounted) return;
      setState(() => _copyState = _ActionState.failed);
    }
    _copyReset = Timer(const Duration(milliseconds: 1800), () {
      if (mounted) setState(() => _copyState = _ActionState.idle);
    });
  }

  Future<void> _runSave(Uint8List bytes) async {
    final onSaveEntry = widget.onSaveEntry;
    final onSave = widget.onSave;
    if ((onSaveEntry == null && onSave == null) || _saveState == _ActionState.busy) return;
    final entry = _current;
    _saveReset?.cancel();
    setState(() => _saveState = _ActionState.busy);
    try {
      if (onSaveEntry != null) {
        await onSaveEntry(bytes, entry);
      } else {
        await onSave!(bytes);
      }
      if (!mounted) return;
      setState(() => _saveState = _ActionState.done);
    } on Object {
      if (!mounted) return;
      setState(() => _saveState = _ActionState.failed);
    }
    _saveReset = Timer(const Duration(milliseconds: 1800), () {
      if (mounted) setState(() => _saveState = _ActionState.idle);
    });
  }

  Future<void> _runShare(Uint8List bytes) async {
    final onShareEntry = widget.onShareEntry;
    final onShare = widget.onShare;
    if ((onShareEntry == null && onShare == null) || _shareState == _ActionState.busy) return;
    final entry = _current;
    _shareReset?.cancel();
    setState(() => _shareState = _ActionState.busy);
    try {
      if (onShareEntry != null) {
        await onShareEntry(bytes, entry);
      } else {
        await onShare!(bytes);
      }
      if (!mounted) return;
      setState(() => _shareState = _ActionState.idle);
    } on Object {
      if (!mounted) return;
      setState(() => _shareState = _ActionState.failed);
      _shareReset = Timer(const Duration(milliseconds: 1800), () {
        if (mounted) setState(() => _shareState = _ActionState.idle);
      });
    }
  }

  void _animateTo(Matrix4 target) {
    final goal = clampView(target, _view.stage, _view.image);
    _goal = goal;
    _zoomTo = Matrix4Tween(
      begin: _view.value.clone(),
      end: goal,
    ).animate(CurvedAnimation(parent: _zoom, curve: tapEase));
    _zoom.forward(from: 0);
  }

  /// 鍵盤（網頁端 onKeyDown）：圖出來之後才接（網頁端還沒量好時不接）。+、- 以畫面中央為中心縮放（1–8 倍），0 回到整張，
  /// 方向鍵在放大時平移；多圖畫廊未放大時左右方向鍵切換上下張，單圖未放大時不接。按住會重複。
  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (event is KeyDownEvent) _close();
      return KeyEventResult.handled;
    }
    final action = viewerKey(event);
    if (action == null) return KeyEventResult.ignored;
    if (_hasGallery && !_zoomed) {
      if (action == ViewerKey.left) {
        if (_index > 0) _goTo(_index - 1);
        return KeyEventResult.handled;
      }
      if (action == ViewerKey.right) {
        if (_index < widget.entries.length - 1) _goTo(_index + 1);
        return KeyEventResult.handled;
      }
    }
    if (_view.image.isEmpty) return KeyEventResult.ignored;
    final from = _goal ?? _view.value;
    final scale = from.getMaxScaleOnAxis();
    final at = from.getTranslation();
    final center = _view.stage.center(Offset.zero);
    Matrix4 zoom(double factor) {
      final next = (scale * factor).clamp(1.0, _maxScale);
      final ratio = next / scale;
      return Matrix4.identity()
        ..translateByDouble(center.dx - (center.dx - at.x) * ratio, center.dy - (center.dy - at.y) * ratio, 0, 1)
        ..scaleByDouble(next, next, 1, 1);
    }

    Matrix4? pan(double dx, double dy) {
      if (scale <= 1.001) return null;
      final step = _keyStep * (UiScale.touchOf(context) ? 1 : desktopPx);
      return from.clone()..setTranslationRaw(at.x + dx * step, at.y + dy * step, at.z);
    }

    final target = switch (action) {
      ViewerKey.zoomIn => zoom(_keyScale),
      ViewerKey.zoomOut => zoom(1 / _keyScale),
      ViewerKey.fit => Matrix4.identity(),
      // 左鍵看左邊：圖往右移。
      ViewerKey.left => pan(1, 0),
      ViewerKey.right => pan(-1, 0),
      ViewerKey.up => pan(0, 1),
      ViewerKey.down => pan(0, -1),
    };
    if (target == null) return KeyEventResult.ignored;
    _animateTo(target);
    return KeyEventResult.handled;
  }

  /// 回到整張。
  void _fit() => _animateTo(Matrix4.identity());

  /// 雙擊：沒放大時放大（長圖切換為適應寬度，一般圖以點的位置 [at] 為中心放大兩倍），放大時回到整張。
  void _doubleTap(Offset at) {
    if (_zoomed) return _fit();
    final stage = _view.stage;
    final image = _view.image;
    final tall = image.width > 0 && image.height > image.width * 1.8 && stage.width / image.width > 1.25;
    if (tall) {
      final fitWidth = (stage.width / image.width).clamp(1.25, _maxScale);
      final cx = stage.width / 2;
      _animateTo(
        Matrix4.identity()
          ..translateByDouble(-cx * (fitWidth - 1), -at.dy * (fitWidth - 1), 0, 1)
          ..scaleByDouble(fitWidth, fitWidth, 1, 1),
      );
      return;
    }
    _animateTo(
      Matrix4.identity()
        ..translateByDouble(-at.dx * (_doubleScale - 1), -at.dy * (_doubleScale - 1), 0, 1)
        ..scaleByDouble(_doubleScale, _doubleScale, 1, 1),
    );
  }

  /// 一個 CSS 像素在這裡多大（點擊的距離是網頁端的 CSS 像素）。
  double get _px => UiScale.touchOf(context) ? 1.0 : desktopPx;

  /// 按下（網頁端 onPointerDown）：滑鼠只接左鍵；照按著的手指重新判斷。
  void _pointerDown(PointerDownEvent event) {
    if (event.kind == PointerDeviceKind.mouse && event.buttons != kPrimaryMouseButton) return;
    _mouse = event.kind == PointerDeviceKind.mouse;
    _pointers[event.pointer] = event.localPosition;
    _restart();
  }

  /// 照按著的手指重新開始（網頁端 restart）：一指從這裡起算（[afterPinch]：剛放開縮放的另一指，放開不算點擊），兩指以上是
  /// 縮放。
  void _restart({bool afterPinch = false}) {
    _press = _pointers.length == 1 ? (start: _pointers.values.single, moved: afterPinch) : null;
  }

  void _pointerMove(PointerMoveEvent event) {
    if (!_pointers.containsKey(event.pointer)) return;
    _pointers[event.pointer] = event.localPosition;
    final press = _press;
    if (press == null || press.moved) return;
    if ((event.localPosition - press.start).distance >= _tapSlop * _px) _press = (start: press.start, moved: true);
  }

  /// 放開（網頁端 onPointerUp）：一指沒動過才是點擊；縮放放開一指時剩下那一指放開也不算。
  void _pointerUp(PointerUpEvent event) {
    final at = _pointers.remove(event.pointer);
    if (at == null) return;
    final press = _press;
    if (_pointers.isEmpty && press != null && !press.moved) {
      _press = null;
      _tap(at);
      return;
    }
    _restart(afterPinch: press == null);
  }

  void _pointerCancel(PointerCancelEvent event) {
    if (_pointers.remove(event.pointer) == null) return;
    _restart(afterPinch: true);
  }

  /// 點了一下（網頁端 tap）：跟上一次在 300ms 內、30 以內是雙擊；不然沒放大時點在圖片以外（還沒有圖時點哪裡都算）就關閉。
  void _tap(Offset at) {
    final last = _lastTap;
    _lastTapTimer?.cancel();
    if (last != null && (at - last).distance < _doubleSlop * _px) {
      _lastTap = null;
      _doubleTap(at);
      return;
    }
    _lastTap = at;
    _lastTapTimer = Timer(_doubleTime, () => _lastTap = null);
    if (!_zoomed && !_onImage(at)) _close();
  }

  /// [at]（看圖畫面裡的位置）在圖上（網頁端 onImage，含邊上）；還沒有圖時都不算。
  bool _onImage(Offset at) {
    if (_view.image.isEmpty) return false;
    final fit = Rect.fromCenter(
      center: _view.stage.center(Offset.zero),
      width: _view.image.width,
      height: _view.image.height,
    );
    final shown = MatrixUtils.transformRect(_view.value, fit).shift(Offset(0, _dy));
    return at.dx >= shown.left && at.dx <= shown.right && at.dy >= shown.top && at.dy <= shown.bottom;
  }

  void _start(ScaleStartDetails details) {
    _back.stop();
    // 手指、滾輪接手：雙擊與鍵盤的動畫停在這裡（不然兩邊搶著改）。
    _zoom.stop();
    _goal = null;
    _swiping = false;
    _decided = false;
    _moved = Offset.zero;
    if (_zoomed && details.pointerCount == 1) setState(() => _dragging = true);
  }

  void _update(ScaleUpdateDetails details) {
    // 多圖模式下未放大時由外層垂直拖曳處理上下滑關閉，避免與 PageView 左右切頁衝突。
    if (_hasGallery || details.pointerCount != 1 || _zoomed || _mouse) {
      _decided = true;
      return;
    }
    _moved += details.focalPointDelta;
    if (!_decided) {
      // 移動超過 8 才算數；上下比左右多才是上下滑（網頁端 TAP_PX）。
      if (_moved.distance < 8) return;
      _decided = true;
      _swiping = _moved.dy.abs() > _moved.dx.abs();
    }
    if (_swiping) setState(() => _dy = _moved.dy);
  }

  void _end(ScaleEndDetails details) {
    if (_dragging) setState(() => _dragging = false);
    if (!_swiping) return;
    _swiping = false;
    if (_dy.abs() > _swipeClose || details.velocity.pixelsPerSecond.dy.abs() > _swipeSpeed) {
      _close();
      return;
    }
    _backFrom = _dy;
    _back.forward(from: 0);
  }

  void _vDragStart(DragStartDetails details) {
    if (_mouse || _zoomed) return;
    _back.stop();
    _swiping = true;
    _moved = Offset.zero;
  }

  void _vDragUpdate(DragUpdateDetails details) {
    if (!_swiping || _mouse || _zoomed) return;
    _moved += Offset(0, details.delta.dy);
    setState(() => _dy = _moved.dy);
  }

  void _vDragEnd(DragEndDetails details) {
    if (!_swiping) return;
    _swiping = false;
    if (_dy.abs() > _swipeClose || (details.primaryVelocity ?? 0).abs() > _swipeSpeed) {
      _close();
      return;
    }
    _backFrom = _dy;
    _back.forward(from: 0);
  }

  void _vDragCancel() {
    if (!_swiping) return;
    _swiping = false;
    _backFrom = _dy;
    _back.forward(from: 0);
  }

  Widget _buildPage(int index, {required bool active, required bool touch, required double px}) {
    final entry = widget.entries[index];
    return FutureBuilder<_Picture>(
      future: _futureFor(index),
      builder: (context, snapshot) {
        // 頁面在 Navigator 底下、沒有預設的文字樣式：照共用的字型寫（粗細才對），拿掉預設的底線。
        final state = TapText.sans(
          12.0714,
          color: _ink.withValues(alpha: 0.7),
        ).copyWith(decoration: TextDecoration.none);
        if (snapshot.hasError) {
          return Center(
            child: Semantics(
              liveRegion: true,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 8 * px,
                children: [
                  TapIconView(TapIcon.triangleAlert, size: 20 * px, color: _ink.withValues(alpha: 0.7)),
                  Text('图片无法显示', style: state),
                ],
              ),
            ),
          );
        }
        final picture = snapshot.data;
        if (picture == null) {
          return Center(
            child: Semantics(
              label: '正在载入图片',
              child: Spinner(size: 22 * px, color: _ink.withValues(alpha: 0.7)),
            ),
          );
        }
        // 向量圖（對話裡的 SVG）：放大不失真，透明的地方襯格子底。
        final vector = picture.vector && entry.vector;
        Widget content = LayoutBuilder(
          builder: (context, stage) {
            final pad = (stage.maxWidth * (touch ? 1 : 14 / 13) < 600 ? 0 : 40) * px;
            final width = picture.width * px;
            final height = picture.height * px;
            // 向量圖整張放得下就好，不受原本的大小限制。
            final ratio = [
              vector ? double.infinity : 1.0,
              (stage.maxWidth - pad * 2) / width,
              (stage.maxHeight - pad * 2) / height,
            ].reduce(math.min);
            final fitted = Size(width * ratio, height * ratio);
            // 拖動、縮放的範圍照目前這張圖（[clampView]）。
            if (active) {
              _view.stage = stage.biggest;
              _view.image = fitted;
            }
            // 游標（網頁端 `.viewer-image`）：整張時是放大鏡，放大後是張開的手，拖動時是抓著的手。
            return Center(
              child: MouseRegion(
                cursor: active && _dragging
                    ? SystemMouseCursors.grabbing
                    : active && _zoomed
                    ? SystemMouseCursors.grab
                    : SystemMouseCursors.zoomIn,
                child: SizedBox(
                  width: fitted.width,
                  height: fitted.height,
                  child: picture.vector
                      ? CustomPaint(
                          painter: vector ? const Checkerboard(cell: 16) : null,
                          child: SvgPicture.memory(picture.bytes, fit: BoxFit.fill),
                        )
                      : Image.memory(
                          picture.bytes,
                          fit: BoxFit.fill,
                          // 未放大時用 medium 避免配置整套 mipmap；放大後切為 high 保持細節清晰。
                          filterQuality: active && _scale > 1.05 ? FilterQuality.high : FilterQuality.medium,
                          gaplessPlayback: true,
                        ),
                ),
              ),
            );
          },
        );
        if (!active) return content;
        final usePinchGuard = (touch && _hasGallery && !_zoomed) || _pinching;
        content = InteractiveViewer(
          transformationController: _view,
          // 多圖畫廊未放大時關閉 InteractiveViewer 自身的 ScaleGestureRecognizer（它也會搶單指橫滑），
          // 觸控雙指捏合改由外層 [_PinchOnlyScaleRecognizer] 接手，單指橫滑完全留給 PageView。
          panEnabled: !_hasGallery || _zoomed,
          scaleEnabled: !usePinchGuard,
          // 1–8 倍（網頁端 MIN、MAX）：不能縮得比整張小。
          minScale: 1,
          maxScale: _maxScale,
          scaleFactor: _wheelScale,
          onInteractionStart: _start,
          onInteractionUpdate: _update,
          onInteractionEnd: _end,
          child: content,
        );
        content = RawGestureDetector(
          behavior: HitTestBehavior.translucent,
          gestures: usePinchGuard
              ? <Type, GestureRecognizerFactory>{
                  _PinchOnlyScaleRecognizer: GestureRecognizerFactoryWithHandlers<_PinchOnlyScaleRecognizer>(
                    _PinchOnlyScaleRecognizer.new,
                    (instance) {
                      instance
                        ..onStart = (details) {
                          _back.stop();
                          _zoom.stop();
                          _goal = null;
                          _pinching = true;
                          _pinchBaseScale = _scale;
                          _pinchLastFocal = details.localFocalPoint;
                        }
                        ..onUpdate = (details) {
                          if (!_pinching) return;
                          final current = _view.value;
                          final prevScale = current.getMaxScaleOnAxis();
                          final nextScale = (_pinchBaseScale * details.scale).clamp(1.0, _maxScale);
                          final ratio = nextScale / prevScale;
                          final at = current.getTranslation();
                          final focal = details.localFocalPoint;
                          final delta = focal - _pinchLastFocal;
                          _pinchLastFocal = focal;
                          final nx = focal.dx - (focal.dx - at.x - delta.dx) * ratio;
                          final ny = focal.dy - (focal.dy - at.y - delta.dy) * ratio;
                          _view.value = Matrix4.identity()
                            ..translateByDouble(nx, ny, 0, 1)
                            ..scaleByDouble(nextScale, nextScale, 1, 1);
                        }
                        ..onEnd = (_) {
                          if (_pinching && mounted) setState(() => _pinching = false);
                        };
                    },
                  ),
                }
              : const <Type, GestureRecognizerFactory>{},
          child: content,
        );
        return Transform.translate(offset: Offset(0, _dy), child: content);
      },
    );
  }

  Widget _actionChip({
    required double px,
    required bool touch,
    required TapIcon icon,
    required String label,
    required String semantics,
    bool busy = false,
    required VoidCallback? onTap,
  }) {
    final textStyle = TapText.sans(
      11.5,
      height: 16,
      weight: FontWeight.w500,
      color: onTap == null && !busy ? _ink.withValues(alpha: 0.45) : _ink,
      letterSpacing: noSpacing,
    ).copyWith(decoration: TextDecoration.none);
    return _Chip(
      px: px,
      height: touch ? 36 : 30 * px,
      label: semantics,
      onTap: onTap,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 5 * px,
        children: [
          if (busy)
            Spinner(size: 13 * px, color: _ink)
          else
            TapIconView(icon, size: 14 * px, color: onTap == null ? _ink.withValues(alpha: 0.45) : _ink),
          Text(label, style: textStyle),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final padding = MediaQuery.paddingOf(context);
    final touch = UiScale.touchOf(context);
    // 網頁端寫死的 CSS 像素（關閉鍵、提示、圖的大小）：電腦上乘 desktopPx，放大 14/13 之後一樣大。
    final px = touch ? 1.0 : desktopPx;
    final fade = math.max(0.2, 1 - _dy.abs() / 360);
    final percent = _zoomed ? (_scale * 100).round() : null;
    final currentFuture = _futureFor(_index);
    Widget stageChild = _hasGallery
        ? GestureDetector(
            behavior: HitTestBehavior.translucent,
            onVerticalDragStart: _zoomed ? null : _vDragStart,
            onVerticalDragUpdate: _zoomed ? null : _vDragUpdate,
            onVerticalDragEnd: _zoomed ? null : _vDragEnd,
            onVerticalDragCancel: _zoomed ? null : _vDragCancel,
            child: PageView.builder(
              controller: _pages,
              itemCount: widget.entries.length,
              physics: _zoomed ? const NeverScrollableScrollPhysics() : const PageScrollPhysics(),
              onPageChanged: _pageChanged,
              itemBuilder: (context, index) => _buildPage(index, active: index == _index, touch: touch, px: px),
            ),
          )
        : _buildPage(0, active: true, touch: touch, px: px);

    // 深色底：系統狀態列的時間、電量換成淺色字（網頁端改不了狀態列，App 可以）。
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: systemOverlayStyle(dark: true),
      // 焦點在看圖本身（網頁端 focus: 'self'）：電腦可以直接用鍵盤縮放；Tab 只走按鈕與倍數，不停在這一層。
      child: Focus(
        focusNode: _focus,
        autofocus: true,
        skipTraversal: true,
        onKeyEvent: _key,
        child: Semantics(
          scopesRoute: true,
          namesRoute: true,
          explicitChildNodes: true,
          label: _current.label,
          child: Stack(
            children: [
              Positioned.fill(
                child: ColoredBox(color: _backdrop.withValues(alpha: fade)),
              ),
              // 看圖的畫面（網頁端 `.viewer-stage`）：整塊都接點擊（還在載入、讀不到時也是），關閉鍵與倍數疊在上面、不經過這裡。
              Positioned.fill(
                child: Listener(
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: _pointerDown,
                  onPointerMove: _pointerMove,
                  onPointerUp: _pointerUp,
                  onPointerCancel: _pointerCancel,
                  child: stageChild,
                ),
              ),
              if (_hasGallery)
                Positioned(
                  top: math.max(12 * px, padding.top) + 5 * px,
                  left: 60 * px,
                  right: 60 * px,
                  child: Center(
                    child: Semantics(
                      label: '第 ${_index + 1} 张，共 ${widget.entries.length} 张',
                      child: _Chip(
                        px: px,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 6 * px,
                          children: [
                            Text(
                              '${_index + 1} / ${widget.entries.length}',
                              style:
                                  TapText.sans(
                                    11.5,
                                    height: 16,
                                    weight: FontWeight.w500,
                                    color: _ink,
                                    letterSpacing: noSpacing,
                                  ).copyWith(
                                    decoration: TextDecoration.none,
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                  ),
                            ),
                            if (_current.label.isNotEmpty && _current.label != '图片')
                              Flexible(
                                child: Text(
                                  '· ${_current.label}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TapText.sans(
                                    11.5,
                                    height: 16,
                                    color: _ink.withValues(alpha: 0.78),
                                    letterSpacing: noSpacing,
                                  ).copyWith(decoration: TextDecoration.none),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              if (!touch && _hasGallery && !_zoomed && _index > 0)
                Positioned(
                  left: math.max(12 * px, padding.left),
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: _Chip(
                      px: px,
                      label: '上一张',
                      onTap: () => _goTo(_index - 1),
                      square: true,
                      child: TapIconView(TapIcon.chevronLeft, size: 20 * px, color: _ink),
                    ),
                  ),
                ),
              if (!touch && _hasGallery && !_zoomed && _index < widget.entries.length - 1)
                Positioned(
                  right: math.max(12 * px, padding.right),
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: _Chip(
                      px: px,
                      label: '下一张',
                      onTap: () => _goTo(_index + 1),
                      square: true,
                      child: TapIconView(TapIcon.chevronRight, size: 20 * px, color: _ink),
                    ),
                  ),
                ),
              Positioned(
                top: math.max(12 * px, padding.top),
                right: math.max(12 * px, padding.right),
                child: _Chip(
                  px: px,
                  label: '关闭',
                  onTap: _close,
                  square: true,
                  child: TapIconView(TapIcon.x, size: 20 * px, color: _ink),
                ),
              ),
              if (percent != null || _hint || _hasActions)
                Positioned(
                  left: math.max(12 * px, padding.left),
                  right: math.max(12 * px, padding.right),
                  bottom: math.max(18 * px, padding.bottom),
                  child: Center(
                    child: FutureBuilder<_Picture>(
                      future: currentFuture,
                      builder: (context, snapshot) {
                        final bytes = snapshot.data?.bytes;
                        final showZoomOrHint = percent != null || (_hint && snapshot.hasData);
                        Widget? zoomChip;
                        if (showZoomOrHint) {
                          final text = percent != null
                              ? '$percent%'
                              : touch
                              ? '双指缩放 · 双击放大'
                              : '滚轮缩放 · 双击放大';
                          // 字級跟著介面縮放（calc(12 * var(--u))，電腦上放大後是 12），高與內距是寫死的 CSS 像素。
                          zoomChip = _Chip(
                            px: px,
                            label: percent == null ? null : '已放大到 $percent%，回到整张',
                            onTap: percent == null ? null : _fit,
                            child: Text(
                              text,
                              style:
                                  TapText.sans(
                                    11.1429,
                                    height: 16.7143,
                                    color: percent != null ? _ink : _ink.withValues(alpha: 0.85),
                                  ).copyWith(
                                    decoration: TextDecoration.none,
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                  ),
                            ),
                          );
                        }
                        if (!_hasActions) return zoomChip ?? const SizedBox.shrink();
                        final actions = <Widget>[
                          if (_hasCopy)
                            _actionChip(
                              px: px,
                              touch: touch,
                              icon: _copyState == _ActionState.done ? TapIcon.check : TapIcon.copy,
                              label: switch (_copyState) {
                                _ActionState.done => '已复制',
                                _ActionState.failed => '复制失败',
                                _ => '复制',
                              },
                              semantics: _copyState == _ActionState.done ? '已复制图片' : '复制图片',
                              busy: _copyState == _ActionState.busy,
                              onTap: bytes == null ? null : () => unawaited(_runCopy(bytes)),
                            ),
                          if (_hasSave)
                            _actionChip(
                              px: px,
                              touch: touch,
                              icon: _saveState == _ActionState.done ? TapIcon.check : TapIcon.download,
                              label: switch (_saveState) {
                                _ActionState.done => widget.savedLabel,
                                _ActionState.failed => '保存失败',
                                _ => widget.saveLabel,
                              },
                              semantics: _saveState == _ActionState.done
                                  ? (widget.savedLabel == '已保存' ? '已保存图片' : widget.savedLabel)
                                  : (widget.saveLabel == '保存' ? '保存图片' : widget.saveLabel),
                              busy: _saveState == _ActionState.busy,
                              onTap: bytes == null ? null : () => unawaited(_runSave(bytes)),
                            ),
                          if (widget.onAnnotate != null)
                            _actionChip(
                              px: px,
                              touch: touch,
                              icon: TapIcon.pencil,
                              label: '标注',
                              semantics: '标注图片',
                              onTap: widget.onAnnotate,
                            ),
                          if (_hasShare)
                            _actionChip(
                              px: px,
                              touch: touch,
                              icon: TapIcon.share,
                              label: _shareState == _ActionState.failed ? '分享失败' : '分享',
                              semantics: '分享图片',
                              busy: _shareState == _ActionState.busy,
                              onTap: bytes == null ? null : () => unawaited(_runShare(bytes)),
                            ),
                        ];
                        return Column(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 8 * px,
                          children: [
                            ?zoomChip,
                            SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              clipBehavior: Clip.none,
                              child: Row(mainAxisSize: MainAxisSize.min, spacing: 8 * px, children: actions),
                            ),
                          ],
                        );
                      },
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

/// 關閉鍵與底部的倍數、提示（網頁端 `.viewer-close`、`.viewer-zoom`）：關閉鍵 40 見方，倍數與提示高 30、左右各 12，
/// 膠囊形，深色半透明的底加 14 的毛玻璃；外面一圈 1 的白邊（12%）與往下 4、模糊 14 的陰影，跟 CSS 的 box-shadow 一樣只
/// 畫在框外。滑過時底色變深（`:hover`，150ms），游標是手指（`button`），Tab 移得到（[FocusTap]）。[onTap] 是 null 時是
/// 提示（`.is-hint`：不接滑鼠、不變色、語意上不唸）。數字是 CSS 像素，[px] 是一個 CSS 像素在這裡多大。
class _Chip extends StatefulWidget {
  const _Chip({required this.px, required this.child, this.label, this.onTap, this.square = false, this.height});

  final double px;
  final Widget child;
  final String? label;
  final VoidCallback? onTap;

  /// 關閉鍵：40 見方；不然高 30、寬度跟著字。
  final bool square;
  final double? height;

  @override
  State<_Chip> createState() => _ChipState();
}

class _ChipState extends State<_Chip> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final px = widget.px;
    final height = widget.height ?? (widget.square ? 40 : 30) * px;
    final radius = BorderRadius.circular(TapSizes.radiusPill);
    final body = CustomPaint(
      painter: _ChipShadow(px),
      child: ClipRRect(
        borderRadius: radius,
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 14 * px, sigmaY: 14 * px),
          child: AnimatedContainer(
            duration: TapMotion.fast,
            curve: Curves.ease,
            width: widget.square ? height : null,
            height: height,
            padding: widget.square ? null : EdgeInsets.symmetric(horizontal: 12 * px),
            decoration: BoxDecoration(color: _hover ? _buttonHover : _button, borderRadius: radius),
            // 寬度跟著字（Container 給了 alignment 會撐滿整列）。
            child: Center(widthFactor: widget.square ? null : 1, child: widget.child),
          ),
        ),
      ),
    );
    final onTap = widget.onTap;
    if (onTap == null) return ExcludeSemantics(child: IgnorePointer(child: body));
    return FocusTap(
      onTap: onTap,
      radius: height / 2,
      unit: px,
      child: Semantics(
        button: true,
        label: widget.label,
        onTap: onTap,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(onTap: onTap, child: body),
        ),
      ),
    );
  }
}

/// 膠囊外面的一圈白邊與陰影（`0 0 0 1px rgb(255 255 255 / 0.12), 0 4px 14px rgb(0 0 0 / 0.22)`）：只畫在框外。Flutter 的
/// BoxShadow 連框底下也畫，半透明的底會透出陰影，所以挖掉框裡那一塊。
class _ChipShadow extends CustomPainter {
  const _ChipShadow(this.px);

  final double px;

  @override
  void paint(Canvas canvas, Size size) {
    final box = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(size.shortestSide / 2));
    canvas.save();
    canvas.clipPath(
      Path()
        ..fillType = PathFillType.evenOdd
        ..addRect((Offset.zero & size).inflate(40 * px))
        ..addRRect(box),
    );
    // CSS 先寫的畫在上面：白邊蓋在陰影上。
    final drop = BoxShadow(color: const Color(0x38000000), offset: Offset(0, 4 * px), blurRadius: 14 * px);
    canvas.drawRRect(box.shift(drop.offset), drop.toPaint());
    canvas.drawRRect(box.inflate(1 * px), Paint()..color = const Color(0x1fffffff));
    canvas.restore();
  }

  @override
  bool shouldRepaint(_ChipShadow old) => old.px != px;
}

/// 透明圖的格子底（網頁端的 conic-gradient）：[base] 的底，每 [cell] 見方的格子右上、左下各一塊 [ink]（錐形漸層從 12 點鐘
/// 順時針）。預設是看圖與向量縮圖的白底、#e9e9e9，不分深淺色；右側欄「文件」的圖片預覽照主題的 --surface、--muted。
class Checkerboard extends CustomPainter {
  const Checkerboard({required this.cell, this.base = const Color(0xFFFFFFFF), this.ink = const Color(0xFFE9E9E9)});

  final double cell;
  final Color base;
  final Color ink;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = base);
    final paint = Paint()..color = ink;
    final half = cell / 2;
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    for (var y = 0.0; y < size.height; y += cell) {
      for (var x = 0.0; x < size.width; x += cell) {
        canvas.drawRect(Rect.fromLTWH(x + half, y, half, half), paint);
        canvas.drawRect(Rect.fromLTWH(x, y + half, half, half), paint);
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(Checkerboard old) => old.cell != cell || old.base != base || old.ink != ink;
}
