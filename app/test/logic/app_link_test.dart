// 點通知打開的 App 網址（lib/logic/app_link.dart）：解析後端寫的 tapcode://session/<會話>?server=<backendId>[&origin=…]
// （server/src/push.rs 的 Message::app_link，那邊的測試寫著同樣的網址），與收到之後要等、要換到哪一台、還是找不到。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/app_link.dart';
import 'package:tap_code/logic/page_route.dart';

const _a = '0b7e9c1a-5d2f-4e8b-9a61-3c4d5e6f7a8b';
const _b = '5c6d7e8f-0a1b-4c2d-8e3f-9a0b1c2d3e4f';
const _session = '6f1e3d2c-8b7a-4c69-9e58-1d2c3b4a5f60';

void main() {
  group('解析網址', () {
    test('共享資料夾：轉來的在 origin 那台，否則在發出通知的那台', () {
      expect(
        parseAppLink('tapcode://pool/share/f1?server=$_a')!,
        AppLink.pool(const PoolRoute('f1', server: _a), servers: const [_a]),
      );
      final relayed = parseAppLink('tapcode://pool/replica/r1?server=$_a&origin=$_b')!;
      expect(relayed.pool, const PoolRoute('r1', server: _b, replica: true));
      expect(relayed.servers, [_a, _b]);
      for (final text in [
        'tapcode://pool/share?server=$_a',
        'tapcode://pool/other/f1?server=$_a',
        'tapcode://pool/share/f1',
      ]) {
        expect(parseAppLink(text), isNull, reason: text);
      }
    });

    test('會話與發出通知的那台；轉來的另帶會話所在的那台', () {
      expect(parseAppLink('tapcode://session/$_session?server=$_a'), const AppLink(session: _session, servers: [_a]));
      expect(
        parseAppLink('tapcode://session/s9?server=$_a&origin=$_b'),
        const AppLink(session: 's9', servers: [_a, _b]),
      );
      // 跟發出通知的那台同一台時不重複；前後的空白、大寫的 scheme 與 host 也認得。
      expect(parseAppLink(' TapCode://Session/s9?server=$_a&origin=$_a '), const AppLink(session: 's9', servers: [_a]));
      // 後端照網址的規則編碼：會話 ID 裡的 / ? # 與伺服器的 & 都解得回來。
      expect(
        parseAppLink('tapcode://session/a%2Fb%3Fc=d%23e?server=bb22&origin=a%26b'),
        const AppLink(session: 'a/b?c=d#e', servers: ['bb22', 'a&b']),
      );
    });

    test('不是這種網址的是 null', () {
      for (final text in [
        '',
        'https://example.com/session/s1?server=a',
        'tapcode://open?server=$_a',
        'tapcode://session/?server=$_a',
        'tapcode://session/s1',
        'tapcode://session/s1?server=',
        'tapcode://session/s1/extra?server=$_a',
        '不是网址',
      ]) {
        expect(parseAppLink(text), isNull, reason: text);
      }
    });
  });

  group('收到網址之後', () {
    const link = AppLink(session: 's1', servers: [_a]);
    const relayed = AppLink(session: 's9', servers: [_a, _b]);

    test('目前的工作區裡有那個會話：直接打開，不換伺服器（也不必等其他台的清單）', () {
      expect(nextLinkStep(link, saved: [_a], active: _a, found: true, settled: false), isA<LinkOpen>());
      // 會話在目前這台的中轉裡，網址寫的是別台：照樣直接打開。
      expect(nextLinkStep(relayed, saved: ['c', _a], active: 'c', found: true, settled: true), isA<LinkOpen>());
    });

    test('就是這一台：清單讀到之前等著，讀到了還沒有就是找不到', () {
      expect(nextLinkStep(link, saved: [_a], active: _a, found: false, settled: false), isA<LinkWait>());
      expect(nextLinkStep(link, saved: [_a], active: _a, found: false, settled: true), isA<LinkMissingSession>());
    });

    test('記住的另一台：馬上換過去（不等目前這台的清單）；發出通知的那台優先', () {
      expect(nextLinkStep(link, saved: ['c', _a], active: 'c', found: false, settled: false), const LinkSwitch(_a));
      expect(
        nextLinkStep(relayed, saved: ['c', _a, _b], active: 'c', found: false, settled: true),
        const LinkSwitch(_a),
      );
      // 沒有記住發出通知的那台、直接連接了會話所在的那台：換到那台。
      expect(nextLinkStep(relayed, saved: ['c', _b], active: 'c', found: false, settled: true), const LinkSwitch(_b));
    });

    test('換過去還找不到：換到網址寫的另一台，都找過就是找不到，不會兩台換來換去', () {
      // 在發出通知的那台，它連那台的中轉斷開了：換到直接連接的會話所在的那台。
      expect(nextLinkStep(relayed, saved: [_a, _b], active: _a, found: false, settled: true), const LinkSwitch(_b));
      // 換過去（記下目標與原本的那台）還是沒有。
      expect(
        nextLinkStep(relayed, saved: [_a, _b], active: _b, found: false, settled: true, tried: {_a, _b}),
        isA<LinkMissingSession>(),
      );
    });

    test('這台裝置沒有記住那幾台：清單都讀到了才說找不到伺服器（會話可能在目前這台的中轉裡）', () {
      expect(nextLinkStep(relayed, saved: ['c'], active: 'c', found: false, settled: false), isA<LinkWait>());
      expect(nextLinkStep(relayed, saved: ['c'], active: 'c', found: false, settled: true), isA<LinkMissingServer>());
      expect(nextLinkStep(link, saved: const [], active: null, found: false, settled: true), isA<LinkMissingServer>());
    });

    test('網頁版的網址（`#/s/<會話>`）不帶伺服器：只在目前這台找，清單讀到了沒有就是找不到會話，不換伺服器', () {
      const page = AppLink(session: 's1', servers: []);
      expect(nextLinkStep(page, saved: [_a], active: _a, found: true, settled: false), isA<LinkOpen>());
      expect(nextLinkStep(page, saved: [_a], active: _a, found: false, settled: false), isA<LinkWait>());
      expect(nextLinkStep(page, saved: [_a], active: _a, found: false, settled: true), isA<LinkMissingSession>());
    });

    test('換過去了卻不在那一台（切換失敗，已經提示過）：不再處理', () {
      expect(
        nextLinkStep(link, saved: ['c', _a], active: 'c', found: false, settled: true, tried: {_a, 'c'}),
        isA<LinkDrop>(),
      );
    });
  });
}
