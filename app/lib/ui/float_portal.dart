// 浮出的小框（選單、狀態列的小框、說明…）用的 OverlayPortal，加上原生平台的無障礙接法：小框的語意節點接在撐滿畫面的
// 宿主（[FloatHost]，放在 Navigator 外面）底下，不接在打開它的小按鈕底下。網頁端沒有對應的元件（瀏覽器照位置找元素）。
//
// 為什麼：原生平台上，框架把 OverlayPortal 小框的語意節點在瀏覽順序上接到打開它的元件底下（照 traversalParentIdentifier
// 接，網頁版不接）。iOS 的 SemanticsObject 照瀏覽順序建立父子，照手指的位置找元素時照容器的範圍往下找：按鈕的範圍不包含
// 小框，導致 iOS VoiceOver 依座標命中時找到的是後面的對話而非浮層；將浮層提升至頂層即可正常命中。
//
// 怎麼做：OverlayPortal 照舊（排版時跟著按鈕、小框的 context 在按鈕底下、畫在 Overlay 的最上層），只換語意的接法：
// - 外面包一層帶自己標記的 Semantics(traversalParentIdentifier)：OverlayPortal 加在按鈕外面的標記被這一層吸收時丟掉
//   （SemanticsConfiguration.absorb 已有標記時不換），按鈕那邊沒有節點登記成小框的父節點。這一層不是容器：只帶標記的
//   設定跟原本那一層一樣併進上面，頁面的語意樹不變（做成容器時，輸入卡的「发送」併進了「会话输入」）。
// - 打開時（[FloatPortalController.show]），宿主在 Navigator 上面放一個撐滿的節點，登記成小框的父節點（標記是 OverlayPortal
//   的 State：框架拿它當小框的 traversalChildIdentifier）。這個節點跟小框同一格出現：父節點晚一格出現時，小框那一格送出時
//   還沒有父節點，下一格 iOS 的橋接收到不認得的子節點，會把無障礙樹換成空的（flutter/flutter#194541）。
// - 宿主把 Navigator 包成一個節點、排在前面，小框的父節點排在後面、畫在 Navigator 後面：小框裡的 BlockSemantics 擋掉之前
//   畫的東西時只擋到頁面那一層為止，擋不到小框的父節點。
// 網頁版不接（框架本來就不接，語意層照位置找得到），照舊；沒有宿主時（元件測試）也照舊。
import 'package:flutter/foundation.dart';
import 'package:flutter/semantics.dart' show OrdinalSortKey;
import 'package:flutter/widgets.dart';

/// 浮出小框的語意宿主：包住 Navigator（`MaterialApp.builder`），打開中的小框在原生平台的無障礙樹裡接在它撐滿畫面的
/// 節點底下。
class FloatHost extends StatefulWidget {
  const FloatHost({super.key, required this.child});

  final Widget child;

  /// 取整個畫面的邊界。按鈕常在 SafeArea 裡，局部的 MediaQuery 已扣掉系統留白，不能拿來定位浮層。
  static ({double top, double bottom}) verticalInsetsOf(BuildContext context) {
    final viewport = context.dependOnInheritedWidgetOfExactType<_FloatViewport>();
    return viewport?.insets ?? _verticalInsets(context);
  }

  static ({double top, double bottom}) _verticalInsets(BuildContext context) {
    final safe = MediaQuery.viewPaddingOf(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    return (top: safe.top, bottom: keyboard > safe.bottom ? keyboard : safe.bottom);
  }

  @override
  State<FloatHost> createState() => _FloatHostState();
}

class _FloatHostState extends State<FloatHost> {
  /// 打開中的小框（OverlayPortal 的 State）。
  final _docks = <Object>[];

  void _dock(Object portal) {
    if (_docks.contains(portal)) return;
    setState(() => _docks.add(portal));
  }

  void _undock(Object portal) {
    if (!_docks.contains(portal)) return;
    setState(() => _docks.remove(portal));
  }

  @override
  Widget build(BuildContext context) => _FloatViewport(insets: FloatHost._verticalInsets(context), child: _buildHost());

