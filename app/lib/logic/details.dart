// 右側欄「详情」用的純函式。對應 web/src/details.ts：這一輪讀過的檔、改了什麼、標題下的狀態、路徑與 ID 的寫法，與「用量与上下文」
// 那一段（每一輪的用時與花費、長條圖的刻度與位置、token 與花費的組成、按模型、上下文與額度、工具的使用次數）；測試在
// test/logic/details_test.dart（搬自 details.test.ts）。
import 'dart:math' as math;

import '../api/models.dart' show Json, Session;
import '../cli/agy_auto_mode.dart' show AgyAutoStatus, agyDisplayMode;
import '../cli/session.dart' show OptionOverride;
import 'context_detail.dart' show ContextDetail;
import 'files.dart' show summaryPath;
import 'format.dart';
import 'limits.dart' show Limit, limitLabel, resetText;
import 'paths.dart' show isAbsolutePath, isWindowsPath, joinPath, pathSeparator, windowsParts;
import 'transcript.dart';
import 'usage.dart' show UsageModel, UsageTokens, formatTokens, totalTokens;

/// 這一輪讀過的一個檔：路徑與完整路徑（工具呼叫時的工作目錄加上相對路徑）。
typedef ReadFile = ({String path, String? full});

final _trailingSlashes = RegExp(r'/+$');

/// 最後一輪讀過的檔（「这一轮读过」）：Read 工具的路徑，與 Codex 讀檔命令的分類（reads），照讀的先後、同一個只算一次，
/// 讀失敗的不算。最後一輪從最後一個開始新一輪的提問算起（工作中插進去的訊息不算新的一輪）；那個提問還沒讀進來時，讀進來的
/// 都算。
List<ReadFile> roundReads(List<Item> items) {
  var from = 0;
  for (var index = items.length - 1; index >= 0; index--) {
    final item = items[index];
    if (item is UserItem && item.queued != true && !insertedAt(items, index)) {
      from = index;
      break;
    }
  }
  final files = <String, ReadFile>{};
  for (var index = from; index < items.length; index++) {
    final item = items[index];
    if (item is! StepsItem) continue;
    for (final step in item.steps) {
      if (step is! ToolStep || step.result?.ok == false) continue;
      final paths = step.name == 'Read' ? [summaryPath(step.summary)] : (step.reads ?? const <String>[]);
      for (final path in paths) {
        if (path.isEmpty || files.containsKey(path)) continue;
        final cwd = step.cwd;
        final full = cwd != null && cwd.isNotEmpty && !isAbsolutePath(path) && !path.startsWith('~')
            ? joinPath(cwd.replaceFirst(_trailingSlashes, ''), path)
            : null;
        files[path] = (path: path, full: full);
      }
    }
  }
  return files.values.toList();
}

/// 整段對話編輯了幾個檔、加減幾行。
({int files, int added, int removed}) editTotals(List<Item> items) {
  final files = <String>{};
  var added = 0;
  var removed = 0;
  for (final item in items) {
    if (item is! StepsItem) continue;
    for (final step in item.steps) {
      final result = step is ToolStep ? step.result : null;
      if (step is! ToolStep || !editTools.contains(step.name) || result == null || !result.ok) continue;
      final path = summaryPath(step.summary);
      if (path.isEmpty) continue;
      files.add(path);
      added += result.added ?? 0;
      removed += result.removed ?? 0;
    }
  }
  return (files: files.length, added: added, removed: removed);
}

/// CLI 現在的設定（「会话信息」的模型、思考强度、速度與审批模式，標題下的模型）。
typedef CliSettings = ({String? model, String? effort, bool fast, String? mode});

