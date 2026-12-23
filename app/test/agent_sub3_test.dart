// 設定 → Agent 的版本與更新、更新說明、安裝、程序路徑、加進來的 CLI 的命令、添加 CLI 與检测本机的 Agent
// （lib/pages/settings/agent_version.dart、agent_install.dart、agent_paths.dart、agent_command.dart、add_agent_sheet.dart、
// detect_agents_sheet.dart）。截圖跟網頁端量的比（app/tool/spec/agent-sub3.mjs，同一份假的資料）；點了發生什麼照假的後端
// 收到的請求比。更新、安裝、添加、移除只在這裡對假的 Api 驗，不在真的後端上按。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/settings/add_agent_sheet.dart';
import 'package:tap_code/pages/settings/agent_command.dart';
import 'package:tap_code/pages/settings/agent_install.dart';
import 'package:tap_code/pages/settings/agent_paths.dart';
import 'package:tap_code/pages/settings/agent_scope.dart';
import 'package:tap_code/pages/settings/agent_version.dart';
import 'package:tap_code/pages/settings/detect_agents_sheet.dart';
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/theme/theme.dart';

import 'golden_tones.dart';
import 'pages_fakes.dart';

final _at = DateTime(2026, 11, 12, 10, 30).millisecondsSinceEpoch;

const _notes = [
  {
    'version': '2.1.323',
    'date': '2026-11-11T04:48:10Z',
    'items': [
      '新增 `/tui fullscreen`，全屏画面下滚动更顺',
      '修复 `--resume` 之后权限模式没有恢复的问题',
      '`settings.json` 的 `env` 支持引用其他变量',
      'Hook 的输出超过 10 KB 时改存到文件',
      '改进 MCP 服务器断线后的重连',
      '修复 Windows 上路径里有空格时找不到 `git`',
      '状态栏显示当前的输出风格',
    ],
    'hidden': 2,
  },
  {
    'version': '2.1.322',
    'date': '2026-11-09',
    'items': ['修复长对话压缩之后偶尔重复输出', '`/model` 的清单加上别名'],
  },
];

Map<String, Object?> _releaseNewer() => {
  'supported': true,
  'current': '2.1.321',
  'latest': '2.1.323',
  'channel': 'latest',
  'newer': true,
  'notes': _notes,
  'more': 3,
  'url': 'https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md',
  'checkedAt': _at - 12 * 60000,
};

Map<String, Object?> _releaseLatest() => {
  'supported': true,
  'current': '2.1.321',
  'latest': '2.1.321',
  'channel': 'stable',
  'newer': false,
  'url': 'https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md',
  'checkedAt': _at - 12 * 60000,
};

Map<String, Object?> _status([Map<String, Object?>? update]) => {
  'available': true,
  'updatable': true,
  'version': '2.1.321',
  'auth': {'ok': true, 'text': '已登录'},
  'parser': {'version': 5, 'checked': '2.1.310', 'newer': true},
  'update': ?update,
};

Map<String, Object?> _script(bool ok) => {
  'method': 'script',
  'command': 'curl -fsSL https://claude.ai/install.sh | bash',
  'requirements': [
    {'name': 'curl', 'ok': ok, if (ok) 'path': '/usr/bin/curl'},
    {'name': 'bash', 'ok': true, 'path': '/bin/bash'},
  ],
  'ready': ok,
};

Map<String, Object?> _npm(bool ok, [String? version]) => {
  'method': 'npm',
  'command': 'npm install -g @anthropic-ai/claude-code',
  'requirements': [
    {'name': 'node', 'ok': ok, if (version != null) 'path': '/usr/bin/node', 'version': ?version, 'need': 22},
    {'name': 'npm', 'ok': version != null, if (version != null) 'path': '/usr/bin/npm'},
  ],
  'ready': ok,
};

const _presets = [
  {
    'id': 'gemini',
    'name': 'Gemini CLI',
    'command': 'gemini',
    'note': 'Google 的命令行 Agent',
    'install': 'npm install -g @google/gemini-cli',
    'interrupt': 'escape',
    'installed': true,
    'added': true,
  },
  {
    'id': 'opencode',
    'name': 'OpenCode',
    'command': 'opencode',
    'note': '开源的终端 Agent，可接多家模型',
    'install': 'npm install -g opencode-ai',
    'interrupt': 'escape',
    'installed': true,
    'added': false,
  },
  {
    'id': 'qwen',
    'name': 'Qwen Code',
    'command': 'qwen',
    'note': '通义千问的命令行 Agent',
    'install': 'npm install -g @qwen-code/qwen-code',
    'interrupt': 'escape',
    'installed': false,
    'added': false,
  },
];

