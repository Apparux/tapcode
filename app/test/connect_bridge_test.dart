// 原生連線橋接介面（platform/connect_bridge.dart）與指紋逐組核對邏輯（logic/nearby_fingerprint.dart）單元測試。
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/nearby_fingerprint.dart';
import 'package:tap_code/platform/connect_bridge.dart';

import 'fake_connect_bridge.dart';

void main() {
  group('SPKI SHA-256 指紋編解碼（base64url ↔ 8×8 大寫十六進位）', () {
    test('同一份 32 bytes 在 QR（base64url）與人工畫面（8 組 × 8 碼大寫 hex）一致且保留前導零', () {
      final bytes = Uint8List.fromList([
        0x00,
        0x01,
        0x0a,
        0xbc,
        0xde,
        0xf0,
        0x12,
        0x34,
        0x56,
        0x78,
        0x9a,
        0xbc,
        0xde,
        0xf1,
        0x23,
        0x45,
        0x00,
        0x00,
        0xff,
        0xee,
        0xdd,
        0xcc,
        0xbb,
        0xaa,
        0x10,
        0x20,
        0x30,
        0x40,
        0x05,
        0x06,
        0x07,
        0x08,
      ]);
      final b64 = encodeSpkiSha256Base64Url(bytes);
      expect(b64.contains('='), isFalse);
      expect(decodeSpkiSha256Base64Url(b64, allowPadding: false), bytes);
      expect(normalizeSpkiSha256Base64Url('$b64='), b64);
      expect(normalizeSpkiSha256Base64Url('$b64=', allowPadding: false), isNull);

      final groups = fingerprintGroupsFromBase64Url(b64);
      expect(groups, ['00010ABC', 'DEF01234', '56789ABC', 'DEF12345', '0000FFEE', 'DDCCBBAA', '10203040', '05060708']);
      expect(groups!.join(), hasLength(64));
      expect(formatFingerprintForCopy(groups), groups.join(' '));
    });

    test('首尾相同但僅中段不同的兩把指紋可被區分', () {
      final a = List<int>.generate(32, (i) => i);
      final b = [...a];
      b[15] ^= 0x01; // 僅改變第 4 組最末一個位元，首尾完全相同。
      final pinA = encodeSpkiSha256Base64Url(a);
      final pinB = encodeSpkiSha256Base64Url(b);
      final groupsA = fingerprintGroupsFromBase64Url(pinA)!;
      final groupsB = fingerprintGroupsFromBase64Url(pinB)!;
      expect(groupsA.first, groupsB.first);
      expect(groupsA.last, groupsB.last);
      expect(groupsA[3], isNot(groupsB[3]));

      final progress = FingerprintCheckProgress.initial(
        probeId: 'p1',
        serviceId: 'svc-1',
        candidateKey: 'svc-1|192.168.1.24:3443',
        spkiSha256: pinA,
      );
      expect(
        progress.matchesCandidate(serviceId: 'svc-1', candidateKey: 'svc-1|192.168.1.24:3443', spkiSha256: pinB),
        isFalse,
      );
    });

    test('拒絕非 32 bytes、標準 base64（+/）、空白或歧義尾位元的指紋字串', () {
      expect(decodeSpkiSha256Base64Url(''), isNull);
      expect(decodeSpkiSha256Base64Url('short'), isNull);
      expect(decodeSpkiSha256Base64Url('A' * 42), isNull);
      expect(decodeSpkiSha256Base64Url('+' * 43), isNull);
      expect(decodeSpkiSha256Base64Url('/' * 43), isNull);
      expect(decodeSpkiSha256Base64Url('${'A' * 42}B'), isNull);
    });
  });

  group('FingerprintCheckProgress 嚴格依序逐組核對狀態機', () {
    final pin = encodeSpkiSha256Base64Url(List<int>.generate(32, (i) => i * 7 & 0xff));

    test('初始不預勾、聚焦第 1 組；點其他組僅檢視焦點，confirmNext 永遠依序 1→8', () {
      var progress = FingerprintCheckProgress.initial(
        probeId: 'probe-1',
        serviceId: 'svc-1',
        candidateKey: 'svc-1|192.168.1.24:3443',
        spkiSha256: pin,
      );
      expect(progress.confirmed, List<bool>.filled(8, false));
      expect(progress.nextConfirmIndex, 0);
      expect(progress.isViewingNextToConfirm, isTrue);
      expect(progress.nextConfirmLabel, '第 1 组，共 8 组');
      expect(progress.allConfirmed, isFalse);

      // 切換焦點至第 5 組只供檢視，不改變 nextConfirmIndex 且 isViewingNextToConfirm 為 false。
      progress = progress.focus(4);
      expect(progress.focusedIndex, 4);
      expect(progress.nextConfirmIndex, 0);
      expect(progress.isViewingNextToConfirm, isFalse);
      progress = progress.focus(0);
      expect(progress.isViewingNextToConfirm, isTrue);

      for (var i = 0; i < 7; i++) {
        progress = progress.confirmNext();
        expect(progress.confirmedCount, i + 1);
        expect(progress.allConfirmed, isFalse);
        expect(progress.nextConfirmIndex, i + 1);
        expect(progress.focusedIndex, i + 1);
        expect(progress.nextConfirmLabel, '第 ${i + 2} 组，共 8 组');
      }

      progress = progress.confirmNext();
      expect(progress.confirmedCount, 8);
      expect(progress.allConfirmed, isTrue);
      expect(progress.nextConfirmIndex, -1);
      expect(progress.nextConfirmLabel, '已核对全部 8 组');
    });
  });

  group('ConnectBridge 正式預設與第 8.4 節錯誤碼契約', () {
    test('正式版 UnsupportedConnectBridge 一律回傳不支援且不顯示附近入口', () async {
      const bridge = UnsupportedConnectBridge();
      expect(bridge.capabilities, ConnectCapabilities.unsupported);
      expect(bridge.capabilities.any, isFalse);
      expect(bridge.capabilities.toJson(), {'embeddedTailnet': false, 'bonjour': false, 'pinnedTLS': false});
      expect(nearbyConnectEntryVisible(bridge), isFalse);
      expect(nearbyConnectEntryVisible(), isFalse);

      await expectLater(
        bridge.nearby.browse().first,
        throwsA(isA<ConnectBridgeException>().having((e) => e.code, 'code', ConnectErrorCode.unsupported)),
      );
      await expectLater(
        bridge.nearby.inspect(
          const NearbyCandidate(serviceId: 's1', instanceName: 'Tap-Code-1', host: '192.168.1.2', port: 3443),
        ),
        throwsA(isA<ConnectBridgeException>().having((e) => e.code, 'code', ConnectErrorCode.unsupported)),
      );
      await expectLater(
        bridge.nearby.verifyPin(probeId: 'p1', expectedSpkiSha256: 'A' * 43),
        throwsA(isA<ConnectBridgeException>().having((e) => e.code, 'code', ConnectErrorCode.unsupported)),
      );
      await expectLater(
        bridge.tailnet.start(),
        throwsA(isA<ConnectBridgeException>().having((e) => e.code, 'code', ConnectErrorCode.unsupported)),
      );
      expect((await bridge.tailnet.status()).state, TailnetState.off);
    });

    test('第 6 與 8.4 節全部結構化錯誤碼皆對齊文件原文文案', () {
      expect(connectErrorMessage(ConnectErrorCode.unauthorized), '访问凭据无效或已被撤销');
      expect(connectErrorMessage(ConnectErrorCode.directAdminRequired), '请通过已验证的直接连接管理附近连接');
      expect(connectErrorMessage(ConnectErrorCode.directConnectionRequired), '请通过已验证的直接连接管理附近连接');
      expect(connectErrorMessage(ConnectErrorCode.originDenied), '此网页来源未获允许');
      expect(connectErrorMessage(ConnectErrorCode.invalidRequest), '请求格式有误');
      expect(connectErrorMessage(ConnectErrorCode.invalidInterface), '请选择可用的局域网接口');
      expect(connectErrorMessage(ConnectErrorCode.invalidRoute), '请选择有效的连接方式');
      expect(connectErrorMessage(ConnectErrorCode.portInUse), '端口已被占用，未更改原有服务');
      expect(connectErrorMessage(ConnectErrorCode.revisionChanged), '设置已变化，请刷新后重试');
      expect(connectErrorMessage(ConnectErrorCode.routeUnavailable), '所选连接方式当前不可用');
      expect(connectErrorMessage(ConnectErrorCode.tlsUnavailable), '无法安全开启附近连接');
      expect(connectErrorMessage(ConnectErrorCode.broadcastUnavailable), '当前网络无法发布附近服务');
      expect(connectErrorMessage(ConnectErrorCode.storageUnavailable), '无法保存附近连接设置');
      expect(connectErrorMessage(ConnectErrorCode.pairGenerationChanged), '附近连接已更改，请重新配对');
      expect(connectErrorMessage(ConnectErrorCode.needsLogin), '请登录 Tailscale');
      expect(connectErrorMessage(ConnectErrorCode.peerUnreachable), '无法连接所选设备，请检查网络及访问权限');
      expect(connectErrorMessage(ConnectErrorCode.serveUnverified), '未确认此地址指向执行内核');
      expect(connectErrorMessage(ConnectErrorCode.localNetworkDenied), '请在系统设置中允许访问本地网络');
      expect(connectErrorMessage(ConnectErrorCode.pinMismatch), '服务器指纹不一致，已停止连接。请在可信设备重新核对，或重新扫描配对码');
      expect(connectErrorMessage(ConnectErrorCode.pairExpired), '配对码已过期，请重新生成');
    });

    test('FakeConnectBridge（測試檔獨立）覆蓋 nearby.*（含 verifyPin）與 tailnet.* 全操作契約', () async {
      final pin = encodeSpkiSha256Base64Url(List<int>.generate(32, (i) => i + 1));
      const candidate = NearbyCandidate(
        serviceId: 'svc-lan-1',
        instanceName: 'Tap-Code-8K2M',
        host: '192.168.1.24',
        port: 3443,
      );
      final bridge = FakeConnectBridge(
        capabilities: const ConnectCapabilities(embeddedTailnet: true, bonjour: true, pinnedTLS: true),
        nearby: FakeNearbyBridge(
          initialCandidates: const [candidate],
          fingerprintsByServiceId: {'svc-lan-1': pin},
          verifiedHostsByServiceId: {'svc-lan-1': 'tap-8k2m.local'},
        ),
        tailnet: FakeTailnetBridge(
          initialPeers: const [
            TailnetPeer(
              id: 'node-1',
              name: 'mac-mini',
              dnsName: 'mac-mini.tail1234.ts.net',
              online: true,
              tags: ['tag:tap-code'],
            ),
          ],
        ),
      );

      expect(nearbyConnectEntryVisible(bridge), isTrue);
      final list = await bridge.nearby.browse().first;
      expect(list, [candidate]);
      final probe = await bridge.nearby.inspect(candidate);
      // 約定 1：confirmGroup 是中間步驟，不含 routeHandle 或 origin；只有最後一次正式握手 verifyPin 回傳 {routeHandle, origin}。
      final step1 = await bridge.nearby.confirmGroup(
        probeId: probe.probeId,
        groupIndex: 0,
        groupValue: probe.groups[0],
      );
      expect(step1.confirmedCount, 1);
      expect(step1.allConfirmed, isFalse);

      final verified = await bridge.nearby.verifyPin(probeId: probe.probeId, expectedSpkiSha256: pin);
      expect(verified.pinnedVerified, isTrue);
      expect(verified.routeHandle, isNotEmpty);
      expect(verified.origin, 'https://192.168.1.24:3443');
      expect(verified.verifiedServiceHost, 'tap-8k2m.local');
      expect(verified.verifiedAddress, '192.168.1.24:3443');

      // R3：abort 只釋放無憑據探測會話，不影響已由 verifyPin 核發的 routeHandle。
      await bridge.nearby.abort(probe.probeId);
      expect(bridge.nearby.isHandleValid(verified.routeHandle!), isTrue);
      await expectLater(
        bridge.nearby.verifyPin(probeId: probe.probeId, expectedSpkiSha256: pin),
        throwsA(isA<ConnectBridgeException>().having((e) => e.code, 'code', ConnectErrorCode.pinMismatch)),
      );

      await bridge.nearby.stop();
      expect(bridge.nearby.stopCount, 1);

      expect((await bridge.tailnet.status()).state, TailnetState.off);
      expect((await bridge.tailnet.start()).state, TailnetState.needsLogin);
      expect((await bridge.tailnet.login()).state, TailnetState.online);
      expect((await bridge.tailnet.peers()).single.id, 'node-1');
      await bridge.tailnet.close();
      expect((await bridge.tailnet.status()).state, TailnetState.suspended);
      await bridge.tailnet.logout();
      expect((await bridge.tailnet.status()).state, TailnetState.off);
    });
  });
}
