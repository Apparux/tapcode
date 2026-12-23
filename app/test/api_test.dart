// 不碰畫面的規則：網址怎麼整理、配對碼怎麼清、核對數字怎麼算（要跟網頁端 web/src/pairing.ts 算的一樣）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/address.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/pairing.dart';
import 'package:tap_code/state/servers.dart';

void main() {
  test('網址只留協定、主機與連接埠；沒寫協定的照主機猜', () {
    expect(normalizeAddress('http://100.64.0.1:3001'), 'http://100.64.0.1:3001');
    expect(normalizeAddress('  HTTPS://Tap.Example.com/api/v1/  '), 'https://tap.example.com');
    expect(normalizeAddress('100.64.0.1:3001'), 'http://100.64.0.1:3001');
    expect(normalizeAddress('192.168.1.5'), 'http://192.168.1.5');
    expect(normalizeAddress('localhost'), 'http://localhost');
    expect(normalizeAddress('tap.example.com/#/pair/abc'), 'https://tap.example.com');
    for (final (input, reason) in [
      ('', '请输入网址'),
      ('http://a b', '网址不能包含空格'),
      ('ftp://host', '网址需以 http:// 或 https:// 开头'),
      ('http://user@host', '网址格式有误，例如 http://100.64.0.1:3001'),
    ]) {
      expect(
        () => normalizeAddress(input),
        throwsA(isA<FormatException>().having((e) => e.message, 'message', reason)),
      );
    }
    expect(hostOf('https://tap.example.com'), 'tap.example.com');
  });

  test('配對碼與核對數字', () {
    expect(cleanCode(' abcd-2345 '), 'ABCD2345');
    // 掃碼得到的長碼照原樣。
    expect(cleanCode('0123456789abcdef0123456789abcdef'), '0123456789abcdef0123456789abcdef');
    // 跟網頁端（crypto.subtle 的 SHA-256）算的一樣：「abc」→ ba78…，核對數字 (0xba78) % 10000。
    final key = PairingKey.from('abc');
    expect(key.verifier, 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
    expect(key.check, '7736');
    final fresh = PairingKey.create();
    expect(fresh.secret, hasLength(64));
    expect(PairingKey.create().secret, isNot(fresh.secret));
  });

  test('哪些失敗是暫時的、後端的名稱怎麼挑', () {
    expect(const ApiError.unreachable().transient, isTrue);
    expect(const ApiError('配对已过期', 410).transient, isFalse);
    expect(const ApiError('', 503).transient, isTrue);
    expect(Info({'backendId': 'b', 'name': ' ', 'host': 'vm-1'}).label, 'vm-1');
    expect(Info({'backendId': 'b', 'name': '工作站', 'host': 'vm-1'}).label, '工作站');
  });

  test('沒記住的伺服器不寫進存放的地方', () async {
    final store = MemoryStore();
    final servers = Servers(store);
    await servers.load();
    const kept = Server(id: 'a', name: 'A', address: 'http://a', token: 't1');
    const passing = Server(id: 'b', name: 'B', address: 'http://b', token: 't2');
    await servers.add(kept, remember: true);
    await servers.add(passing, remember: false);
    expect(servers.list.map((s) => s.id), ['a', 'b']);
    expect((await store.load()).map((s) => s.id), ['a']);
  });
}
