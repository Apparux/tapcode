// 網頁版（後端在 3002 給的頁面）：瀏覽器的 WebSocket、localStorage、剪貼簿。
import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:web/web.dart' as web;

import '../logic/raw_inflate.dart';
import 'clipboard.dart';
import 'socket.dart';

const isWebApp = true;

// 新分頁可能從開啟它的分頁複製 sessionStorage。只有重新整理或歷史導覽才重用舊分頁的身分。
bool get restoresBrowserTab {
  final entries = web.window.performance.getEntriesByType('navigation').toDart;
  if (entries.isEmpty) return false;
  return switch ((entries.first as web.PerformanceNavigationTiming).type) {
    'reload' || 'back_forward' => true,
    _ => false,
  };
}

/// 瀏覽器不讓頁面改 User-Agent（後端照瀏覽器自己的認）。
const String? clientUserAgent = null;

/// 瀏覽器的 fetch 失敗都包成 ClientException，沒有別的種類。
bool isUnreachable(Object error) => false;

/// 觸控為主的裝置（跟 React 網頁端同一個判斷：`(pointer: coarse)`）。
bool get coarsePointer => web.window.matchMedia('(pointer: coarse)').matches;

/// 照 User-Agent 認出的裝置種類（「设备与登录」裡的名稱用它，跟 React 網頁端的 defaultDeviceName 一樣）。
String? get browserDevice {
  final agent = web.window.navigator.userAgent;
  if (agent.contains('iPhone')) return 'iPhone';
  // iPad 的 Safari 預設送出 Mac 的 User-Agent：用觸控點數分辨。
  if (agent.contains('iPad') || (agent.contains('Macintosh') && web.window.navigator.maxTouchPoints > 1)) return 'iPad';
  if (agent.contains('Android')) return 'Android';
  if (agent.contains('Macintosh')) return 'Mac';
  if (agent.contains('Windows')) return 'Windows';
  if (agent.contains('Linux')) return 'Linux';
  return '浏览器';
}

/// 頁面所在的後端（同一個來源提供接口）。
String? get pageOrigin => web.window.location.origin;

/// 啟動頁面的完整網址（供同源執行內核管理計算部署子路徑）。
Uri? get pageUri => Uri.tryParse(web.window.location.href);

/// 網址 # 後面的部分（手機相機打開「扫码登录新设备」的二維碼時是 `/pair/<配對碼>`）；沒有時是 null。
String? get pageFragment {
  final hash = web.window.location.hash;
  return hash.startsWith('#') ? hash.substring(1) : null;
}

/// 配對完、取消後拿掉網址的 #（網頁端 Login.tsx 的 history.replaceState），重新整理時不再配對一次。
void clearPageFragment() {
  final location = web.window.location;
  if (location.hash.isEmpty) return;
  web.window.history.replaceState(null, '', '${location.pathname}${location.search}');
}

/// 網頁版不提供掃碼（跟 React 網頁端一樣：手機用系統相機打開二維碼的網址），只輸入配對碼。
const cameraScan = false;

/// 網頁版交由瀏覽器自身的網路層與代理設定處理。
http.Client createHttpClient() => http.Client();

/// 會話與事件串流的同步壓縮解碼器：與執行內核共用單連線 32 KiB 滑動字典（0x5A sync-flush 訊框）。
Inflater? createInflater() => RawDeflateInflater();

void closeInflater(Inflater inflater) {
  try {
    (inflater as dynamic).close();
  } on NoSuchMethodError {
    // 測試替身未實作 close 時略過。
  }
}

Future<TapSocket> connectSocket(String url, Duration timeout, {Map<String, String>? headers}) {
  final socket = web.WebSocket(url)..binaryType = 'arraybuffer';
  final opened = Completer<TapSocket>();
  final wrapper = _WebSocket(socket);
  wrapper.onOpen = () {
    if (!opened.isCompleted) opened.complete(wrapper);
  };
  wrapper.onFail = () {
    if (!opened.isCompleted) opened.completeError(StateError('websocket closed'));
  };
  return opened.future.timeout(
    timeout,
    onTimeout: () {
      socket.close();
      throw TimeoutException('websocket', timeout);
    },
  );
}

