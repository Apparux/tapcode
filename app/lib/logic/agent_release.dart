// 設定 → Agent 的版本與更新：裝著哪一版、這個頻道最新是哪一版、中間每一版更新了什麼、更新跑到哪裡。對應
// web/src/agentLaunch.ts 的 AgentStatus、AgentParser、parserLine、ReleaseNote、releaseDate、AgentRelease，與
// web/src/AgentVersion.tsx 裡寫字的部分（timeOf、withCode、版本那一行後面的狀態、更新的結果、「更新说明」頁沒有內容時
// 的那一句）。畫面在 lib/pages/settings/agent_version.dart。
T? _as<T>(Object? value) => value is T ? value : null;

String? _text(Object? value) => value is String && value.isNotEmpty ? value : null;

/// 對話解析的版本：外掛自己的版本、最後用真的紀錄核對過的 CLI 版本，裝著的比核對過的新時 newer。
class AgentParser {
  const AgentParser({required this.version, required this.checked, required this.newer});

  factory AgentParser.fromJson(Map<String, dynamic> json) => AgentParser(
    version: (_as<num>(json['version']) ?? 0).toInt(),
    checked: _as<String>(json['checked']) ?? '',
    newer: json['newer'] == true,
  );

  final int version;
  final String checked;
  final bool newer;
}

/// 版本那一格的「对话解析」一行（短字）：已安裝的版本較新時只改顏色與圖示，細節在「对话解析」頁。
String parserLine(AgentParser parser) => '对话解析 v${parser.version} · 已核对至 ${parser.checked}';

/// 更新跑到哪裡（`status.update`）。
class UpdateJob {
  const UpdateJob({required this.running, this.ok, this.output, this.before, this.after, this.finishedAt});

  factory UpdateJob.fromJson(Map<String, dynamic> json) => UpdateJob(
    running: json['running'] == true,
    ok: _as<bool>(json['ok']),
    output: _as<String>(json['output']),
    before: _as<String>(json['before']),
    after: _as<String>(json['after']),
    finishedAt: _as<num>(json['finishedAt'])?.toInt(),
  );

  final bool running;
  final bool? ok;
  final String? output;
  final String? before;
  final String? after;
  final int? finishedAt;
}

/// 設定 → Agent 的狀態（`GET /agents/{id}/status`）：找不找得到、版本、對話解析、更新跑到哪裡。
class AgentStatus {
  const AgentStatus({this.available = false, this.updatable = false, this.version, this.parser, this.update});

  factory AgentStatus.fromJson(Map<String, dynamic> json) => AgentStatus(
    available: json['available'] == true,
    updatable: json['updatable'] == true,
    version: _text(json['version']),
    parser: switch (json['parser']) {
      final Map parser => AgentParser.fromJson(parser.cast<String, dynamic>()),
      _ => null,
    },
    update: switch (json['update']) {
      final Map update => UpdateJob.fromJson(update.cast<String, dynamic>()),
      _ => null,
    },
  );

  final bool available;

  /// 有能在這裡跑的更新命令（Claude Code、Codex 自己的 update，npm 裝的照 npm）。
  final bool updatable;
  final String? version;

  /// 對話解析（後端讀這個 CLI 自己的紀錄的外掛）；讀不到紀錄的 CLI 沒有。
  final AgentParser? parser;
  final UpdateJob? update;
}

/// 一版的更新說明。
class ReleaseNote {
  const ReleaseNote({required this.version, this.date, this.items = const [], this.hidden = 0});

  factory ReleaseNote.fromJson(Map<String, dynamic> json) => ReleaseNote(
    version: _as<String>(json['version']) ?? '',
    date: _text(json['date']),
    items: [
      for (final item in _as<List>(json['items']) ?? const [])
        if (item is String) item,
    ],
    hidden: (_as<num>(json['hidden']) ?? 0).toInt(),
  );

  final String version;

  /// 發布時間（GitHub 的 releases 才有）：UTC 的 ISO 時間（`2026-10-23T04:48:10Z`），照 [releaseDate] 換成這台裝置所在
  /// 時區的日期；更早的後端只給 UTC 的日期（`YYYY-MM-DD`）。
  final String? date;
  final List<String> items;

  /// 沒列出來的幾條：別的產品（VS Code、雲端會話…）、別的系統的，或太多了。
  final int hidden;
}

final _dateOnly = RegExp(r'^\d{4}-\d{2}-\d{2}$');

