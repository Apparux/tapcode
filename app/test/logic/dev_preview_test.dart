// 開發伺服器的預覽頁（lib/logic/dev_preview.dart，web/src/DevPreview.tsx、storage.ts、previewLogin.ts）：網址列打的字換成路徑、
// 停靠的寬度與放不放得下、框裡換網址怎麼做、預覽裡的登入頁說的話、收掉過期的預覽設備（previewLogin.test.ts 的案例搬過來，
// 預期值不改）、原生的框先載入的那一頁。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/dev_preview.dart';
import 'package:tap_code/logic/file_preview.dart' show FrameStep;

void main() {
  const origin = 'https://preview-5173.example.com';

  test('網址列打的字：路徑照樣、沒有 / 補上、空的是首頁；同一個預覽的完整網址取路徑、查詢與錨點', () {
    expect(typedPath('/login', origin), '/login');
    expect(typedPath('  settings?tab=2  ', origin), '/settings?tab=2');
    expect(typedPath('', origin), '/');
    expect(typedPath('   ', origin), '/');
    expect(typedPath('$origin/a/b?x=1#top', origin), '/a/b?x=1#top');
    expect(typedPath('$origin?x=1', origin), '/?x=1');
    expect(typedPath('HTTPS://PREVIEW-5173.EXAMPLE.COM/a', origin), '/a');
    // 還不知道預覽的來源時，完整網址照樣取路徑。
    expect(typedPath('https://elsewhere.example/a', null), '/a');
    // 別的網站的網址不換過去：照字面當成路徑（網頁端同樣的寫法）。
    expect(typedPath('https://elsewhere.example/a', origin), '/https://elsewhere.example/a');
  });

  test('預覽的來源與網址列淡色的那一段（預設的連接埠不寫）', () {
    expect(previewOrigin('$origin/__tap/enter?ticket=t&next=%2F'), origin);
    expect(previewOrigin('http://p5173.localhost:3001/__tap/enter?ticket=t'), 'http://p5173.localhost:3001');
    expect(previewOrigin('/relative'), isNull);
    expect(previewOrigin('ftp://a.example/x'), isNull);
    expect(previewHost(origin), 'preview-5173.example.com');
    expect(previewHost('http://p5173.localhost:3001'), 'p5173.localhost:3001');
  });

  test('停靠：寬度 360–1400、預設 560；會話區至少 780 才停靠得下，對話至少留 420', () {
    expect(previewWidthOf(null), 560);
    expect(previewWidthOf(200), 360);
    expect(previewWidthOf(5000), 1400);
    expect(previewWidthOf(612.4), 612);
    expect(previewDockable(780), isTrue);
    expect(previewDockable(779), isFalse);
    // 網頁端量的：會話區 1008（1280 減 272 的會話欄）放 560；放不下 560 時照會話區減 420。
    expect(previewDockWidth(560, 1008), 560);
    expect(previewDockWidth(800, 1008), 588);
    expect(previewDockRange(1008), (min: 360.0, max: 588.0));
    expect(previewDockRange(700), (min: 360.0, max: 360.0));
  });

  group('框裡換網址（原生的框：預覽在最外層那一頁的 iframe 裡）', () {
    final preview = Uri.parse('$origin/__tap/enter?ticket=t&next=%2F');
    FrameStep step(String url, {bool main = false, bool tapped = false}) =>
        devFrameStep(Uri.parse(url), preview, mainFrame: main, tapped: tapped);

    test('框裡照網頁端的 iframe：同一個預覽、別的網站都在框裡換；javascript: 這類擋下', () {
      expect(step('$origin/about'), FrameStep.stay);
      expect(step('https://react.dev/learn', tapped: true), FrameStep.stay);
      expect(step('about:blank'), FrameStep.stay);
      expect(step('data:text/html,hi'), FrameStep.stay);
      expect(step('javascript:alert(1)'), FrameStep.block);
      expect(step('file:///etc/passwd'), FrameStep.block);
    });

    test('換掉整個框：同一個預覽擋下（後端只讓 iframe 裡打開），別的網址點了交給系統的瀏覽器，頁面自己跳的擋下', () {
      expect(step('$origin/about', main: true, tapped: true), FrameStep.block);
      expect(step('https://react.dev/', main: true, tapped: true), FrameStep.outside);
      expect(step('mailto:a@example.com', main: true, tapped: true), FrameStep.outside);
      expect(step('https://react.dev/', main: true), FrameStep.block);
      expect(step('https:react.dev', main: true, tapped: true), FrameStep.block);
      expect(step('javascript:alert(1)', main: true, tapped: true), FrameStep.block);
    });
  });

  group('預覽裡的 Tap-Code 登入（previewLogin.test.ts）', () {
    test('外面只認登入頁說的在與不在', () {
      expect(loginPageSignal({'type': previewLoginPage, 'here': true}), isTrue);
      expect(loginPageSignal({'type': previewLoginPage, 'here': false}), isFalse);
      expect(loginPageSignal({'type': previewLoginPage}), isNull);
      expect(loginPageSignal({'type': 'tap-code:bridge', 'here': true}), isNull);
      expect(loginPageSignal(null), isNull);
      expect(loginPageSignal('tap-code:login-page'), isNull);
    });

    test('交給登入頁的訊息：配對碼與鑰匙', () {
      expect(pairIntoMessage('a' * 32, '0' * 64), {'type': 'tap-code:pair', 'code': 'a' * 32, 'secret': '0' * 64});
      expect(previewDeviceName(5173), '开发预览 :5173');
      expect(previewLoginDays, 7);
    });

    test('換了新的之後，這個連接埠以前給預覽、已經過期的收掉；還能用的、別的設備不動', () {
      const now = 1000000;
      final tokens = [
        {'id': 'new', 'label': '开发预览 :5173', 'expiresAt': now + 7 * 86400000},
        {'id': 'old', 'label': '开发预览 :5173', 'expiresAt': now - 1},
        {'id': 'other-browser', 'label': '开发预览 :5173', 'expiresAt': now + 86400000},
        {'id': 'other-port', 'label': '开发预览 :3000', 'expiresAt': now - 1},
        {'id': 'phone', 'label': 'iPhone · Safari', 'expiresAt': now - 1},
        {'id': 'forever', 'label': '开发预览 :5173', 'expiresAt': null},
      ];
      final stale = staleLogins<Map<String, Object?>>(
        tokens,
        '开发预览 :5173',
        'new',
        now: now,
        id: (item) => item['id'] as String,
        label: (item) => item['label'] as String,
        expiresAt: (item) => item['expiresAt'] as int?,
      );
      expect([for (final item in stale) item['id']], ['old']);
    });
  });

  test('原生的框先載入的那一頁：一個撐滿的 iframe 載入帶票的網址（屬性裡的字跳脫），只收預覽來源送的訊息', () {
    final page = nestedFramePage(
      Uri.parse('$origin/__tap/enter?ticket=abc&next=%2F'),
      title: '开发服务器 5173 "<x>"',
      origin: origin,
    );
    expect(page, contains('src="$origin/__tap/enter?ticket=abc&amp;next=%2F"'));
    expect(page, contains('title="开发服务器 5173 &quot;&lt;x&gt;&quot;"'));
    expect(page, contains('allow="clipboard-read; clipboard-write; fullscreen"'));
    expect(page, contains('origin="$origin"'));
    expect(page, contains('event.origin!==origin'));
    expect(page, contains('window.$nestedFrameChannel'));
    expect(page, contains('data.type.indexOf("tap-code:")===0'));
    // 沒開標注：不轉標注腳本的訊息、iframe 載入時不問；送給預覽的目標是預覽的來源。
    expect(page, contains('bridge=false'));
    expect(page, contains('target=origin==="null"?"*":origin'));
    expect(page, isNot(contains('sandbox=')));
    // iOS 的 WebKit 只照最外層頁面登記的觸控監聽把觸控交給網頁：外殼頁自己登記空的、非被動的監聽，框裡的頁面才收得到。
    expect(page, contains('["touchstart","touchmove","touchend"].forEach(function(name){'));
    expect(page, contains('window.addEventListener(name,function(){},{passive:false});'));
    // 來源裡有 `<` 時關不掉 script 標籤。
    final hostile = nestedFramePage(Uri.parse(origin), title: '', origin: 'https://a.example/</script>');
    expect('</script>'.allMatches(hostile).length, 1);
  });

  test('HTML 檔的標注：iframe 加沙盒、不帶 Referer，收不透明來源送的標注腳本訊息、連同這一頁的鑰匙轉給 App，截圖讀成 base64', () {
    final page = nestedFramePage(
      Uri.parse('https://tap.example/api/v1/preview/abc/report.html'),
      title: 'report.html',
      origin: 'null',
      key: 'k3y',
      sandboxed: true,
      bridge: true,
    );
    expect(
      page,
      contains('sandbox="allow-scripts allow-forms allow-popups allow-modals" referrerpolicy="no-referrer"'),
    );
    expect(page, isNot(contains('allow="clipboard')));
    expect(page, contains('origin="null",key="k3y",bridge=true'));
    expect(page, contains('data.tap==="tap-bridge"'));
    expect(page, contains('JSON.stringify({key:key,data:data})'));
    expect(page, contains('readAsDataURL(blob)'));
    // iframe 每次載入完問一次標注腳本在不在。
    expect(page, contains('frame.addEventListener("load"'));
    // 標注腳本的框一塊、手繪靠 pointer 事件：外殼頁一樣登記觸控監聽。
    expect(page, contains('window.addEventListener(name,function(){},{passive:false});'));
  });

  test('網址的路徑、查詢與錨點（標注腳本回報的網址寫進網址列、重新加载回到那一頁）', () {
    expect(previewPathOf('https://preview-5173.example.com/login?next=%2F#top'), '/login?next=%2F#top');
    expect(previewPathOf('https://preview-5173.example.com'), '/');
    expect(previewPathOf('https://preview-5173.example.com?x=1'), '/?x=1');
    expect(previewPathOf('不是网址'), '/');
  });
}
