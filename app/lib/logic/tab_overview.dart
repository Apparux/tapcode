// 標籤頁總覽的純函式：卡片格位與疊放組（pile）的幾何計算、拖動排序與停駐合併命中、向上拋出／左滑關閉門檻、
// 篩選（標題命中優先）與方向鍵游標移動，以及會話摘要與待處理動作的分類。
// 尺寸與公式對齊使用者認可的原型（cells()、.digest、#top），全部以 CSS 像素表示，由畫面層依裝置縮放換算。
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../api/models.dart';
import 'agent_kinds.dart';
import 'approval_flow.dart';
import 'format.dart'
    show
        backgroundText,
        isSessionBusy,
        onlyBackgroundShells,
        relativeTime,
        retryText,
        stepText,
        waitingBackgroundAgents,
        waitingFor,
        waitingReason;
import 'queue_source.dart' show userQueue;
import 'seen.dart' show isUnread, needsYou;
import 'stable_sort.dart';
import 'tools.dart' show toolLabel;
import 'transcript.dart' show AssistantItem, Item, PlanItem, UserItem;

// ── 版面與手勢常數（CSS 像素，對齊原型 cells() 與手勢門檻） ──

const overviewPadX = 32.0;
const overviewTopY = 84.0;
const overviewHeaderHeight = 76.0;
const overviewGap = 20.0;
const overviewCardMinWidth = 228.0;
const overviewCardMaxWidth = 300.0;
const overviewCardHeight = 238.0;
const overviewPileStepY = 40.0;
const overviewMaxCols = 6;
const overviewBottomPad = 40.0;

const overviewPhonePadX = 12.0;
const overviewPhoneTopY = 60.0;
const overviewPhoneHeaderHeight = 56.0;
const overviewPhoneGap = 10.0;
const overviewPhoneCardHeight = 130.0;
const overviewPhoneApprovalCardHeight = 150.0;
const overviewPhoneBottomPad = 20.0;

const overviewDragSlop = 7.0;
const overviewPullDownSlop = 9.0;

/// 拖到另一張卡片中心附近並停留超過此毫秒數放開時，合併為同一疊放組（0.14 秒）。
const overviewPileHoldMs = 140;

const overviewPileHitWidthFactor = 0.28;
const overviewPileHitHeightFactor = 0.32;

/// 電腦向上快速拖出關閉標籤的速度與位移門檻（px/s 與 px）。
const overviewTossUpVelocity = -750.0;
const overviewTossUpMinDy = -50.0;

/// 手機左滑關閉標籤的位移比例與速度門檻（px/s）。
const overviewSwipeCloseRatio = 0.32;
const overviewSwipeCloseVelocity = -500.0;

/// 卡片分組對照表：會話 ID → 分組 ID。未分組的會話不在表中。
typedef TabPiles = Map<String, String>;

/// 從偏好儲存的 JSON 解析分組表；不足兩張卡片的分組自動解散，避免殘留單張孤立組。
TabPiles parseTabPiles(Object? raw) {
  if (raw is! Map) return const {};
  final parsed = <String, String>{};
  for (final MapEntry(:key, :value) in raw.entries) {
    if (key is String && key.isNotEmpty && value is String && value.isNotEmpty) {
      parsed[key] = value;
    }
  }
  return _dissolveSingletons(parsed);
}

/// 依目前開著的標籤清單清理分組表：移除已關閉的會話，並自動解散只剩一張卡片的分組。
TabPiles sanitizeTabPiles(TabPiles piles, Iterable<String> openIds) {
  if (piles.isEmpty) return const {};
  final open = openIds.toSet();
  final filtered = <String, String>{
    for (final MapEntry(:key, :value) in piles.entries)
      if (open.contains(key) && value.isNotEmpty) key: value,
  };
  return _dissolveSingletons(filtered);
}

TabPiles _dissolveSingletons(TabPiles piles) {
  if (piles.isEmpty) return const {};
  final counts = <String, int>{};
  for (final group in piles.values) {
    counts[group] = (counts[group] ?? 0) + 1;
  }
  return {
    for (final MapEntry(:key, :value) in piles.entries)
      if ((counts[value] ?? 0) >= 2) key: value,
  };
}

/// 會話恢復或重新連接替換 ID 時，沿用原本的分組歸屬。
TabPiles replaceTabInPiles(TabPiles piles, String oldId, String newId) {
  if (piles.isEmpty || oldId == newId) return piles;
  final group = piles[oldId];
  if (group == null) return piles;
  final next = Map<String, String>.from(piles)
    ..remove(oldId)
    ..[newId] = group;
  return _dissolveSingletons(next);
}

