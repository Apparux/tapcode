// 新会话頁開始時帶的設定：審批模式、模型、思考強度、速度（會話輸入卡上的選單與新会话頁共用同一份模型清單）。
// 對應 web/src/cliOptions.ts 的 StartOptions、START_DEFAULTS 與 web/src/cli/types.ts 的 CliOptions、CliProfile（各 CLI
// 的寫法在 claude_options.dart、codex_options.dart）。這裡只放資料與介面，不帶畫面。
import '../api/models.dart' show AgentModels;
import '../logic/option_slider.dart' show OptionItem;

/// 開始時的設定。`speed`：auto 照 CLI 自己的設定，fast、standard 是開始時明確指定；`contextWindow`：null 照配置／CLI 預設。
class StartOptions {
  const StartOptions({
    this.mode = 'default',
    this.model = 'default',
    this.effort = 'auto',
    this.speed = 'auto',
    this.contextWindow,
  });

  final String mode;
  final String model;
  final String effort;
  final String speed;
  final int? contextWindow;

  /// 疊上改過的那幾項（網頁端的 `{ ...start, ...patch }`）。
  StartOptions apply(StartPatch patch) => StartOptions(
    mode: patch.mode ?? mode,
    model: patch.model ?? model,
    effort: patch.effort ?? effort,
    speed: patch.speed ?? speed,
    contextWindow: patch.clearContextWindow ? null : (patch.contextWindow ?? contextWindow),
  );

  @override
  bool operator ==(Object other) =>
      other is StartOptions &&
      other.mode == mode &&
      other.model == model &&
      other.effort == effort &&
      other.speed == speed &&
      other.contextWindow == contextWindow;

  @override
  int get hashCode => Object.hash(mode, model, effort, speed, contextWindow);

  @override
  String toString() =>
      'StartOptions(mode: $mode, model: $model, effort: $effort, speed: $speed, contextWindow: $contextWindow)';
}

/// 網頁端的 START_DEFAULTS：都照 CLI 自己的設定。
const startDefaults = StartOptions();

/// 改了其中幾項（網頁端的 `Partial<StartOptions>`）。
class StartPatch {
  const StartPatch({
    this.mode,
    this.model,
    this.effort,
    this.speed,
    this.contextWindow,
    this.clearContextWindow = false,
  });

  final String? mode;
  final String? model;
  final String? effort;
  final String? speed;
  final int? contextWindow;
  final bool clearContextWindow;

  /// 疊上另一份（有寫的蓋過）。
  StartPatch merge(StartPatch other) => StartPatch(
    mode: other.mode ?? mode,
    model: other.model ?? model,
    effort: other.effort ?? effort,
    speed: other.speed ?? speed,
    contextWindow: other.clearContextWindow ? null : (other.contextWindow ?? contextWindow),
    clearContextWindow: other.clearContextWindow || (clearContextWindow && other.contextWindow == null),
  );

  @override
  bool operator ==(Object other) =>
      other is StartPatch &&
      other.mode == mode &&
      other.model == model &&
      other.effort == effort &&
      other.speed == speed &&
      other.contextWindow == contextWindow &&
      other.clearContextWindow == clearContextWindow;

  @override
  int get hashCode => Object.hash(mode, model, effort, speed, contextWindow, clearContextWindow);

  @override
  String toString() =>
      'StartPatch(mode: $mode, model: $model, effort: $effort, speed: $speed, contextWindow: $contextWindow, clearContextWindow: $clearContextWindow)';
}

/// 檢查手動啟動參數清單是否已顯式包含 `--autocompact`。
bool hasAutocompactArg(List<String> args) =>
    args.any((arg) => arg == '--autocompact' || arg.startsWith('--autocompact='));

/// 推導新建會話實際送出的上下文上限與對應啟動選項：
/// 1. 使用者在本次新會話已顯式選擇上限時優先採用；
/// 2. 未選擇時：Claude Code 若模型目錄 `defaults.contextWindow` 有正整數設定，帶入 `contextWindow`，
///    且在使用者手動參數未指定 `--autocompact` 時同步注入啟動選項（讓 `startArgs` 附上 `--autocompact <N>`）；
/// 3. Antigravity 未選擇時帶入本機偏好 `agyDefaultContextWindow`。
({int? contextWindow, StartOptions start}) resolveLaunchContextWindow({
  required String agent,
  required StartOptions start,
  List<String> extraArgs = const [],
  AgentModels? models,
  int? agyDefaultContextWindow,
}) {
  final explicit = start.contextWindow;
  if (explicit != null && explicit > 0) {
    return (contextWindow: explicit, start: start);
  }
  if (agent == 'claude') {
    final claudeDefault = models?.defaults?.contextWindow;
    if (claudeDefault != null && claudeDefault > 0) {
      return (
        contextWindow: claudeDefault,
        start: hasAutocompactArg(extraArgs) ? start : start.apply(StartPatch(contextWindow: claudeDefault)),
      );
    }
  }
  if (agent == 'agy' && agyDefaultContextWindow != null && agyDefaultContextWindow > 0) {
    return (contextWindow: agyDefaultContextWindow, start: start);
  }
  return (contextWindow: null, start: start);
}

