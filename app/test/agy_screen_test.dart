import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/cli/agy.dart';
import 'package:tap_code/cli/agy_screen.dart';
import 'package:tap_code/cli/agy_session.dart';
import 'package:tap_code/cli/session.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/logic/cli_menu.dart';
import 'package:tap_code/state/cli_menu_controller.dart';
import 'package:tap_code/pages/session/approval.dart';
import 'package:tap_code/pages/session/session_options.dart';
import 'package:tap_code/api/stream.dart';

import 'cli_session_test.dart' show FakeDriver;
import 'login_test.dart' show wrap;
import 'session_options_test.dart' show Space;
import 'reconnect_test.dart' show FakeApi;

class AgyIo extends MenuIO {
  String? query;
  var opened = false;
  String? selected;
  var transitionReads = 0;
  final sent = <String>[];
  @override
  List<String> screen() => !opened
      ? []
      : [
          'Switch Model',
          '',
          '  Search: ${query ?? ''}',
          '  ─────',
          if (query == null || transitionReads-- > 0) ...[
            '> Gemini 4 Neon (current)',
            '  Gemini 4 Carbon',
          ] else
            '> Gemini 4 Carbon',
          '',
          '  Effort  ◂ ○ ◉ ○ ▸',
          '  low medium high',
          'Keyboard: ↑/↓ Navigate ←/→ Effort enter Select esc ${query == null ? 'Go Back' : 'Clear search'}',
        ];
  @override
  Future<bool> command(String command) async {
    opened = true;
    return true;
  }

  @override
  Future<void> send(String data) async {
    sent.add(data);
    if (data == '\r') {
      selected = 'Gemini 4 Carbon';
      opened = false;
    } else if (data == '\x1b') {
      if (query != null) {
        query = null;
      } else {
        opened = false;
      }
    } else {
      query = data;
      transitionReads = 2;
    }
  }

  @override
  bool applicationCursor() => false;
}

