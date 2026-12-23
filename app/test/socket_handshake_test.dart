// Flutter 的假 HTTP 回應拒絕升級，SDK 的 detachSocket 清理失敗仍只應回報一次連線失敗。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/platform/platform.dart';

void main() {
  testWidgets('拒絕握手與清理失敗不外漏未捕捉例外', (tester) async {
    Object? failure;
    await tester.runAsync(() async {
      try {
        await connectSocket('ws://127.0.0.1:1/events', const Duration(seconds: 1));
      } catch (error) {
        failure = error;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await SocketClosures.drain();
    });
    expect(failure, isNotNull);
    expect(tester.takeException(), isNull);
  });
}
