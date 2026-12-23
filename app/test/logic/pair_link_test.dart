// 掃碼登入的網址（logic/pair_link.dart）：
// 1. 舊版 QR：維持原有行為不變。
// 2. 第 8.4 節定案版本化 App link（tapcode://pair#<base64url(UTF-8 JSON)>，無填充，最長 1024 bytes）：
//    驗證 schemaVersion=1、長度、毫秒期限、重複鍵拒絕、route=nearby|tailnet、authority、SPKI pin 與忽略未知選填欄位。
// 3. 掃碼配對雙向 127.0.0.1 覆寫防護與區域網／Tailscale 二維碼目標決策單元測試。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/local_service.dart';
import 'package:tap_code/logic/nearby_fingerprint.dart';
import 'package:tap_code/logic/pair_link.dart';

const _code = '0123456789abcdef0123456789abcdef';
final _pin = encodeSpkiSha256Base64Url(List<int>.generate(32, (i) => (i * 11 + 3) & 0xff));
final _now = DateTime.utc(2026, 12, 8, 0, 0);
final _futureMs = _now.add(const Duration(minutes: 5)).millisecondsSinceEpoch;
final _pastMs = _now.subtract(const Duration(milliseconds: 1)).millisecondsSinceEpoch;

String _rawAppLink(String jsonText) {
  final encoded = base64UrlEncode(utf8.encode(jsonText)).replaceAll('=', '');
  return 'tapcode://pair#$encoded';
}

