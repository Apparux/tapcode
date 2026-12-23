// Claude Code 的選項：模型別名、思考強度、審批模式的名稱與說明（輸入卡上的選單、新会话頁、配置共用）。
// 對應 web/src/cli/claude/options.ts（逐行搬），會話裡的審批模式與思考強度選單照 web/src/cli/claude/index.ts 的
// CYCLE、BYPASS_WARNING、modelAlias 與 `session.modes`、`session.efforts`；新会话頁開始時的設定照 index.ts 的
// modeName、startNote、entry 與 `options`，配置能設的照 `profile`。審批模式的名稱（MODE_LABELS、modeShort）在適配器
// claude.dart 的 modeLabels、modeShort。
import '../api/models.dart';
import '../logic/option_slider.dart' show OptionItem;
import '../logic/transcript.dart' show effortLabels;
import 'claude.dart';
import 'options.dart';

/// Claude Code 的模型別名；說明照它文件裡的描述。網頁端的 `MODELS`。
const claudeModelAliases = [
  OptionItem(value: 'opus', label: 'Opus', description: '最新的 Opus，适合复杂推理'),
  OptionItem(value: 'sonnet', label: 'Sonnet', description: '最新的 Sonnet，适合日常编码'),
  OptionItem(value: 'haiku', label: 'Haiku', description: '快速、省用量，适合简单任务'),
  OptionItem(value: 'fable', label: 'Fable', description: '适合最难、耗时最长的任务'),
  OptionItem(value: 'opusplan', label: 'Opus 规划 + Sonnet 执行', description: '计划模式用 Opus，执行时换 Sonnet'),
  OptionItem(value: 'default', label: '默认模型', description: '清除指定，回到账号的默认模型'),
];

/// 網頁端的 `EFFORTS`。
const claudeEfforts = ['auto', 'low', 'medium', 'high', 'xhigh', 'max'];

/// 網頁端的 `EFFORT_NOTES`。
const claudeEffortNotes = <String, String>{
  'auto': '清除保存的强度，用这个模型的默认值',
  'low': '快速往返、逐条看结果：构思、初稿、改名',
  'medium': 'Opus、Sonnet、Haiku 5.5 的默认',
  'high': '需要验证、可能有边界情况的工作',
  'xhigh': '推理更深，用量更多',
  'max': '难题放手让它想到底；容易想过头',
};

/// Claude Code 各審批模式做什麼。網頁端的 `MODE_NOTES`。
const claudeModeNotes = <String, String>{
  'default': '改文件、执行命令前先问你',
  'acceptEdits': '直接改文件，其他操作仍会先问',
  'plan': '只读分析、写出计划，不改文件',
  'auto': '安全的操作自动执行，有风险的会拦下',
  'dontAsk': '没预先允许的操作一律拒绝，不再询问',
  'bypassPermissions': '所有操作都不询问，只在隔离环境使用',
};

/// 開始時能選的 Claude Code 審批模式（啟動參數 --permission-mode），照它 Shift+Tab 的順序。
/// - default：不帶參數，照 Claude Code 自己的設定（settings 的 defaultMode；沒設時 2.1.283 起是 Auto mode，
///   模型不支援時是 Manual）。
/// - manual：明確帶 --permission-mode default（每次先問你）。
/// 不放「全部不问」：要在啟動畫面再確認一次，而且只該在隔離環境用，照舊到會話裡切。網頁端的 `CLAUDE_START_MODES`。
const claudeStartModes = ['default', 'manual', 'acceptEdits', 'plan', 'auto'];

/// 開始時帶的 --permission-mode 值（manual 就是 default，舊版也認得）。
String claudeModeArg(String mode) => mode == 'manual' ? 'default' : mode;

/// 新会话頁審批模式的名稱：「默认」是照 Claude Code 的設定，其餘照它自己的英文名稱。網頁端 index.ts 的 `modeName`。
String claudeModeName(String mode, {bool short = false}) =>
    mode == 'default' ? '默认' : claude.modeLabel(claudeModeArg(mode), short: short);

