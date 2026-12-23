// 對話右側的跳轉點（web/src/TurnRail.tsx 的純函式與 railPrompts.ts）：你的每一則訊息算一輪，一條短橫線；工作中插入
// 的訊息掛在那一輪底下當子跳轉點，不另算一輪。刻度最多一千條，再長時一條代表好幾輪。
import 'transcript.dart';

/// 刻度那一排最高佔對話區的這麼多：整段對話更長時，這一排自己捲動（跟著讀到的那一輪走）。
const railShare = 0.6;

/// 刻度最多這麼多條：再長（上千輪）時一條代表好幾輪。
const railMaxTicks = 1000;

/// 跟著捲時，讀到的那一條離刻度那一排的上下緣至少這麼多條。
const railFollowMargin = 3;

/// 電腦上在刻度上滾滾輪時捲得比平常慢，一條一條找得到。
const railWheelRate = 0.35;

/// 點了還沒讀進來的那幾輪：最多讀幾次（一次讀的量有上限）、多久還沒讀到就不跳。
const railReachRequests = 6;
const railReachTimeout = Duration(seconds: 20);

/// 目前位置：提問的頂端在畫面頂端往下這麼多以內，就算讀到這一輪（跳過去時停在頂端附近）。
const railReadingLine = 96.0;

/// 清單一次多列這麼多輪；後端一次讀到這麼多則為止，不夠時再讀，一批最多讀這麼多次。
const railBatch = 20;
const railBatchRequests = 3;

/// 這一輪中途插入的話（工作中送進去的）。
typedef RailInsert = ({String key, String text, int? at, MessageOrigin? origin});

/// 一輪：你的提問。[pending] 是還沒讀進來的那一輪（照大綱寫得出問了什麼），點了往前讀到它再跳過去。
class RailPrompt {
  RailPrompt({
    required this.key,
    required this.text,
    this.at,
    this.pending = false,
    this.origin,
    List<RailInsert>? inserts,
  }) : inserts = inserts ?? [];

  final String key;
  final String text;
  final int? at;
  final bool pending;
  final MessageOrigin? origin;
  final List<RailInsert> inserts;

  bool sameAs(RailPrompt other) =>
      key == other.key &&
      text == other.text &&
      at == other.at &&
      pending == other.pending &&
      origin == other.origin &&
      inserts.length == other.inserts.length &&
      [
        for (var i = 0; i < inserts.length; i++)
          inserts[i].key == other.inserts[i].key &&
              inserts[i].text == other.inserts[i].text &&
              inserts[i].origin == other.inserts[i].origin,
      ].every((same) => same);
}

/// 對話裡的每一輪（照先後）：你的訊息一則一輪，中途插入的掛在那一輪底下（網頁端 railPromptsFrom）。
List<RailPrompt> railPrompts(List<Item> items) {
  final prompts = <RailPrompt>[];
  for (var index = 0; index < items.length; index++) {
    final item = items[index];
    if (item is! UserItem) continue;
    if (prompts.isNotEmpty && insertedAt(items, index)) {
      prompts.last.inserts.add((key: item.key, text: item.text, at: item.at, origin: item.origin));
    } else {
      prompts.add(RailPrompt(key: item.key, text: item.text, at: item.at, origin: item.origin));
    }
  }
  return prompts;
}

// ── 大綱（web/src/useTranscript.ts 的 outline、TurnRail.tsx 的 withOutline）：讀進來的那一段之前最後幾輪的提問，只有
// 開頭的字，很快；清單一打開就寫得出前面問了什麼，點了再往前讀到那一輪。 ──

/// 一打開就列前面幾輪的提問；最多列幾輪（再往前照舊往前讀對話）。
const railOutlineRounds = 20;
const railOutlineMax = 500;

/// 大綱裡的一輪：提問在紀錄檔的哪裡、什麼時候、開頭的字。
typedef OutlinePrompt = ({int offset, int? at, String text});

OutlinePrompt outlinePromptFromJson(Map<String, dynamic> json) =>
    (offset: (json['offset'] as num).toInt(), at: (json['at'] as num?)?.toInt(), text: json['text'] as String? ?? '');

/// 手上的大綱：哪一份對話、列到紀錄檔的哪裡為止（[before]）、要了幾輪、給了哪幾輪。
typedef HeldOutline = ({String id, int before, int limit, List<OutlinePrompt> prompts});

/// 手上的大綱還算數：同一份對話，列到的位置不比讀進來的起點前面（對話往前讀時起點往前移照樣算數；整份重讀了、
/// 起點跑到後面就不算）。
bool _counts(HeldOutline? held, String? conversation, int? start) =>
    held != null && held.id == conversation && start != null && held.before >= start;

