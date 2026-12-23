// 原生版（iOS、macOS、Android、測試）：dart:io 的 WebSocket、App 資料夾裡的檔案、系統的剪貼簿。
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute, visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:image/image.dart' as img;
import 'package:pasteboard/pasteboard.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../logic/proxy.dart';
import 'clipboard.dart';
import 'socket.dart';

const isWebApp = false;
const restoresBrowserTab = false;

/// 依平台組出後端記在「设备与登录」裡的 User-Agent（iOS 寫 iPhone、macOS 寫 Macintosh、Windows 寫 Windows、
/// Android 寫 Android，對齊 describeAgent 的關鍵字）。
@visibleForTesting
String nativeUserAgentFor(String operatingSystem) => switch (operatingSystem) {
  'ios' => 'Tap-Code-App/0.1.0 (iPhone)',
  'macos' => 'Tap-Code-App/0.1.0 (Macintosh)',
  'windows' => 'Tap-Code-App/0.1.0 (Windows)',
  'android' => 'Tap-Code-App/0.1.0 (Android)',
  _ => 'Tap-Code-App/0.1.0 ($operatingSystem)',
};

/// 後端記在「设备与登录」裡的 User-Agent（網頁端照它認出 iPhone、Mac、Windows）。
String? get clientUserAgent => _userAgent;
final _userAgent = nativeUserAgentFor(Platform.operatingSystem);

/// 連不上這類的錯誤（http 套件沒包成 ClientException 的）：TLS 握手失敗、socket 錯誤。
bool isUnreachable(Object error) => error is SocketException || error is HandshakeException;

/// 觸控為主的裝置（網頁端的 `(pointer: coarse)`）：手機、平板。介面大小照觸控的寫，電腦上放大（ui/ui_scale.dart）。
bool get coarsePointer => Platform.isIOS || Platform.isAndroid;

/// 網頁版照瀏覽器認出的裝置種類；原生版照手機或電腦寫（見 pairing.dart 的 deviceName）。
String? get browserDevice => null;

/// 網頁版用來預設網址；原生版沒有。
String? get pageOrigin => null;

/// 網頁版用來計算同源執行內核 API 的部署子路徑；原生版沒有。
Uri? get pageUri => null;

/// 網頁版被相機打開時網址 # 後面的部分（`/pair/<配對碼>`）；原生版沒有。
String? get pageFragment => null;

/// 網頁版配對完、取消後拿掉網址的 #；原生版沒有網址。
void clearPageFragment() {}

/// 能用相機掃二維碼（mobile_scanner：iOS、macOS、Android）；測試跑在 Linux 上沒有。
bool get cameraScan => Platform.isIOS || Platform.isMacOS || Platform.isAndroid;

/// 原生端共用的 [HttpClient]：本機、區域網、Tailscale 與 `NO_PROXY` 一律直連，其餘網址照環境代理連線。
HttpClient createNativeHttpClient({Duration? connectionTimeout}) {
  final client = HttpClient()..findProxy = (uri) => resolveProxyForUri(uri, Platform.environment);
  if (connectionTimeout != null) client.connectionTimeout = connectionTimeout;
  return client;
}

/// 供 `package:http` 使用的 [http.Client]；若測試以 [http.runWithClient] 指定替身則優先沿用。
http.Client createHttpClient() {
  final client = http.Client();
  if (client is! IOClient) return client;
  client.close();
  return IOClient(createNativeHttpClient());
}

Future<TapSocket> connectSocket(String url, Duration timeout, {Map<String, String>? headers}) async {
  final client = createNativeHttpClient(connectionTimeout: timeout);
  var expired = false;
  final connected = Completer<WebSocket>();
  final caller = Zone.current;
  var failed = false;
  // SDK 的拒絕握手分支另行 detachSocket；該清理失敗可能逸出原 Future，統一轉回連線失敗。
  runZonedGuarded(
    () {
      WebSocket.connect(url, headers: {'User-Agent': _userAgent, ...?headers}, customClient: client).then(
        (socket) {
          if (!connected.isCompleted) connected.complete(socket);
        },
        onError: (Object error, StackTrace stack) {
          failed = true;
          if (!connected.isCompleted) connected.completeError(error, stack);
        },
      );
    },
    (Object error, StackTrace stack) {
      if (connected.isCompleted && !failed) {
        caller.handleUncaughtError(error, stack);
        return;
      }
      failed = true;
      client.close(force: true);
      if (!connected.isCompleted) connected.completeError(error, stack);
    },
  );
  final opening = connected.future;
  // Future.timeout 不會取消握手；逾時必須關閉專用 HttpClient，並收掉恰好同時完成的升級連線。
  unawaited(
    SocketClosures.track(
      opening.then((socket) async {
        if (expired) await _NativeSocket(socket).close();
      }),
    ),
  );
  try {
    final socket = await opening.timeout(
      timeout,
      onTimeout: () {
        expired = true;
        client.close(force: true);
        throw TimeoutException('websocket', timeout);
      },
    );
    return _NativeSocket(socket);
  } finally {
    client.close();
  }
}

