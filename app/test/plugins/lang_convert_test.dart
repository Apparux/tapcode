// 語言轉換插件的 Dart 版（lib/plugins/lang_convert/）：搬自 plugins/default/lang-convert/src/zhtw/ 的 engine.test.ts（全部
// 19 項）、taiwan-punctuation.test.ts（5 項）與 text.test.ts（全部 24 項：前半用小型的假轉換器驗證怎麼套用到草稿，後半用
// 真的引擎與字典驗證同步預覽跟實際轉換逐字相同），同樣的預期值；另加讀插件設定的 1 項。字典與規則讀
// assets/zhtw/zhtw.json（tool/zhtw.mjs 產生）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/plugins/lang_convert/engine.dart';
import 'package:tap_code/plugins/lang_convert/load.dart';
import 'package:tap_code/plugins/lang_convert/punctuation.dart';
import 'package:tap_code/plugins/lang_convert/text.dart';

Future<String> _read() => File('assets/zhtw/zhtw.json').readAsString();

/// 可點選的段落：原文 → 選項。
List<List<Object?>> _choices(ZhTwEngine engine, String text, [ConvertOptions options = const ConvertOptions()]) => [
  for (final piece in engine.pieces(text, options))
    if (piece.options != null) [piece.source, piece.options],
];

// 「U盘」→「隨身碟」用來測長度改變。
const _map = {'这': '這', '简': '簡', '体': '體', '数': '數', '据': '據', '说': '說'};
String _fake(String s) =>
    s.replaceAll('U盘', '隨身碟').replaceAllMapped(RegExp('[这简体数据说]'), (match) => _map[match[0]] ?? match[0]!);

