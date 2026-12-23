// 搬自 web/src/format.test.ts：同一批案例、同樣的預期值。dayLabel 的兩項搬自 web/src/subagents.test.ts（那支檔案
// 其餘測的是子代理）；clock、hourMinute 網頁端沒有測試，這裡另加一項。
// 日期照這台裝置所在的時區：預期值用本地時間建構，在任何時區跑都一樣（TZ=Asia/Taipei、TZ=America/Los_Angeles 各跑過）。
import 'package:clock/clock.dart' show Clock, withClock;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/format.dart';

final now = DateTime.utc(2026, 10, 14, 12).millisecondsSinceEpoch;

Session session(Json patch) => Session.fromJson({
  'id': 's',
  'projectId': 'p',
  'title': '会话',
  'agent': 'claude',
  'executable': 'claude',
  'args': <String>[],
  'createdAt': now - 3_600_000,
  'status': 'running',
  'exitCode': null,
  ...patch,
});

void main() {
  group('相对时间', () {
    test('分钟、小时、天，超过一周显示这台装置所在时区的日期', () {
      expect(relativeTime(now - 20_000, now), '刚刚');
      expect(relativeTime(now - 5 * 60_000, now), '5分钟');
      expect(relativeTime(now - 3 * 3_600_000, now), '3小时');
      expect(relativeTime(now - 2 * 86_400_000, now), '2天');
      // 照執行這段的時區：本地的 10 月 1 日晚上 8 點不論在哪個時區都寫 10-1（以前寫死新加坡時區，UTC 的晚上 8 點會變成 10-2）。
      expect(relativeTime(DateTime(2026, 10, 1, 20).millisecondsSinceEpoch, now), '10-1');
    });
  });

  group('会话状态只依据事实', () {
    test('提醒优先于输出，结束与中断不受活动影响', () {
      final attention = {'at': now, 'kind': 'notify', 'message': '需要确认'};
      expect(
        sessionState(
          session({
            'activity': {'lastOutputAt': now, 'attention': attention},
          }),
          now,
        ),
        SessionState.attention,
      );
      expect(
        sessionState(
          session({
            'activity': {'lastOutputAt': now - 1000},
          }),
          now,
        ),
        SessionState.flowing,
      );
      expect(
        sessionState(
          session({
            'activity': {'lastOutputAt': now - 10_000},
          }),
          now,
        ),
        SessionState.running,
      );
      expect(
        sessionState(
          session({
            'status': 'exited',
            'activity': {'attention': attention},
          }),
          now,
        ),
        SessionState.exited,
      );
      expect(sessionState(session({'status': 'interrupted'}), now), SessionState.interrupted);
    });

    test('有 CLI 状态时，闲着的 CLI 的输出（重画、回显）不算输出中', () {
      final recent = {
        'activity': {'lastOutputAt': now - 1000},
      };
      expect(
        sessionState(
          session({
            ...recent,
            'cli': {'state': 'idle', 'since': now},
          }),
          now,
        ),
        SessionState.running,
      );
      expect(
        sessionState(
          session({
            ...recent,
            'cli': {'state': 'busy', 'since': now},
          }),
          now,
        ),
        SessionState.flowing,
      );
    });

    test('状态行写出最后一次输出与退出码', () {
      expect(statusText(session({'status': 'exited', 'exitCode': 2}), now), '已结束 · 退出码 2');
      expect(
        statusText(
          session({
            'activity': {'lastOutputAt': now - 30_000},
          }),
          now,
        ),
        '运行中 · 刚刚有输出',
      );
      expect(
        statusText(
          session({
            'activity': {'lastOutputAt': now - 7 * 60_000},
          }),
          now,
        ),
        '运行中 · 7分钟前有输出',
      );
      expect(statusText(session({}), now), '运行中');
    });
  });

  group('停下来等子代理、只剩后台命令', () {
    test('等子代理还没做完：写在等什么，不写「完成了」', () {
      final cli = {'state': 'background', 'since': now - 120_000, 'agents': 2};
      expect(rowStatus(session({'cli': cli}), now, false), (tone: RowTone.busy, text: '等 2 个子代理 · 2 分钟'));
      // 「有新回复」要等真正空下來（見 seen.dart），等子代理時就算有未讀也照樣寫在等。
      expect(rowStatus(session({'cli': cli}), now, true)?.tone, RowTone.busy);
      // CLI 閒著的輸出不算「输出中」。
      expect(
        sessionState(
          session({
            'cli': cli,
            'activity': {'lastOutputAt': now - 500},
          }),
          now,
        ),
        SessionState.running,
      );
    });

    test('只剩后台命令：算做完了，没别的事时提一句', () {
      final cli = {'state': 'idle', 'since': now - 60_000, 'shells': true};
      expect(rowStatus(session({'cli': cli}), now, true), (tone: RowTone.done, text: '完成了，有新回复'));
      expect(rowStatus(session({'cli': cli}), now, false), (tone: RowTone.idle, text: '后台命令还在跑'));
      // 認得出是哪些命令：寫 CLI 給的說明（沒有時寫命令），好幾個時寫一共幾個。
      final tasks = [
        {'command': 'npm run dev', 'description': '开发服务器', 'startedAt': now - 3_600_000},
        {'command': 'tail -f server.log', 'startedAt': now - 60_000},
      ];
      final background = [for (final task in tasks) BackgroundTask.fromJson(task)];
      expect(
        rowStatus(
          session({
            'cli': {...cli, 'tasks': tasks.sublist(0, 1)},
          }),
          now,
          false,
        ),
        (tone: RowTone.idle, text: '后台在跑 · 开发服务器'),
      );
      expect(backgroundText(background), '后台在跑 · 开发服务器 等 2 个');
      expect(backgroundText(background.sublist(1)), '后台在跑 · tail -f server.log');
      // CLI 的狀態還沒說「只剩後台命令」、但程序裡還有的，照樣寫。
      expect(
        rowStatus(
          session({
            'cli': {'state': 'idle', 'since': now, 'tasks': tasks.sublist(0, 1)},
          }),
          now,
          false,
        )?.text,
        '后台在跑 · 开发服务器',
      );
      // 新後端在只剩背景命令時回傳 state=background（無待回子代理與 Workflow）：仍應顯示後台命令而非「等子代理」。
      final bgShellOnly = {'state': 'background', 'since': now - 60_000, 'shells': true, 'tasks': tasks.sublist(0, 1)};
      expect(rowStatus(session({'cli': bgShellOnly}), now, false), (tone: RowTone.idle, text: '后台在跑 · 开发服务器'));
      expect(rowStatus(session({'cli': bgShellOnly}), now, true), (tone: RowTone.done, text: '完成了，有新回复'));
      // 同時有待回子代理時仍顯示「等 N 个子代理」。
      expect(
        rowStatus(
          session({
            'cli': {...bgShellOnly, 'agents': 1},
          }),
          now,
          false,
        )?.text,
        '等 1 个子代理 · 1 分钟',
      );
    });

    test('等什么', () {
      expect(waitingFor(2), '等 2 个子代理');
      expect(waitingFor(null, 1), '等 1 个 Workflow');
      expect(waitingFor(2, 1), '等 2 个子代理、1 个 Workflow');
      expect(waitingFor(), '等子代理');
    });
  });

  group('会话栏的工作用时', () {
    test('从这一段工作开始算，不是从最近一次换状态算', () {
      Json cli(String state) => {'state': state, 'since': now - 10 * 60_000, 'workingSince': now - 75 * 60_000};
      expect(rowStatus(session({'cli': cli('busy')}), now, false)?.text, '工作中 · 1 小时 15 分');
      expect(
        rowStatus(
          session({
            'cli': {...cli('background'), 'agents': 2},
          }),
          now,
          false,
        )?.text,
        '等 2 个子代理 · 1 小时 15 分',
      );
      // 做完了：寫這一段一共做了多久；舊的後端沒有 workedMs 時照舊。
      expect(
        rowStatus(
          session({
            'cli': {'state': 'idle', 'since': now, 'workedMs': 95 * 60_000},
          }),
          now,
          true,
        ),
        (tone: RowTone.done, text: '完成了 · 用时 1 小时 35 分'),
      );
      expect(
        rowStatus(
          session({
            'cli': {'state': 'idle', 'since': now, 'workedMs': 20_000},
          }),
          now,
          true,
        )?.text,
        '完成了 · 用时不到 1 分钟',
      );
      expect(
        rowStatus(
          session({
            'cli': {'state': 'idle', 'since': now},
          }),
          now,
          true,
        )?.text,
        '完成了，有新回复',
      );
      // 舊的後端沒有 workingSince：照換狀態的時間。
      expect(
        rowStatus(
          session({
            'cli': {'state': 'busy', 'since': now - 10 * 60_000},
          }),
          now,
          false,
        )?.text,
        '工作中 · 10 分钟',
      );
    });
  });

  group('会话栏的排队状态', () {
    Json item(String state) => {'id': state, 'text': 'x', 'at': now, 'state': state};
    test('发送失败的不算排队，另外提醒', () {
      final busy = {'state': 'busy', 'since': now - 60_000};
      expect(
        rowStatus(
          session({
            'cli': busy,
            'queue': [item('pending'), item('sending')],
          }),
          now,
          false,
        )?.text,
        '工作中 · 1 分钟 · 排队 2 条',
      );
      expect(
        rowStatus(
          session({
            'cli': busy,
            'queue': [item('failed'), item('pending')],
          }),
          now,
          false,
        ),
        (tone: RowTone.attention, text: '1 条消息发送失败'),
      );
    });

    // Tap-Code 自動送的團隊通知、派工不算「排队」，另外寫；舊的後端只有 teamNotice 也分得出通知。
    test('自动发送的团队通知与派工不算排队，分开写', () {
      final busy = {'state': 'busy', 'since': now - 60_000};
      Json team(String id, String state, String kind) => {
        'id': id,
        'text': 'x',
        'at': now,
        'state': state,
        'source': 'team',
        'teamKind': kind,
      };
      expect(
        rowStatus(
          session({
            'cli': busy,
            'queue': [
              item('pending'),
              team('n1', 'pending', 'notice'),
              {
                ...item('sending'),
                'id': 'n2',
                'teamNotice': {'teamId': 't1', 'payload': <String, dynamic>{}},
              },
            ],
          }),
          now,
          false,
        )?.text,
        '工作中 · 1 分钟 · 排队 1 条 · 团队通知待送达 2 条',
      );
      expect(
        rowStatus(
          session({
            'cli': {'state': 'idle', 'since': now - 60_000},
            'queue': [team('t1', 'pending', 'task')],
          }),
          now,
          false,
        ),
        (tone: RowTone.idle, text: '团队任务待送达 1 条'),
      );
      expect(
        rowStatus(
          session({
            'cli': busy,
            'queue': [item('failed'), team('n1', 'failed', 'notice')],
          }),
          now,
          false,
        ),
        (tone: RowTone.attention, text: '1 条消息发送失败 · 团队通知 1 条发送失败'),
      );
    });
  });

  group('会话栏写正在做什么', () {
    final busy = {'state': 'busy', 'since': now - 60_000, 'workingSince': now - 3 * 60_000};
    test('工作中写最新的一步：工具写动作与摘要，说的话写第一行', () {
      expect(stepText(const SessionStep(tool: 'Bash', text: 'npm test', open: true)), '运行 npm test');
      expect(stepText(const SessionStep(tool: 'Edit', text: 'src/App.tsx')), '编辑 src/App.tsx');
      expect(stepText(const SessionStep(tool: 'mcp__github__get_pr', text: 'github · get_pr')), 'MCP github · get_pr');
      expect(stepText(const SessionStep(text: '先看看测试为什么挂了')), '先看看测试为什么挂了');
      expect(
        rowStatus(
          session({
            'cli': {
              ...busy,
              'step': {'tool': 'Bash', 'text': 'npm test', 'open': true},
            },
          }),
          now,
          false,
        ),
        (tone: RowTone.busy, text: '运行 npm test · 3 分钟'),
      );
      // 還沒動作（你剛說完）：照舊寫工作中。
      expect(rowStatus(session({'cli': busy}), now, false)?.text, '工作中 · 3 分钟');
    });

    test('做完了没看：写最后说的话的第一行；最后一步是工具时照旧写用时', () {
      final idle = {'state': 'idle', 'since': now, 'workedMs': 5 * 60_000};
      expect(
        rowStatus(
          session({
            'cli': {
              ...idle,
              'step': {'text': '修好了：npm test 都过了'},
            },
          }),
          now,
          true,
        ),
        (tone: RowTone.done, text: '完成了 · 修好了：npm test 都过了'),
      );
      expect(
        rowStatus(
          session({
            'cli': {
              ...idle,
              'step': {'tool': 'Bash', 'text': 'npm test'},
            },
          }),
          now,
          true,
        )?.text,
        '完成了 · 用时 5 分钟',
      );
      // 看過了：一行就好。
      expect(
        rowStatus(
          session({
            'cli': {
              ...idle,
              'step': {'text': '好了'},
            },
          }),
          now,
          false,
        ),
        isNull,
      );
    });

    test('等你批准：写要批准的那一步，提问写题目，算在等你', () {
      final approval = {'id': 'a1', 'tool': 'Bash', 'summary': 'npm ci', 'at': now};
      final waiting = session({'cli': busy, 'approval': approval});
      expect(rowStatus(waiting, now, false), (tone: RowTone.attention, text: '等你批准 · 运行 npm ci'));
      expect(sessionState(waiting, now), SessionState.attention);
      final asking = session({
        'cli': busy,
        'approval': {
          ...approval,
          'tool': 'AskUserQuestion',
          'summary': '',
          'questions': [
            {'question': '用哪个数据库？', 'header': '数据库', 'multiSelect': false, 'options': <Json>[]},
          ],
        },
      });
      expect(rowStatus(asking, now, false)?.text, '等你回答 · 数据库');
      // 結束了、隱藏了的不算。
      expect(sessionState(session({'approval': approval, 'status': 'exited'}), now), SessionState.exited);
    });
  });

  group('dayLabel', () {
    int at(String text) => DateTime.parse(text).millisecondsSinceEpoch;
    final today = at('2026-10-19T15:00:00');
    test('今天、昨天寫字，今年的寫月日與星期，更早的加上年份', () {
      expect(dayLabel(at('2026-10-19T00:05:00'), today), '今天');
      expect(dayLabel(at('2026-10-18T23:59:00'), today), '昨天');
      expect(dayLabel(at('2026-10-17T09:00:00'), today), '10月17日 周六');
      expect(dayLabel(at('2025-12-31T09:00:00'), today), '2025年12月31日 周三');
    });
    test('比現在還晚一點（時鐘差）也算今天', () {
      expect(dayLabel(at('2026-10-20T00:01:00'), at('2026-10-19T23:59:30')), '今天');
    });
  });

  group('時刻（網頁端沒有這項測試）', () {
    test('今天只寫時刻，其他日子加上月/日；時、分補成兩位', () {
      final today = DateTime(2026, 10, 19, 15).millisecondsSinceEpoch;
      expect(clock(DateTime(2026, 10, 19, 9, 5).millisecondsSinceEpoch, today), '09:05');
      expect(clock(DateTime(2026, 10, 18, 23, 59).millisecondsSinceEpoch, today), '10/18 23:59');
      expect(clock(DateTime(2025, 10, 19, 9, 5).millisecondsSinceEpoch, today), '10/19 09:05');
      expect(hourMinute(DateTime(2026, 1, 2, 0, 7).millisecondsSinceEpoch), '00:07');
    });

    test('未傳 now 時 clock 與 dayLabel 跟隨 clock.now()', () {
      final fixed = DateTime(2026, 10, 19, 15);
      withClock(Clock.fixed(fixed), () {
        expect(clock(DateTime(2026, 10, 19, 9, 5).millisecondsSinceEpoch), '09:05');
        expect(clock(DateTime(2026, 10, 18, 23, 59).millisecondsSinceEpoch), '10/18 23:59');
        expect(dayLabel(DateTime(2026, 10, 19, 0, 5).millisecondsSinceEpoch), '今天');
        expect(dayLabel(DateTime(2026, 10, 18, 23, 59).millisecondsSinceEpoch), '昨天');
      });
    });
  });
}
