// 插入當前回合的訊息（⚡）。對應 web/src/steer.ts（逐行搬）；測試在 test/logic/steer_test.dart（搬自 steer.test.ts）。
// 送進 CLI 之後，Claude Code 與 Codex 都要等這一步的工具呼叫做完才把它插入同一輪；這一輪不再呼叫工具（正在寫最後的
// 回覆）時，CLI 會等這一輪結束、改成新的一輪送出。這段時間在對話最後面畫一個淡淡的「插入当前回合」氣泡，出現在紀錄裡
// 再拿掉；改成新的一輪送出的，那則訊息底下註明一句。送出後訊息留在 CLI 的輸入框裡（state/unsent_watch.dart）也用同一個
// 記法追它有沒有出現在對話裡。
import 'dart:math' as math;

import 'package:clock/clock.dart';

import 'composer.dart' show splitUploadRefs;
import 'team_session.dart' show LeaderPromptKind, leaderPrompt;
import 'transcript.dart';

/// 剝除 Tap-Code 附在統籌使用者訊息前面的固定團隊前言（角色說明更新、進度通知等），保留使用者原文。
/// 有後端標明的 [origin] 時直接取 `origin.preface.body`（無前言回傳原樣），不再掃描文字；
/// 一般訊息與不含 Tap-Code 前言的文字（含使用者自行輸入的 `【Tap-Code …】`）原樣回傳。
/// [hasImages] 為真時，前言後無正文（純圖片訊息）亦剝除前言並回傳空字串。
String stripLeaderPreface(
  String text, {
  MessageOrigin? origin,
  bool Function(String body)? typed,
  bool hasImages = false,
}) {
  if (origin != null) {
    if (origin.isUser) return origin.preface?.body ?? text;
    if (origin.kind == 'dispatch' && origin.preface != null) return origin.preface!.body;
    return text;
  }
  final parsed = leaderPrompt(text, typed: typed, hasImages: hasImages);
  return parsed.kind == LeaderPromptKind.withPreface ? parsed.body : text;
}

/// 判斷是否為 Tap-Code 拆分發送、完全不含使用者正文的純團隊說明或系統通知（如長團隊說明拆成多則的前幾則）。
/// 有 [origin] 時直接依來源判斷；無 [origin] 時退回文字規則並以 [typed] 保護使用者自打的 `【Tap-Code …】`。
bool isLeaderSystemOnly(String text, {MessageOrigin? origin, bool Function(String body)? typed}) {
  if (origin != null) {
    if (origin.isUser) return false;
    return origin.kind != 'dispatch';
  }
  final kind = leaderPrompt(text, typed: typed).kind;
  return kind == LeaderPromptKind.preface || kind == LeaderPromptKind.notice || kind == LeaderPromptKind.handoff;
}

/// 送出後、尚未出現在對話紀錄裡的氣泡種類。
enum PendingSendKind {
  /// ⚡ 插入當前回合。
  steer,

  /// CLI 空閒時直接送出，等待寫入對話紀錄。
  sent,
}

class PendingSteer {
  const PendingSteer({
    required this.id,
    required this.text,
    required this.at,
    required this.seen,
    this.afterKey,
    this.kind = PendingSendKind.steer,
    this.fromQueueId,
    this.originId,
  });

  final String id;
  final String text;

  /// 送出的時刻（毫秒）。
  final int at;

  /// 送出當下對話裡已有的「你的訊息」，之後出現的同樣文字才算這一則。
  final Set<String> seen;

  /// 送出當下時間軸最後一個項目的 key：僅認領排在它後面的新紀錄，避免往前翻頁補進較早紀錄時誤認舊訊息。
  /// 若清單中找不到此 key（例如整份重讀），退回僅依 [seen] 排除。
  final String? afterKey;

  /// 這一則待落地氣泡屬於 ⚡ 插入當前回合或直接送出。
  final PendingSendKind kind;

  /// 若由待發送清單按「插入当前回合」轉來，保留原排隊項目 ID，供終端小膠囊在 `sending` 期間去重。
  final String? fromQueueId;

  /// 執行內核的送出記錄 ID（`input_ack` 帶回；舊版內核或經佇列送出的沒有）：紀錄裡帶著同一個 `origin.id` 的那一則
  /// 就是這一則，不必比對文字。CLI 會改寫送進去的文字（刪掉看不見的字元、改寫跳脫），只靠文字比對時暫時氣泡會留著。
  final String? originId;

  PendingSteer copyWith({
    String? text,
    Set<String>? seen,
    PendingSendKind? kind,
    String? fromQueueId,
    bool clearFromQueueId = false,
    String? originId,
  }) => PendingSteer(
    id: id,
    text: text ?? this.text,
    at: at,
    seen: seen ?? this.seen,
    afterKey: afterKey,
    kind: kind ?? this.kind,
    fromQueueId: clearFromQueueId ? null : (fromQueueId ?? this.fromQueueId),
    originId: originId ?? this.originId,
  );