/// 與輸入卡下方的選項列同一套規則：剛改的設定（[overrides]，CLI 還沒回報）優先，再來是一小時內的 statusLine，最後是對話紀錄。
/// 速度也一樣：剛切的快速模式（`fast`，Codex 要到下一輪才寫進紀錄）照剛切的值顯示，與輸入卡上的膠囊保持一致。
/// 審批模式的名稱照 CLI（[modeName]，見適配器的 modeLabel）。
CliSettings cliSettings(
  Json? line,
  CliStatus? status, {
  OptionOverride overrides = const OptionOverride(),
  required int now,
  String Function(String mode)? modeName,
  String? agent,
  AgyAutoStatus? agyAutoStatus,
  bool awaitBackendCheck = false,
}) {
  final at = line?['at'];
  final fresh = at is num && at != 0 && now - at < 3600000 ? line : null;
  final display = (fresh?['model'] as Map?)?['display_name'];
  final level = (fresh?['effort'] as Map?)?['level'];
  final fastMode = fresh?['fast_mode'];
  final isAgy = agent == 'agy' || (fresh != null && fresh['product'] == 'antigravity');
  final lineMode = fresh?['permission_mode'];
  final rawMode = overrides.mode ?? (lineMode is String && lineMode.isNotEmpty ? lineMode : status?.permissionMode);
  final mode = isAgy
      ? (overrides.mode != null &&
                (overrides.mode != 'auto' ||
                    ((agyAutoStatus?.available ?? !awaitBackendCheck) && fresh?['auto_mode_available'] != false))
            ? overrides.mode
            : agyDisplayMode(
                reportedMode: rawMode,
                autoStatus: agyAutoStatus,
                statusLine: fresh,
                awaitBackendCheck: awaitBackendCheck,
              ))
      : rawMode;
  return (
    model:
        overrides.model ??
        (display is String && display.isNotEmpty
            ? display.replaceFirst(RegExp(r'\s*\(1M context\)', caseSensitive: false), ' · 1M')
            : (status?.model ?? '').isNotEmpty || (status?.modelName ?? '').isNotEmpty
            ? modelLabel(status)
            : null),
    effort: overrides.effort ?? (level is String && level.isNotEmpty ? level : status?.effort),
    fast: overrides.fast ?? (fastMode is bool ? fastMode : status?.speed == 'fast'),
    mode: overrides.modeText ?? (mode != null && mode.isNotEmpty ? (modeName?.call(mode) ?? mode) : null),
  );
}

/// 標題下面的狀態：狀態點與會話欄相同，文字說 CLI 現在在做什麼；tone 是 attention、busy、idle、ended。
typedef HeadStatus = ({SessionState glyph, String text, String tone});

HeadStatus headStatus(Session session, int now) {
  final state = sessionState(session, now);
  if (session.status != 'running') {
    final code = session.exitCode;
    return (
      glyph: state,
      text: state == SessionState.exited && code != null && code != 0 ? '已结束 · 退出码 $code' : stateLabels[state]!,
      tone: 'ended',
    );
  }
  final row = rowStatus(session, now, false);
  // 正在重新連線模型服務：說明灰、照會話行那一句，不寫「空闲」。
  if (row != null && row.tone == RowTone.idle && retryText(session.cli) != null) {
    return (glyph: SessionState.running, text: row.text, tone: 'idle');
  }
  if (row?.tone == RowTone.attention) return (glyph: SessionState.attention, text: row!.text, tone: 'attention');
  if (row?.tone == RowTone.busy) return (glyph: SessionState.running, text: row!.text, tone: 'busy');
  final text = row?.text ?? '';
  return (glyph: SessionState.running, text: text.isNotEmpty ? '空闲 · $text' : '空闲', tone: 'idle');
}

/// 路徑放不下時從前面一段一段省略的寫法：/a/b/c/d → …/b/c/d → …/c/d → …/d。
List<String> pathCandidates(String path) {
  if (isWindowsPath(path)) {
    final sep = pathSeparator(path);
    final parts = windowsParts(path);
    final stripped = path.replaceFirst(RegExp(r'[\\/]+$'), '');
    final trimmed = stripped.isEmpty ? path : stripped;
    return [trimmed, for (var start = 1; start < parts.length; start++) '…$sep${parts.sublist(start).join(sep)}'];
  }
  final stripped = path.replaceFirst(_trailingSlashes, '');
  final trimmed = stripped.isEmpty ? path : stripped;
  final parts = trimmed.split('/').where((part) => part.isNotEmpty).toList();
  return [trimmed, for (var start = 1; start < parts.length; start++) '…/${parts.sublist(start).join('/')}'];
}

