// integration_test/perf_test.dart 的接收端：每一段的時間軸算成摘要（每一幀的建置、繪製時間，掉了幾幀），寫到
// build/<段落>.timeline_summary.json（完整的時間軸在同一個資料夾，可以用 Chrome 的 about:tracing 打開看）。
import 'package:flutter_driver/flutter_driver.dart' as driver;
import 'package:integration_test/integration_test_driver.dart';

Future<void> main() => integrationDriver(
  responseDataCallback: (data) async {
    if (data == null) return;
    for (final entry in data.entries) {
      final timeline = driver.Timeline.fromJson(entry.value as Map<String, dynamic>);
      await driver.TimelineSummary.summarize(timeline)
          .writeTimelineToFile(entry.key, pretty: true, includeSummary: true);
    }
  },
);
