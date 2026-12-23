// 搬自 web/src/cliMenu.test.ts：同一批案例、同樣的預期值（`toMatchObject` 拆成逐欄比對）。另外搬了
// web/src/unsent.test.ts 裡讀 Codex 輸入框的那一項（只有 codexInput 的部分；stillInInput 還沒搬）。
// 畫面的文字照網頁端的樣板字串：網頁端開頭有換行的，Dart 的三引號字串會吃掉第一個換行，所以前面另接一個 '\n'。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/cli/claude_screen.dart';
import 'package:tap_code/cli/codex_screen.dart';
import 'package:tap_code/logic/cli_menu.dart';

List<String> screen(String text) => text.split('\n');

// Codex 0.162 的快照（tui/src/chatwidget/snapshots）與實際回放的畫面。
final codexModels = screen(
  '\n'
  '''
• 先看看测试
  1. 读取 README

  Select Model and Effort


  1. GPT-6.1-Sol        Latest workhorse model for coding and everyday work.
  2. GPT-6-Astra        Frontier intelligence for the most demanding work.
  3. GPT-6-Sol          Previous generation workhorse model.
› 4. GPT-5.5 (current)  Legacy coding model.

  enter select · esc back
''',
);

final codexWrapped = screen(
  '\n'
  '''
  Select Model and Effort
  1. GPT-6-Astra             Our most capable model for
                             complex, demanding work.
  2. GPT-5.6-Sol             Latest frontier agentic
                             coding model.
› 3. GPT-5.6-Luna (current)  Fast and affordable agentic
                             coding model.
  4. GPT-5.5                 Frontier model for complex
                             coding, research, and real-
                             world work.
  enter select · esc back
''',
);

final codexReasoning = screen(
  '\n'
  '''
  Select Reasoning Level for GPT-5.5


  1. Low               Fast responses with lighter reasoning
  2. Medium (default)  Balances speed and reasoning depth for everyday tasks
› 3. High (current)    Greater reasoning depth for complex problems
  4. Extra high        Extra high reasoning depth for complex problems
  5. More reasoning…   Max and Ultra consume usage limits faster

  enter default · s session · esc back
''',
);

final codexConfirm = screen(
  '\n'
  '''
      Enable full access?
      When Codex runs with full access, it can edit any file on your
      computer and run commands with network, without your approval.


    › 1. Yes, continue anyway  Apply full access for this session
      2. Cancel                Go back without enabling full access

      enter select · esc back
''',
);

final claudeModels = screen(
  '\n'
  '''
▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔
   Select model
   Switch between Claude models. Your pick becomes the default for new sessions.

   1. Default (recommended)  Opus 5.5 · Best for everyday, complex tasks
   2. Sonnet                 Sonnet 5.5 · Efficient for routine tasks
 ❯ 3. Opus 5 (1M context) ✔  Newer version available · select Opus     Opus 5.5

   ● High effort (default) ←/→ to adjust

   Enter to set as default · s to use this session only · Esc to cancel
''',
);

// 「More reasoning…」的下一層（照上面推理強度選單的排法寫的）。
final codexAdvanced = screen(
  '\n'
  '''
  Advanced Reasoning
  Max and Ultra consume usage limits faster

› 1. Max    Maximum reasoning depth for the hardest problems
  2. Ultra  Maximum reasoning that also delegates work

  enter default · s session · esc back
''',
);

// Codex 0.166 實際的畫面（暫時的 CODEX_HOME、經代理的模型目錄）：權限選單的說明會換行；開 Full Access
// 再問一次；模型名稱中間是空白；換了模型時推理強度選單沒有現在用的，只有預設。
final codexPermissionsMenu = screen(
  '\n'
  '''
  Update Model Permissions

› 1. Ask for approval (current)  Read and edit workspace files and run commands, with approval required for internet
                                 access or edits outside the workspace
  2. Approve for me              Only ask for actions detected as potentially unsafe
  3. Full Access                 Use with caution: Codex can edit files outside this workspace and access the internet
                                 without approval
  4. Read Only                   Read workspace files, with approval required for edits or internet access

  enter select · esc back
''',
);

