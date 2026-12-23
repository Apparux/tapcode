// 每台伺服器的連線層（含各類 transport.* 結構化錯誤）：Api 的請求、事件連線、會話串流
// （含背景補齊完整回放的第二條）、檔案下載、預覽與 macOS 的通知串流都經這裡連到那台。
// - 預設實作（[ServerTransport.standard]）就是原本的做法：全部伺服器共用一個 http.Client，WebSocket 照 platform/ 的
//   connectSocket（原生 dart:io、網頁版瀏覽器的接口，條件匯入見 platform/platform.dart）。手動網址與網頁版都走它，行為不變。
// - 原生橋接（[BridgeTransport]）：之後內建 tailnet、局域網 TLS 釘選的連線由原生端撥出，Dart 只經
//   transport.request／wsOpen／wsWrite／cancel／close 收發（[TransportBridge]）。只連綁定的那一台（scheme、主機、埠號都相同），
//   跨 origin 的請求與轉址一律拒絕，什麼都不送；請求不重送，逾時、取消、關閉之後交給呼叫的一方決定（鍵入、POST 都不會送兩次）。
//   上傳照 [BridgeTransport.chunk] 分塊、寫完一塊才給下一塊；下載照原生端給的分塊交出。
// - [transportFor] 照「已核對的路徑」（[TransportRoute]）選，不只看網址：手動網址走預設實作；附近、tailnet 配對完成後由原生
//   橋接給的 route handle 走 [BridgeTransport]，配對與之後的每條連線都經那條路徑（局域網綁定 pin 由原生端核對）。原生端不支援
//   時回一個每個操作都失敗、不連網的連線層（錯誤代碼 unsupported），不退回用網址直連，也不在選擇的當下丟出（工作區的 getter、
//   通知、撤銷憑據都只是照錯誤處理）。橋接路徑綁定原生端核發時回報的 origin：網址的 origin 不符同樣回失敗的連線層（cross_origin）。
//   這個檔不依賴 state/：伺服器紀錄的路徑由呼叫的一方轉成 [TransportRoute]。
// - 錯誤帶第 6 節的代碼（[TransportError.code]）：unsupported、pin_mismatch 這類立即阻擋的不重試（[TransportError.blocking]），
//   Api 保留代碼與文案（api.dart 的 ApiError.transport）。
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;

import '../platform/connect_bridge.dart' show ConnectCapabilities, connectBridge, hasCustomConnectBridge;
import '../platform/platform.dart';

/// 連到一台伺服器的方式。
abstract class ServerTransport {
  /// 預設實作：手動網址、網頁版、經本機轉過去的其他伺服器都用它。
  static final ServerTransport standard = _StandardTransport();

  /// 送出一個請求，回應的內容照收到的分塊交出。[deadline] 是到收完內容最多等多久：橋接照它取消；預設實作不用它（逾時照舊
  /// 由呼叫的一方計，見 api.dart）。
  Future<http.StreamedResponse> send(http.BaseRequest request, {Duration? deadline});

  /// 一條自己的 client（下載、預覽、通知串流）：close 時取消它還沒完成的請求。
  http.Client client();

  /// 開一條 WebSocket（[url] 是 ws:// 或 wss://）；[timeout] 內沒接上丟出 [TimeoutException]。
  Future<TapSocket> socket(String url, Duration timeout);

  /// 不再用這一台的連線層（伺服器移除、換路徑、工作區收掉）：還沒完成的請求取消、WebSocket 關掉。預設實作是共用的，不關。
  Future<void> close();
}

/// 連到一台伺服器走哪一條已核對的路徑。
sealed class TransportRoute {
  const TransportRoute();

  /// 手動網址（原本的做法）：照 address 走預設實作。
  static const manual = ManualRoute();
}

/// 手動網址、網頁版、SSH 轉發、反向代理：照 address 直連（預設實作）。
final class ManualRoute extends TransportRoute {
  const ManualRoute();

  @override
  bool operator ==(Object other) => other is ManualRoute;

  @override
  int get hashCode => (ManualRoute).hashCode;
}

/// 經原生橋接的哪一種路徑。
enum BridgeRouteKind { nearby, tailnet }