void main() {
  testWidgets('原生模型面板即使CLI回報idle也能接手，沒有紀錄的401錯誤保留在對話提示', (tester) async {
    final terminal = SessionTerminal(cols: 120, rows: 40);
    final stream = SessionStream(address: 'http://fake', token: 'test', session: 's1', onChanged: () {})..close();
    final space = Space(FakeApi());
    final notices = <String>[];
    final options = SessionOptions(
      space: space,
      agent: 'agy',
      stream: stream,
      terminal: terminal,
      prefs: null,
      onRun: (_) async => true,
      onNotice: notices.add,
      onFlash: (_) {},
      onSettle: () {},
    );
    addTearDown(() {
      options.dispose();
      terminal.dispose();
      space.dispose();
    });
    terminal.write(File('test/fixtures/agy/model.ansi').readAsBytesSync());
    await tester.pump(const Duration(milliseconds: 150));
    expect(options.adopted?.title, '选择模型');
    options.cliMenu.release();
    terminal.write(Uint8List.fromList('\x1b[2J\x1b[H'.codeUnits));
    terminal.write(File('test/fixtures/agy/error-401.ansi').readAsBytesSync());
    await tester.pump(const Duration(milliseconds: 150));
    expect(notices.single, contains('Error 401'));
    expect(notices.single, contains('UNAUTHENTICATED'));
    terminal.write(Uint8List.fromList('\r'.codeUnits));
    await tester.pump(const Duration(milliseconds: 150));
    expect(notices, hasLength(1));
  });
  for (final entry in [
    ('model', 120, 40),
    ('model-filter', 120, 40),
    ('80x20-model', 80, 20),
    ('80x20-model-filter', 80, 20),
  ]) {
    test('官方1.5.17原生選單 ${entry.$1}', () {
      final terminal = SessionTerminal(cols: entry.$2, rows: entry.$3);
      addTearDown(terminal.dispose);
      terminal.write(File('test/fixtures/agy/${entry.$1}.ansi').readAsBytesSync());
      final menu = agyMenu(terminal.screen());
      expect(menu, isNotNull);
      expect(menu!.title, 'Switch Model');
      expect(selectedItem(menu), isNotNull);
      expect(menu.items.any((item) => item.label == 'Gemini 4 Carbon'), isTrue);
      if (entry.$1.contains('filter')) {
        expect(menu.items, hasLength(1));
        expect(menu.subtitle, contains('Carbon'));
      }
    });
  }
  test('一般文字或不完整畫面不作為模型選單', () {
    expect(agyMenu(['Switch Model', '> Gemini 4 Carbon']), isNull);
    expect(agyMenu(['> Gemini 4 Neon', 'Keyboard: ↑/↓ Navigate enter Select']), isNull);
  });
  // 在假時間裡跑（testWidgets 的時鐘）：選單控制器的等待與穩定判斷照 `clock`，整套測試負載高時也不會逾時。
  testWidgets('背景模型搜尋只確認實際篩選結果，收起後才回報完成', (tester) async {
    final io = AgyIo();
    List<MenuStep>? done;
    final controller = CliMenuController(
      io,
      readMenu: agyMenu,
      onFallback: (_, reason) => fail('$reason'),
      onDone: (path, _) => done = path,
    );
    addTearDown(controller.dispose);
    var finished = false;
    controller
        .auto(
          '/model',
          (menu) => menu.items.where((item) => item.label == 'Gemini 4 Carbon').firstOrNull,
          false,
          filter: 'Gemini 4 Carbon',
        )
        .then((_) => finished = true);
    for (var i = 0; i < 200 && !finished; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(finished, isTrue);
    expect(io.sent, ['Gemini 4 Carbon', '\r']);
    expect(io.selected, 'Gemini 4 Carbon');
    expect(done!.single.label, 'Gemini 4 Carbon');
    expect(controller.state, isNull);
  });
  test('官方模型變體合併為家族，強度僅列此模型實際提供的級別；選中後帶著完整標籤重新連接', () {
    final list = AgentModels(
      models: [
        for (final name in [
          'Gemini 4 Neon (Low)',
          'Gemini 4 Neon (Medium)',
          'Gemini 4 Neon (High)',
          'Gemini 4 Neon (XHigh)',
          'Gemini 4 Carbon (High)',
        ])
          AgentModel(id: name, name: name),
      ],
    );
    final driver = FakeDriver();
    final now = SessionNow(
      list: list,
      model: 'Gemini 4 Neon (Medium)',
      name: 'Gemini 4 Neon',
      override: const OptionOverride(),
      effort: 'medium',
      reconnectModel: true,
    );
    final session = agy.session!;
    final models = session.models(driver, now);
    expect(models.options.map((item) => item.label), ['Gemini 4 Neon', 'Gemini 4 Carbon']);
    // Carbon 沒有 Medium：取清單裡這個家族的第一個。不走 agy 的 /model 選單。
    models.select('Gemini 4 Carbon');
    expect(driver.picks, isEmpty);
    final efforts = session.efforts(driver, now);
    expect(efforts.options.map((item) => item.value), ['low', 'medium', 'high', 'xhigh']);
    efforts.select('xhigh');
    // 清單裡沒有的級別不送。
    efforts.select('max');
    expect(driver.log, [
      'reconnect model=Gemini 4 Carbon (High) effort=null',
      'reconnect model=Gemini 4 Neon (XHigh) effort=null',
    ]);
    // 選項列不預先改成選的模型：CLI 回報新的模型才照它顯示。
    expect(driver.overrides.model, isNull);
    // 使用者自己在終端用 /model 選了：照 CLI 的結果，不另外記。
    expect(
      session.menuDone('/model', [const MenuStep(title: 'Switch Model', label: 'Gemini 4 Carbon')])!.override,
      isNull,
    );
  });

  test('解析官方 1.5.18 底部提示列模式，並於審批覆蓋層開啟時回傳 null', () {
    expect(
      agyFooterMode(['>', '────────────────', '? for shortcuts                   Gemini 4 Neon · high']),
      'manual',
    );
    expect(
      agyFooterMode([
        'Accept-edits mode: file edits auto-approved (shift+tab to cycle)',
        '────────────────',
        '? for shortcuts        accept-edits · Gemini 4 Neon · high',
      ]),
      'accept-edits',
    );
    expect(
      agyFooterMode(['Plan mode: research & plan only', '────────────────', '? for shortcutsGemini 3.1 Pro · low']),
      'plan',
    );
    expect(agyFooterMode(['>', '────────────────', '? for shortcutsGemini 3.1 Pro · low']), 'manual');
    expect(agyFooterMode(['>', '────────────────', '? for shortcuts          auto · Gemini 4 Neon · high']), 'auto');
    expect(agyFooterMode(['>', '────────────────', '? for shortcuts          plan · Gemini 4 Neon · high']), 'plan');
    expect(
      agyFooterMode([
        'Command',
        '────────────────',
        'Requesting permission for:',
        '   echo hi',
        'Run this command?',
        '> 1. Yes, run command',
        '  2. No, cancel',
        '  ↑/↓ Navigate · tab Amend',
        'esc to cancel                               Gemini 4 Neon · high',
      ]),
      isNull,
    );
  });

  test('解析官方 1.5.18 命令權限審批與提問面板，含命令詳情與中文標籤', () {
    const approvalScreen = [
      'Command',
      '────────────────────────────────────────────────────────────',
      'Requesting permission for:',
      '   echo agy-approval-probe',
      'Run this command?',
      '> 1. Yes, run command',
      "  2. Yes, and always allow in this conversation for commands that start with 'echo'",
      "  3. Yes, and always allow for commands that start with 'echo' (Persist to settings.json)",
      '  4. No, cancel',
      '  ↑/↓ Navigate · tab Amend · ctrl+g edit/expand command',
      'esc to cancel                                     Gemini 4 Neon · high',
    ];
    final approval = agyMenu(approvalScreen);
    expect(approval, isNotNull);
    expect(approval!.kind, MenuKind.approval);
    expect(approval.detail, 'echo agy-approval-probe');
    expect(approval.detailKind, 'command');
    expect(menuTitle(approval.title, agyMenuText), '允许运行这条命令？');
    expect(approval.items.map((i) => menuLabel(i.label, agyMenuText)).toList(), [
      '允许运行',
      "本会话始终允许（commands that start with 'echo'）",
      "永久允许（commands that start with 'echo'）",
      '拒绝',
    ]);

    const questionScreen = [
      'Question',
      '────────────────────────────────────────────────────────────',
      'Question 1/1: Pick one',
      '> 1. Alpha',
      '  2. Beta',
      '  3. Write-in...',
      '  ↑/↓ Navigate · enter Select · esc Skip',
      'esc to cancel                                     Gemini 4 Neon · high',
    ];
    final question = agyMenu(questionScreen);
    expect(question, isNotNull);
    expect(question!.kind, MenuKind.question);
    expect(menuTitle(question.title, agyMenuText), '问题 1/1：Pick one');
    expect(question.items.map((i) => menuLabel(i.label, agyMenuText)).toList(), ['Alpha', 'Beta', '输入其他回答…']);
  });

  testWidgets('審批與提問原生面板在對話頁渲染成 WaitingCard，點擊後不需跳轉終端', (tester) async {
    final terminal = SessionTerminal(cols: 120, rows: 36);
    final stream = SessionStream(address: 'http://fake', token: 'test', session: 's1', onChanged: () {})..close();
    final space = Space(FakeApi());
    final options = SessionOptions(
      space: space,
      agent: 'agy',
      stream: stream,
      terminal: terminal,
      prefs: null,
      onRun: (_) async => true,
      onNotice: (_) {},
      onFlash: (_) {},
      onSettle: () {},
    );
    addTearDown(() {
      options.dispose();
      terminal.dispose();
      space.dispose();
    });
    terminal.write(
      Uint8List.fromList(
        utf8.encode(
          [
            'Command',
            '────────────────────────────────────────────────────────────',
            'Requesting permission for:',
            '   git status',
            'Run this command?',
            '> 1. Yes, run command',
            '  2. No, cancel',
            '  ↑/↓ Navigate · tab Amend',
            'esc to cancel                                     Gemini 4 Neon · high',
          ].join('\r\n'),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 150));
    final adopted = options.adopted;
    expect(adopted, isNotNull);
    expect(adopted!.kind, MenuKind.approval);
    expect(adopted.detail, 'git status');

    int? picked;
    await tester.pumpWidget(
      wrap(
        WaitingCard(
          agent: 'agy',
          menu: WaitingMenu(
            title: adopted.title,
            subtitle: adopted.subtitle,
            detail: adopted.detail,
            detailKind: adopted.detailKind,
            kind: adopted.kind,
            items: adopted.items,
          ),
          onMenuPick: (n) => picked = n,
          onTerminal: () {},
        ),
        Brightness.light,
      ),
    );
    expect(find.text('等待批准'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^Antigravity 等待批准')), findsOneWidget);
    expect(find.text('允许运行这条命令？'), findsOneWidget);
    expect(find.text('允许运行'), findsOneWidget);
    expect(find.text('拒绝'), findsOneWidget);
    await tester.tap(find.text('允许运行'));
    expect(picked, 1);
  });

  test('解析官方 1.5.18 窄終端零縮排折行命令、Pending edit、Create file、File access 與長 diff', () {
    // 真實 46×28 窄終端：無分隔線、長選項零縮排折行、鍵盤提示被截斷。
    const narrowCommand = [
      '● Ran (git status --...) (ctrl+o to expand)',
      'Command',
      'Requesting permission for:',
      '   git status --short && echo hello',
      'Run this command?',
      '> 1. Yes, run command',
      '  2. Yes, and always allow in this',
      'conversation for commands that start with',
      "'git status'",
      '  3. Yes, and always allow for commands that',
      "start with 'git status' (Persist to",
      'settings.json)',
      '  4. No, cancel',
      '  ↑/↓ Navigate · tab Amend · ctrl+g edit/expan',
    ];
    final cmd = agyMenu(narrowCommand);
    expect(cmd, isNotNull);
    expect(cmd!.kind, MenuKind.approval);
    expect(cmd.detail, 'git status --short && echo hello');
    expect(cmd.detailKind, 'command');
    expect(cmd.items.map((i) => menuLabel(i.label, agyMenuText)).toList(), [
      '允许运行',
      "本会话始终允许（commands that start with 'git status'）",
      "永久允许（commands that start with 'git status'）",
      '拒绝',
    ]);

    // 真實 1.5.18 Pending edit 長 diff（超過 24 行）仍完整辨識為 approval + diff。
    final longEdit = [
      '● Editing 1 file (big.txt) (ctrl+o to expand)',
      'Pending edit',
      '────────────────────────────────────────────────────────────────────────────',
      '/work/project/big.txt  +35 -35',
      for (var i = 1; i <= 26; i++) '  $i  -  old line $i',
      '  … 52 more lines (f for full diff)',
      '  shift+tab to auto-approve file edits',
      'Accept this file edit?',
      '> 1. Yes, accept this change',
      '  2. No, reject this change',
      '  ↑/↓ Navigate · f full diff',
    ];
    final edit = agyMenu(longEdit);
    expect(edit, isNotNull);
    expect(edit!.kind, MenuKind.approval);
    expect(menuTitle(edit.title, agyMenuText), '允许修改这个文件？');
    expect(edit.subtitle, '/work/project/big.txt  +35 -35');
    expect(edit.detailKind, 'diff');
    expect(edit.detail, contains('old line 26'));
    expect(edit.detail, isNot(contains('shift+tab')));
    expect(edit.items.map((i) => menuLabel(i.label, agyMenuText)).toList(), ['允许修改', '拒绝修改']);

    // Create file
    const createFile = [
      'Create file',
      '──────────────────────────────────────────────',
      '/work/project/new.txt  +2',
      '  1  +  hello new file',
      '  2  +  line 2',
      'Allow creation of this file?',
      '> 1. Yes, allow creation',
      '  2. No, deny creation',
      '  ↑/↓ Navigate · f full diff',
    ];
    final create = agyMenu(createFile);
    expect(create, isNotNull);
    expect(create!.kind, MenuKind.approval);
    expect(menuTitle(create.title, agyMenuText), '允许创建这个文件？');
    expect(create.detailKind, 'diff');
    expect(create.items.map((i) => menuLabel(i.label, agyMenuText)).toList(), ['允许创建', '拒绝创建']);

    // File access（專案外檔案）
    const fileAccess = [
      'File access',
      '──────────────────────────────────────────────',
      'Read: /tmp/outside.txt',
      'Allow access to this file?',
      '> 1. Yes, allow access',
      '  2. No, deny access',
      '  ↑/↓ Navigate',
    ];
    final access = agyMenu(fileAccess);
    expect(access, isNotNull);
    expect(access!.kind, MenuKind.approval);
    expect(menuTitle(access.title, agyMenuText), '允许访问这个文件？');
    expect(access.detail, 'Read: /tmp/outside.txt');
    expect(access.items.map((i) => menuLabel(i.label, agyMenuText)).toList(), ['允许访问', '拒绝访问']);
  });

  test('解析官方 1.5.18 多選提問、Write-in 輸入框與無編號選單，且不誤判斜杠補全', () {
    const multiScreen = [
      '? Pick features?',
      'Question',
      '──────────────────────────────────────────────',
      'Question 1/1: Pick features?',
      '> 1. [ ] Fast',
      '  2. [x] Safe',
      '  3. [ ] Compact',
      '  4. Write-in...',
      '  ↑/↓ Navigate · space Toggle · enter Submit · esc Skip',
    ];
    final multi = agyMenu(multiScreen);
    expect(multi, isNotNull);
    expect(multi!.kind, MenuKind.question);
    expect(multi.multiSelect, isTrue);
    expect(multi.skippable, isTrue);
    expect(multi.items.map((i) => (i.label, i.checked, i.writeIn)).toList(), [
      ('Fast', false, false),
      ('Safe', true, false),
      ('Compact', false, false),
      ('Write-in...', null, true),
    ]);

    const writeInScreen = ['? Choose target?', 'Write-in · esc Skip', '  Your answer:', '  enter Submit · esc Back'];
    final writeIn = agyMenu(writeInScreen);
    expect(writeIn, isNotNull);
    expect(writeIn!.kind, MenuKind.question);
    expect(writeIn.textInput, isTrue);
    expect(writeIn.title, 'Choose target?');

    // 無編號資料夾信任與 /permissions 選單
    const trustScreen = [
      'Do you trust the contents of this project?',
      'Antigravity CLI requires permission to read, edit, and execute files here.',
      '',
      '> Yes, I trust this folder',
      '  No, exit',
      '',
      '  ↑/↓ Navigate · enter Confirm',
    ];
    final trust = agyMenu(trustScreen);
    expect(trust, isNotNull);
    expect(trust!.kind, MenuKind.approval);
    expect(trust.items.map((i) => menuLabel(i.label, agyMenuText)).toList(), ['信任此文件夹', '拒绝并退出']);

    // 斜杠命令自動補全下拉與首次條款頁不可被誤認為選單。
    expect(
      agyMenu([
        '/pe',
        '> /permissions  Manage tool permissions',
        '  /projects     Create and edit projects',
        '  ↑/↓ Navigate · enter Select · tab Complete',
      ]),
      isNull,
    );
    expect(
      agyMenu(['Choose your color scheme:', '  > terminal', '  dark', '[Next]', '  ↑/↓ Navigate · enter Confirm']),
      isNull,
    );
  });

  test('多選提問可直接在控制器中切換勾選、提交與送出 Write-in 回答', () async {
    final checked = <int>{};
    var cursor = 1;
    var inWriteIn = false;
    var open = true;
    String? written;
    final io = _QuestionIo(
      lines: () {
        if (!open) return const ['>'];
        if (inWriteIn) {
          return const ['? Pick features?', 'Write-in · esc Skip', '  Your answer:', '  enter Submit · esc Back'];
        }
        return [
          'Question',
          '──────────────────────────────────────────────',
          'Question 1/1: Pick features?',
          '${cursor == 1 ? '>' : ' '} 1. [${checked.contains(1) ? 'x' : ' '}] Fast',
          '${cursor == 2 ? '>' : ' '} 2. [${checked.contains(2) ? 'x' : ' '}] Safe',
          '${cursor == 3 ? '>' : ' '} 3. Write-in...',
          '  ↑/↓ Navigate · space Toggle · enter Submit · esc Skip',
        ];
      },
      onSend: (data) {
        if (inWriteIn) {
          if (data == '\r') {
            open = false;
          } else if (data == '\x1b') {
            inWriteIn = false;
          } else {
            written = data;
          }
          return;
        }
        if (data == '\x1b[B') {
          cursor = (cursor + 1).clamp(1, 3);
        } else if (data == '\x1b[A') {
          cursor = (cursor - 1).clamp(1, 3);
        } else if (data == ' ') {
          checked.contains(cursor) ? checked.remove(cursor) : checked.add(cursor);
        } else if (data == '\r') {
          if (cursor == 3) {
            inWriteIn = true;
          } else {
            open = false;
          }
        }
      },
    );
    List<MenuStep>? done;
    final controller = CliMenuController(
      io,
      readMenu: agyMenu,
      onFallback: (_, reason) => fail('$reason'),
      onDone: (path, _) => done = path,
    );
    addTearDown(controller.dispose);
    expect(controller.adopt(), isTrue);
    final openState = controller.state as MenuOpen;
    await controller.toggle(openState.menu.items[1]);
    expect((controller.state as MenuOpen).menu.items[1].checked, isTrue);
    await controller.submit();
    expect(done?.single.label, 'Safe');
    expect(controller.state, isNull);

    // 重新測試 Write-in：自動移到 Write-in... -> 按回車 -> 輸入文字 -> 回車完成。
    open = true;
    inWriteIn = false;
    cursor = 1;
    done = null;
    expect(controller.adopt(), isTrue);
    final writeInItem = (controller.state as MenuOpen).menu.items[2];
    await controller.writeIn('Custom answer', trigger: writeInItem);
    expect(written, 'Custom answer');
    expect(done?.single.label, 'Custom answer');
    expect(controller.state, isNull);
  });

  test('OAuth 帳號不帶 4 的模型標籤（Gemini Carbon）與清單 Gemini 4 Carbon 歸為同一家族，三檔強度皆可切換', () {
    const manifest = AgentModels(
      models: [
        AgentModel(id: 'Gemini 4 Neon (High)', name: 'Gemini 4 Neon (High)', resolved: 'gemini-4-neon-high'),
        AgentModel(id: 'Gemini 4 Neon (Medium)', name: 'Gemini 4 Neon (Medium)', resolved: 'gemini-4-neon-medium'),
        AgentModel(id: 'Gemini 4 Carbon (High)', name: 'Gemini 4 Carbon (High)', resolved: 'gemini-4-carbon-high'),
        AgentModel(
          id: 'Gemini 4 Carbon (Medium)',
          name: 'Gemini 4 Carbon (Medium)',
          resolved: 'gemini-4-carbon-medium',
        ),
        AgentModel(id: 'Gemini 4 Carbon (Low)', name: 'Gemini 4 Carbon (Low)', resolved: 'gemini-4-carbon-low'),
      ],
    );
    final driver = FakeDriver();
    const now = SessionNow(
      list: manifest,
      model: 'Gemini Carbon (Medium)',
      name: 'Gemini Carbon (Medium)',
      override: OptionOverride(),
      effort: 'medium',
      reconnectModel: true,
    );
    final session = agy.session!;
    final models = session.models(driver, now);
    expect(models.options.map((item) => item.label), ['Gemini 4 Neon', 'Gemini Carbon']);
    expect(models.value, 'Gemini Carbon');
    // 點選目前已選中的家族不重複重連。
    models.select('Gemini Carbon');
    expect(driver.log, isEmpty);

    final efforts = session.efforts(driver, now);
    expect(efforts.options.map((item) => (item.value, item.label)), [('low', '低'), ('medium', '中'), ('high', '高')]);
    // 切換強度時保留當前 OAuth 帳號的顯示家族前綴（Gemini Carbon (High)）。
    efforts.select('high');
    expect(driver.log, ['reconnect model=Gemini Carbon (High) effort=null']);
  });

  test('Claude Opus 5.5、Claude Sonnet 5.5、Gemini Helium、Orchestrator 等家族與強度代號正規化匹配', () {
    expect(agyFamilyKey('Gemini Carbon (Medium)'), agyFamilyKey('Gemini 4 Carbon (High)'));
    expect(agyFamilyKey('Gemini Carbon (Medium)'), agyFamilyKey('gemini-4-carbon-medium'));
    expect(agyFamilyKey('Gemini Neon (High)'), agyFamilyKey('gemini-4-neon-xhigh'));
    expect(agyFamilyKey('Gemini Hydrogen (High)'), agyFamilyKey('Gemini 4 Hydrogen (Low)'));
    expect(agyFamilyKey('Gemini Argon (Medium)'), agyFamilyKey('gemini-4-argon-low'));
    expect(agyFamilyKey('Gemini Helium (High)'), agyFamilyKey('gemini-helium-extra-low'));
    expect(agyFamilyKey('Claude Opus 5.5 (High)'), agyFamilyKey('Opus 5.5'));
    expect(agyFamilyKey('Claude Opus 5.5 (High)'), agyFamilyKey('claude-opus-5-5-high'));
    expect(agyFamilyKey('Claude Sonnet 5.5 (Medium)'), agyFamilyKey('Sonnet 5.5'));
    expect(agyFamilyKey('Claude Sonnet 5.5 (Medium)'), agyFamilyKey('claude-sonnet-5-5-medium'));
    expect(agyFamilyKey('Orchestrator (Neon)'), agyFamilyKey('gemini-pro-orchestrator-neon'));
    expect(agyFamilyKey('Orchestrator (Carbon)'), agyFamilyKey('gemini-pro-orchestrator'));
    expect(agyFamilyKey('Orchestrator (Neon)'), isNot(agyFamilyKey('Orchestrator (Carbon)')));

    expect(agyLabelEffort('Gemini Helium (Minimal)'), 'minimal');
    expect(agySlugEffort('gemini-helium-extra-low'), 'minimal');
    expect(agySlugEffort('claude-opus-5-5-high'), 'high');
    expect(agySlugEffort('gemini-4-carbon-medium'), 'medium');
    expect(agyLabelled(['--model', 'Gemini Helium (Minimal)', '--effort', 'minimal']), [
      '--model',
      'Gemini Helium (Minimal)',
    ]);

    const mixedList = AgentModels(
      models: [
        AgentModel(id: 'Claude Opus 5.5 (High)', name: 'Claude Opus 5.5 (High)', resolved: 'claude-opus-5-5-high'),
        AgentModel(
          id: 'Claude Opus 5.5 (Medium)',
          name: 'Claude Opus 5.5 (Medium)',
          resolved: 'claude-opus-5-5-medium',
        ),
        AgentModel(
          id: 'Claude Sonnet 5.5 (Medium)',
          name: 'Claude Sonnet 5.5 (Medium)',
          resolved: 'claude-sonnet-5-5-medium',
        ),
        AgentModel(id: 'Gemini Helium (High)', name: 'Gemini Helium (High)', resolved: 'gemini-helium-high'),
        AgentModel(id: 'Gemini Helium (Minimal)', name: 'Gemini Helium (Minimal)', resolved: 'gemini-helium-extra-low'),
        AgentModel(id: 'Orchestrator (Neon)', name: 'Orchestrator (Neon)', resolved: 'gemini-pro-orchestrator-neon'),
      ],
    );
    final driver = FakeDriver();
    const heliumNow = SessionNow(
      list: mixedList,
      model: 'Gemini Helium (High)',
      name: 'Gemini Helium (High)',
      override: OptionOverride(),
      effort: 'high',
      reconnectModel: true,
    );
    final heliumEfforts = agy.session!.efforts(driver, heliumNow);
    expect(heliumEfforts.options.map((item) => (item.value, item.label)), [('minimal', '极低'), ('high', '高')]);
    heliumEfforts.select('minimal');
    expect(driver.log, ['reconnect model=Gemini Helium (Minimal) effort=null']);
  });

  test('逐字稿原始代號（gemini-4-carbon-medium）與縮短名稱（Opus 5.5）仍能選中當前家族並切換強度', () {
    const list = AgentModels(
      models: [
        AgentModel(id: 'Gemini 4 Carbon (High)', name: 'Gemini 4 Carbon (High)', resolved: 'gemini-4-carbon-high'),
        AgentModel(
          id: 'Gemini 4 Carbon (Medium)',
          name: 'Gemini 4 Carbon (Medium)',
          resolved: 'gemini-4-carbon-medium',
        ),
        AgentModel(id: 'Gemini 4 Carbon (Low)', name: 'Gemini 4 Carbon (Low)', resolved: 'gemini-4-carbon-low'),
        AgentModel(id: 'Claude Opus 5.5 (High)', name: 'Claude Opus 5.5 (High)', resolved: 'claude-opus-5-5-high'),
        AgentModel(
          id: 'Claude Opus 5.5 (Medium)',
          name: 'Claude Opus 5.5 (Medium)',
          resolved: 'claude-opus-5-5-medium',
        ),
      ],
    );
    final session = agy.session!;

    final slugDriver = FakeDriver();
    const slugNow = SessionNow(
      list: list,
      model: 'gemini-4-carbon-medium',
      name: 'gemini-4-carbon-medium',
      override: OptionOverride(),
      reconnectModel: true,
    );
    final slugModels = session.models(slugDriver, slugNow);
    expect(slugModels.value, 'Gemini 4 Carbon');
    final slugEfforts = session.efforts(slugDriver, slugNow);
    expect(slugEfforts.options.map((item) => item.value), ['low', 'medium', 'high']);
    slugEfforts.select('high');
    expect(slugDriver.log, ['reconnect model=gemini-4-carbon-high effort=null']);

    final opusDriver = FakeDriver();
    const opusNow = SessionNow(
      list: list,
      model: 'Opus 5.5',
      name: 'Opus 5.5',
      override: OptionOverride(),
      effort: 'medium',
      reconnectModel: true,
    );
    final opusModels = session.models(opusDriver, opusNow);
    expect(opusModels.value, 'Claude Opus 5.5');
    final opusEfforts = session.efforts(opusDriver, opusNow);
    expect(opusEfforts.options.map((item) => item.value), ['medium', 'high']);
    opusEfforts.select('high');
    expect(opusDriver.log, ['reconnect model=Claude Opus 5.5 (High) effort=null']);
  });

  test('未收錄的新雲端模型（Gemini Future (Medium)）保底提供低／中／高強度切換，不鎖死單一檔位', () {
    const list = AgentModels(
      models: [AgentModel(id: 'Gemini 4 Neon (High)', name: 'Gemini 4 Neon (High)', resolved: 'gemini-4-neon-high')],
    );
    final driver = FakeDriver();
    const now = SessionNow(
      list: list,
      model: 'Gemini Future (Medium)',
      name: 'Gemini Future (Medium)',
      override: OptionOverride(),
      effort: 'medium',
      reconnectModel: true,
    );
    final efforts = agy.session!.efforts(driver, now);
    expect(efforts.options.map((item) => (item.value, item.label)), [('low', '低'), ('medium', '中'), ('high', '高')]);
    efforts.select('high');
    expect(driver.log, ['reconnect model=Gemini Future (High) effort=null']);
  });

  test('Switch Model 選單支援 (current · 512K)/(current · 1M) 後綴，且終端未識別模型警告轉為中文提示', () {
    final menu = agyMenu(const [
      'Switch Model',
      '',
      '  Search: ',
      '  ─────',
      '> Gemini Carbon (Medium) (current · 512K)',
      '  Claude Opus 5.5 (High)',
      '',
      '  Effort  ◂ ○ ◉ ○ ▸',
      '  low medium high',
      'Keyboard: ↑/↓ Navigate ←/→ Effort enter Select esc Go Back',
    ]);
    expect(menu, isNotNull);
    expect(menu!.items.first.label, 'Gemini Carbon (Medium)');
    expect(menu.items.first.current, isTrue);
    expect(menu.items.first.selected, isTrue);

    expect(
      agyTerminalNotice(const [
        '⚠ Model "Gemini 4 Carbon (High)" is not recognized as a known model, falling back to default.',
      ]),
      'Antigravity 未识别所选模型，已回退至默认模型',
    );
    expect(
      agyTerminalNotice(const [
        '⚠ --effort is not supported for model',
        '"Gemini Carbon (Medium)". Using settings.json model instead.',
      ]),
      'Antigravity 未识别所选模型，已回退至默认模型',
    );
  });
}

class _QuestionIo extends MenuIO {
  _QuestionIo({required List<String> Function() lines, required this.onSend}) : linesFn = lines;
  final List<String> Function() linesFn;
  final void Function(String data) onSend;
  @override
  List<String> screen() => linesFn();
  @override
  Future<bool> command(String text) async => true;
  @override
  Future<void> send(String data) async => onSend(data);
  @override
  bool applicationCursor() => false;
}