class _WebSocket implements TapSocket {
  _WebSocket(this._socket) {
    _socket.onopen = ((web.Event _) => onOpen?.call()).toJS;
    _socket.onmessage = ((web.MessageEvent event) {
      final data = event.data;
      if (data.isA<JSString>()) {
        _messages.add((data as JSString).toDart);
      } else if (data.isA<JSArrayBuffer>()) {
        _messages.add((data as JSArrayBuffer).toDart.asUint8List());
      }
    }).toJS;
    _socket.onerror = ((web.Event _) => _finish()).toJS;
    _socket.onclose = ((web.CloseEvent _) => _finish()).toJS;
  }

  final web.WebSocket _socket;
  final _messages = StreamController<Object>();
  void Function()? onOpen;
  void Function()? onFail;

  void _finish() {
    onFail?.call();
    if (!_messages.isClosed) _messages.close();
  }

  @override
  Stream<Object> get messages => _messages.stream;

  @override
  void add(Object data) {
    if (_socket.readyState != web.WebSocket.OPEN) return;
    if (data is String) {
      _socket.send(data.toJS);
    } else {
      _socket.send(asBytes(data as List<int>).toJS);
    }
  }

  @override
  Future<void> close() async {
    _socket.close();
    _finish();
  }
}

Future<LocalFile> openLocal(String name) async => _WebFile('tap-code.app.$name');

/// 網頁版沒有檔案權限：跟 [openLocal] 一樣存在這個網站的 localStorage。
Future<LocalFile> openPrivateLocal(String name) => openLocal(name);

/// 這個分頁的 sessionStorage 裡的一項：重新整理後還在，關掉分頁就沒了（網頁端存配對進度的地方，pairing.ts）。
Future<LocalFile> openSession(String name) async => _WebFile('tap-code.app.$name', session: true);

/// 網頁版不另外存：主題的圖檔帶著雜湊（`?v=`），瀏覽器自己的快取會留著（見 state/theme_images.dart）。
Future<Uint8List?> readCacheFile(String name) async => null;

Future<void> writeCacheFile(String name, Uint8List bytes) async {}

class _WebFile implements LocalFile {
  _WebFile(this._key, {this.session = false});

  final String _key;

  /// 存在 sessionStorage（不是 localStorage）。
  final bool session;

  web.Storage get _storage => session ? web.window.sessionStorage : web.window.localStorage;

  @override
  String? read() {
    try {
      return _storage.getItem(_key);
    } catch (_) {
      return null;
    }
  }

  @override
  void write(String text) {
    try {
      _storage.setItem(_key, text);
    } catch (_) {
      // 無痕模式或空間滿了：下次改動再寫。
    }
  }
}

/// 圖片（PNG）放進剪貼簿（「复制为图片」，web/src/chatImage.ts 的 copyImage）。Safari 要在點擊的當下呼叫
/// clipboard.write（圖片還在畫，先給一個 Promise），所以這裡同步開始，呼叫前不能先 await。不支援、被拒絕時改成下載
/// （手機上是打開預覽，可以存到照片或分享）。
Future<ImageCopy> copyPng(Future<Uint8List> png, String name) {
  final blob = png.then((bytes) => web.Blob([bytes.toJS].toJS, web.BlobPropertyBag(type: 'image/png')));
  Future<ImageCopy> save() async {
    _download(await blob, name);
    return ImageCopy.saved;
  }

  final navigator = web.window.navigator;
  if (!web.window.isSecureContext || !globalContext.has('ClipboardItem') || !(navigator as JSObject).has('clipboard')) {
    return save();
  }
  Future<ImageCopy> write(JSAny data) => navigator.clipboard
      .write([web.ClipboardItem(JSObject()..setProperty('image/png'.toJS, data))].toJS)
      .toDart
      .then((_) => ImageCopy.copied, onError: (Object _) => save());
  try {
    return write(blob.toJS);
  } catch (_) {
    // 舊的瀏覽器只收已經畫好的 Blob。
    return blob.then(write);
  }
}

