// 團隊規則的資料模型與解析：「团队规则」頁照它顯示與修改。
//
// - 後端的 `TeamSummary` 帶 `rules`（存著的；舊團隊是 null）與 `effectiveRules`（生效的）。兩個鍵都沒有的是還沒有這個
//   功能的執行內核，頁面寫「当前执行内核不支持」，不報錯。
// - 修改是整份取代（`PATCH /teams/{id}` 的 `rules`）：保留原本的 JSON，只換頁面改到的欄位，頁面不顯示的欄位
//   （`queue.detectDirectSsh`）與之後才加的欄位原樣送回，不會被清掉。
// - 缺漏的欄位一律照 `legacy()` 的值讀（與後端的 `#[serde(default)]` 一致），升級不會替舊團隊加上新的限制。
import 'dart:convert' show jsonDecode, jsonEncode;

/// 團隊守則（`notes`）最多幾個字：照 Unicode 字元算，與後端驗證一致。
const teamRulesNotesLimit = 3000;

/// 進度提醒的間隔選項（分鐘；null 是關閉）。
const teamRulesProgressPresets = <int?>[null, 15, 30, 60];

/// 驗證由誰發起（`verify.who`）。
enum TeamVerifyWho { leader, anyone }

/// 檔案歸屬（`batch.fileOwnership`）。
enum TeamFileOwnership { off, warn, reject }

class TeamRules {
  TeamRules(Map<String, dynamic> raw) : raw = _copy(raw);

  /// 舊團隊（`rules` 是 null）套用的值：全部關閉或沿用現在的行為；驗證限統籌與固定欄位回報與後端上線時的行為一致。
  factory TeamRules.legacy() => TeamRules(_legacy);

  /// 推薦規則：按「启用推荐规则」時寫入的那一份；`git` 一組是空的。
  factory TeamRules.recommended() => TeamRules(_recommended);

  /// 原本的 JSON（含頁面不顯示的組與不認得的欄位）。
  final Map<String, dynamic> raw;

  static Map<String, dynamic> _copy(Map<String, dynamic> source) =>
      (jsonDecode(jsonEncode(source)) as Map).cast<String, dynamic>();

  Map<String, dynamic> _group(String name) => switch (raw[name]) {
    final Map<dynamic, dynamic> map => map.cast<String, dynamic>(),
    _ => const {},
  };

  T? _get<T>(String group, String key) => switch (_group(group)[key]) {
    final T value => value,
    _ => null,
  };

  TeamVerifyWho get verifyWho =>
      _get<String>('verify', 'who') == 'anyone' ? TeamVerifyWho.anyone : TeamVerifyWho.leader;
  bool get reportStructured => _get<bool>('report', 'structured') ?? true;
  List<String> get gitProtect => [
    for (final item in _get<List<dynamic>>('git', 'protect') ?? const [])
      if (item is String) item,
  ];
  bool get gitNoPush => _get<bool>('git', 'noPush') ?? false;
  ({String name, String email})? get gitAuthor => switch (_group('git')['author']) {
    {'name': final String name, 'email': final String email} => (name: name, email: email),
    _ => null,
  };
  bool get batchRequired => _get<bool>('batch', 'required') ?? false;
  TeamFileOwnership get fileOwnership => switch (_get<String>('batch', 'fileOwnership')) {
    'warn' => TeamFileOwnership.warn,
    'reject' => TeamFileOwnership.reject,
    _ => TeamFileOwnership.off,
  };
  bool get detectDirectSsh => _get<bool>('queue', 'detectDirectSsh') ?? false;
  int? get progressMinutes => switch (_group('heartbeat')['progressMinutes']) {
    final num minutes => minutes.toInt(),
    _ => null,
  };
  String? get handoffPath => _get<String>('heartbeat', 'handoffPath');
  String get notes => switch (raw['notes']) {
    final String text => text,
    _ => '',
  };

  /// 換一組裡的一個欄位，其他原樣保留（傳回新的一份）。
  TeamRules withField(String group, String key, Object? value) {
    final next = _copy(raw);
    final current = next[group];
    final map = current is Map ? current.cast<String, dynamic>() : <String, dynamic>{};
    map[key] = value;
    next[group] = map;
    return TeamRules(next);
  }

  TeamRules withNotes(String notes) => TeamRules({...raw, 'notes': notes});

  TeamRules withVerifyWho(TeamVerifyWho who) => withField('verify', 'who', who.name);
  TeamRules withReportStructured(bool on) => withField('report', 'structured', on);
  TeamRules withGitProtect(List<String> branches) => withField('git', 'protect', branches);
  TeamRules withGitNoPush(bool on) => withField('git', 'noPush', on);
  TeamRules withGitAuthor(({String name, String email})? author) =>
      withField('git', 'author', author == null ? null : {'name': author.name, 'email': author.email});
  TeamRules withBatchRequired(bool on) => withField('batch', 'required', on);
  TeamRules withFileOwnership(TeamFileOwnership mode) => withField('batch', 'fileOwnership', mode.name);
  TeamRules withDetectDirectSsh(bool on) => withField('queue', 'detectDirectSsh', on);
  TeamRules withProgressMinutes(int? minutes) => withField('heartbeat', 'progressMinutes', minutes);
  TeamRules withHandoffPath(String? path) => withField('heartbeat', 'handoffPath', path);

  /// 跟另一份比，頁面上看得到的欄位是不是都一樣（判斷是不是推薦規則、有沒有要保存的）。
  bool sameShown(TeamRules other) =>
      verifyWho == other.verifyWho &&
      reportStructured == other.reportStructured &&
      _sameList(gitProtect, other.gitProtect) &&
      gitNoPush == other.gitNoPush &&
      gitAuthor == other.gitAuthor &&
      batchRequired == other.batchRequired &&
      fileOwnership == other.fileOwnership &&
      detectDirectSsh == other.detectDirectSsh &&
      progressMinutes == other.progressMinutes &&
      handoffPath == other.handoffPath &&
      notes == other.notes;

