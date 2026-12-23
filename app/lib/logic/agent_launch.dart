// 設定 → Agent 改了之後的重新連接：會話走到哪一步、提示寫什麼、忽略的是哪一次。對應 web/src/agentLaunch.ts 的
// reconnectPhase、staleReason、reconnectKey、staleSessions、reconnectDismissed、dismissReconnect、reconnectStatus，以及
// web/src/ReconnectNote.tsx 寫的字與按鈕（[reconnectText]、[reconnectActions]）。畫面在
// lib/pages/session/reconnect_note.dart。
// 還沒搬的：環境變數、啟動參數與配置（EnvVar、Profile、parseArgs…）與它們的接口，做設定 → Agent 時再搬。
import 'dart:math';

import '../api/models.dart';
import 'format.dart' show onlyBackgroundShells, waitingBackgroundAgents;

/// 會話在重新連接上走到哪裡（只看執行中的）：
/// - ready：Agent 設定改了、還在用舊的，這一輪做完了，可以現在重新連接；
/// - working：還在工作（工作中、等子代理、等你），做完才能重新連接；
/// - pending：排定了，這一輪做完就由後端自己做；
/// - held：排定了、這一輪也做完了，只是後台還有命令在跑，或 CLI 的輸入框裡還有沒送出的字（重新連接會一起結束、
///   丟掉它們，要你按）；
/// - running：正在重新連接；
/// - failed：上一次沒成功（還在跑，可以再試）。
enum ReconnectPhase { ready, working, pending, held, running, failed }

bool _has(String? value) => value != null && value.isNotEmpty;

ReconnectPhase? reconnectPhase(Session session) {
  final reconnect = session.reconnect;
  if (reconnect == null || session.status != 'running') return null;
  if (reconnect.running) return ReconnectPhase.running;
  final cli = session.cli;
  final done = cli?.state == 'idle' || onlyBackgroundShells(cli);
  if (reconnect.pending) {
    return done && (cli!.shells || cli.tasks.isNotEmpty || reconnect.typing)
        ? ReconnectPhase.held
        : ReconnectPhase.pending;
  }
  if (_has(reconnect.error)) return ReconnectPhase.failed;
  if (!_has(reconnect.config) && reconnect.updated == null) return null;
  return done ? ReconnectPhase.ready : ReconnectPhase.working;
}

/// 這幾個會話為什麼要重新連接：CLI 更新了（還在用舊版本）、Agent 的設定改了，或兩種都有。
enum StaleReason { version, config, both }

/// 設定頁照它寫「仍在使用旧版本」或「仍在使用旧的配置」。
StaleReason staleReason(List<Session> sessions) {
  final updated = sessions.any((session) => session.reconnect?.updated != null);
  final config = sessions.any((session) => _has(session.reconnect?.config));
  return updated && config
      ? StaleReason.both
      : updated
      ? StaleReason.version
      : StaleReason.config;
}

/// 忽略提示時記住的是哪一次：設定改了是那時的設定，CLI 更新了是新的版本。
String? reconnectKey(Session session) {
  final reconnect = session.reconnect;
  if (_has(reconnect?.config)) return reconnect!.config;
  if (reconnect?.updated case final updated?) return 'updated:${updated.to ?? ''}';
  return null;
}

/// 還在用舊設定（或排定了、正在做）的執行中會話；`agent` 只看那個 CLI。附屬終端、隱藏的不算。
List<Session> staleSessions(List<Session> sessions, [String? agent]) => [
  for (final session in sessions)
    if (!_has(session.parent) &&
        (session.hiddenAt ?? 0) == 0 &&
        (!_has(agent) || session.agent == agent) &&
        reconnectPhase(session) != null)
      session,
];

/// 忽略了哪一次的提示最多記幾個會話（每台裝置各自記住，存在偏好裡）。
const reconnectDismissLimit = 50;

/// 這一次（這個設定、這個版本）的提示忽略過了：[dismissed] 是記著的「會話 → 那時的設定」。設定又改了就再提示。
bool reconnectDismissed(Map<String, String> dismissed, Session session) {
  final config = reconnectKey(session);
  return _has(config) && dismissed[session.id] == config;
}

/// 記下忽略了這一次：傳回新的記錄（這個會話移到最後，只留最近的 [reconnectDismissLimit] 個）。
Map<String, String> dismissReconnect(Map<String, String> dismissed, Session session) {
  final config = reconnectKey(session);
  if (!_has(config)) return dismissed;
  final entries = [
    for (final entry in dismissed.entries)
      if (entry.key != session.id) entry,
    MapEntry(session.id, config!),
  ];
  return Map.fromEntries(entries.skip(max(0, entries.length - reconnectDismissLimit)));
}

