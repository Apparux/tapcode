// 後端回的資料，欄位照網頁端 web/src/connection.ts 的 Session、Project、Approval、QueuedMessage（worktree 照
// web/src/worktree.ts 的 Worktree）。只把畫面與 lib/logic/ 用得到的取出來；整份 JSON 另外留著（`raw`），之後的頁面要用
// 別的欄位時不必改這裡就拿得到。
// 可為空的照網頁端：網頁端寫 `?:` 或 `| null` 的這裡是可為空的；選填的布林值沒有時是 false，選填的清單沒有時是空的。
import 'package:flutter/foundation.dart';

typedef Json = Map<String, dynamic>;

T? _as<T>(Object? value) => value is T ? value : null;

int? _int(Object? value) => value is num ? value.toInt() : null;

Json? _map(Object? value) => value is Map ? value.cast<String, dynamic>() : null;

/// 是物件才照 [parse] 讀，不是（沒有、null）就是 null。
R? _parse<R>(Object? value, R Function(Json json) parse) {
  final map = _map(value);
  return map == null ? null : parse(map);
}

List<Json> _list(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item is Map) item.cast<String, dynamic>(),
];

List<String> _strings(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item is String) item,
];

@immutable
class Project {
  const Project({required this.id, required this.name, required this.path, this.server});

  factory Project.fromJson(Json json) => Project(
    id: json['id'] as String,
    name: _as<String>(json['name']) ?? '',
    path: _as<String>(json['path']) ?? '',
    server: _as<String>(json['server']),
  );

  final String id;
  final String name;
  final String path;

  /// 屬於哪一台連上的其他伺服器（設定的「服务器」）；本機的沒有。頁面收到那台的清單時標上，後端不送。
  final String? server;
}

/// 背景跑著的一個命令（工作膠囊與會話欄寫出來）。
@immutable
class BackgroundTask {
  const BackgroundTask({required this.command, this.description, required this.startedAt});

  factory BackgroundTask.fromJson(Json json) => BackgroundTask(
    command: _as<String>(json['command']) ?? '',
    description: _as<String>(json['description']),
    startedAt: _int(json['startedAt']) ?? 0,
  );

  final String command;

  /// CLI 給這個命令寫的說明。
  final String? description;
  final int startedAt;

  Json toJson() => {'command': command, 'description': ?description, 'startedAt': startedAt};
}

/// 對話紀錄裡最新的一步：最後一個工具（Bash、Edit…，`text` 是命令、檔案這類一行的摘要；還沒有結果時
/// `open`），或 CLI 最後說的話的第一行（沒有 `tool`）。你剛說完、新的一輪還沒動作時沒有。
@immutable
class SessionStep {
  const SessionStep({this.tool, required this.text, this.open = false});

  factory SessionStep.fromJson(Json json) =>
      SessionStep(tool: _as<String>(json['tool']), text: _as<String>(json['text']) ?? '', open: json['open'] == true);

  final String? tool;
  final String text;
  final bool open;

  Json toJson() => {'tool': ?tool, 'text': text, if (open) 'open': true};
}

/// CLI 自己回報的狀態（Claude Code 程序登記、Codex rollout）與開始的時間；只有執行中才有。
/// `background`：這一輪先停下來等子代理（或背景的 Workflow），CLI 收得到輸入，它們回報時會接著做，
/// 還沒做完；`agents`、`workflows` 是還在跑的個數。`shells`：模型閒著、只剩背景命令在跑（開著的
/// 開發伺服器之類），算做完了。`prompt`：Claude Code 還停在啟動時的選擇畫面（`waiting`）：`trust`
/// 是問要不要信任這個資料夾，`choice` 是別的選擇；這時貼進去的訊息會被畫面吃掉。
@immutable
class CliState {
  const CliState({
    required this.state,
    required this.since,
    this.workingSince,
    this.workedMs,
    this.agents,
    this.workflows,
    this.shells = false,
    this.prompt,
    this.step,
    this.tasks = const [],
    this.waitGraceSince,
    this.screenApprovals = false,
    this.screen,
    this.reconnecting,
  });

  factory CliState.fromJson(Json json) => CliState(
    state: _as<String>(json['state']) ?? '',
    since: _int(json['since']) ?? 0,
    workingSince: _int(json['workingSince']),
    workedMs: _int(json['workedMs']),
    agents: _int(json['agents']),
    workflows: _int(json['workflows']),
    shells: json['shells'] == true,
    prompt: _as<String>(json['prompt']),
    step: _parse(json['step'], SessionStep.fromJson),
    tasks: [for (final task in _list(json['tasks'])) BackgroundTask.fromJson(task)],
    waitGraceSince: _int(json['waitGraceSince']),
    screenApprovals: json['screenApprovals'] == true,
    screen: _parse(json['screen'], ScreenWait.fromJson),
    reconnecting: _parse(json['reconnecting'], CliReconnecting.fromJson),
  );

  /// `idle`、`busy`、`background`、`waiting`。
  final String state;

  /// 換成現在這個狀態的時間。
  final int since;

  /// 工作中時，「現在減去它」就是這一段工作做了多久（不是空閒時才有）。一段工作從你交給它一件事開始：
  /// 等子代理、等你確認、排著的下一則接著開的新一輪、空下來之後它自己接著做（背景命令跑完、排好的
  /// 喚醒）都算在同一段裡，只是空著的時間不算；你再送新的話才是新的一段。
  final int? workingSince;

  /// 空閒時：剛做完的這一段一共做了多久（這次執行還沒做過事時沒有）。
  final int? workedMs;
  final int? agents;
  final int? workflows;
  final bool shells;

  /// 啟動時在等你選什麼：`trust` 信任這個資料夾，`hooks` 信任 Tap-Code 掛的 hook（Codex），`choice` 其他。
  final String? prompt;

  /// 對話紀錄裡最新的一步（後端讀 CLI 自己的紀錄）：會話欄寫「正在做什麼」。
  final SessionStep? step;

  /// 還在跑的背景命令（Claude Code 的 Bash 帶 run_in_background；後端照紀錄找、照程序看還在不在）。
  final List<BackgroundTask> tasks;

  /// CLI 已在等你、但終端的確認畫面還沒解析出卡片（agy 的確認狀態比面板早到、啟動時的登入檢查）：寬限開始的時間（後端的
  /// 毫秒）。有它時先不寫「终端里有选项在等你选择」，等卡片或寬限結束（見 logic/approval_flow.dart 的 [WaitGrace]）。
  final int? waitGraceSince;

  /// 這個會話的權限確認與提問由執行內核負責（讀終端畫面、建審批卡、核對後代按；照 CLI 的通用介面
  /// `Cli::uses_screen_approvals()` 回報）。頁面不再自己把這類面板接手成可以按的卡片；舊的執行內核沒有這個欄位。
  final bool screenApprovals;

  /// CLI 在等你、有退路卡片時的標記（會話清單只帶指紋與代數，[ScreenWait.lines] 是空的）：畫面原文只經這個會話自己的
  /// 串流送（`SessionStream.screen`）。
  final ScreenWait? screen;

