// 搜尋結果跳到對話裡的某一處（web/src/jump.ts）：有 uuid 照 uuid 找；否則照時間找最接近的那一則。改檔案的那一處跳到
// 那一輪的提問（看得到這一輪在做什麼，工作過程就在下面）。對話內搜尋的「全部记录」另用 chat_find.dart 的 jumpKey（只有
// 提問與回覆）。測試在 test/logic/jump_test.dart（搬自 jump.test.ts）。
import 'transcript.dart';

/// 跳到哪裡：[kind] 是 prompt、reply、edit（搜索所有对话的結果種類）。
typedef Jump = ({int? at, String? uuid, String kind});

String? _uuidOf(Item item) => switch (item) {
  UserItem(:final uuid) => uuid,
  AssistantItem(:final uuid) => uuid,
  _ => null,
};

/// 要捲到的項目 key；那一處在已經讀到的內容之前時是 'older'；找不到是 null。
String? searchJumpKey(List<Item> items, Jump target) {
  if (target.uuid != null) {
    final found = items.where((item) => _uuidOf(item) == target.uuid).firstOrNull;
    if (found != null && target.kind != 'edit') return found.key;
  }
  final at = target.at;
  if (at == null) return null;
  final timed = [
    for (final item in items)
      if (item.at != null) item,
  ];
  if (timed.isEmpty) return null;
  if (timed.first.at! > at + 2000) return 'older';
  if (target.kind == 'edit') {
    // 那一輪的提問：時間在它之前最後一則你的訊息。
    Item? prompt;
    for (final item in timed) {
      if (item.at! > at + 2000) break;
      if (item is UserItem || item is CommandItem) prompt = item;
    }
    return prompt?.key ?? 'older';
  }
  final wanted = target.kind == 'prompt';
  Item? best;
  var gap = double.infinity;
  for (final item in timed) {
    if (wanted ? item is! UserItem : item is! AssistantItem) continue;
    final distance = (item.at! - at).abs().toDouble();
    if (distance < gap) {
      best = item;
      gap = distance;
    }
  }
  return best?.key;
}