/// 長的 ID 只留前 8 個字。
String shortId(String id) => id.length > 8 ? '${id.substring(0, 8)}…' : id;

String _two(int value) => value.toString().padLeft(2, '0');

/// 開始於：今天、昨天寫字，其他日子寫月/日，後面是時刻。
String dayTime(int at, int now) {
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  final time = '${_two(date.hour)}:${_two(date.minute)}';
  final today = DateTime.fromMillisecondsSinceEpoch(now);
  final days =
      DateTime(today.year, today.month, today.day).difference(DateTime(date.year, date.month, date.day)).inHours / 24;
  if (days.round() == 0) return '今天 $time';
  if (days.round() == 1) return '昨天 $time';
  return '${date.month}/${date.day} $time';
}

// ── 「用量与上下文」：每一輪的用時與花費、長條圖的刻度與位置、token 組成、按模型、上下文與額度、工具的使用次數 ──

/// 長條圖裡的一輪：你的一則提問到下一則提問之前（中途插入的訊息算在這一輪裡）。
class TurnPoint {
  const TurnPoint({required this.key, this.prompt, this.at, this.ms, this.cost, this.live = false});

  /// 跳過去用的 key：那一輪的提問；頁首落在一輪中間、看不到提問時是收尾列。
  final String key;

  /// 提問的第一行（讀出列用）；看不到提問時省略。
  final String? prompt;

  /// 開始的時刻（送出提問）；看不到提問時是結束的時刻。
  final int? at;

  /// 用時：有收尾列時用它的；沒有時從提問算到這一輪最後的內容。
  final int? ms;

  /// 這一輪依 API 標價估算的花費，只有收尾列帶得出來。
  final double? cost;

  /// CLI 還在做的最後一輪：用時還會變長。
  final bool live;

  TurnPoint withLive() => TurnPoint(key: key, prompt: prompt, at: at, ms: ms, cost: cost, live: true);

  @override
  bool operator ==(Object other) =>
      other is TurnPoint &&
      other.key == key &&
      other.prompt == prompt &&
      other.at == at &&
      other.ms == ms &&
      other.cost == cost &&
      other.live == live;

  @override
  int get hashCode => Object.hash(key, prompt, at, ms, cost, live);

  @override
  String toString() => 'TurnPoint($key, $prompt, $at, $ms, $cost${live ? ', live' : ''})';
}

/// 一項裡最晚的時刻：步驟鏈看每個步驟與它的結果。
int? _lastAt(Item item) {
  var at = item.at;
  if (item is StepsItem) {
    for (final step in item.steps) {
      final time = step is ToolStep ? (step.result?.at ?? step.at) : step.at;
      if (time != null && (at == null || time > at)) at = time;
    }
  }
  return at;
}

/// 提問的第一行（讀出列只放得下一行）；只有圖片時寫「图片」。
String? _firstLine(UserItem item) {
  final line = item.text.trim().split('\n').first.trim();
  if (line.isNotEmpty) return line.length > 120 ? '${line.substring(0, 120)}…' : line;
  return (item.images ?? 0) > 0 ? '图片' : null;
}

class _Draft {
  _Draft({required this.key, this.prompt, this.start, this.end, this.closed = false});

  final String key;
  final String? prompt;
  final int? start;
  int? end;
  int? ms;
  double? cost;
  int? finished;
  bool closed;

  TurnPoint finish() {
    final start = this.start, end = this.end;
    final clocked = start != null && end != null && end > start ? end - start : null;
    return TurnPoint(key: key, prompt: prompt, at: start ?? finished, ms: ms ?? clocked, cost: cost);
  }
}

