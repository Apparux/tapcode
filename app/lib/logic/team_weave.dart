// 〈織〉：把團隊的工作紀錄排成一塊布（純邏輯，不碰畫面）。
//
// 多位成員一起開發就像織布：一位成員是一束染色的經線，一項任務是一段織紋，統籌的派工是從布邊穿出的緯線，合入是橫貫
// 整匹的花邊，驗證通過是一排白線、失敗是斷開的紅線，使用者說過的話是布邊上的小十字，空閒是布上摺起的一道。
//
// - 時間由上往下，最上面是現在。右側文字每一列有多高，布就織多長（[layoutWeave]），所以文字永遠對得上布。
// - 織的時候只決定每個交點「誰在上、什麼顏色」（[weaveCloth]）；紗的光影由 `shaders/yarn.frag` 逐點計算。
// - 沒有任何隨機：雜訊都由位置與時間推算，同一份紀錄永遠織出同一塊布。
import 'dart:math' as math;
import 'dart:typed_data';

import 'member_color.dart';
import 'yarn.dart';

export 'yarn.dart';

/// 一位成員：一束經線。
class WeaveMember {
  const WeaveMember({required this.id, required this.name, required this.agent, this.colorIndex});

  final String id;
  final String name;
  final String agent;

  /// 成員色的編號；null 是已離開的成員：用沒有染過的紗。
  final int? colorIndex;
}

/// 一位成員在一項任務上的全部工作：一段織紋。
class WeaveTask {
  WeaveTask({
    required this.key,
    required this.code,
    required this.title,
    required this.memberId,
    required this.rounds,
    required this.open,
    this.rework = false,
  }) : assert(rounds.isNotEmpty, '至少要有一輪工作');

  final String key;
  final String code;
  final String title;
  final String memberId;

  /// 每一輪的開始與結束（由舊到新）。
  final List<(int, int)> rounds;

  /// 尚未結束：織紋接到最上面的織口。
  final bool open;
  final bool rework;

  late final int start = rounds.first.$1;
  late final int end = rounds.fold(0, (v, r) => math.max(v, r.$2));
  late final int workMs = rounds.fold(0, (v, r) => v + math.max(0, r.$2 - r.$1));
}

/// 一次合入：[startedAt] 是那一批開始的時間，用來找出是誰一起做完的。
class WeaveMerge {
  const WeaveMerge({required this.at, required this.title, this.startedAt});

  final int at;
  final int? startedAt;
  final String title;
}

/// 一次派工：從布邊穿到 [memberId] 那一束。
class WeaveDispatch {
  const WeaveDispatch({required this.at, required this.memberId, this.code});

  final int at;
  final String memberId;
  final String? code;
}

/// 一次沒有通過的驗證。
class WeaveFailure {
  const WeaveFailure({required this.at, required this.id, required this.name});

  final int at;
  final String id;
  final String name;
}

/// 織一塊布需要的全部紀錄。
class WeaveInput {
  const WeaveInput({
    required this.now,
    required this.members,
    required this.tasks,
    this.dispatches = const [],
    this.merges = const [],
    this.passes = const [],
    this.failures = const [],
    this.words = const [],
  });

  final int now;
  final List<WeaveMember> members;
  final List<WeaveTask> tasks;
  final List<WeaveDispatch> dispatches;
  final List<WeaveMerge> merges;

  /// 驗證通過的時間。
  final List<int> passes;
  final List<WeaveFailure> failures;

  /// 使用者說話的時間。
  final List<int> words;
}

/// 布與文字的尺寸：高度是右側每一種列的高度（邏輯像素），布照著它織。
class WeaveMetrics {
  const WeaveMetrics({
    required this.width,
    this.thread = 3,
    this.selvage = 9,
    this.hem = 4,
    this.gutter = 2,
    this.motifGap = 9,
    this.task = 45,
    this.merge = 39,
    this.frieze = 78,
    this.fail = 39,
    this.gap = 48,
    this.first = 15,
    this.maxFriezes = 5,
    this.codes = true,
  });

