// 對話裡的圖：哪幾張要畫（你的訊息附的圖、工具讀到或產生的圖、收起的過程裡的圖）與縮圖的大小。搬自
// web/src/Conversation.tsx 的 ImageRef、stepImages、foldImages，web/src/thumb.ts 的 thumbShape，與
// web/src/styles.css 的 `.chat-image`（高度、最寬、最窄、很扁的圖、向量圖）。工具寫入的圖片檔見 files.dart 的
// writtenImages。
import 'dart:math' as math;

import 'files.dart';
import 'transcript.dart';

/// 紀錄裡的一張圖：哪一行（uuid）、哪個工具結果（工具呼叫的 ID；你的訊息附的圖沒有）、第幾張；回覆裡 Markdown
/// 引用的本機圖改用 [src]（回覆寫的路徑，後端只給回覆裡真的引用到的點陣圖）。工具寫入的圖片檔是 [file]（寫入它的
/// 那一步是 [tool]，相對路徑照那一行 [uuid] 或 [cwd] 找），經預覽讀檔案現在的內容。
class ChatImageRef {
  const ChatImageRef({required this.uuid, this.tool, this.index = 0, this.src, this.file, this.cwd});

  /// 工具寫入的圖片檔（網頁端的 WrittenImage）。
  ChatImageRef.written(WrittenImage image)
    : this(uuid: image.uuid ?? '', tool: image.tool, file: image.file, cwd: image.cwd);

  final String uuid;
  final String? tool;
  final int index;
  final String? src;
  final String? file;
  final String? cwd;

  /// 快取與元件的鍵。
  String get key => file != null
      ? 'file:$tool:$file'
      : src != null
      ? '$uuid:src:$src'
      : '$uuid:${tool ?? ''}:$index';

  /// 照副檔名看是不是向量圖（SVG）：放大不失真、透明的地方襯格子底。
  bool get vector => (file ?? src ?? '').toLowerCase().endsWith('.svg');

  /// 向後端要這張圖的路徑（`/sessions/{id}/transcript/image`）；縮圖另外帶寬高上限（網頁端的 THUMB）。
  String path(String session, {String? agent, bool thumb = true}) {
    final query = {
      'uuid': uuid,
      if (src != null) 'src': src! else ...{'index': '$index', 'tool': ?tool},
      if (thumb) ...{'w': '1280', 'h': '480'},
    };
    return '${mediaPath(session, agent)}/transcript/image?${Uri(queryParameters: query).query}';
  }

  @override
  bool operator ==(Object other) => other is ChatImageRef && other.key == key;

  @override
  int get hashCode => key.hashCode;

  @override
  String toString() => 'ChatImageRef($key)';
}

String mediaPath(String session, String? agent) =>
    '/sessions/${Uri.encodeComponent(session)}${agent == null ? '' : '/subagents/${Uri.encodeComponent(agent)}'}';

/// 網址或 data: 的圖直接讀；其他的是本機路徑（絕對、相對或 ~/），經這則回覆向後端要（網頁端 REMOTE_IMAGE）。
final remoteImage = RegExp(r'^(?:https?:|data:image/)', caseSensitive: false);

/// 你的訊息附的圖（上傳的路徑已經換成縮圖）。
List<ChatImageRef> userImages(UserItem item) {
  final uuid = item.uuid;
  final count = item.images ?? 0;
  if (uuid == null || count <= 0) return const [];
  return [for (var index = 0; index < count; index++) ChatImageRef(uuid: uuid, index: index)];
}

/// 一組步驟的縮圖：工具讀到或產生的圖片，接著寫入的圖片檔。
List<ChatImageRef> stepImages(List<Step> steps) => [
  for (final step in steps)
    if (step is ToolStep && step.result?.uuid != null && (step.result?.images ?? 0) > 0)
      for (var index = 0; index < step.result!.images!; index++)
        ChatImageRef(uuid: step.result!.uuid!, tool: step.id, index: index),
  for (final image in writtenImages(steps)) ChatImageRef.written(image),
];

/// 一段收起來的過程裡，工具讀到或產生的圖片（跟展開後各步驟底下的縮圖同一批）。
List<ChatImageRef> foldImages(Iterable<Item> items) => [
  for (final item in items)
    if (item is StepsItem) ...stepImages(item.steps),
];

/// 縮圖的排法（thumbShape）：很扁的（寬高比超過 2.2）整張照比例縮進去，很長的（高寬比超過 2.6）從頂端開始裁。
enum ThumbShape { normal, flat, tall }

ThumbShape thumbShape(double width, double height) {
  if (width <= 0 || height <= 0) return ThumbShape.normal;
  if (width / height > 2.2) return ThumbShape.flat;
  if (height / width > 2.6) return ThumbShape.tall;
  return ThumbShape.normal;
}

/// 一張縮圖畫多大（`.chat-image img`）：[size] 是縮圖本身的大小（還不知道時是 null，先留一塊同樣排法的空格）。
/// [base] 是縮圖列的高（手機 150u，視窗寬 900 以上 180u），[maxWidth] 是 min(78vw, 420)，[minWidth] 56，
/// 很扁的圖最矮 [flatMinHeight]（32），還不知道大小時寬 [emptyWidth]（110u）。向量圖（[vector]，`.is-vector`）
/// 放大不失真：高度一律是 [base]（不受原圖大小限制），很扁的寬度一律是 [maxWidth]。
({double width, double height, ThumbShape shape}) thumbBox(
  ({double width, double height})? size, {
  required double base,
  required double maxWidth,
  required double minWidth,
  required double flatMinHeight,
  required double emptyWidth,
  bool vector = false,
}) {
  if (size == null || size.width <= 0 || size.height <= 0) {
    return (width: emptyWidth, height: base, shape: ThumbShape.normal);
  }
  final shape = thumbShape(size.width, size.height);
  if (shape == ThumbShape.flat) {
    // 寬度頂到上限（也不超過原圖）就照比例變矮，整張看得到；太矮時上下留白。
    final width = vector ? maxWidth : math.min(maxWidth, size.width);
    return (width: width, height: math.max(flatMinHeight, width * size.height / size.width), shape: shape);
  }
  // 小圖不放大（高度不超過原圖），寬度照比例，介於最窄與最寬之間（超出的裁掉）。
  final height = vector ? base : math.min(base, size.height);
  final width = (height * size.width / size.height).clamp(minWidth, maxWidth).toDouble();
  return (width: width, height: height, shape: shape);
}
