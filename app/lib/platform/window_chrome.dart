// macOS 視窗頂端與主題整合：向原生平台通道 `tap-code/window-chrome` 取得紅黃綠按鈕區域與全螢幕狀態，提供頂列空白處的
// 視窗拖動（performDrag）與雙擊縮放／最小化（AppleActionOnDoubleClick），並將當前主題深淺與底色同步至原生視窗。
// 網頁版與 iOS 不啟用此通道，版面與手勢維持原樣。
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import '../ui/ui_scale.dart';

/// 原生視窗回報的紅黃綠按鈕區域（視窗真實邏輯像素／AppKit points）、全螢幕狀態與系統連按速度。
@immutable
class WindowChromeMetrics {
  const WindowChromeMetrics({
    this.leading = 0,
    this.height = 0,
    this.centerY = 0,
    this.fullScreen = false,
    this.doubleClickInterval = defaultDoubleClickInterval,
  });

  static const defaultDoubleClickInterval = Duration(milliseconds: 500);
  static const none = WindowChromeMetrics();

  /// 紅黃綠按鈕佔用的水平寬度（從視窗左緣起算，含左右對稱留白；全螢幕或非 macOS 為 0）。
  final double leading;

  /// 紅黃綠所在的系統標題列區域高度（全螢幕或非 macOS 為 0）。
  final double height;

  /// 紅黃綠按鈕中心距視窗頂緣的垂直座標（AppKit points；全螢幕或非 macOS 為 0）。
  final double centerY;

  /// 視窗目前是否處於全螢幕。
  final bool fullScreen;

  /// macOS 系統設定的雙擊最大時間間隔（`NSEvent.doubleClickInterval`）。
  final Duration doubleClickInterval;

  /// 目前是否需要在頂列左端讓出紅黃綠按鈕位置。
  bool get hasTrafficLights => !fullScreen && leading > 0;