/// 模型、強度、速度的選單（新会话頁開始時的）照這幾個問。對應 web/src/cli/types.ts 的 CliOptions。
abstract class CliOptions {
  const CliOptions();

  /// 開始時能選的審批模式；`preset` 是配置裡設的（「照配置：…」寫在「默认」那一項）。
  List<OptionItem> startModes([String? preset]);

  /// 審批模式的名稱（配置、開始時存的寫法）。
  String modeName(String mode, {bool short = false});

  /// 模型一項一行，名稱後面是 CLI 自己的說明。
  List<OptionItem> models(AgentModels? list);

  /// 不指定模型時用什麼（寫在「默认模型」那一項）；沒有可說的傳回 null。
  String? configured(AgentModels? list) => null;

  /// 開始時能選的強度；`preset` 是配置裡設的。
  List<OptionItem> startEfforts(AgentModels? list, String model, [String? preset]);

  /// 換了模型，原本選的強度還能不能用（不能用就回到默认）。
  bool keepsEffort(AgentModels? list, String model, String effort);

  /// 這個模型能不能開快速模式；不知道傳回 null。
  bool? fastSupported(AgentModels? list, String model);

  /// 不指定速度時是不是快速（照 CLI 自己的設定）。
  bool fastByDefault(AgentModels? list, String model);

  /// 快速模式的說明（開關的提示）。
  String fastNote(AgentModels? list, String model);

  /// 開始時要帶上的啟動參數。
  List<String> startArgs(StartOptions start);
}

/// 一個選項（值與名稱）：配置能選的模型、強度、審批模式。對應 web/src/agentProfiles.ts 的 Choice。
typedef Choice = ({String value, String label});

/// 編輯配置時直接填的欄位，對到某幾個環境變數（其餘的照「名稱＝值」一列一個）。對應 web/src/agentProfiles.ts 的
/// ConnectionField。
class ConnectionField {
  const ConnectionField({
    required this.id,
    required this.label,
    required this.names,
    required this.placeholder,
    this.note,
  });

  /// 連線是 url、key、proxy；模型對應是 opus、sonnet…（跟「当前配置」整理過的那幾項同一個 id）。
  final String id;
  final String label;

  /// 能用的變數名稱；第一個是預設的（密鑰可以換成其他幾種）。
  final List<({String name, String label})> names;
  final String placeholder;
  final String? note;
}

/// CLI 的開關（環境變數寫 1 或 0；沒寫是沿用它自己的設定）。對應 web/src/agentProfiles.ts 的 AgentSwitch。
class AgentSwitch {
  const AgentSwitch({required this.name, required this.label, required this.hint});

  final String name;
  final String label;
  final String hint;
}

/// 設定 → Agent 的多組配置：每一組能設什麼（寫成摘要時照這裡的名稱）。對應 web/src/cli/types.ts 的 CliProfile
/// （`shadowsEnv` 在 CliAdapter 上）。
class CliProfile {
  const CliProfile({
    required this.efforts,
    required this.modes,
    this.models = _noModels,
    this.listsModels = false,
    this.connection = const [],
    this.connectionNote,
    this.providers = false,
    this.modelFields = const [],
    this.switches = const [],
    this.argsPlaceholder,
  });

  /// 強度能選的（空的是跟著 CLI 自己的）。
  final List<String> efforts;

  /// 審批模式能選的（空的是跟著 CLI 自己的）。
  final List<Choice> Function() modes;

  /// 模型欄位的建議；`listed` 是 CLI 自己的模型清單。
  final List<Choice> Function(List<Choice> listed) models;

  /// 模型欄位的建議要不要讀它自己的模型清單。
  final bool listsModels;

  /// 連線欄位：地址、密鑰各對到哪幾個環境變數（代理每個 CLI 都有，由框架加）。
  final List<ConnectionField> connection;

  /// 連線那一段底下的說明。
  final String? connectionNote;

  /// 能不能挑設定檔裡定義的供應者（寫成啟動參數）。
  final bool providers;

  /// 模型對應（把它的別名對到供應商的模型名稱）。
  final List<ConnectionField> modelFields;

  /// 開關（環境變數寫 1 或 0）。
  final List<AgentSwitch> switches;

  /// 啟動參數輸入框的提示。
  final String? argsPlaceholder;
}

List<Choice> _noModels(List<Choice> listed) => const [];
