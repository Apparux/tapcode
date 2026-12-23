// 「复制为图片」的純邏輯（logic/chat_image.dart，對應 web/src/chatImage.ts）：設定的預設值與讀存、一輪照設定畫成哪幾塊
// （turnCard 的每個分支）、回覆引用的圖哪些要畫、畫成幾倍。網頁端沒有這一份的測試，案例照它的每個分支寫。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/chat_image.dart';
import 'package:tap_code/logic/chat_images.dart' show ChatImageRef;
import 'package:tap_code/logic/export_chat.dart';
import 'package:tap_code/logic/transcript.dart';

import 'export_chat_test.dart' show items;

ImageParts parts(Set<SharePart> on) =>
    ImageParts.fromJson({for (final part in SharePart.values) part.name: on.contains(part)});

/// 一塊的種類與內容，比對用（寫成清單：expect 會逐項比清單，記錄裡的清單只比是不是同一個）。
List<Object?> describe(CardBlock block) => switch (block) {
  CardPrompt(:final text, :final images, :final count) => [
    'prompt',
    text,
    images.map((ref) => ref.key).toList(),
    count,
  ],
  CardInsert(:final text) => ['insert', text],
  CardReply(:final text, :final uuid) => ['reply', text, uuid],
  CardPlan(:final text, :final state) => ['plan', text, state],
  CardOutput(:final text) => ['output', text],
  CardProcess(:final lines) => ['process', lines.map(lineOf).toList()],
};

/// 過程裡的一行，比對用。
List<Object?> lineOf(ProcessLine line) => switch (line) {
  ProcessThought(:final text, :final ms) => ['thought', text, ms],
  ProcessStep(:final label, :final text, :final code, :final note, :final images) => [
    'step',
    label,
    text,
    code,
    note,
    images.map((ref) => ref.key).toList(),
  ],
  ProcessMore(:final count) => ['more', count],
  ProcessSay(:final text, :final uuid) => ['say', text, uuid],
  ProcessNotice(:final text) => ['notice', text],
};