  /// CLI 與模型服務的連線中斷、正在自動重試（Codex 的「Reconnecting... 2/5」，後端的 `cli.reconnecting`）：第幾次、共幾次。
  /// 收到之後的正常事件或回合結束時後端不再帶。跟會話的 [Session.reconnect]（Tap-Code 重新開 CLI）無關。
  final CliReconnecting? reconnecting;

  /// 正在做的那一步的原文（`step.text`）；會話欄的寫法（「运行 npm test」）見 lib/logic/format.dart 的 stepText。
  String? get stepText => step?.text;

  Json toJson() => {
    'state': state,
    'since': since,
    'workingSince': ?workingSince,
    'workedMs': ?workedMs,
    'agents': ?agents,
    'workflows': ?workflows,
    if (shells) 'shells': true,
    'prompt': ?prompt,
    'step': ?step?.toJson(),
    if (tasks.isNotEmpty) 'tasks': [for (final task in tasks) task.toJson()],
    'waitGraceSince': ?waitGraceSince,
    if (screenApprovals) 'screenApprovals': true,
    'screen': ?screen?.toJson(),
    'reconnecting': ?reconnecting?.toJson(),
  };
}

/// CLI 正在重新連線模型服務（後端的 `cli.reconnecting`）：[attempt] 是第幾次（從 1 起算），[max] 是 CLI 給的上限（後端的
/// `maxAttempts`）；CLI 的訊息沒帶時是 null。
@immutable
class CliReconnecting {
  const CliReconnecting({this.attempt, this.max});

  factory CliReconnecting.fromJson(Json json) {
    final attempt = _int(json['attempt']);
    final max = _int(json['maxAttempts']);
    return CliReconnecting(
      attempt: attempt != null && attempt > 0 ? attempt : null,
      max: max != null && max > 0 ? max : null,
    );
  }

  final int? attempt;
  final int? max;

  Json toJson() => {'attempt': ?attempt, 'maxAttempts': ?max};
}

/// 終端畫面上 CLI 正在等你操作的那一段（後端 approvals.rs 的 `ScreenWait`）：[lines] 是畫面原文（行尾空白已去掉，頁面不顯示），
/// [fingerprint] 是這幾列與畫面寬度算出的指紋、[generation] 是第幾代（終端收到輸入或畫面改變就換代），送出選項時兩個都帶回去，
/// 不同後端就不送；[choices] 是 CLI 的外掛從同一份畫面讀出的選項（讀不出時是 null，卡片寫「未能识别选项」）。[keys]、[text]
/// 是舊的逐鍵接口宣告的按鍵與要不要文字欄，頁面已不使用。
@immutable
class ScreenWait {
  const ScreenWait({
    required this.fingerprint,
    required this.generation,
    required this.lines,
    required this.cols,
    required this.keys,
    this.text = true,
    this.choices,
  });

  factory ScreenWait.fromJson(Json json) => ScreenWait(
    fingerprint: _as<String>(json['fingerprint']) ?? '',
    generation: _int(json['generation']) ?? 0,
    lines: _strings(json['lines']),
    cols: _int(json['cols']) ?? 0,
    keys: _strings(json['keys']),
    text: json['text'] != false,
    choices: _parse(json['choices'], ScreenChoices.fromJson),
  );

  final String fingerprint;
  final int generation;
  final List<String> lines;
  final int cols;
  final List<String> keys;
  final bool text;
  final ScreenChoices? choices;

  Json toJson() => {
    'fingerprint': fingerprint,
    'generation': generation,
    'lines': lines,
    'cols': cols,
    'keys': keys,
    'text': text,
    'choices': ?choices?.toJson(),
  };
}

/// 等待畫面上讀出的選項（後端 approvals.rs 的 `ScreenChoices`）：[title] 是畫面上的問句或面板標題、[lines] 是問句之上的
/// 內容（都是原文），[options] 照畫面的順序；按下時送選項的索引，按鍵由執行內核照當下畫面送出。
@immutable
class ScreenChoices {
  const ScreenChoices({
    required this.title,
    this.lines = const [],
    required this.options,
    this.cursor,
    this.warning,
    this.typed,
  });

  factory ScreenChoices.fromJson(Json json) => ScreenChoices(
    title: _as<String>(json['title']) ?? '',
    lines: _strings(json['lines']),
    options: [
      if (json['options'] case final List<Object?> raw)
        for (final item in raw)
          if (item is Map) ScreenChoiceOption.fromJson(item.cast<String, dynamic>()),
    ],
    cursor: _int(json['cursor']),
    warning: _as<String>(json['warning']),
    typed: _as<String>(json['typed']),
  );

  final String title;
  final List<String> lines;
  final List<ScreenChoiceOption> options;

  /// CLI 選單的游標在第幾個選項（頁面不標示，只供測試與除錯）。
  final int? cursor;

  /// `command`：執行內核沒有結構化成審批卡的命令面板（防偽退回、未錄製），卡片以琥珀色提醒核對完整命令。
  final String? warning;

  /// 說明輸入列上已有的文字（沒有輸入列時是 null）：有字時不接著送，改到終端處理。
  final String? typed;

  Json toJson() => {
    'title': title,
    if (lines.isNotEmpty) 'lines': lines,
    'options': [for (final option in options) option.toJson()],
    'cursor': ?cursor,
    'warning': ?warning,
    'typed': ?typed,
  };
}

/// 一個選項：[label] 照畫面原文（外掛另外提供的操作是簡體中文，[action] 是 `expand`、`back`、`pageUp`、`pageDown`）；
/// [text] 是要先輸入文字的選項（「拒绝并说明」的說明輸入列）；[persist] 是看得出會一直允許同類操作的選項，按下時先在
/// 卡片上再確認一次。
@immutable
class ScreenChoiceOption {
  const ScreenChoiceOption({required this.label, this.text = false, this.action, this.persist = false});

  factory ScreenChoiceOption.fromJson(Json json) => ScreenChoiceOption(
    label: _as<String>(json['label']) ?? '',
    text: json['text'] == true,
    action: _as<String>(json['action']),
    persist: json['persist'] == true,
  );

  final String label;
  final bool text;
  final String? action;
  final bool persist;

  Json toJson() => {'label': label, if (text) 'text': true, 'action': ?action, if (persist) 'persist': true};
}

/// CLI 送出的提醒（終端的鈴聲、通知）。
@immutable
class Attention {
  const Attention({required this.at, required this.kind, this.title, this.message});

  factory Attention.fromJson(Json json) => Attention(
    at: _int(json['at']) ?? 0,
    kind: _as<String>(json['kind']) ?? '',
    title: _as<String>(json['title']),
    message: _as<String>(json['message']),
  );

  final int at;

  /// `bell`、`notify`。
  final String kind;
  final String? title;
  final String? message;

  Json toJson() => {'at': at, 'kind': kind, 'title': ?title, 'message': ?message};
}

/// 最後輸出的時間與 CLI 送出的提醒。
@immutable
class Activity {
  const Activity({this.lastOutputAt, this.attention});

  factory Activity.fromJson(Json json) =>
      Activity(lastOutputAt: _int(json['lastOutputAt']), attention: _parse(json['attention'], Attention.fromJson));

  final int? lastOutputAt;
  final Attention? attention;

