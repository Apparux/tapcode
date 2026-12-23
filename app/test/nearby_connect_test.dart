// 「附近」連線引導、逐組核對指紋流程、信任邊界競態與黃金截圖測試（lib/pages/nearby_connect.dart）：
// 涵蓋：
// - 正式版橋接不支援時不開啟入口。
// - 未啟用原生傳輸橋接時停在已驗證頁，不建立未釘選連線、對配對 API 零呼叫。
// - 啟用假傳輸橋接時，手動配對、QR 配對、App 重啟恢復配對進度與後續 ServerSpace 連線一律經 `transportFor` 走核對句柄，絕不碰預設 client。
// - pin 或候選改變後舊句柄立即作廢，不能沿用舊句柄。
// - 嚴格順序核對（1 → 8，點其他組只檢視無法跳組）、不預勾、無全部確認、複製不推進。
// - 四大競態情境：inspecting 取消、inspecting 候選變更、验证并配对途中候選變更、取消 A 改選 B 不錯綁。
// - QR 專用 verifyPin：pinnedVerified=false 拒絕、pin 僅中段不同拒絕、authority 不符拒絕、backendId 不符拒絕、
//   成功路徑取釘選 SAN 名稱、保留原手動 Server.address、支援不記住（remember=false）與關閉釋放探測。
// - 黃金截圖（5 狀態 × 手機 390×844 & 電腦 1280×860 × 淺色 & 深色，含修正後的透明色混色）。
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart' show Link;
import 'package:tap_code/api/pairing.dart';
import 'package:tap_code/api/transport.dart';
import 'package:tap_code/logic/nearby_fingerprint.dart';
import 'package:tap_code/logic/pair_link.dart';
import 'package:tap_code/pages/login.dart' show LoginPage, PairPhone, debugPairApi;
import 'package:tap_code/pages/nearby_connect.dart';
import 'package:tap_code/pages/server_switch.dart';
import 'package:tap_code/pages/session/file_annotator.dart';
import 'package:tap_code/pages/settings/device_page.dart';
import 'package:tap_code/pages/settings/settings.dart' show SettingsController, SettingsScope;
import 'package:tap_code/platform/connect_bridge.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'fake_connect_bridge.dart';
import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'login_test.dart' show enabled, phone, wrap;
import 'transport_test.dart' show FakeBridge, FakeReply;

final _fixedNow = DateTime.utc(2026, 12, 8, 0, 0);

const _sampleBytes = [
  0x00,
  0x4A,
  0x7F,
  0x91,
  0xC2,
  0x3D,
  0x8E,
  0x05,
  0xA1,
  0xB2,
  0xC3,
  0xD4,
  0xE5,
  0xF6,
  0x07,
  0x18,
  0x29,
  0x3A,
  0x4B,
  0x5C,
  0x6D,
  0x7E,
  0x8F,
  0x90,
  0x11,
  0x22,
  0x33,
  0x44,
  0x55,
  0x66,
  0x77,
  0x88,
];

/// 含前導零的穩定測試指紋（32 bytes）。
final _samplePin = encodeSpkiSha256Base64Url(_sampleBytes);

/// 首尾完全相同、僅第 4 組中段不同（1 bit 差異）的偽造指紋，驗證中段不可略過。
final _middleDiffPin = encodeSpkiSha256Base64Url([
  ..._sampleBytes.sublist(0, 15),
  _sampleBytes[15] ^ 0x01,
  ..._sampleBytes.sublist(16),
]);

final _pinB = encodeSpkiSha256Base64Url(List<int>.generate(32, (i) => 255 - i));

const _candidateA = NearbyCandidate(
  serviceId: 'svc-lan-1',
  instanceName: 'Tap-Code-8K2M',
  host: '192.168.1.24',
  port: 3443,
);

const _candidateB = NearbyCandidate(
  serviceId: 'svc-lan-2',
  instanceName: 'Tap-Code-Q9P4',
  host: '192.168.1.88',
  port: 3443,
);

FakeReply _jsonReply(Object value) =>
    FakeReply(200, headers: const {'content-type': 'application/json'}, body: [utf8.encode(jsonEncode(value))]);

/// 結合 [FakeNearbyBridge] 與 [FakeBridge] 的原生橋接假實作：
/// 自動將核對後簽發的 handle → origin 同步進原生端對照表，並在每次請求檢核 handle 尚未因候選或 pin 改變而失效。
class _NearbyTransportBridge extends FakeBridge {
  _NearbyTransportBridge({
    required this.backendId,
    this.nearby,
    Map<String, String> extraBound = const {},
    this.token = 'new-nearby-token',
    this.device = 'dev-nearby-1',
  }) : super(supported: const {BridgeRouteKind.nearby}) {
    bound.addAll(extraBound);
    reply = _handle;
  }

  final String backendId;
  final FakeNearbyBridge? nearby;
  final String token;
  final String device;

  @override
  Future<BridgeResponse> request(int id, BridgeRequest request) {
    final activeNearby = nearby;
    if (activeNearby != null) {
      for (final entry in activeNearby.issuedHandles.entries) {
        bound[entry.key] = 'https://${entry.value.address}';
      }
    }
    return super.request(id, request);
  }

  FakeReply _handle(BridgeRequest request, _) {
    if (nearby != null && !nearby!.isHandleValid(request.route.handle)) {
      throw TransportError('连接句柄已失效', request.url, 'invalid_route');
    }
    final path = request.url.path;
    if (request.method == 'POST' && path == '/api/v1/pair/claim') {
      return _jsonReply({'by': '办公 Mac'});
    }
    if (request.method == 'POST' && path == '/api/v1/pair/collect') {
      return _jsonReply({'state': 'approved', 'token': token, 'device': device});
    }
    if (request.method == 'GET' && path == '/api/v1/info') {
      return _jsonReply({
        'backendId': backendId,
        'host': 'work-mac',
        'protocolVersion': 1,
        'version': '0.3.0',
        'system': {'os': 'macos', 'arch': 'arm64'},
        'capabilities': {'devices': true, 'pairing': true},
      });
    }
    if (request.method == 'GET' && (path == '/api/v1/devices' || path == '/api/v1/tokens')) {
      return _jsonReply(const <Object?>[]);
    }
    return const FakeReply(404);
  }
}

FakeBridge _makeTransportBridge({
  required String backendId,
  FakeNearbyBridge? nearby,
  Map<String, String> extraBound = const {},
  String token = 'new-nearby-token',
  String device = 'dev-nearby-1',
}) =>
    _NearbyTransportBridge(backendId: backendId, nearby: nearby, extraBound: extraBound, token: token, device: device);

/// 透過帶連線層參數的 `debugPairApi` 驗證附近配對與恢復一律收到 [BridgeTransport]，絕不退回預設 client。
List<ServerTransport> _assertBridgedPairApi() {
  final seen = <ServerTransport>[];
  debugPairApi = (address, token, transport) {
    if (transport is! BridgeTransport) {
      fail('附近路徑必須使用 BridgeTransport，不可退回預設 client（$address）');
    }
    seen.add(transport);
    return Api(address, token, '/api/v1', transport);
  };
  return seen;
}

