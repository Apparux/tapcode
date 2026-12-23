// 搬自 web/src/agentLaunch.test.ts 的「重新連接」「忽略提示」「設定頁清單的狀態」：同一批案例、同樣的預期值（忽略的
// 記錄網頁端存在 localStorage，這裡是傳進傳出的 Map）。另外加上 web/src/ReconnectNote.tsx 寫的字與按鈕。
// 「測試連線的結果」「環境變數」「啟動參數」也搬自同一個檔（設定 → Agent 的「多组配置」用）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/agent_launch.dart';

/// 網頁端測試的 `session(patch)`：執行中、CLI 空著、Agent 的設定改了（c2）。
Session session([Json patch = const {}]) => Session.fromJson({
  'id': 's1',
  'projectId': 'p',
  'title': '',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 1},
  'reconnect': {'config': 'c2'},
  ...patch,
});

Json cli(String state, {bool shells = false}) => {'state': state, 'since': 1, 'shells': shells};

void main() {
  group('測試連線的結果', () {
    test('主要一行寫結果、主機與用時，失敗的不寫用時', () {
      expect(
        testSummary(const ProfileTest(ok: true, text: '连接正常', ms: 320, endpoint: '127.0.0.1:3425')),
        '连接正常 · 127.0.0.1:3425 · 0.3 秒',
      );
      expect(
        testSummary(const ProfileTest(ok: false, text: '密钥无效或无权访问（HTTP 401）', ms: 80, endpoint: 'relay.example')),
        '密钥无效或无权访问（HTTP 401） · relay.example',
      );
      expect(testSummary(const ProfileTest(ok: true, text: '可以启动，版本 1.0.0')), '可以启动，版本 1.0.0');
    });

    test('模型太多時只寫前幾個', () {
      expect(modelsLine(null), isNull);
      expect(modelsLine([]), isNull);
      expect(modelsLine(['gpt-6.1-sol', 'gpt-5.5']), '可用模型（2）：gpt-6.1-sol、gpt-5.5');
      expect(modelsLine(['a', 'b', 'c'], 2), '可用模型（3）：a、b 等');
    });
  });

  group('環境變數', () {
    test('一行一個「名稱=值」，讀回來一樣', () {
      final env = <EnvVar>[
        (name: 'ANTHROPIC_BASE_URL', value: 'https://proxy.example/v1?a=b'),
        (name: 'EMPTY', value: ''),
        (name: 'SPACED', value: '  两边有空白  '),
        (name: 'QUOTED', value: '"本来就有引号"'),
        (name: 'MIXED', value: '\'单\' 与 "双"'),
      ];
      final text = envText(env);
      expect(text.split('\n').first, 'ANTHROPIC_BASE_URL=https://proxy.example/v1?a=b');
      expect(parseEnv(text).env, env);
      expect(parseEnv(text).error, isNull);
    });

    test('像 .env 檔：空行、# 開頭、export 都認得，值兩邊的空白與一對引號拿掉', () {
      final parsed = parseEnv('# 代理\n\nexport HTTPS_PROXY = http://127.0.0.1:7890 \nTOKEN="sk-a b"\nX=\'1\'');
      expect(parsed.env, <EnvVar>[
        (name: 'HTTPS_PROXY', value: 'http://127.0.0.1:7890'),
        (name: 'TOKEN', value: 'sk-a b'),
        (name: 'X', value: '1'),
      ]);
      expect(parsed.error, isNull);
    });

    test('寫錯的說是第幾行', () {
      expect(parseEnv('A=1\nB').error, '第 2 行要写成「名称=值」');
      expect(parseEnv('=1').error, '第 1 行要写成「名称=值」');
      expect(parseEnv('1A=x').error, '第 1 行的名称只能用英文字母、数字和下划线，不能以数字开头');
      expect(parseEnv('A=1\nA=2').error, 'A 写了两次');
    });
  });

  group('啟動參數', () {
    test('選項起一行，它的值接在同一行；要引號的才包起來', () {
      final args = ['--add-dir', '/data/有空格 的', '--verbose', '-c', 'model_provider="proxy"'];
      final text = argsText(args);
      expect(text, '--add-dir \'/data/有空格 的\'\n--verbose\n-c \'model_provider="proxy"\'');
      expect(parseArgs(text).args, args);
      expect(parseArgs(text).error, isNull);
      expect(quoteArg("it's"), r"'it'\''s'");
      expect(parseArgs('--x ${quoteArg("it's")}').args, ['--x', "it's"]);
      expect(quoteArg(''), "''");
    });

    test('照終端裡的寫法拆：雙引號、跳脫、空字串都認得', () {
      final parsed = parseArgs('--append-system-prompt "说 \\"中文\\"" --x \'\'\n# 注释\n--add-dir /a\\ b');
      expect(parsed.args, ['--append-system-prompt', '说 "中文"', '--x', '', '--add-dir', '/a b']);
      expect(parsed.error, isNull);
    });

    test('引號沒配對、不是從選項開始的說明原因', () {
      expect(parseArgs('--a\n--b "x').error, '第 2 行的引号没有配对');
      expect(parseArgs('/x --a').error, '启动参数要从选项开始（以 - 开头），例如 --add-dir');
      expect(parseArgs('').args, isEmpty);
      expect(parseArgs('').error, isNull);
    });

    test('一組配置送給後端的寫法：沒設的預設值寫 null', () {
      final profile = Profile.fromJson({
        'id': 'relay',
        'name': '中转站',
        'env': [
          {'name': 'HTTPS_PROXY', 'value': 'http://127.0.0.1:7890'},
        ],
        'args': ['--add-dir', '/data'],
        'model': 'opus',
      });
      expect(profile.toJson(), {
        'name': '中转站',
        'env': [
          {'name': 'HTTPS_PROXY', 'value': 'http://127.0.0.1:7890'},
        ],
        'args': ['--add-dir', '/data'],
        'model': 'opus',
        'effort': null,
        'mode': null,
      });
    });
  });

  group('重新連接', () {
    test('還在用舊的設定：做完了可以現在連，還在工作的做完才能連', () {
      expect(reconnectPhase(session()), ReconnectPhase.ready);
      for (final state in ['busy', 'background', 'waiting']) {
        expect(reconnectPhase(session({'cli': cli(state)})), ReconnectPhase.working);
      }
      // 還判斷不出來 CLI 在做什麼：當成還在工作。
      expect(reconnectPhase(session({'cli': null})), ReconnectPhase.working);
      expect(reconnectPhase(session({'reconnect': null})), isNull);
      expect(reconnectPhase(session({'reconnect': <String, Object>{}})), isNull);
    });

    test('排定的：做完了只剩背景命令時等你按；正在做、失敗的照實說', () {
      const pending = {'config': 'c2', 'pending': true};
      expect(reconnectPhase(session({'reconnect': pending, 'cli': cli('busy')})), ReconnectPhase.pending);
      expect(reconnectPhase(session({'reconnect': pending})), ReconnectPhase.pending);
      expect(reconnectPhase(session({'reconnect': pending, 'cli': cli('idle', shells: true)})), ReconnectPhase.held);
      // 輸入框裡還有沒送出的字：一樣等你按。
      expect(
        reconnectPhase(
          session({
            'reconnect': {...pending, 'typing': true},
          }),
        ),
        ReconnectPhase.held,
      );
      expect(
        reconnectPhase(
          session({
            'reconnect': {...pending, 'typing': true},
            'cli': cli('busy'),
          }),
        ),
        ReconnectPhase.pending,
      );
      expect(
        reconnectPhase(
          session({
            'reconnect': {...pending, 'running': true},
          }),
        ),
        ReconnectPhase.running,
      );
      expect(
        reconnectPhase(
          session({
            'reconnect': {'config': 'c2', 'error': '找不到'},
          }),
        ),
        ReconnectPhase.failed,
      );
      // 已經結束的（包括被新的執行取代的）不算。
      expect(
        reconnectPhase(
          session({
            'status': 'exited',
            'reconnect': {'done': true},
          }),
        ),
        isNull,
      );
    });

    test('CLI 更新了（還在用舊版本）跟設定改了一樣要重新連接，清單寫得出是哪一種', () {
      const updated = {
        'updated': {'from': '2.1.310', 'to': '2.1.321'},
      };
      expect(reconnectPhase(session({'reconnect': updated})), ReconnectPhase.ready);
      expect(reconnectPhase(session({'reconnect': updated, 'cli': cli('busy')})), ReconnectPhase.working);
      final version = session({'id': 'v', 'reconnect': updated});
      final config = session({'id': 'c'});
      expect(
        [
          for (final item in staleSessions([version, config])) item.id,
        ],
        ['v', 'c'],
      );
      expect(staleReason([version]), StaleReason.version);
      expect(staleReason([config]), StaleReason.config);
      expect(staleReason([version, config]), StaleReason.both);
    });

    test('列出還在用舊設定的會話：附屬終端、隱藏的不算，可以只看一個 CLI', () {
      final list = [
        session({'id': 'a'}),
        session({'id': 'b', 'agent': 'codex'}),
        session({'id': 'c', 'reconnect': null}),
        session({'id': 'd', 'parent': 'a'}),
        session({'id': 'e', 'hiddenAt': 1}),
      ];
      expect([for (final item in staleSessions(list)) item.id], ['a', 'b']);
      expect([for (final item in staleSessions(list, 'codex')) item.id], ['b']);
    });
  });

  group('忽略提示', () {
    test('只忽略這一次的設定，又改了再提示', () {
      var dismissed = <String, String>{};
      final now = session();
      expect(reconnectDismissed(dismissed, now), isFalse);
      dismissed = dismissReconnect(dismissed, now);
      expect(reconnectDismissed(dismissed, now), isTrue);
      expect(
        reconnectDismissed(
          dismissed,
          session({
            'reconnect': {'config': 'c3'},
          }),
        ),
        isFalse,
      );
      expect(reconnectDismissed(dismissed, session({'id': 'other'})), isFalse);
      // CLI 更新了：忽略的是那一版，又更新了再提示。
      final updated = session({
        'reconnect': {
          'updated': {'from': '2.1.310', 'to': '2.1.321'},
        },
      });
      dismissed = dismissReconnect(dismissed, updated);
      expect(reconnectDismissed(dismissed, updated), isTrue);
      expect(
        reconnectDismissed(
          dismissed,
          session({
            'reconnect': {
              'updated': {'from': '2.1.310', 'to': '2.1.322'},
            },
          }),
        ),
        isFalse,
      );
    });

    test('只記最近的 50 個會話；沒有要忽略的設定時不記', () {
      var dismissed = <String, String>{};
      for (var index = 0; index < 55; index++) {
        dismissed = dismissReconnect(dismissed, session({'id': 's$index'}));
      }
      expect(dismissed.length, reconnectDismissLimit);
      expect(dismissed.keys.first, 's5');
      // 再忽略一次舊的：移到最後，不會先被擠掉。
      dismissed = dismissReconnect(dismissed, session({'id': 's5'}));
      expect(dismissed.keys.last, 's5');
      expect(dismissReconnect(dismissed, session({'reconnect': null})), same(dismissed));
    });
  });

  group('設定頁清單的狀態', () {
    test('排定前寫在做什麼，排定後寫接下來會怎樣', () {
      expect(reconnectStatus(session()), '空闲');
      expect(reconnectStatus(session({'cli': cli('idle', shells: true)})), '空闲，后台仍有命令在运行');
      expect(reconnectStatus(session({'cli': cli('background', shells: true)})), '空闲，后台仍有命令在运行');
      expect(reconnectStatus(session({'cli': cli('busy')})), '工作中');
      expect(reconnectStatus(session({'cli': cli('background')})), '等待子代理完成');
      expect(reconnectStatus(session({'cli': cli('waiting')})), '在等你');
      const pending = {'config': 'c2', 'pending': true};
      expect(reconnectStatus(session({'reconnect': pending})), '即将重新连接…');
      expect(reconnectStatus(session({'reconnect': pending, 'cli': cli('busy')})), '这一轮完成后重新连接');
      expect(
        reconnectStatus(
          session({
            'reconnect': {'error': '找不到 CLI'},
          }),
        ),
        '重新连接失败：找不到 CLI',
      );
      expect(
        reconnectStatus(
          session({
            'reconnect': {'config': 'c2', 'typing': true},
          }),
        ),
        '空闲，输入框里有尚未发送的文字',
      );
      expect(
        reconnectStatus(
          session({
            'reconnect': {...pending, 'typing': true},
          }),
        ),
        '输入框里有尚未发送的文字，请在会话里决定',
      );
    });
  });

  group('輸入卡上方的提示（ReconnectNote.tsx）', () {
    String line(Session item, {bool busy = false, String error = ''}) {
      final text = reconnectText(item, reconnectPhase(item)!, name: 'Claude Code', busy: busy, error: error);
      return '<b>${text.lead}</b>${text.rest}';
    }

    test('每一步寫的字', () {
      expect(line(session()), '<b>Agent 配置已更改</b>：此会话仍在使用旧的配置，重新连接后改用新的配置并继续这段对话');
      expect(
        line(
          session({
            'reconnect': {
              'updated': {'from': '2.1.310', 'to': '2.1.321'},
            },
          }),
        ),
        '<b>Claude Code 已更新到 2.1.321</b>：此会话仍在使用 2.1.310，重新连接后改用新版本并继续这段对话',
      );
      // 問不出版本：寫「旧版本」，標題不寫版本。
      expect(
        line(
          session({
            'reconnect': {'updated': <String, Object>{}},
          }),
        ),
        '<b>Claude Code 已更新</b>：此会话仍在使用旧版本，重新连接后改用新版本并继续这段对话',
      );
      // 設定改了又更新了：照設定寫。
      expect(
        line(
          session({
            'reconnect': {
              'config': 'c2',
              'updated': {'to': '2.1.321'},
            },
          }),
        ),
        startsWith('<b>Agent 配置已更改</b>：此会话仍在使用旧的配置'),
      );
      expect(
        line(session({'cli': cli('idle', shells: true)})),
        '<b>Agent 配置已更改</b>：此会话仍在使用旧的配置，重新连接后改用新的配置并继续这段对话；后台运行的命令将一并结束',
      );
      expect(
        line(
          session({
            'reconnect': {'config': 'c2', 'typing': true},
          }),
        ),
        '<b>Agent 配置已更改</b>：此会话仍在使用旧的配置，重新连接后改用新的配置并继续这段对话；输入框里尚未发送的文字会丢失',
      );
      expect(line(session({'cli': cli('busy')})), '<b>Agent 配置已更改</b>：正在工作，这一轮完成后才能重新连接');
      const pending = {'config': 'c2', 'pending': true};
      expect(line(session({'reconnect': pending, 'cli': cli('busy')})), '<b>这一轮完成后重新连接</b>，不打断当前的工作，改用新的配置并继续这段对话');
      expect(line(session({'reconnect': pending})), '<b>即将重新连接</b>，改用新的配置并继续这段对话');
      expect(
        line(session({'reconnect': pending, 'cli': cli('idle', shells: true)})),
        '<b>这一轮已完成</b>，后台仍有命令在运行：重新连接将一并结束这些命令',
      );
      expect(
        line(
          session({
            'reconnect': {...pending, 'typing': true},
          }),
        ),
        '<b>这一轮已完成</b>，输入框里有尚未发送的文字：发送或清除后自动重新连接，现在重新连接会丢失这些文字',
      );
      expect(
        line(
          session({
            'reconnect': {...pending, 'running': true},
          }),
        ),
        '<b>正在重新连接…</b>',
      );
      expect(
        line(
          session({
            'reconnect': {'config': 'c2', 'error': 'CLI 迟迟没有结束，没能重新连接'},
          }),
        ),
        '<b>重新连接失败</b>：CLI 迟迟没有结束，没能重新连接',
      );
      // 這台剛按、還沒回來；這台按了沒成功。
      expect(line(session(), busy: true), '<b>正在重新连接…</b>');
      expect(line(session(), error: '会话不在运行，用「恢复」接着做'), '<b>重新连接失败</b>：会话不在运行，用「恢复」接着做');
    });

    test('每一步的按鈕', () {
      ({String? reconnect, bool cancel, bool dismiss}) of(Session item, {bool busy = false, String error = ''}) =>
          reconnectActions(item, reconnectPhase(item)!, busy: busy, error: error);
      expect(of(session()), (reconnect: '重新连接', cancel: false, dismiss: true));
      expect(of(session({'cli': cli('busy')})), (reconnect: '完成后重新连接', cancel: false, dismiss: true));
      const pending = {'config': 'c2', 'pending': true};
      expect(of(session({'reconnect': pending, 'cli': cli('busy')})), (reconnect: null, cancel: true, dismiss: false));
      expect(of(session({'reconnect': pending, 'cli': cli('idle', shells: true)})), (
        reconnect: '现在重新连接',
        cancel: true,
        dismiss: false,
      ));
      expect(
        of(
          session({
            'reconnect': {'config': 'c2', 'error': '找不到'},
          }),
        ),
        (reconnect: '重试', cancel: false, dismiss: false),
      );
      // 這台按了沒成功：做完了的寫「重试」，還在工作的照舊是「完成后重新连接」。
      expect(of(session(), error: '找不到'), (reconnect: '重试', cancel: false, dismiss: true));
      expect(of(session({'cli': cli('busy')}), error: '找不到'), (reconnect: '完成后重新连接', cancel: false, dismiss: true));
      // 正在重新連接：沒有按鈕。
      expect(of(session(), busy: true), (reconnect: null, cancel: false, dismiss: false));
      expect(
        of(
          session({
            'reconnect': {...pending, 'running': true},
          }),
        ),
        (reconnect: null, cancel: false, dismiss: false),
      );
    });
  });
}