  Activity withLastOutputAt(int at) => Activity(lastOutputAt: at, attention: attention);

  Json toJson() => {'lastOutputAt': ?lastOutputAt, 'attention': ?attention?.toJson()};
}

/// 多個方案比較的一組（見後端 storage::Compare）。
@immutable
class Compare {
  const Compare({required this.id, required this.plan, required this.plans, this.lead = false, this.brief});

  factory Compare.fromJson(Json json) => Compare(
    id: _as<String>(json['id']) ?? '',
    plan: _as<String>(json['plan']) ?? '',
    plans: _int(json['plans']) ?? 0,
    lead: json['lead'] == true,
    brief: _as<String>(json['brief']),
  );

  final String id;

  /// A、B、C；統籌的那一個是空字串。
  final String plan;
  final int plans;

  /// 統籌各方案的會話（會話欄裡在方案上面那一列）：各方案做完後比較、吸收各自的長處，做出最終版本。
  final bool lead;

  /// 統籌會話等各方案做完才送出的那段話；送出（排進佇列）後就沒有了。
  final String? brief;

  Json toJson() => {'id': id, 'plan': plan, 'plans': plans, if (lead) 'lead': true, 'brief': ?brief};
}

/// 會話的 git worktree（後端存在會話資料裡）：CLI 在 `<專案>/.tap-code/worktrees/<名稱>` 工作。
@immutable
class Worktree {
  const Worktree({
    required this.name,
    required this.path,
    required this.branch,
    required this.base,
    required this.baseCommit,
    this.prefix,
    this.removedAt,
    this.linked = const [],
    this.copied = const [],
    this.setupState,
    this.setupError,
  });

  factory Worktree.fromJson(Json json) => Worktree(
    name: _as<String>(json['name']) ?? '',
    path: _as<String>(json['path']) ?? '',
    branch: _as<String>(json['branch']) ?? '',
    base: _as<String>(json['base']) ?? '',
    baseCommit: _as<String>(json['baseCommit']) ?? '',
    prefix: _as<String>(json['prefix']),
    removedAt: _int(json['removedAt']),
    linked: _strings(json['linked']),
    copied: _strings(json['copied']),
    setupState: _as<String>(json['setupState']),
    setupError: _as<String>(json['setupError']),
  );

  final String name;

  /// worktree 的根目錄（絕對路徑）。
  final String path;

  /// `tap/<名稱>`。
  final String branch;

  /// 從哪個分支開出來：合併回去、同步的對象。
  final String base;
  final String baseCommit;

  /// 專案是倉庫裡的子目錄時，它在倉庫裡的位置（CLI 在 worktree 裡對應的目錄工作）。
  final String? prefix;

  /// 從 Tap-Code 刪掉的時間；之後這個會話就像一般會話。
  final int? removedAt;

  /// 建立時已軟鏈接共享的依賴目錄路徑。
  final List<String> linked;

  /// 建立時已複製的環境檔案路徑。
  final List<String> copied;

  /// 初始化命令狀態：`untrusted`、`ok` 或 `failed`。
  final String? setupState;

  /// 初始化命令執行失敗原因。
  final String? setupError;

  Json toJson() => {
    'name': name,
    'path': path,
    'branch': branch,
    'base': base,
    'baseCommit': baseCommit,
    'prefix': ?prefix,
    'removedAt': ?removedAt,
    if (linked.isNotEmpty) 'linked': linked,
    if (copied.isNotEmpty) 'copied': copied,
    'setupState': ?setupState,
    'setupError': ?setupError,
  };
}

@immutable
class ApprovalQuestion {
  const ApprovalQuestion({required this.question, this.header, required this.multiSelect, required this.options});

  factory ApprovalQuestion.fromJson(Json json) => ApprovalQuestion(
    question: _as<String>(json['question']) ?? '',
    header: _as<String>(json['header']),
    multiSelect: json['multiSelect'] == true,
    options: [
      for (final option in _list(json['options']))
        (label: _as<String>(option['label']) ?? '', description: _as<String>(option['description'])),
    ],
  );

  final String question;
  final String? header;
  final bool multiSelect;
  final List<({String label, String? description})> options;

  Json toJson() => {
    'question': question,
    'header': ?header,
    'multiSelect': multiSelect,
    'options': [
      for (final option in options) {'label': option.label, 'description': ?option.description},
    ],
  };
}

/// 終端畫面審批（agy 的原生確認面板）上的一個選項：照畫面原文列出，[role] 是後端辨識的語意（`allow`、`allowSession`、
/// `persist`、`deny`；認不出時是 null，卡片不提供這一項），[persist] 是選了會寫入 CLI 的設定文件。
@immutable
class ApprovalOption {
  const ApprovalOption({required this.index, required this.label, this.role, this.persist = false});

  factory ApprovalOption.fromJson(Json json) => ApprovalOption(
    index: _int(json['index']) ?? 0,
    label: _as<String>(json['label']) ?? '',
    role: _as<String>(json['role']),
    persist: json['persist'] == true,
  );

  /// 畫面上的第幾項（從 0 算起），作答時原樣帶回（`optionIndex`）。
  final int index;
  final String label;
  final String? role;
  final bool persist;

  Json toJson() => {'index': index, 'label': label, 'role': ?role, if (persist) 'persist': true};
}

/// CLI 正在等使用者決定的請求（要執行命令、要改檔案、要問問題）。
@immutable
class Approval {
  const Approval({
    required this.id,
    required this.tool,
    required this.summary,
    this.detail,
    this.detailKind,
    this.fields = const [],
    this.sessionRule,
    this.questions = const [],
    this.lead,
    this.toolUseId,
    this.drive = false,
    this.at,
    this.options = const [],
    this.screenFingerprint,
    this.supportsAmend = false,
    this.skippable = false,
    this.commandWarning,
    this.truncated = false,
    this.sandboxBypass = false,
  });

  factory Approval.fromJson(Json json) => Approval(
    id: json['id'] as String,
    tool: _as<String>(json['tool']) ?? '',
    summary: _as<String>(json['summary']) ?? '',
    detail: _as<String>(json['detail']),
    detailKind: _as<String>(json['detailKind']),
    fields: [
      for (final field in _list(json['fields']))
        (name: _as<String>(field['name']) ?? '', value: _as<String>(field['value']) ?? ''),
    ],
    sessionRule: _as<String>(json['sessionRule']),
    questions: [for (final question in _list(json['questions'])) ApprovalQuestion.fromJson(question)],
    lead: _as<String>(json['lead']),
    toolUseId: _as<String>(json['toolUseId']),
    drive: json['drive'] == true,
    at: _int(json['at']),
    options: [for (final option in _list(json['options'])) ApprovalOption.fromJson(option)],
    screenFingerprint: _as<String>(json['screenFingerprint']),
    supportsAmend: json['supportsAmend'] == true,
    skippable: json['skippable'] == true,
    commandWarning: _as<String>(json['commandWarning']),
    truncated: json['truncated'] == true,
    sandboxBypass: json['sandboxBypass'] == true,
  );

  final String id;
  final String tool;
  final String summary;
  final String? detail;