/// 原生橋接核對過的一條路徑：[handle] 是原生端給的不透明識別（Dart 不解讀，連線時原樣交回），[kind] 是附近或 tailnet，
/// [origin] 是原生端核發 handle 時回報它綁定的那一台（`https://主機:埠號`，不含秘密）。handle 只能用在這個 origin：
/// [transportFor] 比對網址，原生端也拒絕 origin 不符的請求（見 [TransportBridge]）。
final class BridgeRoute extends TransportRoute {
  const BridgeRoute({required this.kind, required this.handle, required this.origin});

  final BridgeRouteKind kind;
  final String handle;
  final String origin;

  /// [address] 的 origin（scheme、主機、埠號）是不是這條路徑綁定的那一台。
  bool binds(String address) {
    final Uri bound;
    final Uri target;
    try {
      bound = Uri.parse(origin);
      target = Uri.parse(address);
    } on FormatException {
      return false;
    }
    if (bound.host.isEmpty || target.host.isEmpty) return false;
    return bound.scheme == target.scheme && bound.host == target.host && bound.port == target.port;
  }

  @override
  bool operator ==(Object other) =>
      other is BridgeRoute && other.kind == kind && other.handle == handle && other.origin == origin;

  @override
  int get hashCode => Object.hash(kind, handle, origin);

  @override
  String toString() => 'BridgeRoute(${kind.name})';
}

/// 能力來源統一：以 [ConnectCapabilities] 為準推導傳輸路徑是否可用，不兩處各自判斷。
bool capabilitiesSupportRoute(ConnectCapabilities capabilities, BridgeRouteKind kind) => switch (kind) {
  BridgeRouteKind.nearby => capabilities.supportsNearby,
  BridgeRouteKind.tailnet => capabilities.supportsTailnet,
};

bool _bridgeSupportsKind(TransportBridge bridge, BridgeRouteKind kind) {
  if (!bridge.supports(kind)) return false;
  if (hasCustomConnectBridge || debugTransportBridge == null) {
    return capabilitiesSupportRoute(connectBridge.capabilities, kind);
  }
  return true;
}

/// 照路徑選連線層。沒給路徑等於 [TransportRoute.manual]：預設實作，跟原本一樣。[address] 是伺服器的網址：橋接路徑也照它
/// 綁定 origin（原本的 URL、SNI、Host 不變），授權標頭只送這一台。同一個橋接與同一條路徑回同一個實例，關閉之後再取得是新的。
/// 不會丟出：網頁版沒有原生橋接、原生端不支援這一種路徑時回 [BlockedTransport]（每個操作都以 [TransportUnsupported] 失敗、
/// 不連網），網址的 origin 跟路徑綁定的不符時同樣回 [BlockedTransport]（[CrossOriginError]）。都不退回直連。
/// 經本機轉過去的其他伺服器不照這裡選：用本機那台的連線層（見 state/workspace.dart 的 ServerSpace.transport）。
ServerTransport transportFor(String address, [TransportRoute route = TransportRoute.manual]) {
  switch (route) {
    case ManualRoute():
      return ServerTransport.standard;
    case BridgeRoute(:final kind):
      if (!route.binds(address)) return BlockedTransport(() => CrossOriginError(Uri.tryParse(address)));
      final bridge = transportBridge;
      if (isWebApp || !_bridgeSupportsKind(bridge, kind)) return BlockedTransport(() => TransportUnsupported(kind));
      final key = (bridge, address, route);
      final cached = _bridged[key];
      if (cached != null && !cached.closed) return cached;
      final made = BridgeTransport(bridge, address, route);
      _bridged[key] = made;
      return made;
  }
}

/// 關掉用這條路徑的連線層（tailnet 關閉、pin 變更、移除伺服器或換掉路徑時呼叫）：還沒完成的請求取消、WebSocket 關掉，
/// 之後 [transportFor] 給新的實例。
Future<void> closeRoute(BridgeRoute route) => Future.wait([
  for (final entry in [..._bridged.entries])
    if (entry.key.$3 == route) entry.value.close(),
]);

/// 這條路徑在這一台能不能用（畫面先問，不能用的不給選；能力來源統一以 [ConnectCapabilities] 為準）。
bool routeSupported(TransportRoute route) => switch (route) {
  ManualRoute() => true,
  BridgeRoute(:final kind) => !isWebApp && _bridgeSupportsKind(transportBridge, kind),
};

