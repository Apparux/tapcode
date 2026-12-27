// 會話標題（displayTitle）：搬自 web/src/connection.test.ts 的「会话标题」三項與 web/src/agentKinds.test.ts 的
// 「加进来的 CLI 跟终端一样照终端标题」，同一批案例、同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/title.dart';

/// 網頁端的測試只給標題要的欄位（`as Session`）；這裡補上 Session.fromJson 必填的 ID，其餘照原樣。
Session titled(Json fields) => Session.fromJson({'id': 's', ...fields});

void main() {
  group('会话标题', () {
    const base = {'title': 'tap-code · claude', 'agent': 'claude'};
    test('你取的名字优先，其次是对话主题', () {
      expect(displayTitle(titled({...base, 'name': '登录页', 'topic': '修复登录', 'terminalTitle': '✳ X'})), '登录页');
      expect(displayTitle(titled({...base, 'topic': '修复登录', 'terminalTitle': '✳ 别的'})), '修复登录');
    });
    test('采用 CLI 设置的终端标题，去掉状态符号与目录；通用标题不算', () {
      expect(displayTitle(titled({...base, 'terminalTitle': '✳ 修复登录流程'})), '修复登录流程');
      expect(displayTitle(titled({...base, 'terminalTitle': '⠋ Building'})), 'Building');
      expect(
        displayTitle(titled({...base, 'agent': 'codex', 'terminalTitle': '⠙ Review approvals | tap-code'})),
        'Review approvals',
      );
      expect(displayTitle(titled({...base, 'terminalTitle': '✳ Claude Code'})), '未命名对话');
      expect(displayTitle(titled({...base, 'terminalTitle': '✳ '})), '未命名对话');
      expect(displayTitle(titled(base)), '未命名对话');
    });
    test('终端会话照用 shell 的标题', () {
      const shell = {'title': 'tap-code · shell', 'agent': 'shell'};
      expect(displayTitle(titled({...shell, 'terminalTitle': 'root@host: ~/code'})), 'root@host: ~/code');
      expect(displayTitle(titled(shell)), 'tap-code · shell');
    });
  });

  test('團隊成員的標籤只寫成員名稱；改過名字或只有團隊名稱時不動', () {
    expect(memberTitle('读书笔记开发组-移动端开发', '读书笔记开发组'), '移动端开发');
    expect(memberTitle('夜间模式配色', '读书笔记开发组'), null);
    expect(memberTitle('读书笔记开发组-', '读书笔记开发组'), null);
    expect(memberTitle('读书笔记开发组-移动端开发', null), null);
  });

  group('CLI 的种类', () {
    test('加进来的 CLI 跟终端一样照终端标题', () {
      const session = {'id': 's', 'agent': 'gemini', 'title': 'web · Gemini CLI', 'terminalTitle': '✦ Gemini - ~/web'};
      expect(displayTitle(titled(session)), 'Gemini - ~/web');
      expect(displayTitle(titled({...session, 'terminalTitle': null})), 'web · Gemini CLI');
    });
  });
}