const _detected = [
  {
    'id': 'claude',
    'name': 'Claude Code',
    'command': 'claude',
    'builtin': true,
    'added': true,
    'using': '/root/.local/bin/claude',
    'installable': true,
    'found': [
      {'path': '/usr/bin/claude', 'version': '2.1.310'},
      {'path': '/root/.local/bin/claude', 'version': '2.1.321'},
    ],
  },
  {
    'id': 'codex',
    'name': 'Codex',
    'command': 'codex',
    'builtin': true,
    'added': true,
    'using': null,
    'installable': true,
    'found': <Object>[],
  },
  {
    'id': 'gemini',
    'name': 'Gemini CLI',
    'command': 'gemini',
    'builtin': false,
    'added': true,
    'using': '/usr/local/bin/gemini',
    'install': 'npm install -g @google/gemini-cli',
    'found': [
      {'path': '/usr/local/bin/gemini'},
    ],
  },
  {
    'id': 'opencode',
    'name': 'OpenCode',
    'command': 'opencode',
    'builtin': false,
    'added': false,
    'install': 'npm install -g opencode-ai',
    'found': [
      {'path': '/usr/local/bin/opencode', 'version': '1.2.0'},
    ],
  },
  {
    'id': 'qwen',
    'name': 'Qwen Code',
    'command': 'qwen',
    'builtin': false,
    'added': false,
    'install': 'npm install -g @qwen-code/qwen-code',
    'found': <Object>[],
  },
];

const _gemini = {
  'id': 'gemini',
  'name': 'Gemini CLI',
  'kind': 'terminal',
  'interrupt': 'escape',
  'added': {'name': 'Gemini CLI', 'command': 'gemini', 'interrupt': 'escape'},
  'available': true,
  'executable': '/usr/local/bin/gemini',
  'candidates': ['/usr/local/bin/gemini'],
};

const _opencode = {
  'id': 'opencode',
  'name': 'OpenCode',
  'kind': 'terminal',
  'added': {'name': 'OpenCode', 'command': 'opencode', 'interrupt': 'escape'},
  'available': true,
  'executable': '/usr/local/bin/opencode',
};

Map<String, Object?> _claude([Map<String, Object?> fields = const {}]) => {
  'id': 'claude',
  'name': 'Claude Code',
  'available': true,
  'executable': '/root/.local/bin/claude',
  'custom': null,
  'candidates': ['/root/.local/bin/claude', '/usr/bin/claude', '/home/demo/.nvm/versions/node/v24.1.0/bin/claude'],
  ...fields,
};

typedef _Route = Object? Function(Uri uri, Object? body);

/// 假的後端、設定的控制器（已經讀到 /info）。[agents] 是 /info 的 CLI 清單。
Future<({PagesApi api, SettingsController controller})> _setup(
  WidgetTester tester, {
  List<Map<String, Object?>>? agents,
  Map<String, _Route> routes = const {},
}) async {
  final list = agents ?? [_claude()];
  final api = PagesApi({
    'GET /info': (_, _) => {
      'backendId': 'b1',
      'agents': [
        ...list,
        {'id': 'shell', 'name': '终端', 'available': true, 'executable': '/bin/bash'},
      ],
      'capabilities': {
        'agentPaths': true,
        'agentChecks': true,
        'agentRelease': true,
        'agentAdd': true,
        'agentInstall': true,
      },
    },
    'GET /parsers': (_, _) => <Object>[],
    ...routes,
  });
  final controller = SettingsController(
    workspace: PagesWorkspace(api),
    prefs: Prefs.memory(),
    servers: Servers(MemoryStore()),
    touch: true,
  );
  addTearDown(controller.dispose);
  await tester.pump();
  await tester.pump();
  return (api: api, controller: controller);
}

/// 這個 CLI 的那一份（狀態、新版本已經讀到）。
Future<AgentScope> _scope(WidgetTester tester, SettingsController controller, String id) async {
  final scope = AgentScope(controller: controller, id: id);
  addTearDown(scope.dispose);
  await tester.pump();
  await tester.pump();
  return scope;
}

/// 放在設定頁的內容區裡看（面板的底色、左右 20）。
Future<void> _show(WidgetTester tester, Widget child, [Brightness brightness = Brightness.light]) async {
  await phone1x(tester);
  await tester.pumpWidget(
    pagesApp(
      Builder(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).bg,
          child: DefaultTextStyle(
            style: const TextStyle(decoration: TextDecoration.none, leadingDistribution: TextLeadingDistribution.even),
            child: SingleChildScrollView(padding: const EdgeInsets.fromLTRB(20, 16, 20, 20), child: child),
          ),
        ),
      ),
      brightness,
    ),
  );
  await _settle(tester);
}

