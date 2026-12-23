// 語言轉換插件存在伺服器上的設定（lib/plugins/lang_convert/settings.dart）：照 plugins/default/lang-convert/src/zhtw/settings.ts
// 每一項的 parse、serialize（網頁端讀得懂 App 存的）、sync.ts 的整份送上去，與 main.ts 的設定頁摘要。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/plugins/lang_convert/load.dart';
import 'package:tap_code/plugins/lang_convert/settings.dart';

void main() {
  test('轉換方向：不認得、兩邊一樣時照預設；跟預設一樣不存', () {
    expect(parsePair(null), defaultZhPair);
    expect(parsePair('{"from":"tw","to":"cn"}'), (from: 'tw', to: 'cn'));
    expect(parsePair('{"from":"tw","to":"tw"}'), defaultZhPair);
    expect(parsePair('{"from":"xx","to":"cn"}'), defaultZhPair);
    expect(parsePair('壞掉的'), defaultZhPair);
    expect(encodePair(defaultZhPair), isNull);
    expect(encodePair((from: 'cn', to: 'hk')), '{"from":"cn","to":"hk"}');
    expect(isTaiwanPair(defaultZhPair), isTrue);
    expect(isTaiwanPair((from: 'cn', to: 'hk')), isFalse);
  });

  test('寫法、同步預覽（全新關、既有未存過開、存過照存）、發送前自動轉換', () {
    expect(parseStyle('formal'), 'formal');
    expect(parseStyle('別的'), 'everyday');
    expect(encodeStyle('everyday'), isNull);
    expect(encodeStyle('formal'), 'formal');

    // 全新安裝尚未有 settings.json（null）或明確存 preview: '0'：同步預覽為關閉。
    expect(parsePreview(null), isFalse);
    expect(const ZhTwSettings().preview, isFalse);
    expect(const ZhSettingValues().preview, isFalse);
    expect(ZhTwSettings.fromJson(null).preview, isFalse);
    expect(ZhSettingValues.fromServer(null).preview, isFalse);
    expect(ZhTwSettings.fromJson(const {'preview': '0'}).preview, isFalse);
    expect(ZhSettingValues.fromServer(const {'preview': '0'}).preview, isFalse);

    // 有設定但沒有 preview 鍵（包含舊版 App 開啟預覽時移除 preview 鍵留下的 `{}`，或既有設定未帶該鍵）：從未明確存過，
    // 一律關閉，與全新安裝相同。
    expect(ZhTwSettings.fromJson(const {}).preview, isFalse);
    expect(ZhSettingValues.fromServer(const {}).preview, isFalse);
    expect(ZhTwSettings.fromJson(const {'style': 'formal'}).preview, isFalse);
    expect(ZhSettingValues.fromServer(const {'personal': '[["软件","軟體"]]'}).preview, isFalse);

    // 已明確存過 preview 的（'1' 或 '0'）：照存的值。
    expect(parsePreview('1'), isTrue);
    expect(parsePreview('0'), isFalse);
    expect(ZhTwSettings.fromJson(const {'preview': '1'}).preview, isTrue);
    expect(ZhTwSettings.fromJson(const {'style': 'formal', 'preview': '0'}).preview, isFalse);
    expect(ZhSettingValues.fromServer(const {'preview': '1'}).preview, isTrue);
    expect(ZhSettingValues.fromServer(const {'personal': '[]', 'preview': '0'}).preview, isFalse);
    expect(encodePreview(true), '1');
    expect(encodePreview(false), '0');

    expect(parseSendDefaults('{"claude":true}'), (claude: true, codex: false));
    expect(parseSendDefaults(null), (claude: false, codex: false));
    expect(encodeSendDefaults((claude: false, codex: false)), isNull);
    expect(encodeSendDefaults((claude: false, codex: true)), '{"claude":false,"codex":true}');
  });

  test('個人詞庫：照加入的順序，空的原文、壞掉的項目不要', () {
    expect(parsePersonal('[["软件","軟體"],["","x"],["a"],[1,2],["视频","影片"]]'), [('软件', '軟體'), ('视频', '影片')]);
    expect(parsePersonal('{}'), isEmpty);
    expect(encodePersonal(const []), isNull);
    expect(encodePersonal(const [('软件', '軟體')]), '[["软件","軟體"]]');
  });

  test('App 存的設定，輸入卡照同一套讀', () {
    const values = ZhSettingValues(
      convertOnSend: (claude: true, codex: false),
      style: 'formal',
      preview: false,
      personal: [('软件', '軟體')],
    );
    final merged = mergeZhSettings({'picks': '{"a":{"b":1}}', 'style': 'formal'}, values, ZhSetting.values);
    // 設定頁沒有的點選紀錄留著；跟預設一樣的方向不存。
    expect(merged['picks'], '{"a":{"b":1}}');
    expect(merged.containsKey('pair'), isFalse);
    final read = ZhTwSettings.fromJson(merged);
    expect(read.style.name, 'formal');
    expect(read.preview, isFalse);
    expect(read.convertOnSend['claude'], isTrue);
    expect(read.personal, {'软件': '軟體'});
    expect(ZhSettingValues.fromServer(merged).personal, [('软件', '軟體')]);
  });

  test('只換掉改過的幾項；改回預設的拿掉', () {
    final merged = mergeZhSettings(
      {'style': 'formal', 'preview': '0'},
      const ZhSettingValues(style: 'everyday', preview: false),
      [ZhSetting.style],
    );
    expect(merged, {'preview': '0'});
  });

  test('兩個值一樣：個人詞庫比內容', () {
    expect(sameZhValue(const [('a', 'b')], [('a', 'b')]), isTrue);
    expect(sameZhValue(const [('a', 'b')], const [('a', 'c')]), isFalse);
    expect(sameZhValue((claude: true, codex: false), (claude: true, codex: false)), isTrue);
  });

  test('設定頁的摘要（main.ts 的 summary）', () {
    String name(String agent) => agent == 'claude' ? 'Claude Code' : 'Codex';
    expect(zhSettingsSummary(const ZhSettingValues(), name), ['简体 → 繁体', '手动转换']);
    expect(
      zhSettingsSummary(
        const ZhSettingValues(
          pair: (from: 'cn', to: 'hk'),
          convertOnSend: (claude: true, codex: true),
          personal: [('a', 'b'), ('c', 'd')],
        ),
        name,
      ),
      ['简体 → 港式繁体', 'Claude Code、Codex 自动', '2 个词'],
    );
  });

  // 照 settings.test.ts 的「remembers changes on this device」「counts how often a wording was picked」：App 直接改伺服器上的
  // 那一份（原字跟網頁端 localStorage 的一樣），改回預設就拿掉那個鍵。
  test('輸入卡上改的設定：寫法、同步預覽、個人詞庫；改回預設不留下鍵', () {
    var settings = withZhRaw(null, 'style', 'formal');
    settings = withZhRaw(settings, 'preview', '0');
    settings = withZhPersonal(settings, '项目', '項目');
    expect(settings, {'style': 'formal', 'preview': '0', 'personal': '[["项目","項目"]]'});
    settings = withZhRaw(settings, 'style', null);
    settings = withZhRaw(settings, 'preview', null);
    settings = withZhPersonal(settings, '项目', null);
    expect(settings, isEmpty);
    // 已經有的詞換掉寫法、留在原位；拿掉沒有的詞不動。
    settings = withZhPersonal(withZhPersonal({'picks': '{}'}, '原生态', '道地'), '类型', '型別');
    settings = withZhPersonal(settings, '原生态', '原生態');
    expect(settings['personal'], '[["原生态","原生態"],["类型","型別"]]');
    expect(withZhPersonal(settings, '没有', null), settings);
  });

  test('點選紀錄：同一個原文選同一種寫法第幾次；讀不懂的舊值當成沒有', () {
    var picked = withZhPick(null, '项目', '項目');
    expect(picked.count, 1);
    picked = withZhPick(picked.settings, '项目', '項目');
    expect(picked.count, 2);
    picked = withZhPick(picked.settings, '项目', '計畫');
    expect(picked.count, 1);
    picked = withZhPick(picked.settings, '类型', '型別');
    expect(picked.count, 1);
    expect(parsePicks(picked.settings['picks'] as String), {
      '项目': {'項目': 2, '計畫': 1},
      '类型': {'型別': 1},
    });
    expect(parsePicks('{not json'), isEmpty);
    expect(withZhPick({'picks': '[1,2]'}, '项目', '項目').count, 1);
  });
}