  /// 手機：布是左側的一條織帶。
  const WeaveMetrics.compact({
    this.width = 132,
    this.thread = 2,
    this.selvage = 4,
    this.hem = 2,
    this.gutter = 1,
    this.motifGap = 4,
    this.task = 62,
    this.merge = 40,
    this.frieze = 52,
    this.fail = 40,
    this.gap = 44,
    this.first = 8,
    this.maxFriezes = 5,
    this.codes = true,
  });

  final double width;

  /// 一條紗多寬。
  final double thread;

  /// 布邊（統籌）、右緣、每束之間各幾條紗。
  final int selvage;
  final int hem;
  final int gutter;
  final int motifGap;

  final double task;
  final double merge;
  final double frieze;
  final double fail;
  final double gap;

  /// 最上面留給織口的高度。
  final double first;

  /// 人物花邊最多幾道：多了就不珍貴了。
  final int maxFriezes;

  /// 夠寬、夠長的織紋裡織出任務編號。
  final bool codes;

  int get warps => width ~/ thread;

  WeaveMetrics scaleRows(double k) => k == 1
      ? this
      : WeaveMetrics(
          width: width,
          thread: thread,
          selvage: selvage,
          hem: hem,
          gutter: gutter,
          motifGap: motifGap,
          task: task * k,
          merge: merge * k,
          frieze: math.max(frieze, merge * k),
          fail: fail * k,
          gap: gap * k,
          first: first,
          maxFriezes: maxFriezes,
          codes: codes,
        );
}

enum WeaveEntryKind { task, merge, frieze, fail, gap }

/// 布上的一段，對應右側的一列文字；由新到舊。
class WeaveEntry {
  WeaveEntry._(this.kind, this.at, {this.task, this.merges = const [], this.failure, this.idleMs = 0, this.idleTo = 0});

  WeaveEntryKind kind;
  final int at;
  final WeaveTask? task;

  /// 相隔很近、中間沒有任務完成的幾次合入併成一道花邊。
  final List<WeaveMerge> merges;
  final WeaveFailure? failure;
  final int idleMs;
  final int idleTo;

  /// 一起做完這一批的成員（照色號排序）。
  List<String> who = const [];

  /// 這一列在布上的縱向位置（邏輯像素）。
  double y = 0;

  String get key => switch (kind) {
    WeaveEntryKind.task => 'task:${task!.key}',
    WeaveEntryKind.fail => 'fail:${failure!.id}',
    WeaveEntryKind.gap => 'gap:$at',
    _ => 'merge:$at',
  };
}

/// 原處展開時插進來的一段：布在這裡變長，其餘的織紋只是往下移。
class WeaveInsert {
  const WeaveInsert({required this.taskKey, required this.row, required this.rows});

  final String taskKey;
  final int row;
  final int rows;

  int get end => row + rows;
}

/// 排好的布：每一段的位置，與「時間 → 縱向位置」。
class WeaveLayout {
  WeaveLayout._(this.input, this.metrics, this.columns, this.entries, this._points, this.height, this.insert);

  final WeaveInput input;
  final WeaveMetrics metrics;

  /// 有工作的成員，由左到右。
  final List<WeaveMember> columns;
  final List<WeaveEntry> entries;
  final List<(int, double)> _points;
  final double height;
  final WeaveInsert? insert;

  int get rows => (height / metrics.thread).ceil();

  int columnOf(String memberId) => columns.indexWhere((m) => m.id == memberId);

  /// 時間對應到布上的位置（邏輯像素）。
  double yOf(int at) {
    for (var j = 1; j < _points.length; j++) {
      final (t0, y0) = _points[j - 1];
      final (t1, y1) = _points[j];
      if (at >= t1) return t0 == t1 ? y1 : y0 + (t0 - at) / (t0 - t1) * (y1 - y0);
    }
    return _points.isEmpty ? 0 : _points.last.$2;
  }

  /// 布上的位置對應到時間（重播用；[yOf] 的反函數）。
  int timeAt(double y) {
    for (var j = 1; j < _points.length; j++) {
      final (t0, y0) = _points[j - 1];
      final (t1, y1) = _points[j];
      if (y <= y1) return y1 == y0 ? t1 : (t0 - (y - y0) / (y1 - y0) * (t0 - t1)).round();
    }
    return _points.isEmpty ? input.now : _points.last.$1;
  }