/// 時間軸切成一輪一輪：分段與對話視圖相同（中途插入的訊息、SDK 在工具結果後面送進來的訊息算在這一輪裡）；收尾列之後
/// 再來的訊息一定是新的一輪。斜杠命令與它的輸出不算一輪。長對話先只讀最後一頁，頁首落在一輪中間時，有收尾列才算進來
/// （看不到提問，用收尾列跳過去）。[working]：CLI 正在工作，最後一輪還沒有收尾列時標成進行中。
List<TurnPoint> turnSeries(List<Item> items, {bool working = false}) {
  final inserted = insertedKeys(items);
  final points = <TurnPoint>[];
  _Draft? draft;
  var command = false;
  for (final item in items) {
    if (item is UserItem && (!inserted.contains(item.key) || (draft != null && draft.closed && item.queued != true))) {
      if (draft != null) points.add(draft.finish());
      command = false;
      draft = _Draft(key: item.key, prompt: _firstLine(item), start: item.at, end: item.at);
      continue;
    }
    if (item is CommandItem) {
      if (draft != null) points.add(draft.finish());
      draft = null;
      command = true;
      continue;
    }
    if (item is TurnItem) {
      if (draft == null && !command) draft = _Draft(key: item.key, closed: true);
      if (draft != null) {
        draft.ms = (draft.ms ?? 0) + item.ms;
        if (item.cost != null) draft.cost = (draft.cost ?? 0) + item.cost!;
        draft.finished ??= item.at;
        draft.closed = true;
      }
      continue;
    }
    // 一輪結束之後才出現的項目（背景工作完成的通知、壓縮紀錄）不算進用時。
    if (draft == null || draft.closed || item is NoticeItem || item is CompactItem) continue;
    final at = _lastAt(item);
    if (at != null && (draft.end == null || at > draft.end!)) draft.end = at;
  }
  if (draft != null) {
    final open = !draft.closed;
    points.add(draft.finish());
    if (working && open) points[points.length - 1] = points.last.withLive();
  }
  return points;
}

/// 已載入的各輪合計：用時只算做完的（進行中的那一輪還會變長）；累計用時含還在做的那一輪到目前為止的。
typedef TurnSummary = ({int count, int timed, int totalMs, int longestMs, int spentMs, int priced, double totalCost});

TurnSummary summarizeTurns(List<TurnPoint> points) {
  var timed = 0, totalMs = 0, longestMs = 0, spentMs = 0, priced = 0;
  var totalCost = 0.0;
  for (final point in points) {
    final ms = point.ms;
    if (ms != null) spentMs += ms;
    if (ms != null && !point.live) {
      timed++;
      totalMs += ms;
      if (ms > longestMs) longestMs = ms;
    }
    if (point.cost != null) {
      priced++;
      totalCost += point.cost!;
    }
  }
  return (
    count: points.length,
    timed: timed,
    totalMs: totalMs,
    longestMs: longestMs,
    spentMs: spentMs,
    priced: priced,
    totalCost: totalCost,
  );
}

/// 內容的簡短指紋：時間軸每次都整個重建，指紋一樣時沿用上一次的清單，圖表不用重畫。
String turnsSignature(List<TurnPoint> points) =>
    points.map((point) => '${point.key}:${point.ms ?? ''}:${point.cost ?? ''}:${point.live ? 1 : 0}').join('|');

/// 長條圖最多畫最近幾輪。
const chartTurns = 30;

// 用時的刻度上限：一半也是整數單位的時長（5s、15s、1m、2m、3m、5m…）。
const _durationSteps = [10, 20, 30, 60, 120, 240, 360, 600, 1200, 1800, 3600, 7200, 14400, 21600, 43200, 86400];

int durationCeiling(num ms) {
  for (final seconds in _durationSteps) {
    if (seconds * 1000 >= ms) return seconds * 1000;
  }
  return (ms / 86400000).ceil() * 86400000;
}

/// 刻度上的時長：整數的時、分、秒（30s、2m、1h）。
String durationTick(num ms) {
  final seconds = (ms / 1000).round();
  if (seconds >= 3600 && seconds % 3600 == 0) return '${seconds ~/ 3600}h';
  if (seconds >= 60 && seconds % 60 == 0) return '${seconds ~/ 60}m';
  return '${seconds}s';
}

/// JS 的 Number 轉字串：整數不寫小數點。
String _js(double value) => value == value.roundToDouble() ? value.round().toString() : value.toString();