/// 開始時才有的說明（其餘照會話裡的模式說明）。網頁端 index.ts 的 `startNote`。
String? _startNote(String mode) => mode == 'default'
    ? '照 Claude Code 的设置；没设置时新版是 Auto mode'
    : mode == 'auto'
    ? '${claudeModeNotes['auto']}；模型不支持时改用 Manual'
    : null;

/// 清單裡的那一項：照別名，或照它對應的完整名稱（settings.json 也可能存完整名稱）。網頁端 index.ts 的 `entry`
/// （`model ?` 判斷：空字串也算沒有）。
AgentModel? _entry(AgentModels? list, String? model) {
  if (model == null || model.isEmpty) return null;
  final models = list?.models ?? const <AgentModel>[];
  return models.where((item) => item.id == model).firstOrNull ??
      models.where((item) => item.resolved == model).firstOrNull;
}

/// Claude Code 新会话頁開始時的設定（審批模式、模型、思考強度、速度都用啟動參數帶上）。網頁端 index.ts 的 `options`。
class ClaudeOptions extends CliOptions {
  const ClaudeOptions();

  @override
  List<OptionItem> startModes([String? preset]) {
    final presetText = preset != null && preset.isNotEmpty ? '照配置：${claudeModeName(preset)}' : null;
    return [
      for (final value in claudeStartModes)
        OptionItem(
          value: value,
          label: claudeModeName(value),
          description: value == 'default' && presetText != null
              ? presetText
              : (_startNote(value) ?? claudeModeNotes[claudeModeArg(value)]),
        ),
    ];
  }

  @override
  String modeName(String mode, {bool short = false}) => claudeModeName(mode, short: short);

  @override
  List<OptionItem> models(AgentModels? list) => claudeModels(list);

  /// 新會話不帶 --model 時，Claude Code 用 settings.json 存的模型（`/model` 選了就存成以後的預設）：寫成「照 Claude
  /// Code 的设置：Opus 5.5」。沒設定時傳回 null（用它清單裡「默认模型」的說明）。
  @override
  String? configured(AgentModels? list) {
    final model = list?.defaults?.model;
    if (model == null || model.isEmpty) return null;
    return '照 Claude Code 的设置：${_entry(list, model)?.description?.split(' · ').first ?? model}';
  }

  @override
  List<OptionItem> startEfforts(AgentModels? list, String model, [String? preset]) => [
    for (final value in claudeEfforts)
      OptionItem(
        value: value,
        label: value == 'auto' ? '默认' : ((effortLabels[value]?.isNotEmpty ?? false) ? effortLabels[value]! : value),
        description: value == 'auto'
            ? (preset != null && preset.isNotEmpty
                  ? '照配置：${effortLabels[preset] ?? preset}'
                  : '照 Claude Code 的默认（Opus 5.5 是 Medium）')
            : claudeEffortNotes[value],
      ),
  ];

  @override
  bool keepsEffort(AgentModels? list, String model, String effort) => true;

  /// 照它的清單（支援的才有 fast）；不指定模型時用 settings.json 的，沒設定時是清單裡的「默认模型」。
  @override
  bool? fastSupported(AgentModels? list, String model) {
    final found = _entry(list, model == 'default' ? (list?.defaults?.model ?? model) : model);
    return found == null ? null : (found.speeds?.length ?? 0) > 0;
  }

  @override
  bool fastByDefault(AgentModels? list, String model) => list?.defaults?.speed == 'fast';

  @override
  String fastNote(AgentModels? list, String model) => '最多快 2.5 倍，单价更高；仅 Opus';

  @override
  List<String> startArgs(StartOptions start) => [
    if (start.mode != 'default') ...['--permission-mode', claudeModeArg(start.mode)],
    if (start.model != 'default') ...['--model', start.model],
    // 只管這次會話，不會存成你的預設值（在會話裡打 /effort 才會存）。
    if (start.effort != 'auto') ...['--effort', start.effort],
    // 快速模式（2.1.310 起有這個不列在說明裡的參數，跟 /fast on、off 一樣）。
    if (start.speed != 'auto') ...['--fast-mode', start.speed == 'fast' ? 'on' : 'off'],
    // 上下文上限：僅套用於本次新會話。
    if (start.contextWindow != null && start.contextWindow! > 0) ...['--autocompact', '${start.contextWindow}'],
  ];
}

