// 設定 → Agent 的「安装」與「检测本机的 Agent」、「添加 CLI」的範本（後端見 server/src/agents/install.rs）：Claude Code、
// Codex 找不到時照它們的安裝方式安裝（官方的安裝程式或 npm），先檢查必備的元件；Node.js 沒有或太舊時由你決定要不要讓
// Tap-Code 下載官方的 LTS（放在它的資料目錄，不動系統的 Node）。偵測列出每個認得的 CLI 在這台機器上的位置與版本。
// 對應 web/src/agentInstall.ts（InstallRequirement、InstallWay、InstallJob、InstallPlan、DetectedAgent 與那幾個純函式）與
// web/src/agentLaunch.ts 的 AgentPreset。畫面在 lib/pages/settings/agent_install.dart、detect_agents_sheet.dart、
// add_agent_sheet.dart。
T? _as<T>(Object? value) => value is T ? value : null;

String? _text(Object? value) => value is String && value.isNotEmpty ? value : null;

/// 安裝方式：`script`（官方的安裝程式）、`npm`。
typedef InstallMethod = String;

/// 一個必備的元件：找不找得到、版本夠不夠新（node 有 need：最低的主版本）。
class InstallRequirement {
  const InstallRequirement({required this.name, required this.ok, this.path, this.version, this.need});

  factory InstallRequirement.fromJson(Map<String, dynamic> json) => InstallRequirement(
    name: _as<String>(json['name']) ?? '',
    ok: json['ok'] == true,
    path: _text(json['path']),
    version: _text(json['version']),
    need: switch (_as<num>(json['need'])?.toInt()) {
      final need? when need != 0 => need,
      _ => null,
    },
  );

  /// `curl`、`wget`、`bash`、`node`、`npm`。
  final String name;
  final bool ok;
  final String? path;
  final String? version;
  final int? need;
}

/// 一種安裝方式在這台機器上能不能用、會跑什麼命令。
class InstallWay {
  const InstallWay({required this.method, required this.command, required this.requirements, required this.ready});

  factory InstallWay.fromJson(Map<String, dynamic> json) => InstallWay(
    method: _as<String>(json['method']) ?? '',
    command: _as<String>(json['command']) ?? '',
    requirements: [
      for (final item in _as<List>(json['requirements']) ?? const [])
        if (item is Map) InstallRequirement.fromJson(item.cast<String, dynamic>()),
    ],
    ready: json['ready'] == true,
  );

  final InstallMethod method;
  final String command;
  final List<InstallRequirement> requirements;
  final bool ready;
}

/// 安裝、下載 Node.js 的工作跑到哪裡（跟更新共用格式）。
class InstallJob {
  const InstallJob({required this.running, this.ok, this.output, this.after, this.finishedAt});

  factory InstallJob.fromJson(Map<String, dynamic> json) => InstallJob(
    running: json['running'] == true,
    ok: _as<bool>(json['ok']),
    output: _text(json['output']),
    after: _text(json['after']),
    finishedAt: switch (_as<num>(json['finishedAt'])?.toInt()) {
      final at? when at != 0 => at,
      _ => null,
    },
  );

  final bool running;
  final bool? ok;
  final String? output;
  final String? after;
  final int? finishedAt;
}

InstallJob? _job(Object? value) => value is Map ? InstallJob.fromJson(value.cast<String, dynamic>()) : null;

/// `GET /agents/{id}/install`。
class InstallPlan {
  const InstallPlan({this.available = false, this.methods = const [], this.nodeOffer, this.job, this.nodeJob});

  factory InstallPlan.fromJson(Map<String, dynamic> json) => InstallPlan(
    available: json['available'] == true,
    methods: [
      for (final item in _as<List>(json['methods']) ?? const [])
        if (item is Map) InstallWay.fromJson(item.cast<String, dynamic>()),
    ],
    nodeOffer: _text(json['nodeOffer']),
    job: _job(json['job']),
    nodeJob: _job(json['nodeJob']),
  );

  final bool available;
  final List<InstallWay> methods;

  /// npm 那一種缺 Node.js 時：可以下載的最新 LTS（查不到時沒有）。
  final String? nodeOffer;
  final InstallJob? job;
  final InstallJob? nodeJob;

  /// 換上剛讀到的 Node.js 下載工作（`POST /system/node` 回的）。
  InstallPlan withNodeJob(InstallJob? next) =>
      InstallPlan(available: available, methods: methods, nodeOffer: nodeOffer, job: job, nodeJob: next);
}

/// 「检测本机的 Agent」的一項（`POST /agents/detect`）。
class DetectedAgent {
  const DetectedAgent({
    required this.id,
    required this.name,
    required this.command,
    required this.builtin,
    required this.added,
    this.using,
    this.installable = false,
    this.install,
    this.found = const [],
  });

