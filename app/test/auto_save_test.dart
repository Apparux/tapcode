// 改了就存的單一值（lib/state/auto_save.dart 的 ValueSaver，程式路徑在用）：存的順序、撤銷、重試與填寫有誤。
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/state/auto_save.dart';

void main() {
  test('正在存時只記最新的那一個，存完接著存；存好可撤銷，撤銷後換回畫面', () async {
    final writes = <String?>[];
    final gates = <Completer<void>>[];
    String? restored = 'unset';
    final saver = ValueSaver<String?>(null, (value) {
      writes.add(value);
      final gate = Completer<void>();
      gates.add(gate);
      return gate.future;
    }, onRestore: (value) => restored = value);
    addTearDown(saver.dispose);

    final first = saver.save('/a');
    expect(saver.saving, isTrue);
    // 存的時候又改兩次：只留最後一個。
    unawaited(saver.save('/b'));
    unawaited(saver.save('/c'));
    gates.single.complete();
    await Future<void>.delayed(Duration.zero);
    expect(writes, ['/a', '/c']);
    gates.last.complete();
    expect(await first, isTrue);
    expect(saver.saved, '/c');
    expect(saver.savedAt, isNotNull);
    expect(saver.canUndo, isTrue);

    // 撤銷：存回上一次存好之前的那一個，畫面跟著換。
    saver.undo();
    await Future<void>.delayed(Duration.zero);
    expect(writes.last, '/a');
    gates.last.complete();
    await Future<void>.delayed(Duration.zero);
    expect(saver.saved, '/a');
    expect(restored, '/a');
    // 撤銷的那一次不能再撤銷。
    expect(saver.canUndo, isFalse);
  });

  test('存不進去寫原因、可照同一個重試；填寫有誤只寫原因、不能重試', () async {
    var fail = true;
    final saver = ValueSaver<String?>(null, (value) async {
      if (fail) throw StateError('磁盘已满');
    });
    addTearDown(saver.dispose);

    expect(await saver.save('/opt/x'), isFalse);
    expect(saver.error, startsWith('保存失败：'));
    expect(saver.canRetry, isTrue);
    expect(saver.saved, isNull);
    fail = false;
    expect(await saver.retry(), isTrue);
    expect(saver.error, isNull);
    expect(saver.saved, '/opt/x');

    saver.problem('请输入绝对路径');
    expect(saver.error, '请输入绝对路径');
    expect(saver.canRetry, isFalse);
    saver.problem(null);
    expect(saver.error, isNull);
  });
}