  /// `command`、`diff`、`markdown`、`text`。
  final String? detailKind;
  final List<({String name, String value})> fields;

  /// 「本会话都允许」會加上的規則；沒有就不放那顆按鈕。
  final String? sessionRule;
  final List<ApprovalQuestion> questions;

  /// 提問前 CLI 說的話。
  final String? lead;

  /// CLI 給這次工具呼叫的 ID（Codex 的提問有）：紀錄裡出現它的結果就收起卡片。
  final String? toolUseId;

  /// 回答時要替你在終端選（Codex 的提問經 PreToolUse 先交來，CLI 照常在終端問），不是交給等著的 hook。
  final bool drive;
  final int? at;

  /// 終端畫面審批的原生選項（照畫面原文）；經 hook 交來的請求沒有。
  final List<ApprovalOption> options;

  /// 終端畫面審批的畫面指紋：有它的卡片由後端核對畫面後代按按鍵，作答要帶這一頁的輸入權（`page`、`ownerKey`）。
  final String? screenFingerprint;

  /// 要求在沙箱外執行的命令（agy 開啟終端沙箱時）：參數表的「执行环境」用琥珀色警示；「本会话始终允许」「写入设置」也會
  /// 放行之後同前綴的沙箱外執行，說明與確認框寫明。
  final bool sandboxBypass;

  /// 終端畫面審批能「拒绝并说明」（CLI 的確認面板支援附上說明）。
  final bool supportsAmend;

  /// 終端畫面的提問可以不回答（跳過）。
  final bool skippable;

  /// 卡片上的命令、改動或參數因超出顯示上限（或終端畫面裁切）而僅顯示部分內容。
  final bool truncated;
  final String? commandWarning;

  /// 終端畫面審批（不是經 hook 交來的）：能不能說明、能不能跳過照 [supportsAmend]、[skippable]，「在终端里选」要先交回。
  bool get screen => screenFingerprint != null;

  Json toJson() => {
    'id': id,
    'tool': tool,
    'summary': summary,
    'detail': ?detail,
    'detailKind': ?detailKind,
    if (fields.isNotEmpty)
      'fields': [
        for (final field in fields) {'name': field.name, 'value': field.value},
      ],
    'sessionRule': ?sessionRule,
    if (questions.isNotEmpty) 'questions': [for (final question in questions) question.toJson()],
    'lead': ?lead,
    'toolUseId': ?toolUseId,
    if (drive) 'drive': true,
    'at': ?at,
    if (options.isNotEmpty) 'options': [for (final option in options) option.toJson()],
    'screenFingerprint': ?screenFingerprint,
    if (supportsAmend) 'supportsAmend': true,
    if (skippable) 'skippable': true,
    'commandWarning': ?commandWarning,
    if (truncated) 'truncated': true,
    if (sandboxBypass) 'sandboxBypass': true,
  };
}

/// 排著、還沒送進 CLI 的訊息。
@immutable
class QueuedMessage {
  const QueuedMessage({
    required this.id,
    required this.text,
    required this.at,
    this.state,
    this.error,
    this.partial = false,
    this.source,
    this.teamKind,
    this.teamNotice = false,
    this.group,
    this.groupStarted = false,
    this.watchdog = false,
  });

  factory QueuedMessage.fromJson(Json json) => QueuedMessage(
    id: json['id'] as String,
    text: _as<String>(json['text']) ?? '',
    at: _int(json['at']) ?? 0,
    state: _as<String>(json['state']),
    error: _as<String>(json['error']),
    partial: json['partial'] == true,
    source: _as<String>(json['source']),
    teamKind: _as<String>(json['teamKind']),
    teamNotice: _legacyNotice(json['teamNotice']),
    group: _as<String>(json['group']),
    groupStarted: json['groupStarted'] == true,
    watchdog: _payload(json['teamNotice'])?['watchdog'] == true,
  );

  static Map? _payload(Object? notice) => notice is Map && notice['payload'] is Map ? notice['payload'] as Map : null;

  /// 舊的後端（沒有 `source`）帶 `teamNotice` 的：附帶在使用者訊息上的（payload 的 `withMessage` 是 true，例如角色說明
  /// 更新）仍是使用者的訊息，不算。
  static bool _legacyNotice(Object? notice) => notice is Map && _payload(notice)?['withMessage'] != true;

  final String id;
  final String text;
  final int at;

  /// `pending`、`sending`、`failed`。
  final String? state;
  final String? error;

  /// 送失敗時可能已經寫進 CLI 一部分（重送前先確認，免得同一件事做兩次）。
  final bool partial;

  /// 誰送的（後端有 `capabilities.queueSource` 時才寫）：`user`（或沒寫）是使用者打的，`team` 是 Tap-Code 自動送的。
  final String? source;

  /// 自動送的是哪一種：`notice`（團隊通知、看守通知）、`task`（派工、重試、轉派）。
  final String? teamKind;

  /// 帶著 `teamNotice`、而且不是附帶在使用者訊息上的（舊的後端只能照它分出團隊通知）。
  final bool teamNotice;

  /// 同一次排進來的多段自動訊息共用的組別（後端 `team/queue-source`）；舊的訊息沒有。
  final String? group;

  /// 同一組已有一段寫進 CLI：這一段失敗時擋住全部，使用者的訊息也等它（前一段可能正在等後文）。
  final bool groupStarted;

  /// 團隊看守通知（`teamNotice.payload.watchdog`，新舊後端都有）：後端一律不重發，發送失敗只能移除。
  final bool watchdog;

  /// Tap-Code 自動送的：不是使用者打的，不能編輯、不能插入當前回合。有 `source` 時只看它（使用者的訊息附帶角色說明時
  /// 是 `user`、同時帶著 `teamNotice`）；沒有時（舊的後端）照 [teamNotice]。
  bool get automatic => source != null ? source == 'team' : teamNotice;

  /// 自動訊息的種類（`notice`、`task`）；使用者的、後端沒寫種類的是 null。
  String? get autoKind => !automatic ? null : (teamKind ?? (teamNotice ? 'notice' : null));

  Json toJson() => {
    'id': id,
    'text': text,
    'at': at,
    'state': ?state,
    'error': ?error,
    if (partial) 'partial': true,
    'source': ?source,
    'teamKind': ?teamKind,
    'group': ?group,
    if (groupStarted) 'groupStarted': true,
    if (teamNotice || watchdog)
      'teamNotice': {
        'payload': {if (!teamNotice) 'withMessage': true, if (watchdog) 'watchdog': true},
      },
  };
}

/// 會話在重新連接上走到哪裡（後端 server/src/sessions/reconnect.rs 的 snapshot）；都沒有時後端不送。
/// 對應 web/src/connection.ts 的 SessionReconnect。
@immutable
class SessionReconnect {
  const SessionReconnect({
    this.config,
    this.pending = false,
    this.running = false,
    this.done = false,
    this.error,
    this.typing = false,
    this.directory,
    this.model,
    this.effort,
    this.updated,
  });

