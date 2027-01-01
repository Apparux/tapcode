// 會話裡做出來的檔案與檔名搜尋。對應 web/src/files.ts：交付證據（turn_result.dart）用到的 summaryPath，對話裡的圖用到的
// fileKind、writtenImages，輸入卡的 @ 引用用到的 searchFiles，右側欄「文件」用到的 sessionFiles、buildTree。
import 'paths.dart' show fileNameOf, isAbsolutePath, joinPath, lastSeparatorIndex;
import 'stable_sort.dart';
import 'transcript.dart';

/// 連上的其他伺服器給的連結（`/api/v1/…`，例如預覽網址）換成經本機轉過去的（`/api/v1/servers/<那台>/api/…`，網頁端
/// serverRoute.ts 的 relayPath）；直接連的、不是 /api/v1/ 開頭的照原樣。
String relayPath(String path, String? relay) {
  if (relay == null || !path.startsWith('/api/v1/')) return path;
  return '/api/v1/servers/${Uri.encodeComponent(relay)}/api/${path.substring('/api/v1/'.length)}';
}

/// 工具摘要裡的路徑；Codex 的改名寫成「舊 → 新」，取新的那個。
String summaryPath(String summary) {
  final path = summary.trim();
  final arrow = path.lastIndexOf(' → ');
  return arrow < 0 ? path : path.substring(arrow + 3).trim();
}

enum FileKind { image, html, pdf, markdown, text, code, other }

final _kinds = <(RegExp, FileKind)>[
  (RegExp(r'\.(?:png|apng|jpe?g|gif|webp|svg|avif|bmp|ico)$', caseSensitive: false), FileKind.image),
  (RegExp(r'\.(?:html?|xhtml)$', caseSensitive: false), FileKind.html),
  (RegExp(r'\.pdf$', caseSensitive: false), FileKind.pdf),
  (RegExp(r'\.(?:md|markdown|mdx)$', caseSensitive: false), FileKind.markdown),
  (RegExp(r'\.(?:txt|text|log|csv|tsv|rst|adoc|org)$', caseSensitive: false), FileKind.text),
  (
    RegExp(
      r'\.(?:[cm]?[jt]sx?|jsonc?|json5|rs|go|py|rb|php|java|kts?|scala|swift|c|h|cc|cpp|hpp|cs|css|scss|sass|less|vue|'
      r'svelte|astro|sh|bash|zsh|fish|toml|ya?ml|xml|sql|graphql|proto|lua|dart|exs?|zig|nim|ipynb)$',
      caseSensitive: false,
    ),
    FileKind.code,
  ),
];

/// 照副檔名分類（網頁端 fileKind）。
FileKind fileKind(String path) {
  for (final (pattern, kind) in _kinds) {
    if (pattern.hasMatch(path)) return kind;
  }
  return FileKind.other;
}

/// 寫入或修改的圖片檔（SVG、PNG…）：對話裡跟截圖一樣顯示縮圖。[tool] 是寫入它的那一步，[uuid]、[cwd] 是那一行
/// 紀錄（相對路徑照 CLI 當時的工作目錄找）。
typedef WrittenImage = ({String tool, String file, String? uuid, String? cwd});

/// 幾個步驟裡成功寫入或修改的圖片檔；同一個檔改了好幾次只留最後一次（位置跟著最後一次）。
List<WrittenImage> writtenImages(Iterable<Step> steps) {
  final found = <String, WrittenImage>{};
  for (final step in steps) {
    if (step is! ToolStep || !editTools.contains(step.name) || step.result?.ok != true) continue;
    final file = summaryPath(step.summary);
    if (file.isEmpty || fileKind(file) != FileKind.image) continue;
    found.remove(file);
    found[file] = (tool: step.id, file: file, uuid: step.uuid, cwd: step.cwd);
  }
  return found.values.toList();
}