FakeConnectBridge _makeBridge({
  List<NearbyCandidate> candidates = const [_candidateA, _candidateB],
  ConnectBridgeException? browseError,
  ConnectBridgeException? inspectError,
  ConnectBridgeException? finalHandshakeError,
  bool finalPinnedVerified = true,
  bool qrPinnedVerified = true,
  bool omitRouteHandle = false,
  bool omitOrigin = false,
  Future<void> Function(NearbyCandidate candidate)? inspectGate,
  Future<void> Function(String probeId, int groupIndex)? confirmGate,
}) => FakeConnectBridge(
  nearby: FakeNearbyBridge(
    initialCandidates: candidates,
    fingerprintsByServiceId: {'svc-lan-1': _samplePin, 'svc-lan-2': _pinB},
    verifiedHostsByServiceId: {'svc-lan-1': 'tap-8k2m-san.local', 'svc-lan-2': 'tap-q9p4-san.local'},
    browseError: browseError,
    inspectError: inspectError,
    finalHandshakeError: finalHandshakeError,
    finalPinnedVerified: finalPinnedVerified,
    qrPinnedVerified: qrPinnedVerified,
    omitRouteHandle: omitRouteHandle,
    omitOrigin: omitOrigin,
    inspectGate: inspectGate,
    confirmGate: confirmGate,
  ),
);

void _setViewport(WidgetTester tester, {required bool phone}) {
  if (phone) {
    tester.view.physicalSize = const Size(390 * 2, 844 * 2);
    tester.view.devicePixelRatio = 2;
  } else {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
  }
  addTearDown(tester.view.reset);
}

