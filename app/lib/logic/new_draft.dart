// 新會話首頁的純邏輯，對應 web/src/NewDraft.tsx 裡的閉包（逐行搬）：
// - [DraftSetup]：這一頁選的開始設定（審批模式、模型、思考強度、速度）、配置與方案（方案 A、B、C 各自的 CLI、配置與設定，
//   統籌）：planAgent、planProfile、planStart、pickPlanStart、pickPlanProfile、addPlan、removePlan、editing。
// - [StartMenus]：選單的選項與膠囊上的字（照 CLI 的適配器與那一組配置）：modeOptions、modelOptions、effortOptions、
//   withModel、speedToggle、配置的選單、交給統籌的方案說明（setupText）與方案標籤上的字（planLabel）。
// - 啟動參數（args、extraArgs）、「更多选项」收起時旁邊寫的（chosen）、統籌會話的名稱，與 web/src/App.tsx 的 recent
//   （CLI 裡最近、還沒在 Tap-Code 開著的對話）加上首頁只列這個項目的幾段（recents）。
import 'dart:math' as math;

import '../api/models.dart';
import '../cli/index.dart';
import 'agent_kinds.dart';
import 'agent_profiles.dart';
import 'new_session.dart' show HistoryItem, continueArgs;
import 'option_slider.dart' show OptionItem;
import 'plans.dart';
import 'session_list.dart' show visibleSessions;
import 'stable_sort.dart';
import 'transcript.dart' show effortLabels;

/// 一個方案自己挑的配置（照 CLI 記：換了 CLI 就作廢）。
typedef PlanProfile = ({String agent, String profile});

/// 一個方案自己改過的開始設定（照 CLI 記：換了 CLI 就作廢，選項不一樣）。
typedef PlanStart = ({String agent, StartPatch start});

/// 那台 /info 的 CLI 清單裡這個 CLI 的資料（配置在裡面）；找不到是 null。
typedef AgentBook = Json? Function(String? agent);

/// CLI 給人看的名稱（同 pages/session/composer.dart 的 agentName：接好的照適配器，終端寫「终端」，其他照 ID）。
String _name(String agent) => cliOf(agent)?.name ?? (isShell(agent) ? '终端' : agent);

bool _set(String? value) => value != null && value.isNotEmpty;

/// 這一頁選的開始設定、配置與方案。方案 A 就是輸入卡上的（[start]、[profile]）；其他方案沒改過的照方案 A，改過的照它
/// 自己的（[planStarts]、[planProfiles]），換了 CLI 就作廢。`agent` 是這一頁選的 CLI，`choices` 是方案能選的 CLI
/// （看得出忙閒、能排隊的）。
class DraftSetup {
  /// 方案 A 開始時的設定；換 CLI 時回到預設。
  StartOptions start = startDefaults;

  /// 方案 A 用哪一組配置（null 是預設的那一組）；換 CLI 時回到預設。
  String? profile;

  /// 同時做幾個方案（1 是一般的新會話）。
  int plans = 1;

  /// 各方案選的 CLI、配置、設定（照 [planLetters] 的順序，統籌在 [planLead]）。
  List<String?> planAgents = List.filled(planSlots, null);
  List<PlanProfile?> planProfiles = List.filled(planSlots, null);
  List<PlanStart?> planStarts = List.filled(planSlots, null);

  /// 統籌：各方案都做完後，由在它們上面的一個會話比較改動、吸收各自的長處，做出最終版本。
  bool lead = true;

  /// 輸入卡下方那一排設定的是哪一個方案：方案 A 是 0，統籌是 [planLead]。
  int selected = 0;

  /// 換了這一頁的 CLI：開始時的設定與配置回到預設。
  void resetForAgent() {
    start = startDefaults;
    profile = null;
  }

  /// 第 `index` 個方案的 CLI：方案 A 就是這一頁選的；其他方案選過、而且還能選的照它。
  String? planAgent(int index, String? agent, List<String> choices) {
    final picked = planAgents[index];
    return index > 0 && _set(picked) && choices.contains(picked) ? picked : agent;
  }

  void pickPlanAgent(int index, String value) => planAgents = [...planAgents]..[index] = value;

