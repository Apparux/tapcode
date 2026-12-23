// App 內掃碼（網頁端沒有這一頁：手機用系統相機打開二維碼的網址）。登入頁的「用配对码登录」、設定「服务器」的添加、
// 重新連接與直接連接都用它：相機對準已登入的裝置在「设备与登录 → 扫码登录新设备」畫的二維碼，讀出那台的網址與配對碼
// （logic/pair_link.dart），交回去接著配對。樣子照圖片標注（web/src/markup.css）那種不分主題的深色全螢幕：上面「取消」
// 與標題，中間框住要對準的範圍（框外調暗），下面一行說明；不是 Tap-Code 的二維碼時框下面浮出一行紅底的提示，接著掃。
// 相機用 mobile_scanner（iOS、macOS 是 AVFoundation 加 Vision）；Flutter 網頁版不提供（只輸入配對碼）。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../logic/pair_link.dart';
import '../platform/connect_bridge.dart' show ConnectErrorCode, connectBridge, connectErrorMessage;
import '../platform/platform.dart';
import '../theme/theme.dart';
import '../ui/controls.dart';
import '../ui/form.dart' show cssPx;
import '../ui/dark_screen.dart';
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import 'qr_camera_native.dart' if (dart.library.js_interop) 'qr_camera_web.dart' as qr_camera;

export 'qr_camera_native.dart' if (dart.library.js_interop) 'qr_camera_web.dart';

/// 掃一個配對網址；取消或相機不能用時是 null。
typedef PairScanner = Future<PairLink?> Function(BuildContext context);

/// 掃一個版本化配對 App link（schemaVersion=1）；取消或相機不能用時是 null。
typedef AppLinkScanner = Future<PairingAppLink?> Function(BuildContext context);

/// 測試換成假的（Linux 上沒有相機）。
@visibleForTesting
PairScanner? debugPairScanner;

/// 測試換成假的版本化 App link 掃碼器。
@visibleForTesting
AppLinkScanner? debugAppLinkScanner;

bool _qrManualPairingRequested = false;

/// 記錄使用者在全螢幕掃碼頁主動點擊了「手动输入配对码」（供測試或自訂掃碼器觸發）。
void requestQrManualPairingInput() {
  _qrManualPairingRequested = true;
}

/// 讀取並清除全螢幕掃碼頁的「手动输入配对码」跳轉請求。
bool consumeQrManualPairingRequest() {
  final requested = _qrManualPairingRequested;
  _qrManualPairingRequested = false;
  return requested;
}

/// 這台能不能掃碼：能的話傳回掃碼的做法，不能（網頁版、沒有相機的平台）是 null，畫面上不放「扫描二维码」。
PairScanner? get pairScanner => debugPairScanner ?? (cameraScan ? scanPairLink : null);

/// 附近流程用的版本化 App link 掃碼器。
AppLinkScanner? get appLinkScanner => debugAppLinkScanner ?? (cameraScan ? scanPairingAppLink : null);

/// 打開掃碼的一頁（淡入，蓋住整個畫面），掃到配對網址就關上並傳回它。
Future<PairLink?> scanPairLink(BuildContext context) {
  // 先收起鍵盤：掃完回到表單時不必再收。
  FocusManager.instance.primaryFocus?.unfocus();
  return Navigator.of(context, rootNavigator: true).push<PairLink>(
    PageRouteBuilder<PairLink>(
      transitionDuration: TapMotion.normal,
      reverseTransitionDuration: TapMotion.fast,
      pageBuilder: (context, animation, _) => const DarkScreen(child: QrScanPage()),
      transitionsBuilder: (context, animation, _, child) => FadeTransition(
        opacity: CurvedAnimation(parent: animation, curve: tapEase, reverseCurve: Curves.easeIn),
        child: child,
      ),
    ),
  );
}

