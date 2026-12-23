// Codex 的選項：權限模式、模型、推理強度的名稱與說明（輸入卡上的選單、新会话頁、配置共用）。
// 對應 web/src/cli/codex/options.ts（逐行搬），加上 web/src/cli/codex/index.ts 裡會話選單用的 modelNow 與換模型時留
// 哪一級推理強度，新会话頁開始時的設定（modeName、pick 與 `options`）與配置能設的（`profile`）。權限模式的名稱
// （MODE_LABELS、modeLabel）在適配器 codex.dart 的 modeLabels。
import '../api/models.dart';
import '../logic/option_slider.dart' show OptionItem;
import '../logic/stable_sort.dart';
import '../logic/transcript.dart' show bareModel, effortLabels;
import 'codex.dart';
import 'options.dart';

/// Codex 會話裡的權限模式：它 /permissions 選單的四項（0.166 的順序），值是紀錄裡的權限模式（後端
/// `harness/codex/rollout.rs` 的 `permission_mode`）。名稱照 Codex 的英文（跟選項列一樣），說明是中文。
/// 網頁端的 `CODEX_PERMISSIONS`。
final codexPermissions = [
  OptionItem(
    value: 'on-request',
    label: codex.modeLabel('on-request'),
    description: '可读写工作区的文件、执行命令；访问网络或修改工作区以外的文件前先询问',
  ),
  OptionItem(value: 'auto-review', label: codex.modeLabel('auto-review'), description: '只在检测到可能不安全的操作时询问'),
  OptionItem(
    value: 'full-access',
    label: codex.modeLabel('full-access'),
    description: '可修改工作区以外的文件、访问网络，均不询问',
    danger: '开启后 Codex 修改任何文件、执行命令、访问网络都不再询问，包括工作区以外的文件。仅在容器或虚拟机等隔离环境中使用。',
  ),
  OptionItem(value: 'read-only', label: codex.modeLabel('read-only'), description: '只读工作区的文件；修改文件或访问网络前先询问'),
];

/// Codex 權限選單上的名稱（「Full Access」）對應的權限模式；不認得的傳回 null。
String? codexPermissionOf(String label) =>
    codexPermissions.where((item) => item.label.toLowerCase() == label.trim().toLowerCase()).firstOrNull?.value;

OptionItem _permission(String value, [String? as]) {
  final item = codexPermissions.firstWhere((item) => item.value == value);
  return OptionItem(value: as ?? item.value, label: item.label, description: item.description, danger: item.danger);
}

/// Codex 開始時的權限：跟它 /permissions 選單同樣的四項（名稱與說明見 [codexPermissions]），用啟動參數帶上；「默认」照
/// Codex 自己的設定。值是配置、定時任務存的寫法：auto 是 Ask for approval（舊的寫法，存著的不改）。網頁端的
/// `CODEX_START_MODES`（選項與它的參數分開放：選單只要選項）。
final codexStartModes = <({OptionItem item, List<String> args})>[
  (item: const OptionItem(value: 'default', label: '默认', description: '照 Codex 自己的设置'), args: const []),
  (
    item: _permission('on-request', 'auto'),
    args: const ['--sandbox', 'workspace-write', '--ask-for-approval', 'on-request'],
  ),
  (item: _permission('auto-review'), args: const ['--approve-for-me']),
  (item: _permission('full-access'), args: const ['--sandbox', 'danger-full-access', '--ask-for-approval', 'never']),
  (item: _permission('read-only'), args: const ['--sandbox', 'read-only', '--ask-for-approval', 'on-request']),
];

/// 權限模式的名稱（配置、開始時存的寫法：auto、read-only…）。網頁端 index.ts 的 `modeName`。
String codexModeName(String mode) =>
    codexStartModes.where((entry) => entry.item.value == mode).firstOrNull?.item.label ?? mode;

