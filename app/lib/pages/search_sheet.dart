// 在所有對話裡搜尋：各 CLI 的紀錄（包括已經結束的、不是在 Tap-Code 開的），找你的提問與回覆，或改過某個檔案的那幾輪。點
// 一處打開那段對話（還沒在 Tap-Code 開著的，照「历史对话」的做法恢復）。對應 web/src/SearchSheet.tsx，樣式照 search.css；
// 數字照網頁端手機版量的（app/tool/spec/pages.mjs 的 search 情境）。點了某一處：工作區打開那段對話，會話畫面往前讀到那裡
// 再捲過去（workspace.dart 的 _openSearchResult、state/session_requests.dart）。
import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/events.dart' show Link;
import '../api/models.dart';
import '../logic/agent_kinds.dart';
import '../logic/format.dart';
import '../logic/new_session.dart' show basename;
import '../logic/team.dart' show TeamSummary;
import '../logic/team_session.dart' show teamInfoForRecord, teamSessionIndex;
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/agent_icon.dart';
import '../ui/controls.dart' show Spinner, mix;
import '../ui/cursor_blink.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/sheet.dart';
import '../ui/ui_scale.dart';
import '../platform/text_input.dart';
import '../ui/key_focus.dart';

/// 一處符合的地方：哪一種（提問、回覆、改動）、一段字與裡面符合的位置（照 Unicode 字元算）、那一行與時間；改動另外寫是在
/// 哪一輪的提問。
class SearchHit {
  const SearchHit({
    required this.kind,
    required this.snippet,
    required this.start,
    required this.length,
    this.at,
    this.uuid,
    this.prompt,
  });

  factory SearchHit.fromJson(Map<String, dynamic> json) => SearchHit(
    kind: json['kind'] is String ? json['kind'] as String : 'reply',
    snippet: json['snippet'] is String ? json['snippet'] as String : '',
    start: json['start'] is num ? (json['start'] as num).toInt() : 0,
    length: json['length'] is num ? (json['length'] as num).toInt() : 0,
    at: json['at'] is num ? (json['at'] as num).toInt() : null,
    uuid: json['uuid'] is String ? json['uuid'] as String : null,
    prompt: json['prompt'] is String ? json['prompt'] as String : null,
  );

  /// prompt、reply、edit。
  final String kind;
  final String snippet;
  final int start;
  final int length;
  final int? at;
  final String? uuid;
  final String? prompt;
}

/// 一段對話：哪一種 CLI、它的對話 ID、目錄、標題、時間、屬於哪個項目、在 Tap-Code 裡是哪個會話，與符合的幾處（[total] 是
/// 一共幾處）；中轉伺服器結果另記來源伺服器群組 ID 與名稱。
class SearchConversation {
  const SearchConversation({
    required this.agent,
    required this.agentSessionId,
    required this.cwd,
    this.title,
    this.createdAt,
    required this.updatedAt,
    this.projectId,
    this.tapSessionId,
    this.teamId,
    this.teamName,
    this.memberName,
    this.server,
    this.serverName,
    this.hits = const [],
    this.total = 0,
  });

  factory SearchConversation.fromJson(Map<String, dynamic> json, {String? server, String? serverName}) {
    String? text(String key) => json[key] is String ? json[key] as String : null;
    String? nonEmptyText(String key) =>
        json[key] is String && (json[key] as String).trim().isNotEmpty ? (json[key] as String).trim() : null;
    int? number(String key) => json[key] is num ? (json[key] as num).toInt() : null;
    return SearchConversation(
      agent: text('agent') ?? '',
      agentSessionId: text('agentSessionId') ?? '',
      cwd: text('cwd') ?? '',
      title: text('title'),
      createdAt: number('createdAt'),
      updatedAt: number('updatedAt') ?? 0,
      projectId: text('projectId'),
      tapSessionId: text('tapSessionId'),
      teamId: nonEmptyText('teamId'),
      teamName: nonEmptyText('teamName'),
      memberName: nonEmptyText('memberName'),
      server: server,
      serverName: serverName,
      hits: [
        if (json['hits'] is List)
          for (final item in json['hits'] as List)
            if (item is Map) SearchHit.fromJson(item.cast<String, dynamic>()),
      ],
      total: number('total') ?? 0,
    );
  }

  final String agent;
  final String agentSessionId;
  final String cwd;
  final String? title;
  final int? createdAt;
  final int updatedAt;
  final String? projectId;
  final String? tapSessionId;
  final String? teamId;
  final String? teamName;
  final String? memberName;

  /// 中轉伺服器群組 ID（本機為 null）。
  final String? server;

  /// 中轉伺服器顯示名稱（本機為 null）。
  final String? serverName;
  final List<SearchHit> hits;
  final int total;
}

/// 搜尋的結果：對話、只列了最近的一部分、一共整理了幾段。
typedef SearchResults = ({List<SearchConversation> conversations, bool truncated, int indexed});