/// 手上的大綱能用的那幾輪：起點之前的（之後的已經讀進來了）；不算數時是 null。
List<OutlinePrompt>? usableOutline(HeldOutline? held, String? conversation, int? start) {
  if (start == null || !_counts(held, conversation, start)) return null;
  return [
    for (final prompt in held!.prompts)
      if (prompt.offset < start) prompt,
  ];
}

/// 不必再讀：手上的還算數，而且列了想要的那麼多輪，或已經列到第一輪了（給的比要的少）。
bool outlineEnough(HeldOutline? held, String? conversation, int? start, int limit) =>
    _counts(held, conversation, start) && (held!.limit >= limit || held.prompts.length < held.limit);

/// 清單的列：讀進來的提問，前面接上大綱裡還沒讀進來的那幾輪（緊接在讀進來的第一輪前面，最多 [before] 輪；大綱照
/// 先後）。沒有可接的時候就是讀進來的那一份。
List<RailPrompt> withOutline(List<RailPrompt> loaded, List<OutlinePrompt>? outline, int before) {
  final known = before > 0 && outline != null && outline.isNotEmpty
      ? outline.sublist(outline.length > before ? outline.length - before : 0)
      : const <OutlinePrompt>[];
  if (known.isEmpty) return loaded;
  return [
    for (final prompt in known)
      RailPrompt(key: 'outline:${prompt.offset}', text: prompt.text, at: prompt.at, pending: true),
    ...loaded,
  ];
}

/// 兩份一樣（不必重畫）。
bool sameRail(List<RailPrompt> a, List<RailPrompt> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (!a[i].sameAs(b[i])) return false;
  }
  return true;
}

/// 把每一輪平均分給每一條刻度；刻度夠多時一條一輪。
List<int> buckets(int count, int ticks) {
  if (count <= ticks) return [for (var index = 0; index < count; index++) index];
  return [for (var index = 0; index < ticks; index++) index * count ~/ ticks];
}

/// 第 [index] 條刻度：清單裡列得出的（從第 [base] 輪起）是實線，一條好幾輪時點了跳到裡面列得出的第一輪；再前面
/// 還沒列出來的是虛線，點了往前讀到它。
({bool listed, int target}) tickAt(List<int> ticks, int index, int total, int base) {
  final round = ticks[index];
  final listed = (index + 1 < ticks.length ? ticks[index + 1] : total) > base;
  return (listed: listed, target: listed ? (round > base ? round : base) : round);
}

/// 最後一個不超過 [line] 的位置（[tops] 由小到大）；都在後面時是 0。也用來找某一輪落在哪一條刻度。
int readingAt(List<num> tops, num line) {
  var low = 0;
  var high = tops.length - 1;
  var found = 0;
  while (low <= high) {
    final middle = (low + high) >> 1;
    if (tops[middle] <= line) {
      found = middle;
      low = middle + 1;
    } else {
      high = middle - 1;
    }
  }
  return found;
}

/// 提問與清單單位的索引。內容改變時建立一次；捲動只量已掛載的項目，不逐格掃描整段對話。
class ReadingIndex {
  ReadingIndex(Iterable<int> units) : _units = List.unmodifiable(units) {
    for (final (index, unit) in _units.indexed) {
      _prompts[unit] = index;
    }
  }

  final List<int> _units;
  final _prompts = <int, int>{};

