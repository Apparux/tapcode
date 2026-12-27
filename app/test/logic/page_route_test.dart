// 網頁版的網址（lib/logic/page_route.dart，網頁端 resultLink.ts 的 linkTarget）：`#/s/<會話>`、交付卡的 `?result`、以前整頁切換伺服器
// 時的 `@<伺服器>/`。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/page_route.dart';

void main() {
  test('會話的網址：會話 ID、要不要打開交付卡；以前帶伺服器的那一段照樣認得', () {
    expect(parseSessionRoute('/s/3f2a-b9'), const SessionRoute('3f2a-b9'));
    expect(parseSessionRoute('/s/s9?result'), const SessionRoute('s9', result: true));
    expect(parseSessionRoute('/@nas-01/s/s9'), const SessionRoute('s9'));
    expect(parseSessionRoute('/@nas-01/s/s9?result'), const SessionRoute('s9', result: true));
  });

  test('不是會話的網址：首頁、配對碼、多了東西的', () {
    for (final fragment in ['', '/', '/pair/ABCD1234', '/s/', '/s/a/b', '/s/a?other', 's/a']) {
      expect(parseSessionRoute(fragment), isNull, reason: fragment);
    }
    expect(isHomeFragment(''), isTrue);
    expect(isHomeFragment('/'), isTrue);
    expect(isHomeFragment('/pair/ABCD1234'), isFalse);
  });

  test('通知帶的網址（server/src/push.rs 的 url）與寫回網址的那一段', () {
    expect(notificationRoute('/#/s/s1'), const SessionRoute('s1'));
    expect(notificationRoute('https://tap.example.com/#/s/s1?result'), const SessionRoute('s1', result: true));
    expect(notificationRoute('/'), isNull);
    expect(notificationRoute('/#/pool/share/f1?server=nas'), isNull);
    expect(notificationPool('/#/pool/share/f1?server=nas'), const PoolRoute('f1', server: 'nas'));
    expect(
      notificationPool('https://tap.example.com/#/pool/replica/r1?server=nas'),
      const PoolRoute('r1', server: 'nas', replica: true),
    );
    for (final url in [
      '/',
      '/#/s/s1',
      '/#/pool/share/f1',
      '/#/pool/other/f1?server=nas',
      '/#/pool/share/a/b?server=n',
    ]) {
      expect(notificationPool(url), isNull, reason: url);
    }
    expect(sessionFragment('s1'), '/s/s1');
    expect(sessionFragment(null), '/');
  });
}
