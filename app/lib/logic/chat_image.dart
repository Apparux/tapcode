// 「复制为图片」的純邏輯：要畫哪些部分（設定，記在這台裝置）、一輪畫成卡片上的哪幾塊、要拿哪些圖、畫成幾倍。
// 對應 web/src/chatImage.ts：ImageParts、DEFAULT_PARTS、loadParts、saveParts、hasContent、turnCard、stepsHtml、
// markdownHtml 決定畫什麼的那一半，與 turnsImage 裡的高度上限、倍數。卡片本身怎麼排、怎麼畫在
// pages/session/share_card.dart。測試在 test/logic/chat_image_test.dart。
import 'dart:math' as math;

import 'chat_images.dart' show ChatImageRef;
import 'export_chat.dart';
import 'transcript.dart';

/// 卡片寬度（CSS px）：手機上看、貼進聊天軟體都剛好。
const shareCardWidth = 640.0;

/// iOS 的畫布上限約 1677 萬像素，留一點餘裕。
const shareMaxPixels = 16000000;

/// 卡片太高時從最早的一輪拿掉（太長的圖縮小後也看不清）。
const shareMaxHeight = 9000.0;

/// 過程裡一段步驟最多畫幾步，其餘寫「还有 N 步」。
const shareMaxSteps = 40;

/// GPU 一張貼圖每邊的上限（iPhone、Mac 與瀏覽器的 WebGL 多半是 16384）：畫成圖時每邊不超過它。
const shareMaxSide = 16384;

/// 圖片可以畫的部分（設定裡的一個個標籤）。名稱跟網頁端存的鍵一樣。
enum SharePart {
  /// 標題列：對話標題、CLI 與專案。
  title,

  /// 你的提問與中途插入的話。
  prompt,

  /// 最後的回答（含計畫、命令的輸出）。
  reply,

  /// 工作過程：思考、步驟、中途說的話、通知。
  process,

  /// 圖片：你附的圖、步驟裡的截圖、回覆引用的圖。
  images,

  /// 每一輪的用時、花費與改動行數。
  meta,
}

/// 圖片要畫哪些部分（「复制为图片」的設定，記在這台裝置上）。
class ImageParts {
  const ImageParts._(this._on);

  /// 預設：標題、提問、回覆、用時與花費。
  static const defaults = ImageParts._({SharePart.title, SharePart.prompt, SharePart.reply, SharePart.meta});

  final Set<SharePart> _on;

  bool operator [](SharePart part) => _on.contains(part);

  /// 切換一個部分。
  ImageParts toggled(SharePart part) => ImageParts._(this[part] ? ({..._on}..remove(part)) : {..._on, part});

  /// 有沒有東西可畫：提問、回答、過程至少要一樣。
  bool get hasContent => this[SharePart.prompt] || this[SharePart.reply] || this[SharePart.process];

  /// 存起來的樣子（網頁端 localStorage 的 tap-code.share-image：`{"title":true,…}`）。
  Map<String, bool> toJson() => {for (final part in SharePart.values) part.name: this[part]};

  /// 讀存起來的：認得的鍵是布林值才算，其餘照預設（存的東西壞了也照預設）。
  static ImageParts fromJson(Object? saved) {
    final on = {...defaults._on};
    if (saved is Map) {
      for (final part in SharePart.values) {
        final value = saved[part.name];
        if (value is bool) value ? on.add(part) : on.remove(part);
      }
    }
    return ImageParts._(on);
  }

  @override
  bool operator ==(Object other) => other is ImageParts && SharePart.values.every((part) => this[part] == other[part]);

  @override
  int get hashCode => Object.hashAll(SharePart.values.map((part) => this[part]));

  @override
  String toString() => 'ImageParts(${SharePart.values.where((part) => this[part]).map((part) => part.name).join(',')})';
}

/// 卡片上一輪裡的一塊（turnCard 寫出的 HTML 的一段）。
sealed class CardBlock {}

/// 你的提問（`.chat-user`）：開了「图片」且讀得到紀錄那一行時，附圖畫在氣泡下面（[images]，靠右）；不然附了圖寫
/// 「附图 N 张」（[count]）。
class CardPrompt extends CardBlock {
  CardPrompt(this.text, {this.images = const [], this.count = 0});

  final String text;
  final List<ChatImageRef> images;
  final int count;
}

/// 中途插入的話（`.chat-user.is-queued`）：氣泡底下寫「插入当前回合」。
class CardInsert extends CardBlock {
  CardInsert(this.text);

  final String text;
}

/// 最後的回答（`.chat-assistant .md`）。[uuid] 有給時，回覆引用的本機圖畫進去（開了「图片」才給）。
class CardReply extends CardBlock {
  CardReply(this.text, {this.uuid});

  final String text;
  final String? uuid;
}

/// 計畫（`.export-plan`）：「计划」與狀態，下面是計畫的內容。
class CardPlan extends CardBlock {
  CardPlan(this.text, this.state);

  final String text;
  final String state;
}

/// 命令的輸出（`.export-output`）。
class CardOutput extends CardBlock {
  CardOutput(this.text);

  final String text;
}

/// 連續的工作過程（`.share-process`）：左邊一條線，裡面一行一行。
class CardProcess extends CardBlock {
  CardProcess(this.lines);

  final List<ProcessLine> lines;
}

/// 過程裡的一行。
sealed class ProcessLine {}

/// 思考（有字的照寫，最多六行；沒有字時寫想了多久，[ms] 是 0 時什麼都不寫）。
class ProcessThought extends ProcessLine {
  ProcessThought(this.text, this.ms);

  final String text;
  final int? ms;
}