/// 將 [draggedId] 拖到 [targetId] 上停留放開後合併為同一組，並把標籤順序排在該組末尾以維持標籤列同步。
({List<String> ids, TabPiles piles}) mergeTabIntoPile({
  required List<String> openIds,
  required TabPiles piles,
  required String draggedId,
  required String targetId,
  required String newPileId,
}) {
  if (draggedId == targetId || !openIds.contains(draggedId) || !openIds.contains(targetId)) {
    return (ids: openIds, piles: sanitizeTabPiles(piles, openIds));
  }
  final group = piles[targetId] ?? newPileId;
  final nextPiles = Map<String, String>.from(piles)
    ..[targetId] = group
    ..[draggedId] = group;
  final rest = [
    for (final id in openIds)
      if (id != draggedId) id,
  ];
  var insertAfter = rest.indexOf(targetId);
  for (var i = insertAfter + 1; i < rest.length; i++) {
    if (nextPiles[rest[i]] == group) insertAfter = i;
  }
  final nextIds = [...rest.sublist(0, insertAfter + 1), draggedId, ...rest.sublist(insertAfter + 1)];
  return (ids: nextIds, piles: sanitizeTabPiles(nextPiles, nextIds));
}

/// 拖動排序放開（未合併進其他卡片）：採用預覽順序並讓被拖動的卡片脫離原分組。
({List<String> ids, TabPiles piles}) reorderTabInOverview({
  required List<String> openIds,
  required List<String> draggedOrder,
  required TabPiles piles,
  required String draggedId,
}) {
  final valid = openIds.toSet();
  final nextIds = <String>[
    for (final id in draggedOrder)
      if (valid.contains(id)) id,
  ];
  for (final id in openIds) {
    if (!nextIds.contains(id)) nextIds.add(id);
  }
  final nextPiles = Map<String, String>.from(piles)..remove(draggedId);
  return (ids: nextIds, piles: sanitizeTabPiles(nextPiles, nextIds));
}

// ── 網格與疊放幾何（cells()） ──

@immutable
class TabOverviewUnit {
  const TabOverviewUnit({required this.pileId, required this.ids});

  final String? pileId;

  /// 組內由底到頂的繪製順序；最後一項在最上方（等待處理的卡片排在最後）。
  final List<String> ids;

  bool get isPile => pileId != null && ids.length >= 2;
}

@immutable
class TabOverviewCell {
  const TabOverviewCell({
    required this.x,
    required this.y,
    required this.w,
    required this.h,
    required this.unitIndex,
    required this.stackIndex,
    required this.depth,
    required this.pileSize,
  });

  final double x;
  final double y;
  final double w;
  final double h;
  final int unitIndex;

  /// 組內由後往前的序號（0 為最底層，pileSize - 1 為最頂層）。
  final int stackIndex;

  /// 距離頂層的層數（0 為最頂層，數字越小越靠前）。
  final int depth;
  final int pileSize;

  double get centerX => x + w / 2;
  double get centerY => y + h / 2;
}

@immutable
class TabOverviewLayout {
  const TabOverviewLayout({
    required this.cols,
    required this.units,
    required this.cells,
    required this.drawOrder,
    required this.contentHeight,
    required this.maxScroll,
  });

  final int cols;
  final List<TabOverviewUnit> units;
  final Map<String, TabOverviewCell> cells;

  /// 依底層到頂層排列的卡片 ID，供繪製與命中順序使用。
  final List<String> drawOrder;
  final double contentHeight;
  final double maxScroll;
}

