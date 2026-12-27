// 會話的織帶（純邏輯）：Agent 做的每一步是一段緯線，一輪工作織成一條帶子。
//
// 讀檔是紗的本色，改檔是靛藍斜紋，運行是青色山形，搜尋是綠色緞紋，思考是淡紫，子代理是梅紅，失敗是從中間斷開的紅。
// 花的時間越久，那一段越寬（開平方，十分鐘的一步不會把其他步驟擠掉）。
import 'dart:math' as math;

import 'transcript.dart';
import 'yarn.dart';

/// 一步是哪一種線。
enum StitchKind { read, search, edit, run, think, agent, other, fail }

/// 織帶上的一段：對應第 [first] 到 [last] 步（步驟太多時幾步併成一段）。
class Stitch {
  const Stitch(this.kind, {this.ms, this.open = false});

  final StitchKind kind;
  final int? ms;

  /// 還在進行。
  final bool open;
}

/// 織好的一條帶子與每一段的位置（以紗計，右邊不含）。
class WovenRibbon {
  const WovenRibbon(this.cells, this.spans, this.signature);

  final YarnCells cells;
  final List<({int left, int right, int first, int last})> spans;

  /// 同樣的內容一定是同一個字串：圖片照它快取。
  final String signature;

  /// 點到第幾段；邊上是 null。
  ({int left, int right, int first, int last})? spanAt(double x) =>
      spans.where((s) => x >= s.left && x < s.right).firstOrNull;
}

StitchKind _kindOf(ToolStep step) => switch (step.name) {
  'Read' => StitchKind.read,
  'Edit' || 'MultiEdit' || 'Write' || 'NotebookEdit' => StitchKind.edit,
  'Grep' || 'Glob' || 'WebSearch' || 'WebFetch' => StitchKind.search,
  'Bash' || 'BashOutput' => StitchKind.run,
  'Agent' || 'Task' => StitchKind.agent,
  _ => StitchKind.other,
};

/// 把步驟換成一段一段的線。[live] 是這段步驟還在進行：沒有結果的那一步算進行中，不算失敗。
List<Stitch> stitchesOf(Iterable<Step> steps, {bool live = false}) => [
  for (final step in steps)
    switch (step) {
      ThinkingStep(:final ms) => Stitch(StitchKind.think, ms: ms),
      ToolStep(:final result) => Stitch(
        result != null && !result.ok ? StitchKind.fail : _kindOf(step),
        ms: switch ((step.at, result?.at)) {
          (final start?, final end?) when end > start => end - start,
          _ => null,
        },
        open: live && result == null,
      ),
    },
];

/// 織帶有幾條緯線（含上下兩條邊）。帶子是對話的附註，不能比一行字還高。
const int ribbonRows = 7;