/// Codex 各推理強度做什麼（照它選單裡的說明）；不認得的用 Codex 自己的說明。
const _codexEffortNotes = <String, String>{
  'none': '不推理，直接回答',
  'minimal': '几乎不推理，最快',
  'low': '快速回答，推理较少',
  'medium': '兼顾速度与推理深度，适合日常任务',
  'high': '推理更深，适合复杂问题',
  'xhigh': '推理再深一层，适合更复杂的问题',
  'max': '最深的推理，适合最难的问题',
  'ultra': '最深的推理，并自动把任务分派出去',
};

/// 讀不到模型清單時的推理強度（Codex 每個模型都有的三種）。
const _codexBasicEfforts = ['low', 'medium', 'high'];

/// Codex 的推理強度由弱到強（現在用的那一級不在清單裡時，照這個排進去）。
const _codexEffortOrder = ['none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max', 'ultra'];

String _effortName(String id) {
  final label = effortLabels[id];
  return label != null && label.isNotEmpty ? label : id;
}

/// 網頁端的 `a || b`：空字串也算沒有。
String? _or(String? a, String? b) => a != null && a.isNotEmpty ? a : b;

/// Codex 這一級推理強度做什麼（中文）；不認得的傳回 null。
String? codexEffortNote(String id) => _codexEffortNotes[id];

/// Codex 開始時能選的模型：「默认模型」（照 config.toml）加上它模型清單裡的，名稱後面是 Codex 自己的說明。
List<OptionItem> codexModels(AgentModels? list) {
  final fallback = _or(list?.defaults?.modelName, list?.defaults?.model);
  final note = fallback != null && fallback.isNotEmpty ? '照 Codex 的设置：$fallback' : '照 Codex 的设置';
  return [
    OptionItem(value: 'default', label: '默认模型', description: note, detail: note),
    for (final model in list?.models ?? const <AgentModel>[])
      OptionItem(value: model.id, label: model.name, description: model.description, detail: model.description),
  ];
}

final _speed = RegExp(r'^(\d+(?:\.\d+)?)x speed(,\s*increased usage)?$', caseSensitive: false);

/// 速度的說明：Codex 寫「1.5x speed, increased usage」，翻成中文；不認得的照原文。
String? speedNote([String? description]) {
  final match = description == null ? null : _speed.firstMatch(description.trim());
  if (match == null) return description;
  return '速度约为标准的 ${match[1]} 倍${match[2] != null ? '，用量更多' : ''}';
}

/// Codex 開始時能選的推理強度（啟動參數 -c model_reasoning_effort）：每個模型支援的不一樣，跟著選的
/// 模型列。「默认」是 config.toml 的設定，沒設才是那個模型自己的預設。
List<OptionItem> codexEfforts(AgentModels? list, String model) {
  final id = model == 'default' ? list?.defaults?.model : model;
  final found = findCodexModel(list, (id: id, name: null));
  final fallback = _or(list?.defaults?.effort, found?.defaultEffort);
  // 自訂供應者的模型（經代理、不在 Codex 的模型目錄裡）沒列出支援的強度：照每個模型都有的三種列，不然只剩「默认」。
  final efforts = found != null && found.efforts.isNotEmpty
      ? found.efforts
      : <AgentEffort>[for (final effort in _codexBasicEfforts) (id: effort, description: null)];
  return [
    OptionItem(
      value: 'auto',
      label: '默认',
      description: fallback != null && fallback.isNotEmpty ? '照 Codex 的设置：${_effortName(fallback)}' : '照 Codex 的设置',
    ),
    for (final effort in efforts)
      OptionItem(
        value: effort.id,
        label: _effortName(effort.id),
        description: _codexEffortNotes[effort.id] ?? effort.description,
      ),
  ];
}

final _looseSeparators = RegExp(r'[\s_-]+');

String _looseName(String name) => name.toLowerCase().replaceAll(_looseSeparators, ' ').trim();

