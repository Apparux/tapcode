// 「搜索会话与操作」的篩選（web/src/Palette.tsx 的 matches）：網頁端沒有單獨的測試，這裡照它的寫法補。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/palette.dart';

void main() {
  test('打的字拆成小寫的詞', () {
    expect(paletteWords('  New   Session '), ['new', 'session']);
    expect(paletteWords(''), isEmpty);
  });

  test('名稱、說明、關鍵字裡每個詞都找得到才算', () {
    expect(paletteMatch(paletteWords('xin'), label: '新会话', keywords: 'new session xin'), isTrue);
    expect(paletteMatch(paletteWords('搜索 全文'), label: '搜索所有对话', keywords: 'search 全文 搜索'), isTrue);
    expect(paletteMatch(paletteWords('搜索 用量'), label: '搜索所有对话', keywords: 'search 全文 搜索'), isFalse);
    expect(paletteMatch(paletteWords('web'), label: '升级 React', detail: 'Claude Code · web-app'), isTrue);
    expect(paletteMatch([], label: '新会话'), isTrue);
  });

  test('只在搜尋時出現的項目沒打字時不列', () {
    expect(paletteMatch([], label: '外观', detail: '设置 · 主题、字体', searchOnly: true), isFalse);
    expect(paletteMatch(paletteWords('外观'), label: '外观', searchOnly: true), isTrue);
  });

  test('上下鍵繞回另一頭', () {
    expect(paletteStep(0, -1, 5), 4);
    expect(paletteStep(4, 1, 5), 0);
    expect(paletteStep(0, 1, 0), 0);
  });
}
