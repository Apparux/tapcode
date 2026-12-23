import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/cli/codex.dart';
import 'package:tap_code/cli/codex_screen.dart';

void main() {
  test('讀取真實 Codex 活動列，包含窄畫面的中斷提示折行', () {
    expect(codexCompacting(['• Compacting context (0s • esc to interrupt)', '  └ Making room to continue.']), isTrue);
    expect(codex.compacting!(['◦ Compacting context (1m 2s • esc', 'to interrupt)']), isTrue);
    expect(codexCompacting(['Compacting context']), isFalse);
    expect(codexCompacting(['• Context compacted']), isFalse);
    expect(codexCompacting(['• Working (0s • esc to interrupt)']), isFalse);
    expect(codexCompacting(['› 请解释 Compacting context']), isFalse);
    expect(codexCompacting([]), isFalse);
  });
}
