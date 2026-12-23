// 設定 → Agent（lib/pages/settings/agents_page.dart、agent_detail.dart）：CLI 清單點進每個 CLI 的總覽，頂端列出還在用舊設定的
// 執行中會話。截圖跟網頁端量的比（app/tool/spec/measure.mjs 的 settings 情境：`SECTION=Agent CLICK="Claude Code"`）。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';

import 'golden_tones.dart';
import 'settings_test.dart' show FakeApi, fakeInfo, open, tapText;

/// 假的後端另外回的：設定檔清單、整理過的設定、hook、對話解析。
Object? agentAnswers(String method, String path, Object? body) {
  if (method == 'POST' && path == '/agents/programs') return {'updated': 0};
  if (method == 'POST' && path.endsWith('/reconnect')) return {'scheduled': 1};
  if (method != 'GET') return null;
  if (path.endsWith('/files')) {
    return [
      {
        'id': 'settings',
        'label': 'settings.json',
        'path': '~/.claude/settings.json',
        'format': 'json',
        'note': '设置：模型、权限、环境变量',
        'exists': true,
        'modified': DateTime(2026, 11, 12, 9, 5).millisecondsSinceEpoch,
      },
      {
        'id': 'memory',
        'label': 'CLAUDE.md',
        'path': '~/.claude/CLAUDE.md',
        'format': 'markdown',
        'note': '全局说明',
        'exists': false,
      },
    ];
  }
  if (path.endsWith('/files/settings')) {
    return {'path': '~/.claude/settings.json', 'content': '{}\n', 'etag': 'e1', 'exists': true, 'format': 'json'};
  }
  if (path.endsWith('/current')) {
    return {
      'file': {'path': '~/.claude/settings.json', 'exists': true},
      'items': [],
      'env': [],
      'inherited': [],
      'providers': [],
      'profiles': [],
    };
  }
  if (path.endsWith('/hooks')) return {'hooks': []};
  if (path.endsWith('/parser')) return {'version': 5, 'census': null};
  return null;
}

Session _stale(String id, String title, {String state = 'idle', bool pending = false}) => Session.fromJson({
  'id': id,
  'projectId': 'p1',
  'title': 'demo · Claude Code',
  'name': title,
  'agent': 'claude',
  'status': 'running',
  'createdAt': 1,
  'updatedAt': 1,
  'cli': {'state': state},
  'reconnect': {'config': 'c1', 'pending': pending},
});

Future<FakeApi> _open(WidgetTester tester, {Brightness brightness = Brightness.light, bool desktop = false}) async {
  final opened = await open(tester, brightness: brightness, desktop: desktop);
  opened.workspace.api.extra = agentAnswers;
  return opened.workspace.api;
}