  factory SessionReconnect.fromJson(Json json) => SessionReconnect(
    config: _as<String>(json['config']),
    pending: json['pending'] == true,
    running: json['running'] == true,
    done: json['done'] == true,
    error: _as<String>(json['error']),
    typing: json['typing'] == true,
    directory: _as<String>(json['directory']),
    model: _as<String>(json['model']),
    effort: _as<String>(json['effort']),
    updated: switch (_map(json['updated'])) {
      final updated? => (from: _as<String>(updated['from']), to: _as<String>(updated['to'])),
      null => null,
    },
  );

  /// Agent 設定改了、這個會話還在用舊的：現在的設定（記住忽略的是哪一次）。
  final String? config;

  /// 排定了：這一輪做完就重新連接。
  final bool pending;

  /// 正在重新連接（結束這個 CLI、開新的）。
  final bool running;

  /// 重新連接好了：這是被取代的舊執行。
  final bool done;

  /// 上一次沒成功的原因。
  final String? error;

  /// CLI 的輸入框裡可能有還沒送出的字：重新連接會丟掉它們，排定的先等著。
  final bool typing;

  /// 排定或正在切換的工作目錄。
  final String? directory;

  /// 排定或正在切換的目標模型（Antigravity 單會話換模型）。
  final String? model;

  /// 排定或正在切換的目標思考強度。
  final String? effort;

  /// CLI 更新了（執行檔換了）、這個會話還在用舊版本：啟動時與現在的版本（問不出來時沒有）。
  final ({String? from, String? to})? updated;

  Json toJson() => {
    'config': ?config,
    if (pending) 'pending': true,
    if (running) 'running': true,
    if (done) 'done': true,
    'error': ?error,
    if (typing) 'typing': true,
    'directory': ?directory,
    'model': ?model,
    'effort': ?effort,
    if (updated case final u?) 'updated': {'from': ?u.from, 'to': ?u.to},
  };
}

/// 會話的程序樹裡正在聽的連接埠（開發伺服器，見後端 devproxy.rs；網頁端 connection.ts 的 DevPort）。
@immutable
class DevPort {
  const DevPort({required this.port, this.pid = 0, this.command = ''});

  factory DevPort.fromJson(Json json) =>
      DevPort(port: _int(json['port']) ?? 0, pid: _int(json['pid']) ?? 0, command: _as<String>(json['command']) ?? '');

  final int port;
  final int pid;

  /// 程序名稱（node、python3…）。
  final String command;

  Json toJson() => {'port': port, 'pid': pid, 'command': command};
}

/// 目標的一條完成條件（網頁端 review.ts 的 GoalCondition）：你打勾才算完成。
@immutable
class GoalCondition {
  const GoalCondition({required this.id, required this.text, this.done = false, this.at, this.state});

  factory GoalCondition.fromJson(Json json) => GoalCondition(
    id: _as<String>(json['id']) ?? '',
    text: _as<String>(json['text']) ?? '',
    done: json['done'] == true,
    at: _int(json['at']),
    state: _as<String>(json['state']),
  );

  final String id;
  final String text;
  final bool done;

  /// 勾上的時間。
  final int? at;

  /// 自動目標（CLI 的任務清單）裡這一項的狀態：pending、in_progress、completed。
  final String? state;

  Json toJson() => {'id': id, 'text': text, if (done) 'done': true, 'at': ?at, 'state': ?state};
}

/// 會話的目標（網頁端 review.ts 的 Goal，見後端 review.rs）：一句話加完成條件；各裝置共用，隨會話快照推送。
@immutable
class Goal {
  const Goal({required this.text, this.conditions = const [], this.at = 0});

  factory Goal.fromJson(Json json) => Goal(
    text: _as<String>(json['text']) ?? '',
    conditions: [for (final item in _list(json['conditions'])) GoalCondition.fromJson(item)],
    at: _int(json['at']) ?? 0,
  );

  final String text;
  final List<GoalCondition> conditions;
  final int at;

  Json toJson() => {
    'text': text,
    'conditions': [for (final item in conditions) item.toJson()],
    'at': at,
  };
}

/// 一個會話。附屬終端（右側欄開的 shell）也是這個形狀，`parent` 是它所屬的會話。
@immutable
class Session {
  const Session({
    required this.id,
    required this.projectId,
    required this.title,
    required this.agent,
    this.executable = '',
    this.args = const [],
    required this.createdAt,
    required this.status,
    this.exitCode,
    this.interruptedAt,
    this.hibernated = false,
    this.terminalTitle,
    this.agentSessionId,
    this.replaces,
    this.parent,
    this.name,
    this.topic,
    this.activity,
    this.queue = const [],
    this.ports = const [],
    this.goal,
    this.seenAt,
    this.pinnedAt,
    this.hiddenAt,
    this.cli,
    this.worktree,
    this.directory,
    this.compare,
    this.origin,
    this.reviewOf,
    this.aside = false,
    this.teamId,
    this.teamName,
    this.memberName,
    this.teamRole,
    this.approval,
    this.pendingApprovalCount = 0,
    this.reconnect,
    this.contextWindow,
    this.server,
    this.profile,
    this.automation,
    this.restartEnds = false,
    this.ownerBackendId,
    this.ownerProjectId,
    this.poolShareId,
    this.poolReplicaId,
    this._hooks,
    this._raw = const {},
  });

  factory Session.fromJson(Json json) => Session(
    id: json['id'] as String,
    projectId: _as<String>(json['projectId']) ?? '',
    title: _as<String>(json['title']) ?? '',
    agent: _as<String>(json['agent']) ?? '',
    executable: _as<String>(json['executable']) ?? '',
    args: _strings(json['args']),
    createdAt: _int(json['createdAt']) ?? 0,
    status: _as<String>(json['status']) ?? '',
    exitCode: _int(json['exitCode']),
    interruptedAt: _int(json['interruptedAt']),
    hibernated: json['hibernated'] == true,
    terminalTitle: _as<String>(json['terminalTitle']),
    agentSessionId: _as<String>(json['agentSessionId']),
    replaces: _as<String>(json['replaces']),
    parent: _as<String>(json['parent']),
    name: _as<String>(json['name']),
    topic: _as<String>(json['topic']),
    activity: _parse(json['activity'], Activity.fromJson),
    queue: [for (final item in _list(json['queue'])) QueuedMessage.fromJson(item)],
    ports: [for (final item in _list(json['ports'])) DevPort.fromJson(item)],
    goal: _parse(_map(json['review'])?['goal'], Goal.fromJson),
    seenAt: _int(json['seenAt']),
    pinnedAt: _int(json['pinnedAt']),
    hiddenAt: _int(json['hiddenAt']),
    cli: _parse(json['cli'], CliState.fromJson),
    worktree: _parse(json['worktree'], Worktree.fromJson),
    directory: _as<String>(json['directory']),
    compare: _parse(json['compare'], Compare.fromJson),
    origin: _as<String>(json['origin']),
    reviewOf: _as<String>(json['reviewOf']),
    aside: json['aside'] == true,
    teamId: switch (_as<String>(json['teamId'])?.trim()) {
      final value? when value.isNotEmpty => value,
      _ => null,
    },
    teamName: switch (_as<String>(json['teamName'])?.trim()) {
      final value? when value.isNotEmpty => value,
      _ => null,
    },
    memberName: switch (_as<String>(json['memberName'])?.trim()) {
      final value? when value.isNotEmpty => value,
      _ => null,
    },
    teamRole: switch (_as<String>(json['teamRole'])?.trim()) {
      final value? when value.isNotEmpty => value,
      _ => null,
    },
    approval: _parse(json['approval'], Approval.fromJson),
    pendingApprovalCount: _int(json['pendingApprovalCount']) ?? 0,
    reconnect: _parse(json['reconnect'], SessionReconnect.fromJson),
    contextWindow: switch (_int(json['contextWindow'])) {
      final value? when value > 0 => value,
      _ => null,
    },
    server: _as<String>(json['server']),
    profile: _as<String>(json['profile']),
    automation: _as<String>(json['automation']),
    restartEnds: json['restartEnds'] == true,
    ownerBackendId: switch (_as<String>(json['ownerBackendId'])?.trim()) {
      final value? when value.isNotEmpty => value,
      _ => null,
    },
    ownerProjectId: switch (_as<String>(json['ownerProjectId'])?.trim()) {
      final value? when value.isNotEmpty => value,
      _ => null,
    },
    poolShareId: switch (_as<String>(json['poolShareId'])?.trim()) {
      final value? when value.isNotEmpty => value,
      _ => null,
    },
    poolReplicaId: switch (_as<String>(json['poolReplicaId'])?.trim()) {
      final value? when value.isNotEmpty => value,
      _ => null,
    },
    hooks: json['hooks'] is List ? List.unmodifiable(_strings(json['hooks'])) : null,
  );