  /// 合併額外已出現或已被其他待落地項目認領的 `UserItem.key`，回傳新物件（無新增時回傳自身）。
  PendingSteer withSeen(Iterable<String> keys) {
    Set<String>? merged;
    for (final key in keys) {
      if (seen.contains(key)) continue;
      merged ??= Set<String>.of(seen);
      merged.add(key);
    }
    return merged == null ? this : copyWith(seen: merged);
  }
}

// CLI 把 U+0085 改成換行，Dart 的 \s 不含它：一併當空白。
final _spaces = RegExp(r'[\s\u0085]+');

/// 看不見的字元（與後端 `teams/attempts.rs` 的 `invisible` 同一組）：控制字元、格式字元（零寬空格、方向控制、
/// 軟連字號…）、字形選擇符、標籤字元、私用區與幾個空白狀的填充字。Claude Code 2.1.347 收到貼上時會悄悄刪掉其中大部分，
/// 比對時兩端一律拿掉。
final invisibleChars = RegExp(
  r'[\x00-\x08\x0E-\x1F\x7F-\x84\x86-\x9F\u00AD\u034F\u061C\u115F\u1160\u17B4\u17B5\u180B-\u180F'
  r'\u0600-\u0605\u06DD\u070F\u0890\u0891\u08E2\u200B-\u200F\u202A-\u202E\u2060-\u206F\u2800\u3164'
  r'\uFE00-\uFE0F\uFEFF\uFFA0\uFFF0-\uFFFB\uE000-\uF8FF\u{110BD}\u{110CD}\u{1107F}\u{13430}-\u{1343F}\u{16FE4}'
  r'\u{1BCA0}-\u{1BCA3}\u{1D173}-\u{1D17A}\u{E0000}-\u{E0FFF}\u{F0000}-\u{10FFFF}]',
  unicode: true,
);

/// 比對開頭就好：紀錄裡太長的訊息會被截斷，空白也可能被 CLI 調整。
/// 先截前段再拿掉看不見的字元、壓縮空白，避免數千字長文重複掃描整段字串。
String _flatHead(String slice) {
  final flat = slice.replaceAll(invisibleChars, '').replaceAll(_spaces, ' ').trim();
  return flat.length > 160 ? flat.substring(0, 160) : flat;
}

final _wordChars = RegExp(r'[\p{L}\p{N}]', unicode: true);

/// 寬鬆比對的字數下限（與後端的 `LOOSE_MIN_CHARS` 相同）：只剩幾個字時太容易撞上別則。
const _looseMin = 12;

/// 開頭只留文字與數字（全形英數字折成半形、轉小寫）：CLI 改寫標點、跳脫或符號時，開頭仍對得上；字數太少時是空字串。
String _looseHead(String slice) {
  final out = StringBuffer();
  var count = 0;
  for (final rune in slice.runes) {
    final folded = rune >= 0xFF01 && rune <= 0xFF5E ? rune - 0xFEE0 : rune;
    final char = String.fromCharCode(folded);
    if (!_wordChars.hasMatch(char)) continue;
    out.write(char.toLowerCase());
    if (++count >= 120) break;
  }
  return count >= _looseMin ? out.toString() : '';
}

/// 拆離上傳引用並壓縮開頭後的比對鍵，供佇列與紀錄比對重複使用；[loose] 只在對照正式紀錄時當退路。
typedef NormalizedSent = ({String head, String loose, List<String> paths});

NormalizedSent normalizeSentText(String text) {
  final split = splitUploadRefs(text);
  final trimmed = split.text.trimLeft();
  final slice = trimmed.length > 2048 ? trimmed.substring(0, 2048) : trimmed;
  final short = slice.length > 512 ? slice.substring(0, 512) : slice;
  return (head: _flatHead(slice), loose: _looseHead(short), paths: split.paths);
}

/// 比對兩份已正規化的送出鍵：[images] 為 null 時表示佇列對佇列（附件清單須完全相同）；
/// 給定張數時表示對照正式紀錄（後端已拆離圖片，剩餘引用照序對應且總數等於剩餘引用數加圖片數）。
bool matchesNormalizedSent(NormalizedSent wanted, NormalizedSent got, {int? images}) {
  if (got.head != wanted.head) {
    // 對照正式紀錄時，CLI 可能改寫了標點、跳脫或符號：開頭的文字與數字相同也算。
    if (images == null || wanted.loose.isEmpty || got.loose != wanted.loose) return false;
  }
  if (images == null) {
    if (wanted.paths.length != got.paths.length) return false;
    for (var i = 0; i < wanted.paths.length; i++) {
      if (wanted.paths[i] != got.paths[i]) return false;
    }
    return true;
  }
  if (wanted.paths.length != got.paths.length + images) return false;
  // 正式紀錄可能只拆了圖片，仍保留其他檔案的引用。
  var next = 0;
  for (final path in got.paths) {
    final index = wanted.paths.indexOf(path, next);
    if (index < 0) return false;
    next = index + 1;
  }
  return true;
}

