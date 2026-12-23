// Codex 的適配器。對應 web/src/cli/codex/index.ts。
import 'dart:ui' show Color;

import 'args.dart';
import 'codex_ask.dart';
import 'codex_commands.dart';
import 'codex_options.dart';
import 'codex_session.dart';
import 'codex_screen.dart' show codexCompacting, codexInput, codexLimitNotice;
import 'session.dart' show LastSettings;
import 'types.dart';

const codex = CliAdapter(
  session: CodexSession(),
  // 輸入框裡的字（web/src/cli/codex/index.ts 的 inputText）：送出的訊息還留在輸入框裡時提示（logic/unsent.dart）。
  inputText: codexInput,
  compacting: codexCompacting,
  limitNotice: codexLimitNotice,
  // 新会话頁開始時的設定與配置能設的（web/src/cli/codex/index.ts 的 options、profile）。
  options: CodexOptions(),
  profile: codexProfile,
  commands: codexCommands,
  quick: codexQuick,
  menus: codexMenus,
  context: codexContext,
  // 為降低風控，停用直連官方的用量重置入口。
  limitResets: false,
  // 強度滑桿的顏色：Codex 藍：像素 Codex 最深的那一階（白字 5.33:1）。
  pixelAccent: (Color(0xff4653ff), Color(0xff4653ff)),
  id: 'codex',
  name: 'Codex',
  notes: CliNotes(
    bell: '在 `~/.codex/config.toml` 的 `[tui]` 中设 `notifications = true` 与 `notification_method = "osc9"`。',
    review: 'Codex 用只读沙盒，不会停下来问你',
  ),
  short: 'Codex',
  titles: ['Codex', 'Codex CLI'],
  mark: CliMark(
    viewBox: '2 2 20 20',
    path: 'M9.064 3.344a4.578 4.578 0 012.285-.312c1 .115 1.891.54 2.673 1.275.01.01.024.017.037.021a.09.09 0 00.043 0 4.55 4.55 0 013.046.275l.047.022.116.057a4.581 4.581 0 012.188 2.399c.209.51.313 1.041.315 1.595a4.24 4.24 0 01-.134 1.223.123.123 0 00.03.115c.594.607.988 1.33 1.183 2.17.289 1.425-.007 2.71-.887 3.854l-.136.166a4.548 4.548 0 01-2.201 1.388.123.123 0 00-.081.076c-.191.551-.383 1.023-.74 1.494-.9 1.187-2.222 1.846-3.711 1.838-1.187-.006-2.239-.44-3.157-1.302a.107.107 0 00-.105-.024c-.388.125-.78.143-1.204.138a4.441 4.441 0 01-1.945-.466 4.544 4.544 0 01-1.61-1.335c-.152-.202-.303-.392-.414-.617a5.81 5.81 0 01-.37-.961 4.582 4.582 0 01-.014-2.298.124.124 0 00.006-.056.085.085 0 00-.027-.048 4.467 4.467 0 01-1.034-1.651 3.896 3.896 0 01-.251-1.192 5.189 5.189 0 01.141-1.6c.337-1.112.982-1.985 1.933-2.618.212-.141.413-.251.601-.33.215-.089.43-.164.646-.227a.098.098 0 00.065-.066 4.51 4.51 0 01.829-1.615 4.535 4.535 0 011.837-1.388zm3.482 10.565a.637.637 0 000 1.272h3.636a.637.637 0 100-1.272h-3.636zM8.462 9.23a.637.637 0 00-1.106.631l1.272 2.224-1.266 2.136a.636.636 0 101.095.649l1.454-2.455a.636.636 0 00.005-.64L8.462 9.23z',
    gradient: (from: [12, 3], to: [12, 21], stops: [(0, '#B1A7FF'), (0.5, '#7A9DFF'), (1, '#3941FF')]),
  ),
  mascot: 'codex',
  mascotName: '像素 Codex 图示',
  // web/src/cli/codex/options.ts 的 MODE_LABELS（權限選單上的名稱，其餘是 approval_policy 的值）。
  note: 'OpenAI 的 Codex CLI',
  modeLabels: {
    'full-access': 'Full access',
    'auto-review': 'Approve for me',
    'read-only': 'Read only',
    'on-request': 'Ask for approval',
    'never': 'Never ask',
    'untrusted': 'Untrusted',
    'on-failure': 'On failure',
  },
  // web/src/cli/codex/index.ts 的 continueArgs、resumeArgs、resumeHint。
  continueArgs: ['resume', '--last'],
  resumeArgs: _resume,
  resumeHint: 'codex resume',
  recoveryArgs: _recovery,
  // web/src/cli/codex/index.ts 的 settings。
  settingsDoc: 'config',
  settingsFiles: [('agents', '全局说明'), ('rules', '批准过的命令')],
  hooksNote: 'Tap-Code 启动 Codex 时以 -c hooks.… 加上这些 hook，只用于 Tap-Code 启动的会话，不写入 config.toml。Codex 第一次遇到新的或已更改的 hook 时会询问是否信任，信任记录由 Codex 写入它的 config.toml。',
  // web/src/cli/codex/index.ts 的 forkArgs、freshArgs、asideArgs、reviewArgs。
  forkArgs: _fork,
  freshArgs: _fresh,
  asideArgs: _aside,
  reviewArgs: _reviewArgs,
  // web/src/cli/codex/index.ts 的 automationModes。
  automationModes: [
    (value: 'auto', label: 'Ask for approval', note: '可读写工作区的文件、执行命令；访问网络或修改工作区以外的文件前停下来等你批准（在收件箱里看得到）'),
    (
      value: 'auto-review',
      label: 'Approve for me',
      note: '由 Codex 的自动审查模型决定是否批准，不在收件箱中等待你确认；审查拒绝的操作可在会话中输入 /approve 允许重试一次',
    ),
    (value: 'read-only', label: 'Read only', note: '只读工作区的文件；修改文件或访问网络前停下来等你批准'),
    (value: 'default', label: '照 CLI 的设置', note: '照这个 CLI 自己的设置'),
  ],
  // 等 hook 回了才在終端問：交給終端處理時先放手，它才會在終端顯示這個請求。
  releaseToTerminal: true,
  // 拒絕的 hook 決定只能讓它不執行那一步，停不下這一輪：沒寫理由的拒絕交回之後按 Esc。
  stopAfterDeny: true,
  // web/src/cli/codex/index.ts 的 settings.hooksTrust（等你的卡片上「信任并继续」那一張）。
  hooksTrust: (
    prompt: 'Tap-Code 通过两个 hook 把 Codex 的审批与提问显示为对话页上的卡片。Codex 遇到新的或已更改的 hook 时会先询问一次，信任后记录在 Codex 的配置文件中，之后不再询问。',
    rule: '「信任并继续」会信任此次列出的全部 hook；如需逐项查看，请在终端里选择「Review hooks」。不信任时，Codex 的审批与提问仍在终端里进行。',
  ),
  // 提問（request_user_input）：在它的終端裡替你選；不回答是在提問上按 Esc，停下這一輪。
  questions: codexAnswers,
);

