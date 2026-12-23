// 搬自 web/src/devices.test.ts 的 describeAgent：同一批案例、同樣的預期值；另加 deviceSummary 與清單的順序。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/stream.dart';
import 'package:tap_code/logic/devices.dart';

/// macOS 的 Tap-Code 应用（WKWebView 預設的 User-Agent）。
const macWebView = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)';

SessionDevice device(String id, String machine, {bool controlling = false, int since = 0, String name = ''}) =>
    SessionDevice({'id': id, 'device': machine, 'name': name, 'controlling': controlling, 'since': since});

void main() {
  group('describeAgent', () {
    test('recognizes phones, tablets and desktops with their browsers', () {
      expect(
        describeAgent(
          'Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1',
        ),
        (device: 'iPhone', browser: 'Safari', kind: 'phone'),
      );
      expect(
        describeAgent(
          'Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) CriOS/140.0 Mobile/15E148 Safari/604.1',
        ).browser,
        'Chrome',
      );
      expect(
        describeAgent(
          'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36',
        ),
        (device: 'Mac', browser: 'Chrome', kind: 'desktop'),
      );
      expect(
        describeAgent(
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36 Edg/141.0.0.0',
        ),
        (device: 'Windows', browser: 'Edge', kind: 'desktop'),
      );
      expect(
        describeAgent(
          'Mozilla/5.0 (Linux; Android 15; Pixel 9) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0 Mobile Safari/537.36',
        ),
        (device: 'Android', browser: 'Chrome', kind: 'phone'),
      );
      expect(describeAgent('Mozilla/5.0 (X11; Linux x86_64; rv:142.0) Gecko/20100101 Firefox/142.0'), (
        device: 'Linux',
        browser: 'Firefox',
        kind: 'desktop',
      ));
    });

    test('falls back for missing or unknown agents', () {
      expect(describeAgent(null), (device: '未知设备', browser: '浏览器', kind: 'desktop'));
    });

    test('a web view inside an app (no Safari in the agent) is not Safari', () {
      expect(describeAgent(macWebView), (device: 'Mac', browser: 'App', kind: 'desktop'));
    });
  });

  test('幾台裝置、誰在輸入；清單照正在輸入、這個頁面、其他的排', () {
    final list = [
      device('a', 'm1', since: 3),
      device('b', 'm2', controlling: true, name: 'iPhone', since: 5),
      device('c', 'm1', since: 1),
    ];
    expect(deviceSummary(list, 'a'), (machines: 2, typing: 'iPhone 正在输入'));
    expect(deviceSummary([device('a', 'm1', controlling: true)], 'a').typing, '这个页面正在输入');
    expect(sortedDevices(list, 'a').map((item) => item.id), ['b', 'a', 'c']);
  });

  // 搬自 web/src/devices.test.ts 的 nearestValidity。
  group('nearestValidity', () {
    final now = DateTime.utc(2026, 10, 21).millisecondsSinceEpoch;
    const day = 86400000;
    test('改有效期時先選剩下的天數最接近的那一個', () {
      expect(nearestValidity(null, now), 'forever');
      expect(nearestValidity(now + 20 * 3600000, now), '1');
      expect(nearestValidity(now + 6 * day, now), '7');
      expect(nearestValidity(now + 7 * day, now), '7');
      expect(nearestValidity(now + (29.8 * day).round(), now), '30');
      expect(nearestValidity(now + 200 * day, now), '90');
    });
    test('過期的先選 30 天', () {
      expect(nearestValidity(now - day, now), '30');
    });
  });

  test('到期說明：永久、還剩幾天或幾小時、已過期', () {
    final now = DateTime(2026, 11, 12, 10).millisecondsSinceEpoch;
    expect(expiryText(null, now), '永久有效');
    expect(expiryText(now + 7 * 86400000, now), '还剩 7 天');
    expect(expiryText(now + 5 * 3600000 + 1000, now), '还剩 5 小时');
    expect(expiryText(now + 60000, now), '还剩 1 小时');
    expect(expiryText(now - 1, now), '已过期');
    expect(validDays('forever'), isNull);
    expect(validDays('30'), 30);
  });

  test('用過的時間接「前」，日期今年的只寫月日', () {
    expect(agoText('3小时'), '3小时前');
    expect(agoText('12分钟'), '12分钟前');
    expect(agoText('刚刚'), '刚刚');
    expect(agoText('10-1'), '10-1');
    final now = DateTime(2026, 11, 12, 10).millisecondsSinceEpoch;
    expect(dayText(DateTime(2026, 3, 5, 9).millisecondsSinceEpoch, now), '3-5');
    expect(dayText(DateTime(2025, 11, 12, 9).millisecondsSinceEpoch, now), '2025年11月12日');
  });
}
