// 預覽標注的純邏輯：網頁端 web/src/previewFeedback.ts（記號、說明、截圖與頁面報錯寫成一段給 CLI 的話）、annotate/marks.ts 的
// MarkInfo 與 markLabel、annotate/pageErrors.ts 的 PageError 與 errorLines、feedbackDrafts.ts 的草稿過期與存法。標注腳本
// （bridge/src/tapBridge.ts，後端加進框裡的網頁）在網頁上做記號，這裡只收它傳回來的描述。
// 放進輸入卡的那一份（ComposerFeedback）與放法（withFeedback，網頁端 SessionView.tsx 的 putFeedback）由預覽、HTML 檔與
// Tap-Code 自己的畫面（「标注这个画面…」）的標注共用。
// 測試在 test/logic/preview_feedback_test.dart（網頁端 previewFeedback.test.ts、marks.test.ts、pageErrors.test.ts 與
// feedbackDrafts.test.ts 的案例一起搬過來，預期值不改）。
import 'dart:typed_data';

/// 三種記號（marks.ts 的 MarkTool；圖片標注已經有 MarkTool，這裡叫 BridgeTool）：點的元素、框的一塊、手繪的筆跡。
enum BridgeTool {
  element('element'),
  region('region'),
  draw('draw');

  const BridgeTool(this.id);

  /// 標注腳本的寫法（`tool` 訊息、記號的 `kind`）。
  final String id;

  static BridgeTool? of(Object? value) => switch (value) {
    'element' => BridgeTool.element,
    'region' => BridgeTool.region,
    'draw' => BridgeTool.draw,
    _ => null,
  };
}

/// 畫面或整頁上的一塊（marks.ts 的 Box）：標注腳本取整數，舊的草稿可能有小數，照 JavaScript 的寫法印出。
class MarkBox {
  const MarkBox(this.x, this.y, this.width, this.height);

  static const zero = MarkBox(0, 0, 0, 0);

  final num x;
  final num y;
  final num width;
  final num height;

  static MarkBox? of(Object? value) {
    if (value is! Map) return null;
    num at(String key) => value[key] is num ? value[key] as num : 0;
    return MarkBox(at('x'), at('y'), at('width'), at('height'));
  }

  Map<String, Object?> toJson() => {'x': x, 'y': y, 'width': width, 'height': height};

  @override
  bool operator ==(Object other) =>
      other is MarkBox && other.x == x && other.y == y && other.width == width && other.height == height;

  @override
  int get hashCode => Object.hash(x, y, width, height);
}

/// 數字照 JavaScript 的 `${value}` 印：整數不帶小數點（Dart 的 24.0 寫成 24）。
String jsNumber(num value) {
  if (value is int) return '$value';
  if (value.isFinite && value == value.truncateToDouble() && value.abs() < 1e21) return '${value.toInt()}';
  return '$value';
}

/// 一處記號（marks.ts 的 MarkInfo 加上 previewFeedback.ts 的 Pick）：編號、種類、選擇器（框與筆跡是它們中間那個元素的）、
/// 標籤、字（最多 80 個）、做記號時在畫面上的位置、幾個樣式（元素才有），框與筆跡在整頁上的位置與筆跡的點；[note] 是你寫
/// 的說明，[live] 是在現在這一頁上找不找得到（預覽重新載入後照選擇器找）。
class Pick {
  const Pick({
    required this.index,
    this.kind,
    required this.selector,
    this.tag = '',
    this.text = '',
    required this.rect,
    this.styles = const {},
    this.page,
    this.path,
    this.note = '',
    this.live,
  });

  final int index;

  /// 沒有時是元素（舊的草稿）。
  final BridgeTool? kind;
  final String selector;
  final String tag;
  final String text;
  final MarkBox rect;
  final Map<String, String> styles;
  final MarkBox? page;
  final List<num>? path;
  final String note;
  final bool? live;

  BridgeTool get shown => kind ?? BridgeTool.element;

  /// 標注腳本傳回的描述（`picked` 的 `pick`）或存著的草稿；讀不懂的是 null。
  static Pick? of(Object? value) {
    if (value is! Map) return null;
    final rect = MarkBox.of(value['rect']);
    if (rect == null) return null;
    final styles = value['styles'];
    final path = value['path'];
    return Pick(
      index: value['index'] is num ? (value['index'] as num).toInt() : 0,
      kind: BridgeTool.of(value['kind']),
      selector: value['selector'] is String ? value['selector'] as String : '',
      tag: value['tag'] is String ? value['tag'] as String : '',
      text: value['text'] is String ? value['text'] as String : '',
      rect: rect,
      styles: {
        if (styles is Map)
          for (final MapEntry(:key, :value) in styles.entries)
            if (key is String && value is String) key: value,
      },
      page: MarkBox.of(value['page']),
      path: path is List ? [for (final point in path) point is num ? point : 0] : null,
      note: value['note'] is String ? value['note'] as String : '',
      live: value['live'] is bool ? value['live'] as bool : null,
    );
  }

