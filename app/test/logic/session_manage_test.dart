// 搬自 web/src/sessionManage.test.ts（同樣的資料與預期值）。網頁端 nameChange 傳回 undefined（不送）的這裡是 `unchanged`。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/cli/claude_permissions.dart';
import 'package:tap_code/logic/agent_files.dart';
import 'package:tap_code/logic/session_manage.dart';
import 'package:tap_code/logic/usage.dart';

Session session({String? name}) => Session(
  id: 's1',
  projectId: 'p1',
  title: 'web-app · claude',
  agent: 'claude',
  createdAt: 0,
  status: 'running',
  topic: '升级 React 19',
  name: name,
);

void main() {
  group('名稱欄', () {
    test('沒有自己取的名稱：照 CLI 的標題，沒改就不送', () {
      expect(cliTitle(session()), '升级 React 19');
      expect(nameChange('升级 React 19', session()).unchanged, isTrue);
      expect(nameChange('  ', session()).unchanged, isTrue);
    });

    test('取一個新的名稱（去掉頭尾空白，最多 100 個字）', () {
      expect(nameChange('  登录页  ', session()), (unchanged: false, name: '登录页'));
      expect(nameChange('长' * 120, session()).name, hasLength(100));
    });

    test('有自己取的名稱：清空或寫回 CLI 的標題是改回 CLI 的標題，一樣的不送', () {
      final named = session(name: '登录页');
      expect(cliTitle(named), '升级 React 19');
      expect(nameChange('', named), (unchanged: false, name: null));
      expect(nameChange('升级 React 19', named), (unchanged: false, name: null));
      expect(nameChange('登录页', named).unchanged, isTrue);
      expect(nameChange('登录页改版', named), (unchanged: false, name: '登录页改版'));
    });
  });

  group('權限那一列', () {
    RulesSource rules(List<String> allow, [List<String> deny = const []]) => (
      loading: false,
      error: null,
      json: {
        'permissions': {'allow': allow, 'deny': deny},
        'model': 'opus',
      },
    );
    RulesSource json(Map<String, dynamic>? value, {bool loading = false, String? error}) =>
        (loading: loading, error: error, json: value);

    test('數允許、詢問、拒絕一共幾條', () {
      expect(
        ruleTotal({
          'permissions': {
            'allow': ['a', 'b'],
            'ask': ['c'],
            'deny': ['d', 3],
          },
        }),
        4,
      );
      expect(ruleTotal({}), 0);
      expect(ruleTotal(null), 0);
    });

    test('本會話允許的與本專案的（兩個檔加起來）', () {
      expect(permissionsSummary(1, rules(['Bash(npm test:*)']), rules([], ['Read(./.env)'])), (
        text: '本会话允许 1 条 · 本项目 2 条',
        warn: false,
      ));
      expect(permissionsSummary(0, rules(['x']), json({})), (text: '本项目 1 条', warn: false));
    });

    test('都沒有就只照全局的；還在讀、讀不懂、讀不到照實寫', () {
      expect(permissionsSummary(0, json({}), json({})).text, '只照全局的规则');
      expect(permissionsSummary(2, json(null, loading: true), json({})).text, '正在读取…');
      expect(permissionsSummary(0, json(null), json({})), (text: 'settings.local.json 格式有误', warn: true));
      expect(permissionsSummary(0, json({}), json(null, error: '没有权限')), (text: '没有权限', warn: true));
    });
  });

  group('設定檔那一列', () {
    AgentFile file(String label, bool exists) => AgentFile(id: label, label: label, path: label, exists: exists);

    test('寫已經有的是哪幾個，多的寫一共幾個', () {
      expect(filesSummary([file('CLAUDE.md', false), file('settings.json', false)]), '都还没有，点了新建');
      expect(filesSummary([file('CLAUDE.md', true), file('settings.json', false)]), 'CLAUDE.md');
      expect(
        filesSummary([file('settings.local.json', true), file('settings.json', true), file('CLAUDE.md', true)]),
        'settings.local.json、settings.json 等 3 个',
      );
    });
  });

  group('用量那一列', () {
    SessionUsageReport report({
      double? cost,
      bool partial = false,
      int input = 1200,
      int output = 300,
      int read = 24000,
    }) => SessionUsageReport.fromJson({
      'generatedAt': 0,
      'total': {'input': input, 'output': output, 'cacheRead': read, 'cacheWrite': 0, 'costUsd': ?cost},
      'byModel': [],
      'conversations': [],
      'costPartial': partial,
    });

    test('花費與 token 數；查不到標價只寫 token；部分查不到標上 +', () {
      expect(usageSummary(report(cost: 0.0234)), r'$0.02 · 25.5k tokens');
      expect(usageSummary(report()), '25.5k tokens');
      expect(usageSummary(report(cost: 1.5, partial: true)), r'$1.50+ · 25.5k tokens');
    });

    test('還沒有用量時是空的', () {
      expect(usageSummary(null), '');
      expect(usageSummary(report(cost: 0, input: 0, output: 0, read: 0)), '');
    });
  });
}