/// 刻度上的金額：三位有效數字、不補零（$0.25、$2.5、$10）。
String costTick(double value) {
  if (!(value > 0)) return r'$0';
  if (value >= 100) {
    final digits = value.round().toString();
    final grouped = digits.replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ',');
    return '\$$grouped';
  }
  return '\$${_js(double.parse(value.toStringAsPrecision(3)))}';
}

/// 一條長條：第幾格與位置。
typedef Bar = ({int index, double x, double y, double width, double height});

/// 長條的位置：每一輪一格，長條置中在格子裡、寬度有上限（輪數少時不會變成粗方塊），相鄰的長條之間至少留 gap 的底色縫。
/// 有值但很小的至少 minHeight 高，看得出有；沒有值的不畫。
({double slot, List<Bar> bars}) barLayout(
  List<double?> values,
  double width,
  double height,
  double ceiling, {
  double maxWidth = 18,
  double gap = 2,
  double minHeight = 2,
}) {
  final count = values.length;
  if (count == 0 || width <= 0 || height <= 0 || !(ceiling > 0)) return (slot: 0.0, bars: const <Bar>[]);
  final slot = width / count;
  final barWidth = math.max(1.0, math.min(maxWidth, slot - gap));
  final bars = <Bar>[];
  for (final (index, value) in values.indexed) {
    if (value == null || !(value > 0)) continue;
    final tall = math.min(height, math.max(minHeight, value / ceiling * height));
    bars.add((index: index, x: index * slot + (slot - barWidth) / 2, y: height - tall, width: barWidth, height: tall));
  }
  return (slot: slot, bars: bars);
}

/// token 組成依這個順序排：輸入、快取讀取、快取寫入、輸出。
const partLabels = {'input': '输入', 'cacheRead': '缓存读取', 'cacheWrite': '缓存写入', 'output': '输出'};

/// 組成的一段：佔全部的比例（0–1）。
typedef Part = ({String key, double value, double share});

int _tokensOf(UsageTokens tokens, String key) => switch (key) {
  'input' => tokens.input,
  'cacheRead' => tokens.cacheRead,
  'cacheWrite' => tokens.cacheWrite,
  _ => tokens.output,
};

/// token 組成的各段；是 0 的不列（例如 Codex 沒有快取寫入）。
List<Part> compositionParts(UsageTokens tokens) {
  final total = totalTokens(tokens);
  if (!(total > 0)) return const [];
  return [
    for (final key in partLabels.keys)
      if (_tokensOf(tokens, key) > 0)
        (key: key, value: _tokensOf(tokens, key).toDouble(), share: _tokensOf(tokens, key) / total),
  ];
}

/// 花費依 token 類別（各模型的拆分加總，[costs] 是每個模型的拆分，查不到價格的是 null）；沒有任何拆分時是空的。
List<Part> costParts(Iterable<Map<String, double>?> costs) {
  final sums = {for (final key in partLabels.keys) key: 0.0};
  var any = false;
  for (final split in costs) {
    if (split == null) continue;
    any = true;
    for (final key in partLabels.keys) {
      sums[key] = sums[key]! + (split[key] ?? 0);
    }
  }
  final total = sums.values.fold(0.0, (sum, value) => sum + value);
  if (!any || !(total > 0)) return const [];
  return [
    for (final key in partLabels.keys)
      if (sums[key]! > 0) (key: key, value: sums[key]!, share: sums[key]! / total),
  ];
}

/// 按模型的一列：花費（整段都查不到價格時用 token 數排）、回覆幾次、佔全部的比例（有花費時以花費算）。
typedef ModelShare = ({String key, String agent, String model, double? cost, int tokens, int messages, double share});

/// 依模型：花費（或 token）由多到少，算出各自的比例；同一個模型 ID 只會有一列。
List<ModelShare> modelShares(List<UsageModel> models) {
  final priced = models.any((model) => model.costUsd != null);
  final rows = [
    for (final model in models)
      if (totalTokens(model) > 0 || (model.costUsd ?? 0) > 0) model,
  ];
  double weight(UsageModel model) => priced ? (model.costUsd ?? 0) : totalTokens(model).toDouble();
  final total = rows.fold(0.0, (sum, model) => sum + weight(model));
  final indexed = [for (final (index, model) in rows.indexed) (index, model)]
    ..sort((a, b) {
      final order = weight(b.$2).compareTo(weight(a.$2));
      return order != 0 ? order : a.$1.compareTo(b.$1);
    });
  return [
    for (final (_, model) in indexed)
      (
        key: '${model.agent}:${model.model}',
        agent: model.agent,
        model: model.model,
        cost: model.costUsd,
        tokens: totalTokens(model),
        messages: model.messages,
        share: total > 0 ? weight(model) / total : 0.0,
      ),
  ];
}

