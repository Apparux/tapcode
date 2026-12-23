// 新会话頁的純邏輯：路徑怎麼縮短、實際啟動的參數、兩張表單的檢查、歷史對話與目錄選擇器的資料。
// 對應 web/src/NewSession.tsx（shortPath、continueArgs、resumeArgs、launchArgs、projectRequest、projectProblem、
// launchProblem、畫面上的啟動命令）、web/src/HistoryList.tsx（HistoryItem、只留這個 CLI 的、標題、開著的會話）與
// web/src/DirectoryPicker.tsx（basename、dirname、補全、最近用過與 Git 倉庫的建議）。
import '../api/models.dart';
import '../cli/index.dart' show StartOptions, startArgs;
import 'agent_kinds.dart';
import 'paths.dart';
import 'worktree.dart';

export 'paths.dart'
    show
        driveOf,
        fileNameOf,
        hasPathSeparator,
        isAbsolutePath,
        isDriveRoot,
        isHomeRelativePath,
        isWindowsPath,
        joinPath,
        lastSeparatorIndex,
        pathSeparator;

/// 太長的路徑只留最後兩段（`…/code/site`；Windows 是 `…\code\site`）。
String shortPath(String path, [int limit = 34]) {
  if (path.length <= limit) return path;
  final windows = isWindowsPath(path);
  final separator = pathSeparator(path);
  final parts = windows ? windowsParts(path) : path.split('/').where((part) => part.isNotEmpty).toList();
  return '…$separator${parts.skip(parts.length < 2 ? 0 : parts.length - 2).join(separator)}';
}

final _trailing = RegExp(r'/+$');

/// 路徑的最後一段（目錄名）；整段都是斜線、或是 Windows 的磁碟根目錄（`D:\`）時照原樣。
String basename(String path) {
  if (isWindowsPath(path)) {
    final parts = windowsParts(path);
    return parts.length <= 1 || (path.startsWith(r'\\') && parts.length <= 2) ? path : parts.last;
  }
  final last = path.replaceAll(_trailing, '').split('/').last;
  return last.isEmpty ? path : last;
}

