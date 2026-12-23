// 伺服器多路徑模型（Server.routes[]）、舊資料相容、授權約束與 PairingProgress 信任邊界測試。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:tap_code/api/events.dart' show Link;
import 'package:tap_code/api/pairing.dart';
import 'package:tap_code/api/transport.dart';
import 'package:tap_code/logic/nearby_fingerprint.dart';
import 'package:tap_code/platform/connect_bridge.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';

import 'fake_connect_bridge.dart';
import 'transport_test.dart' show FakeBridge, FakeReply;

final _samplePin = encodeSpkiSha256Base64Url(List<int>.generate(32, (i) => i));
final _otherPin = encodeSpkiSha256Base64Url(List<int>.generate(32, (i) => 255 - i));

/// 模擬降級後的舊版 App 解析函式（只讀舊欄位，忽略新欄位）。
({String id, String address, String token, String device, bool selected}) _legacyParse(Map<String, dynamic> json) => (
  id: json['id'] as String,
  address: json['address'] as String,
  token: json['token'] as String,
  device: json['device'] as String? ?? '',
  selected: json['selected'] == true,
);

void main() {
  group('Server.routes[] 舊資料相容與序列化', () {
    test('舊格式 JSON（無 routes 與 activeRoute）可無損讀取且不破壞選擇與裝置資料', () {
      final legacyJson = <String, dynamic>{
        'id': 'backend-legacy-1',
        'name': '工作站',
        'address': 'https://work.example.com',
        'token': 'dev-token-1',
        'device': 'device-id-1',
        'icon': 'laptop',
        'selected': true,
      };
      final server = Server.fromJson(legacyJson);
      expect(server.id, 'backend-legacy-1');
      expect(server.name, '工作站');
      expect(server.address, 'https://work.example.com');
      expect(server.token, 'dev-token-1');
      expect(server.device, 'device-id-1');
      expect(server.icon, 'laptop');
      expect(server.selected, isTrue);
      expect(server.routes, isEmpty);
      expect(server.activeRouteKey, isNull);
      expect(server.effectiveRoutes, [const ManualServerRoute(address: 'https://work.example.com')]);
      expect(server.toJson().containsKey('routes'), isFalse);
      expect(server.toJson().containsKey('activeRoute'), isFalse);
    });

    test('完整往返序列化三種路徑，拒絕無效 SPKI pin 並忽略未知路徑類型', () {
      final server = Server(
        id: 'backend-multi-1',
        name: '開發機',
        address: 'https://dev.example.com',
        token: 'tok-1',
        device: 'dev-1',
        selected: true,
        activeRouteKey: 'nearby:svc-lan-1',
        routes: [
          const ManualServerRoute(address: 'https://dev.example.com'),
          const TailnetServerRoute(
            networkId: 'tailnet-abc',
            peerStableId: 'node-stable-42',
            host: 'dev-box.tail1234.ts.net',
            port: 8443,
          ),
          NearbyServerRoute(
            serviceId: 'svc-lan-1',
            verifiedName: 'tap-svc-lan-1.local',
            spkiSha256: _samplePin,
            lastAddress: 'https://192.168.1.24:3443',
          ),
        ],
      );

      final encoded = jsonEncode(server.toJson());
      final decodedMap = (jsonDecode(encoded) as Map).cast<String, dynamic>();
      (decodedMap['routes'] as List).addAll([
        {'type': 'future_mesh', 'endpoint': 'mesh://x'},
        {'type': 'tailnet', 'networkId': 'missing-host'},
        {'type': 'nearby', 'serviceId': 'bad', 'verifiedName': 'x.local', 'spkiSha256': 'not-32-bytes'},
        // lastAddress 非合法 https origin 時拒絕解析。
        {
          'type': 'nearby',
          'serviceId': 'bad-origin',
          'verifiedName': 'x.local',
          'spkiSha256': _samplePin,
          'lastAddress': '192.168.1.24:3443',
        },
        {
          'type': 'nearby',
          'serviceId': 'http-origin',
          'verifiedName': 'x.local',
          'spkiSha256': _samplePin,
          'lastAddress': 'http://192.168.1.24:3443',
        },
        'invalid-entry',
      ]);

      final restored = Server.fromJson(decodedMap);
      expect(restored.routes.length, 3);
      expect(restored.address, 'https://dev.example.com');
      expect(restored.tailnetRoute!.authority, 'dev-box.tail1234.ts.net:8443');
      expect(restored.nearbyRoute!.verifiedName, 'tap-svc-lan-1.local');
      expect(restored.nearbyRoute!.lastAddress, 'https://192.168.1.24:3443');
      expect(restored.activeRouteKey, 'nearby:svc-lan-1');
    });
  });

  group('Servers 同 backendId 合併路徑（保留手動網址、不建多台、授權約束與不記住）', () {
    test('合併 tailnet 與附近路徑後保留原手動 Server.address 與 ManualServerRoute，降級舊解析亦讀到原手動網址', () async {
      final store = MemoryStore([
        const Server(
          id: 'backend-a',
          name: '主機 A',
          address: 'https://a.example.com',
          token: 'tok-a',
          device: 'dev-a',
          icon: 'server',
          selected: true,
        ),
        const Server(id: 'backend-b', name: '主機 B', address: 'https://b.example.com', token: 'tok-b', device: 'dev-b'),
      ]);
      final servers = Servers(store);
      await servers.load();

      // 經 tailnet 配對同一 backend-a（須提供授權證明與新 token，非手動路徑不寫入 address）。
      await servers.add(
        const Server(
          id: 'backend-a',
          name: '主機 A',
          address: '',
          token: 'tok-a-2',
          device: 'dev-a-2',
          activeRouteKey: 'tailnet:net-1:node-1',
          routes: [TailnetServerRoute(networkId: 'net-1', peerStableId: 'node-1', host: 'a.tail1234.ts.net')],
        ),
        remember: true,
        proof: const TrustedQrRouteProof(code: '0123456789abcdef0123456789abcdef', expectedBackendId: 'backend-a'),
      );

      // 再經附近連線配對同一 backend-a（使用授權證明與新 token）。
      final nearbyServer = Server(
        id: 'backend-a',
        name: '主機 A',
        address: '',
        token: 'tok-a-3',
        device: 'dev-a-3',
        activeRouteKey: 'nearby:svc-a',
        routes: [
          NearbyServerRoute(
            serviceId: 'svc-a',
            verifiedName: 'tap-a.local',
            spkiSha256: _samplePin,
            lastAddress: 'https://192.168.1.10:3443',
          ),
        ],
      );
      await servers.add(
        nearbyServer,
        remember: true,
        proof: ManualVerifyRouteProof(probeId: 'probe-1', spkiSha256: _samplePin),
      );

      // 不建三台同名伺服器，且原手動網址 Server.address 與 ManualServerRoute 完整保留！
      expect(servers.list.map((s) => s.id).toList(), ['backend-a', 'backend-b']);
      final merged = servers.list.first;
      expect(merged.address, 'https://a.example.com');
      expect(merged.manualRoute, const ManualServerRoute(address: 'https://a.example.com'));
      expect(merged.selected, isTrue);
      expect(merged.icon, 'server');
      expect(merged.device, 'dev-a-3');
      expect(merged.routes.length, 3);
      expect(merged.tailnetRoute?.peerStableId, 'node-1');
      expect(merged.nearbyRoute?.spkiSha256, _samplePin);
      expect(merged.activeRouteKey, 'nearby:svc-a');

      // 降級後的舊版 App 讀取寫出的 JSON 時，仍讀到原本的手動網址而非 LAN IP。
      final legacyRead = _legacyParse((jsonDecode(jsonEncode(merged.toJson())) as Map).cast<String, dynamic>());
      expect(legacyRead.address, 'https://a.example.com');
      expect(legacyRead.selected, isTrue);
    });

    test('換 pin 未換新憑據或通道授權憑據不符時一律拒絕合併；憑證相符才允許更新', () async {
      final store = MemoryStore([
        Server(
          id: 'backend-a',
          name: '主機 A',
          address: 'https://a.example.com',
          token: 'tok-old',
          device: 'dev-old',
          routes: [
            const ManualServerRoute(address: 'https://a.example.com'),
            NearbyServerRoute(
              serviceId: 'svc-a',
              verifiedName: 'tap-a.local',
              spkiSha256: _samplePin,
              lastAddress: 'https://192.168.1.10:3443',
            ),
          ],
        ),
      ]);
      final servers = Servers(store);
      await servers.load();

      // 同鍵附近路徑換 pin 但沒換新 token（沿用舊憑據）必須拒絕。
      expect(
        () => servers.upsertRoute(
          'backend-a',
          NearbyServerRoute(
            serviceId: 'svc-a',
            verifiedName: 'tap-a.local',
            spkiSha256: _otherPin,
            lastAddress: 'https://192.168.1.10:3443',
          ),
          proof: ManualVerifyRouteProof(probeId: 'probe-2', spkiSha256: _otherPin),
        ),
        throwsStateError,
      );
      // 經由 add() 換 pin 但 token 與舊值相同、或缺少 proof 都必須拒絕。
      expect(
        () => servers.add(
          Server(
            id: 'backend-a',
            name: '主機 A',
            address: '',
            token: 'tok-old',
            device: 'dev-old',
            routes: [
              NearbyServerRoute(
                serviceId: 'svc-a',
                verifiedName: 'tap-a.local',
                spkiSha256: _otherPin,
                lastAddress: 'https://192.168.1.10:3443',
              ),
            ],
          ),
          remember: true,
        ),
        throwsStateError,
      );
      // R5：對既有紀錄以 add() 新增非手動路徑但省略 proof 必須拒絕。
      expect(
        () => servers.add(
          const Server(
            id: 'backend-a',
            name: '主機 A',
            address: '',
            token: 'tok-fresh-1',
            device: 'dev-fresh-1',
            routes: [TailnetServerRoute(networkId: 'net-2', peerStableId: 'node-2', host: 'new.tail.ts.net')],
          ),
          remember: true,
        ),
        throwsStateError,
      );
      // R5：對既有紀錄新增非手動路徑時，傳入 QR／人工證明卻沿用舊 token 必須拒絕。
      expect(
        () => servers.upsertRoute(
          'backend-a',
          NearbyServerRoute(
            serviceId: 'svc-new',
            verifiedName: 'tap-new.local',
            spkiSha256: _otherPin,
            lastAddress: 'https://192.168.1.30:3443',
          ),
          proof: ManualVerifyRouteProof(probeId: 'probe-new', spkiSha256: _otherPin),
        ),
        throwsStateError,
      );
      expect(
        () => servers.upsertRoute(
          'backend-a',
          NearbyServerRoute(
            serviceId: 'svc-new',
            verifiedName: 'tap-new.local',
            spkiSha256: _otherPin,
            lastAddress: 'https://192.168.1.30:3443',
          ),
          proof: const TrustedQrRouteProof(code: '0123456789abcdef0123456789abcdef', expectedBackendId: 'backend-a'),
        ),
        throwsStateError,
      );
      // R5：TrustedQrRouteProof.expectedBackendId 與伺服器 id 不符時必須拒絕（即使有新 token）。
      expect(
        () => servers.upsertRoute(
          'backend-a',
          NearbyServerRoute(
            serviceId: 'svc-new',
            verifiedName: 'tap-new.local',
            spkiSha256: _otherPin,
            lastAddress: 'https://192.168.1.30:3443',
          ),
          proof: const TrustedQrRouteProof(
            code: '0123456789abcdef0123456789abcdef',
            expectedBackendId: 'backend-other',
          ),
          newToken: 'tok-fresh-2',
        ),
        throwsStateError,
      );
      // 已配對通道授權憑據不符必須拒絕。
      expect(
        () => servers.upsertRoute(
          'backend-a',
          const TailnetServerRoute(networkId: 'net-1', peerStableId: 'node-1', host: 'evil.tail.ts.net'),
          proof: const AuthenticatedChannelRouteProof(authorizedDevice: 'dev-old', verifiedToken: 'wrong-tok'),
        ),
        throwsStateError,
      );

      // 提供新配對 token 且授權證明指紋相符時允許更新，同時保留原手動網址。
      await servers.upsertRoute(
        'backend-a',
        NearbyServerRoute(
          serviceId: 'svc-a',
          verifiedName: 'tap-a-new.local',
          spkiSha256: _otherPin,
          lastAddress: 'https://192.168.1.25:3443',
        ),
        proof: ManualVerifyRouteProof(probeId: 'probe-3', spkiSha256: _otherPin),
        newToken: 'tok-new',
        newDevice: 'dev-new',
        selectRoute: true,
      );
      final updated = servers.list.single;
      expect(updated.address, 'https://a.example.com');
      expect(updated.token, 'tok-new');
      expect(updated.nearbyRoute?.spkiSha256, _otherPin);
      expect(updated.nearbyRoute?.verifiedName, 'tap-a-new.local');

      // 同 tailnet 改名走已驗證通道證明可更新名稱且不重複建立。
      await servers.upsertRoute(
        'backend-a',
        const TailnetServerRoute(networkId: 'net-1', peerStableId: 'node-1', host: 'a-renamed.tail1234.ts.net'),
        proof: const AuthenticatedChannelRouteProof(authorizedDevice: 'dev-new', verifiedToken: 'tok-new'),
      );
      expect(servers.list.single.tailnetRoute?.host, 'a-renamed.tail1234.ts.net');
    });

    test('remember: false 時憑據與附近路徑只留記憶體，不寫入持久化 Store', () async {
      final store = MemoryStore();
      final servers = Servers(store);
      await servers.load();

      await servers.add(
        Server(
          id: 'backend-temp',
          name: '臨時伺服器',
          address: '',
          token: 'tok-ephemeral',
          device: 'dev-ephemeral',
          routes: [
            NearbyServerRoute(
              serviceId: 'svc-temp',
              verifiedName: 'tap-temp.local',
              spkiSha256: _samplePin,
              lastAddress: 'https://192.168.1.50:3443',
            ),
          ],
        ),
        remember: false,
      );
      expect(servers.list.length, 1);
      expect(servers.remembered('backend-temp'), isFalse);
      // 持久化層為空，App 重啟後不會殘留憑據或附近路徑。
      expect(await store.load(), isEmpty);
    });

    test('舊資料無 routes 時 removeRoute(manual) 會清空手動網址', () {
      const legacy = Server(id: 's1', name: '舊機', address: 'https://old.example.com', token: 'tok');
      final cleared = legacy.removeRoute('manual');
      expect(cleared.address, isEmpty);
      expect(cleared.effectiveRoutes, isEmpty);
    });
  });

  group('PairingProgress 信任邊界擴充與舊版相容', () {
    test('舊格式 PairingProgress JSON 可相容讀取；空字串擴充欄位一律判無效', () {
      final now = DateTime.utc(2026, 12, 7, 12, 0);
      final progress = PairingProgress.fromJson({
        'address': 'https://tap.example.com',
        'code': 'ABCD2345',
        'secret': '0123456789abcdef',
        'started': now.millisecondsSinceEpoch,
      });
      expect(progress, isNotNull);
      expect(progress!.hasRestrictedRoute, isFalse);
      expect(progress.matches('https://tap.example.com', 'ABCD2345'), isTrue);

      for (final badField in ['routeType', 'routeKey', 'spkiSha256']) {
        expect(
          PairingProgress.fromJson({
            'address': 'https://tap.example.com',
            'code': 'ABCD2345',
            'secret': '0123456789abcdef',
            'started': now.millisecondsSinceEpoch,
            badField: '',
          }),
          isNull,
        );
      }
    });

    test('帶附近 pin 的 PairingProgress 只沿同一路由與 pin 邊界匹配，換 pin 不重用', () {
      final now = DateTime.utc(2026, 12, 7, 12, 0);
      final started = PairingProgress.start(
        'https://192.168.1.24:3443',
        'ABCD2345',
        now,
        routeType: 'nearby',
        routeKey: 'nearby:svc-1',
        spkiSha256: _samplePin,
      );
      expect(started.hasRestrictedRoute, isTrue);
      final collected = started.collected(Credential('dev-tok', 'dev-1'));
      final restored = PairingProgress.fromJson(jsonDecode(jsonEncode(collected.toJson())));
      expect(restored, isNotNull);
      expect(
        restored!.matches(
          'https://192.168.1.24:3443',
          'ABCD2345',
          routeType: 'nearby',
          routeKey: 'nearby:svc-1',
          spkiSha256: _samplePin,
        ),
        isTrue,
      );
      expect(
        restored.matches(
          'https://192.168.1.24:3443',
          'ABCD2345',
          routeType: 'nearby',
          routeKey: 'nearby:svc-1',
          spkiSha256: _otherPin,
        ),
        isFalse,
      );
      expect(restored.matches('https://192.168.1.24:3443', 'ABCD2345'), isFalse);
      // 缺少 routeHandle 的受限進度不可轉成 TransportRoute，絕不退回直連。
      expect(restored.transportRoute, isNull);
    });

    test('PairingProgress 執行期保留 routeHandle，序列化重開後不含 handle（絕不跨重啟直連）', () {
      final now = DateTime.utc(2026, 12, 7, 12, 0);
      final started = PairingProgress.start(
        'https://192.168.1.24:3443',
        'ABCD2345',
        now,
        routeType: 'nearby',
        routeKey: 'nearby:svc-1',
        spkiSha256: _samplePin,
        routeHandle: 'nearby-handle-1',
        verifiedName: 'tap-8k2m-san.local',
        expectedBackendId: 'backend-1',
      );
      expect(
        started.transportRoute,
        const BridgeRoute(kind: BridgeRouteKind.nearby, handle: 'nearby-handle-1', origin: 'https://192.168.1.24:3443'),
      );
      final collected = started.collected(Credential('dev-tok', 'dev-1'));
      expect(collected.routeHandle, 'nearby-handle-1');
      expect(
        collected.matches(
          'https://192.168.1.24:3443',
          'ABCD2345',
          routeType: 'nearby',
          routeKey: 'nearby:svc-1',
          spkiSha256: _samplePin,
          routeHandle: 'nearby-handle-2',
        ),
        isFalse,
      );

      // 約定 2：App 重開從 JSON 讀回後沒有 routeHandle，transportRoute 為 null，不退回直連。
      final serialized = jsonDecode(jsonEncode(collected.toJson())) as Map<String, dynamic>;
      expect(serialized.containsKey('routeHandle'), isFalse);
      final restored = PairingProgress.fromJson(serialized);
      expect(restored, isNotNull);
      expect(restored!.routeHandle, isNull);
      expect(restored.verifiedName, 'tap-8k2m-san.local');
      expect(restored.expectedBackendId, 'backend-1');
      expect(restored.transportRoute, isNull);
      for (final badField in ['verifiedName', 'expectedBackendId']) {
        expect(
          PairingProgress.fromJson({
            'address': 'https://192.168.1.24:3443',
            'code': 'ABCD2345',
            'secret': '0123456789abcdef',
            'started': now.millisecondsSinceEpoch,
            badField: '',
          }),
          isNull,
        );
      }
    });
  });

  group('ServerRoute 轉 TransportRoute、重開重新驗證、工作區重建與能力統一', () {
    tearDown(() {
      debugTransportBridge = null;
      debugConnectBridge = null;
    });

    test('transportRouteOf 正確映射手動與帶句柄的附近／tailnet 路徑，缺句柄時絕不退回手動', () {
      expect(transportRouteOf(const ManualServerRoute(address: 'https://tap.example.com')), TransportRoute.manual);
      expect(
        transportRouteOf(
          NearbyServerRoute(
            serviceId: 'svc-1',
            verifiedName: 'tap.local',
            spkiSha256: _samplePin,
            lastAddress: 'https://192.168.1.24:3443',
            routeHandle: 'h-nearby-1',
          ),
        ),
        const BridgeRoute(kind: BridgeRouteKind.nearby, handle: 'h-nearby-1', origin: 'https://192.168.1.24:3443'),
      );
      expect(
        transportRouteOf(
          NearbyServerRoute(
            serviceId: 'svc-1',
            verifiedName: 'tap.local',
            spkiSha256: _samplePin,
            lastAddress: 'https://192.168.1.24:3443',
          ),
        ),
        isNull,
      );
      expect(
        transportRouteOf(
          const TailnetServerRoute(
            networkId: 'net-1',
            peerStableId: 'node-1',
            host: 'mac.tailnet.ts.net',
            routeHandle: 'h-tailnet-1',
          ),
        ),
        const BridgeRoute(kind: BridgeRouteKind.tailnet, handle: 'h-tailnet-1', origin: 'https://mac.tailnet.ts.net'),
      );
      expect(
        transportRouteOf(
          const TailnetServerRoute(networkId: 'net-1', peerStableId: 'node-1', host: 'mac.tailnet.ts.net'),
        ),
        isNull,
      );
    });

    test('App 重開後存下的附近／tailnet 路徑無 handle：顯示「需要重新验证」、工作區不自動連線且不退回直連', () async {
      final original = Server(
        id: 'backend-lan',
        name: '局域網伺服器',
        address: '',
        token: 'tok-lan',
        routes: [
          NearbyServerRoute(
            serviceId: 'svc-1',
            verifiedName: 'tap.local',
            spkiSha256: _samplePin,
            lastAddress: 'https://192.168.1.24:3443',
            routeHandle: 'h-nearby-1',
          ),
        ],
        activeRouteKey: 'nearby:svc-1',
      );
      // 持久化再讀回模擬 App 重開：routeHandle 不寫入磁碟。
      final json = jsonDecode(jsonEncode(original.toJson())) as Map<String, dynamic>;
      final reloaded = Server.fromJson(json);
      expect(reloaded.address, isEmpty);
      expect(reloaded.connectAddress, 'https://192.168.1.24:3443');
      expect(reloaded.nearbyRoute?.routeHandle, isNull);
      expect(reloaded.needsReverify, isTrue);

      // 存取 transport 不會同步炸開，且任何操作皆以「需要重新验证」失敗、絕不退回直連。
      final blockedTransport = reloaded.transport;
      await expectLater(
        blockedTransport.send(http.Request('GET', Uri.parse('https://192.168.1.24:3443/api/v1/info'))),
        throwsA(isA<TransportError>().having((e) => e.message, 'message', Server.reverifyMessage)),
      );

      // Workspace 載入此伺服器時不發任何請求，直接標為「需要重新验证」並 settled。
      final fakeBridge = FakeBridge();
      debugTransportBridge = fakeBridge;
      final servers = Servers(MemoryStore([reloaded]));
      await servers.load();
      final workspace = Workspace(servers);
      addTearDown(workspace.dispose);
      await Future<void>.delayed(Duration.zero);

      expect(fakeBridge.requests, isEmpty);
      final rootSpace = workspace.spaces.firstOrNull;
      expect(rootSpace?.link, Link.offline);
      expect(rootSpace?.linkReason, '需要重新验证');
      expect(rootSpace?.settled, isTrue);
    });

    test('約定 4：切換路徑（activeRouteKey 或 handle 變更）會重建工作區與連線層', () async {
      final bridge = FakeBridge(
        reply: (request, _) {
          final isList = request.url.path.endsWith('/sessions') || request.url.path.endsWith('/projects');
          return FakeReply(
            200,
            headers: const {'content-type': 'application/json'},
            body: [utf8.encode(isList ? '[]' : '{}')],
          );
        },
      )..bound.addAll(const {'h-nearby-1': 'https://192.168.1.24:3443', 'h-nearby-2': 'https://192.168.1.99:3443'});
      debugTransportBridge = bridge;
      debugConnectBridge = FakeConnectBridge();

      final initial = Server(
        id: 'backend-a',
        name: '辦公 Mac',
        address: 'https://manual.example.com',
        token: 'tok-1',
        routes: [
          const ManualServerRoute(address: 'https://manual.example.com'),
          NearbyServerRoute(
            serviceId: 'svc-1',
            verifiedName: 'tap.local',
            spkiSha256: _samplePin,
            lastAddress: 'https://192.168.1.24:3443',
            routeHandle: 'h-nearby-1',
          ),
        ],
        activeRouteKey: 'nearby:svc-1',
      );
      final servers = Servers(MemoryStore([initial]));
      await servers.load();
      final workspace = Workspace(servers);
      addTearDown(workspace.dispose);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final firstSpace = workspace.spaces.firstOrNull;
      expect(firstSpace, isNotNull);
      expect(firstSpace!.transport, isA<BridgeTransport>());
      expect((firstSpace.transport as BridgeTransport).route.handle, 'h-nearby-1');

      // 更換同一條附近路徑的核對句柄與新憑據：Workspace 必須卸載舊 ServerSpace 並建立使用新句柄的新 ServerSpace。
      await servers.update(
        'backend-a',
        (server) => server.mergeRoute(
          NearbyServerRoute(
            serviceId: 'svc-1',
            verifiedName: 'tap.local',
            spkiSha256: _samplePin,
            lastAddress: 'https://192.168.1.99:3443',
            routeHandle: 'h-nearby-2',
          ),
          proof: ManualVerifyRouteProof(probeId: 'p2', spkiSha256: _samplePin),
          newToken: 'tok-2',
          select: true,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final secondSpace = workspace.spaces.firstOrNull;
      expect(secondSpace, isNotNull);
      expect(identical(firstSpace, secondSpace), isFalse);
      expect((secondSpace!.transport as BridgeTransport).route.handle, 'h-nearby-2');
      expect(secondSpace.server.connectAddress, 'https://192.168.1.99:3443');

      // R1：透過 selectRoute 切回手動路徑後，Workspace 重建為手動連線層，不再卡在附近路徑。
      await servers.selectRoute('backend-a', 'manual');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final manualSpace = workspace.spaces.firstOrNull;
      expect(manualSpace, isNotNull);
      expect(identical(secondSpace, manualSpace), isFalse);
      expect(manualSpace!.server.activeRoute, const ManualServerRoute(address: 'https://manual.example.com'));
      expect(manualSpace.transport, same(ServerTransport.standard));
    });

    test('R1：作用中路徑為附近（重開後需要重新验证）時，手動網址重新登入會重設回手動並可恢復連線', () async {
      final persisted = Server(
        id: 'backend-a',
        name: '辦公 Mac',
        address: 'https://manual.example.com',
        token: 'tok-nearby-old',
        device: 'dev-old',
        selected: true,
        routes: [
          const ManualServerRoute(address: 'https://manual.example.com'),
          NearbyServerRoute(
            serviceId: 'svc-1',
            verifiedName: 'tap.local',
            spkiSha256: _samplePin,
            lastAddress: 'https://192.168.1.24:3443',
          ),
        ],
        activeRouteKey: 'nearby:svc-1',
      );
      final servers = Servers(MemoryStore([persisted]));
      await servers.load();
      expect(servers.active?.needsReverify, isTrue);

      // 使用者於設定頁或登入頁用手動網址重新登入（不帶 activeRouteKey）：必須切回 manual，解除「需要重新验证」。
      await servers.add(
        const Server(
          id: 'backend-a',
          name: '辦公 Mac',
          address: 'https://manual.example.com',
          token: 'tok-manual-new',
          device: 'dev-manual-new',
        ),
        remember: true,
      );
      final active = servers.active!;
      expect(active.activeRouteKey, 'manual');
      expect(active.activeRoute, const ManualServerRoute(address: 'https://manual.example.com'));
      expect(active.needsReverify, isFalse);
      expect(active.transport, same(ServerTransport.standard));
      // 原已保存的附近路徑仍保留在 routes[] 內，不遺失。
      expect(active.nearbyRoute?.serviceId, 'svc-1');
    });

    test('約定 6：能力來源統一以 ConnectCapabilities 為準，不支援與跨 origin 回傳安全失敗連線層（不連網、不退回直連）', () async {
      const route = BridgeRoute(kind: BridgeRouteKind.nearby, handle: 'h-1', origin: 'https://192.168.1.24:3443');
      final bridge = FakeBridge(supported: const {BridgeRouteKind.nearby, BridgeRouteKind.tailnet});
      debugTransportBridge = bridge;

      // ConnectCapabilities 關閉 pinnedTLS 時，即使 TransportBridge 宣稱支援，routeSupported 為 false，
      // transportFor 回傳 BlockedTransport（以 unsupported 失敗、不連網、不退回直連）。
      debugConnectBridge = FakeConnectBridge(
        capabilities: const ConnectCapabilities(embeddedTailnet: false, bonjour: true, pinnedTLS: false),
      );
      expect(routeSupported(route), isFalse);
      final blocked = transportFor('https://192.168.1.24:3443', route);
      expect(blocked, isA<BlockedTransport>());
      await expectLater(
        blocked.send(http.Request('GET', Uri.parse('https://192.168.1.24:3443/api/v1/info'))),
        throwsA(isA<TransportUnsupported>().having((e) => e.code, 'code', 'unsupported')),
      );
      expect(bridge.requests, isEmpty);

      // ConnectCapabilities 同時啟用 bonjour 與 pinnedTLS 後，同 origin 放行，不同 origin 則回傳 cross_origin 阻斷層。
      debugConnectBridge = FakeConnectBridge(
        capabilities: const ConnectCapabilities(embeddedTailnet: false, bonjour: true, pinnedTLS: true),
      );
      expect(routeSupported(route), isTrue);
      expect(transportFor('https://192.168.1.24:3443', route), isA<BridgeTransport>());

      final wrongOrigin = transportFor('https://192.168.1.88:3443', route);
      expect(wrongOrigin, isA<BlockedTransport>());
      await expectLater(
        wrongOrigin.send(http.Request('GET', Uri.parse('https://192.168.1.88:3443/api/v1/info'))),
        throwsA(isA<CrossOriginError>().having((e) => e.code, 'code', 'cross_origin')),
      );
      expect(bridge.requests, isEmpty);
    });

    test('pin 或候選位址改變後自動清除或拒絕沿用舊的 routeHandle', () {
      final original = NearbyServerRoute(
        serviceId: 'svc-1',
        verifiedName: 'tap.local',
        spkiSha256: _samplePin,
        lastAddress: 'https://192.168.1.24:3443',
        routeHandle: 'h-old',
      );
      // 位址改變且未給新 handle 時，copyWith 自動清空舊 handle。
      final moved = original.copyWith(lastAddress: 'https://192.168.1.99:3443');
      expect(moved.routeHandle, isNull);

      final server = Server(
        id: 'backend-a',
        name: '辦公 Mac',
        address: 'https://a.example.com',
        token: 'tok-1',
        routes: [
          const ManualServerRoute(address: 'https://a.example.com'),
          original,
        ],
        activeRouteKey: 'nearby:svc-1',
      );
      // 換位址但沿用同一個舊 handle：拒絕合併。
      expect(
        () => server.mergeRoute(
          NearbyServerRoute(
            serviceId: 'svc-1',
            verifiedName: 'tap.local',
            spkiSha256: _samplePin,
            lastAddress: 'https://192.168.1.99:3443',
            routeHandle: 'h-old',
          ),
          proof: ManualVerifyRouteProof(probeId: 'p2', spkiSha256: _samplePin),
        ),
        throwsStateError,
      );
      // 換 pin（即使換了新 token）但沿用同一個舊 handle：同樣拒絕合併。
      expect(
        () => server.mergeRoute(
          NearbyServerRoute(
            serviceId: 'svc-1',
            verifiedName: 'tap.local',
            spkiSha256: _otherPin,
            lastAddress: 'https://192.168.1.24:3443',
            routeHandle: 'h-old',
          ),
          proof: ManualVerifyRouteProof(probeId: 'p3', spkiSha256: _otherPin),
          newToken: 'tok-2',
        ),
        throwsStateError,
      );
      // 換了新 pin、新 token 與新 handle：允許合併並保留原本手動網址。
      final refreshed = server.mergeRoute(
        NearbyServerRoute(
          serviceId: 'svc-1',
          verifiedName: 'tap-new.local',
          spkiSha256: _otherPin,
          lastAddress: 'https://192.168.1.99:3443',
          routeHandle: 'h-new',
        ),
        proof: ManualVerifyRouteProof(probeId: 'p4', spkiSha256: _otherPin),
        newToken: 'tok-2',
      );
      expect(refreshed.address, 'https://a.example.com');
      expect(refreshed.nearbyRoute?.routeHandle, 'h-new');
    });
  });
}
