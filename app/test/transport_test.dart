// 每台伺服器的連線層（app/lib/api/transport.dart）：
// - 照已核對的路徑選：沒給路徑、手動網址是預設實作，跟原本一樣；Api、事件連線、會話串流沒給連線層時用它；經本機
//   轉過去的伺服器用本機那台的。橋接路徑（附近、tailnet）走原生橋接、不碰預設的 http.Client；原生端不支援時給每個操作都以
//   「unsupported」失敗的連線層，不退回用網址直連。
// - 原生橋接（BridgeTransport 接假的橋接 [FakeBridge]，照 transport.request／wsOpen／wsWrite／cancel／close）：
//   授權標頭只送綁定的那一台，跨 origin 的請求與轉址拒絕、什麼都不送；上傳分塊、下載照分塊收；逾時、取消、關閉時通知
//   原生端取消，不重送 POST；WebSocket 的二進位訊框、輸入確認與序號照原樣，斷線重連後不補送鍵入；背景補齊的第二條連線
//   走同一個連線層。
// - 路徑綁定伺服器的 origin（A 的網址配 B 的 handle 被拒絕，Bearer 不交給原生端）；不支援時回失敗的連線層、不在
//   選擇時丟出；錯誤代碼與文案在 Api 保留，立即阻擋的不重試（事件連線、會話串流、配對都停）；關閉後再取得是新的實例；
//   WebSocket 關閉等原生端真的結束（SocketClosures 的屏障）；寫入失敗當成斷線；轉址最多跟 5 次。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart' show Brightness, EditableText;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' show MockClient;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/stream.dart';
import 'package:tap_code/api/transport.dart';
import 'package:tap_code/pages/login.dart';
import 'package:tap_code/platform/file_download_native.dart';
import 'package:tap_code/platform/socket.dart' show SocketClosures;
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';

import 'login_test.dart' show phone, wrap;
import 'stream_test.dart' show output, until;

const _address = 'https://core.example:8443';
const _route = BridgeRoute(kind: BridgeRouteKind.nearby, handle: 'route-1', origin: _address);

/// 另一台（B）與它的路徑。
const _other = 'https://other.example:8443';
const _otherRoute = BridgeRoute(kind: BridgeRouteKind.nearby, handle: 'route-b', origin: _other);

/// 假的回應：[body] 是分塊；[hold] 給了時內容等它（一直不給就是讀到一半卡住）。
class FakeReply {
  const FakeReply(this.status, {this.headers = const {}, this.body = const [], this.hold});

  final int status;
  final Map<String, String> headers;
  final List<List<int>> body;
  final Completer<void>? hold;
}

/// 假的一條 WebSocket（原生端那一頭）。
class FakeSocket {
  FakeSocket(this.id, this.url);

  final int id;
  final Uri url;
  final toClient = StreamController<Object>();
  final written = <Object>[];
  var closed = false;

  void send(Object frame) => toClient.add(frame);

  /// 原生端斷線（後端關掉、網路斷了）。
  void drop() {
    closed = true;
    unawaited(toClient.close());
  }

  List<Map<String, dynamic>> get texts => [
    for (final frame in written)
      if (frame is String) jsonDecode(frame) as Map<String, dynamic>,
  ];

  List<Uint8List> get binaries => [...written.whereType<Uint8List>()];
}

/// 假的原生橋接：記下每一個操作（[log]），照 [reply] 回請求，WebSocket 收到的訊框交給 [onFrame]。
class FakeBridge implements TransportBridge {
  FakeBridge({this.reply, this.onFrame, this.supported = const {BridgeRouteKind.nearby, BridgeRouteKind.tailnet}});

  /// 支援哪幾種路徑（第 6 節的 capabilities）。
  final Set<BridgeRouteKind> supported;

  /// 每個請求、每條 WebSocket 帶來的路徑。
  final routes = <BridgeRoute>[];

  @override
  bool supports(BridgeRouteKind kind) => supported.contains(kind);

  /// 回 null：一直不回（測逾時、取消）。
  FutureOr<FakeReply?> Function(BridgeRequest request, Uint8List body)? reply;
  void Function(FakeSocket socket, Object frame)? onFrame;

  /// 給了時 wsOpen 等它（測握手逾時）。
  Completer<void>? holdOpen;

  /// 原生端核發 handle 時綁定的 origin：網址不符時回 cross_origin，不撥號（照 [TransportBridge] 的契約）。
  final bound = <String, String>{'route-1': _address, 'route-b': _other};

  /// 給了時請求、握手以它失敗（原生端回的結構化錯誤）。
  TransportError Function()? failRequest;
  TransportError Function()? failOpen;

  /// 給了時 close 等它才完成（原生連線還在關）；[lateEnd] 時 close 先回、訊框串流之後才結束（測試自己 drop）。
  Completer<void>? holdClose;
  var lateEnd = false;

