// 對話搜尋的簡繁對照（lib/plugins/lang_convert/folding.dart，照 plugins/default/lang-convert/src/folding.ts）：從字典的
// STCharacters 建「繁 → 简」，只收一個字對一個字的，一個繁體字對到好幾個簡體字時取第一個；整份字典讀得出來。
// 對照表接上之後，對話搜尋載入一次，載好了通知（state/search_folding.dart）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/chat_find.dart';
import 'package:tap_code/plugins/lang_convert/folding.dart';
import 'package:tap_code/state/search_folding.dart';

void main() {
  test('STCharacters 建出「繁 → 简」', () {
    final map = foldingFrom('历 歷 曆|发 發 髮|干 乾 幹|台 臺 檯|后 後|裡 裏|後 后');
    expect(map['歷'], '历');
    // 只取每一條的第一個繁體字。
    expect(map.containsKey('曆'), isFalse);
    expect(map['發'], '发');
    expect(map['後'], '后');
    // 簡繁同形的不收；先出現的那一條優先。
    expect(map.containsKey('后'), isTrue);
    expect(map['裏'], '裡');
  });

  test('整份字典讀得出來：常用的繁體字對到簡體字', () async {
    final map = await loadZhFolding();
    expect(map['體'], '体');
    expect(map['說'], '说');
    expect(map['錄'], '录');
    expect(foldText('記錄說明', map), '记录说明');
  });

  test('接上對照表之後才算能分簡繁；載好了通知，搜尋的正規化照它換', () async {
    final folding = SearchFolding();
    expect(folding.canFold, isFalse);
    expect(await folding.load(), isFalse);
    var notified = 0;
    folding.addListener(() => notified++);
    Future<Map<String, String>> load() async => {'體': '体'};
    folding.set(load);
    expect(folding.canFold, isTrue);
    expect(folding.map, isNull);
    expect(await folding.load(), isTrue);
    expect(folding.map, {'體': '体'});
    // 同一個方法再接一次不重來。
    folding.set(load);
    expect(folding.map, isNotNull);
    expect(notified, 2);
    // 載入失敗：只是不分簡繁，下次再試。
    var tries = 0;
    folding.set(() async {
      tries++;
      throw StateError('读不到');
    });
    expect(await folding.load(), isFalse);
    expect(await folding.load(), isFalse);
    expect(tries, 2);
  });
}