/// 檔名搜尋的一筆結果：[marks] 是命中的字元範圍（在整條路徑裡的位置，[開始, 結束)），給畫面加底色。
typedef FileMatch = ({String path, double score, List<(int, int)> marks});

/// 字元依序出現（不必相連）時的位置；找不到或太分散時是 null。
List<int>? _subsequence(String text, String term, int from) {
  final hits = <int>[];
  var at = from;
  for (final rune in term.runes) {
    final found = text.indexOf(String.fromCharCode(rune), at);
    if (found < 0) return null;
    hits.add(found);
    at = found + 1;
  }
  return hits.last - hits.first < term.length * 4 ? hits : null;
}

final _blank = RegExp(r'\s+');

/// 依檔名搜尋（空白分開的每個詞都要符合）：檔名裡相連命中最優先，其次是路徑裡相連命中，再其次是字元依序出現（例如
/// `chpnl` 找到 ChangesPanel）；同分時路徑短的在前，再同分照自然順序（[naturalCompare]）。網頁端 files.ts 的 searchFiles。
List<FileMatch> searchFiles(Iterable<String> paths, String query, [int limit = 100]) {
  final terms = query.trim().toLowerCase().split(_blank).where((term) => term.isNotEmpty).toList();
  if (terms.isEmpty) return [];
  final found = <FileMatch>[];
  for (final path in paths) {
    final lower = path.toLowerCase();
    final name = lastSeparatorIndex(lower) + 1;
    double score = 0;
    final marks = <(int, int)>[];
    for (final term in terms) {
      final inName = lower.indexOf(term, name);
      if (inName >= 0) {
        score += 100 + (inName == name ? 60 : 0) + (lower.length - name == term.length ? 40 : 0);
        marks.add((inName, inName + term.length));
        continue;
      }
      final inPath = lower.indexOf(term);
      if (inPath >= 0) {
        score += 40 + (inPath == 0 || lower[inPath - 1] == '/' || lower[inPath - 1] == r'\' ? 15 : 0);
        marks.add((inPath, inPath + term.length));
        continue;
      }
      final hits = _subsequence(lower, term, name) ?? _subsequence(lower, term, 0);
      if (hits == null) {
        score = -1;
        break;
      }
      score += hits.first >= name ? 20 : 8;
      for (final hit in hits) {
        marks.add((hit, hit + 1));
      }
    }
    if (score < 0) continue;
    found.add((path: path, score: score - path.length / 100, marks: marks));
  }
  found.sortStable((a, b) {
    final order = b.score.compareTo(a.score);
    return order != 0 ? order : naturalCompare(a.path, b.path);
  });
  return found.length > limit ? found.sublist(0, limit) : found;
}

/// ASCII 標點與符號的先後（照 Unicode 排序規則 CLDR root 的順序）：都排在數字、字母前面。
const _punctuation = ' _-,;:!?.\'"()[]{}@*/\\&#%`^+<=>|~\$';

/// 一個字（UTF-16）排序時屬於哪一類、類裡的先後：空白與標點、數字、拉丁字母（不分大小寫）、其他（中文…）。
(int, int) _rankOf(int unit) {
  final punct = _punctuation.indexOf(String.fromCharCode(unit));
  if (punct >= 0) return (0, punct);
  if (_digit(unit)) return (1, unit);
  if ((unit >= 0x41 && unit <= 0x5a) || (unit >= 0x61 && unit <= 0x7a)) return (2, unit | 0x20);
  return (3, unit);
}

bool _digit(int unit) => unit >= 0x30 && unit <= 0x39;

/// 數字串去掉前面的 0（全是 0 時留一個）。
String _digits(String text) {
  var start = 0;
  while (start < text.length - 1 && text.codeUnitAt(start) == 0x30) {
    start++;
  }
  return text.substring(start);
}

/// 自然順序（網頁端的 `Intl.Collator('zh', { numeric: true, sensitivity: 'base' })`）：不分大小寫、連續的數字照數值比
/// （`file2` 在 `file10` 前面），標點在數字前、數字在字母前。中文照字碼排（網頁端照拼音），只在搜尋同分時才用得到。
int naturalCompare(String a, String b) {
  var i = 0;
  var j = 0;
  while (i < a.length && j < b.length) {
    final x = a.codeUnitAt(i);
    final y = b.codeUnitAt(j);
    if (_digit(x) && _digit(y)) {
      // 連續的數字照數值比：位數多的大，位數一樣時逐位比。
      var endA = i;
      while (endA < a.length && _digit(a.codeUnitAt(endA))) {
        endA++;
      }
      var endB = j;
      while (endB < b.length && _digit(b.codeUnitAt(endB))) {
        endB++;
      }
      final numA = _digits(a.substring(i, endA));
      final numB = _digits(b.substring(j, endB));
      if (numA.length != numB.length) return numA.length - numB.length;
      final order = numA.compareTo(numB);
      if (order != 0) return order;
      i = endA;
      j = endB;
      continue;
    }
    final (classA, keyA) = _rankOf(x);
    final (classB, keyB) = _rankOf(y);
    if (classA != classB) return classA - classB;
    if (keyA != keyB) return keyA - keyB;
    i++;
    j++;
  }
  return (a.length - i) - (b.length - j);
}

// ── 右側欄「文件」（web/src/files.ts 的 sessionFiles、buildTree） ──

/// 適合當成品看的檔案：圖片、網頁、PDF、Markdown（計畫文件也是 Markdown）。程式碼留給「改动」。
bool isArtifact(String path) =>
    const {FileKind.image, FileKind.html, FileKind.pdf, FileKind.markdown}.contains(fileKind(path));

/// 這段對話做出來的一個檔案：路徑、完整路徑（工具呼叫時的工作目錄加上相對路徑，打開時用它，不必再找檔案在哪）、種類、
/// 最後一次寫入的時間。
typedef SessionFile = ({String path, String? full, FileKind kind, int? at});

/// 計畫模式交出的計畫（ExitPlanMode）。
typedef SessionPlan = ({String key, int? at, String title, String text});

/// 這段對話建立或修改、適合當成品看的檔案（新的在前），與計畫模式交出的計畫（新的在前）。
typedef SessionFiles = ({List<SessionFile> made, List<SessionPlan> plans});

final _heading = RegExp(r'^#{1,6}\s+\S');
final _headingMark = RegExp(r'^#{1,6}\s+');

/// 計畫的標題：第一個 Markdown 標題，沒有就用第一行。
String planTitle(String text) {
  final lines = [for (final line in text.split('\n')) line.trim()];
  final heading = lines.where(_heading.hasMatch).firstOrNull;
  final title = (heading ?? lines.where((line) => line.isNotEmpty).firstOrNull ?? '').replaceFirst(_headingMark, '');
  return title.length > 60 ? '${title.substring(0, 60)}…' : title;
}

final _trailingSlashes = RegExp(r'/+$');

/// 這段對話的檔案與計畫（網頁端 sessionFiles）。
SessionFiles sessionFiles(Timeline timeline) {
  final made = <String, SessionFile>{};
  final plans = <SessionPlan>[];
  for (final item in timeline.items) {
    if (item is PlanItem && item.text.trim().isNotEmpty) {
      plans.add((key: item.key, at: item.at, title: planTitle(item.text), text: item.text));
    }
    if (item is! StepsItem) continue;
    for (final step in item.steps) {
      if (step is! ToolStep || step.result?.ok != true) continue;
      final path = summaryPath(step.summary);
      if (path.isEmpty) continue;
      if (!editTools.contains(step.name) || !isArtifact(path)) continue;
      final cwd = step.cwd;
      final full = cwd != null && cwd.isNotEmpty && !isAbsolutePath(path) && !path.startsWith('~')
          ? joinPath(cwd.replaceFirst(_trailingSlashes, ''), path)
          : null;
      // 同一個檔案只留一列，位置跟著最後一次。
      made.remove(path);
      made[path] = (path: path, full: full, kind: fileKind(path), at: step.result!.at ?? step.at);
    }
  }
  return (made: made.values.toList().reversed.toList(), plans: plans.reversed.toList());
}

/// 檔案樹的一層：顯示的名稱（只有一個子目錄的目錄會併成「a/b」）、路徑、子目錄、這一層的檔案（完整路徑）、底下（含子目錄）
/// 一共幾個檔案。
class TreeDir {
  TreeDir({required this.name, required this.path, List<TreeDir>? dirs, List<String>? files, this.size = 0})
    : dirs = dirs ?? [],
      files = files ?? [];

  final String name;
  final String path;
  List<TreeDir> dirs;
  final List<String> files;
  int size;
}

String baseName(String path) => fileNameOf(path);

/// 專案檔案清單排成樹：目錄在前，名稱依自然順序；只有一個子目錄、沒有檔案的目錄併在一起。
TreeDir buildTree(List<String> paths) {
  final root = TreeDir(name: '', path: '');
  final dirs = <String, TreeDir>{'': root};
  for (final path in paths) {
    var dir = root;
    var prefix = '';
    var start = 0;
    root.size++;
    for (var slash = path.indexOf('/'); slash >= 0; slash = path.indexOf('/', start)) {
      final name = path.substring(start, slash);
      prefix = prefix.isEmpty ? name : '$prefix/$name';
      var next = dirs[prefix];
      if (next == null) {
        next = TreeDir(name: name, path: prefix);
        dir.dirs.add(next);
        dirs[prefix] = next;
      }
      next.size++;
      dir = next;
      start = slash + 1;
    }
    dir.files.add(path);
  }
  TreeDir tidy(TreeDir dir) {
    dir.dirs = [
      for (final child in dir.dirs)
        () {
          var merged = child;
          while (merged.dirs.length == 1 && merged.files.isEmpty) {
            final only = merged.dirs[0];
            merged = TreeDir(
              name: '${merged.name}/${only.name}',
              path: only.path,
              dirs: only.dirs,
              files: only.files,
              size: only.size,
            );
          }
          return tidy(merged);
        }(),
    ];
    dir.dirs.sort((a, b) => naturalCompare(a.name, b.name));
    dir.files.sort((a, b) => naturalCompare(baseName(a), baseName(b)));
    return dir;
  }

  return tidy(root);
}

final _newFileControl = RegExp(r'[\u0000-\u001f\u007f]');

/// 正規化「文件」分頁新建檔案輸入的相對路徑（反斜線轉正斜線、去除開頭 `./`）。
String normalizeNewFilePath(String raw) {
  var text = raw.trim().replaceAll('\\', '/');
  while (text.startsWith('./')) {
    text = text.substring(2);
  }
  return text;
}

/// 校驗「文件」分頁新建檔案的相對路徑；合規時傳回 null。
String? validateNewFilePath(String raw) {
  if (_newFileControl.hasMatch(raw)) return '文件路径不能包含控制字符';
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '请输入文件路径';
  if (trimmed.startsWith('/') || trimmed.startsWith('~/') || isAbsolutePath(trimmed) || trimmed.contains(':')) {
    return '请填写项目内的相对路径';
  }
  final normalized = normalizeNewFilePath(raw);
  if (normalized.isEmpty) return '请输入文件路径';
  if (normalized.endsWith('/')) return '文件路径不能以 / 结尾';
  if (normalized.length > 1024) return '文件路径过长';
  for (final seg in normalized.split('/')) {
    if (seg.isEmpty || seg == '.' || seg == '..') {
      return '文件路径不能包含空路径段、. 或 ..';
    }
    if (seg.toLowerCase() == '.git') {
      return '不能在 .git 目录内新建文件';
    }
  }
  return null;
}
