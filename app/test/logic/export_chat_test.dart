// 搬自 web/src/exportChat.test.ts（同一批資料、同樣的預期值）：分成一輪一輪、Markdown、HTML（回覆照 lib/ui/markdown_html.dart
// 畫）、最後的回答、檔名、工作過程的摘要、思考那一行；另外補了標題底下那一行、收尾那一行與步驟那一行的預期值。
// 網頁端的 Date.UTC、new Date(年, 月, 日, 時, 分) 的月份從 0 起，這裡從 1 起。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/export_chat.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/ui/markdown_html.dart';

final items = <Item>[
  AssistantItem(key: 'a0', text: '（续上次的对话）'),
  UserItem(
    key: 'u1',
    at: DateTime.utc(2026, 10, 19, 6, 2).millisecondsSinceEpoch,
    text: '把测试修好\n顺便看看 `lint`',
    images: 1,
  ),
  ThoughtItem(key: 't1', ms: 1200),
  StepsItem(
    key: 's1',
    steps: [
      ToolStep(
        key: 'x1',
        id: 'x1',
        name: 'Bash',
        summary: 'npm test',
        description: '跑测试',
        result: ResultEvent(uuid: 'r1', id: 'x1', ok: false),
      ),
      ToolStep(
        key: 'x2',
        id: 'x2',
        name: 'Edit',
        summary: 'src/a.ts',
        result: ResultEvent(uuid: 'r2', id: 'x2', ok: true, added: 3, removed: 1),
      ),
    ],
  ),
  UserItem(key: 'u2', text: '别动 b.ts', queued: true),
  AssistantItem(key: 'a1', text: '已修好：\n\n```ts\nconst a = 1;\n```'),
  TurnItem(key: 'e1', ms: 133000, cost: 0.42, added: 3, removed: 1, prompt: 'u1'),
  CommandItem(key: 'c1', name: '/model', args: 'opus'),
  OutputItem(key: 'o1', text: 'Set model to Opus'),
];

final meta = ExportMeta(
  title: '修测试: a/b',
  agent: 'Claude Code',
  project: 'tap-code',
  model: 'Opus 5.5',
  exportedAt: DateTime(2026, 10, 19, 15, 20).millisecondsSinceEpoch,
);

/// 塊的種類（網頁端的 `block.kind`）。
String kind(ExportBlock block) => switch (block) {
  ReplyBlock() => 'reply',
  InsertBlock() => 'insert',
  StepsBlock() => 'steps',
  PlanBlock() => 'plan',
  OutputBlock() => 'output',
  NoticeBlock() => 'notice',
  CompactBlock() => 'compact',
};