  Widget _buildHost() {
    if (kIsWeb) return widget.child;
    return _FloatScope(
      host: this,
      child: Stack(
        fit: StackFit.expand,
        alignment: Alignment.topLeft,
        children: [
          // 瀏覽順序固定：頁面在前，打開的小框在後（跟畫的順序一樣，後畫的在上面）。不給 sortKey 時，一樣大的節點照幾何
          // 排序，兩個小框同時開著（額度小框裡的「i」）時會有一個排到頁面前面。explicitChildNodes：底下的節點照舊各自
          // 一個（跟直接放在根節點底下一樣），不併進這一層（不然膠囊的名稱、點擊併進撐滿畫面的這一層）。
          Semantics(
            container: true,
            explicitChildNodes: true,
            sortKey: const OrdinalSortKey(0, name: _order),
            child: widget.child,
          ),
          // 不畫東西、點不到（沒有子元件的 SizedBox 不接點擊），只給語意：撐滿畫面，小框照位置才找得到。
          for (final portal in _docks)
            Positioned.fill(
              key: ObjectKey(portal),
              child: Semantics(
                container: true,
                sortKey: const OrdinalSortKey(1, name: _order),
                traversalParentIdentifier: portal,
                child: const SizedBox.expand(),
              ),
            ),
        ],
      ),
    );
  }
}

class _FloatViewport extends InheritedWidget {
  const _FloatViewport({required this.insets, required super.child});

  final ({double top, double bottom}) insets;

  @override
  bool updateShouldNotify(_FloatViewport oldWidget) => insets != oldWidget.insets;
}

/// 頁面與小框的節點排順序用的 sortKey 名稱（同名的才互相比）。
const _order = 'float-host';

class _FloatScope extends InheritedWidget {
  const _FloatScope({required this.host, required super.child});

  final _FloatHostState host;

  @override
  bool updateShouldNotify(_FloatScope old) => old.host != host;
}

/// 同一個 `ModalRoute` 上所有浮層（`FloatPortal`、右鍵選單、抽屜、搜尋列等）共用的系統返回鍵
/// （Android `popRoute`）LIFO 堆疊：按返回先通知最頂層一個浮層收起，不連帶收起下層抽屜或退出目前路由。
class RouteBackGuard {
  RouteBackGuard._();

  static final _stacks = Expando<_RouteBackStack>('route-back-stack');

  /// 這個平台是否應登記返回鍵攔截：[allPlatforms] 為 true 時一律生效；否則僅於原生 Android 生效
  /// （網頁版瀏覽器返回不走 `popRoute`，排除網頁版以避免影響 Android 瀏覽器上的 `maybePop`、對話框關閉與右滑返回）。
  static bool shouldIntercept({bool allPlatforms = false, bool web = kIsWeb, TargetPlatform? platform}) =>
      allPlatforms || (!web && (platform ?? defaultTargetPlatform) == TargetPlatform.android);

  /// 向 [route] 登記返回鍵攔截器，傳回可重複呼叫的解除函式。
  /// [route] 為 null（例如沒有 Navigator 的元件測試）時回傳空函式。
  /// [allPlatforms] 為 false（預設）時僅於原生 Android 生效（排除網頁版），避免改動 iOS 右滑返回與電腦／網頁版的 maybePop。
  static VoidCallback register(ModalRoute<dynamic>? route, VoidCallback onPop, {bool allPlatforms = false}) {
    if (route == null || !shouldIntercept(allPlatforms: allPlatforms)) return () {};
    final stack = _stacks[route] ??= _RouteBackStack(route);
    final handle = _BackHandle(onPop);
    stack.push(handle);
    var active = true;
    return () {
      if (!active) return;
      active = false;
      stack.remove(handle);
    };
  }
}

class _BackHandle {
  _BackHandle(this.onPop);
  VoidCallback onPop;
}

class _RouteBackStack implements PopEntry<Object?> {
  _RouteBackStack(this.route);

  final ModalRoute<dynamic> route;
  final _handles = <_BackHandle>[];
  var _registered = false;

  @override
  final ValueNotifier<bool> canPopNotifier = ValueNotifier<bool>(true);

  void push(_BackHandle handle) {
    _handles.remove(handle);
    _handles.add(handle);
    _sync();
  }

  void remove(_BackHandle handle) {
    if (_handles.remove(handle)) _sync();
  }