/// 打開掃碼頁掃取版本化 App link（schemaVersion=1），回傳已通過 schema、長度、時限、scheme 與 host/port 驗證的結果。
Future<PairingAppLink?> scanPairingAppLink(BuildContext context, {DateTime? now}) {
  FocusManager.instance.primaryFocus?.unfocus();
  return Navigator.of(context, rootNavigator: true).push<PairingAppLink>(
    PageRouteBuilder<PairingAppLink>(
      transitionDuration: TapMotion.normal,
      reverseTransitionDuration: TapMotion.fast,
      pageBuilder: (context, animation, _) => DarkScreen(
        child: QrScanPage(appLinkOnly: true, now: now, onAppLink: (link) => Navigator.of(context).pop(link)),
      ),
      transitionsBuilder: (context, animation, _, child) => FadeTransition(
        opacity: CurvedAnimation(parent: animation, curve: tapEase, reverseCurve: Curves.easeIn),
        child: child,
      ),
    ),
  );
}

/// 相機的畫面：讀到二維碼的內容時呼叫 [onCode]，相機不能用時呼叫 [onProblem]（給使用者看的說明）。
typedef ScanCamera = Widget Function(BuildContext context, ValueChanged<String> onCode, ValueChanged<String> onProblem);

/// 框外調暗。
const _dim = Color(0x8c000000);

/// 不是配對網址時提示留多久。
const _wrongFor = Duration(milliseconds: 2400);

class QrScanPage extends StatefulWidget {
  const QrScanPage({super.key, this.camera, this.onAppLink, this.appLinkOnly = false, this.now, this.onToggleTorch});

  /// 相機的畫面；不給是 mobile_scanner（測試換成一塊假的）。
  final ScanCamera? camera;

  /// 掃到合法的 schemaVersion=1 App link 時回呼；未給時走既有舊 QR 流程。
  final ValueChanged<PairingAppLink>? onAppLink;

  /// 僅接受版本化 App link（例如附近連線掃碼不接受無 pin 的舊 QR）。
  final bool appLinkOnly;

  /// 供測試注入固定時刻以驗證 App link 期限。
  final DateTime? now;

  /// 可選的手電筒切換回呼（傳回切換後是否開啟，或 null 表示不支援）；未提供時底欄自動安全降級。
  final Future<bool?> Function()? onToggleTorch;

  @override
  State<QrScanPage> createState() => _QrScanPageState();
}

class _QrScanPageState extends State<QrScanPage> {
  String? _problem;
  String? _wrongMessage;
  var _done = false;
  var _torchOn = false;
  var _torchBusy = false;
  var _torchUnavailable = false;
  var _dragDy = 0.0;
  Timer? _wrongTimer;

  bool get _wrong => _wrongMessage != null;

  /// 打開掃碼頁前先清除前一次殘留的手動輸入跳轉標記。
  @override
  void initState() {
    super.initState();
    _qrManualPairingRequested = false;
  }

  @override
  void dispose() {
    _wrongTimer?.cancel();
    super.dispose();
  }

  void _close() {
    if (_done || !mounted) return;
    _done = true;
    unawaited(Navigator.of(context).maybePop());
  }

