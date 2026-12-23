// 會話裡的設定（cli/claude_session.dart、cli/codex_session.dart，對應 web/src/cli/claude/index.ts 與
// codex/index.ts 的 `session`）：選了之後叫 Tap-Code 做什麼。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/cli/claude.dart';
import 'package:tap_code/cli/codex.dart';
import 'package:tap_code/cli/session.dart';
import 'package:tap_code/logic/cli_menu.dart';

class FakeDriver implements SessionDriver {
  final log = <String>[];
  var lines = <String>[];
  var picks = <MenuItem? Function(CliMenu)>[];
  OptionOverride overrides = const OptionOverride();

  /// 按 Shift+Tab 時提示列換成下一個（模擬 Claude Code 的輪換）。
  List<String> cycle = const [];

  @override
  void run(String command) => log.add('run $command');
  @override
  Future<bool> send(String command) async {
    log.add('send $command');
    return true;
  }

  @override
  void drive(String command, MenuItem? Function(CliMenu menu) pick, bool sessionOnly) {
    log.add('drive $command session=$sessionOnly');
    picks.add(pick);
  }

  @override
  void filterMenu(String command, String query, MenuItem? Function(CliMenu menu) pick) {
    log.add('filter $command $query');
    picks.add(pick);
  }

  @override
  void menu(String command) => log.add('menu $command');
  @override
  Future<void> keys(String data) async {
    log.add('keys ${data == '\x1b[Z' ? 'shift+tab' : data}');
    if (cycle.isNotEmpty) {
      final at = cycle.indexOf(lines.last);
      lines = [lines.first, cycle[(at + 1) % cycle.length]];
    }
  }

  @override
  List<String> screen() => lines;
  @override
  bool get sessionOnly => true;
  @override
  void remember(OptionOverride patch, {bool clearModeText = false}) =>
      overrides = overrides.merge(patch, clearModeText: clearModeText);
  @override
  void notice(String text) => log.add('notice $text');
  @override
  void flash(String text) => log.add('flash $text');
  @override
  void settle() {}
  @override
  Future<void> reconnectWith({String? model, String? effort}) async => log.add('reconnect model=$model effort=$effort');
}

SessionNow now({String model = 'Opus 5.5', String? effort, bool fast = false, AgentModels? list}) => SessionNow(
  list: list,
  model: model,
  name: model.split(' · ').first,
  override: const OptionOverride(),
  effort: effort,
  fast: fast,
);

CliMenu menu(String text) => parseMenu(text.split('\n'))!;

void main() {
  group('Claude Code', () {
    final session = claude.session!;

    test('審批模式：照提示列一下一下按 Shift+Tab，換到了就停', () async {
      final driver = FakeDriver()
        ..lines = ['> ', '⏵⏵ accept edits on (shift+tab to cycle)']
        ..cycle = [
          '⏵⏵ accept edits on (shift+tab to cycle)',
          '⏸ plan mode on (shift+tab to cycle)',
          '⏵⏵ auto mode on (shift+tab to cycle)',
          '⏸ manual mode on (shift+tab to cycle)',
        ];
      await session.setMode(driver, 'auto');
      expect(driver.log, ['keys shift+tab', 'keys shift+tab']);
      expect(driver.overrides.mode, 'auto');
    });

    test('讀不到提示列（正開著別的畫面）：不按，請你到終端裡切換', () async {
      final driver = FakeDriver()..lines = ['Do you want to proceed?', '❯ 1. Yes'];
      await session.setMode(driver, 'plan');
      expect(driver.log, ['notice 现在读不到 Claude Code 的提示列，请到终端里按 Shift+Tab 切换']);
    });

    test('模型、強度、速度送它自己的命令', () {
      final driver = FakeDriver();
      final models = session.models(driver, now());
      expect(models.value, 'opus', reason: '照名稱認出現在用的別名');
      models.select('sonnet');
      models.fast!.change(true);
      session.efforts(driver, now(effort: 'high')).select('max');
      expect(driver.log, ['run /model sonnet', 'run /fast on', 'run /effort max']);
      expect(models.other, '/model');
      expect(session.efforts(driver, now(effort: 'high')).reset, 'auto');
    });
  });

  group('Codex', () {
    final session = codex.session!;
    const list = AgentModels(
      models: [
        AgentModel(
          id: 'gpt-6.1-sol',
          name: 'GPT-6.1-Sol',
          efforts: [(id: 'low', description: null), (id: 'high', description: null)],
          defaultEffort: 'low',
        ),
        AgentModel(
          id: 'gpt-5.5',
          name: 'GPT-5.5',
          efforts: [(id: 'medium', description: null)],
          defaultEffort: 'medium',
        ),
      ],
    );

    test('換模型：在背景走一次 /model，推理強度照舊（新模型不支援時用它的預設）', () {
      final driver = FakeDriver();
      final models = session.models(driver, now(model: 'GPT-5.5', effort: 'medium', list: list));
      expect(models.value, 'gpt-5.5');
      expect(models.sessionOnly, isTrue);
      models.select('gpt-6.1-sol');
      expect(driver.log, ['drive /model session=true']);
      // 第一層選模型，第二層選推理強度：medium 新模型沒有，用它的預設 low。
      final pick = driver.picks.single;
      expect(
        pick(
          menu('  Select Model and Effort\n› 1. GPT-5.5 (current)  a\n  2. GPT-6.1-Sol  b\n  enter select · esc back'),
        )?.label,
        'GPT-6.1-Sol',
      );
      expect(
        pick(
          menu(
            '  Select Reasoning Level for GPT-6.1-Sol\n› 1. Low (default)  a\n  2. High  b\n  enter select · esc back',
          ),
        )?.label,
        'Low',
      );
    });

    test('讀不到模型清單：仍打開選單保留快速模式開關與原生 /model 入口', () {
      final models = session.models(FakeDriver(), now(model: 'GPT-5.5'));
      expect(models.fallback, isNull);
      expect(models.options, isEmpty);
      expect(models.fast, isNotNull);
      expect(models.sessionOnly, isTrue);
      expect(models.other, '/model');
      expect(models.note, isNotNull);
    });

    test('走完選單之後記下新的設定，提示寫中文名稱', () {
      final model = session.menuDone('/model', const [
        MenuStep(title: 'Select Model and Effort', label: 'GPT-6.1-Sol'),
        MenuStep(title: 'Select Reasoning Level for GPT-6.1-Sol', label: 'High'),
      ])!;
      expect((model.override?.model, model.override?.effort), ('GPT-6.1-Sol', 'high'));
      expect(model.picked, ['GPT-6.1-Sol', 'High']);
      final permissions = session.menuDone('/permissions', const [
        MenuStep(title: 'Update Model Permissions', label: 'Full Access'),
        MenuStep(title: 'Enable full access?', label: 'Yes, continue anyway'),
      ])!;
      expect(permissions.override?.mode, 'full-access');
      expect(permissions.picked, [codex.modeLabel('full-access')]);
    });

    test('權限：在背景走一次 /permissions，不選「只用于这个会话」', () async {
      final driver = FakeDriver();
      await session.setMode(driver, 'read-only');
      expect(driver.log, ['drive /permissions session=false']);
      expect(session.modes(const [], null).compact, isTrue);
    });
  });
}
