// 搬自 web/src/askLead.test.ts：同一批案例、同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/ask_lead.dart';
import 'package:tap_code/logic/transcript.dart';

// 這個會話裡真的問過的一次（Claude Code 2.1.310，72 欄的手機終端，從回放重建的畫面）。
const real = [
  '  ⎿  … +20 lines ',
  '    項檢查通過。',
  '● 這兩個問題我查過了：提問框前面內容消失是因為 Claude Code',
  '  在等你回答才會寫入對話紀錄，問題一送出就先到',
  '  Tap-Code，無法延後顯示解決，屬於既有架構限制。長按空白鍵的問題，我需要',
  '  先確認你實際看到的具體狀況才能繼續排查。',
  '────────────────────────────────────────────────────────────────────────',
  '←  ☐ 提問上文  ☐ 鍵盤狀況  ☐ 發生在哪  ✔ Submit  →',
  ' ',
  '提問卡前面的內容要怎麼補？',
  '  ',
  '❯ 1. 提問卡上顯示上文（推薦）',
  '     從終端畫面讀出提問前面那段話，顯示在提問卡上方（可以收起；是終端的',
  '  2. 只加「到終端查看」按鈕',
  '  4. Type something.',
  '────────────────────────────────────────────────────────────────────────',
  '  5. Chat about this',
  '',
  'Enter to select · Tab/Arrow keys to navigate · Esc to cancel',
];

void main() {
  group('askLead', () {
    test('找出提問表單上面那一塊說明，去掉記號與縮排，折開的行接回去（西文旁邊補回空格）', () {
      expect(
        askLead(real, '提問卡前面的內容要怎麼補？'),
        '這兩個問題我查過了：提問框前面內容消失是因為 Claude Code 在等你回答才會寫入對話紀錄，問題一送出就先到 Tap-Code，無法延後顯示解決，屬於既有架構限制。長按空白鍵的問題，我需要先確認你實際看到的具體狀況才能繼續排查。',
      );
    });

    test('找不到題目（折行、還沒畫完）時用最下面附近的橫線往上找', () {
      expect(askLead(real.sublist(0, 8), '畫面上沒有這一題'), startsWith('這兩個問題我查過了'));
    });

    test('空行分段，清單各自一行，清單項目折開的行接回那一項', () {
      const lines = [
        '> 幫我看看',
        '● 第一段說明的文字，很長很長',
        '  被終端折開。',
        '',
        '  - 第一項',
        '  - 第二項很長很長很長',
        '    接著第二項。',
        '',
        '● Second block ends',
        '  here.',
        '─────────────────',
        ' ',
        '你要哪一個？',
      ];
      expect(askLead(lines, '你要哪一個？'), '第一段說明的文字，很長很長被終端折開。\n\n- 第一項\n- 第二項很長很長很長接著第二項。\n\nSecond block ends here.');
    });

    test('工具呼叫之後的說明才算；提問緊接在工具結果後面時沒有上文', () {
      const after = ['● Bash(ls)', '  ⎿  file.txt', '● 看完了，有兩個檔案。', '──────────────', '要刪哪一個？'];
      expect(askLead(after, '要刪哪一個？'), '看完了，有兩個檔案。');
      const none = ['● Read(src/app.ts)', '  ⎿  Read 20 lines', '──────────────', '要改哪裡？'];
      expect(askLead(none, '要改哪裡？'), isNull);
    });

    test('畫面上沒有提問表單（沒有橫線）時沒有上文', () {
      expect(askLead(['● 還在想。', '', '✻ Thinking…'], '要改哪裡？'), isNull);
      expect(askLead([], '要改哪裡？'), isNull);
    });

    test('工作中排隊的訊息夾在說明與表單之間時跳過它；說明上面的「❯ 」是這一輪的提問，到那裡為止', () {
      // 這個會話裡真的發生過的（Claude Code 2.1.310，從回放重建的畫面，排隊的訊息縮短）。
      const queued = [
        '● 前一轮说的话。',
        '',
        '❯ 按钮要放哪里？',
        '',
        '● 地基定了：设定档放项目根目录的 tap-code.json。接下来先跟你确认按钮放哪，因为手机空间',
        '  很紧。',
        '',
        '❯ 又出现了「提问前的说明在回答后才会出现在对话里」，没有什么其他办法吗，我宁愿对话页面的',
        '  提问栏晚点出现，也不要丢失信息',
        '',
        '──────────────────────────────',
        ' ☐ 按钮位置 ',
        '',
        '项目动作的按钮放在哪里？',
      ];
      expect(askLead(queued, '项目动作的按钮放在哪里？'), '地基定了：设定档放项目根目录的 tap-code.json。接下来先跟你确认按钮放哪，因为手机空间很紧。');
    });
  });

  group('freshLead', () {
    AssistantItem said(String key, String text) => AssistantItem(key: key, text: text);
    final asked = UserItem(key: 'u1', text: '帮我看看');

    test('CLI 交来的原文照样显示（去掉头尾空白）', () {
      expect(freshLead('\n先看两种做法：\n\n- 侧边栏\n- 标签页\n', [asked]), '先看两种做法：\n\n- 侧边栏\n- 标签页');
    });

    test('空的、没有的不显示', () {
      expect(freshLead('', [asked]), isNull);
      expect(freshLead('  \n', [asked]), isNull);
      expect(freshLead(null, [asked]), isNull);
    });

    test('对话里已经有的那一则（中间跑过工具、提问前没再写字）不在卡片上重复', () {
      final items = [asked, said('a1', '我先看一下目录结构，确认之后再问你要放在哪里。')];
      expect(freshLead('我先看一下目录结构，\n确认之后再问你要放在哪里。\n', items), isNull);
      // 别的回复里刚好有这几个字的很短的说明照样显示；长的说明被包在别则回复里算已经有了。
      expect(freshLead('好。', [asked, said('a2', '好。我先看一下。')]), '好。');
      expect(freshLead('看一下目录结构，确认之后再问你要放在哪里。', items), isNull);
      expect(freshLead('新的一段说明，这一次还没写进对话记录。', items), '新的一段说明，这一次还没写进对话记录。');
    });
  });
}