  factory WindowChromeMetrics.fromMap(Map<Object?, Object?>? map) {
    if (map == null) return none;
    final intervalMs = (map['doubleClickIntervalMs'] as num?)?.toInt() ?? 0;
    final interval = intervalMs > 0 ? Duration(milliseconds: intervalMs) : defaultDoubleClickInterval;
    final fullScreen = map['fullScreen'] == true;
    if (fullScreen) {
      return WindowChromeMetrics(fullScreen: true, doubleClickInterval: interval);
    }
    final leading = (map['leading'] as num?)?.toDouble() ?? 0;
    final height = (map['height'] as num?)?.toDouble() ?? 0;
    final centerY = (map['centerY'] as num?)?.toDouble() ?? (height > 0 ? height / 2 : 0);
    return WindowChromeMetrics(
      leading: leading > 0 ? leading : 0,
      height: height > 0 ? height : 0,
      centerY: centerY > 0 ? centerY : 0,
      fullScreen: false,
      doubleClickInterval: interval,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is WindowChromeMetrics &&
      other.leading == leading &&
      other.height == height &&
      other.centerY == centerY &&
      other.fullScreen == fullScreen &&
      other.doubleClickInterval == doubleClickInterval;

  @override
  int get hashCode => Object.hash(leading, height, centerY, fullScreen, doubleClickInterval);
}

/// macOS 原生視窗頂端控制器。
class WindowChrome extends ChangeNotifier {
  WindowChrome._();

  static const channel = MethodChannel('tap-code/window-chrome');
  static final WindowChrome instance = WindowChrome._();

  /// 是否為 macOS 原生用戶端（網頁版即使在 macOS 瀏覽器開啟亦為 false）。
  static bool get isMacOS => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  /// 是否為 Windows 原生用戶端（僅同步標題列深淺色與底色，不啟用紅黃綠避讓與頂列拖動）。
  static bool get isWindows => !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  static bool get _supportsAppearance => isMacOS || isWindows;

  WindowChromeMetrics _metrics = WindowChromeMetrics.none;
  bool _listening = false;
  (bool, int, int)? _lastAppearance;

  WindowChromeMetrics get metrics => isMacOS ? _metrics : WindowChromeMetrics.none;

  /// 啟動時連接平台通道並讀取初始視窗按鈕區域與全螢幕狀態。
  Future<void> initialize() async {
    if (!isMacOS) return;
    if (!_listening) {
      _listening = true;
      channel.setMethodCallHandler(_handleCall);
    }
    try {
      final raw = await channel.invokeMapMethod<Object?, Object?>('state');
      _updateMetrics(WindowChromeMetrics.fromMap(raw));
    } on MissingPluginException {
      // 單元測試未接上模擬通道時維持無紅黃綠，不影響既有測試座標。
    } catch (_) {}
  }

  Future<Object?> _handleCall(MethodCall call) async {
    if (call.method == 'changed') {
      final raw = call.arguments;
      if (raw is Map<Object?, Object?>) {
        _updateMetrics(WindowChromeMetrics.fromMap(raw));
      }
    }
    return null;
  }

  void _updateMetrics(WindowChromeMetrics next) {
    if (_metrics == next) return;
    _metrics = next;
    notifyListeners();
  }

  /// 頂列空白處按下拖動時通知原生視窗啟動系統拖動。
  void startDrag() {
    if (!isMacOS || _metrics.fullScreen) return;
    unawaited(_invoke('startDrag'));
  }

  /// 頂列空白處雙擊時通知原生視窗依系統偏好縮放或縮到程序塢。
  void doubleClick() {
    if (!isMacOS || _metrics.fullScreen) return;
    unawaited(_invoke('doubleClick'));
  }

  /// 將當前主題深淺、視窗底色與頂列目標中心高度（AppKit points，僅 macOS）同步至原生視窗。
  void setAppearance({required bool dark, required Color backgroundColor, double? centerY}) {
    if (!_supportsAppearance) return;
    final argb = backgroundColor.toARGB32();
    final centerKey = isMacOS && centerY != null ? (centerY * 10).round() : 0;
    final key = (dark, argb, centerKey);
    if (_lastAppearance == key) return;
    _lastAppearance = key;
    unawaited(
      _invoke('appearance', {
        'dark': dark,
        'color': argb,
        if (isMacOS && centerY != null && centerY > 0) 'centerY': centerY,
      }),
    );
  }

  Future<void> _invoke(String method, [Object? arguments]) async {
    try {
      await channel.invokeMethod<void>(method, arguments);
    } on MissingPluginException {
      // 未接模擬通道的測試環境忽略。
    } catch (_) {}
  }

  /// 元件測試用：直接設定目前量測結果或重設狀態。
  @visibleForTesting
  void debugSetMetrics(WindowChromeMetrics next) {
    _metrics = next;
    notifyListeners();
  }

  @visibleForTesting
  void resetForTest() {
    if (_listening) {
      channel.setMethodCallHandler(null);
      _listening = false;
    }
    _metrics = WindowChromeMetrics.none;
    _lastAppearance = null;
    notifyListeners();
  }

  /// 目前紅黃綠區域在 [UiScale] 內部座標系中需讓出的水平寬度（無紅黃綠、全螢幕、網頁版或 iOS 時為 0）。
  static double leadingOf(BuildContext context) {
    final metrics = _metricsOf(context);
    if (!metrics.hasTrafficLights) return 0;
    return metrics.leading / UiScale.scaleOf(context);
  }

  /// 目前紅黃綠所在標題列在 [UiScale] 內部座標系中的高度（無紅黃綠、全螢幕、網頁版或 iOS 時為 0）。
  static double heightOf(BuildContext context) {
    final metrics = _metricsOf(context);
    if (!metrics.hasTrafficLights) return 0;
    return metrics.height / UiScale.scaleOf(context);
  }

  /// 目前系統雙擊時間上限。
  static Duration doubleClickIntervalOf(BuildContext context) => _metricsOf(context).doubleClickInterval;

  static WindowChromeMetrics _metricsOf(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<_InheritedWindowChrome>();
    if (scope != null) return scope.notifier?.metrics ?? WindowChromeMetrics.none;
    return instance.metrics;
  }
}

class _InheritedWindowChrome extends InheritedNotifier<WindowChrome> {
  const _InheritedWindowChrome({required WindowChrome super.notifier, required super.child});
}

/// 放在主題範圍內：向子樹廣播 [WindowChrome] 變化，於畫面排程後同步原生視窗深淺、底色與紅黃綠目標中心，
/// 並以固定結構的 [MediaQuery] 確保全尺寸內容視圖貼齊視窗最上緣（進出全螢幕時子樹深度不變，不觸發 Navigator 重建）。
class WindowChromeScope extends StatelessWidget {
  const WindowChromeScope({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (WindowChrome.isMacOS) {
      return _InheritedWindowChrome(
        notifier: WindowChrome.instance,
        child: _WindowChromeSync(child: child),
      );
    }
    if (WindowChrome.isWindows) return _WindowChromeSync(child: child);
    return child;
  }
}

class _WindowChromeSync extends StatefulWidget {
  const _WindowChromeSync({required this.child});

  final Widget child;

  @override
  State<_WindowChromeSync> createState() => _WindowChromeSyncState();
}

class _WindowChromeSyncState extends State<_WindowChromeSync> {
  (bool, int, int)? _scheduledKey;
  bool _pendingPostFrame = false;
  late bool _pendingDark;
  late Color _pendingBg;
  late double _pendingCenterY;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scheduleSync();
  }

  void _scheduleSync() {
    final theme = TapTheme.of(context);
    final centerY = WindowChrome.isMacOS ? 23.0 * desktopPx * UiScale.scaleOf(context) : 0.0;
    final key = (theme.dark, theme.colors.bg.toARGB32(), (centerY * 10).round());
    if (_scheduledKey == key) return;
    _scheduledKey = key;
    _pendingDark = theme.dark;
    _pendingBg = theme.colors.bg;
    _pendingCenterY = centerY;
    if (_pendingPostFrame) return;
    _pendingPostFrame = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pendingPostFrame = false;
      if (!mounted) return;
      WindowChrome.instance.setAppearance(
        dark: _pendingDark,
        backgroundColor: _pendingBg,
        centerY: WindowChrome.isMacOS ? _pendingCenterY : null,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!WindowChrome.isMacOS) return widget.child;
    final metrics = WindowChrome._metricsOf(context);
    final media = MediaQuery.maybeOf(context);
    if (media == null) return widget.child;
    final data = metrics.hasTrafficLights && (media.padding.top != 0 || media.viewPadding.top != 0)
        ? media.copyWith(padding: media.padding.copyWith(top: 0), viewPadding: media.viewPadding.copyWith(top: 0))
        : media;
    return MediaQuery(data: data, child: widget.child);
  }
}

/// 由電腦版外框往下傳遞給主區頂列（標籤列或團隊頂欄）的左側避讓寬度：
/// - 側欄展開時，紅黃綠已在左側欄頂列內，主區頂列無須重複讓位（0）；
/// - 側欄收起時，紅黃綠與展開側欄鍵跨過窄側欄伸入標籤列左端，主區頂列讓出對應寬度；
/// - 未處於電腦版外框內（如寬度 < 768 切換為手機版排法）時，直接回退為 [WindowChrome.leadingOf]。
class MainTopBarInset extends InheritedWidget {
  const MainTopBarInset({super.key, required this.leading, required super.child});

  final double leading;

  static double of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<MainTopBarInset>();
    if (scope != null) return scope.leading;
    return WindowChrome.leadingOf(context);
  }

  @override
  bool updateShouldNotify(MainTopBarInset oldWidget) => oldWidget.leading != leading;
}

/// 鋪在頂列背景層的滑鼠手勢區：左鍵拖動啟動視窗移動，左鍵雙擊依系統連按速度觸發標題列縮放或最小化。
/// 不使用計時器亦不建立無障礙語意節點；上層的按鈕與分頁標籤以 opaque 命中優先攔截，互不干擾。
class WindowDragSurface extends StatefulWidget {
  const WindowDragSurface({super.key});