  final String id;
  final String projectId;
  final String title;

  /// CLI 的 ID（`claude`、`codex`、`shell`，或使用者加的）。
  final String agent;
  final String executable;
  final List<String> args;
  final int createdAt;

  /// `running`、`exited`、`interrupted`。
  final String status;
  final int? exitCode;

  /// 後端重啟時還在跑、被標成中斷的那一次啟動的時間（跟後端 /info 的 bootedAt 比）；不是重啟停掉的沒有。
  final int? interruptedAt;

  /// 使用者或記憶體保護主動休眠以釋放記憶體（保留於原專案／置頂位置，發訊息即可自動喚醒恢復）。
  final bool hibernated;
  final String? terminalTitle;

  /// 對上的 CLI 對話 ID（Claude Code 的 session id），用來讀紀錄與恢復對話。
  final String? agentSessionId;

  /// 由「恢復」接續的原會話；清單只顯示最新的那一個。
  final String? replaces;

  /// 附屬終端（右側欄「终端」分頁開的 shell）所屬的主會話；不在會話清單裡。
  final String? parent;

  /// 使用者自訂的名稱，優先於對話主題與 CLI 的終端標題。
  final String? name;

  /// 對話主題：CLI 給對話取的標題，或你的第一句話（後端讀 CLI 自己的紀錄）。
  final String? topic;
  final Activity? activity;

  /// CLI 工作中送出、等這一輪結束再送的訊息（後端保管，各裝置同一份）。
  final List<QueuedMessage> queue;

  /// 開著的開發伺服器（後端看到變了才隨會話快照推來，頁面不必問）。
  final List<DevPort> ports;

  /// 你設定的目標（`review.goal`，見 lib/logic/review.dart）；沒有設定時是 null。
  final Goal? goal;

  /// 你看過這個會話到哪一刻（後端時鐘，各裝置共用），用來判斷「有新回复」。
  final int? seenAt;

  /// 置頂的時間（各裝置共用）；置頂的會話列在會話欄頂端。
  final int? pinnedAt;

  /// 隱藏的時間（各裝置共用）：不在會話欄、搜尋與提醒裡出現，收在「已隐藏」裡。
  final int? hiddenAt;
  final CliState? cli;

  /// 在自己的 git worktree 裡工作；一般會話沒有。
  final Worktree? worktree;

  /// 此會話自行選用的工作目錄；沒有時沿用 worktree 或專案。
  final String? directory;

  /// 「多個方案比較」的一組（同一句話在幾個 worktree 各做一份）：哪一組、第幾個方案、一共幾個。
  final Compare? compare;

  /// 派工：從哪個會話派出來的（那個會話可能恢復過，見 lib/logic/dispatch.dart 照接替的找）。
  final String? origin;

  /// 交叉審查：審查哪個會話的改動。
  final String? reviewOf;

  /// 順便問：從 `origin` 分叉出來、唯讀地問一件事；回答寫在派它的會話的輸入卡上方。
  final bool aside;

  /// 所屬未歸檔團隊 ID；非團隊會話、被移出團隊的成員會話與已歸檔團隊不帶。
  final String? teamId;

  /// 所屬未歸檔團隊名稱。
  final String? teamName;

  /// 在所屬團隊中的成員顯示名稱。
  final String? memberName;

  /// 在所屬團隊中的成員角色（如 `leader`、`acting_leader`、`member`；無此欄位時為 null）。
  final String? teamRole;

  /// CLI 經 hook 交來、等你決定的權限請求（只有 Tap-Code 啟動的 Claude Code 會話有）。
  final Approval? approval;

  /// 此會話目前等待處理的審批請求總數（含多條並行工具授權排隊）；舊版後端未回報時為 0。
  final int pendingApprovalCount;

  /// 重新連接（設定 → Agent 改了、或 CLI 更新了之後，見 lib/logic/reconnect.dart）：還在用舊的、排定了、正在做。
  final SessionReconnect? reconnect;

  /// 使用者為此會話設定的上下文視窗上限（tokens）；未設定或自動時為 null。
  final int? contextWindow;

  /// 屬於哪一台連上的其他伺服器（設定的「服务器」）；本機的沒有。頁面收到那台的清單時標上，後端不送。
  final String? server;

  /// 使用的設定 → Agent 配置 ID（未指定或預設為 null）。
  final String? profile;

  /// 開啟此會話的定時任務 ID；一般會話為 null。
  final String? automation;

  /// 執行內核重啟時此會話是否會跟著結束（非保管模式）。
  final bool restartEnds;

  /// 遠端池化執行會話歸屬的主導端執行內核 `backendId`。
  final String? ownerBackendId;

  /// 遠端池化執行會話歸屬的主導端本機專案 ID（在主導端統一側欄中歸入此本機專案底下）。
  final String? ownerProjectId;

  /// 對應的主導端核心池共享 ID（`pool_shares.id`）。
  final String? poolShareId;

  /// 對應的執行端核心池副本 ID（`pool_replicas.id`）。
  final String? poolReplicaId;
  final List<String>? _hooks;
  final Json _raw;

  bool get running => status == 'running';

  /// 啟動時加上的 Tap-Code hook（Claude Code、Codex 才有，見網頁端 agentHooks.ts）；終端與舊的會話沒有（null）。
  List<String>? get hooks => _hooks ?? (_raw['hooks'] is List ? _strings(_raw['hooks']) : null);

  /// 最後輸出的時間（`activity.lastOutputAt`）。
  int? get lastOutputAt => activity?.lastOutputAt;

  /// CLI 發出提醒（鈴聲、通知）的時間（`activity.attention.at`）；看過之後（seenAt 比它晚）就不算。
  int? get attentionAt => activity?.attention?.at;

