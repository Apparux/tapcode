// 工作區收掉之後（state/workspace.dart 的 ServerSpace）：還在路上的請求回來時不再通知、不寫進已收掉的值，
// 避免經本機轉發的 /info 請求在收掉後回來仍觸發通知。
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';

/// 每個 GET 都等到測試放行才回。
class _HeldApi extends Api {
  _HeldApi() : super('http://fake');

  final waiting = <String, Completer<Object?>>{};

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    final answer = waiting.putIfAbsent(path, Completer<Object?>.new);
    return await answer.future as T;
  }
}

class _Space extends ServerSpace {
  _Space(this.held) : super(const Server(id: 'r1', name: 'nas-01', address: 'http://fake', token: 't'));

  final _HeldApi held;

  @override
  Api get api => held;
}

void main() {
  test('收掉之後才回來的清單：不通知、不丟錯', () async {
    final api = _HeldApi();
    final space = _Space(api);
    var notified = 0;
    space.addListener(() => notified++);
    final reading = space.refresh();
    await Future<void>.delayed(Duration.zero);
    expect(api.waiting.keys, contains('/sessions'));
    space.dispose();
    api.waiting['/sessions']!.complete(<Object?>[]);
    // 舊寫法：回來後通知已收掉的 ServerSpace，丟出「used after being disposed」。
    await reading;
    expect(notified, 0);
  });

  test('收掉之後才回來的本機用量：不寫進已收掉的值', () async {
    final api = _HeldApi();
    final space = _Space(api);
    final stop = space.watchMachine();
    await Future<void>.delayed(Duration.zero);
    expect(api.waiting.keys, contains('/system/resources'));
    stop();
    space.dispose();
    api.waiting['/system/resources']!.complete(<String, Object?>{'at': 1, 'cpu': 20});
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    // 舊寫法先寫進值、通知時才丟錯（被 catch 吞掉），值留在已收掉的 ValueNotifier 上。
    expect(space.machine.value, isNull);
  });
}