final _bridged = <(TransportBridge, String, BridgeRoute), BridgeTransport>{};

/// 不能用的路徑（不支援、origin 不符）：每個操作都以 [error] 失敗，不連網、不退回直連。
class BlockedTransport implements ServerTransport {
  BlockedTransport(this.error);

  /// 每次失敗給一個新的錯誤（帶結構化代碼）。
  final TransportError Function() error;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request, {Duration? deadline}) async => throw error();

  @override
  http.Client client() => _BlockedClient(error);

  @override
  Future<TapSocket> socket(String url, Duration timeout) async => throw error();

  @override
  Future<void> close() async {}
}

class _BlockedClient extends http.BaseClient {
  _BlockedClient(this._error);

  final TransportError Function() _error;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async => throw _error();
}

/// 這一台的原生橋接：測試換成假的（[debugTransportBridge]）；正式版的原生端還沒有（內嵌節點與附近尚未建置），什麼都不支援。
TransportBridge get transportBridge => debugTransportBridge ?? const UnsupportedBridge();

@visibleForTesting
TransportBridge? debugTransportBridge;

/// 正式版目前的原生橋接：不支援任何路徑；萬一被呼叫，開連線的操作丟出 [TransportUnsupported]（沒有連線可寫、可關）。
class UnsupportedBridge implements TransportBridge {
  const UnsupportedBridge();

  @override
  bool supports(BridgeRouteKind kind) => false;

  @override
  Future<BridgeResponse> request(int id, BridgeRequest request) async => throw TransportUnsupported(request.route.kind);

  @override
  Future<Stream<Object>> wsOpen(
    int id,
    BridgeRoute route,
    Uri url,
    Map<String, String> headers,
    Duration timeout,
  ) async => throw TransportUnsupported(route.kind);

  @override
  Future<void> wsWrite(int id, Object frame) async {}

  @override
  Future<void> cancel(int id) async {}

  @override
  Future<void> close(int id) async {}
}

class _StandardTransport implements ServerTransport {
  // 原本 api.dart 的全域 client：所有伺服器共用，不關。
  final _client = createHttpClient();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request, {Duration? deadline}) => _client.send(request);

  @override
  http.Client client() => createHttpClient();

  @override
  Future<TapSocket> socket(String url, Duration timeout) => connectSocket(url, timeout);

  @override
  Future<void> close() async {}
}

// ---------------------------------------------------------------------------------------------------------------
// 原生橋接（第 6 節 transport.*）

/// transport.request 的一個請求。
class BridgeRequest {
  const BridgeRequest({
    required this.route,
    required this.method,
    required this.url,
    required this.headers,
    required this.body,
    this.contentLength,
    this.deadline,
  });

  /// 走哪一條已核對的路徑（原生端只接受它核對過的 handle，不照 [url] 另外撥號）。
  final BridgeRoute route;
  final String method;
  final Uri url;
  final Map<String, String> headers;

  /// 內容的分塊（每塊最多 [BridgeTransport.chunk]）。這是單一訂閱的串流：原生端寫完一塊再讀下一塊（背壓）。
  final Stream<Uint8List> body;

  /// 內容的總長度（知道時；原生端照它送 Content-Length，不知道時分塊傳送）。
  final int? contentLength;

  /// 到收完回應最多等多久；原生端照它設 deadline。Dart 這邊另外計時，到了呼叫 cancel。
  final Duration? deadline;
}

/// transport.request 的回應：狀態與標頭到了就交出，內容照原生端的分塊交出。原生端不跟隨轉址（3xx 照原樣交回）。
class BridgeResponse {
  const BridgeResponse({
    required this.status,
    this.headers = const {},
    required this.body,
    this.contentLength,
    this.reason,
  });

  final int status;

  /// 標頭的名稱一律小寫。
  final Map<String, String> headers;
  final Stream<Uint8List> body;
  final int? contentLength;
  final String? reason;
}