/// 讓假的後端回來、畫面跟上（有轉圈時 pumpAndSettle 等不完）。
Future<void> _settle(WidgetTester tester) async {
  for (var index = 0; index < 4; index++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// 換到另一個輸入框打字：先點它、等焦點換過去（直接 enterText 時字還送到上一個輸入框的連線）。
Future<void> _type(WidgetTester tester, Finder finder, String text) async {
  await tester.tap(finder);
  await tester.pump();
  await tester.pump();
  await tester.enterText(finder, text);
  await tester.pump();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await _settle(tester);
}

void main() {
  group('版本與更新', () {
    Map<String, _Route> routes({Object? Function()? status, Object? Function()? release}) => {
      'GET /agents/claude/status': (_, _) => (status ?? _status)(),
      'GET /agents/claude/release': (_, _) => (release ?? _releaseNewer)(),
    };

    for (final brightness in lightOnly) {
      testWidgets('有新版本：裝著的 → 最新的、更新到、对话解析那一行、这几版更新了什么（${brightness.name}）', (tester) async {
        final (:api, :controller) = await _setup(tester, routes: routes());
        final scope = await _scope(tester, controller, 'claude');
        var notes = 0, parser = 0;
        await _show(
          tester,
          ListenableBuilder(
            listenable: scope,
            builder: (_, _) => VersionSection(scope: scope, onNotes: () => notes++, onParser: () => parser++),
          ),
          brightness,
        );
        expect(find.text('版本'), findsOneWidget);
        expect(find.text('2.1.321'), findsOneWidget);
        expect(find.text('2.1.323'), findsOneWidget);
        expect(find.text('有新版本'), findsOneWidget);
        expect(find.text('更新到 2.1.323'), findsOneWidget);
        expect(find.text('对话解析 v5 · 已核对至 2.1.310'), findsOneWidget);
        expect(named('这几版更新了什么，2 版 · 9 条'), findsOneWidget);
        await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/agent_version_${brightness.name}.png'));
        await _tap(tester, named('这几版更新了什么'));
        await _tap(tester, named('对话解析 v5'));
        expect((notes, parser), (1, 1));
        // 沒按更新就不送更新的請求。
        expect(api.sent('POST', '/agents/claude/update'), isEmpty);
      });
    }

    testWidgets('按「更新到」：送更新、每 1.5 秒重讀狀態，做完寫前後的版本並重查新版本', (tester) async {
      Map<String, Object?>? job;
      var release = _releaseNewer();
      final (:api, :controller) = await _setup(
        tester,
        routes: {
          ...routes(status: () => _status(job), release: () => release),
          'POST /agents/claude/update': (_, _) => _status(job = {'running': true, 'startedAt': _at}),
        },
      );
      final scope = await _scope(tester, controller, 'claude');
      await _show(
        tester,
        ListenableBuilder(
          listenable: scope,
          builder: (_, _) => VersionSection(scope: scope, onNotes: () {}),
        ),
      );
      await _tap(tester, find.text('更新到 2.1.323'));
      expect(api.sent('POST', '/agents/claude/update').length, 1);
      expect(find.text('正在更新…'), findsOneWidget);
      // 更新在跑：按不下第二次，「重新检查」也按不下。
      await tester.tap(find.text('正在更新…'));
      await tester.tap(find.text('重新检查'));
      await _settle(tester);
      expect(api.sent('POST', '/agents/claude/update').length, 1);
      final before = api.sent('GET', '/agents/claude/status').length;
      await tester.pump(const Duration(milliseconds: 1500));
      await _settle(tester);
      expect(api.sent('GET', '/agents/claude/status').length, before + 1);
      // 做完了。
      job = {
        'running': false,
        'ok': true,
        'before': '2.1.321',
        'after': '2.1.323',
        'startedAt': _at,
        'finishedAt': _at + 60000,
      };
      release = {..._releaseLatest(), 'current': '2.1.323', 'latest': '2.1.323', 'channel': 'latest'};
      final checked = api.sent('GET', '/agents/claude/release').length;
      await tester.pump(const Duration(milliseconds: 1500));
      await _settle(tester);
      expect(find.text('已更新：2.1.321 → 2.1.323。运行中的会话需要重新连接才会使用新版本。'), findsOneWidget);
      expect(api.sent('GET', '/agents/claude/release').length, checked + 1);
      expect(find.text('已是最新'), findsOneWidget);
      expect(find.text('更新到 2.1.323'), findsNothing);
      // 做完之後不再問。
      final after = api.sent('GET', '/agents/claude/status').length;
      await tester.pump(const Duration(seconds: 4));
      expect(api.sent('GET', '/agents/claude/status').length, after);
    });

    testWidgets('已是最新的稳定版：沒有「更新」，底下是完整的更新说明與查於幾點；「重新检查」重新上網查', (tester) async {
      final (:api, :controller) = await _setup(tester, routes: routes(release: _releaseLatest));
      final scope = await _scope(tester, controller, 'claude');
      await _show(
        tester,
        ListenableBuilder(
          listenable: scope,
          builder: (_, _) => VersionSection(scope: scope, onNotes: () {}),
        ),
      );
      expect(find.text('已是最新的稳定版'), findsOneWidget);
      expect(find.text('更新'), findsNothing);
      expect(find.text('完整的更新说明'), findsOneWidget);
      expect(find.text('查于 10:18'), findsOneWidget);
      await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/agent_version_latest_light.png'));
      await _tap(tester, find.text('重新检查'));
      expect(api.requests.where((request) => request.$2 == '/agents/claude/release?refresh=true').length, 1);
    });

    testWidgets('查不到最新版本：寫原因，還是可以「更新」；更新失敗可以展開看輸出', (tester) async {
      final (:api, :controller) = await _setup(
        tester,
        routes: routes(
          status: () => _status({
            'running': false,
            'ok': false,
            'output': 'npm error code EACCES',
            'startedAt': _at,
            'finishedAt': _at + 1,
          }),
          release: () => {'supported': true, 'current': '2.1.321', 'error': '连不上 registry.npmjs.org：连接超时'},
        ),
      );
      final scope = await _scope(tester, controller, 'claude');
      await _show(
        tester,
        ListenableBuilder(
          listenable: scope,
          builder: (_, _) => VersionSection(scope: scope, onNotes: () {}),
        ),
      );
      expect(find.text('查不到最新版本'), findsOneWidget);
      expect(find.text('连不上 registry.npmjs.org：连接超时'), findsOneWidget);
      expect(find.text('更新'), findsOneWidget);
      expect(find.text('npm error code EACCES'), findsNothing);
      await _tap(tester, named('更新失败，展开查看输出'));
      expect(find.text('npm error code EACCES'), findsOneWidget);
      await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/agent_version_failed_light.png'));
      expect(api.sent('POST', '/agents/claude/update'), isEmpty);
    });

    for (final brightness in lightOnly) {
      testWidgets('更新说明：第一版展開、先露出 5 條，可以展開其餘的（${brightness.name}）', (tester) async {
        final (:api, :controller) = await _setup(tester, routes: routes());
        final scope = await _scope(tester, controller, 'claude');
        await _show(tester, ReleaseNotesPage(scope: scope), brightness);
        expect(
          named('2.1.323，${DateTime.utc(2026, 11, 11, 4, 48).toLocal().toString().substring(0, 10)}，7 条'),
          findsOneWidget,
        );
        expect(named('2.1.322，2026-11-09，2 条'), findsOneWidget);
        expect(find.text('改进 MCP 服务器断线后的重连'), findsOneWidget);
        expect(find.text('状态栏显示当前的输出风格'), findsNothing);
        expect(find.text('另有 2 条没列在这里，见完整的更新说明'), findsOneWidget);
        expect(find.text('更早还有 3 版，见完整的更新说明'), findsOneWidget);
        await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/agent_notes_${brightness.name}.png'));
        await _tap(tester, find.text('展开其余 2 条'));
        expect(find.text('状态栏显示当前的输出风格'), findsOneWidget);
        expect(find.text('展开其余 2 条'), findsNothing);
        // 第二版點了才展開。
        expect(find.text('修复长对话压缩之后偶尔重复输出'), findsNothing);
        await _tap(tester, named('2.1.322'));
        expect(find.text('修复长对话压缩之后偶尔重复输出'), findsOneWidget);
        expect(api.requests.any((request) => request.$1 != 'GET'), isFalse);
      });
    }

    testWidgets('更新说明：沒有新版本時寫已是最新', (tester) async {
      final (api: _, :controller) = await _setup(tester, routes: routes(release: _releaseLatest));
      final scope = await _scope(tester, controller, 'claude');
      await _show(tester, ReleaseNotesPage(scope: scope));
      expect(find.text('已是最新（2.1.321），没有要看的更新说明。'), findsOneWidget);
    });
  });

  group('安裝', () {
    final missing = [
      _claude({'available': false, 'executable': '', 'candidates': <String>[]}),
    ];

    for (final brightness in lightOnly) {
      testWidgets('缺 Node.js：問要不要下載，「安装」按不下；按了才下載（${brightness.name}）', (tester) async {
        Map<String, Object?>? nodeJob;
        final (:api, :controller) = await _setup(
          tester,
          agents: missing,
          routes: {
            'GET /agents/claude/status': (_, _) => {'available': false, 'updatable': false},
            'GET /agents/claude/install': (_, _) => {
              'available': false,
              'methods': [_script(false), _npm(false)],
              'nodeOffer': 'v24.22.2',
              'nodeJob': ?nodeJob,
            },
            'POST /system/node': (_, _) => {
              'nodeJob': nodeJob = {
                'running': true,
                'output': '正在下载 node-v24.22.2-linux-x64.tar.xz…',
                'startedAt': _at,
              },
            },
          },
        );
        final scope = await _scope(tester, controller, 'claude');
        await _show(tester, InstallSection(scope: scope), brightness);
        expect(find.text('执行机器上未找到 Claude Code，可以在此安装。'), findsOneWidget);
        expect(find.text('未找到 curl 或 wget'), findsOneWidget);
        expect(find.text('curl -fsSL https://claude.ai/install.sh | bash'), findsOneWidget);
        // 換成 npm：問要不要下載 Node.js。
        await _tap(tester, find.text('npm'));
        expect(find.text('以 npm 全局安装，需要 Node.js 22 或更新的版本。'), findsOneWidget);
        expect(find.text('执行机器上没有 Node.js。是否由 Tap-Code 下载 Node.js v24.22.2（LTS）？'), findsOneWidget);
        expect(find.text('npm install -g @anthropic-ai/claude-code'), findsOneWidget);
        await expectLater(
          find.byType(Navigator),
          matchesGoldenFile('goldens/agent_install_node_${brightness.name}.png'),
        );
        // 「安装」按不下。
        await tester.ensureVisible(find.text('安装 Claude Code'));
        await tester.tap(find.text('安装 Claude Code'));
        await _settle(tester);
        expect(api.sent('POST', '/agents/claude/install'), isEmpty);
        expect(api.sent('POST', '/system/node'), isEmpty);
        await _tap(tester, find.text('下载 Node.js v24.22.2'));
        expect(api.sent('POST', '/system/node').length, 1);
        expect(find.text('正在下载 node-v24.22.2-linux-x64.tar.xz…'), findsOneWidget);
        // 下載在跑：每 1.5 秒問一次。
        final before = api.sent('GET', '/agents/claude/install').length;
        await tester.pump(const Duration(milliseconds: 1500));
        await _settle(tester);
        expect(api.sent('GET', '/agents/claude/install').length, before + 1);
      });
    }

    testWidgets('官方安装程序能用：按「安装」送出選的方式，裝好了寫版本、重讀狀態與 CLI 清單', (tester) async {
      Map<String, Object?>? job;
      Map<String, Object?> plan() => {
        'available': false,
        'methods': [_script(true), _npm(true, '24.1.0')],
        'job': ?job,
      };
      final (:api, :controller) = await _setup(
        tester,
        agents: missing,
        routes: {
          'GET /agents/claude/status': (_, _) => {'available': false, 'updatable': false},
          'GET /agents/claude/install': (_, _) => plan(),
          'POST /agents/claude/install': (_, _) {
            job = {'running': true, 'install': true, 'startedAt': _at};
            return plan();
          },
        },
      );
      final scope = await _scope(tester, controller, 'claude');
      await _show(tester, InstallSection(scope: scope));
      expect(find.text('Claude Code 官方提供的安装程序，不需要 Node.js。'), findsOneWidget);
      expect(find.text('/usr/bin/curl'), findsOneWidget);
      await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/agent_install_light.png'));
      await _tap(tester, find.text('安装 Claude Code'));
      expect(api.sent('POST', '/agents/claude/install').single.$3, {'method': 'script'});
      expect(find.text('正在安装…'), findsOneWidget);
      expect(find.text('可能需要几分钟，可以先离开此页面。'), findsOneWidget);
      job = {
        'running': false,
        'install': true,
        'ok': true,
        'after': '2.1.323',
        'startedAt': _at,
        'finishedAt': _at + 1,
      };
      final infos = api.sent('GET', '/info').length;
      await tester.pump(const Duration(milliseconds: 1500));
      await _settle(tester);
      expect(find.text('已安装 Claude Code 2.1.323。'), findsOneWidget);
      expect(api.sent('GET', '/info').length, infos + 1);
      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('安裝沒成功：可以展開看輸出', (tester) async {
      final (api: _, :controller) = await _setup(
        tester,
        agents: missing,
        routes: {
          'GET /agents/claude/install': (_, _) => {
            'available': false,
            'methods': [_script(true)],
            'job': {
              'running': false,
              'install': true,
              'ok': false,
              'output': 'curl: (6) Could not resolve host: claude.ai',
              'startedAt': _at,
              'finishedAt': _at + 1,
            },
          },
        },
      );
      final scope = await _scope(tester, controller, 'claude');
      await _show(tester, InstallSection(scope: scope));
      // 只有一種方式：不列分段選擇。
      expect(find.text('npm'), findsNothing);
      await _tap(tester, named('安装未成功，展开查看输出'));
      expect(find.text('curl: (6) Could not resolve host: claude.ai'), findsOneWidget);
    });
  });

  group('程序路徑', () {
    for (final brightness in lightOnly) {
      testWidgets('更改：改了就存（點找到的路徑、按回車），存好可撤銷，換上後端回的 CLI（${brightness.name}）', (tester) async {
        final (:api, :controller) = await _setup(
          tester,
          routes: {
            'PUT /agents/claude': (_, body) => _claude({
              'executable': (body as Map)['executable'] ?? '/root/.local/bin/claude',
              'custom': body['executable'],
            }),
          },
        );
        final scope = await _scope(tester, controller, 'claude');
        await _show(
          tester,
          ListenableBuilder(
            listenable: scope,
            builder: (_, _) => AgentPathItem(scope: scope),
          ),
          brightness,
        );
        expect(find.text('路径'), findsOneWidget);
        expect(find.text('/root/.local/bin/claude'), findsOneWidget);
        await _tap(tester, named('更改 Claude Code 的程序路径'));
        // 失焦、再聚焦時裡面的輸入框不重建：重建時網頁版剛拿到的焦點會掉回整個畫面，打的字進不去。
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pump();
        final editor = tester.state<EditableTextState>(find.byType(EditableText));
        expect(editor.widget.focusNode.hasFocus, isFalse);
        await tester.tap(find.byType(EditableText));
        await tester.pump();
        expect(editor.widget.focusNode.hasFocus, isTrue);
        expect(tester.state<EditableTextState>(find.byType(EditableText)), same(editor));
        expect(find.text('在执行机器上找到：'), findsOneWidget);
        expect(find.text('改回自动查找'), findsNothing);
        expect(find.text('保存'), findsNothing);
        // 不是絕對路徑：按回車也不存，原因寫在狀態列。
        await tester.enterText(find.byType(EditableText), 'bin/claude');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await _settle(tester);
        expect(api.sent('PUT', '/agents/claude'), isEmpty);
        expect(find.text('请输入绝对路径'), findsOneWidget);
        // 點找到的路徑：填進去並馬上存。
        await _tap(tester, named('/usr/bin/claude'));
        expect(api.sent('PUT', '/agents/claude').single.$3, {'executable': '/usr/bin/claude'});
        expect(scope.agent.executable, '/usr/bin/claude');
        expect(scope.agent.custom, isTrue);
        expect(find.text('手动指定'), findsOneWidget);
        expect(find.text('已保存'), findsOneWidget);
        await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/agent_path_edit_${brightness.name}.png'));
        // 撤銷：換回自動尋找，輸入框跟著清空。
        await _tap(tester, named('撤销'));
        expect(api.sent('PUT', '/agents/claude').last.$3, {'executable': null});
        expect(scope.agent.custom, isFalse);
        expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, '');
        // 手動填一個再按「改回自动查找」。
        await tester.enterText(find.byType(EditableText), '/opt/claude/bin/claude');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await _settle(tester);
        expect(api.sent('PUT', '/agents/claude').last.$3, {'executable': '/opt/claude/bin/claude'});
        await _tap(tester, find.text('改回自动查找'));
        expect(api.sent('PUT', '/agents/claude').last.$3, {'executable': null});
        expect(scope.agent.custom, isFalse);
        expect(find.text('手动指定'), findsNothing);
        await _tap(tester, find.text('完成'));
        expect(find.text('在执行机器上找到：'), findsNothing);
        expect(api.sent('PUT', '/agents/claude'), hasLength(4));
      });
    }

    testWidgets('沒找到：寫未找到、「指定路径」；存不了寫原因', (tester) async {
      final (api: _, :controller) = await _setup(
        tester,
        agents: [
          _claude({'available': false, 'executable': '', 'candidates': <String>[]}),
        ],
      );
      final scope = await _scope(tester, controller, 'claude');
      await _show(
        tester,
        ListenableBuilder(
          listenable: scope,
          builder: (_, _) => AgentPathItem(scope: scope),
        ),
      );
      expect(find.text('未找到'), findsOneWidget);
      await _tap(tester, named('指定 Claude Code 的程序路径'));
      await tester.enterText(find.byType(EditableText), '/opt/claude');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await _settle(tester);
      // 假的後端沒有這個接口：原因寫在狀態列、可重試，輸入框與填的路徑留著。
      expect(find.textContaining('保存失败：'), findsOneWidget);
      expect(find.textContaining('没有这个接口'), findsOneWidget);
      expect(find.bySemanticsLabel('重试'), findsOneWidget);
      expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, '/opt/claude');
    });

    testWidgets('Windows 反斜杠绝对路径（C:\\…\\codex.exe）可识别并保存', (tester) async {
      const winCodex =
          r'C:\Users\demo\.local\bin\node_modules\@openai\codex\node_modules\@openai\codex-win32-x64\vendor\x86_64-pc-windows-msvc\bin\codex.exe';
      final (:api, :controller) = await _setup(
        tester,
        agents: [
          _claude({'executable': r'C:\Users\demo\AppData\Roaming\npm\claude.cmd', 'candidates': <String>[]}),
        ],
        routes: {
          'PUT /agents/claude': (_, body) =>
              _claude({'executable': (body as Map)['executable'], 'custom': body['executable']}),
        },
      );
      final scope = await _scope(tester, controller, 'claude');
      await _show(
        tester,
        ListenableBuilder(
          listenable: scope,
          builder: (_, _) => AgentPathItem(scope: scope),
        ),
      );
      await _tap(tester, named('更改 Claude Code 的程序路径'));
      // 相對路徑（含 D:rel）仍不可保存。
      await tester.enterText(find.byType(EditableText), r'D:bin\codex.exe');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await _settle(tester);
      expect(api.sent('PUT', '/agents/claude'), isEmpty);
      expect(find.text('请输入绝对路径'), findsOneWidget);

      // Windows 磁碟反斜杠完整路徑可正常保存。
      await tester.enterText(find.byType(EditableText), winCodex);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await _settle(tester);
      expect(api.sent('PUT', '/agents/claude').single.$3, {'executable': winCodex});
      expect(scope.agent.executable, winCodex);
      expect(scope.agent.custom, isTrue);
    });
  });

  group('加進來的 CLI 的命令', () {
    for (final brightness in lightOnly) {
      testWidgets('編輯：改名、換命令、換中斷鍵，保存後換上（${brightness.name}）', (tester) async {
        final (:api, :controller) = await _setup(
          tester,
          agents: [_claude(), _gemini],
          routes: {
            'PATCH /agents/gemini': (_, body) => {
              ..._gemini,
              'name': (body as Map)['name'],
              'added': {'name': body['name'], 'command': body['command'], 'interrupt': body['interrupt']},
            },
          },
        );
        final scope = await _scope(tester, controller, 'gemini');
        await _show(
          tester,
          ListenableBuilder(
            listenable: scope,
            builder: (_, _) => CommandItem(scope: scope, onRemoved: () {}),
          ),
          brightness,
        );
        expect(find.text('Gemini CLI'), findsOneWidget);
        expect(find.text('中断这一轮用 Esc'), findsOneWidget);
        await _tap(tester, named('编辑 Gemini CLI 的名称与命令'));
        await expectLater(
          find.byType(Navigator),
          matchesGoldenFile('goldens/agent_command_edit_${brightness.name}.png'),
        );
        await tester.enterText(find.byType(EditableText).first, 'Gemini');
        await _type(tester, find.byType(EditableText).last, '/opt/gemini');
        await _tap(tester, find.text('Ctrl+C'));
        await _tap(tester, find.text('保存'));
        expect(api.sent('PATCH', '/agents/gemini').single.$3, {
          'name': 'Gemini',
          'command': '/opt/gemini',
          'interrupt': 'control',
        });
        expect(scope.agent.added, (name: 'Gemini', command: '/opt/gemini', interrupt: 'control'));
        expect(find.text('中断这一轮用 Ctrl+C'), findsOneWidget);
        expect(find.text('保存'), findsNothing);
      });
    }

    testWidgets('移除：先確認，確認鍵出現 0.6 秒內按了不算；移除後先回到清單、再從清單拿掉', (tester) async {
      final (:api, :controller) = await _setup(
        tester,
        agents: [_claude(), _gemini],
        routes: {'DELETE /agents/gemini': (_, _) => <String, Object?>{}},
      );
      final scope = await _scope(tester, controller, 'gemini');
      final order = <String>[];
      controller.addListener(() {
        if (!controller.localInfo!.agents.any((agent) => agent.id == 'gemini') && !order.contains('removed')) {
          order.add('removed');
        }
      });
      await _show(
        tester,
        ListenableBuilder(
          listenable: scope,
          builder: (_, _) => CommandItem(scope: scope, onRemoved: () => order.add('back')),
        ),
      );
      await _tap(tester, named('编辑 Gemini CLI 的名称与命令'));
      await tester.tap(named('移除 Gemini CLI'));
      await tester.pump();
      expect(find.text('移除 Gemini CLI？它的程序路径与配置一起删掉；正在跑的会话照样跑完，之后不能再用它开会话。'), findsOneWidget);
      await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/agent_command_remove_light.png'));
      await tester.tap(named('移除').last);
      await tester.pump(const Duration(milliseconds: 100));
      expect(api.sent('DELETE', '/agents/gemini'), isEmpty);
      await tester.pump(const Duration(milliseconds: 700));
      await tester.tap(named('移除').last);
      await _settle(tester);
      expect(api.sent('DELETE', '/agents/gemini').length, 1);
      expect(order, ['back', 'removed']);
    });
  });

  group('添加 CLI', () {
    Future<List<String?>> open(WidgetTester tester, SettingsController controller, Brightness brightness) async {
      final results = <String?>[];
      await phone1x(tester);
      await tester.pumpWidget(
        pagesApp(
          SettingsScope(
            controller: controller,
            child: Opener(open: (context) async => results.add(await showAddAgent(context))),
          ),
          brightness,
        ),
      );
      await tester.pumpAndSettle();
      return results;
    }

    for (final brightness in lightOnly) {
      testWidgets('列出範本：找不找得到、加過了沒有；點「添加」加進清單並傳回它的 ID（${brightness.name}）', (tester) async {
        final (:api, :controller) = await _setup(
          tester,
          agents: [_claude(), _gemini],
          routes: {
            'GET /agents/presets': (_, _) => {'presets': _presets},
            'POST /agents': (_, _) => _opencode,
          },
        );
        final results = await open(tester, controller, brightness);
        expect(find.text('添加 CLI'), findsOneWidget);
        expect(find.text('这台机器上找得到'), findsNWidgets(2));
        expect(find.text('已添加'), findsOneWidget);
        expect(find.text('自定义命令'), findsOneWidget);
        await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/agent_add_${brightness.name}.png'));
        // 加過的按不下。
        await tester.tap(find.text('已添加'));
        await tester.pump();
        expect(api.sent('POST', '/agents'), isEmpty);
        await tester.tap(find.text('添加').first);
        await tester.pumpAndSettle();
        expect(api.sent('POST', '/agents').single.$3, {'preset': 'opencode'});
        expect(results, ['opencode']);
        // 放在其他加進來的後面、終端前面。
        expect(controller.localInfo!.agents.map((agent) => agent.id), ['claude', 'gemini', 'opencode', 'shell']);
      });
    }

    testWidgets('自定义命令：名稱與命令都寫了才能添加，送出名稱、命令與中斷鍵', (tester) async {
      final (:api, :controller) = await _setup(
        tester,
        routes: {
          'GET /agents/presets': (_, _) => {'presets': _presets},
          'POST /agents': (_, _) => {
            'id': 'my-tool',
            'name': '我的工具',
            'available': true,
            'executable': '/opt/tool',
            'added': {'name': '我的工具', 'command': '/opt/tool', 'interrupt': 'escape'},
          },
        },
      );
      final results = await open(tester, controller, Brightness.light);
      await tester.ensureVisible(find.text('写一个'));
      await tester.tap(find.text('写一个'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('取消'));
      await tester.pumpAndSettle();
      await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/agent_add_custom_light.png'));
      final add = find.text('添加').last;
      await tester.tap(add);
      await tester.pumpAndSettle();
      expect(api.sent('POST', '/agents'), isEmpty);
      await tester.enterText(find.byType(EditableText).first, '我的工具');
      await _type(tester, find.byType(EditableText).last, '/opt/tool');
      await tester.tap(find.text('Esc'));
      await tester.pumpAndSettle();
      await tester.tap(add);
      await tester.pumpAndSettle();
      expect(api.sent('POST', '/agents').single.$3, {'name': '我的工具', 'command': '/opt/tool', 'interrupt': 'escape'});
      expect(results, ['my-tool']);
    });
  });

  group('检测本机的 Agent', () {
    Future<List<String?>> open(WidgetTester tester, SettingsController controller, Brightness brightness) async {
      final results = <String?>[];
      await phone1x(tester);
      await tester.pumpWidget(
        pagesApp(
          SettingsScope(
            controller: controller,
            child: Opener(open: (context) async => results.add(await showDetectAgents(context))),
          ),
          brightness,
        ),
      );
      await tester.pumpAndSettle();
      return results;
    }

    for (final brightness in lightOnly) {
      testWidgets('列出每個 CLI 找到的幾份，正在用的排最前面；點「安装」傳回那個 CLI（${brightness.name}）', (tester) async {
        final (:api, :controller) = await _setup(
          tester,
          agents: [_claude(), _gemini],
          routes: {
            'POST /agents/detect': (_, _) => {'agents': _detected},
          },
        );
        final results = await open(tester, controller, brightness);
        expect(find.text('检测本机的 Agent'), findsOneWidget);
        expect(api.sent('POST', '/agents/detect').length, 1);
        expect(find.text('正在使用'), findsNWidgets(2));
        expect(find.text('v2.1.321'), findsOneWidget);
        expect(find.text('版本未知'), findsOneWidget);
        // 正在用的那一份在前面。
        expect(
          tester.getTopLeft(find.text('/root/.local/bin/claude')).dy,
          lessThan(tester.getTopLeft(find.text('/usr/bin/claude')).dy),
        );
        await expectLater(find.byType(Navigator), matchesGoldenFile('goldens/agent_detect_${brightness.name}.png'));
        await tester.tap(find.text('安装'));
        await tester.pumpAndSettle();
        expect(results, ['codex']);
      });
    }

    testWidgets('找到但還沒加的範本：點「添加」加進清單並重新檢測；「重新检测」再檢測一次', (tester) async {
      final (:api, :controller) = await _setup(
        tester,
        agents: [_claude(), _gemini],
        routes: {
          'POST /agents/detect': (_, _) => {'agents': _detected},
          'POST /agents': (_, _) => _opencode,
        },
      );
      final results = await open(tester, controller, Brightness.light);
      await tester.ensureVisible(find.text('添加'));
      await tester.tap(find.text('添加'));
      await tester.pumpAndSettle();
      expect(api.sent('POST', '/agents').single.$3, {'preset': 'opencode'});
      expect(controller.localInfo!.agents.map((agent) => agent.id), contains('opencode'));
      expect(api.sent('POST', '/agents/detect').length, 2);
      await tester.ensureVisible(find.text('重新检测'));
      await tester.tap(find.text('重新检测'));
      await tester.pumpAndSettle();
      expect(api.sent('POST', '/agents/detect').length, 3);
      // 面板還開著。
      expect(results, isEmpty);
    });
  });
}