/// 配置能設的（網頁端 index.ts 的 `profile`）：強度、審批模式（照它自己的英文名稱）、模型欄位的建議是它的別名。
const claudeProfile = CliProfile(
  efforts: ['low', 'medium', 'high', 'xhigh', 'max'],
  modes: _profileModes,
  models: _profileModels,
  connection: [
    ConnectionField(
      id: 'url',
      label: 'API 地址',
      names: [(name: 'ANTHROPIC_BASE_URL', label: 'ANTHROPIC_BASE_URL')],
      placeholder: '留空则使用官方地址；使用中转站时填写它提供的地址',
    ),
    ConnectionField(
      id: 'key',
      label: '密钥',
      names: [
        (name: 'ANTHROPIC_AUTH_TOKEN', label: 'Auth Token'),
        (name: 'ANTHROPIC_API_KEY', label: 'API Key'),
        (name: 'CLAUDE_CODE_OAUTH_TOKEN', label: '长期令牌（claude setup-token）'),
      ],
      placeholder: '留空则使用 Claude Code 登录的账号',
      note: '无图形界面的服务器使用订阅账号时，选择长期令牌并填写 claude setup-token 生成的令牌；中转站一般提供 Auth Token，并需同时填写 API 地址。',
    ),
  ],
  // 模型對應（接中轉站或其他供應商時用）：把 /model 的 opus、sonnet、haiku、fable 對到供應商的模型名稱，子代理用哪個
  // 模型。都是 Claude Code 認得的環境變數。
  modelFields: [
    ConnectionField(
      id: 'opus',
      label: 'Opus',
      names: [(name: 'ANTHROPIC_DEFAULT_OPUS_MODEL', label: 'ANTHROPIC_DEFAULT_OPUS_MODEL')],
      placeholder: '不改',
    ),
    ConnectionField(
      id: 'sonnet',
      label: 'Sonnet',
      names: [(name: 'ANTHROPIC_DEFAULT_SONNET_MODEL', label: 'ANTHROPIC_DEFAULT_SONNET_MODEL')],
      placeholder: '不改',
    ),
    ConnectionField(
      id: 'haiku',
      label: 'Haiku',
      names: [(name: 'ANTHROPIC_DEFAULT_HAIKU_MODEL', label: 'ANTHROPIC_DEFAULT_HAIKU_MODEL')],
      placeholder: '不改',
    ),
    ConnectionField(
      id: 'fable',
      label: 'Fable',
      names: [(name: 'ANTHROPIC_DEFAULT_FABLE_MODEL', label: 'ANTHROPIC_DEFAULT_FABLE_MODEL')],
      placeholder: '不改',
    ),
    ConnectionField(
      id: 'subagent',
      label: '子代理',
      names: [(name: 'CLAUDE_CODE_SUBAGENT_MODEL', label: 'CLAUDE_CODE_SUBAGENT_MODEL')],
      placeholder: '不改',
    ),
  ],
  switches: [
    AgentSwitch(name: 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC', label: '少发请求', hint: '开了就不发遥测、错误报告这类非必要的请求'),
    AgentSwitch(
      name: 'CLAUDE_CODE_ATTRIBUTION_HEADER',
      label: '归属标识',
      hint: '请求中附带 Claude Code 的归属与计费标识；部分中转站不接受，可以关闭',
    ),
  ],
  argsPlaceholder: '--add-dir /path/to/dir\n--mcp-config /path/to/mcp.json',
);

List<Choice> _profileModes() => [
  for (final value in ['manual', 'acceptEdits', 'plan', 'auto', 'dontAsk'])
    (value: value, label: claude.modeLabel(value == 'manual' ? 'default' : value)),
];

List<Choice> _profileModels(List<Choice> listed) => [
  for (final item in claudeModelAliases)
    if (item.value != 'default') (value: item.value, label: item.label),
];

final _opusplan = claudeModelAliases.firstWhere((item) => item.value == 'opusplan');

/// Claude Code 的模型選單：照它自己的清單與順序（跟終端的 /model 一樣），名稱後面是它的說明（寫著別名
/// 現在對應的模型，例如「Opus 5.5 · Best for everyday, complex tasks」）；「Opus 规划 + Sonnet 执行」不在
/// 它的清單裡，放在最後。問不到清單時用內建的別名。
List<OptionItem> claudeModels(AgentModels? list) {
  final models = list?.models ?? const <AgentModel>[];
  if (models.isEmpty) {
    return [
      for (final item in claudeModelAliases)
        OptionItem(
          value: item.value,
          label: item.label,
          description: item.description,
          detail: item.description,
          danger: item.danger,
        ),
    ];
  }
  // 說明的開頭是對應的模型（「Opus 5.5」）。
  String? version(String id) => models.where((item) => item.id == id).firstOrNull?.description?.split(' · ').first;
  // 網頁端用 `&&` 判斷：空字串也算沒有。
  final opus = version('opus');
  final sonnet = version('sonnet');
  final plan = opus != null && opus.isNotEmpty && sonnet != null && sonnet.isNotEmpty
      ? '$opus 规划，$sonnet 执行'
      : _opusplan.description;
  return [
    for (final model in models)
      OptionItem(
        value: model.id,
        label: model.id == 'default' ? '默认模型' : model.name,
        description: model.description,
        detail: model.description,
      ),
    if (!models.any((item) => item.id == _opusplan.value))
      OptionItem(value: _opusplan.value, label: _opusplan.label, description: plan, detail: plan),
  ];
}

/// Shift+Tab 循環的審批模式（跳過權限只有用對應參數啟動時才有）。網頁端 index.ts 的 `CYCLE`。
const claudeCycle = ['default', 'acceptEdits', 'plan', 'auto'];

/// 網頁端 index.ts 的 `BYPASS_WARNING`。
const claudeBypassWarning = '之后 Claude Code 改文件、执行命令都不再问你，包括删除文件。只在容器或虚拟机这类隔离环境里用。';

/// 目前的模型對應哪個別名（打勾用）：剛選過的優先，其次看名稱。認不出來就不打勾。網頁端 index.ts 的 `modelAlias`。
String? claudeModelAlias(String model, List<OptionItem> options, [String? chosen]) {
  if (chosen != null && chosen.isNotEmpty && options.any((item) => item.value == chosen)) return chosen;
  final name = model.toLowerCase();
  return ['fable', 'opus', 'sonnet', 'haiku'].where((alias) => name.contains(alias)).firstOrNull;
}

/// 會話裡審批模式選單的選項（不是精簡的清單）：Shift+Tab 循環的四種；用跳過權限的參數啟動、或現在就是
/// 跳過權限時加上它（紅字、先確認）；現在的模式不在裡面時也加上。網頁端 index.ts 的 `session.modes`。
List<OptionItem> claudeSessionModes(List<String> args, [String? current]) {
  final modes = [...claudeCycle];
  if (args.contains('--dangerously-skip-permissions') || current == 'bypassPermissions') {
    modes.add('bypassPermissions');
  }
  if (current != null && current.isNotEmpty && !modes.contains(current)) modes.add(current);
  return [
    for (final value in modes)
      OptionItem(
        value: value,
        label: claude.modeLabel(value),
        description: claudeModeNotes[value],
        danger: value == 'bypassPermissions' ? claudeBypassWarning : null,
      ),
  ];
}

/// 會話裡思考強度選單的選項：現在的強度不在清單裡時放在最前面（網頁端沒有強度時是空字串，也照樣放）；
/// `auto` 是滑桿外面的「重設」。網頁端 index.ts 的 `session.efforts`。
List<OptionItem> claudeSessionEfforts(String? effort) {
  final now = effort ?? '';
  return [
    for (final value in claudeEfforts.contains(now) ? claudeEfforts : [now, ...claudeEfforts])
      OptionItem(
        value: value,
        label: (effortLabels[value]?.isNotEmpty ?? false) ? effortLabels[value]! : value,
        description: claudeEffortNotes[value],
      ),
  ];
}