/// 輸入這一側（新輸入、快取讀取、快取寫入）有多少是從快取讀的（0–1）；沒有輸入時是 null。
double? cacheHitRate(UsageTokens tokens) {
  final input = tokens.input + tokens.cacheRead + tokens.cacheWrite;
  return input > 0 ? tokens.cacheRead / input : null;
}

/// 堆疊條的一段。
typedef Segment = ({String key, double x, double width});

/// 水平堆疊條的區段：依比例分寬度，區段之間留 gap 的底色縫。很小但不是 0 的區段至少 min 寬（差額從其他區段依比例扣），
/// 太窄放不下時才全部照比例。
List<Segment> stackSegments(List<({String key, double value})> parts, double width, {double gap = 2, double min = 3}) {
  final shown = [
    for (final part in parts)
      if (part.value > 0) part,
  ];
  if (shown.isEmpty || width <= 0) return const [];
  final room = math.max(0.0, width - gap * (shown.length - 1));
  final widths = <String, double>{};
  final fixed = <String>{};
  if (room >= min * shown.length) {
    // 固定成最小寬度之後，剩下的區段分到的寬度變少，可能又有變太小的：重複到沒有變化。
    while (true) {
      final free = [
        for (final part in shown)
          if (!fixed.contains(part.key)) part,
      ];
      final freeRoom = room - fixed.length * min;
      final freeTotal = free.fold(0.0, (sum, part) => sum + part.value);
      final small = [
        for (final part in free)
          if (part.value / freeTotal * freeRoom < min) part,
      ];
      if (small.isEmpty || small.length == free.length) {
        for (final part in free) {
          widths[part.key] = part.value / freeTotal * freeRoom;
        }
        break;
      }
      fixed.addAll(small.map((part) => part.key));
    }
    for (final key in fixed) {
      widths[key] = min;
    }
  } else {
    final total = shown.fold(0.0, (sum, part) => sum + part.value);
    for (final part in shown) {
      widths[part.key] = part.value / total * room;
    }
  }
  var x = 0.0;
  final segments = <Segment>[];
  for (final part in shown) {
    final segment = (key: part.key, x: x, width: widths[part.key] ?? 0.0);
    segments.add(segment);
    x += segment.width + gap;
  }
  return segments;
}

/// 一條用量：上下文或方案額度的一個時間窗；[note] 是右邊的小字（上下文是用了多少，額度是什麼時候重置），[title] 是完整說明。
typedef Meter = ({String key, String label, int percent, String? note, String? title});

/// 上下文在前，接著是 CLI 回報的各個額度時間窗。
List<Meter> meterList(ContextDetail? context, List<Limit> limits, int now) {
  final meters = <Meter>[
    if (context != null)
      (
        key: 'context',
        label: '上下文',
        percent: context.percent,
        note: '${formatTokens(context.tokens)} / ${formatTokens(context.window)}',
        title: '上下文已用 ${context.percent}%',
      ),
  ];
  for (final limit in limits) {
    final label = limitLabel(limit);
    final percent = limit.usedPercent.round();
    final resetsAt = limit.resetsAt;
    final resets = resetsAt != null && resetsAt != 0;
    meters.add((
      key: 'limit:${limit.kind}',
      label: label,
      percent: percent,
      note: limit.reset
          ? '已重置'
          : resets
          ? '${resetShort(resetsAt, now)} 重置'
          : null,
      title: ['$label额度已用 $percent%', if (resets) resetText(resetsAt, now)].where((part) => part.isNotEmpty).join('，'),
    ));
  }
  return meters;
}

