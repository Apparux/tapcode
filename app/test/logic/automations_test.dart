// 搬自 web/src/automations.test.ts：同一批案例、同樣的預期值；另加時區（lib/platform/time_zone.dart）與編輯頁不能建立的
// 原因。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/automations.dart';
import 'package:tap_code/platform/time_zone.dart';

Session make(String id, [Map<String, Object?> patch = const {}]) => Session.fromJson({
  'id': id,
  'projectId': 'p',
  'title': id,
  'agent': 'claude',
  'executable': 'claude',
  'args': <String>[],
  'createdAt': 1,
  'status': 'running',
  'exitCode': null,
  ...patch,
});

List<String> ids(List<Session> list) => [for (final session in list) session.id];

void main() {
  group('定时任务', () {
    test('says when it runs', () {
      expect(scheduleText(const Schedule.daily('09:00')), '每天 09:00');
      expect(scheduleText(const Schedule.weekly([1, 2, 3, 4, 5], '09:00')), '工作日 09:00');
      expect(scheduleText(const Schedule.weekly([7, 6], '10:30')), '周末 10:30');
      expect(scheduleText(const Schedule.weekly([3, 1, 3], '21:30')), '每周一、三 21:30');
      expect(scheduleText(const Schedule.weekly([1, 2, 3, 4, 5, 6, 7], '08:00')), '每天 08:00');
      expect(scheduleText(const Schedule.interval(1)), '每小时');
      expect(scheduleText(const Schedule.interval(6)), '每 6 小时');
      expect(scheduleText(const Schedule.interval(48)), '每 2 天');
    });

    test('writes times relative to today on this device', () {
      final now = DateTime(2026, 10, 26, 10, 0).millisecondsSinceEpoch; // 週一
      expect(whenText(DateTime(2026, 10, 26, 21, 0).millisecondsSinceEpoch, now), '今天 21:00');
      expect(whenText(DateTime(2026, 10, 27, 9, 5).millisecondsSinceEpoch, now), '明天 09:05');
      expect(whenText(DateTime(2026, 10, 25, 9, 0).millisecondsSinceEpoch, now), '昨天 09:00');
      expect(whenText(DateTime(2026, 10, 29, 9, 0).millisecondsSinceEpoch, now), '周四 09:00');
      expect(whenText(DateTime(2026, 11, 3, 9, 0).millisecondsSinceEpoch, now), '11月3日 09:00');
      expect(timeProblem('09:00'), isNull);
      for (final time in ['9:00', '24:00', '09:60', '']) {
        expect(timeProblem(time), isNotNull);
      }
    });

    test('lists runs newest first, archived apart, and marks what to look at', () {
      final working = make('w', {
        'automation': 'a',
        'createdAt': 5,
        'cli': {'state': 'busy', 'since': 1},
      });
      // 開出來時記下的「看過」比做完早：還沒人看。
      final done = make('d', {
        'automation': 'a',
        'createdAt': 9,
        'seenAt': 1,
        'cli': {
          'state': 'idle',
          'since': 2,
          'workedMs': 3000,
          'step': {'text': '发现两个问题'},
        },
      });
      final seen = make('seen', {...done.raw, 'id': 'seen', 'createdAt': 3, 'seenAt': 10});
      final archived = make('h', {'automation': 'a', 'hiddenAt': 20, 'status': 'exited'});
      final plain = make('p', {'createdAt': 30});
      final (:runs, archived: gone) = inbox([working, done, seen, archived, plain]);
      expect(ids(runs), ['d', 'w', 'seen']);
      expect(ids(gone), ['h']);
      expect(runDone(working), isFalse);
      expect(needsLook(working), isFalse);
      expect(needsLook(done), isTrue);
      expect(needsLook(seen), isFalse);
      // 停在權限確認：一定要你看。
      expect(
        needsLook(
          make('w', {
            ...working.raw,
            'cli': {'state': 'waiting', 'since': 1},
          }),
        ),
        isTrue,
      );
      // 那句話還排著：還沒開始，不算做完。
      expect(
        runDone(
          make('q', {
            'cli': {'state': 'idle', 'since': 1},
            'queue': [
              {'id': 'x', 'text': '巡检', 'at': 1, 'state': 'pending'},
            ],
          }),
        ),
        isFalse,
      );
    });
  });

  group('App 才有的', () {
    test('定時任務的 JSON 讀進來、寫回去', () {
      final automation = Automation.fromJson({
        'id': 'a1',
        'name': '巡检',
        'projectId': 'p',
        'agent': 'codex',
        'prompt': '跑测试',
        'args': ['--sandbox', 'read-only'],
        'start': {'mode': 'read-only'},
        'schedule': {
          'kind': 'weekly',
          'days': [1, 3],
          'time': '21:30',
        },
        'timeZone': 'Asia/Singapore',
        'worktree': false,
        'quiet': true,
        'enabled': false,
        'lastRunAt': 5,
        'lastError': '项目目录不在了',
      });
      expect(automation.mode, 'read-only');
      expect(automation.schedule, const Schedule.weekly([1, 3], '21:30'));
      expect(automation.schedule.toJson(), {
        'kind': 'weekly',
        'days': [1, 3],
        'time': '21:30',
      });
      expect(const Schedule.interval(6).toJson(), {'kind': 'interval', 'hours': 6});
      expect([automation.worktree, automation.enabled, automation.nextRunAt], [false, false, null]);
      expect(automationOf(make('x', {'automation': 'a1'})), 'a1');
      expect(automationOf(make('x')), isNull);
    });

    test('還不能建立的原因', () {
      String? problem({String name = '巡检', String prompt = '跑', String project = 'p', Schedule? schedule}) =>
          automationProblem(
            name: name,
            prompt: prompt,
            projectId: project,
            schedule: schedule ?? const Schedule.daily('09:00'),
          );
      expect(problem(), isNull);
      expect(problem(name: ' '), '填写名称');
      expect(problem(prompt: ''), '填写要它做什么');
      expect(problem(project: ''), '先加一个项目');
      expect(problem(schedule: const Schedule.weekly([], '09:00')), '每周至少选一天');
      expect(problem(schedule: const Schedule.daily('9:00')), '时间要写成 09:00 这样');
      expect(problem(schedule: const Schedule.interval(0)), '每隔 1 到 168 小时');
      expect(problem(schedule: const Schedule.interval(169)), '每隔 1 到 168 小时');
    });

    test('這台裝置的時區：系統給的要是 IANA 名稱，問不到時照整點的時差', () async {
      expect(zoneName('Asia/Singapore'), isTrue);
      expect(zoneName('America/Argentina/Buenos_Aires'), isTrue);
      expect(zoneName('UTC'), isTrue);
      expect(zoneName('GMT+0800'), isFalse);
      expect(zoneName(''), isFalse);
      expect(offsetZone(const Duration(hours: 8)), 'Etc/GMT-8');
      expect(offsetZone(const Duration(hours: -5)), 'Etc/GMT+5');
      expect(offsetZone(Duration.zero), 'UTC');
      expect(offsetZone(const Duration(hours: 5, minutes: 30)), isNull);
      expect(deviceTimeZone(), isNotEmpty);
      // 測試裡沒有外掛：問不到，照時差寫。
      expect(await loadDeviceTimeZone(), offsetZone(DateTime.now().timeZoneOffset) ?? 'UTC');
    });
  });
}
