// 提交圖的線道（參考 IntelliJ 的 Git log 與 `git log --graph`）：提交依 `--date-order` 由新到舊，每一欄（lane）記著接下來
// 等的是哪個提交。每一列分上下兩半：上半段是從上緣到節點那一高度的線，下半段是從節點高度到下緣的線；相鄰兩列在交界處
// 的欄位剛好接上。純函式，分批載入時把上一批的狀態傳進來接著算。對應 web/src/gitGraph.ts；測試在
// test/logic/git_graph_test.dart（搬自 gitGraph.test.ts）。

/// 一段線：從 from 欄到 to 欄（同一欄就是直線）。
typedef Edge = ({int from, int to, int color});

class GraphRow {
  const GraphRow({required this.lane, required this.color, required this.up, required this.down, required this.width});

  /// 節點在第幾欄。
  final int lane;
  final int color;

  /// 上半段：上緣的 from 欄到節點高度的 to 欄。
  final List<Edge> up;

  /// 下半段：節點高度的 from 欄到下緣的 to 欄。
  final List<Edge> down;

  /// 這一列用到幾欄。
  final int width;
}

class GraphState {
  const GraphState({this.lanes = const [], this.colors = const [], this.next = 0});

  /// 每一欄接下來等的提交；null 是空出來的欄。
  final List<String?> lanes;

  /// 每一欄的顏色編號（分支第一次出現時依序給）。
  final List<int> colors;
  final int next;
}

/// 第一批的起點：固定同一個物件，快取才認得出「前面沒變」。
const _start = GraphState();

({List<GraphRow> rows, GraphState state}) layoutGraph(
  List<({String hash, List<String> parents})> commits, [
  GraphState start = _start,
]) {
  final lanes = [...start.lanes];
  final colors = [...start.colors];
  var next = start.next;
  final rows = <GraphRow>[];
  int free() {
    final index = lanes.indexOf(null);
    return index < 0 ? lanes.length : index;
  }

  void put(int index, String? hash, [int? color]) {
    while (lanes.length <= index) {
      lanes.add(null);
      colors.add(0);
    }
    lanes[index] = hash;
    if (color != null) colors[index] = color;
  }

  for (final commit in commits) {
    var lane = lanes.indexOf(commit.hash);
    // 沒有欄在等它：分支的最新提交，開一欄新的。
    final tip = lane < 0;
    if (tip) {
      lane = free();
      put(lane, commit.hash, next++);
    }
    final color = colors[lane];
    final up = <Edge>[];
    for (final (index, hash) in lanes.indexed) {
      if (hash == null) continue;
      if (hash != commit.hash) {
        up.add((from: index, to: index, color: colors[index]));
      } else if (!(tip && index == lane)) {
        up.add((from: index, to: lane, color: colors[index]));
      }
    }
    // 其他也在等這個提交的欄（從這裡分岔出去的分支）收進節點，空出來。
    for (var index = 0; index < lanes.length; index++) {
      if (lanes[index] == commit.hash && index != lane) lanes[index] = null;
    }

    final down = <Edge>[];
    // 節點往下接到的欄（不再畫直通的線）、這一列才開的欄（只有從節點來的線）、下半段併進別欄的欄（不畫直通的線）。
    final fromNode = <int>{};
    final opened = <int>{};
    final merged = <int>{};
    final first = commit.parents.firstOrNull;
    if (first == null) {
      lanes[lane] = null;
    } else {
      final claimed = lanes.indexOf(first);
      if (claimed < 0) {
        lanes[lane] = first;
        down.add((from: lane, to: lane, color: color));
        fromNode.add(lane);
      } else if (claimed > lane) {
        // 第一個 parent 已經有右邊的欄在等：主線留在左邊這一欄，右邊那欄在下半段併過來。
        lanes[lane] = first;
        lanes[claimed] = null;
        down.add((from: lane, to: lane, color: color));
        down.add((from: claimed, to: lane, color: colors[claimed]));
        fromNode.add(lane);
        merged.add(claimed);
      } else {
        lanes[lane] = null;
        down.add((from: lane, to: claimed, color: colors[claimed]));
        fromNode.add(claimed);
      }
    }
    for (final parent in commit.parents.skip(1)) {
      var target = lanes.indexOf(parent);
      if (target < 0) {
        target = free();
        put(target, parent, next++);
        opened.add(target);
      }
      if (fromNode.contains(target)) continue;
      down.add((from: lane, to: target, color: colors[target]));
      fromNode.add(target);
    }
    for (final (index, hash) in lanes.indexed) {
      if (hash == null || index == lane || opened.contains(index) || merged.contains(index)) continue;
      down.add((from: index, to: index, color: colors[index]));
    }
    while (lanes.isNotEmpty && lanes.last == null) {
      lanes.removeLast();
      colors.removeLast();
    }
    var width = lane + 1;
    for (final edge in [...up, ...down]) {
      if (edge.from + 1 > width) width = edge.from + 1;
      if (edge.to + 1 > width) width = edge.to + 1;
    }
    rows.add(GraphRow(lane: lane, color: color, up: up, down: down, width: width));
  }
  return (rows: rows, state: GraphState(lanes: lanes, colors: colors, next: next));
}

/// 分批載入時逐批接著算：每一批的結果依那一批的物件記住，後面多一批時前面的不重算。
class GraphCache {
  final _pages = Expando<({List<GraphRow> rows, GraphState state, GraphState from})>();

  List<GraphRow> layout(List<List<({String hash, List<String> parents})>> pages) {
    var state = _start;
    final rows = <GraphRow>[];
    for (final page in pages) {
      var result = _pages[page];
      if (result == null || !identical(result.from, state)) {
        final laid = layoutGraph(page, state);
        result = (rows: laid.rows, state: laid.state, from: state);
        _pages[page] = result;
      }
      rows.addAll(result.rows);
      state = result.state;
    }
    return rows;
  }
}
