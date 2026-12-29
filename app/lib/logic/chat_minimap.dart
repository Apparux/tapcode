// 對話右緣的縮影：整段對話縮成一小條，一行字一道細線。清單是按需建出的，畫面外的內容沒有排過，這裡照文字估每一項有幾行、
// 每一行多長、整項多高；排過的項目改用量到的高度。畫面在 pages/session/chat_minimap.dart，估的高度也給清單跳到很遠一項時用
// （ui/seek_list.dart）。
import 'dart:math' as math;
import 'dart:typed_data';

import '../ui/seek_list.dart' show SeekExtents;
import 'transcript.dart';

/// 縮影多高：整段內容的 15%，至少 36，最多頁高的 62%。內容不滿一頁（多不到 [minimapRoom]）時是 0，不顯示。
const minimapShare = 0.15;
const minimapLeast = 36.0;
const minimapMost = 0.62;
const minimapRoom = 40.0;

double minimapHeight(double content, double view) => content <= view + minimapRoom || view <= 0
    ? 0
    : math.min(math.max(content * minimapShare, minimapLeast), view * minimapMost);

/// 一道線是什麼：一般內容、你的話、等待處理。
enum MiniKind { text, ask, wait }

/// 估算時用的尺寸：對話欄寬、正文字級、一個 CSS 像素多長。
typedef MiniMetrics = ({double width, double size, double px});

/// 一項內容的形狀：多高、每一行的長度（佔對話欄的比例；空的是不畫線的項目，例如收尾列）。
class MiniShape {
  const MiniShape(this.height, this.lines);

  final double height;
  final List<double> lines;
}

/// 一段字最多看這麼多個字，後面照前面的樣子推算；一項最多這麼多道線。
const _scanned = 1500;
const _mostLines = 600;

/// 一段字在 [columns] 個全形字寬的欄裡排成幾行、每行多長。[markdown] 時不算程式碼的圍欄與表格的分隔列，項目符號只算內容。
({List<double> lines, int gaps}) miniLines(String text, double columns, {bool markdown = false}) {
  final lines = <double>[];
  var gaps = 0;
  if (columns < 1) return (lines: lines, gaps: gaps);
  final end = math.min(text.length, _scanned);
  var width = 0.0;
  var start = 0;
  void close(int at) {
    var skip = false;
    if (markdown) {
      final row = text.substring(start, math.min(at, start + 120)).trim();
      skip = row.startsWith('```') || (row.startsWith('|') && _rule.hasMatch(row));
    }
    if (width > 0 && !skip) {
      lines.add(math.min(1, width / columns));
    } else if (width == 0 && lines.isNotEmpty) {
      gaps++;
    }
    width = 0;
    start = at + 1;
  }

  for (var i = 0; i < end; i++) {
    final code = text.codeUnitAt(i);
    if (code == 10) {
      close(i);
      continue;
    }
    // 行首的空白不算長度（空白行是段落的間隔）。
    if (width == 0 && (code == 32 || code == 9 || code == 13)) continue;
    final next = code < 0x2e80 ? 0.52 : 1.0;
    if (width + next > columns) {
      lines.add(1);
      width = 0;
    }
    width += next;
  }
  close(end);
  if (lines.isNotEmpty && text.length > end) {
    final seen = lines.length;
    final total = math.min(_mostLines, (seen * text.length / end).round());
    for (var i = seen; i < total; i++) {
      lines.add(lines[i % seen]);
    }
    gaps = (gaps * text.length / end).round();
  }
  return (lines: lines, gaps: gaps);
}

final _rule = RegExp(r'^[|\s:-]+$');