  /// 按需由已解析欄位組回 JSON（不在記憶體常駐保留原始解碼 Map）。
  Json get raw => toJson();

  Json toJson() => {
    ..._raw,
    'id': id,
    'projectId': projectId,
    'title': title,
    'agent': agent,
    if (executable.isNotEmpty) 'executable': executable,
    if (args.isNotEmpty) 'args': args,
    'createdAt': createdAt,
    'status': status,
    'exitCode': ?exitCode,
    'interruptedAt': ?interruptedAt,
    if (hibernated) 'hibernated': true,
    'terminalTitle': ?terminalTitle,
    'agentSessionId': ?agentSessionId,
    'replaces': ?replaces,
    'parent': ?parent,
    'name': ?name,
    'topic': ?topic,
    'activity': ?activity?.toJson(),
    if (queue.isNotEmpty) 'queue': [for (final item in queue) item.toJson()],
    if (ports.isNotEmpty) 'ports': [for (final item in ports) item.toJson()],
    if (goal != null) 'review': {'goal': goal!.toJson()},
    'seenAt': ?seenAt,
    'pinnedAt': ?pinnedAt,
    'hiddenAt': ?hiddenAt,
    'cli': ?cli?.toJson(),
    'worktree': ?worktree?.toJson(),
    'directory': ?directory,
    'compare': ?compare?.toJson(),
    'origin': ?origin,
    'reviewOf': ?reviewOf,
    if (aside) 'aside': true,
    'teamId': ?teamId,
    'teamName': ?teamName,
    'memberName': ?memberName,
    'teamRole': ?teamRole,
    'approval': ?approval?.toJson(),
    if (pendingApprovalCount > 0) 'pendingApprovalCount': pendingApprovalCount,
    'reconnect': ?reconnect?.toJson(),
    'contextWindow': ?contextWindow,
    'server': ?server,
    'profile': ?profile,
    'automation': ?automation,
    if (restartEnds) 'restartEnds': true,
    'ownerBackendId': ?ownerBackendId,
    'ownerProjectId': ?ownerProjectId,
    'poolShareId': ?poolShareId,
    'poolReplicaId': ?poolReplicaId,
    'hooks': ?hooks,
  };

  Session copyWith({
    String? id,
    String? projectId,
    String? title,
    String? agent,
    String? executable,
    List<String>? args,
    int? createdAt,
    String? status,
    int? exitCode,
    bool clearExitCode = false,
    int? interruptedAt,
    bool clearInterruptedAt = false,
    bool? hibernated,
    String? terminalTitle,
    bool clearTerminalTitle = false,
    String? agentSessionId,
    bool clearAgentSessionId = false,
    String? replaces,
    String? parent,
    String? name,
    bool clearName = false,
    String? topic,
    bool clearTopic = false,
    Activity? activity,
    bool clearActivity = false,
    List<QueuedMessage>? queue,
    List<DevPort>? ports,
    Goal? goal,
    bool clearGoal = false,
    int? seenAt,
    bool clearSeenAt = false,
    int? pinnedAt,
    bool clearPinnedAt = false,
    int? hiddenAt,
    bool clearHiddenAt = false,
    CliState? cli,
    bool clearCli = false,
    Worktree? worktree,
    String? directory,
    bool clearDirectory = false,
    Compare? compare,
    String? origin,
    String? reviewOf,
    bool? aside,
    String? teamId,
    String? teamName,
    String? memberName,
    String? teamRole,
    Approval? approval,
    bool clearApproval = false,
    int? pendingApprovalCount,
    SessionReconnect? reconnect,
    bool clearReconnect = false,
    int? contextWindow,
    bool clearContextWindow = false,
    String? server,
    bool clearServer = false,
    String? profile,
    String? automation,
    bool? restartEnds,
    String? ownerBackendId,
    bool clearOwnerBackendId = false,
    String? ownerProjectId,
    bool clearOwnerProjectId = false,
    String? poolShareId,
    bool clearPoolShareId = false,
    String? poolReplicaId,
    bool clearPoolReplicaId = false,
    List<String>? hooks,
  }) => Session(
    id: id ?? this.id,
    projectId: projectId ?? this.projectId,
    title: title ?? this.title,
    agent: agent ?? this.agent,
    executable: executable ?? this.executable,
    args: args ?? this.args,
    createdAt: createdAt ?? this.createdAt,
    status: status ?? this.status,
    exitCode: clearExitCode ? null : (exitCode ?? this.exitCode),
    interruptedAt: clearInterruptedAt ? null : (interruptedAt ?? this.interruptedAt),
    hibernated: hibernated ?? this.hibernated,
    terminalTitle: clearTerminalTitle ? null : (terminalTitle ?? this.terminalTitle),
    agentSessionId: clearAgentSessionId ? null : (agentSessionId ?? this.agentSessionId),
    replaces: replaces ?? this.replaces,
    parent: parent ?? this.parent,
    name: clearName ? null : (name ?? this.name),
    topic: clearTopic ? null : (topic ?? this.topic),
    activity: clearActivity ? null : (activity ?? this.activity),
    queue: queue ?? this.queue,
    ports: ports ?? this.ports,
    goal: clearGoal ? null : (goal ?? this.goal),
    seenAt: clearSeenAt ? null : (seenAt ?? this.seenAt),
    pinnedAt: clearPinnedAt ? null : (pinnedAt ?? this.pinnedAt),
    hiddenAt: clearHiddenAt ? null : (hiddenAt ?? this.hiddenAt),
    cli: clearCli ? null : (cli ?? this.cli),
    worktree: worktree ?? this.worktree,
    directory: clearDirectory ? null : (directory ?? this.directory),
    compare: compare ?? this.compare,
    origin: origin ?? this.origin,
    reviewOf: reviewOf ?? this.reviewOf,
    aside: aside ?? this.aside,
    teamId: teamId ?? this.teamId,
    teamName: teamName ?? this.teamName,
    memberName: memberName ?? this.memberName,
    teamRole: teamRole ?? this.teamRole,
    approval: clearApproval ? null : (approval ?? this.approval),
    pendingApprovalCount: pendingApprovalCount ?? this.pendingApprovalCount,
    reconnect: clearReconnect ? null : (reconnect ?? this.reconnect),
    contextWindow: clearContextWindow ? null : (contextWindow ?? this.contextWindow),
    server: clearServer ? null : (server ?? this.server),
    profile: profile ?? this.profile,
    automation: automation ?? this.automation,
    restartEnds: restartEnds ?? this.restartEnds,
    ownerBackendId: clearOwnerBackendId ? null : (ownerBackendId ?? this.ownerBackendId),
    ownerProjectId: clearOwnerProjectId ? null : (ownerProjectId ?? this.ownerProjectId),
    poolShareId: clearPoolShareId ? null : (poolShareId ?? this.poolShareId),
    poolReplicaId: clearPoolReplicaId ? null : (poolReplicaId ?? this.poolReplicaId),
    hooks: hooks ?? _hooks,
    raw: _raw,
  );

  /// 只換最後輸出的時間（事件連線的 `output`）。
  Session withOutput(int at) => copyWith(activity: (activity ?? const Activity()).withLastOutputAt(at));
}