class _NativeSocket implements TapSocket {
  _NativeSocket(this._socket) {
    _socket.listen(
      (dynamic value) {
        if (value != null) _messages.add(value as Object);
      },
      onError: _messages.addError,
      onDone: () {
        _closed.complete();
        unawaited(_messages.close());
      },
    );
  }

  final WebSocket _socket;
  final _messages = StreamController<Object>();
  final _closed = Completer<void>();

  @override
  Stream<Object> get messages => _messages.stream;

  @override
  void add(Object data) => _socket.add(data is String ? data : asBytes(data as List<int>));

  Future<void>? _closing;

  @override
  Future<void> close() => _closing ??= SocketClosures.track(_close());

  Future<void> _close() async {
    await _socket.close();
    // Dart 的讀取端最多等五秒後強制關閉。必須等 onDone，不能只等送出 close 框便連下一台。
    await _closed.future;
  }
}

/// 會話串流的壓縮（見 [Inflater]）：dart:io 的 raw deflate，餵進去的一段 sync flush 過的資料當下就解得完。
Inflater? createInflater() => _NativeInflater();

void closeInflater(Inflater inflater) {
  if (inflater is _NativeInflater) {
    inflater.close();
    return;
  }
  try {
    (inflater as dynamic).close();
  } on NoSuchMethodError {
    // 測試替身未實作 close 時略過。
  }
}

class _NativeInflater implements Inflater {
  _NativeInflater() {
    _decoder = ZLibDecoder(raw: true).startChunkedConversion(_out);
  }

  final _out = _Collect();
  late final ByteConversionSink _decoder;
  var _closed = false;

  @override
  Object inflate(Uint8List frame) {
    if (_closed) throw const FormatException('压缩串流已关闭');
    if (frame.length < 6) throw const FormatException('压缩的消息不完整');
    final kind = frame[1];
    final length = ByteData.sublistView(frame, 2, 6).getUint32(0);
    _decoder.add(Uint8List.sublistView(frame, 6));
    final data = _out.take(length);
    return kind == 0 ? utf8.decode(data) : data;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    try {
      _decoder.close();
    } catch (_) {}
    _out.clear();
  }
}

/// 解開的位元組先收著，一則一則拿走。
class _Collect implements Sink<List<int>> {
  final _chunks = <Uint8List>[];
  var _length = 0;

  @override
  void add(List<int> data) {
    if (data.isEmpty) return;
    _chunks.add(asBytes(data));
    _length += data.length;
  }

  Uint8List take(int length) {
    if (_length < length) throw const FormatException('压缩串流中断');
    final out = Uint8List(length);
    var filled = 0;
    while (filled < length) {
      final head = _chunks.first;
      final need = length - filled;
      if (head.length <= need) {
        out.setRange(filled, filled + head.length, head);
        filled += head.length;
        _chunks.removeAt(0);
      } else {
        out.setRange(filled, length, head);
        _chunks[0] = Uint8List.sublistView(head, need);
        filled = length;
      }
    }
    _length -= length;
    return out;
  }

  void clear() {
    _chunks.clear();
    _length = 0;
  }

  @override
  void close() {}
}

Future<LocalFile> openLocal(String name) async {
  final folder = await getApplicationSupportDirectory();
  return _NativeFile(File('${folder.path}/$name'));
}

/// 存放憑據的本機檔案（鑰匙圈用不了時的登入資料、進行中的配對與用戶端開發版的訪問權杖，見 state/servers.dart 的
/// KeychainStore）：macOS、Linux 上權限設為 0600，只有目前的系統使用者讀得到；舊版留下的檔案打開時一併改過來。
/// 其他平台的 App 資料夾本來就只有 App 自己讀得到。
Future<LocalFile> openPrivateLocal(String name) async {
  final folder = await getApplicationSupportDirectory();
  return privateFileAt(File('${folder.path}/$name'));
}

@visibleForTesting
LocalFile privateFileAt(File file) {
  final ownerOnly = Platform.isMacOS || Platform.isLinux;
  if (ownerOnly && file.existsSync()) _restrictToOwner(file.path);
  return _NativeFile(file, ownerOnly: ownerOnly);
}