/// 在模型清單裡找會話現在用的模型：照 id（經代理的模型清單寫成「sub2/gpt-6.1-sol」，紀錄裡可能沒有前面的
/// 路由），對不上時照顯示的名稱（不分大小寫，「GPT-6.1-Sol」與「GPT-6.1 Sol」算同一個；剛在 /model 換過、
/// 紀錄還沒寫時只有名稱）。
AgentModel? findCodexModel(AgentModels? list, ({String? id, String? name}) model) {
  final models = list?.models ?? const <AgentModel>[];
  // 網頁端用 `model.id ?` 判斷：空字串也算沒有。
  final id = model.id != null && model.id!.isNotEmpty ? bareModel(model.id!) : null;
  final name = model.name != null && model.name!.isNotEmpty ? _looseName(model.name!) : null;
  return models.where((item) => item.id == model.id).firstOrNull ??
      (id != null ? models.where((item) => bareModel(item.id) == id).firstOrNull : null) ??
      (name != null ? models.where((item) => _looseName(item.name) == name).firstOrNull : null);
}

/// Codex 會話裡換推理強度的滑桿（由弱到強）：照現在這個模型支援的列（見 findCodexModel），找不到時列每個
/// 模型都有的三種；現在用的那一級不在裡面時照強弱排進去。沒有「默认」：/model 的推理強度選單裡沒有這一項。
List<OptionItem> codexSessionEfforts(AgentModels? list, ({String? id, String? name}) model, [String? current]) {
  final found = findCodexModel(list, model);
  var efforts = found != null && found.efforts.isNotEmpty
      ? found.efforts
      : <AgentEffort>[for (final id in _codexBasicEfforts) (id: id, description: null)];
  if (current != null && current.isNotEmpty && !efforts.any((effort) => effort.id == current)) {
    int rank(String id) {
      final at = _codexEffortOrder.indexOf(id);
      return at < 0 ? _codexEffortOrder.length : at;
    }

    // JS 的 sort 是穩定的；Dart 的 List.sort 不保證，用 sortStable。
    efforts = <AgentEffort>[...efforts, (id: current, description: null)]
      ..sortStable((a, b) => rank(a.id) - rank(b.id));
  }
  return [
    for (final effort in efforts)
      OptionItem(
        value: effort.id,
        label: _effortName(effort.id),
        description: _codexEffortNotes[effort.id] ?? effort.description,
      ),
  ];
}

/// 會話現在用的模型：剛在 /model 換過、紀錄還沒寫時照選單裡的名稱找。網頁端 index.ts 的 `modelNow`
/// （`now.override.model`、`now.status?.model`、`now.name` 分開傳進來）。
({String? id, String? name}) codexModelNow({String? override, String? status, String? name}) =>
    override != null && override.isNotEmpty ? (id: null, name: override) : (id: status, name: name);

/// 在會話的模型選單選了 `picked` 時，推理強度照舊；新模型不支援現在這一級時用它的預設。網頁端 index.ts
/// `session.models` 的 `select` 裡的 `keep`。
String? codexKeptEffort(AgentModel picked, String? effort) =>
    effort != null && effort.isNotEmpty && picked.efforts.any((level) => level.id == effort)
    ? effort
    : picked.defaultEffort;

/// 開始時選的模型在清單裡的那一項：不指定時用 config.toml 的。網頁端 index.ts 的 `pick`。
AgentModel? _pick(AgentModels? list, String model) =>
    findCodexModel(list, (id: model == 'default' ? list?.defaults?.model : model, name: null));

/// Codex 新会话頁開始時的設定（權限、模型、推理強度、速度都用啟動參數帶上）。網頁端 index.ts 的 `options`。
class CodexOptions extends CliOptions {
  const CodexOptions();

  @override
  List<OptionItem> startModes([String? preset]) {
    final presetText = preset != null && preset.isNotEmpty ? '照配置：${codexModeName(preset)}' : null;
    return [
      for (final entry in codexStartModes)
        entry.item.value == 'default' && presetText != null
            ? OptionItem(value: entry.item.value, label: entry.item.label, description: presetText)
            : entry.item,
    ];
  }

  @override
  String modeName(String mode, {bool short = false}) => codexModeName(mode);

  @override
  List<OptionItem> models(AgentModels? list) => codexModels(list);