/// 一步工具：動詞（與 CLI 寫的說明）、摘要（命令畫成程式碼）、增刪行數或失敗；開了「图片」時帶上工具讀到或產生的圖。
class ProcessStep extends ProcessLine {
  ProcessStep({
    required this.label,
    required this.text,
    required this.code,
    required this.note,
    this.images = const [],
  });

  final String label;
  final String text;
  final bool code;
  final String note;
  final List<ChatImageRef> images;
}

/// 一段步驟超過 [shareMaxSteps] 步：「还有 N 步」。
class ProcessMore extends ProcessLine {
  ProcessMore(this.count);

  final int count;
}

/// 中途說的話（`.share-say.md`）。[uuid] 同 [CardReply]。
class ProcessSay extends ProcessLine {
  ProcessSay(this.text, {this.uuid});

  final String text;
  final String? uuid;
}

/// 通知、錯誤、模型回退、上下文壓縮（`.export-notice`）。
class ProcessNotice extends ProcessLine {
  ProcessNotice(this.text);

  final String text;
}

/// 卡片上的一輪（`.export-turn`）：照設定挑出來的幾塊與收尾那一行（沒有時是空字串）。
typedef CardTurn = ({List<CardBlock> blocks, String end});

/// 過程裡的一段步驟（stepsHtml）：思考、工具與摘要；開了「图片」時帶上工具讀到或產生的圖。
List<ProcessLine> _stepLines(List<Step> steps, ImageParts parts) => [
  for (final step in steps.take(shareMaxSteps))
    switch (step) {
      ThinkingStep(:final text, :final ms) => ProcessThought(text.trim(), ms),
      ToolStep(:final result, :final id) => () {
        final line = stepLine(step);
        final uuid = result?.uuid ?? '';
        final count = result?.images ?? 0;
        return ProcessStep(
          label: line.label,
          text: line.text,
          code: line.code,
          note: line.note,
          images: parts[SharePart.images] && uuid.isNotEmpty && count > 0
              ? [for (var index = 0; index < count; index++) ChatImageRef(uuid: uuid, tool: id, index: index)]
              : const [],
        );
      }(),
    },
  if (steps.length > shareMaxSteps) ProcessMore(steps.length - shareMaxSteps),
];

/// 一輪畫成卡片裡的一段（turnCard）；照設定挑部分，什麼都沒挑到時是 null。
CardTurn? cardTurn(ExportTurn turn, ImageParts parts) {
  final out = <CardBlock>[];
  // 連續的過程（思考、步驟、中途說的話）收在同一塊裡，左邊一條線。
  var process = <ProcessLine>[];
  void flush() {
    if (process.isNotEmpty) out.add(CardProcess(process));
    process = [];
  }

  final prompt = turn.prompt;
  if (prompt != null && parts[SharePart.prompt]) {
    final images = prompt.images ?? 0;
    final uuid = prompt.uuid ?? '';
    out.add(
      images > 0 && parts[SharePart.images] && uuid.isNotEmpty
          ? CardPrompt(
              prompt.text,
              images: [for (var index = 0; index < images; index++) ChatImageRef(uuid: uuid, index: index)],
            )
          : CardPrompt(prompt.text, count: images),
    );
  }
  for (final block in turn.blocks) {
    switch (block) {
      case ReplyBlock(:final text, :final uuid, :final last):
        // 開了「图片」、讀得到紀錄那一行時，回覆引用的本機圖才畫進去。
        final images = parts[SharePart.images] && uuid != null && uuid.isNotEmpty ? uuid : null;
        if (last && parts[SharePart.reply]) {
          flush();
          out.add(CardReply(text, uuid: images));
        } else if (!last && parts[SharePart.process]) {
          process.add(ProcessSay(text, uuid: images));
        }
      case StepsBlock(:final steps):
        if (parts[SharePart.process]) process.addAll(_stepLines(steps, parts));
      case NoticeBlock(:final text):
        if (parts[SharePart.process]) process.add(ProcessNotice(text));
      case CompactBlock():
        if (parts[SharePart.process]) process.add(ProcessNotice('上下文已压缩'));
      case InsertBlock(:final text):
        if (!parts[SharePart.prompt]) break;
        flush();
        out.add(CardInsert(text));
      case PlanBlock(:final text, :final state):
        if (!parts[SharePart.reply]) break;
        flush();
        out.add(CardPlan(text, state));
      case OutputBlock(:final text):
        if (!parts[SharePart.reply]) break;
        flush();
        out.add(CardOutput(text));
    }
  }
  flush();
  if (out.isEmpty) return null;
  return (blocks: out, end: parts[SharePart.meta] ? endLine(turn.end) : '');
}

/// 回覆裡引用的圖要不要畫（markdownHtml）：開了「图片」、讀得到紀錄那一行，而且是本機路徑（網址、data: 的不畫）。
bool shareMarkdownImage(String src) => src.isNotEmpty && !_scheme.hasMatch(src);

final _scheme = RegExp(r'^[a-z][a-z0-9+.-]*:', caseSensitive: false);

/// 畫成幾倍（turnsImage 的 scale）：一般是 2 倍；整張太大時照 [shareMaxPixels] 縮小，網頁端最少 1 倍。這裡另外讓整張
/// 不超過 [shareMaxPixels]、每邊不超過 [shareMaxSide]（GPU 的上限，網頁端照 1 倍畫，超過時 iOS 上畫不出來），超過
/// 時照比例再縮小，長的對話照樣畫得出來。
double shareScale(double width, double height) {
  final area = math.max(1.0, width * height);
  final scale = math.max(1.0, math.min(2.0, math.sqrt(shareMaxPixels / area)));
  return [
    scale,
    math.sqrt(shareMaxPixels / area),
    shareMaxSide / math.max(1.0, width),
    shareMaxSide / math.max(1.0, height),
  ].reduce(math.min);
}
