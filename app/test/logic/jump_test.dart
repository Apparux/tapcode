// 搬自 web/src/jump.test.ts：同一批案例、同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/jump.dart';
import 'package:tap_code/logic/transcript.dart';

void main() {
  final items = <Item>[
    UserItem(key: 'u1', uuid: 'id-u1', at: 1000, text: '第一轮'),
    StepsItem(key: 's1', at: 2000, steps: const []),
    AssistantItem(key: 'a1', uuid: 'id-a1', at: 3000, text: '回复一'),
    UserItem(key: 'u2', at: 10000, text: '第二轮'),
    AssistantItem(key: 'a2', at: 12000, text: '回复二'),
  ];

  group('跳到搜尋結果的那一處', () {
    test('有 uuid 照 uuid 找', () {
      expect(searchJumpKey(items, (uuid: 'id-a1', at: 99999, kind: 'reply')), 'a1');
    });
    test('沒有 uuid 照時間找同一種的最接近的', () {
      expect(searchJumpKey(items, (uuid: null, at: 10400, kind: 'prompt')), 'u2');
      expect(searchJumpKey(items, (uuid: null, at: 11500, kind: 'reply')), 'a2');
    });
    test('改檔案的那一處跳到那一輪的提問', () {
      expect(searchJumpKey(items, (at: 2500, kind: 'edit', uuid: 'x')), 'u1');
      expect(searchJumpKey(items, (uuid: null, at: 11000, kind: 'edit')), 'u2');
    });
    test('在讀到的內容之前：要先往前讀', () {
      expect(searchJumpKey(items, (uuid: null, at: -5000, kind: 'prompt')), 'older');
      expect(searchJumpKey([], (uuid: null, at: 100, kind: 'prompt')), isNull);
    });
  });
}
