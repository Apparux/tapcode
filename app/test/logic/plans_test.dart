// 搬自 web/src/plans.test.ts：新會話首頁用到的函式（planWorktreeName、planNameProblem、newCompareId、leadBrief、
// dropPlan、editingPlan）與比較面板的（planGroup、planLead、groupTitle；changeTotals 在 dispatch_test.dart）的案例，同樣
// 的預期值；另加比較面板的欄數與狀態（compareColumns、planState、compareBase）。會話欄的方案組（bundlePlans）的案例也搬了；
// 電腦標籤列的 tabEntries 還沒搬，那一頁做到時一起搬。
// newCompareId 沒有 randomUUID 的那一項不搬：Dart 這邊一律用系統的安全亂數照 UUID 的寫法產生。
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/format.dart' show RowTone;
import 'package:tap_code/logic/plans.dart';

Session make(String id, [Map<String, Object?> patch = const {}]) => Session.fromJson({
  'id': id,
  'projectId': 'p',
  'title': id,
  'agent': 'claude',
  'executable': 'claude',
  'args': <String>[],
  'createdAt': 1,
  'status': 'running',
  'exitCode': null,
  ...patch,
});
Map<String, Object?> tag(String plan, [String id = 'g1']) => {'id': id, 'plan': plan, 'plans': 3};
Map<String, Object?> lead([String id = 'g1']) => {'id': id, 'plan': '', 'plans': 2, 'lead': true, 'brief': '统筹一下'};