/// 計算總覽頁每張卡片的 CSS 像素座標與尺寸。
/// 電腦版：寬 228–300、整格高 238、間隔 20、左右留白 32；同一組錯開疊放，等待處理的卡片排在最上層。
/// 手機版：單欄整寬（左右各留 12）、間隔 10、一般高 130、待批准高 150。
TabOverviewLayout computeTabOverviewLayout({
  required List<String> ids,
  required TabPiles piles,
  required Set<String> waitingIds,
  required Set<String> tallPhoneIds,
  required double width,
  required double viewportHeight,
  required bool mobile,
  double topInset = 0,
}) {
  if (ids.isEmpty) {
    return const TabOverviewLayout(cols: 1, units: [], cells: {}, drawOrder: [], contentHeight: 0, maxScroll: 0);
  }

  if (mobile) {
    final cardWidth = math.max(160.0, width - overviewPhonePadX * 2);
    var y = overviewPhoneTopY + topInset;
    final cells = <String, TabOverviewCell>{};
    final units = <TabOverviewUnit>[];
    for (final (i, id) in ids.indexed) {
      final h = tallPhoneIds.contains(id) ? overviewPhoneApprovalCardHeight : overviewPhoneCardHeight;
      cells[id] = TabOverviewCell(
        x: overviewPhonePadX,
        y: y,
        w: cardWidth,
        h: h,
        unitIndex: i,
        stackIndex: 0,
        depth: 0,
        pileSize: 1,
      );
      units.add(TabOverviewUnit(pileId: null, ids: [id]));
      y += h + overviewPhoneGap;
    }
    final contentHeight = y - overviewPhoneGap + overviewPhoneBottomPad;
    final maxScroll = math.max(0.0, contentHeight - viewportHeight);
    return TabOverviewLayout(
      cols: 1,
      units: units,
      cells: cells,
      drawOrder: List<String>.unmodifiable(ids),
      contentHeight: contentHeight,
      maxScroll: maxScroll,
    );
  }

  final cleanPiles = sanitizeTabPiles(piles, ids);
  final rawUnits = <({String? pileId, List<String> ids})>[];
  final byPile = <String, List<String>>{};
  for (final id in ids) {
    final group = cleanPiles[id];
    if (group == null) {
      rawUnits.add((pileId: null, ids: [id]));
      continue;
    }
    final existing = byPile[group];
    if (existing != null) {
      existing.add(id);
    } else {
      final list = <String>[id];
      byPile[group] = list;
      rawUnits.add((pileId: group, ids: list));
    }
  }

  final area = math.max(overviewCardMinWidth, width - overviewPadX * 2);
  final cols = ((area + overviewGap) ~/ (overviewCardMinWidth + overviewGap)).clamp(1, overviewMaxCols);
  final rawW = ((area - overviewGap * (cols - 1)) / cols).floorToDouble();
  final cardW = math.min(overviewCardMaxWidth, math.max(160.0, rawW));

  final units = <TabOverviewUnit>[];
  final cells = <String, TabOverviewCell>{};
  final drawOrder = <String>[];

  for (final (unitIndex, raw) in rawUnits.indexed) {
    // 組內排序：非待處理在下層，待處理（waiting）浮到最上層（最後繪製、最高 z 序），同類維持原本先後。
    final ordered = [...raw.ids]
      ..sortStable((a, b) => (waitingIds.contains(a) ? 1 : 0) - (waitingIds.contains(b) ? 1 : 0));
    units.add(TabOverviewUnit(pileId: raw.pileId, ids: List<String>.unmodifiable(ordered)));
    final count = ordered.length;
    // 2–3 張時每層錯開 40px（與原型一致）；4 張以上自動收斂步距，確保最上層卡片仍有足夠高度可讀可按。
    final stepY = count <= 1 ? 0.0 : math.min(overviewPileStepY, 118.0 / (count - 1));
    final cardH = overviewCardHeight - (count - 1) * stepY;
    final col = unitIndex % cols;
    final row = unitIndex ~/ cols;
    final baseX = overviewPadX + col * (cardW + overviewGap);
    final baseY = overviewTopY + row * (overviewCardHeight + overviewGap);
    for (final (stackIndex, id) in ordered.indexed) {
      final depth = count - 1 - stackIndex;
      cells[id] = TabOverviewCell(
        x: baseX,
        y: baseY + stackIndex * stepY,
        w: cardW,
        h: cardH,
        unitIndex: unitIndex,
        stackIndex: stackIndex,
        depth: depth,
        pileSize: count,
      );
      drawOrder.add(id);
    }
  }

  final rows = (units.length + cols - 1) ~/ cols;
  final contentHeight = overviewTopY + rows * (overviewCardHeight + overviewGap) - overviewGap + overviewBottomPad;
  final maxScroll = math.max(0.0, contentHeight - viewportHeight);
  return TabOverviewLayout(
    cols: cols,
    units: List<TabOverviewUnit>.unmodifiable(units),
    cells: cells,
    drawOrder: List<String>.unmodifiable(drawOrder),
    contentHeight: contentHeight,
    maxScroll: maxScroll,
  );
}

/// 依卡片高度決定回覆開頭最多顯示幾行（對齊原型 `clamp(floor((h - 150) / 21), 1, 9)`，手機固定 2 行）。
int overviewReplyMaxLines(double cardHeight, {required bool mobile}) {
  if (mobile) return 2;
  return ((cardHeight - 150) ~/ 21).clamp(1, 9);
}

// ── 拖動命中、排序與拋出關閉判斷 ──

/// 指標停在另一張卡片中心區域內時傳回目標卡片 ID（頂層卡片優先命中），否則傳回 null。
String? hitTestPileTarget({
  required String draggedId,
  required double pointerX,
  required double pointerY,
  required TabOverviewLayout layout,
}) {
  // 由頂層往底層檢查，疊放組優先命中露在最上面的卡片。
  for (var i = layout.drawOrder.length - 1; i >= 0; i--) {
    final id = layout.drawOrder[i];
    if (id == draggedId) continue;
    final cell = layout.cells[id];
    if (cell == null) continue;
    if ((pointerX - cell.centerX).abs() < cell.w * overviewPileHitWidthFactor &&
        (pointerY - cell.centerY).abs() < cell.h * overviewPileHitHeightFactor) {
      return id;
    }
  }
  return null;
}

