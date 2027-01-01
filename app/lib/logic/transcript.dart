// CLI 自己寫下的對話紀錄（後端已正規化成事件），整理成對話視圖的時間軸。對應 web/src/transcript.ts，逐行搬過來；測試在
// test/logic/transcript_test.dart（搬自 web/src/transcript.test.ts 與 timelineIncremental.test.ts）。
// 只讀：顯示的內容全部來自 CLI 的紀錄檔，Tap-Code 不產生任何訊息。
//
// 跟網頁端的對照：
// - 聯合型別（TranscriptEvent、Item、Step、StepEntry）是 sealed class，一種一個子類別；項目的 `type` 是 ItemType，名稱
//   跟網頁端的字串一樣（`item.type.name`）。
// - 網頁端寫 `?:` 的欄位這裡是可為空的，null 就是網頁端的 undefined。建時間線時會改的欄位（連續的思考併成一行、工具接上
//   結果與晚到的說明、收尾列補上增刪行數、任務改狀態）不是 final。
// - 網頁端用 `===` 比的是不是同一個物件（沿用上一次的項目、事件接在同一個陣列後面）：這裡用 identical，事件與項目都不
//   覆寫 ==。小的值（摺疊、計畫、思考的段落）是 record，比的是內容。
// - JS 的 `||`、`if (x)` 把空字串與 0 當成沒有：照樣寫成 isNotEmpty、!= 0。
// - TOOL_LABELS、toolLabel 先搬到了 tools.dart（會話欄先用到），這裡轉出去，不另寫一份。
import 'dart:math';

import '../api/models.dart' show Json;

export 'tools.dart' show toolLabel;

T? _as<T>(Object? value) => value is T ? value : null;

int? _int(Object? value) => value is num ? value.toInt() : null;

double? _double(Object? value) => value is num ? value.toDouble() : null;

String _string(Object? value) => value is String ? value : '';

Json? _map(Object? value) => value is Map ? value.cast<String, dynamic>() : null;

/// 是物件才照 [parse] 讀，不是（沒有、null）就是 null。
R? _parse<R>(Object? value, R? Function(Json json) parse) {
  final map = _map(value);
  return map == null ? null : parse(map);
}

List<Json> _list(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item is Map) item.cast<String, dynamic>(),
];

/// 選填的字串清單：沒有時是 null（網頁端的 undefined），不是空的清單。
List<String>? _strings(Object? value) => value is List
    ? [
        for (final item in value)
          if (item is String) item,
      ]
    : null;

/// JS 的 `value || fallback`（字串）：空字串也換成 fallback。
String _or(String? value, String fallback) => value != null && value.isNotEmpty ? value : fallback;

/// 數字照 JS 的寫法轉成字串：整數不帶小數點（JS 的 `${1}` 是「1」，Dart 的 1.0 是「1.0」）。
String _number(num value) =>
    value is double && value.isFinite && value.abs() < 1e18 && value == value.truncateToDouble()
    ? '${value.toInt()}'
    : '$value';

/// JS 的 Math.round：剛好一半時往正無限大進位（Dart 的 round 是遠離 0，負數的一半會差 1）。
int _round(num value) {
  final down = value.floor();
  return value - down >= 0.5 ? down + 1 : down;
}

class Hunk {
  Hunk({
    required this.oldStart,
    required this.oldLines,
    required this.newStart,
    required this.newLines,
    required this.lines,
  });

  factory Hunk.fromJson(Json json) => Hunk(
    oldStart: _int(json['oldStart']) ?? 0,
    oldLines: _int(json['oldLines']) ?? 0,
    newStart: _int(json['newStart']) ?? 0,
    newLines: _int(json['newLines']) ?? 0,
    lines: _strings(json['lines']) ?? [],
  );

  final int oldStart;
  final int oldLines;
  final int newStart;
  final int newLines;
  final List<String> lines;
}

/// 後端在對話紀錄事件上標明的附帶前言與正文分界。
class MessagePreface {
  const MessagePreface({required this.kinds, this.bodyStart, required this.body});

  /// 附帶前言包含的段落種類（依出現順序）：`briefing`、`role`、`role_update`、`rules`、`rules_update`、`notice`。
  final List<String> kinds;

  /// 正文在事件 `text` 中的起始位置（UTF-16 碼元偏移，與 Dart `String.substring` 一致）；
  /// 無法對齊時為 null，正文顯示一律以 [body] 為準。
  final int? bodyStart;

  /// 去除前言後的實際正文（僅傳圖片時為空字串）。
  final String body;

  static MessagePreface? fromJson(Json json) {
    final body = json['body'];
    if (body is! String) return null;
    final rawStart = json['bodyStart'];
    return MessagePreface(
      kinds: List<String>.unmodifiable(_strings(json['kinds']) ?? const []),
      bodyStart: rawStart is int && rawStart >= 0 ? rawStart : null,
      body: body,
    );
  }