void main() {
  group('plan names', () {
    test('adds -a, -b, -c after the name you wrote', () {
      expect(
        [
          for (final index in [0, 1, 2]) planWorktreeName(' login ', index),
        ],
        ['login-a', 'login-b', 'login-c'],
      );
    });

    test('keeps two characters free for the suffix', () {
      expect(planNameProblem('login'), isNull);
      expect(planNameProblem('a' * 38), isNull);
      expect(planNameProblem('a' * 39), '名称最多 38 个字符（后面还要加 -a、-b）');
      expect(planNameProblem(''), '填写 worktree 名称');
      expect(planNameProblem('-bad'), startsWith('名称只能用'));
    });
  });

  group('compare ids', () {
    test('only uses characters the backend accepts', () {
      expect(newCompareId(), matches(RegExp(r'^[A-Za-z0-9-]{1,64}$')));
      // 每次不一樣；照 UUID v4 的寫法。
      expect(newCompareId(), isNot(newCompareId()));
      expect(
        newCompareId(math.Random(1)),
        matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')),
      );
    });
  });

  group('the lead of a group', () {
    test('gets a brief that says where every plan is and how to finish', () {
      final text = leadBrief(
        '登录失败时自动重试',
        [
          (letter: 'A', setup: 'Claude Code · Opus · Max', dir: '/p/.tap-code/worktrees/x-a', branch: 'tap/x-a'),
          (letter: 'B', setup: 'Codex · GPT-6.1-Sol', dir: '/p/.tap-code/worktrees/x-b', branch: 'tap/x-b'),
        ],
        'main',
        'abc1234',
        'tap/x',
      );
      expect(text, contains('同一个任务交给了 2 个方案'));
      expect(text, contains('任务：\n登录失败时自动重试'));
      expect(text, contains('- 方案 A（Claude Code · Opus · Max）：目录 /p/.tap-code/worktrees/x-a，分支 tap/x-a'));
      expect(text, contains('`git diff abc1234`'));
      expect(text, contains('分支 tap/x，从 main 开出来'));
    });
  });

  group('新会话頁的方案標籤', () {
    test('移除一個方案：後面的往前遞補，統籌的設定不動', () {
      final list = ['A', 'B', 'C', 'lead'];
      expect(dropPlan(list, 1), ['A', 'C', null, 'lead']);
      expect(dropPlan(list, 2), ['A', 'B', null, 'lead']);
      // 沒設定過的位置照樣是空的。
      final sparse = List<String?>.filled(planSlots, null)..[planLead] = 'lead';
      expect(dropPlan(sparse, 1)[planLead], 'lead');
    });

    test('下方那一排設定的方案：單一會話是 A；統籌移除後回到 A；選中的方案移除後取最後一個', () {
      expect(editingPlan(false, 2, 3, true), 0);
      expect(editingPlan(true, 1, 3, true), 1);
      expect(editingPlan(true, planLead, 2, true), planLead);
      expect(editingPlan(true, planLead, 2, false), 0);
      expect(editingPlan(true, 2, 2, true), 1);
    });
  });

  group('plan groups', () {
    test('lists the plans of one group in order, without replaced runs or hidden plans', () {
      final sessions = [
        make('c', {'compare': tag('C'), 'createdAt': 3}),
        make('a-old', {'compare': tag('A'), 'status': 'exited', 'createdAt': 1}),
        make('a', {'compare': tag('A'), 'replaces': 'a-old', 'createdAt': 5}),
        make('b', {'compare': tag('B'), 'createdAt': 2}),
        make('hidden', {'compare': tag('B'), 'hiddenAt': 9}),
        make('other', {'compare': tag('A', 'g2')}),
        make('plain'),
      ];
      expect([for (final session in planGroup(sessions, 'g1', null)) session.id], ['a', 'b', 'c']);
      expect([for (final session in planGroup(sessions, 'g2', null)) session.id], ['other']);
      expect(planGroup(sessions, 'missing', null), isEmpty);
    });
  });

  group('grouping plans', () {
    test('puts the plans of a group under one entry where the newest one was', () {
      // 資料夾裡新的在上。
      final sessions = [
        make('x', {'createdAt': 9}),
        make('b', {'compare': tag('B'), 'createdAt': 8}),
        make('y', {'createdAt': 7}),
        make('a', {'compare': tag('A'), 'createdAt': 6}),
        make('lone', {'compare': tag('A', 'g2'), 'createdAt': 5}),
      ];
      final entries = [
        for (final entry in bundlePlans(sessions))
          switch (entry) {
            NavSession(:final session) => session.id,
            NavPlans(:final id, :final sessions) => '$id:${sessions.map((session) => session.id).join(',')}',
          },
      ];
      // 只剩一個方案的組照一般的會話列。
      expect(entries, ['x', 'g1:a,b', 'y', 'lone']);
    });
  });

  group('the lead of a group', () {
    test('is not a plan, but heads the group', () {
      final sessions = [
        make('l', {'compare': lead(), 'createdAt': 9}),
        make('x', {'createdAt': 8}),
        make('a', {'compare': tag('A'), 'createdAt': 6}),
        make('b', {'compare': tag('B'), 'createdAt': 7}),
      ];
      expect([for (final session in planGroup(sessions, 'g1', null)) session.id], ['a', 'b']);
      expect(groupLead(sessions, 'g1', null)?.id, 'l');
      // 會話欄：放在組裡最新的那個（統籌）的位置，統籌是上面那一列。
      final entries = bundlePlans(sessions);
      expect([for (final entry in entries) _entryId(entry)], ['g1', 'x']);
      final group = entries.first as NavPlans;
      expect(group.lead?.id, 'l');
      expect([for (final session in group.sessions) session.id], ['a', 'b']);
    });

    test('names the group after plan A, or the task in the lead name before plan A has a topic', () {
      final plan = make('a', {'compare': tag('A'), 'topic': '登录失败时自动重试'});
      final leader = make('l', {'compare': lead(), 'name': '统筹：登录失败时自动重试，超时改成 30 秒'});
      expect(groupTitle([plan], leader), '登录失败时自动重试');
      expect(
        groupTitle([
          make('a', {'compare': tag('A')}),
        ], leader),
        '登录失败时自动重试，超时改成 30 秒',
      );
    });
  });

  // CompareSheet.tsx：面板上方寫合併回哪裡、方案現在怎麼樣、`.compare-grid` 排幾欄。
  group('比较方案', () {
    test('各方案的 base 一樣時寫出來，不一樣時寫「去」', () {
      Map<String, Object?> tree(String base) => {
        'name': 'x',
        'path': '/x',
        'branch': 'tap/x',
        'base': base,
        'baseCommit': 'a',
      };
      expect(
        compareBase([
          make('a', {'worktree': tree('main')}),
          make('b', {'worktree': tree('main')}),
        ]),
        ' main',
      );
      expect(
        compareBase([
          make('a', {'worktree': tree('main')}),
          make('b', {'worktree': tree('dev')}),
        ]),
        '去',
      );
      expect(compareBase([make('a')]), '去');
    });

    test('方案的狀態：已結束、空闲，其餘照會話欄', () {
      expect(planState(make('a', {'status': 'exited'}), 0), (tone: RowTone.idle, text: '已结束'));
      expect(planState(make('a'), 0), (tone: RowTone.idle, text: '空闲'));
    });

    test('欄數：手機一欄；電腦並排，空的欄收掉（有沒有統籌都一樣）', () {
      expect(compareColumns(362, 2), 1);
      // 有統籌時也一樣：統籌那一張在格線外面，兩個方案分兩欄，不留空欄。
      expect(compareColumns(718, 2), 2);
      expect(compareColumns(718, 3), 3);
      expect(compareColumns(718, 4), 3);
      expect(compareColumns(100, 3), 1);
    });
  });
}

/// 一項是哪個會話，或哪一組。
String _entryId(NavEntry entry) => switch (entry) {
  NavSession(:final session) => session.id,
  NavPlans(:final id) => id,
};