/// 拖動離開合併區時，依距離最近卡片的中心點決定新的標籤排列順序（對齊原型 `hypot(dx, dy * 1.6)`）。
List<String> computeDragReorder({
  required List<String> openIds,
  required String draggedId,
  required double pointerX,
  required double pointerY,
  required Map<String, TabOverviewCell> cells,
}) {
  final rest = [
    for (final id in openIds)
      if (id != draggedId) id,
  ];
  if (rest.isEmpty) return openIds;
  var insertAt = rest.length;
  var best = double.infinity;
  for (final (i, otherId) in rest.indexed) {
    final cell = cells[otherId];
    if (cell == null) continue;
    final dx = pointerX - cell.centerX;
    final dy = (pointerY - cell.centerY) * 1.6;
    final dist = math.sqrt(dx * dx + dy * dy);
    if (dist < best) {
      best = dist;
      insertAt = i + (pointerX > cell.centerX ? 1 : 0);
    }
  }
  return [...rest.sublist(0, insertAt), draggedId, ...rest.sublist(insertAt)];
}

/// 電腦端向上快速拋出關閉標籤的判斷。
bool shouldTossCloseDesktop({required double dy, required double vyPxPerSec}) =>
    vyPxPerSec < overviewTossUpVelocity && dy < overviewTossUpMinDy;

/// 手機端左滑關閉標籤的判斷。
bool shouldSwipeCloseMobile({required double dx, required double vxPxPerSec, required double cardWidth}) =>
    dx < -cardWidth * overviewSwipeCloseRatio || vxPxPerSec < overviewSwipeCloseVelocity;

/// 手機頂欄向下拉開啟總覽的起手與完成判斷。
bool isTopbarPullDownIntent({required double dx, required double dy}) => dy > overviewPullDownSlop && dy > dx.abs();

bool shouldCompleteTopbarPullOpen({required double dy, required double vyPxPerSec}) =>
    (vyPxPerSec > 350 && dy > 44) || dy > 72;

// ── 摘要資料、待處理動作分類與篩選 ──

enum TabCardMark { none, waiting, working, unread }

/// 從已載入對話紀錄提取的最後一輪摘要（僅由記憶體中已掛載的會話提供，不額外發請求）。
@immutable
class TranscriptDigest {
  const TranscriptDigest({this.lastUser, this.lastReply});

  final String? lastUser;
  final String? lastReply;

  bool get isEmpty => (lastUser == null || lastUser!.isEmpty) && (lastReply == null || lastReply!.isEmpty);

  @override
  bool operator ==(Object other) =>
      other is TranscriptDigest && other.lastUser == lastUser && other.lastReply == lastReply;

  @override
  int get hashCode => Object.hash(lastUser, lastReply);
}

sealed class TabCardApprovalView {
  const TabCardApprovalView();
}

/// 可直接在卡片上點擊「允许／拒绝」的命令或工具權限請求。
@immutable
class TabCardCommandApproval extends TabCardApprovalView {
  const TabCardCommandApproval({
    required this.approvalId,
    required this.command,
    this.reason,
    this.screen = false,
    this.allowOption,
    this.denyOption,
  });

  final String approvalId;
  final String command;
  final String? reason;
  final bool screen;
  final int? allowOption;
  final int? denyOption;
}

/// 單題、單選且無需自由填寫的提問，可直接在卡片上點擊選項提交。
@immutable
class TabCardQuestionApproval extends TabCardApprovalView {
  const TabCardQuestionApproval({required this.approvalId, required this.question, required this.options});

  final String approvalId;
  final String question;
  final List<String> options;
}

/// 多題、多選、需填寫說明、終端接管或尚未建立輸入權連線的待處理項目，改為點擊「打开处理」進入會話。
@immutable
class TabCardOpenToHandle extends TabCardApprovalView {
  const TabCardOpenToHandle({required this.summary, this.approvalId, this.command, this.openTerminal = false});

  final String? approvalId;
  final String summary;
  final String? command;
  final bool openTerminal;
}

@immutable
class TabCardDigest {
  const TabCardDigest({
    required this.id,
    required this.title,
    required this.mark,
    required this.exited,
    this.place,
    required this.cliName,
    this.approval,
    this.lastUser,
    this.lastReply,
    required this.footerLeft,
    required this.footerRight,
    this.workingSinceMs,
  });

  final String id;
  final String title;
  final TabCardMark mark;
  final bool exited;
  final String? place;
  final String cliName;
  final TabCardApprovalView? approval;
  final String? lastUser;
  final String? lastReply;
  final String footerLeft;
  final String footerRight;
  final int? workingSinceMs;

  bool get isWaiting => mark == TabCardMark.waiting;
  bool get isTallOnPhone => approval != null;
}

