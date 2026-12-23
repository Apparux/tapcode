// 與 web/src/seen.test.ts 同一組待處理提醒回歸：看過、完成與收到舊快照是三種不同的事。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/seen.dart';

const Json base = {
  'id': 's1',
  'projectId': 'p1',
  'title': '',
  'agent': 'codex',
  'executable': 'agent',
  'args': <String>[],
  'createdAt': 0,
  'status': 'running',
  'exitCode': null,
};
Session session([Json patch = const {}]) => Session.fromJson({...base, ...patch});
const bell = Attention(at: 5, kind: 'bell');
const notified = {
  'activity': {
    'attention': {'at': 5, 'kind': 'bell'},
  },
};

void main() {
  group('本頁待處理提醒', () {
    for (final state in ['idle', 'busy', 'background']) {
      test('CLI 回報 $state 後，未知狀態與舊快照不能讓同一響鈴復活', () {
        var current = reconcileAttention(session(notified), null, 0);
        expect(current.pending?.at, 5);
        current = reconcileAttention(session(), current.pending, current.after);
        expect(current.pending?.at, 5);
        current = reconcileAttention(
          session({
            'cli': {'state': state, 'since': 10},
          }),
          current.pending,
          current.after,
        );
        expect(current, (pending: null, after: 5));
        current = reconcileAttention(session(notified), current.pending, current.after);
        expect(current, (pending: null, after: 5));
        expect(
          reconcileAttention(
            session({
              'activity': {
                'attention': {'at': 20, 'kind': 'bell'},
              },
            }),
            null,
            current.after,
          ).pending?.at,
          20,
        );
      });
    }

    test('初次讀到的完成響鈴也失效，不依賴畫面是否曾顯示等待', () {
      expect(
        reconcileAttention(
          session({
            ...notified,
            'cli': {'state': 'idle', 'since': 10},
          }),
          null,
          0,
        ),
        (pending: null, after: 5),
      );
    });

    test('工作中的具體通知保留至完成，較舊快照不能覆蓋本頁較新的提醒', () {
      const notice = Attention(at: 8, kind: 'notify', message: 'Permission required');
      final busy = session({
        'cli': {'state': 'busy', 'since': 2},
      });
      var current = reconcileAttention(busy, notice, 0);
      current = reconcileAttention(busy, current.pending, current.after);
      expect(current.pending, same(notice));
      expect(reconcileAttention(session({...busy.raw, ...notified}), notice, 0).pending, same(notice));
      current = reconcileAttention(
        session({
          'cli': {'state': 'idle', 'since': 10},
        }),
        current.pending,
        current.after,
      );
      expect(current, (pending: null, after: 8));
    });

    test('使用者已回應、會話已結束或隱藏、終端型會話都不重新採用提醒', () {
      expect(reconcileAttention(session(notified), bell, 5).pending, isNull);
      for (final patch in [
        {'status': 'exited'},
        {'hiddenAt': 1},
        {'agent': 'custom-agent'},
      ]) {
        expect(reconcileAttention(session({...notified, ...patch}), bell, 0), (pending: null, after: 5));
      }
    });

    test('完成後等下一個輸入的閒置通知不成為待處理詢問', () {
      expect(
        reconcileAttention(session(), const Attention(at: 8, kind: 'notify', message: 'Waiting for your input'), 0),
        (pending: null, after: 8),
      );
    });
  });
}
