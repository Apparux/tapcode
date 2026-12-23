// 網頁版的頁面本身（見 page.dart）：瀏覽器的 history、visibilitychange、sessionStorage、Notification、service worker 與推送，以及頁面
// 診斷記的事件。
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';
import 'dart:ui_web' as ui_web;

import 'package:web/web.dart' as web;

import '../logic/home_screen.dart';

/// 啟動前：網址的 # 由這個 App 自己管（`#/s/<會話>`、`#/pair/<配對碼>`，照網頁端，見 state/browser_route.dart）。Flutter 引擎預設的
/// 做法會在目前那一筆上面多推一筆、用上一頁關掉 App 裡推入的頁，網址一直是 `#/`，跟網頁端的上一頁、下一頁換會話不同。要在
/// runApp 之前設定。
void preparePage() {
  ui_web.urlStrategy = null;
}

bool get pageVisible => web.document.visibilityState == 'visible';

void Function() watchPageVisibility(void Function(bool visible) listener) {
  final handler = ((web.Event _) => listener(pageVisible)).toJS;
  web.document.addEventListener('visibilitychange', handler);
  return () => web.document.removeEventListener('visibilitychange', handler);
}

void reloadPage() => web.window.location.reload();

/// 每次都向後端要（不用瀏覽器的快取）：部署了新版時這個檔跟著換（app/build-web.sh 把建置號寫進 build_number）。
Future<String?> fetchDeployedBuild() async {
  try {
    final response = await web.window.fetch('version.json'.toJS, web.RequestInit(cache: 'no-store')).toDart;
    if (!response.ok) return null;
    final json = jsonDecode((await response.text().toDart).toDart);
    final build = json is Map ? json['build_number'] : null;
    return build == null ? null : '$build';
  } catch (_) {
    return null;
  }
}

String get currentFragment {
  final hash = web.window.location.hash;
  return hash.startsWith('#') ? hash.substring(1) : hash;
}

void writeFragment(String fragment, {required bool replace}) {
  final location = web.window.location;
  final url = '${location.pathname}${location.search}#$fragment';
  if (replace) {
    web.window.history.replaceState(null, '', url);
  } else {
    web.window.history.pushState(null, '', url);
  }
}

void Function() watchFragment(void Function(String fragment) listener) {
  // 上一頁、下一頁是 popstate；只改 # 時另有 hashchange（兩個都會來，交給聽的人去重）。
  final handler = ((web.Event _) => listener(currentFragment)).toJS;
  web.window.addEventListener('popstate', handler);
  web.window.addEventListener('hashchange', handler);
  return () {
    web.window.removeEventListener('popstate', handler);
    web.window.removeEventListener('hashchange', handler);
  };
}

String? sessionValue(String key) {
  try {
    return web.window.sessionStorage.getItem(key);
  } catch (_) {
    return null;
  }
}

void setSessionValue(String key, String? value) {
  try {
    if (value == null) {
      web.window.sessionStorage.removeItem(key);
    } else {
      web.window.sessionStorage.setItem(key, value);
    }
  } catch (_) {
    // 無痕模式存不進去：這次照樣做。
  }
}

/// 這個網站 localStorage 裡的一項（不加 `tap-code.app.` 的前綴：React 網頁端留下的，見 state/react_handoff.dart）。
String? localValue(String key) {
  try {
    return web.window.localStorage.getItem(key);
  } catch (_) {
    return null;
  }
}

void removeLocalValue(String key) {
  try {
    web.window.localStorage.removeItem(key);
  } catch (_) {
    // 無痕模式、瀏覽器不讓讀寫：沒有可拿掉的。
  }
}

/// 這個網站 localStorage 裡所有的鍵。
List<String> localKeys() {
  try {
    final storage = web.window.localStorage;
    return [for (var index = 0; index < storage.length; index++) ?storage.key(index)];
  } catch (_) {
    return const [];
  }
}

String get pageUserAgent => web.window.navigator.userAgent;

int get pageTouchPoints => web.window.navigator.maxTouchPoints;

bool get standalonePage =>
    (web.window.navigator as JSObject).getProperty('standalone'.toJS).dartify() == true ||
    web.window.matchMedia('(display-mode: standalone)').matches;

bool get notificationsSupported => globalContext.has('Notification');

String get notificationPermission => notificationsSupported ? web.Notification.permission : 'denied';

/// iPhone 只在點按的當下給要權限：呼叫的人要在點擊的處理裡直接呼叫（前面不能先 await）。
Future<String> requestNotificationPermission() async {
  if (!notificationsSupported) return 'denied';
  return (await web.Notification.requestPermission().toDart).toDart;
}

bool get _hasWorker => (web.window.navigator as JSObject).has('serviceWorker');