/// 單台查詢目標（本機或中轉伺服器）。
typedef SearchTarget = ({String? server, String name, Api api});

SearchResults searchResults(Map<String, dynamic> json, {String? server, String? serverName}) => (
  conversations: [
    if (json['conversations'] is List)
      for (final item in json['conversations'] as List)
        if (item is Map)
          SearchConversation.fromJson(item.cast<String, dynamic>(), server: server, serverName: serverName),
  ],
  truncated: json['truncated'] == true,
  indexed: json['indexed'] is num ? (json['indexed'] as num).toInt() : 0,
);

/// 輕量去除回覆預覽摘要中的 Markdown 符號（`**`、`__`、`~~`、`` ``` ``、`` ` ``、標題 `# `），同時精確換算高亮區間索引（Unicode code points）。
({String text, int start, int length}) stripSearchMarkdown(String snippet, int start, int length) {
  final runes = snippet.runes.toList();
  final n = runes.length;
  final kept = <int>[];
  // map[i] 是原始第 i 個 rune 在清理後字串中的起始位置（含結尾哨兵 n）。
  final map = List<int>.filled(n + 1, 0);
  var i = 0;
  bool isIdent(int r) =>
      (r >= 0x30 && r <= 0x39) ||
      (r >= 0x41 && r <= 0x5A) ||
      (r >= 0x61 && r <= 0x7A) ||
      r == 0x5F ||
      r == 0x2D ||
      r == 0x2B;
  while (i < n) {
    map[i] = kept.length;
    final r = runes[i];
    // 程式碼圍欄 ```lang
    if (r == 0x60 && i + 2 < n && runes[i + 1] == 0x60 && runes[i + 2] == 0x60) {
      map[i + 1] = kept.length;
      map[i + 2] = kept.length;
      i += 3;
      while (i < n && isIdent(runes[i])) {
        map[i] = kept.length;
        i += 1;
      }
      continue;
    }
    // 單一反引號 `
    if (r == 0x60) {
      i += 1;
      continue;
    }
    // 雙星號 **、雙底線 __、刪除線 ~~
    if ((r == 0x2A || r == 0x5F || r == 0x7E) && i + 1 < n && runes[i + 1] == r) {
      map[i + 1] = kept.length;
      i += 2;
      continue;
    }
    // 行首標題 ### （開頭或換行後）
    if (r == 0x23 && (i == 0 || runes[i - 1] == 0x0A)) {
      var j = i;
      while (j < n && j - i < 6 && runes[j] == 0x23) {
        j += 1;
      }
      if (j < n && runes[j] == 0x20) {
        for (var k = i; k <= j; k++) {
          map[k] = kept.length;
        }
        i = j + 1;
        continue;
      }
    }
    kept.add(r);
    i += 1;
  }
  map[n] = kept.length;
  final s = start.clamp(0, n);
  final e = (start + length).clamp(s, n);
  final nextStart = map[s];
  final nextEnd = map[e];
  return (text: String.fromCharCodes(kept), start: nextStart, length: nextEnd >= nextStart ? nextEnd - nextStart : 0);
}

const _kindLabel = {'prompt': '提问', 'reply': '回复', 'edit': '改动'};
const _kindIcon = {'prompt': TapIcon.user, 'reply': TapIcon.messageSquare, 'edit': TapIcon.fileDiff};

List<SearchTarget> _targetsFromSpaces(List<ServerSpace> spaces) {
  final list = <SearchTarget>[];
  for (final (index, space) in spaces.indexed) {
    // 本機始終納入；中轉伺服器僅納入已連線或連線中的節點。
    if (index > 0 && (space.link == Link.disconnected || space.link == Link.offline || space.link == Link.denied)) {
      continue;
    }
    final isLocal = space.group == null;
    final name = isLocal
        ? '本机'
        : (space.remote?.name.isNotEmpty == true
              ? space.remote!.name
              : (space.server.name.isNotEmpty ? space.server.name : '其他服务器'));
    list.add((server: space.group, name: name, api: space.api));
  }
  return list;
}

/// 在同一個工作區內重開「搜索所有对话」時保留上次查詢關鍵詞與篩選條件。
class SearchMemory {
  String query = '';
  bool files = false;
  String? machine;
  String? project;
  String? agent;
}

/// 打開「搜索所有对话」：支援同時查詢本機與所有已連線的中轉伺服器（[initial] 是一開始的字，從「搜索会话与操作」帶過來的）。
/// 傳入 [memory] 時於重開時自動恢復上次查詢並全選；[onOpen] 若回傳 Future，點選列原地轉圈直至恢復完成後再關閉面板。
Future<void> showSearchSheet(
  BuildContext context, {
  ServerSpace? space,
  List<ServerSpace>? spaces,
  required List<Project> projects,
  List<Session> sessions = const [],
  List<TeamSummary> teams = const [],
  String initial = '',
  SearchMemory? memory,
  required FutureOr<void> Function(SearchConversation conversation, SearchHit? hit) onOpen,
}) {
  final resolvedSpaces = spaces ?? [?space];
  final targets = _targetsFromSpaces(resolvedSpaces);
  return showSheet<void>(
    context,
    title: '搜索所有对话',
    wide: true,
    builder: (sheetContext) => SearchSheet(
      api: targets.firstOrNull?.api ?? space?.api,
      targets: targets,
      projects: projects,
      sessions: sessions,
      teams: teams,
      initial: initial,
      memory: memory,
      onOpen: (conversation, hit) {
        final result = onOpen(conversation, hit);
        if (result is Future<void>) {
          return result.then((_) {
            if (sheetContext.mounted) Navigator.of(sheetContext).pop();
          });
        }
        Navigator.of(sheetContext).pop();
        return null;
      },
    ),
  );
}