/// 一項的形狀。[open] 是步驟這類可展開的項目現在展開著。
MiniShape miniShape(Item item, MiniMetrics m, {bool open = false}) {
  final columns = m.width / m.size;
  MiniShape prose(String text, {double line = 1.6, double pad = 0}) {
    final laid = miniLines(text, columns, markdown: true);
    return MiniShape(laid.lines.length * line * m.size + laid.gaps * 0.8 * m.size + pad * m.px, laid.lines);
  }

  MiniShape rows(int count, double width) =>
      MiniShape(count * 30 * m.px, List.filled(math.min(count, _mostLines), width));

  return switch (item) {
    UserItem() => () {
      // 泡泡最寬 78%（手機 84%，差得不多），左右各 16；超過 12 行會收起來。
      final bubble = m.width * 0.78 - 32 * m.px;
      final laid = miniLines(item.text, bubble / m.size).lines;
      final shown = laid.length > 12 ? laid.sublist(0, 12) : laid;
      final share = bubble / m.width;
      return MiniShape(
        math.max(1, shown.length) * 1.6 * m.size + 20 * m.px,
        shown.isEmpty ? const [0.3] : [for (final line in shown) math.max(0.12, line * share)],
      );
    }(),
    AssistantItem(:final text) || PlanItem(:final text) || RecapItem(:final text) => prose(text),
    ThoughtItem(:final text) => open ? prose(text ?? '', pad: 30) : rows(1, 0.24),
    StepsItem(:final steps) => rows(open ? 1 + steps.length : 1, open ? 0.5 : 0.24),
    OutputItem(:final text) => () {
      final laid = miniLines(text, columns).lines;
      final shown = laid.length > 12 && !open ? laid.sublist(0, 12) : laid;
      return MiniShape(shown.length * 1.4 * m.size + 24 * m.px, shown);
    }(),
    ErrorItem(:final text) || NoticeItem(:final text) => prose(text, pad: 14),
    CommandItem() => rows(1, 0.2),
    FabricatedItem(:final text) => open ? prose(text, pad: 40) : rows(1, 0.5),
    TurnItem() => MiniShape(34 * m.px, const []),
    CompactItem() || PauseItem() || FallbackItem() => rows(1, 0.3),
  };
}

/// 沒有時間細看時的粗估：只照字數。
MiniShape miniRough(Item item, MiniMetrics m) {
  final length = switch (item) {
    AssistantItem(:final text) || PlanItem(:final text) || RecapItem(:final text) => text.length,
    _ => -1,
  };
  if (length < 0) return miniShape(item, m);
  final count = math.max(1, (length * 0.8 * m.size / m.width).ceil());
  return MiniShape(count * 1.8 * m.size, List.filled(math.min(count, _mostLines), 0.8));
}

/// 每一項的形狀照項目物件記著（內容沒變的項目沿用同一個物件）；換了欄寬或字級就重算。很長的對話一次估完要幾十毫秒，
/// 一次最多做 [budget]，剩下的先粗估（[rough]），之後再補。
class MiniShapes {
  MiniMetrics? _metrics;
  var _open = Expando<MiniShape>();
  var _closed = Expando<MiniShape>();
  final _watch = Stopwatch();

  static const budget = Duration(milliseconds: 4);

  /// 這一次有粗估的。
  var rough = false;

  void begin(MiniMetrics metrics) {
    if (_metrics != metrics) {
      _metrics = metrics;
      _open = Expando();
      _closed = Expando();
    }
    rough = false;
    _watch
      ..reset()
      ..start();
  }

  MiniShape of(Item item, {bool open = false}) {
    final kept = open ? _open : _closed;
    if (kept[item] case final shape?) return shape;
    if (_watch.elapsed > budget) {
      rough = true;
      return miniRough(item, _metrics!);
    }
    return kept[item] = miniShape(item, _metrics!, open: open);
  }
}

/// 清單的一列：[turn] 是它屬於第幾輪（讀進來的那幾輪裡，-1 是在第一輪之前）。
class MiniRow {
  const MiniRow({required this.key, required this.shape, this.gap = 0, this.kind = MiniKind.text, this.turn = -1});

  final String key;
  final MiniShape shape;

  /// 跟上一項的間距（算在這一項的高度裡）。
  final double gap;
  final MiniKind kind;
  final int turn;
}

/// 縮影上的一個位置：哪一項、項目裡的比例（0 是上緣）。落在還沒讀進來的那一段時 [round] 是整段對話的第幾輪、[key] 是 null。
typedef MiniSpot = ({String? key, double share, int? round});

/// 一道線：[y] 是中線在縮影裡的高度，[length] 是長度的比例。
typedef MiniMark = ({double y, double length, MiniKind kind});

