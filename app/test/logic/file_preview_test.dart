// 右側欄「文件」預覽的純邏輯（logic/file_preview.dart）：哪一種檔案怎麼顯示（網頁端 Preview.tsx 的 inlineKind、fillsHeight
// 與 FileCard 的說明；網頁端沒有測試，照它的程式寫案例），預覽網址的範圍，框裡要換網址時怎麼做（App 的 WebView 照網頁端
// iframe 的沙盒）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/file_preview.dart';

void main() {
  test('沙盒跟後端回應標頭的 CSP 一樣，沒有 allow-same-origin', () {
    expect(previewSandbox, 'allow-scripts allow-forms allow-popups allow-modals');
    expect(previewSandbox.contains('allow-same-origin'), isFalse);
    expect(previewSandbox.contains('allow-top-navigation'), isFalse);
  });

  test('prettifyJson：只排壓成一行、讀得懂的 .json（縮排 2），其他照原樣（網頁端 Preview.tsx 的 prettify）', () {
    expect(prettifyJson('a.json', '{"a":1,"b":[true,null]}'), '{\n  "a": 1,\n  "b": [\n    true,\n    null\n  ]\n}');
    expect(prettifyJson('A.JSON', '[1]\n'), '[\n  1\n]');
    // 已經有好幾行、不是 .json、讀不懂的不動。
    expect(prettifyJson('a.json', '{\n"a":1}'), '{\n"a":1}');
    expect(prettifyJson('a.txt', '{"a":1}'), '{"a":1}');
    expect(prettifyJson('a.json', '{"a":'), '{"a":');
  });

  test('lineFact：結尾的一個換行不算一行，空的檔案不寫（網頁端 TextView 的 onFacts）', () {
    expect(lineFact('a\nb\n'), '2 行');
    expect(lineFact('a\nb'), '2 行');
    expect(lineFact('a\n\n'), '2 行');
    expect(lineFact('\n'), '1 行');
    expect(lineFact('a'), '1 行');
    expect(lineFact(''), isNull);
  });

  test('inlinePreview：圖與文字一定能看；網頁要有框，PDF 還要框能顯示 PDF；其他不能', () {
    for (final (frames, pdf) in [(true, true), (true, false), (false, false)]) {
      expect(inlinePreview('image', frames: frames, pdf: pdf), isTrue);
      expect(inlinePreview('text', frames: frames, pdf: pdf), isTrue);
      expect(inlinePreview('other', frames: frames, pdf: pdf), isFalse);
      expect(inlinePreview(null, frames: frames, pdf: pdf), isFalse);
    }
    expect(inlinePreview('html', frames: true, pdf: false), isTrue);
    expect(inlinePreview('html', frames: false, pdf: false), isFalse);
    expect(inlinePreview('pdf', frames: true, pdf: true), isTrue);
    // 網頁版的瀏覽器沒有 PDF 檢視器（Android 的 Chrome 這類）。
    expect(inlinePreview('pdf', frames: true, pdf: false), isFalse);
    expect(inlinePreview('pdf', frames: false, pdf: true), isFalse);
  });

  test('fillsHeight：換到網址之後照種類，網頁與 PDF 撐滿；讀取中先照副檔名', () {
    const both = (frames: true, pdf: true);
    expect(fillsHeight('report.html', 'html', frames: both.frames, pdf: both.pdf), isTrue);
    expect(fillsHeight('report.pdf', 'pdf', frames: both.frames, pdf: both.pdf), isTrue);
    expect(fillsHeight('a.png', 'image', frames: both.frames, pdf: both.pdf), isFalse);
    expect(fillsHeight('a.md', 'text', frames: both.frames, pdf: both.pdf), isFalse);
    expect(fillsHeight('a.zip', 'other', frames: both.frames, pdf: both.pdf), isFalse);
    // 後端照副檔名分種類：xhtml 是網頁，讀取中的副檔名判斷跟網頁端一樣只認 .html、.htm。
    expect(fillsHeight('page.xhtml', 'html', frames: true, pdf: true), isTrue);
    expect(fillsHeight('page.xhtml', null, frames: true, pdf: true), isFalse);
    // 讀取中。
    expect(fillsHeight('docs/Index.HTM', null, frames: true, pdf: true), isTrue);
    expect(fillsHeight('report.html', null, frames: true, pdf: false), isTrue);
    expect(fillsHeight('report.pdf', null, frames: true, pdf: true), isTrue);
    expect(fillsHeight('report.pdf', null, frames: true, pdf: false), isFalse);
    expect(fillsHeight('notes.md', null, frames: true, pdf: true), isFalse);
    // 沒有框（顯示不了網頁）：不撐滿，卡片照一般的高度。
    expect(fillsHeight('report.html', null, frames: false, pdf: false), isFalse);
    expect(fillsHeight('report.html', 'html', frames: false, pdf: false), isFalse);
    expect(fillsHeight('report.pdf', 'pdf', frames: true, pdf: false), isFalse);
  });

  test('fileCardNote：網頁版的瀏覽器顯示不了 PDF 時寫明是瀏覽器的關係，其他照一般的說明', () {
    expect(fileCardNote('pdf', browser: true), '这个浏览器不能在页面里显示 PDF。');
    expect(fileCardNote('pdf', browser: false), '这种文件不能在这里预览。');
    expect(fileCardNote('other', browser: true), '这种文件不能在这里预览。');
    expect(fileCardNote('html', browser: false), '这种文件不能在这里预览。');
  });

  test('previewScope：預覽網址到 nonce 為止；經本機轉過去的也一樣', () {
    expect(previewScope('/api/v1/preview/n0/report.html'), '/api/v1/preview/n0/');
    expect(previewScope('/api/v1/preview/n0/docs/guide.html'), '/api/v1/preview/n0/');
    expect(previewScope('/api/v1/servers/a1/api/preview/n0/report.html'), '/api/v1/servers/a1/api/preview/n0/');
    // 檔名裡又有 preview 的：取第一個。
    expect(previewScope('/api/v1/preview/n0/preview/x.html'), '/api/v1/preview/n0/');
    expect(previewScope('/api/v1/sessions/s1/file'), isNull);
    expect(previewScope('/api/v1/preview/n0'), isNull);
  });

  group('frameStep', () {
    final preview = Uri.parse('http://127.0.0.1:3001/api/v1/preview/n0/report.html');
    FrameStep step(String url, {bool main = true, bool tapped = false}) =>
        frameStep(Uri.parse(url), preview, mainFrame: main, tapped: tapped);

    test('同一個預覽底下的網址留在框裡：自己、旁邊的網頁、錨點、帶查詢', () {
      expect(step('http://127.0.0.1:3001/api/v1/preview/n0/report.html'), FrameStep.stay);
      expect(step('http://127.0.0.1:3001/api/v1/preview/n0/docs/guide.html'), FrameStep.stay);
      expect(step('http://127.0.0.1:3001/api/v1/preview/n0/report.html#top'), FrameStep.stay);
      expect(step('http://127.0.0.1:3001/api/v1/preview/n0/search.html?q=1'), FrameStep.stay);
      expect(step('HTTP://127.0.0.1:3001/api/v1/preview/n0/a.html'), FrameStep.stay);
    });

    test('整個框要換到別處：點了的交給系統的瀏覽器，沒點（頁面自己跳）的擋下', () {
      expect(step('https://example.com/', tapped: true), FrameStep.outside);
      expect(step('https://example.com/'), FrameStep.block);
      expect(step('mailto:me@example.com', tapped: true), FrameStep.outside);
      expect(step('tel:123', tapped: true), FrameStep.outside);
      // 同一台伺服器的其他網址（別的預覽、接口）也不在框裡開。
      expect(step('http://127.0.0.1:3001/api/v1/preview/n1/other.html', tapped: true), FrameStep.outside);
      expect(step('http://127.0.0.1:3001/api/v1/sessions', tapped: true), FrameStep.outside);
      expect(step('http://127.0.0.1:3001/', tapped: false), FrameStep.block);
      // 同一條路徑、不同的埠或主機不是同一個預覽。
      expect(step('http://127.0.0.1:3002/api/v1/preview/n0/report.html', tapped: true), FrameStep.outside);
      expect(step('http://localhost:3001/api/v1/preview/n0/report.html'), FrameStep.block);
      // 用 .. 跳出 nonce 的不算。
      expect(step('http://127.0.0.1:3001/api/v1/preview/n0/../n1/x.html'), FrameStep.block);
    });

    test('交不出去的協定一律擋下（點了也一樣）', () {
      for (final url in [
        'javascript:alert(1)',
        'file:///etc/passwd',
        'data:text/html,hi',
        'about:blank',
        'blob:null/1',
        'https:foo',
      ]) {
        expect(step(url, tapped: true), FrameStep.block, reason: url);
      }
    });

    test('頁面裡的小框照網頁端：http、https、about、data、blob 都可以，其他擋下', () {
      for (final url in [
        'https://www.youtube.com/embed/x',
        'http://example.com/',
        'about:blank',
        'about:srcdoc',
        'data:text/html,hi',
        'blob:null/1',
      ]) {
        expect(step(url, main: false), FrameStep.stay, reason: url);
      }
      expect(step('javascript:alert(1)', main: false), FrameStep.block);
      expect(step('file:///etc/passwd', main: false), FrameStep.block);
    });

    test('handOffAllowed：看不到點擊的平台兩秒內最多交出去一次、一分鐘內最多三次', () {
      final now = DateTime(2026, 11, 14, 10);
      DateTime ago(int seconds) => now.subtract(Duration(seconds: seconds));
      expect(handOffAllowed(const [], now), isTrue);
      expect(handOffAllowed([ago(1)], now), isFalse);
      expect(handOffAllowed([ago(2)], now), isTrue);
      expect(handOffAllowed([ago(30), ago(20), ago(10)], now), isFalse);
      // 一分鐘以前的不算。
      expect(handOffAllowed([ago(90), ago(70), ago(10)], now), isTrue);
    });

    test('經本機轉過去的預覽：範圍是那一台的 nonce', () {
      final relayed = Uri.parse('https://tap.example.com/api/v1/servers/a1/api/preview/n0/report.html');
      expect(
        frameStep(
          Uri.parse('https://tap.example.com/api/v1/servers/a1/api/preview/n0/docs/guide.html'),
          relayed,
          mainFrame: true,
          tapped: false,
        ),
        FrameStep.stay,
      );
      expect(
        frameStep(
          Uri.parse('https://tap.example.com/api/v1/preview/n0/report.html'),
          relayed,
          mainFrame: true,
          tapped: false,
        ),
        FrameStep.block,
      );
    });
  });

  test('previewOrigin：解析預覽網址來源，相對路徑與非 http/https 回傳 null', () {
    expect(previewOrigin('https://tap.example/api/v1/preview/abc/report.html'), 'https://tap.example');
    expect(previewOrigin('http://127.0.0.1:3001/api/v1/preview/abc/report.html'), 'http://127.0.0.1:3001');
    expect(previewOrigin('/relative'), isNull);
    expect(previewOrigin('ftp://a.example/x'), isNull);
  });

  test('HTML 檔的標注：iframe 加沙盒、不帶 Referer，收不透明來源送的標注腳本訊息、連同這一頁的鑰匙轉給 App，截圖讀成 base64', () {
    final page = nestedFramePage(
      Uri.parse('https://tap.example/api/v1/preview/abc/report.html'),
      title: 'report.html "<x>"',
      origin: 'null',
      key: 'k3y',
      sandboxed: true,
      bridge: true,
    );
    expect(page, contains('title="report.html &quot;&lt;x&gt;&quot;"'));
    expect(
      page,
      contains('sandbox="allow-scripts allow-forms allow-popups allow-modals" referrerpolicy="no-referrer"'),
    );
    expect(page, isNot(contains('allow="clipboard')));
    expect(page, contains('origin="null",key="k3y",bridge=true'));
    expect(page, contains('window.$nestedFrameChannel'));
    expect(page, contains('data.tap==="tap-bridge"'));
    expect(page, contains('JSON.stringify({key:key,data:data})'));
    expect(page, contains('readAsDataURL(blob)'));
    // iframe 每次載入完問一次標注腳本在不在。
    expect(page, contains('frame.addEventListener("load"'));
    // 標注腳本的框一塊、手繪靠 pointer 事件：外殼頁一樣登記觸控監聽。
    expect(page, contains('["touchstart","touchmove","touchend"].forEach(function(name){'));
    expect(page, contains('window.addEventListener(name,function(){},{passive:false});'));
    // 來源裡有 `<` 時關不掉 script 標籤。
    final hostile = nestedFramePage(
      Uri.parse('https://tap.example/a.html'),
      title: '',
      origin: 'https://a.example/</script>',
    );
    expect('</script>'.allMatches(hostile).length, 1);
  });
}