String _headCodeUnits(String input, int maxUnits) {
  if (input.length <= maxUnits) return input;
  var end = maxUnits;
  final cu = input.codeUnitAt(end - 1);
  // 避免切在 UTF-16 代理對的高位碼元上產生無效字元。
  if (cu >= 0xD800 && cu <= 0xDBFF) end--;
  return input.substring(0, end);
}

final _inlineMarkdownToken = RegExp(
  r'`([^`\n]+)`'
  r'|\*\*([^\n*]+?)\*\*'
  // 底線粗體只移除非單一 ASCII 識別字的成對記號，保留 __init__、__main__ 等程式碼名稱。
  r'|(?<![A-Za-z0-9_])__(?![A-Za-z0-9_]+__(?![A-Za-z0-9_]))([^\s_](?:[^\n]*?[^\s_])?)__(?![A-Za-z0-9_])',
);

/// 互動式卡片的圍欄（```openui、```openui-lang），到收尾或文字結束為止。
final _cardFence = RegExp(
  r'^ {0,3}(`{3,}|~{3,})[ \t]*openui(?:-lang)?(?!\S)[\s\S]*?(?:^ {0,3}\1[`~]*[ \t]*$|(?![\s\S]))',
  multiLine: true,
);

/// 將 Markdown 標記收斂為適合卡片摘要閱讀的單段純文字，保留命令、路徑與程式碼識別字中的底線（如 `__init__`）。
/// 先截取開頭約 2000 個碼元再做正規表示式處理，避免串流長回覆時每次更新掃描整篇全文。
String plainMarkdownDigest(String raw, {int maxChars = 360, int scanLimit = 2000}) {
  if (raw.isEmpty) return '';
  var text = _headCodeUnits(raw, scanLimit)
      // 互動式卡片的原始碼不是給人讀的，整塊略去；開頭那段可能截在卡片中間，沒有收尾的也算。
      .replaceAll(_cardFence, ' ')
      // 去除 fenced code block 圍欄列，保留裡面的內容首段。
      .replaceAll(RegExp(r'```[^\n]*\n?'), ' ')
      // 連結 [文字](網址) 保留可讀文字。
      .replaceAllMapped(RegExp(r'\[([^\]]+)\]\([^)]+\)'), (m) => m.group(1) ?? '')
      // 標題井號、清單符號與引用符號收斂為空白。
      .replaceAll(RegExp(r'^\s*(?:#{1,6}|[-*+]|\d+\.|>)\s+', multiLine: true), '')
      // 單趟處理行內程式碼與成對粗體：反引號內的 __init__ 原樣保留，不會被當成粗體剝除底線。
      .replaceAllMapped(_inlineMarkdownToken, (m) => m.group(1) ?? m.group(2) ?? m.group(3) ?? '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (text.runes.length > maxChars) {
    text = '${String.fromCharCodes(text.runes.take(maxChars))}…';
  }
  return text;
}

/// 從已掛載會話的 [Timeline.items] 提取使用者最後一句話與最後一則回覆開頭。
/// 不包含系統自動注入的團隊通知，避免把內部派工標頭當成使用者自己的提問；提問與回覆皆先截取開頭所需長度再處理。
TranscriptDigest extractTranscriptDigest(List<Item> items) {
  String? lastUser;
  var lastUserIndex = -1;
  for (var i = items.length - 1; i >= 0; i--) {
    final item = items[i];
    if (item is UserItem) {
      final origin = item.origin;
      if (origin != null && origin.source != 'user') continue;
      final raw = origin?.preface?.body ?? item.text;
      final cleaned = _headCodeUnits(raw, 600).replaceAll(RegExp(r'\s+'), ' ').trim();
      if (cleaned.isNotEmpty) {
        lastUser = cleaned.runes.length > 200 ? '${String.fromCharCodes(cleaned.runes.take(200))}…' : cleaned;
        lastUserIndex = i;
        break;
      }
    }
  }

  String? finalReply;
  String? anyReply;
  final start = lastUserIndex >= 0 ? lastUserIndex + 1 : 0;
  for (var i = items.length - 1; i >= start; i--) {
    final item = items[i];
    if (item is AssistantItem) {
      final cleaned = plainMarkdownDigest(item.text);
      if (cleaned.isEmpty) continue;
      anyReply ??= cleaned;
      if (item.phase != 'commentary') {
        finalReply = cleaned;
        break;
      }
    } else if (item is PlanItem && anyReply == null) {
      final cleaned = plainMarkdownDigest(item.text);
      if (cleaned.isNotEmpty) anyReply = cleaned;
    }
  }

  // 最新一輪剛送出、尚未產生回覆時，不拿上一輪的舊回覆冒充本輪回覆；若整個會話沒有 UserItem 才往前找回覆。
  var reply = finalReply ?? anyReply;
  if (reply == null && lastUserIndex < 0) {
    for (var i = items.length - 1; i >= 0; i--) {
      final item = items[i];
      if (item is AssistantItem) {
        final cleaned = plainMarkdownDigest(item.text);
        if (cleaned.isNotEmpty) {
          reply = cleaned;
          break;
        }
      }
    }
  }
  return TranscriptDigest(lastUser: lastUser, lastReply: reply);
}