  Future<void> _toggleTorch() async {
    final toggle = widget.onToggleTorch;
    if (_torchBusy || toggle == null) return;
    setState(() => _torchBusy = true);
    try {
      final next = await toggle();
      if (!mounted) return;
      if (next == null) {
        setState(() {
          _torchUnavailable = true;
          _torchOn = false;
        });
      } else {
        setState(() => _torchOn = next);
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _torchUnavailable = true;
          _torchOn = false;
        });
      }
    } finally {
      if (mounted) setState(() => _torchBusy = false);
    }
  }

  void _onDragUpdate(DragUpdateDetails details) {
    final next = math.max(0.0, _dragDy + details.delta.dy);
    if (next != _dragDy) setState(() => _dragDy = next);
  }

  void _onDragEnd(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    if (_dragDy > 80 || velocity > 450) {
      _close();
      return;
    }
    if (_dragDy != 0) setState(() => _dragDy = 0);
  }

  void _onDragCancel() {
    if (_dragDy != 0) setState(() => _dragDy = 0);
  }

  void _showWrong(String message) {
    _wrongTimer?.cancel();
    _wrongTimer = Timer(_wrongFor, () {
      if (mounted) setState(() => _wrongMessage = null);
    });
    if (_wrongMessage != message) setState(() => _wrongMessage = message);
  }

  void _code(String text) {
    if (_done || !mounted) return;
    // 1. 優先保留既有舊版 QR 行為不變（除非呼叫端明確限定僅收新版 App link）。
    if (!widget.appLinkOnly) {
      final legacy = pairLinkOf(text);
      if (legacy != null) {
        _done = true;
        Navigator.of(context).pop(legacy);
        return;
      }
    }
    // 2. 共同發佈閘門：舊掃碼入口在橋接不支援新連線引導時，維持與正式版完全相同的舊行為。
    final acceptVersioned = widget.appLinkOnly || widget.onAppLink != null || connectBridge.capabilities.any;
    if (!acceptVersioned) {
      _showWrong('该二维码不是 Tap-Code 的配对二维码');
      return;
    }
    // 3. 解析第 8.4 節定案之版本化 App link（schemaVersion=1）。
    final parsed = parsePairingAppLink(text, now: widget.now);
    switch (parsed) {
      case PairingAppLinkValid(:final link):
        if (widget.onAppLink case final handle?) {
          _done = true;
          handle(link);
          return;
        }
        // 未注入新版回呼的舊掃碼入口絕不把 nearby／tailnet 降級裸連；能力開放時給予明確引導提示。
        _showWrong('请在「附近服务器」或对应连接引导中扫描此二维码');
        return;
      case PairingAppLinkExpired():
        _showWrong(connectErrorMessage(ConnectErrorCode.pairExpired));
        return;
      case PairingAppLinkInvalid():
        _showWrong('该二维码不是 Tap-Code 的配对二维码');
        return;
    }
  }

  void _fail(String text) {
    void show() {
      if (mounted && _problem != text) setState(() => _problem = text);
    }

    // 相機的錯誤多半在它自己 build 的時候才知道：這一格畫完再換畫面。
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.idle) {
      show();
    } else {
      SchedulerBinding.instance.addPostFrameCallback((_) => show());
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final padding = MediaQuery.paddingOf(context);
    final camera = widget.camera ?? _mobileScanner;
    final showTorch = _problem == null && widget.onToggleTorch != null && !_torchUnavailable;
    return Semantics(
      scopesRoute: true,
      namesRoute: true,
      explicitChildNodes: true,
      label: '扫描二维码',
      child: GestureDetector(
        excludeFromSemantics: true,
        behavior: HitTestBehavior.translucent,
        onVerticalDragUpdate: _onDragUpdate,
        onVerticalDragEnd: _onDragEnd,
        onVerticalDragCancel: _onDragCancel,
        child: ColoredBox(
          color: darkBackdrop,
          child: Transform.translate(
            offset: Offset(0, _dragDy * 0.45),
            child: DefaultTextStyle(
              style: TapText.sans(13, color: darkInk).copyWith(leadingDistribution: TextLeadingDistribution.even),
              child: LayoutBuilder(
                builder: (context, box) {
                  final frame = _frameOf(box.biggest, padding);
                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      if (_problem == null) ...[
                        ExcludeSemantics(child: camera(context, _code, _fail)),
                        IgnorePointer(child: CustomPaint(painter: _FramePainter(frame, k))),
                        Positioned(
                          left: 32 * k,
                          right: 32 * k,
                          top: frame.bottom + 20 * k,
                          child: Column(
                            children: [
                              Text(
                                '对准已登录设备上「扫码登录新设备」的二维码',
                                textAlign: TextAlign.center,
                                style: TapText.sans(13, height: 19.5, color: darkInkSoft),
                              ),
                              AnimatedOpacity(
                                opacity: _wrong ? 1 : 0,
                                duration: TapMotion.fast,
                                child: Semantics(
                                  liveRegion: _wrong,
                                  child: Container(
                                    margin: EdgeInsets.only(top: 12 * k),
                                    padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 5 * k),
                                    decoration: ShapeDecoration(color: darkErrorBg, shape: pillShape),
                                    child: Text(
                                      _wrongMessage ?? '',
                                      style: TapText.sans(12.0714, height: 18.1, color: const Color(0xffffffff)),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ] else
                        _Problem(
                          text: _problem!,
                          onClose: () {
                            if (!widget.appLinkOnly) requestQrManualPairingInput();
                            _close();
                          },
                        ),
                      Positioned(
                        left: 0,
                        right: 0,
                        top: 0,
                        child: _Bar(padding: padding, onClose: _close),
                      ),
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: _BottomBar(
                          padding: padding,
                          showTorch: showTorch,
                          torchOn: _torchOn,
                          torchBusy: _torchBusy,
                          onToggleTorch: () => unawaited(_toggleTorch()),
                          onManualInput: widget.appLinkOnly || _problem != null
                              ? null
                              : () {
                                  requestQrManualPairingInput();
                                  _close();
                                },
                          onCancel: _close,
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 要對準的方框：邊長照畫面算（最多 280、最少 180），左右置中，中心在畫面 45% 的高度（下面留給說明與單手底欄）。
  static Rect _frameOf(Size size, EdgeInsets padding) {
    final side = math.min(280.0, math.min(size.width - 96, size.height * 0.5)).clamp(180.0, 280.0);
    final top = math.max(padding.top + 64, size.height * 0.43 - side / 2);
    return Rect.fromLTWH((size.width - side) / 2, top, side, side);
  }

  static Widget _mobileScanner(BuildContext context, ValueChanged<String> onCode, ValueChanged<String> onProblem) =>
      qr_camera.buildPlatformCamera(context, onCode, onProblem);
}

/// 上面一列（`.markup-bar`）：左邊返回關閉圖示、標題置中；上面讓開狀態列（至少 10），左右至少 12，下面 8。
class _Bar extends StatelessWidget {
  const _Bar({required this.padding, required this.onClose});

  final EdgeInsets padding;
  final VoidCallback onClose;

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
      child: SizedBox(
        height: 36 * k,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Semantics(
              header: true,
              child: Text(
                '扫描二维码',
                style: TapText.sans(13.9286, height: 20.8929, weight: FontWeight.w600, color: darkInk),
              ),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TouchHitPad(
                minWidth: 40,
                minHeight: 40,
                child: FocusTap(
                  onTap: onClose,
                  radius: TapSizes.radiusPill,
                  unit: k,
                  child: Semantics(
                    container: true,
                    button: true,
                    label: '关闭扫描',
                    excludeSemantics: true,
                    onTap: onClose,
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: onClose,
                        child: Container(
                          width: 34 * k,
                          height: 34 * k,
                          alignment: Alignment.center,
                          decoration: const BoxDecoration(color: Color(0x40000000), shape: BoxShape.circle),
                          child: TapIconView(TapIcon.x, size: 17 * k, color: darkInk),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 單手可觸達的底部操作欄：置於底部安全區上方，提供手電筒開關（相機外掛支援時顯示，否則安全降級）與「取消」按鈕（高 ≥44px）。
class _BottomBar extends StatelessWidget {
  const _BottomBar({
    required this.padding,
    required this.showTorch,
    required this.torchOn,
    required this.torchBusy,
    required this.onToggleTorch,
    this.onManualInput,
    required this.onCancel,
  });

  final EdgeInsets padding;
  final bool showTorch;
  final bool torchOn;
  final bool torchBusy;
  final VoidCallback onToggleTorch;
  final VoidCallback? onManualInput;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final bottomPad = math.max(16 * k, padding.bottom + 12 * k);
    return Padding(
      padding: EdgeInsets.fromLTRB(math.max(20 * k, padding.left), 8 * k, math.max(20 * k, padding.right), bottomPad),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 10 * k,
        children: [
          if (onManualInput != null)
            _BottomPillButton(icon: TapIcon.keyboard, label: '手动输入配对码', minWidth: 184 * k, onTap: onManualInput!),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            spacing: 12 * k,
            children: [
              if (showTorch)
                _BottomPillButton(
                  icon: TapIcon.zap,
                  label: torchOn ? '关闭手电筒' : '手电筒',
                  active: torchOn,
                  disabled: torchBusy,
                  onTap: onToggleTorch,
                ),
              _BottomPillButton(label: '取消', minWidth: showTorch ? 120 * k : 168 * k, onTap: onCancel),
            ],
          ),
          Text('向下轻滑也可关闭', style: TapText.sans(11.1429, height: 16, color: darkInkSoft.withValues(alpha: 0.72))),
        ],
      ),
    );
  }
}

class _BottomPillButton extends StatelessWidget {
  const _BottomPillButton({
    this.icon,
    required this.label,
    this.active = false,
    this.disabled = false,
    this.minWidth = 104,
    required this.onTap,
  });

  final TapIcon? icon;
  final String label;
  final bool active;
  final bool disabled;
  final double minWidth;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final bg = active ? const Color(0xebfafafa) : const Color(0x66000000);
    final fg = active ? const Color(0xff141413) : darkInk;
    return TouchHitPad(
      minWidth: 44,
      minHeight: 44,
      child: FocusTap(
        onTap: disabled ? null : onTap,
        radius: TapSizes.radiusPill,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          toggled: icon != null ? active : null,
          enabled: !disabled,
          label: label,
          excludeSemantics: true,
          onTap: disabled ? null : onTap,
          child: MouseRegion(
            cursor: disabled ? SystemMouseCursors.basic : SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: disabled ? null : onTap,
              child: Opacity(
                opacity: disabled ? 0.5 : 1,
                child: Container(
                  constraints: BoxConstraints(minWidth: minWidth, minHeight: 44 * k),
                  padding: EdgeInsets.symmetric(horizontal: 18 * k, vertical: 10 * k),
                  decoration: BoxDecoration(
                    color: bg,
                    border: Border.all(color: active ? const Color(0xfffafafa) : const Color(0x40fafafa), width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    spacing: 6 * k,
                    children: [
                      if (icon != null) TapIconView(icon!, size: 16 * k, color: fg),
                      Text(
                        label,
                        maxLines: 1,
                        style: TapText.sans(13, height: 18.5, weight: FontWeight.w500, color: fg),
                      ),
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

/// 相機不能用：置中寫明原因，底下一顆「改为输入配对码」（關上這一頁，回到填配對碼的表單）。
class _Problem extends StatelessWidget {
  const _Problem({required this.text, required this.onClose});

  final String text;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Center(
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: 32 * k),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TapIconView(TapIcon.camera, size: 28 * k, stroke: 1.5, color: darkInkSoft),
            SizedBox(height: 12 * k),
            Semantics(
              liveRegion: true,
              child: Text(
                text,
                textAlign: TextAlign.center,
                style: TapText.sans(13, height: 20.8, color: darkInkSoft),
              ),
            ),
            SizedBox(height: 16 * k),
            TapThemeScope(
              brightness: Brightness.dark,
              child: TapButton(label: '改为输入配对码', primary: true, onPressed: onClose),
            ),
          ],
        ),
      ),
    );
  }
}

/// 框外調暗，框是圓角 16、2 寬的白邊（`--radius-xl`）。
class _FramePainter extends CustomPainter {
  const _FramePainter(this.frame, this.k);

  final Rect frame;
  final double k;

  @override
  void paint(Canvas canvas, Size size) {
    final hole = RRect.fromRectAndRadius(frame, Radius.circular(TapSizes.radiusXl * k));
    canvas.drawPath(
      Path.combine(PathOperation.difference, Path()..addRect(Offset.zero & size), Path()..addRRect(hole)),
      Paint()..color = _dim,
    );
    canvas.drawRRect(
      hole,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2 * k
        ..color = const Color(0xe6fafafa),
    );
  }

  @override
  bool shouldRepaint(_FramePainter old) => old.frame != frame || old.k != k;
}