void main() {
  group('匯出對話', () {
    test('分成一輪一輪：插入的話留在那一輪，收尾結束一輪', () {
      final turns = exportTurns(items);
      expect(turns, hasLength(3));
      expect(turns[0].prompt, isNull);
      expect(turns[1].prompt?.text, '把测试修好\n顺便看看 `lint`');
      expect(turns[1].blocks.map(kind), ['steps', 'insert', 'reply']);
      expect(turns[1].end?.cost, 0.42);
      expect(turns[2].prompt?.text, '/model opus');
      expect(turns[2].blocks[0], isA<OutputBlock>().having((block) => block.text, 'text', 'Set model to Opus'));
    });

    test('標題底下一行、收尾一行、步驟一行（toMarkdown 的預期值）', () {
      final turns = exportTurns(items);
      expect(metaLine(meta), 'Claude Code · Opus 5.5 · 项目 tap-code · 导出于 2026-10-19 15:20');
      expect(turns[1].prompt?.images, 1);
      expect(endLine(turns[1].end), '用时 2m 13s · \$0.42 · +3 −1');
      final steps = (turns[1].blocks[0] as StepsBlock).steps;
      expect(steps.map((step) => stepLine(step)), [
        (label: '思考', text: '', code: false, note: '1s'),
        (label: '运行 跑测试', text: 'npm test', code: true, note: '失败'),
        (label: '编辑', text: 'src/a.ts', code: false, note: '+3 −1'),
      ]);
    });

    test('最後連續的回覆是最後的回答，中途說的話不是（後面的通知不算）', () {
      final turn = <Item>[
        UserItem(key: 'p', uuid: 'u-p', text: '修一下'),
        AssistantItem(key: 'a1', uuid: 'u-a1', text: '先看看'),
        StepsItem(key: 's1', steps: []),
        AssistantItem(key: 'a2', uuid: 'u-a2', text: '改好了'),
        AssistantItem(key: 'a3', uuid: 'u-a3', text: '测试也过了'),
        NoticeItem(key: 'n', text: '提醒'),
        TurnItem(key: 't', ms: 10),
      ];
      final [only] = exportTurns(turn);
      expect(only.prompt?.text, '修一下');
      expect(only.prompt?.uuid, 'u-p');
      expect(
        [
          for (final block in only.blocks)
            if (block is ReplyBlock) (block.text, block.last, block.uuid),
        ],
        [('先看看', false, 'u-a1'), ('改好了', true, 'u-a2'), ('测试也过了', true, 'u-a3')],
      );
    });

    test('模型自行寫入的訊息只寫說明、不寫原文，隔開的兩段都是最後的回答', () {
      final turns = exportTurns([
        UserItem(key: 'p', text: '跑测试'),
        AssistantItem(key: 'a1', text: '等待测试完成。', phase: 'final'),
        FabricatedItem(key: 'm', source: 'system', text: '编的结果'),
        AssistantItem(key: 'a2', text: '稍后汇报。', phase: 'final'),
        TurnItem(key: 't', ms: 10),
      ]);
      expect([for (final block in turns.single.blocks.whereType<ReplyBlock>()) block.last], [true, true]);
      final markdown = toMarkdown(meta, turns, steps: true);
      expect(markdown, contains('*模型自行写入的系统消息，内容未经证实*'));
      expect(markdown, isNot(contains('编的结果')));
    });

    test('Markdown：提問是引用、工作過程可以不要、收尾一行', () {
      final turns = exportTurns(items);
      final brief = toMarkdown(meta, turns, steps: false);
      expect(brief, contains('# 修测试: a/b'));
      expect(brief, contains('> Claude Code · Opus 5.5 · 项目 tap-code · 导出于 2026-10-19 15:20'));
      expect(brief, contains('## 第 1 轮'));
      expect(brief, contains('> 把测试修好\n> 顺便看看 `lint`\n>\n> （附图 1 张）'));
      expect(brief, contains('> **插入当前回合**：别动 b.ts'));
      expect(brief, contains('*用时 2m 13s · \$0.42 · +3 −1*'));
      expect(brief, isNot(contains('<details>')));
      expect(brief, contains('```text\nSet model to Opus\n```'));
      final full = toMarkdown(meta, turns, steps: true);
      expect(full, contains('<summary>运行 1 条命令、编辑 1 次文件、思考 1 次</summary>'));
      expect(full, contains('- 运行 跑测试：`npm test`（失败）'));
      expect(full, contains('- 编辑：src/a.ts（+3 −1）'));
    });

    test('HTML：獨立的檔案，提問跳脫、回覆照 Markdown 畫', () {
      final html = toHtml(meta, exportTurns(items), steps: true, markdown: markdownHtml);
      expect(html, startsWith('<!doctype html>'));
      expect(html, contains('<title>修测试: a/b</title>'));
      expect(html, contains('顺便看看 `lint`'));
      expect(html, contains('<pre><code class="language-ts">const a = 1;'));
      expect(html, contains('<details class="export-steps">'));
      expect(
        toHtml(
          meta,
          [ExportTurn(prompt: (text: '<script>x</script>', at: null, images: null, uuid: null))],
          steps: false,
          markdown: markdownHtml,
        ),
        contains('&lt;script&gt;x&lt;/script&gt;'),
      );
    });

    test('檔名去掉不能用的字、加上時刻', () {
      expect(exportName(meta, 'md'), '修测试 a b-20261019-1520.md');
      expect(
        exportName(ExportMeta(title: '   ', agent: meta.agent, exportedAt: meta.exportedAt), 'html'),
        '对话-20261019-1520.html',
      );
    });

    test('工作過程的摘要', () {
      expect(stepsSummary([]), '工作过程');
    });

    test('思考寫標題（Codex 的思考摘要開頭那一行），沒有時只寫想了多久', () {
      final titled = ThinkingStep(key: 'h', text: '', ms: 4000, title: 'Reading the code');
      expect(stepLine(titled), (label: '思考', text: 'Reading the code', code: false, note: '4s'));
      expect(stepLine(ThinkingStep(key: 'h', text: '', ms: 4000)).text, '');
    });
  });

  group('這裡另外補的', () {
    test('收尾那一行：沒有收尾、用時是 0、沒有花費與改動時各段省略', () {
      expect(endLine(null), '');
      expect(endLine((at: null, ms: 0, cost: null, added: null, removed: null)), '');
      expect(endLine((at: null, ms: 83400, cost: 0, added: 0, removed: 0)), '用时 1m 23s');
      expect(endLine((at: null, ms: 0, cost: 0.004, added: 2, removed: null)), '<\$0.01 · +2 −0');
    });

    test('標題底下一行：沒有模型、專案時不寫', () {
      expect(
        metaLine(ExportMeta(title: 'x', agent: 'Codex', project: '', exportedAt: meta.exportedAt)),
        'Codex · 导出于 2026-10-19 15:20',
      );
    });

    test('檔名的標題最多 60 個字，前後的空白拿掉', () {
      final long = ExportMeta(title: '${'长' * 59} 结尾', agent: 'Claude Code', exportedAt: meta.exportedAt);
      expect(exportName(long, 'png'), '${'长' * 59}-20261019-1520.png');
    });

    test('模型回退、錯誤、壓縮都算通知，斜杠命令的參數接在後面，`!` 命令不空格', () {
      final turns = exportTurns([
        CommandItem(key: 'c', name: '!', args: 'ls'),
        ErrorItem(key: 'e', text: '出错了'),
        FallbackItem(key: 'f', from: 'claude-opus-5-5', to: 'claude-sonnet-5-5'),
        CompactItem(key: 'k'),
      ]);
      expect(turns.single.prompt?.text, '!ls');
      expect(turns.single.blocks.map(kind), ['notice', 'notice', 'compact']);
      expect((turns.single.blocks[0] as NoticeBlock).error, isTrue);
      expect((turns.single.blocks[1] as NoticeBlock).text, '模型从 Opus 5.5 切换到 Sonnet 5.5');
    });

    test('匯出與分享依 phase 區分過程旁白與最終結果：commentary 不當成最後回答，Pause 前後兩段 final 皆保留為回答', () {
      final turns = exportTurns([
        UserItem(key: 'u1', text: '测试一'),
        AssistantItem(key: 'c1', text: '我先看看', phase: 'commentary'),
        AssistantItem(key: 'a1', text: '已修复', phase: 'final'),
        TurnItem(key: 't1', ms: 2000),
        UserItem(key: 'u2', text: '测试二'),
        AssistantItem(key: 'm1', text: '完整主报告', phase: 'final'),
        PauseItem(key: 'p1', workflows: 1),
        AssistantItem(key: 'm2', text: '背景任务完成无遗漏', phase: 'final'),
        TurnItem(key: 't2', ms: 5000),
      ]);
      final replies1 = turns[0].blocks.whereType<ReplyBlock>().toList();
      expect([for (final r in replies1) (r.text, r.last)], [('我先看看', false), ('已修复', true)]);
      final replies2 = turns[1].blocks.whereType<ReplyBlock>().toList();
      expect([for (final r in replies2) (r.text, r.last)], [('完整主报告', true), ('背景任务完成无遗漏', true)]);
    });

    test('途中有份量的說明在對話裡留在摺疊外面，匯出成圖片時也算回答；夾在中間的短旁白不算', () {
      const report = '检查结果：\n\n- 两处链接失效\n- 其余正常';
      final [only] = exportTurns([
        UserItem(key: 'u', text: '检查链接'),
        AssistantItem(key: 'w', text: report, phase: 'commentary'),
        AssistantItem(key: 'c', text: '接下来修正。', phase: 'commentary'),
        AssistantItem(key: 'a', text: '已完成。', phase: 'final'),
      ]);
      expect(
        [for (final reply in only.blocks.whereType<ReplyBlock>()) (reply.text, reply.last)],
        [(report, true), ('接下来修正。', false), ('已完成。', true)],
      );
    });
  });
}