  /// 每個方案自己的配置：沒挑過的，跟方案 A 同一個 CLI 照方案 A，換了 CLI 的用那個 CLI 預設的。
  String? planProfile(int index, String? agent, List<String> choices, AgentBook book) {
    final which = planAgent(index, agent, choices);
    final main = pickProfile(book(agent), profile)?.id;
    if (index == 0) return main;
    final own = planProfiles[index];
    if (own != null && own.agent == which && agentProfiles(book(which)).any((item) => item.id == own.profile)) {
      return own.profile;
    }
    return which == agent ? main : pickProfile(book(which))?.id;
  }

  void pickPlanProfile(int index, String id, String? agent, List<String> choices) {
    if (index == 0) {
      profile = id;
      return;
    }
    final which = planAgent(index, agent, choices);
    if (which == null) return;
    planProfiles = [...planProfiles]..[index] = (agent: which, profile: id);
  }

  /// 每個方案自己的開始設定：沒改過的，跟方案 A 同一個 CLI 時照方案 A，換了 CLI 的用那個 CLI 的預設；改過的照它自己的。
  StartOptions planStart(int index, String? agent, List<String> choices) {
    if (index == 0) return start;
    final which = planAgent(index, agent, choices);
    final base = which == agent ? start : startDefaults;
    final own = planStarts[index];
    return own != null && own.agent == which ? base.apply(own.start) : base;
  }

  void pickPlanStart(int index, StartPatch patch, String? agent, List<String> choices) {
    if (index == 0) {
      start = start.apply(patch);
      return;
    }
    final which = planAgent(index, agent, choices);
    if (which == null) return;
    final current = planStarts[index];
    final own = current != null && current.agent == which ? current.start : const StartPatch();
    planStarts = [...planStarts]..[index] = (agent: which, start: own.merge(patch));
  }

  /// 「添加方案」：新增的方案沿用方案 A 的設定並設為選中（`planned`：現在已經是多個方案）。
  void addPlan(bool planned) {
    final next = math.min(planLetters.length, (planned ? plans : 1) + 1);
    plans = next;
    selected = next - 1;
  }

  /// 移除方案 B、C：後面的方案往前遞補（統籌的設定不受影響）；剩一個方案時回到一般的新會話。
  void removePlan(int index) {
    planAgents = dropPlan(planAgents, index);
    planProfiles = dropPlan(planProfiles, index);
    planStarts = dropPlan(planStarts, index);
    plans = plans - 1;
    if (selected != planLead && selected >= index) selected = math.max(0, selected - 1);
  }

  /// 移除統籌：各方案完成後在比較面板中自行選擇。
  void removeLead() {
    lead = false;
    if (selected == planLead) selected = 0;
  }

  /// 加上統籌，並設為選中。
  void addLead() {
    lead = true;
    selected = planLead;
  }

  /// 下方那一排設定的方案（見 [editingPlan]）。
  int editing(bool planned) => editingPlan(planned, selected, plans, lead);
}

/// 模型選單底部的「快速模式」：選的模型不支援時停用；切回 CLI 自己的設定時不帶參數。
typedef SpeedToggle = ({bool checked, bool disabled, String title, StartPatch Function(bool on) change});

/// 選單的選項與膠囊上的字：照 CLI 的適配器（lib/cli/）與那一組配置（設定 → Agent）寫「默认」是什麼。[listOf] 是那個
/// CLI 自己的模型清單（後端問它的；還沒讀到是 null）。
class StartMenus {
  const StartMenus({required this.book, required this.listOf});

  final AgentBook book;
  final AgentModels? Function(String agent) listOf;

  /// 那一組配置（「默认」照它的模型、強度、審批模式寫）。
  ProfileSummary? defaultsOf(String which, [String? id]) => pickProfile(book(which), id);

  /// 開始時能選的審批模式（加號那一側）。「默认」照那一組配置：配置裡設了就是它（後端啟動時帶上），沒設的照 CLI 自己的。
  List<OptionItem> modeOptions(String which, [String? id]) =>
      cliOf(which)?.options?.startModes(defaultsOf(which, id)?.mode) ?? const [];

  /// 審批模式的名稱（配置裡存的寫法：Claude Code 的 manual、acceptEdits…，Codex 的 read-only、auto）。
  String modeName(String which, String mode, {bool short = false}) =>
      cliOf(which)?.options?.modeName(mode, short: short) ?? mode;

  String modeText(String which, String mode, {bool short = false, String? id}) {
    final preset = mode == 'default' ? defaultsOf(which, id)?.mode : null;
    return modeName(which, preset ?? mode, short: short);
  }

