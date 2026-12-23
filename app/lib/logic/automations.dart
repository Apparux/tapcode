// 定時任務（見 server automations.rs）：照排好的時間（每天、每週幾天、每隔幾小時，照建立時這台裝置的時區）自動開一個
// 新會話做一件事，做出來的會話記著是哪個定時任務開的（`automation`），收件匣照它列出。沒發現什麼的（只回「无需处理」）
// 後端自動歸檔。對應 web/src/automations.ts 的型別與純函式；清單的讀取與事件連線的更新在 lib/pages/automations_page.dart。
// 測試在 test/logic/automations_test.dart（搬自 automations.test.ts）。
import '../api/models.dart';
import '../cli/index.dart';
import 'dispatch.dart' show taskWorking;
import 'seen.dart';
import 'session_list.dart';
import 'stable_sort.dart';

/// 排的時間：每天 `time`、每週 `days`（1 是週一、7 是週日）的 `time`、每隔 `hours` 小時。
class Schedule {
  const Schedule.daily(this.time) : kind = 'daily', days = const [], hours = 0;
  const Schedule.weekly(this.days, this.time) : kind = 'weekly', hours = 0;
  const Schedule.interval(this.hours) : kind = 'interval', days = const [], time = '';

  factory Schedule.fromJson(Object? json) {
    if (json is! Map) return const Schedule.daily('09:00');
    final time = json['time'] is String ? json['time'] as String : '09:00';
    return switch (json['kind']) {
      'weekly' => Schedule.weekly([
        if (json['days'] is List)
          for (final day in json['days'] as List)
            if (day is num) day.toInt(),
      ], time),
      'interval' => Schedule.interval(json['hours'] is num ? (json['hours'] as num).toInt() : 6),
      _ => Schedule.daily(time),
    };
  }

  final String kind;
  final String time;
  final List<int> days;
  final int hours;

  Map<String, Object?> toJson() => switch (kind) {
    'weekly' => {'kind': kind, 'days': days, 'time': time},
    'interval' => {'kind': kind, 'hours': hours},
    _ => {'kind': kind, 'time': time},
  };

  @override
  bool operator ==(Object other) =>
      other is Schedule &&
      other.kind == kind &&
      other.time == time &&
      other.hours == hours &&
      other.days.length == days.length &&
      [for (final (index, day) in days.indexed) other.days[index] == day].every((same) => same);

  @override
  int get hashCode => Object.hash(kind, time, hours, Object.hashAll(days));
}

/// 一個定時任務（`GET /automations` 的一項）。
class Automation {
  const Automation({
    required this.id,
    required this.name,
    required this.projectId,
    required this.agent,
    required this.prompt,
    this.args = const [],
    this.mode,
    required this.schedule,
    required this.timeZone,
    this.worktree = true,
    this.quiet = true,
    this.enabled = true,
    this.lastRunAt,
    this.lastError,
    this.nextRunAt,
  });

  factory Automation.fromJson(Json json) {
    final start = json['start'];
    String text(String key) => json[key] is String ? json[key] as String : '';
    int? at(String key) => json[key] is num ? (json[key] as num).toInt() : null;
    return Automation(
      id: text('id'),
      name: text('name'),
      projectId: text('projectId'),
      agent: text('agent'),
      prompt: text('prompt'),
      args: [
        if (json['args'] is List)
          for (final arg in json['args'] as List)
            if (arg is String) arg,
      ],
      mode: start is Map && start['mode'] is String ? start['mode'] as String : null,
      schedule: Schedule.fromJson(json['schedule']),
      timeZone: json['timeZone'] is String ? json['timeZone'] as String : 'UTC',
      worktree: json['worktree'] != false,
      quiet: json['quiet'] != false,
      enabled: json['enabled'] != false,
      lastRunAt: at('lastRunAt'),
      lastError: json['lastError'] is String && (json['lastError'] as String).isNotEmpty
          ? json['lastError'] as String
          : null,
      nextRunAt: at('nextRunAt'),
    );
  }

  final String id;
  final String name;
  final String projectId;
  final String agent;
  final String prompt;
  final List<String> args;

  /// 開始時選的審批模式（編輯時帶回來）。
  final String? mode;
  final Schedule schedule;
  final String timeZone;
  final bool worktree;
  final bool quiet;
  final bool enabled;
  final int? lastRunAt;
  final String? lastError;
  final int? nextRunAt;
}

/// 解析清單（`{automations: [...]}`）。
List<Automation> automationsOf(Object? json) => [
  if (json is Map && json['automations'] is List)
    for (final item in json['automations'] as List)
      if (item is Map) Automation.fromJson(item.cast<String, dynamic>()),
];