  int rowOf(int at) => (yOf(at) / metrics.thread).round();

  /// 畫在布上的針腳放在哪裡：落在花邊裡的移到花邊的下緣，不從角色身上穿過；最底下的留在布裡。
  double stitchY(int at) {
    final y = yOf(at);
    for (final e in entries) {
      final rows = switch (e.kind) {
        WeaveEntryKind.frieze => (metrics.frieze / metrics.thread).round() - 1,
        WeaveEntryKind.merge => 6,
        _ => 0,
      };
      if (rows > 0 && y > e.y - 4 && y < e.y + rows * metrics.thread) return e.y + rows * metrics.thread + 5;
    }
    return math.min(y, height - 7);
  }

  /// 第 [column] 束的左、右邊界（以紗計）。
  (int, int) warpRange(int column) {
    final n = columns.length, g = metrics.gutter;
    final inner = metrics.warps - metrics.selvage - metrics.hem - g * (n + 1);
    int at(int i) => metrics.selvage + g + (inner * i / n).round();
    return (at(column) + g * column, at(column + 1) + g * column);
  }
}

const _minute = 60000;
const _idleMs = 90 * _minute;

/// 展開的那一段以 12 條緯線為單位：斜紋與人字紋的循環接得上，插入處看不出接縫。
const _insertStep = 12;

/// 把紀錄排成布：由新到舊每一段一列，再依列高算出時間對應的位置。
///
/// [detailKey]、[detailHeight]：在那項任務下面多留一段高度（原處展開）。
WeaveLayout layoutWeave(WeaveInput input, WeaveMetrics metrics, {String? detailKey, double detailHeight = 0}) {
  final now = input.now;
  final ids = {for (final t in input.tasks) t.memberId};
  final columns = [
    for (final m in input.members)
      if (ids.contains(m.id)) m,
  ];
  final color = {for (final m in columns) m.id: m.colorIndex ?? memberColorCount};
  final tasks = [
    for (final t in input.tasks)
      if (color.containsKey(t.memberId)) t,
  ];
  if (tasks.isEmpty) return WeaveLayout._(input, metrics, const [], const [], const [], 0, null);

  final entries = <WeaveEntry>[
    for (final t in tasks)
      if (!t.open) WeaveEntry._(WeaveEntryKind.task, t.end, task: t),
    for (final f in input.failures) WeaveEntry._(WeaveEntryKind.fail, f.at, failure: f),
  ];

  WeaveEntry? last;
  for (final b in [...input.merges]..sort((a, b) => b.at.compareTo(a.at))) {
    final p = last;
    if (p != null && p.at - b.at < 12 * _minute && !tasks.any((t) => !t.open && t.end < p.at && t.end > b.at)) {
      p.merges.add(b);
      continue;
    }
    entries.add(last = WeaveEntry._(WeaveEntryKind.merge, b.at, merges: [b]));
  }
  final friezes = <WeaveEntry>[];
  for (final e in entries) {
    if (e.kind != WeaveEntryKind.merge) continue;
    final from = e.merges.map((b) => b.startedAt ?? b.at - 180 * _minute).reduce(math.min);
    final done = tasks.where((t) => !t.open && t.end <= e.at + _minute && t.end >= from).toList();
    e.who = {for (final t in done) t.memberId}.toList()..sort((a, b) => color[a]!.compareTo(color[b]!));
    if (e.who.length > 1 && done.length > 2) friezes.add(e);
  }
  int weight(WeaveEntry e) => e.who.length * 10 + e.merges.length;
  friezes.sort((a, b) {
    final w = weight(b).compareTo(weight(a));
    return w != 0 ? w : weaveNoise(a.at % 9973).compareTo(weaveNoise(b.at % 9973));
  });
  for (final e in friezes.take(metrics.maxFriezes)) {
    e.kind = WeaveEntryKind.frieze;
  }

  // 合入要排在同一批任務完成之後（較新）：時間相同時花邊在上。
  int order(WeaveEntry e) => switch (e.kind) {
    WeaveEntryKind.merge || WeaveEntryKind.frieze => 0,
    WeaveEntryKind.fail => 1,
    _ => 2,
  };
  entries.sort((a, b) {
    final t = b.at.compareTo(a.at);
    if (t != 0) return t;
    final k = order(a).compareTo(order(b));
    return k != 0 ? k : a.key.compareTo(b.key);
  });

  final busy = [for (final t in tasks) ...t.rounds]..sort((a, b) => a.$1.compareTo(b.$1));
  final all = <WeaveEntry>[];
  var prev = now;
  for (final e in entries) {
    final idle = _longestIdle(busy, e.at, prev);
    if (idle != null && idle.$2 - idle.$1 > _idleMs) {
      all.add(WeaveEntry._(WeaveEntryKind.gap, idle.$2, idleTo: idle.$1, idleMs: idle.$2 - idle.$1));
    }
    all.add(e);
    prev = e.at;
  }

  final points = <(int, double)>[(now, 0)];
  WeaveInsert? insert;
  var y = metrics.first;
  for (final e in all) {
    e.y = y;
    points.add((e.at, y));
    if (e.kind == WeaveEntryKind.gap) {
      y += metrics.gap;
      points.add((e.idleTo, y));
      continue;
    }
    if (detailHeight > 0 && detailKey != null && e.task?.key == detailKey) {
      final row = (y / metrics.thread).round();
      final rows = (detailHeight / metrics.thread / _insertStep).ceil() * _insertStep;
      insert = WeaveInsert(taskKey: detailKey, row: row, rows: rows);
      y += rows * metrics.thread;
      points.add((e.at, y));
    }
    y += switch (e.kind) {
      WeaveEntryKind.task => metrics.task,
      WeaveEntryKind.merge => metrics.merge,
      WeaveEntryKind.frieze => metrics.frieze,
      _ => metrics.fail,
    };
  }
  y += metrics.task * 1.2;
  points.add((math.min(tasks.map((t) => t.start).reduce(math.min), prev - 1), y));
  return WeaveLayout._(input, metrics, columns, all, points, y, insert);
}