List<String> _resume(String id) => ['resume', id];

/// 權限相關的旗標（順便問時拿掉，改成唯讀）；用 -c 改沙盒與審批的設定也拿掉。
const _permissionValued = {'--sandbox', '-s', '--ask-for-approval', '-a'};
const _permissionFlags = {'--full-auto', '--dangerously-bypass-approvals-and-sandbox', '--yolo', '--approve-for-me'};
final _permissionConfig = RegExp(r'^(sandbox_mode|approval_policy|sandbox_workspace_write)\b');

/// 唯讀：唯讀沙盒、不問。
const _reviewArgs = ['--sandbox', 'read-only', '--ask-for-approval', 'never'];

/// 選項要放在 resume、fork 子命令前面。
List<String> _before(List<String> args, String name) {
  final at = args.lastIndexOf(name);
  return at >= 0 ? args.sublist(0, at) : [...args];
}

/// fork 子命令另寫一份新的紀錄。
List<String> _fork(List<String> recovery, String conversation) => [
  ..._before(recovery, 'resume'),
  'fork',
  conversation,
];

List<String> _fresh(List<String> recovery) => _before(recovery, 'resume');

/// 順便問：唯讀沙盒、不問；唯讀的參數放在 fork 子命令後面。
List<String> _aside(List<String> fork) {
  final args = stripArgs(fork, _permissionValued, _permissionFlags, _permissionConfig);
  final at = args.lastIndexOf('fork');
  return [...args.sublist(0, at + 1), ..._reviewArgs, ...args.sublist(at + 1)];
}

/// 這些旗標後面跟著一個值。
const _valued = {'--model', '-m', '-c', '--config'};

bool _has(String? value) => value != null && value.isNotEmpty;

/// 結束後的恢復（web/src/cli/codex/index.ts 的 recoveryArgs）：選項放在 resume 子命令前面（分叉出來的會話是 fork 子命令），
/// 模型與推理強度換成最後用的，接著那段對話（沒有對上的就 --last）。
List<String> _recovery(List<String> args, String? conversation, LastSettings last) {
  final at = args.indexWhere((arg) => arg == 'resume' || arg == 'fork');
  final before = at >= 0 ? args.sublist(0, at) : args;
  final kept = keptArgs(
    before,
    _valued,
    (flag, value) =>
        ((flag == '--model' || flag == '-m') && _has(last.model)) ||
        ((flag == '-c' || flag == '--config') &&
            _has(last.effort) &&
            (value?.startsWith('model_reasoning_effort') ?? false)),
  );
  return [
    ...kept,
    if (_has(last.model)) ...['-m', last.model!],
    if (_has(last.effort)) ...['-c', 'model_reasoning_effort="${last.effort}"'],
    'resume',
    _has(conversation) ? conversation! : '--last',
  ];
}
