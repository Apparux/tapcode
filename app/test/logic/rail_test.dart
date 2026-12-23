// 搬自 web/src/rail.test.ts：同一批案例、同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/rail.dart';

Session session(String id, [Json fields = const {}]) => Session.fromJson({
  'id': id,
  'status': 'running',
  'agent': 'claude',
  'executable': 'claude',
  'args': <String>[],
  'title': id,
  'createdAt': 1,
  'projectId': 'p',
  ...fields,
});

List<String> ids(List<Session> list) => [for (final item in list) item.id];

void main() {
  group('收起的側欄那一排列的會話', () {
    test('置頂的最近置頂在前（與側欄一致），接著還在跑的：等你的、在工作的、有新回覆的先，其餘照最近有動靜的', () {
      final list = railSessions([
        session('idle-old', {
          'cli': {'state': 'idle', 'since': 10},
        }),
        session('idle-new', {
          'cli': {'state': 'idle', 'since': 50},
        }),
        session('busy', {
          'cli': {'state': 'busy', 'since': 5},
        }),
        session('waiting', {
          'cli': {'state': 'waiting', 'since': 1},
        }),
        session('unread', {
          'cli': {'state': 'idle', 'since': 30},
          'seenAt': 20,
        }),
        session('pin-2', {'pinnedAt': 200, 'status': 'exited'}),
        session('pin-1', {
          'pinnedAt': 100,
          'cli': {'state': 'busy', 'since': 1},
        }),
        session('ended', {'status': 'exited'}),
      ], null);
      expect(ids(list), ['pin-2', 'pin-1', 'waiting', 'busy', 'unread', 'idle-new', 'idle-old']);
    });

    test('看著的那個結束了也列著；隱藏的、附屬終端、顺便问、被恢復取代的不列', () {
      final list = railSessions([
        session('watching', {'status': 'exited'}),
        session('hidden', {'hiddenAt': 5}),
        session('shell', {'parent': 'watching', 'agent': 'shell'}),
        session('aside', {'aside': true, 'origin': 'watching'}),
        session('old', {'status': 'exited', 'createdAt': 1}),
        session('new', {'replaces': 'old', 'createdAt': 2}),
      ], 'watching');
      expect(ids(list), ['new', 'watching']);
    });
  });
}