String metersSignature(List<Meter> meters) =>
    meters.map((meter) => '${meter.key}:${meter.percent}:${meter.note ?? ''}').join('|');

/// 活動統計的一種：同類的工具合在一起（例如 Grep 與 Glob 都是搜索）。
typedef ToolStat = ({String key, String label, int count});

const _toolKinds = {
  'Bash': ('run', '运行'),
  'Read': ('read', '读取'),
  'Edit': ('edit', '编辑'),
  'MultiEdit': ('edit', '编辑'),
  'Write': ('edit', '编辑'),
  'NotebookEdit': ('edit', '编辑'),
  'Grep': ('search', '搜索'),
  'Glob': ('search', '搜索'),
  'WebFetch': ('web', '网页'),
  'WebSearch': ('web', '网页'),
  'Agent': ('agent', '子代理'),
  'Task': ('agent', '子代理'),
};

/// 不算一次動作的步驟：查看背景命令的輸出、停止它。
const _followUps = {'BashOutput', 'KillShell', 'TaskStop'};

/// 次數一樣時照名稱排（網頁端的 localeCompare：西文在中文前面、不分大小寫，中文照字碼）。
int _collate(String a, String b) {
  final order = a.toLowerCase().compareTo(b.toLowerCase());
  return order != 0 ? order : a.compareTo(b);
}

/// 這段對話（已載入的紀錄）各種工具用了幾次，由多到少；種類太多時最後一列是「其他」。
List<ToolStat> toolStats(List<Item> items, {int limit = 6}) {
  final counts = <String, ToolStat>{};
  for (final item in items) {
    if (item is! StepsItem) continue;
    for (final step in item.steps) {
      if (step is! ToolStep || _followUps.contains(step.name)) continue;
      final (key, label) =
          _toolKinds[step.name] ?? (step.name.startsWith('mcp__') ? ('mcp', 'MCP') : (step.name, toolLabel(step.name)));
      counts[key] = (key: key, label: label, count: (counts[key]?.count ?? 0) + 1);
    }
  }
  final sorted = counts.values.toList()
    ..sort((a, b) => a.count != b.count ? b.count - a.count : _collate(a.label, b.label));
  if (sorted.length <= limit) return sorted;
  final rest = sorted.skip(limit - 1).fold(0, (sum, stat) => sum + stat.count);
  return [...sorted.take(limit - 1), (key: 'other', label: '其他', count: rest)];
}

String toolsSignature(List<ToolStat> stats) => stats.map((stat) => '${stat.key}:${stat.count}').join('|');

/// 數字與單位分開：$12.34 → $ 12.34；4.56M → 4.56 M；1m 23s → 1 m 23 s。單位（$、k、M、m、s、+…）畫面上小一號。
List<({String text, bool unit})> splitUnits(String text) => [
  for (final match in RegExp(r'(\d[\d,.]*)|(\s+)|([^\d\s]+)').allMatches(text))
    (text: match[0]!, unit: match[1] == null && match[2] == null),
];

String _clockOf(DateTime date) => '${_two(date.hour)}:${_two(date.minute)}';

/// 額度重置的時刻，量表下面放得下的寫法：今天、明天、一週內寫星期幾，再遠才寫月/日。[seconds] 是 Unix 秒。
String resetShort(int seconds, int now) {
  final at = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
  final today = DateTime.fromMillisecondsSinceEpoch(now);
  final days =
      (DateTime(at.year, at.month, at.day).difference(DateTime(today.year, today.month, today.day)).inHours / 24)
          .round();
  final time = _clockOf(at);
  if (days == 0) return '今天 $time';
  if (days == 1) return '明天 $time';
  if (days > 1 && days < 7) return '${weekdays[at.weekday % 7]} $time';
  return '${at.month}/${at.day} $time';
}

/// 一輪的時刻：今天只寫時刻，其他日子加上月/日（與收尾列相同）。
String turnClock(int at, int now) {
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  final today = DateTime.fromMillisecondsSinceEpoch(now);
  final same = date.year == today.year && date.month == today.month && date.day == today.day;
  return same ? _clockOf(date) : '${date.month}/${date.day} ${_clockOf(date)}';
}
