// 設定頁改的偏好（lib/logic/settings_draft.dart）：改了馬上寫進偏好，跟現在的一樣就不動；對照照內容比。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/settings_draft.dart';

void main() {
  test('對照照內容比：一樣的不算改過', () {
    expect(sameDraft(14, 14), isTrue);
    expect(sameDraft(14, 13), isFalse);
    expect(sameDraft(const {'default': 'system'}, const {'default': 'system'}), isTrue);
    expect(sameDraft(const {'default': 'dark'}, const {'default': 'system'}), isFalse);
    expect(sameDraft(const {'claude': false}, const {'claude': false}), isTrue);
    expect(sameDraft(const {'claude': false}, const <String, bool>{}), isFalse);
  });
}
