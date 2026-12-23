// 搬自 web/src/tabs.test.ts 與 plans.test.ts 的 tabEntries（同樣的預期值）；另加標籤的寬度（tabWidths，數字是網頁端在
// 1280×860 量的）與拖動排序的換算（tabDrag、tabShift、tabMoveIndex，照 TabBar.tsx 的 move、offset、end）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/tabs.dart';

TabState tabs(List<String> ids, [String? preview]) => TabState(ids, preview);

Session make(String id, [Map<String, Object?> patch = const {}]) => Session.fromJson({
  'id': id,
  'projectId': 'p',
  'title': id,
  'agent': 'claude',
  'executable': 'claude',
  'args': <String>[],
  'createdAt': 1,
  'status': 'running',
  'exitCode': null,
  ...patch,
});
Map<String, Object?> tag(String plan, [String id = 'g1']) => {'id': id, 'plan': plan, 'plans': 3};
Map<String, Object?> lead([String id = 'g1']) => {'id': id, 'plan': '', 'plans': 2, 'lead': true, 'brief': '统筹一下'};

List<String> idsOf(List<Session> sessions) => [for (final session in sessions) session.id];

void main() {
  group('openTab', () {
    test('單擊打開的每個會話各自一個標籤，不取代別的', () {
      var state = openTab(tabs(['a']), 'b', after: 'a');
      expect(state, tabs(['a', 'b']));
      state = openTab(state, 'c', after: 'b');
      expect(state, tabs(['a', 'b', 'c']));
    });

    test('放在目前標籤的右邊', () {
      expect(openTab(tabs(['a', 'b', 'c']), 'd', after: 'a'), tabs(['a', 'd', 'b', 'c']));
      expect(openTab(tabs(['a']), 'd', after: 'x'), tabs(['a', 'd']));
    });

    test('以前存下的預覽標籤，打開別的會話時一併固定', () {
      expect(openTab(tabs(['a', 'p'], 'p'), 'n', after: 'p'), tabs(['a', 'p', 'n']));
    });

    test('已經開著就不動', () {
      final state = tabs(['a', 'b']);
      expect(openTab(state, 'a'), same(state));
      expect(openTab(tabs(['a', 'b'], 'b'), 'b'), tabs(['a', 'b']));
    });

    test('超過上限時關掉最久沒看的，不關正在打開的', () {
      final state = openTab(tabs(['a', 'b', 'c']), 'd', after: 'c', recent: ['c', 'a', 'b'], limit: 3);
      expect(state.ids, ['a', 'c', 'd']);
      // 不在最近清單裡的算最舊。
      expect(openTab(tabs(['a', 'b']), 'c', recent: ['a'], limit: 2).ids, ['a', 'c']);
    });
  });

  group('其他操作', () {
    test('固定預覽標籤', () {
      expect(keepTab(tabs(['a', 'b'], 'b'), 'b'), tabs(['a', 'b']));
      final state = tabs(['a', 'b'], 'b');
      expect(keepTab(state, 'a'), same(state));
    });

    test('關掉標籤時接著看右邊的，沒有就左邊的', () {
      final closed = closeTab(tabs(['a', 'b', 'c'], 'b'), 'b');
      expect(closed.state, tabs(['a', 'c']));
      expect(closed.next, 'c');
      expect(closeTab(tabs(['a', 'b']), 'b').next, 'a');
      final last = closeTab(tabs(['a']), 'a');
      expect(last.state, tabs([]));
      expect(last.next, isNull);
    });

    test('關閉其他與右側', () {
      expect(closeOthers(tabs(['a', 'b', 'c'], 'c'), 'b'), tabs(['b']));
      expect(closeRight(tabs(['a', 'b', 'c'], 'c'), 'b'), tabs(['a', 'b']));
      expect(closeRight(tabs(['a', 'b', 'c'], 'a'), 'b'), tabs(['a', 'b'], 'a'));
    });

    test('拖動排序，拖過的預覽標籤會固定', () {
      expect(moveTab(tabs(['a', 'b', 'c'], 'c'), 'c', 0), tabs(['c', 'a', 'b']));
      expect(moveTab(tabs(['a', 'b', 'c']), 'a', 9), tabs(['b', 'c', 'a']));
    });

    test('恢復的新執行原地取代舊標籤', () {
      expect(replaceTab(tabs(['a', 'old', 'c'], 'old'), 'old', 'new'), tabs(['a', 'new', 'c']));
      // 新的已經被打開過（例如預覽）：只留原位置那一個。
      expect(replaceTab(tabs(['a', 'old', 'new'], 'new'), 'old', 'new'), tabs(['a', 'new']));
    });

    test('刪掉或隱藏的會話移除標籤；沒變時回傳原物件', () {
      expect(pruneTabs(tabs(['a', 'b', 'c'], 'b'), (id) => id != 'b'), tabs(['a', 'c']));
      final state = tabs(['a']);
      expect(pruneTabs(state, (_) => true), same(state));
    });
  });

  group('一組方案的標籤一起處理', () {
    test('一起關掉：接著看關掉的那幾個右邊那個，沒有就左邊', () {
      final both = closeTabs(tabs(['x', 'a', 'y', 'b', 'z']), ['a', 'b']);
      expect(both.state, tabs(['x', 'y', 'z']));
      expect(both.next, 'z');
      final left = closeTabs(tabs(['x', 'a', 'b']), ['a', 'b']);
      expect(left.state, tabs(['x']));
      expect(left.next, 'x');
      final all = closeTabs(tabs(['a', 'b']), ['a', 'b']);
      expect(all.state, tabs([]));
      expect(all.next, isNull);
      // 沒開著的不算。
      final same_ = tabs(['x']);
      final none = closeTabs(same_, ['a']);
      expect(none.state, same(same_));
      expect(none.next, isNull);
    });

    test('只留下幾個', () {
      expect(keepTabs(tabs(['x', 'a', 'y', 'b'], 'y'), ['a', 'b']), tabs(['a', 'b']));
      final state = tabs(['a', 'b']);
      expect(keepTabs(state, ['a', 'b', 'c']), same(state));
    });

    test('一起移動：照拿掉它們之後的位置放回去，保持原本的先後', () {
      expect(moveTabs(tabs(['a', 'x', 'b', 'y', 'z']), ['b', 'a'], 3), tabs(['x', 'y', 'z', 'a', 'b']));
      expect(moveTabs(tabs(['x', 'y', 'a', 'b']), ['a', 'b'], 0), tabs(['a', 'b', 'x', 'y']));
      expect(moveTabs(tabs(['x', 'a']), ['a'], 9), tabs(['x', 'a']));
    });
  });

  group('tabEntries（plans.test.ts）', () {
    test('merges the open tabs of a group into one, listing every plan of the group', () {
      final all = [
        make('a', {'compare': tag('A')}),
        make('b', {'compare': tag('B')}),
        make('c', {'compare': tag('C')}),
        make('x'),
        make('solo', {'compare': tag('A', 'g2')}),
      ];
      final open = [all[3], all[1], all[4], all[0]];
      final entries = tabEntries(open, all, 'b');
      expect(
        [
          for (final entry in entries)
            [entry.key, idsOf(entry.members), entry.plans == null ? null : idsOf(entry.plans!)],
        ],
        [
          [
            'x',
            ['x'],
            null,
          ],
          [
            'compare:g1',
            ['a', 'b'],
            ['a', 'b', 'c'],
          ],
          [
            'solo',
            ['solo'],
            null,
          ],
        ],
      );
    });

    test('標籤列：開著的收成一個，統籌排最前面', () {
      final sessions = [
        make('l', {'compare': lead(), 'createdAt': 9}),
        make('x', {'createdAt': 8}),
        make('a', {'compare': tag('A'), 'createdAt': 6}),
        make('b', {'compare': tag('B'), 'createdAt': 7}),
      ];
      final entries = tabEntries([sessions[2], sessions[0]], sessions, 'a');
      expect(
        [for (final entry in entries) idsOf(entry.members)],
        [
          ['l', 'a'],
        ],
      );
      expect(entries.first.lead?.id, 'l');
    });
  });

  group('標籤的寬度', () {
    const normal = (basis: tabBasis, min: tabMin);
    const plans = (basis: plansBasis, min: plansMin);

    test('放得下時照原本的寬', () {
      expect(tabWidths([normal, plans], 900, 2), [200, 264]);
    });

    test('放不下時按比例縮；縮到最小寬的停住，剩下的給其他的（網頁端：798 寬的一段、左右留 8）', () {
      expect(tabWidths([normal, normal, normal, plans, normal], 782, 2), [148, 148, 148, 182, 148]);
    });

    test('都還比最小寬大時一起按比例縮（新会话的標籤也是 200）', () {
      final widths = tabWidths([normal, normal, normal, plans, normal, normal], 952, 2);
      expect(widths[0], closeTo(149.05, 0.01));
      expect(widths[3], closeTo(196.75, 0.01));
    });

    test('連最小寬都放不下時都是最小寬（左右捲）', () {
      expect(tabWidths([normal, normal, normal, normal, normal, plans], 782, 2), [148, 148, 148, 148, 148, 160]);
    });
  });

  group('拖動排序', () {
    // 三個標籤：148 寬、隔 2。
    final rects = [(left: 8.0, right: 156.0), (left: 158.0, right: 306.0), (left: 308.0, right: 456.0)];

    test('不拖出第一個與最後一個標籤；中心越過哪幾個的中線就排到它們後面', () {
      expect(tabDrag(rects, 0, -40), (dx: 0.0, target: 0));
      expect(tabDrag(rects, 0, 80), (dx: 80.0, target: 0));
      expect(tabDrag(rects, 0, 160), (dx: 160.0, target: 1));
      // 一樣寬時拖到底，中心剛好落在最後一個的中線上：右邊的到了中線就算，排到最後（以前排到倒數第二個）。
      expect(tabDrag(rects, 0, 900), (dx: 300.0, target: 2));
      expect(tabDrag(rects, 2, -160), (dx: -160.0, target: 1));
      expect(tabDrag(rects, 2, -300), (dx: -300.0, target: 0));
    });

    test('被越過的往反方向挪一個標籤寬（加上空隙）', () {
      expect(tabShift(rects, 0, 2, 300, 0), 300);
      expect(tabShift(rects, 0, 2, 300, 1), -150);
      expect(tabShift(rects, 0, 2, 300, 2), -150);
      expect(tabShift(rects, 2, 0, -300, 0), 148);
      expect(tabShift(rects, 2, 1, -160, 0), 0);
    });

    test('放開時換成標籤清單裡的位置：一組方案算一項、整組一起移', () {
      final entries = [
        TabEntry(key: 'x', members: [make('x')]),
        TabEntry(key: 'compare:g1', members: [make('a'), make('b')]),
        TabEntry(key: 'y', members: [make('y')]),
      ];
      // 把 x 拖到最後：拿掉它之後，前面有那組方案（兩個）與 y。
      expect(tabMoveIndex(entries, 0, 2), 3);
      // 把 y 拖到最前面。
      expect(tabMoveIndex(entries, 2, 0), 0);
      // 把那組拖到 y 後面：前面有 x 與 y。
      expect(tabMoveIndex(entries, 1, 2), 2);
    });
  });

  test('存在偏好裡的那一份：重複的拿掉、預覽不在清單裡時是 null、讀不懂就當成沒有', () {
    expect(
      TabState.fromJson({
        'ids': ['a', 'b', 'a', 3],
        'preview': 'z',
      }),
      tabs(['a', 'b']),
    );
    expect(
      TabState.fromJson({
        'ids': ['a'],
        'preview': 'a',
      }),
      tabs(['a'], 'a'),
    );
    expect(TabState.fromJson('nope'), tabs([]));
    expect(TabState.fromJson(tabs(['a', 'b']).toJson()), tabs(['a', 'b']));
  });
}
