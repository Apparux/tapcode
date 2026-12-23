// 「标注这个画面…」送進輸入卡的那段話（lib/logic/self_annotate.dart 的 screenOf 寫畫面，那段話用預覽、檔案的標注共用的
// lib/logic/preview_feedback.dart 的 feedbackText）：web/src/selfAnnotate.test.ts 的案例照搬、預期值不改；有截圖時的那一行照
// web/src/previewFeedback.ts 的 feedbackText（沒有記號時不寫「红框编号对应…」）；放進輸入卡照 web/src/SessionView.tsx 的
// putFeedback（草稿是空的換成這段話，有字時接在後面另起一行）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/preview_feedback.dart';
import 'package:tap_code/logic/self_annotate.dart';

/// App 截的畫面：沒有記號、沒有報錯（pages/self_annotate.dart 照這樣寫）。
String selfText({
  String note = '',
  required String screen,
  required int width,
  required int height,
  required bool phone,
  String? image,
}) => feedbackText(
  FeedbackDraft(note: note, page: PreviewPage('', width, height), picks: const [], phone: phone, screen: screen),
  image,
);

void main() {
  group('標注 Tap-Code 自己的畫面', () {
    test('寫是哪個畫面：網址的路由與深淺色', () {
      expect(screenOf('#/s/abc', 'dark'), 'Tap-Code /s/abc，深色');
      expect(screenOf('', null), 'Tap-Code /，浅色');
      expect(screenOf(sessionHash('abc'), 'light'), 'Tap-Code /s/abc，浅色');
    });

    test('送出的那段話寫「画面」，不寫頁面網址', () {
      final text = selfText(
        note: '胶囊挡住了宠物',
        screen: screenOf('#/s/abc', 'light'),
        width: 390,
        height: 844,
        phone: true,
      );
      expect(text, ['界面反馈：胶囊挡住了宠物', '画面：Tap-Code /s/abc，浅色（视口 390×844，手机尺寸）'].join('\n'));
    });

    test('App 截的畫面：沒寫說明時寫「见下面标出的地方」，截圖的引用接在最後（沒有記號，不寫红框编号）', () {
      final text = selfText(
        screen: screenOf(sessionHash('abc'), 'dark'),
        width: 1280,
        height: 860,
        phone: false,
        image: '@.tap-code/uploads/preview-标注-1a2b3c.png',
      );
      expect(
        text,
        [
          '界面反馈：见下面标出的地方',
          '画面：Tap-Code /s/abc，深色（视口 1280×860）',
          '截图：@.tap-code/uploads/preview-标注-1a2b3c.png',
        ].join('\n'),
      );
      // 說明前後的空白拿掉；只有空白的跟沒寫一樣；沒有截圖（或引用是空的）不寫那一行。
      expect(
        selfText(note: '  间距太大 ', screen: 'Tap-Code /，浅色', width: 402, height: 874, phone: true),
        '界面反馈：间距太大\n画面：Tap-Code /，浅色（视口 402×874，手机尺寸）',
      );
      expect(
        selfText(note: ' ', screen: 'Tap-Code /，浅色', width: 402, height: 874, phone: true, image: ''),
        '界面反馈：见下面标出的地方\n画面：Tap-Code /，浅色（视口 402×874，手机尺寸）',
      );
    });

    test('放進輸入卡：草稿是空的換成這段話；有字時接在後面另起一行，前面不是空白就補一格，最後補一格', () {
      const text = '界面反馈：见下面标出的地方\n画面：Tap-Code /s/abc，浅色（视口 402×874，手机尺寸）';
      expect(withFeedback('', text), text);
      expect(withFeedback('  \n', text), text);
      expect(withFeedback('先看这里', text), '先看这里 \n$text ');
      expect(withFeedback('先看这里 ', text), '先看这里 \n$text ');
      expect(withFeedback('先看这里\n', text), '先看这里\n\n$text ');
    });
  });
}