  static bool _sameList(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// 一個團隊的規則：[stored] 是存著的（舊團隊是 null，沿用預設），[effective] 是後端算好的生效規則。
class TeamRulesState {
  const TeamRulesState({required this.stored, required this.effective, this.version = 0});

  final TeamRules? stored;
  final TeamRules effective;

  /// 規則的版本（`rulesVersion`，每次修改加一）：較舊的讀取回應不蓋掉較新的。
  final int version;

  /// 舊團隊：沒有存過規則，沿用預設。
  bool get legacy => stored == null;

  /// 頁面顯示與修改的那一份：存著的；舊團隊照 `legacy()`（不用生效規則，免得把算好的數字寫回去）。
  TeamRules get shown => stored ?? TeamRules.legacy();
}

/// 從後端的團隊摘要（`TeamSummary` 的 JSON）讀規則；兩個鍵都沒有（還沒有這個功能的執行內核）時是 null。
TeamRulesState? teamRulesOf(Map<String, dynamic> team) {
  if (!team.containsKey('effectiveRules') && !team.containsKey('rules')) return null;
  Map<String, dynamic>? map(Object? value) => value is Map ? value.cast<String, dynamic>() : null;
  final stored = map(team['rules']);
  final effective = map(team['effectiveRules']);
  final version = team['rulesVersion'];
  return TeamRulesState(
    version: version is num ? version.toInt() : 0,
    stored: stored == null ? null : TeamRules(stored),
    effective: effective == null ? (stored == null ? TeamRules.legacy() : TeamRules(stored)) : TeamRules(effective),
  );
}

/// 「受保护的分支」欄位的文字轉成清單：逗號、頓號、空白分隔，去掉重複與空的。
List<String> parseProtectedBranches(String text) {
  final seen = <String>{};
  return [
    for (final part in text.split(RegExp(r'[,，、\s]+')))
      if (part.isNotEmpty && seen.add(part)) part,
  ];
}

/// 分支名稱照 `git check-ref-format --branch` 的主要規則檢查（後端另外驗證）；`@default` 代表預設分支。有誤時傳回原因。
String? branchNameError(String name) {
  if (name == '@default') return null;
  final bad =
      name.startsWith('-') ||
      name.startsWith('/') ||
      name.endsWith('/') ||
      name.endsWith('.') ||
      name.endsWith('.lock') ||
      name.contains('..') ||
      name.contains('//') ||
      name.contains('@{') ||
      name == '@' ||
      RegExp(r'[\x00-\x20\x7f~^:?*\[\\]').hasMatch(name) ||
      name.split('/').any((part) => part.startsWith('.'));
  return bad ? '分支名称「$name」格式有误' : null;
}

/// 作者的名稱與郵箱：兩個都空是不寫這一條（null）；只填一個或含換行時傳回原因。
({({String name, String email})? author, String? error}) parseAuthor(String name, String email) {
  final n = name.trim();
  final e = email.trim();
  if (n.isEmpty && e.isEmpty) return (author: null, error: null);
  if (n.contains('\n') || e.contains('\n')) return (author: null, error: '作者名称与邮箱不能包含换行');
  if (n.isEmpty) return (author: null, error: '请输入作者名称');
  if (e.isEmpty) return (author: null, error: '请输入作者邮箱');
  if (!e.contains('@')) return (author: null, error: '作者邮箱格式有误');
  return (author: (name: n, email: e), error: null);
}

/// 交接文件的路徑：必須是工作樹內的相對路徑（不含 `..`、不是絕對路徑）；空的是不設。有誤時傳回原因。
String? handoffPathError(String path) {
  final p = path.trim();
  if (p.isEmpty) return null;
  if (p.contains('\n')) return '交接文件路径不能包含换行';
  if (p.startsWith('/') || p.startsWith('~') || RegExp(r'^[A-Za-z]:[\\/]').hasMatch(p)) {
    return '交接文件路径须为工作树内的相对路径';
  }
  if (p.split(RegExp(r'[\\/]')).contains('..')) return '交接文件路径不能包含「..」';
  return null;
}

/// 團隊守則超過上限時傳回原因。
String? notesError(String notes) => notes.runes.length > teamRulesNotesLimit ? '团队守则最多 $teamRulesNotesLimit 个字' : null;

/// 進度提醒間隔的名稱。
String progressLabel(int? minutes) => minutes == null ? '关闭' : '$minutes 分钟';

/// 「团队设置与归档」裡入口右邊寫的現況。
String teamRulesSummary(TeamRulesState state) {
  if (state.legacy) return '沿用默认规则';
  if (state.shown.sameShown(TeamRules.recommended())) return '推荐规则';
  return '已自定义';
}

/// 照後端 `TeamRules::legacy()`（server/src/teams/rules.rs）：成員記憶體上限改在執行內核層級設定，沒有 `resources` 一組。
const _legacy = <String, dynamic>{
  'verify': {'who': 'leader'},
  'report': {'structured': true},
  'git': {'protect': <String>[], 'noPush': false, 'author': null},
  'batch': {'required': false, 'fileOwnership': 'off'},
  'queue': {'detectDirectSsh': false},
  'heartbeat': {'progressMinutes': null, 'handoffPath': null},
  'notes': '',
};

/// 照後端 `TeamRules::recommended()`：目前與 `legacy()` 相同（之後加的規則各自決定推薦值）。
const _recommended = _legacy;