String? pushUnavailable() => pushUnavailableReason(
  secure: web.window.isSecureContext,
  worker: _hasWorker,
  pushManager: globalContext.has('PushManager'),
  apple: appleMobile(pageUserAgent, touchPoints: pageTouchPoints),
  standalone: standalonePage,
);

/// 作用範圍是整個網站（`/sw.js`）：點通知回到 `/#/s/<會話>`。檔名跟 React 網頁端同一個：以後同一個網址換成這一份時，瀏覽器
/// 比對 sw.js 的內容換成新的（見 app/web/sw.js）。
Future<void> registerWorker() async {
  if (!_hasWorker) return;
  try {
    final registration = await web.window.navigator.serviceWorker.register('sw.js'.toJS).toDart;
    // 主要網址從 React 換成這一份時，這個網站已經登記過同一個網址的 React 那一支：register 照規範直接傳回舊的登記、不檢查新版；
    // 瀏覽器在導覽後自己的檢查，頁面開著會話（一直有請求）時在 Chromium 等待 50 秒以上都沒有發生，React 那一支一直留著、一直給
    // 快取裡的舊檔。所以每次打開主動檢查一次：內容一樣時後端回 304，不多花什麼。
    unawaited(registration.update().toDart.then((_) {}, onError: (Object _) {}));
  } catch (_) {
    // 登記不了（無痕模式、瀏覽器不允許）：設定的「系统通知」照實寫訂閱失敗的原因。
  }
}

/// 瀏覽器手上的訂閱是不是綁在這把公鑰上；看不出來（舊瀏覽器）時當作是。
bool _sameKey(JSArrayBuffer? current, Uint8List key) {
  if (current == null) return true;
  final bytes = current.toDart.asUint8List();
  if (bytes.length != key.length) return false;
  for (var index = 0; index < bytes.length; index++) {
    if (bytes[index] != key[index]) return false;
  }
  return true;
}

/// 訂閱綁的公鑰；較早的 Safari 沒有 options。
JSArrayBuffer? _keyOf(web.PushSubscription subscription) {
  try {
    return subscription.options.applicationServerKey;
  } catch (_) {
    return null;
  }
}

Future<Map<String, Object?>> pushSubscribe(Uint8List key) async {
  if (!_hasWorker) throw StateError('此浏览器不支持后台推送');
  final registration = await web.window.navigator.serviceWorker.ready.toDart.timeout(
    const Duration(seconds: 10),
    onTimeout: () => throw StateError('通知服务没有就绪'),
  );
  final manager = registration.pushManager;
  var subscription = await manager.getSubscription().toDart;
  // 後端換了金鑰（例如資料目錄重建）：舊的訂閱推不進來，換一份。
  if (subscription != null && !_sameKey(_keyOf(subscription), key)) {
    try {
      await subscription.unsubscribe().toDart;
    } catch (_) {}
    subscription = null;
  }
  subscription ??= await manager
      .subscribe(web.PushSubscriptionOptionsInit(userVisibleOnly: true, applicationServerKey: key.toJS))
      .toDart;
  final json = (globalContext['JSON'] as JSObject).callMethod<JSString>('stringify'.toJS, subscription.toJSON()).toDart;
  return (jsonDecode(json) as Map).cast<String, Object?>();
}

Future<web.PushSubscription?> _current() async {
  if (!_hasWorker) return null;
  try {
    final registration = await web.window.navigator.serviceWorker.getRegistration().toDart;
    if (registration == null || !(registration as JSObject).has('pushManager')) return null;
    return await registration.pushManager.getSubscription().toDart;
  } catch (_) {
    return null;
  }
}

Future<String?> pushEndpoint() async => (await _current())?.endpoint;

Future<void> pushUnsubscribe() async {
  try {
    await (await _current())?.unsubscribe().toDart;
  } catch (_) {}
}

void Function() watchWorkerMessages(void Function(Map<String, Object?> data) listener) {
  if (!_hasWorker) return () {};
  final handler = ((web.MessageEvent event) {
    final data = event.data.dartify();
    if (data is Map) listener(data.cast<String, Object?>());
  }).toJS;
  final container = web.window.navigator.serviceWorker;
  container.addEventListener('message', handler);
  return () => container.removeEventListener('message', handler);
}

/// 元素的簡短樣子：標籤、aria-label、第一個 class；不讀內容（網頁端 focusTrace.ts 的 describe）。
String _describe(web.EventTarget? target) {
  if (target == null) return 'null';
  if (!target.isA<web.Element>()) return target.isA<web.Window>() ? 'window' : 'document';
  final element = target as web.Element;
  final label = element.getAttribute('aria-label');
  final name = element.classList.length > 0 ? element.classList.item(0) : null;
  return '${element.tagName.toLowerCase()}${label != null ? '[$label]' : ''}${name != null ? '.$name' : ''}';
}