/// 清單每一列的高度（由新到舊，跟反過來排的清單同一個順序）：量過的照量的，沒量過的照估的，並照量過的跟估的差多少校正。
class ChatRows implements SeekExtents {
  List<MiniRow> _rows = const [];
  final _measured = <String, double>{};
  double _width = 0;

  /// 清單上下的留白與還沒讀進來幾輪。
  var _bottom = 0.0, _top = 0.0;
  double get bottom => _bottom;
  var _unread = 0;

  Float64List _sums = Float64List(1);
  var _dirty = true;

  /// 換過幾次（高度或內容變了）：畫縮影的人照它決定要不要重算。
  var version = 0;

  List<MiniRow> get rows => _rows;

  void update(
    List<MiniRow> rows, {
    required double width,
    required double top,
    required double bottom,
    required int unread,
  }) {
    if (_width != width) {
      // 換了寬度，量過的都不算了。
      _measured.clear();
      _width = width;
    }
    _rows = rows;
    _index = {for (final (index, row) in rows.indexed) row.key: index};
    _top = top;
    _bottom = bottom;
    _unread = unread;
    _touch();
  }

  void _touch() {
    _dirty = true;
    version++;
  }

  @override
  void measured(int index, double extent) {
    if (index < 0 || index >= _rows.length) return;
    final key = _rows[index].key;
    final old = _measured[key];
    if (old != null && (old - extent).abs() < 0.5) return;
    _measured[key] = extent;
    _touch();
  }

  void _sum() {
    if (!_dirty) return;
    _dirty = false;
    var real = 0.0;
    var guess = 0.0;
    for (final row in _rows) {
      final height = _measured[row.key];
      if (height == null || row.shape.lines.length < 3) continue;
      real += height;
      guess += row.shape.height + row.gap;
    }
    // 估的整體偏高偏低時一起修正；量過的太少時不修正。
    final scale = guess < 400 ? 1.0 : (real / guess).clamp(0.6, 1.8);
    final sums = Float64List(_rows.length + 1);
    var total = 0.0;
    for (final (index, row) in _rows.indexed) {
      total += _measured[row.key] ?? row.shape.height * (row.shape.lines.length < 3 ? 1 : scale) + row.gap;
      sums[index + 1] = total;
    }
    _sums = sums;
  }

  @override
  double before(int index) {
    _sum();
    return _sums[index.clamp(0, _rows.length)];
  }

  double extent(int index) => before(index + 1) - before(index);

  int? indexOf(String key) => _index[key];
  Map<String, int> _index = const {};

  /// 照現在的高度排出縮影。
  MiniMap map() {
    _sum();
    final loaded = _bottom + _top + _sums.last;
    // 還沒讀進來的每一輪照讀進來的平均高度算；讀進來的太少時當作一輪一頁左右。
    final turns = _rows.where((row) => row.kind == MiniKind.ask).length;
    final average = turns < 2 ? 480.0 : _sums.last / turns;
    return MiniMap._(
      rows: _rows,
      index: _index,
      sums: _sums,
      top: _top,
      loaded: loaded,
      unread: _unread,
      round: average.clamp(120.0, 4000.0),
    );
  }
}

/// 某一刻的縮影：拖動時一直用按下那一刻的這一份，讀進更早的內容、估的高度修正都等放開才換，手指底下的位置不會跳走。
class MiniMap {
  MiniMap._({
    required this._rows,
    required this._index,
    required this._sums,
    required this._top,
    required this._loaded,
    required this.unread,
    required this._round,
  });

  final List<MiniRow> _rows;
  final Map<String, int> _index;
  final Float64List _sums;
  final double _top;
  final double _loaded;
  final double _round;

  /// 前面還有幾輪沒讀進來。
  final int unread;

  double get _hidden => unread * _round;

  /// 整段對話多高（含還沒讀進來的）。
  double get total => _hidden + _loaded;

  /// 第 [index] 列（由新到舊）的上緣，從整段對話的最上面算。
  double _topOf(int index) => _hidden + _top + _sums.last - _sums[index + 1];

  /// 某一項裡的位置有多高；不在這一份裡是 null。
  double? at(String key, double share) {
    final index = _index[key];
    return index == null ? null : _topOf(index) + share * (_sums[index + 1] - _sums[index]);
  }

