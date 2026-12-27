// 搬自 web/src/controlReclaim.test.ts：同一批案例、同樣的預期值。
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/control_reclaim.dart';

void main() {
  group('reclaimStep', () {
    test('沒有在接回：照常處理', () {
      expect(reclaimStep(false, false, true), ReclaimStep.apply);
      expect(reclaimStep(false, true, true), ReclaimStep.apply);
      expect(reclaimStep(false, false, false), ReclaimStep.apply);
    });

    test('自己重新接上、還在接回：舊連線還握著就等，空出來就要一次，狀態先不動', () {
      expect(reclaimStep(true, false, true), ReclaimStep.wait);
      expect(reclaimStep(true, false, false), ReclaimStep.acquire);
    });

    test('回到自己手上：結束接回，照常處理', () {
      expect(reclaimStep(true, true, true), ReclaimStep.done);
    });
  });

  test('觀看頁面不參與空位競爭，只有初次開啟與原持有者申請', () {
    expect(shouldAcquireControl(false, false), isTrue);
    expect(shouldAcquireControl(true, true), isTrue);
    expect(shouldAcquireControl(true, false), isFalse);
  });

  group('acquiringAfter', () {
    test('送出申請之後先收到接上那一刻的狀態（空著、不是你的）：申請還在路上，接著等', () {
      expect(acquiringAfter(true, false, false, false), isTrue);
      // 那一則又送出一次申請（初次開啟）：照樣等。
      expect(acquiringAfter(true, true, false, false), isTrue);
    });

    test('拿到了：不等', () {
      expect(acquiringAfter(true, false, true, true), isFalse);
      expect(acquiringAfter(true, true, true, true), isFalse);
    });

    test('別台握著（打開時已在用、或剛好被別台拿走）：後端不給，不等，照別台在用處理', () {
      expect(acquiringAfter(true, false, false, true), isFalse);
    });

    test('打開時接管別台（附屬終端）：等接管的回覆', () {
      expect(acquiringAfter(false, true, false, true), isTrue);
    });

    test('沒有送出申請的觀看頁面：輸入權空著也不算在等', () {
      expect(acquiringAfter(false, false, false, false), isFalse);
      expect(acquiringAfter(false, false, false, true), isFalse);
    });
  });

  group('controlAway', () {
    test('打開會話、在等申請的回覆：不變灰', () {
      expect(controlAway(true, true, false, true), isFalse);
    });

    test('別台在用、或輸入權空著而這台只在看：變灰，浮出切換的入口', () {
      expect(controlAway(true, true, false, false), isTrue);
    });

    test('這台握著、還沒連上、會話已結束：不變灰', () {
      expect(controlAway(true, true, true, false), isFalse);
      expect(controlAway(true, false, false, false), isFalse);
      expect(controlAway(false, true, false, false), isFalse);
    });
  });

  group('arrivedFromOther', () {
    test('按「切换到这台」時別台正握著、之後輸入權到了這台：亮一下', () {
      expect(arrivedFromOther(true, true), isTrue);
    });

    test('打開會話、斷線後申請回來、輸入權空著時切換：不亮', () {
      expect(arrivedFromOther(false, true), isFalse);
    });

    test('切換還沒成（斷線、會話結束）：不亮', () {
      expect(arrivedFromOther(true, false), isFalse);
    });
  });

  group('newPageKey', () {
    test('32 個十六進位字，後端收得下（英文字母、數字、-、_，最多 64 個）', () {
      final key = newPageKey();
      expect(key, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(key, matches(RegExp(r'^[A-Za-z0-9_-]{1,64}$')));
    });

    test('每一頁各自一個：不會撞到別頁的', () {
      expect({for (var i = 0; i < 200; i++) newPageKey()}, hasLength(200));
    });

    test('照給的亂數，每個位元組兩個字、不足補零', () {
      final random = _Bytes([0, 1, 15, 16, 255, 171, ...List.filled(10, 0)]);
      expect(newPageKey(random), '00010f10ffab00000000000000000000');
    });
  });

  group('hasOtherConnectedDevice', () {
    test('只有本裝置（含同裝置多分頁）時為 false；有不同 device 或未知 self 時為 true', () {
      expect(hasOtherConnectedDevice(const [], 'att_1'), isFalse);
      expect(hasOtherConnectedDevice(const [(id: 'att_1', device: 'cred_a')], 'att_1'), isFalse);
      expect(
        hasOtherConnectedDevice(const [(id: 'att_1', device: 'cred_a'), (id: 'att_2', device: 'cred_a')], 'att_1'),
        isFalse,
      );
      expect(
        hasOtherConnectedDevice(const [
          (id: 'att_1', device: 'cred_a:relay_1'),
          (id: 'att_2', device: 'cred_a:relay_2'),
        ], 'att_1'),
        isTrue,
      );
      expect(hasOtherConnectedDevice(const [(id: 'att_other', device: 'cred_b')], null), isTrue);
    });
  });

  group('isHttpInputControlDenied 與 sanitizeControlDenialMessage', () {
    test('精確識別 409 輸入權拒絕，不誤判其他業務 409', () {
      expect(isHttpInputControlDenied(409, 'control_required', '当前设备尚未取得输入权，请先切换到这台'), isTrue);
      expect(isHttpInputControlDenied(409, 'input_control_required', '控制权保留在另一台设备，请先切换到这台'), isTrue);
      expect(isHttpInputControlDenied(409, null, '输入权属于其他设备，请先切换到这台'), isTrue);
      expect(isHttpInputControlDenied(409, 'stale_attempt', '任务状态已变化，请刷新后重试'), isFalse);
      expect(isHttpInputControlDenied(409, null, '统筹休假中，请先恢复或移交'), isFalse);
      expect(isHttpInputControlDenied(500, 'control_required', '服务器错误'), isFalse);
    });

    test('已確認只有本裝置時改寫「另一台设备／其他设备」為尚未取得輸入權；有他台或未知時保留原訊息', () {
      expect(sanitizeControlDenialMessage('控制权保留在另一台设备，请先切换到这台', knownSingleDevice: true), '当前设备尚未取得输入权，请先切换到这台');
      expect(sanitizeControlDenialMessage('输入权属于其他设备，请先切换到这台', knownSingleDevice: true), '当前设备尚未取得输入权，请先切换到这台');
      expect(sanitizeControlDenialMessage('输入权属于其他设备，请先切换到这台', knownSingleDevice: false), '输入权属于其他设备，请先切换到这台');
    });
  });
}

/// 依序給出這幾個位元組的亂數（測試用）。
class _Bytes implements Random {
  _Bytes(this._bytes);

  final List<int> _bytes;
  var _at = 0;

  @override
  int nextInt(int max) => _bytes[_at++] % max;

  @override
  bool nextBool() => throw UnimplementedError();

  @override
  double nextDouble() => throw UnimplementedError();
}