/// 上一層目錄；已經在最上層時是 `/`（Windows 是那個磁碟的根目錄 `D:\`）。
String dirname(String path) {
  if (isWindowsPath(path)) {
    final normalized = normalizeWindowsPath(path);
    if (isDriveRoot(normalized)) return normalized;
    final index = normalized.lastIndexOf(r'\');
    final head = index <= 0 ? normalized : normalized.substring(0, index);
    return RegExp(r'^[A-Za-z]:$').hasMatch(head) ? '$head\\' : head;
  }
  final trimmed = path.replaceAll(_trailing, '');
  final index = trimmed.lastIndexOf('/');
  return index <= 0 ? '/' : trimmed.substring(0, index);
}

/// 正規化目錄路徑以便比對是否重複（去除尾端多餘斜線，根目錄維持 `/`；Windows 的分隔符一律 `\`、磁碟根目錄維持 `D:\`）。
String normalizeDirPath(String path) {
  final trimmed = path.trim();
  if (trimmed.isEmpty) return '';
  if (isWindowsPath(trimmed)) return normalizeWindowsPath(trimmed);
  if (trimmed == '/') return '/';
  final stripped = trimmed.replaceAll(_trailing, '');
  return stripped.isEmpty ? '/' : stripped;
}

/// 將絕對路徑拆為可逐層點擊返回的麵包屑清單（從 `/` 到目前目錄；Windows 從磁碟根目錄 `D:` 開始）。
List<({String label, String path})> pathBreadcrumbs(String path) {
  final normalized = normalizeDirPath(path);
  if (normalized.isEmpty) return const [];
  if (isWindowsPath(normalized)) {
    final parts = windowsParts(normalized);
    if (parts.isEmpty || normalized.startsWith(r'\\')) return const [];
    var current = '${parts.first}\\';
    final result = <({String label, String path})>[(label: parts.first, path: current)];
    for (final part in parts.skip(1)) {
      current = joinPath(current, part);
      result.add((label: part, path: current));
    }
    return result;
  }
  if (!normalized.startsWith('/')) return const [];
  final result = <({String label, String path})>[(label: '/', path: '/')];
  if (normalized == '/') return result;
  final parts = normalized.split('/').where((part) => part.isNotEmpty);
  var current = '';
  for (final part in parts) {
    current = '$current/$part';
    result.add((label: part, path: current));
  }
  return result;
}

/// 檢查新建資料夾名稱是否合規；無誤回傳 null，錯誤文案與後端 `POST /browse/mkdir` 口徑一致。
String? newFolderNameProblem(String raw) {
  final name = raw.trim();
  if (name.isEmpty) return '请输入名称';
  if (name.contains('/')) return '名称不能包含「/」';
  if (name.contains(r'\')) return r'名称不能包含「\」';
  if (name == '.' || name == '..') return '名称无效';
  return null;
}

/// 路徑過長時於中間以省略號縮短，保留開頭與結尾段以方便辨識所在位置與目錄名稱。
String middleEllipsis(String text, int maxChars) {
  if (maxChars <= 0 || text.length <= maxChars) return text;
  if (maxChars <= 3) return '…';
  final keep = maxChars - 1;
  final head = keep ~/ 2;
  final tail = keep - head;
  return '${text.substring(0, head)}…${text.substring(text.length - tail)}';
}

/// 「继续最近的对话」用 CLI 自己的原生參數（寫在它的適配器裡）；沒有適配器的沒有。
List<String> continueArgs(String agent) => cliOf(agent)?.continueArgs ?? const [];

/// 恢復某段歷史對話的原生參數：Claude Code 是 `--resume <id>`，Codex 是 `resume <id>`。
List<String> resumeArgs(String agent, String id) => cliOf(agent)?.resumeArgs(id) ?? const [];

/// 實際啟動的參數：接續對話的參數在前，接著是 CLI 啟動選項與手動填的參數（一行一個）。新的 worktree 裡沒有對話可以接續。
List<String> launchArgs({
  required String agent,
  required bool resume,
  required String extra,
  required bool worktree,
  StartOptions start = const StartOptions(),
}) => [
  if (resume && !worktree) ...continueArgs(agent),
  ...startArgs(agent, start),
  for (final line in extra.split('\n'))
    if (line.trim().isNotEmpty) line,
];

/// 要新增的項目；名稱留空時用目錄名。
({String name, String path}) projectRequest(String path, String name) {
  final trimmed = path.trim();
  final named = name.trim();
  return (name: named.isNotEmpty ? named : basename(trimmed), path: trimmed);
}

/// 新增項目的檢查：要有目錄，也要有名稱（留空時取目錄名）；沒問題是 null。
String? projectProblem(String path, String name) {
  final project = projectRequest(path, name);
  if (project.path.isEmpty) return '先选择项目目录';
  if (project.name.isEmpty) return '先填写项目名称';
  return null;
}

/// 開始會話的檢查：要選了項目、那台找得到這個 CLI，開 worktree 時名稱要合規則；沒問題是 null。
/// [agents] 是那台 /info 的 CLI 清單（id、available…），[name] 是 CLI 給人看的名稱。
String? launchProblem({
  required String projectId,
  required String agent,
  required String name,
  required List<Map<String, dynamic>> agents,
  required bool worktree,
  required String worktreeName,
}) {
  if (projectId.isEmpty) return '先选择或添加一个项目';
  if (agents.where((item) => item['id'] == agent).firstOrNull?['available'] != true) {
    return '执行机器上没有找到 $name';
  }
  if (worktree) return worktreeNameProblem(worktreeName);
  return null;
}

/// 畫面上的啟動命令寫的程式：Claude Code、Codex 寫命令名稱，終端與加進來的 CLI 寫找到的程序名稱。
String executableOf(String agent, Map<String, dynamic>? picked) {
  if (hasTranscript(agent)) return agent;
  final found = picked?['executable'];
  final path = found is String && found.isNotEmpty ? found : (isShell(agent) ? 'sh' : agent);
  return fileNameOf(path);
}

/// 將要執行的命令（`claude --continue`）。
String commandLine(String executable, List<String> args) => [executable, ...args].join(' ');

/// CLI 自己保存的一段歷史對話（`GET /history`）。
class HistoryItem {
  const HistoryItem({
    required this.agent,
    required this.agentSessionId,
    required this.cwd,
    this.title,
    this.prompt,
    this.createdAt,
    required this.updatedAt,
    this.size = 0,
    this.projectId,
    this.tapSessionId,
    this.teamId,
    this.teamName,
    this.memberName,
  });

  /// 沒寫 agent 的當成 [agent] 的。
  factory HistoryItem.fromJson(Json json, String agent) {
    String? text(String key) => json[key] is String && (json[key] as String).isNotEmpty ? json[key] as String : null;
    int? number(String key) => json[key] is num ? (json[key] as num).toInt() : null;
    return HistoryItem(
      agent: text('agent') ?? agent,
      agentSessionId: text('agentSessionId') ?? '',
      cwd: text('cwd') ?? '',
      title: text('title'),
      prompt: text('prompt'),
      createdAt: number('createdAt'),
      updatedAt: number('updatedAt') ?? 0,
      size: number('size') ?? 0,
      projectId: text('projectId'),
      tapSessionId: text('tapSessionId'),
      teamId: text('teamId'),
      teamName: text('teamName'),
      memberName: text('memberName'),
    );
  }

  /// 這段對話屬於哪個 CLI。
  final String agent;
  final String agentSessionId;
  final String cwd;
  final String? title;
  final String? prompt;
  final int? createdAt;
  final int updatedAt;
  final int size;

  /// 目錄已經是 Tap-Code 的項目時是那個項目。
  final String? projectId;

  /// 這段對話在 Tap-Code 裡開過時，最後那一個會話。
  final String? tapSessionId;

  /// 這段對話所屬的未歸檔團隊資訊（後端支援 `capabilities.sessionTeam` 時直接附帶）。
  final String? teamId;
  final String? teamName;
  final String? memberName;

  /// 清單上寫的標題：CLI 取的標題，其次是第一句話。
  String get heading => title ?? prompt ?? '（没有标题）';
}

/// 只留下這個 CLI 的對話（沒寫 agent 的當成這個 CLI 的）。
List<HistoryItem> historyItems(Object? json, String agent) {
  final items = json is Map ? json['items'] : null;
  return [
    if (items is List)
      for (final item in items)
        if (item is Map) HistoryItem.fromJson(item.cast<String, dynamic>(), agent),
  ].where((item) => item.agent == agent).toList();
}

/// 這段對話正開著的會話：隱藏的會話不算（隱藏時已經結束程序），點了照樣恢復，新的執行取代它。
Session? runningSessionOf(HistoryItem item, List<Session> sessions) => sessions
    .where((session) => session.id == item.tapSessionId && session.running && session.hiddenAt == null)
    .firstOrNull;

/// 沒有歷史對話時的說明（[name] 是 CLI 給人看的名稱）。
String historyEmpty(String name, {required bool project}) => project ? '这个项目目录里还没有 $name 的历史对话。' : '还没有 $name 的历史对话。';

/// 目錄清單的一項（`/fs/list` 的 entries、`/fs/suggest` 的 repos）。
class DirEntry {
  const DirEntry({required this.name, required this.path, this.git = false});

  factory DirEntry.fromJson(Json json) => DirEntry(
    name: json['name'] is String ? json['name'] as String : '',
    path: json['path'] is String ? json['path'] as String : '',
    git: json['git'] == true,
  );

  final String name;
  final String path;

  /// 是 Git 倉庫。
  final bool git;
}

/// 一層目錄的內容（`GET /fs/list`）。
class DirListing {
  const DirListing({
    required this.path,
    this.parent,
    this.entries = const [],
    this.truncated = false,
    this.roots = const [],
  });

  factory DirListing.fromJson(Json json) => DirListing(
    path: json['path'] is String ? json['path'] as String : '',
    parent: json['parent'] is String ? json['parent'] as String : null,
    entries: [
      if (json['entries'] is List)
        for (final item in json['entries'] as List)
          if (item is Map) DirEntry.fromJson(item.cast<String, dynamic>()),
    ],
    truncated: json['truncated'] == true,
    roots: [
      if (json['roots'] is List)
        for (final item in json['roots'] as List)
          if (item is String && item.isNotEmpty) item,
    ],
  );

  final String path;

  /// 上一層；已經在最上層時沒有。
  final String? parent;
  final List<DirEntry> entries;

  /// 目錄太多，只列出前 500 個。
  final bool truncated;

  /// 可以切換過去的磁碟根目錄（`C:\`、`D:\`）：只有 Windows 的執行內核會給。
  final List<String> roots;
}

/// 最近在 CLI 裡用過的一個目錄。
typedef RecentDir = ({String path, String name, String source, int? lastUsed});

/// 選目錄時的建議（`GET /fs/suggest`）：家目錄、最近在 CLI 裡用過的目錄、找到的 Git 倉庫。
class DirSuggestions {
  const DirSuggestions({this.home = '', this.recent = const [], this.repos = const []});

  factory DirSuggestions.fromJson(Json json) => DirSuggestions(
    home: json['home'] is String ? json['home'] as String : '',
    recent: [
      if (json['recent'] is List)
        for (final item in json['recent'] as List)
          if (item is Map)
            (
              path: item['path'] is String ? item['path'] as String : '',
              name: item['name'] is String ? item['name'] as String : '',
              source: item['source'] is String ? item['source'] as String : '',
              lastUsed: item['lastUsed'] is num ? (item['lastUsed'] as num).toInt() : null,
            ),
    ],
    repos: [
      if (json['repos'] is List)
        for (final item in json['repos'] as List)
          if (item is Map) DirEntry.fromJson(item.cast<String, dynamic>()),
    ],
  );

  final String home;
  final List<RecentDir> recent;
  final List<DirEntry> repos;

  /// 列出來的建議：已經加入的項目目錄不列；最近用過的最多 6 個，Git 倉庫最多 8 個（最近用過的不重複列）。
  ({List<RecentDir> recent, List<DirEntry> repos}) shown(Iterable<String> exclude) {
    final excluded = {for (final path in exclude) normalizeDirPath(path)};
    final recent = this.recent.where((item) => !excluded.contains(normalizeDirPath(item.path))).take(6).toList();
    final recentPaths = {for (final item in recent) normalizeDirPath(item.path)};
    final repos = this.repos
        .where((item) {
          final norm = normalizeDirPath(item.path);
          return !excluded.contains(norm) && !recentPaths.contains(norm);
        })
        .take(8)
        .toList();
    return (recent: recent, repos: repos);
  }
}

/// 輸入路徑時補全：要讀的那一層（以斜線結尾就是它本身，不然是上一層）。
String completionParent(String settled) => endsWithSeparator(settled) ? settled : dirname(settled);

/// 補全的候選：那一層裡名稱開頭相符（不分大小寫）的子目錄，不列正在輸入的那一個，最多 8 個。
/// [settled] 是停手後的輸入，[value] 是現在的輸入。
List<DirEntry> completionsOf(DirListing? siblings, {required String settled, required String value}) {
  if (siblings == null || !isAbsolutePath(value)) return const [];
  final prefix = endsWithSeparator(settled) ? '' : basename(settled).toLowerCase();
  return siblings.entries
      .where((entry) => entry.name.toLowerCase().startsWith(prefix) && entry.path != value)
      .take(8)
      .toList();
}