/// `[from, to]` 之間最長的一段沒有人工作的時間。
(int, int)? _longestIdle(List<(int, int)> busy, int from, int to) {
  var cursor = from, best = 0;
  (int, int)? result;
  for (final (s, e) in busy) {
    if (e <= cursor) continue;
    if (s >= to) break;
    if (s - cursor > best) {
      best = s - cursor;
      result = (cursor, s);
    }
    cursor = math.max(cursor, e);
  }
  if (to - cursor > best) result = (cursor, to);
  return result;
}

// ─── 織 ───────────────────────────────────────────────────────────────────────────────────────────

/// 一格一針的像素圖樣（把 `assets/mascots/` 的像素角色織進花邊用）。
class WeaveMotif {
  const WeaveMotif(this.width, this.height, this._pixels);

  /// 讀像素角色的 SVG：只有 `<rect>`，顏色寫在自己身上或外層的 `<g>`。讀不懂時傳回 null。
  static WeaveMotif? parse(String svg) {
    final group = RegExp(r'<g fill="(#[0-9a-fA-F]{6})"').firstMatch(svg)?.group(1);
    final pixels = <(int, int), int>{};
    var x0 = 1 << 20, y0 = 1 << 20, x1 = 0, y1 = 0;
    for (final m in RegExp(r'<rect ([^>]*)/>').allMatches(svg)) {
      final attributes = m.group(1)!;
      String? value(String name) => RegExp('(?:^|\\s)$name="([^"]+)"').firstMatch(attributes)?.group(1);
      final x = int.tryParse(value('x') ?? ''), y = int.tryParse(value('y') ?? '');
      final w = int.tryParse(value('width') ?? ''), h = int.tryParse(value('height') ?? '');
      final fill = value('fill') ?? group;
      if (x == null || y == null || w == null || h == null || fill == null) continue;
      if (!RegExp(r'^#[0-9a-fA-F]{6}([0-9a-fA-F]{2})?$').hasMatch(fill)) continue;
      if (fill.length == 9 && int.parse(fill.substring(7), radix: 16) < 90) continue; // 影子不織
      if (w <= 0 || h <= 0 || w > 64 || h > 64) continue;
      final rgb = int.parse(fill.substring(1, 7), radix: 16);
      for (var i = 0; i < w; i++) {
        for (var j = 0; j < h; j++) {
          pixels[(x + i, y + j)] = rgb;
        }
      }
      x0 = math.min(x0, x);
      y0 = math.min(y0, y);
      x1 = math.max(x1, x + w);
      y1 = math.max(y1, y + h);
    }
    if (pixels.isEmpty) return null;
    final width = x1 - x0, height = y1 - y0;
    final list = List<int>.filled(width * height, -1);
    pixels.forEach((p, rgb) => list[(p.$2 - y0) * width + p.$1 - x0] = rgb);
    return WeaveMotif(width, height, list);
  }