/// 把 [path] 的權限設為只有擁有者能讀寫（0600）。拿不到 libc 的 chmod 時傳回 false，不擋讀寫。
bool _restrictToOwner(String path) {
  final libc = _Libc.instance;
  if (libc == null) return false;
  final bytes = utf8.encode(path);
  final buffer = libc.calloc(bytes.length + 1, 1).cast<ffi.Uint8>();
  if (buffer == ffi.nullptr) return false;
  try {
    buffer.asTypedList(bytes.length).setAll(0, bytes);
    return libc.chmod(buffer, 0x180) == 0;
  } finally {
    libc.free(buffer.cast());
  }
}

typedef _CallocNative = ffi.Pointer<ffi.Void> Function(ffi.Size, ffi.Size);
typedef _CallocDart = ffi.Pointer<ffi.Void> Function(int, int);
typedef _FreeNative = ffi.Void Function(ffi.Pointer<ffi.Void>);
typedef _FreeDart = void Function(ffi.Pointer<ffi.Void>);
// mode_t 在 macOS 是 16 位元、Linux 是 32 位元。
typedef _ChmodMacNative = ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Uint16);
typedef _ChmodLinuxNative = ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Uint32);
typedef _ChmodDart = int Function(ffi.Pointer<ffi.Uint8>, int);

class _Libc {
  _Libc._(this.calloc, this.free, this.chmod);

  final _CallocDart calloc;
  final _FreeDart free;
  final _ChmodDart chmod;

  static _Libc? _instance;
  static var _loaded = false;

  static _Libc? get instance {
    if (_loaded) return _instance;
    _loaded = true;
    try {
      final lib = ffi.DynamicLibrary.process();
      _instance = _Libc._(
        lib.lookupFunction<_CallocNative, _CallocDart>('calloc'),
        lib.lookupFunction<_FreeNative, _FreeDart>('free'),
        Platform.isMacOS
            ? lib.lookupFunction<_ChmodMacNative, _ChmodDart>('chmod')
            : lib.lookupFunction<_ChmodLinuxNative, _ChmodDart>('chmod'),
      );
    } catch (_) {
      _instance = null;
    }
    return _instance;
  }
}

/// 只在這一次執行裡記著的小檔案（網頁版是這個分頁的 sessionStorage）：原生版沒有分頁，App 結束就沒了。
Future<LocalFile> openSession(String name) async => _sessionFiles.putIfAbsent(name, _MemoryFile.new);

final _sessionFiles = <String, LocalFile>{};

class _MemoryFile implements LocalFile {
  String? _text;

  @override
  String? read() => _text;

  @override
  void write(String text) => _text = text;
}

/// 快取資料夾裡的一個二進位檔（主題的圖檔，見 state/theme_images.dart）；沒有、讀不到是 null。
Future<Uint8List?> readCacheFile(String name) async {
  try {
    final file = File('${(await getApplicationCacheDirectory()).path}/$name');
    return await file.exists() ? await file.readAsBytes() : null;
  } catch (_) {
    return null;
  }
}

/// 存進快取資料夾（存不進去就算了，下次再向伺服器讀）。
Future<void> writeCacheFile(String name, Uint8List bytes) async {
  try {
    final file = File('${(await getApplicationCacheDirectory()).path}/$name');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
  } catch (_) {
    // 存不進去：下次再讀。
  }
}

class _NativeFile implements LocalFile {
  _NativeFile(this._file, {this.ownerOnly = false});

  final File _file;

  /// 存放憑據的檔案（[openPrivateLocal]）：寫入內容之前先把權限設為 0600。
  final bool ownerOnly;

  @override
  String? read() {
    try {
      return _file.existsSync() ? _file.readAsStringSync() : null;
    } on FileSystemException {
      return null;
    }
  }

  @override
  void write(String text) {
    try {
      _file.parent.createSync(recursive: true);
      if (ownerOnly) {
        // 先建空檔、改好權限再寫入內容，內容不會有一刻是別的使用者讀得到的。
        if (!_file.existsSync()) _file.createSync();
        _restrictToOwner(_file.path);
      }
      _file.writeAsStringSync(text);
    } on FileSystemException {
      // 存不進去：下次改動再寫。
    }
  }
}

String _safePngName(String name) {
  final cleaned = name.trim().replaceAll(RegExp(r'[/\\\x00]+'), '_');
  if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') return 'image.png';
  return cleaned.toLowerCase().endsWith('.png') ? cleaned : '$cleaned.png';
}

