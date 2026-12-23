// 搬自 web/src/menuRisk.test.ts：危險的項目排到最後、收進「结束或删除…」那一層（預期值不改）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/menu_entry.dart';

MenuEntry safe(String id, {bool separated = false}) => MenuEntry(id: id, label: id, separated: separated);
MenuEntry risky(String id) => MenuEntry(
  id: id,
  label: '$id…',
  danger: MenuDanger(confirm: '$id？', action: id),
);

void main() {
  group('riskyLast', () {
    test('危险操作排到最后，前面一条分隔线；其他的照原本的顺序', () {
      final list = riskyLast([safe('keep'), safe('close'), risky('end'), safe('others')]);
      expect([for (final entry in list) entry.id], ['keep', 'close', 'others', 'end']);
      expect(list[3].separated, isTrue);
    });

    test('好几项危险操作：照原本的顺序排在最后，只有第一项前面有分隔线', () {
      final list = riskyLast([risky('hide'), safe('rename'), risky('delete')]);
      expect([for (final entry in list) entry.id], ['rename', 'hide', 'delete']);
      expect([for (final entry in list) entry.separated], [false, true, false]);
    });

    test('收起危险操作的那一列也排到最后', () {
      final group = dangerGroup('其他推送方式…', [risky('force')]);
      final list = riskyLast([group, safe('push')]);
      expect([for (final entry in list) entry.id], ['push', 'danger']);
    });

    test('没有危险操作、或都是危险操作（收起来的那一层）：照原本的样子', () {
      final plain = [safe('a'), safe('b', separated: true)];
      expect(riskyLast(plain), same(plain));
      final all = [risky('hide'), risky('end')];
      expect(riskyLast(all), same(all));
    });

    test('一般操作保持原本的对象（点击时认得出是哪一项）', () {
      final push = safe('push');
      expect(riskyLast([risky('force'), push])[0], same(push));
    });
  });

  group('dangerGroup', () {
    test('最后一列：前面有分隔线，下一层的标题是去掉「…」的名称，项目标红', () {
      final entry = dangerGroup('结束或删除…', [risky('end'), risky('delete')], lead: '会终止进程或删除记录。');
      expect(entry.separated, isTrue);
      expect(entry.submenu?.title, '结束或删除');
      expect(entry.submenu?.lead, '会终止进程或删除记录。');
      expect(entry.submenu?.risky, isTrue);
      expect([for (final item in entry.submenu?.items ?? const <MenuEntry>[]) item.id], ['end', 'delete']);
    });
  });
}
