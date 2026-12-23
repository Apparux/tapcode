// 對話內搜尋的純邏輯（logic/chat_find.dart）與 Markdown 照畫出來的字數符合處（ui/markdown.dart 的 markdownFindCount）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/chat_find.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/ui/markdown.dart';

void main() {
  remote();

  test('正規化：小寫，換了會變長的字保持原樣（位置對得回原文）', () {
    expect(foldText('ABC 中文 Ñ'), 'abc 中文 ñ');
    // 「İ」小寫後多一個字：保持原樣。
    expect(foldText('İx').length, 'İx'.length);
    expect(findMatches('Test test TEST', 'test'), [(0, 4), (5, 9), (10, 14)]);
    // 不重疊。
    expect(findMatches('aaaa', 'aa'), [(0, 2), (2, 4)]);
    expect(findMatches('abc', ''), isEmpty);
  });

  // 搬自 web/src/chatFind.test.ts 的「交給後端的字形對照」：同樣的對照表與預期值。
  test('簡繁對照：逐字換過再比對；交給後端的字形對照只給關鍵字用得到的那幾組', () {
    const map = {'歷': '历', '曆': '历', '錄': '录', 'A': 'a'};
    expect(foldText('歷史', map), '历史');
    // 「历」的兩種繁體都給，跟「史」無關的不給。
    expect(foldPairs('历史', map), '歷历曆历');
    expect(foldPairs('歷史', map), '歷历曆历');
    expect(foldPairs('记录', map), '錄录');
    // 沒有漢字、沒有對照表時不給。
    expect(foldPairs('npm test', map), '');
    expect(foldPairs('历史', null), '');
    // 換了長度會變的不換（位置對得回原文）。
    expect(foldText('X體', {'體': '体体'}), 'x體');
  });

  test('一項拆成畫面上看得到的幾段字', () {
    List<String> keys(Item item) => [
      for (final block in findBlocks(item, agentTools: agentTools))
        '${block.key}=${block.text}${block.markdown ? ' (md)' : ''}',
    ];
    expect(keys(UserItem(key: 'u', text: '你好')), ['u=你好']);
    expect(keys(AssistantItem(key: 'a', text: '**粗**')), ['a=**粗** (md)']);
    expect(keys(ErrorItem(key: 'e', text: '超时', attempt: 2, max: 5)), ['e=超时 · 重试 2/5']);
    final bash = ToolStep(key: 's1', id: 't1', name: 'Bash', summary: 'npm test', description: '运行测试')
      ..result = ResultEvent(id: 't1', ok: true, text: '12 passed');
    final mcp = ToolStep(key: 's2', id: 't2', name: 'mcp__web__fetch', summary: 'web · https://a.b');
    final agent = ToolStep(key: 's3', id: 't3', name: 'Agent', summary: '查文档');
    final thinking = ThinkingStep(key: 's4', text: ' 想一想 ');
    expect(keys(StepsItem(key: 'k', steps: [bash, mcp, agent, thinking])), [
      's1:d=运行测试',
      's1:s=npm test',
      's1:c=npm test',
      's1:r=12 passed',
      's2:d=',
      's2:s=https://a.b',
      's2:c=',
      's2:r=',
      's3:s=查文档',
      's4=想一想 (md)',
    ]);
  });

  test('改動檔案的那一步：改動的每一行各自一段（不含記號），排在命令與結果之間；diffText 接成一段看有沒有符合處', () {
    final hunk = Hunk(
      oldStart: 1,
      oldLines: 2,
      newStart: 1,
      newLines: 2,
      lines: [' export function login() {', '-  throw new Error("需要密码");', '+  throw new Error("请输入密码");', ''],
    );
    final edit = ToolStep(key: 's5', id: 't5', name: 'Edit', summary: 'src/login.ts')
      ..result = ResultEvent(id: 't5', ok: true, diff: [hunk], added: 1, removed: 1);
    expect(
      [for (final block in stepBlocks(edit, agent: false)) '${block.key}=${block.text}'],
      [
        's5:d=',
        's5:s=src/login.ts',
        's5:c=',
        's5:diff:0:0=export function login() {',
        's5:diff:0:1=  throw new Error("需要密码");',
        's5:diff:0:2=  throw new Error("请输入密码");',
        's5:diff:0:3=',
        's5:r=',
      ],
    );
    expect(diffText([hunk]), 'export function login() {\n  throw new Error("需要密码");\n  throw new Error("请输入密码");\n');
    expect(diffText(null), '');
  });

  test('往更早、更新的一處移動，到底繞回另一端', () {
    expect(nextActive(0, 1, 3), 1);
    expect(nextActive(2, 1, 3), 0);
    expect(nextActive(0, -1, 3), 2);
    expect(nextActive(0, 1, 0), 0);
  });

  test('Markdown 照畫出來的字數：段落、清單、表格的格子、程式碼各自的符合處都算；標記與網址不算', () {
    expect(markdownFindCount('**测试**结果：[测试报告](https://test.example)', '测试'), 2);
    expect(markdownFindCount('- 测试一\n- 测试二\n\n```\nrun test\n```', '测试'), 2);
    expect(markdownFindCount('```\nrun test\ntest\n```', 'test'), 2);
    expect(markdownFindCount('| 名称 | 结果 |\n| --- | --- |\n| test | 通过 test |', 'test'), 2);
    // 不分大小寫；行內程式碼的字也算。
    expect(markdownFindCount('Run `TEST` now', 'test'), 1);
    expect(markdownFindCount('没有', 'test'), 0);
  });
}

void remote() {
  test('「全部记录」的結果：解析、片段切三段（照 Unicode 字元）、清單裡上下移動', () {
    final results = RemoteResults.fromJson({
      'agentSessionId': 'c1',
      'hits': [
        {'kind': 'reply', 'snippet': '😀 找到我了', 'start': 2, 'length': 3, 'at': 5000, 'uuid': 'a1', 'offset': 900},
        {'kind': 'prompt', 'snippet': '先找到我', 'start': 1, 'length': 3, 'offset': 10},
      ],
      'total': 2,
      'truncated': false,
      'busy': false,
    });
    expect(results.agentSessionId, 'c1');
    expect([for (final hit in results.hits) hit.prompt], [false, true]);
    expect(snippetParts(results.hits.first), ('😀 ', '找到我', '了'));
    expect(results.hits.last.at, isNull);
    expect(nextHit(null, 1, 2), 0);
    expect(nextHit(null, -1, 2), 1);
    expect(nextHit(1, 1, 2), 0);
    expect(nextHit(null, 1, 0), isNull);
  });

  test('跳到哪一項：有 uuid 照 uuid；沒有時照時間找最接近的提問或回覆；比讀到的還早是 older', () {
    final items = <Item>[
      UserItem(key: 'k1', uuid: 'u1', at: 10000, text: '问'),
      AssistantItem(key: 'k2', uuid: 'a1', at: 12000, text: '答'),
      UserItem(key: 'k3', uuid: 'u2', at: 20000, text: '再问'),
    ];
    expect(jumpKey(items, uuid: 'a1', at: 1, prompt: false), 'k2');
    expect(jumpKey(items, at: 19000, prompt: true), 'k3');
    expect(jumpKey(items, at: 13000, prompt: false), 'k2');
    expect(jumpKey(items, at: 5000, prompt: true), 'older');
    expect(jumpKey(items, prompt: true), isNull);
  });
}
