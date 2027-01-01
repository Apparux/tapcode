// 圖片標注：傳給 CLI 之前在附的圖上畫筆、方框、圈出、箭頭、寫字，可以撤銷、重做。對應 web/src/ImageMarkup.tsx 與
// markup.css：跟看圖一樣不分主題的深色全螢幕；上面「取消」「标注」「完成」，中間整張圖（等比例放進可用的範圍，四周留
// 12），下面工具、顏色、撤銷與重做（手機上一列放不下：工具與撤銷一列，顏色另起一列）。輸入卡上點附的圖（還沒畫成小膠囊：
// 點草稿裡那段引用）選「标注…」打開；完成後畫好的圖上傳成新檔，換掉草稿裡原圖的引用（session_screen.dart）。「标注这个画面…」
// 截下 App 的畫面後也在這裡畫（lib/pages/self_annotate.dart，沒畫記號按「完成」時照樣交出截圖）。
// 底下一層是原圖加上畫好的標注（撤銷、重做時整層重畫），上面一層只畫正在畫的那一筆，跟著手指每一格重畫（版面照網頁，
// 動態可以超越：跟著螢幕更新率畫）。畫的算法在 lib/logic/markup.dart，畫法在 lib/ui/markup_paint.dart。
// 跟網頁端不同：標好的 JPEG 原生版用 image 套件編（platform 的 encodeJpeg）；文字用打包的內文字。
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../logic/markup.dart';
import '../../platform/platform.dart' show encodeJpeg;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show Spinner;
import '../../ui/cursor_blink.dart';
import '../../ui/dark_screen.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/markup_paint.dart';

/// 標好的圖：內容、檔名（原檔名加「标注」）與型別；傳回後關上，丟錯時把訊息寫在畫面上、留在標注裡。
typedef MarkupDone = Future<void> Function(Uint8List bytes, String name, String type);