  /// 高 [y] 的地方是哪一項、第幾輪。
  MiniSpot? spot(double y) {
    if (y < _hidden) return (key: null, share: 0, round: (y / _round).floor().clamp(0, math.max(0, unread - 1)));
    final index = _rowAt(y);
    if (index == null) return null;
    final height = _sums[index + 1] - _sums[index];
    return (
      key: _rows[index].key,
      share: height <= 0 ? 0 : ((y - _topOf(index)) / height).clamp(0.0, 1.0),
      round: null,
    );
  }

  /// 高 [y] 的地方屬於第幾輪（整段對話，從 0 算；第一輪之前的算第一輪）。
  int? turn(double y) {
    if (y < _hidden) return (y / _round).floor().clamp(0, math.max(0, unread - 1));
    final index = _rowAt(y);
    return index == null ? null : math.max(0, unread + _rows[index].turn);
  }

  /// 某一輪的提問的上緣；這一份裡沒有那一輪時是 null。
  double? turnTop(int turn) {
    if (turn < unread) return turn * _round;
    final index = _asks[turn - unread];
    return index == null ? null : _topOf(index) + _rows[index].gap;
  }

  late final _asks = {
    for (final (index, row) in _rows.indexed)
      if (row.kind == MiniKind.ask) row.turn: index,
  };

  /// 讀進來的最前面那一項。
  String? get oldest => _rows.isEmpty ? null : _rows.last.key;

  int? _rowAt(double y) {
    if (_rows.isEmpty) return null;
    // 由新到舊累加：從下面算起的高度。
    final below = _hidden + _top + _sums.last - y;
    var low = 0;
    var high = _rows.length - 1;
    while (low < high) {
      final middle = (low + high) >> 1;
      if (_sums[middle + 1] < below) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }

  /// 縮影高 [height] 時的每一道線，由上到下。內容比縮影放得下的多時抽著畫：一般的線至少隔 [pitch]，你的話至少隔 [askPitch]
  /// （上千輪時全畫會變成一整塊）；兩種擠在一起時留你的話，等待處理的一定畫。
  List<MiniMark> marks(double height, {double pitch = 3, double askPitch = 8}) {
    final out = <MiniMark>[];
    if (total <= 0 || height <= 0) return out;
    final scale = height / total;
    var lastAsk = double.negativeInfinity;
    // [same]：同一句的第二行起。傳回 false 時這一句整句不畫。
    bool add(double y, double length, MiniKind kind, {bool same = false}) {
      final gap = out.isEmpty ? double.infinity : y - out.last.y;
      if (kind == MiniKind.text) {
        if (gap >= pitch) out.add((y: y, length: length, kind: kind));
        return true;
      }
      if (kind == MiniKind.ask && !same && y - lastAsk < askPitch) return false;
      if (gap < pitch) {
        if (same) return true;
        if (out.last.kind == MiniKind.wait) return false;
        out.removeLast();
      }
      if (kind == MiniKind.ask) lastAsk = y;
      out.add((y: y, length: length, kind: kind));
      return true;
    }

    // 還沒讀進來的：只知道那裡有一輪，問的那句之外畫成一樣長的淡線。
    final every = _round * scale * math.max(1, (askPitch / (_round * scale)).ceil());
    var ask = 0.0;
    for (var y = pitch / 2; y < _hidden * scale; y += pitch) {
      if (ask <= y) {
        add(y, 0.45, MiniKind.ask);
        ask += every;
      } else {
        add(y, 0.45, MiniKind.text);
      }
    }
    for (var index = _rows.length - 1; index >= 0; index--) {
      final row = _rows[index];
      final lines = row.shape.lines;
      if (lines.isEmpty) continue;
      final top = _topOf(index) + row.gap;
      final each = (_sums[index + 1] - _sums[index] - row.gap) / lines.length;
      // 一格裡擠好幾行時一次跳過，不必每一行都看。
      final skip = math.max(1, (pitch / math.max(1e-6, each * scale)).floor());
      for (var line = 0; line < lines.length; line += skip) {
        if (!add((top + (line + 0.5) * each) * scale, lines[line], row.kind, same: line > 0)) break;
      }
    }
    return out;
  }
}