/// 設定頁那份清單裡每個會話的狀態：這一刻在做什麼、排定了之後會怎樣。
String reconnectStatus(Session session) {
  final cli = session.cli;
  return switch (reconnectPhase(session)) {
    ReconnectPhase.ready =>
      (cli?.shells ?? false)
          ? '空闲，后台仍有命令在运行'
          : (session.reconnect?.typing ?? false)
          ? '空闲，输入框里有尚未发送的文字'
          : '空闲',
    ReconnectPhase.working =>
      waitingBackgroundAgents(cli)
          ? '等待子代理完成'
          : cli?.state == 'waiting'
          ? '在等你'
          : '工作中',
    ReconnectPhase.pending => (cli?.state == 'idle' || onlyBackgroundShells(cli)) ? '即将重新连接…' : '这一轮完成后重新连接',
    ReconnectPhase.held =>
      ((session.cli?.shells ?? false) || (session.cli?.tasks.isNotEmpty ?? false))
          ? '后台仍有命令在运行，请在会话里决定'
          : '输入框里有尚未发送的文字，请在会话里决定',
    ReconnectPhase.running => '正在重新连接…',
    ReconnectPhase.failed => '重新连接失败：${session.reconnect?.error}',
    null => '',
  };
}

/// 輸入卡上方的提示寫的字（ReconnectNote.tsx 的 text）：前面加粗的一句與後面接著的。[name] 是 CLI 的名稱
/// （「Claude Code」）；[busy] 是這台剛按了重新連接、還沒回來；[error] 是這台按了之後沒成功的原因。
({String lead, String rest}) reconnectText(
  Session session,
  ReconnectPhase phase, {
  required String name,
  bool busy = false,
  String error = '',
  String? pendingTarget,
}) {
  final reconnect = session.reconnect;
  final updated = reconnect?.updated;
  final (from, to) = (updated?.from, updated?.to);
  // CLI 更新了（還在用舊版本）或 Agent 的配置改了：提示寫哪一個。
  final version = updated != null && !_has(reconnect?.config);
  final reason = version ? '$name 已更新${_has(to) ? '到 $to' : ''}' : 'Agent 配置已更改';
  final fresh = version ? '改用新版本' : '改用新的配置';
  final target = pendingTarget?.trim() ?? '';
  final shells = (session.cli?.shells ?? false) || (session.cli?.tasks.isNotEmpty ?? false);
  if (phase == ReconnectPhase.running || busy) return (lead: '正在重新连接…', rest: '');
  if (error.isNotEmpty) return (lead: '重新连接失败', rest: '：$error');
  return switch (phase) {
    ReconnectPhase.failed => (lead: '重新连接失败', rest: '：${reconnect?.error ?? ''}'),
    ReconnectPhase.pending =>
      target.isNotEmpty
          ? (session.cli?.state == 'idle' || onlyBackgroundShells(session.cli))
                ? (lead: '即将切换到 $target', rest: '，重新连接后继续这段对话')
                : (lead: '当前回合结束后切换到 $target', rest: '，不打断当前的工作')
          : (session.cli?.state == 'idle' || onlyBackgroundShells(session.cli))
          ? (lead: '即将重新连接', rest: '，$fresh并继续这段对话')
          : (lead: '这一轮完成后重新连接', rest: '，不打断当前的工作，$fresh并继续这段对话'),
    ReconnectPhase.held =>
      shells
          ? (lead: '这一轮已完成', rest: '，后台仍有命令在运行：重新连接将一并结束这些命令')
          : (lead: '这一轮已完成', rest: '，输入框里有尚未发送的文字：发送或清除后自动重新连接，现在重新连接会丢失这些文字'),
    ReconnectPhase.working => (lead: reason, rest: '：正在工作，这一轮完成后才能重新连接'),
    _ => (
      lead: reason,
      rest:
          '：${version ? '此会话仍在使用${_has(from) ? ' $from' : '旧版本'}' : '此会话仍在使用旧的配置'}'
          '，重新连接后$fresh并继续这段对话'
          '${shells ? '；后台运行的命令将一并结束' : ''}'
          '${(reconnect?.typing ?? false) ? '；输入框里尚未发送的文字会丢失' : ''}',
    ),
  };
}

/// 提示右邊的按鈕（ReconnectNote.tsx 的 dock-note-actions）：重新連接那一顆的字（「重新连接」「现在重新连接」「重试」
/// 「完成后重新连接」，沒有是 null）、能不能取消排定的、能不能忽略這一次。正在重新連接時沒有按鈕。
({String? reconnect, bool cancel, bool dismiss}) reconnectActions(
  Session session,
  ReconnectPhase phase, {
  bool busy = false,
  String error = '',
}) {
  if (phase == ReconnectPhase.running || busy) return (reconnect: null, cancel: false, dismiss: false);
  final label = switch (phase) {
    ReconnectPhase.ready || ReconnectPhase.failed || ReconnectPhase.held =>
      phase == ReconnectPhase.failed || error.isNotEmpty
          ? '重试'
          : phase == ReconnectPhase.held
          ? '现在重新连接'
          : '重新连接',
    ReconnectPhase.working => '完成后重新连接',
    _ => null,
  };
  return (
    reconnect: label,
    cancel: phase == ReconnectPhase.pending || phase == ReconnectPhase.held,
    dismiss: (phase == ReconnectPhase.ready || phase == ReconnectPhase.working) && reconnectKey(session) != null,
  );
}