  /// 供時間軸指紋與輪次導覽快取比對用的穩定簽名。
  String get sig => '${kinds.join(',')}|${bodyStart ?? ''}|${body.length}|${body.hashCode}';

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! MessagePreface) return false;
    if (bodyStart != other.bodyStart || body != other.body || kinds.length != other.kinds.length) return false;
    for (var i = 0; i < kinds.length; i++) {
      if (kinds[i] != other.kinds[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(Object.hashAll(kinds), bodyStart, body);
}

/// 後端在 `origin.sections` 給出的單一自動發送段落範圍（UTF-16 碼元偏移）。
class MessageSection {
  const MessageSection({required this.kind, required this.start, required this.end});

  final String kind;
  final int start;
  final int end;

  static MessageSection? fromJson(Json json) {
    final kind = _as<String>(json['kind']);
    final start = _int(json['start']);
    final end = _int(json['end']);
    if (kind == null || kind.isEmpty || start == null || end == null || start < 0 || end <= start) return null;
    return MessageSection(kind: kind, start: start, end: end);
  }

  /// 供時間軸指紋與輪次導覽快取比對用的穩定簽名。
  String get sig => '$kind:$start-$end';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MessageSection && kind == other.kind && start == other.start && end == other.end;

  @override
  int get hashCode => Object.hash(kind, start, end);
}

/// 後端在對話紀錄 `user`／`queued` 事件上標明的訊息來源。
class MessageOrigin {
  const MessageOrigin({required this.source, this.id, this.kind, this.dispatchKind, this.preface, this.sections});

  /// 執行內核的送出記錄 ID（只有使用者從頁面送出的帶著）：與送出時 `input_ack` 帶回的相同，「已发送」的暫時氣泡照它收起。
  final String? id;

  /// `"tapcode"`（由執行內核自動送出）或 `"user"`（使用者從頁面送出）。
  final String source;

  /// 僅 `source == "tapcode"` 時出現，標明具體系統訊息種類。
  final String? kind;

  /// 僅 `kind == "dispatch"` 時出現：`assign`、`steer`、`resume`、`retry`、`reassign`、`resend`。
  final String? dispatchKind;

  /// 合併前言與正文一起送出時的結構化分界；無前言或前言已拆段時為 null。
  final MessagePreface? preface;

  /// 各自動發送段落的種類與 UTF-16 範圍；純使用者訊息、舊庫紀錄或對齊失敗時為 null。
  final List<MessageSection>? sections;

  bool get isTapCode => source == 'tapcode';
  bool get isUser => source == 'user';

  static MessageOrigin? fromJson(Json json) {
    final source = _as<String>(json['source']);
    if (source != 'tapcode' && source != 'user') return null;
    MessagePreface? preface;
    if (json.containsKey('preface') && json['preface'] != null) {
      // JSON 有 preface 欄位但格式不合法時（例如非物件或缺少 body），整筆 origin 視為無效並退回文字辨識，
      // 避免 source=user 把整段前言原文當成使用者輸入。
      preface = _parse(json['preface'], MessagePreface.fromJson);
      if (preface == null) return null;
    }
    List<MessageSection>? sections;
    final rawSections = json['sections'];
    if (rawSections is List && rawSections.isNotEmpty) {
      final parsed = <MessageSection>[];
      var valid = true;
      var lastEnd = 0;
      for (final item in rawSections) {
        final sec = _parse(item, MessageSection.fromJson);
        if (sec == null || sec.start < lastEnd) {
          valid = false;
          break;
        }
        parsed.add(sec);
        lastEnd = sec.end;
      }
      if (valid && parsed.isNotEmpty) {
        sections = List.unmodifiable(parsed);
      }
    }
    return MessageOrigin(
      source: source!,
      id: _as<String>(json['id']),
      kind: _as<String>(json['kind']),
      dispatchKind: _as<String>(json['dispatchKind']),
      preface: preface,
      sections: sections,
    );
  }

  /// 供時間軸指紋與輪次導覽快取比對用的穩定簽名。
  String get sig {
    final secSig = sections == null ? '' : sections!.map((s) => s.sig).join(',');
    return '$source|${id ?? ''}|${kind ?? ''}|${dispatchKind ?? ''}|${preface?.sig ?? ''}|$secSig';
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! MessageOrigin) return false;
    if (source != other.source ||
        kind != other.kind ||
        dispatchKind != other.dispatchKind ||
        preface != other.preface) {
      return false;
    }
    final a = sections;
    final b = other.sections;
    if (a == null && b == null) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode =>
      Object.hash(source, kind, dispatchKind, preface, sections == null ? null : Object.hashAll(sections!));
}

/// 後端正規化過的一筆對話紀錄事件（server/src/transcript.rs 的 Event），照 `kind` 分。
sealed class TranscriptEvent {
  /// 照 `kind` 讀成對應的事件，欄位名稱照後端送的 JSON。認不得的種類（後端之後才加的）是 null：網頁端的 switch 也不理
  /// 它們，留在清單裡跟拿掉，建出來的時間線一樣。
  static TranscriptEvent? fromJson(Json json) => switch (json['kind']) {
    'user' => UserEvent(
      uuid: _as<String>(json['uuid']),
      at: _int(json['at']),
      text: _string(json['text']),
      images: _int(json['images']),
      origin: _parse(json['origin'], MessageOrigin.fromJson),
    ),
    'queued' => QueuedEvent(
      uuid: _as<String>(json['uuid']),
      at: _int(json['at']),
      text: _string(json['text']),
      images: _int(json['images']),
      origin: _parse(json['origin'], MessageOrigin.fromJson),
    ),
    'command' => CommandEvent(
      uuid: _as<String>(json['uuid']),
      at: _int(json['at']),
      name: _string(json['name']),
      args: _as<String>(json['args']),
    ),
    'commandOutput' => CommandOutputEvent(
      uuid: _as<String>(json['uuid']),
      at: _int(json['at']),
      text: _string(json['text']),
      ansi: _as<String>(json['ansi']),
    ),
    'assistant' => AssistantEvent(
      uuid: _as<String>(json['uuid']),
      at: _int(json['at']),
      cwd: _as<String>(json['cwd']),
      text: _string(json['text']),
      model: _as<String>(json['model']),
      fast: _as<bool>(json['fast']),
      phase: _as<String>(json['phase']),
    ),
    'thinking' => ThinkingEvent(
      uuid: _as<String>(json['uuid']),
      at: _int(json['at']),
      text: _as<String>(json['text']),
      ms: _int(json['ms']),
      title: _as<String>(json['title']),
    ),
    'tool' => ToolEvent(
      uuid: _as<String>(json['uuid']),
      at: _int(json['at']),
      cwd: _as<String>(json['cwd']),
      id: _string(json['id']),
      name: _string(json['name']),
      summary: _string(json['summary']),
      detail: _as<String>(json['detail']),
      description: _as<String>(json['description']),
      reads: _strings(json['reads']),
    ),
    'result' => ResultEvent(
      uuid: _as<String>(json['uuid']),
      at: _int(json['at']),
      id: _string(json['id']),
      ok: json['ok'] == true,
      text: _as<String>(json['text']),
      diff: json['diff'] is List ? [for (final hunk in _list(json['diff'])) Hunk.fromJson(hunk)] : null,
      added: _int(json['added']),
      removed: _int(json['removed']),
      truncated: _as<bool>(json['truncated']),
      image: _as<bool>(json['image']),
      images: _int(json['images']),
    ),
    'describe' => DescribeEvent(id: _string(json['id']), text: _string(json['text']), reads: _strings(json['reads'])),
    'task' => TaskEvent(
      at: _int(json['at']),
      op: _string(json['op']),
      id: _string(json['id']),
      subject: _as<String>(json['subject']),
      status: _as<String>(json['status']),
    ),
    'tasks' => TasksEvent(at: _int(json['at']), items: [for (final item in _list(json['items'])) Task.fromJson(item)]),
    'title' => TitleEvent(text: _string(json['text'])),
    'turn' => TurnEvent(
      at: _int(json['at']),
      ms: _int(json['ms']) ?? 0,
      messages: _int(json['messages']),
      cost: _double(json['cost']),
      tps: _double(json['tps']),
      tokens: _parse(json['tokens'], TurnTokens.fromJson),
    ),
    'pause' => PauseEvent(at: _int(json['at']), agents: _int(json['agents']), workflows: _int(json['workflows'])),
    'compact' => CompactEvent(at: _int(json['at'])),
    'error' => ErrorEvent(
      at: _int(json['at']),
      text: _string(json['text']),
      retryInMs: _int(json['retryInMs']),
      attempt: _int(json['attempt']),
      max: _int(json['max']),
    ),
    'notice' => NoticeEvent(at: _int(json['at']), text: _string(json['text']), tool: _as<String>(json['tool'])),
    'fabricated' => FabricatedEvent(
      uuid: _as<String>(json['uuid']),
      at: _int(json['at']),
      source: _string(json['source']),
      text: _string(json['text']),
      running: json['running'] == true,
    ),
    'fallback' => FallbackEvent(at: _int(json['at']), from: _string(json['from']), to: _string(json['to'])),
    'recap' => RecapEvent(at: _int(json['at']), text: _string(json['text'])),
    'cost' => CostEvent(
      usd: _double(json['usd']),
      added: _int(json['added']),
      removed: _int(json['removed']),
      ms: _int(json['ms']),
    ),
    'mode' => ModeEvent(value: _string(json['value'])),
    'status' => StatusEvent(CliStatus.fromJson(json)),
    _ => null,
  };

  /// 後端的 `kind`。
  String get kind;
}

class UserEvent extends TranscriptEvent {
  UserEvent({this.uuid, this.at, required this.text, this.images, this.origin});

  @override
  String get kind => 'user';

  final String? uuid;
  final int? at;
  final String text;
  final int? images;
  final MessageOrigin? origin;
}

class QueuedEvent extends TranscriptEvent {
  QueuedEvent({this.uuid, this.at, required this.text, this.images, this.origin});

  @override
  String get kind => 'queued';

  final String? uuid;
  final int? at;
  final String text;
  final int? images;
  final MessageOrigin? origin;
}

class CommandEvent extends TranscriptEvent {
  CommandEvent({this.uuid, this.at, required this.name, this.args});

  @override
  String get kind => 'command';

  final String? uuid;
  final int? at;
  final String name;
  final String? args;
}

/// text 是純文字；ansi 是同一段輸出保留了 SGR 顏色的版本（後端只留白名單內的序列），沒有樣式時省略。
class CommandOutputEvent extends TranscriptEvent {
  CommandOutputEvent({this.uuid, this.at, required this.text, this.ansi});

  @override
  String get kind => 'commandOutput';

  final String? uuid;
  final int? at;
  final String text;
  final String? ansi;
}

class AssistantEvent extends TranscriptEvent {
  AssistantEvent({this.uuid, this.at, this.cwd, required this.text, this.model, this.fast, this.phase});

  @override
  String get kind => 'assistant';

  final String? uuid;
  final int? at;

  /// 寫下這則回覆時 CLI 的工作目錄：回覆裡的相對路徑照它找
  final String? cwd;
  final String text;
  final String? model;

  /// 這則回覆開了快速模式。
  final bool? fast;

  /// 回覆階段：`commentary` 為過程旁白，`final` 為正式結果；未標記時為 null。
  final String? phase;
}

class ThinkingEvent extends TranscriptEvent {
  ThinkingEvent({this.uuid, this.at, this.text, this.ms, this.title});

  @override
  String get kind => 'thinking';

  final String? uuid;
  final int? at;
  final String? text;
  final int? ms;

  /// 思考摘要開頭的粗體標題（Codex 的「**Running tests**」，它終端的狀態列寫的就是這一句）。
  final String? title;
}

class ToolEvent extends TranscriptEvent {
  ToolEvent({
    this.uuid,
    this.at,
    this.cwd,
    required this.id,
    required this.name,
    required this.summary,
    this.detail,
    this.description,
    this.reads,
  });

  @override
  String get kind => 'tool';

  final String? uuid;
  final int? at;

  /// 呼叫工具時 CLI 的工作目錄：摘要裡的相對路徑照它縮短
  final String? cwd;
  final String id;
  final String name;
  final String summary;
  final String? detail;

  /// CLI 自己寫的這一步在做什麼（Claude Code 的 Bash 的 description，終端裡寫它）。
  final String? description;

  /// 這一步讀了哪些檔（Codex 對讀檔命令的分類；Read 工具的摘要就是路徑）。
  final List<String>? reads;
}

class ResultEvent extends TranscriptEvent {
  ResultEvent({
    this.uuid,
    this.at,
    required this.id,
    required this.ok,
    this.text,
    this.diff,
    this.added,
    this.removed,
    this.truncated,
    this.image,
    this.images,
  });

  @override
  String get kind => 'result';

  final String? uuid;
  final int? at;
  final String id;
  final bool ok;
  final String? text;
  final List<Hunk>? diff;
  final int? added;
  final int? removed;
  final bool? truncated;
  final bool? image;

  /// 結果裡內嵌的圖片張數，對話視圖直接顯示縮圖。
  final int? images;
}

/// 補上某一步在做什麼：Codex 跑完命令才寫出它對命令的分類（讀了哪個檔、搜尋什麼）。
class DescribeEvent extends TranscriptEvent {
  DescribeEvent({required this.id, required this.text, this.reads});

  @override
  String get kind => 'describe';

  final String id;
  final String text;
  final List<String>? reads;
}

class TaskEvent extends TranscriptEvent {
  TaskEvent({this.at, required this.op, required this.id, this.subject, this.status});

  @override
  String get kind => 'task';

  final int? at;

  /// `create`、`update`。
  final String op;
  final String id;
  final String? subject;
  final String? status;
}

class TasksEvent extends TranscriptEvent {
  TasksEvent({this.at, required this.items});

  @override
  String get kind => 'tasks';

  final int? at;

  /// 整份清單；建時間線時複製一份再放進任務表，這裡的不會被改。
  final List<Task> items;
}

class TitleEvent extends TranscriptEvent {
  TitleEvent({required this.text});

  @override
  String get kind => 'title';

  final String text;
}

class TurnEvent extends TranscriptEvent {
  TurnEvent({this.at, required this.ms, this.messages, this.cost, this.tps, this.tokens});

  @override
  String get kind => 'turn';

  final int? at;
  final int ms;
  final int? messages;
  final double? cost;

  /// 這一輪的輸出速度（tok/s）：每個請求從送出到回覆寫完的輸出 token，含等第一個 token 的時間。
  final double? tps;
  final TurnTokens? tokens;
}

/// 這一輪先停下來等子代理或 Workflow（它們回報時 CLI 會接著做）：不是一輪結束。
class PauseEvent extends TranscriptEvent {
  PauseEvent({this.at, this.agents, this.workflows});

  @override
  String get kind => 'pause';

  final int? at;
  final int? agents;
  final int? workflows;
}

class CompactEvent extends TranscriptEvent {
  CompactEvent({this.at});

  @override
  String get kind => 'compact';

  final int? at;
}

class ErrorEvent extends TranscriptEvent {
  ErrorEvent({this.at, required this.text, this.retryInMs, this.attempt, this.max});

  @override
  String get kind => 'error';

  final int? at;
  final String text;
  final int? retryInMs;
  final int? attempt;
  final int? max;
}

class NoticeEvent extends TranscriptEvent {
  NoticeEvent({this.at, required this.text, this.tool});

  @override
  String get kind => 'notice';

  final int? at;
  final String text;

  /// 對應的工具呼叫 ID（Claude Code 背景命令、子代理的結束通知帶）。
  final String? tool;
}

/// 模型寫進自己回覆裡的「系統訊息」或「使用者訊息」（Antigravity）：不是 CLI 或使用者寫的，內容可能與實際不同。
class FabricatedEvent extends TranscriptEvent {
  FabricatedEvent({this.uuid, this.at, required this.source, required this.text, this.running = false});

  @override
  String get kind => 'fabricated';

  final String? uuid;
  final int? at;

  /// 假裝成誰寫的：`system` 或 `user`。
  final String source;
  final String text;

  /// 它說已經結束的背景任務，寫下這段話時確定還在執行。
  final bool running;
}

/// 模型中途回退：要用的模型不可用時 CLI 換成另一個。from、to 是模型 ID。
class FallbackEvent extends TranscriptEvent {
  FallbackEvent({this.at, required this.from, required this.to});

  @override
  String get kind => 'fallback';

  final int? at;
  final String from;
  final String to;
}

/// CLI 在你離開時寫的回顧（Claude Code 的 recap，一輪做完幾分鐘後才寫）。
class RecapEvent extends TranscriptEvent {
  RecapEvent({this.at, required this.text});

  @override
  String get kind => 'recap';

  final int? at;
  final String text;
}

class CostEvent extends TranscriptEvent {
  CostEvent({this.usd, this.added, this.removed, this.ms});

  @override
  String get kind => 'cost';

  final double? usd;
  final int? added;
  final int? removed;
  final int? ms;
}

class ModeEvent extends TranscriptEvent {
  ModeEvent({required this.value});

  @override
  String get kind => 'mode';

  final String value;
}

/// CLI 目前的設定與上下文用量（網頁端是 `{ kind: 'status' } & CliStatus`，欄位攤平在事件上）。
class StatusEvent extends TranscriptEvent {
  StatusEvent(this.status);

  @override
  String get kind => 'status';

  final CliStatus status;
}

/// 一次請求的 token 組成：input 是沒有命中快取的新輸入，output 是那次回覆的輸出。
class ContextParts {
  ContextParts({required this.input, required this.cacheRead, required this.cacheWrite, required this.output});

  factory ContextParts.fromJson(Json json) => ContextParts(
    input: _int(json['input']) ?? 0,
    cacheRead: _int(json['cacheRead']) ?? 0,
    cacheWrite: _int(json['cacheWrite']) ?? 0,
    output: _int(json['output']) ?? 0,
  );

  final int input;
  final int cacheRead;
  final int cacheWrite;
  final int output;
}

/// CLI 目前的設定與上下文用量，取自 CLI 自己的紀錄欄位。
class CliStatus {
  CliStatus({
    this.model,
    this.modelName,
    this.effort,
    this.permissionMode,
    this.speed,
    this.contextTokens,
    this.contextWindow,
    this.contextUsage,
    this.limits,
  });

  factory CliStatus.fromJson(Json json) => CliStatus(
    model: _as<String>(json['model']),
    modelName: _as<String>(json['modelName']),
    effort: _as<String>(json['effort']),
    permissionMode: _as<String>(json['permissionMode']),
    speed: _as<String>(json['speed']),
    contextTokens: _int(json['contextTokens']),
    contextWindow: _int(json['contextWindow']),
    contextUsage: _parse(json['contextUsage'], ContextParts.fromJson),
    limits: json['limits'] is List ? [for (final limit in _list(json['limits'])) PlanLimit.fromJson(limit)] : null,
  );

  final String? model;
  final String? modelName;
  final String? effort;
  final String? permissionMode;
  final String? speed;
  final int? contextTokens;
  final int? contextWindow;

  /// 最近一次請求的組成，也就是目前上下文的內容。
  final ContextParts? contextUsage;

  /// 方案額度的各個時間窗（Codex 的 rate_limits 等），只在紀錄有提供時出現。
  final List<PlanLimit>? limits;
}

/// 一個額度時間窗：kind 為 five_hour、seven_day，無法辨識長度時為 primary／secondary。
class PlanLimit {
  PlanLimit({required this.kind, required this.usedPercent, this.resetsAt, this.windowMinutes});

  factory PlanLimit.fromJson(Json json) => PlanLimit(
    kind: _string(json['kind']),
    usedPercent: _double(json['usedPercent']) ?? 0,
    resetsAt: _int(json['resetsAt']),
    windowMinutes: _int(json['windowMinutes']),
  );

  final String kind;
  final double usedPercent;

  /// 重設時間（Unix 秒）。
  final int? resetsAt;
  final int? windowMinutes;
}

/// 讀進來的一頁對話紀錄：後端 GET /api/v1/sessions/{id}/transcript 的回應，或事件連線 `transcript` 推送的 `page`。
class TranscriptPage {
  TranscriptPage({
    this.parser,
    required this.available,
    this.reason,
    this.agentSessionId,
    required this.start,
    required this.cursor,
    required this.size,
    this.reset,
    required this.more,
    this.roundsBefore,
    this.cliStatus,
    this.cliStatusAt,
    this.defaults,
    required this.events,
  });

  /// 認不得的事件種類略過（見 TranscriptEvent.fromJson）。`events` 是可以接長的清單：mergePage 把下一頁接在它後面。
  factory TranscriptPage.fromJson(Json json) => TranscriptPage(
    parser: _int(json['parser']),
    available: json['available'] == true,
    reason: _as<String>(json['reason']),
    agentSessionId: _as<String>(json['agentSessionId']),
    start: _int(json['start']) ?? 0,
    cursor: _int(json['cursor']) ?? 0,
    size: _int(json['size']) ?? 0,
    reset: _as<bool>(json['reset']),
    more: json['more'] == true,
    roundsBefore: _int(json['roundsBefore']),
    cliStatus: _as<String>(json['cliStatus']),
    cliStatusAt: _int(json['cliStatusAt']),
    defaults: _parse(json['defaults'], CliStatus.fromJson),
    events: [for (final event in _list(json['events'])) ?TranscriptEvent.fromJson(event)],
  );

  /// 後端解析紀錄的方式的版本：和手上事件的版本不同時整份重讀。
  final int? parser;
  final bool available;

  /// `unsupported`、`unbound`、`missing`。
  final String? reason;
  final String? agentSessionId;
  final int start;
  final int cursor;
  final int size;
  final bool? reset;
  final bool more;

  /// 這一頁開頭之前還有幾輪（還沒讀進來的）：跳轉點照這個畫出整段對話的長度。
  final int? roundsBefore;
  final String? cliStatus;
  final int? cliStatusAt;

  /// 還沒有紀錄時 CLI 會用的設定（新的 Codex 會話第一輪之前，讀自它的 config.toml）。
  final CliStatus? defaults;
  final List<TranscriptEvent> events;
}

/// 步驟鏈裡的一步：有內容的思考，或一個工具呼叫。
sealed class Step {
  Step({required this.key, this.at});

  final String key;
  final int? at;
}

class ThinkingStep extends Step {
  ThinkingStep({required super.key, super.at, required this.text, this.ms, this.title, this.summary});

  String text;
  int? ms;
  String? title;

  /// 連續幾段思考合併時，最新一段的單行摘要（有粗體標題為標題，無標題為最新一段的第一句）。
  String? summary;
}

class ToolStep extends Step {
  ToolStep({
    required super.key,
    super.at,
    required this.id,
    this.uuid,
    this.cwd,
    required this.name,
    required this.summary,
    this.detail,
    this.description,
    this.reads,
    this.result,
  });

  final String id;

  /// 紀錄那一行的 uuid：工具的路徑是相對 CLI 當時的工作目錄寫的，預覽時照它找。
  final String? uuid;

  /// 呼叫工具時 CLI 的工作目錄。
  final String? cwd;
  final String name;
  final String summary;
  final String? detail;

  /// CLI 自己寫的這一步在做什麼（見 ToolEvent 的 description）。
  String? description;

  /// 讀了哪些檔（見 ToolEvent 的 reads）。
  List<String>? reads;
  ResultEvent? result;
}

/// 做完的一輪裡收起來的過程（參考 Codex）：`items[start, end)` 收成一列「工作了 X」。`ms` 是這段過程花了多久；算不出來
/// 時是 null。
typedef WorkFold = ({String key, int start, int end, int? ms});

/// 判斷時略過的項目：一輪結束後才出現的通知（例如背景工作完成）、收尾列、壓縮紀錄。
const _passing = {ItemType.turn, ItemType.notice, ItemType.compact, ItemType.fallback};

/// 哪些項目開始新的一輪：斜杠命令、一輪結束（收尾列）之後才到的通知，以及前面最後的內容不是工作（步驟、思考）的提問。
/// 夾在工作中間的訊息算在這一輪裡：中途插入的（「插入当前回合」），以及 SDK（例如 codeg）
/// 在工具結果後面直接送進來的一般訊息。
List<int> _turnStarts(List<Item> items) => [
  for (var index = 0; index < items.length; index++)
    if (_startsTurn(items, index)) index,
];

/// `items[index]` 開不開始新的一輪（見 `_turnStarts`）：只看它自己與前面最近一項不是略過的項目。
bool _startsTurn(List<Item> items, int index) {
  final item = items[index];
  if (item is CommandItem) return true;
  // 一輪做完之後才到的通知（例如背景命令跑完）會叫醒 CLI 接著做：算新的一輪。通知之前的回覆是上一輪的
  // 回答，CLI 接著回覆時不會被收進過程；連著幾則通知時每一則都算。
  if (item is NoticeItem) {
    var before = index - 1;
    while (before >= 0 && items[before] is NoticeItem) {
      before--;
    }
    return before >= 0 && items[before] is TurnItem;
  }
  if (item is! UserItem || item.queued == true) return false;
  var before = index - 1;
  while (before >= 0 && _passing.contains(items[before].type)) {
    before--;
  }
  final previous = before >= 0 ? items[before].type : null;
  return previous != ItemType.steps && previous != ItemType.thought;
}

/// `items[index]` 是不是中途插入的訊息（見 `insertedKeys`）：只看附近，不必整段算一次。
bool insertedAt(List<Item> items, int index) =>
    index >= 0 && index < items.length && items[index] is UserItem && !_startsTurn(items, index);

/// 收尾列（`items[end]`）那一輪從哪一項開始（「复制为图片」畫的範圍）：有提問就從提問開始；沒有提問的
/// 一輪（例如後台任務做完的通知讓 CLI 接著做）、或提問不在清單裡時，從上一個收尾列之後開始。
int roundStart(List<Item> items, int end) {
  final footer = end >= 0 && end < items.length ? items[end] : null;
  final prompt = footer is TurnItem ? footer.prompt : null;
  if (prompt != null && prompt.isNotEmpty) {
    final at = items.indexWhere((item) => item.key == prompt);
    if (at >= 0) return at;
  }
  var index = end - 1;
  while (index >= 0 && items[index] is! TurnItem) {
    index--;
  }
  return index + 1;
}

/// 兩個項目陣列從頭開始有幾項是同一個物件（增量建時間線時，做完的那幾輪沿用同一個物件）。
int samePrefix(List<Item> previous, List<Item> next) {
  final length = min(previous.length, next.length);
  var at = 0;
  while (at < length && identical(previous[at], next[at])) {
    at++;
  }
  return at;
}

/// 照 JS 的 `[…].join(':')` 接起來：undefined（null）寫成空字串。
String _joined(List<Object?> parts) =>
    parts.map((part) => part == null ? '' : (part is num ? _number(part) : part.toString())).join(':');

/// 項目內容的簡短指紋：時間軸每次都整個重建，內容沒變的項目要沿用上一次的物件，畫面才不用整段重繪。
String _signature(Item item) => switch (item) {
  StepsItem() =>
    item.steps
        .map(
          (step) => switch (step) {
            ToolStep(:final result) => [
              step.key,
              step.summary.length,
              step.detail?.length ?? 0,
              step.description?.length ?? 0,
              result != null
                  ? '${result.ok ? 1 : 0}.${result.text?.length ?? 0}.${result.diff?.length ?? 0}.${result.images ?? 0}'
                  : '-',
            ].join(':'),
            ThinkingStep() =>
              '${step.key}:${step.text.length}:${step.ms ?? ''}:${step.title ?? ''}:${step.summary ?? ''}',
          },
        )
        .join('|'),
  TurnItem() => _joined([
    item.ms,
    item.cost,
    item.added,
    item.removed,
    item.text?.length,
    item.prompt,
    item.recap?.text.length,
  ]),
  ThoughtItem() => '${item.text?.length ?? 0}:${item.ms ?? ''}:${item.title ?? ''}:${item.summary ?? ''}',
  UserItem() => '${item.text.length}:${item.images ?? 0}:${item.queued == true ? 1 : 0}:${item.origin?.sig ?? ''}',
  CommandItem() => '${item.name}:${item.args ?? ''}',
  PlanItem() => '${item.text.length}:${item.result != null ? (item.result!.ok ? 1 : 0) : '-'}',
  CompactItem() => '',
  FallbackItem() => '${item.from}:${item.to}',
  PauseItem() => '${item.agents ?? 0}:${item.workflows ?? 0}',
  AssistantItem() =>
    '${item.text.length}:${item.model ?? ''}:${item.effort ?? ''}:${item.fast == true ? 1 : 0}:${item.phase ?? ''}',
  OutputItem(:final text) ||
  RecapItem(:final text) ||
  ErrorItem(:final text) ||
  NoticeItem(:final text) => '${text.length}',
  FabricatedItem() => '${item.source}:${item.text.length}:${item.running ? 1 : 0}',
};

/// `keepUnchangedFrom` 記下的：上一次的輸入、輸出與指紋快取。
class KeptState {
  KeptState({required this.source, required this.items, required this.cache});

  final List<Item> source;
  final List<Item> items;
  final Map<String, KeptItem> cache;
}

/// 跟 `keepUnchanged` 一樣，但從上一次的結果接著做：開頭那段跟上一次是同一批物件（做完的那幾輪）時
/// 直接沿用上一次的輸出，只處理後面變了的部分（以前每一則新內容都把整段走一遍、重建一份 key 對照表，
/// 兩萬多項時約 9ms）。往前讀進更早的內容（開頭就不同）時整份重來。
KeptState keepUnchangedFrom(KeptState? previous, List<Item> items) {
  final same = previous != null ? samePrefix(previous.source, items) : 0;
  // 沒有共同的開頭，或快取裡已經不在的項目太多（重來一次順便清掉）：整份重做。
  if (previous == null || same == 0 || previous.cache.length > items.length * 2 + 64) {
    final full = keepUnchanged(items, previous?.cache ?? {});
    return KeptState(source: items, items: full.items, cache: full.cache);
  }
  if (same == items.length && same == previous.source.length) return previous;
  final cache = previous.cache;
  final kept = previous.items.sublist(0, same);
  for (var at = same; at < items.length; at++) {
    final item = items[at];
    final old = cache[item.key];
    if (old != null && identical(old.from, item)) {
      kept.add(old.item);
      continue;
    }
    final sig = _signature(item);
    final shown = old != null && old.sig == sig ? old.item : item;
    cache[item.key] = KeptItem(item: shown, sig: sig, from: item);
    kept.add(shown);
  }
  return KeptState(source: items, items: kept, cache: cache);
}

/// 沿用上一次的項目物件：key 一樣、內容指紋也一樣的就用舊的那個，畫面上那一項才不必重畫。
/// Claude 工作時每一兩秒多一則內容，不這樣做的話長對話每次都整段重繪（手機上一次近 100ms）。
({List<Item> items, Map<String, KeptItem> cache}) keepUnchanged(List<Item> items, Map<String, KeptItem> previous) {
  final cache = <String, KeptItem>{};
  final kept = <Item>[];
  for (final item in items) {
    final old = previous[item.key];
    // 增量建時間線時，結束了的那幾輪是同一個物件：不必再算一次指紋。
    if (old != null && identical(old.from, item)) {
      cache[item.key] = old;
      kept.add(old.item);
      continue;
    }
    final sig = _signature(item);
    final same = old != null && old.sig == sig ? old.item : item;
    cache[item.key] = KeptItem(item: same, sig: sig, from: item);
    kept.add(same);
  }
  return (items: kept, cache: cache);
}

/// keepUnchanged 記下的：畫面上用的那個物件、它的內容指紋，與這次時間線裡的物件。
class KeptItem {
  KeptItem({required this.item, required this.sig, required this.from});

  final Item item;
  final String sig;
  final Item from;
}

/// 中途插入的訊息（「插入当前回合」，或 SDK 在工具結果後面送進來的一般訊息），畫面上一樣標出來。
Set<String> insertedKeys(List<Item> items) {
  final starts = _turnStarts(items).toSet();
  return {
    for (final (index, item) in items.indexed)
      if (item is UserItem && (item.queued == true || !starts.contains(index))) item.key,
  };
}

/// 最後一輪答完了、CLI 也停下來，紀錄卻沒寫一輪結束（codeg 這類 SDK 跑的對話；後端要等下一則
/// 提問來才補得上）：在最後補一個收尾列，照樣能複製回答、回到提問。用時算從提問到最後一則回答，
/// 改了幾行照這一輪的編輯算；花費要等後端補上真的結束時才有。
List<Item> closeLastRound(List<Item> items) {
  // 只從最後往前看到這一輪的開頭（以前先把整段的插入訊息算一遍）。
  var start = -1;
  for (var index = items.length - 1; index >= 0; index--) {
    final item = items[index];
    if (item is TurnItem) return items;
    if (item is CommandItem || (item is UserItem && !insertedAt(items, index))) {
      start = index;
      break;
    }
  }
  final last = items.lastOrNull;
  if (start < 0 || last is! AssistantItem || last.phase == 'commentary') return items;
  final asked = items[start];
  // 複製的是最後一則你的訊息（含工作中插入的）之後的非旁白回答與有份量的說明，跟一般的收尾列一樣。
  var from = start;
  for (var index = items.length - 1; index > start; index--) {
    if (items[index] is UserItem) {
      from = index;
      break;
    }
  }
  final replies = [
    for (final item in items.skip(from + 1))
      if (item is AssistantItem && (item.phase != 'commentary' || item.standalone)) item.text,
  ];
  var added = 0;
  var removed = 0;
  for (final item in items.skip(start + 1)) {
    if (item is! StepsItem) continue;
    for (final step in item.steps) {
      final result = step is ToolStep && editTools.contains(step.name) ? step.result : null;
      if (result != null && result.ok) {
        added += result.added ?? 0;
        removed += result.removed ?? 0;
      }
    }
  }
  final lastAt = last.at;
  final askedAt = asked.at;
  final text = replies.isEmpty ? '' : (replies.length == 1 ? replies.first : replies.join('\n\n'));
  final edited = added != 0 || removed != 0;
  return [
    ...items,
    TurnItem(
      key: 'd:open:${asked.key}',
      at: last.at,
      ms: lastAt != null && lastAt != 0 && askedAt != null && askedAt != 0 ? max(0, lastAt - askedAt) : 0,
      text: text.isNotEmpty ? text : null,
      prompt: asked.key,
      added: edited ? added : null,
      removed: edited ? removed : null,
    ),
  ];
}

/// `workFoldsFrom` 記下的：上一次的項目、是不是還在工作、算出來的摺疊。
class FoldState {
  FoldState({required this.items, required this.live, required this.folds});

  final List<Item> items;
  final bool live;
  final List<WorkFold> folds;
}

/// 跟 `workFolds` 一樣，但從上一次的結果接著算：開頭那段項目是同一批物件時，之前的輪次一項都沒變，
/// 摺起來的範圍也一樣，只從第一個變了的項目所在那一輪（新內容接在後面時是原本的最後一輪：它可能
/// 剛做完）重算。工作中、停下來切換，或開頭就不同時整份重算。
FoldState workFoldsFrom(FoldState? previous, List<Item> items, bool live) {
  FoldState full() => FoldState(items: items, live: live, folds: workFolds(items, live));
  if (previous == null || previous.live != live) return full();
  final same = samePrefix(previous.items, items);
  if (same == items.length && same == previous.items.length) {
    return FoldState(items: items, live: live, folds: previous.folds);
  }
  // 第一個變了的項目前面那一項所在的那一輪從哪裡開始（新內容接在後面時，就是原本的最後一輪）。
  var round = min(same, previous.items.length) - 1;
  while (round > 0 && !_startsTurn(items, round)) {
    round--;
  }
  if (round <= 0) return full();
  final kept = previous.folds.where((fold) => fold.end <= round);
  final tail = workFolds(
    items.sublist(round),
    live,
  ).map((fold) => (key: fold.key, start: fold.start + round, end: fold.end + round, ms: fold.ms));
  return FoldState(items: items, live: live, folds: [...kept, ...tail]);
}

/// 判斷 [standsAlone] 時最多看開頭多少字：夠看出有沒有標題、清單與表格，很長的報告不必整份掃過。
const _standaloneScan = 4000;

/// 沒有標題、清單這類結構時，多長才算一段完整的說明：中日韓字算 2、其他字元算 1（約 140 個中文字，或四、五句英文）。
const _standaloneWeight = 280;

final _heading = RegExp(r'^ {0,3}#{1,6}\s+\S');
final _listItem = RegExp(r'^\s*(?:(?:[-*+•]|\d{1,3}[.)])\s+|\d{1,3}、\s*)\S');
final _tableRule = RegExp(r'^\s*\|?\s*:?-{2,}:?\s*(?:\|\s*:?-{2,}:?\s*)+\|?\s*$');
final _fence = RegExp(r'^\s{0,3}(`{3,}|~{3,})');

/// 中日韓字（含全形標點）：一個字的資訊量約等於兩個拉丁字母。
bool _wide(int unit) =>
    (unit >= 0x2e80 && unit <= 0x9fff) ||
    (unit >= 0xac00 && unit <= 0xd7af) ||
    (unit >= 0xf900 && unit <= 0xfaff) ||
    (unit >= 0xff00 && unit <= 0xffef);

/// 工作途中說的這段話是不是有份量、該留在摺疊外面：有標題（下面還有內容）、表格、兩項以上的清單、三行以上的代碼，或長到
/// 不是一兩句過程說明。Antigravity 常在帶工具的那一步寫完整的報告，最後只補一句「已完成」；照階段收起的話，留在外面的那句
/// 就看不懂了。
///
/// 只看文字本身，三個 CLI 同一條規則，不看階段，也不跟最後的回答比長短：同一段話不會因為後面又多了內容而忽然收起或露出來。
bool standsAlone(String text) {
  final head = text.length > _standaloneScan ? text.substring(0, _standaloneScan) : text;
  var weight = 0;
  var listed = 0;
  var headed = false;
  String? fence;
  var coded = 0;
  var before = '';
  for (final line in head.split('\n')) {
    final body = line.trim();
    final mark = _fence.firstMatch(line)?.group(1);
    if (fence != null) {
      if (mark != null && mark.startsWith(fence) && body == mark) {
        fence = null;
        coded = 0;
      } else if (body.isNotEmpty && ++coded >= 3) {
        return true;
      }
    } else if (mark != null) {
      fence = mark;
    } else if (body.isNotEmpty) {
      if (headed) return true;
      if (_heading.hasMatch(line)) headed = true;
      if (_listItem.hasMatch(line) && ++listed >= 2) return true;
      if (before.contains('|') && _tableRule.hasMatch(line)) return true;
    }
    for (final unit in body.codeUnits) {
      weight += _wide(unit) ? 2 : 1;
    }
    if (weight >= _standaloneWeight) return true;
    before = line;
  }
  return false;
}

/// 摺疊過程時於輪末略過的項目：除了一般收尾、通知、壓縮、回退外，亦包含暫停標記（`pause`），
/// 避免背景任務尚未回報前整輪過程無法收起；模型寫在回覆後面的假訊息也不是回答。
const _foldTail = {
  ItemType.turn,
  ItemType.notice,
  ItemType.compact,
  ItemType.fallback,
  ItemType.pause,
  ItemType.fabricated,
};

/// 在 `[start, tail)` 內找出本輪最終結果輸出的起始索引；若無非旁白（`commentary`）結果則回傳 `tail`。
int _answerStart(List<Item> items, int start, int tail) {
  var answer = tail;
  while (answer > start) {
    final prev = items[answer - 1];
    if (prev is AssistantItem) {
      if (prev.phase == 'commentary') break;
      answer--;
      continue;
    }
    // 若兩段結果之間僅隔 PauseItem（中間沒有新步驟、思考或通知），且前段已明確標記為最終結果，
    // 一併保留於結果區，避免背景任務結束後簡短補句將前段主結果摺疊進過程。
    if (prev is PauseItem && answer < tail && answer >= start + 2) {
      final before = items[answer - 2];
      if (before is AssistantItem && before.phase == 'final') {
        answer--;
        continue;
      }
    }
    // 同一則回覆被模型寫的假訊息隔成前後兩段：兩段都是回答，不把前一段收進過程。
    if (prev is FabricatedItem && answer < tail) {
      var before = answer - 2;
      while (before >= start && items[before] is FabricatedItem) {
        before--;
      }
      final said = before >= start ? items[before] : null;
      if (said is AssistantItem && said.phase != 'commentary') {
        answer = before + 1;
        continue;
      }
    }
    break;
  }
  return answer;
}

/// 做完的一輪只留最後的回答，你的提問之後的過程（思考、步驟、過程中說的話）收成一列。
///
/// - 一輪是從你的提問到下一則提問之前。後面已經有新的提問，或 CLI 已經停下來（`live` 為假），
///   才算做完；不靠收尾列，SDK 跑的對話不寫一輪結束的紀錄。
/// - 最後的回答是這一輪最後連續的幾則非過程旁白（`phase != 'commentary'`）回覆文字（後面的通知、
///   收尾列、暫停標記不算）。三個 CLI 明確標記 `commentary` 的過渡話一律歸入過程；明確標記 `final`
///   的主結果即使後面僅接 `PauseItem` 與簡短收尾確認，亦保留在結果區。
/// - 工作途中有份量的回覆（[standsAlone]，不論標記成什麼階段）留在外面、照原本的順序，把過程分成前後兩段。
/// - 沒有回答（中斷、斜杠命令的輸出）就不收。中途插入的訊息把過程分段，各段各自收起，
///   你說的話留在外面。
/// - 長對話先只讀最後一頁，頁首可能落在某一輪中間：開頭到第一則提問之間也算一輪。
List<WorkFold> workFolds(List<Item> items, [bool live = false]) {
  final folds = <WorkFold>[];
  final starts = _turnStarts(items);
  if (items.isNotEmpty && (starts.isEmpty || starts[0] != 0)) starts.insert(0, -1);
  for (var turn = 0; turn < starts.length; turn++) {
    final prompt = starts[turn];
    final next = turn + 1 < starts.length ? starts[turn + 1] : null;
    if (next == null && live) continue;
    final start = prompt + 1;
    var tail = next ?? items.length;
    TurnItem? footer;
    while (tail > start && _foldTail.contains(items[tail - 1].type)) {
      final item = items[tail - 1];
      if (item is TurnItem) footer = item;
      tail--;
    }
    final answer = _answerStart(items, start, tail);
    if (answer == tail || answer == start) continue;
    // 中途插入的訊息、模型回退、錯誤／限額通知、模型寫的假訊息（之後的步驟可能是照它做的）與有份量的回覆把過程分段：各段
    // 各自收起，它們自己留在外面讓使用者直接看到。
    const splits = {ItemType.user, ItemType.fallback, ItemType.error, ItemType.fabricated};
    bool stays(Item item) => splits.contains(item.type) || (item is AssistantItem && item.standalone);
    final chunks = <(int, int)>[];
    var from = start;
    for (var index = start; index <= answer; index++) {
      if (index < answer && !stays(items[index])) continue;
      // 只剩暫停、壓縮、通知這類一行標示的小段沒有東西可收，照樣列出，不換成一列空的摺疊。
      if (items.sublist(from, index).any((item) => !_foldTail.contains(item.type))) chunks.add((from, index));
      from = index + 1;
    }
    for (final (from, to) in chunks) {
      // 用時：整輪只有一段而且有收尾列時用收尾列的；不然從這段之前的訊息算到下一則。
      // 頁首落在一輪中間時看不到開頭，算出來的時間會偏短，不寫。
      final began = from > 0 ? items[from - 1].at : null;
      final ended = (to < items.length ? items[to].at : null) ?? items[to - 1].at;
      final ms = chunks.length == 1 && footer != null
          ? footer.ms
          : began != null && ended != null && ended > began
          ? ended - began
          : null;
      // key 用這段之後的那一項（最後的回答，或把過程分段的那則訊息）：往上讀進更早的內容時，頁首那一輪
      // 的過程會往前多出幾項（第一項換了），用第一項命名的話整列換 key、被當成新的一列重畫，畫面上的
      // 錨點也找不到，畫面被推動。
      folds.add((key: 'work:${items[to].key}', start: from, end: to, ms: ms));
    }
  }
  return folds;
}

/// 步驟鏈裡的一列：一個步驟，或連續執行的幾條命令合成的一組。
sealed class StepEntry {}

/// 一個步驟（網頁端的 `{ type: 'step' }`）。
class SingleStep extends StepEntry {
  SingleStep(this.step);

  final Step step;
}

/// 連續執行的幾條命令合成的一組（網頁端的 `{ type: 'commands' }`）：`count` 是其中幾條是命令本身（Bash）。
class CommandGroup extends StepEntry {
  CommandGroup({required this.key, required this.steps, required this.count});

  final String key;
  final List<ToolStep> steps;
  final int count;
}

/// 算在「執行命令」裡的步驟：命令本身、查看背景命令的輸出、停止背景命令。
const _commandSteps = {'Bash', 'BashOutput', 'KillShell'};

/// 命令之後緊接的讀檔與搜尋步驟，一併收進同一命令組。
const _trailingReadSearchSteps = {'Read', 'Grep', 'Glob', 'WebSearch', 'WebFetch'};

/// 將命令收合為命令組（已完成寫「运行了 N 条命令」、執行中寫「正在执行 N 条命令」）：單條命令亦成組，命令之後緊接的讀檔與
/// 搜尋一併收進同一組（命令之前的讀檔與搜尋留在外層）；遇到思考、編輯、子代理或其他工具時斷開。組的 key 跟著第一個步驟，
/// 後面再加命令或讀搜時展開狀態不變。
List<StepEntry> groupCommands(List<Step> steps) {
  final entries = <StepEntry>[];
  var run = <ToolStep>[];
  void flush() {
    final count = run.where((step) => step.name == 'Bash').length;
    if (count >= 1) {
      entries.add(CommandGroup(key: 'commands:${run[0].key}', steps: run, count: count));
    } else {
      for (final step in run) {
        entries.add(SingleStep(step));
      }
    }
    run = [];
  }

  for (final step in steps) {
    if (step is ToolStep && _commandSteps.contains(step.name)) {
      run.add(step);
    } else if (step is ToolStep && _trailingReadSearchSteps.contains(step.name) && run.any((s) => s.name == 'Bash')) {
      run.add(step);
    } else {
      flush();
      entries.add(SingleStep(step));
    }
  }
  flush();
  return entries;
}

/// 項目的種類，名稱跟網頁端 Item 的 `type` 一樣。
enum ItemType {
  user,
  command,
  output,
  assistant,
  thought,
  steps,
  plan,
  turn,
  pause,
  recap,
  compact,
  error,
  notice,
  fabricated,
  fallback,
}

/// 對話視圖時間軸上的一項。
sealed class Item {
  Item({required this.key, this.at});

  final String key;
  final int? at;

  ItemType get type;
}

class UserItem extends Item {
  UserItem({required super.key, this.uuid, super.at, required this.text, this.images, this.queued, this.origin});

  @override
  ItemType get type => ItemType.user;

  /// 紀錄行的 uuid：讀這則訊息附的圖片用。
  final String? uuid;
  final String text;
  final int? images;
  final bool? queued;

  /// 後端標明的訊息來源與前言分界；舊紀錄或終端直接輸入時為 null。
  final MessageOrigin? origin;
}

class CommandItem extends Item {
  CommandItem({required super.key, super.at, required this.name, this.args});

  @override
  ItemType get type => ItemType.command;

  final String name;
  final String? args;
}

class OutputItem extends Item {
  OutputItem({required super.key, super.at, required this.text, this.ansi});

  @override
  ItemType get type => ItemType.output;

  final String text;
  final String? ansi;
}

class AssistantItem extends Item {
  AssistantItem({
    required super.key,
    this.uuid,
    this.cwd,
    super.at,
    required this.text,
    this.model,
    this.effort,
    this.fast,
    this.phase,
  });

  @override
  ItemType get type => ItemType.assistant;

  /// 紀錄那一行的 uuid：回覆裡 Markdown 引用的本機圖檔照它向伺服器要。
  final String? uuid;

  /// 寫下這則回覆時 CLI 的工作目錄：回覆裡的相對路徑照它找。
  final String? cwd;
  final String text;

  /// 這則回覆用的模型（API 的 id）、當時的思考強度、有沒有開快速模式：做完的一輪在摺疊列上標出來。
  final String? model;
  final String? effort;
  final bool? fast;

  /// 回覆階段：`commentary` 為過程旁白，`final` 為正式結果；未標記時為 null。
  final String? phase;

  /// 自己就是一段完整的內容（見 [standsAlone]）：摺疊時留在外面。同一則不重複判斷。
  late final bool standalone = standsAlone(text);
}

class ThoughtItem extends Item {
  ThoughtItem({required super.key, super.at, this.text, this.ms, this.title, this.summary});

  @override
  ItemType get type => ItemType.thought;

  String? text;
  int? ms;

  /// 最新一段思考的粗體標題（Codex 等）：收著與進行中狀態列寫它。
  String? title;

  /// 最新一段思考的單行摘要（有粗體標題時即標題，否則為第一句）。
  String? summary;
}

class StepsItem extends Item {
  StepsItem({required super.key, super.at, required this.steps});

  @override
  ItemType get type => ItemType.steps;

  final List<Step> steps;
}

class PlanItem extends Item {
  PlanItem({required super.key, super.at, required this.text, this.result});

  @override
  ItemType get type => ItemType.plan;

  final String text;
  ResultEvent? result;
}

class TurnItem extends Item {
  TurnItem({
    required super.key,
    super.at,
    required this.ms,
    this.text,
    this.cost,
    this.tps,
    this.tokens,
    this.prompt,
    this.added,
    this.removed,
    this.recap,
  });

  @override
  ItemType get type => ItemType.turn;

  final int ms;
  final String? text;
  final double? cost;

  /// 這一輪的輸出速度（tok/s）。
  final double? tps;

  /// 這一輪的 token 用量與費用的分項（收尾列點花費看）。
  final TurnTokens? tokens;

  /// 這一輪回答的那則訊息（你的提問或斜杠命令）的 key；收尾列的「回到提问」捲到這裡。
  final String? prompt;

  /// 這一輪編輯檔案的增刪行數（對話紀錄裡的編輯），收尾列點了看這一輪的改動。
  int? added;
  int? removed;

  /// 做完之後 CLI 在你離開時寫的回顧：收在收尾列下面，看得出這一輪已經做完。
  final ({int? at, String text})? recap;
}

/// 這一輪先停下來等子代理或 Workflow：不是收尾（沒有收尾列、交付卡），它們回報後 CLI 接著做，
/// 真正做完時才收尾。
class PauseItem extends Item {
  PauseItem({required super.key, super.at, this.agents, this.workflows});

  @override
  ItemType get type => ItemType.pause;

  final int? agents;
  final int? workflows;
}

/// 前面不是收尾列時（例如停下來等子代理）的回顧，單獨一張。
class RecapItem extends Item {
  RecapItem({required super.key, super.at, required this.text});

  @override
  ItemType get type => ItemType.recap;

  final String text;
}

class CompactItem extends Item {
  CompactItem({required super.key, super.at});

  @override
  ItemType get type => ItemType.compact;
}

class ErrorItem extends Item {
  ErrorItem({required super.key, super.at, required this.text, this.attempt, this.max});

  @override
  ItemType get type => ItemType.error;

  final String text;
  final int? attempt;
  final int? max;
}

class NoticeItem extends Item {
  NoticeItem({required super.key, super.at, required this.text, this.tool});

  @override
  ItemType get type => ItemType.notice;

  final String text;

  /// 對應的工具呼叫 ID：背景命令的結束通知照它對回放到背景跑的那一步（見 away.dart 的 backgroundEnds）。
  final String? tool;
}

/// 模型寫進自己回覆裡的「系統訊息」或「使用者訊息」（見 [FabricatedEvent]）：不算回覆，畫面上是一行收合的說明（[fabricatedText]），
/// 展開看原文。
class FabricatedItem extends Item {
  FabricatedItem({required super.key, super.at, required this.source, required this.text, this.running = false});

  @override
  ItemType get type => ItemType.fabricated;

  final String source;
  final String text;
  final bool running;
}

class FallbackItem extends Item {
  FallbackItem({required super.key, super.at, required this.from, required this.to});

  @override
  ItemType get type => ItemType.fallback;

  final String from;
  final String to;
}

/// 一輪的用量：各則回覆的 token 合計（同一則回覆只算一次；input 不含快取）、回覆次數，與依類別
/// 拆開的估算費用（有回覆查不到價格時省略）。
class TurnTokens {
  TurnTokens({
    required this.input,
    required this.output,
    required this.cacheRead,
    required this.cacheWrite,
    required this.replies,
    this.costs,
  });

  factory TurnTokens.fromJson(Json json) {
    final costs = _map(json['costs']);
    return TurnTokens(
      input: _int(json['input']) ?? 0,
      output: _int(json['output']) ?? 0,
      cacheRead: _int(json['cacheRead']) ?? 0,
      cacheWrite: _int(json['cacheWrite']) ?? 0,
      replies: _int(json['replies']) ?? 0,
      costs: costs == null
          ? null
          : (
              input: _double(costs['input']) ?? 0,
              output: _double(costs['output']) ?? 0,
              cacheRead: _double(costs['cacheRead']) ?? 0,
              cacheWrite: _double(costs['cacheWrite']) ?? 0,
            ),
    );
  }

  final int input;
  final int output;
  final int cacheRead;
  final int cacheWrite;
  final int replies;
  final ({double input, double output, double cacheRead, double cacheWrite})? costs;
}

class Task {
  Task({required this.id, required this.subject, required this.status});

  /// 後端的 TaskItem 可能沒有 status：那時是空字串（網頁端是 undefined，跟 `completed` 這些比的結果一樣）。
  factory Task.fromJson(Json json) =>
      Task(id: _string(json['id']), subject: _string(json['subject']), status: _string(json['status']));

  final String id;
  String subject;
  String status;
}

/// 任務已經結束：做完（`completed`），或 Antigravity 的 update_steps 標成跳過（`skipped`）、失敗（`failed`）的。
/// 這三種都不會再往下做，清單裡只剩它們時算整份走完。
bool taskFinished(String status) => status == 'completed' || status == 'skipped' || status == 'failed';

class Timeline {
  Timeline({
    required this.items,
    required this.tasks,
    this.title,
    this.cost,
    this.mode,
    this.status,
    this.open,
    this.lastPromptAt,
    this.plan,
    this.tasksStale = false,
  });

  final List<Item> items;
  List<Task> tasks;
  String? title;
  ({double? usd, int? added, int? removed, int? ms})? cost;
  String? mode;
  CliStatus? status;

  /// 最後一個還沒有結果的工具呼叫：CLI 正在執行它。Claude Code（2.1.310）等你批准、回答的那一步要等你回應之後
  /// 才連同前面的說明寫進紀錄，那時還不在這裡（提問卡的上文改從終端讀，見 web/src/askLead.ts）。
  ToolStep? open;

  /// 最近一次你送出訊息的時間，用來顯示這一輪已經工作多久。
  int? lastPromptAt;

  /// CLI 現在這份任務清單（計畫）：哪一輪的提問開始的（第一行），與清單裡還留著的、更早那幾份計畫做完
  /// 的任務（Claude Code 的 TaskCreate 做完的任務不會自己消失）。沒有手動目標時，自動目標用它。
  Plan? plan;

  /// 任務清單最後一次變動之後，那一輪已經收尾，或你又送出了下一則提問：清單是之前那一輪留下的。
  bool tasksStale;
}

typedef Plan = ({String? text, List<String>? earlier});

/// CLI 現在這份計畫的任務：清單裡留著的、更早那幾份計畫做完的任務不算（又被重新打開的照樣算）。
List<Task> planTasks(Timeline timeline) {
  final earlier = timeline.plan?.earlier;
  if (earlier == null || earlier.isEmpty) return timeline.tasks;
  final skip = earlier.toSet();
  return timeline.tasks.where((task) => !(skip.contains(task.id) && taskFinished(task.status))).toList();
}

/// 每一輪結束時存的一份建時間線的狀態：新事件接在後面時從這裡接著建，之前的項目不會再變。
class Checkpoint {
  Checkpoint({
    required this.event,
    required this.items,
    required this.index,
    required this.used,
    required this.tasks,
    this.title,
    this.cost,
    this.mode,
    this.status,
    this.lastPromptAt,
    this.plan,
    this.tasksStale = false,
    this.askedAt,
    this.askedText,
  });

  /// 下一個要處理的事件位置（緊接在一輪的收尾後面）。
  final int event;

  /// 那時有幾個項目。
  final int items;
  final int index;
  final Map<String, int> used;
  final Map<String, Task> tasks;
  final String? title;
  final ({double? usd, int? added, int? removed, int? ms})? cost;
  final String? mode;
  final CliStatus? status;
  final int? lastPromptAt;
  final Plan? plan;
  final bool tasksStale;

  /// 最後一次提問的時間與第一行：一輪結束時不清掉，沒有自己提問的下一輪（背景工作做完的通知讓 CLI 接著做）
  /// 照它記計畫的來源、算停下來等子代理那一輪的用時。從存檔點接著建時要接回來，才跟整份重建一樣。
  final int? askedAt;
  final String? askedText;
}

/// 一段對話紀錄的事件。新內容一直接在同一個陣列（list）後面，不整份複製（兩萬筆的對話每次接新內容
/// 以前要複製一次，約 0.4ms）：每次換一個新的外層物件，畫面據此知道變了；`length` 是這一份看得到的
/// 長度，後面的是之後的狀態接上的。往前讀進更早的內容、重設時才換新的陣列。
class EventLog {
  EventLog({required this.list, required this.length, this.contentCursor});

  /// 整份清單都看得到（網頁端 buildTimelineIncremental 直接收陣列的寫法）。
  EventLog.of(List<TranscriptEvent> events) : this(list: events, length: events.length);

  final List<TranscriptEvent> list;
  final int length;
  final int? contentCursor;
}

final emptyLog = EventLog(list: [], length: 0);

/// 這一份看得到的事件（測試、少用的地方用；會複製一份）。
List<TranscriptEvent> logEvents(EventLog log) => log.list.sublist(0, log.length);

/// 增量建時間線用的快取：上一次的事件（與看得到的長度）、時間線、最後一份存檔，與存檔之前出現過的工具。
class TimelineCache {
  TimelineCache({
    required this.events,
    required this.length,
    required this.timeline,
    required this.checkpoint,
    required this.prior,
  });

  final List<TranscriptEvent> events;
  final int length;
  final Timeline timeline;
  final Checkpoint? checkpoint;
  final Set<String> prior;
}

Task _copyTask(Task task) => Task(id: task.id, subject: task.subject, status: task.status);

Map<String, Task> _copyTasks(Map<String, Task> tasks) => {
  for (final MapEntry(:key, :value) in tasks.entries) key: _copyTask(value),
};

Timeline buildTimeline(List<TranscriptEvent> events) => _build(events, events.length, null)!.timeline;

/// 增量建時間線：新事件接在上一次的後面（事件連線推來的新內容）時，從最後一輪結束的地方接著建，
/// 之前的項目沿用同一個物件（只重建最後這一輪，長對話每次新內容不必整份重算）；往前讀進更早的
/// 內容、換了對話或有晚到的結果時整份重建。結果跟整份重建一樣。手上是一般的清單時用 `EventLog.of` 包起來。
TimelineCache buildTimelineIncremental(EventLog events, TimelineCache? cache) {
  final list = events.list;
  final length = events.length;
  final old = cache?.events;
  final seen = cache?.length ?? 0;
  // 同一份可見事件不必重建；第一輪尚未收尾或紀錄為空時也沒有新的內容。
  if (cache != null && identical(list, old) && length == seen) return cache;
  final appended =
      old != null &&
      seen > 0 &&
      length >= seen &&
      identical(list[0], old[0]) &&
      identical(list[seen - 1], old[seen - 1]);
  if (cache != null && cache.checkpoint != null && appended) {
    final next = _build(list, length, cache);
    if (next != null) return next;
  }
  return _build(list, length, null)!;
}

/// `{ ...base, ...next }`：next 有的欄位蓋過 base 的。後端不送值是 null 的欄位（省略空欄位），null 就是事件裡沒有
/// 這個欄位。
CliStatus _spread(CliStatus? base, CliStatus next, {bool clearContext = false}) => CliStatus(
  model: next.model ?? base?.model,
  modelName: next.modelName ?? base?.modelName,
  effort: next.effort ?? base?.effort,
  permissionMode: next.permissionMode ?? base?.permissionMode,
  speed: next.speed ?? base?.speed,
  contextTokens: next.contextTokens ?? (clearContext ? null : base?.contextTokens),
  contextWindow: next.contextWindow ?? base?.contextWindow,
  contextUsage: next.contextUsage ?? (clearContext ? null : base?.contextUsage),
  limits: next.limits ?? base?.limits,
);

/// `{ ...last, recap }`：換掉回顧，其餘照抄（包括建時間線最後才補上的增刪行數）。
TurnItem _withRecap(TurnItem last, ({int? at, String text}) recap) => TurnItem(
  key: last.key,
  at: last.at,
  ms: last.ms,
  text: last.text,
  cost: last.cost,
  tps: last.tps,
  tokens: last.tokens,
  prompt: last.prompt,
  added: last.added,
  removed: last.removed,
  recap: recap,
);

/// 從存檔點（沒有就從頭）建時間線；遇到存檔點之前那些工具晚到的結果時傳回 null。
TimelineCache? _build(List<TranscriptEvent> events, int length, TimelineCache? cache) {
  var checkpoint = cache?.checkpoint;
  final from = checkpoint;
  final items = from != null ? cache!.timeline.items.sublist(0, from.items) : <Item>[];
  // 工具的 id 對到步驟裡的工具（ToolStep）或獨立成卡片的計畫（PlanItem）。
  final tools = <String, Object>{};
  final tasks = from != null ? _copyTasks(from.tasks) : <String, Task>{};
  final timeline = Timeline(items: items, tasks: []);
  if (from != null) {
    timeline.title = from.title;
    timeline.cost = from.cost;
    timeline.mode = from.mode;
    timeline.status = from.status;
    timeline.lastPromptAt = from.lastPromptAt;
    timeline.plan = from.plan;
    timeline.tasksStale = from.tasksStale;
  }
  // 存檔點之前出現過的工具（看得出哪些結果是晚到的）；這一次新出現的先記在 since，
  // 下一次存檔時併進去。
  final prior = from != null ? cache!.prior : <String>{};
  var since = <String>[];
  StepsItem? steps;
  // 這一輪的回覆文字，一輪結束時交給收尾列複製。
  var reply = <String>[];
  // 這一輪的提問：上一個收尾列之後最後一則你的訊息或斜杠命令（工作中插入的訊息不算，
  // 只有它時才退而用它）。中途被打斷、沒有收尾列的那一輪，由下一則訊息接手。
  String? asked;
  String? inserted;
  // 這一輪提問的時間，與這一輪有沒有停下來等過子代理（等過的那一輪，用時從提問算到收尾）。
  int? askedAt = from?.askedAt;
  var paused = false;
  // 這一輪提問的第一行（任務清單在這一輪開始時記成計畫的來源）。
  String? askedText = from?.askedText;
  // CLI 開始一份新的任務清單：記下是哪一輪的提問開始的；earlier 是清單裡原有的（都做完了）任務。
  void startPlan(List<String> earlier) {
    timeline.plan = (text: askedText, earlier: earlier.isNotEmpty ? earlier : null);
  }

  bool allDone() => tasks.values.every((task) => taskFinished(task.status));
  var index = from?.index ?? 0;
  // 項目的 key 用紀錄行的 uuid（沒有時用時間），同一行出了幾項再加上是第幾項。不用流水號：
  // 往上讀進更早的內容時前面多了項目，後面的 key 不能跟著變，不然整段清單重建，
  // 展開的步驟收回去、畫面也跳。
  final used = from != null ? Map.of(from.used) : <String, int>{};
  String key(String prefix, [Object? id]) {
    final base = id != null && id != '' ? '$prefix-$id' : '$prefix-#$index';
    index++;
    final count = used[base] ?? 0;
    used[base] = count + 1;
    return count != 0 ? '$base-$count' : base;
  }

  void close() {
    steps = null;
  }

  var lastTurn = -1;
  for (var at = length - 1; at >= (checkpoint?.event ?? 0); at--) {
    if (events[at] is TurnEvent) {
      lastTurn = at;
      break;
    }
  }
  for (var at = checkpoint?.event ?? 0; at < length; at++) {
    final event = events[at];
    switch (event) {
      case UserEvent():
        close();
        reply = [];
        final item = UserItem(
          key: key('u', event.uuid),
          uuid: event.uuid,
          at: event.at,
          text: event.text,
          images: event.images,
          origin: event.origin,
        );
        items.add(item);
        asked = item.key;
        askedAt = event.at;
        paused = false;
        final promptSource = event.origin?.preface?.body;
        final askedLine = (promptSource != null && promptSource.trim().isNotEmpty ? promptSource : event.text)
            .split('\n')
            .where((line) => line.trim().isNotEmpty)
            .firstOrNull
            ?.trim();
        askedText = askedLine ?? askedText;
        timeline.lastPromptAt = event.at ?? timeline.lastPromptAt;
        // 新的一輪：之後沒再動到的任務清單是之前那一輪留下的（工作中插入的訊息不算新的一輪）。
        timeline.tasksStale = true;
      case QueuedEvent():
        close();
        reply = [];
        final item = key('q', event.at);
        // 附了圖時跟你的訊息一樣照 uuid 讀圖（工作中插入的話附的圖）。
        items.add(
          UserItem(
            key: item,
            uuid: event.uuid,
            at: event.at,
            text: event.text,
            images: event.images,
            queued: true,
            origin: event.origin,
          ),
        );
        inserted ??= item;
        timeline.lastPromptAt = event.at ?? timeline.lastPromptAt;
      case CommandEvent():
        close();
        final item = key('c', event.uuid);
        items.add(CommandItem(key: item, at: event.at, name: event.name, args: event.args));
        asked = item;
        final args = event.args;
        askedText = '${event.name}${args != null && args.isNotEmpty ? ' $args' : ''}';
      case CommandOutputEvent():
        close();
        items.add(OutputItem(key: key('o', event.uuid), at: event.at, text: event.text, ansi: event.ansi));
      case AssistantEvent():
        close();
        final said = AssistantItem(
          key: key('a', event.uuid),
          uuid: event.uuid,
          cwd: event.cwd,
          at: event.at,
          text: event.text,
          model: event.model ?? timeline.status?.model,
          effort: timeline.status?.effort,
          fast: event.fast == true ? true : null,
          phase: event.phase,
        );
        items.add(said);
        // 複製的跟留在摺疊外面的一樣：旁白不算，有份量的說明算。
        if (event.phase != 'commentary' || said.standalone) reply.add(event.text);
      case ThinkingEvent():
        // 思考收進相鄰的步驟段裡成為其中一列，不再把步驟切碎；尚未出現任何步驟時先維持獨立思考塊，
        // 待第一個步驟出現時原地併入並沿用同一 key。工具之間沒有文字內容的空思考時間標記（Claude Code
        // 預設不存思考原文）照舊略過；連續多段思考合併為一列並取最新的標題。
        final text = event.text;
        final ms = event.ms;
        final heading = thoughtHeading(text, title: event.title);
        final line = heading ?? (text != null && text.trim().isNotEmpty ? thoughtFirstSentence(text) : null);
        if (steps case final current?) {
          if (text == null || text.isEmpty) break;
          final prev = current.steps.lastOrNull;
          if (prev is ThinkingStep) {
            prev.text = prev.text.isNotEmpty ? '${prev.text}\n\n$text' : text;
            if (ms != null && ms != 0) prev.ms = (prev.ms ?? 0) + ms;
            if (heading != null) prev.title = heading;
            if (line != null && line.isNotEmpty) prev.summary = line;
            break;
          }
          current.steps.add(
            ThinkingStep(key: key('h', event.uuid), at: event.at, text: text, ms: ms, title: heading, summary: line),
          );
          break;
        }
        final last = items.lastOrNull;
        if (last is ThoughtItem) {
          // 連續的思考併成一列，標題更新為最新一段。
          if (text != null && text.isNotEmpty) {
            final before = last.text;
            last.text = before != null && before.isNotEmpty ? '$before\n\n$text' : text;
          }
          if (ms != null && ms != 0) last.ms = (last.ms ?? 0) + ms;
          if (heading != null) last.title = heading;
          if (line != null && line.isNotEmpty) last.summary = line;
          break;
        }
        if ((text != null && text.isNotEmpty) || (ms != null && ms != 0)) {
          items.add(
            ThoughtItem(key: key('h', event.uuid), at: event.at, text: text, ms: ms, title: heading, summary: line),
          );
        }
      case ToolEvent():
        if (event.name == 'ExitPlanMode') {
          close();
          final plan = PlanItem(key: key('p', event.uuid), at: event.at, text: event.detail ?? '');
          items.add(plan);
          tools[event.id] = plan;
          since.add(event.id);
          break;
        }
        var group = steps;
        if (group == null) {
          final opening = items.lastOrNull;
          if (opening is ThoughtItem) {
            final hasOpeningBody =
                (opening.text != null && opening.text!.trim().isNotEmpty) ||
                (opening.title != null && opening.title!.trim().isNotEmpty) ||
                (opening.ms != null && opening.ms! >= 1000);
            group = StepsItem(
              key: opening.key,
              at: opening.at ?? event.at,
              steps: [
                if (hasOpeningBody)
                  ThinkingStep(
                    key: '${opening.key}:th',
                    at: opening.at,
                    text: opening.text ?? '',
                    ms: opening.ms,
                    title: opening.title,
                    summary: opening.summary,
                  ),
              ],
            );
            items[items.length - 1] = group;
            steps = group;
          } else {
            group = StepsItem(key: key('s', event.uuid), at: event.at, steps: []);
            steps = group;
            items.add(group);
          }
        }
        final step = ToolStep(
          key: key('k', event.id),
          at: event.at,
          id: event.id,
          uuid: event.uuid,
          cwd: event.cwd,
          name: event.name,
          summary: event.summary,
          detail: event.detail,
          description: event.description,
          reads: event.reads,
        );
        group.steps.add(step);
        tools[event.id] = step;
        since.add(event.id);
      case ResultEvent():
        final target = tools[event.id];
        if (target is ToolStep) {
          target.result = event;
        } else if (target is PlanItem) {
          target.result = event;
        } else if (prior.contains(event.id)) {
          // 存檔點之前那些工具晚到的結果：那幾項已經跟上一次共用，不能改，整份重建。
          return null;
        }
      case DescribeEvent():
        // 晚到的說明（Codex 跑完命令才寫出分類）：跟晚到的結果一樣處理。
        final target = tools[event.id];
        if (target is ToolStep) {
          target.description = event.text;
          if (event.reads != null) target.reads = event.reads;
        } else if (target == null && prior.contains(event.id)) {
          return null;
        }
      case TaskEvent():
        timeline.tasksStale = false;
        // 清單是空的或全做完了才新建：新的一份計畫。
        if (event.op == 'create' && allDone()) startPlan([...tasks.keys]);
        final status = event.status;
        final subject = event.subject;
        if (event.op == 'create') {
          tasks[event.id] = Task(id: event.id, subject: subject ?? '', status: _or(status, 'pending'));
        } else {
          final task = tasks[event.id];
          if (task != null) {
            if (status != null && status.isNotEmpty) task.status = status;
            if (subject != null && subject.isNotEmpty) task.subject = subject;
          } else if (subject != null && subject.isNotEmpty) {
            tasks[event.id] = Task(id: event.id, subject: subject, status: _or(status, 'pending'));
          }
        }
        // 刪除的任務不再顯示。
        if (status == 'deleted') tasks.remove(event.id);
      case TasksEvent():
        timeline.tasksStale = false;
        // 整份換掉（TodoWrite、Codex 的 update_plan）：有還沒做的項目，而且原本是空的、都做完了，或
        // 跟原本的沒有一項相同，才算新的一份計畫；中途加一項、改狀態，或只是列出清單（TaskList）不算。
        final before = {for (final task in tasks.values) task.subject};
        if (event.items.any((item) => !taskFinished(item.status)) &&
            (allDone() || !event.items.any((item) => before.contains(item.subject)))) {
          startPlan([]);
        }
        tasks.clear();
        for (final item in event.items) {
          tasks[item.id] = _copyTask(item);
        }
      case TitleEvent():
        timeline.title = event.text;
      case TurnEvent():
        close();
        final eventAt = event.at;
        items.add(
          TurnItem(
            key: key('d', event.at),
            at: event.at,
            // 停下來等過子代理的那一輪：CLI 記的用時只是最後一段（後端讀得到前面時已經改過，讀不到時
            // 這裡補上）。
            ms: paused && askedAt != null && eventAt != null ? max(event.ms, eventAt - askedAt) : event.ms,
            text: reply.isEmpty ? null : (reply.length == 1 ? reply.first : reply.join('\n\n')),
            cost: event.cost,
            tps: event.tps,
            tokens: event.tokens,
            prompt: asked ?? inserted,
          ),
        );
        reply = [];
        asked = inserted = null;
        paused = false;
        timeline.tasksStale = true;
        // 一輪結束：之後的事件不會再改到之前的項目（除了晚到的結果，見上面）。只在最後一輪
        // 結束時存一份狀態（每一輪都存的話，複製 key 的計數表會讓長對話慢上幾十倍）。
        if (at == lastTurn) {
          checkpoint = Checkpoint(
            event: at + 1,
            items: items.length,
            index: index,
            used: Map.of(used),
            tasks: _copyTasks(tasks),
            title: timeline.title,
            cost: timeline.cost,
            mode: timeline.mode,
            status: timeline.status,
            lastPromptAt: timeline.lastPromptAt,
            plan: timeline.plan,
            tasksStale: timeline.tasksStale,
            askedAt: askedAt,
            askedText: askedText,
          );
        }
        prior.addAll(since);
        since = [];
      case CompactEvent():
        close();
        items.add(CompactItem(key: key('x', event.at), at: event.at));
        if (timeline.status != null) timeline.status = _spread(timeline.status, CliStatus(), clearContext: true);
      case PauseEvent():
        // 先停下來等子代理：這一輪還沒完，提問與回覆留給真正收尾的那一輪。
        paused = true;
        close();
        items.add(PauseItem(key: key('p', event.at), at: event.at, agents: event.agents, workflows: event.workflows));
      case ErrorEvent():
        close();
        items.add(
          ErrorItem(key: key('e', event.at), at: event.at, text: event.text, attempt: event.attempt, max: event.max),
        );
      case NoticeEvent():
        close();
        items.add(NoticeItem(key: key('n', event.at), at: event.at, text: event.text, tool: event.tool));
      case FabricatedEvent():
        // 不進 reply：複製、分享的回答不含它。
        close();
        items.add(
          FabricatedItem(
            key: key('m', event.uuid),
            at: event.at,
            source: event.source,
            text: event.text,
            running: event.running,
          ),
        );
      case FallbackEvent():
        close();
        items.add(FallbackItem(key: key('f', event.at), at: event.at, from: event.from, to: event.to));
      case RecapEvent():
        // 講的是剛做完的那一輪：收在它的收尾列下面，不另起一列（看起來像回覆還沒完）。
        final last = items.lastOrNull;
        if (last is TurnItem) {
          items[items.length - 1] = _withRecap(last, (at: event.at, text: event.text));
        } else {
          close();
          items.add(RecapItem(key: key('r', event.at), at: event.at, text: event.text));
        }
      case CostEvent():
        timeline.cost = (usd: event.usd, added: event.added, removed: event.removed, ms: event.ms);
      case ModeEvent():
        timeline.mode = event.value;
      case StatusEvent(:final status):
        timeline.status = _spread(timeline.status, status);
        final mode = status.permissionMode;
        if (mode != null && mode.isNotEmpty) timeline.mode = mode;
    }
  }
  timeline.tasks = [...tasks.values];
  // 最後一段步驟裡還沒有結果的工具，就是 CLI 目前卡住（執行中或等批准）的那一步。
  final last = items.lastOrNull;
  if (last is StepsItem) {
    final open = last.steps.reversed.whereType<ToolStep>().where((step) => step.result == null).firstOrNull;
    if (open != null) timeline.open = open;
  }
  // 只有粗體標題、沒有內文的思考，若緊接著的步驟已使用同一句作為說明，不再重複列出一列。
  for (var at = from?.items ?? 0; at < items.length; at++) {
    final item = items[at];
    if (item is StepsItem) pruneRedundantThoughtSteps(item.steps);
  }
  // 每一輪的編輯增刪行數記在收尾列上（從上一個收尾列之後到這裡的編輯）。存檔點之前的收尾列
  // 已經算好了，從存檔點開始算（存檔點緊接在一個收尾列後面）。
  var added = 0;
  var removed = 0;
  for (var at = from?.items ?? 0; at < items.length; at++) {
    final item = items[at];
    if (item is StepsItem) {
      for (final step in item.steps) {
        final result = step is ToolStep && editTools.contains(step.name) ? step.result : null;
        if (result != null && result.ok) {
          added += result.added ?? 0;
          removed += result.removed ?? 0;
        }
      }
    }
    if (item is TurnItem) {
      if (added != 0 || removed != 0) {
        item.added = added;
        item.removed = removed;
      }
      added = removed = 0;
    }
  }
  return TimelineCache(events: events, length: length, timeline: timeline, checkpoint: checkpoint, prior: prior);
}

/// 思考內容照段落的標題切開：Codex 的思考摘要每段開頭是一行粗體標題（「**Running tests**」），對話裡
/// 寫成粗體、不帶星號，跟它的終端一樣。其餘照原樣。`title` 是 true（標題）或 null（內容，網頁端不寫這個欄位）。
List<({String text, bool? title})> thoughtParts(String text) {
  final parts = <({String text, bool? title})>[];
  var last = 0;
  // 標題底下緊接著內容（原文是空一行的兩段，標題已經加粗，不必再空開）。
  void body(int from, int to) {
    final slice = text.substring(from, to);
    final after = parts.lastOrNull?.title == true ? slice.replaceFirst(_blankLine, '\n') : slice;
    if (after.isNotEmpty) parts.add((text: after, title: null));
  }

  for (final match in _thoughtTitle.allMatches(text)) {
    body(last, match.start);
    parts.add((text: match.group(1)!, title: true));
    last = match.end;
  }
  body(last, text.length);
  return parts;
}

final _thoughtTitle = RegExp(r'^\*\*([^\n*][^\n]*?)\*\*', multiLine: true);
final _blankLine = RegExp(r'^\n\n');
final _extraBlankLines = RegExp(r'\n(?:[ \t]*\n){2,}');
final _leadingBlockMark = RegExp(r'^(?:\s*(?:#{1,6}\s+|[-*+]\s+|\d+\.\s+|>\s+))+');
final _sentenceBreak = RegExp(r'[。！？；]|[.!?](?=\s|$)');

/// 取出思考段落中的最新粗體標題；已由事件給定 [title] 時優先採用。
String? thoughtHeading(String? text, {String? title}) {
  final given = title?.trim();
  if (given != null && given.isNotEmpty) return given;
  if (text == null) return null;
  final trimmed = text.trimLeft();
  if (trimmed.isEmpty) return null;
  String? latest;
  for (final match in _thoughtTitle.allMatches(trimmed)) {
    final candidate = match.group(1)?.trim();
    if (candidate != null && candidate.isNotEmpty) latest = candidate;
  }
  return latest;
}

/// 判斷思考是否「只有一行粗體標題、沒有任何內文」；若是則傳回該標題，否則傳回 null。
String? singleHeadingOnlyThought(String? text, {String? title}) {
  final trimmed = text?.trim() ?? '';
  final given = title?.trim();
  if (trimmed.isEmpty) return (given != null && given.isNotEmpty) ? given : null;
  if (trimmed.length > 4 && trimmed.startsWith('**') && trimmed.endsWith('**') && !trimmed.contains('\n')) {
    final inner = trimmed.substring(2, trimmed.length - 2);
    if (!inner.contains('**') && inner.trim().isNotEmpty) {
      return (given != null && given.isNotEmpty) ? given : inner.trim();
    }
  }
  return null;
}

/// 移除只有粗體標題、沒有內文，且緊接著的工具步驟已經用同一句作為 [ToolStep.description] 的重複思考列。
void pruneRedundantThoughtSteps(List<Step> steps) {
  for (var i = steps.length - 2; i >= 0; i--) {
    final current = steps[i];
    final next = steps[i + 1];
    if (current is! ThinkingStep || next is! ToolStep) continue;
    final desc = next.description?.trim();
    if (desc == null || desc.isEmpty) continue;
    final onlyHeading = singleHeadingOnlyThought(current.text, title: current.title);
    if (onlyHeading != null && onlyHeading == desc) {
      steps.removeAt(i);
    }
  }
}

/// 沒有粗體標題時取思考的第一句（去除開頭的 Markdown 區塊記號與行內強調符號）。
String thoughtFirstSentence(String text) {
  for (final rawLine in text.replaceAll('\r\n', '\n').split('\n')) {
    var line = rawLine.trim();
    if (line.isEmpty) continue;
    line = line.replaceFirst(_leadingBlockMark, '').trim();
    line = line.replaceAll('**', '').replaceAll('__', '').replaceAll('`', '').replaceAll(RegExp(r'\s+'), ' ').trim();
    if (line.isEmpty || RegExp(r'^[-*_]{3,}$').hasMatch(line)) continue;
    final end = _sentenceBreak.firstMatch(line);
    return end != null ? line.substring(0, end.end).trim() : line;
  }
  return '';
}

/// 步驟清單裡思考列收合時顯示的一行字：有粗體標題寫標題，沒有就寫第一句。
String thoughtSummaryLine(String? text, {String? title, String? summary}) {
  final saved = summary?.trim();
  if (saved != null && saved.isNotEmpty) return saved;
  final heading = thoughtHeading(text, title: title);
  if (heading != null) return heading;
  return thoughtFirstSentence(text ?? '');
}

/// 思考展開與對話搜尋共用的正規化全文：去除首尾空白，連續的空行只留一個。
String normalizeThoughtText(String? text, {String? title}) {
  final normalized = (text ?? '').replaceAll('\r\n', '\n').trim();
  final source = normalized.isNotEmpty ? normalized : (title?.trim() ?? '');
  if (source.isEmpty) return '';
  return source.replaceAll(_extraBlankLines, '\n\n');
}

final _standaloneHeadingLine = RegExp(r'^(?:#{1,6}\s+(.+)|\*\*([^*\n]+)\*\*|__([^_\n]+)__)$');

/// 拆分步驟內思考列的單行標題與展開後內文：若原文首行是與 [summary] 相同的獨立 Markdown／粗體標題行，展開區剝除該首行
/// 以免同一句標題上下重複（[headerStripped] 為真）；若首行是一般正文句子，展開區保留完整原文。
({String summary, String body, bool headerStripped}) splitThoughtHeaderAndBody(ThinkingStep step) {
  final rawBody = normalizeThoughtText(step.text, title: step.title);
  final summary = thoughtSummaryLine(step.text, title: step.title, summary: step.summary);
  if (rawBody.isEmpty || summary.isEmpty) {
    return (summary: summary, body: rawBody, headerStripped: false);
  }
  final nl = rawBody.indexOf('\n');
  final firstLine = (nl < 0 ? rawBody : rawBody.substring(0, nl)).trim();
  final match = _standaloneHeadingLine.firstMatch(firstLine);
  final headingText = (match?.group(1) ?? match?.group(2) ?? match?.group(3))?.trim();
  if (headingText == null || headingText != summary.trim()) {
    return (summary: summary, body: rawBody, headerStripped: false);
  }
  final rest = nl < 0 ? '' : rawBody.substring(nl + 1).trimLeft();
  return (summary: summary, body: rest, headerStripped: true);
}

// TOOL_LABELS 與 toolLabel 在 tools.dart（檔案開頭轉出去）。

const editTools = {'Edit', 'MultiEdit', 'Write', 'NotebookEdit'};

// 思考強度照 CLI 的英文名稱（Codex 把 xhigh 叫 Extra high）。
const effortLabels = <String, String>{
  'auto': 'Auto',
  'none': 'None',
  'minimal': 'Minimal',
  'low': 'Low',
  'medium': 'Medium',
  'high': 'High',
  'xhigh': 'Extra high',
  'max': 'Max',
  'ultra': 'Ultra',
};

String duration(num ms) {
  // 網頁端是 Math.max(0, Math.round(ms / 100) / 10)：先取整再除，結果一樣，也不會出現 -0。
  if (ms < 1000) return '${_number(max(0, _round(ms / 100)) / 10)}s';
  final seconds = _round(ms / 1000);
  if (seconds < 60) return '${seconds}s';
  final minutes = seconds ~/ 60;
  if (minutes < 60) return '${minutes}m ${seconds % 60}s';
  return '${minutes ~/ 60}h ${minutes % 60}m';
}

/// mergePage 的讀法（網頁端的 `'initial' | 'newer' | 'older'`）。
enum PageDirection { initial, newer, older }

/// 合併新一頁事件：增量接在後面（接在同一個陣列後面，見 EventLog），較早的頁面接在前面（換新陣列），
/// 重設時整個換掉。
({EventLog events, int start, int cursor}) mergePage(
  ({EventLog events, int start, int cursor})? current,
  TranscriptPage page,
  PageDirection direction,
) {
  if (current == null || direction == PageDirection.initial || page.reset == true) {
    return (events: EventLog(list: page.events, length: page.events.length), start: page.start, cursor: page.cursor);
  }
  final list = current.events.list;
  final length = current.events.length;
  if (direction == PageDirection.older) {
    final merged = [...page.events, ...(length == list.length ? list : list.sublist(0, length))];
    return (
      events: EventLog(list: merged, length: merged.length, contentCursor: current.events.contentCursor),
      start: page.start,
      cursor: current.cursor,
    );
  }
  if (page.events.isEmpty) return (events: current.events, start: current.start, cursor: page.cursor);
  // 這一份正好看到陣列的尾巴才接在後面；不然（同一個舊狀態被重算第二次，尾巴已經接過了）複製
  // 看得到的那一段再接，不動別的狀態看得到的部分。
  var next = list;
  if (length == list.length) {
    list.addAll(page.events);
  } else {
    next = [...list.sublist(0, length), ...page.events];
  }
  final content = page.events.any(
    (event) => switch (event) {
      AssistantEvent() || ToolEvent() || ResultEvent() || CommandOutputEvent() || RecapEvent() || ErrorEvent() => true,
      ThinkingEvent(:final text) => text != null && text.isNotEmpty,
      _ => false,
    },
  );
  return (
    events: EventLog(
      list: next,
      length: next.length,
      contentCursor: content ? page.cursor : current.events.contentCursor,
    ),
    start: current.start,
    cursor: page.cursor,
  );
}

/// 一輪摺疊列上的模型名稱：只要系列與版本（「Opus 5.5」），不標上下文大小。`claude-opus-5-5` → Opus 5.5；
/// `claude-opus-5[1m]` → Opus 5 · 1M（摺疊列上去掉「· 1M」）。`<synthetic>` 這類合成的不顯示。
String? turnModel(String? id) {
  if (id == null || id.isEmpty || id.startsWith('<')) return null;
  return modelLabel(CliStatus(model: id)).replaceFirst(_wideSuffix, '');
}

final _wideSuffix = RegExp(r' · 1M$');

/// 模型自行寫入的訊息在對話裡的那一行說明；確定它說的任務還在執行時才寫最後一句。
String fabricatedText(FabricatedItem item) =>
    [item.source == 'user' ? '模型自行写入的用户消息，并非你发送' : '模型自行写入的系统消息，内容未经证实', if (item.running) '该任务当时仍在运行'].join('；');

/// 模型中途回退的那一條通知：「模型从 Opus 5.5 切换到 Opus 4.8」（認不出的模型 ID 照原樣）。
String fallbackText(String from, String to) => '模型从 ${turnModel(from) ?? from} 切换到 ${turnModel(to) ?? to}';

/// 模型 ID 去掉經代理、雲端平台轉送時加在前面的路由：`sub2/gpt-6.1-sol`（自訂的 Codex 供應者）、
/// `us.anthropic.claude-opus-5-5-…`（Bedrock）都只看後面的模型名稱（跟後端 pricing.rs 的 bare_model 一樣）。
String bareModel(String id) {
  final tail = id.substring(id.lastIndexOf('/') + 1);
  final at = ['claude-', 'gpt-', 'gemini-'].map((family) => tail.indexOf(family)).where((index) => index >= 0).toList();
  return at.isNotEmpty ? tail.substring(at.reduce(min)) : tail;
}

/// Codex（OpenAI）模型的顯示名稱，跟 Codex 自己的寫法一樣：gpt-5.1-codex-max → GPT-5.1-Codex-Max。
String gptName(String id) {
  if (!id.startsWith('gpt-')) return id;
  final parts = id
      .substring(4)
      .split('-')
      .map((part) => _letterFirst.hasMatch(part) ? '${part[0].toUpperCase()}${part.substring(1)}' : part);
  return ['GPT', ...parts].join('-');
}

final _letterFirst = RegExp('^[a-z]', caseSensitive: false);

String modelLabel([CliStatus? status]) {
  final name = status?.modelName;
  if (name != null && name.isNotEmpty) return name.replaceFirst(_millionContext, ' · 1M');
  final raw = status?.model;
  if (raw == null || raw.isEmpty) return '模型';
  // Claude 的模型寫成「Opus 5.5」；Codex 的照它自己的寫法（GPT-5.5），經代理的去掉前面的路由。
  final id = bareModel(raw);
  if (!id.startsWith('claude-')) return gptName(id);
  final wide = id.contains('[1m]');
  final parts = id.replaceFirst(_wideTag, '').replaceFirst(_claudePrefix, '').split('-');
  final family = parts[0].isNotEmpty ? '${parts[0][0].toUpperCase()}${parts[0].substring(1)}' : id;
  // 版本只取短的數字（5、5）；日期（20260101）、Bedrock 的 v1:0 不算。
  final version = parts.skip(1).where(_shortNumber.hasMatch).join('.');
  return '$family${version.isNotEmpty ? ' $version' : ''}${wide ? ' · 1M' : ''}';
}

final _millionContext = RegExp(r'\s*\(1M context\)', caseSensitive: false);
final _wideTag = RegExp(r'\[1m\]$');
final _claudePrefix = RegExp('^claude-');
final _shortNumber = RegExp(r'^\d{1,2}$');

/// 上下文用量（百分比，0–100）；沒有用量時為 null。模型名含 1M／opus-4-6／opus-5 或超過 20 萬時視為 1M 視窗。
/// `window` 是別處得知的視窗大小（會話上限、過期 statusLine 或模型目錄），比紀錄猜的準，有就用它。
({int percent, int tokens, int window})? contextShare([CliStatus? status, int? window]) {
  final tokens = status?.contextTokens;
  if (tokens == null || tokens == 0) return null;
  final wide =
      (status?.model != null && _wideContextModel.hasMatch(status!.model!)) ||
      (status?.modelName != null && _wideContextModel.hasMatch(status!.modelName!));
  window ??= status?.contextWindow ?? ((wide || tokens > 200000) ? 1000000 : 200000);
  final share = (tokens / window) * 100;
  // 視窗是 0 時 JS 算出 Infinity、Math.min 取 100；Dart 的整數裝不下 Infinity，直接寫 100。
  return (percent: share.isFinite ? min(100, _round(share)) : 100, tokens: tokens, window: window);
}

final _wideContextModel = RegExp(
  r'(\[1m\]|\b1m\b|opus[-_\s]?4[-._]6|opus[-_\s]?5|sonnet[-_\s]?5)',
  caseSensitive: false,
);

/// 紀錄裡這一步（工具呼叫的 ID）已經有結果：提問答過了（在終端裡答的也算）。
bool toolAnswered(List<Item> items, String id) => items.any(
  (item) => item is StepsItem && item.steps.any((step) => step is ToolStep && step.id == id && step.result != null),
);