void Function() watchPageEvents({
  required void Function(String event, String? detail) mark,
  required void Function() touched,
  required void Function(int count) fingers,
}) {
  final removers = <void Function()>[];
  void on(web.EventTarget target, String type, void Function(web.Event event) handle) {
    final handler = handle.toJS;
    final options = web.AddEventListenerOptions(capture: true, passive: true);
    target.addEventListener(type, handler, options);
    removers.add(() => target.removeEventListener(type, handler, web.EventListenerOptions(capture: true)));
  }

  final document = web.document;
  final window = web.window;
  on(document, 'touchstart', (event) {
    touched();
    mark('touchstart', _describe(event.target));
    fingers((event as web.TouchEvent).touches.length);
  });
  on(document, 'pointerdown', (event) {
    touched();
    mark('pointerdown', _describe(event.target));
  });
  // 手指放開、系統接手觸控（pointercancel：長按變成選字）、開始選字、長按選單：只記下來，不算碰了頁面。
  for (final type in ['touchend', 'touchcancel']) {
    on(document, type, (event) {
      mark(type, _describe(event.target));
      fingers((event as web.TouchEvent).touches.length);
    });
  }
  for (final type in ['pointercancel', 'selectstart', 'contextmenu']) {
    on(document, type, (event) => mark(type, _describe(event.target)));
  }
  on(document, 'focusin', (event) => mark('focusin', _describe(event.target)));
  on(document, 'focusout', (event) {
    final related = (event as web.FocusEvent).relatedTarget;
    mark(
      'focusout',
      '${_describe(event.target)} → ${_describe(related)}${document.hasFocus() ? '' : ' (page lost focus)'}',
    );
  });
  // 輸入框（Flutter 的文字輸入是頁面上隱藏的 textarea 或 input）記游標位置，另外記整頁捲了多少（鍵盤開著時 iOS 會捲）。
  on(document, 'selectionchange', (_) {
    final active = document.activeElement;
    var caret = '';
    try {
      if (active != null && active.isA<web.HTMLTextAreaElement>()) {
        caret = ' @${(active as web.HTMLTextAreaElement).selectionStart}';
      } else if (active != null && active.isA<web.HTMLInputElement>()) {
        caret = ' @${(active as web.HTMLInputElement).selectionStart}';
      }
    } catch (_) {
      // 沒有游標的欄位（勾選框這類）。
    }
    mark('selection', '${_describe(active)}$caret y${window.scrollY.round()}');
  });
  // 輸入的種類（不記內容）：打字、刪除、輸入法、換行…
  on(document, 'beforeinput', (event) => mark('input', (event as web.InputEvent).inputType));
  final viewport = window.visualViewport;
  String view() => viewport == null
      ? ''
      : '${viewport.height.round()}h ${viewport.offsetTop.round()}top ${viewport.pageTop.round()}page';
  if (viewport != null) {
    on(viewport, 'resize', (_) => mark('vv-resize', view()));
    on(viewport, 'scroll', (_) => mark('vv-scroll', view()));
  }
  on(window, 'resize', (_) => mark('resize', '${window.innerHeight}'));
  on(window, 'blur', (_) => mark('window-blur', null));
  on(window, 'focus', (_) => mark('window-focus', null));
  on(document, 'visibilitychange', (_) => mark('visibility', document.visibilityState));
  return () {
    for (final remove in removers) {
      remove();
    }
  };
}

final _contextMenuGuards = <bool Function(double clientX, double clientY)>{};
JSFunction? _contextMenuHandler;

/// 網頁版在指定畫面範圍內攔截瀏覽器系統右鍵選單（`contextmenu`），改顯示自訂選單；回傳解除登記的函式。
void Function() suppressBrowserContextMenu(bool Function(double clientX, double clientY) hitTest) {
  _contextMenuGuards.add(hitTest);
  if (_contextMenuHandler == null) {
    final handler = ((web.Event event) {
      if (!event.isA<web.MouseEvent>()) return;
      final mouse = event as web.MouseEvent;
      final x = mouse.clientX.toDouble();
      final y = mouse.clientY.toDouble();
      for (final guard in _contextMenuGuards.toList()) {
        if (guard(x, y)) {
          event.preventDefault();
          return;
        }
      }
    }).toJS;
    _contextMenuHandler = handler;
    web.document.addEventListener('contextmenu', handler, web.AddEventListenerOptions(capture: true));
  }
  return () {
    _contextMenuGuards.remove(hitTest);
    final handler = _contextMenuHandler;
    if (_contextMenuGuards.isEmpty && handler != null) {
      _contextMenuHandler = null;
      web.document.removeEventListener('contextmenu', handler, web.EventListenerOptions(capture: true));
    }
  };
}
