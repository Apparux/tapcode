// 步驟清單的規則（lib/logic/steps.dart）：網頁端寫在 web/src/Conversation.tsx 的元件裡、沒有 vitest 案例，這裡照它的
// 寫法列出各種情況。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/steps.dart';
import 'package:tap_code/logic/transcript.dart';

void main() {
  group('chatLive', () {
    test('會話在跑、CLI 在工作，不在等你：這一輪還在進行', () {
      expect(chatLive(running: true, working: true, open: false, pending: false), isTrue);
    });

    test('CLI 沒寫在工作，但紀錄裡有還沒結果的工具（正在執行它）：也算', () {
      expect(chatLive(running: true, working: false, open: true, pending: false), isTrue);
    });

    test('在等你回應、會話已結束、或既不在工作也沒有還沒結果的工具：不算', () {
      expect(chatLive(running: true, working: true, open: true, pending: true), isFalse);
      expect(chatLive(running: false, working: true, open: true, pending: false), isFalse);
      expect(chatLive(running: true, working: false, open: false, pending: false), isFalse);
    });

    test('先停下來等子代理（CLI 的狀態是 background）：照樣算（網頁端的 waiting），在等你時不算', () {
      expect(chatLive(running: true, working: false, open: false, pending: false, waiting: true), isTrue);
      expect(chatLive(running: true, working: false, open: false, pending: true, waiting: true), isFalse);
      expect(chatLive(running: false, working: false, open: false, pending: false, waiting: true), isFalse);
    });
  });

  group('latestCommands', () {
    test('這段步驟還在進行，這一組是最後一列：最新的一組', () {
      expect(latestCommands(live: true, index: 2, count: 3), isTrue);
    });

    test('後面又有別的步驟（讀檔、思考）：不是最新的', () {
      expect(latestCommands(live: true, index: 1, count: 3), isFalse);
    });

    test('這一輪做完了，或這段步驟不是對話的最後一項：不算', () {
      expect(latestCommands(live: false, index: 2, count: 3), isFalse);
    });
  });

  group('commandsOpen', () {
    test('沒點過：最新的一組展開，其他的收著', () {
      expect(commandsOpen(kept: null, latest: true), isTrue);
      expect(commandsOpen(kept: null, latest: false), isFalse);
    });

    test('點過的照你點的：最新的一組收起來就收著，做完的一組展開就展開', () {
      expect(commandsOpen(kept: false, latest: true), isFalse);
      expect(commandsOpen(kept: true, latest: false), isTrue);
    });

    test('搜尋到裡面的字：照樣展開', () {
      expect(commandsOpen(kept: false, latest: false, hit: true), isTrue);
    });
  });

  group('describedCommands', () {
    ToolStep run(String key, [String? description]) =>
        ToolStep(key: key, id: key, name: 'Bash', summary: 'npm $key', description: description);

    test('照順序寫每一條的說明', () {
      expect(describedCommands([run('lint', '检查代码风格'), run('test', '运行单元测试'), run('build', '构建前端')]), [
        '检查代码风格',
        '运行单元测试',
        '构建前端',
      ]);
    });

    test('同一句只寫一次（Codex 好幾條命令共用一個思考標題），位置照第一次出現的', () {
      expect(describedCommands([run('a', '查看测试'), run('b', '修改代码'), run('c', '查看测试')]), ['查看测试', '修改代码']);
    });

    test('沒寫說明的（沒有、空字串）不算；都沒寫時是空的', () {
      expect(describedCommands([run('a'), run('b', ''), run('c', '运行测试')]), ['运行测试']);
      expect(describedCommands([run('a'), run('b')]), isEmpty);
    });
  });

  group('summarizeSteps 與 stepDurationMs', () {
    test('統計各類動作、累計增刪行數、進行中與失敗次數；類別照讀、搜、改、運行、子代理、其他的順序全部列出', () {
      final steps = [
        ToolStep(
          key: '1',
          id: '1',
          at: 1000,
          name: 'Read',
          summary: 'a.dart',
          result: ResultEvent(uuid: 'r1', at: 1500, id: '1', ok: true),
        ),
        ToolStep(
          key: '2',
          id: '2',
          at: 1600,
          name: 'Edit',
          summary: 'a.dart',
          result: ResultEvent(uuid: 'r2', at: 2800, id: '2', ok: true, added: 12, removed: 4),
        ),
        ToolStep(
          key: '3',
          id: '3',
          at: 3000,
          name: 'Bash',
          summary: 'flutter test',
          result: ResultEvent(uuid: 'r3', at: 9500, id: '3', ok: false),
        ),
        ToolStep(key: '4', id: '4', at: 10000, name: 'Grep', summary: 'foo'),
      ];
      final summary = summarizeSteps(steps, live: true);
      expect(summary.total, 4);
      expect(summary.running, 1);
      expect(summary.failed, 1);
      expect(summary.added, 12);
      expect(summary.removed, 4);
      expect(summary.actions, '读 1\u3000搜 1\u3000改 1\u3000运行 1');
      ToolStep tool(String name) => ToolStep(key: name, id: name, name: name, summary: '');
      expect(
        summarizeSteps([tool('TodoWrite'), tool('Agent'), tool('Bash'), tool('Write'), tool('WebFetch')]).actions,
        '搜 1\u3000改 1\u3000运行 1\u3000子代理 1\u3000其他 1',
      );
      expect(stepDurationMs(steps[0]), 500);
      expect(stepDurationMs(steps[2]), 6500);
      expect(stepDurationMs(steps[3]), isNull);
    });

    test('summarizeFoldItems 跨多個 StepsItem 彙總整段工作過程', () {
      final summary = summarizeFoldItems([
        ThoughtItem(key: 't1', text: '分析問題'),
        StepsItem(
          key: 's1',
          steps: [
            ToolStep(
              key: '1',
              id: '1',
              name: 'Read',
              summary: 'a.dart',
              result: ResultEvent(uuid: 'r1', id: '1', ok: true),
            ),
            ToolStep(
              key: '2',
              id: '2',
              name: 'Edit',
              summary: 'a.dart',
              result: ResultEvent(uuid: 'r2', id: '2', ok: true, added: 5, removed: 2),
            ),
          ],
        ),
      ]);
      expect(summary.total, 2);
      expect(summary.added, 5);
      expect(summary.removed, 2);
      expect(summary.actions, '读 1\u3000改 1');
    });

    test('一步都沒有的過程寫想了幾次、說了幾段；有步驟時不寫', () {
      final thought = ThoughtItem(key: 't', text: '分析');
      final note = AssistantItem(key: 'a', text: '先看一下测试');
      expect(quietFoldSummary([thought, note, note]), '思考 1\u3000说明 2');
      expect(quietFoldSummary([note]), '说明 1');
      expect(
        quietFoldSummary([
          StepsItem(
            key: 's',
            steps: [ThinkingStep(key: 'k', text: '想')],
          ),
        ]),
        '思考 1',
      );
      expect(quietFoldSummary([CompactItem(key: 'c')]), '');
      expect(
        quietFoldSummary([
          thought,
          StepsItem(
            key: 's',
            steps: [ToolStep(key: '1', id: '1', name: 'Read', summary: 'a.dart')],
          ),
        ]),
        '',
      );
    });
  });
}
