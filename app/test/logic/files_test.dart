// 搬自 web/src/files.test.ts 的 sessionFiles、buildTree：同一批案例、同樣的預期值（其餘幾組在 chat_images_test、mention_test
// 與 turn_result_test 裡）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/files.dart';
import 'package:tap_code/logic/transcript.dart';

List<TranscriptEvent> tool(String id, String name, String summary, int at) => [
  ToolEvent(uuid: 'a$id', at: at, id: id, name: name, summary: summary),
  ResultEvent(uuid: 'r$id', at: at + 1, id: id, ok: true),
];

void main() {
  // 搬自 web/src/serverRoute.test.ts。
  test('relayPath：那台给的预览链接改成经本机转过去的', () {
    expect(relayPath('/api/v1/preview/n0/index.html', 'a1'), '/api/v1/servers/a1/api/preview/n0/index.html');
    expect(relayPath('/api/v1/preview/n0/index.html', null), '/api/v1/preview/n0/index.html');
    expect(relayPath('https://example.com/x', 'a1'), 'https://example.com/x');
  });

  test('sessionFiles：成品（圖片、網頁、PDF、Markdown）新的在前，程式碼不列；讀過的另外收起來', () {
    final timeline = buildTimeline([
      UserEvent(uuid: 'u1', at: 100, text: '做个落地页'),
      ...tool('1', 'Read', 'src/App.tsx', 110),
      ...tool('2', 'Write', 'docs/plan.md', 120),
      ...tool('3', 'Edit', 'src/App.tsx', 130),
      ...tool('4', 'Write', 'landing.html', 140),
      ...tool('5', 'Read', 'docs/shot.png', 150),
      ...tool('6', 'Edit', 'docs/plan.md', 160),
      // Codex 的改名：取新的路徑。
      ...tool('7', 'Edit', 'old.md → notes/new.md', 170),
      // 失敗的寫入不算。
      ToolEvent(uuid: 'a8', at: 180, id: '8', name: 'Write', summary: 'broken.pdf'),
      ResultEvent(uuid: 'r8', at: 181, id: '8', ok: false),
      ...tool('9', 'Read', 'landing.html', 190),
      ToolEvent(uuid: 'p1', at: 200, id: 'p', name: 'ExitPlanMode', summary: '', detail: '# 落地页计划\n\n1. 写页面'),
      TurnEvent(at: 210, ms: 100),
    ]);
    final files = sessionFiles(timeline);
    expect(
      [for (final file in files.made) (file.path, file.kind)],
      [('notes/new.md', FileKind.markdown), ('docs/plan.md', FileKind.markdown), ('landing.html', FileKind.html)],
    );
    expect(files.made[1].at, 161);
    expect([for (final plan in files.plans) plan.title], ['落地页计划']);
  });

  test('buildTree：目錄在前、自然排序，只有一個子目錄的目錄併在一起', () {
    final tree = buildTree([
      'web/src/b10.ts',
      'web/src/b2.ts',
      'README.md',
      'web/package.json',
      'docs/deep/only/a.md',
      '.gitignore',
    ]);
    expect(tree.size, 6);
    expect(
      [for (final dir in tree.dirs) (dir.name, dir.path, dir.size)],
      [('docs/deep/only', 'docs/deep/only', 1), ('web', 'web', 3)],
    );
    expect(tree.files, ['.gitignore', 'README.md']);
    final web = tree.dirs[1];
    expect(web.dirs[0].files, ['web/src/b2.ts', 'web/src/b10.ts']);
    expect(web.files, ['web/package.json']);
  });
}