  Pick copyWith({int? index, String? note, bool? live}) => Pick(
    index: index ?? this.index,
    kind: kind,
    selector: selector,
    tag: tag,
    text: text,
    rect: rect,
    styles: styles,
    page: page,
    path: path,
    note: note ?? this.note,
    live: live ?? this.live,
  );

  /// 送回標注腳本畫回去的描述（`restore` 的 `marks`：不帶說明與找不找得到，照網頁端 useBridge 的寫法）。
  Map<String, Object?> toMark() => {
    'index': index,
    if (kind != null) 'kind': kind!.id,
    'selector': selector,
    'tag': tag,
    'text': text,
    'rect': rect.toJson(),
    'styles': styles,
    if (page != null) 'page': page!.toJson(),
    if (path != null) 'path': path,
  };

  /// 存進草稿的寫法（feedbackDrafts.ts 存的 picks：說明照存，找不找得到不存，重新在頁面上找）。
  Map<String, Object?> toSaved() => {...toMark(), 'note': note};
}

/// 一個記號在送出的那段話裡的寫法（marks.ts 的 markLabel，不含編號與說明）：元素寫選擇器與字，框與筆跡寫是什麼、在哪個元素裡。
String markLabel(Pick mark) {
  final text = mark.text.isNotEmpty ? '「${mark.text}」' : '';
  if (mark.shown == BridgeTool.element) return '${mark.selector}$text';
  final what = mark.shown == BridgeTool.region ? '框出的一块' : '画出的地方';
  final inside = mark.selector.isNotEmpty ? '，在 ${mark.selector} 里' : '';
  return '$what$inside${text.isNotEmpty ? '，里面有$text' : ''}';
}

/// 標注腳本記的頁面報錯的種類（pageErrors.ts 的 PageErrorKind）。
enum PageErrorKind {
  error('error', '报错'),
  rejection('rejection', '未处理的 Promise 拒绝'),
  resource('resource', '加载失败'),
  console('console', 'console.error'),
  request('request', '请求失败');

  const PageErrorKind(this.id, this.label);

  final String id;

  /// 送出的那段話裡的寫法。
  final String label;

  static PageErrorKind? of(Object? value) {
    for (final kind in values) {
      if (kind.id == value) return kind;
    }
    return null;
  }
}

/// 一條頁面報錯（pageErrors.ts 的 PageError）：同一條連著出現幾次。
class PageError {
  const PageError(this.kind, this.text, [this.count = 1]);

  final PageErrorKind kind;
  final String text;
  final int count;

  /// 標注腳本傳回的（`ready` 的 `errors`、`errors` 的 `list`）；讀不懂的跳過。
  static List<PageError> listOf(Object? value) => [
    if (value is List)
      for (final item in value)
        if (item is Map && PageErrorKind.of(item['kind']) != null && item['text'] is String)
          PageError(
            PageErrorKind.of(item['kind'])!,
            item['text'] as String,
            item['count'] is num ? (item['count'] as num).toInt() : 1,
          ),
  ];

  @override
  bool operator ==(Object other) =>
      other is PageError && other.kind == kind && other.text == text && other.count == count;

  @override
  int get hashCode => Object.hash(kind, text, count);
}

/// 送出的那段話裡的報錯（pageErrors.ts 的 errorLines：最多 [limit] 條，最新的在後面；沒有時是空的）。
List<String> errorLines(List<PageError> list, [int limit = 8]) {
  if (list.isEmpty) return const [];
  final shown = list.length > limit ? list.sublist(list.length - limit) : list;
  return [
    '页面报错（${list.length > limit ? '最近 $limit 条，一共 ${list.length} 条' : '${list.length} 条'}）：',
    for (final item in shown) '- ${item.kind.label}：${item.text}${item.count > 1 ? '（${item.count} 次）' : ''}',
  ];
}

/// 標注腳本回報的頁面（previewFeedback.ts 的 PreviewPage）：網址與視口的大小。
class PreviewPage {
  const PreviewPage(this.url, this.width, this.height);

  final String url;
  final num width;
  final num height;

  PreviewPage withUrl(String next) => PreviewPage(next, width, height);
}

/// 要寫成那段話的草稿（previewFeedback.ts 的 FeedbackDraft）。
class FeedbackDraft {
  const FeedbackDraft({
    required this.note,
    required this.page,
    required this.picks,
    required this.phone,
    this.errors = const [],
    this.file,
    this.screen,
  });

  final String note;
  final PreviewPage? page;
  final List<Pick> picks;

  /// 電腦上切成手機尺寸看的（手機上也是）。
  final bool phone;

  /// 一起送的頁面報錯（勾了「附上页面报错」才有）。
  final List<PageError> errors;

  /// 標注的是一個檔案（HTML 產出檔）：寫它的路徑，不寫預覽的網址（一次性的，CLI 用不到）。
  final String? file;