  final int width;
  final int height;
  final List<int> _pixels;

  /// 這一格的顏色；空的傳回 null。
  int? at(int x, int y) {
    final v = _pixels[y * width + x];
    return v < 0 ? null : v;
  }
}

/// 各 CLI 的角色在花邊裡輪流出現的姿勢（素材檔名，不含副檔名）。
const Map<String, List<String>> weaveMotifPoses = {
  'claude': ['crab', 'crab-step', 'crab-hello', 'crab-step'],
  'codex': ['codex', 'codex-step', 'codex-hello', 'codex-step'],
  'agy': ['antigravity', 'antigravity-step', 'antigravity-hello', 'antigravity-step'],
};

/// 織在布上的數字：4 × 7。轉角都織滿：一格就是一條紗，圓角少一格，筆畫就斷了。
const _digits = [
  ['1111', '1001', '1001', '1001', '1001', '1001', '1111'],
  ['0110', '0010', '0010', '0010', '0010', '0010', '0111'],
  ['1111', '0001', '0001', '1111', '1000', '1000', '1111'],
  ['1111', '0001', '0001', '0111', '0001', '0001', '1111'],
  ['1001', '1001', '1001', '1111', '0001', '0001', '0001'],
  ['1111', '1000', '1000', '1111', '0001', '0001', '1111'],
  ['1111', '1000', '1000', '1111', '1001', '1001', '1111'],
  ['1111', '0001', '0001', '0001', '0001', '0001', '0001'],
  ['1111', '1001', '1001', '1111', '1001', '1001', '1111'],
  ['1111', '1001', '1001', '1111', '0001', '0001', '1111'],
];

/// 一項任務的織紋在布上佔的範圍（以紗計；右、下不含）。
class WeaveBlock {
  const WeaveBlock({
    required this.task,
    required this.column,
    required this.left,
    required this.top,
    required this.right,
    required this.bottom,
  });

  final WeaveTask task;
  final int column;
  final int left;
  final int top;
  final int right;
  final int bottom;

  bool contains(double x, double y) => x >= left && x < right && y >= top && y < bottom;
}

/// 織好的團隊布：格子之外，還記得哪一塊屬於哪一項任務。
class WeaveGrid extends YarnCells {
  WeaveGrid._(this.layout, WeaveDyes dyes, int width, int height)
    : _owner = Int8List(width * height)..fillRange(0, width * height, -1),
      super(width, height, dyes);

  final WeaveLayout layout;
  final Int8List _owner;
  final List<WeaveBlock> blocks = [];

  /// 這個交點屬於第幾束的織紋；底布是 -1。
  int ownerAt(int x, int y) => _owner[y * width + x];

  /// 點到的任務：重疊時取最上層（較新）的那一項。
  WeaveBlock? blockAt(double x, double y) {
    for (final b in blocks) {
      if (b.contains(x, y)) return b;
    }
    return null;
  }
}