/// 原生端的五個操作。每個請求、每條 WebSocket 一個 [id]（由 Dart 這邊編號）。原生端要遵守：
/// - handle 在核發時綁定一個 origin（[BridgeRoute.origin]）。request、wsOpen 的網址 origin 與綁定的不符時回 `cross_origin`
///   錯誤，不撥號、不送任何位元組（Dart 這邊已先擋，原生端再擋一次）。
/// - 不跟隨轉址（3xx 照原樣交回，由 Dart 判斷）。
/// - 失敗用 [TransportError] 帶第 6 節的代碼（pin_mismatch、pin_changed、needs_login、peer_unreachable…）。
abstract class TransportBridge {
  /// 能不能走這一種路徑（第 6 節 capabilities 的 embeddedTailnet、pinnedTLS）。
  bool supports(BridgeRouteKind kind);

  /// transport.request：送出請求、回傳回應。連不上時丟出 [TransportError]。
  Future<BridgeResponse> request(int id, BridgeRequest request);

  /// transport.wsOpen：開一條 WebSocket，回傳收到的訊框（文字是 String、二進位是 Uint8List），連線結束時串流結束。
  Future<Stream<Object>> wsOpen(int id, BridgeRoute route, Uri url, Map<String, String> headers, Duration timeout);

  /// transport.wsWrite：送一框（String 是文字框，Uint8List 是二進位框）。照呼叫的順序送出。
  Future<void> wsWrite(int id, Object frame);

  /// transport.cancel：取消還沒完成的請求或正在握手的 WebSocket。
  Future<void> cancel(int id);

  /// transport.close：關掉一條 WebSocket。原生連線完全結束（收到對方的 close，或逾時強制關閉）才完成：切換伺服器時
  /// SocketClosures 等它，新舊兩台不同時握著輸入權。Dart 這邊另外等訊框串流結束；兩者合計最多 5 秒
  /// （[BridgeTransport.closeLimit]，跟 dart:io 一樣），原生端不回覆也會放行。
  Future<void> close(int id);
}

/// 連線層的錯誤：連不上、TLS 或釘選不符、關閉之後。[code] 是第 6 節的結構化代碼（沒有時是空的，Api 照「无法连接执行内核」報）；
/// 有代碼時 Api 保留代碼與 [message]（ApiError.transport）。
class TransportError extends http.ClientException {
  TransportError(super.message, [super.uri, this.code = '']);

  /// 照代碼取預設文案；不認得的代碼用 [fallback]（原生端給的說明）。
  TransportError.coded(String code, {String fallback = '无法连接执行内核', Uri? uri})
    : this(transportMessages[code] ?? fallback, uri, code);

  final String code;

  /// 立即阻擋的錯誤：重試也一樣（不支援、指紋不符、要登入…），重試迴圈遇到就停（見 [blockingCodes]）。
  bool get blocking => blockingCodes.contains(code);
}

/// 連線層錯誤代碼與給使用者看的文案對照表。
const transportMessages = {
  'unsupported': '此设备不支持该连接方式',
  'cross_origin': '拒绝连接到其他地址',
  'closed': '连接已关闭',
  'needs_login': '请登录 Tailscale',
  'peer_unreachable': '无法连接所选设备，请检查网络及访问权限',
  'serve_unverified': '未确认此地址指向执行内核',
  'local_network_denied': '请在系统设置中允许访问本地网络',
  'pin_mismatch': '服务器指纹不一致，已停止连接。请在可信设备重新核对，或重新扫描配对码',
  'pin_changed': '服务器指纹已变化。请在可信设备重新核对，或重新扫描配对码。',
};

/// 立即阻擋、不重試的代碼。peer_unreachable 是網路一時不通，照暫時的失敗重試。closed：這個實例已關，重試同一個也一樣，
/// 由換上新工作區的一方重新取得連線層。
const blockingCodes = {
  'unsupported',
  'cross_origin',
  'closed',
  'needs_login',
  'serve_unverified',
  'local_network_denied',
  'pin_mismatch',
  'pin_changed',
  'reverify_required',
  'invalid_route',
  'route_unavailable',
};

/// 跨 origin 的請求或轉址：新連線層一律拒絕，不送任何東西（授權標頭只給綁定的那一台）。
class CrossOriginError extends TransportError {
  CrossOriginError(Uri? uri) : super(transportMessages['cross_origin']!, uri, 'cross_origin');
}

