// 會話欄的「选择多个」（lib/logic/selection.dart）：網頁端寫在 Sidebar.tsx、SelectionBar.tsx 的元件裡、沒有 vitest
// 案例，這裡照它的程式寫：點選、Shift 點選、整個資料夾、全選，動作列的按鈕與各自處理的會話，處理完還選著哪些。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/selection.dart';
import 'package:tap_code/logic/session_list.dart';

Session make(String id, [Json patch = const {}]) => Session.fromJson({
  'id': id,
  'projectId': 'p',
  'title': id,
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  ...patch,
});

void main() {
  group('点选', () {
    test('点一下切换这一列', () {
      expect(toggleRow({}, 'a'), {'a'});
      expect(toggleRow({'a', 'b'}, 'a'), {'b'});
    });

    test('Shift 点选：从上次点的那一列到这一列都改成这一列的新状态', () {
      const order = ['a', 'b', 'c', 'd'];
      expect(toggleRow({'a'}, 'c', order: order, anchor: 'a', range: true), {'a', 'b', 'c'});
      // 这一列原本选着：整段取消。
      expect(toggleRow({'a', 'b', 'c', 'd'}, 'b', order: order, anchor: 'd', range: true), {'a'});
      // 找不到起点时只有这一列。
      expect(toggleRow({}, 'c', order: order, anchor: 'gone', range: true), {'c'});
    });

    test('整个资料夹：都选了就全部取消，不然全部选上；勾选框照选了几个', () {
      expect(toggleGroup({'x'}, ['a', 'b']), {'x', 'a', 'b'});
      expect(toggleGroup({'x', 'a'}, ['a', 'b']), {'x', 'a', 'b'});
      expect(toggleGroup({'x', 'a', 'b'}, ['a', 'b']), {'x'});
      expect(checkOf({'a'}, ['a', 'b']), Check.mixed);
      expect(checkOf({'a', 'b'}, ['a', 'b']), Check.on);
      expect(checkOf({'x'}, ['a', 'b']), Check.off);
      expect(checkOf({}, const []), Check.off);
    });

    test('全选、全不选', () {
      expect(everythingOf({'a', 'b'}, ['a', 'b']), isTrue);
      expect(everythingOf({}, const []), isFalse);
      expect(toggleAll({'a'}, ['a', 'b']), {'a', 'b'});
      expect(toggleAll({'a', 'b'}, ['a', 'b']), isEmpty);
    });
  });

  group('动作列', () {
    List<String> labels(List<BarItem> items) => [for (final item in items) item.label];

    test('选了执行中的：置顶、隐藏（先确认）、结束、删除；危险的排在最后、第一个隔开', () {
      final chosen = [make('a'), make('b')];
      final items = barItems(chosen, sessions: chosen, activeId: null);
      expect(labels(items), ['置顶', '隐藏', '结束', '删除']);
      final hide = items[1];
      expect(hide.danger, isTrue);
      expect(hide.confirm?.action, '结束并隐藏');
      expect(items[2].ids, ['a', 'b']);
      expect(items[3].confirm?.action, '结束并删除');
      final order = barOrder(items);
      expect([for (final entry in order) entry.apart], [false, true, false, false]);
    });

    test('选了已结束的：多一颗「恢复」，隐藏不必确认、跟一般动作排在一起', () {
      final chosen = [
        make('a', {'status': 'exited'}),
        make('b'),
      ];
      final items = barItems(chosen, sessions: chosen, activeId: null);
      expect(labels(items), ['置顶', '恢复', '隐藏', '结束', '删除']);
      expect(items[1].ids, ['a']);
      expect(items[1].title, '接着原来的对话重新开（1 个）');
      expect(items[3].ids, ['b']);
      final ended = [
        make('c', {'status': 'exited'}),
      ];
      final quiet = barItems(ended, sessions: ended, activeId: null);
      expect(labels(quiet), ['置顶', '恢复', '隐藏', '删除']);
      expect(quiet[2].danger, isFalse);
      expect(quiet[2].confirm, isNull);
      expect(quiet[3].confirm?.action, '删除');
      expect([for (final entry in barOrder(quiet)) entry.item.label], ['置顶', '恢复', '隐藏', '删除']);
      expect([for (final entry in barOrder(quiet)) entry.apart], [false, false, false, true]);
    });

    test('置顶只处理还没置顶的；选的都已置顶时按下去是取消置顶', () {
      final chosen = [
        make('a', {'pinnedAt': 5}),
        make('b'),
      ];
      final pin = barItems(chosen, sessions: chosen, activeId: null).first;
      expect(pin.action, BatchAction.pin);
      expect(pin.ids, ['b']);
      expect(pin.pressed, isFalse);
      final pinned = [
        make('a', {'pinnedAt': 5}),
        make('b', {'pinnedAt': 6}),
      ];
      final unpin = barItems(pinned, sessions: pinned, activeId: null).first;
      expect(unpin.action, BatchAction.unpin);
      expect(unpin.title, '取消置顶');
      expect(unpin.pressed, isTrue);
      expect(unpin.ids, ['a', 'b']);
    });

    test('删除连同它代表的旧纪录；没在选择时不处理任何会话；什么都没选时只有置顶、隐藏、删除', () {
      final old = make('old', {'status': 'exited', 'agentSessionId': 'c1', 'createdAt': 1});
      final now = make('new', {'status': 'exited', 'agentSessionId': 'c1', 'createdAt': 2, 'replaces': 'old'});
      final delete = barItems([now], sessions: [old, now], activeId: null).last;
      expect(delete.ids..sort(), ['new', 'old']);
      expect(barItems([now], sessions: [old, now], activeId: null, selecting: false).last.ids, isEmpty);
      expect(labels(barItems(const [], sessions: [old, now], activeId: null)), ['置顶', '隐藏', '删除']);
    });
  });

  test('处理完：全部做成了离开选择，部分失败时只留没做成的', () {
    expect(afterBatch(['a', 'b'], const BatchResult(done: ['a', 'b'], failed: [])), isNull);
    expect(
      afterBatch(['a', 'b', 'c'], const BatchResult(done: ['a'], failed: [(id: 'b', error: ''), (id: 'z', error: '')])),
      {'b'},
    );
  });

  test('动作列上面那一行与隐藏之后的提示', () {
    expect(selectionTitle(0), '选择会话');
    expect(selectionTitle(3), '已选 3 个');
    expect(selectionTitle(3, BatchAction.delete), '正在删除 3 个…');
    final list = [make('a'), make('b')];
    String title(Session session) => '会话 ${session.id}';
    expect(hiddenText(['a'], list, title), '已隐藏「会话 a」');
    expect(hiddenText(['a', 'b'], list, title), '已隐藏 2 个会话');
    expect(hiddenText(const [], list, title), isNull);
  });
}