  @override
  List<OptionItem> startEfforts(AgentModels? list, String model, [String? preset]) => [
    for (final item in codexEfforts(list, model))
      item.value == 'auto' && preset != null && preset.isNotEmpty
          ? OptionItem(value: item.value, label: item.label, description: '照配置：${effortLabels[preset] ?? preset}')
          : item,
  ];

  /// 每個模型支援的推理強度不一樣：新模型沒有原本選的那一級時回到默认。
  @override
  bool keepsEffort(AgentModels? list, String model, String effort) =>
      codexEfforts(list, model).any((item) => item.value == effort);

  /// 照模型目錄的 service_tiers；若整份目錄皆未提供 service_tiers 元資料（如自訂代理／中轉）則回傳 null 保留開關。
  @override
  bool? fastSupported(AgentModels? list, String model) {
    final models = list?.models;
    if (models == null || models.isEmpty) return null;
    if (!models.any((item) => (item.speeds?.length ?? 0) > 0)) return null;
    final found = _pick(list, model);
    return found == null ? null : (found.speeds?.length ?? 0) > 0;
  }

  /// 照 config.toml；沒設定時照那個模型自己的預設（default_service_tier）。
  @override
  bool fastByDefault(AgentModels? list, String model) {
    final speed = list?.defaults?.speed;
    if (speed != null && speed.isNotEmpty) return speed == 'fast';
    final fallback = _pick(list, model)?.defaultSpeed;
    return fallback != null && fallback.isNotEmpty;
  }

  @override
  String fastNote(AgentModels? list, String model) =>
      speedNote(_pick(list, model)?.speeds?.firstOrNull?.description) ?? '速度更快，用量更多';

  @override
  List<String> startArgs(StartOptions start) => [
    ...?codexStartModes.where((entry) => entry.item.value == start.mode).firstOrNull?.args,
    if (start.model != 'default') ...['-m', start.model],
    if (start.effort != 'auto') ...['-c', 'model_reasoning_effort="${start.effort}"'],
    // 速度：/fast 寫進 config.toml 的是 fast、default，這裡只管這次會話。
    if (start.speed != 'auto') ...['-c', 'service_tier="${start.speed == 'fast' ? 'fast' : 'default'}"'],
    // 上下文上限：僅套用於本次新會話。
    if (start.contextWindow != null && start.contextWindow! > 0) ...[
      '-c',
      'model_context_window=${start.contextWindow}',
    ],
  ];
}

/// 配置能設的（網頁端 index.ts 的 `profile`）：它 /permissions 的幾項，Full access 跟 Claude Code 的跳過權限一樣不放進
/// 預設（要在會話裡確認了再開）；模型欄位的建議照它自己的模型清單。
const codexProfile = CliProfile(
  efforts: ['minimal', 'low', 'medium', 'high', 'xhigh'],
  modes: _profileModes,
  models: _profileModels,
  listsModels: true,
  connection: [
    ConnectionField(
      id: 'url',
      label: 'API 地址',
      names: [(name: 'OPENAI_BASE_URL', label: 'OPENAI_BASE_URL')],
      placeholder: '留空是官方地址',
      note: '自定义的供应者写在 config.toml，启动参数用 -c model_provider="名称" 选它',
    ),
    ConnectionField(
      id: 'key',
      label: '密钥',
      names: [(name: 'OPENAI_API_KEY', label: 'OPENAI_API_KEY')],
      placeholder: '留空是 Codex 自己登录的账号',
    ),
  ],
  connectionNote: 'API 地址与密钥只用在 OpenAI（官方）供应者；用 config.toml 里的供应者时，地址与密钥照它写的',
  providers: true,
  argsPlaceholder: '-c model_provider="proxy"\n--search',
);

List<Choice> _profileModes() => [
  for (final entry in codexStartModes)
    if (entry.item.value != 'default' && entry.item.value != 'full-access')
      (value: entry.item.value, label: entry.item.label),
];

List<Choice> _profileModels(List<Choice> listed) => [
  for (final item in listed)
    if (item.value != 'default') item,
];