/// 圖片（PNG）放進系統的剪貼簿（「复制为图片」）：iOS 是 UIPasteboard、macOS 是 NSPasteboard（pasteboard 套件）。
/// 其他原生平台不支援直接寫入系統圖片剪貼簿，Android 優先呼叫系統分享面板，其餘平台安全寫入暫存檔並回傳 [ImageCopy.saved]，
/// 不直接拋出 [UnsupportedError]，交由上層提示改用分享或保存。[name] 為匯出／分享時的建議檔名。
Future<ImageCopy> copyPng(Future<Uint8List> png, String name) async {
  final bytes = await png;
  if (Platform.isIOS || Platform.isMacOS) {
    await Pasteboard.writeImage(bytes);
    return ImageCopy.copied;
  }
  final safeName = _safePngName(name);
  if (Platform.isAndroid) {
    try {
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile.fromData(bytes, name: safeName, mimeType: 'image/png')],
          fileNameOverrides: [safeName],
        ),
      );
      return ImageCopy.saved;
    } catch (_) {
      // 系統分享面板不可用時，安全回落至寫入暫存目錄。
    }
  }
  try {
    final file = File('${Directory.systemTemp.path}${Platform.pathSeparator}$safeName');
    await file.writeAsBytes(bytes, flush: true);
  } on FileSystemException {
    // 暫存目錄不可寫時不中斷流程，仍回傳 saved 交由上層引導分享或下載。
  }
  return ImageCopy.saved;
}

/// RGBA 的像素存成 JPEG（品質 92，網頁端 canvas.toBlob 的 0.92）：圖片標注存回照片用（照片存成 PNG 會大好幾倍，可能超過
/// 上傳的 25 MB 上限）。Flutter 只會編 PNG，這裡用純 Dart 的 image 套件在另一個 isolate 編，不卡畫面。
Future<Uint8List?> encodeJpeg(Uint8List rgba, int width, int height) =>
    compute(_jpeg, (rgba: rgba, width: width, height: height));

Uint8List _jpeg(({Uint8List rgba, int width, int height}) input) {
  final rgba = input.rgba;
  final whole = rgba.offsetInBytes == 0 && rgba.lengthInBytes == rgba.buffer.lengthInBytes;
  final image = img.Image.fromBytes(
    width: input.width,
    height: input.height,
    bytes: (whole ? rgba : Uint8List.fromList(rgba)).buffer,
    numChannels: 4,
    order: img.ChannelOrder.rgba,
  );
  return img.encodeJpg(image, quality: 92);
}

/// 原生由平台回報畫格，沒有瀏覽器動畫回呼。
Stream<double?> browserFrameRate() => const Stream.empty();

/// WebSocket 握手被拒絕時伺服器回的 HTTP 狀態碼（401、403、404…）；其他錯誤是 null。
int? socketHandshakeStatus(Object error) => error is WebSocketException ? error.httpStatusCode : null;

/// 讀本機的一個小文字檔（最多 [maxBytes] 位元組）；不存在、讀不了或太大時是 null。
Future<String?> readSmallLocalTextFile(String path, {int maxBytes = 4096}) async {
  try {
    final file = File(path);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file || stat.size > maxBytes) return null;
    return await file.readAsString();
  } catch (_) {
    return null;
  }
}

/// 測試覆寫隨桌面客戶端打包的網頁端目錄（空字串代表強制無目錄；null 代表按真實平台路徑推算）。
@visibleForTesting
String? debugBundledWebDirectory;

/// 解析隨 macOS／Windows 桌面客戶端附帶的 `web-bundle` 目錄（內部須存在 `app-web/index.html`）；不存在或其他平台回傳 null。
String? resolveBundledWebDirectory() {
  final override = debugBundledWebDirectory;
  if (override != null) return override.isEmpty ? null : override;
  try {
    if (Platform.isMacOS) {
      final exeDir = File(Platform.resolvedExecutable).parent;
      final bundle = Directory('${exeDir.parent.path}/Resources/web-bundle');
      if (File('${bundle.path}/app-web/index.html').existsSync()) {
        return bundle.path;
      }
    } else if (Platform.isWindows) {
      final exeDir = File(Platform.resolvedExecutable).parent;
      final sep = Platform.pathSeparator;
      final bundle = Directory('${exeDir.path}${sep}data${sep}web-bundle');
      if (File('${bundle.path}${sep}app-web${sep}index.html').existsSync()) {
        return bundle.path;
      }
    }
  } on FileSystemException {
    return null;
  } catch (_) {
    return null;
  }
  return null;
}