  /// 模型一項一行，名稱後面是 CLI 自己的說明（Claude Code 的寫著別名現在對應的模型）。
  List<OptionItem> modelList(String which) => cliOf(which)?.options?.models(listOf(which)) ?? const [];

  /// 「默认模型」是不帶模型的參數：照配置裡的模型，沒有時照 CLI 自己的設定（Claude Code 的 settings.json；沒設定時是它
  /// 清單裡「默认模型」的說明）。
  List<OptionItem> modelOptions(String which, [String? id]) {
    final list = modelList(which);
    final preset = defaultsOf(which, id)?.model;
    final note = _set(preset) ? '照配置：${modelName(which, preset!)}' : cliOf(which)?.options?.configured(listOf(which));
    if (!_set(note)) return list;
    return [
      for (final item in list)
        item.value == 'default'
            ? OptionItem(
                value: item.value,
                label: item.label,
                description: note,
                detail: note,
                danger: item.danger,
                tag: item.tag,
              )
            : item,
    ];
  }

  String modelName(String which, String model) =>
      modelList(which).where((item) => item.value == model).firstOrNull?.label ?? model;

  String modelText(String which, String model, [String? id]) {
    final preset = model == 'default' ? defaultsOf(which, id)?.model : null;
    return modelName(which, preset ?? model);
  }

  List<OptionItem> effortOptions(String which, String model, [String? id]) =>
      cliOf(which)?.options?.startEfforts(listOf(which), model, defaultsOf(which, id)?.effort) ?? const [];

  String effortText(String which, StartOptions options, [String? id]) {
    final preset = options.effort == 'auto' ? defaultsOf(which, id)?.effort : null;
    if (_set(preset)) return effortLabels[preset] ?? preset!;
    return effortOptions(which, options.model, id).where((item) => item.value == options.effort).firstOrNull?.label ??
        options.effort;
  }

  /// 換了模型、原本選的強度新模型沒有（Codex 每個模型支援的推理強度不一樣），回到默认；新模型不能開快速模式時，速度也
  /// 回到默认。
  StartPatch withModel(String which, StartOptions options, String model) => StartPatch(
    model: model,
    effort: cliOf(which)?.options?.keepsEffort(listOf(which), model, options.effort) == false ? 'auto' : null,
    speed: fastSupported(which, listOf(which), model) == false ? 'auto' : null,
  );

  /// 開始時開不開快速模式：沒指定的照 CLI 自己的設定。
  bool fastOn(String which, StartOptions options) =>
      options.speed == 'auto' ? fastByDefault(which, listOf(which), options.model) : options.speed == 'fast';

  /// 模型膠囊後面要不要畫快轉（開了快速模式，而且這個模型不是不支援）。
  bool fastShown(String which, StartOptions options) =>
      fastOn(which, options) && fastSupported(which, listOf(which), options.model) != false;

  SpeedToggle speedToggle(String which, StartOptions options) {
    final list = listOf(which);
    final supported = fastSupported(which, list, options.model);
    final fallback = fastByDefault(which, list, options.model);
    final note = cliOf(which)?.options?.fastNote(list, options.model) ?? '速度更快，用量更多';
    return (
      checked: supported == false ? false : fastOn(which, options),
      disabled: supported == false,
      title: supported == false ? '这个模型不支持快速模式' : '$note。只用于这个会话。',
      change: (on) => StartPatch(
        speed: on == fallback
            ? 'auto'
            : on
            ? 'fast'
            : 'standard',
      ),
    );
  }

  /// 挑配置（設定 → Agent）：這個 CLI 有兩組以上才有（null 是不畫這顆膠囊）。標著「默认」的那一組名稱後面寫（默认），
  /// 說明是那一組的摘要。
  ({ProfileSummary? current, List<OptionItem> options})? profileMenu(String which, [String? id]) {
    final info = book(which);
    final list = agentProfiles(info);
    if (list.length < 2) return null;
    final fallback = info?['defaultProfile'];
    String described(ProfileSummary item) {
      final parts = profileParts(which, item).join(' · ');
      return parts.isEmpty ? '跟随 CLI 自己的设置' : parts;
    }

    return (
      current: pickProfile(info, id),
      options: [
        for (final item in list)
          OptionItem(
            value: item.id,
            label: item.id == fallback ? '${item.name}（默认）' : item.name,
            description: described(item),
          ),
      ],
    );
  }