/// 織布。[motifs] 是花邊用的像素角色（鍵見 [weaveMotifPoses]）；缺圖時那道花邊只有紋樣。
WeaveGrid weaveCloth(WeaveLayout layout, WeaveDyes dyes, {Map<String, WeaveMotif> motifs = const {}}) {
  final m = layout.metrics, s = m.thread;
  final w = m.warps, h = layout.rows;
  final g = WeaveGrid._(layout, dyes, w, h);
  if (w <= 0 || h <= 0 || layout.columns.isEmpty) return g;

  final dark = dyes.dark;
  final linenA = dyes.linenA.packed, linenB = dyes.linenB.packed, selvage = dyes.selvage.packed;
  final insert = layout.insert;
  if (insert != null) g.insert = (end: insert.end, rows: insert.rows);
  // 展開時插入的那一段之後，紋樣照插入前的位置算，布不會整塊換花紋。
  int pat(int y) => insert != null && y >= insert.end ? y - insert.rows : y;

  // 底布：本色平紋，隱約有一層菱形暗花（同色、只換織法，光斜著照才看得見）
  for (var y = 0; y < h; y++) {
    final py = pat(y);
    for (var x = 0; x < w; x++) {
      final a = ((x - m.selvage) % 24 - 12).abs() + (py % 24 - 12).abs();
      final figured = a > 9 && a < 13;
      g.set(x, y, figured ? (x + py) % 3 < 2 : (x + py).isOdd, weft: linenB, warp: linenA);
    }
  }
  final selvageWeft = mixWeaveRgb(dyes.selvage, dyes.linenB, 0.10).packed;
  final hemWarp = mixWeaveRgb(dyes.linenA, dyes.selvage, 0.35).packed;
  for (var y = 0; y < h; y++) {
    final py = pat(y);
    for (var x = 0; x < m.selvage; x++) {
      g.set(x, y, (x - py) % 4 < 2, weft: selvageWeft, warp: selvage);
    }
    for (var x = w - m.hem; x < w; x++) {
      g.set(x, y, (x + (py >> 1)).isOdd, weft: linenB, warp: hemWarp);
    }
  }

  _weaveTasks(g, pat);

  // 派工：從布邊穿出，遇到別人的織紋就走到底下，到了那位成員才停
  for (final q in layout.input.dispatches) {
    final i = layout.columnOf(q.memberId);
    if (i < 0) continue;
    final y = layout.rowOf(q.at);
    if (y < 1 || y >= h) continue;
    for (var x = m.selvage; x < layout.warpRange(i).$1; x++) {
      if (g._owner[y * w + x] < 0) g.set(x, y, x % 5 != 0, weft: selvage);
    }
  }

  var friezeIndex = 0;
  for (final e in layout.entries) {
    final y0 = (e.y / s).round();
    switch (e.kind) {
      case WeaveEntryKind.merge:
        _weaveBraid(g, e, y0);
        g.band(y0, 6);
      case WeaveEntryKind.frieze:
        _weaveFrieze(g, e, y0, friezeIndex++, motifs, dark);
      case WeaveEntryKind.fail:
        // 斷開的紅緯
        final y = y0 + 2, gapAt = (w * (0.4 + 0.3 * weaveNoise(e.at % 9973))).floor();
        for (var x = 0; x < w; x++) {
          if ((x - gapAt).abs() <= 4) continue;
          for (var r = 0; r < 2; r++) {
            g.set(x, y + r, (x + r * 2) % 5 != 0, weft: dyes.red.packed);
          }
        }
      case WeaveEntryKind.task || WeaveEntryKind.gap:
        break;
    }
  }
  return g;
}