/// 標準以外能選的速度：Codex 的 service_tiers（priority 是 Fast），Claude Code 支援快速模式的是 fast。
/// 對應 web/src/cliOptions.ts 的 AgentSpeed。
@immutable
class AgentSpeed {
  const AgentSpeed({required this.id, required this.name, this.description});

  factory AgentSpeed.fromJson(Json json) => AgentSpeed(
    id: _as<String>(json['id']) ?? '',
    name: _as<String>(json['name']) ?? '',
    description: _as<String>(json['description']),
  );

  final String id;
  final String name;
  final String? description;
}

/// 模型支援的一級推理強度。
typedef AgentEffort = ({String id, String? description});

/// 後端問 CLI 自己列出的模型（`GET /agents/<CLI>/models`，跟它的 /model 選單同一份）的一項。
/// Claude Code 的說明寫著別名現在對應的模型（「Opus 5.5 · Best for everyday, complex tasks」）。
/// 對應 web/src/cliOptions.ts 的 AgentModel（後端 server/src/models.rs 的 Model）。
@immutable
class AgentModel {
  const AgentModel({
    required this.id,
    required this.name,
    this.description,
    this.efforts = const [],
    this.defaultEffort,
    this.speeds,
    this.defaultSpeed,
    this.resolved,
    this.contextWindow,
    this.minCliVersion,
    this.observedAt,
  });

  factory AgentModel.fromJson(Json json) => AgentModel(
    id: _as<String>(json['id']) ?? '',
    name: _as<String>(json['name']) ?? '',
    description: _as<String>(json['description']),
    efforts: [
      for (final effort in _list(json['efforts']))
        (id: _as<String>(effort['id']) ?? '', description: _as<String>(effort['description'])),
    ],
    defaultEffort: _as<String>(json['defaultEffort']),
    // 後端在沒有速度時不送這個欄位（網頁端是 undefined）。
    speeds: json['speeds'] is List ? [for (final speed in _list(json['speeds'])) AgentSpeed.fromJson(speed)] : null,
    defaultSpeed: _as<String>(json['defaultSpeed']),
    resolved: _as<String>(json['resolved']),
    contextWindow: switch (_int(json['contextWindow'])) {
      final value? when value > 0 => value,
      _ => null,
    },
    minCliVersion: _as<String>(json['minCliVersion']),
    observedAt: switch (_int(json['observedAt'])) {
      final value? when value > 0 => value,
      _ => null,
    },
  );

  final String id;
  final String name;
  final String? description;
  final List<AgentEffort> efforts;
  final String? defaultEffort;
  final List<AgentSpeed>? speeds;

  /// 不指定時用的速度（Codex 的 default_service_tier）。
  final String? defaultSpeed;

  /// 別名現在對應的模型（Claude Code 的 opus → claude-opus-5-5）。
  final String? resolved;

  /// 模型原生上下文視窗大小（tokens）。
  final int? contextWindow;

  /// 支援此模型所需的最低 CLI 版本（來自 model-manifest.json）。
  final String? minCliVersion;

  /// 最後一次在真實會話裡由 CLI 實際回報的時間戳（毫秒）；未曾實測回報時為 null。
  final int? observedAt;
}

/// 公開靜態模型清單（`model-manifest.json`）的同步狀態。
@immutable
class AgentModelsManifest {
  const AgentModelsManifest({
    this.version = 1,
    this.synced = false,
    this.autoSync = true,
    this.updatedAt = '',
    this.builtinUpdatedAt = '',
    this.syncedAt,
    this.source = '',
    this.customUrl = false,
    this.count = 0,
  });

  factory AgentModelsManifest.fromJson(Json json) => AgentModelsManifest(
    version: _int(json['version']) ?? 1,
    synced: json['synced'] == true,
    autoSync: json['autoSync'] != false,
    updatedAt: _as<String>(json['updatedAt']) ?? '',
    builtinUpdatedAt: _as<String>(json['builtinUpdatedAt']) ?? '',
    syncedAt: _int(json['syncedAt']),
    source: _as<String>(json['source']) ?? '',
    customUrl: json['customUrl'] == true,
    count: _int(json['count']) ?? 0,
  );

  final int version;
  final bool synced;
  final bool autoSync;
  final String updatedAt;
  final String builtinUpdatedAt;
  final int? syncedAt;
  final String source;
  final bool customUrl;
  final int count;
}

/// 模型清單來源與快取中繼資訊（`GET /agents/{id}/models` 的 `meta`）。
@immutable
class AgentModelsMeta {
  const AgentModelsMeta({
    this.source = 'local',
    this.updatedAt,
    this.cachedCount = 0,
    this.observedCount = 0,
    this.customModels = const [],
    this.isRelay = false,
    this.endpoint,
    this.manifest,
  });

  factory AgentModelsMeta.fromJson(Json json) => AgentModelsMeta(
    source: _as<String>(json['source']) ?? 'local',
    updatedAt: _int(json['updatedAt']),
    cachedCount: _int(json['cachedCount']) ?? 0,
    observedCount: _int(json['observedCount']) ?? 0,
    customModels: [
      for (final item in (json['customModels'] is List ? json['customModels'] as List : const []))
        if (item is String && item.trim().isNotEmpty) item.trim(),
    ],
    isRelay: json['isRelay'] == true,
    endpoint: _as<String>(json['endpoint']),
    manifest: _parse(json['manifest'], AgentModelsManifest.fromJson),
  );

  final String source;
  final int? updatedAt;
  final int cachedCount;
  final int observedCount;
  final List<String> customModels;
  final bool isRelay;
  final String? endpoint;
  final AgentModelsManifest? manifest;
}

/// 不指定時用的設定（網頁端 AgentModels 的 `default`；Dart 的 default 是保留字）。
@immutable
class AgentDefaults {
  const AgentDefaults({this.model, this.modelName, this.effort, this.speed, this.contextWindow});

  factory AgentDefaults.fromJson(Json json) => AgentDefaults(
    model: _as<String>(json['model']),
    modelName: _as<String>(json['modelName']),
    effort: _as<String>(json['effort']),
    speed: _as<String>(json['speed']),
    contextWindow: switch (_int(json['contextWindow'])) {
      final value? when value > 0 => value,
      _ => null,
    },
  );

  final String? model;
  final String? modelName;
  final String? effort;

  /// 不指定時的速度：fast、standard；沒寫是照模型自己的。
  final String? speed;

  /// CLI 預設設定的上下文視窗大小（tokens）。
  final int? contextWindow;
}

/// `GET /agents/<CLI>/models` 的回應：模型清單，附上不指定時用的設定與本機快取來源中繼資訊。
@immutable
class AgentModels {
  const AgentModels({this.models = const [], this.defaults, this.meta});

  factory AgentModels.fromJson(Json json) => AgentModels(
    models: [for (final model in _list(json['models'])) AgentModel.fromJson(model)],
    defaults: _parse(json['default'] ?? json['defaults'], AgentDefaults.fromJson),
    meta: _parse(json['meta'], AgentModelsMeta.fromJson),
  );

  final List<AgentModel> models;
  final AgentDefaults? defaults;
  final AgentModelsMeta? meta;
}
