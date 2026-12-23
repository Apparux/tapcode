// CLI 選單的控制器（state/cli_menu_controller.dart，對應 web/src/useCliMenu.ts）：照假的終端（兩層的 Codex 選單：
// 模型 → 推理強度）走一遍。方向鍵移游標、回車換到下一層或收起、Esc 退一層，每一步讀畫面確認。回到某一輪之前（/rewind）
// 照假的 Claude Code 的訊息清單與動作選單走（跟預覽用的 app/tool/preview/fake-claude.mjs 畫的一樣）。
import 'package:flutter/foundation.dart' show ChangeNotifier, Listenable;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/cli/claude_screen.dart' show rewindCursor;
import 'package:tap_code/logic/cli_menu.dart';
import 'package:tap_code/state/cli_menu_controller.dart';

class FakeCli extends MenuIO {
  FakeCli({this.opens = true});

  /// 送出命令之後會不會畫出選單（不會：控制器要改到終端）。
  final bool opens;
  final sent = <String>[];
  final commands = <String>[];

  /// 0：沒有選單；1：選模型；2：選推理強度。
  var level = 0;
  var cursor = 0;
  String? model;
  String? effort;
  var sessionOnly = false;

  static const models = ['GPT-6.1-Sol', 'GPT-6-Astra', 'GPT-5.5'];
  static const efforts = ['Low', 'Medium', 'High'];

  @override
  List<String> screen() {
    if (level == 0) return ['› ', ''];
    final items = level == 1 ? models : efforts;
    return [
      level == 1 ? '  Select Model and Effort' : '  Select Reasoning Level for $model',
      '',
      for (final (index, item) in items.indexed)
        '${index == cursor ? '› ' : '  '}${index + 1}. $item${level == 1 && index == 2 ? ' (current)' : ''}  說明',
      '',
      level == 2 ? '  enter default · s session · esc back' : '  enter select · esc back',
    ];
  }

  @override
  Future<void> send(String data) async {
    sent.add(data);
    final items = level == 1 ? models : efforts;
    if (data == '\x1b[B' && cursor < items.length - 1) cursor++;
    if (data == '\x1b[A' && cursor > 0) cursor--;
    if (data == '\x1b') {
      level = level == 2 ? 1 : 0;
      cursor = 2;
    }
    if ((data == '\r' || data == 's') && level == 1) {
      model = models[cursor];
      level = 2;
      cursor = 1;
    } else if ((data == '\r' || data == 's') && level == 2) {
      effort = efforts[cursor];
      sessionOnly = data == 's';
      level = 0;
    }
  }

  @override
  Future<bool> command(String text) async {
    commands.add(text);
    if (opens && text == '/model') {
      level = 1;
      cursor = 2;
    }
    return true;
  }

  @override
  bool applicationCursor() => false;
}

MenuItem item(CliMenu menu, String label) => menu.items.firstWhere((entry) => entry.label == label);

/// 在假時間裡等 [future] 做完：控制器照 `clock` 輪詢、逾時（讀不到選單時要等滿 4 秒），每次推進 50 ms，不用真的等。
Future<T> drive<T>(WidgetTester tester, Future<T> future) async {
  var done = false;
  T? value;
  Object? error;
  StackTrace? stack;
  future.then(
    (result) {
      value = result;
      done = true;
    },
    onError: (Object failure, StackTrace trace) {
      error = failure;
      stack = trace;
      done = true;
    },
  );
  while (!done) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  if (error case final failure?) Error.throwWithStackTrace(failure, stack!);
  return value as T;
}

/// 在假時間裡等 [future] 失敗，傳回它丟出的錯誤（做完了沒丟就是 null）。
Future<Object?> failureOf(WidgetTester tester, Future<Object?> future) async {
  try {
    await drive(tester, future);
  } catch (error) {
    return error;
  }
  return null;
}

/// 會一直輸出的終端（agy 選了之後接著工作，約每 90 ms 畫一框）：[changes] 每一框通知一次。
class StreamingCli extends FakeCli {
  final _changes = _Frames();

  @override
  Listenable get changes => _changes;

  void frame() => _changes.frame();
}

class _Frames extends ChangeNotifier {
  void frame() => notifyListeners();
}