/// 紀錄可能已把引用轉成圖片；佇列兩端仍保有引用時，一併核對檔名，避免藏掉另一則同文訊息。
/// 有後端 [origin] 時直接依來源判斷：`tapcode` 絕不匹配使用者送出的訊息，`user` 直接比對 `origin.preface.body` 或原文。
bool matchesSentText(
  String sent,
  String candidate, {
  int? images,
  MessageOrigin? origin,
  bool Function(String body)? typed,
}) {
  if (origin != null) {
    if (origin.isTapCode) return false;
    final actual = origin.preface?.body ?? candidate;
    return matchesNormalizedSent(normalizeSentText(sent), normalizeSentText(actual), images: images);
  }
  final wanted = normalizeSentText(sent);
  if (matchesNormalizedSent(wanted, normalizeSentText(candidate), images: images)) return true;
  final stripped = stripLeaderPreface(candidate, typed: typed, hasImages: images != null && images > 0);
  return stripped != candidate && matchesNormalizedSent(wanted, normalizeSentText(stripped), images: images);
}

final _random = math.Random();

PendingSteer pendingSteer(
  String text,
  List<Item> items, {
  PendingSendKind kind = PendingSendKind.steer,
  String? fromQueueId,
  Iterable<String> extraSeen = const [],
}) {
  final now = clock.now().millisecondsSinceEpoch;
  return PendingSteer(
    id: '$now-${_random.nextInt(0x7fffffff).toRadixString(36)}',
    text: text,
    at: now,
    seen: {
      for (final item in items)
        if (item is UserItem) item.key,
      ...extraSeen,
    },
    afterKey: items.isEmpty ? null : items.last.key,
    kind: kind,
    fromQueueId: fromQueueId,
  );
}

/// 這一則出現在對話裡的那個項目（送出之後才出現、開頭與附件數相同的你的訊息）；還沒出現是 null。
/// 紀錄項目已帶後端 `origin` 時直接依它判斷（`tapcode` 略過，`user` 直接比對 `origin.preface.body` 或 `item.text`）；
/// 無 `origin` 的舊紀錄再退回原樣與剝除前言比對（並傳入 [typed] 保護使用者自打的 `【Tap-Code …】`）。
/// [claimed] 避免連續送出相同文字時被同一則紀錄一次消掉兩筆。
UserItem? landedItem(
  PendingSteer steer,
  List<Item> items, {
  Set<String> claimed = const {},
  bool Function(String body)? typed,
}) {
  // 執行內核認出了這一則（紀錄項目帶著同一個送出記錄 ID）：直接是它，不看文字與位置。
  final originId = steer.originId;
  if (originId != null) {
    for (final item in items) {
      if (item is UserItem && item.origin?.id == originId && !claimed.contains(item.key)) return item;
    }
  }
  var start = 0;
  if (steer.afterKey case final after?) {
    final at = items.lastIndexWhere((item) => item.key == after);
    if (at >= 0) start = at + 1;
  }
  NormalizedSent? wanted;
  for (var i = start; i < items.length; i++) {
    final item = items[i];
    if (item is UserItem && !steer.seen.contains(item.key) && !claimed.contains(item.key)) {
      final origin = item.origin;
      // 執行內核已認定是另一次送出的，就不是這一則（連送兩則相同的文字時不互相消掉）。
      if (originId != null && origin?.id != null && origin!.id != originId) continue;
      final images = item.images ?? 0;
      if (origin != null) {
        if (origin.isTapCode) continue;
        final target = wanted ??= normalizeSentText(steer.text);
        final actual = origin.preface?.body ?? item.text;
        if (matchesNormalizedSent(target, normalizeSentText(actual), images: images)) {
          return item;
        }
        continue;
      }
      final target = wanted ??= normalizeSentText(steer.text);
      if (matchesNormalizedSent(target, normalizeSentText(item.text), images: images)) {
        return item;
      }
      final stripped = stripLeaderPreface(item.text, typed: typed, hasImages: images > 0);
      if (stripped != item.text && matchesNormalizedSent(target, normalizeSentText(stripped), images: images)) {
        return item;
      }
    }
  }
  return null;
}

/// 這一則已經出現在對話裡了嗎。
bool landed(PendingSteer steer, List<Item> items, {bool Function(String body)? typed}) =>
    landedItem(steer, items, typed: typed) != null;
