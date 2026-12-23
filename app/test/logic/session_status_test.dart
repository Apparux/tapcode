// 搬自 web/src/sessionStatus.test.ts（測 format.ts 的 rowStatus、sessionState 與 seen.ts 的 isUnread、needsYou）：
// 同一批案例、同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/format.dart';
import 'package:tap_code/logic/seen.dart';

const Json base = {
  'id': 's1',
  'projectId': 'p',
  'title': 't',
  'agent': 'claude',
  'executable': 'claude',
  'args': <String>[],
  'createdAt': 0,
  'status': 'running',
  'exitCode': null,
};

/// 照網頁端測試的 `{ ...base, 欄位: 值 }`。
Session session([Json patch = const {}]) => Session.fromJson({...base, ...patch});

const now = 10 * 60_000;

Json notice(String message) => {
  'attention': {'at': 1, 'kind': 'notify', 'title': null, 'message': message},
};

void main() {
  group('session row status', () {
    for (final agent in ['claude', 'codex']) {
      test('$agent 完成後的終端提醒不算等待，有效審批仍優先', () {
        for (final kind in ['bell', 'notify']) {
          final idle = {
            'agent': agent,
            'cli': {'state': 'idle', 'since': 10},
            'activity': {
              'attention': {'at': 9, 'kind': kind, 'message': 'Turn complete'},
            },
          };
          expect(needsYou(session(idle)), isFalse);
          expect(rowStatus(session(idle), now, false), isNull);
          expect(
            needsYou(
              session({
                ...idle,
                'approval': {'id': 'approval', 'tool': 'Bash', 'summary': 'npm test', 'at': 10},
              }),
            ),
            isTrue,
          );
        }
      });

      test('$agent 工作狀態優先於原始響鈴，具體通知與未知狀態的備援仍有效', () {
        const bell = {'at': 9, 'kind': 'bell'};
        final unknown = {
          'agent': agent,
          'activity': {'attention': bell},
        };
        expect(needsYou(session(unknown)), isTrue);
        for (final state in ['busy', 'background']) {
          final known = {
            ...unknown,
            'cli': {'state': state, 'since': 10},
          };
          expect(needsYou(session(known)), isFalse);
          expect(needsYou(session({...known, 'activity': notice('Permission required to run npm test')})), isTrue);
        }
        expect(
          needsYou(
            session({
              ...unknown,
              'cli': {'state': 'waiting', 'since': 10},
            }),
          ),
          isTrue,
        );
      });
    }

    test('Codex 正在重新连接模型服务：写第几次，说明灰；恢复后回到工作中', () {
      Session retrying(Json? retry) => session({
        'agent': 'codex',
        'cli': {'state': 'busy', 'since': now - 2 * 60_000, 'reconnecting': ?retry},
      });
      expect(rowStatus(retrying({'attempt': 2, 'maxAttempts': 5}), now, false), (
        tone: RowTone.idle,
        text: '正在重新连接（第 2/5 次） · 2 分钟',
      ));
      expect(retryText(retrying({'attempt': 3}).cli), '正在重新连接');
      expect(retryText(retrying({'maxAttempts': 5}).cli), '正在重新连接');
      expect(retryText(retrying({}).cli), '正在重新连接');
      expect(rowStatus(retrying(null), now, false), (tone: RowTone.busy, text: '工作中 · 2 分钟'));
      // 不合理的次數不寫。
      expect(retryText(retrying({'attempt': 0, 'maxAttempts': 5}).cli), '正在重新连接');
    });

    test('shows only what deserves attention', () {
      expect(
        rowStatus(
          session({
            'cli': {'state': 'busy', 'since': now - 3 * 60_000},
          }),
          now,
          false,
        ),
        (tone: RowTone.busy, text: '工作中 · 3 分钟'),
      );
      expect(
        rowStatus(
          session({
            'cli': {'state': 'busy', 'since': 0},
            'activity': notice('Claude needs your permission to use Bash'),
          }),
          now,
          false,
        ),
        (tone: RowTone.attention, text: '等你 · Claude needs your permission to use Bash'),
      );
      expect(
        rowStatus(
          session({
            'cli': {'state': 'idle', 'since': 5},
          }),
          now,
          true,
        ),
        (tone: RowTone.done, text: '完成了，有新回复'),
      );
      // 看過的空閒會話只一行；有排隊時才補一行。
      expect(
        rowStatus(
          session({
            'cli': {'state': 'idle', 'since': 5},
          }),
          now,
          false,
        ),
        isNull,
      );
      expect(
        rowStatus(
          session({
            'cli': {'state': 'idle', 'since': 5},
            'queue': [
              {'id': 'q', 'text': 'x', 'at': 1},
            ],
          }),
          now,
          false,
        ),
        (tone: RowTone.idle, text: '排队 1 条'),
      );
    });

    test('treats the idle "waiting for your input" notice as done, not blocked', () {
      final idle = {
        'cli': {'state': 'idle', 'since': 5},
        'activity': notice('Claude is waiting for your input'),
      };
      expect(needsYou(session(idle)), isFalse);
      // CLI 自己說在等你：看過了（提醒清掉了）還沒回，一樣在等你。
      expect(
        needsYou(
          session({
            ...idle,
            'activity': <String, dynamic>{},
            'cli': {'state': 'waiting', 'since': 5},
          }),
        ),
        isTrue,
      );
      expect(sessionState(session(idle), now), SessionState.running);
      expect(rowStatus(session(idle), now, false), isNull);
      expect(
        rowStatus(
          session({
            ...idle,
            'cli': {'state': 'waiting', 'since': 5},
          }),
          now,
          false,
        ),
        (tone: RowTone.attention, text: '等你回应'),
      );
    });

    test('says what a CLI stuck at a startup choice is waiting for', () {
      // 恢復對話時停在「要不要信任這個資料夾」：寫出來，不只是「等你回应」。
      RowStatus? waiting(String prompt) => rowStatus(
        session({
          'cli': {'state': 'waiting', 'since': 5, 'prompt': prompt},
        }),
        now,
        false,
      );
      expect(waiting('trust'), (tone: RowTone.attention, text: '等你 · 确认信任这个文件夹'));
      expect(waiting('choice'), (tone: RowTone.attention, text: '等你 · 启动时的选择'));
      // Codex 第一次遇到 Tap-Code 掛的 hook 時問要不要信任。
      expect(waiting('hooks'), (tone: RowTone.attention, text: '等你 · 确认信任新的 hook'));
    });

    test('puts the project first for pinned rows and keeps shells and ended sessions to one line', () {
      expect(
        rowStatus(
          session({
            'cli': {'state': 'idle', 'since': 5},
          }),
          now,
          false,
          'tap-code',
        ),
        (tone: RowTone.idle, text: 'tap-code'),
      );
      expect(rowStatus(session({'agent': 'shell'}), now, false), isNull);
      expect(rowStatus(session({'status': 'exited'}), now, false), isNull);
      expect(rowStatus(session(), now, false), isNull);
    });

    test('is unread after a turn finished past what any device saw, unless more is queued', () {
      final idle = {
        'cli': {'state': 'idle', 'since': 200},
      };
      expect(isUnread(session(idle)), isFalse);
      expect(isUnread(session({...idle, 'seenAt': 100})), isTrue);
      expect(isUnread(session({...idle, 'seenAt': 200})), isFalse);
      expect(
        isUnread(
          session({
            ...idle,
            'seenAt': 100,
            'queue': [
              {'id': 'q', 'text': 'x', 'at': 1},
            ],
          }),
        ),
        isFalse,
      );
      expect(
        isUnread(
          session({
            ...idle,
            'seenAt': 100,
            'cli': {'state': 'busy', 'since': 300},
          }),
        ),
        isFalse,
      );
    });

    test('never counts a hidden session as waiting or unread, even while its process winds down', () {
      final blocked = {'activity': notice('Claude needs your permission to use Bash')};
      expect(needsYou(session(blocked)), isTrue);
      expect(needsYou(session({...blocked, 'hiddenAt': 1})), isFalse);
      final done = {
        'cli': {'state': 'idle', 'since': 200},
        'seenAt': 100,
      };
      expect(isUnread(session(done)), isTrue);
      expect(isUnread(session({...done, 'hiddenAt': 1})), isFalse);
    });
  });
}