/// 依後端 `approvals.rs` 的實際結構提取完整命令與說明：
/// - 單行 Bash 帶 description 時，後端將完整命令放在 `summary`、`detail` 為 `# <description>`；
/// - 多行 Bash 帶 description 時，`detail` 為 `<完整多行命令>\n\n# <description>`；
/// - 無 description 或終端畫面審批時，優先取非註解的 `detail`，否則取 `summary`。
({String command, String? reason}) _extractApprovalCommandAndReason(
  Approval approval, {
  required String summary,
  required String detail,
}) {
  final fallbackReason = approval.tool.isNotEmpty ? toolLabel(approval.tool) : null;
  if (approval.detailKind == 'command') {
    if (detail.startsWith('# ') && !detail.contains('\n') && summary.isNotEmpty) {
      final desc = detail.substring(2).trim();
      return (command: summary, reason: desc.isNotEmpty ? desc : fallbackReason);
    }
    final descSep = detail.lastIndexOf('\n\n# ');
    if (descSep > 0) {
      final cmdPart = detail.substring(0, descSep).trim();
      final descPart = detail.substring(descSep + 4).trim();
      if (cmdPart.isNotEmpty && !descPart.contains('\n')) {
        return (command: cmdPart, reason: descPart.isNotEmpty ? descPart : fallbackReason);
      }
    }
  }
  final command = detail.isNotEmpty ? detail : summary;
  final reason = detail.isNotEmpty && summary.isNotEmpty && summary != detail && !detail.startsWith('$summary\n')
      ? stepText(SessionStep(tool: approval.tool, text: summary))
      : fallbackReason;
  return (command: command, reason: reason);
}

/// 判斷會話目前的待處理請求在卡片上應顯示為「允许／拒绝」、單題選項，或「打开处理」。
TabCardApprovalView? classifyTabCardApproval(
  Session session, {
  required bool streamMounted,
  required bool mobile,
  Set<String> optimisticallyResolvedApprovalIds = const {},
}) {
  if (session.status != 'running') return null;
  final approval = session.approval;
  if (approval != null && optimisticallyResolvedApprovalIds.contains(approval.id)) {
    return null;
  }

  if (approval != null) {
    final hasSafetyBlock =
        approval.truncated ||
        (approval.commandWarning != null && approval.commandWarning!.trim().isNotEmpty) ||
        approval.sandboxBypass;

    if (approval.questions.isNotEmpty) {
      if (approval.questions.length == 1 && !hasSafetyBlock) {
        final q = approval.questions.first;
        final options = [
          for (final opt in q.options)
            if (opt.label.trim().isNotEmpty) opt.label.trim(),
        ];
        final cli = cliOf(session.agent);
        final canSubmitDirect =
            !q.multiSelect &&
            options.isNotEmpty &&
            options.length <= (mobile ? 3 : 4) &&
            !approval.screen &&
            (!approval.drive || (streamMounted && cli?.questions != null));
        if (canSubmitDirect) {
          return TabCardQuestionApproval(
            approvalId: approval.id,
            question: q.question.trim().isNotEmpty ? q.question.trim() : (q.header?.trim() ?? approval.summary),
            options: options,
          );
        }
      }
      final firstQ = approval.questions.first;
      final prompt = firstQ.question.trim().isNotEmpty
          ? firstQ.question.trim()
          : (firstQ.header?.trim().isNotEmpty == true ? firstQ.header!.trim() : approval.summary);
      return TabCardOpenToHandle(approvalId: approval.id, summary: prompt);
    }

    final detail = approval.detail?.trim() ?? '';
    final summary = approval.summary.trim();
    final (:command, :reason) = _extractApprovalCommandAndReason(approval, summary: summary, detail: detail);

    // 只有命令類請求（detailKind == 'command'）且未截斷、無命令警告、非沙箱繞過時，才允許在卡片上直接批准；
    // diff、markdown（計畫批准）、text 或任何資訊不完整的情況一律引導「打开处理」（實際寬高是否放得下另於排版時以 TextPainter 驗證）。
    final isSafeCompleteCommand = approval.detailKind == 'command' && !hasSafetyBlock && command.isNotEmpty;
    if (!isSafeCompleteCommand) {
      return TabCardOpenToHandle(
        approvalId: approval.id,
        summary: reason ?? (summary.isNotEmpty ? summary : '等待处理'),
        command: approval.detailKind == 'command' && command.isNotEmpty ? command : null,
      );
    }

    if (approval.screen) {
      if (streamMounted) {
        final allowOpt = approval.options.where((o) => o.role == 'allow' && !o.persist).firstOrNull;
        final denyOpt = approval.options.where((o) => o.role == 'deny' && !o.persist).firstOrNull;
        if (allowOpt != null && denyOpt != null) {
          return TabCardCommandApproval(
            approvalId: approval.id,
            command: command,
            reason: reason,
            screen: true,
            allowOption: allowOpt.index,
            denyOption: denyOpt.index,
          );
        }
      }
      return TabCardOpenToHandle(
        approvalId: approval.id,
        summary: reason ?? (summary.isNotEmpty ? summary : '等待确认'),
        command: command,
      );
    }

    final plan = approvalPlan(
      drive: approval.drive,
      cli: cliOf(session.agent),
      decision: Decision.allow,
      message: null,
      answered: false,
      screen: false,
    );
    if (plan.route == ApprovalRoute.handOver) {
      return TabCardCommandApproval(approvalId: approval.id, command: command, reason: reason);
    }
    return TabCardOpenToHandle(
      approvalId: approval.id,
      summary: reason ?? (summary.isNotEmpty ? summary : '等待处理'),
      command: command,
      openTerminal: plan.route == ApprovalRoute.terminal,
    );
  }

  if (needsYou(session)) {
    final reason = waitingReason(session) ?? '等待回应';
    return TabCardOpenToHandle(
      summary: reason,
      openTerminal: terminalLike(session.agent) || session.cli?.screen != null,
    );
  }
  return null;
}