void main() {
  group('要畫哪些部分', () {
    test('預設：標題、提問、回覆、用時與花費', () {
      const on = ImageParts.defaults;
      expect([for (final part in SharePart.values) on[part]], [true, true, true, false, false, true]);
      expect(on.hasContent, isTrue);
      expect(on.toJson(), {
        'title': true,
        'prompt': true,
        'reply': true,
        'process': false,
        'images': false,
        'meta': true,
      });
    });

    test('讀存起來的：認得的鍵是布林值才算，其餘照預設；壞掉的照預設', () {
      expect(ImageParts.fromJson(null), ImageParts.defaults);
      expect(ImageParts.fromJson('壞掉的'), ImageParts.defaults);
      final saved = ImageParts.fromJson({'process': true, 'title': 'x', 'reply': false, 'other': true});
      expect(saved[SharePart.process], isTrue);
      expect(saved[SharePart.title], isTrue);
      expect(saved[SharePart.reply], isFalse);
      expect(ImageParts.fromJson(saved.toJson()), saved);
    });

    test('切換一個部分；提問、回覆、過程都沒選時沒有東西可畫', () {
      final none = ImageParts.defaults.toggled(SharePart.prompt).toggled(SharePart.reply);
      expect(none.hasContent, isFalse);
      expect(none.toggled(SharePart.process).hasContent, isTrue);
      expect(none.toggled(SharePart.prompt), ImageParts.defaults.toggled(SharePart.reply));
    });
  });

  group('一輪畫成哪幾塊（turnCard）', () {
    final turn = exportTurns(items)[1];

    test('預設：提問（附了圖寫「附图 N 张」）、中途插入的話、最後的回答、收尾一行；過程不畫', () {
      final card = cardTurn(turn, ImageParts.defaults)!;
      expect(card.blocks.map(describe), [
        ['prompt', '把测试修好\n顺便看看 `lint`', <String>[], 1],
        ['insert', '别动 b.ts'],
        ['reply', '已修好：\n\n```ts\nconst a = 1;\n```', null],
      ]);
      expect(card.end, '用时 2m 13s · \$0.42 · +3 −1');
    });

    test('開了過程：思考與步驟收在插入的話之前那一塊（左邊一條線）', () {
      final card = cardTurn(turn, ImageParts.defaults.toggled(SharePart.process))!;
      expect(card.blocks.map((block) => block.runtimeType), [CardPrompt, CardProcess, CardInsert, CardReply]);
      expect((card.blocks[1] as CardProcess).lines.map(lineOf), [
        ['thought', '', 1200],
        ['step', '运行 跑测试', 'npm test', true, '失败', <String>[]],
        ['step', '编辑', 'src/a.ts', false, '+3 −1', <String>[]],
      ]);
    });

    test('沒選用時與花費：沒有收尾一行；什麼都沒挑到時是 null', () {
      expect(cardTurn(turn, ImageParts.defaults.toggled(SharePart.meta))!.end, '');
      expect(cardTurn(turn, parts({SharePart.title, SharePart.meta})), isNull);
      // 只選過程，但這一輪的過程也算：有東西。
      expect(cardTurn(turn, parts({SharePart.process}))!.blocks.single, isA<CardProcess>());
    });

    test('開了圖片：提問附的圖、工具讀到的圖、回覆引用的圖都照紀錄那一行要', () {
      final timeline = buildTimeline([
        UserEvent(uuid: 'u1', at: 1000, text: '截图看看', images: 2),
        ToolEvent(uuid: 'a1', at: 1100, id: 't1', name: 'Read', summary: 'shot.png'),
        ResultEvent(uuid: 'r1', at: 1200, id: 't1', ok: true, image: true, images: 1),
        AssistantEvent(uuid: 'a2', at: 1300, text: '看图：![图](shot.png)'),
        TurnEvent(at: 1400, ms: 400),
      ]);
      final [round] = exportTurns(timeline.items);
      final all = parts(SharePart.values.toSet());
      final card = cardTurn(round, all)!;
      expect(describe(card.blocks[0]), [
        'prompt',
        '截图看看',
        ['u1::0', 'u1::1'],
        0,
      ]);
      expect((card.blocks[1] as CardProcess).lines.map(lineOf), [
        [
          'step',
          '读取',
          'shot.png',
          false,
          '',
          ['r1:t1:0'],
        ],
      ]);
      expect(describe(card.blocks[2]), ['reply', '看图：![图](shot.png)', 'a2']);
      // 沒開圖片：附圖寫「附图 2 张」，步驟與回覆不帶圖。
      final plain = cardTurn(round, all.toggled(SharePart.images))!;
      expect(describe(plain.blocks[0]), ['prompt', '截图看看', <String>[], 2]);
      expect((plain.blocks[1] as CardProcess).lines.map(lineOf).single, [
        'step',
        '读取',
        'shot.png',
        false,
        '',
        <String>[],
      ]);
      expect(describe(plain.blocks[2]), ['reply', '看图：![图](shot.png)', null]);
    });

    test('中途說的話算過程，計畫與命令的輸出算回覆，通知與壓縮算過程', () {
      final round = ExportTurn(
        prompt: (text: '做吧', at: null, images: null, uuid: 'p'),
        blocks: [
          ReplyBlock('先看看', uuid: 'a1'),
          NoticeBlock('提醒', error: false),
          CompactBlock(),
          PlanBlock('1. 改\n2. 测', '等你确认'),
          OutputBlock('ok'),
          ReplyBlock('好了', uuid: 'a2')..last = true,
        ],
      );
      final card = cardTurn(round, ImageParts.defaults.toggled(SharePart.process))!;
      expect(card.blocks.map(describe), [
        ['prompt', '做吧', <String>[], 0],
        [
          'process',
          [
            ['say', '先看看', null],
            ['notice', '提醒'],
            ['notice', '上下文已压缩'],
          ],
        ],
        ['plan', '1. 改\n2. 测', '等你确认'],
        ['output', 'ok'],
        ['reply', '好了', null],
      ]);
      // 沒選回覆：計畫、輸出、最後的回答都不畫；沒選提問：提問與插入的話不畫。
      final quiet = cardTurn(round, parts({SharePart.process}))!;
      expect(quiet.blocks.map((block) => block.runtimeType), [CardProcess]);
    });

    test('一段步驟最多畫 40 步，其餘寫「还有 N 步」', () {
      final steps = [
        for (var index = 0; index < 45; index++)
          ToolStep(key: 's$index', id: 's$index', name: 'Read', summary: 'f$index.ts'),
      ];
      final card = cardTurn(ExportTurn(blocks: [StepsBlock(steps)]), parts({SharePart.process}))!;
      final lines = (card.blocks.single as CardProcess).lines;
      expect(lines, hasLength(41));
      expect(lineOf(lines.last), ['more', 5]);
    });
  });

  test('回覆引用的圖：本機路徑才畫，網址、data: 的不畫', () {
    expect(shareMarkdownImage('shot.png'), isTrue);
    expect(shareMarkdownImage('/tmp/a b.png'), isTrue);
    expect(shareMarkdownImage('https://example.com/a.png'), isFalse);
    expect(shareMarkdownImage('data:image/png;base64,AAAA'), isFalse);
    expect(shareMarkdownImage(''), isFalse);
    expect(const ChatImageRef(uuid: 'a2', src: 'shot.png').key, 'a2:src:shot.png');
  });

  test('畫成幾倍：一般 2 倍；整張太大時縮小，不超過 1600 萬像素與每邊 16384', () {
    expect(shareScale(640, 400.3), 2);
    expect(shareScale(640, 9000), closeTo(1.6667, 0.0001));
    // 網頁端最少 1 倍（640×30000 是 1920 萬像素）；這裡照 GPU 每邊的上限縮小。
    expect(shareScale(640, 30000), closeTo(16384 / 30000, 1e-9));
    expect(shareScale(640, 20000), closeTo(0.8192, 0.0001));
  });
}