  /// 交給統筹的方案說明：CLI（不是預設的配置寫上是哪一組），選了的模型與思考強度（例如「Claude Code（中转站）· Opus ·
  /// Max」，默认的不寫）。
  String setupText(String which, StartOptions options, [String? id]) {
    final chosen = pickProfile(book(which), id);
    final named = chosen != null && agentProfiles(book(which)).length > 1
        ? '${_name(which)}（${chosen.name}）'
        : _name(which);
    return [
      named,
      if (options.model != 'default' || _set(chosen?.model)) modelText(which, options.model, id),
      if (options.effort != 'auto' || _set(chosen?.effort)) effortText(which, options, id),
      if (options.speed == 'fast') '快速模式',
    ].where((part) => part.isNotEmpty).join(' · ');
  }

  /// 方案標籤上寫的：選了模型寫模型，沒選寫 CLI 的名稱（CLI 看圖示）。
  String planLabel(String which, StartOptions options, [String? id]) =>
      cliOf(which) != null && options.model != 'default' ? modelText(which, options.model, id) : _name(which);
}

/// 啟動參數一行一個（去掉前後的空白，空行不算）。
List<String> extraArgs(String text) => [
  for (final line in text.split('\n'))
    if (line.trim().isNotEmpty) line.trim(),
];

/// 方案 A（輸入卡）開始時帶的參數：接著最近的對話、開始的設定，最後是手動填的。
List<String> draftArgs({
  required String? agent,
  required bool resume,
  required StartOptions start,
  required List<String> extra,
}) => [if (resume && agent != null) ...continueArgs(agent), ...startArgs(agent, start), ...extra];

/// 「更多选项」收起時旁邊寫出選了什麼。
List<String> chosenSummary({
  required bool resume,
  required bool worktree,
  required String worktreeName,
  required int extra,
}) {
  final name = worktreeName.trim();
  return [if (resume) '继续最近的对话', if (worktree) 'worktree ${name.isEmpty ? '…' : name}', if (extra > 0) '$extra 个启动参数'];
}

/// 統籌會話的名稱：它的第一句話是那一長段統籌的說明，標題列寫成「统筹：任務」比較好認（任務是第一句話的第一行，
/// 最多 100 個字）。
String leadName(String first) {
  final task = first.split('\n').where((line) => line.trim().isNotEmpty).firstOrNull ?? first;
  final named = '统筹：${task.trim()}';
  return named.length > 100 ? named.substring(0, 100) : named;
}

/// 各 CLI 的歷史對話接成一份，最近的在前（網頁端 App.tsx 的 historyQuery）。
List<HistoryItem> mergeHistory(Iterable<List<HistoryItem>> lists) =>
    [for (final list in lists) ...list]..sortStable((a, b) => b.updatedAt - a.updatedAt);

/// CLI 裡最近的對話，還沒在 Tap-Code 開著的最多 5 段（網頁端 App.tsx 的 recent）：會話欄裡列著的已經開著；隱藏的會話
/// 也不列，隱藏就是不在 Tap-Code 裡顯示，要接著做到「历史对话」裡找。
List<HistoryItem> openRecents(List<HistoryItem> history, List<Session> sessions, String? activeId) {
  final open = <String>{
    for (final session in [
      ...visibleSessions(sessions, activeId),
      ...sessions.where((s) => (s.hiddenAt ?? 0) != 0),
    ]) ...[session.id, session.agentSessionId ?? ''],
  }..remove('');
  return history
      .where(
        (item) =>
            !open.contains(item.agentSessionId) && !(item.tapSessionId != null && open.contains(item.tapSessionId)),
      )
      .take(5)
      .toList();
}

/// 首頁列出的「接着之前的对话」：這個項目（本機的；其他伺服器的專案不列）最近的 4 段。
List<HistoryItem> draftRecents(List<HistoryItem> recent, Project? project, {required bool local}) =>
    project == null || !local
    ? const []
    : recent.where((item) => item.projectId == project.id || item.cwd == project.path).take(4).toList();

/// 一段對話在清單上寫的標題：CLI 取的標題，其次是第一句話。
String recentTitle(HistoryItem item) => item.title ?? item.prompt ?? '未命名对话';