  factory DetectedAgent.fromJson(Map<String, dynamic> json) => DetectedAgent(
    id: _as<String>(json['id']) ?? '',
    name: _as<String>(json['name']) ?? '',
    command: _as<String>(json['command']) ?? '',
    builtin: json['builtin'] == true,
    added: json['added'] == true,
    using: _text(json['using']),
    installable: json['installable'] == true,
    install: _text(json['install']),
    found: [
      for (final item in _as<List>(json['found']) ?? const [])
        if (item is Map) (path: _as<String>(item['path']) ?? '', version: _text(item['version'])),
    ],
  );

  final String id;
  final String name;
  final String command;

  /// 接好的 CLI（Claude Code、Codex）；其他是加 CLI 的範本。
  final bool builtin;
  final bool added;

  /// Tap-Code 現在用的那一份。
  final String? using;

  /// 可以在設定頁直接安裝（Claude Code、Codex）。
  final bool installable;

  /// 範本的安裝命令（找不到時顯示）。
  final String? install;
  final List<({String path, String? version})> found;
}

/// 加 CLI 時列出的範本（`GET /agents/presets`）：這台機器找不找得到、加過了沒有。
class AgentPreset {
  const AgentPreset({
    required this.id,
    required this.name,
    required this.command,
    required this.note,
    required this.install,
    required this.installed,
    required this.added,
  });

  factory AgentPreset.fromJson(Map<String, dynamic> json) => AgentPreset(
    id: _as<String>(json['id']) ?? '',
    name: _as<String>(json['name']) ?? '',
    command: _as<String>(json['command']) ?? '',
    note: _as<String>(json['note']) ?? '',
    install: _as<String>(json['install']) ?? '',
    installed: json['installed'] == true,
    added: json['added'] == true,
  );

  final String id;
  final String name;
  final String command;
  final String note;

  /// 怎麼安裝（找不到程序時顯示）。
  final String install;
  final bool installed;
  final bool added;
}

/// 名稱的第一個字當圖示（大寫；`[...name][0]?.toUpperCase()`）。
String markOf(String name) => name.runes.isEmpty ? '' : String.fromCharCode(name.runes.first).toUpperCase();

/// 中斷這一輪用的鍵（加 CLI、改命令時的分段選擇）。
const interrupts = [('escape', 'Esc'), ('control', 'Ctrl+C')];

/// 安裝方式的名稱。
String methodLabel(InstallMethod method) => method == 'script' ? '官方安装程序' : 'npm';

/// 安裝方式的說明（一句話）。
String methodNote(InstallWay way, String name) {
  if (way.method == 'script') return '$name 官方提供的安装程序，不需要 Node.js。';
  final need = way.requirements.where((item) => item.name == 'node').firstOrNull?.need;
  return '以 npm 全局安装${need != null ? '，需要 Node.js $need 或更新的版本' : ''}。';
}

/// 必備元件的一行：找到的寫名稱與版本，沒找到、太舊的寫清楚。
String requirementText(InstallRequirement item) {
  final need = item.need != null ? '（需要 ${item.need} 或更新的版本）' : '';
  switch (item.name) {
    case 'node':
      if (item.path == null) return '未找到 Node.js$need';
      if (item.version == null) return '无法读取 Node.js 的版本$need';
      return item.ok ? 'Node.js ${item.version}' : 'Node.js ${item.version}，版本过旧$need';
    case 'curl':
      return item.ok ? 'curl' : '未找到 curl 或 wget';
    default:
      return item.ok ? item.name : '未找到 ${item.name}';
  }
}

/// 預設選哪一種：第一個能用的，都不能用時第一個。
InstallMethod? defaultMethod(InstallPlan plan) =>
    (plan.methods.where((way) => way.ready).firstOrNull ?? plan.methods.firstOrNull)?.method;

/// 這種方式缺的是 Node.js（沒有或太舊）：要問要不要下載。
InstallRequirement? nodeShort(InstallWay? way) =>
    way?.requirements.where((item) => item.name == 'node' && !item.ok).firstOrNull;

/// 問要不要下載 Node.js 的那一句。
String nodeQuestion(InstallRequirement missing, [String? offer]) {
  final version = offer != null && offer.isNotEmpty ? 'Node.js $offer（LTS）' : '最新的 Node.js LTS';
  final now = missing.path == null
      ? '执行机器上没有 Node.js'
      : missing.version != null
      ? '执行机器上的 Node.js 为 ${missing.version}，低于所需的 ${missing.need}'
      : '无法读取执行机器上 Node.js 的版本';
  return '$now。是否由 Tap-Code 下载 $version？';
}

/// 偵測結果的一項：找到的那幾份裡，Tap-Code 正在用的排在最前面（其餘的照原來的順序）。
List<({String path, String? version})> foundCopies(DetectedAgent entry) {
  final using = entry.using;
  if (using == null) return entry.found;
  return [
    for (final copy in entry.found)
      if (copy.path == using) copy,
    for (final copy in entry.found)
      if (copy.path != using) copy,
  ];
}
