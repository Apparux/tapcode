// 會話畫面上像素寵物蹲在哪裡（session_screen.dart，規則在 lib/logic/pet.dart 的 petPerch，案例見 test/logic/pet_test.dart）：
// 輸入卡上方有派出去的任务（`.dispatch-dock`）時不蹲（以前照畫，蓋住最後一列「交给它修 ×」）；沒有時蹲在輸入卡上。
// 工作小卡接在輸入卡上時蹲在小卡上見 work_dock_test.dart。直接鍵入、沒有鍵帽時不蹲要拿到輸入權才會發生，測試裡的會話串流
// 連不上，只有 petPerch 的單元測試。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/dispatch_dock.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/ui/pet.dart';

import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;
import 'reconnect_test.dart' show FakeApi;

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final FakeApi fake;

  @override
  Api get api => fake;
}

final _session = Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '修登录',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 5},
});

/// 從 s1 派出去的任务（還在做）。
final _task = Session.fromJson({
  'id': 'task1',
  'projectId': 'p1',
  'title': '交给它修',
  'agent': 'claude',
  'createdAt': 2,
  'status': 'running',
  'origin': 's1',
  'cli': {'state': 'busy', 'since': 6},
});

Future<void> _open(WidgetTester tester, List<Session> sessions) async {
  final space = _Space(FakeApi())..sessions = sessions;
  await tester.pumpWidget(
    wrap(
      SessionScreen(
        session: _session,
        space: space,
        now: 10,
        waiting: 0,
        visible: false,
        onMenu: () {},
        onMissing: (_) {},
      ),
      Brightness.light,
    ),
  );
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  testWidgets('平常蹲在輸入卡上；輸入卡上方有派出去的任务時不蹲（不蓋住清單的最後一列）', (tester) async {
    await phone(tester);
    await _open(tester, [_session]);
    expect(find.byType(DispatchDock), findsOneWidget);
    expect(find.text('派出去的任务 1 个'), findsNothing);
    expect(find.byType(Pet), findsOneWidget);
    await tester.pump(const Duration(seconds: 11));
    await tester.pumpWidget(const SizedBox());

    await _open(tester, [_session, _task]);
    expect(find.text('派出去的任务 1 个'), findsOneWidget);
    expect(find.byType(Pet), findsNothing);
    // 會話串流連不上，10 秒逾時走完；派工清單讀改動的計時也走完。
    await tester.pump(const Duration(seconds: 11));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  });
}
