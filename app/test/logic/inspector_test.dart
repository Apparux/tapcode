// 搬自 web/src/inspector.test.ts、changeScopes.test.ts、iconTabs.test.ts：同一批案例、同樣的預期值。網頁端存在 localStorage
// 的「已看」這裡存在 Prefs（savedReviewed 算存什麼，時刻由呼叫的人給），網頁端的 undefined 是 null。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/inspector.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/state/prefs.dart';

import '../test_now.dart';

void main() {
  group('已看', () {
    test('依會話存在本機，清空時刪掉那個會話', () {
      final prefs = Prefs.memory();
      void save(String session, Map<String, String> files) =>
          prefs.reviewed = savedReviewed(prefs.reviewed, session, files, testNow);
      Map<String, String> load(String session) => prefs.reviewed[session]?.files ?? {};
      save('s1', {'git\na.ts': 'modified:3:1'});
      save('s2', {'chat\nb.ts': 'edit:1:0'});
      expect(load('s1'), {'git\na.ts': 'modified:3:1'});
      save('s1', {});
      expect(load('s1'), <String, String>{});
      expect(load('s2'), {'chat\nb.ts': 'edit:1:0'});
    });

    test('只替最近用過的 40 個會話保留', () {
      ReviewedStore store = {};
      for (var index = 0; index < 45; index++) {
        store = savedReviewed(store, 's$index', {'git\na': 'x'}, 1000 + index);
      }
      expect(store['s0']?.files, isNull);
      expect(store['s4']?.files, isNull);
      expect(store['s5']?.files, {'git\na': 'x'});
      expect(store['s44']?.files, {'git\na': 'x'});
    });

    test('增刪行數變了就取消', () {
      const file = (path: 'a.ts', kind: 'modified', added: 3, removed: 1);
      final marks = {
        'git\na.ts': reviewMark(kind: file.kind, added: file.added, removed: file.removed),
        'chat\na.ts': 'edit:1:1',
      };
      expect(identical(staleRemoved(marks, 'git', [file]), marks), isTrue);
      expect(staleRemoved(marks, 'git', [(path: 'a.ts', kind: 'modified', added: 4, removed: 1)]), {
        'chat\na.ts': 'edit:1:1',
      });
    });

    test('不在清單裡的（例如已經提交）也取消；清單被截斷時先留著', () {
      final marks = {'git\na.ts': 'modified:3:1', 'git\nb.ts': 'modified:1:1'};
      const b = (path: 'b.ts', kind: 'modified', added: 1, removed: 1);
      expect(staleRemoved(marks, 'git', [b]), {'git\nb.ts': 'modified:1:1'});
      expect(identical(staleRemoved(marks, 'git', [b], complete: false), marks), isTrue);
    });
  });

  group('對話裡的編輯', () {
    List<TranscriptEvent> edit(String id, String path, int at, int added) => [
      ToolEvent(uuid: 'a$id', at: at, id: id, name: 'Edit', summary: path),
      ResultEvent(uuid: 'r$id', at: at + 1, id: id, ok: true, added: added, removed: 0, diff: []),
    ];
    final timeline = buildTimeline([
      UserEvent(uuid: 'u1', at: 100, text: '第一轮'),
      ...edit('1', 'a.ts', 110, 2),
      TurnEvent(at: 120, ms: 20),
      UserEvent(uuid: 'u2', at: 200, text: '第二轮'),
      ...edit('2', 'b.ts', 210, 1),
      QueuedEvent(at: 215, text: '顺便改 a'),
      ...edit('3', 'a.ts', 220, 3),
      // Codex 的改名：摘要是「舊 → 新」，記在新的路徑上。
      ...edit('4', 'c.ts → d.ts', 230, 0),
    ]);

    test('上一轮是最後一則你的提問（插入的訊息不算），還在進行也算', () {
      final last = lastPrompt(timeline)!;
      expect((timeline.items.firstWhere((item) => item.key == last) as UserItem).text, '第二轮');
      expect(
        [for (final file in transcriptEdits(timeline, prompt: last)) (file.path, file.added)],
        [('d.ts', 0), ('a.ts', 3), ('b.ts', 1)],
      );
    });

    test('這段對話：同一個檔案合併，最後改的在前', () {
      expect(
        [for (final file in transcriptEdits(timeline)) (file.path, file.added)],
        [('d.ts', 0), ('a.ts', 5), ('b.ts', 1)],
      );
    });
  });

  List<ScopeChipId> ids(List<ScopeChip> chips) => [for (final chip in chips) chip.id];

  group('scopeChips', () {
    test('git 倉庫、有可以對比的分支、問過了：上一轮、未提交、对比分支、这段对话', () {
      final chips = scopeChips(repo: true, branch: (base: 'main', commits: 3), last: 'u1', scope: ChangeScope.git);
      expect(ids(chips), [ScopeChipId.turn, ScopeChipId.git, ScopeChipId.branch, ScopeChipId.chat]);
      expect([for (final chip in chips) chip.label], ['上一轮', '未提交', '对比分支', '这段对话']);
      expect(chips[2].title, contains('main'));
      expect(chips[2].title, contains('3 个提交'));
      expect(chips[0].scope, ChangeScope.last);
    });

    test('沒有可以對比的分支（或還沒讀到）時沒有「对比分支」', () {
      expect(ids(scopeChips(repo: true, last: 'u1', scope: ChangeScope.git)), [
        ScopeChipId.turn,
        ScopeChipId.git,
        ScopeChipId.chat,
      ]);
    });

    test('不是 git 倉庫：只有上一轮與这段对话', () {
      expect(ids(scopeChips(repo: false, branch: (base: 'main', commits: 1), last: 'u1', scope: ChangeScope.chat)), [
        ScopeChipId.turn,
        ScopeChipId.chat,
      ]);
    });

    test('還沒有提問時沒有「上一轮」，看著某一輪時一定有', () {
      expect(ids(scopeChips(repo: true, scope: ChangeScope.git)), [ScopeChipId.git, ScopeChipId.chat]);
      expect(ids(scopeChips(repo: true, scope: const ChangeScope.turn('u1'))), [
        ScopeChipId.turn,
        ScopeChipId.git,
        ScopeChipId.chat,
      ]);
    });
  });

  test('chipOf：上一轮與某一輪都是「上一轮」那一格，其餘照範圍', () {
    expect(chipOf(ChangeScope.last), ScopeChipId.turn);
    expect(chipOf(const ChangeScope.turn('u2')), ScopeChipId.turn);
    expect(chipOf(ChangeScope.git), ScopeChipId.git);
    expect(chipOf(ChangeScope.branch), ScopeChipId.branch);
    expect(chipOf(ChangeScope.chat), ScopeChipId.chat);
  });

  group('turnSteps', () {
    const rounds = ['u1', 'u2', 'u3', 'u4', 'u5'];

    test('最後一輪：最新、倒數第 1 輪，往前跳到改過檔案的那一輪，沒有往後', () {
      expect(turnSteps(rounds, {'u1', 'u3'}, 'u5', 'u5'), (fromEnd: 1, latest: true, prev: 'u3', next: null));
    });

    test('中間的一輪：前後都只停在改過檔案的那幾輪，往後到了最後一輪是 last', () {
      expect(turnSteps(rounds, {'u1', 'u3'}, 'u5', 'u3'), (fromEnd: 3, latest: false, prev: 'u1', next: 'last'));
      expect(turnSteps(rounds, {'u1', 'u3', 'u4'}, 'u5', 'u3').next, 'u4');
    });

    test('看著一輪沒改檔案的（例如從交付卡打開）：照樣算得出前後與倒數第幾輪', () {
      expect(turnSteps(rounds, {'u1', 'u3'}, 'u5', 'u2'), (fromEnd: 4, latest: false, prev: 'u1', next: 'u3'));
    });

    test('第一輪沒有往前；不在清單裡的提問（還沒讀進來）不寫倒數第幾輪', () {
      expect(turnSteps(rounds, {'u1', 'u3'}, 'u5', 'u1').prev, isNull);
      expect(turnSteps(rounds, {'u1'}, 'u5', 'old'), (fromEnd: null, latest: false, prev: null, next: null));
    });
  });

  group('tabStep', () {
    test('左右鍵到前一個、後一個', () {
      expect(tabStep('ArrowRight', 2, 7), 3);
      expect(tabStep('ArrowLeft', 2, 7), 1);
    });

    test('頭尾接起來：最後一個往右回到第一個，第一個往左到最後一個', () {
      expect(tabStep('ArrowRight', 6, 7), 0);
      expect(tabStep('ArrowLeft', 0, 7), 6);
    });

    test('Home、End 到第一個、最後一個', () {
      expect(tabStep('Home', 4, 7), 0);
      expect(tabStep('End', 1, 7), 6);
    });

    test('其他鍵照常處理（上下鍵、Enter、字母都不管）', () {
      for (final key in ['ArrowUp', 'ArrowDown', 'Enter', ' ', 'a']) {
        expect(tabStep(key, 2, 7), isNull);
      }
    });

    test('只有一個分頁時哪個方向都是它，沒有分頁時不管', () {
      expect(tabStep('ArrowRight', 0, 1), 0);
      expect(tabStep('ArrowLeft', 0, 1), 0);
      expect(tabStep('ArrowRight', 0, 0), isNull);
    });
  });

  test('面板狀態依會話記在記憶體裡；patch 沒給的欄位不動，給了 null 就清掉', () {
    clearInspectorViews();
    final view = inspectorViewOf('s1');
    expect(view.value.tab, InspectorTab.details);
    view.value = view.value.patch(tab: InspectorTab.changes, diff: 'a.ts', scope: const ChangeScope.turn('u1'));
    expect(identical(inspectorViewOf('s1'), view), isTrue);
    expect(inspectorViewOf('s2').value.tab, InspectorTab.details);
    final next = view.value.patch(agent: 'x');
    expect(next.diff, 'a.ts');
    expect(next.scope, const ChangeScope.turn('u1'));
    expect(next.patch(diff: null).diff, isNull);
  });
}