  void _sync() {
    final active = _handles.isNotEmpty;
    if (active && !_registered) {
      canPopNotifier.value = false;
      route.registerPopEntry(this);
      _registered = true;
      return;
    }
    // 已向路由登記後不再於回呼途中呼叫 unregisterPopEntry，避免在 ModalRoute.onPopInvokedWithResult
    // 迭代 _popEntries 期間修改集合造成 ConcurrentModificationError；改為切換 canPopNotifier 放行。
    if (_registered) {
      canPopNotifier.value = !active;
    }
  }

  @override
  void onPopInvokedWithResult(bool didPop, Object? result) {
    if (didPop || _handles.isEmpty) return;
    _handles.last.onPop();
  }

  @override
  void onPopInvoked(bool didPop) => onPopInvokedWithResult(didPop, null);
}

/// 非路由的覆蓋狀態（抽屜、搜尋列、多選模式、全屏預覽、未保存提示等）向所在 `ModalRoute` 登記返回攔截。
/// 與 [FloatPortal] 共用同一個 LIFO 堆疊：小框打開在抽屜、搜尋列或頁面攔截之上時，返回先收小框。
/// 所在子樹處於 `TickerMode(enabled: false)`（例如藏起來的會話或收起的抽屜）時自動解除，不佔用返回鍵。
class RouteBackScope extends StatefulWidget {
  const RouteBackScope({
    super.key,
    required this.active,
    required this.onPop,
    this.allPlatforms = false,
    required this.child,
  });

  final bool active;
  final VoidCallback onPop;

  /// 設為 true 時在所有平台皆生效（供既有跨平台 PopScope 使用）；預設僅於原生 Android 生效（排除網頁版）。
  final bool allPlatforms;
  final Widget child;

  @override
  State<RouteBackScope> createState() => _RouteBackScopeState();
}

class _RouteBackScopeState extends State<RouteBackScope> {
  ModalRoute<dynamic>? _route;
  var _visible = true;
  VoidCallback? _unregister;

  void _sync() {
    final route = widget.active && _visible ? _route : null;
    if (route == null) {
      _unregister?.call();
      _unregister = null;
      return;
    }
    _unregister ??= RouteBackGuard.register(route, () {
      if (mounted && widget.active && _visible) widget.onPop();
    }, allPlatforms: widget.allPlatforms);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = ModalRoute.of(context);
    final visible = TickerMode.valuesOf(context).enabled;
    if (next != _route) {
      _unregister?.call();
      _unregister = null;
      _route = next;
    }
    _visible = visible;
    _sync();
  }

  @override
  void didUpdateWidget(RouteBackScope old) {
    super.didUpdateWidget(old);
    if (old.allPlatforms != widget.allPlatforms) {
      _unregister?.call();
      _unregister = null;
    }
    if (old.active != widget.active || old.allPlatforms != widget.allPlatforms) _sync();
  }

