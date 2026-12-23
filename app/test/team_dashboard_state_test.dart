// 團隊面板的讀取（state/team_dashboard.dart）：打開時讀一次、推送前進時 15 秒內最多重讀一次、停在面板上每 60 秒
// 重讀、不在畫面上時不讀、重讀時保留舊資料、換時間窗馬上重讀、只採用最後一次的結果。用 testWidgets 的假時間與假 Api。
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/team_dashboard.dart';
import 'package:tap_code/state/team_dashboard.dart';

import 'reconnect_test.dart' show FakeApi;
import 'team_dashboard_fixture.dart';

void main() {
  late FakeApi api;
  List<String> reads() => [
    for (final (method, path) in api.requests)
      if (method == 'GET' && path.contains('/dashboard')) path,
  ];

  setUp(() {
    api = FakeApi()..answer = (method, path) => path.contains('/dashboard') ? sampleDashboardJson() : null;
  });

  testWidgets('打开时读一次，带时间窗与时区；不在画面上时不读', (tester) async {
    final controller = TeamDashboardController(api: api, teamId: 'team 1', tz: 480);
    addTearDown(controller.dispose);
    await tester.pump(const Duration(minutes: 5));
    expect(reads(), isEmpty);
    controller.setVisible(true);
    await tester.pump();
    expect(reads(), ['/teams/team%201/dashboard?range=7d&tz=480']);
    expect(controller.data!.headline.tasksDone.value, 46);
    expect(controller.loading, isFalse);
    controller.setVisible(false);
    await tester.pump(const Duration(minutes: 5));
    expect(reads(), hasLength(1), reason: '不在画面上时不轮询');
  });

  testWidgets('停在面板上每 60 秒重读', (tester) async {
    final controller = TeamDashboardController(api: api, teamId: 't1', tz: 0);
    addTearDown(controller.dispose);
    controller.setVisible(true);
    await tester.pump();
    await tester.pump(const Duration(seconds: 59));
    expect(reads(), hasLength(1));
    await tester.pump(const Duration(seconds: 1));
    expect(reads(), hasLength(2));
    await tester.pump(const Duration(seconds: 60));
    expect(reads(), hasLength(3));
    controller.setVisible(false);
  });

  testWidgets('推送前进时 15 秒内最多重读一次；没前进不读', (tester) async {
    final controller = TeamDashboardController(api: api, teamId: 't1', tz: 0);
    addTearDown(controller.dispose);
    controller.noteTeam(lastSeq: 10, revision: 1);
    controller.setVisible(true);
    await tester.pump();
    expect(reads(), hasLength(1));
    // 刚读过：推送前进时等到 15 秒才重读，期间再来几次都只读一次。
    controller.noteTeam(lastSeq: 11, revision: 1);
    await tester.pump(const Duration(seconds: 5));
    controller.noteTeam(lastSeq: 12, revision: 1);
    controller.noteTeam(lastSeq: 12, revision: 2);
    await tester.pump(const Duration(seconds: 9));
    expect(reads(), hasLength(1));
    await tester.pump(const Duration(seconds: 1));
    expect(reads(), hasLength(2));
    // 没前进：不读。
    controller.noteTeam(lastSeq: 12, revision: 2);
    await tester.pump(const Duration(seconds: 20));
    expect(reads(), hasLength(2));
    // 距上次读取已超过 15 秒：马上读。
    controller.noteTeam(lastSeq: 13, revision: 2);
    await tester.pump();
    expect(reads(), hasLength(3));
    controller.setVisible(false);
  });

  testWidgets('不在画面上时有推送：回到画面时补读', (tester) async {
    final controller = TeamDashboardController(api: api, teamId: 't1', tz: 0);
    addTearDown(controller.dispose);
    controller.noteTeam(lastSeq: 1, revision: 1);
    controller.setVisible(true);
    await tester.pump();
    controller.setVisible(false);
    controller.noteTeam(lastSeq: 2, revision: 1);
    await tester.pump(const Duration(seconds: 30));
    expect(reads(), hasLength(1));
    controller.setVisible(true);
    await tester.pump();
    expect(reads(), hasLength(2));
    controller.setVisible(false);
  });

  testWidgets('重读时保留旧资料；失败时写原因、旧资料照旧', (tester) async {
    final controller = TeamDashboardController(api: api, teamId: 't1', tz: 0);
    addTearDown(controller.dispose);
    controller.setVisible(true);
    await tester.pump();
    final first = controller.data;
    api.hold = Completer<void>();
    unawaited(controller.load());
    await tester.pump();
    expect(controller.loading, isTrue);
    expect(controller.data, same(first));
    api.answer = (method, path) => const ApiError('团队不存在', 404, {'error': '团队不存在'});
    api.hold!.complete();
    await tester.pump();
    expect(controller.loading, isFalse);
    expect(controller.error, '团队不存在');
    expect(controller.data, same(first));
    controller.setVisible(false);
  });

  testWidgets('换时间窗马上重读；同时发出时只采用最后一次', (tester) async {
    final controller = TeamDashboardController(api: api, teamId: 't1', tz: 0);
    addTearDown(controller.dispose);
    controller.setVisible(true);
    await tester.pump();
    api.hold = Completer<void>();
    api.answer = (method, path) => sampleDashboardJson(range: path.contains('range=24h') ? '24h' : '30d');
    controller.setRange(DashboardRange.month);
    controller.setRange(DashboardRange.day);
    await tester.pump();
    api.hold!.complete();
    await tester.pump();
    expect(reads().skip(1), ['/teams/t1/dashboard?range=30d&tz=0', '/teams/t1/dashboard?range=24h&tz=0']);
    expect(controller.range, DashboardRange.day);
    expect(controller.data!.window.range, DashboardRange.day);
    controller.setVisible(false);
  });

  testWidgets('回应是旧份（stale）时 10 秒后补读一次；连着两次都是旧份时不再补；不在画面上时不补', (tester) async {
    var stale = true;
    api.answer = (method, path) => {...sampleDashboardJson(), 'stale': stale};
    final controller = TeamDashboardController(api: api, teamId: 't1', tz: 0);
    addTearDown(controller.dispose);
    controller.setVisible(true);
    await tester.pump();
    expect(reads(), hasLength(1));
    expect(controller.data!.stale, isTrue);
    await tester.pump(const Duration(seconds: 9));
    expect(reads(), hasLength(1));
    await tester.pump(const Duration(seconds: 1));
    expect(reads(), hasLength(2), reason: '10 秒后补读');
    // 补读的还是旧份：不再接着补，由轮询接手（第 60 秒）。
    await tester.pump(const Duration(seconds: 20));
    expect(reads(), hasLength(2));
    await tester.pump(const Duration(seconds: 40));
    expect(reads(), hasLength(3));
    // 换成新的资料之后，下一次旧份又会补读。
    stale = false;
    await controller.load();
    stale = true;
    await controller.load();
    final count = reads().length;
    await tester.pump(const Duration(seconds: 10));
    expect(reads(), hasLength(count + 1));
    // 等着补读时离开画面：不补读；回到画面时照「期间有变动」补读。
    stale = false;
    await controller.load();
    stale = true;
    await controller.load();
    controller.setVisible(false);
    await tester.pump(const Duration(seconds: 30));
    expect(reads(), hasLength(count + 3));
    controller.setVisible(true);
    await tester.pump();
    expect(reads(), hasLength(count + 4));
    controller.setVisible(false);
  });

  testWidgets('分页：预设概览，切换后记住并通知；换分页不重读', (tester) async {
    final controller = TeamDashboardController(api: api, teamId: 't1', tz: 0);
    addTearDown(controller.dispose);
    controller.setVisible(true);
    await tester.pump();
    expect(controller.tab, DashboardTab.overview);
    var notified = 0;
    controller.addListener(() => notified++);
    controller.setTab(DashboardTab.quality);
    controller.setTab(DashboardTab.quality);
    expect(controller.tab, DashboardTab.quality);
    expect(notified, 1);
    await tester.pump(const Duration(seconds: 1));
    expect(reads(), hasLength(1));
    controller.setVisible(false);
  });
}
