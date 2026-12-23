// Claude Code 的適配器。對應 web/src/cli/claude/index.ts。
import 'dart:ui' show Color;

import 'args.dart';
import 'claude_commands.dart';
import 'claude_options.dart';
import 'claude_screen.dart';
import 'claude_session.dart';
import 'session.dart' show LastSettings;
import 'types.dart';

const claude = CliAdapter(
  session: ClaudeSession(),
  compacting: claudeCompacting,
  limitNotice: claudeLimitNotice,
  // 新会话頁開始時的設定與配置能設的（web/src/cli/claude/index.ts 的 options、profile）。
  options: ClaudeOptions(),
  profile: claudeProfile,
  // 上傳的檔案用 @路徑直接帶進對話。
  fileRef: _atPath,
  reportsSpeed: true,
  commands: claudeCommands,
  quick: claudeQuick,
  menus: claudeMenus,
  context: claudeContext,
  notes: CliNotes(
    limits: 'Opus、Fable 的单独额度用完时才显示。',
    bell: '运行 `/config`，把通知方式设为 `iterm2_with_bell`（带消息文字）或 `terminal_bell`。',
    review: 'Claude Code 不能改文件，看改动的 git 命令直接放行',
  ),
  // 強度滑桿的顏色：Claude Code 是 CC 橘（小螃蟹的顏色）；確認鍵用深一點的（白字 4.52:1）。
  pixelAccent: (Color(0xffd97757), Color(0xffba5b3c)),
  id: 'claude',
  name: 'Claude Code',
  short: 'Claude',
  titles: ['Claude Code', 'Claude'],
  mark: CliMark(
    viewBox: '0 0 24 24',
    path: 'M20.998 10.949H24v3.102h-3v3.028h-1.487V20H18v-2.921h-1.487V20H15v-2.921H9V20H7.488v-2.921H6V20H4.487v-2.921H3V14.05H0V10.95h3V5h17.998v5.949zM6 10.949h1.488V8.102H6v2.847zm10.51 0H18V8.102h-1.49v2.847z',
    fill: '#D97757',
    evenOdd: true,
  ),
  mascot: 'crab',
  mascotName: '像素小螃蟹',
  // web/src/cli/claude/options.ts 的 MODE_LABELS、modeShort。
  note: 'Anthropic 的 Claude Code',
  modeLabels: {
    'default': 'Manual',
    'acceptEdits': 'Accept edits',
    'plan': 'Plan mode',
    'bypassPermissions': 'Bypass permissions',
    'auto': 'Auto mode',
    'dontAsk': "Don't ask",
  },
  modeShort: {'bypassPermissions': 'Bypass'},
  // web/src/cli/claude/index.ts 的 continueArgs、resumeArgs、resumeHint。
  continueArgs: ['--continue'],
  resumeArgs: _resume,
  resumeHint: 'claude --resume',
  recoveryArgs: _recovery,
  // web/src/cli/claude/index.ts 的 settings 與 profile.shadowsEnv。
  settingsDoc: 'settings',
  settingsFiles: [('memory', '全局说明')],
  hooksNote: 'Tap-Code 启动 Claude Code 时以 --settings 加上这些 hook，只用于 Tap-Code 启动的会话，不写入 settings.json；你自己的设置照常生效。',
  shadowsEnv: 'settings.json',
  // web/src/cli/claude/index.ts 的 forkArgs、freshArgs、asideArgs、reviewArgs。
  forkArgs: _fork,
  freshArgs: _fresh,
  asideArgs: _aside,
  reviewArgs: _reviewArgs,
  // web/src/cli/claude/index.ts 的 automationModes。
  automationModes: [
    (value: 'auto', label: '自动', note: '安全的操作自动执行，有风险的会停下来等你批准（在收件箱里看得到）'),
    (value: 'acceptEdits', label: '自动改文件', note: '直接改文件，执行命令前先等你批准'),
    (value: 'default', label: '照 CLI 的设置', note: '照这个 CLI 自己的设置'),
  ],
  // 提問前的說明由 MessageDisplay hook 交來（web/src/cli/claude/index.ts 的 displayHook）。
  displayHook: true,
  // 輸入框裡的字與 /rewind 的訊息清單（web/src/cli/claude/index.ts 的 inputText、rewind）：找到那則提問、選了動作之後是
  // 哪一種結果（官方文件的選項名稱）。
  inputText: promptInput,
  rewind: CliRewind(
    command: '/rewind',
    cursor: rewindCursor,
    outcome: _rewindOutcome,
    note: '恢复代码仅还原 Claude 通过编辑工具修改的文件，通过命令或手动修改的文件不会还原。',
  ),
);