// ---------------------------------------------------------------------------------------------------------------------
// 設定 → Agent 的幾組配置：環境變數、啟動參數的文字讀寫，與測試連線的結果（web/src/agentLaunch.ts 的 EnvVar、Profile、
// ProfileTest、testSummary、modelsLine、envText、parseEnv、quoteArg、argsText、parseArgs）。請求本身在畫面那邊送
// （lib/pages/settings/profile_sheet.dart 的 ProfileApi）。

/// 一個環境變數。
typedef EnvVar = ({String name, String value});

/// 一組配置的全部內容（`/agents/{id}/profiles/{profile}`，含環境變數的值）。
class Profile {
  const Profile({
    this.id,
    required this.name,
    this.env = const [],
    this.args = const [],
    this.model,
    this.effort,
    this.mode,
    this.accountId,
  });

  factory Profile.fromJson(Json json) {
    String? text(String key) => json[key] is String ? json[key] as String : null;
    return Profile(
      id: text('id'),
      name: text('name') ?? '',
      env: [
        if (json['env'] is List)
          for (final item in json['env'] as List)
            if (item is Map)
              (
                name: item['name'] is String ? item['name'] as String : '',
                value: item['value'] is String ? item['value'] as String : '',
              ),
      ],
      args: [
        if (json['args'] is List)
          for (final item in json['args'] as List)
            if (item is String) item,
      ],
      model: text('model'),
      effort: text('effort'),
      mode: text('mode'),
      accountId: text('accountId'),
    );
  }

  final String? id;
  final String name;
  final List<EnvVar> env;
  final List<String> args;

  /// 新會話的預設模型、思考強度、審批模式（沒有是跟著 CLI 自己的）。
  final String? model;
  final String? effort;
  final String? mode;

  /// 綁定的本機帳號：「使用此配置」時立即換成這個帳號；沒有是沿用目前的登入。
  final String? accountId;

  /// 送給後端的寫法（沒設的預設值寫 null）。綁定的帳號沒有時不寫這一欄：後端照「沒有」存（解除綁定），不認得這一欄的
  /// 舊後端也不受影響。
  Json toJson() => {
    'name': name,
    'env': [
      for (final item in env) {'name': item.name, 'value': item.value},
    ],
    'args': args,
    'model': model,
    'effort': effort,
    'mode': mode,
    'accountId': ?accountId,
  };
}

/// 用某一組配置測試連線的結果（不送任何內容給模型）：連不連得上、連到哪裡、有哪些模型。
class ProfileTest {
  const ProfileTest({required this.ok, required this.text, this.ms = 0, this.endpoint, this.models, this.warning});

  factory ProfileTest.fromJson(Json json) => ProfileTest(
    ok: json['ok'] == true,
    text: json['text'] is String ? json['text'] as String : '',
    ms: json['ms'] is num ? json['ms'] as num : 0,
    endpoint: json['endpoint'] is String ? json['endpoint'] as String : null,
    models: json['models'] is List
        ? [
            for (final item in json['models'] as List)
              if (item is String) item,
          ]
        : null,
    warning: json['warning'] is String ? json['warning'] as String : null,
  );

  final bool ok;
  final String text;
  final num ms;

  /// 連到哪裡（主機）。
  final String? endpoint;

  /// 供應者（或 CLI 自己的清單）列出的模型。
  final List<String>? models;

  /// 能用但要注意的（要使用的模型不在清單裡、尚未確認密鑰）。
  final String? warning;
}

/// 測試結果的主要一行：結果、主機、用時（失敗的照錯誤寫）。
String testSummary(ProfileTest result) {
  final seconds = result.ms > 0 ? '${(result.ms / 1000).toStringAsFixed(1)} 秒' : '';
  return [result.text, result.endpoint ?? '', result.ok ? seconds : ''].where((part) => part.isNotEmpty).join(' · ');
}

/// 可用模型那一行：最多寫出 [limit] 個，其餘寫「等」；沒有清單時是 null。
String? modelsLine(List<String>? models, [int limit = 8]) {
  if (models == null || models.isEmpty) return null;
  final shown = models.take(limit).join('、');
  return '可用模型（${models.length}）：$shown${models.length > limit ? ' 等' : ''}';
}