  /// 標注的是 Tap-Code 自己的畫面：寫是哪個畫面。
  final String? screen;
}

/// 放進輸入卡的那段話（previewFeedback.ts 的 feedbackText）；[image] 是截圖上傳後的引用（沒有截圖時是 null）。
String feedbackText(FeedbackDraft draft, String? image) {
  final note = draft.note.trim();
  final lines = ['界面反馈：${note.isNotEmpty ? note : '见下面标出的地方'}'];
  final page = draft.page;
  if (page != null) {
    final where = draft.screen != null
        ? '画面：${draft.screen}'
        : draft.file != null
        ? '文件：${draft.file}'
        : '页面：${page.url}';
    lines.add('$where（视口 ${jsNumber(page.width)}×${jsNumber(page.height)}${draft.phone ? '，手机尺寸' : ''}）');
  }
  // 網頁端是 `if (image)`：空字串跟沒有一樣。
  if (image != null && image.isNotEmpty) {
    lines.add('截图：$image${draft.picks.isNotEmpty ? '（红框编号对应下面 ${draft.picks.length} 处）' : ''}');
  }
  for (final (index, pick) in draft.picks.indexed) {
    final rect = pick.rect;
    final size = pick.styles['fontSize'] ?? '';
    final where =
        '位置 ${jsNumber(rect.x)},${jsNumber(rect.y)}，${jsNumber(rect.width)}×${jsNumber(rect.height)}'
        '${size.isNotEmpty ? '，字号 $size' : ''}';
    final said = pick.note.trim();
    lines.add('${index + 1}. ${markLabel(pick)}${said.isNotEmpty ? '：$said' : ''}（$where）');
  }
  lines.addAll(errorLines(draft.errors));
  return lines.join('\n');
}

/// 有東西可以送（previewFeedback.ts 的 feedbackReady）：寫了說明、做了記號、有截圖，或要附上頁面報錯。
bool feedbackReady(FeedbackDraft draft, {required bool shot}) =>
    draft.note.trim().isNotEmpty || draft.picks.isNotEmpty || shot || draft.errors.isNotEmpty;

/// 自動照的截圖是照哪些記號照的（PreviewFeedback.tsx 的 signature：只看位置，說明改了不必重照）。
String markSignature(List<Pick> picks) => [
  for (final pick in picks)
    '${pick.shown.id}:${jsNumber(pick.rect.x)},${jsNumber(pick.rect.y)},'
        '${jsNumber(pick.rect.width)},${jsNumber(pick.rect.height)}',
].join('|');

/// 手機那一條上寫的（PreviewFeedback.tsx 的 bar：已標幾處、做個記號、連接中，後面接截圖與報錯）。
({String count, String more}) feedbackBarText({
  required int picks,
  required bool ready,
  required bool ownShot,
  required int errors,
}) => (
  count: picks > 0 ? '已标 $picks 处' : (ready ? '做个记号' : '连接中…'),
  more: [if (ownShot) '1 张截图', if (errors > 0) '$errors 条报错'].join(' · '),
);

/// 標注好的回饋（網頁端 PreviewFeedback.tsx 的 Feedback；Flutter 已經有一個 Feedback 類別，換個名字）：截圖（上傳之後才
/// 知道引用）與用引用寫成的那段話。
class ComposerFeedback {
  const ComposerFeedback({this.image, this.name = 'preview.png', this.type = 'image/png', required this.compose});

  /// 截圖的內容；沒有截圖時是 null。
  final Uint8List? image;

  /// 上傳時的檔名（網頁端照的截圖叫 preview.png，標過的是 preview-标注.png）與型別。
  final String name;
  final String type;

  /// 用截圖上傳後的引用寫成放進輸入卡的那段話（沒有截圖時給 null）。
  final String Function(String? image) compose;
}

/// 那段話放進輸入卡（網頁端 SessionView.tsx 的 putFeedback）：草稿有字時接在後面另起一行（Composer 的 append：前面不是空白
/// 就補一格，最後補一格），草稿是空的（只有空白也算）時整個換成這段話（insert）。
String withFeedback(String draft, String text) {
  if (draft.trim().isEmpty) return text;
  final glue = RegExp(r'\s$').hasMatch(draft) ? '' : ' ';
  return '$draft$glue\n$text ';
}

/// 草稿放這麼久沒動自動清掉（feedbackDrafts.ts 的 DRAFT_TTL：文字與截圖一樣）。
const feedbackDraftTtl = Duration(days: 3);

/// 開發伺服器預覽的標注草稿的鍵（網頁端 DevViewer 的 draftKey：會話與連接埠）。
String devDraftKey(String session, int port) => '$session:$port';

/// HTML 檔的標注草稿的鍵（FileAnnotator.tsx：`file:<會話>:<路徑>`）。
String fileDraftKey(String session, String path) => 'file:$session:$path';
