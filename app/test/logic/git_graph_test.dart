// 搬自 web/src/gitGraph.test.ts：同一批案例、同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/git_graph.dart';

({String hash, List<String> parents}) commit(String hash, [List<String> parents = const []]) =>
    (hash: hash, parents: parents);

/// 一列畫成文字：節點欄、上半段、下半段（from>to），方便一眼看出形狀。
(int, String, String) shape(GraphRow row) => (
  row.lane,
  row.up.map((edge) => '${edge.from}>${edge.to}').join(' '),
  row.down.map((edge) => '${edge.from}>${edge.to}').join(' '),
);

void main() {
  group('提交圖的線道', () {
    test('一條直線的歷史都在第一欄', () {
      final (:rows, :state) = layoutGraph([
        commit('c', ['b']),
        commit('b', ['a']),
        commit('a'),
      ]);
      expect(rows.map(shape), [(0, '', '0>0'), (0, '0>0', '0>0'), (0, '0>0', '')]);
      expect(state.lanes, isEmpty);
    });

    test('分岔再合併：主線留在左邊，功能分支用第二欄，顏色不同', () {
      // M 合併了 F（功能分支）；C 是主線上的提交；兩邊都從 B 分出來。
      final rows = layoutGraph([
        commit('M', ['C', 'F']),
        commit('F', ['B']),
        commit('C', ['B']),
        commit('B', ['A']),
        commit('A'),
      ]).rows;
      expect(rows.map(shape), [
        (0, '', '0>0 0>1'),
        (1, '0>0 1>1', '1>1 0>0'),
        // C 的 parent B 已經有右邊的欄在等：主線留在第一欄，第二欄在下半段併過來。
        (0, '0>0 1>1', '0>0 1>0'),
        (0, '0>0', '0>0'),
        (0, '0>0', ''),
      ]);
      expect(rows[0].color, isNot(rows[1].color));
      expect(rows.map((row) => row.width), [2, 2, 2, 1, 1]);
    });

    test('兩個沒合併的分支在共同的祖先收攏', () {
      final rows = layoutGraph([
        commit('X', ['B']),
        commit('Y', ['B']),
        commit('B'),
      ]).rows;
      expect(rows.map(shape), [(0, '', '0>0'), (1, '0>0', '1>0 0>0'), (0, '0>0', '')]);
    });

    test('空出來的欄給下一個新分支用', () {
      final rows = layoutGraph([
        commit('M', ['A', 'F']),
        commit('F', ['A']),
        commit('N', ['A']),
        commit('A'),
      ]).rows;
      // F 併回 A 之後第二欄空出來，N（另一個分支的最新提交）用回第二欄。
      expect(rows.map((row) => row.lane), [0, 1, 1, 0]);
    });

    test('分批算的結果和一次算完一樣，前面的批次不重算', () {
      final all = [
        commit('M', ['C', 'F']),
        commit('F', ['B']),
        commit('C', ['B']),
        commit('B', ['A']),
        commit('A'),
      ];
      final cache = GraphCache();
      final first = all.sublist(0, 2);
      final second = all.sublist(2);
      final once = cache.layout([first]);
      final twice = cache.layout([first, second]);
      expect(twice.map(shape), layoutGraph(all).rows.map(shape));
      expect(twice[0], same(once[0]));
    });
  });
}
