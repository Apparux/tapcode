// 「复制为图片」的小框：點收尾列的按鈕在旁邊冒出來（畫在最上層，不被對話清單切掉）。上面是預覽，就是要複製的那張圖，
// 打開就照目前的設定畫；改了要畫哪些部分就重畫（舊的先淡淡地留著，右上角轉圈）。下面是要畫哪些部分（一排標籤，設定記在
// 這台裝置）與「复制图片」：預覽是照現在的設定畫的就直接用它，不然現在畫。點外面、按 Esc、自己捲動對話、按鈕捲出畫面、
// 視窗大小變了就收起；程式調整捲動位置（跳到某一輪、清單校正）時不收，跟著按鈕（ui/anchor_follow.dart）。
// 對應 web/src/ShareImageMenu.tsx 與 shareImageMenu.css；數字照網頁端量的（app/tool/spec/measure.mjs 的 share 情境，
// 手機 402×874、電腦 1280×860：觸控的寫在這裡，電腦上整個畫面放大 14/13，固定的 CSS 像素乘 desktopPx）。卡片怎麼畫在
// share_card.dart。
//
// 跟網頁端的差別：
// - 放在按鈕上方或下方、上下的邊界讓開系統的安全區域（狀態列、Home 指示條）：網頁端只留 8，主畫面 App 裡會蓋到狀態列。
// - 複製：iOS、macOS 放進系統的剪貼簿（不會改成下載）；網頁版跟網頁端一樣，瀏覽器不能放圖片時改成下載。
// - 標籤的說明（網頁端的 title，滑鼠停著時瀏覽器浮出）只放在無障礙的說明裡。
import 'dart:async';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:share_plus/share_plus.dart' show ShareParams, SharePlus, XFile;

import '../../logic/chat_image.dart';
import '../../logic/export_chat.dart' show ExportMeta;
import '../../platform/platform.dart' show ImageCopy;
import '../../state/prefs.dart';
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/controls.dart' show Spinner, TouchHitPad, mix;
import '../../ui/anchor_follow.dart';
import '../../ui/float_portal.dart';
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/theme_part.dart';
import '../../ui/theme_surface.dart';
import '../../ui/ui_scale.dart';
import 'share_card.dart' show RenderedImage;

/// 放進剪貼簿（平台的 copyPng；測試換成假的）：[png] 還在畫時先給 Future，[name] 是改成下載時的檔名。
typedef ImageCopier = Future<ImageCopy> Function(Future<Uint8List> png, String name);