/// 工作中卡片底部的計時格式（`0:45`、`12:08`、`1:05:09`）。
String formatOverviewElapsed(int elapsedMs) {
  final totalSeconds = math.max(0, elapsedMs ~/ 1000);
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  final ss = seconds.toString().padLeft(2, '0');
  if (hours > 0) {
    final mm = minutes.toString().padLeft(2, '0');
    return '$hours:$mm:$ss';
  }
  return '$minutes:$ss';
}

/// 空閒或已結束卡片底部的相對時間（`刚刚`、`26 分钟前`、`2 小时前`、`12-18`）。
String formatOverviewAgo(int at, int now) {
  final rel = relativeTime(at, now);
  if (rel == '刚刚' || rel.contains('-')) return rel;
  return '$rel前';
}

/// 彙整單張標籤卡片要顯示的摘要；未載入對話紀錄時絕不編造回覆文字。
TabCardDigest buildTabCardDigest({
  required Session session,
  required String title,
  String? place,
  TranscriptDigest? transcript,
  required bool streamMounted,
  required bool mobile,
  required int now,
  Set<String> optimisticallyResolvedApprovalIds = const {},
  Set<String> optimisticallyWorkingApprovalIds = const {},
}) {
  final cli = session.cli;
  final cliName = cliOf(session.agent)?.name ?? (session.agent.isNotEmpty ? session.agent : '终端');
  final exited = session.status != 'running';
  final approvalView = classifyTabCardApproval(
    session,
    streamMounted: streamMounted,
    mobile: mobile,
    optimisticallyResolvedApprovalIds: optimisticallyResolvedApprovalIds,
  );

  final currentApprovalId = session.approval?.id;
  final optimisticWorking =
      !exited && currentApprovalId != null && optimisticallyWorkingApprovalIds.contains(currentApprovalId);
  final busy = !exited && approvalView == null && (optimisticWorking || isSessionBusy(session, now));

  final mark = switch ((approvalView != null, busy, !exited && isUnread(session))) {
    (true, _, _) => TabCardMark.waiting,
    (false, true, _) => TabCardMark.working,
    (false, false, true) => TabCardMark.unread,
    _ => TabCardMark.none,
  };

  // 預留兼容：若之後後端在 /sessions 清單附上輕量 digest: {user, reply}，可直接讀取。
  final rawDigest = session.raw['digest'];
  final backendUser = rawDigest is Map && rawDigest['user'] is String ? (rawDigest['user'] as String).trim() : null;
  final backendReply = rawDigest is Map && rawDigest['reply'] is String
      ? plainMarkdownDigest(rawDigest['reply'] as String)
      : null;

  final pendingUser = userQueue([
    for (final item in session.queue)
      if (item.state != 'failed') item,
  ]).lastOrNull?.text.trim();
  final topic = session.topic?.replaceAll(RegExp(r'\s+'), ' ').trim();

  String? lastUser = transcript?.lastUser;
  if (lastUser == null || lastUser.isEmpty) {
    if (backendUser != null && backendUser.isNotEmpty) {
      lastUser = backendUser;
    } else if (pendingUser != null && pendingUser.isNotEmpty) {
      lastUser = pendingUser;
    } else if (topic != null && topic.isNotEmpty && topic != title.trim()) {
      lastUser = topic;
    }
  }

  String? lastReply = transcript?.lastReply;
  if (lastReply == null || lastReply.isEmpty) {
    if (backendReply != null && backendReply.isNotEmpty) {
      lastReply = backendReply;
    } else if (cli?.step case final step? when (step.tool ?? '').isEmpty && step.text.trim().isNotEmpty) {
      lastReply = plainMarkdownDigest(step.text);
    }
  }

  final workingSince = busy ? (cli?.workingSince ?? cli?.since ?? now) : null;
  final String footerLeft;
  final String footerRight;
  if (busy) {
    final retry = retryText(cli);
    if (retry != null) {
      footerLeft = retry;
    } else if (waitingBackgroundAgents(cli)) {
      footerLeft = waitingFor(cli!.agents, cli.workflows);
    } else if (cli?.step case final step? when step.text.trim().isNotEmpty || (step.tool ?? '').isNotEmpty) {
      footerLeft = stepText(step);
    } else {
      footerLeft = '工作中';
    }
    footerRight = formatOverviewElapsed(now - (workingSince ?? now));
  } else {
    if (exited) {
      footerLeft = '$cliName · ${session.status == 'interrupted' ? '已中断' : '已结束'}';
    } else if (onlyBackgroundShells(cli)) {
      footerLeft = backgroundText(cli!.tasks);
    } else {
      footerLeft = cliName;
    }
    final activeAt = session.lastOutputAt ?? session.createdAt;
    footerRight = activeAt > 0 ? formatOverviewAgo(activeAt, now) : '刚刚';
  }

  return TabCardDigest(
    id: session.id,
    title: title,
    mark: mark,
    exited: exited,
    place: place,
    cliName: cliName,
    approval: approvalView,
    lastUser: lastUser,
    lastReply: lastReply,
    footerLeft: footerLeft,
    footerRight: footerRight,
    workingSinceMs: workingSince,
  );
}

