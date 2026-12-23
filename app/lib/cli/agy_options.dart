// Antigravity 的啟動選項依官方 CLI reference；模型與強度只列執行機器實際回傳的清單。
import '../api/models.dart';
import '../logic/option_slider.dart' show OptionItem;
import '../logic/transcript.dart' show effortLabels;
import 'agy_auto_mode.dart' show AgyAutoStatus, agyAutoModeOptionState;
import 'options.dart';

const agyModeLabels = <String, String>{
  'default': '默认',
  'manual': 'Default mode',
  'accept-edits': 'Accept edits',
  'auto': 'Auto mode',
  'plan': 'Plan mode',
};

const agyModeShort = <String, String>{
  'manual': 'Default',
  'accept-edits': 'Accept edits',
  'auto': 'Auto',
  'plan': 'Plan',
};

const agyModeNotes = <String, String>{
  'default': '照 Antigravity 的设置',
  'manual': '按 Antigravity 的权限规则确认操作',
  'accept-edits': '自动批准工作区内的文件编辑',
  'auto': '安全操作在沙箱内自动执行，有风险的操作仍会询问（需要终端沙箱及受支持的账号）',
  'plan': '只读研究与制定计划，不修改文件',
};

/// 會話內 Shift+Tab 循環的執行模式。
const agyCycle = ['manual', 'accept-edits', 'auto', 'plan'];

/// 會話裡審批模式選單的選項：提供四種原生模式與說明，不跳轉終端開啟 /permissions。
/// 當提供 [autoStatus] 時，依後端可用性標註 Auto 選項（帳號不支援時停用）。
List<OptionItem> agySessionModes(List<String> args, [String? current, AgyAutoStatus? autoStatus]) {
  final modes = [...agyCycle];
  if (current != null && current.isNotEmpty && current != 'default' && !modes.contains(current)) {
    modes.add(current);
  }
  final autoState = agyAutoModeOptionState(autoStatus);
  return [
    for (final value in modes)
      if (value == 'auto')
        OptionItem(
          value: value,
          label: agyModeLabels[value] ?? value,
          description: autoState.description,
          tag: autoState.tag,
          disabled: autoState.disabled,
        )
      else
        OptionItem(value: value, label: agyModeLabels[value] ?? value, description: agyModeNotes[value]),
  ];
}

AgentModel? agyModel(AgentModels? list, String model) {
  final id = model == 'default' ? list?.defaults?.model : model;
  return list?.models.where((item) => item.id == id).firstOrNull;
}

class AgyOptions extends CliOptions {
  const AgyOptions();

  @override
  List<OptionItem> startModes([String? preset]) => [
    for (final entry in agyModeLabels.entries)
      OptionItem(
        value: entry.key,
        label: entry.value,
        description: entry.key == 'default' && preset != null && preset.isNotEmpty
            ? '照配置：${modeName(preset)}'
            : agyModeNotes[entry.key],
      ),
  ];

  @override
  String modeName(String mode, {bool short = false}) => agyModeLabels[mode] ?? mode;

  @override
  List<OptionItem> models(AgentModels? list) => [
    OptionItem(value: 'default', label: '默认模型', description: configured(list) ?? '照 Antigravity 的设置'),
    for (final model in list?.models ?? const <AgentModel>[])
      OptionItem(value: model.id, label: model.name, description: model.description, detail: model.description),
  ];

  @override
  String? configured(AgentModels? list) {
    final id = list?.defaults?.model;
    if (id == null || id.isEmpty) return null;
    return '照 Antigravity 的设置：${agyModel(list, id)?.name ?? id}';
  }

  @override
  List<OptionItem> startEfforts(AgentModels? list, String model, [String? preset]) => [
    OptionItem(
      value: 'auto',
      label: '默认',
      description: preset != null && preset.isNotEmpty ? '照配置：${effortLabels[preset] ?? preset}' : '照模型的默认强度',
    ),
    for (final effort in agyModel(list, model)?.efforts ?? const <AgentEffort>[])
      OptionItem(value: effort.id, label: effortLabels[effort.id] ?? effort.id, description: effort.description),
  ];

  @override
  bool keepsEffort(AgentModels? list, String model, String effort) =>
      effort == 'auto' || (agyModel(list, model)?.efforts.any((item) => item.id == effort) ?? false);

  @override
  bool fastSupported(AgentModels? list, String model) => false;
  @override
  bool fastByDefault(AgentModels? list, String model) => false;
  @override
  String fastNote(AgentModels? list, String model) => '';

  @override
  List<String> startArgs(StartOptions start) => [
    if (start.mode == 'manual') '--mode=' else if (start.mode != 'default') ...['--mode', start.mode],
    if (start.model != 'default') ...['--model', start.model],
    if (start.effort != 'auto') ...['--effort', start.effort],
  ];
}

const agyProfile = CliProfile(
  efforts: ['minimal', 'low', 'medium', 'high', 'xhigh', 'max'],
  modes: _modes,
  listsModels: true,
  models: _models,
  argsPlaceholder: '--add-dir /path/to/shared',
  connection: [
    ConnectionField(
      id: 'url',
      label: 'API 地址',
      names: [(name: 'GOOGLE_GEMINI_BASE_URL', label: 'GOOGLE_GEMINI_BASE_URL')],
      placeholder: '留空则使用官方地址',
    ),
    ConnectionField(
      id: 'key',
      label: '密钥',
      names: [(name: 'GEMINI_API_KEY', label: 'GEMINI_API_KEY')],
      placeholder: '使用 Gemini API 时填写密钥',
    ),
  ],
  connectionNote: '留空使用执行机器上 agy 的登录与设置。填写 Gemini API 密钥时，仅为当前会话启用 Gemini API；模型支持的强度以 CLI 的清单为准。',
);

List<Choice> _modes() => [
  for (final entry in agyModeLabels.entries)
    if (entry.key != 'default') (value: entry.key, label: entry.value),
];

List<Choice> _models(List<Choice> listed) => listed;