/// 原生端不支援這一種路徑（網頁版、還沒有原生元件的版本）：不退回直連。
class TransportUnsupported extends TransportError {
  TransportUnsupported(this.kind) : super(transportMessages['unsupported']!, null, 'unsupported');

  final BridgeRouteKind kind;
}

/// 經原生橋接的一條已核對路徑連到一台伺服器（綁定 [origin]）。平常經 [transportFor] 取得。
class BridgeTransport implements ServerTransport {
  BridgeTransport(
    this.bridge,
    String address,
    this.route, {
    this.chunk = 64 * 1024,
    this.closeLimit = const Duration(seconds: 5),
  }) : origin = _originOf(Uri.parse(address)),
       _bound = route.binds(address);

  /// 路徑綁定的就是這一台：不是的話每個請求都當成跨 origin 拒絕，授權標頭不交給原生端（[transportFor] 已先擋，這裡再擋一次）。
  final bool _bound;

  final TransportBridge bridge;

  /// 每個請求、每條 WebSocket 都帶著它交給原生端。
  final BridgeRoute route;

  /// 綁定的那一台（scheme、主機、埠號）。
  final Uri origin;

  /// 上傳的一塊最多幾個位元組。
  final int chunk;

  /// WebSocket 關閉時最多等多久（原生端回覆 close 加上訊框串流結束，合計）：跟 dart:io 的 WebSocket.close 強制關閉一樣 5 秒。
  final Duration closeLimit;

  var _ids = 0;
  var _closed = false;
  final _calls = <_Call>{};
  final _sockets = <_BridgeSocket>{};

  /// 已關閉：之後的請求一律失敗；[transportFor] 改給新的實例。
  bool get closed => _closed;

  static Uri _originOf(Uri uri) => Uri(scheme: uri.scheme, host: uri.host, port: uri.port);

  /// [url]（http、https、ws、wss）是不是綁定的那一台。
  bool sameOrigin(Uri url) {
    final scheme = switch (url.scheme) {
      'ws' => 'http',
      'wss' => 'https',
      final other => other,
    };
    return _bound && scheme == origin.scheme && url.host == origin.host && url.port == origin.port;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request, {Duration? deadline}) => _send(request, deadline, null);

  @override
  http.Client client() => _BridgeClient(this);

  Future<http.StreamedResponse> _send(http.BaseRequest request, Duration? deadline, Set<_Call>? owner) async {
    if (_closed) throw TransportError.coded('closed', uri: request.url);
    if (!sameOrigin(request.url)) throw CrossOriginError(request.url);
    final call = _Call(this);
    _calls.add(call);
    owner?.add(call);
    void finish() {
      call.finish();
      _calls.remove(call);
      owner?.remove(call);
    }

    if (deadline != null) call.timer = Timer(deadline, () => call.fail(TimeoutException('request', deadline)));
    if (request case http.Abortable(:final abortTrigger?)) {
      unawaited(abortTrigger.whenComplete(() => call.fail(http.RequestAbortedException(request.url))));
    }
    var url = request.url;
    var method = request.method;
    var body = _chunks(request.finalize());
    try {
      for (var hops = 0; ; hops++) {
        // 跟轉址的這段期間逾時或取消了：下一跳不送。
        if (call.failed.isCompleted) await call.failed.future;
        call.id = ++_ids;
        final BridgeResponse response;
        try {
          response = await Future.any([
            bridge.request(
              call.id,
              BridgeRequest(
                route: route,
                method: method,
                url: url,
                headers: request.headers,
                body: body,
                contentLength: hops == 0 ? request.contentLength : 0,
                deadline: deadline,
              ),
            ),
            call.failed.future,
          ]);
        } on http.ClientException {
          rethrow;
        } on TimeoutException {
          rethrow;
        } catch (error) {
          throw TransportError('$error', url);
        }
        final location = response.headers['location'];
        if (response.status >= 300 && response.status < 400 && location != null) {
          final target = url.resolve(location);
          // 跨 origin 的轉址：不跟、不交出內容，連這一則回應都不要。
          if (!sameOrigin(target)) {
            call.fail(CrossOriginError(target));
            throw CrossOriginError(target);
          }
          final follow =
              request.followRedirects &&
              (method == 'GET' || method == 'HEAD') &&
              const {301, 302, 303, 307, 308}.contains(response.status);
          // POST 的 303 在 dart:io 會改成 GET 跟上；這裡不跟，照原樣交回（新路徑，不重送任何寫入）。
          if (follow) {
            // 跟 dart:io 一樣最多跟 maxRedirects 次；超過時這一則也取消。
            if (hops >= request.maxRedirects) {
              final error = http.ClientException('Redirect limit exceeded', target);
              call.fail(error);
              throw error;
            }
            // 同一台的轉址照 dart:io 的做法跟上（GET、HEAD 沒有內容，重送不會多做一次寫入）。
            await response.body.drain<void>().catchError((Object _) {});
            url = target;
            body = const Stream.empty();
            continue;
          }
        }
        return http.StreamedResponse(
          _body(call, response.body, finish),
          response.status,
          contentLength: response.contentLength,
          request: request,
          headers: response.headers,
          reasonPhrase: response.reason,
        );
      }
    } catch (_) {
      finish();
      rethrow;
    }
  }