/// 下載成檔案：一個暫時的連結，一分鐘後收回網址。
void _download(web.Blob blob, String name) {
  final url = web.URL.createObjectURL(blob);
  final link = web.HTMLAnchorElement()
    ..href = url
    ..download = name;
  web.document.body?.append(link);
  link.click();
  link.remove();
  Timer(const Duration(minutes: 1), () => web.URL.revokeObjectURL(url));
}

/// RGBA 的像素存成 JPEG（圖片標注存回照片用）：交給瀏覽器的 canvas（toBlob，品質 0.92，跟網頁端一樣），比在頁面裡用
/// Dart 編快得多。瀏覽器不肯時是 null。
Future<Uint8List?> encodeJpeg(Uint8List rgba, int width, int height) async {
  final canvas = web.HTMLCanvasElement()
    ..width = width
    ..height = height;
  final context = canvas.getContext('2d');
  if (context == null) return null;
  final pixels = Uint8ClampedList.view(rgba.buffer, rgba.offsetInBytes, rgba.lengthInBytes);
  (context as web.CanvasRenderingContext2D).putImageData(web.ImageData(pixels.toJS, width, height.toJS), 0, 0);
  final done = Completer<web.Blob?>();
  canvas.toBlob(((web.Blob? blob) => done.complete(blob)).toJS, 'image/jpeg', 0.92.toJS);
  final blob = await done.future;
  if (blob == null) return null;
  return (await blob.arrayBuffer().toDart).toDart.asUint8List();
}

/// 持續量測前景頁面的動畫回呼頻率，供效能面板區分瀏覽器節流與 Flutter 渲染耗時。
Stream<double?> browserFrameRate() => _browserFrameRate();

/// 瀏覽器拿不到 WebSocket 握手的狀態碼。
int? socketHandshakeStatus(Object error) => null;

/// 網頁版讀不了本機檔案。
Future<String?> readSmallLocalTextFile(String path, {int maxBytes = 4096}) async => null;

String? get debugBundledWebDirectory => null;
set debugBundledWebDirectory(String? _) {}

/// 網頁版不附帶桌面本機 `web-bundle`。
String? resolveBundledWebDirectory() => null;

Stream<double?> _browserFrameRate() {
  late StreamController<double?> controller;
  int? handle;
  double? started;
  var count = 0;
  late final JSFunction frame;
  late final JSFunction visibility;
  void reset() {
    started = null;
    count = 0;
  }

  frame = ((JSNumber timestamp) {
    handle = null;
    if (controller.isClosed || web.document.hidden) return;
    final now = timestamp.toDartDouble;
    final first = started;
    if (first == null) {
      started = now;
    } else {
      count++;
      if (now - first >= 1000) {
        controller.add(count * 1000 / (now - first));
        started = now;
        count = 0;
      }
    }
    handle = web.window.requestAnimationFrame(frame);
  }).toJS;
  visibility = ((web.Event _) {
    if (handle case final pending?) web.window.cancelAnimationFrame(pending);
    handle = null;
    reset();
    if (web.document.hidden) {
      controller.add(null);
    } else {
      handle = web.window.requestAnimationFrame(frame);
    }
  }).toJS;
  controller = StreamController<double?>(
    onListen: () {
      web.document.addEventListener('visibilitychange', visibility);
      if (!web.document.hidden) handle = web.window.requestAnimationFrame(frame);
    },
    onCancel: () {
      if (handle case final pending?) web.window.cancelAnimationFrame(pending);
      web.document.removeEventListener('visibilitychange', visibility);
    },
  );
  return controller.stream;
}