enum _Scope { text, files }

/// 搜尋的快取（照字、範圍與機器範圍，30 秒內不再問，最多保留最近 16 筆）：關掉再打開時先顯示上次的結果。
const _maxSearchCache = 16;
final _cache = <String, ({SearchResults results, List<String> failed, int at})>{};

int searchCacheCount() => _cache.length;

void clearSearchCache() => _cache.clear();

({SearchResults results, List<String> failed, int at})? _readSearchCache(String key) {
  final hit = _cache.remove(key);
  if (hit != null) _cache[key] = hit;
  return hit;
}

void _writeSearchCache(String key, ({SearchResults results, List<String> failed, int at}) entry) {
  _cache.remove(key);
  _cache[key] = entry;
  while (_cache.length > _maxSearchCache) {
    _cache.remove(_cache.keys.first);
  }
}

class SearchSheet extends StatefulWidget {
  const SearchSheet({
    super.key,
    this.api,
    this.targets,
    required this.projects,
    this.sessions = const [],
    this.teams = const [],
    required this.initial,
    required this.onOpen,
    this.memory,
    this.now,
  });

  final Api? api;
  final List<SearchTarget>? targets;
  final List<Project> projects;
  final List<Session> sessions;
  final List<TeamSummary> teams;
  final String initial;
  final FutureOr<void> Function(SearchConversation conversation, SearchHit? hit) onOpen;
  final SearchMemory? memory;

  /// 測試用：固定「現在」。
  final int? now;

  @override
  State<SearchSheet> createState() => _SearchSheetState();
}

typedef _NavEntry = ({String key, SearchConversation conversation, SearchHit? hit});

class _SearchSheetState extends State<SearchSheet> {
  late final TextEditingController _input;
  final _focus = FocusNode();
  late String _query;
  var _scope = _Scope.text;

  /// 機器篩選：null 表示「全部机器」，`'local'` 表示本機，否則為中轉伺服器群組 ID。
  String? _machine;

  /// 本機結果二級篩選：項目名與 CLI。
  String? _projectFilter;
  String? _agentFilter;

  Timer? _debounce;
  SearchResults? _results;
  List<String> _failedTargets = const [];
  var _fetching = false;
  String? _error;
  var _load = 0;

  /// 鍵盤 ↑/↓ 穿梭中的目前高亮列索引（-1 表示未鎖定特定結果列）。
  var _activeIdx = -1;
  final _rowKeys = <String, GlobalKey>{};

  /// 正在恢復某段歷史對話時的點選列鍵（該列原地顯示轉圈）。
  String? _openingKey;

  List<SearchTarget> get _targets =>
      widget.targets ?? [if (widget.api != null) (server: null, name: '本机', api: widget.api!)];

  List<SearchTarget> get _activeTargets {
    final all = _targets;
    final filter = _machine;
    if (filter == null) return all;
    if (filter == 'local') {
      return [
        for (final target in all)
          if (target.server == null) target,
      ];
    }
    return [
      for (final target in all)
        if (target.server == filter) target,
    ];
  }

  void _syncMemory() {
    final m = widget.memory;
    if (m == null) return;
    m.query = _input.text;
    m.files = _scope == _Scope.files;
    m.machine = _machine;
    m.project = _projectFilter;
    m.agent = _agentFilter;
  }