  /// 交出回應的內容：收完、出錯時結束這一個請求；呼叫的一方不讀了（取消訂閱）、逾時、關閉時通知原生端取消。
  Stream<List<int>> _body(_Call call, Stream<Uint8List> source, void Function() finish) {
    late final StreamController<List<int>> out;
    StreamSubscription<Uint8List>? input;
    out = StreamController<List<int>>(
      onListen: () {
        input = source.listen(
          out.add,
          onError: (Object error, StackTrace stack) {
            finish();
            out.addError(
              error is http.ClientException ? error : TransportError('$error', call.transport.origin),
              stack,
            );
            unawaited(out.close());
          },
          onDone: () {
            finish();
            unawaited(out.close());
          },
        );
      },
      onPause: () => input?.pause(),
      onResume: () => input?.resume(),
      onCancel: () {
        if (!call.done) call.fail(http.ClientException('已取消', call.transport.origin));
        finish();
        // 不等上游收完：串流結束時 Dart 等這裡回的 Future 完成才交出 onDone，上游卡住時呼叫的一方會一直等不到結束。
        unawaited(input?.cancel());
      },
    );
    unawaited(
      call.failed.future.then<void>(
        (_) {},
        onError: (Object error) {
          if (out.isClosed) return;
          unawaited(input?.cancel());
          finish();
          out.addError(error);
          unawaited(out.close());
        },
      ),
    );
    return out.stream;
  }

  /// 上傳的內容切成每塊最多 [chunk]；async* 在下游暫停時停著，不先把整份讀進來。
  Stream<Uint8List> _chunks(Stream<List<int>> source) async* {
    await for (final data in source) {
      for (var start = 0; start < data.length; start += chunk) {
        final end = math.min(start + chunk, data.length);
        yield data is Uint8List
            ? Uint8List.sublistView(data, start, end)
            : Uint8List.fromList(data.sublist(start, end));
      }
    }
  }

  @override
  Future<TapSocket> socket(String url, Duration timeout) async {
    final uri = Uri.parse(url);
    if (_closed) throw TransportError.coded('closed', uri: uri);
    if ((uri.scheme != 'ws' && uri.scheme != 'wss') || !sameOrigin(uri)) throw CrossOriginError(uri);
    final id = ++_ids;
    var expired = false;
    final agent = clientUserAgent;
    final opening = bridge.wsOpen(id, route, uri, {'User-Agent': ?agent}, timeout);
    // 逾時之後才接上的那一條：關掉，不留著。
    unawaited(
      opening.then((_) {
        if (expired) unawaited(bridge.close(id).catchError((Object _) {}));
      }, onError: (Object _) {}),
    );
    final Stream<Object> frames;
    try {
      frames = await opening.timeout(
        timeout,
        onTimeout: () {
          expired = true;
          unawaited(bridge.cancel(id).catchError((Object _) {}));
          throw TimeoutException('websocket', timeout);
        },
      );
    } on TimeoutException {
      rethrow;
    } on http.ClientException {
      rethrow;
    } catch (error) {
      throw TransportError('$error', uri);
    }
    if (_closed) {
      unawaited(bridge.close(id).catchError((Object _) {}));
      throw TransportError.coded('closed', uri: uri);
    }
    final socket = _BridgeSocket(this, id, frames);
    _sockets.add(socket);
    return socket;
  }