@immutable
class TabOverviewFilterResult {
  const TabOverviewFilterResult({required this.matchedIds, required this.selectedId});

  final Set<String> matchedIds;

  /// 篩選時自動選中的最佳卡片（標題符合者優先，其次為內容符合的第一張）。
  final String? selectedId;
}

/// 依輸入文字篩選卡片：不符合的轉淡（不在 [matchedIds] 內），並將鍵盤焦點優先指向標題命中的第一張卡片。
TabOverviewFilterResult filterTabOverview({required List<TabCardDigest> cards, required String query}) {
  final needle = query.trim().toLowerCase();
  if (needle.isEmpty) {
    return TabOverviewFilterResult(matchedIds: {for (final card in cards) card.id}, selectedId: null);
  }
  final matched = <String>{};
  String? firstTitleHit;
  String? firstAnyHit;
  for (final card in cards) {
    final titleHit = card.title.toLowerCase().contains(needle);
    final bodyParts = <String>[
      ?card.place,
      card.cliName,
      ?card.lastUser,
      ?card.lastReply,
      card.footerLeft,
      switch (card.approval) {
        TabCardCommandApproval(:final command, :final reason) => '$command ${reason ?? ''}',
        TabCardQuestionApproval(:final question, :final options) => '$question ${options.join(' ')}',
        TabCardOpenToHandle(:final summary, :final command) => '$summary ${command ?? ''}',
        null => '',
      },
    ];
    final bodyHit = titleHit || bodyParts.any((part) => part.toLowerCase().contains(needle));
    if (bodyHit) {
      matched.add(card.id);
      firstAnyHit ??= card.id;
      if (titleHit) firstTitleHit ??= card.id;
    }
  }
  return TabOverviewFilterResult(matchedIds: matched, selectedId: firstTitleHit ?? firstAnyHit);
}

/// 方向鍵在卡片之間移動選取：有篩選條件時在命中的卡片間移動；無篩選時依格位步進（左右 ±1、上下 ±cols）。
String? moveOverviewSelection({
  required List<String> order,
  required String? currentId,
  required String? activeSessionId,
  required int delta,
  Set<String>? matchedIds,
}) {
  if (order.isEmpty) return null;
  final candidates = matchedIds != null && matchedIds.isNotEmpty && matchedIds.length < order.length
      ? [
          for (final id in order)
            if (matchedIds.contains(id)) id,
        ]
      : order;
  if (candidates.isEmpty) return null;
  final seed = currentId != null && candidates.contains(currentId)
      ? currentId
      : (activeSessionId != null && candidates.contains(activeSessionId) ? activeSessionId : null);
  if (seed == null) {
    return delta >= 0 ? candidates.first : candidates.last;
  }
  final step = candidates.length < order.length && delta.abs() > 1 ? delta.sign : delta;
  final index = (candidates.indexOf(seed) + step).clamp(0, candidates.length - 1);
  return candidates[index];
}
