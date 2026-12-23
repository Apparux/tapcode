// 設定的「日志」頁用的資料與純函式（畫面在 lib/pages/settings/logs_page.dart；後端見 server/src/logs.rs）。
// 對應 web/src/logs.ts，測試搬自 web/src/logs.test.ts。

/// 一條日誌：後端記的、頁面送來的（哪台裝置）、macOS 的 Tap-Code.app 記的。
class LogEntry {
  const LogEntry({
    required this.seq,
    required this.at,
    required this.level,
    required this.source,
    this.device,
    required this.message,
  });

  factory LogEntry.fromJson(Map<String, dynamic> json) => LogEntry(
    seq: (json['seq'] as num?)?.toInt() ?? 0,
    at: (json['at'] as num?)?.toInt() ?? 0,
    level: json['level'] as String? ?? 'info',
    source: json['source'] as String? ?? 'server',
    device: json['device'] as String?,
    message: json['message'] as String? ?? '',
  );

  final int seq;
  final int at;

  /// info、warn、error。
  final String level;

  /// server、page、app。
  final String source;
  final String? device;
  final String message;
}

/// 篩選：關鍵字、來源（all 或其中一種）、只看警告與錯誤。
typedef LogFilter = ({String query, String source, bool problems});

/// 頁面最多留幾條（後端一次也最多給這麼多）。
const logKeep = 3000;

const levelNames = {'info': '信息', 'warn': '警告', 'error': '错误'};
const sourceNames = {'server': '执行内核', 'page': '客户端', 'app': '旧版托管应用'};

/// 接上新拿到的：照序號去掉重複，照時間排（App 的日誌是讀到時才編號，時間可能比前面的早），留最新的。
List<LogEntry> mergeLogs(List<LogEntry> current, List<LogEntry> incoming) {
  final seen = {for (final entry in current) entry.seq};
  final merged = [
    ...current,
    for (final entry in incoming)
      if (!seen.contains(entry.seq)) entry,
  ];
  merged.sort((a, b) => a.at != b.at ? a.at.compareTo(b.at) : a.seq.compareTo(b.seq));
  return merged.length > logKeep ? merged.sublist(merged.length - logKeep) : merged;
}

/// 最大的序號（下一次從它之後拿）。
int? lastSeq(List<LogEntry> entries) =>
    entries.isEmpty ? null : entries.map((entry) => entry.seq).reduce((a, b) => a > b ? a : b);

/// 照來源、等級與關鍵字（內容、裝置，不分大小寫）篩選，新的在前。
List<LogEntry> filterLogs(List<LogEntry> entries, LogFilter filter) {
  final words = filter.query.trim().toLowerCase().split(RegExp(r'\s+')).where((word) => word.isNotEmpty).toList();
  return [
    for (final entry in entries.reversed)
      if ((filter.source == 'all' || entry.source == filter.source) &&
          (!filter.problems || entry.level != 'info') &&
          words.every((word) => '${entry.message} ${entry.device ?? ''}'.toLowerCase().contains(word)))
        entry,
  ];
}

String _pad(int value) => value.toString().padLeft(2, '0');

/// 時間：今天的寫「14:03:22」，更早的前面加日期「11/4 14:03:22」（照這台裝置的時區）。
String logTime(int at, int now) {
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  final today = DateTime.fromMillisecondsSinceEpoch(now);
  final time = '${_pad(date.hour)}:${_pad(date.minute)}:${_pad(date.second)}';
  final same = date.year == today.year && date.month == today.month && date.day == today.day;
  return same ? time : '${date.month}/${date.day} $time';
}

/// 誰記的：頁面的寫上裝置（「页面 · iPhone · Safari」）。
String logSource(LogEntry entry) {
  final name = sourceNames[entry.source] ?? entry.source;
  final device = entry.device;
  return device != null && device.isNotEmpty ? '$name · $device' : name;
}

/// 複製出去的文字：一條一行，含完整的日期與時間，舊的在前（照事情發生的順序讀）。
String logText(List<LogEntry> entries) {
  final sorted = [...entries]..sort((a, b) => a.at != b.at ? a.at.compareTo(b.at) : a.seq.compareTo(b.seq));
  return sorted
      .map((entry) {
        final date = DateTime.fromMillisecondsSinceEpoch(entry.at);
        final stamp = '${date.year}-${_pad(date.month)}-${_pad(date.day)} ${logTime(entry.at, entry.at)}';
        return '$stamp [${levelNames[entry.level] ?? entry.level}] [${logSource(entry)}] ${entry.message}';
      })
      .join('\n');
}