void main() {
  late ZhTwEngine engine;
  setUpAll(() async {
    engine = await buildZhTwEngine(ZhTwData.fromJson((jsonDecode(await _read()) as Map).cast()), pause: false);
  });
  String convert(String text, [ConvertOptions options = const ConvertOptions()]) => engine.convert(text, options);

  group('zh-tw engine', () {
    test('載入後自我檢查用的句子轉得對（load.ts 的 selfTest）', () {
      expect(engine.convert('这个问题是什么'), '這個問題是什麼');
    });

    test('短短的簡體詞也轉：詞中間的簡體字、么／着／于／几 換掉的詞都算簡體', () {
      const cases = [
        ('什么', '什麼'),
        ('怎么样', '怎麼樣'),
        ('那么', '那麼'),
        ('几个', '幾個'),
        ('出租车', '計程車'),
        ('于是', '於是'),
        ('看着', '看著'),
        ('着急', '著急'),
      ];
      for (final (simplified, taiwan) in cases) {
        expect(engine.convert(simplified), taiwan);
      }
    });

    test('臺灣也這樣寫的不動：老么、么女、茶几、于（姓）', () {
      for (final text in ['老么', '么女', '茶几', '于丹', '老么在看著', '我們這麼做']) {
        expect(engine.convert(text), text);
      }
    });

    test('fixes the mistakes OpenCC made in real messages', () {
      expect(convert('你需要什么权限我给你'), '你需要什麼權限我給你');
      expect(convert('app有好多任务失败的通知，特别难看'), 'app有好多任務失敗的通知，特別難看');
      expect(convert('可以只处理官网订阅的认证类型'), '可以只處理官網訂閱的認證類型');
      expect(convert('我的这台服务器'), '我的這台伺服器');
    });

    test('never rewrites text that is already Traditional', () {
      for (final text in ['這個項目很重要，請把權限給我', '干擾和若干問題', '我們在台灣，這台伺服器', '支持你的決定，文件放在桌面', '皇后住在後宮']) {
        expect(convert(text), text);
        expect(convert(text, const ConvertOptions(style: ZhTwStyle.formal)), text);
      }
    });

    test('converts only the Simplified part of a mixed clause', () {
      expect(convert('這個项目的代码有问题'), '這個專案的程式碼有問題');
      // 「干」緊鄰繁體的「擾」，是繁體的詞，不動
      expect(convert('這個项目的干擾'), '這個專案的干擾');
    });

    test('converts words written alike in both scripts only when the draft is Simplified', () {
      expect(convert('保存'), '保存');
      expect(convert('保存', const ConvertOptions(assumeSimplified: true)), '儲存');
      expect(convert('刷新', const ConvertOptions(assumeSimplified: true)), '重新整理');
      expect(engine.leansSimplified('这是简体，有几个字'), isTrue);
      expect(engine.leansSimplified('這是繁體，有幾個字'), isFalse);
    });

    test("uses Taiwan's words where they are settled", () {
      expect(convert('这个函数的参数类型不对，抛出异常了'), '這個函式的參數型別不對，拋出例外了');
      expect(convert('用户反馈说请求超时，返回值是空的'), '使用者回饋說請求逾時，回傳值是空的');
      expect(convert('这个项目的代码质量还可以'), '這個專案的程式碼品質還可以');
      expect(convert('把默认配置改成从环境变量读取，然后重启服务器'), '把預設設定改成從環境變數讀取，然後重新啟動伺服器');
      expect(convert('这个账号的自定义设置'), '這個帳號的自訂設定');
      expect(convert('后台运行的程序'), '背景執行的程式');
      expect(convert('在终端里运行'), '在終端機裡執行');
    });

    test("uses Taiwan's everyday words (Taiwan.md and a few common ones)", () {
      expect(convert('我们坐地铁去公司，下了地铁再转公交车'), '我們坐捷運去公司，下了捷運再轉公車');
      // 講外地的地鐵系統，臺灣也說「地鐵」
      expect(convert('东京地铁比北京地铁复杂'), '東京地鐵比北京地鐵複雜');
      expect(convert('打车回家太贵了，还是坐出租车吧'), '叫車回家太貴了，還是坐計程車吧');
      expect(convert('晚饭吃土豆炒肉和西红柿炒蛋，饭后来点菠萝和猕猴桃'), '晚飯吃馬鈴薯炒肉和番茄炒蛋，飯後來點鳳梨和奇異果');
      expect(convert('办公室的空调太冷了，充电宝也没电了'), '辦公室的冷氣太冷了，行動電源也沒電了');
      expect(convert('他发了一个帖子，很多人点赞'), '他發了一個貼文，很多人按讚');
      expect(convert('他骑自行车上班，我骑摩托车'), '他騎腳踏車上班，我騎機車');
      // 程式語境的「打包」「推送」不是外帶、推播
      expect(convert('打包以后推送到远程仓库'), '打包以後推送到遠端倉庫');
    });

    test('recognizes Simplified from words whose Traditional form is another character', () {
      // 沒有簡體專用字，但「方便面」的「面」在繁體寫成「麵」
      expect(convert('早上喝一杯酸奶，吃一包方便面'), '早上喝一杯優酪乳，吃一包泡麵');
      // 了解／瞭解、占用／佔用 是臺灣兩種都寫的異體：繁體的原文不動
      for (final text in ['了解詳情', '快捷鍵已被占用', '用量分布', '目前回合']) {
        expect(convert(text), text);
      }
    });

    test('recognizes characters Taiwan never writes on their own', () {
      expect(convert('推荐'), '推薦');
      expect(convert('推荐一下'), '推薦一下');
      expect(convert('推荐給你'), '推薦給你');
      expect(convert('這個推荐很好'), '這個推薦很好');
      expect(convert('确定'), '確定');
      expect(convert('别管了'), '別管了');
      expect(convert('一万'), '一萬');
      expect(engine.leansSimplified('推荐'), isTrue);
      // 保留它的詞照舊不動
      expect(convert('草荐'), '草荐');
      expect(convert('荐居'), '荐居');
    });

    test('keeps the general sense where the computing word would be wrong', () {
      expect(convert('我们支持你的决定'), '我們支持你的決定');
      expect(convert('这个软件支持移动端'), '這個軟體支援行動裝置');
      expect(convert('请提交官方文件'), '請提交官方文件');
      expect(convert('帮我保存文件'), '幫我儲存檔案');
      expect(convert('这是法律程序'), '這是法律程序');
      // 「通过」在句尾是「通過」，後面接動作才是「透過」
      expect(convert('3 项测试通过'), '3 項測試通過');
      expect(convert('{count} 项通过'), '{count} 項通過');
      expect(convert('通过环境变量传入'), '透過環境變數傳入');
      // LLM 的 token 數不是驗證用的權杖
      expect(convert('令牌统计'), '令牌統計');
      expect(convert('访问令牌过期了'), '存取權杖過期了');
    });

    test('does not let an added word cut through another word', () {
      expect(convert('合并发送'), '合併發送');
      expect(convert('国家安全局'), '國家安全局');
      expect(convert('交通过度拥堵'), '交通過度擁堵');
      expect(convert('打开终端机'), '打開終端機');
      expect(convert('这个工作流程'), '這個工作流程');
      expect(convert('响应式布局'), '響應式佈局');
    });

    test('resolves characters with several Traditional forms', () {
      expect(convert('他头发很长，干部也要干实事'), '他頭髮很長，幹部也要幹實事');
      expect(convert('台风来了，这台电脑在台湾，台积电'), '颱風來了，這台電腦在台灣，台積電');
    });

    test('writes everyday words by default and formal ones on request', () {
      const formal = ConvertOptions(style: ZhTwStyle.formal);
      expect(convert('优化一下，打开网站'), '優化一下，打開網站');
      expect(convert('优化一下，打开网站', formal), '最佳化一下，開啟網站');
      expect(convert('台风来了，这台电脑在台湾，台积电', formal), '颱風來了，這臺電腦在臺灣，台積電');
    });

    test('marks every decision a reader may want to change', () {
      expect(
        _choices(engine, '可以只处理官网订阅的认证类型'),
        contains(
          equals([
            '类型',
            ['類型', '型別'],
          ]),
        ),
      );
      expect(
        _choices(engine, '好多任务失败'),
        contains(
          equals([
            '多任务',
            ['多任務', '多工'],
          ]),
        ),
      );
      expect(
        _choices(engine, '这个项目'),
        contains(
          equals([
            '项目',
            ['專案', '項目'],
          ]),
        ),
      );
      expect(
        _choices(engine, '优化一下'),
        contains(
          equals([
            '优化',
            ['優化', '最佳化'],
          ]),
        ),
      );
      expect(
        _choices(engine, '发一下'),
        contains(
          equals([
            '发',
            ['發', '髮'],
          ]),
        ),
      );
      // 「台」只有那一個字可以點，不連著 OpenCC 切在一起的「電」
      expect(
        _choices(engine, '这台电脑'),
        equals([
          [
            '台',
            ['台', '臺'],
          ],
        ]),
      );
      // 「台積電」本來就寫「台」，沒有東西可選
      expect(_choices(engine, '台积电的工厂'), isEmpty);
      // 選項一樣就不標
      expect(_choices(engine, '水平扩展'), isEmpty);
    });

    test("applies the reader's choices for this draft", () {
      const options = ConvertOptions(choices: {'项目': '項目'});
      expect(convert('这个项目的代码', options), '這個項目的程式碼');
      final piece = engine.pieces('这个项目', options).firstWhere((p) => p.source == '项目');
      expect((piece.text, piece.chosen), ('項目', true));
      // 不在選項裡的選擇不套用
      expect(convert('这个项目', const ConvertOptions(choices: {'项目': '計畫'})), '這個專案');
    });

    test('puts the personal dictionary above everything else', () {
      const personal = ConvertOptions(personal: {'原生态': '道地', '项目': '項目'});
      expect(convert('这个网站很原生态', personal), '這個網站很道地');
      expect(convert('这个项目', personal), '這個項目');
      final piece = engine.pieces('很原生态', personal).firstWhere((p) => p.source == '原生态');
      expect((piece.text, piece.reason), ('道地', PieceReason.personal));
      expect(piece.options, ['道地', '原生態']);
    });

    test('joins its pieces into exactly the converted text', () {
      for (final text in ['这个函数的参数类型不对，抛出异常了', '這個项目的干擾', '台风来了，这台电脑在台湾，台积电', 'app有好多任务失败的通知，特别难看']) {
        expect(engine.pieces(text).map((p) => p.text).join(), convert(text));
        expect(engine.pieces(text).map((p) => p.source).join(), text);
      }
    });
  });

  group('taiwanPunctuation', () {
    test('uses corner brackets for quotes in Chinese', () {
      expect(taiwanPunctuation('他說：“我覺得‘還好’。”'), '他說：「我覺得『還好』。」');
      // 引號裡是英文，但用在中文句子裡
      expect(taiwanPunctuation('“OK”是吧'), '「OK」是吧');
      expect(taiwanPunctuation('點“Save”按鈕'), '點「Save」按鈕');
    });

    test('leaves English quotes and apostrophes alone', () {
      expect(taiwanPunctuation('“Hello,” she said. It’s fine.'), '“Hello,” she said. It’s fine.');
      expect(taiwanPunctuation('Bob’s 報告'), 'Bob’s 報告');
      // 直的引號可能是指令的一部分
      expect(taiwanPunctuation('執行 git commit -m "修正"'), '執行 git commit -m "修正"');
    });

    test('uses the Taiwanese interpunct and dash', () {
      expect(taiwanPunctuation('列夫·托爾斯泰'), '列夫‧托爾斯泰');
      expect(taiwanPunctuation('a·b、x・y'), 'a·b、x・y');
      expect(taiwanPunctuation('等等——然後'), '等等──然後');
      expect(taiwanPunctuation('wait — then'), 'wait — then');
    });

    test('makes half-width punctuation after Chinese full-width', () {
      expect(taiwanPunctuation('你好,世界.'), '你好，世界。');
      expect(taiwanPunctuation('真的?好!注意:這個;那個'), '真的？好！注意：這個；那個');
      // 後面的半形空格一併拿掉
      expect(taiwanPunctuation('好了, 然後 run.'), '好了，然後 run.');
      expect(taiwanPunctuation('「好」,走吧'), '「好」，走吧');
    });

    test('keeps periods that belong to file names, paths, numbers and ellipses', () {
      for (final text in ['看說明.txt', '進入./src', '版本1.2', '然後...', '共3,000個', '時間3:30']) {
        expect(taiwanPunctuation(text), text);
      }
    });
  });

  group('convertDraft', () {
    test('converts the draft and keeps the line breaks', () {
      expect(convertDraft('看这个 说明\n简体\n数据', _fake).text, '看這个 說明\n簡體\n數據');
    });

    test('never converts code between backticks', () {
      final draft = ['改 `src/数据.ts` 里的说明', '```', 'const 说明 = 1', '```', '这里 ``a`数`b`` 不变'].join('\n');
      expect(convertDraft(draft, _fake).text, '改 `src/数据.ts` 里的說明\n```\nconst 说明 = 1\n```\n這里 ``a`数`b`` 不变');
    });

    test('檔案引用的路徑不轉（轉了就找不到檔案）：@路徑與上傳的檔案，到空白為止', () {
      // Claude Code 的 @路徑、Codex 照原樣放的上傳路徑；後面的字照轉。
      expect(
        convertDraft('看这个 @src/数据.ts 说明\n.tap-code/uploads/说明-数据.png 这张', _fake).text,
        '看這个 @src/数据.ts 說明\n.tap-code/uploads/说明-数据.png 這张',
      );
    });

    test('converts only the selection when there is one, and keeps it selected', () {
      // 選取「说这」
      final result = convertDraft('这里说这个', _fake, (start: 2, end: 4));
      expect(result.text, '这里說這个');
      final (:start, :end) = mapSelection(result.edits, (start: 2, end: 4));
      expect(result.text.substring(start, end), '說這');
    });

    test('converts the whole draft when there is only a caret', () {
      expect(convertDraft('这里说这个', _fake, (start: 2, end: 2)).text, '這里說這个');
      expect(convertDraft('这里说这个', _fake).text, '這里說這个');
    });

    test('handles conversions that change the length', () {
      expect(convertDraft('插U盘再说', _fake).text, '插隨身碟再說');
    });

    test('replaces only the characters that change', () {
      final result = convertDraft('插U盘再说', _fake);
      expect(result.edits, [(from: 1, to: 3, text: '隨身碟'), (from: 4, to: 5, text: '說')]);
    });

    test('reports no change and returns the same text when nothing converts', () {
      const draft = '已經是繁體 and English';
      final result = convertDraft(draft, _fake);
      expect(result.edits, isEmpty);
      expect(result.text, draft);
    });
  });

  group('mapSelection', () {
    // 「插U盘再说」→「插隨身碟再說」：U盘（1–3）變成三個字，後面的位置都往後移一格
    final edits = convertDraft('插U盘再说', _fake).edits;
    int caret(int at) => mapSelection(edits, (start: at, end: at)).start;

    test('leaves a caret before the changes where it was', () {
      expect(caret(0), 0);
      expect(caret(1), 1);
    });

    test('moves a caret after a change by the change in length', () {
      expect(caret(3), 4);
      expect(caret(4), 5);
      expect(caret(5), 6);
    });

    test('puts a caret inside a replaced word after the new word', () {
      expect(caret(2), 4);
    });

    test('stretches a selection to cover the words it touched', () {
      expect(mapSelection(edits, (start: 2, end: 5)), (start: 1, end: 6));
    });

    test('keeps a caret in the middle of a line where it was', () {
      // codeg 一段只記一處替換，游標會跳到「这样说」之後；這裡留在「很」前面
      const draft = '这个说法很好，这样说';
      final at = draft.indexOf('很');
      final result = convertDraft(draft, _fake);
      expect(mapSelection(result.edits, (start: at, end: at)).start, at);
    });

    test('still converts a very long line correctly when it stops comparing character by character', () {
      final draft = '${'这' * 600}U盘${'说' * 600}';
      final result = convertDraft(draft, _fake);
      expect(result.text, '${'這' * 600}隨身碟${'說' * 600}');
      expect(result.edits, hasLength(1));
    });
  });

  group('draft helpers', () {
    test('knows when the draft holds Chinese characters', () {
      expect(hasHan('only english'), isFalse);
      expect(hasHan('有中文'), isTrue);
    });

    test('knows slash commands', () {
      expect(isSlashCommand('/compact 保留重点'), isTrue);
      expect(isSlashCommand('  /model'), isTrue);
      expect(isSlashCommand('看看 /tmp 里的文件'), isFalse);
    });

    test('masks inline code and fenced blocks, not unmatched backticks', () {
      String masked(String s) {
        final mask = codeMask(s);
        return [for (var i = 0; i < s.length; i++) mask[i] != 0 ? s[i] : '_'].join();
      }

      expect(masked('a `b` c'), '__`b`__');
      expect(masked('a ` b'), '_____');
      // 換行本身不屬於任何一行，不標
      expect(masked('```\nx\n```\ny'), '```_x_```__');
    });

    test('splits the draft at line breaks and code', () {
      expect(draftSegments('这个 `x`\n好'), [
        (text: '这个 ', convert: true),
        (text: '`x`', convert: false),
        (text: null, convert: false),
        (text: '好', convert: true),
      ]);
    });
  });

  group('preview', () {
    const settings = ZhTwSettings();
    String shown(List<PreviewNode> nodes) => previewText(nodes);
    DraftPreview preview(String draft, [Map<String, String> choices = const {}, ZhTwSettings with_ = settings]) =>
        buildPreview(engine, draft, draftOptions(engine, draft, choices, with_));
    String converted(String draft, [Map<String, String> choices = const {}, ZhTwSettings with_ = settings]) =>
        convertDraft(draft, draftConverter(engine, draft, choices, with_)).text;

    test('loads the engine once and keeps it', () async {
      final loader = ZhTwLoader(read: _read);
      final first = await loader.load();
      expect(loader.state, ZhTwState.ready);
      expect(loader.engine, same(first));
      expect(await loader.load(), same(first));
    });

    test('shows exactly what converting would produce, punctuation and code included', () {
      for (final draft in [
        '这个项目的代码有问题,帮我看看\n运行 `npm test` 时报错',
        '他说：“这个——好,对吧?”',
        '```\nconst 说明 = 1\n```\n这台电脑要优化一下。好了, 然后 run.',
        '這個项目的干擾',
      ]) {
        final result = preview(draft);
        expect(shown(result.nodes), converted(draft));
        expect(result.converted, isTrue);
      }
      expect(shown(preview('运行 `npm test` 时报错').nodes), contains('`npm test`'));
    });

    test('agrees with converting on many mixed drafts', () {
      // 固定種子的亂數，把簡體、繁體、英文、標點、程式碼與換行隨機拼在一起
      var seed = 7;
      double random() {
        seed = (seed * 16807) % 2147483647;
        return seed / 2147483647;
      }

      const parts = [
        '这个项目的代码',
        '用户反馈说请求超时',
        '這個項目很重要',
        '打开终端机',
        '刷新一下',
        'U盘',
        '台风来了',
        '“好的”',
        ',',
        '. ',
        '——',
        '`src/数据.ts`',
        '\n',
        '\n```\nconst 说明 = 1\n```\n',
        'run npm test',
        '😀',
      ];
      for (var n = 0; n < 300; n++) {
        var draft = '';
        final count = 1 + (random() * 8).floor();
        for (var k = 0; k < count; k++) {
          draft += parts[(random() * parts.length).floor()];
        }
        expect(shown(preview(draft).nodes), converted(draft), reason: draft);
      }
    });

    test('says a Traditional draft needs no conversion, even when its punctuation would change', () {
      expect(preview('這個項目已經是繁體').converted, isFalse);
      expect(preview('你好,世界').converted, isFalse);
      final nodes = preview('你好,世界').nodes;
      expect([for (final node in nodes) (node.kind, node.text)], [(PreviewKind.text, '你好，世界')]);
    });

    test('marks the words that can be written another way', () {
      final choices = [
        for (final node in preview('这个项目的代码').nodes)
          if (node.kind == PreviewKind.choice) [node.text, node.piece!.source, node.piece!.options],
      ];
      expect(
        choices,
        contains(
          equals([
            '專案',
            '项目',
            ['專案', '項目'],
          ]),
        ),
      );
    });

    test("uses this draft's choices, and so does converting", () {
      const choices = {'项目': '項目'};
      expect(shown(preview('这个项目的代码', choices).nodes), '這個項目的程式碼');
      expect(converted('这个项目的代码', choices), '這個項目的程式碼');
    });

    test('follows the wording setting', () {
      expect(shown(preview('这台电脑要优化一下').nodes), '這台電腦要優化一下');
      const formal = ZhTwSettings(style: ZhTwStyle.formal);
      expect(shown(preview('这台电脑要优化一下', const {}, formal).nodes), '這臺電腦要最佳化一下');
      expect(converted('这台电脑要优化一下', const {}, formal), '這臺電腦要最佳化一下');
    });
  });

  group('settings', () {
    test('讀伺服器上的原字：寫法、預覽（只認明確存過的，從未存過為關閉）、發送前自動轉換、個人詞庫、轉換方向', () {
      // 沒有設定、或有設定但沒有 preview 鍵：同步預覽關閉。
      final defaults = ZhTwSettings.fromJson(null);
      expect((defaults.active, defaults.preview, defaults.style), (true, false, ZhTwStyle.everyday));
      expect(ZhTwSettings.fromJson(const {}).preview, isFalse);
      expect(ZhTwSettings.fromJson(const {'preview': '1'}).preview, isTrue);
      final set = ZhTwSettings.fromJson({
        'style': 'formal',
        'preview': '0',
        'convertOnSend': '{"claude":true,"codex":false}',
        'personal': '[["项目","項目"]]',
      });
      expect(
        (set.style, set.preview, set.convertOnSend['claude'], set.convertOnSend['codex']),
        (ZhTwStyle.formal, false, true, false),
      );
      expect(set.personal, {'项目': '項目'});
      // 別的轉換方向（App 還沒有那個引擎）、停用了：輸入卡不出現。
      expect(ZhTwSettings.fromJson({'pair': '{"from":"cn","to":"hk"}'}).active, isFalse);
      expect(ZhTwSettings.fromJson(null, enabled: false).active, isFalse);
    });
  });
}