/// /rewind 動作選單上的選項（官方文件的名稱）是哪一種結果。
const _rewindOutcomes = {
  'restore code and conversation': RewindOutcome.both,
  'restore conversation': RewindOutcome.conversation,
  'restore code': RewindOutcome.code,
  'summarize from here': RewindOutcome.summarizeFrom,
  'summarize up to here': RewindOutcome.summarizeTo,
  'never mind': RewindOutcome.cancel,
};

RewindOutcome? _rewindOutcome(String label) => _rewindOutcomes[label.trim().toLowerCase()];

String _atPath(String path) => '@$path';

List<String> _resume(String id) => ['--resume', id];

/// 權限相關的旗標（順便問時拿掉，改成唯讀）。
const _permissionValued = {
  '--permission-mode',
  '--allowedTools',
  '--allowed-tools',
  '--disallowedTools',
  '--disallowed-tools',
};
const _permissionFlags = {'--dangerously-skip-permissions', '--allow-dangerously-skip-permissions'};

/// 唯讀：不給改檔案的工具，讀檔、搜尋與看改動的 git 命令直接放行。
const _reviewArgs = [
  '--disallowedTools',
  'Edit,MultiEdit,Write,NotebookEdit',
  '--allowedTools',
  'Read,Grep,Glob,Bash(git diff:*),Bash(git status:*),Bash(git log:*),Bash(git show:*)',
];

/// --fork-session 另寫一份新的紀錄；先給新對話一個 ID，馬上就對得上。
List<String> _fork(List<String> recovery, String conversation) => [
  ...recovery,
  '--fork-session',
  '--session-id',
  randomUuid(),
];

/// 派給新會話：拿掉開頭接著原本對話的那一段。
List<String> _fresh(List<String> recovery) {
  final skip = recovery.isEmpty
      ? 0
      : recovery[0] == '--resume'
      ? 2
      : recovery[0] == '--continue'
      ? 1
      : 0;
  return recovery.skip(skip).toList();
}

/// 順便問：一般的審批模式、不給改檔案的工具（讀檔、搜尋、看 git 直接放行，其他的要問你）。
List<String> _aside(List<String> fork) => [
  ...stripArgs(fork, _permissionValued, _permissionFlags),
  '--permission-mode',
  'default',
  ..._reviewArgs,
];

/// 這些旗標後面跟著一個值（Claude Code 的 -c 是 --continue，不帶值）。
const _valued = {'--session-id', '--resume', '-r', '--settings', '--model', '--permission-mode', '--effort'};

/// --effort 收的值（不支援的等級 CLI 自己退到比它低的那一級）。
const _effortArgs = {'low', 'medium', 'high', 'xhigh', 'max', 'ultracode'};

bool _has(String? value) => value != null && value.isNotEmpty;

/// 結束後的恢復（web/src/cli/claude/index.ts 的 recoveryArgs）：接著那段對話（沒有對上的就 --continue），原本的參數
/// 照樣帶上；模型、審批模式、強度換成最後用的（強度用 --effort，只管這次會話）；分叉出來的會話恢復時接著它自己那段
/// 對話，不再分叉一次；後端加的 statusLine 設定不帶（後端會再加）。
List<String> _recovery(List<String> args, String? conversation, LastSettings last) {
  final effort = _has(last.effort) && _effortArgs.contains(last.effort) ? last.effort : null;
  final kept = keptArgs(
    args,
    _valued,
    (flag, value) =>
        flag == '--session-id' ||
        flag == '--resume' ||
        flag == '-r' ||
        flag == '--continue' ||
        flag == '-c' ||
        flag == '--fork-session' ||
        (flag == '--settings' && (value?.contains('"statusLine"') ?? false)) ||
        (flag == '--model' && _has(last.model)) ||
        (flag == '--permission-mode' && _has(last.mode)) ||
        (flag == '--effort' && effort != null),
  );
  // 「全部不问」要原本就用 --dangerously-skip-permissions 啟動才帶（不然啟動時還要再確認一次）。
  final dangerous = kept.contains('--dangerously-skip-permissions');
  final mode = _has(last.mode) && last.mode != 'default' && (last.mode != 'bypassPermissions' || dangerous)
      ? last.mode
      : null;
  return [
    ...(_has(conversation) ? ['--resume', conversation!] : ['--continue']),
    ...kept,
    if (_has(last.model)) ...['--model', last.model!],
    if (mode != null) ...['--permission-mode', mode],
    if (effort != null) ...['--effort', effort],
  ];
}
