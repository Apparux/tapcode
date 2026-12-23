// 驗證 tool/test_all.dart 依 WEB_SLOT_HELD 與本機邏輯核心數推算預設併發數的規則。
import 'package:flutter_test/flutter_test.dart';

import '../tool/test_all.dart' show defaultJobs, resolveDefaultJobs;

void main() {
  test('resolveDefaultJobs：依佔槽與核心數推算併發，不在 web-slot 內維持安全預設 2', () {
    // 6 核：雙槽 6、單槽 3、未排隊 2
    expect(resolveDefaultJobs(processors: 6, slotHeld: 'both'), 6);
    expect(resolveDefaultJobs(processors: 6, slotHeld: '1'), 3);
    expect(resolveDefaultJobs(processors: 6, slotHeld: '2'), 3);
    expect(resolveDefaultJobs(processors: 6, slotHeld: ''), defaultJobs);

    // 4 核：雙槽 4、單槽 2、未排隊 2
    expect(resolveDefaultJobs(processors: 4, slotHeld: 'both'), 4);
    expect(resolveDefaultJobs(processors: 4, slotHeld: '1'), 2);
    expect(resolveDefaultJobs(processors: 4, slotHeld: '2'), 2);
    expect(resolveDefaultJobs(processors: 4, slotHeld: ''), defaultJobs);

    // 8 核：雙槽 8、單槽 4；低核心不低於 2；未知值退回 2
    expect(resolveDefaultJobs(processors: 8, slotHeld: 'both'), 8);
    expect(resolveDefaultJobs(processors: 8, slotHeld: '1'), 4);
    expect(resolveDefaultJobs(processors: 1, slotHeld: 'both'), defaultJobs);
    expect(resolveDefaultJobs(processors: 2, slotHeld: '1'), defaultJobs);
    expect(resolveDefaultJobs(processors: 6, slotHeld: 'other'), defaultJobs);
  });
}