  @override
  State<WindowDragSurface> createState() => _WindowDragSurfaceState();
}

class _WindowDragSurfaceState extends State<WindowDragSurface> {
  int? _pointer;
  Offset _downAt = Offset.zero;
  bool _dragged = false;
  Duration? _lastTapUpTime;
  Offset _lastTapUpAt = Offset.zero;

  void _onDown(PointerDownEvent event) {
    if (event.kind == PointerDeviceKind.touch || event.buttons != kPrimaryButton) {
      _pointer = null;
      return;
    }
    _pointer = event.pointer;
    _downAt = event.position;
    _dragged = false;
  }

  void _onMove(PointerMoveEvent event) {
    if (event.pointer != _pointer || _dragged) return;
    if ((event.position - _downAt).distance < 2.0) return;
    _dragged = true;
    _pointer = null;
    _lastTapUpTime = null;
    WindowChrome.instance.startDrag();
  }

  void _onUp(PointerUpEvent event) {
    if (event.pointer != _pointer) return;
    _pointer = null;
    if (_dragged) {
      _dragged = false;
      return;
    }
    if ((event.position - _downAt).distance >= 6.0) {
      _lastTapUpTime = null;
      return;
    }
    final prevTime = _lastTapUpTime;
    final gap = prevTime == null ? null : event.timeStamp - prevTime;
    final maxInterval = WindowChrome.instance.metrics.doubleClickInterval;
    if (gap != null && gap >= Duration.zero && gap <= maxInterval && (event.position - _lastTapUpAt).distance <= 12.0) {
      _lastTapUpTime = null;
      WindowChrome.instance.doubleClick();
    } else {
      _lastTapUpTime = event.timeStamp;
      _lastTapUpAt = event.position;
    }
  }

  void _onCancel(PointerCancelEvent event) {
    if (event.pointer == _pointer) {
      _pointer = null;
      _dragged = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!WindowChrome.isMacOS) return const SizedBox.shrink();
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _onDown,
      onPointerMove: _onMove,
      onPointerUp: _onUp,
      onPointerCancel: _onCancel,
      child: const SizedBox.expand(),
    );
  }
}

/// 將 [WindowDragSurface] 鋪在頂列內容層下方（外層背景容器之內）：非 macOS 原生時原樣回傳 [child]，零額外節點。
class WindowDragStack extends StatelessWidget {
  const WindowDragStack({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!WindowChrome.isMacOS) return child;
    return Stack(
      fit: StackFit.passthrough,
      children: [
        const Positioned.fill(child: WindowDragSurface()),
        child,
      ],
    );
  }
}
