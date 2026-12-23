// 搬自 web/src/agentKinds.test.ts 的「内建的照 ID，其他的都是终端型」，同一批案例、同樣的預期值。
// 沒搬的：「名称与中断键照后端给的清单」要後端 /info 的 CLI 清單（rememberAgents、agentName、interruptKey 還沒搬），
// 「新加的 CLI 放在其他加进来的后面」測的是 web/src/agentLaunch.ts；「加进来的 CLI 跟终端一样照终端标题」在 title_test.dart。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/agent_kinds.dart';

void main() {
  group('CLI 的种类', () {
    test('内建的照 ID，其他的都是终端型', () {
      expect(['claude', 'codex', 'shell', 'gemini', 'cli-1a2b'].map(kindOf), [
        'claude',
        'codex',
        'shell',
        'terminal',
        'terminal',
      ]);
      expect(hasTranscript('claude') && tracksState('codex') && resumes('claude'), isTrue);
      for (final id in ['shell', 'gemini']) {
        expect([hasTranscript(id), tracksState(id), resumes(id), terminalLike(id)], [false, false, false, true]);
      }
    });
  });
}