/// 織成帶子，最寬 [maxWarps] 條紗。步驟太多放不下時，相鄰的幾步併成一段，裡面有失敗就顯示失敗。
WovenRibbon weaveRibbon(List<Stitch> stitches, WeaveDyes dyes, {required int maxWarps}) {
  const edge = 2, least = 3;
  final room = math.max(least, maxWarps - edge * 2);
  final per = math.max(1, (stitches.length * least / room).ceil());
  final parts = <({StitchKind kind, double want, int first, int last})>[
    for (var i = 0; i < stitches.length; i += per) _merge(stitches, i, math.min(stitches.length, i + per)),
  ];
  final total = parts.fold(0.0, (sum, p) => sum + p.want);
  final scale = total > room ? (room - parts.length * least) / math.max(1, total - parts.length * least) : 1.0;
  final spans = <({int left, int right, int first, int last})>[];
  var at = edge.toDouble();
  for (final p in parts) {
    final left = at.round();
    at += scale == 1 ? p.want : least + (p.want - least) * scale;
    spans.add((left: left, right: math.max(left + 1, at.round()), first: p.first, last: p.last));
  }
  final width = math.min(math.max(maxWarps, edge * 2 + least), (spans.lastOrNull?.right ?? edge) + edge);
  final cells = YarnCells(width, ribbonRows, dyes);
  final rim = dyes.thread, linenA = dyes.linenA.packed, linenB = dyes.linenB.packed;
  for (var y = 0; y < ribbonRows; y++) {
    for (var x = 0; x < width; x++) {
      final hem = y == 0 || y == ribbonRows - 1;
      cells.set(x, y, hem || (x + y).isOdd, weft: hem ? rim.packed : linenB, warp: linenA);
    }
  }
  final key = StringBuffer(dyes.dark ? 'd' : 'l')..write(rim.packed.toRadixString(16));
  for (final (i, s) in spans.indexed) {
    final kind = parts[i].kind,
        c = _dyeOf(kind, dyes),
        warp = mixWeaveRgb(c, dyes.linenA, dyes.dark ? 0.3 : 0.46).packed;
    // 段與段之間露出一條淡色的經線，像緯線換色時收的那一針
    final seam = mixWeaveRgb(c, dyes.white, 0.6).packed;
    final middle = (s.left + s.right - 1) / 2;
    key.write('${kind.index}${s.right - s.left}.');
    for (var y = 1; y < ribbonRows - 1; y++) {
      for (var x = s.left; x < s.right; x++) {
        if (x == s.left && s.right - s.left > 3) {
          cells.set(x, y, false, warp: seam);
        } else if (kind == StitchKind.fail && s.right - s.left > 4 && (x - middle).abs() < 1.6) {
          cells.set(x, y, (x + y).isOdd, weft: linenB, warp: linenA);
        } else {
          cells.set(x, y, _weftUp(kind, x - s.left, y), weft: c.packed, warp: warp);
        }
      }
    }
  }
  return WovenRibbon(cells, spans, key.toString());
}

({StitchKind kind, double want, int first, int last}) _merge(List<Stitch> stitches, int from, int to) {
  var kind = stitches[from].kind, longest = -1, want = 0.0;
  for (var i = from; i < to; i++) {
    final s = stitches[i], ms = s.ms ?? 0;
    want += math.max(5, 4 + math.sqrt(ms / 1000) * 1.5);
    if (kind == StitchKind.fail) continue;
    if (s.kind == StitchKind.fail || ms > longest) {
      kind = s.kind;
      longest = ms;
    }
  }
  return (kind: kind, want: want, first: from, last: to - 1);
}

WeaveRgb _dyeOf(StitchKind kind, WeaveDyes dyes) => switch (kind) {
  StitchKind.read => dyes.linenB,
  StitchKind.other => mixWeaveRgb(dyes.linenB, dyes.linenA, dyes.dark ? 0.4 : 1),
  StitchKind.search => mixWeaveRgb(dyes.member[6], dyes.linenB, 0.35),
  StitchKind.edit => stitchIndigo(dyes),
  StitchKind.run => dyes.member[7],
  StitchKind.think => mixWeaveRgb(dyes.member[2], dyes.linenB, 0.45),
  StitchKind.agent => dyes.member[5],
  StitchKind.fail => dyes.red,
};

/// 改檔的靛藍：不跟著主題換，跟成員色一樣是固定的染料。
WeaveRgb stitchIndigo(WeaveDyes dyes) => dyes.dark ? const WeaveRgb(134, 158, 226) : const WeaveRgb(66, 82, 164);

bool _weftUp(StitchKind kind, int x, int y) => switch (kind) {
  StitchKind.read => (x + y).isOdd,
  StitchKind.other => (x ~/ 2 + y).isOdd,
  StitchKind.search => (x + 2 * y) % 5 != 0,
  StitchKind.edit => (x + y) % 4 < 3,
  StitchKind.run => ((x % 8 < 4 ? x % 8 : 7 - x % 8) - y) % 4 < 3,
  StitchKind.think => x % 3 != 0,
  StitchKind.agent => (x % 8 - 4).abs() + (y % 8 - 4).abs() != 3,
  StitchKind.fail => (x + y * 2) % 5 != 0,
};
