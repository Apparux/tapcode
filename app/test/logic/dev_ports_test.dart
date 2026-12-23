// 自己輸入的連接埠（web/src/devPortLevel.tsx 的 ManualPort：輸入框只留數字、最多 5 位；1024 到 65535 才打得開）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/dev_ports.dart';

void main() {
  test('輸入框只留數字，最多 5 位', () {
    expect(portDigits('51a73'), '5173');
    expect(portDigits(':8080 '), '8080');
    expect(portDigits('1234567'), '12345');
    expect(portDigits('５１７３'), '');
    expect(portDigits(''), '');
  });

  test('1024 到 65535 才打得開；空的、太小、太大的不行', () {
    expect(manualPort('5173'), 5173);
    expect(manualPort('1024'), 1024);
    expect(manualPort('65535'), 65535);
    expect(manualPort('01024'), 1024);
    expect(manualPort(''), isNull);
    expect(manualPort('80'), isNull);
    expect(manualPort('1023'), isNull);
    expect(manualPort('65536'), isNull);
  });
}