  /// [shown] 包含快取範圍與選取後保留的項目；量不到位置的項目仍參與最早單位的判斷。
  int at(Map<int, double?> shown, double line) {
    if (_units.isEmpty || shown.isEmpty) return 0;
    var first = shown.keys.first;
    for (final unit in shown.keys) {
      if (unit < first) first = unit;
    }
    // 比最早掛載項目更早的提問已在閱讀線上方；其餘只依實際幾何判斷。
    var low = 0;
    var high = _units.length;
    while (low < high) {
      final middle = (low + high) >> 1;
      if (_units[middle] < first) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    var reading = low > 0 ? low - 1 : 0;
    for (final MapEntry(key: unit, value: top) in shown.entries) {
      final prompt = _prompts[unit];
      if (top != null && top <= line && prompt != null && prompt > reading) reading = prompt;
    }
    return reading;
  }
}

/// 清單裡一列的提問：只留開頭（很長的提問是貼上的紀錄），空白併成一個。
String railText(String text, {int limit = 240}) =>
    (text.length > limit ? text.substring(0, limit) : text).replaceAll(RegExp(r'\s+'), ' ').trim();

// ── 長按刻度選一輪（web/src/turnPick.ts）──

/// 按住刻度這麼久（手指沒動）打開清單；游標在同一列停這麼久才浮出詳情。
const railPickHold = Duration(milliseconds: 260);
const railPickDwell = Duration(milliseconds: 550);

/// 手指往左離開右緣超過畫面寬度的這個比例，放開就是取消。
const railPickCancelShare = 0.5;

/// 手指離捲動區上下緣這麼近清單就跟著捲，越靠外越快；剛好在邊上時每一幀捲這麼多。
const railPickEdge = 48.0;
const railPickEdgeSpeed = 10.0;

/// 清單與對話區上下緣至少留這麼多。
const railPickMargin = 8.0;

/// 打開時清單放在哪裡（對話區裡的座標）：讓某一列對著手指，上面放得下幾列就放幾列、下面也是，整個清單留在對話區
/// 裡；放不下的捲動清單本身。[finger] 手指的高度，[area] 對話區的高度，[offset] 清單上緣到捲動區上緣（框），[chrome]
/// 捲動區以外的高度（框、底下的提示），[content] 捲動內容的總高度，[center]、[row] 那一列的中線（捲動內容的座標）與高度。
({double top, double height, double scroll}) placePanel({
  required double finger,
  required double area,
  required double offset,
  required double chrome,
  required double content,
  required double center,
  required double row,
}) {
  final viewTop = _max(railPickMargin + offset, finger - center);
  final viewBottom = _max(
    viewTop + (content < row ? content : row),
    _min(area - railPickMargin - (chrome - offset), finger + content - center),
  );
  final view = viewBottom - viewTop;
  // 那一列對著手指；手指太靠近邊緣時至少整列看得到。
  final at = _max(row / 2, _min(view - row / 2, finger - viewTop));
  final scroll = _max(0, _min(content - view, center - at));
  return (top: viewTop - offset, height: view + chrome, scroll: scroll);
}

/// 手指在捲動區上下緣附近時這一幀捲多少（往上是負的）：越靠外越快，超出邊緣再快一點。
double edgeSpeed(double y, double top, double bottom) {
  final edge = _min(railPickEdge, (bottom - top) / 3);
  if (edge <= 0) return 0;
  final up = (top + edge - y) / edge;
  final down = (y - (bottom - edge)) / edge;
  final depth = _max(up, down);
  if (depth <= 0) return 0;
  final factor = _min(1.6, depth);
  final speed = _max(1, (railPickEdgeSpeed * factor * factor).roundToDouble());
  return up > down ? -speed : speed;
}

double _max(num a, num b) => (a > b ? a : b).toDouble();
double _min(num a, num b) => (a < b ? a : b).toDouble();

/// 某一輪的詳情（長按選一輪時停住浮出）：最後的回答（純文字的開頭）、收尾列的用時、花費與改了幾行、用了幾次工具；
/// 最後一輪還在做時是進行中。
typedef RailDetail = ({String? reply, int? ms, double? cost, int? added, int? removed, int tools, bool live});

/// 從這一輪的提問（[key]）到下一輪之前（斜杠命令，或不是中途插入的訊息）算詳情（網頁端 Conversation 的 railDetail）。
RailDetail? railDetail(List<Item> items, String key, {required bool live}) {
  final start = items.indexWhere((item) => item.key == key);
  if (start < 0) return null;
  String? reply;
  TurnItem? footer;
  var tools = 0;
  var end = start + 1;
  for (; end < items.length; end++) {
    final item = items[end];
    if (item is CommandItem) break;
    if (item is UserItem && !insertedAt(items, end)) break;
    if (item is AssistantItem && item.text.trim().isNotEmpty) {
      reply = item.text;
    } else if (item is StepsItem) {
      tools += item.steps.whereType<ToolStep>().length;
    } else if (item is TurnItem) {
      footer = item;
    }
  }
  return (
    reply: reply == null ? null : plainText(reply),
    ms: footer?.ms,
    cost: footer?.cost,
    added: footer?.added,
    removed: footer?.removed,
    tools: tools,
    live: end >= items.length && live,
  );
}

/// Markdown 換成純文字的開頭（網頁端 Conversation 的 plainText）：拿掉程式碼區塊、圖片、連結的網址、標題與清單的
/// 標記、表格的直線、粗體與反引號，空白併成一個，最多 600 字。
String plainText(String text) {
  var out = text
      .replaceAll(RegExp(r'```[\s\S]*?(```|$)'), ' ')
      .replaceAll(RegExp(r'!\[[^\]]*\]\([^)]*\)'), ' ')
      .replaceAllMapped(RegExp(r'\[([^\]]*)\]\([^)]*\)'), (match) => match[1]!)
      .replaceAll(RegExp(r'^\s{0,3}(#{1,6}|>|[-*+]|\d+\.)\s+', multiLine: true), '')
      .replaceAll(RegExp(r'^\s*\|[\s|:-]*\|\s*$', multiLine: true), ' ')
      .replaceAll('|', ' ')
      .replaceAll(RegExp(r'\*\*|__|`'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (out.length > 600) out = out.substring(0, 600);
  return out;
}