void _weaveTasks(WeaveGrid g, int Function(int) pat) {
  final layout = g.layout, dyes = g.dyes, w = g.width, h = g.height;
  final tasks = [
    for (final t in layout.input.tasks)
      if (layout.columnOf(t.memberId) >= 0) t,
  ]..sort((a, b) => a.open != b.open ? (a.open ? -1 : 1) : b.end.compareTo(a.end));
  for (final t in tasks) {
    final i = layout.columnOf(t.memberId), own = layout.columns[i].colorIndex;
    final index = normalizeMemberColorIndex(own ?? 0), c = dyes.memberYarn(own);
    final (x0, x1) = layout.warpRange(i);
    if (x1 <= x0) continue;
    final y0 = t.open ? 0 : layout.rowOf(t.end);
    final y1 = math.min(h, math.max(y0 + 9, layout.rowOf(t.start) - 1));
    final warp = mixWeaveRgb(c, dyes.linenA, dyes.dark ? 0.30 : 0.46).packed;
    final deep = mixWeaveRgb(c, const WeaveRgb(20, 16, 30), 0.26).packed;
    // 絣：開始的那一頭顏色慢慢染進來、參差不齊，完成的那一頭收得整齊
    final fade = math.min(9, ((y1 - y0) * 0.45).floor()), seed = pat(y0);
    final tint = List<int>.generate(fade + 1, (k) {
      final near = fade == 0 ? 1.0 : k / fade;
      return (near < 0.7 ? mixWeaveRgb(c, dyes.linenB, 0.30 * (1 - near)) : c).packed;
    });
    final solid = c.packed;
    for (var x = x0; x < x1; x++) {
      final end = y1 - (fade * math.pow(weaveNoise(x >> 1, seed, 2), 1.3)).floor();
      for (var y = y0; y < end; y++) {
        final k = y * w + x;
        if (g._owner[k] >= 0) break; // 較新的任務已經織在這裡
        g._owner[k] = i;
        final edge = y < y0 + 2 && !t.open;
        final left = end - y;
        g.set(
          x,
          y,
          edge || weftUp(index, t.rework ? x1 - 1 - x : x - x0, pat(y) - seed),
          weft: edge ? deep : (left <= fade ? tint[left] : solid),
          warp: warp,
        );
      }
    }
    // 每多一輪，織進一道亮緯
    final round = mixWeaveRgb(c, dyes.white, 0.55).packed;
    for (final r in t.rounds.skip(1)) {
      final y = layout.rowOf(r.$1);
      if (y <= y0 + 11 || y >= y1 - fade - 1) continue;
      for (var x = x0; x < x1; x++) {
        if (g._owner[y * w + x] == i) g.set(x, y, x % 4 != 0, weft: round);
      }
    }
    if (layout.metrics.codes) _weaveCode(g, t, c, x0, x1, y0, y1);
    g.blocks.add(WeaveBlock(task: t, column: i, left: x0, top: y0, right: x1, bottom: y1));
  }
}

/// 織出任務編號：直的筆畫用經線起花，本來就是一條完整的紗。
void _weaveCode(WeaveGrid g, WeaveTask t, WeaveRgb c, int x0, int x1, int y0, int y1) {
  final digits = t.code.replaceAll(RegExp(r'\D'), '');
  if (digits.isEmpty || x1 - x0 < digits.length * 5 + 3 || y1 - y0 < 15) return;
  final light = mixWeaveRgb(c, g.dyes.white, 0.78).packed, solid = c.packed;
  final ox = x0 + 3, oy = y0 + 4;
  // 數字的四周只留素面，花紋的淡點才不會混進筆畫
  for (var y = oy - 1; y < math.min(g.height, oy + 8); y++) {
    for (var x = ox - 1; x < math.min(x1, ox + digits.length * 5); x++) {
      if (!g.weftUpAt(x, y)) g.set(x, y, true, weft: solid);
    }
  }
  for (var j = 0; j < digits.length; j++) {
    final glyph = _digits[digits.codeUnitAt(j) - 48];
    bool on(int a, int b) => b >= 0 && b < 7 && a >= 0 && a < 4 && glyph[b][a] == '1';
    for (var b = 0; b < 7; b++) {
      for (var a = 0; a < 4; a++) {
        final x = ox + j * 5 + a, y = oy + b;
        if (x >= g.width || y >= g.height) continue;
        if (!on(a, b)) continue;
        final vertical = on(a, b - 1) || on(a, b + 1), horizontal = on(a - 1, b) || on(a + 1, b);
        if (vertical && !(horizontal && (b == 0 || b == 3 || b == 6))) {
          g.set(x, y, false, warp: light);
        } else {
          g.set(x, y, true, weft: light);
        }
      }
    }
  }
}

