// 搬自 web/src/sessionActions.test.ts 的 recovery 與 web/src/cli/cli.test.ts 的「恢复时带回去的设置」：同一批案例、
// 同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/cli/args.dart';
import 'package:tap_code/cli/index.dart';
import 'package:tap_code/cli/session.dart';
import 'package:tap_code/logic/aside.dart';
import 'package:tap_code/logic/dispatch.dart' show freshArgs;
import 'package:tap_code/logic/session_actions.dart';
import 'package:tap_code/logic/transcript.dart' show CliStatus;

Session session(String agent, List<String> args, [String? agentSessionId = 'abc']) => Session.fromJson({
  'id': 's1',
  'projectId': 'p',
  'title': '',
  'agent': agent,
  'args': args,
  'createdAt': 1,
  'status': 'exited',
  'agentSessionId': ?agentSessionId,
});

void main() {
  group('recovery', () {
    test('Claude Code：照樣帶原本的參數，模型、審批模式、思考強度換成最後的（思考強度用 --effort）', () {
      final plan = recovery(
        session('claude', [
          '--permission-mode',
          'plan',
          '--model',
          'sonnet',
          '--add-dir',
          '/x',
          '--session-id',
          'abc',
          '--settings',
          '{"statusLine":{"command":"tap statusline s1"}}',
          '--effort',
          'low',
        ]),
        const LastSettings(model: 'opus', mode: 'acceptEdits', effort: 'high'),
      );
      expect(plan.label, '恢复这段对话');
      expect(plan.args, [
        '--resume',
        'abc',
        '--add-dir',
        '/x',
        '--model',
        'opus',
        '--permission-mode',
        'acceptEdits',
        '--effort',
        'high',
      ]);
    });

    test('Claude Code：沒記到最後的思考強度就沿用原本的 --effort；不認得的值不帶', () {
      expect(recovery(session('claude', ['--effort', 'max'])).args, ['--resume', 'abc', '--effort', 'max']);
      expect(recovery(session('claude', []), const LastSettings(effort: 'auto')).args, ['--resume', 'abc']);
    });

    test('Claude Code：沒記到最後的設定就沿用原本的；回到預設模式就不帶；-c 不吃掉下一個參數', () {
      expect(recovery(session('claude', ['--model', 'sonnet', '-c', '--verbose'])).args, [
        '--resume',
        'abc',
        '--model',
        'sonnet',
        '--verbose',
      ]);
      expect(recovery(session('claude', ['--permission-mode', 'plan']), const LastSettings(mode: 'default')).args, [
        '--resume',
        'abc',
      ]);
    });

    test('Claude Code：全部不问要原本就用 --dangerously-skip-permissions 啟動才帶', () {
      expect(recovery(session('claude', []), const LastSettings(mode: 'bypassPermissions')).args, ['--resume', 'abc']);
      expect(
        recovery(
          session('claude', ['--dangerously-skip-permissions']),
          const LastSettings(mode: 'bypassPermissions'),
        ).args,
        ['--resume', 'abc', '--dangerously-skip-permissions', '--permission-mode', 'bypassPermissions'],
      );
    });

    test('Codex：選項放在 resume 前面，模型與推理強度換成最後的', () {
      final plan = recovery(
        session('codex', ['--sandbox', 'read-only', '-m', 'old', '-c', 'model_reasoning_effort="low"']),
        const LastSettings(model: 'gpt-x', effort: 'high'),
      );
      expect(plan.args, [
        '--sandbox',
        'read-only',
        '-m',
        'gpt-x',
        '-c',
        'model_reasoning_effort="high"',
        'resume',
        'abc',
      ]);
    });

    // 以下是 App 這邊補的：網頁端同一個函式的其他分支。
    test('沒有對上 CLI 的對話：接著最近的對話；分叉出來的會話恢復時不再分叉', () {
      final claude = recovery(session('claude', ['--fork-session', '--resume', 'old', '--add-dir', '/x'], null));
      expect(claude.label, '继续最近的对话');
      expect(claude.args, ['--continue', '--add-dir', '/x']);
      expect(recovery(session('codex', ['-m', 'gpt-a', 'fork', 'old'], null)).args, [
        '-m',
        'gpt-a',
        'resume',
        '--last',
      ]);
      expect(recovery(session('codex', ['resume', 'abc'])).args, ['resume', 'abc']);
    });

    test('終端與加進來的 CLI：重新打開，不帶參數', () {
      final shell = recovery(session('shell', ['-l']));
      expect(shell.label, '重新打开终端');
      expect(shell.args, isEmpty);
      expect(recovery(session('gemini', ['--yolo'])).label, '重新打开终端');
    });
  });

  group('恢复时带回去的设置', () {
    test('Claude Code 照 statusLine 与纪录', () {
      expect(
        cliOf('claude')!.session!.lastSettings(
          override: const OptionOverride(),
          line: {
            'model': {'id': 'claude-opus-5-5'},
            'effort': {'level': 'high'},
          },
          status: CliStatus(permissionMode: 'plan'),
        ),
        const LastSettings(model: 'claude-opus-5-5', mode: 'plan', effort: 'high'),
      );
      // 剛在選項列改的優先。
      expect(
        cliOf('claude')!.session!.lastSettings(
          override: const OptionOverride(model: 'sonnet', mode: 'acceptEdits'),
          line: {
            'model': {'id': 'claude-opus-5-5'},
          },
          status: CliStatus(permissionMode: 'plan', effort: 'low'),
        ),
        const LastSettings(model: 'sonnet', mode: 'acceptEdits', effort: 'low'),
      );
    });

    test('Codex 没有审批模式（权限照启动参数）', () {
      expect(
        cliOf('codex')!.session!.lastSettings(
          override: const OptionOverride(effort: 'xhigh'),
          status: CliStatus(model: 'gpt-a', permissionMode: 'read-only', effort: 'low'),
        ),
        const LastSettings(model: 'gpt-a', effort: 'xhigh'),
      );
    });
  });

  group('keptArgs', () {
    test('帶值的旗標連值一起留下或拿掉；--x=y 的寫法不吃下一個；-- 之後的提示詞不帶', () {
      expect(
        keptArgs(
          ['--model', 'opus', '--add-dir', '/x', '--model=sonnet', '--verbose', '--', '做点事'],
          {'--model'},
          (flag, value) => flag == '--model' && value == 'opus',
        ),
        ['--add-dir', '/x', '--model=sonnet', '--verbose'],
      );
      // 最後一個帶值的旗標沒有值：照樣留下旗標。
      expect(keptArgs(['--model'], {'--model'}, (_, _) => false), ['--model']);
    });
  });

  // 搬自 web/src/sessionActions.test.ts 的 forkPlan。
  group('forkPlan', () {
    test('Claude Code：接著原本的參數加上 --fork-session 與新的對話 ID', () {
      final plan = forkPlan(session('claude', ['--model', 'opus']), const LastSettings(mode: 'acceptEdits'))!;
      expect(plan.sublist(0, 7), [
        '--resume',
        'abc',
        '--model',
        'opus',
        '--permission-mode',
        'acceptEdits',
        '--fork-session',
      ]);
      expect(plan[7], '--session-id');
      expect(plan[8], matches(RegExp(r'^[0-9a-f-]{36}$')));
    });

    test('Codex：選項在前面，fork 加上原本的對話 ID', () {
      expect(forkPlan(session('codex', ['--sandbox', 'read-only']), const LastSettings(model: 'gpt-x')), [
        '--sandbox',
        'read-only',
        '-m',
        'gpt-x',
        'fork',
        'abc',
      ]);
    });

    test('分叉出來的會話恢復時不再分叉', () {
      final forked = session('claude', ['--resume', 'old', '--fork-session', '--session-id', 'new'], 'new');
      expect(recovery(forked).args, ['--resume', 'new']);
      final codex = session('codex', ['-m', 'gpt-x', 'fork', 'old'], 'new');
      expect(recovery(codex).args, ['-m', 'gpt-x', 'resume', 'new']);
    });

    test('還沒對上 CLI 的對話不能分叉', () {
      expect(forkPlan(session('claude', [], '')), isNull);
      expect(forkPlan(session('shell', [])), isNull);
    });

    test('分叉出來的會話的名稱：原本的名稱後面標上「分叉」，最長 100 個字', () {
      Session named(String name) => Session.fromJson({
        'id': 's1',
        'projectId': 'p',
        'title': '',
        'name': name,
        'agent': 'claude',
        'args': <String>[],
        'createdAt': 1,
        'status': 'running',
      });
      expect(forkName(named('修好登录')), '修好登录 · 分叉');
      final long = forkName(named('长' * 120));
      expect(long.length, 100);
      expect(long, '长' * 100);
    });
  });

  // 搬自 web/src/aside.test.ts 的 asideArgs、asidePrompt 與 asideName。
  group('asideArgs', () {
    test('Claude Code：照分叉接著這段對話，但拿掉原本的審批模式與工具清單，改成唯讀', () {
      final args = asideArgs(
        session('claude', [
          '--model',
          'sonnet',
          '--dangerously-skip-permissions',
          '--allowedTools',
          'Bash',
          '--permission-mode=acceptEdits',
        ]),
        const LastSettings(mode: 'bypassPermissions', model: 'opus'),
      )!;
      expect(args.sublist(0, 2), ['--resume', 'abc']);
      expect(args, contains('--fork-session'));
      expect(args[args.indexOf('--model') + 1], 'opus');
      expect(args.where((arg) => arg.startsWith('--permission-mode')).toList(), ['--permission-mode']);
      expect(args[args.indexOf('--permission-mode') + 1], 'default');
      expect(args, isNot(contains('--dangerously-skip-permissions')));
      expect(args, isNot(contains('Bash')));
      expect(args[args.indexOf('--disallowedTools') + 1], 'Edit,MultiEdit,Write,NotebookEdit');
      expect(args[args.indexOf('--allowedTools') + 1], startsWith('Read,Grep,Glob'));
    });

    test('Codex：fork 加上唯讀沙盒、不問，拿掉原本的沙盒與審批設定', () {
      expect(
        asideArgs(
          session('codex', [
            '--sandbox',
            'workspace-write',
            '-a',
            'on-request',
            '-c',
            'sandbox_mode="danger-full-access"',
            '--full-auto',
            '-m',
            'gpt-x',
          ]),
        ),
        ['-m', 'gpt-x', 'fork', '--sandbox', 'read-only', '--ask-for-approval', 'never', 'abc'],
      );
    });

    test('沒有對上 CLI 的對話、或是終端時不能問', () {
      expect(asideArgs(session('claude', [], null)), isNull);
      expect(asideArgs(session('shell', [])), isNull);
    });
  });

  group('asidePrompt 與 asideName', () {
    test('那句話是引用、問題，再提醒只回答', () {
      expect(asidePrompt('一段话', '  这是什么意思？ '), '> 一段话\n\n这是什么意思？\n\n（这是顺便问的：只回答这个问题，不用改文件。）');
    });

    test('名稱是「顺便问：」加上問題的第一行，最多 100 個字', () {
      expect(asideName('  这是什么意思？\n还有别的吗'), '顺便问：这是什么意思？');
      expect(asideName('问' * 200), hasLength(100));
    });

    // 網頁端在 crossReview.ts 的 reviewText：最後一次問了之後它說的話。
    test('回答：最後一則你的訊息之後的回覆接起來', () {
      expect(
        answerText([
          {'kind': 'user', 'text': '问'},
          {'kind': 'assistant', 'text': '旧的'},
          {'kind': 'user', 'text': '再问'},
          {'kind': 'tool', 'name': 'Read'},
          {'kind': 'assistant', 'text': '第一段'},
          {'kind': 'assistant', 'text': '第二段'},
        ]),
        '第一段\n第二段',
      );
      expect(answerText(const []), '');
    });
  });

  // 搬自 web/src/dispatch.test.ts 的 freshArgs。
  test('派給新會話：照這個會話的設定，但開一段新的對話；派給別的 CLI 照它的預設', () {
    final claude = session('claude', [
      '--session-id',
      'x',
      '--model',
      'opus',
      '--permission-mode',
      'acceptEdits',
    ], 'conv');
    expect(freshArgs(claude, 'claude', const LastSettings(model: 'claude-opus-5-5', effort: 'high')), [
      '--permission-mode',
      'acceptEdits',
      '--model',
      'claude-opus-5-5',
      '--effort',
      'high',
    ]);
    expect(freshArgs(claude, 'codex'), isEmpty);
    final codex = session('codex', ['-m', 'gpt', 'resume', 'abc'], null);
    expect(freshArgs(codex, 'codex', const LastSettings(effort: 'high')), [
      '-m',
      'gpt',
      '-c',
      'model_reasoning_effort="high"',
    ]);
  });
}