final codexFullAccess = screen(
  '\n'
  '''
                          Enable full access?
                          When Codex runs with full access, it can edit any file on your
                          computer and run commands with network, without your approval.
                          Exercise caution when enabling full access. This significantly
                          increases the risk of data loss, leaks, or unexpected behavior.

                        › 1. Yes, continue anyway  Apply full access for this session
                          2. Cancel                Go back without enabling full access

                          enter select · esc back
''',
);

// Codex 0.166 開 Full access 的確認是浮在對話上面的一層（tmux 裡的實際畫面）：左邊露出底下 /status 的字。
final codexFullAccessOver = screen(
  '\n'
  '''
  Limits:              d
                          Enable full access?
/status                   When Codex runs with full access, it can edit any file on your
                          computer and run commands with network, without your approval.
  >_ OpenAI Codex (v0.16  Exercise caution when enabling full access. This significantly
                          increases the risk of data loss, leaks, or unexpected behavior.
  Visit https://chatgpt.
  information on rate li
                        › 1. Yes, continue anyway  Apply full access for this session
  Model:               G  2. Cancel                Go back without enabling full access
  Model provider:      o
  Directory:           /  enter select · esc back
  Permissions:         Workspace (granular)
  Agents.md:           <none>
  Account:             API key configured (run codex login to use ChatGPT)
  Collaboration mode:  Default
  Session:             01a1bf91-9913-76f0-9b6d-450807b0ec6c

  Token usage:         0 total  (0 input + 0 output)
  Limits:              data not available yet


› Ask Codex to do anything

  GPT-6.1 Sol default · ~/work
  ? for shortcuts                                                                             ⚠ 2 warnings · f2 to view
''',
);

// 同一個確認在 46 欄的終端（手機）：說明折成八行，左右各留著一點上一個畫面的字。
final codexFullAccessNarrow = screen(
  '\n'
  '''
  /permissions - choose what Codex is allowed
to do

ef  Enable full access?
    When Codex runs with full access, it    es
    can edit any file on your computer and
    run commands with network, without
    your approval. Exercise caution when
    enabling full access. This
    significantly increases the risk of
    data loss, leaks, or unexpected
    behavior.


  › 1. Yes, continue anyway
    2. Cancel

    enter select · esc back



''',
);

final codexCatalog = screen(
  '\n'
  '''
  Select Model and Effort

› 1. codex-auto-review  codex-auto-review via magpie
  2. DeepSeek V4 Pro    DeepSeek V4 Pro (text only: Accepts images is in its provider's Names & levels in magpie) via
                        magpie
  3. GPT-6 Astra        GPT-6 Astra via magpie
  4. GPT-6.1 Sol        GPT-6.1 Sol via magpie

  enter default · s session · esc back
''',
);

final codexNewLevels = screen(
  '\n'
  '''
  Select Reasoning Level for GPT-6.1 Sol

  1. Low
  2. Medium
› 3. High (default)
  4. Extra high
  5. More reasoning…  Max and Ultra consume usage limits faster

  enter default · s session · esc back
''',
);

