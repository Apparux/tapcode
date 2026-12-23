// 金鑰預設遮起來（ui/secret_eye.dart）：清單上只露最後四個字，輸入框點擊眼睛才露出原文。
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/cli/codex_provider.dart' show codexKeyShown;
import 'package:tap_code/ui/agent_pages.dart' show AutoText;
import 'package:tap_code/ui/secret_eye.dart';

import 'login_test.dart' show phone, wrap;

void main() {
  test('清單上的金鑰只露最後四個字，太短的全遮', () {
    expect(maskSecret('mp-secret-token-1234'), '••••1234');
    expect(maskSecret('short'), '••••');
    expect(maskSecret('  12345678  '), '••••');
  });

  test('Codex 供應者卡片：環境變數照寫名稱，Bearer token 與 HTTP 標頭遮起來，已遮過的不再遮', () {
    expect(codexKeyShown('环境变量 MAGPIE_API_KEY'), '环境变量 MAGPIE_API_KEY');
    expect(codexKeyShown('env MAGPIE_API_KEY'), 'env MAGPIE_API_KEY');
    expect(codexKeyShown('mp-secret-token-1234'), '••••1234');
    expect(codexKeyShown('X-Api-Key hk-abcdefghijkl'), 'X-Api-Key ••••ijkl');
    expect(codexKeyShown('••••1234'), '••••1234');
    expect(codexKeyShown('X-Api-Key ••••ijkl'), 'X-Api-Key ••••ijkl');
  });

  testWidgets('金鑰輸入框預設遮起來，點擊眼睛露出原文、再點擊遮回；一般欄位沒有眼睛', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      wrap(
        Column(
          children: [
            AutoText(label: '密钥', value: 'sk-test-1234', secret: true, onCommit: (_) {}),
            AutoText(label: 'API 地址', value: 'https://example.com', onCommit: (_) {}),
          ],
        ),
        Brightness.light,
      ),
    );
    CupertinoTextField field(int index) =>
        tester.widgetList<CupertinoTextField>(find.byType(CupertinoTextField)).elementAt(index);
    // 畫出來的字（遮起來時是圓點）。
    String drawn(int index) =>
        field(index).controller!
            .buildTextSpan(context: tester.element(find.byType(CupertinoTextField).at(index)), withComposing: false)
            .toPlainText();
    // 不用密碼欄位：網頁版的瀏覽器與 iCloud 鑰匙圈會把金鑰存成網站的密碼。
    expect(field(0).obscureText, isFalse);
    expect(field(1).obscureText, isFalse);
    expect(field(0).controller!.text, 'sk-test-1234');
    expect(drawn(0), '•' * 'sk-test-1234'.length);
    expect(drawn(1), 'https://example.com');
    expect(find.bySemanticsLabel('显示密钥'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('显示密钥'));
    await tester.pump();
    expect(drawn(0), 'sk-test-1234');
    expect(find.bySemanticsLabel('隐藏密钥'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('隐藏密钥'));
    await tester.pump();
    expect(drawn(0), '•' * 'sk-test-1234'.length);
  });
}
