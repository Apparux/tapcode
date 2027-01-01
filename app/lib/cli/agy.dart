// Google Antigravity 的官方 agy CLI 適配；使用原生會話旗標，沿用執行內核的紀錄解析。
import 'dart:convert';
import 'dart:ui' show Color;

import 'agy_commands.dart';
import 'agy_options.dart';
import 'agy_screen.dart' show agyCompacting, agyLimitNotice;
import 'agy_session.dart';
import 'args.dart';
import 'session.dart' show LastSettings;
import 'types.dart';

const agy = CliAdapter(
  id: 'agy',
  compacting: agyCompacting,
  limitNotice: agyLimitNotice,
  name: 'Antigravity',
  short: 'Antigravity',
  note: 'Google 的 Antigravity CLI',
  titles: ['Antigravity', 'Antigravity CLI', 'agy'],
  mark: CliMark.image('assets/brands/antigravity.png'),
  mascot: 'antigravity',
  mascotName: 'Antigravity 像素蜜蜂',
  mainPetScale: 1.5,
  pixelAccent: (Color(0xffe9c349), Color(0xffad5030)),
  session: AgySession(),
  options: AgyOptions(),
  profile: agyProfile,
  commands: agyCommands,
  menus: [CliMenuCommand(command: '/model', chip: MenuChip.model)],
  quick: agyQuick,
  context: agyContext,
  modeLabels: agyModeLabels,
  modeShort: agyModeShort,
  screenApprovals: true,
  turnTasks: true,
  continueArgs: ['--continue'],
  resumeArgs: _resume,
  resumeHint: 'agy --conversation',
  recoveryArgs: _recovery,
  freshArgs: _fresh,
  supportsFork: false,
  isResumeArg: _isResumeArg,
  notes: CliNotes(
    bell: '在 agy 的 `/config` 中启用通知，或在 settings.json 设置 `notifications: true`。',
    limits: '订阅额度来自 Antigravity 的状态列；Gemini 与 Claude and GPT 分别计算。状态栏默认显示 Gemini 额度。百分比表示已用比例，不代表 API 花费。',
    contextLimit: '达到此上限时，Antigravity 会自动压缩对话。',
  ),
  hooksNote: 'Tap-Code 启动 Antigravity 时，通过仅用于当前会话的 --settings 加上状态列脚本，读取对话标识、模型、上下文与工作状态，不写入全局设置；工具审批与提问直接在对话页操作。',
);

List<String> _resume(String id) => ['--conversation', id];

const _valued = {
  '--conversation',
  '-r',
  '--resume',
  '--settings',
  '--model',
  '--effort',
  '--mode',
  '--agent',
  '--add-dir',
  '--project',
  '--log-file',
  '-i',
  '--prompt-interactive',
  '-p',
  '--print',
  '--prompt',
  '--output-format',
  '--input-format',
  '--json-schema',
  '--print-timeout',
  '--gemini_dir',
  '--app_data_dir',
};
const _conversationFlags = {'-c', '--continue', '--conversation', '-r', '--resume', '-i', '--prompt-interactive'};

List<String> _fresh(List<String> args) =>
    keptArgs(_withoutTapStatusline(args), _valued, (flag, _) => _conversationFlags.contains(flag));

/// 恢復這段對話的參數（跟後端 `server/src/harness/agy/cli.rs` 的 `resume_args`、`labelled` 同一套規則）：
/// - 舊的啟動參數（含強度的標籤再加 --effort）被 agy 拒絕過，狀態列寫的是共用設定檔的模型：照原本要的模型。
/// - 標籤已含強度時不再另帶 --effort（agy 會拒絕整個 --model）；沒有模型清單可對照，不換標籤、不猜強度。
List<String> _recovery(List<String> args, String? conversation, LastSettings last) {
  final trusted = !_rejectedPair(args);
  return agyLabelled(
    _recoveryArgs(
      args,
      conversation,
      LastSettings(model: trusted ? last.model : null, mode: last.mode, effort: trusted ? last.effort : null),
    ),
  );
}

final _effortTail = RegExp(r'\s*\((?:minimal|low|medium|high|xhigh|max)\)$', caseSensitive: false);

/// 啟動參數裡最後一個 `--model` 的非空值（`--` 之前）。
String? agyModelOfArgs(List<String> args) {
  final value = _modelOf(args)?.trim();
  return value != null && value.isNotEmpty ? value : null;
}