  @override
  void dispose() {
    _unregister?.call();
    _unregister = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// [FloatPortal] 的控制器：打開、收起時跟宿主登記小框的父節點，並同步系統返回鍵攔截。只在元件建好之後呼叫
/// （跟 OverlayPortalController 一樣，不在 build 裡呼叫）。
class FloatPortalController extends OverlayPortalController {
  FloatPortalController({super.debugLabel});

  _FloatPortalState? _portal;

  @override
  void show() {
    // 先登記再打開：兩邊都是下一格重建，小框與它的父節點同一格出現。
    _portal?._onShow();
    super.show();
  }

  @override
  void hide() {
    super.hide();
    _portal?._onHide();
  }
}

/// 換掉 OverlayPortal：參數一樣，小框在原生平台的無障礙樹裡接在 [FloatHost] 底下；
/// 有給 [onPop] 時，小框打開期間向所在 `ModalRoute` 登記系統返回鍵攔截。
class FloatPortal extends StatefulWidget {
  /// 對應 `OverlayPortal(...)`。
  const FloatPortal({
    super.key,
    required this.controller,
    required WidgetBuilder overlayChildBuilder,
    this.onPop,
    this.child,
  }) : _builder = overlayChildBuilder,
       _layoutBuilder = null;

  /// 對應 `OverlayPortal.overlayChildLayoutBuilder(...)`：小框在排版時拿到按鈕在 Overlay 裡的位置與大小。
  const FloatPortal.layoutBuilder({
    super.key,
    required this.controller,
    required OverlayChildLayoutBuilder overlayChildBuilder,
    this.onPop,
    required this.child,
  }) : _builder = null,
       _layoutBuilder = overlayChildBuilder;

  final FloatPortalController controller;
  final WidgetBuilder? _builder;
  final OverlayChildLayoutBuilder? _layoutBuilder;
  final VoidCallback? onPop;
  final Widget? child;

  /// 小框接在宿主底下嗎（原生平台、有宿主）；在小框裡（overlayChildBuilder 的 context）問。小框裡的 BlockSemantics 要接在
  /// 宿主底下（或網頁版）才能擋：接在按鈕底下時，擋掉之前畫的東西也擋掉按鈕，小框跟著從樹裡拿掉。
  static bool dockedOf(BuildContext context) => context.findAncestorStateOfType<_FloatPortalState>()?._host != null;

  @override
  State<FloatPortal> createState() => _FloatPortalState();
}

class _FloatPortalState extends State<FloatPortal> {
  /// 拿 OverlayPortal 的 State：框架拿它當小框的 traversalChildIdentifier。
  final _key = GlobalKey();

  /// 這一層自己的標記，只用來吸收掉 OverlayPortal 加在按鈕外面的那一個（沒有小框接在它底下）。
  final _anchor = Object();
  _FloatHostState? _host;

  /// 登記在宿主的那一個（OverlayPortal 的 State）。
  Object? _docked;
  ModalRoute<dynamic>? _route;
  var _visible = true;
  VoidCallback? _unback;

  @override
  void initState() {
    super.initState();
    widget.controller._portal = this;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.onPop == null) {
      _unback?.call();
      _unback = null;
      _route = null;
      return;
    }
    final next = ModalRoute.of(context);
    final visible = TickerMode.valuesOf(context).enabled;
    if (next != _route) {
      _unback?.call();
      _unback = null;
      _route = next;
    }
    _visible = visible;
    _syncBack(showing: widget.controller.isShowing);
  }

  @override
  void didUpdateWidget(FloatPortal old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      if (old.controller._portal == this) old.controller._portal = null;
      widget.controller._portal = this;
    }
    if (widget.onPop != null && old.onPop == null) {
      _route = ModalRoute.of(context);
      _visible = TickerMode.valuesOf(context).enabled;
    }
    _syncBack(showing: widget.controller.isShowing);
  }

  @override
  void dispose() {
    if (widget.controller._portal == this) widget.controller._portal = null;
    _unback?.call();
    _unback = null;
    // 拆掉元件樹的這一格裡宿主不能重建：下一格再拿掉那個節點（小框已經跟著拿掉，空的節點留一格無妨）。
    final host = _host, docked = _docked;
    if (host != null && docked != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (host.mounted) host._undock(docked);
      });
    }
    super.dispose();
  }

  void _syncBack({required bool showing}) {
    final want = showing && widget.onPop != null && _route != null && _visible;
    if (!want) {
      _unback?.call();
      _unback = null;
      return;
    }
    _unback ??= RouteBackGuard.register(_route, () {
      if (mounted && widget.controller.isShowing && _visible) widget.onPop?.call();
    });
  }

  void _onShow() {
    _dock();
    _syncBack(showing: true);
  }

  void _onHide() {
    _undock();
    _syncBack(showing: false);
  }

  void _dock() {
    final host = _host;
    final portal = _key.currentState;
    if (host == null || portal == null) return;
    _docked = portal;
    host._dock(portal);
  }

  void _undock() {
    final docked = _docked;
    if (docked == null) return;
    _docked = null;
    _host?._undock(docked);
  }

  @override
  Widget build(BuildContext context) {
    _host = context.getInheritedWidgetOfExactType<_FloatScope>()?.host;
    final portal = switch (widget._layoutBuilder) {
      final layout? => OverlayPortal.overlayChildLayoutBuilder(
        key: _key,
        controller: widget.controller,
        overlayChildBuilder: layout,
        child: widget.child,
      ),
      null => OverlayPortal(
        key: _key,
        controller: widget.controller,
        overlayChildBuilder: widget._builder!,
        child: widget.child,
      ),
    };
    if (_host == null) return portal;
    return Semantics(traversalParentIdentifier: _anchor, child: portal);
  }
}