  @override
  void initState() {
    super.initState();
    final m = widget.memory;
    final restored = widget.initial.isEmpty && m != null && m.query.isNotEmpty;
    final initialText = restored ? m.query : widget.initial;
    _input = TextEditingController(text: initialText);
    if (restored) {
      // 重開時自動全選上次關鍵詞，打字立即替換、按 Enter 直接復用。
      _input.selection = TextSelection(baseOffset: 0, extentOffset: initialText.length);
    }
    _query = initialText.trim();
    if (m != null) {
      _scope = m.files ? _Scope.files : _Scope.text;
      _machine = m.machine;
      _projectFilter = m.project;
      _agentFilter = m.agent;
      if (_machine != null && _machine != 'local' && !_targets.any((t) => (t.server ?? 'local') == _machine)) {
        _machine = null;
      }
    }
    _focus.addListener(() {
      if (mounted) setState(() {});
    });
    // 停下來 160ms 才搜（打字時不一直送）。
    _input.addListener(() {
      _syncMemory();
      _debounce?.cancel();
      _debounce = Timer(const Duration(milliseconds: 160), () => _search(_input.text.trim()));
    });
    if (_query.isNotEmpty) unawaited(_fetch());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _search(String query) {
    if (query == _query) return;
    setState(() {
      _query = query;
      _activeIdx = -1;
    });
    _syncMemory();
    if (query.isNotEmpty) unawaited(_fetch());
  }

  void _pickMachine(String? machine) {
    if (_machine == machine) return;
    _debounce?.cancel();
    setState(() {
      _query = _input.text.trim();
      _machine = machine;
      _results = null;
      _failedTargets = const [];
      _activeIdx = -1;
      _rowKeys.clear();
    });
    _syncMemory();
    if (_query.isNotEmpty) unawaited(_fetch());
  }

  Future<void> _fetch() async {
    final query = _query;
    final scope = _scope;
    final targets = _activeTargets;
    if (targets.isEmpty) return;
    final scopeKey = [for (final t in targets) '${t.api.address}${t.api.base}'].join('|');
    final key = '${scope.name}\n${_machine ?? 'all'}\n$scopeKey\n$query';
    final cached = _readSearchCache(key);
    final now = DateTime.now().millisecondsSinceEpoch;
    if (cached != null) {
      setState(() {
        _results = cached.results;
        _failedTargets = cached.failed;
      });
    }
    if (cached != null && now - cached.at < 30000) return;
    final load = ++_load;
    setState(() {
      _fetching = true;
      _error = null;
    });
    try {
      final path = '/search?q=${Uri.encodeComponent(query)}&scope=${scope.name}';
      final settled = await Future.wait([
        for (final target in targets)
          target.api
              .get<Map<String, dynamic>>(path, wait: const Duration(seconds: 60))
              .then<(SearchResults?, ApiError?)>(
                (json) => (
                  searchResults(json, server: target.server, serverName: target.server == null ? null : target.name),
                  null,
                ),
              )
              .catchError((Object err) => (null, err is ApiError ? err : ApiError(err.toString(), 0))),
      ]);
      final conversations = <SearchConversation>[];
      final failedNames = <String>[];
      var indexed = 0;
      var truncated = false;
      var succeeded = 0;
      ApiError? firstError;
      for (final (i, entry) in settled.indexed) {
        final (part, err) = entry;
        if (part != null) {
          succeeded += 1;
          conversations.addAll(part.conversations);
          indexed += part.indexed;
          if (part.truncated) truncated = true;
        } else if (err != null) {
          firstError ??= err;
          failedNames.add(targets[i].name);
        }
      }
      if (succeeded == 0 && firstError != null) {
        if (mounted && load == _load) setState(() => _error = firstError!.message);
        return;
      }
      conversations.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      final results = (conversations: conversations, truncated: truncated, indexed: indexed);
      _writeSearchCache(key, (results: results, failed: failedNames, at: DateTime.now().millisecondsSinceEpoch));
      if (!mounted || load != _load) return;
      // 換了字或範圍之後還在畫面上的是上一次的結果（不閃一下空白）。
      setState(() {
        _results = results;
        _failedTargets = failedNames;
        _activeIdx = -1;
        _rowKeys.clear();
      });
    } finally {
      if (mounted && load == _load) setState(() => _fetching = false);
    }
  }

  String _projectName(SearchConversation conversation) {
    final name = widget.projects.where((project) => project.id == conversation.projectId).firstOrNull?.name;
    if ((name ?? '').isNotEmpty) return name!;
    final base = basename(conversation.cwd);
    return base.isNotEmpty ? base : conversation.cwd;
  }

  String _convKey(SearchConversation c) => '${c.server ?? 'local'}:${c.agent}:${c.agentSessionId}';

  Future<void> _openItem(String key, SearchConversation conversation, SearchHit? hit) async {
    if (_openingKey != null) return;
    final result = widget.onOpen(conversation, hit);
    if (result is Future<void>) {
      setState(() => _openingKey = key);
      try {
        await result;
      } catch (err) {
        if (mounted) setState(() => _error = '打开对话失败：$err');
      } finally {
        if (mounted) setState(() => _openingKey = null);
      }
    }
  }

  void _stepActive(int delta, List<_NavEntry> nav) {
    if (nav.isEmpty) return;
    final next = _activeIdx < 0 ? (delta > 0 ? 0 : nav.length - 1) : (_activeIdx + delta).clamp(0, nav.length - 1);
    setState(() => _activeIdx = next);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _rowKeys[nav[next].key]?.currentContext;
      if (ctx != null) {
        unawaited(
          Scrollable.ensureVisible(
            ctx,
            alignmentPolicy: delta < 0
                ? ScrollPositionAlignmentPolicy.keepVisibleAtStart
                : ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
          ),
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final mobile = UiScale.mobileOf(context);
    final bottom = mobile ? MediaQuery.paddingOf(context).bottom : 0.0;
    // 網頁端固定的 CSS 像素（電腦上乘 desktopPx）。
    final k = cssPx(context);
    final focused = _focus.hasFocus;
    final files = _scope == _Scope.files;
    final data = _query.isEmpty ? null : _results;
    final note = TapText.sans(12.0714, height: 18.7107, color: c.mutedFg);
    Widget message(String text, {bool error = false, bool spin = false}) => Padding(
      padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: 2 * k),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        spacing: 6 * k,
        children: [
          if (spin) Spinner(size: 14, color: c.mutedFg),
          Expanded(
            child: Text(text, style: note.copyWith(color: error ? c.destructive : null)),
          ),
        ],
      ),
    );

    // 從結果萃取項目與 CLI 篩選選項。
    final allConversations = data?.conversations ?? const <SearchConversation>[];
    final availableProjects = <String>[];
    final availableAgents = <String>[];
    for (final conv in allConversations) {
      final proj = _projectName(conv);
      if (proj.isNotEmpty && !availableProjects.contains(proj)) availableProjects.add(proj);
      if (conv.agent.isNotEmpty && !availableAgents.contains(conv.agent)) availableAgents.add(conv.agent);
    }
    final activeProject = _projectFilter != null && availableProjects.contains(_projectFilter) ? _projectFilter : null;
    final activeAgent = _agentFilter != null && availableAgents.contains(_agentFilter) ? _agentFilter : null;
    final filteredConversations = [
      for (final conv in allConversations)
        if ((activeProject == null || _projectName(conv) == activeProject) &&
            (activeAgent == null || conv.agent == activeAgent))
          conv,
    ];

    final nav = <_NavEntry>[];
    for (final conv in filteredConversations) {
      final ck = _convKey(conv);
      nav.add((key: 'c:$ck', conversation: conv, hit: null));
      for (final (hi, hit) in conv.hits.indexed) {
        nav.add((key: 'h:$ck:$hi', conversation: conv, hit: hit));
      }
    }
    final activeKey = _activeIdx >= 0 && _activeIdx < nav.length ? nav[_activeIdx].key : null;

    final Widget body;
    if (_query.isEmpty) {
      body = message(
        files ? '找出改过某个文件的那几轮：输入文件名或路径的一部分。' : '搜索 ${cliNames(' 与 ')} 所有对话里的提问和回复，包括已经结束的、不是在 Tap-Code 开的。',
      );
    } else if (_error != null && data == null) {
      body = message('搜索失败：$_error', error: true);
    } else if (data == null) {
      body = message('正在搜索…第一次要先整理所有对话，可能要十几秒', spin: true);
    } else if (data.conversations.isEmpty) {
      body = message('在 ${data.indexed} 段对话里没有找到「$_query」');
    } else if (filteredConversations.isEmpty) {
      body = message('当前筛选条件下没有匹配的对话，可切换或清除项目／CLI 筛选。');
    } else {
      final now = widget.now ?? DateTime.now().millisecondsSinceEpoch;
      final teamIndex = teamSessionIndex(widget.sessions, widget.teams);
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_failedTargets.isNotEmpty)
            Container(
              margin: EdgeInsets.only(bottom: 8 * k),
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
              decoration: BoxDecoration(
                color: mix(c.warning, 0.12, c.surface),
                border: Border.all(color: mix(c.warning, 0.4, c.border), width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Row(
                spacing: 6 * k,
                children: [
                  TapIconView(TapIcon.triangleAlert, size: 14 * k, color: c.warning),
                  Expanded(
                    child: Text(
                      '部分服务器未响应（${_failedTargets.join('、')}），以下为其余服务器的搜索结果。',
                      style: TapText.sans(11.1429, height: 16.5, color: c.fg2),
                    ),
                  ),
                ],
              ),
            ),
          if (_error != null) message(_error!, error: true),
          for (final (index, conversation) in filteredConversations.indexed) ...[
            () {
              final ck = _convKey(conversation);
              final convNavKey = 'c:$ck';
              return Container(
                margin: EdgeInsets.only(top: index > 0 ? 6 : 0),
                padding: const EdgeInsets.only(bottom: 6),
                decoration: BoxDecoration(
                  border: index == filteredConversations.length - 1
                      ? null
                      : Border(bottom: BorderSide(color: c.border)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _ConversationRow(
                      key: _rowKeys.putIfAbsent(convNavKey, GlobalKey.new),
                      conversation: conversation,
                      active: activeKey == convNavKey,
                      loading: _openingKey == convNavKey,
                      teamLabel: teamInfoForRecord(
                        tapSessionId: conversation.tapSessionId,
                        agentSessionId: conversation.agentSessionId,
                        agent: conversation.agent,
                        teamId: conversation.teamId,
                        teamName: conversation.teamName,
                        memberName: conversation.memberName,
                        server: conversation.server,
                        sessions: widget.sessions,
                        teams: widget.teams,
                        index: teamIndex,
                      )?.label,
                      detail:
                          '${(conversation.server != null && (conversation.serverName ?? '').isNotEmpty) ? '[${conversation.serverName} · ${_projectName(conversation)}]' : _projectName(conversation)} · ${relativeTime(conversation.updatedAt, now)}${conversation.total > conversation.hits.length ? ' · ${conversation.total} 处' : ''}',
                      onTap: () => unawaited(_openItem(convNavKey, conversation, null)),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(left: 23),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final (hi, hit) in conversation.hits.indexed) ...[
                            () {
                              final hitKey = 'h:$ck:$hi';
                              return _HitRow(
                                key: _rowKeys.putIfAbsent(hitKey, GlobalKey.new),
                                hit: hit,
                                active: activeKey == hitKey,
                                loading: _openingKey == hitKey,
                                onTap: () => unawaited(_openItem(hitKey, conversation, hit)),
                              );
                            }(),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              );
            }(),
          ],
          if (data.truncated) message('只列出最近的 60 段对话'),
        ],
      );
    }
    // 電腦上是置中的對話框：高照內容（還沒有結果時 296），結果多了才長高到視窗高 − 48；手機是撐滿的一頁。
    return Column(
      mainAxisSize: mobile ? MainAxisSize.max : MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 上面：搜尋欄與範圍（`.search-head`：上面留 4，聚焦的光暈才不會被切掉；底下隔 12）。
        Padding(
          padding: EdgeInsets.fromLTRB(20 * k, 4 * k, 20 * k, 12 * k),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 10 * k,
            children: [
              // `.search-field`：支援 ↑/↓/Enter 鍵盤穿梭結果列。
              Semantics(
                label: '搜索所有对话',
                textField: true,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _focus.requestFocus,
                  child: AnimatedContainer(
                    duration: TapMotion.fast,
                    height: 40 * k,
                    padding: EdgeInsets.symmetric(horizontal: 12 * k),
                    decoration: BoxDecoration(
                      color: c.panelBg,
                      border: Border.all(color: focused ? c.brand : c.border, width: k),
                      borderRadius: BorderRadius.circular(TapSizes.radiusMd * 11 / 10 * k),
                      boxShadow: [if (focused) BoxShadow(color: c.brand.withValues(alpha: 0.14), spreadRadius: 3 * k)],
                    ),
                    child: Row(
                      spacing: 8 * k,
                      children: [
                        TapIconView(TapIcon.search, size: 16 * k, color: c.mutedFg),
                        Expanded(
                          child: CallbackShortcuts(
                            bindings: {
                              const SingleActivator(LogicalKeyboardKey.arrowDown): () => _stepActive(1, nav),
                              const SingleActivator(LogicalKeyboardKey.arrowUp): () => _stepActive(-1, nav),
                            },
                            child: CupertinoTextField(
                              cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                              controller: _input,
                              focusNode: _focus,
                              autofocus: true,
                              decoration: null,
                              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
                              style: TapText.sans(13, height: 19.5, color: c.fg),
                              placeholder: files ? '文件名或路径，例如 styles.css' : '提问或回复里的字',
                              placeholderStyle: TapText.sans(13, height: 19.5, color: c.mutedFg),
                              cursorColor: c.brand,
                              autocorrect: false,
                              enableSuggestions: platformEnableSuggestions(),
                              textInputAction: TextInputAction.search,
                              inputFormatters: [LengthLimitingTextInputFormatter(200)],
                              onSubmitted: (text) {
                                final trimmed = text.trim();
                                if (trimmed == _query && _activeIdx >= 0 && _activeIdx < nav.length) {
                                  final item = nav[_activeIdx];
                                  unawaited(_openItem(item.key, item.conversation, item.hit));
                                  return;
                                }
                                _debounce?.cancel();
                                _search(trimmed);
                              },
                            ),
                          ),
                        ),
                        if (_fetching) Spinner(size: 15, color: c.mutedFg),
                      ],
                    ),
                  ),
                ),
              ),
              Semantics(
                label: '搜索范围',
                explicitChildNodes: true,
                child: Row(
                  spacing: 6 * k,
                  children: [
                    for (final (scope, label) in [(_Scope.text, '提问与回复'), (_Scope.files, '改过的文件')])
                      _ScopeChip(
                        label: label,
                        selected: _scope == scope,
                        onTap: () {
                          if (_scope == scope) return;
                          _debounce?.cancel();
                          setState(() {
                            _query = _input.text.trim();
                            _scope = scope;
                            _results = null;
                            _failedTargets = const [];
                            _activeIdx = -1;
                            _rowKeys.clear();
                          });
                          _syncMemory();
                          if (_query.isNotEmpty) unawaited(_fetch());
                        },
                      ),
                  ],
                ),
              ),
              if (_targets.length > 1)
                Semantics(
                  label: '机器范围',
                  explicitChildNodes: true,
                  child: Wrap(
                    spacing: 6 * k,
                    runSpacing: 6 * k,
                    children: [
                      _ScopeChip(label: '全部机器', selected: _machine == null, onTap: () => _pickMachine(null)),
                      for (final target in _targets)
                        _ScopeChip(
                          label: target.name,
                          selected: _machine == (target.server ?? 'local'),
                          onTap: () => _pickMachine(target.server ?? 'local'),
                        ),
                    ],
                  ),
                ),
              if (availableProjects.length > 1 ||
                  availableAgents.length > 1 ||
                  activeProject != null ||
                  activeAgent != null)
                Semantics(
                  label: '结果筛选',
                  explicitChildNodes: true,
                  child: Wrap(
                    spacing: 6 * k,
                    runSpacing: 6 * k,
                    children: [
                      if (availableProjects.length > 1 || activeProject != null) ...[
                        _ScopeChip(
                          label: '全部项目',
                          selected: activeProject == null,
                          onTap: () {
                            setState(() {
                              _projectFilter = null;
                              _activeIdx = -1;
                            });
                            _syncMemory();
                          },
                        ),
                        for (final proj in availableProjects)
                          _ScopeChip(
                            label: proj,
                            selected: activeProject == proj,
                            onTap: () {
                              setState(() {
                                _projectFilter = activeProject == proj ? null : proj;
                                _activeIdx = -1;
                              });
                              _syncMemory();
                            },
                          ),
                      ],
                      if (availableAgents.length > 1 || activeAgent != null)
                        for (final agent in availableAgents)
                          _ScopeChip(
                            label: agentNameOf(agent),
                            selected: activeAgent == agent,
                            onTap: () {
                              setState(() {
                                _agentFilter = activeAgent == agent ? null : agent;
                                _activeIdx = -1;
                              });
                              _syncMemory();
                            },
                          ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        Flexible(
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(20 * k, 0, 20 * k, 20 * k + bottom),
            child: Semantics(
              liveRegion: true,
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: 120 * k),
                // `.search-body` 只給最小高度：說明（還沒打字、正在搜索、沒有找到、搜索失败）照文流排在最上面，不在
                // 120 高的區塊裡上下置中（以前置中，手機低 34、電腦低 43）。
                child: Align(
                  alignment: AlignmentDirectional.topStart,
                  child: DefaultTextStyle.merge(
                    style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
                    child: body,
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 範圍（`.search-scopes button`）：28 高、左右 11 的膠囊；選中的是品牌色的框、淡品牌底、品牌色 500 的字。
class _ScopeChip extends StatelessWidget {
  const _ScopeChip({required this.label, required this.selected, required this.onTap});

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return FocusTap(
      onTap: onTap,
      radius: TapSizes.radiusPill,
      unit: cssPx(context),
      child: Semantics(
        container: true,
        inMutuallyExclusiveGroup: true,
        checked: selected,
        label: label,
        onTap: onTap,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: AnimatedContainer(
            duration: TapMotion.fast,
            height: 28 * cssPx(context),
            padding: EdgeInsets.symmetric(horizontal: 11 * cssPx(context)),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: selected ? c.brandSoft : null,
              border: Border.all(color: selected ? c.brand : c.border, width: cssPx(context)),
              borderRadius: BorderRadius.circular(TapSizes.radiusPill),
            ),
            child: Text(
              label,
              style: TapText.sans(
                11.6071,
                height: 17.4107,
                weight: selected ? FontWeight.w500 : FontWeight.w400,
                color: selected ? c.brand : c.fg2,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 一段對話那一列（`.search-conversation`）：CLI 圖示、標題（14×縮放、600），底下「項目 · 多久以前 · N 处」。
class _ConversationRow extends StatefulWidget {
  const _ConversationRow({
    super.key,
    required this.conversation,
    this.teamLabel,
    required this.detail,
    required this.onTap,
    this.active = false,
    this.loading = false,
  });

  final SearchConversation conversation;
  final String? teamLabel;
  final String detail;
  final VoidCallback onTap;
  final bool active;
  final bool loading;

  @override
  State<_ConversationRow> createState() => _ConversationRowState();
}

class _ConversationRowState extends State<_ConversationRow> {
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final title = (widget.conversation.title ?? '').isNotEmpty ? widget.conversation.title! : '未命名对话';
    final teamLabel = widget.teamLabel;
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * 9 / 8,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        selected: widget.active,
        label: title,
        hint: [if (teamLabel != null) '团队 $teamLabel', widget.detail].join(' · '),
        onTap: widget.onTap,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _down = true),
          onTapUp: (_) => setState(() => _down = false),
          onTapCancel: () => setState(() => _down = false),
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: TapMotion.fast,
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: _down || widget.active ? c.muted : c.muted.withValues(alpha: 0),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * 9 / 8),
            ),
            // 兩欄的格線：圖示對齊標題那一行，底下一行從標題的左緣開始。
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  spacing: 8,
                  children: [
                    AgentIcon(widget.conversation.agent, size: 15),
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(13, height: 19.5, weight: FontWeight.w600, color: c.fg),
                      ),
                    ),
                    if (widget.loading) Spinner(size: 13 * k, color: c.brand),
                  ],
                ),
                if (teamLabel != null)
                  Padding(
                    padding: EdgeInsets.only(left: 23, top: 2 * k, bottom: 2 * k),
                    child: Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: Container(
                        padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1 * k),
                        decoration: BoxDecoration(
                          color: c.brandSoft,
                          borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5 * k),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 4 * k,
                          children: [
                            TapIconView(TapIcon.messagesSquare, size: 11 * k, color: c.brand),
                            Flexible(
                              child: Text(
                                teamLabel,
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.ellipsis,
                                style: TapText.sans(10.6786, height: 16.0179, color: c.brand),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.only(left: 23),
                  child: Text(widget.detail, style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 一處（`.search-hits button`）：左邊種類的小標（提问是品牌色、改动是綠的），右邊那一段字（符合的字用淡黃標出）；改動另外
/// 寫是在哪一輪。
class _HitRow extends StatefulWidget {
  const _HitRow({super.key, required this.hit, required this.onTap, this.active = false, this.loading = false});

  final SearchHit hit;
  final VoidCallback onTap;
  final bool active;
  final bool loading;

  @override
  State<_HitRow> createState() => _HitRowState();
}

class _HitRowState extends State<_HitRow> {
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    // 網頁端寫死的 CSS 像素（留白、間隔、圓角、小標的外距）在電腦上乘 cssPx：以前照觸控的數，電腦上每一處高 1.2。
    final k = cssPx(context);
    final hit = widget.hit;
    final (foreground, background) = switch (hit.kind) {
      'prompt' => (c.brand, c.brandSoft),
      'edit' => (c.success, mix(c.success, 0.12, const Color(0x00000000))),
      _ => (c.mutedFg, c.muted),
    };
    final cleaned = hit.kind == 'reply'
        ? stripSearchMarkdown(hit.snippet, hit.start, hit.length)
        : (text: hit.snippet, start: hit.start, length: hit.length);
    final chars = cleaned.text.runes.toList();
    String part(int from, int to) =>
        String.fromCharCodes(chars.sublist(from.clamp(0, chars.length), to.clamp(0, chars.length)));
    final text = TapText.sans(12.0714, height: 18.1071, color: c.fg2);
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * cssPx(context),
      unit: cssPx(context),
      child: Semantics(
        container: true,
        button: true,
        selected: widget.active,
        label: '${_kindLabel[hit.kind] ?? hit.kind} ${cleaned.text}',
        onTap: widget.onTap,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _down = true),
          onTapUp: (_) => setState(() => _down = false),
          onTapCancel: () => setState(() => _down = false),
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: TapMotion.fast,
            padding: EdgeInsets.symmetric(vertical: 6 * k, horizontal: 8 * k),
            decoration: BoxDecoration(
              color: _down || widget.active ? c.muted : c.muted.withValues(alpha: 0),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 8 * k,
              children: [
                Container(
                  margin: EdgeInsets.only(top: 1 * k),
                  padding: EdgeInsets.symmetric(vertical: 1 * k, horizontal: 6 * k),
                  decoration: BoxDecoration(
                    color: background,
                    borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5 * k),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 3 * k,
                    children: [
                      TapIconView(_kindIcon[hit.kind] ?? TapIcon.messageSquare, size: 12, stroke: 2, color: foreground),
                      Text(
                        _kindLabel[hit.kind] ?? hit.kind,
                        style: TapText.sans(10.6786, height: 16.0179, color: foreground),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 2 * k,
                    children: [
                      Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(text: part(0, cleaned.start)),
                            // 符合的字（`mark`）：柔和暖品牌柔底配高對比文字，深淺 Claude 主題下均易讀、不發泥黃。
                            if (cleaned.length > 0)
                              WidgetSpan(
                                alignment: PlaceholderAlignment.baseline,
                                baseline: TextBaseline.alphabetic,
                                child: Container(
                                  padding: EdgeInsets.symmetric(horizontal: 2 * k),
                                  decoration: BoxDecoration(
                                    color: mix(c.brand, dark ? 0.26 : 0.16, const Color(0x00000000)),
                                    borderRadius: BorderRadius.circular(3 * k),
                                  ),
                                  child: Text(
                                    part(cleaned.start, cleaned.start + cleaned.length),
                                    style: text.copyWith(color: c.fg, fontWeight: tapWeight(FontWeight.w600)),
                                  ),
                                ),
                              ),
                            TextSpan(text: part(cleaned.start + cleaned.length, chars.length)),
                          ],
                        ),
                        style: text,
                      ),
                      if (hit.kind == 'edit' && (hit.prompt ?? '').isNotEmpty)
                        Text('在「${hit.prompt}」这一轮', style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                    ],
                  ),
                ),
                if (widget.loading)
                  Padding(
                    padding: EdgeInsets.only(top: 2 * k),
                    child: Spinner(size: 13 * k, color: c.brand),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