void main() {
  test('# 後面的配對碼：只認 /pair/ 加 32 位小寫十六進位', () {
    expect(pairCodeFromFragment('/pair/$_code'), _code);
    expect(pairCodeFromFragment('/pair/${_code.toUpperCase()}'), isNull);
    expect(pairCodeFromFragment('/pair/0123abcd'), isNull);
    expect(pairCodeFromFragment('/pair/$_code/x'), isNull);
    expect(pairCodeFromFragment('/s/abc'), isNull);
    expect(pairCodeFromFragment(''), isNull);
  });

  test('配對網址：讀出那台的網址（只留到主機與連接埠）與配對碼', () {
    expect(pairLinkOf('https://tap.example.com/#/pair/$_code'), (address: 'https://tap.example.com', code: _code));
    expect(pairLinkOf(' http://100.64.0.1:3001/#/pair/$_code\n'), (address: 'http://100.64.0.1:3001', code: _code));
    expect(pairLinkOf('https://Tap.Example.com:8443/app/#/pair/$_code'), (
      address: 'https://tap.example.com:8443',
      code: _code,
    ));
  });

  test('不是 Tap-Code 的配對網址：別的協定、沒有配對碼、帶使用者名稱、只有配對碼', () {
    expect(pairLinkOf('https://tap.example.com/'), isNull);
    expect(pairLinkOf('https://tap.example.com/#/s/abc'), isNull);
    expect(pairLinkOf('ftp://tap.example.com/#/pair/$_code'), isNull);
    expect(pairLinkOf('https://me@tap.example.com/#/pair/$_code'), isNull);
    expect(pairLinkOf(_code), isNull);
    expect(pairLinkOf('WIFI:S:home;T:WPA;P:secret;;'), isNull);
    expect(pairLinkOf(''), isNull);
  });

  group('第 8.4 節定案版本化 App link（tapcode://pair#<base64url JSON>）', () {
    test('解析合法 nearby（IPv4、.local、IPv6）與 tailnet App link，並靜默忽略未知選填欄位', () {
      final nearby = PairingAppLink(
        schemaVersion: 1,
        backendId: 'srv-01',
        route: PairingAppLinkRoute.nearby,
        host: 'tap-8k2m.local',
        port: 3443,
        code: _code,
        expiresAt: DateTime.fromMillisecondsSinceEpoch(_futureMs, isUtc: true),
        spkiSha256: _pin,
      );
      final encodedNearby = encodePairingAppLink(nearby, extra: {'futureHint': 'v2', 'extraNum': 9});
      expect(encodedNearby.startsWith('tapcode://pair#'), isTrue);
      expect(encodedNearby.contains('='), isFalse);

      final parsedNearby = parsePairingAppLink(encodedNearby, now: _now);
      expect(parsedNearby, isA<PairingAppLinkValid>());
      expect((parsedNearby as PairingAppLinkValid).link, nearby);

      // IPv6 authority（帶埠）
      final ipv6Raw = _rawAppLink(
        jsonEncode({
          'schemaVersion': 1,
          'backendId': 'srv-v6',
          'route': 'nearby',
          'authority': '[fd00::1]:9443',
          'spkiSha256': _pin,
          'code': _code,
          'expiresAt': _futureMs,
        }),
      );
      final parsedV6 = parsePairingAppLink(ipv6Raw, now: _now);
      expect(parsedV6, isA<PairingAppLinkValid>());
      expect((parsedV6 as PairingAppLinkValid).link.authority, '[fd00::1]:9443');

      // tailnet 不帶 spkiSha256，保留非預設埠或預設 443。
      final tailnetRaw = _rawAppLink(
        jsonEncode({
          'schemaVersion': 1,
          'backendId': 'srv-ts',
          'route': 'tailnet',
          'authority': 'Box.Tail1234.ts.net',
          'code': _code,
          'expiresAt': _futureMs,
          'unknownOptional': {'nested': true},
        }),
      );
      final parsedTs = parsePairingAppLink(tailnetRaw, now: _now);
      expect(parsedTs, isA<PairingAppLinkValid>());
      final ts = (parsedTs as PairingAppLinkValid).link;
      expect(ts.route, PairingAppLinkRoute.tailnet);
      expect(ts.host, 'box.tail1234.ts.net');
      expect(ts.port, 443);
      expect(ts.spkiSha256, isNull);
    });

    test('期限已過回傳 PairingAppLinkExpired；超大 expiresAt 不拋例外回 PairingAppLinkInvalid', () {
      final expired = _rawAppLink(
        jsonEncode({
          'schemaVersion': 1,
          'backendId': 'srv-01',
          'route': 'nearby',
          'authority': '192.168.1.24:3443',
          'spkiSha256': _pin,
          'code': _code,
          'expiresAt': _pastMs,
        }),
      );
      expect(parsePairingAppLink(expired, now: _now), isA<PairingAppLinkExpired>());

      final hugeExpires = _rawAppLink(
        '{"schemaVersion":1,"backendId":"srv-01","route":"nearby","authority":"192.168.1.24:3443",'
        '"spkiSha256":"$_pin","code":"$_code","expiresAt":9000000000000000}',
      );
      expect(parsePairingAppLink(hugeExpires, now: _now), isA<PairingAppLinkInvalid>());
    });

    test('拒絕重複鍵、舊 key=value 格式、>1024 bytes、非 tapcode://pair、route=manual、tailnet 帶 pin 與非法主機', () {
      // JSON 重複鍵必須拒絕
      final dupKey = _rawAppLink(
        '{"schemaVersion":1,"backendId":"srv-01","route":"nearby","route":"tailnet",'
        '"authority":"192.168.1.24:3443","spkiSha256":"$_pin","code":"$_code","expiresAt":$_futureMs}',
      );
      expect(parsePairingAppLink(dupKey, now: _now), isA<PairingAppLinkInvalid>());

      // 舊 key=value 格式與 https 外層一律拒絕
      expect(
        parsePairingAppLink(
          'tapcode://pair#schemaVersion=1&backendId=srv-01&route=nearby&authority=192.168.1.24:3443&spkiSha256=$_pin&code=$_code&expiresAt=$_futureMs',
          now: _now,
        ),
        isA<PairingAppLinkInvalid>(),
      );
      expect(
        parsePairingAppLink(
          'https://tap.example.com#${base64UrlEncode(utf8.encode(jsonEncode({'schemaVersion': 1, 'backendId': 'srv-01', 'route': 'tailnet', 'authority': 'tap.example.com', 'code': _code, 'expiresAt': _futureMs}))).replaceAll('=', '')}',
          now: _now,
        ),
        isA<PairingAppLinkInvalid>(),
      );

      // 帶 '=' 填充的 fragment 必須拒絕
      final padded =
          'tapcode://pair#${base64UrlEncode(utf8.encode(jsonEncode({'schemaVersion': 1, 'backendId': 'srv-01', 'route': 'tailnet', 'authority': 'tap.example.com', 'code': _code, 'expiresAt': _futureMs})))}';
      if (padded.contains('=')) {
        expect(parsePairingAppLink(padded, now: _now), isA<PairingAppLinkInvalid>());
      }

      // 超過 1024 bytes 上限必須拒絕
      final oversized = _rawAppLink(
        jsonEncode({
          'schemaVersion': 1,
          'backendId': 'srv-01',
          'route': 'tailnet',
          'authority': 'box.tail1234.ts.net',
          'code': _code,
          'expiresAt': _futureMs,
          'pad': 'x' * 900,
        }),
      );
      expect(utf8.encode(oversized).length, greaterThan(maxPairingAppLinkBytes));
      expect(parsePairingAppLink(oversized, now: _now), isA<PairingAppLinkInvalid>());

      // route="manual" 必須拒絕
      expect(
        parsePairingAppLink(
          _rawAppLink(
            jsonEncode({
              'schemaVersion': 1,
              'backendId': 'srv-01',
              'route': 'manual',
              'authority': 'tap.example.com',
              'code': _code,
              'expiresAt': _futureMs,
            }),
          ),
          now: _now,
        ),
        isA<PairingAppLinkInvalid>(),
      );

      // schemaVersion 非整數 1 必須拒絕
      expect(
        parsePairingAppLink(
          _rawAppLink(
            jsonEncode({
              'schemaVersion': '1',
              'backendId': 'srv-01',
              'route': 'tailnet',
              'authority': 'box.tail1234.ts.net',
              'code': _code,
              'expiresAt': _futureMs,
            }),
          ),
          now: _now,
        ),
        isA<PairingAppLinkInvalid>(),
      );

      // nearby 缺 spkiSha256 或 tailnet 帶 spkiSha256 必須拒絕
      expect(
        parsePairingAppLink(
          _rawAppLink(
            jsonEncode({
              'schemaVersion': 1,
              'backendId': 'srv-01',
              'route': 'nearby',
              'authority': '192.168.1.24:3443',
              'code': _code,
              'expiresAt': _futureMs,
            }),
          ),
          now: _now,
        ),
        isA<PairingAppLinkInvalid>(),
      );
      expect(
        parsePairingAppLink(
          _rawAppLink(
            jsonEncode({
              'schemaVersion': 1,
              'backendId': 'srv-01',
              'route': 'tailnet',
              'authority': 'box.tail1234.ts.net',
              'spkiSha256': _pin,
              'code': _code,
              'expiresAt': _futureMs,
            }),
          ),
          now: _now,
        ),
        isA<PairingAppLinkInvalid>(),
      );

      // 非法主機與埠號：前導零 IPv4、全數字主機名、埠 0／70000、帶 userinfo
      for (final badAuthority in [
        '010.0.0.1:3443',
        '1.2.3:3443',
        '192.168.1.24:0',
        '192.168.1.24:70000',
        'u@a.local:3443',
      ]) {
        expect(
          parsePairingAppLink(
            _rawAppLink(
              jsonEncode({
                'schemaVersion': 1,
                'backendId': 'srv-01',
                'route': 'nearby',
                'authority': badAuthority,
                'spkiSha256': _pin,
                'code': _code,
                'expiresAt': _futureMs,
              }),
            ),
            now: _now,
          ),
          isA<PairingAppLinkInvalid>(),
          reason: '應拒絕非法 authority: $badAuthority',
        );
      }
    });
  });

  group('isLoopbackHost', () {
    test('識別 IPv4 127.0.0.0/8、localhost 與 IPv6 迴環位址', () {
      expect(isLoopbackHost('127.0.0.1'), isTrue);
      expect(isLoopbackHost('127.0.0.1:3001'), isTrue);
      expect(isLoopbackHost('http://127.0.0.1:3001'), isTrue);
      expect(isLoopbackHost('http://127.0.1.1:3001/api/v1'), isTrue);
      expect(isLoopbackHost('localhost'), isTrue);
      expect(isLoopbackHost('localhost:3001'), isTrue);
      expect(isLoopbackHost('https://localhost:3001/#/pair/$_code'), isTrue);
      expect(isLoopbackHost('http://dev.localhost:3001'), isTrue);
      expect(isLoopbackHost('::1'), isTrue);
      expect(isLoopbackHost('[::1]:3001'), isTrue);
      expect(isLoopbackHost('http://[::1]:3001'), isTrue);
      expect(isLoopbackHost('http://[0:0:0:0:0:0:0:1]:3001'), isTrue);
      expect(isLoopbackHost('http://[::ffff:127.0.0.1]:3001'), isTrue);
    });

    test('區域網 IP、Tailscale IP、網域與空字串皆非迴環位址', () {
      expect(isLoopbackHost(''), isFalse);
      expect(isLoopbackHost('   '), isFalse);
      expect(isLoopbackHost('192.168.31.18:3001'), isFalse);
      expect(isLoopbackHost('http://10.0.0.5:3001'), isFalse);
      expect(isLoopbackHost('http://172.16.1.9:3001'), isFalse);
      expect(isLoopbackHost('100.64.12.34:3001'), isFalse);
      expect(isLoopbackHost('https://code.example.com'), isFalse);
    });
  });

  group('resolveScannedPairTarget', () {
    test('Case 1：二維碼為 127.0.0.1 且使用者已預填區域網或 Tailscale 地址時，保留正規化後的使用者輸入', () {
      const loopbackQr = (address: 'http://127.0.0.1:3001', code: _code);

      final lanBare = resolveScannedPairTarget(currentInput: '192.168.31.18:3001', scanned: loopbackQr);
      expect(lanBare.address, 'http://192.168.31.18:3001');
      expect(lanBare.code, _code);
      expect(lanBare.preservedUserAddress, isTrue);
      expect(lanBare.needsLanAddress, isFalse);

      final lanHttp = resolveScannedPairTarget(currentInput: '  http://10.0.0.5:3001/  ', scanned: loopbackQr);
      expect(lanHttp.address, 'http://10.0.0.5:3001');
      expect(lanHttp.code, _code);
      expect(lanHttp.preservedUserAddress, isTrue);
      expect(lanHttp.needsLanAddress, isFalse);

      final tailscale = resolveScannedPairTarget(currentInput: '100.88.1.9:3001', scanned: loopbackQr);
      expect(tailscale.address, 'http://100.88.1.9:3001');
      expect(tailscale.preservedUserAddress, isTrue);
      expect(tailscale.needsLanAddress, isFalse);

      final domain = resolveScannedPairTarget(currentInput: 'tap.example.com', scanned: loopbackQr);
      expect(domain.address, 'https://tap.example.com');
      expect(domain.preservedUserAddress, isTrue);
      expect(domain.needsLanAddress, isFalse);
    });

    test('Case 2：二維碼為迴環地址且目前未填或同為迴環地址時，回傳 needsLanAddress 並保留配對碼', () {
      for (final loopbackUrl in [
        'http://127.0.0.1:3001',
        'http://localhost:3001',
        'http://[::1]:3001',
      ]) {
        final scanned = (address: loopbackUrl, code: _code);
        for (final current in ['', '   ', '127.0.0.1:3001', 'http://localhost:3001', 'bad space url']) {
          final resolved = resolveScannedPairTarget(currentInput: current, scanned: scanned);
          expect(resolved.address, '', reason: 'qr=$loopbackUrl current=$current');
          expect(resolved.code, _code);
          expect(resolved.preservedUserAddress, isFalse);
          expect(resolved.needsLanAddress, isTrue);
        }
      }
    });

    test('Case 3：二維碼本身為真實非迴環地址時，正常採用二維碼中的地址與配對碼', () {
      const lanQr = (address: 'http://192.168.31.18:3001', code: _code);
      expect(
        resolveScannedPairTarget(currentInput: '', scanned: lanQr),
        (address: 'http://192.168.31.18:3001', code: _code, preservedUserAddress: false, needsLanAddress: false),
      );
      expect(
        resolveScannedPairTarget(currentInput: '10.0.0.1:3001', scanned: lanQr),
        (address: 'http://192.168.31.18:3001', code: _code, preservedUserAddress: false, needsLanAddress: false),
      );
    });
  });

  group('resolvePairingCodeInput', () {
    test('同時接受 8 位短碼與 32 位十六進位長碼，拒絕無效長度', () {
      expect(resolvePairingCodeInput('abcd-2345'), 'ABCD2345');
      expect(resolvePairingCodeInput('  xy98 12ab '), 'XY9812AB');
      expect(resolvePairingCodeInput('0123456789ABCDEF0123456789abcdef'), _code);
      expect(resolvePairingCodeInput('abcd-234'), isNull);
      expect(resolvePairingCodeInput('0123456789abcdef0123456789abcdeg'), isNull);
    });
  });

  group('Tailscale 與區域網二維碼端點決策', () {
    test('isTailscaleIpv4 精準匹配 100.64.0.0/10', () {
      expect(isTailscaleIpv4('100.63.255.255'), isFalse);
      expect(isTailscaleIpv4('100.64.0.1'), isTrue);
      expect(isTailscaleIpv4('100.100.42.9'), isTrue);
      expect(isTailscaleIpv4('100.127.255.254'), isTrue);
      expect(isTailscaleIpv4('100.128.0.1'), isFalse);
      expect(isTailscaleIpv4('192.168.1.20'), isFalse);
    });

    test('本機連線且伺服器僅監聽 127.0.0.1 時標記 onlyLoopback，不產生無效二維碼', () {
      final onlyLocal = resolvePairingQrTargets(
        clientServerAddress: 'http://127.0.0.1:3001',
        listenAddress: '127.0.0.1:3001',
        lanAddresses: const ['192.168.31.18', '100.80.1.2'],
      );
      expect(onlyLocal.onlyLoopback, isTrue);
      expect(onlyLocal.endpoints, isEmpty);
      expect(onlyLocal.directBaseUrl, isNull);
    });

    test('本機連線且伺服器監聽 0.0.0.0 時預設首個可達區域網地址並區分 Tailscale 膠囊', () {
      final multi = resolvePairingQrTargets(
        clientServerAddress: 'http://127.0.0.1:3001',
        listenAddress: '0.0.0.0:3001',
        lanAddresses: const ['100.80.1.2', '192.168.31.18'],
      );
      expect(multi.onlyLoopback, isFalse);
      expect(multi.directBaseUrl, 'http://192.168.31.18:3001');
      expect([for (final ep in multi.endpoints) ep.pillLabel], ['局域网 192.168.31.18', 'Tailscale 100.80.1.2']);
    });
  });
}