/// 會話是哪個定時任務開的（`automation`）；不是的是 null。
String? automationOf(Session session) {
  final id = session.automation;
  return id != null && id.isNotEmpty ? id : null;
}

const _weekdays = ['一', '二', '三', '四', '五', '六', '日'];

/// 「每天 09:00」「工作日 09:00」「每周一、三 21:30」「每 6 小时」。
String scheduleText(Schedule schedule) {
  if (schedule.kind == 'interval') {
    final hours = schedule.hours;
    if (hours == 1) return '每小时';
    return hours % 24 == 0 ? '每 ${hours ~/ 24} 天' : '每 $hours 小时';
  }
  if (schedule.kind == 'daily') return '每天 ${schedule.time}';
  final days = {...schedule.days}.toList()..sort();
  final key = days.join(',');
  if (days.length == 7) return '每天 ${schedule.time}';
  if (key == '1,2,3,4,5') return '工作日 ${schedule.time}';
  if (key == '6,7') return '周末 ${schedule.time}';
  return '每周${days.map((day) => _weekdays[day - 1]).join('、')} ${schedule.time}';
}

String _pad(int value) => '$value'.padLeft(2, '0');

/// 某個時刻怎麼寫（這台裝置的當地時間）：「今天 21:00」「明天 09:00」「周三 09:00」「10月30日 09:00」。
String whenText(int at, int now) {
  final when = DateTime.fromMillisecondsSinceEpoch(at);
  final today = DateTime.fromMillisecondsSinceEpoch(now);
  final time = '${_pad(when.hour)}:${_pad(when.minute)}';
  int day(DateTime value) => DateTime.utc(value.year, value.month, value.day).millisecondsSinceEpoch ~/ 86400000;
  final apart = day(when) - day(today);
  if (apart == 0) return '今天 $time';
  if (apart == 1) return '明天 $time';
  if (apart == -1) return '昨天 $time';
  if (apart > 1 && apart < 7) return '周${_weekdays[when.weekday - 1]} $time';
  return '${when.month}月${when.day}日 $time';
}

/// 「09:00」這樣的時間；不是的話寫原因（是的話 null）。
String? timeProblem(String time) {
  final match = RegExp(r'^(\d{2}):(\d{2})$').firstMatch(time);
  if (match == null || int.parse(match[1]!) > 23 || int.parse(match[2]!) > 59) return '时间要写成 09:00 这样';
  return null;
}

/// 這一次跑完了（做過事、空下來，或已經結束）。
bool runDone(Session session) {
  if (session.status != 'running') return true;
  return !taskWorking(session) && (session.cli?.step != null || session.cli?.workedMs != null);
}

/// 收件匣裡要你看一下的：在等你的，做完了還沒人看過的（任何一台裝置看過就不算）。
bool needsLook(Session session) => needsYou(session) || isUnread(session);

/// 收件匣：定時任務開的會話，最新的在前；歸檔了（隱藏）的另外列。被恢復接替的舊紀錄不列。
({List<Session> runs, List<Session> archived}) inbox(List<Session> sessions) {
  bool ours(Session session) => automationOf(session) != null;
  return (
    runs: [
      for (final session in visibleSessions(sessions, null))
        if (ours(session)) session,
    ]..sortStable((a, b) => b.createdAt - a.createdAt),
    archived: [
      for (final session in hiddenSessions(sessions))
        if (ours(session)) session,
    ],
  );
}

/// 定時任務的審批模式（寫在 CLI 的適配器裡）：沒有適配器的照第一個接好的 CLI。
List<({String value, String label, String note})> automationModesOf(String agent) =>
    (cliOf(agent) ?? clis.first).automationModes;

/// 那個審批模式的說明。
String modeNote(String agent, String mode) =>
    automationModesOf(agent).where((item) => item.value == mode).firstOrNull?.note ?? '';

/// 編輯頁還不能建立的原因（是 null 時可以）。
String? automationProblem({
  required String name,
  required String prompt,
  required String projectId,
  required Schedule schedule,
}) {
  if (name.trim().isEmpty) return '填写名称';
  if (prompt.trim().isEmpty) return '填写要它做什么';
  if (projectId.isEmpty) return '先加一个项目';
  if (schedule.kind == 'weekly' && schedule.days.isEmpty) return '每周至少选一天';
  if (schedule.kind != 'interval') return timeProblem(schedule.time);
  return schedule.hours >= 1 && schedule.hours <= 168 ? null : '每隔 1 到 168 小时';
}