void main() {
  for (final brightness in lightOnly) {
    testWidgets('點 CLI 打開它的總覽：版本、登入狀態，「设置」與「运行与维护」一列一項（${brightness.name}）', (tester) async {
      final api = await _open(tester, brightness: brightness);
      await tapText(tester, 'Agent');
      // 這個假的後端沒有 agentPrograms：不比對程序檔。
      expect(api.requests.where((item) => item.$2 == '/agents/programs'), isEmpty);
      await tester.tap(find.bySemanticsLabel('Claude Code 的设置'));
      await tester.pumpAndSettle();
      expect(find.text('v2.1.321'), findsWidgets);
      expect(find.text('已登录'), findsWidgets);
      expect(find.text('运行与维护'), findsOneWidget);
      // 多組配置只在頭部的膠囊打開，「运行与维护」裡不再重複一列。
      expect(find.bySemanticsLabel('打开多组配置，当前使用默认'), findsOneWidget);
      expect(find.text('多组配置'), findsNothing);
      expect(find.text('/usr/bin/claude'), findsOneWidget);
      expect(find.text('v5 · 尚未体检'), findsOneWidget);
      await expectLater(
        find.byType(Navigator),
        matchesGoldenFile('goldens/settings_agent_detail_${brightness.name}.png'),
      );
    });
  }

  testWidgets('「任务清单」開關：預設關閉並寫明原因；打開時送 PUT，換上後端回的設定與說明', (tester) async {
    var enabled = false;
    Map<String, Object?> claude() => {
      'id': 'claude',
      'name': 'Claude Code',
      'available': true,
      'executable': '/usr/bin/claude',
      'taskTools': enabled,
    };
    final opened = await open(
      tester,
      extra: (method, path, body) {
        if (method == 'GET' && path == '/info') {
          final info = fakeInfo();
          return {
            ...info,
            'agents': [claude(), ...(info['agents']! as List).skip(1)],
          };
        }
        if (method == 'PUT' && path == '/agents/claude/task-tools') {
          enabled = (body! as Map)['enabled'] == true;
          return claude();
        }
        return agentAnswers(method, path, body);
      },
    );
    final api = opened.workspace.api;
    await tapText(tester, 'Agent');
    await tester.tap(find.bySemanticsLabel('Claude Code 的设置'));
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey('row:task-tools'));
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    expect(find.textContaining('默认关闭。Claude Code 用 Claude 5 系列模型时默认不提供任务清单工具'), findsOneWidget);
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(api.requests.where((item) => item.$1 == 'PUT' && item.$2 == '/agents/claude/task-tools').single.$3, {
      'enabled': true,
    });
    expect(find.textContaining('已开启。启动时加上环境变量 CLAUDE_CODE_ENABLE_TODO_TOOLS=1'), findsOneWidget);
  });

  testWidgets('執行內核沒回「任务清单」這一項（舊版、或不支援的 CLI）：不顯示開關', (tester) async {
    await _open(tester);
    await tapText(tester, 'Agent');
    await tester.tap(find.bySemanticsLabel('Claude Code 的设置'));
    await tester.pumpAndSettle();
    expect(find.text('运行与维护'), findsOneWidget);
    expect(find.byKey(const ValueKey('row:task-tools')), findsNothing);
  });

  testWidgets('還在用舊設定的會話列在清單頂端，「重新连接」照 CLI 排定', (tester) async {
    final opened = await open(tester);
    final api = opened.workspace.api..extra = agentAnswers;
    opened.workspace.space.sessions = [
      _stale('s1', '修好登录'),
      _stale('s2', '整理文档', state: 'working'),
      _stale('s3', '排定了的', state: 'working', pending: true),
    ];
    await tapText(tester, 'Agent');
    expect(find.text('3 个会话仍在使用旧的配置'), findsOneWidget);
    expect(find.text('1 个会话正在工作，将在这一轮完成后重新连接'), findsOneWidget);
    expect(find.text('修好登录'), findsOneWidget);
    expect(find.text('空闲'), findsOneWidget);
    expect(find.text('工作中'), findsOneWidget);
    expect(find.text('这一轮完成后重新连接'), findsOneWidget);
    await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/settings_agent_reconnect_light.png'));
    await tester.tap(find.text('重新连接'));
    await tester.pumpAndSettle();
    expect(api.requests.where((item) => item.$1 == 'POST' && item.$2 == '/agents/claude/reconnect'), hasLength(1));

    // 總覽頂上就地提示。
    await tester.tap(find.bySemanticsLabel('Claude Code 的设置'));
    await tester.pumpAndSettle();
    expect(find.text('3 个运行中的会话仍在使用旧的设置'), findsOneWidget);
    expect(find.text('重新连接后生效，对话继续；正在工作的会话在这一轮完成后重新连接'), findsOneWidget);
  });

  testWidgets('電腦上在右邊那一欄裡換：小頁面自己寫標題，返回回到總覽', (tester) async {
    await _open(tester, desktop: true);
    await tester.tap(find.bySemanticsLabel(RegExp('^Agent')).first);
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Claude Code 的设置'));
    await tester.pumpAndSettle();
    expect(find.text('运行与维护'), findsOneWidget);
    await tapText(tester, '程序');
    expect(find.bySemanticsLabel('返回Claude Code'), findsOneWidget);
    expect(find.text('自动在 PATH 与 nvm、npm、bun、~/.local/bin 等常见位置查找，也可以手动指定'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('返回Claude Code'));
    await tester.pumpAndSettle();
    expect(find.text('运行与维护'), findsOneWidget);
  });

  testWidgets('電腦上推進兩層：返回鍵、各層名稱與目前這一頁排在同一行', (tester) async {
    await _open(tester, desktop: true);
    await tester.tap(find.bySemanticsLabel(RegExp('^Agent')).first);
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Claude Code 的设置'));
    await tester.pumpAndSettle();
    await tapText(tester, '程序');
    final back = tester.getRect(find.bySemanticsLabel('返回上一层'));
    final top = tester.getRect(find.bySemanticsLabel('返回Agent'));
    final parent = tester.getRect(find.bySemanticsLabel('返回Claude Code'));
    expect(top.center.dy, moreOrLessEquals(back.center.dy, epsilon: 1));
    expect(parent.center.dy, moreOrLessEquals(back.center.dy, epsilon: 1));
    expect(top.left, greaterThan(back.right - 1));
    expect(parent.left, greaterThan(top.right));
    // 每一層只有字的寬度，不撐滿整行。
    expect(top.width, lessThan(120));
  });
}