Future<void> _openNearby(
  WidgetTester tester, {
  required ConnectBridge bridge,
  required bool phone,
  required Brightness brightness,
  Servers? servers,
  Future<PairingAppLink?> Function(BuildContext context)? scanner,
  bool initialRemember = true,
  List<(Server, bool)>? connected,
  List<(Server, bool, RouteBindingProof)>? connectedWithProof,
}) async {
  _setViewport(tester, phone: phone);
  await tester.pumpWidget(
    MaterialApp(
      key: UniqueKey(),
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: brightness),
      builder: (context, child) => UiScale(
        touch: phone,
        child: ViewPrefs(
          data: ViewPrefsData(
            uiSize: phone ? 13 : 14,
            chatSize: phone ? 14 : 15,
            enterSends: !phone,
            keybar: phone,
            mascots: false,
          ),
          child: TapThemeScope(
            brightness: brightness,
            child: DefaultTextStyle.merge(
              style: const TextStyle(fontFamily: testSans),
              child: child!,
            ),
          ),
        ),
      ),
      home: Builder(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).surface,
          child: Center(
            child: GestureDetector(
              onTap: () => showNearbyConnect(
                context,
                bridge: bridge,
                servers: servers,
                scanner: scanner,
                initialRemember: initialRemember,
                now: _fixedNow,
                onConnect: (server, remember) => connected?.add((server, remember)),
                onConnectWithProof: connectedWithProof == null
                    ? null
                    : (server, remember, proof) => connectedWithProof.add((server, remember, proof)),
              ),
              child: const Text('打开附近'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开附近'));
  await tester.pumpAndSettle();
}

void main() {
  tearDown(() {
    debugTransportBridge = null;
    debugConnectBridge = null;
    debugPairApi = null;
  });

  group('附近連線引導互動與信任邊界', () {
    testWidgets('正式版不支援橋接時不開啟任何頁面，入口隱藏', (tester) async {
      expect(nearbyConnectEntryVisible(), isFalse);
      await _openNearby(tester, bridge: const UnsupportedConnectBridge(), phone: true, brightness: Brightness.light);
      expect(find.byType(NearbyConnectSheet), findsNothing);
      expect(find.text('附近服务器'), findsNothing);
    });

    testWidgets('手機使用右側滑入頁面，列出實例名、位址與「待验证」，點主機顯示兩條驗證路徑', (tester) async {
      final bridge = _makeBridge();
      await _openNearby(tester, bridge: bridge, phone: true, brightness: Brightness.light);
      expect(find.text('附近服务器'), findsOneWidget);
      expect(find.bySemanticsLabel('返回'), findsOneWidget);
      expect(find.text('Tap-Code-8K2M'), findsOneWidget);
      expect(find.text('192.168.1.24:3443'), findsOneWidget);
      expect(find.text('待验证'), findsNWidgets(2));

      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      expect(find.text('扫描配对码'), findsOneWidget);
      expect(find.text('逐组核对指纹'), findsOneWidget);
    });

    testWidgets('嚴格依序逐組核對（點他組只檢視無法跳組）、未啟用傳輸橋接時停在已驗證頁且零配對請求', (tester) async {
      final seenTransports = _assertBridgedPairApi();

      final bridge = _makeBridge();
      final connected = <(Server, bool)>[];
      await _openNearby(tester, bridge: bridge, phone: true, brightness: Brightness.light, connected: connected);

      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('逐组核对指纹'));
      await tester.pumpAndSettle();

      expect(find.text(nearbyManualVerifyNotice), findsOneWidget);
      expect(find.text('第 1 组，共 8 组'), findsAtLeastNWidgets(1));
      expect(find.text('已确认 0 / 8'), findsOneWidget);
      expect(find.textContaining('全部确认'), findsNothing);
      expect(enabled(tester, '验证并配对'), isFalse);

      final expectedGroups = fingerprintGroupsFromBase64Url(_samplePin)!;
      for (final group in expectedGroups) {
        expect(find.text(group), findsAtLeastNWidgets(1));
      }

      // 點「复制完整指纹」不推進進度。
      await tester.tap(find.text('复制完整指纹'));
      await tester.pump();
      expect(find.text('已确认 0 / 8'), findsOneWidget);

      // 點第 5 組格子只切換檢視焦點：「本组一致」停用、不可跳組確認。
      await tester.tap(find.text(expectedGroups[4]));
      await tester.pump();
      expect(find.text('请按顺序核对第 1 组'), findsOneWidget);
      expect(enabled(tester, '本组一致'), isFalse);
      await tester.tap(find.text('回到第 1 组'));
      await tester.pump();
      expect(enabled(tester, '本组一致'), isTrue);

      // 依序確認 1..7 組，「验证并配对」仍停用。
      for (var i = 0; i < 7; i++) {
        await tester.ensureVisible(find.text('本组一致'));
        await tester.tap(find.text('本组一致'));
        await tester.pumpAndSettle();
        expect(find.text('已确认 ${i + 1} / 8'), findsOneWidget);
        expect(enabled(tester, '验证并配对'), isFalse);
      }

      // 確認第 8 組後啟用「验证并配对」。
      await tester.ensureVisible(find.text('本组一致'));
      await tester.tap(find.text('本组一致'));
      await tester.pumpAndSettle();
      expect(find.text('已核对全部 8 组'), findsOneWidget);
      expect(enabled(tester, '验证并配对'), isTrue);

      // 按「验证并配对」完成釘選握手，但正式版 UnsupportedBridge 不支援 nearby 傳輸時不建立 PairPhone、零請求！
      await tester.ensureVisible(find.text('验证并配对'));
      await tester.tap(find.text('验证并配对'));
      await tester.pumpAndSettle();
      expect(find.text('已验证服务器指纹'), findsOneWidget);
      // 顯示經正式釘選握手核對過的 SAN 名稱，而非未簽名廣播名。
      expect(find.textContaining('tap-8k2m-san.local'), findsOneWidget);
      expect(find.textContaining('暂不支持绑定指纹的附近传输通道'), findsOneWidget);
      expect(find.byType(PairPhone), findsNothing);
      expect(seenTransports, isEmpty);
      expect(connected, isEmpty);

      // 離開頁面後也一定呼叫 abort 釋放探測。
      await tester.tap(find.bySemanticsLabel('返回'));
      await tester.pumpAndSettle();
      expect(bridge.nearby.abortedProbeIds, ['probe-1']);
    });

    testWidgets('手動配對與後續連線一律經 transportFor 走核對句柄，絕不碰預設 client', (tester) async {
      final seenTransports = _assertBridgedPairApi();
      final bridge = _makeBridge();
      debugConnectBridge = bridge;
      final transportBridge = _makeTransportBridge(backendId: 'backend-manual-nearby', nearby: bridge.nearby);
      debugTransportBridge = transportBridge;

      final store = MemoryStore();
      final servers = Servers(store);
      await servers.load();
      final connected = <(Server, bool)>[];
      await _openNearby(
        tester,
        bridge: bridge,
        servers: servers,
        phone: true,
        brightness: Brightness.light,
        connected: connected,
      );

      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('逐组核对指纹'));
      await tester.pumpAndSettle();
      for (var i = 0; i < 8; i++) {
        await tester.ensureVisible(find.text('本组一致'));
        await tester.tap(find.text('本组一致'));
        await tester.pumpAndSettle();
      }
      await tester.ensureVisible(find.text('验证并配对'));
      await tester.tap(find.text('验证并配对'));
      await tester.pumpAndSettle();

      // 輸入 8 位短碼配對，claim／collect／info 全走假橋接的 nearby-handle-1。
      await tester.enterText(find.byType(EditableText), 'ABCD-2345');
      await tester.pump();
      await tester.ensureVisible(find.text('配对'));
      await tester.tap(find.text('配对'));
      await tester.pumpAndSettle();

      expect(seenTransports, isNotEmpty);
      expect(transportBridge.requests.map((r) => '${r.method} ${r.url.path}').toList(), [
        'POST /api/v1/pair/claim',
        'POST /api/v1/pair/collect',
        'GET /api/v1/info',
      ]);
      expect(
        transportBridge.routes,
        everyElement(
          const BridgeRoute(
            kind: BridgeRouteKind.nearby,
            handle: 'nearby-handle-1',
            origin: 'https://192.168.1.24:3443',
          ),
        ),
      );
      expect(connected, hasLength(1));
      final (server, remember) = connected.single;
      expect(remember, isTrue);
      expect(server.address, isEmpty);
      expect(server.connectAddress, 'https://192.168.1.24:3443');
      expect(server.nearbyRoute?.routeHandle, 'nearby-handle-1');

      // 後續透過 Server.transport 建立的 Api 同樣沿同一 BridgeRoute 送出，絕不直連。
      final followUpApi = Api(server.connectAddress, server.token, '/api/v1', server.transport);
      final info = await Info.read(followUpApi);
      expect(info.backendId, 'backend-manual-nearby');
      expect(
        transportBridge.routes.last,
        const BridgeRoute(kind: BridgeRouteKind.nearby, handle: 'nearby-handle-1', origin: 'https://192.168.1.24:3443'),
      );
    });

    testWidgets('恢復配對進度：橋接支援且有執行期句柄時走 BridgeRoute；重開無句柄或不支援時立即清除、絕不退回直連', (tester) async {
      final seenTransports = _assertBridgedPairApi();

      // 1) 正式版 UnsupportedBridge 不支援 nearby：立即清除帶 pin 進度、零請求。
      final unsupportedServers = Servers(MemoryStore());
      await unsupportedServers.load();
      await unsupportedServers.keepPairing(
        PairingProgress.start(
          'https://192.168.1.24:3443',
          'ABCD2345',
          _fixedNow,
          routeType: 'nearby',
          routeKey: 'nearby:svc-lan-1',
          spkiSha256: _samplePin,
          routeHandle: 'nearby-handle-resume',
          verifiedName: 'tap-8k2m-san.local',
        ).collected(Credential('tok-1', 'dev-1')),
      );
      await phone(tester);
      await tester.pumpWidget(
        wrap(LoginPage(key: UniqueKey(), servers: unsupportedServers, onConnect: (_, _) {}), Brightness.light),
      );
      await tester.pumpAndSettle();
      expect(find.byType(PairPhone), findsNothing);
      expect(find.text('访问凭据'), findsOneWidget);
      expect(seenTransports, isEmpty);
      expect(unsupportedServers.pairing, isNull);

      // 2) 啟用假橋接但為 App 重開從磁碟讀回（無 routeHandle）：同樣立即清除，絕不直連。
      final connectBridge = _makeBridge();
      debugConnectBridge = connectBridge;
      final transportBridge = _makeTransportBridge(
        backendId: 'backend-resumed',
        extraBound: const {'nearby-handle-resume': 'https://192.168.1.24:3443'},
      );
      debugTransportBridge = transportBridge;
      final missingHandleStore = MemoryStore(
        const [],
        PairingProgress.start(
          'https://192.168.1.24:3443',
          'ABCD2345',
          _fixedNow,
          routeType: 'nearby',
          routeKey: 'nearby:svc-lan-1',
          spkiSha256: _samplePin,
        ).collected(Credential('tok-1', 'dev-1')),
      );
      final missingHandleServers = Servers(missingHandleStore);
      await missingHandleServers.load();
      await tester.pumpWidget(
        wrap(LoginPage(key: UniqueKey(), servers: missingHandleServers, onConnect: (_, _) {}), Brightness.light),
      );
      await tester.pumpAndSettle();
      expect(find.byType(PairPhone), findsNothing);
      expect(transportBridge.requests, isEmpty);
      expect(missingHandleServers.pairing, isNull);

      // 3) 同一次啟動期間記憶體中保有核對句柄：自動沿 BridgeRoute 完成 /info，絕不碰預設 client。
      final resumedServers = Servers(MemoryStore());
      await resumedServers.load();
      await resumedServers.keepPairing(
        PairingProgress.start(
          'https://192.168.1.24:3443',
          'ABCD2345',
          _fixedNow,
          routeType: 'nearby',
          routeKey: 'nearby:svc-lan-1',
          spkiSha256: _samplePin,
          routeHandle: 'nearby-handle-resume',
          verifiedName: 'tap-8k2m-san.local',
          expectedBackendId: 'backend-resumed',
        ).collected(Credential('tok-resumed', 'dev-resumed')),
      );
      final resumedConnected = <(Server, bool)>[];
      await tester.pumpWidget(
        wrap(
          LoginPage(
            key: UniqueKey(),
            servers: resumedServers,
            onConnect: (server, remember) => resumedConnected.add((server, remember)),
          ),
          Brightness.light,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(seenTransports, isNotEmpty);
      expect(transportBridge.requests.map((r) => '${r.method} ${r.url.path}').toList(), ['GET /api/v1/info']);
      expect(transportBridge.routes, [
        const BridgeRoute(
          kind: BridgeRouteKind.nearby,
          handle: 'nearby-handle-resume',
          origin: 'https://192.168.1.24:3443',
        ),
      ]);
      expect(resumedConnected, hasLength(1));
      final (resumedServer, _) = resumedConnected.single;
      expect(resumedServer.address, isEmpty);
      expect(resumedServer.connectAddress, 'https://192.168.1.24:3443');
      expect(resumedServer.nearbyRoute?.routeHandle, 'nearby-handle-resume');
      expect(resumedServer.nearbyRoute?.verifiedName, 'tap-8k2m-san.local');
      expect(resumedServers.pairing, isNull);
    });

    testWidgets('候選或 pin 改變後舊句柄立即作廢，重新核對取得新句柄且絕不沿用舊句柄', (tester) async {
      _assertBridgedPairApi();
      final bridge = _makeBridge();
      debugConnectBridge = bridge;
      final transportBridge = _makeTransportBridge(backendId: 'backend-reverify', nearby: bridge.nearby);
      debugTransportBridge = transportBridge;

      final connected = <(Server, bool)>[];
      await _openNearby(tester, bridge: bridge, phone: true, brightness: Brightness.light, connected: connected);

      // 第一輪完成 8 組核對拿到 nearby-handle-1，停在配對碼輸入頁。
      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('逐组核对指纹'));
      await tester.pumpAndSettle();
      for (var i = 0; i < 8; i++) {
        await tester.ensureVisible(find.text('本组一致'));
        await tester.tap(find.text('本组一致'));
        await tester.pumpAndSettle();
      }
      await tester.ensureVisible(find.text('验证并配对'));
      await tester.tap(find.text('验证并配对'));
      await tester.pumpAndSettle();
      expect(find.text('已验证服务器指纹'), findsOneWidget);
      expect(bridge.nearby.issuedHandles.keys, ['nearby-handle-1']);

      // 尚未配對前，候選換新 IP 且換了新 pin：立即清除進度與舊句柄退回清單。
      bridge.nearby.fingerprintsByServiceId['svc-lan-1'] = _pinB;
      bridge.nearby.emitCandidates(const [
        NearbyCandidate(serviceId: 'svc-lan-1', instanceName: 'Tap-Code-8K2M', host: '192.168.1.99', port: 3443),
      ]);
      await tester.pumpAndSettle();
      expect(find.textContaining('核对进度已清除'), findsOneWidget);
      expect(bridge.nearby.isHandleValid('nearby-handle-1'), isFalse);

      // 照新候選與新 pin 重新完成 8 組核對：核發 nearby-handle-2，後續配對只帶 nearby-handle-2。
      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('逐组核对指纹'));
      await tester.pumpAndSettle();
      for (var i = 0; i < 8; i++) {
        await tester.ensureVisible(find.text('本组一致'));
        await tester.tap(find.text('本组一致'));
        await tester.pumpAndSettle();
      }
      await tester.ensureVisible(find.text('验证并配对'));
      await tester.tap(find.text('验证并配对'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), 'WXYZ-6789');
      await tester.pump();
      await tester.ensureVisible(find.text('配对'));
      await tester.tap(find.text('配对'));
      await tester.pumpAndSettle();

      expect(connected, hasLength(1));
      expect(connected.single.$1.nearbyRoute?.routeHandle, 'nearby-handle-2');
      expect(connected.single.$1.nearbyRoute?.spkiSha256, _pinB);
      expect(connected.single.$1.connectAddress, 'https://192.168.1.99:3443');
      expect(transportBridge.routes, isNotEmpty);
      expect(transportBridge.routes.any((r) => r.handle == 'nearby-handle-1'), isFalse);
      expect(
        transportBridge.routes,
        everyElement(
          const BridgeRoute(
            kind: BridgeRouteKind.nearby,
            handle: 'nearby-handle-2',
            origin: 'https://192.168.1.99:3443',
          ),
        ),
      );
    });

    testWidgets('配對遇 pin_mismatch 或 unsupported 立即停止、不重試並顯示對應文案', (tester) async {
      // 1) 假橋接回傳 pin_mismatch：Api 保留代碼且 transient=false，PairPhone 只送 1 次就停止並顯示對應文案。
      final pinMismatchBridge = FakeBridge(
        supported: const {BridgeRouteKind.nearby},
        reply: (request, _) => throw TransportError.coded('pin_mismatch', uri: request.url),
      )..bound['h-pin-err'] = 'https://192.168.1.24:3443';
      debugConnectBridge = _makeBridge();
      debugTransportBridge = pinMismatchBridge;
      await phone(tester);
      await tester.pumpWidget(
        wrap(
          PairPhone(
            key: UniqueKey(),
            address: 'https://192.168.1.24:3443',
            code: 'ABCD2345',
            phone: true,
            routeType: 'nearby',
            routeKey: 'nearby:svc-lan-1',
            spkiSha256: _samplePin,
            routeHandle: 'h-pin-err',
            transportRoute: const BridgeRoute(
              kind: BridgeRouteKind.nearby,
              handle: 'h-pin-err',
              origin: 'https://192.168.1.24:3443',
            ),
            onConnect: (_) => fail('指紋不一致不得連上'),
            onCancel: () {},
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      // 推進時間確認絕不進入重試迴圈。
      await tester.pump(const Duration(seconds: 10));
      expect(pinMismatchBridge.requests, hasLength(1));
      expect(find.text(transportMessages['pin_mismatch']!), findsOneWidget);

      // 2) 不支援橋接（UnsupportedBridge）：transportFor 回 BlockedTransport，PairPhone 立即停止且 0 網路請求。
      debugTransportBridge = null;
      debugConnectBridge = null;
      await tester.pumpWidget(
        wrap(
          PairPhone(
            key: UniqueKey(),
            address: 'https://192.168.1.24:3443',
            code: 'ABCD2345',
            phone: true,
            routeType: 'nearby',
            routeKey: 'nearby:svc-lan-1',
            spkiSha256: _samplePin,
            routeHandle: 'h-unsupported',
            transportRoute: const BridgeRoute(
              kind: BridgeRouteKind.nearby,
              handle: 'h-unsupported',
              origin: 'https://192.168.1.24:3443',
            ),
            onConnect: (_) => fail('不支援時不得連上'),
            onCancel: () {},
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 10));
      expect(find.text(transportMessages['unsupported']!), findsOneWidget);
    });

    testWidgets('競態 1：inspecting 時取消，回來的探測立即 abort、不跳回核對頁且零配對請求', (tester) async {
      final inspectGate = Completer<void>();
      final bridge = _makeBridge(inspectGate: (_) => inspectGate.future);
      final transportBridge = _makeTransportBridge(backendId: 'srv-1');
      debugTransportBridge = transportBridge;
      await _openNearby(tester, bridge: bridge, phone: true, brightness: Brightness.light);

      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('逐组核对指纹'));
      await tester.pump();
      expect(find.text('正在获取服务器指纹…'), findsOneWidget);

      // 探測尚未回來就按取消。
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('Tap-Code-8K2M'), findsOneWidget);

      // 探測隨後回來：必須立即 abort 且不復活成核對頁。
      inspectGate.complete();
      await tester.pumpAndSettle();
      expect(bridge.nearby.abortedProbeIds, ['probe-1']);
      expect(find.text('已确认 0 / 8'), findsNothing);
      expect(transportBridge.requests, isEmpty);
    });

    testWidgets('競態 2：inspecting 時候選變更，回來的探測立即 abort 並清空進度退回清單', (tester) async {
      final inspectGate = Completer<void>();
      final bridge = _makeBridge(inspectGate: (_) => inspectGate.future);
      await _openNearby(tester, bridge: bridge, phone: true, brightness: Brightness.light);

      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('逐组核对指纹'));
      await tester.pump();

      bridge.nearby.emitCandidates(const [
        NearbyCandidate(serviceId: 'svc-lan-1', instanceName: 'Tap-Code-8K2M', host: '192.168.1.99', port: 3443),
      ]);
      await tester.pumpAndSettle();
      expect(find.textContaining('核对进度已清除'), findsOneWidget);

      inspectGate.complete();
      await tester.pumpAndSettle();
      expect(bridge.nearby.abortedProbeIds, ['probe-1']);
      expect(find.text('已确认 0 / 8'), findsNothing);
    });

    testWidgets('競態 3：「验证并配对」途中候選變更，回來的確認立即 abort、不進入配對', (tester) async {
      final lastConfirmGate = Completer<void>();
      final bridge = _makeBridge(
        confirmGate: (_, groupIndex) async {
          if (groupIndex == 7) await lastConfirmGate.future;
        },
      );
      await _openNearby(tester, bridge: bridge, phone: true, brightness: Brightness.light);

      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('逐组核对指纹'));
      await tester.pumpAndSettle();
      for (var i = 0; i < 8; i++) {
        await tester.ensureVisible(find.text('本组一致'));
        await tester.tap(find.text('本组一致'));
        await tester.pumpAndSettle();
      }
      await tester.ensureVisible(find.text('验证并配对'));
      await tester.tap(find.text('验证并配对'));
      await tester.pump();

      // 第 8 組正式釘選握手進行中，候選換 IP。
      bridge.nearby.emitCandidates(const [
        NearbyCandidate(serviceId: 'svc-lan-1', instanceName: 'Tap-Code-8K2M', host: '192.168.1.77', port: 3443),
      ]);
      await tester.pumpAndSettle();
      lastConfirmGate.complete();
      await tester.pumpAndSettle();

      expect(bridge.nearby.abortedProbeIds, contains('probe-1'));
      expect(find.text('已验证服务器指纹'), findsNothing);
      expect(find.byType(PairPhone), findsNothing);
    });

    testWidgets('競態 4：取消 A 改選 B（A 探測慢回來），A 探測立即 abort 且絕不錯綁成 B 位址配 A pin', (tester) async {
      final gateA = Completer<void>();
      final bridge = _makeBridge(
        inspectGate: (candidate) async {
          if (candidate.serviceId == 'svc-lan-1') await gateA.future;
        },
      );
      await _openNearby(tester, bridge: bridge, phone: true, brightness: Brightness.light);

      // 選 A 開始探測，立刻取消。
      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('逐组核对指纹'));
      await tester.pump();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // 改選 B 開始探測並進入核對頁（畫面顯示 B 的指紋）。
      await tester.tap(find.text('Tap-Code-Q9P4'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('逐组核对指纹'));
      await tester.pumpAndSettle();
      final groupsB = fingerprintGroupsFromBase64Url(_pinB)!;
      expect(find.text(groupsB.first), findsAtLeastNWidgets(1));

      // A 探測遲到回來：必須被 abort 丟棄，畫面仍維持 B 的指紋！
      gateA.complete();
      await tester.pumpAndSettle();
      expect(bridge.nearby.abortedProbeIds, ['probe-2']);
      expect(find.text('Tap-Code-Q9P4'), findsOneWidget);
      expect(find.text(groupsB.first), findsAtLeastNWidgets(1));
    });

    testWidgets('第 8 組後正式釘選握手回 pinnedVerified=false 或 pin_mismatch 時立即阻擋，不進入配對', (tester) async {
      final bridge = _makeBridge(finalPinnedVerified: false);
      await _openNearby(tester, bridge: bridge, phone: true, brightness: Brightness.light);

      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('逐组核对指纹'));
      await tester.pumpAndSettle();
      for (var i = 0; i < 8; i++) {
        await tester.ensureVisible(find.text('本组一致'));
        await tester.tap(find.text('本组一致'));
        await tester.pumpAndSettle();
      }
      await tester.ensureVisible(find.text('验证并配对'));
      await tester.tap(find.text('验证并配对'));
      await tester.pumpAndSettle();

      expect(find.text(connectErrorMessage(ConnectErrorCode.pinMismatch)), findsOneWidget);
      expect(find.textContaining('仍然连接'), findsNothing);
      expect(find.byType(PairPhone), findsNothing);
    });

    testWidgets('QR 路徑：verifyPin 回 pinnedVerified=false、缺句柄／缺 origin、pin 僅中段不同、authority 不符與 tailnet QR 皆阻擋', (
      tester,
    ) async {
      _assertBridgedPairApi();
      // 1) verifyPin 回 pinnedVerified=false 必須拒絕，不發配對請求。
      final transportBridge = _makeTransportBridge(backendId: 'srv-1');
      debugTransportBridge = transportBridge;
      final bridgeFalse = _makeBridge(qrPinnedVerified: false);
      debugConnectBridge = bridgeFalse;
      await _openNearby(
        tester,
        bridge: bridgeFalse,
        phone: true,
        brightness: Brightness.light,
        scanner: (_) async => PairingAppLink(
          schemaVersion: 1,
          backendId: 'srv-1',
          route: PairingAppLinkRoute.nearby,
          host: '192.168.1.24',
          port: 3443,
          code: '0123456789abcdef0123456789abcdef',
          expiresAt: _fixedNow.add(const Duration(minutes: 5)),
          spkiSha256: _samplePin,
        ),
      );
      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('扫描配对码'));
      await tester.pumpAndSettle();
      expect(bridgeFalse.nearby.verifyPinCalls, hasLength(1));
      expect(bridgeFalse.nearby.confirmedCalls, isEmpty); // QR 不冒充人工逐組確認！
      expect(find.text(connectErrorMessage(ConnectErrorCode.pinMismatch)), findsOneWidget);
      expect(transportBridge.requests, isEmpty);

      // 1b) verifyPin 回 pinnedVerified=true 但缺少 routeHandle 時同樣拒絕，絕不退回直連。
      final bridgeNoHandle = _makeBridge(omitRouteHandle: true);
      debugConnectBridge = bridgeNoHandle;
      await _openNearby(
        tester,
        bridge: bridgeNoHandle,
        phone: true,
        brightness: Brightness.light,
        scanner: (_) async => PairingAppLink(
          schemaVersion: 1,
          backendId: 'srv-1',
          route: PairingAppLinkRoute.nearby,
          host: '192.168.1.24',
          port: 3443,
          code: '0123456789abcdef0123456789abcdef',
          expiresAt: _fixedNow.add(const Duration(minutes: 5)),
          spkiSha256: _samplePin,
        ),
      );
      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('扫描配对码'));
      await tester.pumpAndSettle();
      expect(find.text(connectErrorMessage(ConnectErrorCode.pinMismatch)), findsOneWidget);
      expect(transportBridge.requests, isEmpty);

      // 1c) verifyPin 缺少合法 HTTPS origin 時同樣拒絕，絕不退回直連。
      final bridgeNoOrigin = _makeBridge(omitOrigin: true);
      debugConnectBridge = bridgeNoOrigin;
      await _openNearby(
        tester,
        bridge: bridgeNoOrigin,
        phone: true,
        brightness: Brightness.light,
        scanner: (_) async => PairingAppLink(
          schemaVersion: 1,
          backendId: 'srv-1',
          route: PairingAppLinkRoute.nearby,
          host: '192.168.1.24',
          port: 3443,
          code: '0123456789abcdef0123456789abcdef',
          expiresAt: _fixedNow.add(const Duration(minutes: 5)),
          spkiSha256: _samplePin,
        ),
      );
      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('扫描配对码'));
      await tester.pumpAndSettle();
      expect(find.text(connectErrorMessage(ConnectErrorCode.pinMismatch)), findsOneWidget);
      expect(transportBridge.requests, isEmpty);

      // 2) 首尾相同、僅中段不同的 pin 必須立即拒絕。
      final bridgeMid = _makeBridge();
      await _openNearby(
        tester,
        bridge: bridgeMid,
        phone: true,
        brightness: Brightness.light,
        scanner: (_) async => PairingAppLink(
          schemaVersion: 1,
          backendId: 'srv-1',
          route: PairingAppLinkRoute.nearby,
          host: '192.168.1.24',
          port: 3443,
          code: '0123456789abcdef0123456789abcdef',
          expiresAt: _fixedNow.add(const Duration(minutes: 5)),
          spkiSha256: _middleDiffPin,
        ),
      );
      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('扫描配对码'));
      await tester.pumpAndSettle();
      expect(bridgeMid.nearby.abortedProbeIds, ['probe-1']);
      expect(find.text(connectErrorMessage(ConnectErrorCode.pinMismatch)), findsOneWidget);

      // 3) QR authority 與候選位址不符：直接提示不符且不探測。
      final bridgeMismatchAddr = _makeBridge();
      await _openNearby(
        tester,
        bridge: bridgeMismatchAddr,
        phone: true,
        brightness: Brightness.light,
        scanner: (_) async => PairingAppLink(
          schemaVersion: 1,
          backendId: 'srv-1',
          route: PairingAppLinkRoute.nearby,
          host: '192.168.1.88',
          port: 3443,
          code: '0123456789abcdef0123456789abcdef',
          expiresAt: _fixedNow.add(const Duration(minutes: 5)),
          spkiSha256: _samplePin,
        ),
      );
      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('扫描配对码'));
      await tester.pumpAndSettle();
      expect(bridgeMismatchAddr.nearby.inspectedServiceIds, isEmpty);
      expect(find.textContaining('二维码中的地址与所选设备不一致'), findsOneWidget);

      // 4) 掃到 tailnet QR 給明確文案而非指紋不一致。
      final bridgeTailnet = _makeBridge();
      await _openNearby(
        tester,
        bridge: bridgeTailnet,
        phone: true,
        brightness: Brightness.light,
        scanner: (_) async => PairingAppLink(
          schemaVersion: 1,
          backendId: 'srv-1',
          route: PairingAppLinkRoute.tailnet,
          host: 'box.tail1234.ts.net',
          port: 443,
          code: '0123456789abcdef0123456789abcdef',
          expiresAt: _fixedNow.add(const Duration(minutes: 5)),
        ),
      );
      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('扫描配对码'));
      await tester.pumpAndSettle();
      expect(find.text('请扫描附近连接的配对二维码'), findsOneWidget);
    });

    testWidgets('QR 成功路徑：經 transportFor 走核對句柄、核對 backendId、採釘選 SAN 名稱、保留手動網址並支援不記住', (tester) async {
      _assertBridgedPairApi();
      // 1) backendId 不符時中止配對，不呼叫 onConnect 也不改動 Servers。
      final badConnected = <(Server, bool)>[];
      final bridgeBadId = _makeBridge();
      debugConnectBridge = bridgeBadId;
      final badTransport = _makeTransportBridge(backendId: 'unexpected-backend', nearby: bridgeBadId.nearby);
      debugTransportBridge = badTransport;
      await _openNearby(
        tester,
        bridge: bridgeBadId,
        phone: true,
        brightness: Brightness.light,
        connected: badConnected,
        scanner: (_) async => PairingAppLink(
          schemaVersion: 1,
          backendId: 'expected-backend',
          route: PairingAppLinkRoute.nearby,
          host: '192.168.1.24',
          port: 3443,
          code: '0123456789abcdef0123456789abcdef',
          expiresAt: _fixedNow.add(const Duration(minutes: 5)),
          spkiSha256: _samplePin,
        ),
      );
      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('扫描配对码'));
      await tester.pumpAndSettle();
      expect(find.textContaining('服务器身份与配对信息不一致'), findsOneWidget);
      expect(badConnected, isEmpty);
      expect(
        badTransport.routes,
        everyElement(
          const BridgeRoute(
            kind: BridgeRouteKind.nearby,
            handle: 'nearby-handle-1',
            origin: 'https://192.168.1.24:3443',
          ),
        ),
      );

      // 2) backendId 一致 + initialRemember=false：合併進既有手動伺服器保留原手動網址，且不記住時不寫入 Store。
      final store = MemoryStore([
        const Server(
          id: 'expected-backend',
          name: '工作站',
          address: 'https://manual.example.com',
          token: 'tok-old',
          device: 'dev-old',
          selected: true,
        ),
      ]);
      final servers = Servers(store);
      await servers.load();
      final okConnected = <(Server, bool, RouteBindingProof)>[];
      final bridgeOk = _makeBridge();
      debugConnectBridge = bridgeOk;
      final okTransport = _makeTransportBridge(backendId: 'expected-backend', nearby: bridgeOk.nearby);
      debugTransportBridge = okTransport;
      await _openNearby(
        tester,
        bridge: bridgeOk,
        servers: servers,
        phone: true,
        brightness: Brightness.light,
        initialRemember: false,
        connectedWithProof: okConnected,
        scanner: (_) async => PairingAppLink(
          schemaVersion: 1,
          backendId: 'expected-backend',
          route: PairingAppLinkRoute.nearby,
          host: '192.168.1.24',
          port: 3443,
          code: '0123456789abcdef0123456789abcdef',
          expiresAt: _fixedNow.add(const Duration(minutes: 5)),
          spkiSha256: _samplePin,
        ),
      );
      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('扫描配对码'));
      await tester.pumpAndSettle();

      expect(okTransport.requests.map((r) => '${r.method} ${r.url.path}').toList(), [
        'POST /api/v1/pair/claim',
        'POST /api/v1/pair/collect',
        'GET /api/v1/info',
      ]);
      expect(
        okTransport.routes,
        everyElement(
          const BridgeRoute(
            kind: BridgeRouteKind.nearby,
            handle: 'nearby-handle-1',
            origin: 'https://192.168.1.24:3443',
          ),
        ),
      );
      expect(okConnected, hasLength(1));
      final (newServer, remember, proof) = okConnected.single;
      expect(remember, isFalse);
      // 附近配對產生的 Server 不把 LAN IP 塞入 Server.address，且 verifiedName 取釘選 SAN 主機名並帶核對句柄。
      expect(newServer.address, isEmpty);
      expect(newServer.connectAddress, 'https://192.168.1.24:3443');
      expect(newServer.nearbyRoute?.verifiedName, 'tap-8k2m-san.local');
      expect(newServer.nearbyRoute?.routeHandle, 'nearby-handle-1');
      expect(bridgeOk.nearby.abortedProbeIds, ['probe-1']);
      // R3：完成配對並 abort 探測後，已核發的 routeHandle 仍保持有效，後續連線照常成功。
      expect(bridgeOk.nearby.isHandleValid('nearby-handle-1'), isTrue);
      final afterAbortInfo = await Info.read(
        Api(newServer.connectAddress, newServer.token, '/api/v1', newServer.transport),
      );
      expect(afterAbortInfo.backendId, 'expected-backend');

      // R5：對既有手動伺服器併入非手動路徑若省略 proof 必須拒絕；提供有效 proof 才允許合併且保留原手動網址。
      expect(() => servers.add(newServer, remember: remember), throwsStateError);
      await servers.add(newServer, remember: remember, proof: proof);
      final merged = servers.list.single;
      expect(merged.address, 'https://manual.example.com');
      expect(merged.manualRoute, const ManualServerRoute(address: 'https://manual.example.com'));
      expect(merged.nearbyRoute?.verifiedName, 'tap-8k2m-san.local');
      expect(merged.nearbyRoute?.routeHandle, 'nearby-handle-1');
      expect(await store.load(), isEmpty);
    });

    testWidgets('R2：QR 帶第 8.4 節 .local:port 對候選 IP，SAN 相符通過、另一台 .local 拒絕', (tester) async {
      _assertBridgedPairApi();
      // 1) 候選回報 IP（192.168.1.24:3443），QR 帶對應服務的 .local（tap-8k2m-san.local:3443）→ 通過並完成配對。
      final okConnected = <(Server, bool, RouteBindingProof)>[];
      final bridgeOk = _makeBridge();
      debugConnectBridge = bridgeOk;
      final okTransport = _makeTransportBridge(backendId: 'backend-local-ok', nearby: bridgeOk.nearby);
      debugTransportBridge = okTransport;
      await _openNearby(
        tester,
        bridge: bridgeOk,
        phone: true,
        brightness: Brightness.light,
        connectedWithProof: okConnected,
        scanner: (_) async => PairingAppLink(
          schemaVersion: 1,
          backendId: 'backend-local-ok',
          route: PairingAppLinkRoute.nearby,
          host: 'tap-8k2m-san.local',
          port: 3443,
          code: '0123456789abcdef0123456789abcdef',
          expiresAt: _fixedNow.add(const Duration(minutes: 5)),
          spkiSha256: _samplePin,
        ),
      );
      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('扫描配对码'));
      await tester.pumpAndSettle();
      expect(okConnected, hasLength(1));
      expect(okConnected.single.$1.connectAddress, 'https://192.168.1.24:3443');
      expect(okConnected.single.$1.nearbyRoute?.verifiedName, 'tap-8k2m-san.local');

      // 2) 候選回報 IP，QR 帶另一台服務的 .local（other-box.local:3443）→ 握手後比對不符，立即 abort 且零配對請求。
      final badConnected = <(Server, bool)>[];
      final bridgeBad = _makeBridge();
      debugConnectBridge = bridgeBad;
      final badTransport = _makeTransportBridge(backendId: 'backend-local-ok', nearby: bridgeBad.nearby);
      debugTransportBridge = badTransport;
      await _openNearby(
        tester,
        bridge: bridgeBad,
        phone: true,
        brightness: Brightness.light,
        connected: badConnected,
        scanner: (_) async => PairingAppLink(
          schemaVersion: 1,
          backendId: 'backend-local-ok',
          route: PairingAppLinkRoute.nearby,
          host: 'other-box.local',
          port: 3443,
          code: '0123456789abcdef0123456789abcdef',
          expiresAt: _fixedNow.add(const Duration(minutes: 5)),
          spkiSha256: _samplePin,
        ),
      );
      await tester.tap(find.text('Tap-Code-8K2M'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('扫描配对码'));
      await tester.pumpAndSettle();
      expect(find.textContaining('二维码中的地址与所选设备不一致'), findsOneWidget);
      expect(bridgeBad.nearby.abortedProbeIds, ['probe-1']);
      expect(badTransport.requests, isEmpty);
      expect(badConnected, isEmpty);
    });

    testWidgets('R1 與 R4：需要重新驗證時可切回原網址、橋接不支援隱藏重驗；純附近紀錄裝置頁與標注提示不支援', (tester) async {
      // 1) ServerSwitch：作用中路徑為附近且無句柄（重開後）→ 顯示「需要重新验证」與「改用原网址」；
      //    橋接不支援時隱藏「重新验证」；注入假橋接後顯示「重新验证」；點擊「改用原网址」切回手動。
      final server = Server(
        id: 'backend-r1',
        name: '工作站',
        address: 'https://manual.example.com',
        token: 'tok-1',
        selected: true,
        routes: [
          const ManualServerRoute(address: 'https://manual.example.com'),
          NearbyServerRoute(
            serviceId: 'svc-lan-1',
            verifiedName: 'tap-8k2m-san.local',
            spkiSha256: _samplePin,
            lastAddress: 'https://192.168.1.24:3443',
          ),
        ],
        activeRouteKey: 'nearby:svc-lan-1',
      );
      final servers = Servers(MemoryStore([server]));
      await servers.load();
      await phone(tester);

      // 正式版橋接不支援：隱藏「重新验证」，但保留「改用原网址」。
      await tester.pumpWidget(
        wrap(ServerSwitch(key: UniqueKey(), servers: servers, link: Link.offline), Brightness.light),
      );
      await tester.pumpAndSettle();
      expect(find.text('需要重新验证'), findsOneWidget);
      expect(find.text('改用原网址'), findsOneWidget);
      expect(find.text('重新验证'), findsNothing);

      // 注入假橋接：顯示「重新验证」。
      debugConnectBridge = _makeBridge();
      await tester.pumpWidget(
        wrap(ServerSwitch(key: UniqueKey(), servers: servers, link: Link.offline), Brightness.light),
      );
      await tester.pumpAndSettle();
      expect(find.text('重新验证'), findsOneWidget);

      // 點「改用原网址」：立即切回 manual 並解除 needsReverify。
      await tester.tap(find.text('改用原网址'));
      await tester.pumpAndSettle();
      expect(servers.active?.activeRouteKey, 'manual');
      expect(servers.active?.needsReverify, isFalse);

      // 2) R4：純附近紀錄（address 為空）在裝置頁不產生無效 `/#/pair/` QR，在檔案標注提示不支援。
      final nearbyOnly = Server(
        id: 'backend-r4',
        name: '純附近主機',
        address: '',
        token: 'tok-lan',
        selected: true,
        routes: [
          NearbyServerRoute(
            serviceId: 'svc-lan-1',
            verifiedName: 'tap-8k2m-san.local',
            spkiSha256: _samplePin,
            lastAddress: 'https://192.168.1.24:3443',
            routeHandle: 'nearby-handle-r4',
          ),
        ],
        activeRouteKey: 'nearby:svc-lan-1',
      );
      final transportBridge = _makeTransportBridge(
        backendId: 'backend-r4',
        extraBound: const {'nearby-handle-r4': 'https://192.168.1.24:3443'},
      );
      debugTransportBridge = transportBridge;
      final r4Servers = Servers(MemoryStore([nearbyOnly]));
      await r4Servers.load();
      final workspace = Workspace(r4Servers);
      addTearDown(workspace.dispose);
      final prefs = Prefs.memory();
      final controller = SettingsController(workspace: workspace, servers: r4Servers, prefs: prefs, touch: true);
      addTearDown(controller.dispose);
      expect(nearbyOnly.displayAddress, 'https://192.168.1.24:3443');

      await controller.loadInfo();

      await tester.pumpWidget(
        KeyedSubtree(
          key: UniqueKey(),
          child: wrap(
            SettingsScope(
              controller: controller,
              child: const SingleChildScrollView(child: DevicePage()),
            ),
            Brightness.light,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('请在服务器本机或原网址生成二维码'), findsOneWidget);
      expect(find.text('生成二维码'), findsNothing);

      // FileAnnotator 在橋接路徑下直接提示不支援，不送出任何 /preview 請求。
      transportBridge.requests.clear();
      await tester.pumpWidget(
        KeyedSubtree(
          key: UniqueKey(),
          child: wrap(
            FileAnnotator(
              space: workspace.spaces.first,
              session: 's1',
              path: 'index.html',
              mobile: true,
              onFeedback: (_) async => true,
              onClose: () {},
            ),
            Brightness.light,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('当前连接方式暂不支持网页标注，请通过原网址连接后再试'), findsOneWidget);
      expect(transportBridge.requests, isEmpty);
    });
  });

  // ── 黃金截圖測試：5 狀態 × 手機 390×844 & 電腦 1280×860 × 淺色 & 深色 ──
  group('附近連線與逐組核對黃金截圖', () {
    for (final phoneMode in [true, false]) {
      final device = phoneMode ? 'phone' : 'desktop';
      for (final brightness in lightOnly) {
        final mode = brightness.name;

        testWidgets('候選清單（$device · $mode）', (tester) async {
          final bridge = _makeBridge();
          await _openNearby(tester, bridge: bridge, phone: phoneMode, brightness: brightness);
          await tester.tap(find.text('Tap-Code-8K2M'));
          await tester.pumpAndSettle();
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile('goldens/nearby_candidates_${device}_$mode.png'),
          );
        });

        testWidgets('逐組核對進行中（$device · $mode）', (tester) async {
          final bridge = _makeBridge();
          await _openNearby(tester, bridge: bridge, phone: phoneMode, brightness: brightness);
          await tester.tap(find.text('Tap-Code-8K2M'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('逐组核对指纹'));
          await tester.pumpAndSettle();
          for (var i = 0; i < 3; i++) {
            await tester.ensureVisible(find.text('本组一致'));
            await tester.tap(find.text('本组一致'));
            await tester.pumpAndSettle();
          }
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile('goldens/nearby_verify_progress_${device}_$mode.png'),
          );
        });

        testWidgets('逐組核對全部確認（$device · $mode）', (tester) async {
          final bridge = _makeBridge();
          await _openNearby(tester, bridge: bridge, phone: phoneMode, brightness: brightness);
          await tester.tap(find.text('Tap-Code-8K2M'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('逐组核对指纹'));
          await tester.pumpAndSettle();
          for (var i = 0; i < 8; i++) {
            await tester.ensureVisible(find.text('本组一致'));
            await tester.tap(find.text('本组一致'));
            await tester.pumpAndSettle();
          }
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile('goldens/nearby_verify_all_${device}_$mode.png'),
          );
        });

        testWidgets('指紋不一致狀態（$device · $mode）', (tester) async {
          final bridge = _makeBridge();
          await _openNearby(tester, bridge: bridge, phone: phoneMode, brightness: brightness);
          await tester.tap(find.text('Tap-Code-8K2M'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('逐组核对指纹'));
          await tester.pumpAndSettle();
          await tester.ensureVisible(find.text('不一致'));
          await tester.tap(find.text('不一致'));
          await tester.pumpAndSettle();
          await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/nearby_mismatch_${device}_$mode.png'));
        });

        testWidgets('錯誤狀態 local_network_denied（$device · $mode）', (tester) async {
          final bridge = _makeBridge(browseError: ConnectBridgeException(ConnectErrorCode.localNetworkDenied));
          await _openNearby(tester, bridge: bridge, phone: phoneMode, brightness: brightness);
          await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/nearby_error_${device}_$mode.png'));
        });
      }
    }
  });
}
