// 搬自 web/src/agentInstall.test.ts：同一批案例、同樣的預期值。另外加上讀後端給的資料與名稱的第一個字。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/agent_install.dart';

InstallWay npm(bool ok, [String? version]) => InstallWay(
  method: 'npm',
  command: 'npm install -g @anthropic-ai/claude-code',
  requirements: [
    InstallRequirement(
      name: 'node',
      ok: ok,
      path: version != null ? '/usr/bin/node' : null,
      version: version,
      need: 22,
    ),
    const InstallRequirement(name: 'npm', ok: true, path: '/usr/bin/npm'),
  ],
  ready: ok,
);

InstallWay script(bool ok) => InstallWay(
  method: 'script',
  command: 'curl -fsSL https://claude.ai/install.sh | bash',
  requirements: [
    InstallRequirement(name: 'curl', ok: ok, path: ok ? '/usr/bin/curl' : null),
    const InstallRequirement(name: 'bash', ok: true, path: '/bin/bash'),
  ],
  ready: ok,
);

void main() {
  group('agentInstall', () {
    test('写出必备元件找到了没有、版本够不够', () {
      expect(
        requirementText(const InstallRequirement(name: 'node', ok: true, path: '/n', version: '24.1.0', need: 22)),
        'Node.js 24.1.0',
      );
      expect(
        requirementText(const InstallRequirement(name: 'node', ok: false, path: '/n', version: '20.1.0', need: 22)),
        'Node.js 20.1.0，版本过旧（需要 22 或更新的版本）',
      );
      expect(requirementText(const InstallRequirement(name: 'node', ok: false, need: 22)), '未找到 Node.js（需要 22 或更新的版本）');
      expect(requirementText(const InstallRequirement(name: 'curl', ok: false)), '未找到 curl 或 wget');
      expect(requirementText(const InstallRequirement(name: 'wget', ok: true, path: '/usr/bin/wget')), 'wget');
      expect(requirementText(const InstallRequirement(name: 'npm', ok: false)), '未找到 npm');
    });

    test('默认选第一种能用的安装方式', () {
      InstallPlan plan(List<InstallWay> methods) => InstallPlan(methods: methods);
      expect(defaultMethod(plan([script(true), npm(true, '24.0.0')])), 'script');
      expect(defaultMethod(plan([script(false), npm(true, '24.0.0')])), 'npm');
      expect(defaultMethod(plan([script(false), npm(false)])), 'script');
      expect(defaultMethod(plan([])), isNull);
    });

    test('缺 Node.js 或版本太旧时询问是否下载', () {
      expect(nodeShort(npm(true, '24.0.0')), isNull);
      expect(nodeShort(script(true)), isNull);
      final old = nodeShort(npm(false, '20.11.0'))!;
      expect(nodeQuestion(old, 'v24.22.2'), '执行机器上的 Node.js 为 20.11.0，低于所需的 22。是否由 Tap-Code 下载 Node.js v24.22.2（LTS）？');
      expect(nodeQuestion(nodeShort(npm(false))!), '执行机器上没有 Node.js。是否由 Tap-Code 下载 最新的 Node.js LTS？');
    });

    test('安装方式的说明写出需要的 Node.js', () {
      expect(methodNote(npm(true, '24.0.0'), 'Claude Code'), '以 npm 全局安装，需要 Node.js 22 或更新的版本。');
      expect(methodNote(script(true), 'Claude Code'), contains('不需要 Node.js'));
    });

    test('检测结果里正在用的那一份排在最前面', () {
      DetectedAgent entry(String? using) => DetectedAgent(
        id: 'codex',
        name: 'Codex',
        command: 'codex',
        builtin: true,
        added: true,
        using: using,
        found: const [(path: '/a/codex', version: '0.160.0'), (path: '/b/codex', version: '0.167.0')],
      );
      expect(foundCopies(entry('/b/codex')).map((item) => item.path), ['/b/codex', '/a/codex']);
      expect(foundCopies(entry(null)), entry(null).found);
    });
  });

  group('讀後端給的資料', () {
    test('安裝的計畫：方式、必備的元件、可以下載的 Node.js、跑到哪裡', () {
      final plan = InstallPlan.fromJson({
        'available': false,
        'methods': [
          {
            'method': 'npm',
            'command': 'npm install -g @openai/codex',
            'requirements': [
              {'name': 'node', 'ok': false, 'need': 22},
              {'name': 'npm', 'ok': false},
            ],
            'ready': false,
          },
        ],
        'node': null,
        'nodeOffer': 'v24.22.2',
        'job': null,
        'nodeJob': {'running': true, 'output': '正在下载…', 'startedAt': 1},
      });
      expect(plan.methods.single.method, 'npm');
      expect(plan.methods.single.requirements.first.need, 22);
      expect(plan.methods.single.requirements.first.path, isNull);
      expect(plan.nodeOffer, 'v24.22.2');
      expect(plan.job, isNull);
      expect(plan.nodeJob!.running, isTrue);
      expect(plan.nodeJob!.output, '正在下载…');
      expect(plan.withNodeJob(null).nodeJob, isNull);
      expect(plan.withNodeJob(null).nodeOffer, 'v24.22.2');
    });

    test('檢測的一項與加 CLI 的範本', () {
      final entry = DetectedAgent.fromJson({
        'id': 'gemini',
        'name': 'Gemini CLI',
        'command': 'gemini',
        'builtin': false,
        'added': false,
        'using': null,
        'install': 'npm install -g @google/gemini-cli',
        'found': [
          {'path': '/usr/local/bin/gemini'},
          {'path': '/opt/gemini', 'version': '0.9.0'},
        ],
      });
      expect(entry.using, isNull);
      expect(entry.installable, isFalse);
      expect(entry.found.first.version, isNull);
      expect(entry.found.last, (path: '/opt/gemini', version: '0.9.0'));
      final preset = AgentPreset.fromJson({
        'id': 'qwen',
        'name': 'Qwen Code',
        'command': 'qwen',
        'note': '通义千问的命令行 Agent',
        'install': 'npm install -g @qwen-code/qwen-code',
        'interrupt': 'escape',
        'installed': false,
        'added': false,
      });
      expect(preset.name, 'Qwen Code');
      expect(preset.installed, isFalse);
    });

    test('名稱的第一個字當圖示（大寫；表情符號算一個字）', () {
      expect(markOf('gemini'), 'G');
      expect(markOf('我的工具'), '我');
      expect(markOf('🚀 火箭'), '🚀');
      expect(markOf(''), '');
    });

    test('安裝方式的名稱', () {
      expect(methodLabel('script'), '官方安装程序');
      expect(methodLabel('npm'), 'npm');
    });
  });
}