/// 環境變數的名稱：英文字母、數字與 _，不能以數字開頭。
final envName = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

/// 被成對的引號包著（`"…"`、`'…'`）。
bool _wrapped(String value) =>
    value.length >= 2 && (value.startsWith('"') || value.startsWith("'")) && value.endsWith(value[0]);

/// 值兩邊有空白、或本身就被成對的引號包著：寫出來時再包一層，讀回來才一樣。
String _envValue(String value) {
  if (value == value.trim() && !_wrapped(value)) return value;
  return value.contains("'") ? '"$value"' : "'$value'";
}

/// 環境變數寫成一行一個「名稱=值」。
String envText(List<EnvVar> env) => [for (final item in env) '${item.name}=${_envValue(item.value)}'].join('\n');

final _lines = RegExp(r'\r?\n');
final _export = RegExp(r'^export\s+');

/// 讀回「名稱=值」（跟 .env 檔一樣）：空行與 # 開頭的行不算，前面的 export 拿掉，值兩邊的空白與一對引號拿掉。寫錯的那
/// 一行說明是第幾行。
({List<EnvVar> env, String? error}) parseEnv(String text) {
  final env = <EnvVar>[];
  final lines = text.split(_lines);
  for (var index = 0; index < lines.length; index++) {
    final line = lines[index].trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final body = line.replaceFirst(_export, '');
    final at = body.indexOf('=');
    final where = '第 ${index + 1} 行';
    if (at <= 0) return (env: env, error: '$where要写成「名称=值」');
    final name = body.substring(0, at).trim();
    if (!envName.hasMatch(name)) return (env: env, error: '$where的名称只能用英文字母、数字和下划线，不能以数字开头');
    if (env.any((item) => item.name == name)) return (env: env, error: '$name 写了两次');
    var value = body.substring(at + 1).trim();
    if (_wrapped(value)) value = value.substring(1, value.length - 1);
    env.add((name: name, value: value));
  }
  return (env: env, error: null);
}

final _plainArg = RegExp(r'^[\w@%+=:,./-]+$');

/// 一個參數照 shell 的寫法寫出來：有空白、引號這類字元的用單引號包起來。
String quoteArg(String arg) {
  if (_plainArg.hasMatch(arg)) return arg;
  return "'${arg.replaceAll("'", r"'\''")}'";
}

/// 啟動參數寫成幾行：每個選項（- 開頭）起一行，它的值接在同一行（例如 `--add-dir /data`）。
String argsText(List<String> args) {
  final lines = <List<String>>[];
  for (final arg in args) {
    if (arg.startsWith('-') || lines.isEmpty) lines.add([]);
    lines.last.add(quoteArg(arg));
  }
  return [for (final line in lines) line.join(' ')].join('\n');
}

final _space = RegExp(r'\s');

/// 一行照 shell 的規矩拆開：空白分開，單引號裡照原樣，雙引號與引號外可以用 \ 跳脫。引號沒配對時是 null。
List<String>? _splitLine(String line) {
  final out = <String>[];
  final current = StringBuffer();
  var started = false;
  String? quote;
  for (var index = 0; index < line.length; index++) {
    final char = line[index];
    if (quote == "'") {
      if (char == "'") {
        quote = null;
      } else {
        current.write(char);
      }
      continue;
    }
    if (quote == '"') {
      if (char == '"') {
        quote = null;
      } else if (char == r'\' && index + 1 < line.length && r'"\$`'.contains(line[index + 1])) {
        current.write(line[++index]);
      } else {
        current.write(char);
      }
      continue;
    }
    if (char == "'" || char == '"') {
      quote = char;
      started = true;
    } else if (char == r'\' && index + 1 < line.length) {
      current.write(line[++index]);
      started = true;
    } else if (_space.hasMatch(char)) {
      if (started) out.add(current.toString());
      current.clear();
      started = false;
    } else {
      current.write(char);
      started = true;
    }
  }
  if (quote != null) return null;
  if (started) out.add(current.toString());
  return out;
}

/// 讀回啟動參數：照終端裡的寫法，一行可以寫一組；空行與 # 開頭的行不算。
({List<String> args, String? error}) parseArgs(String text) {
  final args = <String>[];
  final lines = text.split(_lines);
  for (var index = 0; index < lines.length; index++) {
    final line = lines[index].trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final parts = _splitLine(line);
    if (parts == null) return (args: args, error: '第 ${index + 1} 行的引号没有配对');
    args.addAll(parts);
  }
  if (args.isNotEmpty && args.first.isNotEmpty && !args.first.startsWith('-')) {
    return (args: args, error: '启动参数要从选项开始（以 - 开头），例如 --add-dir');
  }
  return (args: args, error: null);
}