/// 啟動參數裡最後一個 `--effort` 的非空值（`--` 之前）。
String? agyEffortOfArgs(List<String> args) {
  String? effort;
  for (var index = 0; index < args.length && args[index] != '--'; index++) {
    final arg = args[index];
    if (arg.startsWith('--effort=')) {
      effort = arg.substring('--effort='.length);
    } else if (arg == '--effort' && index + 1 < args.length) {
      effort = args[index + 1];
    }
    if (_valued.contains(arg)) index++;
  }
  final trimmed = effort?.trim().toLowerCase();
  return trimmed != null && trimmed.isNotEmpty ? trimmed : null;
}

/// 參數裡最後一個 --model 的值（`--` 之前）。
String? _modelOf(List<String> args) {
  String? model;
  for (var index = 0; index < args.length && args[index] != '--'; index++) {
    final arg = args[index];
    if (arg.startsWith('--model=')) {
      model = arg.substring('--model='.length);
    } else if (arg == '--model' && index + 1 < args.length) {
      model = args[index + 1];
    }
    if (_valued.contains(arg)) index++;
  }
  return model;
}

bool _hasEffort(List<String> args) {
  for (var index = 0; index < args.length && args[index] != '--'; index++) {
    final arg = args[index];
    if (arg == '--effort' || arg.startsWith('--effort=')) return true;
    if (_valued.contains(arg)) index++;
  }
  return false;
}

/// 含強度的標籤再加 --effort：agy 會拒絕這個 --model。
bool _rejectedPair(List<String> args) {
  final model = _modelOf(args);
  return model != null && _effortTail.hasMatch(model.trim()) && _hasEffort(args);
}

/// 標籤已含強度時拿掉 --effort（`--` 之後的提示不動）；其他照原樣。
List<String> agyLabelled(List<String> args) {
  final model = _modelOf(args);
  if (model == null || !_effortTail.hasMatch(model.trim())) return args;
  final out = <String>[];
  var after = false;
  for (var index = 0; index < args.length; index++) {
    final arg = args[index];
    if (!after && arg == '--') after = true;
    if (!after && (arg == '--effort' || arg.startsWith('--effort='))) {
      if (arg == '--effort') index++;
      continue;
    }
    out.add(arg);
    if (!after && _valued.contains(arg) && index + 1 < args.length) out.add(args[++index]);
  }
  return out;
}

List<String> _recoveryArgs(List<String> args, String? conversation, LastSettings last) => [
  ...keptArgs(
    _withoutTapStatusline(args),
    _valued,
    (flag, _) =>
        _conversationFlags.contains(flag) ||
        (flag == '--model' && last.model != null) ||
        (flag == '--mode' && last.mode != null) ||
        (flag == '--effort' && last.effort != null),
  ),
  if (last.model != null && last.model!.isNotEmpty) ...['--model', last.model!],
  if (last.mode == 'manual' || last.mode == '')
    '--mode='
  else if (last.mode != null && last.mode != 'default') ...[
    '--mode',
    last.mode!,
  ],
  if (last.effort != null && last.effort!.isNotEmpty) ...['--effort', last.effort!],
  if (conversation != null && conversation.isNotEmpty) ...['--conversation', conversation] else '--continue',
];

bool _isResumeArg(String arg) =>
    arg == '--conversation' ||
    arg.startsWith('--conversation=') ||
    arg == '--resume' ||
    arg.startsWith('--resume=') ||
    arg == '-r' ||
    arg == '-c' ||
    arg == '--continue';

// 恢復時只移除本產品掛上的狀態列，保留使用者其餘會話設定與設定檔路徑。
List<String> _withoutTapStatusline(List<String> args) {
  final next = <String>[];
  final hook = RegExp(r'(?:^|[\s/])tap-code(?:-server)?(?:[\s\x22\x27]|$)');
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    final inline = arg.startsWith('--settings=');
    if (!inline && arg != '--settings') {
      next.add(arg);
      continue;
    }
    final value = inline ? arg.substring('--settings='.length) : (i + 1 < args.length ? args[++i] : null);
    if (value == null) {
      next.add(arg);
      continue;
    }
    String? cleaned = value;
    try {
      final settings = jsonDecode(value);
      if (settings is Map && settings['statusLine'] is Map) {
        final command = settings['statusLine']['command'];
        if (command is String &&
            hook.hasMatch(command) &&
            command.contains('statusline') &&
            command.contains('--agent agy')) {
          settings.remove('statusLine');
          cleaned = settings.isEmpty ? null : jsonEncode(settings);
        }
      }
    } on FormatException {
      /* 檔案路徑與未知設定原樣交給 CLI。 */
    }
    if (cleaned != null) {
      if (inline) {
        next.add('--settings=$cleaned');
      } else {
        next.addAll(['--settings', cleaned]);
      }
    }
  }
  return next;
}