  /// 寫入一律失敗（原生端那一條已經壞了）。
  var failWrites = false;

  void _check(int id, BridgeRoute route, Uri url) {
    final origin = Uri.parse(bound[route.handle] ?? '');
    final scheme = switch (url.scheme) {
      'ws' => 'http',
      'wss' => 'https',
      final other => other,
    };
    if (scheme != origin.scheme || url.host != origin.host || url.port != origin.port) {
      log.add('rejected $id');
      throw TransportError.coded('cross_origin', uri: url);
    }
  }

  final log = <String>[];
  final requests = <BridgeRequest>[];

  /// 每個請求收到的上傳分塊大小。
  final chunks = <List<int>>[];
  final sockets = <FakeSocket>[];

  @override
  Future<BridgeResponse> request(int id, BridgeRequest request) async {
    log.add('request $id ${request.method} ${request.url}');
    requests.add(request);
    routes.add(request.route);
    _check(id, request.route, request.url);
    if (failRequest case final fail?) throw fail();
    final sizes = <int>[];
    final body = BytesBuilder(copy: false);
    await for (final piece in request.body) {
      sizes.add(piece.length);
      body.add(piece);
    }
    chunks.add(sizes);
    final answer = await reply?.call(request, body.takeBytes());
    if (answer == null) return Completer<BridgeResponse>().future;
    Stream<Uint8List> content() async* {
      for (final piece in answer.body) {
        yield Uint8List.fromList(piece);
      }
      await answer.hold?.future;
    }

    return BridgeResponse(status: answer.status, headers: answer.headers, body: content());
  }

  @override
  Future<Stream<Object>> wsOpen(
    int id,
    BridgeRoute route,
    Uri url,
    Map<String, String> headers,
    Duration timeout,
  ) async {
    log.add('wsOpen $id $url');
    routes.add(route);
    _check(id, route, url);
    if (failOpen case final fail?) throw fail();
    await holdOpen?.future;
    final socket = FakeSocket(id, url);
    sockets.add(socket);
    return socket.toClient.stream;
  }

  @override
  Future<void> wsWrite(int id, Object frame) async {
    final socket = sockets.firstWhere((socket) => socket.id == id);
    log.add('wsWrite $id ${frame is String ? 'text' : 'binary'}');
    if (socket.closed || failWrites) throw StateError('closed');
    socket.written.add(frame);
    onFrame?.call(socket, frame);
  }

  @override
  Future<void> cancel(int id) async => log.add('cancel $id');

  @override
  Future<void> close(int id) async {
    log.add('close $id');
    await holdClose?.future;
    if (lateEnd) return;
    for (final socket in sockets) {
      if (socket.id == id && !socket.closed) socket.drop();
    }
  }

  List<String> get requested => [...log.where((line) => line.startsWith('request '))];
}

FakeReply _json(Object value) =>
    FakeReply(200, headers: const {'content-type': 'application/json'}, body: [utf8.encode(jsonEncode(value))]);