/// 窄花邊：做完這一批的人，顏色交錯。
void _weaveBraid(WeaveGrid g, WeaveEntry e, int y0) {
  final layout = g.layout, dyes = g.dyes;
  final colors = [
    for (final id in e.who.isEmpty ? [layout.columns.first.id] : e.who)
      dyes.memberYarn(layout.columns[layout.columnOf(id)].colorIndex),
  ];
  final rim = dyes.selvage.packed, linenA = dyes.linenA.packed, linenB = dyes.linenB.packed;
  for (var x = 0; x < g.width; x++) {
    final c = colors[(x ~/ 8) % colors.length];
    g.set(x, y0, true, weft: rim);
    for (var r = 1; r <= 4; r++) {
      final z = (x + (r < 3 ? r : 5 - r)) % 8;
      final figure = z < 5;
      g.set(
        x,
        y0 + r,
        figure || (x + r).isEven,
        weft: figure ? mixWeaveRgb(c, dyes.linenB, r == 1 || r == 4 ? 0.42 : 0.10).packed : linenB,
        warp: linenA,
      );
    }
    g.set(x, y0 + 5, true, weft: rim);
  }
}

/// 人物花邊：合力完成這一批的角色排成一列走過去；本色底與染色底輪流。
void _weaveFrieze(WeaveGrid g, WeaveEntry e, int y0, int index, Map<String, WeaveMotif> motifs, bool dark) {
  final layout = g.layout, dyes = g.dyes, w = g.width, m = layout.metrics;
  final h = (m.frieze / m.thread).round() - 1;
  final inverted = index.isOdd;
  final base = inverted
      ? (dark ? mixWeaveRgb(dyes.linenB, const WeaveRgb(8, 10, 20), 0.55) : dyes.selvage)
      : dyes.linenB;
  final trim = inverted ? mixWeaveRgb(dyes.linenB, dyes.selvage, dark ? 0.35 : 0.08) : dyes.selvage;
  g.band(y0, h);
  final baseRgb = base.packed, rim = dyes.selvage.packed, dots = dyes.linenA.packed;
  final warp = inverted ? mixWeaveRgb(base, dyes.linenA, 0.25).packed : dots;
  final tooth = mixWeaveRgb(trim, base, 0.15).packed;
  for (var y = 0; y < h; y++) {
    final r = math.min(y, h - 1 - y);
    for (var x = 0; x < w; x++) {
      final z = x % 8;
      switch (r) {
        case 0 || 2:
          g.set(x, y0 + y, true, weft: rim, warp: warp);
        case 1:
          g.set(x, y0 + y, x.isEven, weft: rim, warp: dots);
        case 4 when z < 4:
        case 5 when z > 0 && z < 3:
          g.set(x, y0 + y, true, weft: tooth, warp: warp);
        default:
          g.set(x, y0 + y, (x * 3 + y) % 7 != 0, weft: baseRgb, warp: warp);
      }
    }
  }

  final agents = {for (final id in e.who) layout.columns[layout.columnOf(id)].agent}.toList();
  final line = <(WeaveMotif, int)>[];
  var span = 0;
  for (var k = 0; k < 60; k++) {
    final agent = agents[k % agents.length], poses = weaveMotifPoses[agent];
    final motif = poses == null ? null : motifs[poses[(k ~/ agents.length + k) % 4]];
    if (motif == null) {
      if (k >= agents.length * 4) break;
      continue;
    }
    if (span + motif.width > w - 8 || motif.height > h - 6) break;
    line.add((motif, span));
    span += motif.width + m.motifGap;
  }
  if (line.isEmpty) return;
  final ox = (w - (span - m.motifGap)) ~/ 2;
  final yarn = dark ? const WeaveRgb(20, 20, 30) : const WeaveRgb(70, 54, 44), star = trim.packed;
  for (var q = 0; q < line.length; q++) {
    final (motif, x) = line[q];
    final oy = y0 + ((h - motif.height) / 2).round();
    for (var b = 0; b < motif.height; b++) {
      for (var a = 0; a < motif.width; a++) {
        final c = motif.at(a, b);
        if (c != null) g.set(ox + x + a, oy + b, true, weft: mixWeaveRgb(weaveRgb(c), yarn, 0.06).packed);
      }
    }
    if (q == line.length - 1 || m.motifGap < 6) continue;
    final cx = ox + x + motif.width + (m.motifGap >> 1), cy = y0 + (h >> 1);
    for (final (a, b) in const [(0, -2), (0, 2), (-2, 0), (2, 0), (0, -1), (0, 1), (-1, 0), (1, 0)]) {
      g.set(cx + a, cy + b, true, weft: star);
    }
  }
}