/// 更新說明的發布日期：照這台裝置所在的時區（`YYYY-MM-DD`）。只有日期的（更早的後端）照原樣，讀不懂的不寫。
String releaseDate(String? date) {
  if (date == null || date.isEmpty) return '';
  if (_dateOnly.hasMatch(date)) return date;
  final at = DateTime.tryParse(date)?.toLocal();
  if (at == null) return '';
  String pad(int value) => value.toString().padLeft(2, '0');
  return '${at.year}-${pad(at.month)}-${pad(at.day)}';
}

/// 有沒有新版本（`GET /agents/{id}/release`，後端記一小時）。
class AgentRelease {
  const AgentRelease({
    this.current,
    this.latest,
    this.channel,
    this.newer = false,
    this.notes = const [],
    this.more = 0,
    this.url,
    this.checkedAt,
    this.error,
    this.notesError,
  });

  factory AgentRelease.fromJson(Map<String, dynamic> json) => AgentRelease(
    current: _text(json['current']),
    latest: _text(json['latest']),
    channel: _text(json['channel']),
    newer: json['newer'] == true,
    notes: [
      for (final item in _as<List>(json['notes']) ?? const [])
        if (item is Map) ReleaseNote.fromJson(item.cast<String, dynamic>()),
    ],
    more: (_as<num>(json['more']) ?? 0).toInt(),
    url: _text(json['url']),
    checkedAt: switch (_as<num>(json['checkedAt'])?.toInt()) {
      final at? when at != 0 => at,
      _ => null,
    },
    error: _text(json['error']),
    notesError: _text(json['notesError']),
  );

  /// 裝著的版本。
  final String? current;

  /// 這個頻道最新的版本（查不到時沒有，原因在 error）。
  final String? latest;

  /// Claude Code 的更新頻道：latest 或 stable。
  final String? channel;
  final bool newer;

  /// 裝著的之後到最新的每一版（新的在前）。
  final List<ReleaseNote> notes;

  /// 更早的還有幾版沒列。
  final int more;

  /// 完整的更新說明。
  final String? url;
  final int? checkedAt;
  final String? error;
  final String? notesError;

  /// 有新版本，而且知道是哪一版。
  bool get hasNewer => newer && latest != null;

  /// 每一版的條數加起來。
  int get itemCount => notes.fold(0, (sum, note) => sum + note.items.length);
}

/// 一版的更新說明先露出幾條。
const releaseFirst = 5;

/// 「查于 9:05」的時刻（照這台裝置的時區）。
String checkedTime(int ms) {
  final time = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${time.hour}:${time.minute.toString().padLeft(2, '0')}';
}

/// 說明裡 `程式碼` 的部分照程式碼的樣子畫：照反引號拆開，單數的那幾段是程式碼。
List<({String text, bool code})> withCode(String text) {
  final parts = text.split('`');
  return [for (final (index, part) in parts.indexed) (text: part, code: index.isOdd)];
}

/// 版本那一行後面寫什麼：有新版本、正在查、已是最新、查不到，或什麼都不寫。
enum VersionState { newer, checking, latest, failed, none }

VersionState versionState({required AgentRelease? release, required bool checking, required String? error}) {
  if (release?.hasNewer ?? false) return VersionState.newer;
  if (checking) return VersionState.checking;
  if (release?.latest != null) return VersionState.latest;
  if (error != null && error.isNotEmpty) return VersionState.failed;
  return VersionState.none;
}

/// 「已是最新」後面照頻道補上「的稳定版」「的预览版」。
String latestText(String? channel) =>
    '已是最新${switch (channel) {
      'stable' => '的稳定版',
      'next' => '的预览版',
      _ => '',
    }}';

/// 更新做完的那一句：版本變了寫前後的版本，沒變寫已是最新。
String updatedText(UpdateJob job) {
  final (before, after) = (job.before, job.after);
  if (before != null && before.isNotEmpty && after != null && after.isNotEmpty && before != after) {
    return '已更新：$before → $after。运行中的会话需要重新连接才会使用新版本。';
  }
  return '已是最新版本${after != null && after.isNotEmpty ? '（$after）' : ''}。';
}

/// 「更新说明」那一頁沒有要列的更新說明時寫的那一句。
String notesEmptyText(AgentRelease? release) {
  if (release?.error case final error?) return '查不到最新版本：$error';
  if (release?.notesError case final error?) return '读不到更新说明：$error';
  final current = release?.current;
  return '已是最新${current != null ? '（$current）' : ''}，没有要看的更新说明。';
}