void main() {
  setUpAll(() => HttpOverrides.global = null);

  group('照路徑選連線層', () {
    tearDown(() => debugTransportBridge = null);

    test('沒給路徑、手動網址：預設實作，跟原本一樣；Api 沒給連線層時也是它', () {
      expect(transportFor(_address), same(ServerTransport.standard));
      expect(transportFor(_address, TransportRoute.manual), same(ServerTransport.standard));
      expect(transportFor(_address, const ManualRoute()), same(ServerTransport.standard));
      expect(routeSupported(TransportRoute.manual), isTrue);
      expect(Api(_address).transport, same(ServerTransport.standard));
      const server = Server(id: 'b1', name: '', address: _address, token: 't');
      expect(server.transport, same(ServerTransport.standard));
    });

    test('橋接路徑：走原生橋接（帶著 route handle），不碰預設的 http.Client；同一條路徑同一個實例，關閉後再取得是新的', () async {
      final bridge = FakeBridge(reply: (_, _) => _json({'backendId': 'b1', 'protocolVersion': 1}));
      debugTransportBridge = bridge;
      var direct = 0;
      await http.runWithClient(
        () async {
          final transport = transportFor(_address, _route);
          expect(transport, isA<BridgeTransport>());
          expect(
            transportFor(
              _address,
              const BridgeRoute(kind: BridgeRouteKind.nearby, handle: 'route-1', origin: _address),
            ),
            same(transport),
          );
          expect(
            transportFor(
              _address,
              const BridgeRoute(kind: BridgeRouteKind.tailnet, handle: 'route-1', origin: _address),
            ),
            isNot(same(transport)),
          );
          final api = Api(_address, 'secret', '/api/v1', transport);
          expect((await Info.read(api)).backendId, 'b1');
          final client = transport.client();
          await client.get(Uri.parse('$_address/api/v1/preview/abc'));
          client.close();
          // 跨 origin 的規則照樣適用。
          await expectLater(
            Api('https://other.example', 't', '/api/v1', transport).get<Object?>('/info'),
            throwsA(isA<ApiError>()),
          );
          // 關了之後再取得是新的、可用的實例；closeRoute 關掉用這條路徑的。
          await (transport as BridgeTransport).close();
          final fresh = transportFor(_address, _route);
          expect(fresh, isNot(same(transport)));
          expect((await Info.read(Api(_address, 'secret', '/api/v1', fresh))).backendId, 'b1');
          await closeRoute(_route);
          expect((fresh as BridgeTransport).closed, isTrue);
          expect(transportFor(_address, _route), isNot(same(fresh)));
        },
        () => MockClient((request) async {
          direct++;
          return http.Response('{}', 200);
        }),
      );
      expect(direct, 0);
      expect(bridge.requested, hasLength(3));
      expect(bridge.routes, everyElement(_route));
      expect(bridge.requests.first.headers['Authorization'], 'Bearer secret');
    });

    test('A 的網址配 B 的 handle：拒絕（cross_origin），Bearer 不交給原生端', () async {
      final bridge = FakeBridge(reply: (_, _) => _json({}));
      debugTransportBridge = bridge;
      final transport = transportFor(_address, _otherRoute);
      expect(transport, isA<BlockedTransport>());
      final api = Api(_address, 'secret', '/api/v1', transport);
      await expectLater(
        api.get<Object?>('/info'),
        throwsA(
          isA<ApiError>().having((e) => e.code, 'code', 'cross_origin').having((e) => e.transient, 'transient', false),
        ),
      );
      await expectLater(
        transport.socket('wss://core.example:8443/api/v1/events', Api.timeout),
        throwsA(isA<CrossOriginError>()),
      );
      // 繞過 transportFor 直接建也一樣：Dart 這邊先擋。
      final direct = Api(_address, 'secret', '/api/v1', BridgeTransport(bridge, _address, _otherRoute));
      await expectLater(
        direct.get<Object?>('/info'),
        throwsA(isA<ApiError>().having((e) => e.code, 'code', 'cross_origin')),
      );
      expect(bridge.log, isEmpty);
      // 原生端也照 handle 綁定的 origin 擋（契約）：假橋接收到 B 的 handle 配 A 的網址時不撥號。
      await expectLater(
        bridge.request(
          99,
          BridgeRequest(
            route: _otherRoute,
            method: 'GET',
            url: Uri.parse('$_address/x'),
            headers: const {},
            body: const Stream.empty(),
          ),
        ),
        throwsA(isA<TransportError>().having((e) => e.code, 'code', 'cross_origin')),
      );
    });

    test('原生橋接不支援：選擇時不丟出，回每個操作都失敗、不連網的連線層（unsupported，不重試），不退回直連', () async {
      var direct = 0;
      await http.runWithClient(
        () async {
          expect(transportBridge, isA<UnsupportedBridge>());
          expect(routeSupported(_route), isFalse);
          final transport = transportFor(_address, _route);
          expect(transport, isA<BlockedTransport>());
          final api = Api(_address, 'secret', '/api/v1', transport);
          await expectLater(
            api.post<Object?>('/pair/claim', {'verifier': 'x'}),
            throwsA(
              isA<ApiError>()
                  .having((e) => e.code, 'code', 'unsupported')
                  .having((e) => e.transient, 'transient', false)
                  .having((e) => e.message, 'message', '此设备不支持该连接方式'),
            ),
          );
          await expectLater(
            transport.client().get(Uri.parse('$_address/api/v1/push/stream')),
            throwsA(isA<TransportUnsupported>()),
          );
          await expectLater(
            transport.socket('wss://core.example:8443/api/v1/events', Api.timeout),
            throwsA(isA<TransportUnsupported>()),
          );
          // 工作區拿它建 Api 不會丟出（getter 裡不炸）。
          final space = ServerSpace(
            const Server(id: 'b1', name: '', address: _address, token: 't'),
            transport: transport,
          );
          expect(space.api.transport, same(transport));
          space.dispose();
          // 原生端只支援其中一種：另一種照樣不支援。
          debugTransportBridge = FakeBridge(supported: const {BridgeRouteKind.tailnet});
          expect(
            routeSupported(const BridgeRoute(kind: BridgeRouteKind.tailnet, handle: 'x', origin: _address)),
            isTrue,
          );
          expect(transportFor(_address, _route), isA<BlockedTransport>());
        },
        () => MockClient((request) async {
          direct++;
          return http.Response('{}', 200);
        }),
      );
      expect(direct, 0);
    });

    test('預設實作的 client() 照舊受 http.runWithClient 影響（預覽、下載、通知的測試靠它）', () async {
      final mock = MockClient((request) async => http.Response('ok', 200));
      await http.runWithClient(() async {
        final client = ServerTransport.standard.client();
        expect((await client.get(Uri.parse('$_address/x'))).body, 'ok');
      }, () => mock);
    });

    test('工作區：直接連的照伺服器取得；經本機轉過去的用本機那台的連線層，Api 也是同一個；收掉時不關別人給的', () {
      final direct = ServerSpace(const Server(id: 'local', name: '', address: _address, token: 't'));
      addTearDown(direct.dispose);
      expect(direct.transport, same(ServerTransport.standard));
      expect(direct.api.transport, same(ServerTransport.standard));
      final local = BridgeTransport(FakeBridge(), _address, _route);
      final relayed = ServerSpace(
        const Server(id: 'remote', name: '', address: _address, token: 't'),
        relay: 'remote',
        transport: local,
      );
      expect(relayed.transport, same(local));
      expect(relayed.api.transport, same(local));
      expect(relayed.api.base, '/api/v1/servers/remote/api');
      relayed.dispose();
      expect(local.closed, isFalse);
    });
  });

  group('錯誤代碼：保留文案，立即阻擋的不重試', () {
    test('Api 保留連線層的代碼與第 6 節的文案；peer_unreachable 照暫時的失敗，沒有代碼的照「无法连接执行内核」', () async {
      final bridge = FakeBridge();
      final api = Api(_address, 't', '/api/v1', BridgeTransport(bridge, _address, _route));
      bridge.failRequest = () => TransportError.coded('pin_mismatch');
      await expectLater(
        api.get<Object?>('/info'),
        throwsA(
          isA<ApiError>()
              .having((e) => e.code, 'code', 'pin_mismatch')
              .having((e) => e.transient, 'transient', false)
              .having((e) => e.message, 'message', '服务器指纹不一致，已停止连接。请在可信设备重新核对，或重新扫描配对码'),
        ),
      );
      bridge.failRequest = () => TransportError.coded('pin_changed');
      await expectLater(
        api.get<Object?>('/info'),
        throwsA(isA<ApiError>().having((e) => e.transient, 'transient', false)),
      );
      bridge.failRequest = () => TransportError.coded('peer_unreachable');
      await expectLater(
        api.get<Object?>('/info'),
        throwsA(
          isA<ApiError>()
              .having((e) => e.transient, 'transient', true)
              .having((e) => e.message, 'message', '无法连接所选设备，请检查网络及访问权限'),
        ),
      );
      bridge.failRequest = () => TransportError('boom');
      await expectLater(
        api.uploadPaths('s1', 'a', [1]),
        throwsA(
          isA<ApiError>().having((e) => e.message, 'message', '无法连接执行内核').having((e) => e.transient, 'transient', true),
        ),
      );
      // 後端回的 code 也讀得到，照狀態碼判斷。
      expect(const ApiError('x', 503, {'code': 'busy'}).code, 'busy');
      expect(const ApiError('x', 503, {'code': 'busy'}).transient, isTrue);
    });

    test('事件連線：立即阻擋的錯誤不再重連、顯示文案；peer_unreachable 照常重連', () async {
      final links = <(Link, String?)>[];
      Events open(FakeBridge bridge) {
        final events = Events(
          _address,
          'secret',
          EventHandlers(
            sessions: (_) {},
            session: (_) {},
            output: (_) {},
            projects: (_) {},
            link: (link, [reason]) => links.add((link, reason)),
            unauthorized: () {},
          ),
          transport: BridgeTransport(bridge, _address, _route),
        );
        addTearDown(events.close);
        return events;
      }

      final blocked = FakeBridge()..failOpen = () => TransportError.coded('pin_mismatch');
      open(blocked);
      await until(() => links.any((item) => item.$1 == Link.offline));
      expect(links.last, (Link.offline, '服务器指纹不一致，已停止连接。请在可信设备重新核对，或重新扫描配对码'));
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(blocked.log.where((line) => line.startsWith('wsOpen')), hasLength(1));

      final shaky = FakeBridge()..failOpen = () => TransportError.coded('peer_unreachable');
      open(shaky);
      await until(() => shaky.log.where((line) => line.startsWith('wsOpen')).length >= 2);
    });

    test('會話串流：立即阻擋的錯誤不再重連，提示照代碼的文案', () async {
      final bridge = FakeBridge()..failOpen = () => TransportError.coded('needs_login');
      final stream = SessionStream(
        address: _address,
        token: 'secret',
        session: 's1',
        onChanged: () {},
        transport: BridgeTransport(bridge, _address, _route),
      );
      addTearDown(stream.close);
      await until(() => stream.notice.isNotEmpty);
      expect(stream.notice, '请登录 Tailscale');
      expect(stream.link, StreamLink.offline);
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(bridge.log.where((line) => line.startsWith('wsOpen')), hasLength(1));
    });

    testWidgets('配對：指紋不符不重試，顯示第 6 節的文案', (tester) async {
      final bridge = FakeBridge()..failRequest = () => TransportError.coded('pin_mismatch');
      debugPairApi = (address, token, _) => Api(address, token, '/api/v1', BridgeTransport(bridge, _address, _route));
      addTearDown(() => debugPairApi = null);
      await phone(tester);
      await tester.pumpWidget(wrap(LoginPage(onConnect: (_, _) {}), Brightness.light));
      await tester.pump();
      await tester.tap(find.text('用配对码登录'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText).at(0), _address);
      await tester.tap(find.byType(EditableText).at(1));
      await tester.enterText(find.byType(EditableText).at(1), 'ABCD2345');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('配对'));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(find.textContaining('服务器指纹不一致'), findsWidgets);
      expect(bridge.requested, hasLength(1));
      expect(bridge.requested.single, contains('/pair/claim'));
    });
  });

  group('原生橋接：HTTP', () {
    test('請求帶著授權標頭送到綁定的那一台，回應照原樣交回', () async {
      final bridge = FakeBridge(reply: (request, _) => _json({'backendId': 'b1', 'protocolVersion': 1}));
      final api = Api(_address, 'secret', '/api/v1', BridgeTransport(bridge, _address, _route));
      final info = await Info.read(api);
      expect(info.backendId, 'b1');
      expect(bridge.requested, ['request 1 GET $_address/api/v1/info']);
      expect(bridge.requests.single.headers['Authorization'], 'Bearer secret');
      expect(bridge.requests.single.headers['Accept'], 'application/json');
    });

    test('上傳照 64 KB 分塊送，下載照原生端的分塊收齊', () async {
      final bridge = FakeBridge(
        reply: (request, body) {
          if (request.method == 'POST') {
            expect(body, List<int>.generate(200 * 1024, (index) => index % 251));
            return _json({'relative': '.tap-code/uploads/a.bin', 'path': '/p/.tap-code/uploads/a.bin'});
          }
          return const FakeReply(
            200,
            body: [
              [1, 2, 3],
              [4, 5],
              [6],
            ],
          );
        },
      );
      final api = Api(_address, 't', '/api/v1', BridgeTransport(bridge, _address, _route));
      final uploaded = await api.uploadPaths('s1', 'a.bin', List<int>.generate(200 * 1024, (index) => index % 251));
      expect(uploaded.relative, '.tap-code/uploads/a.bin');
      expect(bridge.chunks.single, [65536, 65536, 65536, 8192]);
      // 內容的總長度一併交給原生端（照它送 Content-Length）。
      expect(bridge.requests.single.contentLength, 200 * 1024);
      expect(await api.bytes('/sessions/s1/image'), [1, 2, 3, 4, 5, 6]);
      expect(bridge.requested, hasLength(2));
    });

    test('跨 origin 的請求（主機、scheme、埠號不同）：拒絕，原生端什麼都沒收到', () async {
      final bridge = FakeBridge(reply: (_, _) => _json({}));
      final transport = BridgeTransport(bridge, _address, _route);
      await expectLater(
        Api('https://other.example', 't', '/api/v1', transport).get<Object?>('/info'),
        throwsA(isA<ApiError>().having((error) => error.status, 'status', 0)),
      );
      final client = transport.client();
      await expectLater(
        client.get(Uri.parse('http://core.example:8443/api/v1/info')),
        throwsA(isA<CrossOriginError>()),
      );
      await expectLater(client.get(Uri.parse('https://core.example/api/v1/info')), throwsA(isA<CrossOriginError>()));
      await expectLater(
        transport.socket('wss://other.example/api/v1/events', Api.timeout),
        throwsA(isA<CrossOriginError>()),
      );
      expect(bridge.log, isEmpty);
    });

    test('跨 origin 的轉址：拒絕、取消這一個請求，不跟過去；同一台的 GET 轉址跟上，POST 的轉址不重送', () async {
      final bridge = FakeBridge(
        reply: (request, _) => switch (request.url.path) {
          '/api/v1/steal' => const FakeReply(302, headers: {'location': 'https://evil.example/collect'}),
          '/api/v1/moved' => const FakeReply(307, headers: {'location': '/api/v1/info'}),
          '/api/v1/write' => const FakeReply(307, headers: {'location': '/api/v1/write2'}),
          _ => _json({'ok': true}),
        },
      );
      final api = Api(_address, 'secret', '/api/v1', BridgeTransport(bridge, _address, _route));
      await expectLater(api.get<Object?>('/steal'), throwsA(isA<ApiError>().having((e) => e.status, 'status', 0)));
      expect(bridge.log, ['request 1 GET $_address/api/v1/steal', 'cancel 1']);

      bridge.log.clear();
      expect(await api.get<Map<String, dynamic>>('/moved'), {'ok': true});
      expect(bridge.requested, ['request 2 GET $_address/api/v1/moved', 'request 3 GET $_address/api/v1/info']);
      expect(bridge.requests.last.headers['Authorization'], 'Bearer secret');

      bridge.log.clear();
      await expectLater(
        api.post<Object?>('/write', {'a': 1}),
        throwsA(isA<ApiError>().having((e) => e.status, 'status', 307)),
      );
      expect(bridge.requested, ['request 4 POST $_address/api/v1/write']);
    });

    test('同一台的轉址最多跟 5 次（跟 dart:io 一樣），超過時最後一則也取消', () async {
      final bridge = FakeBridge(reply: (_, _) => const FakeReply(302, headers: {'location': '/api/v1/loop'}));
      final client = BridgeTransport(bridge, _address, _route).client();
      await expectLater(
        client.get(Uri.parse('$_address/api/v1/loop')),
        throwsA(isA<http.ClientException>().having((e) => e.message, 'message', 'Redirect limit exceeded')),
      );
      expect(bridge.requested, hasLength(6));
      expect(bridge.log.last, 'cancel 6');
    });

    test('逾時：Api 報連不上，原生端收到 cancel，不重送', () async {
      final bridge = FakeBridge(reply: (_, _) => null);
      final api = Api(_address, 't', '/api/v1', BridgeTransport(bridge, _address, _route));
      await expectLater(
        api.post<Object?>('/sessions/s1/submit', {'text': 'x'}, const Duration(milliseconds: 100)),
        throwsA(isA<ApiError>().having((e) => e.status, 'status', 0)),
      );
      await until(() => bridge.log.contains('cancel 1'));
      expect(bridge.requested, ['request 1 POST $_address/api/v1/sessions/s1/submit']);
    });

    test('取消（abortTrigger）與讀到一半不讀了：原生端收到 cancel', () async {
      final hold = Completer<void>();
      final bridge = FakeBridge(
        reply: (request, _) => request.url.path.endsWith('/stream')
            ? FakeReply(200, body: [utf8.encode('data: 1\n\n')], hold: hold)
            : null,
      );
      final transport = BridgeTransport(bridge, _address, _route);
      final abort = Completer<void>();
      final pending = transport.send(
        http.AbortableRequest('GET', Uri.parse('$_address/api/v1/slow'), abortTrigger: abort.future),
      );
      await until(() => bridge.requested.isNotEmpty);
      abort.complete();
      await expectLater(pending, throwsA(isA<http.RequestAbortedException>()));
      expect(bridge.log, contains('cancel 1'));

      // 通知串流：client 收掉時取消還在讀的那一個。
      final client = transport.client();
      final response = await client.send(http.Request('GET', Uri.parse('$_address/api/v1/push/stream')));
      final lines = <String>[];
      final done = Completer<void>();
      response.stream.transform(utf8.decoder).listen(lines.add, onError: (_) {}, onDone: done.complete);
      await until(() => lines.isNotEmpty);
      client.close();
      await done.future;
      expect(bridge.log, contains('cancel 2'));
    });

    test('關閉連線層：還沒回的請求失敗並取消；之後的請求一律失敗，不送出', () async {
      final bridge = FakeBridge(reply: (_, _) => null);
      final transport = BridgeTransport(bridge, _address, _route);
      final api = Api(_address, 't', '/api/v1', transport);
      final pending = api.post<Object?>('/sessions/s1/submit', {'text': 'x'});
      await until(() => bridge.requested.isNotEmpty);
      // 先接著失敗再關：關的當下請求就失敗了。
      final failed = expectLater(pending, throwsA(isA<ApiError>().having((e) => e.status, 'status', 0)));
      await transport.close();
      await failed;
      expect(bridge.log, ['request 1 POST $_address/api/v1/sessions/s1/submit', 'cancel 1']);
      await expectLater(api.post<Object?>('/sessions/s1/submit', {'text': 'x'}), throwsA(isA<ApiError>()));
      await expectLater(
        transport.socket('wss://core.example:8443/api/v1/events', Api.timeout),
        throwsA(isA<TransportError>()),
      );
      expect(bridge.log, hasLength(2));
    });

    test('檔案下載經那台的連線層，照分塊寫進檔案', () async {
      final folder = await Directory.systemTemp.createTemp('transport-download');
      addTearDown(() => folder.delete(recursive: true));
      final bridge = FakeBridge(
        reply: (_, _) => const FakeReply(
          200,
          body: [
            [104, 105],
            [33],
          ],
        ),
      );
      final outcome = await NativeDownloader(sharing: false, downloads: () async => folder).download(
        Uri.parse('$_address/api/v1/preview/abc/a.txt'),
        name: 'a.txt',
        transport: BridgeTransport(bridge, _address, _route),
      );
      expect(File(outcome.path!).readAsStringSync(), 'hi!');
      expect(bridge.requested, ['request 1 GET $_address/api/v1/preview/abc/a.txt']);
    });
  });

  group('原生橋接：WebSocket', () {
    test('握手逾時：丟出 TimeoutException、取消；之後才接上的那一條關掉', () async {
      final bridge = FakeBridge()..holdOpen = Completer();
      final transport = BridgeTransport(bridge, _address, _route);
      await expectLater(
        transport.socket('wss://core.example:8443/api/v1/events', const Duration(milliseconds: 50)),
        throwsA(isA<TimeoutException>()),
      );
      expect(bridge.log, ['wsOpen 1 wss://core.example:8443/api/v1/events', 'cancel 1']);
      bridge.holdOpen!.complete();
      await until(() => bridge.log.contains('close 1'));
    });

    test('關掉之後送的訊框不交給原生端（不排隊、不補送）', () async {
      final bridge = FakeBridge();
      final socket = await BridgeTransport(
        bridge,
        _address,
        _route,
      ).socket('wss://core.example:8443/api/v1/events', Api.timeout);
      socket.add('{"type":"ping"}');
      await socket.close();
      socket.add('{"type":"ping"}');
      socket.add(Uint8List.fromList([1, 0, 0, 0, 1, 0x61]));
      await Future<void>.delayed(Duration.zero);
      expect(bridge.log, ['wsOpen 1 wss://core.example:8443/api/v1/events', 'wsWrite 1 text', 'close 1']);
    });

    test('關閉等原生連線真的結束：close 與 SocketClosures.drain 都等它（切換伺服器時新舊不同時握著輸入權）', () async {
      final bridge = FakeBridge()..holdClose = Completer();
      final transport = BridgeTransport(bridge, _address, _route);
      final socket = await transport.socket('wss://core.example:8443/api/v1/events', Api.timeout);
      var closed = false;
      var drained = false;
      unawaited(socket.close().then((_) => closed = true));
      unawaited(SocketClosures.drain().then((_) => drained = true));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect((closed, drained), (false, false));
      bridge.holdClose!.complete();
      await until(() => closed && drained);

      // 原生端先回、訊框串流之後才結束：照樣等串流結束。
      final slow = FakeBridge()..lateEnd = true;
      final other = await BridgeTransport(
        slow,
        _address,
        _route,
      ).socket('wss://core.example:8443/api/v1/events', Api.timeout);
      var done = false;
      unawaited(other.close().then((_) => done = true));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(done, isFalse);
      slow.sockets.single.drop();
      await until(() => done);
    });

    test('原生端的 close 一直不回覆：close 與 SocketClosures.drain 在上限內結束，不卡住切換伺服器', () async {
      final bridge = FakeBridge()..holdClose = Completer();
      final transport = BridgeTransport(bridge, _address, _route, closeLimit: const Duration(milliseconds: 80));
      final socket = await transport.socket('wss://core.example:8443/api/v1/events', Api.timeout);
      var received = false;
      final listening = socket.messages.listen((_) {}, onDone: () => received = true);
      var closed = false;
      var drained = false;
      unawaited(socket.close().then((_) => closed = true));
      unawaited(SocketClosures.drain().then((_) => drained = true));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect((closed, drained), (false, false));
      await until(() => closed && drained && received);
      expect(bridge.log.last, 'close 1');
      await listening.cancel();
    });

    test('寫入失敗當成斷線：等確認的按鍵回報「发送状态未知」', () async {
      final bridge = FakeBridge();
      bridge.onFrame = (socket, frame) {
        if (frame is! String) return;
        if ((jsonDecode(frame) as Map)['type'] != 'auth') return;
        socket.send(
          jsonEncode({
            'type': 'attached',
            'session': {'id': 's1', 'status': 'running'},
            'attachmentId': 'me',
            'latest': 0,
          }),
        );
        socket.send(jsonEncode({'type': 'size', 'cols': 80, 'rows': 24}));
        socket.send(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}));
        socket.send(jsonEncode({'type': 'status', 'status': 'running', 'exitCode': null}));
      };
      final stream = SessionStream(
        address: _address,
        token: 'secret',
        session: 's1',
        onChanged: () {},
        transport: BridgeTransport(bridge, _address, _route),
      );
      addTearDown(stream.close);
      await until(() => stream.mine);
      bridge.failWrites = true;
      await expectLater(
        stream.send([0x61]),
        throwsA(isA<InputError>().having((error) => error.message, 'message', contains('发送状态未知'))),
      );
      expect(bridge.log, contains('close 1'));
    });

    test('事件連線經連線層：登入的訊框照原樣送出，清單照常收', () async {
      final bridge = FakeBridge(
        onFrame: (socket, frame) {
          if (frame is String && (jsonDecode(frame) as Map)['type'] == 'auth') {
            socket.send(jsonEncode({'type': 'sessions', 'sessions': <Object>[]}));
          }
        },
      );
      final links = <Link>[];
      final events = Events(
        _address,
        'secret',
        EventHandlers(
          sessions: (_) {},
          session: (_) {},
          output: (_) {},
          projects: (_) {},
          link: (link, [_]) => links.add(link),
          unauthorized: () {},
        ),
        transport: BridgeTransport(bridge, _address, _route),
      );
      addTearDown(events.close);
      await until(() => links.contains(Link.online));
      final socket = bridge.sockets.single;
      expect(socket.url.toString(), 'wss://core.example:8443/api/v1/events');
      expect(socket.texts.first, containsPair('token', 'secret'));
    });

    test('會話串流：二進位輸出與序號照原樣，按鍵是二進位訊框、等確認；斷線後重新接上不補送鍵入；背景補齊走同一個連線層', () async {
      var hang = false;
      final bridge = FakeBridge();
      bridge.onFrame = (socket, frame) {
        if (frame is Uint8List) {
          // 按鍵：0x01、4 位元組的編號、資料。最後一個不確認，原生端直接斷線。
          final id = ByteData.sublistView(frame, 1, 5).getUint32(0);
          if (hang) {
            scheduleMicrotask(socket.drop);
            return;
          }
          socket.send(jsonEncode({'type': 'input_ack', 'id': id}));
          return;
        }
        final message = jsonDecode(frame as String) as Map<String, dynamic>;
        switch (message['type']) {
          case 'auth':
            socket.send(
              jsonEncode({
                'type': 'attached',
                'session': {'id': 's1', 'status': 'running'},
                'attachmentId': 'me',
                'latest': 2,
              }),
            );
            if (message['after'] == 0) {
              socket.send(output(1, 'a'));
              // 不是 UTF-8 的位元組也照原樣交出。
              socket.send(Uint8List.fromList([0x11, 0, 0, 0, 0, 0, 0, 0, 2, 0xff, 0x00, 0x1b]));
            }
            socket.send(jsonEncode({'type': 'size', 'cols': 80, 'rows': 24}));
            socket.send(jsonEncode({'type': 'control', 'mine': false, 'occupied': false}));
            socket.send(jsonEncode({'type': 'status', 'status': 'running', 'exitCode': null}));
          case 'acquire':
            socket.send(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}));
        }
      };
      final outputs = <List<int>>[];
      final stream = SessionStream(
        address: _address,
        token: 'secret',
        session: 's1',
        onChanged: () {},
        onOutput: (data, _) => outputs.add([...data]),
        transport: BridgeTransport(bridge, _address, _route),
      );
      addTearDown(stream.close);
      await until(() => stream.mine && outputs.length == 2);
      expect(outputs, [
        utf8.encode('a'),
        [0xff, 0x00, 0x1b],
      ]);
      expect(stream.cursor, 2);
      final first = bridge.sockets.single;
      expect(first.url.toString(), 'wss://core.example:8443/api/v1/sessions/s1/stream');
      expect(first.texts.first, containsPair('token', 'secret'));

      await stream.send([0x1b, 0x5b]);
      expect(first.binaries.single, [1, 0, 0, 0, 1, 0x1b, 0x5b]);

      // 背景補齊完整回放：另一條連線，同一個連線層。
      final full = stream.fetchFull(
        onSize: (_, _) {},
        onFrame: (_, _) {},
        onGap: () {},
        onReplayed: () {},
        onFailed: () {},
      );
      await until(() => bridge.sockets.length == 2);
      expect(bridge.sockets[1].url, first.url);
      expect(bridge.sockets[1].texts.first, containsPair('after', 0));
      full.close();

      // 送出後沒等到確認就斷線：說狀態不明；重新接上從游標接著要，新的那一條沒有任何鍵入。
      hang = true;
      await expectLater(
        stream.send([0x61]),
        throwsA(isA<InputError>().having((error) => error.message, 'message', contains('发送状态未知'))),
      );
      expect(first.binaries.map((frame) => frame[4]), [1, 2]);
      await until(() => bridge.sockets.length == 3 && bridge.sockets[2].texts.isNotEmpty);
      final again = bridge.sockets[2];
      expect(again.texts.first, containsPair('after', 2));
      expect(again.binaries, isEmpty);
      expect(again.texts.where((message) => message['type'] == 'submit'), isEmpty);
    });
  });
}