  /// 關掉這一台的連線層：還沒完成的請求取消、WebSocket 關掉，之後的請求一律失敗（不排隊、不重送）。
  @override
  Future<void> close() async {
    _closed = true;
    _bridged.removeWhere((_, transport) => identical(transport, this));
    for (final call in [..._calls]) {
      call.fail(TransportError.coded('closed', uri: origin));
    }
    await Future.wait([
      for (final socket in [..._sockets]) socket.close(),
    ]);
  }
}

/// 一個請求（含跟上的同一台轉址）：逾時、取消、關閉時 [fail]，原生端收到 cancel。
class _Call {
  _Call(this.transport);

  final BridgeTransport transport;
  var id = 0;
  var done = false;
  Timer? timer;
  final failed = Completer<BridgeResponse>();

  void fail(Object error) {
    if (done || failed.isCompleted) return;
    timer?.cancel();
    failed.completeError(error);
    // 等著它的可能已經不在了（回應已交出、還沒開始讀）：不當成沒處理的錯誤。
    failed.future.ignore();
    unawaited(transport.bridge.cancel(id).catchError((Object _) {}));
  }

  void finish() {
    done = true;
    timer?.cancel();
  }
}

/// 下載、預覽、通知串流用的一條 client：close 時取消它自己還沒完成的請求。
class _BridgeClient extends http.BaseClient {
  _BridgeClient(this._transport);

  final BridgeTransport _transport;
  final _mine = <_Call>{};
  var _closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_closed) throw http.ClientException('HTTP request failed. Client is already closed.', request.url);
    return _transport._send(request, null, _mine);
  }

  @override
  void close() {
    _closed = true;
    for (final call in [..._mine]) {
      call.fail(http.ClientException('已取消', call.transport.origin));
    }
  }
}

class _BridgeSocket implements TapSocket {
  _BridgeSocket(this._transport, this.id, Stream<Object> frames) {
    _input = frames.listen(
      _messages.add,
      onError: _messages.addError,
      onDone: () {
        _open = false;
        _transport._sockets.remove(this);
        if (!_ended.isCompleted) _ended.complete();
        unawaited(_messages.close());
      },
    );
  }

  /// 原生端那一頭真的結束了（訊框串流結束）。
  final _ended = Completer<void>();

  final BridgeTransport _transport;
  final int id;
  final _messages = StreamController<Object>();
  late final StreamSubscription<Object> _input;
  var _open = true;
  Future<void>? _closing;

  @override
  Stream<Object> get messages => _messages.stream;

  @override
  void add(Object data) {
    // 關了（或斷了）之後不送、不排隊：重新接上的那一條不會補送這裡的鍵入。
    if (!_open) return;
    final frame = data is String ? data : asBytes(data as List<int>);
    // 寫不進去：當成斷線，呼叫的一方照斷線處理（等確認的輸入回報「发送状态未知」）。
    _transport.bridge.wsWrite(id, frame).catchError((Object _) => close());
  }

  @override
  Future<void> close() => _closing ??= SocketClosures.track(_close());

  Future<void> _close() async {
    _open = false;
    _transport._sockets.remove(this);
    // 跟原生版（platform/native.dart）一樣等對方真的關了才算關好：SocketClosures 是切換伺服器時的屏障，不能在送出關閉之後就
    // 放行，新舊兩台會同時握著輸入權。原生端回覆 close 與訊框串流結束合在同一個上限內：原生端不回覆時也要放行，不然切換根伺服器
    // 會一直卡在 drain。
    await Future.wait([
      // 原生端已經斷了（丟出，含同步丟出的）：照樣收掉這一邊。
      Future.sync(() => _transport.bridge.close(id)).catchError((Object _) {}),
      _ended.future,
    ]).timeout(_transport.closeLimit, onTimeout: () => const []);
    // 取消訂閱當下就不再收訊框；它的 Future 是上游收尾，原生端卡住時可能不完成，不等它（不然上限又失效）。
    unawaited(_input.cancel());
    // 沒有人在聽時 close() 的 Future 不會完成：不等它。
    if (!_messages.isClosed) unawaited(_messages.close());
  }
}
