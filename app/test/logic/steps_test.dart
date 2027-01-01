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

  group('ongoingStepsRound', () {
    ToolStep read(String id) => ToolStep(key: 'k:$id', id: id, name: 'Read', summary: '$id.dart');

    test('未在工作中時不回傳進行中步驟', () {
      final items = <Item>[
        UserItem(key: 'u1', text: '檢查'),
        StepsItem(key: 's1', steps: [read('a')]),
      ];
      final ongoing = ongoingStepsRound(items, live: false);
      expect(ongoing.roundKey, isNull);
      expect(ongoing.activeStepsIndex, -1);
    });

    test('步驟後面插入說明文字、思考或中途訊息時，最新步驟索引仍指向該段步驟；下一段步驟出現才切換', () {
      final base = <Item>[
        UserItem(key: 'u1', text: '檢查'),
        StepsItem(key: 's1', steps: [read('a')]),
      ];
      expect(ongoingStepsRound(base, live: true), (roundKey: 'turn:u1', roundStart: 0, activeStepsIndex: 1));

      final withProse = <Item>[
        ...base,
        AssistantItem(key: 'a1', text: '已檢查第一處，接著核對測試。'),
        ThoughtItem(key: 'th1', text: '確認邊界條件'),
        UserItem(key: 'u_steer', text: '順便看日誌', queued: true),
      ];
      expect(ongoingStepsRound(withProse, live: true), (roundKey: 'turn:u1', roundStart: 0, activeStepsIndex: 1));

      final withNextSteps = <Item>[
        ...withProse,
        StepsItem(key: 's2', steps: [read('b')]),
      ];
      expect(ongoingStepsRound(withNextSteps, live: true), (roundKey: 'turn:u1', roundStart: 0, activeStepsIndex: 5));
    });

    test('新一輪剛開始尚未產生步驟時，不誤指向上一輪的步驟', () {
      final items = <Item>[
        UserItem(key: 'u1', text: '第一輪'),
        StepsItem(key: 's1', steps: [read('a')]),
        AssistantItem(key: 'a1', text: '完成。'),
        TurnItem(key: 't1', ms: 1000),
        UserItem(key: 'u2', text: '第二輪'),
      ];
      expect(ongoingStepsRound(items, live: true), (roundKey: 'turn:u2', roundStart: 4, activeStepsIndex: -1));
    });
  });

  group('sliceStepEntries', () {
    ToolStep read(int i) => ToolStep(key: 'r$i', id: 'r$i', name: 'Read', summary: 'file_$i.dart');
    ToolStep grep(int i) => ToolStep(key: 'g$i', id: 'g$i', name: 'Grep', summary: 'pat_$i');
    ToolStep edit(int i) => ToolStep(key: 'e$i', id: 'e$i', name: 'Edit', summary: 'edit_$i.dart');
    ToolStep bash(int i) => ToolStep(key: 'b$i', id: 'b$i', name: 'Bash', summary: 'cmd_$i', description: '命令 $i');

    test('未超過上限（含 3 個前置讀檔加 2 條展開命令組＝手機 5 列）時不截斷', () {
      final entries = groupCommands([read(1), read(2), read(3), bash(1), bash(2)]);
      final sliced = sliceStepEntries(entries, maxRows: mobileAutoStepRows, isGroupOpen: (_, _) => true);
      expect(sliced.hiddenSteps, 0);
      expect(sliced.entries.length, 4);
      expect(sliced.entries.last.shownSteps, isNull);
    });

    test('單一步驟超過電腦 8 列與手機 5 列時，只保留最近幾列並計算前面隱藏步數', () {
      final entries = groupCommands([for (var i = 1; i <= 12; i++) read(i)]);
      final desk = sliceStepEntries(entries, maxRows: desktopAutoStepRows, isGroupOpen: (_, _) => false);
      expect(desk.hiddenSteps, 4);
      expect(desk.entries.length, 8);
      expect((desk.entries.first.entry as SingleStep).step.key, 'r5');

      final phone = sliceStepEntries(entries, maxRows: mobileAutoStepRows, isGroupOpen: (_, _) => false);
      expect(phone.hiddenSteps, 7);
      expect(phone.entries.length, 5);
      expect((phone.entries.first.entry as SingleStep).step.key, 'r8');
    });

    test('新分組下展開與收起的命令組（含單條命令與緊接讀搜）步數裁切不重複也不遺漏', () {
      final thirty = groupCommands([for (var i = 1; i <= 30; i++) bash(i)]);
      final desk = sliceStepEntries(thirty, maxRows: desktopAutoStepRows, isGroupOpen: (_, _) => true);
      expect(desk.hiddenSteps, 22);
      expect(desk.entries.length, 1);
      expect((desk.entries.single.entry as CommandGroup).count, 30);
      expect(desk.entries.single.shownSteps!.map((s) => s.key).toList(), [for (var i = 23; i <= 30; i++) 'b$i']);

      // 前段：2 個前置讀檔 + 1 組含「2 條命令＋緊接 1 讀 1 搜（共 4 步）」的命令組；後段由 Edit 斷開接 8 個獨立步驟。
      final mixed = groupCommands([
        read(1),
        read(2),
        bash(1),
        bash(2),
        read(99),
        grep(99),
        for (var i = 1; i <= 8; i++) edit(i),
      ]);
      expect(commandGroupExtraStats((mixed[2] as CommandGroup).steps), '读 1\u3000搜 1');
      // 命令組已收起且被後面 8 個編輯步驟推到電腦 8 列上限外：隱藏步數＝2 個前置讀檔＋組內 4 步＝6 步。
      final pushedOut = sliceStepEntries(mixed, maxRows: desktopAutoStepRows, isGroupOpen: (_, _) => false);
      expect(pushedOut.hiddenSteps, 6);
      expect(pushedOut.entries.length, 8);

      // 命令組仍在可見列內（後面只有 6 個編輯步驟，收起的命令組佔第 7 列、read(2) 佔第 8 列）：只有 read(1) 被收起（前面 1 步）。
      final stillVisible = groupCommands([
        read(1),
        read(2),
        bash(1),
        read(99),
        grep(99),
        for (var i = 1; i <= 6; i++) edit(i),
      ]);
      final keptInWindow = sliceStepEntries(stillVisible, maxRows: desktopAutoStepRows, isGroupOpen: (_, _) => false);
      expect(keptInWindow.hiddenSteps, 1);
      expect(keptInWindow.entries.length, 8);

      // 最新一組展開（含單條命令＋2 讀＋3 搜＝6 步）在手機 5 列上限下：只露出組內末尾 5 步，前面 1 步收起。
      final openMixedTail = groupCommands([bash(1), read(1), read(2), grep(1), grep(2), grep(3)]);
      final phoneCut = sliceStepEntries(openMixedTail, maxRows: mobileAutoStepRows, isGroupOpen: (_, _) => true);
      expect(phoneCut.hiddenSteps, 1);
      expect(phoneCut.entries.single.shownSteps!.length, 5);
    });

    test('思考不算步驟：前面 N 步只計工具步數，且自動展開列數優先留給步驟', () {
      ThinkingStep think(int i) => ThinkingStep(key: 'th$i', text: '**思考 $i**\n\n细节 $i');
      // 10 個工具步與 10 段思考交錯（共 20 列）。
      final interleaved = groupCommands([
        for (var i = 1; i <= 10; i++) ...[think(i), read(i)],
      ]);

      // 電腦上限 8 列：至少 6 列留給步驟、思考最多 2 列；「前面 N 步」只算被收起的 4 個工具步（10 - 6 = 4）。
      final desk = sliceStepEntries(interleaved, maxRows: desktopAutoStepRows, isGroupOpen: (_, _) => false);
      expect(desk.entries.length, 8);
      final deskTools = desk.entries.where((e) => (e.entry as SingleStep).step is ToolStep).toList();
      final deskThoughts = desk.entries.where((e) => (e.entry as SingleStep).step is ThinkingStep).toList();
      expect(deskTools.length, 6);
      expect(deskThoughts.length, 2);
      expect(desk.hiddenSteps, 4);

      // 手機上限 5 列：至少 4 列留給步驟、思考最多 1 列；「前面 N 步」只算被收起的 6 個工具步（10 - 4 = 6）。
      final phone = sliceStepEntries(interleaved, maxRows: mobileAutoStepRows, isGroupOpen: (_, _) => false);
      expect(phone.entries.length, 5);
      final phoneTools = phone.entries.where((e) => (e.entry as SingleStep).step is ToolStep).toList();
      final phoneThoughts = phone.entries.where((e) => (e.entry as SingleStep).step is ThinkingStep).toList();
      expect(phoneTools.length, 4);
      expect(phoneThoughts.length, 1);
      expect(phone.hiddenSteps, 6);

      // 4 個工具步加 3 段思考（共 7 列 > 手機 5 列）：較早的思考因讓位被收起時，將最早 1 步一併收進「前面 1 步」，避免隱藏思考無法點開。
      final sevenRows = groupCommands([think(1), read(1), think(2), read(2), think(3), read(3), read(4)]);
      final phoneSeven = sliceStepEntries(sevenRows, maxRows: mobileAutoStepRows, isGroupOpen: (_, _) => false);
      expect(phoneSeven.hiddenSteps, 1);
      expect(phoneSeven.entries.length, 4);

      // 3 個工具步加 3 段思考（共 6 列 > 手機 5 列）：步驟只用 3 列，空出的列數留給思考；只有最早的思考與最早 1 步收起。
      final sixRows = groupCommands([think(1), read(1), think(2), read(2), think(3), read(3)]);
      final phoneSix = sliceStepEntries(sixRows, maxRows: mobileAutoStepRows, isGroupOpen: (_, _) => false);
      expect(phoneSix.hiddenSteps, 1);
      expect([for (final item in phoneSix.entries) (item.entry as SingleStep).step.key], ['th2', 'r2', 'th3', 'r3']);
    });
  });
}