void main() {
  group('parseMenu', () {
    test('讀出 Codex 的模型選單：標題、選項、目前使用與游標', () {
      final menu = parseMenu(codexModels)!;
      expect(menu.title, 'Select Model and Effort');
      expect(menu.items.map((item) => item.label), ['GPT-6.1-Sol', 'GPT-6-Astra', 'GPT-6-Sol', 'GPT-5.5']);
      final selected = selectedItem(menu)!;
      expect(selected.number, 4);
      expect(selected.current, true);
      expect(menu.items[0].description, 'Latest workhorse model for coding and everyday work.');
      expect(menu.hint, 'enter select · esc back');
      expect(menu.sessionOnly, false);
    });

    test('換行的說明接回同一個選項，標題緊貼選項也讀得到', () {
      final menu = parseMenu(codexWrapped)!;
      expect(menu.title, 'Select Model and Effort');
      expect(menu.items, hasLength(4));
      expect(menu.items[3].description, 'Frontier model for complex coding, research, and real- world work.');
      expect(selectedItem(menu)?.label, 'GPT-5.6-Luna');
    });

    test('推理強度選單：預設與目前標記、只套用本會話的按鍵', () {
      final menu = parseMenu(codexReasoning)!;
      expect(menu.items[1].label, 'Medium');
      expect(menu.items[1].isDefault, true);
      expect(menu.items[2].label, 'High');
      expect(menu.items[2].current, true);
      expect(menu.items[2].selected, true);
      expect(menu.sessionOnly, true);
      expect(menuTitle(menu.title, codexMenuText), '选择 GPT-5.5 的思考强度');
      expect(menuLabel(menu.items[3].label, codexMenuText), 'Extra high');
    });

    test('標題在游標左邊的選單照原本讀，不從游標那一欄裁掉', () {
      final menu = parseMenu(
        screen('''Pick one
  › 1. Alpha
    2. Beta
  enter select'''),
      )!;
      expect(menu.title, 'Pick one');
      expect(menu.items.map((item) => item.label), ['Alpha', 'Beta']);
    });

    test('確認視窗：縮排較深的選項與多行副標', () {
      final menu = parseMenu(codexConfirm)!;
      expect(menu.title, 'Enable full access?');
      expect(menu.subtitle, contains('without your approval.'));
      expect(menu.items.map((item) => item.label), ['Yes, continue anyway', 'Cancel']);
    });

    test('Claude Code 的模型選單：❯ 游標、✔ 目前、選項下方的說明列', () {
      final menu = parseMenu(claudeModels)!;
      expect(menu.title, 'Select model');
      final selected = selectedItem(menu)!;
      expect(selected.number, 3);
      expect(selected.label, 'Opus 5 (1M context)');
      expect(selected.current, true);
      expect(menu.notes, ['● High effort (default) ←/→ to adjust']);
      expect(menu.sessionOnly, true);
    });

    test('Claude Code 2.1.321 換模型的確認：分隔線下面隔著空行的兩段都是標題區，中文照適配器', () {
      // tmux 裡真的 2.1.321（110 欄）：對話中途 /model fable。
      final menu = parseMenu(
        screen('''● 好

✻ Crunched for 0s · done 1:48 AM

❯ /model fable

──────────────────────────────────────────────────────────────────────────────────────────────────────────────
  Switch model?
  Your next response will be slower and use more tokens

  This conversation is cached for the current model. Switching to Fable 5.2 means the full history gets
  re-read.

  ❯ 1. Yes, switch to Fable 5.2
    2. No, go back
'''),
      )!;
      expect(menu.title, 'Switch model?');
      expect(
        menu.subtitle,
        'Your next response will be slower and use more tokens This conversation is cached for the current model. Switching to Fable 5.2 means the full history gets re-read.',
      );
      expect(menu.items.map((item) => [item.label, item.selected]), [
        ['Yes, switch to Fable 5.2', true],
        ['No, go back', false],
      ]);
      expect(menuTitle(menu.title, claudeMenuText), '切换模型？');
      expect(menuSubtitle(menu.subtitle, claudeMenuText), '这段对话的缓存属于当前模型，切换到 Fable 5.2 后会重新读取全部历史，下一次回复更慢、用量更多。');
      expect(menu.items.map((item) => menuLabel(item.label, claudeMenuText)), ['切换到 Fable 5.2', '返回，不切换']);
      // 手機這種窄的終端折成好幾行：接回來一樣認得。
      final narrow = parseMenu(
        screen('''────────────────────────────────────────
  Switch model?
  Your next response will be slower and
  use more tokens

  This conversation is cached for the
  current model. Switching to Fable 5.2
  means the full history gets re-read.

  ❯ 1. Yes, switch to Fable 5.2
    2. No, go back
'''),
      )!;
      expect(menuSubtitle(narrow.subtitle, claudeMenuText), contains('切换到 Fable 5.2'));
      // 認不得的副標照原樣。
      expect(menuSubtitle('Something else', claudeMenuText), 'Something else');
    });

    test('沒有分隔線圍住時，空一行上面的那一段不接進標題區', () {
      final menu = parseMenu(
        screen('''  上面是对话里的一段话

  Pick one
  Details

  ❯ 1. Apple
    2. Pear
'''),
      )!;
      expect(menu.title, 'Pick one');
      expect(menu.subtitle, 'Details');
    });

    test('標題上方緊貼著別的內容時，只取縮排相同的標題區', () {
      final menu = parseMenu(
        screen('''  ⏵⏵ accept edits on (shift+tab to cycle)
^[[200~/model^[[201~
   Select model
   Switch between Claude models.

   1. Default (recommended)  Opus 5.5
 ❯ 2. Sonnet                 Sonnet 5.5
'''),
      )!;
      expect(menu.title, 'Select model');
      expect(menu.subtitle, 'Switch between Claude models.');
    });

    test('沒有游標的編號清單、斜杠命令提示都不是選單', () {
      expect(parseMenu(screen('计划：\n  1. 改样式\n  2. 跑测试\n')), isNull);
      expect(parseMenu(screen('› /model  choose what model and reasoning effort to use\n  /mention')), isNull);
    });

    test('游標移動不改變選單身分，換一層選單就不同', () {
      final moved = codexModels
          .map(
            (line) => line.startsWith('› 4.')
                ? line.replaceFirst('›', ' ')
                : line.startsWith('  1.')
                ? line.replaceFirst('  1.', '› 1.')
                : line,
          )
          .toList();
      expect(menuKey(parseMenu(moved)!), menuKey(parseMenu(codexModels)!));
      expect(menuKey(parseMenu(codexReasoning)!), isNot(menuKey(parseMenu(codexModels)!)));
    });
  });

  group('Codex 的推理強度', () {
    test('換推理強度時每一層選哪一項：現在的模型、那一級，沒有就進 More reasoning…', () {
      final models = parseMenu(codexModels)!;
      final levels = parseMenu(codexReasoning)!;
      final advanced = parseMenu(codexAdvanced)!;
      expect(codexEffortPick(models, 'xhigh')?.number, 4);
      expect(codexEffortPick(models, 'xhigh')?.label, 'GPT-5.5');
      expect(codexEffortPick(levels, 'xhigh')?.number, 4);
      expect(codexEffortPick(levels, 'xhigh')?.label, 'Extra high');
      expect(codexEffortPick(levels, 'low')?.number, 1);
      expect(codexEffortPick(levels, 'max')?.label, 'More reasoning…');
      expect(codexEffortPick(advanced, 'ultra')?.number, 2);
      expect(codexEffortPick(advanced, 'ultra')?.label, 'Ultra');
      // 下一層也沒有、模型選單裡沒有標出現在的模型、別的選單：交給使用者。
      expect(codexEffortPick(advanced, 'minimal'), isNull);
      final unmarked = parseMenu(codexModels.map((line) => line.replaceFirst(' (current)', '')).toList())!;
      expect(codexEffortPick(unmarked, 'high'), isNull);
      expect(codexEffortPick(parseMenu(codexConfirm)!, 'high'), isNull);
    });

    test('推理強度選單畫成滑桿：認得的強度在滑桿上，其他的列在下面', () {
      final slider = reasoningLevels(parseMenu(codexReasoning)!)!;
      expect(slider.levels.map((item) => item.label), ['Low', 'Medium', 'High', 'Extra high']);
      expect(slider.others.map((item) => item.label), ['More reasoning…']);
      expect(reasoningLevels(parseMenu(codexAdvanced)!)?.others, isEmpty);
      expect(reasoningLevels(parseMenu(codexModels)!), isNull);
    });
  });

  group('Codex 的模型與權限', () {
    test('換模型時每一層選哪一項：那個模型，再選推理強度（不支援時選預設）', () {
      final models = parseMenu(codexCatalog)!;
      expect(codexModelPick(models, 'GPT-6.1 Sol')?.number, 4);
      // 名稱不分大小寫，多的空白不算。
      expect(codexModelPick(models, 'gpt-6.1  sol')?.number, 4);
      expect(codexModelPick(models, 'GPT-9'), isNull);
      final levels = parseMenu(codexNewLevels)!;
      expect(codexModelPick(levels, 'GPT-6.1 Sol', 'xhigh')?.label, 'Extra high');
      expect(codexModelPick(levels, 'GPT-6.1 Sol', 'ultra')?.label, 'More reasoning…');
      // 沒指定推理強度：選 CLI 標了預設的那一級。
      expect(codexModelPick(levels, 'GPT-6.1 Sol')?.label, 'High');
      expect(codexModelPick(levels, 'GPT-6.1 Sol')?.isDefault, true);
      expect(codexModelPick(parseMenu(codexAdvanced)!, 'GPT-6.1 Sol', 'ultra')?.label, 'Ultra');
      // 下一層也沒有、又沒有預設：交給使用者。
      expect(codexModelPick(parseMenu(codexAdvanced)!, 'GPT-6.1 Sol', 'low'), isNull);
      // 這一層只列幾個常用的：先進「All models」。
      final featured = parseMenu(
        screen(
          '\n'
          '''
  Select Model and Effort

› 1. GPT-6.1 Sol  Latest workhorse model
  2. All models   Show every model

  enter select · esc back
''',
        ),
      )!;
      expect(codexModelPick(featured, 'GPT-5.5')?.label, 'All models');
      expect(codexModelPick(parseMenu(codexPermissionsMenu)!, 'GPT-5.5'), isNull);
    });

    test('換權限時照名稱選（不分大小寫），開 Full access 再問時選 Yes', () {
      final menu = parseMenu(codexPermissionsMenu)!;
      expect(menuTitle(menu.title, codexMenuText), '审批模式');
      expect(menu.items.map((item) => item.label), ['Ask for approval', 'Approve for me', 'Full Access', 'Read Only']);
      expect(menu.items[0].current, true);
      expect(menu.items[0].selected, true);
      expect(menu.items[0].description, contains('outside the workspace'));
      expect(menu.sessionOnly, false);
      expect(codexPermissionPick(menu, 'Read only')?.number, 4);
      expect(codexPermissionPick(menu, 'Full access')?.number, 3);
      // 0.166 的確認有四行說明，標題照樣讀得到。
      final confirm = parseMenu(codexFullAccess)!;
      expect(menuTitle(confirm.title, codexMenuText), '开启 Full access？');
      expect(codexPermissionPick(confirm, 'Full access')?.label, 'Yes, continue anyway');
      // 浮在對話上面、左邊露出底下的字，或在窄的終端折成好幾行，都照樣讀得到、替你選 Yes。
      for (final shown in [codexFullAccessOver, codexFullAccessNarrow]) {
        final over = parseMenu(shown)!;
        expect(over.title, 'Enable full access?');
        expect(over.items.map((item) => item.label), ['Yes, continue anyway', 'Cancel']);
        expect(over.hint, 'enter select · esc back');
        expect(codexPermissionPick(over, 'Full access')?.label, 'Yes, continue anyway');
      }
      // 換成別的權限不會碰到這一問；碰到了也不替使用者答應。
      expect(codexPermissionPick(confirm, 'Read only'), isNull);
      expect(codexPermissionPick(parseMenu(codexCatalog)!, 'Read only'), isNull);
    });
  });

  group('codexFooterFast', () {
    test('從 Codex 輸入框下面那一列讀出 /fast 開著沒有', () {
      // Codex 0.166 實際的畫面。
      List<String> footer(String model) => screen('''

• Service tier set to priority

› Ask Codex to do anything

  $model · /tmp/cxprobe/project
  ? for shortcuts                                                   ⚠ 2 warnings · f2 to view
''');
      expect(codexFooterFast(footer('GPT-6.1-Sol high Fast')), true);
      expect(codexFooterFast(footer('GPT-6.1-Sol high')), false);
      expect(codexFooterFast(footer('GPT-5.5 xhigh')), false);
      // 沒設定推理強度：寫 default。
      expect(codexFooterFast(footer('GPT-6.1-Sol default')), false);
      expect(codexFooterFast(footer('GPT-6.1-Sol default Fast')), true);
      // 開著選單、讀不到那一列：不猜。
      expect(codexFooterFast(codexPermissionsMenu), isNull);
    });
  });

  group('footerMode', () {
    test('讀 Claude Code 提示列的審批模式', () {
      expect(footerMode(screen('> \n  ⏸ manual mode on\n\n')), 'default');
      expect(footerMode(screen('  ⏵⏵ accept edits on (shift+tab to cycle)')), 'acceptEdits');
      expect(footerMode(screen('  ⏸ plan mode on (shift+tab to cycle) · 3 files')), 'plan');
      expect(footerMode(screen('  ⏵⏵ auto mode on')), 'auto');
      expect(footerMode(screen('我们讨论了 plan mode on 的用法')), isNull);
    });
  });

  group('/rewind', () {
    final list = screen(
      '\n'
      '''
▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔
   Rewind

     修复登录页
     src/login.ts +3 -1
   ❯ 再跑一下测试
     No code changes
     (current)

   Enter to continue · Esc to exit
''',
    );
    List<String> input(String text) => screen('''  上一轮的回复
────────────────────────────────────────
❯ $text
────────────────────────────────────────
  ⏵⏵ accept edits on (shift+tab to cycle)
''');

    test('讀出清單的游標列；輸入框不算清單', () {
      expect(rewindCursor(list), (row: 6, text: '再跑一下测试'));
      expect(rewindCursor(input('')), isNull);
      expect(rewindCursor(input('/rewind')), isNull);
      // 編號清單也讀得到名稱。
      expect(rewindCursor(screen('  Rewind\n ❯ 2. 修复登录页\n'))?.text, '修复登录页');
    });

    test('讀出輸入框裡的文字，多行的接起來', () {
      expect(promptInput(input('')), '');
      expect(promptInput(input('修复登录页的')), '修复登录页的');
      expect(
        promptInput(
          screen('''────────────────────────
❯ 第一行
  第二行
────────────────────────
'''),
        ),
        '第一行\n第二行',
      );
      expect(promptInput(list), isNull);
    });

    test('清單上的一列對得上哪則提問', () {
      expect(showsPrompt('修复登录页…', '修复登录页的键盘遮挡问题'), true);
      expect(showsPrompt('fix the bug  No code restore', 'fix the bug'), true);
      expect(showsPrompt('first line', 'first line\nsecond line'), true);
      expect(showsPrompt('abcdefghijklmnopqrstu', 'abcdefghijklmnopqrstuvwxyz'), true);
      expect(showsPrompt('ok', 'okay then'), false);
      expect(showsPrompt('ok', 'ok'), true);
      expect(showsPrompt('(current)', '修复登录页'), false);
      expect(showsPrompt('修复…', '修复登录页'), false);
    });

    test('動作選單的名稱有中文', () {
      expect(menuLabel('Restore code and conversation', claudeMenuText), '恢复代码和对话');
      expect(menuLabel('Never mind', claudeMenuText), '算了');
    });
  });

  // 搬自 web/src/unsent.test.ts 的「讀出 Codex 輸入框的文字」。
  group('codexInput', () {
    // Codex 0.166 的主畫面（tmux 裡實際看到的，100×30，上面的空白列省略）。
    List<String> codex(List<String> input) => [
      '  >_ OpenAI Codex (v0.166.0)',
      '     /work/app',
      '',
      ...input,
      '',
      '  GPT-5.5 default · /work/app',
      '  ? for shortcuts                                                         ⚠ 2 warnings · f2 to view',
    ];

    test('讀出 Codex 輸入框的文字：折行與多行接起來，選單不算', () {
      expect(codexInput(codex(['› Ask Codex to do anything'])), 'Ask Codex to do anything');
      expect(
        codexInput(codex(['› 修复登录页的按钮 and make the header sticky 这是一段很长的文字，用来看输入框怎么折行，这是一段很', '  长的文字，用来看输入框怎么折行'])),
        '修复登录页的按钮 and make the header sticky 这是一段很长的文字，用来看输入框怎么折行，这是一段很\n长的文字，用来看输入框怎么折行',
      );
      expect(
        codexInput(codex(['› 第一行：修复登录页', '  第二行：把标题固定在顶部', '  第三行：再跑一次测试'])),
        '第一行：修复登录页\n第二行：把标题固定在顶部\n第三行：再跑一次测试',
      );
      // 提問的選單（游標列「› 1. …」）：不是輸入框。
      expect(codexInput(['  Question 1/1 (1 unanswered)', '  Which color?', '', '› 1. Red', '  2. Blue']), isNull);
      expect(codexInput(['no prompt here']), isNull);
    });
  });
}
