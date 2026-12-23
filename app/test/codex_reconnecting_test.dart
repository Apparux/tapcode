// Codex 與模型服務斷線、正在自動重試（會話快照的 `cli.reconnecting`）：對話頁的工作中膠囊寫「正在重新连接（第 2/5 次）」，
// 缺次數或上限時寫「正在重新连接」，恢復後（鍵省略）回到「工作中」。
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;

import 'agy_screen_approval_test.dart' show wrap;
import 'composer_test.dart' show phone;
import 'reconnect_test.dart' show FakeApi;

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final FakeApi fake;

  @override
  Api get api => fake;
}

Session _codex(Json? reconnecting) => Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '修复测试',
  'name': '修复测试',
  'agent': 'codex',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'busy', 'since': 5, 'workingSince': 5, 'reconnecting': ?reconnecting},
});

Widget _page(Session session, FakeApi fake) => wrap(
  SessionScreen(
    session: session,
    space: _Space(fake),
    now: 10,
    waiting: 0,
    visible: false,
    onMenu: () {},
    onMissing: (_) {},
  ),
  Brightness.light,
);

void main() {
  testWidgets('工作中胶囊：重新连接时写第几次，缺次数时只写正在重新连接，恢复后回到工作中', (tester) async {
    await phone(tester);
    // 對話紀錄有一則提問（這一輪開始），膠囊才畫得出來。
    final fake = FakeApi()
      ..answer = (method, path) => path.startsWith('/sessions/s1/transcript')
          ? {
              'available': true,
              'agentSessionId': 'c1',
              'start': 0,
              'cursor': 1,
              'size': 1,
              'events': [
                {'kind': 'user', 'uuid': 'u1', 'at': 5, 'text': '修复测试'},
              ],
            }
          : null;
    await tester.pumpWidget(_page(_codex({'attempt': 2, 'maxAttempts': 5}), fake));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('正在重新连接（第 2/5 次）'), findsWidgets);

    await tester.pumpWidget(_page(_codex({'attempt': 3}), fake));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('正在重新连接'), findsWidgets);
    expect(find.textContaining('正在重新连接（'), findsNothing);

    await tester.pumpWidget(_page(_codex(null), fake));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.textContaining('正在重新连接'), findsNothing);
    expect(find.text('工作中'), findsWidgets);
    await tester.pump(const Duration(seconds: 6));
  });
}