void main() {
  testWidgets('接手的選單收起後終端一直在輸出（每 90 ms 一框）：仍在 1 秒內放掉，不被防抖一直延後', (tester) async {
    final cli = StreamingCli()
      ..level = 1
      ..cursor = 2;
    final controller = CliMenuController(cli, onFallback: (_, _) {}, onDone: (_, _) {});
    expect(controller.adopt(), isTrue);
    // 選了之後 CLI 收起面板、接著工作：畫面上已沒有選單，輸出不停。
    cli.level = 0;
    var elapsed = Duration.zero;
    while (controller.state != null && elapsed < const Duration(seconds: 3)) {
      cli.frame();
      await tester.pump(const Duration(milliseconds: 90));
      elapsed += const Duration(milliseconds: 90);
    }
    expect(controller.state, isNull, reason: '一直輸出時接手的選單也要放掉');
    expect(elapsed, lessThanOrEqualTo(const Duration(seconds: 1)));
    controller.dispose();
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('一直輸出、選單還在畫面上：照常留著，不因最長等待誤放', (tester) async {
    final cli = StreamingCli()
      ..level = 1
      ..cursor = 2;
    final controller = CliMenuController(cli, onFallback: (_, _) {}, onDone: (_, _) {});
    expect(controller.adopt(), isTrue);
    for (var i = 0; i < 30; i++) {
      cli.frame();
      await tester.pump(const Duration(milliseconds: 90));
    }
    expect(controller.state, isA<MenuOpen>());
    controller.dispose();
    await tester.pump(const Duration(seconds: 1));
  });

  test('打開選單、點兩層：游標移過去再按回車，走完回報選了哪幾層', () async {
    final cli = FakeCli();
    final done = <List<String>>[];
    final controller = CliMenuController(
      cli,
      onFallback: (_, _) => fail('不該改到終端'),
      onDone: (path, _) => done.add([for (final step in path) step.label]),
    );
    await controller.start('/model');
    final first = controller.state as MenuOpen;
    expect(first.menu.title, 'Select Model and Effort');
    expect(first.menu.items.where((entry) => entry.current).single.label, 'GPT-5.5');
    await controller.choose(item(first.menu, 'GPT-6-Astra'), false);
    final second = controller.state as MenuOpen;
    expect(second.menu.title, 'Select Reasoning Level for GPT-6-Astra');
    expect(second.session, isTrue, reason: '這一層的提示有 s session');
    await controller.choose(item(second.menu, 'High'), true);
    expect(controller.state, isNull);
    expect(done, [
      ['GPT-6-Astra', 'High'],
    ]);
    expect((cli.model, cli.effort, cli.sessionOnly), ('GPT-6-Astra', 'High', true));
    // 從第 3 項往上移一格才按回車；第二層從第 2 項往下一格，按 s 只套用本會話。
    expect(cli.sent, ['\x1b[A', '\r', '\x1b[B', 's']);
    controller.dispose();
  });

  test('在背景走完一串選單：每一層照規則挑，不打開選單', () async {
    final cli = FakeCli();
    final done = <List<String>>[];
    final controller = CliMenuController(
      cli,
      onFallback: (_, _) => fail('不該改到終端'),
      onDone: (path, _) {
        done.add([for (final step in path) step.label]);
      },
    );
    final seen = <String>[];
    controller.addListener(() => seen.add(controller.state.runtimeType.toString()));
    await controller.auto('/model', (menu) {
      if (menu.title.startsWith('Select Model')) return item(menu, 'GPT-6.1-Sol');
      return item(menu, 'Low');
    }, false);
    expect(done, [
      ['GPT-6.1-Sol', 'Low'],
    ]);
    expect(seen.contains('MenuOpen'), isFalse, reason: '背景走完不打開選單');
    expect((cli.model, cli.effort), ('GPT-6.1-Sol', 'Low'));
    controller.dispose();
  });

  test('背景挑不出來：停在那一層、寫明原因，讓你自己選', () async {
    final cli = FakeCli();
    final controller = CliMenuController(cli, onFallback: (_, _) => fail('不該改到終端'), onDone: (_, _) => fail('不該走完'));
    await controller.auto(
      '/model',
      (menu) => menu.title.startsWith('Select Model') ? item(menu, 'GPT-5.5') : null,
      false,
    );
    final state = controller.state as MenuOpen;
    expect(state.menu.title, 'Select Reasoning Level for GPT-5.5');
    expect(state.error, '没能自动选好，请在这里选择');
    expect(state.path.single.label, 'GPT-5.5');
    controller.dispose();
  });

  test('收起：一層一層按 Esc 退出 CLI 的選單', () async {
    final cli = FakeCli();
    final controller = CliMenuController(cli, onFallback: (_, _) {}, onDone: (_, _) {});
    await controller.start('/model');
    await controller.choose(item((controller.state as MenuOpen).menu, 'GPT-6-Astra'), false);
    await controller.cancel();
    expect(controller.state, isNull);
    expect(cli.level, 0);
    expect(cli.sent.where((key) => key == '\x1b').length, 2);
    controller.dispose();
  });

  test('CLI 已經開著選單：不再送命令，直接列出；接手的選單收起時不按任何鍵', () async {
    final cli = FakeCli()
      ..level = 1
      ..cursor = 2;
    final controller = CliMenuController(cli, onFallback: (_, _) {}, onDone: (_, _) {});
    expect(controller.adopt(), isTrue);
    expect(controller.state!.command, adoptedCommand);
    await controller.cancel();
    expect(cli.sent, isEmpty, reason: '接手的選單收起時不按 Esc（那等於拒絕）');
    expect(cli.level, 1);
    await controller.start('/model');
    expect(cli.commands, isEmpty, reason: '開著選單時送命令，字會被當成選單的按鍵');
    expect((controller.state as MenuOpen).menu.title, 'Select Model and Effort');
    controller.dispose();
  });

  test('等你的卡片上點接手的選單：方向鍵移到那一項、回車（不按 s），走完回報選了哪幾層', () async {
    final cli = FakeCli()
      ..level = 1
      ..cursor = 2;
    final done = <(List<String>, String)>[];
    final controller = CliMenuController(
      cli,
      onFallback: (_, _) => fail('不該改到終端'),
      onDone: (path, command) => done.add(([for (final step in path) step.label], command)),
    );
    expect(controller.adopt(), isTrue);
    // 卡片上點的是第 2 項（游標在第 3 項）：往上一格、回車；CLI 換到下一層，卡片照樣列著。
    await controller.choose(item((controller.state as MenuOpen).menu, 'GPT-6-Astra'), false);
    final next = controller.state as MenuOpen;
    expect(next.command, adoptedCommand);
    expect(next.menu.title, 'Select Reasoning Level for GPT-6-Astra');
    await controller.choose(item(next.menu, 'Low'), false);
    expect(cli.sent, ['\x1b[A', '\r', '\x1b[A', '\r']);
    expect(done.single.$1, ['GPT-6-Astra', 'Low']);
    expect(done.single.$2, adoptedCommand);
    expect(controller.state, isNull);
    controller.dispose();
  }, timeout: const Timeout(Duration(seconds: 10)));

  testWidgets('送了命令卻讀不到選單：改到終端裡操作', (tester) async {
    final cli = FakeCli(opens: false);
    final fallback = <String>[];
    final controller = CliMenuController(cli, onFallback: (command, _) => fallback.add(command), onDone: (_, _) {});
    await drive(tester, controller.start('/model'));
    expect(controller.state, isNull);
    expect(fallback, ['/model']);
    controller.dispose();
  });

  test('預覽用的假 Claude Code 畫的「Select model」讀得出來（照它畫的文字，60 欄的分隔線在上面）', () {
    final menu = parseMenu([
      'Claude Code（预览）',
      '',
      '',
      '▔' * 60,
      '   Select model',
      '   Switch between Claude models. Your pick becomes the default for new sessions.',
      '',
      ' ❯ 1. Default (recommended) ✔  Opus 5.5 · Best for everyday, complex tasks',
      '   2. Sonnet  Sonnet 5.5 · Efficient for routine tasks',
      '',
      '   ● Medium effort ←/→ to adjust',
      '',
      '   Enter to set as default · s to use this session only · Esc to cancel',
    ])!;
    expect(menu.title, 'Select model');
    expect(menu.items.map((item) => item.label), ['Default (recommended)', 'Sonnet']);
    expect(menu.sessionOnly, isTrue);
  });

  test('預覽用的假 Claude Code 在終端裡問要不要執行（「终端确认」）：讀得出標題與三項，卡片照它列按鈕', () {
    final menu = parseMenu([
      'Claude Code（预览）',
      '',
      '',
      '─' * 60,
      ' Bash command',
      '',
      r'   npm ci \',
      '     --prefer-offline',
      '   安装依赖',
      '',
      ' Do you want to proceed?',
      ' ❯ 1. Yes',
      "   2. Yes, and don't ask again for npm ci commands in /srv/web-app",
      '   3. No, and tell Claude what to do differently (esc)',
      '',
      ' Esc to cancel · Tab to amend',
    ])!;
    expect(menu.title, 'Do you want to proceed?');
    expect(menu.subtitle, '');
    expect(menu.items.map((item) => item.label), [
      'Yes',
      "Yes, and don't ask again for npm ci commands in /srv/web-app",
      'No, and tell Claude what to do differently (esc)',
    ]);
    expect(selectedItem(menu)?.number, 1);
  });

  group('回到某一輪之前（/rewind）', () {
    test('打開清單、從最新的往上找到那一輪（每按一次讀畫面確認）、回車，把動作選單交出去列出', () async {
      final cli = FakeRewind(['修复登录页', '再跑一下测试', '看看构建']);
      final controller = CliMenuController(cli, onFallback: (_, _) => fail('不該改到終端'), onDone: (_, _) {});
      final states = <String>[];
      controller.addListener(() => states.add(controller.state.runtimeType.toString()));
      await controller.rewind((prompt: '再跑一下测试', later: 0, earlier: 0), claudeRewind);
      expect(cli.commands, ['/rewind']);
      expect(cli.sent, ['\x1b[A', '\r']);
      // 先是在找（MenuOpening），找到了列出動作。
      expect(states.first, 'MenuOpening');
      final open = controller.state as MenuOpen;
      expect(open.command, rewindCommand);
      expect([for (final item in open.menu.items) item.label], FakeRewind.actions);
      expect(open.path.single.label, '再跑一下测试');
      controller.dispose();
    }, timeout: const Timeout(Duration(seconds: 10)));

    test('選了動作：走完回報（第一步是那一輪的提問）；選「Never mind」回到清單時替你關掉清單', () async {
      final cli = FakeRewind(['修复登录页', '再跑一下测试']);
      final done = <(List<String>, String)>[];
      final controller = CliMenuController(
        cli,
        onFallback: (_, _) => fail('不該改到終端'),
        onDone: (path, command) => done.add(([for (final step in path) step.label], command)),
      );
      await controller.rewind((prompt: '修复登录页', later: 0, earlier: 0), claudeRewind);
      await controller.choose(item((controller.state as MenuOpen).menu, 'Restore conversation'), false);
      expect(cli.picked, ['Restore conversation']);
      expect(done.single.$1, ['修复登录页', 'Restore conversation']);
      expect(done.single.$2, rewindCommand);
      expect(controller.state, isNull);
      expect(cli.level, 0);
      await controller.rewind((prompt: '修复登录页', later: 0, earlier: 0), claudeRewind);
      await controller.choose(item((controller.state as MenuOpen).menu, 'Never mind'), false);
      expect(cli.level, 0, reason: '回到清單之後按 Esc 關掉');
      expect(done.last.$1.last, 'Never mind');
      controller.dispose();
    }, timeout: const Timeout(Duration(seconds: 15)));

    test('一模一樣的提問：照後面、前面還有幾則跳過', () async {
      final cli = FakeRewind(['再跑一下测试', '修复登录页', '再跑一下测试']);
      final controller = CliMenuController(cli, onFallback: (_, _) => fail('不該改到終端'), onDone: (_, _) {});
      // 第一則（後面還有一則一樣的）：游標從最新的開始，跳過它往上找。
      await controller.rewind((prompt: '再跑一下测试', later: 1, earlier: 0), claudeRewind);
      expect(cli.cursor, 0);
      expect((controller.state as MenuOpen).path.single.label, '再跑一下测试');
      controller.dispose();
    }, timeout: const Timeout(Duration(seconds: 15)));

    testWidgets('清單裡認不出那一輪、讀不到清單、CLI 開著別的選單：改到終端裡選，寫明原因', (tester) async {
      final reasons = <String>[];
      final cli = FakeRewind(['修复登录页']);
      final controller = CliMenuController(cli, onFallback: (_, reason) => reasons.add(reason!), onDone: (_, _) {});
      await drive(tester, controller.rewind((prompt: '没有这一轮', later: 0, earlier: 0), claudeRewind));
      expect(controller.state, isNull);
      expect(reasons.last, '没在 /rewind 的列表里认出这一轮，已切到终端，请手动选择');
      expect(cli.level, 1, reason: '清單留著，你在終端裡自己選');
      // 清單還開著：再按一次就改到終端（不送命令）。
      await drive(tester, controller.rewind((prompt: '修复登录页', later: 0, earlier: 0), claudeRewind));
      expect(reasons.last, 'CLI 正开着别的菜单，已切到终端，请先关掉它');
      expect(cli.commands, ['/rewind']);
      controller.dispose();
      final mute = FakeRewind(['修复登录页'], lists: false);
      final second = CliMenuController(mute, onFallback: (_, reason) => reasons.add(reason!), onDone: (_, _) {});
      await drive(tester, second.rewind((prompt: '修复登录页', later: 0, earlier: 0), claudeRewind));
      expect(reasons.last, '没读到 /rewind 的列表，已切到终端，请在终端里选择');
      second.dispose();
    });

    test('收起：先退出動作選單，再關掉清單', () async {
      final cli = FakeRewind(['修复登录页', '再跑一下测试']);
      final controller = CliMenuController(cli, onFallback: (_, _) {}, onDone: (_, _) => fail('收起不算選了'));
      await controller.rewind((prompt: '再跑一下测试', later: 0, earlier: 0), claudeRewind);
      expect(cli.level, 2);
      await controller.cancel();
      expect(controller.state, isNull);
      expect(cli.level, 0);
      expect(cli.sent.where((key) => key == '\x1b').length, 2);
      controller.dispose();
    }, timeout: const Timeout(Duration(seconds: 10)));
  });

  group('替你回答終端裡的提問（Codex 的 request_user_input）', () {
    const questions = [
      ('Which color do you prefer?', ['Red', 'Blue']),
      ('Anything else?', ['No']),
    ];
    CliMenuController controller(FakeAsk cli) =>
        CliMenuController(cli, onFallback: (_, _) => fail('不該改到終端'), onDone: (_, _) => fail('不是選單'));

    test('選項照名稱選（方向鍵移過去、回車）；寫在「其他」的選 None of the above，按 Tab 寫進說明再回車', () async {
      final cli = FakeAsk(questions);
      final menus = controller(cli);
      final done = await menus.answerQuestions([(label: 'blue', note: null), (label: null, note: '要深一点\n 的颜色')]);
      expect(done, isTrue);
      expect(cli.answers, ['Blue', 'None of the above：要深一点 的颜色']);
      // 第一題從 Red 往下一格選 Blue；第二題往下一格到 None of the above，Tab 打開說明，說明是一行（換行換成空白）。
      expect(cli.sent, ['\x1b[B', '\r', '\x1b[B', '\t', '要深一点 的颜色', '\r']);
      menus.dispose();
    }, timeout: const Timeout(Duration(seconds: 15)));

    test('沒答的那一題選 None of the above、不寫說明', () async {
      final cli = FakeAsk(questions);
      final menus = controller(cli);
      expect(await menus.answerQuestions([(label: 'Red', note: null), (label: null, note: null)]), isTrue);
      expect(cli.answers, ['Red', 'None of the above']);
      expect(cli.sent, ['\r', '\x1b[B', '\r']);
      menus.dispose();
    }, timeout: const Timeout(Duration(seconds: 15)));

    testWidgets('提問裡沒有那一項、或讀不到提問：寫出原因，不按任何鍵', (tester) async {
      final cli = FakeAsk(questions);
      final menus = controller(cli);
      expect(
        await failureOf(tester, menus.answerQuestions([(label: 'Green', note: null)])),
        isA<MenuError>().having((error) => error.message, 'message', '提问里没有这一项：Green'),
      );
      expect(cli.sent, isEmpty);
      final gone = controller(FakeAsk(const []));
      expect(
        await failureOf(tester, gone.answerQuestions([(label: 'Red', note: null)])),
        isA<MenuError>().having((error) => error.message, 'message', '没读到 CLI 的提问，请到终端里回答'),
      );
      gone.dispose();
      menus.dispose();
    });
  });
}

/// 假的 Codex 提問：一題一個畫面，選項後面是「None of the above」；Tab 打開說明欄（之後打的字寫進說明），回車選好換
/// 下一題，答完畫面上沒有選單。照 web/src/useCliMenu.ts 的 answerQuestions 讀的樣子畫（倉庫裡沒有錄下真的 Codex
/// 提問畫面）；每題上面寫第幾題，換題時選單的身分（標題加選項）才會變。
class FakeAsk extends MenuIO {
  FakeAsk(this.questions);

  final List<(String, List<String>)> questions;
  final sent = <String>[];

  /// 每一題選了什麼（選「None of the above」又寫了說明的是「None of the above：說明」）。
  final answers = <String>[];
  var _index = 0;
  var _cursor = 0;
  String? _note;

  List<String> get _items => [...questions[_index].$2, 'None of the above'];

  @override
  List<String> screen() {
    if (_index >= questions.length) return ['› ', ''];
    return [
      '  Question ${_index + 1}/${questions.length}',
      '  ${questions[_index].$1}',
      '',
      for (final (at, item) in _items.indexed) '${at == _cursor ? '› ' : '  '}${at + 1}. $item',
      if (_note != null) '  Notes: $_note',
      '',
      '  enter submit answer · tab add notes · esc interrupt',
    ];
  }

  @override
  Future<void> send(String data) async {
    sent.add(data);
    if (_index >= questions.length) return;
    if (data == '\x1b[B' && _cursor < _items.length - 1) {
      _cursor++;
    } else if (data == '\x1b[A' && _cursor > 0) {
      _cursor--;
    } else if (data == '\t') {
      _note = '';
    } else if (data == '\r') {
      answers.add(_note == null ? _items[_cursor] : '${_items[_cursor]}：$_note');
      _index++;
      _cursor = 0;
      _note = null;
    } else if (_note != null) {
      _note = _note! + data;
    }
  }

  @override
  Future<bool> command(String text) async => false;

  @override
  bool applicationCursor() => false;
}

/// 假的 Claude Code /rewind（照 app/tool/preview/fake-claude.mjs 畫的）：訊息清單沒有編號、由舊到新，游標「❯」從最新的
/// 那則開始；回車後是有編號的動作選單；選了動作就回到輸入框（「Never mind」回到清單），Esc 退一層。
class FakeRewind extends MenuIO {
  FakeRewind(this.prompts, {this.lists = true});

  final List<String> prompts;

  /// 送出 /rewind 之後會不會畫出清單。
  final bool lists;
  final sent = <String>[];
  final commands = <String>[];

  /// 0：輸入框；1：訊息清單；2：動作選單。
  var level = 0;
  var cursor = 0;
  var action = 0;
  final picked = <String>[];

  static const actions = [
    'Restore code and conversation',
    'Restore conversation',
    'Restore code',
    'Summarize from here',
    'Never mind',
  ];

  @override
  List<String> screen() {
    final rule = '─' * 60;
    if (level == 0) return ['Claude Code（预览）', '', rule, '❯ ', rule, '  ⏸ manual mode on (shift+tab to cycle)'];
    if (level == 1) {
      return [
        '▔' * 60,
        '   Rewind',
        '',
        for (final (index, prompt) in prompts.indexed) ...[
          '   ${index == cursor ? '❯' : ' '} $prompt',
          '     No code changes',
          if (index == prompts.length - 1) '     (current)',
        ],
        '',
        '   Enter to continue · Esc to exit',
      ];
    }
    return [
      '▔' * 60,
      '   Rewind',
      '',
      '   Restore the code and/or conversation to the point before ${prompts[cursor]}',
      '',
      for (final (index, label) in actions.indexed) '   ${index == action ? '❯' : ' '} ${index + 1}. $label',
      '',
      '   Enter to continue · Esc to go back',
    ];
  }

  @override
  Future<void> send(String data) async {
    sent.add(data);
    if (level == 1) {
      if (data == '\x1b[A' && cursor > 0) cursor--;
      if (data == '\x1b[B' && cursor < prompts.length - 1) cursor++;
      if (data == '\x1b') level = 0;
      if (data == '\r') {
        level = 2;
        action = 0;
      }
    } else if (level == 2) {
      if (data == '\x1b[A' && action > 0) action--;
      if (data == '\x1b[B' && action < actions.length - 1) action++;
      if (data == '\x1b') level = 1;
      if (data == '\r') {
        picked.add(actions[action]);
        level = actions[action] == 'Never mind' ? 1 : 0;
      }
    }
  }

  @override
  Future<bool> command(String text) async {
    commands.add(text);
    if (lists && text == '/rewind') {
      level = 1;
      cursor = prompts.length - 1;
    }
    return true;
  }

  @override
  bool applicationCursor() => false;
}

/// Claude Code 的回退清單（適配器的 rewind）。
const RewindList claudeRewind = (command: '/rewind', cursor: rewindCursor);