/// [MarkupDone] 不收這張圖時丟出（例如會話已結束，沒有輸入卡可以放）：[message] 照寫在標注的畫面上，標注留著。
class MarkupRefused implements Exception {
  const MarkupRefused(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 打開圖片標注（淡入，蓋住整個畫面）。[load] 讀原圖，[name] 是原檔名。[plain]：沒畫記號就按「完成」時照樣交出原圖
/// （「标注这个画面…」：截圖本身就要放進輸入卡）；不給時沒畫記號的「完成」跟取消一樣（附的圖照舊不換）。
Future<void> showImageMarkup(
  BuildContext context, {
  required Future<Uint8List> Function() load,
  required String name,
  required MarkupDone onDone,
  bool plain = false,
}) {
  // 標注畫面佔滿整頁：先收起鍵盤（網頁端先讓輸入框失去焦點）。
  FocusManager.instance.primaryFocus?.unfocus();
  return Navigator.of(context, rootNavigator: true).push<void>(
    PageRouteBuilder<void>(
      transitionDuration: TapMotion.normal,
      reverseTransitionDuration: TapMotion.fast,
      pageBuilder: (context, animation, _) => DarkScreen(
        child: ImageMarkup(load: load, name: name, onDone: onDone, plain: plain),
      ),
      transitionsBuilder: (context, animation, _, child) => FadeTransition(
        opacity: CurvedAnimation(parent: animation, curve: tapEase, reverseCurve: Curves.easeIn),
        child: child,
      ),
    ),
  );
}

/// 工具（網頁端的 TOOLS）：名稱、電腦上的快捷鍵、圖示。
const _tools = [
  (tool: MarkTool.pen, label: '画笔', key: 'P', icon: TapIcon.penLine),
  (tool: MarkTool.rect, label: '方框', key: 'R', icon: TapIcon.square),
  (tool: MarkTool.ellipse, label: '圈出', key: 'O', icon: TapIcon.circle),
  (tool: MarkTool.arrow, label: '箭头', key: 'A', icon: TapIcon.arrowUpRight),
  (tool: MarkTool.text, label: '文字', key: 'T', icon: TapIcon.typeIcon),
];

/// 正在畫的那一筆：手指移動時一直改它，通知上面那一層重畫。
class _Live extends ChangeNotifier {
  Mark? mark;
  int? pointer;

  void set(Mark? next, [int? by]) {
    mark = next;
    pointer = next == null ? null : by;
    notifyListeners();
  }

  void touch() => notifyListeners();
}

class ImageMarkup extends StatefulWidget {
  const ImageMarkup({super.key, required this.load, required this.name, required this.onDone, this.plain = false});

  final Future<Uint8List> Function() load;
  final String name;
  final MarkupDone onDone;

  /// 沒畫記號就按「完成」時照樣交出原圖（見 [showImageMarkup]）。
  final bool plain;

  @override
  State<ImageMarkup> createState() => _ImageMarkupState();
}

class _ImageMarkupState extends State<ImageMarkup> {
  ui.Image? _image;

  /// 讀到的原圖（[ImageMarkup.plain] 時沒畫記號就交出它）。
  Uint8List? _bytes;

  /// 畫布的像素大小（太大的圖縮小，見 canvasSize）。
  ({int width, int height})? _size;
  var _failed = false;
  var _tool = MarkTool.pen;
  String _color = markColors.first.value;
  final _marks = <Mark>[];
  final _undone = <Mark>[];

  /// 正在打的字：放在哪裡（畫布座標）；內容在 [_text]。取消文字輸入時暫存未提交文字防止遺失。
  Offset? _typing;
  String _stashedText = '';
  final _text = TextEditingController();
  final _textFocus = FocusNode();
  var _saving = false;
  var _error = '';
  var _leaving = false;
  final _live = _Live();

  /// 畫布雙指縮放與平移控制（單指繪製、雙指縮放與平移互不搶奪）。
  final _transform = TransformationController();
  final _pointers = <int>{};
  var _zoomed = false;

  /// 文字工具按下的位置：放開時沒怎麼移動才算點一下。
  ({int pointer, Offset at})? _tap;
  final _keys = FocusNode(debugLabel: '标注图片');

  @override
  void initState() {
    super.initState();
    _text.addListener(_typed);
    _transform.addListener(_transformChanged);
    unawaited(_read());
  }

  @override
  void dispose() {
    _text.removeListener(_typed);
    _transform.removeListener(_transformChanged);
    _transform.dispose();
    _text.dispose();
    _textFocus.dispose();
    _keys.dispose();
    _live.dispose();
    _image?.dispose();
    super.dispose();
  }

  void _transformChanged() {
    final scale = _transform.value.getMaxScaleOnAxis();
    final shift = _transform.value.getTranslation().length;
    final next = scale > 1.01 || shift > 2.0;
    if (next != _zoomed && mounted) setState(() => _zoomed = next);
  }

  void _resetZoom() {
    _transform.value = Matrix4.identity();
    if (_zoomed) setState(() => _zoomed = false);
  }

  Future<void> _read() async {
    try {
      final bytes = await widget.load();
      // 整張解碼：照片的方向（EXIF）由解碼器轉好，寬高照轉好的算；太大的圖畫在縮小的畫布上。
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      codec.dispose();
      if (!mounted) {
        frame.image.dispose();
        return;
      }
      setState(() {
        _image = frame.image;
        _bytes = bytes;
        _size = canvasSize(frame.image.width, frame.image.height);
      });
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  void _typed() {
    if (_typing != null) {
      setState(() {});
      _live.touch();
    }
  }

  TextMark? get _typingMark {
    final at = _typing;
    final size = _size;
    if (at == null || size == null || _text.text.isEmpty) return null;
    return TextMark(color: _color, size: textSize(size.width, size.height), at: at, text: _text.text);
  }

  void _commit(Mark mark) => setState(() {
    _marks.add(mark);
    _undone.clear();
  });

  void _stopTyping({bool stash = false}) {
    if (stash && _text.text.trim().isNotEmpty) {
      _stashedText = _text.text;
    } else if (!stash) {
      _stashedText = '';
    }
    _typing = null;
    _text.clear();
    _textFocus.unfocus();
  }

  void _commitText() {
    if (_typing == null) return;
    final mark = _typingMark;
    setState(() {
      if (mark != null && mark.text.trim().isNotEmpty) {
        _marks.add(mark);
        _undone.clear();
      }
      _stopTyping();
    });
  }

  void _undo() {
    if (_typing != null) return setState(() => _stopTyping(stash: true));
    if (_marks.isEmpty) return;
    setState(() => _undone.add(_marks.removeLast()));
  }

  void _redo() {
    if (_undone.isEmpty) return;
    setState(() => _marks.add(_undone.removeLast()));
  }

  bool get _hasUnsaved =>
      _marks.isNotEmpty || (_typing != null && _text.text.trim().isNotEmpty) || _stashedText.trim().isNotEmpty;

  void _cancel() {
    if (_hasUnsaved && !_leaving) {
      setState(() => _leaving = true);
    } else {
      Navigator.of(context).maybePop();
    }
  }

  Future<void> _finish() async {
    if (_saving) return;
    if (_typing != null) _commitText();
    final image = _image;
    final size = _size;
    final jpeg = isJpegName(widget.name);
    if (_marks.isEmpty || image == null || size == null) {
      // 沒畫記號：附的圖照舊不換，關上就好；「标注这个画面…」的截圖本身就要放進輸入卡（plain），交出原圖。
      final original = _bytes;
      if (widget.plain && original != null && image != null) {
        setState(() {
          _saving = true;
          _error = '';
        });
        await _deliver(original, widget.name, jpeg ? 'image/jpeg' : 'image/png');
        return;
      }
      Navigator.of(context).maybePop();
      return;
    }
    setState(() {
      _saving = true;
      _error = '';
    });
    Uint8List? bytes;
    try {
      final marked = await renderMarked(image, List.of(_marks), size.width, size.height);
      try {
        if (jpeg) {
          final rgba = await marked.toByteData(format: ui.ImageByteFormat.rawRgba);
          if (rgba != null) {
            bytes = await encodeJpeg(
              rgba.buffer.asUint8List(rgba.offsetInBytes, rgba.lengthInBytes),
              size.width,
              size.height,
            );
          }
        } else {
          final png = await marked.toByteData(format: ui.ImageByteFormat.png);
          bytes = png?.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
        }
      } finally {
        marked.dispose();
      }
    } catch (_) {
      bytes = null;
    }
    if (!mounted) return;
    if (bytes == null) {
      setState(() {
        _saving = false;
        _error = '无法导出图片';
      });
      return;
    }
    await _deliver(bytes, markedName(widget.name, jpeg), jpeg ? 'image/jpeg' : 'image/png');
  }

  /// 交出圖：收下了就關上；上傳失敗、不收的把原因寫在畫面上，留在標注裡。
  Future<void> _deliver(Uint8List bytes, String name, String type) async {
    try {
      await widget.onDone(bytes, name, type);
      if (mounted) Navigator.of(context).pop();
    } catch (problem) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = switch (problem) {
          ApiError(:final message) when message.isNotEmpty => message,
          MarkupRefused(:final message) when message.isNotEmpty => message,
          _ => '上传失败',
        };
      });
    }
  }

  /// 電腦上的快捷鍵（網頁端的 shortcut）：⌘/Ctrl＋Z 撤銷、加 ⇧ 或 ⌘/Ctrl＋Y 重做、⌘/Ctrl＋回車完成、字母換工具；
  /// Esc：打字中先收起打字，確認中先回去，否則取消。打字的欄位裡照它自己的。
  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      if (_typing != null) {
        setState(() => _stopTyping(stash: true));
      } else if (_leaving) {
        setState(() => _leaving = false);
      } else {
        _cancel();
      }
      return KeyEventResult.handled;
    }
    if (_textFocus.hasFocus) return KeyEventResult.ignored;
    final mod = keyboard.isMetaPressed || keyboard.isControlPressed;
    if (mod && key == LogicalKeyboardKey.keyZ) {
      keyboard.isShiftPressed ? _redo() : _undo();
      return KeyEventResult.handled;
    }
    if (mod && key == LogicalKeyboardKey.keyY) {
      _redo();
      return KeyEventResult.handled;
    }
    if (mod && (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter)) {
      unawaited(_finish());
      return KeyEventResult.handled;
    }
    if (!mod && !keyboard.isAltPressed) {
      final label = key.keyLabel.toUpperCase();
      for (final item in _tools) {
        if (item.key == label) {
          setState(() => _tool = item.tool);
          return KeyEventResult.handled;
        }
      }
    }
    return KeyEventResult.ignored;
  }

  /// 畫面上的位置換成畫布的座標。
  Offset _toCanvas(Offset local, Size box) {
    final size = _size!;
    return Offset(local.dx / box.width * size.width, local.dy / box.height * size.height);
  }

  void _down(PointerDownEvent event, Size box) {
    if (_pointers.length >= 2) {
      _tap = null;
      if (_live.mark != null) _live.set(null);
      return;
    }
    if (_live.mark != null || _saving || _size == null) return;
    if (event.kind == PointerDeviceKind.mouse && event.buttons != kPrimaryButton) return;
    if (_tool == MarkTool.text) {
      _tap = (pointer: event.pointer, at: event.position);
      return;
    }
    final point = _toCanvas(event.localPosition, box);
    if (_typing != null) _commitText();
    final size = _size!;
    final width = strokeWidth(size.width, size.height);
    final mark = _tool == MarkTool.pen
        ? PenMark(color: _color, width: width, points: [point])
        : ShapeMark(tool: _tool, color: _color, width: width, from: point, to: point);
    _live.set(mark, event.pointer);
  }

  void _move(PointerMoveEvent event, Size box) {
    if (_pointers.length >= 2) {
      _tap = null;
      if (_live.mark != null) _live.set(null);
      return;
    }
    final mark = _live.mark;
    if (mark == null || _live.pointer != event.pointer) return;
    final point = _toCanvas(event.localPosition, box);
    switch (mark) {
      case PenMark(:final points):
        points.add(point);
      case ShapeMark():
        mark.to = point;
      case TextMark():
        return;
    }
    _live.touch();
  }

  void _up(PointerUpEvent event, Size box) {
    final pressed = _tap;
    if (pressed != null && pressed.pointer == event.pointer) {
      _tap = null;
      if ((event.position - pressed.at).distance > 12) return;
      // 文字：點哪裡就寫在哪裡；正在打字時點別處只換位置；有暫存未提交文字時自動帶回防止遺失。
      setState(() {
        if (_typing == null && _text.text.isEmpty && _stashedText.isNotEmpty) {
          _text.value = TextEditingValue(
            text: _stashedText,
            selection: TextSelection.collapsed(offset: _stashedText.length),
          );
          _stashedText = '';
        }
        _typing = _toCanvas(event.localPosition, box);
      });
      _textFocus.requestFocus();
      return;
    }
    final mark = _live.mark;
    if (mark == null || _live.pointer != event.pointer) return;
    _live.set(null);
    if (!tiny(mark)) _commit(mark);
  }

  void _cancelPointer(PointerCancelEvent event) {
    _tap = null;
    if (_live.pointer == event.pointer) _live.set(null);
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final media = MediaQuery.of(context);
    final padding = media.padding;
    final narrow = media.size.width <= 600;
    // 鍵盤打開時（寫字）整個縮進看得到的範圍，圖跟著縮小（`--vv-height`）。
    final keyboard = media.viewInsets.bottom;
    final tools = _Group(
      label: '工具',
      children: [
        for (final item in _tools)
          _ToolButton(
            icon: item.icon,
            label: item.label,
            checked: _tool == item.tool,
            onTap: () {
              if (item.tool != MarkTool.text && _typing != null) _commitText();
              setState(() => _tool = item.tool);
            },
          ),
      ],
    );
    final colors = _Group(
      label: '颜色',
      children: [
        for (final item in markColors)
          _Swatch(
            color: Color(argbOf(item.value)),
            label: item.label,
            checked: _color == item.value,
            onTap: () {
              setState(() => _color = item.value);
              _live.touch();
            },
          ),
      ],
    );
    final history = _Group(
      children: [
        _ToolButton(icon: TapIcon.undo2, label: '撤销', onTap: _marks.isEmpty && _typing == null ? null : _undo),
        _ToolButton(icon: TapIcon.redo2, label: '重做', onTap: _undone.isEmpty ? null : _redo),
      ],
    );
    final page = Column(
      children: [
        _Bar(
          padding: padding,
          saving: _saving,
          ready: _size != null,
          onCancel: _cancel,
          onDone: () => unawaited(_finish()),
        ),
        Expanded(child: _stage(context, k)),
        if (_error.isNotEmpty)
          Semantics(
            liveRegion: true,
            child: Container(
              margin: EdgeInsets.only(bottom: 2 * k),
              padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 5 * k),
              decoration: ShapeDecoration(color: darkErrorBg, shape: pillShape),
              child: Text(_error, style: TapText.sans(12.0714, height: 18.1, color: const Color(0xffffffff))),
            ),
          ),
        // 打字態隱藏底部畫筆工具欄，為軟鍵盤與畫布騰出可視空間。
        if (_typing == null)
          Padding(
            padding: EdgeInsets.fromLTRB(
              math.max(12 * k, padding.left),
              10 * k,
              math.max(12 * k, padding.right),
              math.max(12 * k, padding.bottom),
            ),
            // 手機上一列放不下：工具與撤銷一列，顏色另起一列（`order: 1`）。
            child: Wrap(
              alignment: WrapAlignment.center,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 16 * k,
              runSpacing: 10 * k,
              children: narrow ? [tools, history, colors] : [tools, colors, history],
            ),
          ),
      ],
    );
    return Focus(
      focusNode: _keys,
      autofocus: true,
      onKeyEvent: _key,
      child: Semantics(
        scopesRoute: true,
        namesRoute: true,
        explicitChildNodes: true,
        label: '标注图片',
        child: ColoredBox(
          color: darkBackdrop,
          child: DefaultTextStyle(
            style: TapText.sans(13, color: darkInk).copyWith(leadingDistribution: TextLeadingDistribution.even),
            child: Padding(
              padding: EdgeInsets.only(bottom: keyboard),
              child: MediaQuery.removePadding(
                context: context,
                removeBottom: keyboard > 0,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    page,
                    // 寫字的欄位浮在圖的上方（鍵盤打開也看得到）。
                    if (_typing != null)
                      Positioned(
                        top: math.max(10 * k, padding.top) + 48 * k,
                        left: 12 * k,
                        right: 12 * k,
                        child: Center(
                          child: _TypeBar(controller: _text, focusNode: _textFocus, onDone: _commitText),
                        ),
                      ),
                    if (_leaving)
                      _Confirm(
                        onStay: () => setState(() => _leaving = false),
                        onLeave: () => Navigator.of(context).pop(),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 中間那一塊（`.markup-stage`）：讀取中、讀不到，或整張圖放進去（四周至少留 12）。
  Widget _stage(BuildContext context, double k) {
    final c = darkInkSoft;
    if (_failed) {
      return Center(
        child: Text('无法读取图片', style: TapText.sans(13, height: 19.5, color: c)),
      );
    }
    final size = _size;
    final image = _image;
    if (size == null || image == null) {
      return Center(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 8 * k,
          children: [
            Spinner(size: 16 * k, color: c),
            Text('正在读取图片…', style: TapText.sans(13, height: 19.5, color: c)),
          ],
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final fit = fitBox(size.width, size.height, constraints.maxWidth - 24 * k, constraints.maxHeight - 24 * k);
        final box = Size(fit.width, fit.height);
        if (box.isEmpty) return const SizedBox();
        return Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (event) {
            final before = _pointers.length;
            _pointers.add(event.pointer);
            if (_pointers.length >= 2) {
              _tap = null;
              if (_live.mark != null) _live.set(null);
              if (before < 2) setState(() {});
            }
          },
          onPointerUp: (event) {
            final before = _pointers.length;
            _pointers.remove(event.pointer);
            if (before >= 2 && _pointers.length < 2) setState(() {});
          },
          onPointerCancel: (event) {
            final before = _pointers.length;
            _pointers.remove(event.pointer);
            if (before >= 2 && _pointers.length < 2) setState(() {});
          },
          child: Stack(
            fit: StackFit.expand,
            children: [
              InteractiveViewer(
                transformationController: _transform,
                minScale: 1.0,
                maxScale: 5.0,
                scaleEnabled: true,
                panEnabled: _pointers.length >= 2,
                boundaryMargin: EdgeInsets.all(80 * k),
                child: Center(
                  child: Container(
                    width: box.width,
                    height: box.height,
                    decoration: const BoxDecoration(
                      boxShadow: [
                        BoxShadow(color: Color(0x14ffffff), spreadRadius: 1),
                        BoxShadow(color: Color(0x73000000), offset: Offset(0, 14), blurRadius: 40),
                      ],
                    ),
                    child: Semantics(
                      container: true,
                      label: '图片',
                      image: true,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          RepaintBoundary(child: CustomPaint(painter: _BasePainter(image, List.of(_marks), size))),
                          Listener(
                            behavior: HitTestBehavior.opaque,
                            onPointerDown: (event) => _down(event, box),
                            onPointerMove: (event) => _move(event, box),
                            onPointerUp: (event) => _up(event, box),
                            onPointerCancel: _cancelPointer,
                            child: MouseRegion(
                              cursor: _tool == MarkTool.text ? SystemMouseCursors.text : SystemMouseCursors.precise,
                              child: RepaintBoundary(
                                child: CustomPaint(painter: _LivePainter(_live, () => _typingMark, size)),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              if (_zoomed)
                Positioned(
                  right: 14 * k,
                  bottom: 12 * k,
                  child: Semantics(
                    button: true,
                    label: '复位缩放',
                    excludeSemantics: true,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _resetZoom,
                      child: Container(
                        constraints: BoxConstraints(minHeight: 34 * k),
                        padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 6 * k),
                        decoration: ShapeDecoration(
                          color: const Color(0xd918181d),
                          shape: StadiumBorder(
                            side: BorderSide(color: const Color(0x33ffffff), width: k),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 5 * k,
                          children: [
                            TapIconView(TapIcon.rotateCcw, size: 14 * k, color: darkInk),
                            Text(
                              '复位',
                              style: TapText.sans(12.0, weight: FontWeight.w500, color: darkInk),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

/// 底下那一層：原圖加上畫好的標注，整張縮放到顯示的大小。
class _BasePainter extends CustomPainter {
  _BasePainter(this.image, this.marks, this.canvasSize);

  final ui.Image image;
  final List<Mark> marks;
  final ({int width, int height}) canvasSize;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      Offset.zero & size,
      Paint()..filterQuality = FilterQuality.medium,
    );
    canvas.save();
    canvas.scale(size.width / canvasSize.width, size.height / canvasSize.height);
    for (final mark in marks) {
      paintMark(canvas, mark);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_BasePainter old) =>
      old.image != image || old.canvasSize != canvasSize || !_sameMarks(old.marks, marks);

  static bool _sameMarks(List<Mark> a, List<Mark> b) {
    if (a.length != b.length) return false;
    for (var index = 0; index < a.length; index++) {
      if (!identical(a[index], b[index])) return false;
    }
    return true;
  }
}

/// 上面那一層：只畫正在畫的那一筆或正在打的字，跟著手指重畫。
class _LivePainter extends CustomPainter {
  _LivePainter(this.live, this.typing, this.canvasSize) : super(repaint: live);

  final _Live live;
  final TextMark? Function() typing;
  final ({int width, int height}) canvasSize;

  @override
  void paint(Canvas canvas, Size size) {
    final mark = live.mark ?? typing();
    if (mark == null) return;
    canvas.save();
    canvas.scale(size.width / canvasSize.width, size.height / canvasSize.height);
    paintMark(canvas, mark);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_LivePainter old) => true;
}

/// 上面一列（`.markup-bar`）：「取消」、「标注」、「完成」左右排開（space-between）；上面讓開狀態列（至少 10），左右
/// 至少 12，下面 8。
class _Bar extends StatelessWidget {
  const _Bar({
    required this.padding,
    required this.saving,
    required this.ready,
    required this.onCancel,
    required this.onDone,
  });

  final EdgeInsets padding;
  final bool saving;
  final bool ready;
  final VoidCallback onCancel;
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(
        math.max(12 * k, padding.left),
        math.max(10 * k, padding.top),
        math.max(12 * k, padding.right),
        8 * k,
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        spacing: 12 * k,
        children: [
          PlainButton(label: '取消', onTap: saving ? null : onCancel),
          Semantics(
            header: true,
            child: Text(
              '标注',
              style: TapText.sans(13.9286, height: 20.8929, weight: FontWeight.w600, color: darkInk),
            ),
          ),
          DoneButton(
            label: '完成',
            onTap: saving || !ready ? null : onDone,
            icon: saving
                ? Spinner(size: 15 * k, color: darkDoneInk)
                : TapIconView(TapIcon.check, size: 15 * k, stroke: 2.25, color: darkDoneInk),
          ),
        ],
      ),
    );
  }
}

/// 一組按鈕（`.markup-group`）：膠囊形的淡白底，裡面留 3、按鈕之間隔 2。[label] 是無障礙的名稱（「工具」「颜色」）。
class _Group extends StatelessWidget {
  const _Group({this.label, required this.children});

  final String? label;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final group = Container(
      padding: EdgeInsets.all(3 * k),
      decoration: ShapeDecoration(color: const Color(0x12ffffff), shape: pillShape),
      child: Row(mainAxisSize: MainAxisSize.min, spacing: 2 * k, children: children),
    );
    return label == null ? group : Semantics(explicitChildNodes: true, child: group);
  }
}

/// 工具、撤銷、重做（`.markup-group button`）：40 見方的圓，19 的圖示；選中的白底深色圖示，停用的淡到 0.32。
class _ToolButton extends StatefulWidget {
  const _ToolButton({required this.icon, required this.label, required this.onTap, this.checked});

  final TapIcon icon;
  final String label;
  final VoidCallback? onTap;

  /// 工具是單選（radio）：選中了沒有；撤銷、重做是 null。
  final bool? checked;

  @override
  State<_ToolButton> createState() => _ToolButtonState();
}

class _ToolButtonState extends State<_ToolButton> {
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final enabled = widget.onTap != null;
    final checked = widget.checked == true;
    final lit = _over && enabled && !checked;
    return Semantics(
      container: true,
      button: widget.checked == null,
      inMutuallyExclusiveGroup: widget.checked != null ? true : null,
      checked: widget.checked,
      enabled: enabled,
      label: widget.label,
      onTap: widget.onTap,
      excludeSemantics: true,
      child: MouseRegion(
        onEnter: (_) => setState(() => _over = true),
        onExit: (_) => setState(() => _over = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedOpacity(
            opacity: enabled ? 1 : 0.32,
            duration: TapMotion.fast,
            child: AnimatedContainer(
              duration: TapMotion.fast,
              width: 40 * k,
              height: 40 * k,
              alignment: Alignment.center,
              decoration: ShapeDecoration(
                color: checked
                    ? darkInk
                    : lit
                    ? const Color(0x17ffffff)
                    : const Color(0x00ffffff),
                shape: pillShape,
              ),
              child: TapIconView(
                widget.icon,
                size: 19 * k,
                color: checked
                    ? darkDoneInk
                    : lit
                    ? const Color(0xffffffff)
                    : const Color(0xc7ffffff),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 顏色（`.markup-group.is-colors button`）：36 見方，中間 20 的圓點（裡面一圈淡白的邊）；選中的外面一圈 2 寬的白框、
/// 圓點縮到 0.86。
class _Swatch extends StatelessWidget {
  const _Swatch({required this.color, required this.label, required this.checked, required this.onTap});

  final Color color;
  final String label;
  final bool checked;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Semantics(
      container: true,
      inMutuallyExclusiveGroup: true,
      checked: checked,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          width: 36 * k,
          height: 36 * k,
          alignment: Alignment.center,
          decoration: ShapeDecoration(
            shape: CircleBorder(
              side: checked ? BorderSide(color: darkInk, width: 2 * k) : BorderSide.none,
              eccentricity: 0,
            ),
          ),
          child: AnimatedScale(
            scale: checked ? 0.86 : 1,
            duration: TapMotion.fast,
            curve: tapEase,
            child: Container(
              width: 20 * k,
              height: 20 * k,
              decoration: BoxDecoration(
                color: color,
                shape: BoxShape.circle,
                // inset 0 0 0 1px rgb(255 255 255 / 0.28)：畫在圓點裡面的一圈。
                border: Border.all(color: const Color(0x47ffffff), width: 1 * k),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 寫字的欄位（`.markup-type`）：最寬 520、左右各留 12，圓角 14、裡面留 6；底是半透明的深色加上背景模糊 14，外面一圈
/// 淡白的邊與往下的陰影。裡面一個 34 高的輸入框（16 的字：iOS 聚焦小於 16 的欄位會放大整頁，App 沿用）與「好」。
class _TypeBar extends StatelessWidget {
  const _TypeBar({required this.controller, required this.focusNode, required this.onDone});

  final TextEditingController controller;
  final FocusNode focusNode;
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final radius = BorderRadius.circular(TapSizes.radiusLg * 14 / 12 * k);
    final text = TapText.sans(16 * k, height: 20 * k, color: darkInk);
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: 520 * k),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: radius,
          boxShadow: [
            BoxShadow(color: const Color(0x1fffffff), spreadRadius: 1 * k),
            BoxShadow(color: const Color(0x66000000), offset: Offset(0, 10 * k), blurRadius: 28 * k),
          ],
        ),
        child: ClipRRect(
          borderRadius: radius,
          child: BackdropFilter(
            filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
            child: Container(
              padding: EdgeInsets.all(6 * k),
              color: const Color(0xe618181d),
              child: Row(
                spacing: 6 * k,
                children: [
                  Expanded(
                    child: Container(
                      height: 34 * k,
                      decoration: BoxDecoration(
                        color: const Color(0x14ffffff),
                        borderRadius: BorderRadius.circular(TapSizes.radiusSm * 9 / 8 * k),
                      ),
                      alignment: Alignment.centerLeft,
                      child: Semantics(
                        label: '标注文字',
                        child: CupertinoTextField(
                          cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                          controller: controller,
                          focusNode: focusNode,
                          decoration: null,
                          padding: EdgeInsets.symmetric(horizontal: 10 * k),
                          style: text,
                          placeholder: '输入文字；点图片换位置',
                          placeholderStyle: text.copyWith(color: const Color(0x73ffffff)),
                          cursorColor: darkInk,
                          keyboardAppearance: Brightness.dark,
                          textInputAction: TextInputAction.done,
                          onSubmitted: (_) => onDone(),
                        ),
                      ),
                    ),
                  ),
                  ListenableBuilder(
                    listenable: controller,
                    builder: (context, _) =>
                        DoneButton(label: '好', onTap: controller.text.trim().isEmpty ? null : onDone),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 放棄的確認（`.markup-confirm`）：蓋一層 0.45 的黑，中間一張 300 寬的卡片寫「放弃这些标注？」，「继续标注」「放弃」。
class _Confirm extends StatelessWidget {
  const _Confirm({required this.onStay, required this.onLeave});

  final VoidCallback onStay;
  final VoidCallback onLeave;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final width = MediaQuery.sizeOf(context).width;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: TapMotion.fast,
      curve: tapEase,
      builder: (context, t, child) => Opacity(opacity: t, child: child),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {},
        child: ColoredBox(
          color: const Color(0x73000000),
          child: Center(
            child: Semantics(
              scopesRoute: true,
              namesRoute: true,
              explicitChildNodes: true,
              label: '放弃标注',
              child: Container(
                width: math.min(300 * k, width - 40 * k),
                padding: EdgeInsets.fromLTRB(16 * k, 18 * k, 16 * k, 16 * k),
                decoration: BoxDecoration(
                  color: darkSurface,
                  borderRadius: BorderRadius.circular(TapSizes.radiusXl * k),
                  boxShadow: [
                    BoxShadow(color: const Color(0x1fffffff), spreadRadius: 1 * k),
                    BoxShadow(color: const Color(0x80000000), offset: Offset(0, 18 * k), blurRadius: 50 * k),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '放弃这些标注？',
                      textAlign: TextAlign.center,
                      style: TapText.sans(13.9286, height: 20.8929, weight: FontWeight.w600, color: darkInk),
                    ),
                    SizedBox(height: 14 * k),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      spacing: 8 * k,
                      children: [
                        PlainButton(label: '继续标注', onTap: onStay),
                        DangerPill(label: '放弃', onTap: onLeave),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
