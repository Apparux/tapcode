// 建議添加到主屏幕、能不能推送（lib/logic/home_screen.dart，網頁端 homeScreen.test.ts、push.ts）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/home_screen.dart';

const _iPhoneSafari =
    'Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Mobile/15E148 Safari/604.1';
const _iPadSafari =
    'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Safari/605.1.15';
const _chrome =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Safari/537.36';

void main() {
  test('只在 iPhone、iPad 的 Safari 裡、還不是主屏幕 App 時建議', () {
    expect(suggestHomeScreen(_iPhoneSafari, standalone: false), isTrue);
    expect(suggestHomeScreen(_iPhoneSafari, standalone: true), isFalse);
    // iPadOS 的 Safari 自稱 Mac：照觸控點數認出來；真的 Mac 不建議。
    expect(suggestHomeScreen(_iPadSafari, standalone: false, touchPoints: 5), isTrue);
    expect(suggestHomeScreen(_iPadSafari, standalone: false), isFalse);
    expect(suggestHomeScreen(_chrome, standalone: false), isFalse);
  });

  test('其他 App 裡的瀏覽器沒有 Safari 的「添加到主屏幕」：不建議', () {
    for (final app in ['CriOS/150.0', 'FxiOS/140', 'MicroMessenger/8.0', 'GSA/400']) {
      final agent = _iPhoneSafari.replaceFirst('Mobile/15E148', 'Mobile/15E148 $app');
      expect(suggestHomeScreen(agent, standalone: false), isFalse, reason: app);
    }
  });

  test('能不能推送：要 HTTPS、要瀏覽器有推送；iPhone 沒加到主屏幕時寫明要先添加', () {
    String? reason({
      bool secure = true,
      bool worker = true,
      bool push = true,
      bool apple = false,
      bool standalone = false,
    }) =>
        pushUnavailableReason(secure: secure, worker: worker, pushManager: push, apple: apple, standalone: standalone);
    expect(reason(), isNull);
    expect(reason(secure: false), '需要 HTTPS 才能在页面关着时推送');
    expect(reason(push: false, apple: true), 'iPhone 需先添加到主屏幕，从主屏幕打开才能推送');
    expect(reason(push: false, apple: true, standalone: true), '此浏览器不支持后台推送');
    expect(reason(worker: false), '此浏览器不支持后台推送');
    expect(appleMobile(_iPhoneSafari), isTrue);
    expect(appleMobile(_iPadSafari, touchPoints: 5), isTrue);
    expect(appleMobile(_chrome), isFalse);
  });
}