/// 畫圖時給使用者看的問題（「找不到这一轮的内容」）；其他的錯一律寫「没能生成图片」。
class ShareImageError implements Exception {
  const ShareImageError(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 系統分享或保存成檔案的回呼（未指定時使用系統分享面板／檔案保存）。
typedef ImageSharer = Future<void> Function(Future<Uint8List> png, String name);

/// 「复制为图片」要的，會話畫面給對話視圖（網頁端 SessionView.tsx 的 shareMeta）：標題列的資料（畫的那一刻才拿）、
/// 設定記在哪裡、怎麼放進剪貼簿。
class ShareSetup {
  const ShareSetup({required this.meta, this.prefs, required this.copy, this.onShare});

  final ExportMeta Function() meta;

  /// 設定記在這裡；沒有時每次照預設。
  final Prefs? prefs;
  final ImageCopier copy;

  /// 可選的自訂系統分享／保存回呼。
  final ImageSharer? onShare;
}

/// 收尾列的「复制为图片」要的（網頁端 Conversation.tsx 的 TurnShare）：照設定把收尾列 key 那一輪畫成圖片（提問還沒讀
/// 進來時先往前讀）、存成檔案時的檔名、設定記在哪裡、怎麼放進剪貼簿。
class TurnShare {
  const TurnShare({required this.render, required this.name, this.prefs, required this.copy, this.onShare});

  final Future<RenderedImage> Function(String key, ImageParts parts) render;
  final String Function() name;
  final Prefs? prefs;
  final ImageCopier copy;
  final ImageSharer? onShare;
}

/// 複製的結果：收尾列的按鈕跟著打勾（放進剪貼簿、改成下載），或寫「没能生成图片」。
enum ShareResult { copied, saved, failed }

/// 要畫哪些部分的標籤：名稱與說明。
const _chips = [
  (part: SharePart.title, label: '标题', note: '对话标题、CLI 与项目'),
  (part: SharePart.prompt, label: '提问', note: '你的提问与中途插入的话'),
  (part: SharePart.reply, label: '回复', note: '最后的回答'),
  (part: SharePart.process, label: '过程', note: '思考、步骤与中途说的话'),
  (part: SharePart.images, label: '图片', note: '附图、步骤里的截图、回复里的图'),
  (part: SharePart.meta, label: '用时与花费', note: '每一轮的用时、花费与改动行数'),
];

/// 改了設定等這麼久才重畫預覽（連點幾個時只畫最後一次）。
const _settle = Duration(milliseconds: 300);

/// 介面縮放（觸控 13/14）下的長度：網頁端的 `calc(N * var(--u))`。
double _u(double value) => value * 13 / 14;

/// 掛在收尾列的按鈕（[child]）上：[open] 時冒出小框，對齊按鈕（放得下時在上方，不然在下方）。
class ShareImageMenu extends StatefulWidget {
  const ShareImageMenu({
    super.key,
    required this.open,
    required this.share,
    required this.turn,
    required this.onDone,
    required this.onClose,
    required this.child,
  });

  final bool open;
  final TurnShare share;

  /// 收尾列的 key：畫哪一輪。
  final String turn;

  /// 複製好了（或改成下載、失敗）。
  final ValueChanged<ShareResult> onDone;
  final VoidCallback onClose;
  final Widget child;

  @override
  State<ShareImageMenu> createState() => _ShareImageMenuState();
}

class _ShareImageMenuState extends State<ShareImageMenu> with SingleTickerProviderStateMixin {
  final _portal = FloatPortalController();
  // 冒出來（rise-in：TapMotion.fast，從下面 6 淡入）。
  late final _enter = AnimationController(vsync: this, duration: TapMotion.fast);
  final _group = Object();
  Size? _screen;
  late final _follow = AnchorFollow(onClose: () => widget.onClose());
  var _mobileKeyBound = false;

  @override
  void initState() {
    super.initState();
    if (widget.open) WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void didUpdateWidget(ShareImageMenu old) {
    super.didUpdateWidget(old);
    if (old.open != widget.open) WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  bool _onMobileKey(KeyEvent event) {
    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) {
      widget.onClose();
      return true;
    }
    return false;
  }

  void _listenMobileKey(bool on) {
    if (on == _mobileKeyBound) return;
    _mobileKeyBound = on;
    if (on) {
      HardwareKeyboard.instance.addHandler(_onMobileKey);
    } else {
      HardwareKeyboard.instance.removeHandler(_onMobileKey);
    }
  }

  void _sync() {
    if (!mounted) return;
    final mobile = UiScale.mobileOf(context);
    if (widget.open && !_portal.isShowing) {
      _portal.show();
      _enter.forward(from: 0);
      if (mobile) {
        _listen(false);
        _listenMobileKey(true);
      } else {
        _listenMobileKey(false);
        _listen(true);
      }
    } else if (!widget.open && _portal.isShowing) {
      _portal.hide();
      _listen(false);
      _listenMobileKey(false);
    }
  }

  /// 自己捲動對話、按鈕捲出畫面、按 Esc 就收起；程式調整捲動位置時跟著按鈕（網頁端 anchorFollow.ts，見 ui/anchor_follow.dart）。
  void _listen(bool on) => on ? _follow.attach(context) : _follow.detach();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 視窗大小變了就收起；會話切走了（保持掛載、不在眼前）也收起。
    final size = MediaQuery.sizeOf(context);
    final changed = _screen != null && _screen != size;
    _screen = size;
    if ((changed || !TickerMode.valuesOf(context).enabled) && widget.open) {
      WidgetsBinding.instance.addPostFrameCallback((_) => widget.onClose());
    }
  }

  @override
  void dispose() {
    _listen(false);
    _listenMobileKey(false);
    _enter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FloatPortal.layoutBuilder(
    controller: _portal,
    onPop: widget.onClose,
    overlayChildBuilder: _layer,
    // 按鈕與小框同一組：點按鈕不算點外面（按鈕自己切換開關）。
    child: TapRegion(groupId: _group, child: widget.child),
  );

  /// 手機端透過 FloatPortal 呈現在最上層的自適應底部 Sheet（兼顧 FloatHost 無障礙語意與軟鍵盤避讓）。
  Widget _mobileLayer(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final media = MediaQuery.of(context);
    final maxHeight = math.max(260.0, (media.size.height - media.viewInsets.bottom - media.padding.top) * 0.88);
    final curve = CurvedAnimation(parent: _enter, curve: tapEase);
    final scrim = theme.dark ? const Color(0x8c000000) : const Color(0x4d141413);
    return Positioned.fill(
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              onTap: widget.onClose,
              child: FadeTransition(
                opacity: curve,
                child: ColoredBox(color: scrim),
              ),
            ),
          ),
          Align(
            alignment: Alignment.bottomCenter,
            child: AnimatedPadding(
              duration: TapMotion.fast,
              curve: tapEase,
              padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
              child: AnimatedBuilder(
                animation: curve,
                builder: (context, child) => Opacity(
                  opacity: curve.value,
                  child: Transform.translate(offset: Offset(0, 16 * (1 - curve.value)), child: child),
                ),
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: maxHeight),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    excludeFromSemantics: true,
                    onTap: () {},
                    child: Container(
                      width: double.infinity,
                      decoration: BoxDecoration(
                        color: c.panelBg,
                        border: Border(top: BorderSide(color: c.border)),
                        borderRadius: BorderRadius.vertical(top: Radius.circular(TapSizes.radiusLg * 14 / 12)),
                        boxShadow: theme.shadows.shadowOverlay,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Center(
                            child: Container(
                              width: 36,
                              height: 4,
                              margin: const EdgeInsets.only(top: 8, bottom: 2),
                              decoration: BoxDecoration(
                                color: c.borderStrong,
                                borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                              ),
                            ),
                          ),
                          Flexible(
                            child: SingleChildScrollView(
                              padding: EdgeInsets.fromLTRB(12, 2, 12, math.max(14.0, media.padding.bottom + 8)),
                              child: _ShareBox(
                                share: widget.share,
                                turn: widget.turn,
                                touch: true,
                                px: 1.0,
                                inSheet: true,
                                onDone: widget.onDone,
                                onClose: widget.onClose,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _layer(BuildContext context, OverlayChildLayoutInfo info) {
    if (UiScale.mobileOf(context)) return _mobileLayer(context);
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final width = math.min(_u(360), info.overlaySize.width - 16 * px);
    final curve = CurvedAnimation(parent: _enter, curve: tapEase);
    return Positioned.fill(
      child: CustomSingleChildLayout(
        delegate: _Place(
          anchor: anchor,
          width: width,
          px: px,
          safe: MediaQuery.paddingOf(context),
          viewInsetsBottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: TapRegion(
          groupId: _group,
          onTapOutside: (_) => widget.onClose(),
          // 主題寫了 --panel-backdrop 時小框後面是毛玻璃（`.share-menu`），淡入改在毛玻璃裡面（見 PanelBackdrop）。
          child: AnimatedBuilder(
            animation: curve,
            builder: (context, child) => Opacity(
              opacity: panelGlass(context) ? 1 : curve.value,
              child: Transform.translate(
                offset: Offset(0, 6 * px * (1 - curve.value)),
                child: PanelBackdrop(
                  borderRadius: BorderRadius.circular(TapSizes.radiusLg * px),
                  opacity: curve.value,
                  child: child!,
                ),
              ),
            ),
            child: SingleChildScrollView(
              child: _ShareBox(
                share: widget.share,
                turn: widget.turn,
                touch: touch,
                px: px,
                onDone: widget.onDone,
                onClose: widget.onClose,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 小框放在哪：左緣對齊按鈕左邊 4，不超出畫面（左右至少 8）；按鈕上方放得下時底邊在按鈕上面 6，不然頂邊在按鈕下面 6。
class _Place extends SingleChildLayoutDelegate {
  _Place({required this.anchor, required this.width, required this.px, required this.safe, this.viewInsetsBottom = 0});

  final Rect anchor;
  final double width;
  final double px;
  final EdgeInsets safe;
  final double viewInsetsBottom;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final bottomInset = math.max(safe.bottom, viewInsetsBottom);
    final maxH = math.max(180 * px, constraints.maxHeight - safe.top - bottomInset - 16 * px);
    return BoxConstraints(minWidth: width, maxWidth: width, maxHeight: maxH);
  }

  @override
  Offset getPositionForChild(Size size, Size child) {
    final edge = 8 * px;
    final bottomInset = math.max(safe.bottom, viewInsetsBottom);
    final left = math.max(edge, math.min(anchor.left - 4 * px, size.width - child.width - edge));
    final top = safe.top + edge;
    final bottom = size.height - bottomInset - edge;
    if (anchor.top - child.height - edge >= top) return Offset(left, anchor.top - 6 * px - child.height);
    return Offset(left, math.max(top, math.min(anchor.bottom + 6 * px, bottom - child.height)));
  }

  @override
  bool shouldRelayout(_Place old) =>
      anchor != old.anchor ||
      width != old.width ||
      px != old.px ||
      safe != old.safe ||
      viewInsetsBottom != old.viewInsetsBottom;
}

/// 複製的進度（按鈕上的字與圖示）。
enum _Copying { idle, busy, copied, saved, failed }

/// 小框裡面（打開時建立、收起時拿掉：每次打開都照目前的設定重畫）。
class _ShareBox extends StatefulWidget {
  const _ShareBox({
    required this.share,
    required this.turn,
    required this.touch,
    required this.px,
    this.inSheet = false,
    required this.onDone,
    required this.onClose,
  });

  final TurnShare share;
  final String turn;
  final bool touch;
  final double px;
  final bool inSheet;
  final ValueChanged<ShareResult> onDone;
  final VoidCallback onClose;

  @override
  State<_ShareBox> createState() => _ShareBoxState();
}

class _ShareBoxState extends State<_ShareBox> {
  late var _parts = ImageParts.fromJson(widget.share.prefs?.shareImage);

  /// 畫好的預覽與畫它時的設定。
  RenderedImage? _preview;
  ImageParts? _previewParts;
  var _drawing = false;
  var _problem = '';
  var _copying = _Copying.idle;
  var _sharing = false;
  Timer? _wait;
  Timer? _closing;
  final _shareBtnKey = GlobalKey(debugLabel: 'share-image-export');

  /// 第幾次畫：設定又改了時，前一次畫好的不用。
  var _round = 0;
  var _first = true;

  @override
  void initState() {
    super.initState();
    _draw();
  }

  @override
  void dispose() {
    _wait?.cancel();
    _closing?.cancel();
    _preview?.dispose();
    super.dispose();
  }

  /// 預覽：打開就畫；改了設定等一下再畫，只留最後一次的結果。
  void _draw() {
    _wait?.cancel();
    final round = ++_round;
    final parts = _parts;
    if (!parts.hasContent) {
      _drawing = false;
      return;
    }
    _drawing = true;
    _problem = '';
    _wait = Timer(_first ? Duration.zero : _settle, () {
      widget.share
          .render(widget.turn, parts)
          .then(
            (image) {
              if (!mounted || round != _round) return image.dispose();
              setState(() {
                _preview?.dispose();
                _preview = image;
                _previewParts = parts;
                _drawing = false;
              });
            },
            onError: (Object error) {
              if (!mounted || round != _round) return;
              setState(() {
                _problem = _message(error);
                _drawing = false;
              });
            },
          );
    });
    _first = false;
  }

  String _message(Object error) => error is ShareImageError && error.message.isNotEmpty ? error.message : '没能生成图片';

  void _change(SharePart part) {
    setState(() {
      _parts = _parts.toggled(part);
      _draw();
    });
    widget.share.prefs?.shareImage = _parts.toJson();
  }

  Future<Uint8List> _currentPng() {
    final preview = _preview;
    final current = preview != null && !_drawing && _previewParts == _parts ? preview : null;
    return current != null
        ? Future.value(current.png)
        : widget.share.render(widget.turn, _parts).then((image) {
            image.dispose();
            return image.png;
          });
  }

  /// 複製：預覽就是照現在的設定畫的就用它，否則現在畫（瀏覽器要在點擊當下開始寫剪貼簿，先給還在畫的 Future）。
  void _copy() {
    final png = _currentPng();
    setState(() => _copying = _Copying.busy);
    final done = widget.onDone;
    widget.share
        .copy(png, widget.share.name())
        .then(
          (result) {
            final copied = result == ImageCopy.copied;
            done(copied ? ShareResult.copied : ShareResult.saved);
            if (!mounted) return;
            setState(() => _copying = copied ? _Copying.copied : _Copying.saved);
            // 複製好了打勾，停一下自己收起。
            _closing = Timer(const Duration(milliseconds: 900), widget.onClose);
          },
          onError: (Object _) {
            done(ShareResult.failed);
            if (mounted) setState(() => _copying = _Copying.failed);
          },
        );
  }

  /// 系統分享或保存圖片檔。
  Future<void> _shareOrSave() async {
    if (_sharing || _copying == _Copying.busy) return;
    final name = widget.share.name();
    final png = _currentPng();
    Rect? origin;
    final box = _shareBtnKey.currentContext?.findRenderObject();
    if (box is RenderBox && box.hasSize) {
      origin = box.localToGlobal(Offset.zero) & box.size;
    }
    setState(() => _sharing = true);
    try {
      if (widget.share.onShare case final custom?) {
        await custom(png, name);
      } else {
        final bytes = await png;
        if (kIsWeb) {
          await FilePicker.saveFile(fileName: name, bytes: bytes, mimeType: 'image/png');
        } else {
          try {
            await SharePlus.instance.share(
              ShareParams(
                files: [XFile.fromData(bytes, name: name, mimeType: 'image/png')],
                fileNameOverrides: [name],
                sharePositionOrigin: origin,
              ),
            );
          } on Object {
            await FilePicker.saveFile(fileName: name, bytes: bytes, mimeType: 'image/png');
          }
        }
      }
      widget.onDone(ShareResult.saved);
      if (!mounted) return;
      setState(() {
        _sharing = false;
        _copying = _Copying.saved;
      });
      _closing = Timer(const Duration(milliseconds: 900), widget.onClose);
    } on Object {
      widget.onDone(ShareResult.failed);
      if (mounted) {
        setState(() {
          _sharing = false;
          _copying = _Copying.failed;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final px = widget.px;
    final ready = _parts.hasContent;
    final label = switch (_copying) {
      _Copying.busy => '正在复制…',
      _Copying.copied => '已复制',
      _Copying.saved => '已保存图片',
      _Copying.failed => '没能复制，再试一次',
      _Copying.idle => '复制图片',
    };
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 標題（`.share-menu-head`）：手機底部 Sheet 附關閉按鈕。
        Padding(
          padding: EdgeInsets.symmetric(horizontal: 8 * px, vertical: 6 * px),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '复制为图片',
                  style: TapText.sans(
                    widget.inSheet ? 14 : _u(11.5),
                    height: (widget.inSheet ? 14 : _u(11.5)) * 1.5,
                    weight: widget.inSheet ? FontWeight.w600 : FontWeight.w500,
                    color: widget.inSheet ? c.fg : c.mutedFg,
                  ).copyWith(leadingDistribution: TextLeadingDistribution.even),
                ),
              ),
              if (widget.inSheet)
                TouchHitPad(
                  minWidth: 40,
                  minHeight: 40,
                  child: FocusTap(
                    onTap: widget.onClose,
                    radius: TapSizes.radiusSm,
                    child: Semantics(
                      container: true,
                      button: true,
                      label: '关闭',
                      onTap: widget.onClose,
                      excludeSemantics: true,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: widget.onClose,
                        child: SizedBox(
                          width: 32,
                          height: 32,
                          child: Center(child: TapIconView(TapIcon.x, size: 17, color: c.mutedFg)),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        Padding(
          padding: EdgeInsets.symmetric(horizontal: 2 * px),
          child: _shot(context, ready),
        ),
        // 要畫哪些部分（`.share-menu-chips`）：一排排的標籤，隔 6，上 10 左右 2 下 4。
        Semantics(
          container: true,
          explicitChildNodes: true,
          label: '图片包含',
          child: Padding(
            padding: EdgeInsets.fromLTRB(2 * px, 10 * px, 2 * px, 4 * px),
            child: Wrap(
              spacing: 6 * px,
              runSpacing: 6 * px,
              children: [
                for (final chip in _chips)
                  _Chip(
                    label: chip.label,
                    note: chip.note,
                    on: _parts[chip.part],
                    touch: widget.touch,
                    px: px,
                    onTap: () => _change(chip.part),
                  ),
              ],
            ),
          ),
        ),
        // 底下一條線，接「复制图片」與「分享 / 保存」。
        Container(
          margin: EdgeInsets.only(top: 4 * px),
          padding: EdgeInsets.fromLTRB(2 * px, 8 * px, 2 * px, 2 * px),
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(color: c.border, width: px),
            ),
          ),
          child: Row(
            spacing: 8 * px,
            children: [
              Expanded(
                child: _CopyButton(
                  label: label,
                  touch: widget.touch,
                  px: px,
                  icon: (color) => switch (_copying) {
                    _Copying.busy => Spinner(size: 15, color: color),
                    _Copying.copied || _Copying.saved => TapIconView(TapIcon.check, size: 15, stroke: 2, color: color),
                    _ => TapIconView(TapIcon.imageDown, size: 15, color: color),
                  },
                  onPressed: !ready || _copying == _Copying.busy || _sharing ? null : _copy,
                ),
              ),
              if (widget.inSheet || widget.share.onShare != null)
                _ShareActionButton(
                  key: _shareBtnKey,
                  label: _sharing
                      ? '处理中…'
                      : kIsWeb
                      ? '保存'
                      : '分享 / 保存',
                  icon: _sharing ? null : (kIsWeb ? TapIcon.download : TapIcon.share),
                  busy: _sharing,
                  touch: widget.touch,
                  px: px,
                  onPressed: !ready || _copying == _Copying.busy || _sharing ? null : _shareOrSave,
                ),
            ],
          ),
        ),
      ],
    );
    return Semantics(
      container: true,
      explicitChildNodes: true,
      scopesRoute: true,
      namesRoute: true,
      label: '复制为图片',
      child: widget.inSheet
          ? content
          : Container(
              padding: EdgeInsets.all(6 * px),
              // 底照 --panel-bg（主題包可以是漸層、圖檔或半透明，見 ui/theme_surface.dart）。
              decoration: surfaceDecoration(
                context,
                paint: ThemePaints.of(context).panel,
                color: c.panelBg,
                // 框線 1 個 CSS 像素（電腦上也是 1，跟著 px 換算）。
                border: Border.all(color: c.border, width: px),
                borderRadius: BorderRadius.circular(TapSizes.radiusLg * px),
                boxShadow: theme.shadows.shadowFloat,
                inset: theme.shadows.floatInset,
              ),
              child: content,
            ),
    );
  }

  /// 預覽（`.share-menu-shot`）：固定高度（min(42vh, 380u)，畫好前後小框一樣高），長圖在裡面捲；底色淡一點，看得出
  /// 圖片的邊。上面疊著說明或重畫中的轉圈。
  Widget _shot(BuildContext context, bool ready) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final px = widget.px;
    final preview = _preview;
    final media = MediaQuery.of(context);
    final availH = math.max(160.0, media.size.height - media.viewInsets.bottom - media.padding.top);
    final height = math.min(availH * (widget.inSheet ? 0.36 : 0.42), _u(widget.inSheet ? 300 : 380));
    final radius = TapSizes.radiusSm * 9 / 8 * px;
    final Widget? state = !ready
        ? _State(text: '提问、回复、过程至少选一样', px: px)
        : _problem.isNotEmpty
        ? _State(text: _problem, px: px, error: true)
        : preview == null
        ? _State(text: '正在生成预览…', px: px, busy: true)
        : null;
    return Stack(
      children: [
        Container(
          height: height,
          decoration: BoxDecoration(
            color: c.muted,
            border: Border.all(color: c.border, width: px),
            borderRadius: BorderRadius.circular(radius),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(innerRadius(radius, px)),
            child: preview != null && ready
                ? SingleChildScrollView(
                    physics: const ClampingScrollPhysics(),
                    child: AnimatedOpacity(
                      // 重畫中：舊的預覽淡淡地留著（`.is-drawing` 的 0.5，150ms）。
                      opacity: _drawing ? 0.5 : 1,
                      duration: TapMotion.fast,
                      curve: tapEase,
                      child: Semantics(
                        image: true,
                        label: '将要复制的图片',
                        child: LayoutBuilder(
                          builder: (context, box) => RawImage(
                            image: preview.image,
                            width: box.maxWidth,
                            height: box.maxWidth * preview.image.height / preview.image.width,
                            fit: BoxFit.fill,
                            filterQuality: FilterQuality.medium,
                          ),
                        ),
                      ),
                    ),
                  )
                : null,
          ),
        ),
        if (state != null) Positioned.fill(child: state),
        // 重畫中：右上角一個轉圈（26 的圓、頁面底色、浮起的陰影）。
        if (state == null && _drawing)
          Positioned(
            top: 8 * px,
            right: 8 * px,
            child: Semantics(
              label: '正在更新预览',
              child: Container(
                width: 26 * px,
                height: 26 * px,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: c.bg,
                  shape: BoxShape.circle,
                  boxShadow: theme.shadows.shadowFloat,
                ).withInset(theme.shadows.floatInset),
                child: Spinner(size: 14, color: c.mutedFg),
              ),
            ),
          ),
      ],
    );
  }
}

/// 預覽上的說明（`.share-menu-state`）：置中、12.5u 的淡字（問題是紅字），正在畫時前面轉圈。
class _State extends StatelessWidget {
  const _State({required this.text, required this.px, this.error = false, this.busy = false});

  final String text;
  final double px;
  final bool error;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final color = error ? c.destructive : c.mutedFg;
    return IgnorePointer(
      child: Padding(
        padding: EdgeInsets.all(16 * px),
        child: Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (busy) ...[Spinner(size: 15, color: color), SizedBox(width: 7 * px)],
              Flexible(
                child: Text(
                  text,
                  textAlign: TextAlign.center,
                  style: TapText.sans(
                    _u(12.5),
                    height: _u(12.5) * 1.5,
                    color: color,
                  ).copyWith(leadingDistribution: TextLeadingDistribution.even),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 一個標籤（`.share-chip`）：膠囊，觸控 36 高（滑鼠 32），左右 11；開著的左邊 9、前面一個品牌色的勾，品牌色的淡底與框。
/// 滑鼠移上去時沒開的換淡灰底。
class _Chip extends StatefulWidget {
  const _Chip({
    required this.label,
    required this.note,
    required this.on,
    required this.touch,
    required this.px,
    required this.onTap,
  });

  final String label;
  final String note;
  final bool on;
  final bool touch;
  final double px;
  final VoidCallback onTap;

  @override
  State<_Chip> createState() => _ChipState();
}

class _ChipState extends State<_Chip> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final on = widget.on;
    final px = widget.px;
    return Semantics(
      button: true,
      selected: on,
      label: widget.label,
      tooltip: widget.note,
      excludeSemantics: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: widget.touch ? null : (_) => setState(() => _hover = true),
        onExit: widget.touch ? null : (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: TapMotion.fast,
            height: widget.touch ? 36 : 32 * px,
            padding: EdgeInsets.only(left: (on ? 9 : 11) * px, right: 11 * px),
            decoration: BoxDecoration(
              color: on
                  ? mix(c.brand, 0.12, c.bg)
                  : _hover
                  ? c.muted
                  : c.bg,
              border: Border.all(color: on ? mix(c.brand, 0.45, c.border) : c.border, width: px),
              borderRadius: BorderRadius.circular(TapSizes.radiusPill),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (on) ...[
                  TapIconView(TapIcon.check, size: 13, stroke: 2.25, color: c.brand),
                  SizedBox(width: 4 * px),
                ],
                Text(
                  widget.label,
                  style: TapText.sans(
                    _u(12.5),
                    height: _u(12.5) * 1.5,
                    color: on ? c.fg : c.fg2,
                  ).copyWith(leadingDistribution: TextLeadingDistribution.even),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 「复制图片」（`.button.is-primary.is-block`）：佔滿寬度，觸控 42 高（滑鼠 34），圖示 15 與字隔 7；按下時底色淡一點；
/// 按不下（沒有東西可畫、正在複製）時是灰的。
class _CopyButton extends StatefulWidget {
  const _CopyButton({required this.label, required this.icon, required this.touch, required this.px, this.onPressed});

  final String label;
  final Widget Function(Color color) icon;
  final bool touch;
  final double px;
  final VoidCallback? onPressed;

  @override
  State<_CopyButton> createState() => _CopyButtonState();
}

class _CopyButtonState extends State<_CopyButton> {
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final enabled = widget.onPressed != null;
    final px = widget.px;
    final background = !enabled
        ? c.muted
        : _down
        ? mix(c.primary, 0.86, c.bg)
        : c.primary;
    final foreground = enabled ? c.primaryFg : c.mutedFg;
    return Semantics(
      button: true,
      enabled: enabled,
      label: widget.label,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: enabled ? (_) => setState(() => _down = true) : null,
        onTapCancel: () => setState(() => _down = false),
        onTapUp: (_) => setState(() => _down = false),
        onTap: widget.onPressed,
        // 主題的掛勾樣式（`.button.is-primary`）。
        child: PartButton(
          variants: const {'primary'},
          disabled: !enabled,
          active: _down,
          box: BoxDecoration(
            color: background,
            border: Border.all(color: const Color(0x00000000), width: px),
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
          ),
          foreground: foreground,
          scale: px,
          builder: (context, decoration, part, ink) => Container(
            height: widget.touch ? 42 : 34 * px,
            padding: EdgeInsets.symmetric(horizontal: 14 * px),
            decoration: decoration,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                widget.icon(ink),
                SizedBox(width: 7 * px),
                Flexible(
                  child: Text(
                    PartText.text(part, TapType.buttonCase.apply(widget.label)),
                    overflow: TextOverflow.ellipsis,
                    style: PartText.style(
                      part,
                      TapText.sans(
                        _u(13.5),
                        height: _u(13.5) * 1.5,
                        weight: TapType.button,
                        letterSpacing: noSpacing,
                        color: foreground,
                      ).copyWith(leadingDistribution: TextLeadingDistribution.even),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 次要「分享 / 保存」按鈕：與「复制图片」並排。
class _ShareActionButton extends StatefulWidget {
  const _ShareActionButton({
    super.key,
    required this.label,
    required this.icon,
    required this.busy,
    required this.touch,
    required this.px,
    this.onPressed,
  });

  final String label;
  final TapIcon? icon;
  final bool busy;
  final bool touch;
  final double px;
  final VoidCallback? onPressed;

  @override
  State<_ShareActionButton> createState() => _ShareActionButtonState();
}

class _ShareActionButtonState extends State<_ShareActionButton> {
  var _down = false;
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final enabled = widget.onPressed != null;
    final px = widget.px;
    final fg = enabled ? c.fg : c.mutedFg;
    final bg = !enabled
        ? c.muted
        : _down
        ? c.muted
        : (_hover && !widget.touch)
        ? c.muted
        : c.surface;
    return FocusTap(
      onTap: widget.onPressed,
      radius: TapSizes.radiusSm * px,
      unit: px,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: true,
        enabled: enabled,
        label: widget.label,
        onTap: widget.onPressed,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
          onEnter: widget.touch ? null : (_) => setState(() => _hover = true),
          onExit: widget.touch ? null : (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: enabled ? (_) => setState(() => _down = true) : null,
            onTapCancel: () => setState(() => _down = false),
            onTapUp: (_) => setState(() => _down = false),
            onTap: widget.onPressed,
            child: Container(
              height: widget.touch ? 42 : 34 * px,
              padding: EdgeInsets.symmetric(horizontal: 12 * px),
              decoration: BoxDecoration(
                color: bg,
                border: Border.all(color: c.border, width: px),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 6 * px,
                children: [
                  if (widget.busy)
                    Spinner(size: 14, color: fg)
                  else if (widget.icon case final icon?)
                    TapIconView(icon, size: 15, color: fg),
                  Text(
                    widget.label,
                    style: TapText.sans(
                      _u(13),
                      height: _u(13) * 1.5,
                      weight: TapType.button,
                      letterSpacing: noSpacing,
                      color: fg,
                    ).copyWith(leadingDistribution: TextLeadingDistribution.even),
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
